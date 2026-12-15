package com.limelight;

import com.limelight.tailscale.TailscaleState;

import org.junit.Test;

import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.concurrent.atomic.AtomicInteger;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertNotNull;
import static org.junit.Assert.assertNull;
import static org.junit.Assert.assertTrue;

public class TailscaleStateTest {

    @Test
    public void parsesRunningStateWithPeersAndTarget() {
        String json = "{"
                + "\"phase\":\"running\","
                + "\"ip\":\"100.64.0.10\","
                + "\"dnsName\":\"pixel-8-sl-android.tail123.ts.net.\","
                + "\"hostname\":\"pixel-8-sl-android\","
                + "\"authUrl\":\"\","
                + "\"targetIp\":\"100.64.0.2\","
                + "\"targetBasePort\":47989,"
                + "\"error\":\"\","
                + "\"peers\":["
                + "{\"id\":\"n1\",\"hostname\":\"macbook-sl-server\",\"dnsName\":\"macbook-sl-server.tail123.ts.net.\",\"ip\":\"100.64.0.2\",\"os\":\"macOS\",\"online\":true,\"isSideLantern\":true},"
                + "{\"id\":\"n2\",\"hostname\":\"office-pc\",\"dnsName\":\"office-pc.tail123.ts.net.\",\"ip\":\"100.64.0.3\",\"os\":\"windows\",\"online\":false,\"isSideLantern\":false}"
                + "]"
                + "}";

        TailscaleState state = TailscaleState.parse(json);
        assertEquals(TailscaleState.PHASE_RUNNING, state.phase);
        assertTrue(state.isRunning());
        assertFalse(state.needsLogin());
        assertEquals("100.64.0.10", state.ip);
        assertEquals("pixel-8-sl-android", state.hostname);
        assertEquals("100.64.0.2", state.targetIp);
        assertEquals(47989, state.targetBasePort);
        assertEquals(2, state.peers.size());

        TailscaleState.Peer first = state.peers.get(0);
        assertEquals("macbook-sl-server", first.hostname);
        assertEquals("100.64.0.2", first.ip);
        assertTrue(first.online);
        assertTrue(first.isSideLantern);

        TailscaleState.Peer second = state.peers.get(1);
        assertEquals("office-pc", second.hostname);
        assertFalse(second.online);
        assertFalse(second.isSideLantern);
    }

    @Test
    public void validatesAuthUrlStrictly() {
        assertTrue(TailscaleState.isValidAuthUrl("https://login.tailscale.com/a/1234567890"));
        assertTrue(TailscaleState.isValidAuthUrl("https://tailscale.com/login"));
        assertTrue(TailscaleState.isValidAuthUrl("https://sub.login.tailscale.com/path?x=1"));

        assertFalse(TailscaleState.isValidAuthUrl("http://login.tailscale.com/a/123"));
        assertFalse(TailscaleState.isValidAuthUrl("https://evil-tailscale.com/a/123"));
        assertFalse(TailscaleState.isValidAuthUrl("https://tailscale.com.evil.com/a/123"));
        assertFalse(TailscaleState.isValidAuthUrl("https://user@login.tailscale.com/a/123"));
        assertFalse(TailscaleState.isValidAuthUrl("javascript:alert(1)"));
        assertFalse(TailscaleState.isValidAuthUrl(""));
        assertFalse(TailscaleState.isValidAuthUrl(null));

        TailscaleState withBadAuth = TailscaleState.parse(
                "{\"phase\":\"needs_login\",\"authUrl\":\"https://evil.example.com/phish\"}");
        assertTrue(withBadAuth.needsLogin());
        assertEquals("", withBadAuth.authUrl);

        TailscaleState withGoodAuth = TailscaleState.parse(
                "{\"phase\":\"needs_login\",\"authUrl\":\"https://login.tailscale.com/a/abc\"}");
        assertTrue(withGoodAuth.needsLogin());
        assertEquals("https://login.tailscale.com/a/abc", withGoodAuth.authUrl);
    }

    @Test
    public void handlesEmptyAndMalformedJsonGracefully() {
        TailscaleState empty = TailscaleState.parse("");
        assertEquals(TailscaleState.PHASE_STOPPED, empty.phase);
        assertTrue(empty.peers.isEmpty());

        TailscaleState malformed = TailscaleState.parse("{bad json");
        assertEquals(TailscaleState.PHASE_STOPPED, malformed.phase);

        TailscaleState nullJson = TailscaleState.parse(null);
        assertEquals(TailscaleState.PHASE_STOPPED, nullJson.phase);
    }

