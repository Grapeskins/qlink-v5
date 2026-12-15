package com.limelight.nvstream.http;

import com.limelight.network.MeshProvider;
import com.limelight.network.MeshRoute;
import com.limelight.network.NetworkRouter;

import org.junit.Test;

import java.security.PrivateKey;
import java.security.cert.X509Certificate;
import java.util.Collection;
import java.util.Collections;
import java.util.List;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

public class NvHttpRoutingTest {

    private static final class InMemoryStorage implements NetworkRouter.BindingStorage {
        String v2Json = "";
        String legacyJson = "";

        @Override public String readV2Json() { return v2Json; }
        @Override public void writeV2Json(String json) { v2Json = json; }
        @Override public String readLegacyTailscaleJson() { return legacyJson; }
    }

    private static final class FakeCryptoProvider implements LimelightCryptoProvider {
        @Override public X509Certificate getClientCertificate() { return null; }
        @Override public PrivateKey getClientPrivateKey() { return null; }
        @Override public byte[] getPemEncodedClientCertificate() { return new byte[0]; }
        @Override public String encodeBase64String(byte[] data) { return ""; }
    }

    private static final class FakeProvider implements MeshProvider {
        String overlayPrefix;
        boolean enabled = true;
        MeshRoute.Phase phase = MeshRoute.Phase.RUNNING;
        boolean proxying = false;

