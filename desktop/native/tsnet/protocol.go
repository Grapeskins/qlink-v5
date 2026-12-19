package main

import (
	"fmt"
	"hash/fnv"
	"net"
	"net/netip"
	"sort"
	"strings"
)

// DefaultBasePort is the standard GameStream HTTP base port.
const (
	DefaultBasePort = 47989
	MinBasePort     = 1029
	MaxBasePort     = 65514
	// DiscoveryPort is a Tailnet-only read-only TCP port serving the host's active GameStream basePort.
	DiscoveryPort = 47980
)

// DefaultWGPortStart and DefaultWGPortEnd define the compact non-official WireGuard UDP
// listen port range used by side-lantern-tsnet (avoiding official Tailscale's 41641 and
// Sunshine's 47984-48010 so router port forwarding and firewall rules stay predictable).
const (
	DefaultWGPortStart uint16 = 41642
	DefaultWGPortEnd   uint16 = 41649
)

// Command represents one NDJSON control message read from stdin.
type Command struct {
	Type           string   `json:"type"`
	Cmd            string   `json:"cmd,omitempty"`
	StateDir       string   `json:"stateDir,omitempty"`
	Hostname       string   `json:"hostname,omitempty"`
	BasePort       int      `json:"basePort,omitempty"`
	HostingEnabled *bool    `json:"hostingEnabled,omitempty"`
	Enabled        *bool    `json:"enabled,omitempty"`
	RequestID      string   `json:"requestId,omitempty"`
	TargetIP       string   `json:"targetIp,omitempty"`
	TargetIPs      []string `json:"targetIps,omitempty"`
	TimeoutMs      int      `json:"timeoutMs,omitempty"`
	RIKeyHex       string   `json:"riKeyHex,omitempty"`
}

func (c Command) commandType() string {
	if t := strings.TrimSpace(c.Type); t != "" {
		return t
	}
	return strings.TrimSpace(c.Cmd)
}

// PeerInfo describes one peer visible in the current Tailnet.
type PeerInfo struct {
	ID              string `json:"id"`
	Hostname        string `json:"hostname"`
	DNSName         string `json:"dnsName"`
	IP              string `json:"ip"`
	OS              string `json:"os"`
	Online          bool   `json:"online"`
	SideLanternHost bool   `json:"sideLanternHost"`
	BasePort        int    `json:"basePort,omitempty"`
	UniqueID        string `json:"uniqueId,omitempty"`
	ConnectionMode  string `json:"connectionMode,omitempty"`
	DirectIPFamily  string `json:"directIpFamily,omitempty"`
	Relay           string `json:"relay,omitempty"`
}

// LocalPorts reports the dynamically bound loopback ports for an outbound GameStream target.
type LocalPorts struct {
	HTTPS   int `json:"https"`
	HTTP    int `json:"http"`
	RTSP    int `json:"rtsp"`
	Video   int `json:"video"`
	Control int `json:"control"`
	Audio   int `json:"audio"`
}

// Event represents one NDJSON notification written to stdout.
// All events (including wait_direct_result) identify their kind via the "type" JSON field.
type Event struct {
	Type           string      `json:"type"`
	Phase          string      `json:"phase,omitempty"`
	IP             string      `json:"ip,omitempty"`
	DNSName        string      `json:"dnsName,omitempty"`
	Hostname       string      `json:"hostname,omitempty"`
	ConnectionMode string      `json:"connectionMode,omitempty"`
	DirectIPFamily string      `json:"directIpFamily,omitempty"`
	Relay          string      `json:"relay,omitempty"` // DERP region code when connectionMode is "relay"; omitted otherwise.
	HostingEnabled *bool       `json:"hostingEnabled,omitempty"`
	URL            string      `json:"url,omitempty"`
	Message        string      `json:"message,omitempty"`
	Peers          *[]PeerInfo `json:"peers,omitempty"`
	RequestID      string      `json:"requestId,omitempty"`
	OK             *bool       `json:"ok,omitempty"`
	Error          string      `json:"error,omitempty"`
	TargetIP       string      `json:"targetIp,omitempty"`
	BasePort       int         `json:"basePort,omitempty"`
	LocalPorts     *LocalPorts `json:"localPorts,omitempty"`
	WGPort         uint16      `json:"wgPort,omitempty"`
}

// PickListenPort picks the first available UDP port in [start, end] (inclusive).
// Falls back to 0 (OS ephemeral) only if every port in the range is unavailable.
func PickListenPort(start, end uint16) uint16 {
	return pickListenPortWithProbe(start, end, probeUDPPortAvailable)
}