    @Test
    public void formatsClientHostnameToDnsSafeSlAndroidSuffix() {
        assertEquals("pixel-8-pro-sl-android",
                TailscaleState.formatClientHostname("Pixel 8 Pro"));
        assertEquals("my-phone-sl-android",
                TailscaleState.formatClientHostname("My_Phone.local"));
        assertEquals("galaxy-s24-sl-android",
                TailscaleState.formatClientHostname("  Galaxy---S24!!  "));
        assertEquals("sidelantern-sl-android",
                TailscaleState.formatClientHostname("中文设备"));
        assertEquals("sidelantern-sl-android",
                TailscaleState.formatClientHostname(""));
        assertEquals("sidelantern-sl-android",
                TailscaleState.formatClientHostname(null));

        String longName = "a".repeat(80);
        String formatted = TailscaleState.formatClientHostname(longName);
        assertEquals(63, formatted.length());
        assertTrue(formatted.endsWith("-sl-android"));

        // Truncation landing on a hyphen must not produce "--sl-android"
        String boundaryHyphen = "a".repeat(51) + " bbbbb";
        String formattedBoundary = TailscaleState.formatClientHostname(boundaryHyphen);
        assertTrue(formattedBoundary.length() <= 63);
        assertFalse(formattedBoundary.contains("--"));
        assertTrue(formattedBoundary.endsWith("-sl-android"));
    }

    @Test
    public void detectsLoopbackProxyActiveForMtuSafety() {
        assertTrue(TailscaleState.isLoopbackProxyActive("127.0.0.1", "100.64.0.2"));
        assertTrue(TailscaleState.isLoopbackProxyActive("localhost", "100.64.0.2"));
        assertFalse(TailscaleState.isLoopbackProxyActive("192.168.1.20", "100.64.0.2"));
        assertFalse(TailscaleState.isLoopbackProxyActive("127.0.0.1", ""));
        assertFalse(TailscaleState.isLoopbackProxyActive("127.0.0.1", null));
        assertFalse(TailscaleState.isLoopbackProxyActive(null, "100.64.0.2"));
    }

    @Test
    public void parsesConnectionModeAndRelayOnStateAndPeers() {
        String json = "{"
                + "\"phase\":\"running\","
                + "\"ip\":\"100.64.0.10\","
                + "\"targetIp\":\"100.64.0.3\","
                + "\"targetBasePort\":47989,"
                + "\"connectionMode\":\"relay\","
                + "\"relay\":\"hkg\","
                + "\"peers\":["
                + "{\"id\":\"p1\",\"hostname\":\"mac-sl-server\",\"ip\":\"100.64.0.2\",\"online\":true,\"isSideLantern\":true,\"connectionMode\":\"direct\",\"relay\":\"\"},"
                + "{\"id\":\"p2\",\"hostname\":\"win-sl-server\",\"ip\":\"100.64.0.3\",\"online\":true,\"isSideLantern\":true,\"connectionMode\":\"relay\",\"relay\":\"hkg\"},"
                + "{\"id\":\"p3\",\"hostname\":\"idle-box\",\"ip\":\"100.64.0.4\",\"online\":true,\"isSideLantern\":false}"
                + "]"
                + "}";

        TailscaleState state = TailscaleState.parse(json);
        assertEquals(TailscaleState.MODE_RELAY, state.connectionMode);
        assertEquals("hkg", state.relay);
        assertEquals(3, state.peers.size());

        TailscaleState.Peer directPeer = state.peers.get(0);
        assertEquals(TailscaleState.MODE_DIRECT, directPeer.connectionMode);
        assertTrue(directPeer.isDirect());
        assertFalse(directPeer.isRelay());
        assertEquals("", directPeer.relay);

        TailscaleState.Peer relayPeer = state.peers.get(1);
        assertEquals(TailscaleState.MODE_RELAY, relayPeer.connectionMode);
        assertTrue(relayPeer.isRelay());
        assertFalse(relayPeer.isDirect());
        assertEquals("hkg", relayPeer.relay);

        // Omitted connectionMode / relay default safely to idle / ""
        TailscaleState.Peer omittedPeer = state.peers.get(2);
        assertEquals(TailscaleState.MODE_IDLE, omittedPeer.connectionMode);
        assertFalse(omittedPeer.isDirect());
        assertFalse(omittedPeer.isRelay());
        assertEquals("", omittedPeer.relay);

        // Omitted top-level connectionMode / relay default to ""
        TailscaleState noMode = TailscaleState.parse("{\"phase\":\"running\"}");
        assertEquals("", noMode.connectionMode);
        assertEquals("", noMode.relay);
    }

