package tsnetmobile

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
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
	// tsnet-mobile runs purely in userspace (gVisor netstack) with no kernel TUN or OS routes,
	// so netns interface binding (IP_BOUND_IF / IP_UNICAST_IF) is unnecessary and breaks TUN +
	// Fake-IP VPNs (e.g. Shadowrocket) where Fake-IPs only route via the VPN tunnel interface.
	netns.SetEnabled(false)
}

const (
	defaultProbeTimeout        = 3 * time.Second
	defaultResumeHealthTimeout = 3500 * time.Millisecond
	defaultResumeQuickProbe    = 800 * time.Millisecond
	defaultResumeStartTimeout  = 15 * time.Second
	defaultResumePollInterval  = 150 * time.Millisecond
	defaultWarmupCooldown      = 2 * time.Second
	defaultWarmupPingTimeout   = 3 * time.Second
	defaultFastBurstDuration   = 3 * time.Second
	defaultFastBurstInterval   = 400 * time.Millisecond
	defaultWaitDirectInterval  = 150 * time.Millisecond
	defaultPeerPortCooldown    = 15 * time.Second
	defaultPeerPortTimeout     = 1500 * time.Millisecond
	maxWaitDirectTimeoutMs     = 3000
	maxConcurrentWarmupPings   = 4
	maxConcurrentPeerPortProbe = 4
)

type ipnBusWatcher interface {
	Next() (ipn.Notify, error)
	Close() error
}

type tsnetBackend interface {
	Start() error
	Close() error
	Dial(ctx context.Context, network, address string) (net.Conn, error)
	Status(ctx context.Context) (*ipnstate.Status, error)
	Ping(ctx context.Context, ip netip.Addr, pingType tailcfg.PingType) (*ipnstate.PingResult, error)
	StartLoginInteractive(ctx context.Context) error
	Logout(ctx context.Context) error
	WatchIPNBus(ctx context.Context, mask ipn.NotifyWatchOpt) (ipnBusWatcher, error)
	KickNetwork()
}

type realTsnetBackend struct {
	srv *tsnet.Server
	lc  atomic.Pointer[local.Client]
}

func newRealTsnetBackend(stateDir, hostname string) tsnetBackend {
	netns.SetEnabled(false)
	ensureRuntimeEnv(stateDir)
	return &realTsnetBackend{
		srv: &tsnet.Server{
			Dir:       stateDir,
			Hostname:  hostname,
			Ephemeral: false,
			Logf:      func(string, ...any) {},
			UserLogf:  func(string, ...any) {},
		},
	}
}

func ensureRuntimeEnv(stateDir string) {
	if stateDir == "" {
		return
	}
	logsDir := filepath.Join(stateDir, "logs")
	cacheDir := filepath.Join(stateDir, "cache")
	_ = os.MkdirAll(logsDir, 0o700)
	_ = os.MkdirAll(cacheDir, 0o700)
	if os.Getenv("TS_LOGS_DIR") == "" {
		_ = os.Setenv("TS_LOGS_DIR", logsDir)
	}
	if os.Getenv("HOME") == "" {
		_ = os.Setenv("HOME", stateDir)
	}
	if os.Getenv("XDG_CONFIG_HOME") == "" {
		_ = os.Setenv("XDG_CONFIG_HOME", stateDir)
	}
	if os.Getenv("XDG_CACHE_HOME") == "" {
		_ = os.Setenv("XDG_CACHE_HOME", cacheDir)
	}
}

func (b *realTsnetBackend) Start() error {
	if err := b.srv.Start(); err != nil {
		return fmt.Errorf("start tsnet server: %w", err)
	}
	lc, err := b.srv.LocalClient()
	if err != nil {
		_ = b.srv.Close()
		return fmt.Errorf("create local client: %w", err)
	}
	b.lc.Store(lc)
	return nil
}

func (b *realTsnetBackend) Close() error {
	b.lc.Store(nil)
	if b.srv == nil {
		return nil
	}
	return b.srv.Close()
}

func (b *realTsnetBackend) Dial(ctx context.Context, network, address string) (net.Conn, error) {
	return b.srv.Dial(ctx, network, address)
}

func (b *realTsnetBackend) Status(ctx context.Context) (*ipnstate.Status, error) {
	lc := b.lc.Load()
	if lc == nil {
		return nil, errors.New("local client is not ready")
	}
	return lc.Status(ctx)
}

func (b *realTsnetBackend) Ping(ctx context.Context, ip netip.Addr, pingType tailcfg.PingType) (*ipnstate.PingResult, error) {
	lc := b.lc.Load()
	if lc == nil {
		return nil, errors.New("local client is not ready")
	}
	res, err := lc.Ping(ctx, ip, pingType)
	if err != nil {
		return nil, err
	}
	if res == nil {
		return nil, errors.New("ping returned nil result")
	}
	if res.Err != "" {
		return res, errors.New(res.Err)
	}
	return res, nil
}

func (b *realTsnetBackend) StartLoginInteractive(ctx context.Context) error {
	lc := b.lc.Load()
	if lc == nil {
		return errors.New("local client is not ready")
	}
	return lc.StartLoginInteractive(ctx)
}

func (b *realTsnetBackend) Logout(ctx context.Context) error {
	lc := b.lc.Load()
	if lc == nil {
		return errors.New("local client is not ready")
	}
	return lc.Logout(ctx)
}

func (b *realTsnetBackend) WatchIPNBus(ctx context.Context, mask ipn.NotifyWatchOpt) (ipnBusWatcher, error) {
	lc := b.lc.Load()
	if lc == nil {
		return nil, errors.New("local client is not ready")
	}
	return lc.WatchIPNBus(ctx, mask)
}

func (b *realTsnetBackend) KickNetwork() {
	if b.srv == nil {
		return
	}
	if sys := b.srv.Sys(); sys != nil {
		if nm, ok := sys.NetMon.GetOK(); ok && nm != nil {
			nm.InjectEvent()
		}
		if ms, ok := sys.MagicSock.GetOK(); ok && ms != nil {
			ms.SetNetworkUp(true)
			ms.Rebind()
			ms.ReSTUN("mobile-resume")
		}
	}
}

type resumeFlight struct {
	done chan struct{}
	err  error
}

// Client manages an embedded userspace Tailscale node and local GameStream loopback forwarder.
type Client struct {
	stateDir string
	hostname string
	listener EventListener

	backendFactory          func(stateDir, hostname string) tsnetBackend
	resumeHealthTimeout     time.Duration
	resumeQuickProbeTimeout time.Duration
	resumeStartTimeout      time.Duration
	resumePollInterval      time.Duration
	warmupCooldown          time.Duration
	warmupPingTimeout       time.Duration
	fastBurstDuration       time.Duration
	fastBurstInterval       time.Duration
	waitDirectInterval      time.Duration
	peerPortCooldown        time.Duration
	peerPortTimeout         time.Duration

	mu                sync.Mutex
	ctx               context.Context
	cancel            context.CancelFunc
	backend           tsnetBackend
	proxy             *LoopbackProxy
	state             State
	lastJSON          string
	lifecycleGen      uint64
	recovering        bool
	resumeFlight      *resumeFlight
	peerBasePorts     map[string]int
	peerPortLastProbe map[string]time.Time
	peerPortSem       chan struct{}
	warmupLastPing    map[string]time.Time
	warmupSem      chan struct{}
	burstCancel    context.CancelFunc
	burstTargets   map[string]struct{}
	burstGen       uint64
	watchWG        sync.WaitGroup
}

