package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/netip"
	"os"
	"os/signal"
	"strings"
	"sync"
	"syscall"
	"time"

	"tailscale.com/client/local"
	"tailscale.com/ipn"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/net/netns"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
)

func init() {
	// side-lantern-tsnet runs purely in userspace (gVisor netstack) with no kernel TUN or OS routes,
	// so netns interface binding (IP_BOUND_IF / IP_UNICAST_IF) is unnecessary and breaks TUN +
	// Fake-IP VPNs (e.g. Clash Verge TUN) where Fake-IPs only route via the VPN tunnel interface.
	netns.SetEnabled(false)
}

const (
	defaultWarmupCooldown     = 2 * time.Second
	defaultWarmupPingTimeout  = 3 * time.Second
	defaultFastBurstDuration  = 3 * time.Second
	defaultFastBurstInterval  = 400 * time.Millisecond
	defaultWaitDirectInterval  = 150 * time.Millisecond
	defaultPeerPortCooldown    = 15 * time.Second
	defaultPeerPortTimeout     = 1500 * time.Millisecond
	maxWaitDirectTimeoutMs     = 3000
	maxConcurrentWarmupPings   = 4
	maxConcurrentWaitDirect    = 8
	maxConcurrentPeerPortProbe = 4
)

type emitter struct {
	mu  sync.Mutex
	enc *json.Encoder
}

func newEmitter() *emitter {
	return newEmitterWithWriter(os.Stdout)
}

func newEmitterWithWriter(w io.Writer) *emitter {
	enc := json.NewEncoder(w)
	enc.SetEscapeHTML(false)
	return &emitter{enc: enc}
}

func (e *emitter) emit(ev Event) {
	e.mu.Lock()
	defer e.mu.Unlock()
	_ = e.enc.Encode(ev)
}

// tsnetNode abstracts *tsnet.Server for unit testing.
type tsnetNode interface {
	PacketListener
	Dialer
	Close() error
}

// statusClient abstracts *local.Client for unit testing.
type statusClient interface {
	Status(ctx context.Context) (*ipnstate.Status, error)
	Ping(ctx context.Context, ip netip.Addr, pingtype tailcfg.PingType) (*ipnstate.PingResult, error)
	StartLoginInteractive(ctx context.Context) error
	Logout(ctx context.Context) error
	WatchIPNBus(ctx context.Context, mask ipn.NotifyWatchOpt) (*local.IPNBusWatcher, error)
}

type helper struct {
	out *emitter

	warmupCooldown     time.Duration
	warmupPingTimeout  time.Duration
	fastBurstDuration  time.Duration
	fastBurstInterval  time.Duration
	waitDirectInterval time.Duration
	peerPortCooldown   time.Duration
	peerPortTimeout    time.Duration

	proxyMu sync.Mutex // Serializes inbound proxy.Start/Close with hosting state transitions; always lock before mu.

	mu                sync.Mutex
	ctx               context.Context
	cancel            context.CancelFunc
	server            tsnetNode
	lc                statusClient
	proxy             *PortProxy
	outbound          *OutboundProxy
	basePort          int
	wgPort            uint16
	hostname          string
	hostingEnabled    bool
	lastAuth          string
	lastStatusJSON    string
	lastPeersJSON     string
	peerDiscovery     map[string]PeerDiscoveryInfo
	peerPortLastProbe map[string]time.Time
	peerPortSem       chan struct{}
	warmupLastPing    map[string]time.Time
	warmupSem      chan struct{}
	waitDirectSem  chan struct{}
	burstCancel    context.CancelFunc
	burstTargets   map[string]struct{}
	burstGen       uint64
	watchWG        sync.WaitGroup
}

func newHelper(out *emitter) *helper {
	return &helper{
		out:            out,
		proxy:          &PortProxy{},
		outbound:       &OutboundProxy{},
		hostingEnabled: true,
	}
}

func (h *helper) emitError(err error) {
	if err == nil {
		return
	}
	h.out.emit(Event{Type: "error", Message: err.Error()})
}

