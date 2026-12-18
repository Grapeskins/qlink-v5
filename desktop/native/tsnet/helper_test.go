package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/netip"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"tailscale.com/client/local"
	"tailscale.com/ipn"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/net/netmon"
	"tailscale.com/net/netns"
	"tailscale.com/tailcfg"
	"tailscale.com/types/key"
)

type fakeDialer struct {
	mu       sync.Mutex
	dialed   []string
	tcpPorts map[string]string // logical remote addr -> actual loopback listener addr
	udpPorts map[string]string // logical remote addr -> actual loopback udp addr
}

func (d *fakeDialer) Dial(ctx context.Context, network, address string) (net.Conn, error) {
	d.mu.Lock()
	d.dialed = append(d.dialed, network+"|"+address)
	var mapped string
	if strings.HasPrefix(network, "tcp") {
		mapped = d.tcpPorts[address]
	} else {
		mapped = d.udpPorts[address]
	}
	d.mu.Unlock()
	if mapped == "" {
		return nil, errors.New("connection refused")
	}
	var nd net.Dialer
	return nd.DialContext(ctx, network, mapped)
}

func TestOutboundProxyForwardsTCPAndUDPWithoutManagementPort(t *testing.T) {
	// Start echo TCP server for remote HTTP port (47989)
	tcpEcho, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen tcp echo: %v", err)
	}
	defer tcpEcho.Close()
	go func() {
		for {
			c, err := tcpEcho.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				_, _ = io.Copy(conn, conn)
			}(c)
		}
	}()

	// Start echo UDP server for remote Video port (47998)
	udpEcho, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatalf("listen udp echo: %v", err)
	}
	defer udpEcho.Close()
	go func() {
		buf := make([]byte, 2048)
		for {
			n, addr, err := udpEcho.ReadFromUDP(buf)
			if err != nil {
				return
			}
			_, _ = udpEcho.WriteToUDP(append([]byte("udp:"), buf[:n]...), addr)
		}
	}()

	dialer := &fakeDialer{
		tcpPorts: map[string]string{"100.64.0.50:47989": tcpEcho.Addr().String()},
		udpPorts: map[string]string{"100.64.0.50:47998": udpEcho.LocalAddr().String()},
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	proxy := &OutboundProxy{}
	ports, err := proxy.SelectTarget(ctx, dialer, "100.64.0.50", 47989)
	if err != nil {
		t.Fatalf("SelectTarget failed: %v", err)
	}
	defer proxy.Close()

	if ports.HTTPS == 0 || ports.HTTP == 0 || ports.RTSP == 0 || ports.Video == 0 || ports.Control == 0 || ports.Audio == 0 {
		t.Fatalf("expected all 6 ephemeral ports bound, got %+v", ports)
	}
	if !proxy.Active() {
		t.Fatalf("expected OutboundProxy to report Active()")
	}

	// Verify TCP forwarding through local HTTP loopback port.
	c, err := net.DialTimeout("tcp4", net.JoinHostPort("127.0.0.1", strconv.Itoa(ports.HTTP)), time.Second)
	if err != nil {
		t.Fatalf("dial local HTTP proxy: %v", err)
	}
	_, _ = c.Write([]byte("ping-http"))
	closeWrite(c)
	gotTCP, err := io.ReadAll(c)
	_ = c.Close()
	if err != nil || !bytes.Equal(gotTCP, []byte("ping-http")) {
		t.Fatalf("TCP proxy reply = %q, err=%v", gotTCP, err)
	}

	// Verify UDP forwarding through local Video loopback port.
	uc, err := net.DialUDP("udp4", nil, &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: ports.Video})
	if err != nil {
		t.Fatalf("dial local UDP proxy: %v", err)
	}
	defer uc.Close()
	_, _ = uc.Write([]byte("frame0"))
	_ = uc.SetReadDeadline(time.Now().Add(time.Second))
	buf := make([]byte, 64)
	n, err := uc.Read(buf)
	if err != nil || string(buf[:n]) != "udp:frame0" {
		t.Fatalf("UDP proxy reply = %q, err=%v", string(buf[:n]), err)
	}

	// Verify management port 47990 was never dialed or exposed.
	dialer.mu.Lock()
	udpDialsBefore := 0
	for _, dialed := range dialer.dialed {
		if strings.HasSuffix(dialed, ":47990") {
			t.Fatalf("management port must never be dialed: %v", dialer.dialed)
		}
		if strings.HasPrefix(dialed, "udp") {
			udpDialsBefore++
		}
	}
	dialer.mu.Unlock()

	// Idempotent re-select returns the same bound ports WITHOUT resetting active UDP sessions.
	ports2, err := proxy.SelectTarget(ctx, dialer, "100.64.0.50", 47989)
	if err != nil || ports2 != ports {
		t.Fatalf("expected idempotent SelectTarget to reuse ports: got %+v vs %+v, err=%v", ports2, ports, err)
	}
	_, _ = uc.Write([]byte("frame1"))
	_ = uc.SetReadDeadline(time.Now().Add(time.Second))
	n, err = uc.Read(buf)
	if err != nil || string(buf[:n]) != "udp:frame1" {
		t.Fatalf("UDP proxy reply after idempotent SelectTarget = %q, err=%v", string(buf[:n]), err)
	}
	dialer.mu.Lock()
	udpDialsAfter := 0
	for _, dialed := range dialer.dialed {
		if strings.HasPrefix(dialed, "udp") {
			udpDialsAfter++
		}
	}
	dialer.mu.Unlock()
	if udpDialsAfter != udpDialsBefore {
		t.Fatalf("idempotent SelectTarget reset active UDP session: dials before=%d after=%d", udpDialsBefore, udpDialsAfter)
	}

	// Invalid IP or out-of-range basePort is rejected.
	if _, err := proxy.SelectTarget(ctx, dialer, "not-an-ip", 47989); err == nil {
		t.Fatalf("expected error for invalid IP")
	}
	if _, err := proxy.SelectTarget(ctx, dialer, "100.64.0.50", 80); err == nil {
		t.Fatalf("expected error for invalid basePort")
	}

	if err := proxy.Close(); err != nil {
		t.Fatalf("Close failed: %v", err)
	}
	if proxy.Active() {
		t.Fatalf("expected Active() == false after Close")
	}
}

func TestProbeTCP(t *testing.T) {
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	defer ln.Close()
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			_ = c.Close()
		}
	}()

	dialer := &fakeDialer{
		tcpPorts: map[string]string{"100.64.0.88:47989": ln.Addr().String()},
	}
	if err := ProbeTCP(context.Background(), dialer, "100.64.0.88", 47989, 500*time.Millisecond); err != nil {
		t.Fatalf("ProbeTCP expected success, got %v", err)
	}
	if err := ProbeTCP(context.Background(), dialer, "100.64.0.99", 47989, 500*time.Millisecond); err == nil {
		t.Fatalf("ProbeTCP expected failure for unreachable peer")
	}
	if err := ProbeTCP(context.Background(), dialer, "100.64.0.88", 80, 500*time.Millisecond); err == nil {
		t.Fatalf("ProbeTCP expected failure for invalid basePort")
	}
}