// NewClient creates a new embedded Tailscale mobile client storing state under stateDir.
func NewClient(stateDir string, hostname string, listener EventListener) (*Client, error) {
	cleanDir := strings.TrimSpace(stateDir)
	if cleanDir == "" {
		return nil, errors.New("stateDir is required")
	}
	cleanHost := SanitizeHostname(hostname)
	return &Client{
		stateDir:            cleanDir,
		hostname:            cleanHost,
		listener:            listener,
		backendFactory:      newRealTsnetBackend,
		resumeHealthTimeout: defaultResumeHealthTimeout,
		resumeStartTimeout:  defaultResumeStartTimeout,
		resumePollInterval:  defaultResumePollInterval,
		proxy:               &LoopbackProxy{},
		state: State{
			Phase:          "stopped",
			Hostname:       cleanHost,
			TargetBasePort: DefaultBasePort,
			Peers:          []Peer{},
		},
	}, nil
}

// Start launches the embedded tsnet node and begins watching Tailscale status and peers.
func (c *Client) Start() error {
	_ = c.Stop()

	if err := os.MkdirAll(c.stateDir, 0o700); err != nil {
		c.setError(fmt.Errorf("create state directory: %w", err))
		return err
	}

	ctx, cancel := context.WithCancel(context.Background())
	backend := c.newBackend()
	proxy := &LoopbackProxy{}

	c.mu.Lock()
	c.lifecycleGen++
	gen := c.lifecycleGen
	c.ctx = ctx
	c.cancel = cancel
	c.backend = backend
	c.proxy = proxy
	c.recovering = false
	c.peerBasePorts = nil
	c.peerPortLastProbe = nil
	c.warmupLastPing = nil
	c.burstCancel = nil
	c.burstTargets = nil
	c.burstGen = 0
	c.state = State{
		Phase:          "starting",
		Hostname:       c.hostname,
		TargetBasePort: DefaultBasePort,
		Peers:          []Peer{},
	}
	c.mu.Unlock()
	c.notifyIfChanged(true)

	if err := backend.Start(); err != nil {
		c.abortFailedStart(gen, cancel, backend, proxy)
		c.setError(err)
		return err
	}

	c.mu.Lock()
	if c.backend != backend || c.lifecycleGen != gen {
		c.mu.Unlock()
		cancel()
		_ = backend.Close()
		return nil
	}
	c.watchWG.Add(2)
	c.mu.Unlock()

	go c.watchLoop(ctx, backend)
	go c.pollLoop(ctx, backend)
	_ = c.refreshPeersInternal(false)
	return nil
}

func (c *Client) newBackend() tsnetBackend {
	if c.backendFactory != nil {
		return c.backendFactory(c.stateDir, c.hostname)
	}
	return newRealTsnetBackend(c.stateDir, c.hostname)
}

func (c *Client) abortFailedStart(gen uint64, cancel context.CancelFunc, backend tsnetBackend, proxy *LoopbackProxy) {
	c.mu.Lock()
	if c.lifecycleGen == gen && c.backend == backend {
		c.ctx = nil
		c.cancel = nil
		c.backend = nil
		c.proxy = &LoopbackProxy{}
	}
	c.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	if proxy != nil {
		_ = proxy.Close()
	}
	if backend != nil {
		_ = backend.Close()
	}
}

// Stop shuts down the loopback forwarder and embedded tsnet server.
func (c *Client) Stop() error {
	c.mu.Lock()
	c.lifecycleGen++
	c.recovering = false
	cancel := c.cancel
	burstCancel := c.burstCancel
	backend := c.backend
	proxy := c.proxy
	c.ctx = nil
	c.cancel = nil
	c.burstCancel = nil
	c.burstTargets = nil
	c.peerBasePorts = nil
	c.peerPortLastProbe = nil
	c.warmupLastPing = nil
	c.backend = nil
	c.proxy = &LoopbackProxy{}
	c.mu.Unlock()

	if burstCancel != nil {
		burstCancel()
	}
	if cancel != nil {
		cancel()
	}
	var errs []error
	if proxy != nil {
		if err := proxy.Close(); err != nil {
			errs = append(errs, err)
		}
	}
	if backend != nil {
		if err := backend.Close(); err != nil {
			errs = append(errs, err)
		}
	}
	c.watchWG.Wait()

	c.mu.Lock()
	c.state = State{
		Phase:          "stopped",
		Hostname:       c.hostname,
		TargetBasePort: DefaultBasePort,
		Peers:          []Peer{},
	}
	c.mu.Unlock()
	c.notifyIfChanged(false)
	return errors.Join(errs...)
}

// MarkStale marks the active loopback proxy as stale so the next SetTarget or Resume
// closes and recreates all 127.0.0.1 listeners (e.g. when entering background).
func (c *Client) MarkStale() {
	c.mu.Lock()
	proxy := c.proxy
	c.mu.Unlock()
	if proxy != nil {
		proxy.MarkStale()
	}
}

// Resume performs foreground/network-change self-healing:
// Step A: checks backend health and runs a quick disco probe before kicking the network so
// short background/foreground transitions preserve existing NAT pinholes and stay P2P in 0ms.
// Step B: if unhealthy or quick probe fails, kicks NetMon/MagicSock, rebuilds LoopbackProxy,
// verifies target reachability, and fires async disco warmup + fast status refresh burst.
// Step C: falls back to a full backend restart while preserving TargetIP and TargetBasePort.
func (c *Client) Resume() error {
	c.mu.Lock()
	if c.resumeFlight != nil {
		flight := c.resumeFlight
		c.mu.Unlock()
		<-flight.done
		return flight.err
	}
	if c.backend == nil && c.state.Phase != "error" {
		c.mu.Unlock()
		return errors.New("tailscale client is not started")
	}

	flight := &resumeFlight{done: make(chan struct{})}
	c.resumeFlight = flight
	startGen := c.lifecycleGen
	savedTargetIP := c.state.TargetIP
	savedBasePort := c.state.TargetBasePort
	if savedBasePort == 0 {
		savedBasePort = DefaultBasePort
	}
	ctx := c.ctx
	backend := c.backend
	proxy := c.proxy
	c.recovering = true
	c.state.Phase = "recovering"
	c.state.Error = ""
	c.mu.Unlock()

	c.notifyIfChanged(true)

	err := c.runResume(startGen, ctx, backend, proxy, savedTargetIP, savedBasePort)

	c.mu.Lock()
	flight.err = err
	if c.resumeFlight == flight {
		c.resumeFlight = nil
	}
	c.mu.Unlock()
	close(flight.done)
	return err
}

func (c *Client) isSuperseded(startGen uint64) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.lifecycleGen != startGen
}

