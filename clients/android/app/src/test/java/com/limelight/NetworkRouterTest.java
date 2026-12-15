package com.limelight;

import com.limelight.network.MeshProvider;
import com.limelight.network.MeshRoute;
import com.limelight.network.NetworkRouter;
import com.limelight.network.RouteArbitrator;
import com.limelight.nvstream.http.NvHTTP;
import com.limelight.tailscale.TailscaleFastP2pHelper;
import com.limelight.tailscale.TailscaleState;
import com.limelight.utils.NetHelper;

import org.junit.Test;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collection;
import java.util.Collections;
import java.util.List;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertNotNull;
import static org.junit.Assert.assertNull;
import static org.junit.Assert.assertTrue;

public class NetworkRouterTest {

    private static final class InMemoryStorage implements NetworkRouter.BindingStorage {
        String v2Json = "";
        String legacyJson = "";

        @Override
        public String readV2Json() {
            return v2Json;
        }

        @Override
        public void writeV2Json(String json) {
            v2Json = json;
        }

        @Override
        public String readLegacyTailscaleJson() {
            return legacyJson;
        }
    }

    private static class FakeProvider implements MeshProvider {
        private final String id;
        private final int relayRank;
        private final List<String> events;
        private boolean proxying = false;
        String connectionMode = MeshRoute.MODE_DIRECT;
        String waitForDirectMode = MeshRoute.MODE_DIRECT;
        String overlayPrefix = "";
        int lastWaitTimeoutMs = -1;
        boolean enabled = true;
        MeshRoute.Phase phase = MeshRoute.Phase.RUNNING;

        FakeProvider(String id, int relayRank, List<String> events) {
            this.id = id;
            this.relayRank = relayRank;
            this.events = events;
        }

        @Override public String getId() { return id; }
        @Override public String getDisplayName() { return id; }
        @Override public MeshRoute.AuthType getAuthType() { return MeshRoute.AuthType.OAUTH; }
        @Override public boolean supportsRelay() { return true; }
        @Override public boolean supportsPeerDiscovery() { return true; }
        @Override public int getMtuPacketCap() { return MeshRoute.DEFAULT_MTU_PACKET_CAP; }
        @Override public int getRelayPreferenceRank() { return relayRank; }
        @Override public boolean isEnabled() { return enabled; }
        @Override public MeshRoute.Phase getPhase() { return phase; }
        @Override public String getSelfIp() { return "100.64.0.1"; }
        @Override public List<MeshRoute.Peer> getPeers() { return Collections.emptyList(); }
        @Override public void startIfEnabled() {}
        @Override public void setEnabled(boolean enabled) {}
        @Override public void resumeIfNeeded() {}
        @Override public void refreshPeers() {}
        @Override public void warmupPeers(Collection<String> targetIps) {}
        @Override public String waitForDirect(String targetIp, int timeoutMs) {
            lastWaitTimeoutMs = timeoutMs;
            return waitForDirectMode;
        }
        @Override public String getConnectionMode(String targetIp) { return connectionMode; }
        @Override public boolean isOverlayAddress(String addressPortString) {
            return overlayPrefix != null && !overlayPrefix.isEmpty()
                    && addressPortString != null && addressPortString.startsWith(overlayPrefix);
        }
        @Override public boolean probeHost(String targetIp, int basePort, int timeoutMs) { return true; }
        @Override public boolean selectTarget(String targetIp, int basePort) {
            proxying = true;
            events.add(id + ":select:" + targetIp + ":" + basePort);
            return true;
        }
        @Override public void clearTarget() {
            proxying = false;
            events.add(id + ":clear");
        }
        @Override public boolean isProxyingLoopback() { return proxying; }
    }