        FakeProvider(String overlayPrefix) {
            this.overlayPrefix = overlayPrefix;
        }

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
            return overlayPrefix != null && addressPortString != null
                    && addressPortString.startsWith(overlayPrefix);
        }
        @Override public boolean probeHost(String targetIp, int basePort, int timeoutMs) { return true; }
        @Override public boolean selectTarget(String targetIp, int basePort) {
            proxying = true;
            return true;
        }
        @Override public void clearTarget() { proxying = false; }
        @Override public boolean isProxyingLoopback() { return proxying; }
    }

    private static NvHTTP construct(NetworkRouter router, String address) throws Exception {
        return new NvHTTP(router, new ComputerDetails.AddressTuple(address, 47989),
                47984, "test", null, new FakeCryptoProvider());
    }

    @Test
    public void nvHttpConstructorAndSetterUseRouterAwareTimeouts() throws Exception {
        NetworkRouter router = new NetworkRouter(new InMemoryStorage());
        FakeProvider easyTier = new FakeProvider("10.126.");
        router.registerProvider(easyTier);

        // EasyTier 10.126.x overlay uses remote OkHttp timeouts.
        NvHTTP overlayHttp = construct(router, "10.126.126.42");
        assertTrue(overlayHttp.isUsingRemoteTimeouts());
        assertEquals(NvHTTP.TAILSCALE_DERP_TIMEOUT, overlayHttp.getLongConnectTimeoutMillisForTest());
        assertEquals(NvHTTP.TAILSCALE_DERP_TIMEOUT, overlayHttp.getShortConnectTimeoutMillisForTest());
        assertEquals(NvHTTP.TAILSCALE_DERP_TIMEOUT, overlayHttp.getReadTimeoutMillisForTest());

        // setUseRemoteTimeouts reinitializes the already-created OkHttp clients.
        overlayHttp.setUseRemoteTimeouts(false);
        assertFalse(overlayHttp.isUsingRemoteTimeouts());
        assertEquals(NvHTTP.LONG_CONNECTION_TIMEOUT, overlayHttp.getLongConnectTimeoutMillisForTest());
        assertEquals(NvHTTP.SHORT_CONNECTION_TIMEOUT, overlayHttp.getShortConnectTimeoutMillisForTest());
        assertEquals(NvHTTP.READ_TIMEOUT, overlayHttp.getReadTimeoutMillisForTest());
        overlayHttp.setUseRemoteTimeouts(true);
        assertTrue(overlayHttp.isUsingRemoteTimeouts());
        assertEquals(NvHTTP.TAILSCALE_DERP_TIMEOUT, overlayHttp.getLongConnectTimeoutMillisForTest());

        // Non-Tailscale loopback provider target also uses remote timeouts.
        router.bindHost("LOOP-HOST", new MeshRoute.HostBinding(
                "easytier", "10.126.126.9", "et-loop", "Studio", 47989));
        assertTrue(router.selectTarget("LOOP-HOST", "easytier", "10.126.126.9", 47989));
        NvHTTP loopbackHttp = construct(router, "127.0.0.1");
        assertTrue(loopbackHttp.isUsingRemoteTimeouts());
        assertEquals(NvHTTP.TAILSCALE_DERP_TIMEOUT, loopbackHttp.getLongConnectTimeoutMillisForTest());

        // LAN target keeps local timeouts.
        NvHTTP lanHttp = construct(router, "192.168.1.50");
        assertFalse(lanHttp.isUsingRemoteTimeouts());
        assertEquals(NvHTTP.LONG_CONNECTION_TIMEOUT, lanHttp.getLongConnectTimeoutMillisForTest());
        assertEquals(NvHTTP.SHORT_CONNECTION_TIMEOUT, lanHttp.getShortConnectTimeoutMillisForTest());
        assertEquals(NvHTTP.READ_TIMEOUT, lanHttp.getReadTimeoutMillisForTest());

        // Recovering provider no longer forces overlay remote timeouts.
        easyTier.phase = MeshRoute.Phase.RECOVERING;
        NvHTTP recoveringHttp = construct(router, "10.126.126.42");
        assertFalse(recoveringHttp.isUsingRemoteTimeouts());
        assertFalse(NvHTTP.shouldUseRemoteTimeouts(router, "10.126.126.42"));
    }

    @Test
    public void nvHttpWithoutRouterFallsBackSafelyAndSetterReinitializes() throws Exception {
        NvHTTP uninitializedHttp = construct(null, "10.126.126.42");
        assertFalse(uninitializedHttp.isUsingRemoteTimeouts());
        assertEquals(NvHTTP.LONG_CONNECTION_TIMEOUT, uninitializedHttp.getLongConnectTimeoutMillisForTest());
        uninitializedHttp.setUseRemoteTimeouts(true);
        assertTrue(uninitializedHttp.isUsingRemoteTimeouts());
        assertEquals(NvHTTP.TAILSCALE_DERP_TIMEOUT, uninitializedHttp.getLongConnectTimeoutMillisForTest());
        assertEquals(NvHTTP.TAILSCALE_DERP_TIMEOUT, uninitializedHttp.getShortConnectTimeoutMillisForTest());
        assertEquals(NvHTTP.TAILSCALE_DERP_TIMEOUT, uninitializedHttp.getReadTimeoutMillisForTest());

        assertFalse(NvHTTP.shouldUseRemoteTimeouts((NetworkRouter) null, "192.168.1.50"));
        assertTrue(NvHTTP.shouldUseRemoteTimeouts((NetworkRouter) null, "100.64.0.5"));
        assertTrue(NvHTTP.shouldUseRemoteTimeouts((NetworkRouter) null, "203.0.113.10"));
    }

    @Test
    public void makeLocalTupleFiltersLinkLocalIpv4AndPreservesValidLan() {
        org.junit.Assert.assertNull(NvHTTP.makeLocalTuple(null, 47989));
        org.junit.Assert.assertNull(NvHTTP.makeLocalTuple("   ", 47989));
        org.junit.Assert.assertNull(NvHTTP.makeLocalTuple("169.254.0.1", 47989));
        org.junit.Assert.assertNull(NvHTTP.makeLocalTuple("169.254.254.254", 47989));

        com.limelight.nvstream.http.ComputerDetails.AddressTuple lan =
                NvHTTP.makeLocalTuple("192.168.1.50", 47989);
        org.junit.Assert.assertNotNull(lan);
        org.junit.Assert.assertEquals("192.168.1.50", lan.address);
        org.junit.Assert.assertEquals(47989, lan.port);
    }
}