    @Test
    public void preservesLoopbackTargetOnlyWhenRunningAndMatchingUuid() {
        assertTrue(TailscaleState.shouldPreserveLoopbackTarget(
                "uuid-1", "uuid-1", "100.64.0.2", TailscaleState.PHASE_RUNNING));
        assertFalse(TailscaleState.shouldPreserveLoopbackTarget(
                "uuid-2", "uuid-1", "100.64.0.2", TailscaleState.PHASE_RUNNING));
        assertFalse(TailscaleState.shouldPreserveLoopbackTarget(
                "uuid-1", "uuid-1", "", TailscaleState.PHASE_RUNNING));
        assertFalse(TailscaleState.shouldPreserveLoopbackTarget(
                "uuid-1", "uuid-1", "100.64.0.2", TailscaleState.PHASE_STOPPED));
        assertFalse(TailscaleState.shouldPreserveLoopbackTarget(
                null, "uuid-1", "100.64.0.2", TailscaleState.PHASE_RUNNING));
    }

    @Test
    public void matchesOnlineTailnetPeerForOfflineHost() {
        TailscaleState state = TailscaleState.parse("{"
                + "\"phase\":\"running\","
                + "\"peers\":["
                + "{\"id\":\"p1\",\"hostname\":\"macbook-pro-sl-server\",\"ip\":\"100.64.0.2\",\"online\":true,\"isSideLantern\":true},"
                + "{\"id\":\"p2\",\"hostname\":\"offline-mac-sl-server\",\"ip\":\"100.64.0.3\",\"online\":false,\"isSideLantern\":true}"
                + "]"
                + "}");

        TailscaleState.Peer match = TailscaleState.findMatchingOnlinePeer("MacBook Pro.local", state.peers);
        assertTrue(match != null);
        assertEquals("100.64.0.2", match.ip);

        // Offline peer must not match
        assertEquals(null, TailscaleState.findMatchingOnlinePeer("offline-mac", state.peers));
        // Non-existent host must not match
        assertEquals(null, TailscaleState.findMatchingOnlinePeer("unknown-pc", state.peers));
    }

    @Test
    public void parsesRecoveringPhaseAndBuildsRecoveringSnapshot() {
        TailscaleState parsed = TailscaleState.parse("{\"phase\":\"recovering\",\"ip\":\"100.64.0.10\",\"targetIp\":\"100.64.0.2\"}");
        assertEquals(TailscaleState.PHASE_RECOVERING, parsed.phase);
        assertTrue(parsed.isRecovering());
        assertTrue(parsed.isStartingOrRecovering());
        assertFalse(parsed.isRunning());

        TailscaleState running = TailscaleState.parse("{"
                + "\"phase\":\"running\","
                + "\"ip\":\"100.64.0.10\","
                + "\"hostname\":\"pixel-8-sl-android\","
                + "\"targetIp\":\"100.64.0.2\","
                + "\"targetBasePort\":48000,"
                + "\"connectionMode\":\"relay\","
                + "\"relay\":\"hkg\","
                + "\"error\":\"old error\","
                + "\"peers\":[{\"id\":\"p1\",\"hostname\":\"mac-sl-server\",\"ip\":\"100.64.0.2\",\"online\":true}]"
                + "}");
        TailscaleState recovering = TailscaleState.recoveringFrom(running);
        assertTrue(recovering.isRecovering());
        assertEquals("100.64.0.10", recovering.ip);
        assertEquals("100.64.0.2", recovering.targetIp);
        assertEquals(48000, recovering.targetBasePort);
        assertEquals("", recovering.error);
        assertEquals(1, recovering.peers.size());
    }