func (c *Client) finishResumeWithError(startGen uint64, savedTargetIP string, savedBasePort int, err error) error {
	c.mu.Lock()
	if c.lifecycleGen != startGen {
		c.mu.Unlock()
		return errors.New("tailscale client stopped during resume")
	}
	c.recovering = false
	c.state.Phase = "error"
	c.state.Error = err.Error()
	c.state.TargetIP = savedTargetIP
	c.state.TargetBasePort = savedBasePort
	c.mu.Unlock()
	c.notifyIfChanged(true)
	return err
}

func (c *Client) runResume(
	startGen uint64,
	ctx context.Context,
	backend tsnetBackend,
	proxy *LoopbackProxy,
	savedTargetIP string,
	savedBasePort int,
) error {
	healthTimeout := c.resumeHealthTimeout
	if healthTimeout <= 0 {
		healthTimeout = defaultResumeHealthTimeout
	}
	quickTimeout := c.resumeQuickProbeTimeout
	if quickTimeout <= 0 {
		quickTimeout = defaultResumeQuickProbe
	}
	if quickTimeout > healthTimeout {
		quickTimeout = healthTimeout
	}

	// Step A: Smart Resume — check backend health and quick-probe BEFORE calling KickNetwork(),
	// so short background/foreground switches keep NAT pinholes intact for instant direct P2P.
	if ctx != nil && backend != nil && proxy != nil {
		reqCtx, cancel := context.WithTimeout(ctx, healthTimeout)
		st, stErr := backend.Status(reqCtx)
		cancel()

		if stErr == nil && st != nil && (st.BackendState == "NeedsLogin" || st.BackendState == "NeedsMachineAuth") {
			if c.isSuperseded(startGen) {
				return errors.New("tailscale client stopped during resume")
			}
			c.mu.Lock()
			c.recovering = false
			c.state.TargetIP = savedTargetIP
			c.state.TargetBasePort = savedBasePort
			c.mu.Unlock()
			c.applyStatus(st, ValidateAuthURL(st.AuthURL))
			return nil
		}

		existingHealthy := stErr == nil &&
			st != nil &&
			st.BackendState == "Running" &&
			(st.Self == nil || st.Self.Online)

		if existingHealthy {
			probedIP := ""
			if savedTargetIP != "" && !isPeerExplicitlyOffline(st, savedTargetIP) {
				probedIP = savedTargetIP
			} else {
				probedIP = pickOnlineProbePeer(st)
			}

			probeOK := false
			if probedIP != "" {
				probeOK = c.quickProbeDirect(ctx, backend, probedIP, quickTimeout)
			}

			if probeOK {
				// Always re-query Status AFTER probing so UI never receives a stale pre-probe relay snapshot,
				// and confirm the probed peer still has a direct endpoint in runtime status.
				freshCtx, freshCancel := context.WithTimeout(ctx, healthTimeout)
				freshSt, freshErr := backend.Status(freshCtx)
				freshCancel()
				if freshErr != nil || freshSt == nil || freshSt.BackendState != "Running" || (freshSt.Self != nil && !freshSt.Self.Online) {
					probeOK = false
				} else if !peerHasDirectAddr(freshSt, probedIP) {
					probeOK = false
				} else {
					st = freshSt
				}
			}

			if probeOK && savedTargetIP != "" && proxy.needsRebuild(backend, savedTargetIP, savedBasePort) {
				if err := proxy.RebuildTarget(ctx, backend, savedTargetIP, savedBasePort); err != nil {
					probeOK = false
				}
			}

			if probeOK {
				if c.isSuperseded(startGen) {
					return errors.New("tailscale client stopped during resume")
				}
				c.mu.Lock()
				c.recovering = false
				c.state.TargetIP = savedTargetIP
				c.state.TargetBasePort = savedBasePort
				c.mu.Unlock()
				c.applyStatus(st, ValidateAuthURL(st.AuthURL))
				c.triggerFastStatusBurst(resumeBurstTargets(st, savedTargetIP), false)
				return nil
			}
		}

		// Step B: Backend unhealthy or quick probe failed -> KickNetwork (Rebind + ReSTUN) + rebuild proxy.
		backend.KickNetwork()

		var lightErr error
		if savedTargetIP != "" {
			if err := proxy.RebuildTarget(ctx, backend, savedTargetIP, savedBasePort); err != nil {
				lightErr = fmt.Errorf("rebuild loopback proxy: %w", err)
			}
		}

		st = nil
		if lightErr == nil {
			reqCtx, cancel := context.WithTimeout(ctx, healthTimeout)
			var err error
			st, err = backend.Status(reqCtx)
			cancel()
			if err != nil {
				lightErr = fmt.Errorf("resume health status: %w", err)
			} else if st == nil {
				lightErr = errors.New("resume health status returned nil")
			} else if st.BackendState == "NeedsLogin" || st.BackendState == "NeedsMachineAuth" {
				if c.isSuperseded(startGen) {
					return errors.New("tailscale client stopped during resume")
				}
				c.mu.Lock()
				c.recovering = false
				c.state.TargetIP = savedTargetIP
				c.state.TargetBasePort = savedBasePort
				c.mu.Unlock()
				c.applyStatus(st, ValidateAuthURL(st.AuthURL))
				return nil
			} else if st.BackendState != "Running" {
				lightErr = fmt.Errorf("tailscale backend state %q is not running", st.BackendState)
			} else if st.Self != nil && !st.Self.Online {
				lightErr = errors.New("local tailscale node is offline")
			}
		}

		if lightErr == nil && savedTargetIP != "" && !isPeerExplicitlyOffline(st, savedTargetIP) {
			if err := probeTargetTCP(ctx, backend, savedTargetIP, savedBasePort, healthTimeout); err != nil {
				lightErr = fmt.Errorf("resume target probe: %w", err)
			}
		}

		if lightErr == nil {
			// Always re-query Status AFTER probing so UI never receives a stale pre-probe relay snapshot.
			freshCtx, freshCancel := context.WithTimeout(ctx, healthTimeout)
			freshSt, freshErr := backend.Status(freshCtx)
			freshCancel()
			if freshErr == nil && freshSt != nil {
				st = freshSt
			}
			if c.isSuperseded(startGen) {
				return errors.New("tailscale client stopped during resume")
			}
			c.mu.Lock()
			c.recovering = false
			c.state.TargetIP = savedTargetIP
			c.state.TargetBasePort = savedBasePort
			c.mu.Unlock()
			c.applyStatus(st, ValidateAuthURL(st.AuthURL))
			targets := resumeBurstTargets(st, savedTargetIP)
			c.warmupAddrs(parseUniqueIPs(targets), true)
			c.triggerFastStatusBurst(targets, false)
			return nil
		}
	}

	// Step C: Fallback full restart (Stop runtime -> Start runtime -> SetTarget).
	if c.isSuperseded(startGen) {
		return errors.New("tailscale client stopped during resume")
	}

	c.stopRuntimeForResume(startGen)

	if c.isSuperseded(startGen) {
		return errors.New("tailscale client stopped during resume")
	}

	if err := os.MkdirAll(c.stateDir, 0o700); err != nil {
		return c.finishResumeWithError(startGen, savedTargetIP, savedBasePort, fmt.Errorf("create state directory: %w", err))
	}

	newCtx, newCancel := context.WithCancel(context.Background())
	newBackend := c.newBackend()
	newProxy := &LoopbackProxy{}

	c.mu.Lock()
	if c.lifecycleGen != startGen {
		c.mu.Unlock()
		newCancel()
		return errors.New("tailscale client stopped during resume")
	}
	c.ctx = newCtx
	c.cancel = newCancel
	c.backend = newBackend
	c.proxy = newProxy
	c.warmupLastPing = nil
	c.burstCancel = nil
	c.burstTargets = nil
	c.mu.Unlock()

	if err := newBackend.Start(); err != nil {
		c.abortFailedStart(startGen, newCancel, newBackend, newProxy)
		return c.finishResumeWithError(startGen, savedTargetIP, savedBasePort, err)
	}

	c.mu.Lock()
	if c.lifecycleGen != startGen || c.backend != newBackend {
		c.mu.Unlock()
		newCancel()
		_ = newProxy.Close()
		_ = newBackend.Close()
		return errors.New("tailscale client stopped during resume")
	}
	c.watchWG.Add(2)
	c.mu.Unlock()

	go c.watchLoop(newCtx, newBackend)
	go c.pollLoop(newCtx, newBackend)

	st, err := c.waitForReadyStatus(newCtx, newBackend, c.resumeStartTimeout)
	if err != nil {
		return c.finishResumeWithError(startGen, savedTargetIP, savedBasePort, err)
	}

	if c.isSuperseded(startGen) {
		return errors.New("tailscale client stopped during resume")
	}

	if st.BackendState == "NeedsLogin" || st.BackendState == "NeedsMachineAuth" {
		c.mu.Lock()
		c.recovering = false
		c.state.TargetIP = savedTargetIP
		c.state.TargetBasePort = savedBasePort
		c.mu.Unlock()
		c.applyStatus(st, ValidateAuthURL(st.AuthURL))
		return nil
	}

	if savedTargetIP != "" {
		if err := newProxy.RebuildTarget(newCtx, newBackend, savedTargetIP, savedBasePort); err != nil {
			return c.finishResumeWithError(startGen, savedTargetIP, savedBasePort, fmt.Errorf("restore target after restart: %w", err))
		}
	}

	freshCtx, freshCancel := context.WithTimeout(newCtx, healthTimeout)
	if freshSt, freshErr := newBackend.Status(freshCtx); freshErr == nil && freshSt != nil {
		st = freshSt
	}
	freshCancel()

	if c.isSuperseded(startGen) {
		return errors.New("tailscale client stopped during resume")
	}

	c.mu.Lock()
	c.recovering = false
	c.state.TargetIP = savedTargetIP
	c.state.TargetBasePort = savedBasePort
	c.mu.Unlock()
	c.applyStatus(st, ValidateAuthURL(st.AuthURL))
	targets := resumeBurstTargets(st, savedTargetIP)
	c.warmupAddrs(parseUniqueIPs(targets), true)
	c.triggerFastStatusBurst(targets, false)
	return nil
}