type mockBidirectionalNode struct {
	mockStrictTsnetServer
	fakeDialer
	closed bool
}

func (m *mockBidirectionalNode) Close() error {
	m.closed = true
	return nil
}

type mockStatusClient struct {
	mu       sync.Mutex
	status   *ipnstate.Status
	statusFn func(ctx context.Context) (*ipnstate.Status, error)
	pingFn   func(ctx context.Context, ip netip.Addr, pingType tailcfg.PingType) (*ipnstate.PingResult, error)
	pings    atomic.Int32
}

func (c *mockStatusClient) Status(ctx context.Context) (*ipnstate.Status, error) {
	c.mu.Lock()
	fn := c.statusFn
	st := c.status
	c.mu.Unlock()
	if fn != nil {
		return fn(ctx)
	}
	return st, nil
}
func (c *mockStatusClient) Ping(ctx context.Context, ip netip.Addr, pingType tailcfg.PingType) (*ipnstate.PingResult, error) {
	c.mu.Lock()
	fn := c.pingFn
	c.mu.Unlock()
	var (
		res *ipnstate.PingResult
		err error
	)
	if fn != nil {
		res, err = fn(ctx, ip, pingType)
	} else {
		res = &ipnstate.PingResult{IP: ip.String(), LatencySeconds: 0.01}
	}
	c.pings.Add(1)
	return res, err
}
func (c *mockStatusClient) StartLoginInteractive(context.Context) error { return nil }
func (c *mockStatusClient) Logout(context.Context) error                { return nil }
func (c *mockStatusClient) WatchIPNBus(context.Context, ipn.NotifyWatchOpt) (*local.IPNBusWatcher, error) {
	return nil, errors.New("not implemented")
}

func readEvents(t *testing.T, buf *bytes.Buffer) []Event {
	t.Helper()
	var events []Event
	for _, line := range strings.Split(strings.TrimSpace(buf.String()), "\n") {
		if strings.TrimSpace(line) == "" {
			continue
		}
		var ev Event
		if err := json.Unmarshal([]byte(line), &ev); err != nil {
			t.Fatalf("invalid event JSON %q: %v", line, err)
		}
		events = append(events, ev)
	}
	return events
}

func TestHelperBidirectionalCommands(t *testing.T) {
	probeTarget, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen probe target: %v", err)
	}
	defer probeTarget.Close()
	go func() {
		for {
			c, err := probeTarget.Accept()
			if err != nil {
				return
			}
			_ = c.Close()
		}
	}()

	var outBuf bytes.Buffer
	h := newHelper(newEmitterWithWriter(&outBuf))
	node := &mockBidirectionalNode{
		fakeDialer: fakeDialer{
			tcpPorts: map[string]string{"100.64.0.27:47989": probeTarget.Addr().String()},
		},
	}

	k1 := key.NewNode().Public()
	k2 := key.NewNode().Public()
	lc := &mockStatusClient{
		status: &ipnstate.Status{
			BackendState: "Running",
			TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.10")},
			Self: &ipnstate.PeerStatus{
				HostName:     "macbook-sl-server",
				DNSName:      "macbook-sl-server.tailnet.ts.net.",
				TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.10")},
			},
			Peer: map[key.NodePublic]*ipnstate.PeerStatus{
				k1: {
					ID:           tailcfg.StableNodeID("node-studio"),
					HostName:     "studio-pc-sl-server",
					DNSName:      "studio-pc-sl-server.tailnet.ts.net.",
					OS:           "windows",
					Online:       true,
					Active:       true,
					CurAddr:      "192.168.1.28:41641",
					TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.27")},
				},
				k2: {
					ID:           tailcfg.StableNodeID("node-phone"),
					HostName:     "iphone",
					DNSName:      "iphone.tailnet.ts.net.",
					OS:           "iOS",
					Online:       true,
					Relay:        "sin",
					TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.99")},
				},
			},
		},
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	// Start with hostingEnabled = false: inbound listeners must NOT bind!
	h.ctx = ctx
	h.cancel = cancel
	h.server = node
	h.lc = lc
	h.basePort = 47989
	h.hostname = "macbook-sl-server"
	h.hostingEnabled = false

	h.handleCommand(Command{Type: "status"})
	if h.proxy.Active() {
		t.Fatalf("expected inbound proxy inactive when hostingEnabled=false")
	}

	// Outbound select_target works even while hostingEnabled=false.
	h.handleCommand(Command{Type: "select_target", TargetIP: "100.64.0.27", BasePort: 47989})
	if !h.outbound.Active() {
		t.Fatalf("expected outbound proxy active after select_target")
	}

	// Toggle hosting ON dynamically -> inbound 6 ports bind, outbound stays active!
	h.handleCommand(Command{Type: "set_hosting", Enabled: boolPtr(true)})
	if !h.proxy.Active() {
		t.Fatalf("expected inbound proxy active after set_hosting true")
	}
	if !h.outbound.Active() {
		t.Fatalf("expected outbound proxy to remain active when enabling hosting")
	}
	if !slices.Equal(node.tcpAddrs, []string{":47984", ":47989", ":48010", ":47980"}) {
		t.Fatalf("unexpected inbound TCP listeners: %v", node.tcpAddrs)
	}

	// Toggle hosting OFF dynamically -> inbound closes, Tailscale & outbound stay active!
	h.handleCommand(Command{Type: "set_hosting", Enabled: boolPtr(false)})
	if h.proxy.Active() {
		t.Fatalf("expected inbound proxy closed after set_hosting false")
	}
	if !h.outbound.Active() || node.closed {
		t.Fatalf("disabling hosting must not close Tailscale node or outbound proxy")
	}

	// refresh_peers emits sorted peers with sideLanternHost flag.
	h.handleCommand(Command{Type: "refresh_peers"})

	// probe_host emits probe_result asynchronously.
	h.handleCommand(Command{Type: "probe_host", RequestID: "req-1", TargetIP: "100.64.0.27", BasePort: 47989, TimeoutMs: 500})
	h.handleCommand(Command{Type: "probe_host", RequestID: "req-2", TargetIP: "100.64.0.99", BasePort: 47989, TimeoutMs: 500})
	h.watchWG.Wait()

	// clear_target closes outbound proxy.
	h.handleCommand(Command{Type: "clear_target"})
	if h.outbound.Active() {
		t.Fatalf("expected outbound proxy closed after clear_target")
	}

	events := readEvents(t, &outBuf)
	var sawTargetReady, sawTargetCleared, sawProbeOK, sawProbeFail, sawPeers bool
	for _, ev := range events {
		switch ev.Type {
		case "target_ready":
			if ev.TargetIP == "100.64.0.27" && ev.BasePort == 47989 && ev.LocalPorts != nil && ev.LocalPorts.HTTP > 0 {
				sawTargetReady = true
			}
		case "target_cleared":
			sawTargetCleared = true
		case "probe_result":
			if ev.RequestID == "req-1" && ev.OK != nil && *ev.OK {
				sawProbeOK = true
			}
			if ev.RequestID == "req-2" && ev.OK != nil && !*ev.OK && ev.Error != "" {
				sawProbeFail = true
			}
		case "peers":
			if ev.Peers != nil && len(*ev.Peers) == 2 {
				p := *ev.Peers
				if p[0].Hostname == "studio-pc-sl-server" && p[0].SideLanternHost && p[0].ConnectionMode == "direct" && p[0].DirectIPFamily == "ipv4" && !p[1].SideLanternHost && p[1].DirectIPFamily == "" {
					sawPeers = true
				}
			}
		}
	}
	if !sawTargetReady || !sawTargetCleared || !sawProbeOK || !sawProbeFail || !sawPeers {
		t.Fatalf("missing expected events: targetReady=%v targetCleared=%v probeOK=%v probeFail=%v peers=%v\nevents=%+v",
			sawTargetReady, sawTargetCleared, sawProbeOK, sawProbeFail, sawPeers, events)
	}

	h.stop()
	if !node.closed {
		t.Fatalf("expected node closed on stop")
	}
}