    @Test
    public void classifiesLanLoopbackAndTailscaleAddresses() {
        assertTrue(TailscaleState.isLanAddress("192.168.1.50"));
        assertTrue(TailscaleState.isLanAddress("10.0.0.12"));
        assertTrue(TailscaleState.isLanAddress("172.16.0.5"));
        assertTrue(TailscaleState.isLanAddress("172.31.255.1"));
        assertTrue(TailscaleState.isLanAddress("169.254.10.2"));
        assertTrue(TailscaleState.isLanAddress("fe80::1"));
        assertTrue(TailscaleState.isLanAddress("MacBook.local"));
        assertTrue(TailscaleState.isLanAddress("workstation"));

        assertFalse(TailscaleState.isLanAddress("127.0.0.1"));
        assertFalse(TailscaleState.isLanAddress("localhost"));
        assertFalse(TailscaleState.isLanAddress("100.64.0.2"));
        assertFalse(TailscaleState.isLanAddress("100.127.255.254"));
        assertFalse(TailscaleState.isLanAddress("fd7a:115c:a1e0::1"));
        assertFalse(TailscaleState.isLanAddress("203.0.113.10"));
        assertFalse(TailscaleState.isLanAddress("pc.example.com"));
        assertFalse(TailscaleState.isLanAddress("172.32.0.1"));

        assertTrue(TailscaleState.isTailscaleIp("100.64.0.2"));
        assertTrue(TailscaleState.isTailscaleIp("100.100.100.100"));
        assertTrue(TailscaleState.isTailscaleIp("fd7a:115c:a1e0::ab12"));
        assertFalse(TailscaleState.isTailscaleIp("100.63.0.1"));
        assertFalse(TailscaleState.isTailscaleIp("192.168.1.2"));

        assertTrue(TailscaleState.isLoopbackAddress("127.0.0.1"));
        assertTrue(TailscaleState.isLoopbackAddress("127.0.1.1"));
        assertTrue(TailscaleState.isLoopbackAddress("localhost"));
        assertTrue(TailscaleState.isLoopbackAddress("[::1]"));
        assertFalse(TailscaleState.isLoopbackAddress("192.168.1.2"));
    }

    @Test
    public void encodesDecodesPeerBindingsAndPrioritizesPersistedIdentity() {
        Map<String, TailscaleState.PeerBinding> original = new LinkedHashMap<>();
        original.put("uuid-mac", new TailscaleState.PeerBinding("100.64.0.2", "peer-1", "mac-sl-server", 47989));
        original.put("uuid-win", new TailscaleState.PeerBinding("100.64.0.3", "peer-2", "win-sl-server", 48000));

        String encoded = TailscaleState.encodeBindings(original);
        Map<String, TailscaleState.PeerBinding> decoded = TailscaleState.decodeBindings(encoded);
        assertEquals(2, decoded.size());
        assertEquals(original.get("uuid-mac"), decoded.get("uuid-mac"));
        assertEquals(original.get("uuid-win"), decoded.get("uuid-win"));
        assertTrue(TailscaleState.decodeBindings("{malformed").isEmpty());

        TailscaleState state = TailscaleState.parse("{"
                + "\"phase\":\"running\","
                + "\"peers\":["
                + "{\"id\":\"peer-1\",\"hostname\":\"renamed-box-sl-server\",\"ip\":\"100.64.0.99\",\"online\":true,\"isSideLantern\":true},"
                + "{\"id\":\"peer-2\",\"hostname\":\"other-pc\",\"ip\":\"100.64.0.3\",\"online\":true,\"isSideLantern\":true}"
                + "]"
                + "}");

        // Matches by persisted peerId even when hostname and IP changed
        TailscaleState.Peer matchedById = TailscaleState.findMatchingOnlinePeer(
                "Old Display Name", decoded.get("uuid-mac"), state.peers);
        assertNotNull(matchedById);
        assertEquals("100.64.0.99", matchedById.ip);

        // Matches by persisted IP when peerId absent
        TailscaleState.PeerBinding ipOnly = new TailscaleState.PeerBinding("100.64.0.3", "", "", 47989);
        TailscaleState.Peer matchedByIp = TailscaleState.findMatchingOnlinePeer("Unrelated", ipOnly, state.peers);
        assertNotNull(matchedByIp);
        assertEquals("peer-2", matchedByIp.id);
    }

