package com.limelight;

import com.limelight.easytier.EasyTierInviteCodec;
import com.limelight.easytier.EasyTierManager;
import com.limelight.easytier.EasyTierNative;
import com.limelight.easytier.EasyTierProvider;
import com.limelight.easytier.EasyTierState;
import com.limelight.network.MeshProvider;
import com.limelight.network.MeshRoute;
import com.limelight.network.NetworkRouter;
import com.limelight.network.RouteArbitrator;
import com.limelight.tailscale.TailscaleProvider;

import org.junit.Test;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collection;
import java.util.Collections;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertNotNull;
import static org.junit.Assert.assertTrue;

public class EasyTierProviderRouterTest {

    private static final class InMemoryBindingStorage implements NetworkRouter.BindingStorage {
        String v2Json = "";

        @Override public String readV2Json() { return v2Json; }
        @Override public void writeV2Json(String json) { v2Json = json; }
        @Override public String readLegacyTailscaleJson() { return ""; }
    }

    private static final class InMemoryConfigStore implements EasyTierManager.ConfigStore {
        final Map<String, Object> map = new HashMap<>();

        @Override
        public boolean getBoolean(String key, boolean defaultValue) {
            Object v = map.get(key);
            return v instanceof Boolean ? (Boolean) v : defaultValue;
        }

        @Override
        public void putBoolean(String key, boolean value) {
            map.put(key, value);
        }

        @Override
        public String getString(String key, String defaultValue) {
            Object v = map.get(key);
            return v instanceof String ? (String) v : defaultValue;
        }

        @Override
        public void putString(String key, String value) {
            map.put(key, value);
        }
    }

    private static class FakeEasyTierBackend implements EasyTierManager.NativeBackend {
        boolean available = true;
        final List<String> events;
        String currentStateJson = "{\"phase\":\"stopped\",\"signalingConnected\":false,\"ip\":\"\",\"peers\":[]}";
        boolean proxying = false;
        EasyTierNative.StateListener listener;

        FakeEasyTierBackend(List<String> events) {
            this.events = events;
        }

        @Override public boolean isAvailable() { return available; }
        @Override public String getLoadError() { return available ? "" : "mock unavailable"; }
        @Override public long create(String stateDir, EasyTierNative.StateListener listener) {
            this.listener = listener;
            return 42L;
        }
        @Override public String start(long handle, String configJson) {
            events.add("easytier:start");
            currentStateJson = "{"
                    + "\"phase\":\"running\",\"signalingConnected\":true,\"ip\":\"10.126.126.4\","
                    + "\"cidr\":\"10.126.126.0/24\",\"hostname\":\"test-sl-android\",\"connectionMode\":\"direct\","
                    + "\"peers\":[{\"id\":\"et-1\",\"hostname\":\"HomePC-sl-server\",\"ip\":\"10.126.126.2\","
                    + "\"online\":true,\"isSideLantern\":true,\"basePort\":47989,\"hasDiscoveredBasePort\":true,"
                    + "\"uniqueId\":\"HOST-UUID-1\",\"connectionMode\":\"direct\",\"directIpFamily\":\"ipv6\",\"rttMs\":11}]}";
            return null;
        }
        @Override public void stop(long handle) {
            events.add("easytier:stop");
            proxying = false;
            currentStateJson = "{\"phase\":\"stopped\",\"signalingConnected\":false,\"ip\":\"\",\"peers\":[]}";
        }
        @Override public void destroy(long handle) {
            events.add("easytier:destroy");
            proxying = false;
        }
        @Override public String stateJson(long handle) { return currentStateJson; }
        @Override public void refreshPeers(long handle) {}
        @Override public void warmupPeers(long handle, String ipsJson) {}
        @Override public String waitForDirect(long handle, String targetIp, int timeoutMs) { return "direct"; }
        @Override public boolean probeHost(long handle, String targetIp, int basePort, int timeoutMs) { return true; }
        @Override public String selectTarget(long handle, String targetIp, int basePort) {
            proxying = true;
            events.add("easytier:select:" + targetIp + ":" + basePort);
            return null;
        }
        @Override public void clearTarget(long handle) {
            proxying = false;
            events.add("easytier:clear");
        }
        @Override public boolean isProxyingLoopback(long handle) { return proxying; }
    }