    @Test
    public void routeArbitratorEnforcesPriorityAndTieBreakers() {
        MeshRoute.Candidate tsRelay = new MeshRoute.Candidate("tailscale", null, true, "relay", "hkg", 80, 100);
        MeshRoute.Candidate etDirect = new MeshRoute.Candidate("easytier", null, true, "direct", "", 18, 10);
        MeshRoute.Candidate tsDirectSlow = new MeshRoute.Candidate("tailscale", null, true, "direct", "", 42, 100);
        MeshRoute.Candidate etRelay = new MeshRoute.Candidate("easytier", null, true, "relay", "pub", 120, 10);

        // 1. LAN always wins
        MeshRoute.Decision lan = RouteArbitrator.arbitrate(true, Collections.singletonList(etDirect), true, "easytier");
        assertEquals(MeshRoute.LAN, lan.route);

        // 2. Direct from Provider B beats Relay from Provider A
        MeshRoute.Decision directBeatsRelay = RouteArbitrator.arbitrate(false, Arrays.asList(tsRelay, etDirect), true, "tailscale");
        assertEquals(MeshRoute.MESH_DIRECT, directBeatsRelay.route);
        assertEquals("easytier", directBeatsRelay.providerId);

        // 3. Lowest positive RTT wins among Direct candidates
        MeshRoute.Decision lowestRtt = RouteArbitrator.arbitrate(false, Arrays.asList(tsDirectSlow, etDirect), false, "tailscale");
        assertEquals(MeshRoute.MESH_DIRECT, lowestRtt.route);
        assertEquals("easytier", lowestRtt.providerId);

        // 4. Higher relayPreferenceRank wins among Relay candidates
        MeshRoute.Decision relayRank = RouteArbitrator.arbitrate(false, Arrays.asList(etRelay, tsRelay), false, "");
        assertEquals(MeshRoute.MESH_RELAY, relayRank.route);
        assertEquals("tailscale", relayRank.providerId);
        assertEquals("hkg", relayRank.relay);

        // 5. WAN fallback when no online mesh candidates
        MeshRoute.Decision wan = RouteArbitrator.arbitrate(false, Collections.emptyList(), true, "");
        assertEquals(MeshRoute.WAN, wan.route);

        // 6. Offline when nothing reachable
        MeshRoute.Decision offline = RouteArbitrator.arbitrate(false, Collections.emptyList(), false, "");
        assertEquals(MeshRoute.NONE, offline.route);
    }

    @Test
    public void networkRouterMigratesLegacyTailscaleBindingsAndSwitchesLoopbackSlot() {
        InMemoryStorage storage = new InMemoryStorage();
        storage.legacyJson = "{\"HOST-UUID-1\":{\"ip\":\"100.64.0.10\",\"peerId\":\"node-1\",\"hostname\":\"Studio-sl-server\",\"basePort\":48989}}";

        NetworkRouter router = new NetworkRouter(storage);
        MeshRoute.HostBinding migrated = router.getBinding("HOST-UUID-1", "tailscale");
        assertNotNull(migrated);
        assertEquals("100.64.0.10", migrated.peerIp);
        assertEquals("node-1", migrated.peerId);
        assertEquals(48989, migrated.basePort);

        // Add second provider binding and verify persistence reload preserves both
        router.bindHost("HOST-UUID-1", new MeshRoute.HostBinding("easytier", "10.126.126.1", "et-1", "Studio", 47989));
        NetworkRouter reloaded = new NetworkRouter(storage);
        assertEquals(2, reloaded.getAllBindings("HOST-UUID-1").size());
        assertEquals("100.64.0.10", reloaded.getBinding("HOST-UUID-1", "tailscale").peerIp);
        assertEquals("10.126.126.1", reloaded.getBinding("HOST-UUID-1", "easytier").peerIp);

        // Single loopback slot switching clears previous provider before binding next provider
        List<String> events = new ArrayList<>();
        router.registerProvider(new FakeProvider("tailscale", 100, events));
        router.registerProvider(new FakeProvider("easytier", 10, events));

        assertTrue(router.selectTarget("HOST-UUID-1", "tailscale", "100.64.0.10", 48989));
        assertEquals("tailscale", router.getActiveProviderId());
        assertTrue(router.isAnyProviderProxyingLoopback());

        assertTrue(router.selectTarget("HOST-UUID-1", "easytier", "10.126.126.1", 47989));
        assertEquals("easytier", router.getActiveProviderId());
        assertEquals(Arrays.asList(
                "tailscale:select:100.64.0.10:48989",
                "tailscale:clear",
                "easytier:select:10.126.126.1:47989"), events);

        // Single-provider removal preserves sibling provider bindings
        router.removeBinding("HOST-UUID-1", "tailscale");
        assertNull(router.getBinding("HOST-UUID-1", "tailscale"));
        assertNotNull(router.getBinding("HOST-UUID-1", "easytier"));
    }

    @Test
    public void selectTargetResolvesNullAndEmptyProviderIdWithoutNpeAndClearsPrevious() {
        NetworkRouter router = new NetworkRouter(new InMemoryStorage());
        List<String> events = new ArrayList<>();
        router.registerProvider(new FakeProvider("tailscale", 100, events));
        router.registerProvider(new FakeProvider("easytier", 10, events));

        // Null providerId resolves to first registered provider ("tailscale")
        assertTrue(router.selectTarget("HOST-UUID-1", null, "100.64.0.10", 47989));
        assertEquals("tailscale", router.getActiveProviderId());

        // Switching to easytier must clear tailscale without NPE
        assertTrue(router.selectTarget("HOST-UUID-1", "easytier", "10.126.126.1", 47989));
        assertEquals("easytier", router.getActiveProviderId());

        // Empty providerId resolves to first registered provider ("tailscale") and clears easytier
        assertTrue(router.selectTarget("HOST-UUID-1", "", "100.64.0.11", 47989));
        assertEquals("tailscale", router.getActiveProviderId());

        assertEquals(Arrays.asList(
                "tailscale:select:100.64.0.10:47989",
                "tailscale:clear",
                "easytier:select:10.126.126.1:47989",
                "easytier:clear",
                "tailscale:select:100.64.0.11:47989"), events);
    }