func (h *helper) start(cmd Command) {
	h.stop()

	stateDir := strings.TrimSpace(cmd.StateDir)
	if stateDir == "" {
		h.emitError(errors.New("stateDir is required"))
		return
	}
	basePort := cmd.BasePort
	if basePort == 0 {
		basePort = DefaultBasePort
	}
	if _, err := AllowedPorts(basePort); err != nil {
		h.emitError(err)
		return
	}
	if err := os.MkdirAll(stateDir, 0o700); err != nil {
		h.emitError(fmt.Errorf("create state directory: %w", err))
		return
	}

	hostingEnabled := true
	if cmd.HostingEnabled != nil {
		hostingEnabled = *cmd.HostingEnabled
	}

	hostname := SanitizeHostname(cmd.Hostname)
	ctx, cancel := context.WithCancel(context.Background())
	wgPort := PickListenPortForSeed(DefaultWGPortStart, DefaultWGPortEnd, hostname)
	log.Printf("tsnet wireguard listen udp port=%d (preferred range %d-%d, hostname=%s)", wgPort, DefaultWGPortStart, DefaultWGPortEnd, hostname)

	netns.SetEnabled(false)
	srv := &tsnet.Server{
		Dir:       stateDir,
		Hostname:  hostname,
		Port:      wgPort,
		Ephemeral: false,
		UserLogf: func(format string, args ...any) {
			log.Printf(format, args...)
		},
		Logf: func(string, ...any) {},
	}

	h.mu.Lock()
	h.ctx = ctx
	h.cancel = cancel
	h.server = srv
	h.proxy = &PortProxy{}
	h.outbound = &OutboundProxy{}
	h.basePort = basePort
	h.wgPort = wgPort
	h.hostname = hostname
	h.hostingEnabled = hostingEnabled
	h.lastAuth = ""
	h.lastStatusJSON = ""
	h.lastPeersJSON = ""
	h.peerDiscovery = nil
	h.peerPortLastProbe = nil
	h.peerPortSem = nil
	h.warmupLastPing = nil
	h.warmupSem = nil
	h.waitDirectSem = nil
	h.burstCancel = nil
	h.burstTargets = nil
	h.burstGen = 0
	h.mu.Unlock()

	h.out.emit(Event{
		Type:           "status",
		Phase:          "starting",
		Hostname:       hostname,
		HostingEnabled: boolPtr(hostingEnabled),
		WGPort:         wgPort,
	})

	if err := srv.Start(); err != nil {
		h.emitError(fmt.Errorf("start tsnet server: %w", err))
		h.stop()
		return
	}

	lc, err := srv.LocalClient()
	if err != nil {
		h.emitError(fmt.Errorf("create local client: %w", err))
		h.stop()
		return
	}

	h.mu.Lock()
	if h.server != tsnetNode(srv) {
		h.mu.Unlock()
		return
	}
	h.lc = lc
	h.watchWG.Add(2)
	h.mu.Unlock()

	go h.watchLoop(ctx, lc)
	go h.pollLoop(ctx, lc)
	h.refreshStatus()
}

func (h *helper) watchLoop(ctx context.Context, lc statusClient) {
	defer h.watchWG.Done()
	for ctx.Err() == nil {
		watcher, err := lc.WatchIPNBus(ctx, ipn.NotifyInitialState|ipn.NotifyInitialStatus)
		if err != nil {
			if ctx.Err() != nil {
				return
			}
			time.Sleep(500 * time.Millisecond)
			continue
		}
		for {
			n, err := watcher.Next()
			if err != nil {
				_ = watcher.Close()
				break
			}
			if n.ErrMessage != nil && *n.ErrMessage != "" {
				h.emitError(errors.New(*n.ErrMessage))
			}
			if n.BrowseToURL != nil && *n.BrowseToURL != "" {
				h.emitAuthURL(*n.BrowseToURL, false)
			}
			if n.State != nil || n.LoginFinished != nil || n.BrowseToURL != nil {
				h.refreshStatus()
			}
		}
	}
}

func (h *helper) pollLoop(ctx context.Context, lc statusClient) {
	defer h.watchWG.Done()
	ticker := time.NewTicker(10 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			if lc != nil {
				h.refreshStatus()
			}
		}
	}
}

func (h *helper) emitAuthURL(url string, force bool) {
	if url == "" {
		return
	}
	h.mu.Lock()
	shouldEmit := force || url != h.lastAuth
	if shouldEmit {
		h.lastAuth = url
	}
	h.mu.Unlock()
	if shouldEmit {
		h.out.emit(Event{Type: "auth_url", URL: url})
	}
}

func (h *helper) login() {
	h.mu.Lock()
	ctx := h.ctx
	lc := h.lc
	h.lastAuth = ""
	h.mu.Unlock()

	if lc == nil || ctx == nil {
		h.emitError(errors.New("remote access service is not running"))
		return
	}

	reqCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	if err := lc.StartLoginInteractive(reqCtx); err != nil {
		h.emitError(fmt.Errorf("start login: %w", err))
		return
	}
	st, err := lc.Status(reqCtx)
	if err == nil && st != nil && st.AuthURL != "" {
		h.emitAuthURL(st.AuthURL, true)
	}
	h.refreshStatus()
}

func (h *helper) logout() {
	h.proxyMu.Lock()
	h.mu.Lock()
	ctx := h.ctx
	lc := h.lc
	proxy := h.proxy
	outbound := h.outbound
	hostingEnabled := h.hostingEnabled
	h.lastAuth = ""
	h.lastPeersJSON = ""
	h.peerDiscovery = nil
	h.peerPortLastProbe = nil
	h.mu.Unlock()

	if proxy != nil {
		_ = proxy.Close()
	}
	h.proxyMu.Unlock()

	if outbound != nil {
		wasActive := outbound.Active()
		_ = outbound.Close()
		if wasActive {
			h.out.emit(Event{Type: "target_cleared"})
		}
	}
	if lc == nil || ctx == nil {
		h.out.emit(Event{Type: "status", Phase: "stopped", HostingEnabled: boolPtr(hostingEnabled)})
		return
	}

	reqCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	if err := lc.Logout(reqCtx); err != nil {
		h.emitError(fmt.Errorf("logout: %w", err))
		return
	}
	emptyPeers := []PeerInfo{}
	h.out.emit(Event{Type: "peers", Peers: &emptyPeers})
	h.refreshStatus()
}