    private static final class StubTailscaleProvider implements MeshProvider {
        final List<String> events;
        boolean proxying = false;

        StubTailscaleProvider(List<String> events) {
            this.events = events;
        }

        @Override public String getId() { return TailscaleProvider.PROVIDER_ID; }
        @Override public String getDisplayName() { return "Tailscale"; }
        @Override public MeshRoute.AuthType getAuthType() { return MeshRoute.AuthType.OAUTH; }
        @Override public boolean supportsRelay() { return true; }
        @Override public boolean supportsPeerDiscovery() { return true; }
        @Override public int getMtuPacketCap() { return MeshRoute.DEFAULT_MTU_PACKET_CAP; }
        @Override public int getRelayPreferenceRank() { return 100; }
        @Override public boolean isEnabled() { return true; }
        @Override public MeshRoute.Phase getPhase() { return MeshRoute.Phase.RUNNING; }
        @Override public String getSelfIp() { return "100.64.0.1"; }
        @Override public List<MeshRoute.Peer> getPeers() { return Collections.emptyList(); }
        @Override public void startIfEnabled() {}
        @Override public void setEnabled(boolean enabled) {}
        @Override public void resumeIfNeeded() {}
        @Override public void refreshPeers() {}
        @Override public void warmupPeers(Collection<String> targetIps) {}
        @Override public String waitForDirect(String targetIp, int timeoutMs) { return MeshRoute.MODE_RELAY; }
        @Override public String getConnectionMode(String targetIp) { return MeshRoute.MODE_RELAY; }
        @Override public boolean isOverlayAddress(String addressPortString) { return addressPortString.startsWith("100."); }
        @Override public boolean probeHost(String targetIp, int basePort, int timeoutMs) { return true; }
        @Override public boolean selectTarget(String targetIp, int basePort) {
            proxying = true;
            events.add("tailscale:select:" + targetIp + ":" + basePort);
            return true;
        }
        @Override public void clearTarget() {
            proxying = false;
            events.add("tailscale:clear");
        }
        @Override public boolean isProxyingLoopback() { return proxying; }
    }

    @Test
    public void providerMetadataAndDualProviderArbitrationRespectHierarchy() {
        List<String> events = new ArrayList<>();
        NetworkRouter router = new NetworkRouter(new InMemoryBindingStorage());
        InMemoryConfigStore store = new InMemoryConfigStore();
        FakeEasyTierBackend backend = new FakeEasyTierBackend(events);
        EasyTierManager etManager = new EasyTierManager(store, backend, router, "/tmp/et", "pixel-sl-android", Runnable::run);
        EasyTierProvider etProvider = new EasyTierProvider(etManager);
        StubTailscaleProvider tsProvider = new StubTailscaleProvider(events);

        router.registerProvider(tsProvider);
        router.registerProvider(etProvider);

        assertEquals("easytier", etProvider.getId());
        assertEquals("EasyTier", etProvider.getDisplayName());
        assertEquals(MeshRoute.AuthType.SHARED_SECRET, etProvider.getAuthType());
        assertTrue(etProvider.supportsRelay());
        assertTrue(etProvider.supportsPeerDiscovery());
        assertEquals(MeshRoute.DEFAULT_MTU_PACKET_CAP, etProvider.getMtuPacketCap());
        assertEquals(50, etProvider.getRelayPreferenceRank());
        assertTrue(tsProvider.getRelayPreferenceRank() > etProvider.getRelayPreferenceRank());

        // Import invite token so EasyTier starts and exposes peers with uniqueId
        String token = EasyTierInviteCodec.encode("sl-test1234567890", "secret1234567890secret1234567890",
                Collections.singletonList("tcp://node.example.com:11010"));
        etManager.importInviteToken(token);

        assertEquals(MeshRoute.Phase.RUNNING, etProvider.getPhase());
        List<MeshRoute.Peer> meshPeers = etProvider.getPeers();
        assertEquals(1, meshPeers.size());
        assertEquals("HOST-UUID-1", meshPeers.get(0).uniqueId);
        assertEquals(11, meshPeers.get(0).rttMs);

        // Arbitration: EasyTier Direct beats Tailscale Relay
        MeshRoute.Candidate tsRelay = new MeshRoute.Candidate(
                TailscaleProvider.PROVIDER_ID, null, true, MeshRoute.MODE_RELAY, "hkg", 90, tsProvider.getRelayPreferenceRank());
        MeshRoute.Candidate etDirect = new MeshRoute.Candidate(
                EasyTierProvider.PROVIDER_ID, meshPeers.get(0), true, MeshRoute.MODE_DIRECT, "", 11, etProvider.getRelayPreferenceRank());
        MeshRoute.Decision d1 = RouteArbitrator.arbitrate(false, Arrays.asList(tsRelay, etDirect), true, TailscaleProvider.PROVIDER_ID);
        assertEquals(MeshRoute.MESH_DIRECT, d1.route);
        assertEquals(EasyTierProvider.PROVIDER_ID, d1.providerId);

        // Arbitration: Tailscale Relay (rank 100) beats EasyTier Relay (rank 50)
        MeshRoute.Candidate etRelay = new MeshRoute.Candidate(
                EasyTierProvider.PROVIDER_ID, meshPeers.get(0), true, MeshRoute.MODE_RELAY, "my-node", 25, etProvider.getRelayPreferenceRank());
        MeshRoute.Decision d2 = RouteArbitrator.arbitrate(false, Arrays.asList(etRelay, tsRelay), true, EasyTierProvider.PROVIDER_ID);
        assertEquals(MeshRoute.MESH_RELAY, d2.route);
        assertEquals(TailscaleProvider.PROVIDER_ID, d2.providerId);
    }

