package com.limelight.nvstream;

import com.limelight.network.MeshProvider;
import com.limelight.network.MeshRoute;
import com.limelight.network.NetworkRouter;
import com.limelight.nvstream.http.ComputerDetails;

import org.junit.Test;

import java.util.Collection;
import java.util.Collections;
import java.util.List;

import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

public class NvConnectionRoutingTest {

    private static final class InMemoryStorage implements NetworkRouter.BindingStorage {
        String v2Json = "";
        String legacyJson = "";

        @Override public String readV2Json() { return v2Json; }
        @Override public void writeV2Json(String json) { v2Json = json; }
        @Override public String readLegacyTailscaleJson() { return legacyJson; }
    }

    private static final class FakeProvider implements MeshProvider {
        boolean enabled = true;
        MeshRoute.Phase phase = MeshRoute.Phase.RUNNING;
        boolean proxying = false;

        @Override public String getId() { return "easytier"; }
        @Override public String getDisplayName() { return "EasyTier"; }
        @Override public MeshRoute.AuthType getAuthType() { return MeshRoute.AuthType.SHARED_SECRET; }
        @Override public boolean supportsRelay() { return true; }
        @Override public boolean supportsPeerDiscovery() { return true; }
        @Override public int getMtuPacketCap() { return MeshRoute.DEFAULT_MTU_PACKET_CAP; }
        @Override public int getRelayPreferenceRank() { return 10; }
        @Override public boolean isEnabled() { return enabled; }
        @Override public MeshRoute.Phase getPhase() { return phase; }
        @Override public String getSelfIp() { return "10.126.0.1"; }
        @Override public List<MeshRoute.Peer> getPeers() { return Collections.emptyList(); }
        @Override public void startIfEnabled() {}
        @Override public void setEnabled(boolean enabled) { this.enabled = enabled; }
        @Override public void resumeIfNeeded() {}
        @Override public void refreshPeers() {}
        @Override public void warmupPeers(Collection<String> targetIps) {}
        @Override public String waitForDirect(String targetIp, int timeoutMs) { return MeshRoute.MODE_DIRECT; }
        @Override public String getConnectionMode(String targetIp) { return MeshRoute.MODE_RELAY; }
        @Override public boolean isOverlayAddress(String addressPortString) {
            return addressPortString != null && addressPortString.startsWith("10.126.");
        }
        @Override public boolean probeHost(String targetIp, int basePort, int timeoutMs) { return true; }
        @Override public boolean selectTarget(String targetIp, int basePort) {
            proxying = true;
            return true;
        }
        @Override public void clearTarget() { proxying = false; }
        @Override public boolean isProxyingLoopback() { return proxying; }
    }

    @Test
    public void detectsEasyTierOverlayAndNonTailscaleLoopbackWithoutTailscale() {
        NetworkRouter router = new NetworkRouter(new InMemoryStorage());
        FakeProvider easyTier = new FakeProvider();
        router.registerProvider(easyTier);
        router.bindHost("ET-CONN", new MeshRoute.HostBinding(
                "easytier", "10.126.126.42", "et-1", "Studio", 47989));

        ComputerDetails.AddressTuple overlay = new ComputerDetails.AddressTuple("10.126.126.42", 47989);
        assertTrue(NvConnection.usesProviderOverlayTransport(router, overlay));
        assertTrue(NvConnection.usesProviderOverlayTransport(
                router, new ComputerDetails.AddressTuple("10.126.126.42:47989", 47989)));

        assertTrue(router.selectTarget("ET-CONN", "easytier", "10.126.126.42", 47989));
        assertTrue(NvConnection.usesProviderOverlayTransport(
                router, new ComputerDetails.AddressTuple("127.0.0.1", 47989)));
        assertFalse(NvConnection.usesProviderOverlayTransport(
                router, new ComputerDetails.AddressTuple("192.168.1.50", 47989)));

        easyTier.phase = MeshRoute.Phase.RECOVERING;
        assertFalse(NvConnection.usesProviderOverlayTransport(router, overlay));
        assertFalse(NvConnection.usesProviderOverlayTransport(
                router, new ComputerDetails.AddressTuple("127.0.0.1", 47989)));
        easyTier.phase = MeshRoute.Phase.RUNNING;
        easyTier.enabled = false;
        assertFalse(NvConnection.usesProviderOverlayTransport(router, overlay));
        assertFalse(NvConnection.usesProviderOverlayTransport(router, null));
        assertFalse(NvConnection.usesProviderOverlayTransport(null, overlay));
    }
}