func (c *Client) quickProbeDirect(ctx context.Context, backend tsnetBackend, peerIP string, timeout time.Duration) bool {
	addr, err := netip.ParseAddr(strings.TrimSpace(peerIP))
	if err != nil || !addr.IsValid() {
		return false
	}
	probeCtx, cancel := context.WithTimeout(ctx, timeout)
	res, err := backend.Ping(probeCtx, addr, tailcfg.PingDisco)
	cancel()
	return err == nil && isDirectPingResult(res)
}

func isDirectPingResult(res *ipnstate.PingResult) bool {
	if res == nil || res.Err != "" {
		return false
	}
	return strings.TrimSpace(res.Endpoint) != "" &&
		res.DERPRegionID == 0 &&
		strings.TrimSpace(res.PeerRelay) == ""
}

func peerHasDirectAddr(st *ipnstate.Status, peerIP string) bool {
	if st == nil || peerIP == "" {
		return false
	}
	for _, p := range st.Peer {
		if p == nil {
			continue
		}
		for _, ip := range p.TailscaleIPs {
			if ip.IsValid() && ip.String() == peerIP {
				return strings.TrimSpace(p.CurAddr) != ""
			}
		}
	}
	return false
}

func pickOnlineProbePeer(st *ipnstate.Status) string {
	if st == nil {
		return ""
	}
	var slPeers []string
	var otherPeers []string
	for _, p := range st.Peer {
		if p == nil || !p.Online {
			continue
		}
		var peerIP string
		for _, ip := range p.TailscaleIPs {
			if ip.Is4() {
				peerIP = ip.String()
				break
			}
		}
		if peerIP == "" {
			continue
		}
		if IsSideLanternHostname(p.HostName) {
			slPeers = append(slPeers, peerIP)
		} else {
			otherPeers = append(otherPeers, peerIP)
		}
	}
	if len(slPeers) > 0 {
		sort.Strings(slPeers)
		return slPeers[0]
	}
	if len(otherPeers) > 0 {
		sort.Strings(otherPeers)
		return otherPeers[0]
	}
	return ""
}

func resumeBurstTargets(st *ipnstate.Status, savedTargetIP string) []string {
	if savedTargetIP != "" {
		if isPeerExplicitlyOffline(st, savedTargetIP) {
			return nil
		}
		return []string{savedTargetIP}
	}
	if st == nil {
		return nil
	}
	var targets []string
	for _, p := range st.Peer {
		if p == nil || !p.Online || !IsSideLanternHostname(p.HostName) {
			continue
		}
		for _, ip := range p.TailscaleIPs {
			if ip.Is4() {
				targets = append(targets, ip.String())
				break
			}
		}
	}
	sort.Strings(targets)
	return targets
}

func (c *Client) stopRuntimeForResume(startGen uint64) {
	c.mu.Lock()
	if c.lifecycleGen != startGen {
		c.mu.Unlock()
		return
	}
	cancel := c.cancel
	burstCancel := c.burstCancel
	backend := c.backend
	proxy := c.proxy
	c.ctx = nil
	c.cancel = nil
	c.burstCancel = nil
	c.burstTargets = nil
	c.peerBasePorts = nil
	c.peerPortLastProbe = nil
	c.warmupLastPing = nil
	c.backend = nil
	c.proxy = &LoopbackProxy{}
	c.mu.Unlock()

	if burstCancel != nil {
		burstCancel()
	}
	if cancel != nil {
		cancel()
	}
	if proxy != nil {
		_ = proxy.Close()
	}
	if backend != nil {
		_ = backend.Close()
	}
	c.watchWG.Wait()
}

func isPeerExplicitlyOffline(st *ipnstate.Status, targetIP string) bool {
	if st == nil || targetIP == "" {
		return false
	}
	for _, p := range st.Peer {
		if p == nil {
			continue
		}
		for _, ip := range p.TailscaleIPs {
			if ip.Is4() && ip.String() == targetIP {
				return !p.Online
			}
		}
	}
	return false
}

