package com.limelight;

import android.content.SharedPreferences;

import com.limelight.computers.ComputerManagerService;
import com.limelight.preferences.PreferenceConfiguration;
import com.limelight.network.MeshRoute;
import com.limelight.utils.NetHelper;

import org.junit.Test;

import java.util.Arrays;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

public class DualBitrateAndRouteTest {

    @Test
    public void remoteBitrateDefaultsToMinOfLanAnd15MbpsClamped() {
        assertEquals(15000, PreferenceConfiguration.getDefaultRemoteBitrate(20000));
        assertEquals(15000, PreferenceConfiguration.getDefaultRemoteBitrate(80000));
        assertEquals(10000, PreferenceConfiguration.getDefaultRemoteBitrate(10000));
        assertEquals(500, PreferenceConfiguration.getDefaultRemoteBitrate(200));
        assertEquals(15000, PreferenceConfiguration.getDefaultRemoteBitrate(0));
        assertEquals(15000, PreferenceConfiguration.getDefaultRemoteBitrate(-1));

        InMemorySharedPreferences prefs = new InMemorySharedPreferences();
        prefs.edit()
                .putString("list_resolution", "1920x1080")
                .putString("list_fps", "60")
                .putInt("seekbar_bitrate_kbps", 40000)
                .apply();
        int lan = PreferenceConfiguration.readLanBitrate(prefs);
        assertEquals(40000, lan);
        assertEquals(15000, PreferenceConfiguration.readRemoteBitrate(prefs, lan));

        // Lower LAN bitrate is preserved as the remote default
        prefs.edit().putInt("seekbar_bitrate_kbps", 8000).apply();
        assertEquals(8000, PreferenceConfiguration.readRemoteBitrate(prefs, 8000));

        // Out-of-bounds stored remote bitrate is clamped
        prefs.edit().putInt("seekbar_remote_bitrate_kbps", 250000).apply();
        assertEquals(PreferenceConfiguration.MAX_BITRATE_KBPS,
                PreferenceConfiguration.readRemoteBitrate(prefs, 40000));
        prefs.edit().putInt("seekbar_remote_bitrate_kbps", 100).apply();
        assertEquals(PreferenceConfiguration.MIN_BITRATE_KBPS,
                PreferenceConfiguration.readRemoteBitrate(prefs, 40000));
    }

    @Test
    public void seedingRemoteBitrateInitializesOnceAndPreservesCustomValue() {
        InMemorySharedPreferences prefs = new InMemorySharedPreferences();
        prefs.edit().putInt("seekbar_bitrate_kbps", 50000).apply();

        assertFalse(prefs.contains("seekbar_remote_bitrate_kbps"));
        int seeded = PreferenceConfiguration.ensureRemoteBitrateSeeded(prefs, 50000);
        assertEquals(15000, seeded);
        assertEquals(15000, prefs.getInt("seekbar_remote_bitrate_kbps", 0));

        // User raises remote bitrate to 25 Mbps -> subsequent opens do NOT overwrite it
        prefs.edit().putInt("seekbar_remote_bitrate_kbps", 25000).apply();
        assertEquals(25000, PreferenceConfiguration.ensureRemoteBitrateSeeded(prefs, 50000));
        assertEquals(25000, prefs.getInt("seekbar_remote_bitrate_kbps", 0));
    }