    @Test
    public void routeArbitrationPrefersLanAndShortCircuitsTailscaleAndWan() throws Exception {
        TailscaleState ts = TailscaleState.parse("{"
                + "\"phase\":\"running\","
                + "\"targetIp\":\"100.64.0.2\","
                + "\"peers\":[{\"id\":\"p1\",\"hostname\":\"mac-sl-server\",\"ip\":\"100.64.0.2\",\"online\":true,\"connectionMode\":\"direct\"}]"
                + "}");
        TailscaleState.PeerBinding binding = new TailscaleState.PeerBinding("100.64.0.2", "p1", "mac-sl-server", 47989);
        TailscaleState.RouteArbitrationInput input = new TailscaleState.RouteArbitrationInput(
                true, ts, false, "uuid-1", "Mac", binding, true);

        AtomicInteger loopbackCalls = new AtomicInteger();
        AtomicInteger peerProbeCalls = new AtomicInteger();
        AtomicInteger wanCalls = new AtomicInteger();

        TailscaleState.RouteDecision decision = TailscaleState.arbitrateRoute(input, new TailscaleState.RouteProber() {
            @Override
            public boolean probeLan() {
                return true;
            }

            @Override
            public boolean probeLoopback() {
                loopbackCalls.incrementAndGet();
                return true;
            }

            @Override
            public boolean probeTailscalePeer(TailscaleState.Peer peer) {
                peerProbeCalls.incrementAndGet();
                return true;
            }

            @Override
            public boolean probeWan() {
                wanCalls.incrementAndGet();
                return true;
            }
        });

        assertEquals(TailscaleState.PollStatus.ONLINE, decision.status);
        assertEquals(TailscaleState.HostRoute.LAN, decision.route);
        assertEquals(0, loopbackCalls.get());
        assertEquals(0, peerProbeCalls.get());
        assertEquals(0, wanCalls.get());
    }

    @Test
    public void routeArbitrationReturnsCheckingWhileTailscaleRecoveringForAssociatedHost() throws Exception {
        TailscaleState recovering = TailscaleState.parse("{\"phase\":\"recovering\",\"targetIp\":\"100.64.0.2\"}");
        TailscaleState.PeerBinding binding = new TailscaleState.PeerBinding("100.64.0.2", "p1", "mac-sl-server", 47989);

        TailscaleState.RouteArbitrationInput associatedInput = new TailscaleState.RouteArbitrationInput(
                true, recovering, true, "uuid-1", "Mac", binding, false);
        TailscaleState.RouteDecision checking = TailscaleState.arbitrateRoute(
                associatedInput, stubProber(false, false, false, false));
        assertEquals(TailscaleState.PollStatus.CHECKING, checking.status);
        assertEquals(TailscaleState.HostRoute.NONE, checking.route);

        // Unassociated host falls through to WAN or OFFLINE instead of sticking in CHECKING
        TailscaleState.RouteArbitrationInput unassociatedInput = new TailscaleState.RouteArbitrationInput(
                true, recovering, true, "uuid-other", "OfficePC", null, false);
        TailscaleState.RouteDecision wanFallback = TailscaleState.arbitrateRoute(
                unassociatedInput, stubProber(false, false, false, true));
        assertEquals(TailscaleState.PollStatus.ONLINE, wanFallback.status);
        assertEquals(TailscaleState.HostRoute.WAN, wanFallback.route);
    }

    @Test
    public void routeArbitrationNeverFakesOnlineWhenLoopbackProbeFails() throws Exception {
        TailscaleState running = TailscaleState.parse("{"
                + "\"phase\":\"running\","
                + "\"targetIp\":\"100.64.0.2\","
                + "\"connectionMode\":\"relay\","
                + "\"relay\":\"hkg\","
                + "\"peers\":[{\"id\":\"p1\",\"hostname\":\"mac-sl-server\",\"ip\":\"100.64.0.2\",\"online\":true,\"connectionMode\":\"relay\",\"relay\":\"hkg\"}]"
                + "}");
        TailscaleState.PeerBinding binding = new TailscaleState.PeerBinding("100.64.0.2", "p1", "mac-sl-server", 47989);
        TailscaleState.RouteArbitrationInput input = new TailscaleState.RouteArbitrationInput(
                true, running, false, "uuid-1", "Mac", binding, true);

        // Loopback probe fails and WAN fails -> must honestly return OFFLINE (never fake ONLINE)
        TailscaleState.RouteDecision offline = TailscaleState.arbitrateRoute(
                input, stubProber(false, false, true, false));
        assertEquals(TailscaleState.PollStatus.OFFLINE, offline.status);
        assertEquals(TailscaleState.HostRoute.NONE, offline.route);
        assertFalse(offline.usedLoopback);

        // Loopback probe succeeds -> ONLINE with TAILSCALE_RELAY + relay region
        TailscaleState.RouteDecision online = TailscaleState.arbitrateRoute(
                input, stubProber(false, true, false, false));
        assertEquals(TailscaleState.PollStatus.ONLINE, online.status);
        assertEquals(TailscaleState.HostRoute.TAILSCALE_RELAY, online.route);
        assertEquals("hkg", online.relay);
        assertTrue(online.usedLoopback);
        assertFalse(online.usedPeerProbe);
    }