func (c *Client) waitForReadyStatus(ctx context.Context, backend tsnetBackend, timeout time.Duration) (*ipnstate.Status, error) {
	if timeout <= 0 {
		timeout = defaultResumeStartTimeout
	}
	pollInterval := c.resumePollInterval
	if pollInterval <= 0 {
		pollInterval = defaultResumePollInterval
	}
	healthTimeout := c.resumeHealthTimeout
	if healthTimeout <= 0 {
		healthTimeout = defaultResumeHealthTimeout
	}

	deadline := time.Now().Add(timeout)
	var lastErr error
	for {
		remaining := time.Until(deadline)
		if remaining <= 0 {
			if lastErr != nil {
				return nil, fmt.Errorf("wait for tailscale running: %w", lastErr)
			}
			return nil, errors.New("timed out waiting for tailscale to reach Running state")
		}
		perCall := remaining
		if perCall > healthTimeout {
			perCall = healthTimeout
		}
		reqCtx, cancel := context.WithTimeout(ctx, perCall)
		st, err := backend.Status(reqCtx)
		cancel()
		if err == nil && st != nil {
			switch st.BackendState {
			case "Running", "NeedsLogin", "NeedsMachineAuth":
				return st, nil
			default:
				lastErr = fmt.Errorf("backend state %q", st.BackendState)
			}
		} else if err != nil {
			lastErr = err
		}

		wait := pollInterval
		if rem := time.Until(deadline); rem < wait {
			wait = rem
		}
		if wait <= 0 {
			continue
		}
		timer := time.NewTimer(wait)
		select {
		case <-ctx.Done():
			timer.Stop()
			return nil, ctx.Err()
		case <-timer.C:
		}
	}
}

// ProbeHost performs a direct TCP reachability probe over tsnet to targetIP:basePort
// without touching or disrupting the active 127.0.0.1 loopback forwarder.
func (c *Client) ProbeHost(targetIP string, basePort int, timeoutMs int) error {
	cleanIP := strings.TrimSpace(targetIP)
	parsed, err := netip.ParseAddr(cleanIP)
	if err != nil || !parsed.IsValid() || !parsed.Is4() {
		return fmt.Errorf("invalid target IPv4 address %q", targetIP)
	}
	if basePort == 0 {
		basePort = DefaultBasePort
	}
	if _, err := AllowedPorts(basePort); err != nil {
		return err
	}
	timeout := defaultProbeTimeout
	if timeoutMs > 0 {
		timeout = time.Duration(timeoutMs) * time.Millisecond
	}

	c.mu.Lock()
	ctx := c.ctx
	backend := c.backend
	c.mu.Unlock()

	if ctx == nil || backend == nil {
		return errors.New("tailscale client is not started")
	}
	return probeTargetTCP(ctx, backend, parsed.String(), basePort, timeout)
}

func probeTargetTCP(ctx context.Context, dialer Dialer, targetIP string, basePort int, timeout time.Duration) error {
	if timeout <= 0 {
		timeout = defaultProbeTimeout
	}
	dialCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	addr := net.JoinHostPort(targetIP, strconv.Itoa(basePort))
	conn, err := dialer.Dial(dialCtx, "tcp4", addr)
	if err != nil {
		return fmt.Errorf("probe %s: %w", addr, err)
	}
	_ = conn.Close()
	return nil
}

// Login triggers an interactive Tailscale login and publishes the validated authUrl in state.
func (c *Client) Login() error {
	c.mu.Lock()
	ctx := c.ctx
	backend := c.backend
	c.mu.Unlock()

	if backend == nil || ctx == nil {
		return errors.New("tailscale client is not started")
	}

	reqCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	if err := backend.StartLoginInteractive(reqCtx); err != nil {
		c.setError(fmt.Errorf("start login: %w", err))
		return err
	}
	if st, err := backend.Status(reqCtx); err == nil && st != nil {
		c.applyStatus(st, ValidateAuthURL(st.AuthURL))
	}
	return nil
}

// Logout signs out of Tailscale and stops any active loopback forwarding.
func (c *Client) Logout() error {
	c.mu.Lock()
	ctx := c.ctx
	backend := c.backend
	proxy := c.proxy
	c.mu.Unlock()

	if proxy != nil {
		_ = proxy.Close()
	}
	if backend == nil || ctx == nil {
		return nil
	}

	reqCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	if err := backend.Logout(reqCtx); err != nil {
		c.setError(fmt.Errorf("logout: %w", err))
		return err
	}

	c.mu.Lock()
	c.state.TargetIP = ""
	c.state.TargetBasePort = DefaultBasePort
	c.state.ConnectionMode = ""
	c.state.DirectIPFamily = ""
	c.state.Relay = ""
	c.state.AuthURL = ""
	c.state.Peers = []Peer{}
	c.peerBasePorts = nil
	c.peerPortLastProbe = nil
	c.mu.Unlock()
	_ = c.refreshPeersInternal(false)
	return nil
}

// RefreshPeers queries the current Tailscale status and online peers, emitting updated state JSON.
func (c *Client) RefreshPeers() error {
	return c.refreshPeersInternal(true)
}

func (c *Client) refreshPeersInternal(forcePortDiscovery bool) error {
	c.mu.Lock()
	ctx := c.ctx
	backend := c.backend
	c.mu.Unlock()

	if backend == nil || ctx == nil {
		return errors.New("tailscale client is not started")
	}

	reqCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	st, err := backend.Status(reqCtx)
	if err != nil {
		if ctx.Err() == nil && !c.isRecovering() {
			c.setError(fmt.Errorf("query status: %w", err))
		}
		return err
	}
	if st != nil {
		c.applyStatusWithDiscovery(st, ValidateAuthURL(st.AuthURL), forcePortDiscovery)
	}
	return nil
}

func (c *Client) isRecovering() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.recovering
}

// GetStateJSON returns the latest serialized State JSON snapshot.
func (c *Client) GetStateJSON() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.state.MarshalJSONString()
}

// SetTarget starts or retargets the 127.0.0.1 loopback forwarder to targetIP.
// Passing an empty targetIP stops forwarding without stopping Tailscale.
func (c *Client) SetTarget(targetIP string, basePort int) error {
	c.mu.Lock()
	ctx := c.ctx
	backend := c.backend
	proxy := c.proxy
	c.mu.Unlock()

	if basePort == 0 {
		basePort = DefaultBasePort
	}
	cleanIP := strings.TrimSpace(targetIP)
	if cleanIP == "" {
		if proxy != nil {
			_ = proxy.Close()
		}
		c.mu.Lock()
		c.state.TargetIP = ""
		c.state.TargetBasePort = basePort
		c.state.ConnectionMode = ""
		c.state.DirectIPFamily = ""
		c.state.Relay = ""
		c.mu.Unlock()
		c.notifyIfChanged(false)
		return nil
	}

	parsed, err := netip.ParseAddr(cleanIP)
	if err != nil || !parsed.IsValid() || !parsed.Is4() {
		return fmt.Errorf("invalid target IPv4 address %q", targetIP)
	}
	canonicalIP := parsed.String()

	if ctx == nil || backend == nil || proxy == nil {
		return errors.New("tailscale client is not started")
	}
	if err := proxy.SetTarget(ctx, backend, canonicalIP, basePort); err != nil {
		return err
	}

	c.mu.Lock()
	c.state.TargetIP = canonicalIP
	c.state.TargetBasePort = basePort
	applyTargetConnectionMode(&c.state)
	c.mu.Unlock()
	c.notifyIfChanged(false)
	c.triggerFastStatusBurst([]string{canonicalIP}, false)
	return nil
}