// PickListenPortForSeed picks an available UDP port in [start, end] (inclusive),
// starting from a deterministic seed-derived offset and wrapping around the range.
// Falls back to 0 (OS ephemeral) only if every port in the range is unavailable.
func PickListenPortForSeed(start, end uint16, seed string) uint16 {
	return pickListenPortForSeedWithProbe(start, end, seed, probeUDPPortAvailable)
}

func probeUDPPortAvailable(port uint16) bool {
	conn, err := net.ListenPacket("udp4", fmt.Sprintf(":%d", port))
	if err != nil {
		return false
	}
	_ = conn.Close()
	return true
}

func pickListenPortWithProbe(start, end uint16, available func(uint16) bool) uint16 {
	return pickListenPortForSeedWithProbe(start, end, "", available)
}

func pickListenPortForSeedWithProbe(start, end uint16, seed string, available func(uint16) bool) uint16 {
	if start == 0 || end < start || available == nil {
		return 0
	}
	count := uint32(end-start) + 1
	normalized := strings.ToLower(strings.TrimSpace(seed))
	offset := uint32(0)
	if normalized != "" {
		h := fnv.New32a()
		_, _ = h.Write([]byte(normalized))
		offset = h.Sum32() % count
	}
	for i := uint32(0); i < count; i++ {
		port := start + uint16((offset+i)%count)
		if available(port) {
			return port
		}
	}
	return 0
}

// PortSpec lists the whitelisted GameStream TCP and UDP ports derived from basePort.
type PortSpec struct {
	TCP []int
	UDP []int
}

// AllowedPorts computes the strict 6-port GameStream whitelist for the given base port.
// Management port (base + 1) is never exposed.
func AllowedPorts(basePort int) (PortSpec, error) {
	if basePort < MinBasePort || basePort > MaxBasePort {
		return PortSpec{}, fmt.Errorf("basePort %d out of valid range [%d, %d]", basePort, MinBasePort, MaxBasePort)
	}
	return PortSpec{
		TCP: []int{basePort - 5, basePort, basePort + 21},
		UDP: []int{basePort + 9, basePort + 10, basePort + 11},
	}, nil
}

// IsSideLanternHost reports whether a Tailnet peer hostname matches SideLantern desktop/server naming.
func IsSideLanternHost(hostname string) bool {
	lower := strings.ToLower(strings.TrimSpace(hostname))
	return strings.HasSuffix(lower, "-sl-server") || strings.HasSuffix(lower, "-sl-desktop")
}

// SortPeers orders SideLantern hosts first, then online peers, then lexicographically by hostname.
func SortPeers(peers []PeerInfo) {
	sort.Slice(peers, func(i, j int) bool {
		if peers[i].SideLanternHost != peers[j].SideLanternHost {
			return peers[i].SideLanternHost
		}
		if peers[i].Online != peers[j].Online {
			return peers[i].Online
		}
		hi := strings.ToLower(peers[i].Hostname)
		hj := strings.ToLower(peers[j].Hostname)
		if hi != hj {
			return hi < hj
		}
		return peers[i].ID < peers[j].ID
	})
}

// SanitizeHostname normalizes a host name into a valid RFC-1123 Tailscale machine label.
func SanitizeHostname(raw string) string {
	lower := strings.ToLower(strings.TrimSpace(raw))
	var b strings.Builder
	lastHyphen := false
	for _, r := range lower {
		isAlnum := (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9')
		if isAlnum {
			b.WriteRune(r)
			lastHyphen = false
		} else if !lastHyphen && b.Len() > 0 {
			b.WriteByte('-')
			lastHyphen = true
		}
		if b.Len() >= 63 {
			break
		}
	}
	cleaned := strings.Trim(b.String(), "-")
	if cleaned == "" {
		return "sidelantern-mac"
	}
	return cleaned
}

// DirectAddrIPFamily reports the IP address family ("ipv4" or "ipv6") of a Tailscale peer's
// direct endpoint address (host:port), unmapping IPv4-mapped IPv6 addresses to "ipv4".
// Returns "" when curAddr is empty or cannot be parsed as an IP:port.
func DirectAddrIPFamily(curAddr string) string {
	ap, err := netip.ParseAddrPort(strings.TrimSpace(curAddr))
	if err != nil {
		return ""
	}
	addr := ap.Addr().Unmap()
	if addr.Is4() {
		return "ipv4"
	}
	if addr.Is6() {
		return "ipv6"
	}
	return ""
}

func boolPtr(v bool) *bool {
	return &v
}
