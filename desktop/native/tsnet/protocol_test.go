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

func TestPickListenPortForSeed(t *testing.T) {
	alwaysFree := func(uint16) bool { return true }
	alwaysBusy := func(uint16) bool { return false }

	t.Run("invalid inputs return 0", func(t *testing.T) {
		if got := pickListenPortForSeedWithProbe(0, 41649, "fuxi-sl-server", alwaysFree); got != 0 {
			t.Fatalf("start=0 returned %d, want 0", got)
		}
		if got := pickListenPortForSeedWithProbe(41649, 41642, "fuxi-sl-server", alwaysFree); got != 0 {
			t.Fatalf("end<start returned %d, want 0", got)
		}
		if got := pickListenPortForSeedWithProbe(DefaultWGPortStart, DefaultWGPortEnd, "fuxi-sl-server", nil); got != 0 {
			t.Fatalf("nil probe returned %d, want 0", got)
		}
	})

	t.Run("empty and whitespace seeds fall back to start", func(t *testing.T) {
		for _, seed := range []string{"", "   ", "\t\n"} {
			var probed []uint16
			got := pickListenPortForSeedWithProbe(DefaultWGPortStart, DefaultWGPortEnd, seed, func(p uint16) bool {
				probed = append(probed, p)
				return true
			})
			if got != DefaultWGPortStart {
				t.Fatalf("seed %q picked %d, want %d", seed, got, DefaultWGPortStart)
			}
			if !slices.Equal(probed, []uint16{DefaultWGPortStart}) {
				t.Fatalf("seed %q probed %v, want [%d]", seed, probed, DefaultWGPortStart)
			}
		}
	})

	t.Run("deterministic across case and whitespace variations", func(t *testing.T) {
		variants := []string{
			"fuxi-sl-server",
			"FUXI-SL-SERVER",
			"  FuXi-Sl-SeRvEr \t",
		}
		first := pickListenPortForSeedWithProbe(DefaultWGPortStart, DefaultWGPortEnd, variants[0], alwaysFree)
		if first < DefaultWGPortStart || first > DefaultWGPortEnd {
			t.Fatalf("preferred port %d out of [%d, %d]", first, DefaultWGPortStart, DefaultWGPortEnd)
		}
		for _, v := range variants[1:] {
			got := pickListenPortForSeedWithProbe(DefaultWGPortStart, DefaultWGPortEnd, v, alwaysFree)
			if got != first {
				t.Fatalf("seed %q picked %d, want %d", v, got, first)
			}
		}
		// Repeated calls remain deterministic.
		for i := 0; i < 10; i++ {
			if got := pickListenPortForSeedWithProbe(DefaultWGPortStart, DefaultWGPortEnd, variants[0], alwaysFree); got != first {
				t.Fatalf("iteration %d picked %d, want %d", i, got, first)
			}
		}
	})

	t.Run("circular wrap-around from end and full probe coverage", func(t *testing.T) {
		// fuxi-sl-server deterministically hashes to DefaultWGPortEnd (41649) via FNV-1a 32-bit.
		const endSeed = "fuxi-sl-server"
		if pref := pickListenPortForSeedWithProbe(DefaultWGPortStart, DefaultWGPortEnd, endSeed, alwaysFree); pref != DefaultWGPortEnd {
			t.Fatalf("seed %q preferred port = %d, want %d", endSeed, pref, DefaultWGPortEnd)
		}

		// When end (41649) is busy, wraps around immediately to start (41642).
		var wrapProbed []uint16
		got := pickListenPortForSeedWithProbe(DefaultWGPortStart, DefaultWGPortEnd, endSeed, func(p uint16) bool {
			wrapProbed = append(wrapProbed, p)
			return p != DefaultWGPortEnd
		})
		if got != DefaultWGPortStart {
			t.Fatalf("wrap-around from %d picked %d, want %d", DefaultWGPortEnd, got, DefaultWGPortStart)
		}
		if !slices.Equal(wrapProbed, []uint16{DefaultWGPortEnd, DefaultWGPortStart}) {
			t.Fatalf("wrap-around probed %v, want [%d %d]", wrapProbed, DefaultWGPortEnd, DefaultWGPortStart)
		}

		// When all 8 ports are busy, probes all 8 ports in exact circular order before returning 0.
		var allProbed []uint16
		got = pickListenPortForSeedWithProbe(DefaultWGPortStart, DefaultWGPortEnd, endSeed, func(p uint16) bool {
			allProbed = append(allProbed, p)
			return false
		})
		if got != 0 {
			t.Fatalf("all-busy picked %d, want 0", got)
		}
		wantOrder := []uint16{41649, 41642, 41643, 41644, 41645, 41646, 41647, 41648}
		if !slices.Equal(allProbed, wantOrder) {
			t.Fatalf("all-busy probed %v, want %v", allProbed, wantOrder)
		}

		// If only the very last port in the circular order is free, it is returned.
		got = pickListenPortForSeedWithProbe(DefaultWGPortStart, DefaultWGPortEnd, endSeed, func(p uint16) bool {
			return p == 41648
		})
		if got != 41648 {
			t.Fatalf("last-free circular probe picked %d, want 41648", got)
		}

		// Single-port range works when free and returns 0 when busy.
		if got := pickListenPortForSeedWithProbe(41645, 41645, "fuxi-sl-server", alwaysFree); got != 41645 {
			t.Fatalf("single-port free picked %d, want 41645", got)
		}
		if got := pickListenPortForSeedWithProbe(41645, 41645, "fuxi-sl-server", alwaysBusy); got != 0 {
			t.Fatalf("single-port busy picked %d, want 0", got)
		}
	})

	t.Run("spread across typical hostnames", func(t *testing.T) {
		hostnames := []string{
			"fuxi-sl-server",
			"lcj4t49k97-sl-server",
			"macbook-pro-sl-server",
			"gaming-pc-sl-server",
			"studio-mac-sl-server",
			"workstation-sl-desktop",
			"living-room-sl-server",
			"office-pc-sl-server",
		}
		seen := make(map[uint16][]string)
		for _, host := range hostnames {
			port := pickListenPortForSeedWithProbe(DefaultWGPortStart, DefaultWGPortEnd, host, alwaysFree)
			if port < DefaultWGPortStart || port > DefaultWGPortEnd {
				t.Fatalf("hostname %q mapped to %d, out of [%d, %d]", host, port, DefaultWGPortStart, DefaultWGPortEnd)
			}
			seen[port] = append(seen[port], host)
		}
		if len(seen) < 2 {
			t.Fatalf("expected distinct hostnames to spread across multiple ports, got %v", seen)
		}
		fuxiPort := pickListenPortForSeedWithProbe(DefaultWGPortStart, DefaultWGPortEnd, "fuxi-sl-server", alwaysFree)
		lcjPort := pickListenPortForSeedWithProbe(DefaultWGPortStart, DefaultWGPortEnd, "lcj4t49k97-sl-server", alwaysFree)
		if fuxiPort != 41649 {
			t.Fatalf("fuxi-sl-server mapped to %d, want 41649", fuxiPort)
		}
		if lcjPort != 41644 {
			t.Fatalf("lcj4t49k97-sl-server mapped to %d, want 41644", lcjPort)
		}
	})

	t.Run("live UDP probe skips occupied preferred port", func(t *testing.T) {
		ln, err := net.ListenPacket("udp4", ":0")
		if err != nil {
			t.Fatalf("bind test udp port: %v", err)
		}
		defer ln.Close()
		busyPort := uint16(ln.LocalAddr().(*net.UDPAddr).Port)
		offset := pickListenPortForSeedWithProbe(1, 3, "fuxi-sl-server", alwaysFree) - 1
		if busyPort >= 1+offset && busyPort <= 65535-(2-offset) {
			start := busyPort - offset
			end := start + 2
			chosen := PickListenPortForSeed(start, end, "fuxi-sl-server")
			if chosen == busyPort {
				t.Fatalf("PickListenPortForSeed returned occupied preferred port %d", busyPort)
			}
			if chosen != 0 && (chosen < start || chosen > end) {
				t.Fatalf("PickListenPortForSeed(%d, %d) = %d, out of range", start, end, chosen)
			}
		}
	})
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