func (h *helper) setHosting(cmd Command) {
	enabledPtr := cmd.Enabled
	if enabledPtr == nil {
		enabledPtr = cmd.HostingEnabled
	}
	if enabledPtr == nil {
		h.emitError(errors.New("set_hosting requires enabled boolean"))
		return
	}
	if cmd.BasePort != 0 {
		if _, err := AllowedPorts(cmd.BasePort); err != nil {
			h.emitError(err)
			return
		}
	}

	h.proxyMu.Lock()
	h.mu.Lock()
	h.hostingEnabled = *enabledPtr
	if cmd.BasePort != 0 {
		h.basePort = cmd.BasePort
	}
	proxy := h.proxy
	hasClient := h.lc != nil && h.ctx != nil && h.server != nil
	hostingEnabled := h.hostingEnabled
	hostname := h.hostname
	h.mu.Unlock()

	if !hostingEnabled && proxy != nil {
		_ = proxy.Close()
	}
	h.proxyMu.Unlock()

	if hasClient {
		h.refreshStatus()
	} else {
		h.out.emit(Event{
			Type:           "status",
			Phase:          "stopped",
			Hostname:       hostname,
			HostingEnabled: boolPtr(hostingEnabled),
		})
	}
}

func (h *helper) refreshPeers(forceEmit bool) {
	h.mu.Lock()
	ctx := h.ctx
	lc := h.lc
	h.mu.Unlock()

	if lc == nil || ctx == nil {
		if forceEmit {
			empty := []PeerInfo{}
			h.out.emit(Event{Type: "peers", Peers: &empty})
		}
		return
	}

	reqCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	st, err := lc.Status(reqCtx)
	if err != nil || st == nil {
		if forceEmit && ctx.Err() == nil && err != nil {
			h.emitError(fmt.Errorf("query peers: %w", err))
		}
		return
	}

	h.emitPeersFromStatus(st, forceEmit)
}

func mergePeerDiscoveryInfo(prev PeerDiscoveryInfo, hasPrev bool, incoming PeerDiscoveryInfo) PeerDiscoveryInfo {
	if hasPrev && incoming.BasePort == prev.BasePort && incoming.UniqueID == "" && prev.UniqueID != "" {
		incoming.UniqueID = prev.UniqueID
	}
	return incoming
}

func (h *helper) applyPeerDiscoveryLocked(peers []PeerInfo) {
	if len(h.peerDiscovery) == 0 {
		return
	}
	for i := range peers {
		if info, ok := h.peerDiscovery[peers[i].IP]; ok {
			if info.BasePort > 0 {
				peers[i].BasePort = info.BasePort
			}
			if info.UniqueID != "" {
				peers[i].UniqueID = info.UniqueID
			}
		}
	}
}

func (h *helper) schedulePeerPortDiscovery(peers []PeerInfo, force bool) {
	cooldown := h.peerPortCooldown
	if cooldown <= 0 {
		cooldown = defaultPeerPortCooldown
	}
	timeout := h.peerPortTimeout
	if timeout <= 0 {
		timeout = defaultPeerPortTimeout
	}
	now := time.Now()

	h.mu.Lock()
	if h.ctx == nil || h.server == nil {
		h.mu.Unlock()
		return
	}
	if h.peerPortLastProbe == nil {
		h.peerPortLastProbe = make(map[string]time.Time)
	}
	var targets []string
	for _, peer := range peers {
		if !peer.Online || !peer.SideLanternHost || peer.IP == "" {
			continue
		}
		if !force {
			if last, ok := h.peerPortLastProbe[peer.IP]; ok && now.Sub(last) < cooldown {
				continue
			}
		}
		h.peerPortLastProbe[peer.IP] = now
		targets = append(targets, peer.IP)
	}
	if len(targets) == 0 {
		h.mu.Unlock()
		return
	}
	if h.peerPortSem == nil {
		h.peerPortSem = make(chan struct{}, maxConcurrentPeerPortProbe)
	}
	ctx := h.ctx
	srv := h.server
	sem := h.peerPortSem
	workers := len(targets)
	if workers > maxConcurrentPeerPortProbe {
		workers = maxConcurrentPeerPortProbe
	}
	h.watchWG.Add(workers)
	h.mu.Unlock()

	jobs := make(chan string, len(targets))
	for _, ip := range targets {
		jobs <- ip
	}
	close(jobs)

	for i := 0; i < workers; i++ {
		go func() {
			defer h.watchWG.Done()
			for ip := range jobs {
				select {
				case <-ctx.Done():
					return
				case sem <- struct{}{}:
				}
				if ctx.Err() != nil {
					<-sem
					return
				}
				info, err := QueryPeerDiscovery(ctx, srv, ip, timeout)
				<-sem
				if ctx.Err() != nil {
					return
				}
				if err != nil {
					if !isActiveDiscoveryRefusal(err) {
						continue
					}
					cleared := false
					h.mu.Lock()
					if h.ctx == ctx && h.server == srv && h.peerDiscovery != nil {
						if _, existed := h.peerDiscovery[ip]; existed {
							delete(h.peerDiscovery, ip)
							cleared = true
						}
					}
					h.mu.Unlock()
					if cleared {
						h.refreshPeers(false)
					}
					continue
				}
				changed := false
				h.mu.Lock()
				if h.ctx == ctx && h.server == srv {
					if h.peerDiscovery == nil {
						h.peerDiscovery = make(map[string]PeerDiscoveryInfo)
					}
					prev, existed := h.peerDiscovery[ip]
					merged := mergePeerDiscoveryInfo(prev, existed, info)
					if !existed || prev != merged {
						h.peerDiscovery[ip] = merged
						changed = true
					}
				}
				h.mu.Unlock()
				if changed {
					h.refreshPeers(false)
				}
			}
		}()
	}
}

