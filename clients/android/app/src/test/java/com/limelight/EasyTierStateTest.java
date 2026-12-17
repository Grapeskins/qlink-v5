package com.limelight;

import com.limelight.easytier.EasyTierProvider;
import com.limelight.easytier.EasyTierState;
import com.limelight.network.MeshRoute;

import org.junit.Test;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertNotNull;
import static org.junit.Assert.assertNull;
import static org.junit.Assert.assertTrue;

public class EasyTierStateTest {

    @Test
    public void parsesFullMobileStateJsonAndExtractsUniqueId() {
        String json = "{"
                + "\"phase\":\"running\","
                + "\"signalingConnected\":true,"
                + "\"ip\":\"10.126.126.4\","
                + "\"cidr\":\"10.126.126.0/24\","
                + "\"hostname\":\"pixel-sl-android\","
                + "\"connectionMode\":\"direct\","
                + "\"directIpFamily\":\"ipv6\","
                + "\"relay\":\"\","
                + "\"targetIp\":\"10.126.126.2\","
                + "\"targetBasePort\":48000,"
                + "\"error\":\"\","
                + "\"peers\":["
                + "  {"
                + "    \"id\":\"12345\","
                + "    \"hostname\":\"HomePC-sl-server\","
                + "    \"ip\":\"10.126.126.2\","
                + "    \"os\":\"windows\","
                + "    \"online\":true,"
                + "    \"isSideLantern\":true,"
                + "    \"basePort\":48000,"
                + "    \"hasDiscoveredBasePort\":true,"
                + "    \"uniqueId\":\"HOST-UUID-9988\","
                + "    \"connectionMode\":\"direct\","
                + "    \"directIpFamily\":\"ipv6\","
                + "    \"relay\":\"\","
                + "    \"rttMs\":9"
                + "  }"
                + "]"
                + "}";

        EasyTierState state = EasyTierState.fromJson(json);
        assertEquals(EasyTierState.Phase.RUNNING, state.phase);
        assertTrue(state.signalingConnected);
        assertTrue(state.isConnected());
        assertEquals("10.126.126.4", state.ip);
        assertEquals("10.126.126.0/24", state.cidr);
        assertEquals("pixel-sl-android", state.hostname);
        assertEquals("direct", state.connectionMode);
        assertEquals("ipv6", state.directIpFamily);
        assertEquals("10.126.126.2", state.targetIp);
        assertEquals(48000, state.targetBasePort);
        assertEquals(1, state.peers.size());

        EasyTierState.Peer peer = state.peers.get(0);
        assertEquals("12345", peer.id);
        assertEquals("HomePC-sl-server", peer.hostname);
        assertEquals("10.126.126.2", peer.ip);
        assertTrue(peer.online);
        assertTrue(peer.isSideLantern);
        assertEquals(48000, peer.basePort);
        assertTrue(peer.hasDiscoveredBasePort);
        assertEquals("HOST-UUID-9988", peer.uniqueId);
        assertTrue(peer.isDirect());
        assertEquals("ipv6", peer.directIpFamily);
        assertEquals(9, peer.rttMs);
    }

    @Test
    public void realSignalingGatePreventsFalseGreen() {
        // Local DHCP assigned an IP, phase says running, but signalingConnected is false -> NEVER green!
        EasyTierState noSignaling = EasyTierState.fromJson(
                "{\"phase\":\"running\",\"signalingConnected\":false,\"ip\":\"10.126.126.4\",\"peers\":[]}");
        assertFalse(noSignaling.isConnected());
        assertTrue(noSignaling.isStartingOrReconnecting());
        assertEquals(MeshRoute.Phase.STARTING, EasyTierProvider.mapPhase(noSignaling));

        // signalingConnected is true, phase is running, but IP is empty -> NEVER green!
        EasyTierState noIp = EasyTierState.fromJson(
                "{\"phase\":\"running\",\"signalingConnected\":true,\"ip\":\"\",\"peers\":[]}");
        assertFalse(noIp.isConnected());
        assertEquals(MeshRoute.Phase.STARTING, EasyTierProvider.mapPhase(noIp));

        // Starting with local DHCP IP -> NEVER green!
        EasyTierState starting = EasyTierState.fromJson(
                "{\"phase\":\"starting\",\"signalingConnected\":false,\"ip\":\"10.126.126.4\",\"peers\":[]}");
        assertFalse(starting.isConnected());
        assertEquals(MeshRoute.Phase.STARTING, EasyTierProvider.mapPhase(starting));

        // Reconnecting -> NEVER green!
        EasyTierState reconnecting = EasyTierState.fromJson(
                "{\"phase\":\"reconnecting\",\"signalingConnected\":false,\"ip\":\"10.126.126.4\",\"error\":\"node unreachable\",\"peers\":[]}");
        assertFalse(reconnecting.isConnected());
        assertEquals(MeshRoute.Phase.RECOVERING, EasyTierProvider.mapPhase(reconnecting));

        // Truly connected: phase=running && signalingConnected=true && non-empty ip -> green!
        EasyTierState connected = EasyTierState.fromJson(
                "{\"phase\":\"running\",\"signalingConnected\":true,\"ip\":\"10.126.126.4\",\"peers\":[]}");
        assertTrue(connected.isConnected());
        assertEquals(MeshRoute.Phase.RUNNING, EasyTierProvider.mapPhase(connected));
    }