    @Test
    public void singleLoopbackSlotHandoffClearsPreviousProviderBeforeSelectingNext() {
        List<String> events = new ArrayList<>();
        NetworkRouter router = new NetworkRouter(new InMemoryBindingStorage());
        InMemoryConfigStore store = new InMemoryConfigStore();
        FakeEasyTierBackend backend = new FakeEasyTierBackend(events);
        EasyTierManager etManager = new EasyTierManager(store, backend, router, "/tmp/et", "pixel-sl-android", Runnable::run);
        EasyTierProvider etProvider = new EasyTierProvider(etManager);
        StubTailscaleProvider tsProvider = new StubTailscaleProvider(events);

        router.registerProvider(tsProvider);
        router.registerProvider(etProvider);

        etManager.setCustomPeers(Collections.singletonList("tcp://node.example.com:11010"));
        assertTrue(etManager.setEnabled(true));
        events.clear();

        // 1. Mount Tailscale on 127.0.0.1
        assertTrue(router.selectTarget("HOST-UUID-1", TailscaleProvider.PROVIDER_ID, "100.64.0.9", 47989));
        // 2. Switch to EasyTier -> Tailscale MUST clearTarget() before EasyTier selectTarget()
        assertTrue(router.selectTarget("HOST-UUID-1", EasyTierProvider.PROVIDER_ID, "10.126.126.2", 47989));
        // 3. Switch back to Tailscale -> EasyTier MUST clearTarget() before Tailscale selectTarget()
        assertTrue(router.selectTarget("HOST-UUID-1", TailscaleProvider.PROVIDER_ID, "100.64.0.9", 47989));

        assertEquals(Arrays.asList(
                "tailscale:select:100.64.0.9:47989",
                "tailscale:clear",
                "easytier:select:10.126.126.2:47989",
                "easytier:clear",
                "tailscale:select:100.64.0.9:47989"
        ), events);
    }