// WarmupPeers parses comma-separated Tailscale IPs (whitespace trimmed, invalid entries ignored),
// fires bounded async disco pings (throttled per IP within 2s, 3s timeout), and starts a fast
// status refresh burst so direct P2P upgrades appear in UI without waiting for the 10s poll loop.
// Non-blocking.
func (c *Client) WarmupPeers(ipsCSV string) {
	addrs := parseUniqueIPs(strings.Split(ipsCSV, ","))
	if len(addrs) == 0 {
		return
	}
	pinged := c.warmupAddrs(addrs, false)
	c.triggerFastStatusBurst(addrsToStrings(addrs), pinged == 0)
}

// WaitForDirect waits up to timeoutMs (clamped to [0, 3000]) for targetIP to reach "direct" P2P mode.
// Intended for a background stream-launch thread (never the main UI thread).
// Returns the peer's current connection mode ("direct", "relay", or "idle").
func (c *Client) WaitForDirect(targetIP string, timeoutMs int) string {
	parsed, err := netip.ParseAddr(strings.TrimSpace(targetIP))
	if err != nil || !parsed.IsValid() {
		return "idle"
	}
	canonicalIP := parsed.String()

	if timeoutMs < 0 {
		timeoutMs = 0
	} else if timeoutMs > maxWaitDirectTimeoutMs {
		timeoutMs = maxWaitDirectTimeoutMs
	}

	c.mu.Lock()
	ctx := c.ctx
	backend := c.backend
	c.mu.Unlock()

	if ctx == nil || backend == nil {
		return "idle"
	}
	// Refresh once before trusting cached peer state so a recent downgrade to relay
	// never bypasses pre-launch relay protection.
	_ = c.refreshPeersInternal(false)
	if curMode := c.peerMode(canonicalIP); curMode == "direct" || timeoutMs == 0 {
		return curMode
	}

	pollInterval := c.waitDirectInterval
	if pollInterval <= 0 {
		pollInterval = defaultWaitDirectInterval
	}

	waitCtx, cancel := context.WithTimeout(ctx, time.Duration(timeoutMs)*time.Millisecond)
	defer cancel()

	pingDone := make(chan struct{}, 1)
	c.mu.Lock()
	if c.ctx != ctx || c.backend != backend {
		c.mu.Unlock()
		return "idle"
	}
	c.watchWG.Add(1)
	c.mu.Unlock()

	go func() {
		defer c.watchWG.Done()
		// Use PingTSMP so endpoint.send() dispatches CallMeMaybe at t=0ms for cold NAT-to-NAT hole punching.
		_, _ = backend.Ping(waitCtx, parsed, tailcfg.PingTSMP)
		select {
		case pingDone <- struct{}{}:
		default:
		}
	}()

	ticker := time.NewTicker(pollInterval)
	defer ticker.Stop()

	checkDirect := func() (string, bool) {
		_ = c.refreshPeersInternal(false)
		mode := c.peerMode(canonicalIP)
		return mode, mode == "direct"
	}

	for {
		select {
		case <-pingDone:
			if mode, ok := checkDirect(); ok {
				return mode
			}
		case <-ticker.C:
			if mode, ok := checkDirect(); ok {
				return mode
			}
		case <-waitCtx.Done():
			if ctx.Err() == nil {
				_ = c.refreshPeersInternal(false)
			}
			return c.peerMode(canonicalIP)
		}
	}
}

func (c *Client) warmupAddrs(addrs []netip.Addr, bypassThrottle bool) int {
	if len(addrs) == 0 {
		return 0
	}
	cooldown := c.warmupCooldown
	if cooldown <= 0 {
		cooldown = defaultWarmupCooldown
	}
	pingTimeout := c.warmupPingTimeout
	if pingTimeout <= 0 {
		pingTimeout = defaultWarmupPingTimeout
	}

	now := time.Now()
	c.mu.Lock()
	if c.ctx == nil || c.backend == nil {
		c.mu.Unlock()
		return 0
	}
	if c.warmupLastPing == nil {
		c.warmupLastPing = make(map[string]time.Time)
	}
	var toPing []netip.Addr
	for _, addr := range addrs {
		key := addr.String()
		if !bypassThrottle {
			if last, ok := c.warmupLastPing[key]; ok && now.Sub(last) < cooldown {
				continue
			}
		}
		c.warmupLastPing[key] = now
		toPing = append(toPing, addr)
	}
	if len(toPing) == 0 {
		c.mu.Unlock()
		return 0
	}
	ctx := c.ctx
	backend := c.backend
	if c.warmupSem == nil {
		c.warmupSem = make(chan struct{}, maxConcurrentWarmupPings)
	}
	sem := c.warmupSem
	workers := len(toPing)
	if workers > maxConcurrentWarmupPings {
		workers = maxConcurrentWarmupPings
	}
	c.watchWG.Add(workers)
	c.mu.Unlock()

	jobs := make(chan netip.Addr, len(toPing))
	for _, addr := range toPing {
		jobs <- addr
	}
	close(jobs)

	for i := 0; i < workers; i++ {
		go func() {
			defer c.watchWG.Done()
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
				// Use PingTSMP so endpoint.send() triggers CallMeMaybe immediately at t=0ms.
				_, err := backend.Ping(pingCtx, addr, tailcfg.PingTSMP)
				cancel()
				<-sem
				if err == nil && ctx.Err() == nil {
					_ = c.refreshPeersInternal(false)
				}
			}
		}()
	}
	return len(toPing)
}

func (c *Client) triggerFastStatusBurst(targetIPs []string, onlyIfIdle bool) {
	duration := c.fastBurstDuration
	if duration <= 0 {
		duration = defaultFastBurstDuration
	}
	interval := c.fastBurstInterval
	if interval <= 0 {
		interval = defaultFastBurstInterval
	}

	c.mu.Lock()
	if c.ctx == nil || c.backend == nil {
		c.mu.Unlock()
		return
	}
	// Merge with any active burst's targets so overlapping warmups never drop earlier peers.
	if c.burstCancel == nil || c.burstTargets == nil {
		c.burstTargets = make(map[string]struct{}, len(targetIPs)+1)
	}
	for _, raw := range targetIPs {
		if addr, err := netip.ParseAddr(strings.TrimSpace(raw)); err == nil && addr.IsValid() {
			c.burstTargets[addr.String()] = struct{}{}
		}
	}
	if c.state.TargetIP != "" {
		c.burstTargets[c.state.TargetIP] = struct{}{}
	}
	if onlyIfIdle && c.burstCancel != nil {
		c.mu.Unlock()
		return
	}
	if len(c.burstTargets) > 0 && c.allTargetsDirectLocked(c.burstTargets) {
		if c.burstCancel == nil {
			c.burstTargets = nil
		}
		c.mu.Unlock()
		return
	}
	if c.burstCancel != nil {
		c.burstCancel()
	}
	burstCtx, burstCancel := context.WithTimeout(c.ctx, duration)
	c.burstGen++
	gen := c.burstGen
	c.burstCancel = burstCancel
	c.watchWG.Add(1)
	c.mu.Unlock()

	go func() {
		defer c.watchWG.Done()
		defer func() {
			burstCancel()
			c.mu.Lock()
			if c.burstGen == gen {
				c.burstCancel = nil
				c.burstTargets = nil
			}
			c.mu.Unlock()
		}()

		ticker := time.NewTicker(interval)
		defer ticker.Stop()
		for {
			select {
			case <-burstCtx.Done():
				return
			case <-ticker.C:
				_ = c.refreshPeersInternal(false)
				if c.allBurstTargetsDirect() {
					return
				}
			}
		}
	}()
}