type blockingStatusClient struct {
	entered chan struct{}
	release chan struct{}
	status  *ipnstate.Status
}

func (c *blockingStatusClient) Status(context.Context) (*ipnstate.Status, error) {
	select {
	case c.entered <- struct{}{}:
	default:
	}
	<-c.release
	return c.status, nil
}
func (c *blockingStatusClient) Ping(context.Context, netip.Addr, tailcfg.PingType) (*ipnstate.PingResult, error) {
	return &ipnstate.PingResult{}, nil
}
func (c *blockingStatusClient) StartLoginInteractive(context.Context) error { return nil }
func (c *blockingStatusClient) Logout(context.Context) error                { return nil }
func (c *blockingStatusClient) WatchIPNBus(context.Context, ipn.NotifyWatchOpt) (*local.IPNBusWatcher, error) {
	return nil, errors.New("not implemented")
}

func TestRefreshStatusDoesNotReopenHostingAfterDisableRace(t *testing.T) {
	var outBuf bytes.Buffer
	h := newHelper(newEmitterWithWriter(&outBuf))
	node := &mockBidirectionalNode{}
	lc := &blockingStatusClient{
		entered: make(chan struct{}, 1),
		release: make(chan struct{}),
		status: &ipnstate.Status{
			BackendState: "Running",
			TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.10")},
			Self: &ipnstate.PeerStatus{
				HostName:     "macbook-sl-server",
				TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.10")},
			},
		},
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	h.ctx = ctx
	h.cancel = cancel
	h.server = node
	h.lc = lc
	h.basePort = 47989
	h.hostname = "macbook-sl-server"
	h.hostingEnabled = true

	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		h.refreshStatus()
	}()

	<-lc.entered
	// Disable hosting while refreshStatus() is blocked inside lc.Status().
	h.mu.Lock()
	h.hostingEnabled = false
	h.mu.Unlock()
	close(lc.release)
	wg.Wait()

	if h.proxy.Active() {
		t.Fatalf("refreshStatus() re-opened inbound hosting after hostingEnabled became false")
	}
	h.stop()
}

func TestProbeHostAndStopDoNotRaceOnWaitGroup(t *testing.T) {
	var outBuf bytes.Buffer
	h := newHelper(newEmitterWithWriter(&outBuf))
	node := &mockBidirectionalNode{}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	h.ctx = ctx
	h.cancel = cancel
	h.server = node
	h.basePort = 47989

	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			h.probeHost(Command{
				Type:      "probe_host",
				RequestID: "r-" + strconv.Itoa(id),
				TargetIP:  "100.64.0.99",
				BasePort:  47989,
				TimeoutMs: 200,
			})
		}(i)
	}
	h.stop()
	wg.Wait()
}