    @Test
    public void selectTargetSerializesConcurrentProviderSwitches() throws Exception {
        NetworkRouter router = new NetworkRouter(new InMemoryStorage());
        List<String> events = new CopyOnWriteArrayList<>();
        AtomicInteger activeInSelect = new AtomicInteger(0);
        AtomicInteger maxConcurrentInSelect = new AtomicInteger(0);

        MeshProvider slowTs = new FakeProvider("tailscale", 100, events) {
            @Override
            public boolean selectTarget(String targetIp, int basePort) {
                int current = activeInSelect.incrementAndGet();
                maxConcurrentInSelect.accumulateAndGet(current, Math::max);
                try {
                    Thread.sleep(40);
                    return super.selectTarget(targetIp, basePort);
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                    return false;
                } finally {
                    activeInSelect.decrementAndGet();
                }
            }
        };
        MeshProvider slowEt = new FakeProvider("easytier", 10, events) {
            @Override
            public boolean selectTarget(String targetIp, int basePort) {
                int current = activeInSelect.incrementAndGet();
                maxConcurrentInSelect.accumulateAndGet(current, Math::max);
                try {
                    Thread.sleep(40);
                    return super.selectTarget(targetIp, basePort);
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                    return false;
                } finally {
                    activeInSelect.decrementAndGet();
                }
            }
        };
        router.registerProvider(slowTs);
        router.registerProvider(slowEt);

        CountDownLatch startLatch = new CountDownLatch(1);
        CountDownLatch doneLatch = new CountDownLatch(2);
        Thread t1 = new Thread(() -> {
            try {
                startLatch.await();
                router.selectTarget("HOST-1", "tailscale", "100.64.0.10", 47989);
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            } finally {
                doneLatch.countDown();
            }
        });
        Thread t2 = new Thread(() -> {
            try {
                startLatch.await();
                router.selectTarget("HOST-2", "easytier", "10.126.126.1", 47989);
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            } finally {
                doneLatch.countDown();
            }
        });
        t1.start();
        t2.start();
        startLatch.countDown();
        assertTrue(doneLatch.await(5, TimeUnit.SECONDS));

        assertEquals(1, maxConcurrentInSelect.get());
        // Exactly one provider must remain proxying loopback and match activeProviderId
        String activeId = router.getActiveProviderId();
        assertTrue("tailscale".equals(activeId) || "easytier".equals(activeId));
        assertEquals("tailscale".equals(activeId), slowTs.isProxyingLoopback());
        assertEquals("easytier".equals(activeId), slowEt.isProxyingLoopback());
    }

    @Test
    public void routerReceivesNormalizedTailscaleRouteSyncAndClears() {
        NetworkRouter router = new NetworkRouter(new InMemoryStorage());
        assertEquals(MeshRoute.NONE, TailscaleState.toMeshRoute(TailscaleState.HostRoute.NONE));
        assertEquals(MeshRoute.LAN, TailscaleState.toMeshRoute(TailscaleState.HostRoute.LAN));
        assertEquals(MeshRoute.MESH_DIRECT,
                TailscaleState.toMeshRoute(TailscaleState.HostRoute.TAILSCALE_DIRECT));
        assertEquals(MeshRoute.MESH_RELAY,
                TailscaleState.toMeshRoute(TailscaleState.HostRoute.TAILSCALE_RELAY));
        assertEquals(MeshRoute.WAN, TailscaleState.toMeshRoute(TailscaleState.HostRoute.WAN));

        // Mirrors TailscaleManager.setHostRoute -> NetworkRouter.setHostRoute sync.
        router.setHostRoute("TS-UUID-1",
                TailscaleState.toMeshRoute(TailscaleState.HostRoute.TAILSCALE_RELAY),
                "tailscale", "hkg");
        assertEquals(MeshRoute.MESH_RELAY, router.getHostRoute("TS-UUID-1"));
        assertEquals("tailscale", router.getHostProviderId("TS-UUID-1"));
        assertEquals("hkg", router.getHostRelay("TS-UUID-1"));
        assertTrue(router.isOverlayRoute("TS-UUID-1"));

        // Relay -> direct provider update flips normalized route and notifies listeners.
        List<String> notified = new ArrayList<>();
        router.addListener(notified::add);
        router.setHostRoute("TS-UUID-1",
                TailscaleState.toMeshRoute(TailscaleState.HostRoute.TAILSCALE_DIRECT),
                "tailscale", "");
        assertEquals(MeshRoute.MESH_DIRECT, router.getHostRoute("TS-UUID-1"));
        assertEquals("", router.getHostRelay("TS-UUID-1"));
        assertEquals(Collections.singletonList("TS-UUID-1"), notified);

        // LAN route sync wins and clearing removes provider/relay metadata.
        router.setHostRoute("TS-UUID-1",
                TailscaleState.toMeshRoute(TailscaleState.HostRoute.LAN), "tailscale", "");
        assertTrue(notified.size() >= 2);
        assertEquals(MeshRoute.LAN, router.getHostRoute("TS-UUID-1"));
        assertTrue(!router.isOverlayRoute("TS-UUID-1"));
        router.clearHostRoute("TS-UUID-1");
        assertEquals(MeshRoute.NONE, router.getHostRoute("TS-UUID-1"));
        assertEquals("", router.getHostProviderId("TS-UUID-1"));
        assertEquals("", router.getHostRelay("TS-UUID-1"));
    }

