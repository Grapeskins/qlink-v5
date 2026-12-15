package main

import (
	"net"
	"slices"
	"testing"
)

func TestAllowedPortsWhitelist(t *testing.T) {
	spec, err := AllowedPorts(47989)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if !slices.Equal(spec.TCP, []int{47984, 47989, 48010}) {
		t.Fatalf("unexpected TCP ports: %v", spec.TCP)
	}
	if !slices.Equal(spec.UDP, []int{47998, 47999, 48000}) {
		t.Fatalf("unexpected UDP ports: %v", spec.UDP)
	}
	if slices.Contains(spec.TCP, 47990) || slices.Contains(spec.UDP, 47990) {
		t.Fatalf("management port 47990 must never be exposed")
	}

	devSpec, err := AllowedPorts(48989)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if !slices.Equal(devSpec.TCP, []int{48984, 48989, 49010}) {
		t.Fatalf("unexpected dev TCP ports: %v", devSpec.TCP)
	}
	if !slices.Equal(devSpec.UDP, []int{48998, 48999, 49000}) {
		t.Fatalf("unexpected dev UDP ports: %v", devSpec.UDP)
	}
	if slices.Contains(devSpec.TCP, 48990) || slices.Contains(devSpec.UDP, 48990) {
		t.Fatalf("dev management port 48990 must never be exposed")
	}

	if _, err := AllowedPorts(1028); err == nil {
		t.Fatalf("expected error for low base port")
	}
	if _, err := AllowedPorts(1029); err != nil {
		t.Fatalf("expected min valid base port 1029 to succeed: %v", err)
	}
	if _, err := AllowedPorts(65514); err != nil {
		t.Fatalf("expected max valid base port 65514 to succeed: %v", err)
	}
	if _, err := AllowedPorts(65515); err == nil {
		t.Fatalf("expected error for overflowing base port")
	}
}

func TestSanitizeHostname(t *testing.T) {
	cases := map[string]string{
		"MacBook Pro (M4)":    "macbook-pro-m4",
		"SideLantern":         "sidelantern",
		"---":                 "sidelantern-mac",
		"  ":                  "sidelantern-mac",
		"Alice's Studio Mac!": "alice-s-studio-mac",
	}
	for input, want := range cases {
		if got := SanitizeHostname(input); got != want {
			t.Errorf("SanitizeHostname(%q) = %q, want %q", input, got, want)
		}
	}
}

func TestIsSideLanternHostAndSortPeers(t *testing.T) {
	if !IsSideLanternHost("Studio-PC-sl-server") {
		t.Fatalf("expected -sl-server suffix to match")
	}
	if !IsSideLanternHost("MacBook-SL-DESKTOP ") {
		t.Fatalf("expected -sl-desktop suffix to match case-insensitively")
	}
	if IsSideLanternHost("iphone-16") {
		t.Fatalf("unexpected match for non-sidelantern peer")
	}

	peers := []PeerInfo{
		{ID: "4", Hostname: "zeta", Online: true, SideLanternHost: false},
		{ID: "3", Hostname: "beta-sl-server", Online: false, SideLanternHost: true},
		{ID: "2", Hostname: "alpha-sl-desktop", Online: true, SideLanternHost: true},
		{ID: "1", Hostname: "gamma", Online: false, SideLanternHost: false},
	}
	SortPeers(peers)
	got := []string{peers[0].ID, peers[1].ID, peers[2].ID, peers[3].ID}
	want := []string{"2", "3", "4", "1"}
	if !slices.Equal(got, want) {
		t.Fatalf("SortPeers order = %v, want %v", got, want)
	}
}

func TestPickListenPortRangeAndFallback(t *testing.T) {
	if DefaultWGPortStart == 41641 || (DefaultWGPortStart <= 41641 && DefaultWGPortEnd >= 41641) {
		t.Fatalf("preferred WireGuard port range %d-%d must avoid official Tailscale port 41641", DefaultWGPortStart, DefaultWGPortEnd)
	}

	// Picks first available port in range.
	got := pickListenPortWithProbe(41642, 41649, func(p uint16) bool { return p >= 41644 })
	if got != 41644 {
		t.Fatalf("pickListenPortWithProbe = %d, want 41644", got)
	}

	// Falls back to 0 when all ports in range are busy.
	if got := pickListenPortWithProbe(41642, 41649, func(uint16) bool { return false }); got != 0 {
		t.Fatalf("pickListenPortWithProbe all-busy = %d, want 0", got)
	}

	// Live UDP probe skips an actually occupied port.
	ln, err := net.ListenPacket("udp4", ":0")
	if err != nil {
		t.Fatalf("bind test udp port: %v", err)
	}
	defer ln.Close()
	busyPort := uint16(ln.LocalAddr().(*net.UDPAddr).Port)
	if busyPort < 65534 {
		chosen := PickListenPort(busyPort, busyPort+2)
		if chosen == busyPort {
			t.Fatalf("PickListenPort returned occupied port %d", busyPort)
		}
		if chosen != 0 && (chosen < busyPort+1 || chosen > busyPort+2) {
			t.Fatalf("PickListenPort(%d, %d) = %d, out of range", busyPort, busyPort+2, chosen)
		}
	}
}

func TestDirectAddrIPFamily(t *testing.T) {
	cases := []struct {
		name    string
		curAddr string
		want    string
	}{
		{name: "public IPv4", curAddr: "203.0.113.42:41642", want: "ipv4"},
		{name: "private IPv4 with whitespace", curAddr: "  192.168.1.28:41641  ", want: "ipv4"},
		{name: "public IPv6", curAddr: "[240e:3b4:1234:5678::1]:41642", want: "ipv6"},
		{name: "IPv6 with zone", curAddr: "[fe80::1%en0]:41642", want: "ipv6"},
		{name: "IPv4-mapped IPv6 unmaps to ipv4", curAddr: "[::ffff:203.0.113.1]:41642", want: "ipv4"},
		{name: "IPv4-mapped IPv6 hex form unmaps to ipv4", curAddr: "[::ffff:cb00:7101]:41642", want: "ipv4"},
		{name: "empty", curAddr: "", want: ""},
		{name: "whitespace only", curAddr: "   ", want: ""},
		{name: "missing port", curAddr: "203.0.113.1", want: ""},
		{name: "hostname", curAddr: "example.com:41642", want: ""},
		{name: "malformed", curAddr: "[240e::1:41642", want: ""},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := DirectAddrIPFamily(tc.curAddr); got != tc.want {
				t.Errorf("DirectAddrIPFamily(%q) = %q, want %q", tc.curAddr, got, tc.want)
			}
		})
	}
}