    @Test
    public void liveVideoSavePersistsOnlyToActiveRouteAndResetClearsBoth() {
        InMemorySharedPreferences prefs = new InMemorySharedPreferences();
        prefs.edit()
                .putInt("seekbar_bitrate_kbps", 60000)
                .putInt("seekbar_remote_bitrate_kbps", 12000)
                .apply();

        // Remote in-stream adjustment must NOT clobber LAN bitrate
        PreferenceConfiguration.saveLiveVideoSettings(prefs, null, null, null, 8000, true);
        assertEquals(60000, prefs.getInt("seekbar_bitrate_kbps", 0));
        assertEquals(8000, prefs.getInt("seekbar_remote_bitrate_kbps", 0));

        // LAN in-stream adjustment must NOT clobber Remote bitrate
        PreferenceConfiguration.saveLiveVideoSettings(prefs, 2560, 1440, 120, 80000, false);
        assertEquals(80000, prefs.getInt("seekbar_bitrate_kbps", 0));
        assertEquals(8000, prefs.getInt("seekbar_remote_bitrate_kbps", 0));
        assertEquals("2560x1440", prefs.getString("list_resolution", ""));
        assertEquals("120", prefs.getString("list_fps", ""));

        // Reset clears both LAN and Remote bitrate keys
        PreferenceConfiguration.resetStreamingSettings(prefs);
        assertFalse(prefs.contains("seekbar_bitrate_kbps"));
        assertFalse(prefs.contains("seekbar_remote_bitrate_kbps"));
        assertFalse(prefs.contains("list_resolution"));
        assertFalse(prefs.contains("list_fps"));
    }

    @Test
    public void classifiesLanVsTailscaleLoopbackCgnatVpnAndWanRoutes() {
        // Direct LAN addresses -> LAN (false)
        assertFalse(NetHelper.isRemoteRoute("192.168.1.50", false, false, false, false));
        assertFalse(NetHelper.isRemoteRoute("10.0.0.12", false, false, false, false));
        assertFalse(NetHelper.isRemoteRoute("172.16.0.5", false, false, false, false));
        assertFalse(NetHelper.isRemoteRoute("fe80::1", false, false, false, false));
        assertFalse(NetHelper.isRemoteRoute("MacBook.local", false, false, false, false));
        assertFalse(NetHelper.isRemoteRoute("desktop", false, false, false, false));
        // Bare loopback without active tsnet target is not remote
        assertFalse(NetHelper.isRemoteRoute("127.0.0.1", false, false, false, false));
        // Stale loopbackTargetForUuid on a real LAN IP does not misclassify LAN as remote
        assertFalse(NetHelper.isRemoteRoute("192.168.1.50", false, false, true, false));

        // Embedded Tailscale loopback proxy -> Remote (true)
        assertTrue(NetHelper.isRemoteRoute("127.0.0.1", false, true, false, false));
        assertTrue(NetHelper.isRemoteRoute("127.0.0.1", false, false, true, false));
        assertTrue(NetHelper.isRemoteRoute("localhost", false, false, true, false));

        // Tailscale CGNAT 100.64.0.0/10 and Tailscale IPv6 ULA -> Remote (true)
        assertTrue(NetHelper.isRemoteRoute("100.64.0.2", false, false, false, false));
        assertTrue(NetHelper.isRemoteRoute("100.100.100.100", false, false, false, false));
        assertTrue(NetHelper.isRemoteRoute("100.127.255.254", false, false, false, false));
        assertTrue(NetHelper.isRemoteRoute("fd7a:115c:a1e0::ab12", false, false, false, false));

        // Public WAN IP / FQDN -> Remote (true)
        assertTrue(NetHelper.isRemoteRoute("203.0.113.10", false, false, false, false));
        assertTrue(NetHelper.isRemoteRoute("pc.example.com", false, false, false, false));

        // Explicit intent extra -> Remote (true)
        assertTrue(NetHelper.isRemoteRoute("192.168.1.50", true, false, false, false));

        // Split-tunnel VPN on home Wi-Fi (on-link LAN host) -> stays LAN (false)
        assertFalse(NetHelper.isRemoteRoute("192.168.1.50", false, false, false, true, true));
        assertFalse(NetHelper.isRemoteRoute("MacBook.local", false, false, false, true, true));
        // Off-link LAN host over active VPN (5G cellular / away subnet-router VPN) -> Remote (true)
        assertTrue(NetHelper.isRemoteRoute("192.168.1.50", false, false, false, true, false));
        assertTrue(NetHelper.isRemoteRoute("192.168.1.50", false, false, false, true));
        // Tailscale CGNAT/ULA stays Remote even if onLinkLocalNetwork were passed as true
        assertTrue(NetHelper.isRemoteRoute("100.64.0.2", false, false, false, true, true));
        assertTrue(NetHelper.isRemoteRoute("fd7a:115c:a1e0::1", false, false, false, true, true));

        // Normalized route/provider overlay classification (e.g. EasyTier 10.126.x inside RFC1918)
        assertTrue(NetHelper.isRemoteRoute("10.126.126.42", false, false, false,
                false, true, MeshRoute.MESH_RELAY, true));
        assertTrue(NetHelper.isRemoteRoute("10.126.126.42", false, false, false,
                false, true, null, true));
        // Active loopback wins over a stale LAN route; real on-link LAN stays LAN.
        assertTrue(NetHelper.isRemoteRoute("127.0.0.1", false, true, false,
                false, false, MeshRoute.LAN, false));
        assertFalse(NetHelper.isRemoteRoute("192.168.1.50", false, false, false,
                false, true, MeshRoute.LAN, false));
        // Empty/nil addresses are non-remote unless loopback-target/VPN metadata applies.
        assertFalse(NetHelper.isRemoteRoute("", false, false, false,
                false, false, MeshRoute.MESH_RELAY, false));
        assertFalse(NetHelper.isRemoteRoute(null, false, false, false,
                false, false, MeshRoute.MESH_RELAY, false));
        assertTrue(NetHelper.isRemoteRoute("", false, false, true,
                false, false, MeshRoute.MESH_RELAY, false));
        assertTrue(NetHelper.isRemoteRoute(null, false, false, false,
                true, false, MeshRoute.MESH_RELAY, false));
        // Non-active loopback is not remote even with a stale mesh route.
        assertFalse(NetHelper.isRemoteRoute("127.0.0.1", false, false, false,
                false, false, MeshRoute.MESH_RELAY, false));
    }