    @Test
    public void uniqueIdBindingDeduplicatesExistingPairedHostWithoutRePairing() {
        NetworkRouter router = new NetworkRouter(new InMemoryBindingStorage());
        // Host already paired and bound under Tailscale with canonical UUID "Host-UUID-ABC"
        router.bindHost("Host-UUID-ABC", new MeshRoute.HostBinding(
                TailscaleProvider.PROVIDER_ID, "100.64.0.2", "ts-peer-1", "HomePC-sl-server", 47989));

        EasyTierState.Peer discovered = new EasyTierState.Peer(
                "et-peer-9", "HomePC-sl-server", "10.126.126.2", "windows",
                true, true, 48010, true, "host-uuid-abc", "direct", "ipv6", "", 7);

        int count = EasyTierManager.bindDiscoveredPeersByUniqueId(
                Collections.singletonList("Host-UUID-ABC"),
                Collections.singletonList(discovered),
                router);
        assertEquals(1, count);

        // Both Tailscale and EasyTier bindings now coexist under the single canonical UUID (zero duplicate host!)
        Map<String, MeshRoute.HostBinding> all = router.getAllBindings("Host-UUID-ABC");
        assertEquals(2, all.size());
        assertNotNull(all.get(TailscaleProvider.PROVIDER_ID));
        MeshRoute.HostBinding etBinding = all.get(EasyTierProvider.PROVIDER_ID);
        assertNotNull(etBinding);
        assertEquals("10.126.126.2", etBinding.peerIp);
        assertEquals("et-peer-9", etBinding.peerId);
        assertEquals(48010, etBinding.basePort);
    }

    @Test
    public void byoNodeEnforcementAndGracefulJvmFallbackWithoutNativeLibrary() {
        // Stale enabled=true with empty peers is auto-disabled on init
        InMemoryConfigStore store = new InMemoryConfigStore();
        store.putBoolean(EasyTierManager.KEY_ENABLED, true);
        NetworkRouter router = new NetworkRouter(new InMemoryBindingStorage());

        // Real JNI backend on host JVM (no libeasytier_mobile.so loaded) must fail gracefully, never throw!
        assertFalse(EasyTierNative.isNativeAvailable());
        EasyTierManager mgr = new EasyTierManager(store, null, router, "/tmp/et", "jvm-test", Runnable::run);

        assertFalse("Stale enabled=true with empty peers must be disabled", mgr.isEnabled());
        assertTrue("Auto-generated networkName should start with sl-", mgr.getNetworkName().startsWith("sl-"));
        assertEquals(32, mgr.getNetworkSecret().length());

        // Refuses enabling when customPeers is empty
        assertFalse(mgr.setEnabled(true));
        assertFalse(mgr.isEnabled());

        // Adding a valid node and enabling on JVM without native .so enters clean ERROR state instead of crashing
        mgr.setCustomPeers(Collections.singletonList("tcp://[240e:1234::1]:11010"));
        assertTrue(mgr.setEnabled(true));
        assertEquals(EasyTierState.Phase.ERROR, mgr.getState().phase);
        assertFalse(mgr.getState().isConnected());
        assertFalse(mgr.probeHost("10.126.126.2", 47989, 500));
        assertFalse(mgr.isProxyingLoopback());
    }

    @Test
    public void networkRouterRecordActiveTargetPreservesUuidWhenNullOrEmptyForSameProviderAndIp() {
        NetworkRouter router = new NetworkRouter(new InMemoryBindingStorage());

        router.recordActiveTarget("HOST-UUID-42", EasyTierProvider.PROVIDER_ID, "10.126.126.2");
        assertEquals("HOST-UUID-42", router.getActiveTargetUuid());
        assertEquals(EasyTierProvider.PROVIDER_ID, router.getActiveProviderId());
        assertEquals("10.126.126.2", router.getActiveTargetIp());

        // Refresh/poll emitting null or empty hostUuid for the SAME provider + IP MUST preserve UUID.
        router.recordActiveTarget(null, EasyTierProvider.PROVIDER_ID, "10.126.126.2");
        assertEquals("HOST-UUID-42", router.getActiveTargetUuid());

        router.recordActiveTarget("", EasyTierProvider.PROVIDER_ID, "10.126.126.2");
        assertEquals("HOST-UUID-42", router.getActiveTargetUuid());

        // Switching to a different IP with empty UUID clears the previous UUID cleanly.
        router.recordActiveTarget("", EasyTierProvider.PROVIDER_ID, "10.126.126.9");
        assertEquals("", router.getActiveTargetUuid());
        assertEquals("10.126.126.9", router.getActiveTargetIp());
    }