    @Test
    public void routeArbitrationProbesNonTargetPeerWithoutHijackingLoopback() throws Exception {
        TailscaleState running = TailscaleState.parse("{"
                + "\"phase\":\"running\","
                + "\"targetIp\":\"100.64.0.99\","
                + "\"peers\":["
                + "{\"id\":\"p2\",\"hostname\":\"studio-mac-sl-server\",\"ip\":\"100.64.0.5\",\"online\":true,\"connectionMode\":\"direct\",\"relay\":\"\"}"
                + "]"
                + "}");
        TailscaleState.PeerBinding binding = new TailscaleState.PeerBinding("100.64.0.5", "p2", "studio-mac-sl-server", 47989);
        TailscaleState.RouteArbitrationInput input = new TailscaleState.RouteArbitrationInput(
                true, running, false, "uuid-2", "Studio Mac", binding, false);

        AtomicInteger loopbackCalls = new AtomicInteger();
        AtomicInteger peerProbeCalls = new AtomicInteger();
        TailscaleState.RouteDecision decision = TailscaleState.arbitrateRoute(input, new TailscaleState.RouteProber() {
            @Override
            public boolean probeLan() {
                return false;
            }

            @Override
            public boolean probeLoopback() {
                loopbackCalls.incrementAndGet();
                return false;
            }

            @Override
            public boolean probeTailscalePeer(TailscaleState.Peer peer) {
                peerProbeCalls.incrementAndGet();
                return "100.64.0.5".equals(peer.ip);
            }

            @Override
            public boolean probeWan() {
                return false;
            }
        });

        assertEquals(TailscaleState.PollStatus.ONLINE, decision.status);
        assertEquals(TailscaleState.HostRoute.TAILSCALE_DIRECT, decision.route);
        assertTrue(decision.route.isTailscale());
        assertTrue(decision.usedPeerProbe);
        assertFalse(decision.usedLoopback);
        assertEquals(0, loopbackCalls.get());
        assertEquals(1, peerProbeCalls.get());

        // When peer probe fails and WAN fails, honestly report OFFLINE
        TailscaleState.RouteDecision failedProbe = TailscaleState.arbitrateRoute(
                input, stubProber(false, true, false, false));
        assertEquals(TailscaleState.PollStatus.OFFLINE, failedProbe.status);
        assertEquals(TailscaleState.HostRoute.NONE, failedProbe.route);
        assertNull(failedProbe.matchedPeer);
    }