    @Test
    public void genericNonTailscaleOverlayProviderClassifiesRemoteBitrateAndPacketSize() {
        NetworkRouter router = new NetworkRouter(new InMemoryStorage());
        List<String> events = new ArrayList<>();
        FakeProvider easyTier = new FakeProvider("easytier", 10, events);
        easyTier.overlayPrefix = "10.126.";
        easyTier.connectionMode = MeshRoute.MODE_RELAY;
        easyTier.waitForDirectMode = MeshRoute.MODE_DIRECT;
        router.registerProvider(easyTier);

        router.bindHost("ET-UUID-1", new MeshRoute.HostBinding(
                "easytier", "10.126.126.42", "et-peer-1", "Studio", 47989));
        router.setHostRoute("ET-UUID-1", MeshRoute.MESH_RELAY, "easytier", "public-relay");

        assertEquals(MeshRoute.MESH_RELAY, router.getHostRoute("ET-UUID-1"));
        assertEquals("easytier", router.getHostProviderId("ET-UUID-1"));
        assertTrue(router.isOverlayRoute("ET-UUID-1"));
        assertTrue(router.isOverlayAddressForHost("ET-UUID-1", "10.126.126.42"));
        assertEquals("10.126.126.42",
                router.resolveTargetIpForHost("ET-UUID-1", "10.126.126.42"));
        assertEquals(MeshRoute.MODE_RELAY,
                router.getConnectionModeForHost("ET-UUID-1", "10.126.126.42"));

        assertEquals("direct",
                router.waitForDirect("ET-UUID-1", "10.126.126.42", 1500));
        assertEquals(1500, easyTier.lastWaitTimeoutMs);
        router.waitForDirect("ET-UUID-1", "10.126.126.42", 99999);
        assertEquals(3000, easyTier.lastWaitTimeoutMs);

        // Pure classifier honors normalized overlay route / provider overlay state:
        // 10.126.x would normally look like RFC1918 LAN, but EasyTier overlay must be remote.
        assertTrue(NetHelper.isRemoteRoute("10.126.126.42", false, false, false,
                false, true, MeshRoute.MESH_RELAY, true));
        assertTrue(NetHelper.isRemoteRoute("10.126.126.42", false, false, false,
                false, true, null, true));
        // True on-link LAN route stays LAN.
        assertTrue(!NetHelper.isRemoteRoute("192.168.1.50", false, false, false,
                true, true, MeshRoute.LAN, false));
        // Generic provider route selection yields 1024B packet size + remote bitrate.
        boolean remote = NetHelper.isRemoteRoute("10.126.126.42", false, false, false,
                false, true, router.getHostRoute("ET-UUID-1"), true);
        assertTrue(remote);
        assertEquals(1024, NetHelper.maxPacketSizeForRoute(remote));
        assertEquals(1392, NetHelper.maxPacketSizeForRoute(false));
        assertEquals(15000, NetHelper.selectBitrateKbps(remote, 80000, 15000));
        assertEquals(80000, NetHelper.selectBitrateKbps(false, 80000, 15000));

        // Binding-only overlay state (before route sync) also resolves and classifies remote.
        router.clearHostRoute("ET-UUID-1");
        assertTrue(router.isOverlayAddressForHost("ET-UUID-1", "10.126.126.42"));
        assertEquals("10.126.126.42",
                router.resolveTargetIpForHost("ET-UUID-1", "10.126.126.42"));
        assertTrue(NetHelper.isRemoteRoute("10.126.126.42", false, false, false,
                false, true, router.getHostRoute("ET-UUID-1"),
                router.isOverlayAddressForHost("ET-UUID-1", "10.126.126.42")));
    }