func (c *Client) allBurstTargetsDirect() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return len(c.burstTargets) > 0 && c.allTargetsDirectLocked(c.burstTargets)
}

func (c *Client) allTargetsDirectLocked(targets map[string]struct{}) bool {
	if len(targets) == 0 {
		return false
	}
	found := 0
	for _, p := range c.state.Peers {
		if _, ok := targets[p.IP]; ok {
			if p.ConnectionMode != "direct" {
				return false
			}
			found++
		}
	}
	return found == len(targets)
}

func (c *Client) peerMode(ip string) string {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.peerModeLocked(ip)
}

func (c *Client) peerModeLocked(ip string) string {
	for _, p := range c.state.Peers {
		if p.IP == ip {
			if p.ConnectionMode == "direct" || p.ConnectionMode == "relay" {
				return p.ConnectionMode
			}
			return "idle"
		}
	}
	return "idle"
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

func (c *Client) watchLoop(ctx context.Context, backend tsnetBackend) {
	defer c.watchWG.Done()
	for ctx.Err() == nil {
		watcher, err := backend.WatchIPNBus(ctx, ipn.NotifyInitialState|ipn.NotifyInitialStatus)
		if err != nil {
			if ctx.Err() != nil {
				return
			}
			select {
			case <-ctx.Done():
				return
			case <-time.After(500 * time.Millisecond):
			}
			continue
		}
		for {
			n, err := watcher.Next()
			if err != nil {
				_ = watcher.Close()
				break
			}
			if n.ErrMessage != nil && *n.ErrMessage != "" && !c.isRecovering() {
				c.setError(errors.New(*n.ErrMessage))
			}
			var authURL string
			if n.BrowseToURL != nil && *n.BrowseToURL != "" {
				authURL = ValidateAuthURL(*n.BrowseToURL)
				if authURL != "" {
					c.mu.Lock()
					c.state.AuthURL = authURL
					c.mu.Unlock()
				}
			}
			if n.State != nil || n.LoginFinished != nil || n.BrowseToURL != nil {
				_ = c.refreshPeersInternal(false)
			}
		}
	}
}

func (c *Client) pollLoop(ctx context.Context, backend tsnetBackend) {
	defer c.watchWG.Done()
	ticker := time.NewTicker(10 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			if backend != nil {
				_ = c.refreshPeersInternal(false)
			}
		}
	}
}

var errDiscoveryInvalidResponse = errors.New("invalid discovery response")

func isActiveDiscoveryRefusal(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, syscall.ECONNREFUSED) || errors.Is(err, errDiscoveryInvalidResponse) {
		return true
	}
	lower := strings.ToLower(err.Error())
	return strings.Contains(lower, "connection refused")
}

func queryPeerBasePort(ctx context.Context, dialer Dialer, targetIP string, timeout time.Duration) (int, error) {
	parsed, err := netip.ParseAddr(strings.TrimSpace(targetIP))
	if err != nil || !parsed.IsValid() || parsed.IsUnspecified() {
		return 0, fmt.Errorf("invalid target IP %q", targetIP)
	}
	if dialer == nil {
		return 0, errors.New("tailscale dialer is not ready")
	}
	if timeout <= 0 {
		timeout = defaultPeerPortTimeout
	}
	addr := parsed.Unmap()
	network := "tcp4"
	if addr.Is6() {
		network = "tcp6"
	}
	queryCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	conn, err := dialer.Dial(queryCtx, network, net.JoinHostPort(addr.String(), strconv.Itoa(DiscoveryPort)))
	if err != nil {
		return 0, err
	}
	defer conn.Close()
	if deadline, ok := queryCtx.Deadline(); ok {
		_ = conn.SetDeadline(deadline)
	}
	if _, err := io.WriteString(conn, "GET /info HTTP/1.0\r\nHost: sidelantern\r\nConnection: close\r\n\r\n"); err != nil {
		return 0, err
	}
	raw, err := io.ReadAll(io.LimitReader(conn, 4096))
	if err != nil {
		return 0, err
	}
	idx := bytes.Index(raw, []byte("\r\n\r\n"))
	body := raw
	if idx >= 0 {
		body = raw[idx+4:]
	} else if nlIdx := bytes.Index(raw, []byte("\n\n")); nlIdx >= 0 {
		body = raw[nlIdx+2:]
	}
	var payload struct {
		BasePort int `json:"basePort"`
	}
	if err := json.Unmarshal(bytes.TrimSpace(body), &payload); err != nil {
		return 0, fmt.Errorf("%w: %v", errDiscoveryInvalidResponse, err)
	}
	if _, err := AllowedPorts(payload.BasePort); err != nil {
		return 0, fmt.Errorf("%w: %v", errDiscoveryInvalidResponse, err)
	}
	return payload.BasePort, nil
}