    @Test
    public void routeInfoForPeerResolvesDirectRelayAndFallback() {
        TailscaleState state = TailscaleState.parse("{\"phase\":\"running\",\"targetIp\":\"100.64.0.4\",\"connectionMode\":\"relay\",\"relay\":\"tok\"}");
        TailscaleState.Peer direct = new TailscaleState.Peer("1", "a", "", "100.64.0.2", "mac", true, true, "direct", "");
        TailscaleState.Peer relay = new TailscaleState.Peer("2", "b", "", "100.64.0.3", "win", true, true, "relay", "sin");
        TailscaleState.Peer idleTarget = new TailscaleState.Peer("3", "c", "", "100.64.0.4", "mac", true, true, "idle", "");

        TailscaleState.RouteInfo r1 = TailscaleState.routeInfoForPeer(direct, state);
        assertEquals(TailscaleState.HostRoute.TAILSCALE_DIRECT, r1.route);
        assertEquals("", r1.relay);

        TailscaleState.RouteInfo r2 = TailscaleState.routeInfoForPeer(relay, state);
        assertEquals(TailscaleState.HostRoute.TAILSCALE_RELAY, r2.route);
        assertEquals("sin", r2.relay);

        TailscaleState.RouteInfo r3 = TailscaleState.routeInfoForPeer(idleTarget, state);
        assertEquals(TailscaleState.HostRoute.TAILSCALE_RELAY, r3.route);
        assertEquals("tok", r3.relay);

        assertFalse(TailscaleState.HostRoute.LAN.isTailscale());
        assertFalse(TailscaleState.HostRoute.WAN.isTailscale());
        assertFalse(TailscaleState.HostRoute.NONE.isTailscale());
        assertTrue(TailscaleState.HostRoute.TAILSCALE_DIRECT.isTailscale());
        assertTrue(TailscaleState.HostRoute.TAILSCALE_RELAY.isTailscale());
        assertTrue(TailscaleState.hasTailscaleAssociation("unknown", new TailscaleState.PeerBinding("100.64.0.2", "", "", 47989), Collections.emptyList()));
    }

    private static TailscaleState.RouteProber stubProber(boolean lan, boolean loopback, boolean peerProbe, boolean wan) {
        return new TailscaleState.RouteProber() {
            @Override
            public boolean probeLan() {
                return lan;
            }

            @Override
            public boolean probeLoopback() {
                return loopback;
            }

            @Override
            public boolean probeTailscalePeer(TailscaleState.Peer peer) {
                return peerProbe;
            }

            @Override
            public boolean probeWan() {
                return wan;
            }
        };
    }

    @Test
    public void parsesPeerCustomBasePortAndHandlesExplicitResetVsLegacyFallback() {
        TailscaleState state = TailscaleState.parse("{"
                + "\"phase\":\"running\","
                + "\"peers\":["
                + "{\"id\":\"p1\",\"hostname\":\"custom-sl-server\",\"ip\":\"100.64.2.1\",\"online\":true,\"isSideLantern\":true,\"basePort\":48989},"
                + "{\"id\":\"p2\",\"hostname\":\"legacy-sl-server\",\"ip\":\"100.64.2.2\",\"online\":true,\"isSideLantern\":true},"
                + "{\"id\":\"p3\",\"hostname\":\"bad-sl-server\",\"ip\":\"100.64.2.3\",\"online\":true,\"isSideLantern\":true,\"basePort\":80},"
                + "{\"id\":\"p4\",\"hostname\":\"reset-sl-server\",\"ip\":\"100.64.2.4\",\"online\":true,\"isSideLantern\":true,\"basePort\":47989}"
                + "]"
                + "}");
        assertEquals(4, state.peers.size());
        TailscaleState.PeerBinding staleCustomBinding =
                new TailscaleState.PeerBinding("100.64.2.4", "p4", "reset-sl-server", 48989);
        TailscaleState.PeerBinding legacyCustomBinding =
                new TailscaleState.PeerBinding("100.64.2.2", "p2", "legacy-sl-server", 48989);

        // Custom discovered port overrides default binding
        assertEquals(48989, state.peers.get(0).basePort);
        assertTrue(state.peers.get(0).hasDiscoveredBasePort);
        assertEquals(48989, TailscaleState.resolvePeerBasePort(state.peers.get(0), null));

        // Legacy peer (omitted basePort) preserves persisted custom binding
        assertEquals(TailscaleState.DEFAULT_BASE_PORT, state.peers.get(1).basePort);
        assertFalse(state.peers.get(1).hasDiscoveredBasePort);
        assertEquals(48989, TailscaleState.resolvePeerBasePort(state.peers.get(1), legacyCustomBinding));

        // Out-of-range port is ignored and treated as undiscovered
        assertEquals(TailscaleState.DEFAULT_BASE_PORT, state.peers.get(2).basePort);
        assertFalse(state.peers.get(2).hasDiscoveredBasePort);

        // Explicitly advertised 47989 overrides stale 48989 binding (48989 -> 47989 reset)
        assertEquals(47989, state.peers.get(3).basePort);
        assertTrue(state.peers.get(3).hasDiscoveredBasePort);
        assertEquals(47989, TailscaleState.resolvePeerBasePort(state.peers.get(3), staleCustomBinding));
    }
}