func (h *helper) emitPeersFromStatus(st *ipnstate.Status, forceEmit bool) {
	peers := extractPeers(st)

	h.mu.Lock()
	h.applyPeerDiscoveryLocked(peers)
	encoded, _ := json.Marshal(peers)
	serialized := string(encoded)
	changed := serialized != h.lastPeersJSON
	if changed {
		h.lastPeersJSON = serialized
	}
	h.mu.Unlock()

	if forceEmit || changed {
		h.out.emit(Event{Type: "peers", Peers: &peers})
	}
	h.schedulePeerPortDiscovery(peers, forceEmit)
}

func (h *helper) probeHost(cmd Command) {
	requestID := strings.TrimSpace(cmd.RequestID)
	h.mu.Lock()
	ctx := h.ctx
	srv := h.server
	if ctx == nil || srv == nil {
		h.mu.Unlock()
		h.out.emit(Event{
			Type:      "probe_result",
			RequestID: requestID,
			OK:        boolPtr(false),
			Error:     "remote access service is not running",
		})
		return
	}
	h.watchWG.Add(1)
	h.mu.Unlock()

	basePort := cmd.BasePort
	if basePort == 0 {
		basePort = DefaultBasePort
	}
	timeout := time.Duration(cmd.TimeoutMs) * time.Millisecond

	go func() {
		defer h.watchWG.Done()
		err := ProbeTCP(ctx, srv, cmd.TargetIP, basePort, timeout)
		if err != nil {
			h.out.emit(Event{
				Type:      "probe_result",
				RequestID: requestID,
				OK:        boolPtr(false),
				Error:     err.Error(),
			})
			return
		}
		h.out.emit(Event{
			Type:      "probe_result",
			RequestID: requestID,
			OK:        boolPtr(true),
		})
	}()
}

func (h *helper) selectTarget(cmd Command) {
	h.mu.Lock()
	ctx := h.ctx
	srv := h.server
	outbound := h.outbound
	h.mu.Unlock()

	if ctx == nil || srv == nil || outbound == nil {
		h.emitError(errors.New("remote access service is not running"))
		return
	}
	basePort := cmd.BasePort
	if basePort == 0 {
		basePort = DefaultBasePort
	}
	localPorts, err := outbound.SelectTarget(ctx, srv, cmd.TargetIP, basePort)
	if err != nil {
		h.emitError(err)
		return
	}
	if strings.TrimSpace(cmd.RIKeyHex) != "" {
		if err := outbound.SetRTSPKeyHex(cmd.RIKeyHex); err != nil {
			h.emitError(err)
			return
		}
	}
	targetIP := strings.TrimSpace(cmd.TargetIP)
	h.out.emit(Event{
		Type:       "target_ready",
		TargetIP:   targetIP,
		BasePort:   basePort,
		LocalPorts: &localPorts,
	})
}

func (h *helper) setTargetRTSPKey(cmd Command) {
	h.mu.Lock()
	ctx := h.ctx
	srv := h.server
	outbound := h.outbound
	h.mu.Unlock()

	if ctx == nil || srv == nil || outbound == nil {
		h.emitError(errors.New("remote access service is not running"))
		return
	}
	if err := outbound.SetRTSPKeyHex(cmd.RIKeyHex); err != nil {
		h.emitError(err)
		return
	}
	h.out.emit(Event{Type: "target_key_ready"})
}

func (h *helper) clearTarget() {
	h.mu.Lock()
	outbound := h.outbound
	h.mu.Unlock()

	if outbound != nil {
		_ = outbound.Close()
	}
	h.out.emit(Event{Type: "target_cleared"})
}

