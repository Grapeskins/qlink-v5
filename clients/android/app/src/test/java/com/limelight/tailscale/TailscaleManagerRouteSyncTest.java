package com.limelight.tailscale;

import com.limelight.network.MeshProvider;
import com.limelight.network.MeshRoute;
import com.limelight.network.NetworkRouter;

import org.junit.Test;

import java.util.ArrayList;
import java.util.Collection;
import java.util.Collections;
import java.util.List;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

public class TailscaleManagerRouteSyncTest {

    private static final class InMemoryStorage implements NetworkRouter.BindingStorage {
        String v2Json = "";
        String legacyJson = "";

        @Override public String readV2Json() { return v2Json; }
        @Override public void writeV2Json(String json) { v2Json = json; }
        @Override public String readLegacyTailscaleJson() { return legacyJson; }
    }

    private static final class FakeTailscaleProvider implements MeshProvider {
        String connectionMode = MeshRoute.MODE_RELAY;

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
        @Override public String waitForDirect(String targetIp, int timeoutMs) { return connectionMode; }
        @Override public String getConnectionMode(String targetIp) { return connectionMode; }
        @Override public boolean isOverlayAddress(String addressPortString) {
            return TailscaleState.isTailscaleIp(addressPortString);
        }
        @Override public boolean probeHost(String targetIp, int basePort, int timeoutMs) { return true; }
        @Override public boolean selectTarget(String targetIp, int basePort) { return true; }
        @Override public void clearTarget() {}
        @Override public boolean isProxyingLoopback() { return false; }
    }

    @Test
    public void tailscalePublishStateNotifiesRouterEvenWithoutHostRoute() {
        NetworkRouter router = new NetworkRouter(new InMemoryStorage());
        FakeTailscaleProvider provider = new FakeTailscaleProvider();
        router.registerProvider(provider);
        router.bindHost("TS-ROUTELESS",
                new MeshRoute.HostBinding("tailscale", "100.64.1.9", "peer-rl", "Studio", 47989));
        assertTrue(router.getHostRoute("TS-ROUTELESS") == MeshRoute.NONE);

        TailscaleFastP2pHelper.RelayBitrateSession session =
                new TailscaleFastP2pHelper.RelayBitrateSession();
        assertTrue(session.evaluatePreLaunch(true, MeshRoute.MODE_RELAY, 18000).capped);

        List<TailscaleFastP2pHelper.DirectObservationAction> actions = new ArrayList<>();
        router.addListener(hostUuid -> {
            String mode = router.getConnectionModeForHost("TS-ROUTELESS", "100.64.1.9");
            actions.add(session.onPeerConnectionModeObserved(mode));
        });

        // TailscaleManager.publishState calls syncProviderStateToRouter on every state update.
        provider.connectionMode = MeshRoute.MODE_DIRECT;
        TailscaleManager.syncProviderStateToRouter(router, true, "TS-ROUTELESS", "100.64.1.9");

        assertEquals(Collections.singletonList(
                TailscaleFastP2pHelper.DirectObservationAction.SCHEDULE_DEBOUNCE), actions);
        assertTrue(session.isDirectUpgradePendingDebounce());
        assertEquals(MeshRoute.NONE, router.getHostRoute("TS-ROUTELESS"));
        assertEquals(18000, session.onDirectDebounceElapsed(MeshRoute.MODE_DIRECT, true));
        assertTrue(session.isRestoreInFlight());
        assertTrue(session.onManualVideoBitrateApplied());
        assertFalse(session.isRelayBitrateCapped());
    }

    @Test
    public void tailscaleRecoveringStateDoesNotRecordActiveTarget() {
        NetworkRouter router = new NetworkRouter(new InMemoryStorage());
        TailscaleManager.syncProviderStateToRouter(router, false, "TS-RECOVER", "100.64.1.9");
        assertEquals("", router.getActiveTargetIp());
        assertEquals("", router.getActiveTargetUuid());
    }
}