    @Test
    public void matchesOnLinkLocalSubnetsWithoutDnsForSplitTunnelVpn() {
        byte[] homeWifiV4 = NetHelper.parseNumericIpAddress("192.168.1.42");
        byte[] homeWifiUla = NetHelper.parseNumericIpAddress("fd12:3456:789a::10");
        byte[] cafeWifiV4 = NetHelper.parseNumericIpAddress("192.168.50.10");

        List<NetHelper.SubnetPrefix> homeSubnets = Arrays.asList(
                new NetHelper.SubnetPrefix(homeWifiV4, 24),
                new NetHelper.SubnetPrefix(homeWifiUla, 64));
        List<NetHelper.SubnetPrefix> cafeSubnets = Collections.singletonList(
                new NetHelper.SubnetPrefix(cafeWifiV4, 24));

        // Home Wi-Fi + split-tunnel VPN (Clash / AdGuard / official Tailscale) -> on-link LAN
        boolean homeOnLink = NetHelper.isOnLinkLocalAddress("192.168.1.50", homeSubnets, true);
        assertTrue(homeOnLink);
        assertFalse(NetHelper.isRemoteRoute("192.168.1.50", false, false, false, true, homeOnLink));

        // IPv4-mapped IPv6 and ULA/link-local IPv6 on home Wi-Fi -> on-link LAN
        assertTrue(NetHelper.isOnLinkLocalAddress("::ffff:192.168.1.50", homeSubnets, true));
        assertTrue(NetHelper.isOnLinkLocalAddress("[fd12:3456:789a::55]", homeSubnets, true));
        assertTrue(NetHelper.isOnLinkLocalAddress("[fe80::1%wlan0]", homeSubnets, true));

        // mDNS *.local with active non-VPN Wi-Fi -> on-link LAN; without active Wi-Fi -> off-link
        assertTrue(NetHelper.isOnLinkLocalAddress("MacBook.local", homeSubnets, true));
        assertFalse(NetHelper.isOnLinkLocalAddress("MacBook.local", Collections.emptyList(), false));

        // Away Wi-Fi (different subnet) + VPN reaching home 192.168.1.50 -> off-link -> Remote
        boolean cafeOnLink = NetHelper.isOnLinkLocalAddress("192.168.1.50", cafeSubnets, true);
        assertFalse(cafeOnLink);
        assertTrue(NetHelper.isRemoteRoute("192.168.1.50", false, false, false, true, cafeOnLink));

        // 5G cellular (no Wi-Fi/Ethernet) + VPN reaching home 192.168.1.50 -> off-link -> Remote
        boolean cellularOnLink = NetHelper.isOnLinkLocalAddress("192.168.1.50", Collections.emptyList(), false);
        assertFalse(cellularOnLink);
        assertTrue(NetHelper.isRemoteRoute("192.168.1.50", false, false, false, true, cellularOnLink));

        // Non-.local single-label hostname (e.g. Tailscale MagicDNS) is not assumed on-link under VPN
        boolean magicDnsOnLink = NetHelper.isOnLinkLocalAddress("gaming-pc", homeSubnets, true);
        assertFalse(magicDnsOnLink);
        assertTrue(NetHelper.isRemoteRoute("gaming-pc", false, false, false, true, magicDnsOnLink));

        // Tailscale IPs, link-local 169.254.0.0/16, and default /0 routes never match as on-link LAN
        assertFalse(NetHelper.isOnLinkLocalAddress("100.64.0.2", homeSubnets, true));
        assertFalse(NetHelper.isOnLinkLocalAddress("fd7a:115c:a1e0::1", homeSubnets, true));
        assertFalse(NetHelper.isOnLinkLocalAddress("169.254.22.10", homeSubnets, true));
        assertFalse(NetHelper.prefixMatches(homeWifiV4, new byte[]{0, 0, 0, 0}, 0));
    }