func (h *helper) refreshStatus() {
	h.mu.Lock()
	ctx := h.ctx
	srv := h.server
	lc := h.lc
	hostingEnabled := h.hostingEnabled
	h.mu.Unlock()

	if lc == nil || ctx == nil || srv == nil {
		h.out.emit(Event{Type: "status", Phase: "stopped", HostingEnabled: boolPtr(hostingEnabled)})
		return
	}

	reqCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	st, err := lc.Status(reqCtx)
	if err != nil || st == nil {
		if ctx.Err() == nil && err != nil {
			h.emitError(fmt.Errorf("query status: %w", err))
		}
		return
	}

	h.proxyMu.Lock()
	h.mu.Lock()
	if h.ctx != ctx || h.server != srv || h.lc != lc {
		h.mu.Unlock()
		h.proxyMu.Unlock()
		return
	}
	proxy := h.proxy
	basePort := h.basePort
	wgPort := h.wgPort
	hostname := h.hostname
	hostingEnabled = h.hostingEnabled
	h.mu.Unlock()

	ev := statusToEvent(st, hostname, hostingEnabled)
	ev.WGPort = wgPort
	if ev.Phase == "running" && ev.IP != "" && hostingEnabled {
		if err := proxy.Start(ctx, srv, basePort, tailscaleBindIPs(st, ev.IP)); err != nil {
			h.emitError(err)
			ev.Phase = "error"
			ev.ConnectionMode = ""
			ev.DirectIPFamily = ""
			ev.Message = err.Error()
		}
	} else if proxy != nil {
		_ = proxy.Close()
	}
	h.proxyMu.Unlock()

	if st.AuthURL != "" && (ev.Phase == "needs_login" || ev.Phase == "needs_machine_auth") {
		h.emitAuthURL(st.AuthURL, false)
	}

	if encoded, err := json.Marshal(ev); err == nil {
		h.mu.Lock()
		h.lastStatusJSON = string(encoded)
		h.mu.Unlock()
	}
	h.out.emit(ev)

	if ev.Phase == "running" {
		h.emitPeersFromStatus(st, false)
	}
}

func (h *helper) refreshStatusIfChanged() (*ipnstate.Status, []PeerInfo) {
	h.mu.Lock()
	ctx := h.ctx
	lc := h.lc
	h.mu.Unlock()

	if lc == nil || ctx == nil {
		return nil, nil
	}

	reqCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	st, err := lc.Status(reqCtx)
	if err != nil || st == nil {
		return nil, nil
	}

	peers := extractPeers(st)

	// Re-check lifecycle and read current hosting/hostname fields after lc.Status() returns
	// so concurrent set_hosting or stop() calls can never be overwritten by a stale snapshot.
	h.mu.Lock()
	if h.ctx != ctx || h.lc != lc {
		h.mu.Unlock()
		return nil, nil
	}
	h.applyPeerDiscoveryLocked(peers)
	peersEncoded, _ := json.Marshal(peers)
	peersSerialized := string(peersEncoded)
	ev := statusToEvent(st, h.hostname, h.hostingEnabled)
	ev.WGPort = h.wgPort

	statusChanged := false
	if encoded, err := json.Marshal(ev); err == nil {
		serialized := string(encoded)
		if serialized != h.lastStatusJSON {
			h.lastStatusJSON = serialized
			statusChanged = true
		}
	}

	peersChanged := false
	if ev.Phase == "running" && peersSerialized != h.lastPeersJSON {
		h.lastPeersJSON = peersSerialized
		peersChanged = true
	}
	h.mu.Unlock()

	if statusChanged {
		h.out.emit(ev)
	}
	if peersChanged {
		h.out.emit(Event{Type: "peers", Peers: &peers})
	}
	return st, peers
}

func (h *helper) warmup(cmd Command) {
	rawIPs := cmd.TargetIPs
	if len(rawIPs) == 0 && strings.TrimSpace(cmd.TargetIP) != "" {
		rawIPs = []string{cmd.TargetIP}
	}
	addrs := parseUniqueIPs(rawIPs)
	if len(addrs) == 0 {
		return
	}

	cooldown := h.warmupCooldown
	if cooldown <= 0 {
		cooldown = defaultWarmupCooldown
	}
	pingTimeout := h.warmupPingTimeout
	if pingTimeout <= 0 {
		pingTimeout = defaultWarmupPingTimeout
	}

	now := time.Now()
	h.mu.Lock()
	if h.ctx == nil || h.lc == nil {
		h.mu.Unlock()
		return
	}
	if h.warmupLastPing == nil {
		h.warmupLastPing = make(map[string]time.Time)
	}
	var toPing []netip.Addr
	for _, addr := range addrs {
		key := addr.String()
		if last, ok := h.warmupLastPing[key]; ok && now.Sub(last) < cooldown {
			continue
		}
		h.warmupLastPing[key] = now
		toPing = append(toPing, addr)
	}
	ctx := h.ctx
	lc := h.lc
	if h.warmupSem == nil {
		h.warmupSem = make(chan struct{}, maxConcurrentWarmupPings)
	}
	sem := h.warmupSem
	workers := len(toPing)
	if workers > maxConcurrentWarmupPings {
		workers = maxConcurrentWarmupPings
	}
	if workers > 0 {
		h.watchWG.Add(workers)
	}
	h.mu.Unlock()

	if workers > 0 {
		jobs := make(chan netip.Addr, len(toPing))
		for _, addr := range toPing {
			jobs <- addr
		}
		close(jobs)

		for i := 0; i < workers; i++ {
			go func() {
				defer h.watchWG.Done()
				for addr := range jobs {
					select {
					case <-ctx.Done():
						return
					case sem <- struct{}{}:
					}
					if ctx.Err() != nil {
						<-sem
						return
					}
					pingCtx, cancel := context.WithTimeout(ctx, pingTimeout)
					// Use PingTSMP so endpoint.send() dispatches CallMeMaybe at t=0ms for cold NAT-to-NAT hole punching.
					res, err := lc.Ping(pingCtx, addr, tailcfg.PingTSMP)
					cancel()
					<-sem
					if err == nil && (res == nil || res.Err == "") && ctx.Err() == nil {
						h.refreshStatusIfChanged()
					}
				}
			}()
		}
	}

	h.triggerFastStatusBurst(addrsToStrings(addrs), len(toPing) == 0)
}