    @Test
    public void relayBitrateSessionUsesGenericOverlayRouteAndManualOverrideCancelsRestore() {
        TailscaleFastP2pHelper.RelayBitrateSession session =
                new TailscaleFastP2pHelper.RelayBitrateSession();
        TailscaleFastP2pHelper.PreLaunchResult capped = session.evaluatePreLaunch(
                MeshRoute.MESH_RELAY, MeshRoute.MODE_RELAY, 24000);
        assertTrue(capped.capped);
        assertEquals(6000, capped.launchBitrateKbps);
        assertEquals(24000, capped.savedTargetRemoteBitrateKbps);
        assertTrue(session.isRelayBitrateCapped());

        // Non-overlay route never caps even if a stale mode says relay.
        TailscaleFastP2pHelper.RelayBitrateSession lanSession =
                new TailscaleFastP2pHelper.RelayBitrateSession();
        TailscaleFastP2pHelper.PreLaunchResult lan = lanSession.evaluatePreLaunch(
                MeshRoute.LAN, MeshRoute.MODE_RELAY, 30000);
        assertTrue(!lan.capped);
        assertEquals(30000, lan.launchBitrateKbps);

        // Generic provider mode update relay -> direct schedules 1s debounce and restores full bitrate.
        assertEquals(TailscaleFastP2pHelper.DirectObservationAction.SCHEDULE_DEBOUNCE,
                session.onPeerConnectionModeObserved(MeshRoute.MODE_DIRECT));
        assertEquals(24000, session.onDirectDebounceElapsed(MeshRoute.MODE_DIRECT, true));
        assertTrue(session.isRestoreInFlight());
        assertTrue(session.onManualVideoBitrateApplied());
        assertTrue(!session.isRelayBitrateCapped());
        assertEquals(24000, session.getActiveSessionBitrateKbps());

        // Manual user bitrate interaction cancels pending auto-restore immediately.
        session.evaluatePreLaunch(MeshRoute.MESH_RELAY, MeshRoute.MODE_RELAY, 24000);
        assertEquals(TailscaleFastP2pHelper.DirectObservationAction.SCHEDULE_DEBOUNCE,
                session.onPeerConnectionModeObserved(MeshRoute.MODE_DIRECT));
        assertTrue(session.onUserManualBitrateInteraction(0));
        assertTrue(session.isUserManuallyAdjustedBitrate());
        assertTrue(!session.isRelayBitrateCapped());
        assertTrue(!session.isDirectUpgradePendingDebounce());
        assertEquals(0, session.onDirectDebounceElapsed(MeshRoute.MODE_DIRECT, true));
        assertEquals(TailscaleFastP2pHelper.DirectObservationAction.NONE,
                session.onPeerConnectionModeObserved(MeshRoute.MODE_DIRECT));
    }

    @Test
    public void providerOverlayTransportDrivesNvHttpTimeoutsAndNonTailscaleLoopback() {
        NetworkRouter router = new NetworkRouter(new InMemoryStorage());
        List<String> events = new ArrayList<>();
        FakeProvider easyTier = new FakeProvider("easytier", 10, events);
        easyTier.overlayPrefix = "10.126.";
        easyTier.connectionMode = MeshRoute.MODE_RELAY;
        router.registerProvider(easyTier);
        router.bindHost("ET-HTTP", new MeshRoute.HostBinding(
                "easytier", "10.126.126.42", "et-peer", "Studio", 47989));

        assertTrue(router.isProviderOverlayTransportAddress("10.126.126.42"));
        assertTrue(router.isOverlayAddressForHost(null, "10.126.126.42"));
        // EasyTier 10.126.x needs provider metadata to avoid RFC1918 LAN misclassification.
        assertTrue(NvHTTP.shouldUseRemoteTimeouts(
                "10.126.126.42", false, router.isProviderOverlayTransportAddress("10.126.126.42")));
        assertTrue(NvHTTP.shouldUseRemoteTimeouts("10.126.126.42", false, true));

        // Non-Tailscale provider loopback target forces remote timeouts/overlay transport.
        assertTrue(router.selectTarget("ET-HTTP", "easytier", "10.126.126.42", 47989));
        assertTrue(router.isActiveLoopbackAddress("127.0.0.1"));
        assertTrue(router.isProviderOverlayTransportAddress("127.0.0.1"));
        assertTrue(NvHTTP.shouldUseRemoteTimeouts(
                "127.0.0.1", router.isActiveLoopbackAddress("127.0.0.1"), false));
        router.clearActiveTarget();
    }