func TestExtractPeersAndStatusToEventDirectIPFamily(t *testing.T) {
	mkPeer := func(id, host, tsIP, curAddr, relay string, active bool) *ipnstate.PeerStatus {
		return &ipnstate.PeerStatus{
			ID:           tailcfg.StableNodeID(id),
			HostName:     host,
			DNSName:      host + ".tailnet.ts.net.",
			OS:           "windows",
			Online:       true,
			Active:       active,
			CurAddr:      curAddr,
			Relay:        relay,
			TailscaleIPs: []netip.Addr{netip.MustParseAddr(tsIP)},
		}
	}

	// 1. Single active direct IPv4 peer + IPv4-mapped IPv6 peer + relay peer + inactive peer with CurAddr.
	stV4 := &ipnstate.Status{
		BackendState: "Running",
		TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.10")},
		Peer: map[key.NodePublic]*ipnstate.PeerStatus{
			key.NewNode().Public(): mkPeer("n-v4", "alpha-sl-server", "100.64.0.21", "203.0.113.10:41642", "hkg", true),
			key.NewNode().Public(): mkPeer("n-mapped", "beta-sl-server", "100.64.0.22", "[::ffff:203.0.113.1]:41642", "hkg", true),
			key.NewNode().Public(): mkPeer("n-relay", "gamma-sl-server", "100.64.0.23", "", "tok", true),
			key.NewNode().Public(): mkPeer("n-idle", "delta-sl-server", "100.64.0.24", "[240e:3b4::1]:41642", "sin", false),
		},
	}
	peers := extractPeers(stV4)
	byID := make(map[string]PeerInfo, len(peers))
	for _, p := range peers {
		byID[p.ID] = p
	}
	if p := byID["n-v4"]; p.ConnectionMode != "direct" || p.DirectIPFamily != "ipv4" {
		t.Fatalf("n-v4 mismatch: %+v", p)
	}
	if p := byID["n-mapped"]; p.ConnectionMode != "direct" || p.DirectIPFamily != "ipv4" {
		t.Fatalf("n-mapped should unmap to ipv4: %+v", p)
	}
	if p := byID["n-relay"]; p.ConnectionMode != "relay" || p.DirectIPFamily != "" {
		t.Fatalf("n-relay mismatch: %+v", p)
	}
	if p := byID["n-idle"]; p.ConnectionMode != "idle" || p.DirectIPFamily != "" {
		t.Fatalf("inactive peer must not expose directIpFamily: %+v", p)
	}
	evV4 := statusToEvent(stV4, "self", true)
	if evV4.ConnectionMode != "direct" || evV4.DirectIPFamily != "ipv4" {
		t.Fatalf("statusToEvent v4 = (mode=%q family=%q), want (direct, ipv4)", evV4.ConnectionMode, evV4.DirectIPFamily)
	}

	// 2. Active direct IPv6 peer.
	stV6 := &ipnstate.Status{
		BackendState: "Running",
		TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.10")},
		Peer: map[key.NodePublic]*ipnstate.PeerStatus{
			key.NewNode().Public(): mkPeer("n-v6", "v6-sl-server", "100.64.0.31", "[240e:3b4:1234::9]:41642", "hkg", true),
		},
	}
	peersV6 := extractPeers(stV6)
	if len(peersV6) != 1 || peersV6[0].DirectIPFamily != "ipv6" {
		t.Fatalf("extractPeers v6 mismatch: %+v", peersV6)
	}
	evV6 := statusToEvent(stV6, "self", true)
	if evV6.ConnectionMode != "direct" || evV6.DirectIPFamily != "ipv6" {
		t.Fatalf("statusToEvent v6 = (mode=%q family=%q), want (direct, ipv6)", evV6.ConnectionMode, evV6.DirectIPFamily)
	}

	// 3. Mixed active direct IPv4 + IPv6 peers must deterministically report "ipv6" across repeated map iterations.
	stMixed := &ipnstate.Status{
		BackendState: "Running",
		TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.10")},
		Peer: map[key.NodePublic]*ipnstate.PeerStatus{
			key.NewNode().Public(): mkPeer("m-v4-1", "a-sl-server", "100.64.0.41", "198.51.100.1:41642", "", true),
			key.NewNode().Public(): mkPeer("m-v6-1", "b-sl-server", "100.64.0.42", "[240e:3b4::2]:41642", "", true),
			key.NewNode().Public(): mkPeer("m-v4-2", "c-sl-server", "100.64.0.43", "198.51.100.2:41642", "", true),
			key.NewNode().Public(): mkPeer("m-bad", "d-sl-server", "100.64.0.44", "not-an-addr", "", true),
		},
	}
	for i := 0; i < 64; i++ {
		ev := statusToEvent(stMixed, "self", true)
		if ev.ConnectionMode != "direct" || ev.DirectIPFamily != "ipv6" {
			t.Fatalf("iteration %d: mixed statusToEvent = (mode=%q family=%q), want deterministic (direct, ipv6)", i, ev.ConnectionMode, ev.DirectIPFamily)
		}
	}

	// 4. Malformed CurAddr on active direct peer leaves directIpFamily empty (and omitted from JSON).
	stMalformed := &ipnstate.Status{
		BackendState: "Running",
		TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.10")},
		Peer: map[key.NodePublic]*ipnstate.PeerStatus{
			key.NewNode().Public(): mkPeer("n-bad", "bad-sl-server", "100.64.0.51", "malformed", "", true),
		},
	}
	evBad := statusToEvent(stMalformed, "self", true)
	if evBad.ConnectionMode != "direct" || evBad.DirectIPFamily != "" {
		t.Fatalf("malformed statusToEvent = (mode=%q family=%q), want (direct, \"\")", evBad.ConnectionMode, evBad.DirectIPFamily)
	}
	raw, err := json.Marshal(evBad)
	if err != nil {
		t.Fatalf("marshal event: %v", err)
	}
	if strings.Contains(string(raw), "directIpFamily") {
		t.Fatalf("expected directIpFamily to be omitted when empty, got %s", string(raw))
	}

	// 5. Non-running backend state must never report connectionMode or directIpFamily.
	stStarting := &ipnstate.Status{
		BackendState: "Starting",
		TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.10")},
		Peer: map[key.NodePublic]*ipnstate.PeerStatus{
			key.NewNode().Public(): mkPeer("n-v6-starting", "v6-sl-server", "100.64.0.61", "[240e:3b4::9]:41642", "hkg", true),
		},
	}
	evStarting := statusToEvent(stStarting, "self", true)
	if evStarting.Phase != "starting" || evStarting.ConnectionMode != "" || evStarting.DirectIPFamily != "" {
		t.Fatalf("non-running statusToEvent = (phase=%q mode=%q family=%q), want (starting, \"\", \"\")",
			evStarting.Phase, evStarting.ConnectionMode, evStarting.DirectIPFamily)
	}
}

type syncBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *syncBuffer) events(t *testing.T) []Event {
	t.Helper()
	b.mu.Lock()
	raw := b.buf.String()
	b.mu.Unlock()
	var events []Event
	for _, line := range strings.Split(strings.TrimSpace(raw), "\n") {
		if strings.TrimSpace(line) == "" {
			continue
		}
		var ev Event
		if err := json.Unmarshal([]byte(line), &ev); err != nil {
			t.Fatalf("invalid event JSON %q: %v", line, err)
		}
		events = append(events, ev)
	}
	return events
}

func waitForHelperCond(t *testing.T, timeout time.Duration, cond func() bool, desc string) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if cond() {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for %s", desc)
}