func (h *helper) triggerFastStatusBurst(targetIPs []string, onlyIfIdle bool) {
	duration := h.fastBurstDuration
	if duration <= 0 {
		duration = defaultFastBurstDuration
	}
	interval := h.fastBurstInterval
	if interval <= 0 {
		interval = defaultFastBurstInterval
	}

	h.mu.Lock()
	if h.ctx == nil || h.lc == nil {
		h.mu.Unlock()
		return
	}
	// Merge with any active burst's targets so overlapping warmups never drop earlier peers.
	if h.burstCancel == nil || h.burstTargets == nil {
		h.burstTargets = make(map[string]struct{}, len(targetIPs))
	}
	for _, raw := range targetIPs {
		if addr, err := netip.ParseAddr(strings.TrimSpace(raw)); err == nil && addr.IsValid() {
			h.burstTargets[addr.String()] = struct{}{}
		}
	}
	if onlyIfIdle && h.burstCancel != nil {
		h.mu.Unlock()
		return
	}
	if h.burstCancel != nil {
		h.burstCancel()
	}
	burstCtx, burstCancel := context.WithTimeout(h.ctx, duration)
	h.burstGen++
	gen := h.burstGen
	h.burstCancel = burstCancel
	h.watchWG.Add(1)
	h.mu.Unlock()

	go func() {
		defer h.watchWG.Done()
		defer func() {
			burstCancel()
			h.mu.Lock()
			if h.burstGen == gen {
				h.burstCancel = nil
				h.burstTargets = nil
			}
			h.mu.Unlock()
		}()

		ticker := time.NewTicker(interval)
		defer ticker.Stop()
		for {
			select {
			case <-burstCtx.Done():
				return
			case <-ticker.C:
				st, _ := h.refreshStatusIfChanged()
				if h.allBurstTargetsDirectInStatus(st) {
					return
				}
			}
		}
	}()
}

func (h *helper) allBurstTargetsDirectInStatus(st *ipnstate.Status) bool {
	if st == nil {
		return false
	}
	h.mu.Lock()
	if len(h.burstTargets) == 0 {
		h.mu.Unlock()
		return false
	}
	targets := make([]string, 0, len(h.burstTargets))
	for ip := range h.burstTargets {
		targets = append(targets, ip)
	}
	h.mu.Unlock()

	for _, ip := range targets {
		mode, _, _ := peerConnectionDetails(st, ip)
		if mode != "direct" {
			return false
		}
	}
	return true
}

func (h *helper) waitDirect(cmd Command) {
	requestID := strings.TrimSpace(cmd.RequestID)
	rawTargetIP := strings.TrimSpace(cmd.TargetIP)

	parsed, err := netip.ParseAddr(rawTargetIP)
	if err != nil || !parsed.IsValid() {
		h.out.emit(Event{
			Type:           "wait_direct_result",
			RequestID:      requestID,
			TargetIP:       rawTargetIP,
			ConnectionMode: "idle",
		})
		return
	}
	canonicalIP := parsed.String()

	timeoutMs := cmd.TimeoutMs
	if timeoutMs < 0 {
		timeoutMs = 0
	} else if timeoutMs > maxWaitDirectTimeoutMs {
		timeoutMs = maxWaitDirectTimeoutMs
	}

	h.mu.Lock()
	ctx := h.ctx
	lc := h.lc
	if ctx == nil || lc == nil {
		h.mu.Unlock()
		h.out.emit(Event{
			Type:           "wait_direct_result",
			RequestID:      requestID,
			TargetIP:       canonicalIP,
			ConnectionMode: "idle",
		})
		return
	}
	if h.waitDirectSem == nil {
		h.waitDirectSem = make(chan struct{}, maxConcurrentWaitDirect)
	}
	sem := h.waitDirectSem
	h.watchWG.Add(1)
	h.mu.Unlock()

	pollInterval := h.waitDirectInterval
	if pollInterval <= 0 {
		pollInterval = defaultWaitDirectInterval
	}

	go func() {
		defer h.watchWG.Done()

		emitResult := func(m, r, fam string) {
			h.out.emit(Event{
				Type:           "wait_direct_result",
				RequestID:      requestID,
				TargetIP:       canonicalIP,
				ConnectionMode: m,
				Relay:          r,
				DirectIPFamily: fam,
			})
		}

		waitCtx, cancel := context.WithTimeout(ctx, time.Duration(timeoutMs)*time.Millisecond)
		defer cancel()

		if timeoutMs > 0 {
			select {
			case sem <- struct{}{}:
				defer func() { <-sem }()
			case <-waitCtx.Done():
				st, _ := h.refreshStatusIfChanged()
				mode, relay, directFamily := peerConnectionDetails(st, canonicalIP)
				emitResult(mode, relay, directFamily)
				return
			}
		}

		st, _ := h.refreshStatusIfChanged()
		mode, relay, directFamily := peerConnectionDetails(st, canonicalIP)
		if mode == "direct" || timeoutMs == 0 {
			emitResult(mode, relay, directFamily)
			return
		}

		pingDone := make(chan struct{}, 1)
		h.mu.Lock()
		if h.ctx == ctx && h.lc == lc {
			h.watchWG.Add(1)
			h.mu.Unlock()
			go func() {
				defer h.watchWG.Done()
				// Use PingTSMP so endpoint.send() dispatches CallMeMaybe at t=0ms for cold NAT-to-NAT hole punching.
				_, _ = lc.Ping(waitCtx, parsed, tailcfg.PingTSMP)
				select {
				case pingDone <- struct{}{}:
				default:
				}
			}()
		} else {
			h.mu.Unlock()
		}

		ticker := time.NewTicker(pollInterval)
		defer ticker.Stop()

		for {
			select {
			case <-pingDone:
				st, _ = h.refreshStatusIfChanged()
				mode, relay, directFamily = peerConnectionDetails(st, canonicalIP)
				if mode == "direct" {
					emitResult(mode, relay, directFamily)
					return
				}
			case <-ticker.C:
				st, _ = h.refreshStatusIfChanged()
				mode, relay, directFamily = peerConnectionDetails(st, canonicalIP)
				if mode == "direct" {
					emitResult(mode, relay, directFamily)
					return
				}
			case <-waitCtx.Done():
				if ctx.Err() == nil {
					st, _ = h.refreshStatusIfChanged()
					mode, relay, directFamily = peerConnectionDetails(st, canonicalIP)
				}
				emitResult(mode, relay, directFamily)
				return
			}
		}
	}()
}