    @Test
    public void routeLessProviderStateUpdateDrivesUpgradeAutoRestore() {
        NetworkRouter router = new NetworkRouter(new InMemoryStorage());
        List<String> events = new ArrayList<>();
        FakeProvider easyTier = new FakeProvider("easytier", 10, events);
        easyTier.overlayPrefix = "10.126.";
        easyTier.connectionMode = MeshRoute.MODE_RELAY;
        router.registerProvider(easyTier);
        router.bindHost("ET-NOROUTE", new MeshRoute.HostBinding(
                "easytier", "10.126.126.7", "et-peer-7", "Studio", 47989));
        assertEquals(MeshRoute.NONE, router.getHostRoute("ET-NOROUTE"));

        TailscaleFastP2pHelper.RelayBitrateSession session =
                new TailscaleFastP2pHelper.RelayBitrateSession();
        TailscaleFastP2pHelper.PreLaunchResult capped = session.evaluatePreLaunch(
                true, MeshRoute.MODE_RELAY, 18000);
        assertTrue(capped.capped);

        List<TailscaleFastP2pHelper.DirectObservationAction> actions = new ArrayList<>();
        router.addListener(hostUuid -> {
            String mode = router.getConnectionModeForHost("ET-NOROUTE", "10.126.126.7");
            actions.add(session.onPeerConnectionModeObserved(mode));
        });
        easyTier.connectionMode = MeshRoute.MODE_DIRECT;
        router.notifyProviderStateChanged("easytier");
        assertEquals(Collections.singletonList(
                TailscaleFastP2pHelper.DirectObservationAction.SCHEDULE_DEBOUNCE), actions);
        assertTrue(session.isDirectUpgradePendingDebounce());
        assertEquals(MeshRoute.NONE, router.getHostRoute("ET-NOROUTE"));
        assertEquals(18000, session.onDirectDebounceElapsed(MeshRoute.MODE_DIRECT, true));
        assertTrue(session.isRestoreInFlight());
        assertTrue(session.onManualVideoBitrateApplied());
        assertFalse(session.isRelayBitrateCapped());
    }

    @Test
    public void overlayBindingScanIsScopedAndCrossProviderClearIsGuarded() {
        NetworkRouter router = new NetworkRouter(new InMemoryStorage());
        List<String> events = new ArrayList<>();
        FakeProvider provider = new FakeProvider("easytier", 10, events);
        provider.overlayPrefix = "";
        router.registerProvider(provider);
        router.bindHost("HOST-A", new MeshRoute.HostBinding(
                "easytier", "10.10.0.5", "peer-a", "Host A", 47989));
        router.bindHost("HOST-B", new MeshRoute.HostBinding(
                "easytier", "10.20.0.9", "peer-b", "Host B", 47989));

        // Host A's mesh peer IP must not classify a different host's on-link LAN address as remote.
        assertTrue(router.isOverlayAddressForHost("HOST-A", "10.10.0.5"));
        assertFalse(router.isOverlayAddressForHost("HOST-B", "10.10.0.5"));
        assertTrue(router.isOverlayAddressForHost(null, "10.10.0.5"));
        assertFalse(NetHelper.isRemoteRoute("10.10.0.5", false, false, false,
                false, true, null, router.isOverlayAddressForHost("HOST-B", "10.10.0.5")));
        // LAN/WAN routes always classify as non-overlay.
        router.setHostRoute("HOST-A", MeshRoute.LAN, "tailscale", "");
        assertFalse(router.isOverlayAddressForHost("HOST-A", "10.10.0.5"));
        router.setHostRoute("HOST-A", MeshRoute.WAN, "tailscale", "");
        assertFalse(router.isOverlayAddressForHost("HOST-A", "10.10.0.5"));
        router.clearHostRoute("HOST-A");
        assertTrue(router.isOverlayAddressForHost("HOST-A", "10.10.0.5"));

        // Persistent binding for an unregistered provider is not ready/overlay.
        router.bindHost("UNREG-HOST", new MeshRoute.HostBinding(
                "unknownmesh", "10.99.0.1", "unreg", "Unknown", 47989));
        assertFalse(router.isOverlayAddressForHost("UNREG-HOST", "10.99.0.1"));
        assertFalse(router.isOverlayAddressForHost(null, "10.99.0.1"));
        assertEquals("", router.resolveTargetIpForHost("UNREG-HOST", "10.99.0.1"));
        assertEquals("", router.resolveTargetIpForHost("UNREG-HOST", "127.0.0.1"));
        router.removeBinding("UNREG-HOST", "unknownmesh");

        router.setHostRoute("CROSS-1", MeshRoute.MESH_RELAY, "easytier", "pub");
        router.clearHostRouteForProvider("CROSS-1", "tailscale");
        assertEquals(MeshRoute.MESH_RELAY, router.getHostRoute("CROSS-1"));
        assertEquals("easytier", router.getHostProviderId("CROSS-1"));
        router.clearHostRouteForProvider("CROSS-1", "easytier");
        assertEquals(MeshRoute.NONE, router.getHostRoute("CROSS-1"));
        assertEquals("", router.getHostProviderId("CROSS-1"));
    }