    @Test
    public void easyTierProviderIsProxyingLoopbackIsLockFreeAndNeverCallsJni() {
        List<String> events = new ArrayList<>();
        NetworkRouter router = new NetworkRouter(new InMemoryBindingStorage());
        InMemoryConfigStore store = new InMemoryConfigStore();
        EasyTierManager.NativeBackend noJniProxyBackend = new EasyTierManager.NativeBackend() {
            final FakeEasyTierBackend delegate = new FakeEasyTierBackend(events);
            @Override public boolean isAvailable() { return delegate.isAvailable(); }
            @Override public String getLoadError() { return delegate.getLoadError(); }
            @Override public long create(String stateDir, EasyTierNative.StateListener listener) {
                return delegate.create(stateDir, listener);
            }
            @Override public String start(long handle, String configJson) { return delegate.start(handle, configJson); }
            @Override public void stop(long handle) { delegate.stop(handle); }
            @Override public void destroy(long handle) { delegate.destroy(handle); }
            @Override public String stateJson(long handle) { return delegate.stateJson(handle); }
            @Override public void refreshPeers(long handle) { delegate.refreshPeers(handle); }
            @Override public void warmupPeers(long handle, String ipsJson) { delegate.warmupPeers(handle, ipsJson); }
            @Override public String waitForDirect(long handle, String targetIp, int timeoutMs) {
                return delegate.waitForDirect(handle, targetIp, timeoutMs);
            }
            @Override public boolean probeHost(long handle, String targetIp, int basePort, int timeoutMs) {
                return delegate.probeHost(handle, targetIp, basePort, timeoutMs);
            }
            @Override public String selectTarget(long handle, String targetIp, int basePort) {
                return delegate.selectTarget(handle, targetIp, basePort);
            }
            @Override public void clearTarget(long handle) { delegate.clearTarget(handle); }
            @Override public boolean isProxyingLoopback(long handle) {
                throw new AssertionError("EasyTierProvider.isProxyingLoopback() must NEVER call JNI");
            }
        };

        EasyTierManager etManager = new EasyTierManager(store, noJniProxyBackend, router, "/tmp/et", "pixel-sl-android", Runnable::run);
        EasyTierProvider etProvider = new EasyTierProvider(etManager);
        etManager.setCustomPeers(Collections.singletonList("tcp://node.example.com:11010"));
        assertTrue(etManager.setEnabled(true));

        assertFalse(etProvider.isProxyingLoopback());
        assertTrue(etProvider.selectTarget("10.126.126.2", 47989));
        assertTrue(etProvider.isProxyingLoopback());
        etProvider.clearTarget();
        assertFalse(etProvider.isProxyingLoopback());
    }

    @Test
    public void bidirectionalTailscaleEasyTierSwitchingPreventsHijack() {
        List<String> events = new ArrayList<>();
        NetworkRouter router = new NetworkRouter(new InMemoryBindingStorage());
        InMemoryConfigStore store = new InMemoryConfigStore();
        FakeEasyTierBackend backend = new FakeEasyTierBackend(events);
        EasyTierManager etManager = new EasyTierManager(store, backend, router, "/tmp/et", "pixel-sl-android", Runnable::run);
        EasyTierProvider etProvider = new EasyTierProvider(etManager);
        StubTailscaleProvider tsProvider = new StubTailscaleProvider(events);

        router.registerProvider(tsProvider);
        router.registerProvider(etProvider);
        etManager.setCustomPeers(Collections.singletonList("tcp://node.example.com:11010"));
        assertTrue(etManager.setEnabled(true));

        String uuid = "HOST-UUID-SWITCH";

        // 1. Tailscale explicitly mounts & owns the host.
        assertTrue(router.selectTarget(uuid, TailscaleProvider.PROVIDER_ID, "100.64.0.9", 47989));
        router.setHostRoute(uuid, MeshRoute.MESH_RELAY, TailscaleProvider.PROVIDER_ID, "hkg");
        assertEquals(TailscaleProvider.PROVIDER_ID, router.getHostProviderId(uuid));
        assertEquals(TailscaleProvider.PROVIDER_ID, router.getActiveProviderId());

        // 2. EasyTier explicitly mounts & takes ownership.
        assertTrue(router.selectTarget(uuid, EasyTierProvider.PROVIDER_ID, "10.126.126.2", 47989));
        router.setHostRoute(uuid, MeshRoute.MESH_DIRECT, EasyTierProvider.PROVIDER_ID, "");
        assertEquals(EasyTierProvider.PROVIDER_ID, router.getHostProviderId(uuid));
        assertEquals(EasyTierProvider.PROVIDER_ID, router.getActiveProviderId());

        // 3. Passive Tailscale polling (setHostRouteForProvider with ownerProviderId="tailscale")
        //    MUST NOT hijack ownership away from EasyTier!
        assertFalse(router.setHostRouteForProvider(
                uuid, MeshRoute.MESH_RELAY, TailscaleProvider.PROVIDER_ID, "hkg", TailscaleProvider.PROVIDER_ID));
        assertEquals(EasyTierProvider.PROVIDER_ID, router.getHostProviderId(uuid));
        assertEquals(MeshRoute.MESH_DIRECT, router.getHostRoute(uuid));

        // 4. Tailscale explicitly mounts again (unconditional router.setHostRoute) -> cleanly takes
        //    back ownership without being stuck on EasyTier!
        assertTrue(router.selectTarget(uuid, TailscaleProvider.PROVIDER_ID, "100.64.0.9", 47989));
        router.setHostRoute(uuid, MeshRoute.MESH_DIRECT, TailscaleProvider.PROVIDER_ID, "");
        assertEquals(TailscaleProvider.PROVIDER_ID, router.getHostProviderId(uuid));
        assertEquals(TailscaleProvider.PROVIDER_ID, router.getActiveProviderId());
        assertEquals(MeshRoute.MESH_DIRECT, router.getHostRoute(uuid));
    }