    @Test
    public void staleLanRouteDoesNotOverrideOverlayOrOffLinkVpnAndLinkLocalIsExcluded() {
        // Stale MeshRoute.LAN must NEVER override 5G+VPN off-link private IP, Tailscale IP, or provider overlay
        assertTrue(NetHelper.isRemoteRoute("192.168.1.50", false, false, false,
                true, false, MeshRoute.LAN, false));
        assertTrue(NetHelper.isRemoteRoute("100.64.1.9", false, false, false,
                false, false, MeshRoute.LAN, false));
        assertTrue(NetHelper.isRemoteRoute("fd7a:115c:a1e0::1", false, false, false,
                false, false, MeshRoute.LAN, false));
        assertTrue(NetHelper.isRemoteRoute("10.126.126.42", false, false, false,
                false, true, MeshRoute.LAN, true));

        // Split-tunnel VPN on home Wi-Fi (onLinkLocalNetwork == true) with real LAN route stays LAN
        assertFalse(NetHelper.isRemoteRoute("192.168.1.50", false, false, false,
                true, true, MeshRoute.LAN, false));

        // Link-local 169.254.0.0/16 is excluded from LAN classification
        assertTrue(NetHelper.isRemoteRoute("169.254.22.10", false, false, false,
                false, false, null, false));
    }

    @Test
    public void computerManagerLanCandidateGuardsExcludeLinkLocalAndOffLinkVpn() {
        // Link-local 169.254.0.0/16 is rejected for both LAN local/manual and WAN fallback
        assertFalse(ComputerManagerService.isLanLocalProbeCandidate("169.254.22.10", false, false, true));
        assertFalse(ComputerManagerService.isLanManualProbeCandidate("169.254.22.10", false, false, true));
        assertFalse(ComputerManagerService.isOffLinkVpnFallbackCandidate("169.254.22.10", false));

        // 5G + VPN (vpnActive == true, onLinkLocal == false): private IPs are NOT LAN candidates,
        // but remain eligible for WAN fallback after Tailscale if needed.
        assertFalse(ComputerManagerService.isLanLocalProbeCandidate("192.168.1.50", false, true, false));
        assertFalse(ComputerManagerService.isLanManualProbeCandidate("192.168.1.50", false, true, false));
        assertTrue(ComputerManagerService.isOffLinkVpnFallbackCandidate("192.168.1.50", false));

        // Split-tunnel VPN on home Wi-Fi (vpnActive == true, onLinkLocal == true): LAN probing allowed.
        assertTrue(ComputerManagerService.isLanLocalProbeCandidate("192.168.1.50", false, true, true));
        assertTrue(ComputerManagerService.isLanManualProbeCandidate("192.168.1.50", false, true, true));

        // Without VPN: private IPs are LAN candidates; known Tailscale / loopback remain excluded.
        assertTrue(ComputerManagerService.isLanLocalProbeCandidate("192.168.1.50", false, false, false));
        assertTrue(ComputerManagerService.isLanManualProbeCandidate("192.168.1.50", false, false, false));
        assertFalse(ComputerManagerService.isLanLocalProbeCandidate("100.64.1.9", true, false, false));
        assertFalse(ComputerManagerService.isLanLocalProbeCandidate("127.0.0.1", false, false, false));
    }