    @Test
    public void removeBindingOnlyClearsOwnedRouteAndDoesNotRaceOtherProvider() throws Exception {
        NetworkRouter router = new NetworkRouter(new InMemoryStorage());
        List<String> events = new ArrayList<>();
        FakeProvider tailscale = new FakeProvider("tailscale", 100, events);
        FakeProvider easyTier = new FakeProvider("easytier", 10, events);
        router.registerProvider(tailscale);
        router.registerProvider(easyTier);
        router.bindHost("BIND-1", new MeshRoute.HostBinding(
                "tailscale", "100.64.1.9", "ts-1", "Host", 47989));
        router.bindHost("BIND-1", new MeshRoute.HostBinding(
                "easytier", "10.126.126.42", "et-1", "Host", 47989));
        router.setHostRoute("BIND-1", MeshRoute.MESH_RELAY, "tailscale", "hkg");

        // Removing a non-owner binding must not clear the owning provider's route.
        router.removeBinding("BIND-1", "easytier");
        assertEquals(MeshRoute.MESH_RELAY, router.getHostRoute("BIND-1"));
        assertEquals("tailscale", router.getHostProviderId("BIND-1"));
        router.removeBinding("BIND-1", "tailscale");
        assertEquals(MeshRoute.NONE, router.getHostRoute("BIND-1"));
        assertEquals("", router.getHostProviderId("BIND-1"));

        // Concurrent removeBinding(tailscale) vs another provider claiming the route:
        // the newly claimed easytier route must never be wiped by the stale clear.
        for (int i = 0; i < 150; i++) {
            router.setHostRoute("RACE-BIND", MeshRoute.MESH_RELAY, "tailscale", "hkg");
            CountDownLatch start = new CountDownLatch(1);
            CountDownLatch done = new CountDownLatch(2);
            Thread remover = new Thread(() -> {
                try {
                    start.await();
                    router.removeBinding("RACE-BIND", "tailscale");
                } catch (InterruptedException ignored) {
                    Thread.currentThread().interrupt();
                } finally {
                    done.countDown();
                }
            });
            Thread claimant = new Thread(() -> {
                try {
                    start.await();
                    router.setHostRoute("RACE-BIND", MeshRoute.MESH_RELAY, "easytier", "pub");
                } catch (InterruptedException ignored) {
                    Thread.currentThread().interrupt();
                } finally {
                    done.countDown();
                }
            });
            remover.start();
            claimant.start();
            start.countDown();
            assertTrue(done.await(5, TimeUnit.SECONDS));
            assertEquals(MeshRoute.MESH_RELAY, router.getHostRoute("RACE-BIND"));
            assertEquals("easytier", router.getHostProviderId("RACE-BIND"));
        }
    }

    @Test
    public void providerReadinessGatesOverlayLoopbackWaitAndTarget() {
        NetworkRouter router = new NetworkRouter(new InMemoryStorage());
        List<String> events = new ArrayList<>();
        FakeProvider easyTier = new FakeProvider("easytier", 10, events);
        easyTier.overlayPrefix = "10.126.";
        easyTier.connectionMode = MeshRoute.MODE_RELAY;
        easyTier.waitForDirectMode = MeshRoute.MODE_DIRECT;
        router.registerProvider(easyTier);
        router.bindHost("ET-PHASE", new MeshRoute.HostBinding(
                "easytier", "10.126.126.42", "et-phase", "Studio", 47989));
        router.setHostRoute("ET-PHASE", MeshRoute.MESH_RELAY, "easytier", "pub");

        assertTrue(router.isOverlayAddressForHost("ET-PHASE", "10.126.126.42"));
        assertTrue(router.isProviderOverlayTransportAddress("10.126.126.42"));
        assertEquals("10.126.126.42",
                router.resolveTargetIpForHost("ET-PHASE", "10.126.126.42"));
        assertTrue(router.selectTarget("ET-PHASE", "easytier", "10.126.126.42", 47989));
        assertTrue(router.isActiveLoopbackAddress("127.0.0.1"));
        assertTrue(router.isLoopbackTargetForHost("ET-PHASE"));
        assertTrue(router.isAnyProviderProxyingLoopback());
        assertEquals("10.126.126.42",
                router.resolveTargetIpForHost("ET-PHASE", "127.0.0.1"));
        assertEquals(MeshRoute.MODE_DIRECT,
                router.waitForDirect("ET-PHASE", "10.126.126.42", 1500));

        easyTier.phase = MeshRoute.Phase.RECOVERING;
        assertFalse(router.isOverlayAddressForHost("ET-PHASE", "10.126.126.42"));
        assertFalse(router.isProviderOverlayTransportAddress("10.126.126.42"));
        assertFalse(router.isActiveLoopbackAddress("127.0.0.1"));
        assertFalse(router.isProviderOverlayTransportAddress("127.0.0.1"));
        assertFalse(router.isLoopbackTargetForHost("ET-PHASE"));
        assertFalse(router.isAnyProviderProxyingLoopback());
        assertEquals("", router.resolveTargetIpForHost("ET-PHASE", "127.0.0.1"));
        assertEquals("", router.resolveTargetIpForHost("ET-PHASE", "10.126.126.42"));
        easyTier.lastWaitTimeoutMs = -1;
        assertEquals(MeshRoute.MODE_RELAY,
                router.waitForDirect("ET-PHASE", "10.126.126.42", 1500));
        assertEquals(-1, easyTier.lastWaitTimeoutMs);

        easyTier.phase = MeshRoute.Phase.RUNNING;
        easyTier.enabled = false;
        assertFalse(router.isOverlayAddressForHost("ET-PHASE", "10.126.126.42"));
        assertFalse(router.isActiveLoopbackAddress("127.0.0.1"));
        assertFalse(router.isLoopbackTargetForHost("ET-PHASE"));
        assertEquals("", router.resolveTargetIpForHost("ET-PHASE", "127.0.0.1"));
        assertEquals(MeshRoute.MODE_RELAY,
                router.waitForDirect("ET-PHASE", "10.126.126.42", 1500));
        assertEquals(-1, easyTier.lastWaitTimeoutMs);

        easyTier.enabled = true;
        assertTrue(router.isActiveLoopbackAddress("127.0.0.1"));
        assertTrue(router.isLoopbackTargetForHost("ET-PHASE"));
        // Explicit LAN route skips wait even if binding/provider would be ready.
        easyTier.connectionMode = MeshRoute.MODE_RELAY;
        router.setHostRoute("ET-PHASE", MeshRoute.LAN, "tailscale", "");
        easyTier.lastWaitTimeoutMs = -1;
        assertEquals(MeshRoute.MODE_IDLE,
                router.waitForDirect("ET-PHASE", "10.126.126.42", 1500));
        assertEquals(-1, easyTier.lastWaitTimeoutMs);
        router.clearActiveTarget();
    }