func peerConnectionDetails(st *ipnstate.Status, canonicalIP string) (mode, relay, directFamily string) {
	if st == nil || canonicalIP == "" {
		return "idle", "", ""
	}
	for _, peer := range st.Peer {
		if peer == nil {
			continue
		}
		matched := false
		for _, ip := range peer.TailscaleIPs {
			if ip.IsValid() && ip.String() == canonicalIP {
				matched = true
				break
			}
		}
		if !matched {
			continue
		}
		curAddr := strings.TrimSpace(peer.CurAddr)
		relayCode := strings.TrimSpace(peer.Relay)
		if peer.Active {
			if curAddr != "" {
				return "direct", "", DirectAddrIPFamily(curAddr)
			}
			if relayCode != "" {
				return "relay", relayCode, ""
			}
		}
		return "idle", "", ""
	}
	return "idle", "", ""
}

func parseUniqueIPs(raw []string) []netip.Addr {
	seen := make(map[string]struct{}, len(raw))
	out := make([]netip.Addr, 0, len(raw))
	for _, s := range raw {
		addr, err := netip.ParseAddr(strings.TrimSpace(s))
		if err != nil || !addr.IsValid() {
			continue
		}
		key := addr.String()
		if _, dup := seen[key]; dup {
			continue
		}
		seen[key] = struct{}{}
		out = append(out, addr)
	}
	return out
}

func addrsToStrings(addrs []netip.Addr) []string {
	out := make([]string, len(addrs))
	for i, a := range addrs {
		out[i] = a.String()
	}
	return out
}

func extractPeers(st *ipnstate.Status) []PeerInfo {
	peers := []PeerInfo{}
	if st == nil {
		return peers
	}
	for _, peer := range st.Peer {
		if peer == nil {
			continue
		}
		var ipStr string
		for _, ip := range peer.TailscaleIPs {
			if ip.IsValid() && ip.Is4() {
				ipStr = ip.String()
				break
			}
		}
		if ipStr == "" {
			for _, ip := range peer.TailscaleIPs {
				if ip.IsValid() && !ip.IsUnspecified() {
					ipStr = ip.String()
					break
				}
			}
		}
		if ipStr == "" {
			continue
		}

		connMode := ""
		directFamily := ""
		curAddr := strings.TrimSpace(peer.CurAddr)
		relay := strings.TrimSpace(peer.Relay)
		if peer.Active {
			if curAddr != "" {
				connMode = "direct"
				directFamily = DirectAddrIPFamily(curAddr)
			} else if relay != "" {
				connMode = "relay"
			}
		} else if relay != "" {
			connMode = "idle"
		}

		hostname := strings.TrimSpace(peer.HostName)
		dnsName := strings.TrimSuffix(strings.TrimSpace(peer.DNSName), ".")
		if hostname == "" && dnsName != "" {
			hostname = strings.Split(dnsName, ".")[0]
		}
		id := string(peer.ID)
		if id == "" {
			id = ipStr
		}
		peers = append(peers, PeerInfo{
			ID:              id,
			Hostname:        hostname,
			DNSName:         dnsName,
			IP:              ipStr,
			OS:              strings.TrimSpace(peer.OS),
			Online:          peer.Online,
			SideLanternHost: IsSideLanternHost(hostname),
			ConnectionMode:  connMode,
			DirectIPFamily:  directFamily,
			Relay:           relay,
		})
	}
	SortPeers(peers)
	return peers
}

func tailscaleBindIPs(st *ipnstate.Status, fallbackIP string) []string {
	var ips []string
	if st != nil {
		for _, ip := range st.TailscaleIPs {
			if ip.IsValid() && !ip.IsUnspecified() {
				ips = append(ips, ip.String())
			}
		}
		if st.Self != nil {
			for _, ip := range st.Self.TailscaleIPs {
				if ip.IsValid() && !ip.IsUnspecified() {
					ips = append(ips, ip.String())
				}
			}
		}
	}
	if len(ips) == 0 && fallbackIP != "" {
		ips = append(ips, fallbackIP)
	}
	return ips
}