    private static final class InMemorySharedPreferences implements SharedPreferences {
        private final Map<String, Object> data = new HashMap<>();

        @Override
        public Map<String, ?> getAll() {
            return new HashMap<>(data);
        }

        @Override
        public String getString(String key, String defValue) {
            Object v = data.get(key);
            return v instanceof String ? (String) v : defValue;
        }

        @Override
        @SuppressWarnings("unchecked")
        public Set<String> getStringSet(String key, Set<String> defValues) {
            Object v = data.get(key);
            return v instanceof Set ? new HashSet<>((Set<String>) v) : defValues;
        }

        @Override
        public int getInt(String key, int defValue) {
            Object v = data.get(key);
            return v instanceof Integer ? (Integer) v : defValue;
        }

        @Override
        public long getLong(String key, long defValue) {
            Object v = data.get(key);
            return v instanceof Long ? (Long) v : defValue;
        }

        @Override
        public float getFloat(String key, float defValue) {
            Object v = data.get(key);
            return v instanceof Float ? (Float) v : defValue;
        }

        @Override
        public boolean getBoolean(String key, boolean defValue) {
            Object v = data.get(key);
            return v instanceof Boolean ? (Boolean) v : defValue;
        }

        @Override
        public boolean contains(String key) {
            return data.containsKey(key);
        }

        @Override
        public Editor edit() {
            return new Editor() {
                private final Map<String, Object> pending = new HashMap<>();
                private final Set<String> removals = new HashSet<>();
                private boolean clearAll = false;

                @Override
                public Editor putString(String key, String value) {
                    pending.put(key, value);
                    removals.remove(key);
                    return this;
                }

                @Override
                public Editor putStringSet(String key, Set<String> values) {
                    pending.put(key, values != null ? new HashSet<>(values) : null);
                    removals.remove(key);
                    return this;
                }

                @Override
                public Editor putInt(String key, int value) {
                    pending.put(key, value);
                    removals.remove(key);
                    return this;
                }

                @Override
                public Editor putLong(String key, long value) {
                    pending.put(key, value);
                    removals.remove(key);
                    return this;
                }

                @Override
                public Editor putFloat(String key, float value) {
                    pending.put(key, value);
                    removals.remove(key);
                    return this;
                }

                @Override
                public Editor putBoolean(String key, boolean value) {
                    pending.put(key, value);
                    removals.remove(key);
                    return this;
                }

                @Override
                public Editor remove(String key) {
                    removals.add(key);
                    pending.remove(key);
                    return this;
                }

                @Override
                public Editor clear() {
                    clearAll = true;
                    pending.clear();
                    removals.clear();
                    return this;
                }

                @Override
                public boolean commit() {
                    apply();
                    return true;
                }

                @Override
                public void apply() {
                    if (clearAll) {
                        data.clear();
                    }
                    for (String k : removals) {
                        data.remove(k);
                    }
                    for (Map.Entry<String, Object> e : pending.entrySet()) {
                        if (e.getValue() == null) {
                            data.remove(e.getKey());
                        } else {
                            data.put(e.getKey(), e.getValue());
                        }
                    }
                }
            };
        }

        @Override
        public void registerOnSharedPreferenceChangeListener(OnSharedPreferenceChangeListener listener) {}

        @Override
        public void unregisterOnSharedPreferenceChangeListener(OnSharedPreferenceChangeListener listener) {}
    }
}
