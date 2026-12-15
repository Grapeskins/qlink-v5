package com.limelight;

import com.limelight.network.MeshProvider;
import com.limelight.network.MeshRoute;
import com.limelight.network.NetworkRouter;
import com.limelight.network.RouteArbitrator;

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
        @Override public boolean isEnabled() { return true; }
        @Override public MeshRoute.Phase getPhase() { return MeshRoute.Phase.RUNNING; }
        @Override public String getSelfIp() { return "100.64.0.1"; }
        @Override public List<MeshRoute.Peer> getPeers() { return Collections.emptyList(); }
        @Override public void startIfEnabled() {}
        @Override public void setEnabled(boolean enabled) {}
        @Override public void resumeIfNeeded() {}
        @Override public void refreshPeers() {}
        @Override public void warmupPeers(Collection<String> targetIps) {}
        @Override public String waitForDirect(String targetIp, int timeoutMs) { return "direct"; }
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
}