func statusToEvent(st *ipnstate.Status, fallbackHostname string, hostingEnabled bool) Event {
	ev := Event{
		Type:           "status",
		Hostname:       fallbackHostname,
		HostingEnabled: boolPtr(hostingEnabled),
	}
	switch st.BackendState {
	case "Running":
		ev.Phase = "running"
	case "NeedsLogin":
		ev.Phase = "needs_login"
	case "NeedsMachineAuth":
		ev.Phase = "needs_machine_auth"
	case "Starting", "NoState":
		ev.Phase = "starting"
	default:
		ev.Phase = "stopped"
	}

	for _, ip := range st.TailscaleIPs {
		if ip.Is4() {
			ev.IP = ip.String()
			break
		}
	}
	if st.Self != nil {
		if st.Self.HostName != "" {
			ev.Hostname = st.Self.HostName
		}
		if st.Self.DNSName != "" {
			ev.DNSName = strings.TrimSuffix(st.Self.DNSName, ".")
		}
		if ev.IP == "" {
			for _, ip := range st.Self.TailscaleIPs {
				if ip.Is4() {
					ev.IP = ip.String()
					break
				}
			}
		}
	}

	if ev.Phase == "running" {
		hasDirect := false
		hasDirectIPv4 := false
		hasDirectIPv6 := false
		hasRelay := false
		for _, peer := range st.Peer {
			if peer == nil || !peer.Active {
				continue
			}
			if curAddr := strings.TrimSpace(peer.CurAddr); curAddr != "" {
				hasDirect = true
				switch DirectAddrIPFamily(curAddr) {
				case "ipv4":
					hasDirectIPv4 = true
				case "ipv6":
					hasDirectIPv6 = true
				}
			} else if strings.TrimSpace(peer.Relay) != "" {
				hasRelay = true
			}
		}
		switch {
		case hasDirect:
			ev.ConnectionMode = "direct"
			if hasDirectIPv6 {
				ev.DirectIPFamily = "ipv6"
			} else if hasDirectIPv4 {
				ev.DirectIPFamily = "ipv4"
			}
		case hasRelay:
			ev.ConnectionMode = "relay"
		default:
			ev.ConnectionMode = "idle"
		}
	}
	return ev
}

func (h *helper) stop() {
	h.proxyMu.Lock()
	h.mu.Lock()
	cancel := h.cancel
	burstCancel := h.burstCancel
	srv := h.server
	proxy := h.proxy
	outbound := h.outbound
	hostingEnabled := h.hostingEnabled
	h.ctx = nil
	h.cancel = nil
	h.burstCancel = nil
	h.burstTargets = nil
	h.warmupLastPing = nil
	h.server = nil
	h.lc = nil
	h.wgPort = 0
	h.lastAuth = ""
	h.lastStatusJSON = ""
	h.lastPeersJSON = ""
	h.peerDiscovery = nil
	h.peerPortLastProbe = nil
	h.mu.Unlock()

	if burstCancel != nil {
		burstCancel()
	}
	if cancel != nil {
		cancel()
	}
	if proxy != nil {
		_ = proxy.Close()
	}
	h.proxyMu.Unlock()

	if outbound != nil {
		_ = outbound.Close()
	}
	if srv != nil {
		_ = srv.Close()
	}
	h.watchWG.Wait()
	h.out.emit(Event{Type: "status", Phase: "stopped", HostingEnabled: boolPtr(hostingEnabled)})
}

func (h *helper) handleCommand(cmd Command) bool {
	cmdType := cmd.commandType()
	switch cmdType {
	case "start":
		h.start(cmd)
	case "set_hosting":
		h.setHosting(cmd)
	case "refresh_peers":
		h.refreshPeers(true)
	case "probe_host":
		h.probeHost(cmd)
	case "warmup":
		h.warmup(cmd)
	case "wait_direct":
		h.waitDirect(cmd)
	case "select_target":
		h.selectTarget(cmd)
	case "set_target_rtsp_key":
		h.setTargetRTSPKey(cmd)
	case "clear_target":
		h.clearTarget()
	case "login":
		h.login()
	case "logout":
		h.logout()
	case "status":
		h.refreshStatus()
	case "stop":
		h.stop()
		return true
	default:
		h.emitError(fmt.Errorf("unknown command %q", cmdType))
	}
	return false
}

func main() {
	log.SetOutput(os.Stderr)
	out := newEmitter()
	h := newHelper(out)

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	go func() {
		<-sigCh
		h.stop()
		os.Exit(0)
	}()

	scanner := bufio.NewScanner(os.Stdin)
	scanner.Buffer(make([]byte, 0, 16*1024), 1024*1024)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" {
			continue
		}
		var cmd Command
		if err := json.Unmarshal([]byte(line), &cmd); err != nil {
			h.emitError(fmt.Errorf("invalid command: %w", err))
			continue
		}
		if h.handleCommand(cmd) {
			return
		}
	}
	h.stop()
}