func (c *Client) schedulePeerPortDiscovery(peers []Peer, force bool) {
	cooldown := c.peerPortCooldown
	if cooldown <= 0 {
		cooldown = defaultPeerPortCooldown
	}
	timeout := c.peerPortTimeout
	if timeout <= 0 {
		timeout = defaultPeerPortTimeout
	}
	now := time.Now()

	c.mu.Lock()
	if c.ctx == nil || c.backend == nil {
		c.mu.Unlock()
		return
	}
	if c.peerPortLastProbe == nil {
		c.peerPortLastProbe = make(map[string]time.Time)
	}
	var targets []string
	for _, peer := range peers {
		if !peer.Online || !peer.IsSideLantern || peer.IP == "" {
			continue
		}
		if !force {
			if last, ok := c.peerPortLastProbe[peer.IP]; ok && now.Sub(last) < cooldown {
				continue
			}
		}
		c.peerPortLastProbe[peer.IP] = now
		targets = append(targets, peer.IP)
	}
	if len(targets) == 0 {
		c.mu.Unlock()
		return
	}
	if c.peerPortSem == nil {
		c.peerPortSem = make(chan struct{}, maxConcurrentPeerPortProbe)
	}
	ctx := c.ctx
	backend := c.backend
	sem := c.peerPortSem
	workers := len(targets)
	if workers > maxConcurrentPeerPortProbe {
		workers = maxConcurrentPeerPortProbe
	}
	c.watchWG.Add(workers)
	c.mu.Unlock()

	jobs := make(chan string, len(targets))
	for _, ip := range targets {
		jobs <- ip
	}
	close(jobs)

	for i := 0; i < workers; i++ {
		go func() {
			defer c.watchWG.Done()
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
				port, err := queryPeerBasePort(ctx, backend, ip, timeout)
				<-sem
				if ctx.Err() != nil {
					return
				}
				if err != nil {
					if !isActiveDiscoveryRefusal(err) {
						continue
					}
					cleared := false
					c.mu.Lock()
					if c.ctx == ctx && c.backend == backend && c.peerBasePorts != nil {
						if _, existed := c.peerBasePorts[ip]; existed {
							delete(c.peerBasePorts, ip)
							for i := range c.state.Peers {
								if c.state.Peers[i].IP == ip {
									c.state.Peers[i].BasePort = 0
								}
							}
							cleared = true
						}
					}
					c.mu.Unlock()
					if cleared {
						c.notifyIfChanged(false)
					}
					continue
				}
				updated := false
				c.mu.Lock()
				if c.ctx == ctx && c.backend == backend {
					if c.peerBasePorts == nil {
						c.peerBasePorts = make(map[string]int)
					}
					if c.peerBasePorts[ip] != port {
						c.peerBasePorts[ip] = port
						for i := range c.state.Peers {
							if c.state.Peers[i].IP == ip {
								c.state.Peers[i].BasePort = port
							}
						}
						updated = true
					}
				}
				c.mu.Unlock()
				if updated {
					c.notifyIfChanged(false)
				}
			}
		}()
	}
}

func (c *Client) applyStatus(st *ipnstate.Status, authURL string) {
	c.applyStatusWithDiscovery(st, authURL, false)
}

func (c *Client) applyStatusWithDiscovery(st *ipnstate.Status, authURL string, forcePortDiscovery bool) {
	next := statusToState(st, c.hostname)

	c.mu.Lock()
	if c.recovering {
		next.Phase = "recovering"
		next.Error = ""
	}
	if len(c.peerBasePorts) > 0 {
		for i := range next.Peers {
			if port, ok := c.peerBasePorts[next.Peers[i].IP]; ok && port > 0 {
				next.Peers[i].BasePort = port
			}
		}
	}
	next.TargetIP = c.state.TargetIP
	next.TargetBasePort = c.state.TargetBasePort
	if next.TargetBasePort == 0 {
		next.TargetBasePort = DefaultBasePort
	}
	if authURL != "" {
		next.AuthURL = authURL
	} else if (next.Phase == "needs_login" || next.Phase == "needs_machine_auth") && c.state.AuthURL != "" {
		next.AuthURL = c.state.AuthURL
	}
	applyTargetConnectionMode(&next)
	c.state = next
	c.mu.Unlock()

	c.notifyIfChanged(false)
	if next.Phase == "running" {
		c.schedulePeerPortDiscovery(next.Peers, forcePortDiscovery)
	}
}

func peerConnectionMode(curAddr, relay string) (string, string) {
	cleanCurAddr := strings.TrimSpace(curAddr)
	cleanRelay := strings.TrimSpace(relay)
	if cleanCurAddr != "" {
		return "direct", cleanRelay
	}
	if cleanRelay != "" {
		return "relay", cleanRelay
	}
	return "idle", ""
}

func applyTargetConnectionMode(s *State) {
	s.ConnectionMode = ""
	s.DirectIPFamily = ""
	s.Relay = ""
	if s.TargetIP == "" {
		return
	}
	for _, p := range s.Peers {
		if p.IP != s.TargetIP {
			continue
		}
		if p.ConnectionMode == "direct" {
			s.ConnectionMode = "direct"
			s.DirectIPFamily = p.DirectIPFamily
			s.Relay = ""
		} else if p.ConnectionMode == "relay" {
			s.ConnectionMode = "relay"
			s.Relay = p.Relay
		}
		return
	}
}

func statusToState(st *ipnstate.Status, fallbackHostname string) State {
	out := State{
		Phase:          "stopped",
		Hostname:       fallbackHostname,
		TargetBasePort: DefaultBasePort,
		Peers:          []Peer{},
	}
	if st == nil {
		return out
	}

	switch st.BackendState {
	case "Running":
		out.Phase = "running"
	case "NeedsLogin":
		out.Phase = "needs_login"
	case "NeedsMachineAuth":
		out.Phase = "needs_machine_auth"
	case "Starting", "NoState":
		out.Phase = "starting"
	default:
		out.Phase = "stopped"
	}

	if out.Phase == "needs_login" || out.Phase == "needs_machine_auth" {
		out.AuthURL = ValidateAuthURL(st.AuthURL)
	}

	for _, ip := range st.TailscaleIPs {
		if ip.Is4() {
			out.IP = ip.String()
			break
		}
	}
	if st.Self != nil {
		if st.Self.HostName != "" {
			out.Hostname = st.Self.HostName
		}
		if st.Self.DNSName != "" {
			out.DNSName = strings.TrimSuffix(st.Self.DNSName, ".")
		}
		if out.IP == "" {
			for _, ip := range st.Self.TailscaleIPs {
				if ip.Is4() {
					out.IP = ip.String()
					break
				}
			}
		}
	}

	peers := make([]Peer, 0, len(st.Peer))
	for _, p := range st.Peer {
		if p == nil {
			continue
		}
		var peerIP string
		for _, ip := range p.TailscaleIPs {
			if ip.Is4() {
				peerIP = ip.String()
				break
			}
		}
		if peerIP == "" {
			continue
		}
		hostname := strings.TrimSpace(p.HostName)
		dnsName := strings.TrimSuffix(strings.TrimSpace(p.DNSName), ".")
		if hostname == "" && dnsName != "" {
			hostname = strings.Split(dnsName, ".")[0]
		}
		mode, relayCode := peerConnectionMode(p.CurAddr, p.Relay)
		directFamily := ""
		if mode == "direct" {
			directFamily = DirectAddrIPFamily(p.CurAddr)
		}
		peers = append(peers, Peer{
			ID:             string(p.ID),
			Hostname:       hostname,
			DNSName:        dnsName,
			IP:             peerIP,
			OS:             p.OS,
			Online:         p.Online,
			IsSideLantern:  IsSideLanternHostname(hostname),
			ConnectionMode: mode,
			DirectIPFamily: directFamily,
			Relay:          relayCode,
		})
	}
	SortPeers(peers)
	out.Peers = peers
	return out
}

func (c *Client) setError(err error) {
	if err == nil {
		return
	}
	c.mu.Lock()
	c.state.Phase = "error"
	c.state.Error = err.Error()
	c.mu.Unlock()
	c.notifyIfChanged(true)
}

func (c *Client) notifyIfChanged(force bool) {
	c.mu.Lock()
	payload := c.state.MarshalJSONString()
	changed := force || payload != c.lastJSON
	if changed {
		c.lastJSON = payload
	}
	listener := c.listener
	c.mu.Unlock()

	if changed && listener != nil {
		listener.OnStateChanged(payload)
	}
}