    @Test
    public void overlayAddressMatchingCoversCidrSelfIpAndPeerIps() {
        EasyTierState state = EasyTierState.fromJson(
                "{\"phase\":\"running\",\"signalingConnected\":true,\"ip\":\"10.144.0.5\",\"cidr\":\"10.144.0.0/24\","
                        + "\"peers\":[{\"id\":\"1\",\"hostname\":\"Host-sl-server\",\"ip\":\"10.144.0.2\",\"online\":true,\"isSideLantern\":true}]}");

        assertTrue(state.isOverlayAddress("10.144.0.5"));
        assertTrue(state.isOverlayAddress("10.144.0.2:47989"));
        assertTrue(state.isOverlayAddress("10.144.0.99"));
        assertTrue(state.isOverlayAddress("10.126.126.10"));
        assertFalse(state.isOverlayAddress("192.168.1.50"));
        assertFalse(state.isOverlayAddress("100.64.0.2"));
    }

    @Test
    public void peerMatchingPrioritizesCaseInsensitiveUniqueIdForZeroRePairing() {
        EasyTierState state = EasyTierState.fromJson("{"
                + "\"phase\":\"running\",\"signalingConnected\":true,\"ip\":\"10.126.126.4\","
                + "\"peers\":["
                + "  {\"id\":\"p1\",\"hostname\":\"RenamedBox-sl-server\",\"ip\":\"10.126.126.7\",\"online\":true,\"isSideLantern\":true,\"uniqueId\":\"AABB-CCDD-1122\",\"basePort\":47989,\"hasDiscoveredBasePort\":true},"
                + "  {\"id\":\"p2\",\"hostname\":\"HomePC-sl-server\",\"ip\":\"10.126.126.8\",\"online\":true,\"isSideLantern\":true,\"uniqueId\":\"OTHER-UID\",\"basePort\":47989,\"hasDiscoveredBasePort\":true}"
                + "]}");

        // Even though hostname is "HomePC", uniqueId matches p1 ("RenamedBox-sl-server")!
        EasyTierState.Peer matched = EasyTierState.findMatchingOnlinePeer(
                "aabb-ccdd-1122", "HomePC", null, state.peers);
        assertNotNull(matched);
        assertEquals("p1", matched.id);
        assertEquals("10.126.126.7", matched.ip);
    }

    @Test
    public void findMatchingOnlinePeerRefusesConflictingUniqueIdEvenWhenBindingAndHostnameMatch() {
        EasyTierState state = EasyTierState.fromJson("{"
                + "\"phase\":\"running\",\"signalingConnected\":true,\"ip\":\"10.126.126.4\","
                + "\"peers\":["
                + "  {\"id\":\"p-same-id\",\"hostname\":\"HomePC-sl-server\",\"ip\":\"10.126.126.2\",\"online\":true,\"isSideLantern\":true,\"uniqueId\":\"DIFFERENT-HOST-UUID\",\"basePort\":47989,\"hasDiscoveredBasePort\":true}"
                + "]}");

        // Persisted binding matches peerId, peerIp, AND hostname, but peer advertises a different uniqueId!
        MeshRoute.HostBinding conflictingBinding = new MeshRoute.HostBinding(
                EasyTierProvider.PROVIDER_ID, "10.126.126.2", "p-same-id", "HomePC-sl-server", 47989);
        assertNull(
                "Must never bind a peer whose explicit uniqueId contradicts hostUuid",
                EasyTierState.findMatchingOnlinePeer("EXPECTED-HOST-UUID", "HomePC", conflictingBinding, state.peers));

        // Legacy peer with empty uniqueId still falls back cleanly to binding / hostname.
        EasyTierState legacyState = EasyTierState.fromJson("{"
                + "\"phase\":\"running\",\"signalingConnected\":true,\"ip\":\"10.126.126.4\","
                + "\"peers\":["
                + "  {\"id\":\"p-legacy\",\"hostname\":\"HomePC-sl-server\",\"ip\":\"10.126.126.2\",\"online\":true,\"isSideLantern\":true,\"uniqueId\":\"\",\"basePort\":47989,\"hasDiscoveredBasePort\":true}"
                + "]}");
        EasyTierState.Peer legacyMatched = EasyTierState.findMatchingOnlinePeer(
                "EXPECTED-HOST-UUID", "HomePC", conflictingBinding, legacyState.peers);
        assertNotNull(legacyMatched);
        assertEquals("p-legacy", legacyMatched.id);
    }

    @Test
    public void formatsClientHostnameCleanly() {
        assertEquals("pixel-9-pro-sl-android", EasyTierState.formatClientHostname("Pixel 9 Pro"));
        assertEquals("sidelantern-sl-android", EasyTierState.formatClientHostname("   "));
    }
}