func TestHelperWarmupCommandThrottlingBurstAndEmitOnChange(t *testing.T) {
	var outBuf syncBuffer
	h := newHelper(newEmitterWithWriter(&outBuf))
	h.warmupCooldown = 120 * time.Millisecond
	h.warmupPingTimeout = time.Second
	h.fastBurstDuration = 2 * time.Second
	h.fastBurstInterval = 25 * time.Millisecond

	// Calling warmup while stopped must be a safe no-op without emitting errors.
	h.handleCommand(Command{Type: "warmup", TargetIPs: []string{"100.64.0.20"}})
	if evs := outBuf.events(t); len(evs) != 0 {
		t.Fatalf("expected no events on warmup while stopped, got %+v", evs)
	}

	var statusCalls atomic.Int32
	var isDirect atomic.Bool
	var curConcurrent atomic.Int32
	var maxConcurrent atomic.Int32
	var sawTSMP atomic.Bool

	k1 := key.NewNode().Public()
	mkStatus := func(direct bool) *ipnstate.Status {
		curAddr := ""
		if direct {
			curAddr = "203.0.113.10:41642"
		}
		return &ipnstate.Status{
			BackendState: "Running",
			TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.10")},
			Self: &ipnstate.PeerStatus{
				HostName:     "macbook-sl-server",
				TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.10")},
			},
			Peer: map[key.NodePublic]*ipnstate.PeerStatus{
				k1: {
					ID:           tailcfg.StableNodeID("node-studio"),
					HostName:     "studio-pc-sl-server",
					DNSName:      "studio-pc-sl-server.tailnet.ts.net.",
					OS:           "windows",
					Online:       true,
					Active:       true,
					CurAddr:      curAddr,
					Relay:        "hkg",
					TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.20")},
				},
			},
		}
	}

	lc := &mockStatusClient{
		statusFn: func(ctx context.Context) (*ipnstate.Status, error) {
			n := statusCalls.Add(1)
			if n >= 4 {
				isDirect.Store(true)
			}
			return mkStatus(isDirect.Load()), nil
		},
		pingFn: func(ctx context.Context, ip netip.Addr, pingType tailcfg.PingType) (*ipnstate.PingResult, error) {
			if pingType == tailcfg.PingTSMP {
				sawTSMP.Store(true)
			}
			cur := curConcurrent.Add(1)
			for {
				prev := maxConcurrent.Load()
				if cur <= prev || maxConcurrent.CompareAndSwap(prev, cur) {
					break
				}
			}
			time.Sleep(15 * time.Millisecond)
			curConcurrent.Add(-1)
			return &ipnstate.PingResult{IP: ip.String(), LatencySeconds: 0.01}, nil
		},
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	node := &mockBidirectionalNode{}
	h.ctx = ctx
	h.cancel = cancel
	h.server = node
	h.lc = lc
	h.basePort = 47989
	h.hostname = "macbook-sl-server"
	h.hostingEnabled = false

	// Initial status emits relay.
	h.handleCommand(Command{Type: "status"})

	// Test NDJSON decoding with "cmd" alias as well as "type".
	var cmdAlias Command
	if err := json.Unmarshal([]byte(`{"cmd":"warmup","targetIps":["100.64.0.20","not-an-ip","100.64.0.20"]}`), &cmdAlias); err != nil {
		t.Fatalf("unmarshal warmup cmd: %v", err)
	}
	h.handleCommand(cmdAlias)

	waitForHelperCond(t, time.Second, func() bool {
		return lc.pings.Load() == 1
	}, "initial deduplicated warmup PingTSMP")
	if !sawTSMP.Load() {
		t.Fatalf("expected PingTSMP ping type for warmup")
	}

	// Repeat within cooldown must be throttled.
	h.handleCommand(Command{Type: "warmup", TargetIPs: []string{"100.64.0.20"}})
	time.Sleep(35 * time.Millisecond)
	if got := lc.pings.Load(); got != 1 {
		t.Fatalf("expected throttled warmup not to re-ping, got %d pings", got)
	}

	// Fast burst must detect upgrade to direct, emit updated status & peers, and stop early.
	waitForHelperCond(t, time.Second, func() bool {
		for _, ev := range outBuf.events(t) {
			if ev.Type == "status" && ev.ConnectionMode == "direct" && ev.DirectIPFamily == "ipv4" {
				return true
			}
		}
		return false
	}, "fast burst emitting direct status event")

	waitForHelperCond(t, time.Second, func() bool {
		h.mu.Lock()
		defer h.mu.Unlock()
		return h.burstCancel == nil
	}, "fast burst stopping early once warmed peer is direct")

	callsAfterStop := statusCalls.Load()
	time.Sleep(100 * time.Millisecond)
	if got := statusCalls.Load(); got != callsAfterStop {
		t.Fatalf("expected fast burst to stop early, status calls grew from %d to %d", callsAfterStop, got)
	}

	// Post-cooldown warmup pings again and bounds concurrency across many IPs.
	time.Sleep(120 * time.Millisecond)
	h.handleCommand(Command{
		Type:      "warmup",
		TargetIPs: []string{"100.64.0.20", "100.64.0.21", "100.64.0.22", "100.64.0.23", "100.64.0.24", "100.64.0.25", "100.64.0.26"},
	})
	waitForHelperCond(t, 2*time.Second, func() bool {
		return lc.pings.Load() == 8
	}, "post-cooldown bounded warmup pings")
	if maxSeen := maxConcurrent.Load(); maxSeen > maxConcurrentWarmupPings {
		t.Fatalf("max concurrent warmup pings = %d, want <= %d", maxSeen, maxConcurrentWarmupPings)
	}

	h.stop()
}

func TestHelperWaitDirectCommandAsyncImmediateUpgradeAndTimeout(t *testing.T) {
	var outBuf syncBuffer
	h := newHelper(newEmitterWithWriter(&outBuf))
	h.waitDirectInterval = 25 * time.Millisecond

	// Stopped helper returns idle immediately.
	h.handleCommand(Command{Type: "wait_direct", RequestID: "req-stopped", TargetIP: "100.64.0.20", TimeoutMs: 500})
	waitForHelperCond(t, time.Second, func() bool {
		for _, ev := range outBuf.events(t) {
			if ev.Type == "wait_direct_result" && ev.RequestID == "req-stopped" && ev.ConnectionMode == "idle" {
				return true
			}
		}
		return false
	}, "stopped wait_direct_result")

	var curAddr atomic.Value
	curAddr.Store("")
	var upgradeOnPing atomic.Bool
	k1 := key.NewNode().Public()

	lc := &mockStatusClient{
		statusFn: func(ctx context.Context) (*ipnstate.Status, error) {
			addr, _ := curAddr.Load().(string)
			return &ipnstate.Status{
				BackendState: "Running",
				TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.10")},
				Self: &ipnstate.PeerStatus{
					HostName:     "macbook-sl-server",
					TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.10")},
				},
				Peer: map[key.NodePublic]*ipnstate.PeerStatus{
					k1: {
						ID:           tailcfg.StableNodeID("node-studio"),
						HostName:     "studio-pc-sl-server",
						Online:       true,
						Active:       true,
						CurAddr:      addr,
						Relay:        "hkg",
						TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.20")},
					},
				},
			}, nil
		},
		pingFn: func(ctx context.Context, ip netip.Addr, pingType tailcfg.PingType) (*ipnstate.PingResult, error) {
			if pingType != tailcfg.PingTSMP {
				t.Errorf("wait_direct ping type = %q, want %q", pingType, tailcfg.PingTSMP)
			}
			if upgradeOnPing.Load() {
				time.Sleep(25 * time.Millisecond)
				curAddr.Store("[240e:3b4:1234::9]:41642")
			}
			return &ipnstate.PingResult{IP: ip.String(), LatencySeconds: 0.01}, nil
		},
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	node := &mockBidirectionalNode{}
	h.ctx = ctx
	h.cancel = cancel
	h.server = node
	h.lc = lc
	h.basePort = 47989
	h.hostname = "macbook-sl-server"
	h.hostingEnabled = false

	// 1. Timeout on relay: must NOT block handleCommand!
	var cmdTimeout Command
	if err := json.Unmarshal([]byte(`{"cmd":"wait_direct","requestId":"req-relay","targetIp":"100.64.0.20","timeoutMs":100}`), &cmdTimeout); err != nil {
		t.Fatalf("unmarshal wait_direct: %v", err)
	}
	start := time.Now()
	h.handleCommand(cmdTimeout)
	if elapsed := time.Since(start); elapsed > 50*time.Millisecond {
		t.Fatalf("wait_direct blocked handleCommand for %v; must run asynchronously", elapsed)
	}
	// Another command can execute immediately while wait_direct is still waiting.
	h.handleCommand(Command{Type: "refresh_peers"})

	waitForHelperCond(t, time.Second, func() bool {
		for _, ev := range outBuf.events(t) {
			if ev.Type == "wait_direct_result" && ev.RequestID == "req-relay" {
				if ev.TargetIP != "100.64.0.20" || ev.ConnectionMode != "relay" || ev.Relay != "hkg" || ev.DirectIPFamily != "" {
					t.Errorf("unexpected relay wait_direct_result: %+v", ev)
				}
				return true
			}
		}
		return false
	}, "relay timeout wait_direct_result")

	// 2. Upgrade from relay -> direct IPv6 during wait_direct.
	upgradeOnPing.Store(true)
	h.handleCommand(Command{Type: "wait_direct", RequestID: "req-upgrade", TargetIP: "100.64.0.20", TimeoutMs: 1500})
	waitForHelperCond(t, time.Second, func() bool {
		for _, ev := range outBuf.events(t) {
			if ev.Type == "wait_direct_result" && ev.RequestID == "req-upgrade" {
				if ev.ConnectionMode != "direct" || ev.DirectIPFamily != "ipv6" || ev.Relay != "" {
					t.Errorf("unexpected upgraded wait_direct_result: %+v", ev)
				}
				return true
			}
		}
		return false
	}, "upgraded direct wait_direct_result")

	// 3. Already direct -> emits immediately without calling Ping.
	pingsBefore := lc.pings.Load()
	h.handleCommand(Command{Type: "wait_direct", RequestID: "req-already", TargetIP: "100.64.0.20", TimeoutMs: 1500})
	waitForHelperCond(t, time.Second, func() bool {
		for _, ev := range outBuf.events(t) {
			if ev.Type == "wait_direct_result" && ev.RequestID == "req-already" {
				if ev.ConnectionMode != "direct" || ev.DirectIPFamily != "ipv6" {
					t.Errorf("unexpected immediate direct wait_direct_result: %+v", ev)
				}
				return true
			}
		}
		return false
	}, "immediate direct wait_direct_result")
	if lc.pings.Load() != pingsBefore {
		t.Fatalf("expected no Ping when peer is already direct")
	}

	// 4. Invalid IP -> emits idle immediately.
	h.handleCommand(Command{Type: "wait_direct", RequestID: "req-bad", TargetIP: "bad-ip", TimeoutMs: 500})
	waitForHelperCond(t, time.Second, func() bool {
		for _, ev := range outBuf.events(t) {
			if ev.Type == "wait_direct_result" && ev.RequestID == "req-bad" && ev.ConnectionMode == "idle" {
				return true
			}
		}
		return false
	}, "invalid IP wait_direct_result")

	h.stop()
}

func TestHelperWarmupWaitDirectAndStopDoNotRace(t *testing.T) {
	var outBuf syncBuffer
	h := newHelper(newEmitterWithWriter(&outBuf))
	h.warmupCooldown = 10 * time.Millisecond
	h.fastBurstDuration = 500 * time.Millisecond
	h.fastBurstInterval = 15 * time.Millisecond
	h.waitDirectInterval = 15 * time.Millisecond

	k1 := key.NewNode().Public()
	lc := &mockStatusClient{
		status: &ipnstate.Status{
			BackendState: "Running",
			TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.10")},
			Peer: map[key.NodePublic]*ipnstate.PeerStatus{
				k1: {
					ID:           tailcfg.StableNodeID("node-1"),
					HostName:     "studio-pc-sl-server",
					Online:       true,
					Active:       true,
					Relay:        "hkg",
					TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.20")},
				},
			},
		},
		pingFn: func(ctx context.Context, ip netip.Addr, pingType tailcfg.PingType) (*ipnstate.PingResult, error) {
			select {
			case <-ctx.Done():
				return nil, ctx.Err()
			case <-time.After(20 * time.Millisecond):
				return &ipnstate.PingResult{IP: ip.String()}, nil
			}
		},
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	h.ctx = ctx
	h.cancel = cancel
	h.server = &mockBidirectionalNode{}
	h.lc = lc
	h.basePort = 47989

	var wg sync.WaitGroup
	for i := 0; i < 6; i++ {
		wg.Add(2)
		go func(id int) {
			defer wg.Done()
			h.handleCommand(Command{Type: "warmup", TargetIPs: []string{"100.64.0.20", "100.64.0.21"}})
		}(i)
		go func(id int) {
			defer wg.Done()
			h.handleCommand(Command{Type: "wait_direct", RequestID: "r-" + strconv.Itoa(id), TargetIP: "100.64.0.20", TimeoutMs: 200})
		}(i)
	}
	time.Sleep(15 * time.Millisecond)
	h.stop()
	wg.Wait()
}

func TestRefreshStatusIfChangedLifecycleAndHostingRace(t *testing.T) {
	t.Run("uses latest hostingEnabled after Status returns", func(t *testing.T) {
		var outBuf syncBuffer
		h := newHelper(newEmitterWithWriter(&outBuf))
		lc := &blockingStatusClient{
			entered: make(chan struct{}, 1),
			release: make(chan struct{}),
			status: &ipnstate.Status{
				BackendState: "Running",
				TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.10")},
				Self: &ipnstate.PeerStatus{
					HostName:     "macbook-sl-server",
					TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.10")},
				},
			},
		}

		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		h.ctx = ctx
		h.cancel = cancel
		h.server = &mockBidirectionalNode{}
		h.lc = lc
		h.basePort = 47989
		h.hostname = "macbook-sl-server"
		h.hostingEnabled = true

		var wg sync.WaitGroup
		wg.Add(1)
		go func() {
			defer wg.Done()
			h.refreshStatusIfChanged()
		}()

		<-lc.entered
		h.mu.Lock()
		h.hostingEnabled = false
		h.mu.Unlock()
		close(lc.release)
		wg.Wait()

		var sawStatus bool
		for _, ev := range outBuf.events(t) {
			if ev.Type == "status" {
				sawStatus = true
				if ev.HostingEnabled == nil || *ev.HostingEnabled {
					t.Fatalf("refreshStatusIfChanged emitted stale hostingEnabled=%v, want false", ev.HostingEnabled)
				}
			}
		}
		if !sawStatus {
			t.Fatalf("expected status event to be emitted")
		}
		h.stop()
	})

	t.Run("does not emit running event after stop", func(t *testing.T) {
		var outBuf syncBuffer
		h := newHelper(newEmitterWithWriter(&outBuf))
		lc := &blockingStatusClient{
			entered: make(chan struct{}, 1),
			release: make(chan struct{}),
			status: &ipnstate.Status{
				BackendState: "Running",
				TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.10")},
			},
		}

		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		h.ctx = ctx
		h.cancel = cancel
		h.server = &mockBidirectionalNode{}
		h.lc = lc
		h.basePort = 47989

		var wg sync.WaitGroup
		wg.Add(1)
		go func() {
			defer wg.Done()
			h.refreshStatusIfChanged()
		}()

		<-lc.entered
		h.stop()
		close(lc.release)
		wg.Wait()

		for _, ev := range outBuf.events(t) {
			if ev.Type == "status" && ev.Phase == "running" {
				t.Fatalf("refreshStatusIfChanged emitted spurious running event after stop: %+v", ev)
			}
		}
	})
}

func TestHelperWaitDirectBoundsConcurrency(t *testing.T) {
	var outBuf syncBuffer
	h := newHelper(newEmitterWithWriter(&outBuf))
	h.waitDirectInterval = 20 * time.Millisecond

	var curConcurrent atomic.Int32
	var maxConcurrent atomic.Int32
	k1 := key.NewNode().Public()
	lc := &mockStatusClient{
		status: &ipnstate.Status{
			BackendState: "Running",
			TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.10")},
			Peer: map[key.NodePublic]*ipnstate.PeerStatus{
				k1: {
					ID:           tailcfg.StableNodeID("node-1"),
					HostName:     "studio-pc-sl-server",
					Online:       true,
					Active:       true,
					Relay:        "hkg",
					TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.20")},
				},
			},
		},
		pingFn: func(ctx context.Context, ip netip.Addr, pingType tailcfg.PingType) (*ipnstate.PingResult, error) {
			cur := curConcurrent.Add(1)
			for {
				prev := maxConcurrent.Load()
				if cur <= prev || maxConcurrent.CompareAndSwap(prev, cur) {
					break
				}
			}
			select {
			case <-ctx.Done():
			case <-time.After(30 * time.Millisecond):
			}
			curConcurrent.Add(-1)
			return &ipnstate.PingResult{IP: ip.String()}, nil
		},
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	h.ctx = ctx
	h.cancel = cancel
	h.server = &mockBidirectionalNode{}
	h.lc = lc
	h.basePort = 47989

	const total = 16
	for i := 0; i < total; i++ {
		h.handleCommand(Command{
			Type:      "wait_direct",
			RequestID: "burst-" + strconv.Itoa(i),
			TargetIP:  "100.64.0.20",
			TimeoutMs: 60,
		})
	}

	waitForHelperCond(t, 2*time.Second, func() bool {
		count := 0
		for _, ev := range outBuf.events(t) {
			if ev.Type == "wait_direct_result" {
				count++
			}
		}
		return count == total
	}, "all 16 wait_direct_result events")

	if got := maxConcurrent.Load(); got > maxConcurrentWaitDirect {
		t.Fatalf("max concurrent wait_direct pings = %d, want <= %d", got, maxConcurrentWaitDirect)
	}
	h.stop()
}

func TestHelperFastStatusBurstMergesOverlappingTargets(t *testing.T) {
	var outBuf syncBuffer
	h := newHelper(newEmitterWithWriter(&outBuf))
	h.fastBurstDuration = 2 * time.Second
	h.fastBurstInterval = 20 * time.Millisecond

	var peerADirect atomic.Bool
	var peerBDirect atomic.Bool
	kA := key.NewNode().Public()
	kB := key.NewNode().Public()
	lc := &mockStatusClient{
		statusFn: func(ctx context.Context) (*ipnstate.Status, error) {
			addrA, addrB := "", ""
			if peerADirect.Load() {
				addrA = "203.0.113.10:41642"
			}
			if peerBDirect.Load() {
				addrB = "203.0.113.11:41642"
			}
			return &ipnstate.Status{
				BackendState: "Running",
				TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.10")},
				Peer: map[key.NodePublic]*ipnstate.PeerStatus{
					kA: {
						ID:           tailcfg.StableNodeID("peer-a"),
						HostName:     "a-sl-server",
						Online:       true,
						Active:       true,
						CurAddr:      addrA,
						Relay:        "hkg",
						TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.20")},
					},
					kB: {
						ID:           tailcfg.StableNodeID("peer-b"),
						HostName:     "b-sl-server",
						Online:       true,
						Active:       true,
						CurAddr:      addrB,
						Relay:        "hkg",
						TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.21")},
					},
				},
			}, nil
		},
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	h.ctx = ctx
	h.cancel = cancel
	h.server = &mockBidirectionalNode{}
	h.lc = lc
	h.basePort = 47989

	// Overlapping warmups for peer A and peer B must merge targets.
	h.triggerFastStatusBurst([]string{"100.64.0.20"}, false)
	h.triggerFastStatusBurst([]string{"100.64.0.21"}, false)

	// Upgrading only B must NOT stop the burst while A is still on relay.
	peerBDirect.Store(true)
	time.Sleep(80 * time.Millisecond)
	h.mu.Lock()
	stillRunning := h.burstCancel != nil
	h.mu.Unlock()
	if !stillRunning {
		t.Fatalf("expected merged fast burst to keep running while peer A is still relay")
	}

	// Upgrading A as well stops the burst early.
	peerADirect.Store(true)
	waitForHelperCond(t, time.Second, func() bool {
		h.mu.Lock()
		defer h.mu.Unlock()
		return h.burstCancel == nil
	}, "merged fast burst stopping early once both A and B are direct")

	h.stop()
}

func TestHelperPeerDiscoveryPropagatesBasePortAndUniqueID(t *testing.T) {
	discLn, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen mock discovery: %v", err)
	}
	defer discLn.Close()

	go func() {
		for {
			conn, err := discLn.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				buf := make([]byte, 256)
				_, _ = c.Read(buf)
				_, _ = io.WriteString(c, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{\"basePort\":48989,\"version\":1,\"uniqueId\":\"PEER-UID-XYZ\"}\n")
			}(conn)
		}
	}()

	var outBuf syncBuffer
	h := newHelper(newEmitterWithWriter(&outBuf))
	h.peerPortCooldown = 50 * time.Millisecond
	h.peerPortTimeout = time.Second

	kPeer := key.NewNode().Public()
	lc := &mockStatusClient{
		status: &ipnstate.Status{
			BackendState: "Running",
			TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.10")},
			Peer: map[key.NodePublic]*ipnstate.PeerStatus{
				kPeer: {
					ID:           tailcfg.StableNodeID("peer-1"),
					HostName:     "studio-pc-sl-server",
					Online:       true,
					Active:       true,
					CurAddr:      "203.0.113.5:41642",
					TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.25")},
				},
			},
		},
	}

	node := &mockBidirectionalNode{
		fakeDialer: fakeDialer{
			tcpPorts: map[string]string{
				"100.64.0.25:" + strconv.Itoa(DiscoveryPort): discLn.Addr().String(),
			},
		},
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	h.ctx = ctx
	h.cancel = cancel
	h.server = node
	h.lc = lc
	h.basePort = 47989

	h.handleCommand(Command{Type: "refresh_peers"})

	waitForHelperCond(t, 2*time.Second, func() bool {
		for _, ev := range outBuf.events(t) {
			if ev.Type != "peers" || ev.Peers == nil {
				continue
			}
			for _, p := range *ev.Peers {
				if p.IP == "100.64.0.25" && p.BasePort == 48989 && p.UniqueID == "PEER-UID-XYZ" {
					return true
				}
			}
		}
		return false
	}, "peers event with discovered basePort=48989 and uniqueId=PEER-UID-XYZ")

	h.stop()
}

func TestHelperPeerDiscoveryPreservesUniqueIDOnTransientEmptyAndClearsOnRefusal(t *testing.T) {
	discLn, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen mock discovery: %v", err)
	}
	discAddr := discLn.Addr().String()

	var respMu sync.Mutex
	currentBody := `{"basePort":48989,"version":1,"uniqueId":"PEER-UID-1"}`
	var probeCount atomic.Int32
	setBody := func(body string) {
		respMu.Lock()
		currentBody = body
		respMu.Unlock()
	}

	go func() {
		for {
			conn, err := discLn.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				buf := make([]byte, 256)
				_, _ = c.Read(buf)
				respMu.Lock()
				body := currentBody
				respMu.Unlock()
				probeCount.Add(1)
				_, _ = io.WriteString(c, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n"+body+"\n")
			}(conn)
		}
	}()
	defer discLn.Close()

	var outBuf syncBuffer
	h := newHelper(newEmitterWithWriter(&outBuf))
	h.peerPortCooldown = time.Millisecond
	h.peerPortTimeout = time.Second

	kPeer := key.NewNode().Public()
	lc := &mockStatusClient{
		status: &ipnstate.Status{
			BackendState: "Running",
			TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.10")},
			Peer: map[key.NodePublic]*ipnstate.PeerStatus{
				kPeer: {
					ID:           tailcfg.StableNodeID("peer-1"),
					HostName:     "studio-pc-sl-server",
					Online:       true,
					Active:       true,
					CurAddr:      "203.0.113.5:41642",
					TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.25")},
				},
			},
		},
	}

	node := &mockBidirectionalNode{
		fakeDialer: fakeDialer{
			tcpPorts: map[string]string{
				"100.64.0.25:" + strconv.Itoa(DiscoveryPort): discAddr,
			},
		},
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	h.ctx = ctx
	h.cancel = cancel
	h.server = node
	h.lc = lc
	h.basePort = 47989

	// 1. Initial discovery populates basePort=48989 and uniqueId=PEER-UID-1.
	h.handleCommand(Command{Type: "refresh_peers"})
	waitForHelperCond(t, 2*time.Second, func() bool {
		h.mu.Lock()
		defer h.mu.Unlock()
		info, ok := h.peerDiscovery["100.64.0.25"]
		return ok && info.BasePort == 48989 && info.UniqueID == "PEER-UID-1"
	}, "initial discovery cached")

	// 2. Transient empty uniqueId with same basePort MUST preserve PEER-UID-1.
	beforeTransient := probeCount.Load()
	setBody(`{"basePort":48989,"version":1}`)
	h.handleCommand(Command{Type: "refresh_peers"})
	waitForHelperCond(t, 2*time.Second, func() bool {
		return probeCount.Load() > beforeTransient
	}, "transient empty probe executed")
	// Give worker a moment to finish cache update after sending response.
	time.Sleep(40 * time.Millisecond)
	h.mu.Lock()
	afterTransient := h.peerDiscovery["100.64.0.25"]
	h.mu.Unlock()
	if afterTransient.BasePort != 48989 || afterTransient.UniqueID != "PEER-UID-1" {
		t.Fatalf("transient empty uniqueId overwrote cached info: got %+v, want BasePort=48989 UniqueID=PEER-UID-1", afterTransient)
	}

	// 3. New non-empty uniqueId replaces the cached uniqueId.
	setBody(`{"basePort":48989,"version":1,"uniqueId":"PEER-UID-2"}`)
	h.handleCommand(Command{Type: "refresh_peers"})
	waitForHelperCond(t, 2*time.Second, func() bool {
		h.mu.Lock()
		defer h.mu.Unlock()
		info, ok := h.peerDiscovery["100.64.0.25"]
		return ok && info.BasePort == 48989 && info.UniqueID == "PEER-UID-2"
	}, "new non-empty uniqueId replaced cache")

	// 4. Changed basePort with empty uniqueId clears stale uniqueId and updates basePort.
	setBody(`{"basePort":49989,"version":1}`)
	h.handleCommand(Command{Type: "refresh_peers"})
	waitForHelperCond(t, 2*time.Second, func() bool {
		h.mu.Lock()
		defer h.mu.Unlock()
		info, ok := h.peerDiscovery["100.64.0.25"]
		return ok && info.BasePort == 49989 && info.UniqueID == ""
	}, "changed basePort updated without carrying over stale uniqueId")

	// 5. Active refusal (closed discovery port) deletes cached entry.
	_ = discLn.Close()
	h.handleCommand(Command{Type: "refresh_peers"})
	waitForHelperCond(t, 2*time.Second, func() bool {
		h.mu.Lock()
		defer h.mu.Unlock()
		_, ok := h.peerDiscovery["100.64.0.25"]
		return !ok
	}, "active refusal cleared cached peerDiscovery entry")

	h.stop()
}

func TestNetnsDisabledForUserspaceHelper(t *testing.T) {
	nm := netmon.NewStatic()
	if lc := netns.Listener(t.Logf, nm); lc.Control != nil {
		t.Fatalf("expected netns to be disabled at package init (Listener.Control == nil), got non-nil Control")
	}
	d := &net.Dialer{}
	netns.FromDialer(t.Logf, nm, d)
	if d.ControlContext != nil {
		t.Fatalf("expected netns to be disabled at package init (Dialer.ControlContext == nil), got non-nil ControlContext")
	}
}