    @Test
    public void needsRecoveryForcesRestartEvenWhenStaleStateReportsConnected() {
        List<String> events = new ArrayList<>();
        NetworkRouter router = new NetworkRouter(new InMemoryBindingStorage());
        InMemoryConfigStore store = new InMemoryConfigStore();
        FakeEasyTierBackend backend = new FakeEasyTierBackend(events);
        EasyTierManager etManager = new EasyTierManager(store, backend, router, "/tmp/et", "pixel-sl-android", Runnable::run);

        etManager.setCustomPeers(Collections.singletonList("tcp://node.example.com:11010"));
        assertTrue(etManager.setEnabled(true));
        assertTrue(etManager.getState().isConnected());
        events.clear();

        // Simulate network change / long background setting needsRecovery while stale state is still connected.
        etManager.markNeedsRecovery();
        assertTrue(etManager.isNeedsRecovery());
        assertTrue(etManager.recoverIfNeededBlocking());
        assertFalse(etManager.isNeedsRecovery());
        assertEquals(Arrays.asList("easytier:stop", "easytier:start"), events);
    }

    @Test
    public void nativeCallbackDispatchesAsyncWithoutDeadlockingSelectTargetAndDestroyStopsFirst() {
        List<String> events = new ArrayList<>();
        NetworkRouter router = new NetworkRouter(new InMemoryBindingStorage());
        InMemoryConfigStore store = new InMemoryConfigStore();
        FakeEasyTierBackend reentrantBackend = new FakeEasyTierBackend(events) {
            @Override
            public String selectTarget(long handle, String targetIp, int basePort) {
                String res = super.selectTarget(handle, targetIp, basePort);
                // Simulate Rust CallbackSlot synchronously emitting state while NetworkRouter.targetLock is held!
                if (listener != null) {
                    listener.onStateChanged(currentStateJson);
                }
                return res;
            }
        };

        EasyTierManager etManager = new EasyTierManager(store, reentrantBackend, router, "/tmp/et", "pixel-sl-android", Runnable::run);
        EasyTierProvider etProvider = new EasyTierProvider(etManager);
        router.registerProvider(etProvider);

        etManager.setCustomPeers(Collections.singletonList("tcp://node.example.com:11010"));
        assertTrue(etManager.setEnabled(true));
        events.clear();

        // Must complete without AB-BA deadlock between NetworkRouter.targetLock and EasyTierManager state handling.
        assertTrue(router.selectTarget("HOST-UUID-1", EasyTierProvider.PROVIDER_ID, "10.126.126.2", 47989));
        assertEquals("10.126.126.2", router.getActiveTargetIp());

        events.clear();
        etManager.destroy();
        assertEquals(Arrays.asList("easytier:stop", "easytier:destroy"), events);
        assertFalse(etManager.isProxyingLoopback());
        assertFalse(etManager.probeHost("10.126.126.2", 47989, 500));
    }
}