    @Test
    public void providerScopedSetAndClearAreAtomicAndPreserveOwnership() throws Exception {
        NetworkRouter router = new NetworkRouter(new InMemoryStorage());
        assertTrue(router.setHostRouteForProvider(
                "CROSS-2", MeshRoute.MESH_RELAY, "easytier", "pub", "easytier"));
        assertFalse(router.setHostRouteForProvider(
                "CROSS-2", MeshRoute.MESH_DIRECT, "tailscale", "", "tailscale"));
        assertEquals(MeshRoute.MESH_RELAY, router.getHostRoute("CROSS-2"));
        assertEquals("easytier", router.getHostProviderId("CROSS-2"));
        router.clearHostRouteForProvider("CROSS-2", "tailscale");
        assertEquals(MeshRoute.MESH_RELAY, router.getHostRoute("CROSS-2"));
        assertTrue(router.setHostRouteForProvider(
                "CROSS-2", MeshRoute.MESH_DIRECT, "easytier", "", "easytier"));
        assertEquals(MeshRoute.MESH_DIRECT, router.getHostRoute("CROSS-2"));
        router.clearHostRouteForProvider("CROSS-2", "easytier");
        assertEquals(MeshRoute.NONE, router.getHostRoute("CROSS-2"));
        assertEquals("", router.getHostProviderId("CROSS-2"));

        // Concurrent provider-owned writes must always leave route/provider/relay consistent.
        NetworkRouter raceRouter = new NetworkRouter(new InMemoryStorage());
        CountDownLatch start = new CountDownLatch(1);
        CountDownLatch done = new CountDownLatch(2);
        Thread t1 = new Thread(() -> {
            try {
                start.await();
                for (int i = 0; i < 500; i++) {
                    raceRouter.setHostRouteForProvider(
                            "RACE-1", MeshRoute.MESH_DIRECT, "tailscale", "", "tailscale");
                }
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            } finally {
                done.countDown();
            }
        });
        Thread t2 = new Thread(() -> {
            try {
                start.await();
                for (int i = 0; i < 500; i++) {
                    raceRouter.setHostRouteForProvider(
                            "RACE-1", MeshRoute.MESH_RELAY, "easytier", "pub", "easytier");
                }
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            } finally {
                done.countDown();
            }
        });
        t1.start();
        t2.start();
        start.countDown();
        assertTrue(done.await(5, TimeUnit.SECONDS));
        String owner = raceRouter.getHostProviderId("RACE-1");
        MeshRoute route = raceRouter.getHostRoute("RACE-1");
        assertTrue("tailscale".equals(owner) || "easytier".equals(owner));
        assertTrue(("tailscale".equals(owner) && route == MeshRoute.MESH_DIRECT)
                || ("easytier".equals(owner) && route == MeshRoute.MESH_RELAY));
    }
}
