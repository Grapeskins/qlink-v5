package com.limelight.tailscale;

import com.limelight.network.MeshRoute;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.net.URI;
import java.net.URISyntaxException;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Objects;

/**
 * Immutable state model, JSON parser, auth URL validator, and hostname formatter
 * for embedded Tailscale (tsnet-mobile). Pure Java for JVM unit testing.
 */
public final class TailscaleState {
    public static final String PHASE_STOPPED = "stopped";
    public static final String PHASE_STARTING = "starting";
    public static final String PHASE_RECOVERING = "recovering";
    public static final String PHASE_NEEDS_LOGIN = "needs_login";
    public static final String PHASE_NEEDS_MACHINE_AUTH = "needs_machine_auth";
    public static final String PHASE_RUNNING = "running";
    public static final String PHASE_ERROR = "error";

    public static final String MODE_DIRECT = "direct";
    public static final String MODE_RELAY = "relay";
    public static final String MODE_IDLE = "idle";

    public static final String LOOPBACK_HOST = "127.0.0.1";
    public static final int DEFAULT_BASE_PORT = 47989;

    private static final String ANDROID_HOSTNAME_SUFFIX = "-sl-android";
    private static final String DEFAULT_HOSTNAME_BASE = "sidelantern";
    private static final int MAX_DNS_LABEL_LEN = 63;

    /**
     * Effective transport route currently verified for a host.
     */
    public enum HostRoute {
        NONE,
        LAN,
        TAILSCALE_DIRECT,
        TAILSCALE_RELAY,
        WAN;

        public boolean isTailscale() {
            return this == TAILSCALE_DIRECT || this == TAILSCALE_RELAY;
        }
    }

    /**
     * Maps a Tailscale-specific host route into the provider-agnostic {@link MeshRoute}
     * stored by NetworkRouter.
     */
    public static MeshRoute toMeshRoute(HostRoute route) {
        if (route == null) {
            return MeshRoute.NONE;
        }
        switch (route) {
            case LAN:
                return MeshRoute.LAN;
            case TAILSCALE_DIRECT:
                return MeshRoute.MESH_DIRECT;
            case TAILSCALE_RELAY:
                return MeshRoute.MESH_RELAY;
            case WAN:
                return MeshRoute.WAN;
            case NONE:
            default:
                return MeshRoute.NONE;
        }
    }

    /**
     * Immutable route + optional DERP relay region code for a single host.
     */
    public static final class RouteInfo {
        public static final RouteInfo NONE = new RouteInfo(HostRoute.NONE, "");
        public static final RouteInfo LAN = new RouteInfo(HostRoute.LAN, "");
        public static final RouteInfo WAN = new RouteInfo(HostRoute.WAN, "");

        public final HostRoute route;
        public final String relay;

        public RouteInfo(HostRoute route, String relay) {
            this.route = route != null ? route : HostRoute.NONE;
            this.relay = relay != null ? relay : "";
        }

        @Override
        public boolean equals(Object o) {
            if (this == o) {
                return true;
            }
            if (!(o instanceof RouteInfo)) {
                return false;
            }
            RouteInfo that = (RouteInfo) o;
            return route == that.route && relay.equals(that.relay);
        }

        @Override
        public int hashCode() {
            return Objects.hash(route, relay);
        }
    }

    /**
     * Persisted host UUID -> Tailnet peer binding so saved hosts retain their
     * Tailscale identity across app restarts without altering Moonlight's DB schema.
     */
    public static final class PeerBinding {
        public final String ip;
        public final String peerId;
        public final String hostname;
        public final int basePort;

        public PeerBinding(String ip, String peerId, String hostname, int basePort) {
            this.ip = ip != null ? ip.trim() : "";
            this.peerId = peerId != null ? peerId.trim() : "";
            this.hostname = hostname != null ? hostname.trim() : "";
            this.basePort = basePort > 0 ? basePort : DEFAULT_BASE_PORT;
        }

        public boolean hasIdentity() {
            return !ip.isEmpty() || !peerId.isEmpty() || !hostname.isEmpty();
        }

        public JSONObject toJson() throws JSONException {
            JSONObject obj = new JSONObject();
            obj.put("ip", ip);
            obj.put("peerId", peerId);
            obj.put("hostname", hostname);
            obj.put("basePort", basePort);
            return obj;
        }

        public static PeerBinding fromJson(JSONObject obj) {
            if (obj == null) {
                return null;
            }
            PeerBinding binding = new PeerBinding(
                    obj.optString("ip", ""),
                    obj.optString("peerId", ""),
                    obj.optString("hostname", ""),
                    obj.optInt("basePort", DEFAULT_BASE_PORT));
            return binding.hasIdentity() ? binding : null;
        }

        @Override
        public boolean equals(Object o) {
            if (this == o) {
                return true;
            }
            if (!(o instanceof PeerBinding)) {
                return false;
            }
            PeerBinding that = (PeerBinding) o;
            return basePort == that.basePort
                    && ip.equals(that.ip)
                    && peerId.equals(that.peerId)
                    && hostname.equals(that.hostname);
        }

        @Override
        public int hashCode() {
            return Objects.hash(ip, peerId, hostname, basePort);
        }
    }

    /**
     * Reachability outcome produced by Section 2.3 route arbitration.
     */
    public enum PollStatus {
        ONLINE,
        CHECKING,
        OFFLINE
    }

    /**
     * Inputs for pure Section 2.3 host route arbitration.
     */
    public static final class RouteArbitrationInput {
        public final boolean tailscaleEnabled;
        public final TailscaleState tailscaleState;
        public final boolean tailscaleNeedsRecovery;
        public final String hostUuid;
        public final String hostName;
        public final PeerBinding binding;
        public final boolean isCurrentLoopbackTarget;

        public RouteArbitrationInput(boolean tailscaleEnabled,
                                     TailscaleState tailscaleState,
                                     boolean tailscaleNeedsRecovery,
                                     String hostUuid,
                                     String hostName,
                                     PeerBinding binding,
                                     boolean isCurrentLoopbackTarget) {
            this.tailscaleEnabled = tailscaleEnabled;
            this.tailscaleState = tailscaleState != null ? tailscaleState : stopped();
            this.tailscaleNeedsRecovery = tailscaleNeedsRecovery;
            this.hostUuid = hostUuid != null ? hostUuid : "";
            this.hostName = hostName != null ? hostName : "";
            this.binding = binding;
            this.isCurrentLoopbackTarget = isCurrentLoopbackTarget;
        }
    }

    /**
     * Lazy probe callbacks invoked in strict priority order (LAN -> Tailscale -> WAN).
     */
    public interface RouteProber {
        boolean probeLan() throws InterruptedException;

        boolean probeLoopback() throws InterruptedException;

        boolean probeTailscalePeer(Peer peer) throws InterruptedException;

        boolean probeWan() throws InterruptedException;
    }

    /**
     * Deterministic output of Section 2.3 route arbitration.
     */
    public static final class RouteDecision {
        public final PollStatus status;
        public final HostRoute route;
        public final String relay;
        public final boolean usedLoopback;
        public final boolean usedPeerProbe;
        public final Peer matchedPeer;

        public RouteDecision(PollStatus status,
                             HostRoute route,
                             String relay,
                             boolean usedLoopback,
                             boolean usedPeerProbe,
                             Peer matchedPeer) {
            this.status = status != null ? status : PollStatus.OFFLINE;
            this.route = route != null ? route : HostRoute.NONE;
            this.relay = relay != null ? relay : "";
            this.usedLoopback = usedLoopback;
            this.usedPeerProbe = usedPeerProbe;
            this.matchedPeer = matchedPeer;
        }
    }

    public static final class Peer {
        public final String id;
        public final String hostname;
        public final String dnsName;
        public final String ip;
        public final String os;
        public final boolean online;
        public final boolean isSideLantern;
        public final int basePort;
        public final boolean hasDiscoveredBasePort;
        public final String connectionMode;
        public final String relay;
        public final String uniqueId;

        public Peer(String id,
                    String hostname,
                    String dnsName,
                    String ip,
                    String os,
                    boolean online,
                    boolean isSideLantern) {
            this(id, hostname, dnsName, ip, os, online, isSideLantern, MODE_IDLE, "", DEFAULT_BASE_PORT, false, "");
        }

        public Peer(String id,
                    String hostname,
                    String dnsName,
                    String ip,
                    String os,
                    boolean online,
                    boolean isSideLantern,
                    String connectionMode,
                    String relay) {
            this(id, hostname, dnsName, ip, os, online, isSideLantern, connectionMode, relay, DEFAULT_BASE_PORT, false, "");
        }

        public Peer(String id,
                    String hostname,
                    String dnsName,
                    String ip,
                    String os,
                    boolean online,
                    boolean isSideLantern,
                    String connectionMode,
                    String relay,
                    int basePort) {
            this(id, hostname, dnsName, ip, os, online, isSideLantern, connectionMode, relay, basePort,
                    basePort >= 1029 && basePort <= 65514, "");
        }

        public Peer(String id,
                    String hostname,
                    String dnsName,
                    String ip,
                    String os,
                    boolean online,
                    boolean isSideLantern,
                    String connectionMode,
                    String relay,
                    int basePort,
                    boolean hasDiscoveredBasePort) {
            this(id, hostname, dnsName, ip, os, online, isSideLantern, connectionMode, relay, basePort,
                    hasDiscoveredBasePort, "");
        }

        public Peer(String id,
                    String hostname,
                    String dnsName,
                    String ip,
                    String os,
                    boolean online,
                    boolean isSideLantern,
                    String connectionMode,
                    String relay,
                    int basePort,
                    boolean hasDiscoveredBasePort,
                    String uniqueId) {
            this.id = id != null ? id : "";
            this.hostname = hostname != null ? hostname : "";
            this.dnsName = dnsName != null ? dnsName : "";
            this.ip = ip != null ? ip : "";
            this.os = os != null ? os : "";
            this.online = online;
            this.isSideLantern = isSideLantern;
            boolean validPort = basePort >= 1029 && basePort <= 65514;
            this.basePort = validPort ? basePort : DEFAULT_BASE_PORT;
            this.hasDiscoveredBasePort = hasDiscoveredBasePort && validPort;
            this.connectionMode = (connectionMode != null && !connectionMode.isEmpty())
                    ? connectionMode : MODE_IDLE;
            this.relay = relay != null ? relay : "";
            this.uniqueId = uniqueId != null ? uniqueId.trim() : "";
        }

        public int resolveBasePort(int fallbackBasePort) {
            if (hasDiscoveredBasePort) {
                return basePort;
            }
            return (fallbackBasePort >= 1029 && fallbackBasePort <= 65514)
                    ? fallbackBasePort
                    : DEFAULT_BASE_PORT;
        }

        public boolean isDirect() {
            return MODE_DIRECT.equals(connectionMode);
        }

        public boolean isRelay() {
            return MODE_RELAY.equals(connectionMode);
        }

        public String displayName() {
            if (!hostname.isEmpty()) {
                return hostname;
            }
            if (!dnsName.isEmpty()) {
                return dnsName;
            }
            return ip;
        }
    }

    public final String phase;
    public final String ip;
    public final String dnsName;
    public final String hostname;
    public final String authUrl;
    public final String targetIp;
    public final int targetBasePort;
    public final String connectionMode;
    public final String relay;
    public final String error;
    public final List<Peer> peers;

    public TailscaleState(String phase,
                          String ip,
                          String dnsName,
                          String hostname,
                          String authUrl,
                          String targetIp,
                          int targetBasePort,
                          String error,
                          List<Peer> peers) {
        this(phase, ip, dnsName, hostname, authUrl, targetIp, targetBasePort, "", "", error, peers);
    }

    public TailscaleState(String phase,
                          String ip,
                          String dnsName,
                          String hostname,
                          String authUrl,
                          String targetIp,
                          int targetBasePort,
                          String connectionMode,
                          String relay,
                          String error,
                          List<Peer> peers) {
        this.phase = phase != null && !phase.isEmpty() ? phase : PHASE_STOPPED;
        this.ip = ip != null ? ip : "";
        this.dnsName = dnsName != null ? dnsName : "";
        this.hostname = hostname != null ? hostname : "";
        this.authUrl = isValidAuthUrl(authUrl) ? authUrl : "";
        this.targetIp = targetIp != null ? targetIp : "";
        this.targetBasePort = targetBasePort > 0 ? targetBasePort : DEFAULT_BASE_PORT;
        this.connectionMode = connectionMode != null ? connectionMode : "";
        this.relay = relay != null ? relay : "";
        this.error = error != null ? error : "";
        this.peers = peers != null
                ? Collections.unmodifiableList(new ArrayList<>(peers))
                : Collections.emptyList();
    }

    public static TailscaleState stopped() {
        return new TailscaleState(
                PHASE_STOPPED, "", "", "", "", "", DEFAULT_BASE_PORT, "", Collections.emptyList());
    }

    public static TailscaleState errorState(String errorMessage) {
        return new TailscaleState(
                PHASE_ERROR, "", "", "", "", "", DEFAULT_BASE_PORT, errorMessage, Collections.emptyList());
    }

    public static TailscaleState recoveringFrom(TailscaleState previous) {
        if (previous == null) {
            return new TailscaleState(
                    PHASE_RECOVERING, "", "", "", "", "", DEFAULT_BASE_PORT, "", "", "", Collections.emptyList());
        }
        return new TailscaleState(
                PHASE_RECOVERING,
                previous.ip,
                previous.dnsName,
                previous.hostname,
                "",
                previous.targetIp,
                previous.targetBasePort,
                previous.connectionMode,
                previous.relay,
                "",
                previous.peers);
    }

    public boolean isRunning() {
        return PHASE_RUNNING.equals(phase);
    }

    public boolean isRecovering() {
        return PHASE_RECOVERING.equals(phase);
    }

    public boolean isStartingOrRecovering() {
        return PHASE_STARTING.equals(phase) || PHASE_RECOVERING.equals(phase);
    }

    public boolean needsLogin() {
        return PHASE_NEEDS_LOGIN.equals(phase);
    }

    public static TailscaleState parse(String stateJson) {
        if (stateJson == null || stateJson.trim().isEmpty()) {
            return stopped();
        }
        try {
            JSONObject obj = new JSONObject(stateJson);
            String phase = obj.optString("phase", PHASE_STOPPED);
            String ip = obj.optString("ip", "");
            String dnsName = obj.optString("dnsName", "");
            String hostname = obj.optString("hostname", "");
            String authUrl = obj.optString("authUrl", "");
            String targetIp = obj.optString("targetIp", "");
            int targetBasePort = obj.optInt("targetBasePort", DEFAULT_BASE_PORT);
            String connectionMode = obj.optString("connectionMode", "");
            String relay = obj.optString("relay", "");
            String error = obj.optString("error", "");

            List<Peer> parsedPeers = new ArrayList<>();
            JSONArray peersArr = obj.optJSONArray("peers");
            if (peersArr != null) {
                for (int i = 0; i < peersArr.length(); i++) {
                    JSONObject p = peersArr.optJSONObject(i);
                    if (p == null) {
                        continue;
                    }
                    String pHostname = p.optString("hostname", "");
                    boolean isSl = p.has("isSideLantern")
                            ? p.optBoolean("isSideLantern", false)
                            : pHostname.toLowerCase(Locale.ROOT).endsWith("-sl-server");
                    int pBasePort = DEFAULT_BASE_PORT;
                    boolean hasDiscoveredBasePort = false;
                    if (p.has("basePort") && !p.isNull("basePort")) {
                        int rawBasePort = p.optInt("basePort", 0);
                        if (rawBasePort >= 1029 && rawBasePort <= 65514) {
                            pBasePort = rawBasePort;
                            hasDiscoveredBasePort = true;
                        }
                    }
                    parsedPeers.add(new Peer(
                            p.optString("id", ""),
                            pHostname,
                            p.optString("dnsName", ""),
                            p.optString("ip", ""),
                            p.optString("os", ""),
                            p.optBoolean("online", false),
                            isSl,
                            p.optString("connectionMode", MODE_IDLE),
                            p.optString("relay", ""),
                            pBasePort,
                            hasDiscoveredBasePort,
                            p.optString("uniqueId", "")
                    ));
                }
            }

            return new TailscaleState(
                    phase, ip, dnsName, hostname, authUrl, targetIp, targetBasePort,
                    connectionMode, relay, error, parsedPeers);
        } catch (JSONException e) {
            return stopped();
        }
    }

    public static int resolvePeerBasePort(Peer peer, PeerBinding binding) {
        int fallback = (binding != null && binding.basePort > 0) ? binding.basePort : DEFAULT_BASE_PORT;
        return peer != null ? peer.resolveBasePort(fallback) : fallback;
    }

    /**
     * Validates that an auth URL is strictly HTTPS on tailscale.com or *.tailscale.com.
     */
    public static boolean isValidAuthUrl(String url) {
        if (url == null || url.isEmpty()) {
            return false;
        }
        for (int i = 0; i < url.length(); i++) {
            if (Character.isWhitespace(url.charAt(i))) {
                return false;
            }
        }
        try {
            URI uri = new URI(url);
            if (!"https".equalsIgnoreCase(uri.getScheme())) {
                return false;
            }
            if (uri.getUserInfo() != null) {
                return false;
            }
            String host = uri.getHost();
            if (host == null || host.isEmpty()) {
                return false;
            }
            String lower = host.toLowerCase(Locale.ROOT);
            return "tailscale.com".equals(lower) || lower.endsWith(".tailscale.com");
        } catch (URISyntaxException e) {
            return false;
        }
    }

    /**
     * Formats an Android device name into a DNS-safe Tailscale hostname ending in
     * {@code -sl-android} (max 63 chars, lowercase ASCII alphanumeric + hyphen).
     */
    public static String formatClientHostname(String rawDeviceName) {
        String base = rawDeviceName != null ? rawDeviceName.trim() : "";
        if (base.toLowerCase(Locale.ROOT).endsWith(".local")) {
            base = base.substring(0, base.length() - ".local".length());
        }

        StringBuilder sanitized = new StringBuilder();
        boolean lastWasHyphen = false;
        for (int i = 0; i < base.length(); i++) {
            char c = Character.toLowerCase(base.charAt(i));
            if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) {
                sanitized.append(c);
                lastWasHyphen = false;
            } else if (!lastWasHyphen && sanitized.length() > 0) {
                sanitized.append('-');
                lastWasHyphen = true;
            }
        }

        String cleaned = trimTrailingHyphens(sanitized.toString());
        if (cleaned.isEmpty()) {
            cleaned = DEFAULT_HOSTNAME_BASE;
        }

        int maxBaseLen = MAX_DNS_LABEL_LEN - ANDROID_HOSTNAME_SUFFIX.length();
        if (cleaned.length() > maxBaseLen) {
            cleaned = trimTrailingHyphens(cleaned.substring(0, maxBaseLen));
            if (cleaned.isEmpty()) {
                cleaned = DEFAULT_HOSTNAME_BASE;
            }
        }

        return cleaned + ANDROID_HOSTNAME_SUFFIX;
    }

    public static boolean isLoopbackAddress(String hostAddress) {
        if (hostAddress == null) {
            return false;
        }
        String trimmed = stripBrackets(hostAddress.trim()).toLowerCase(Locale.ROOT);
        return trimmed.equals("localhost")
                || trimmed.equals("::1")
                || trimmed.startsWith("127.");
    }

    /**
     * Returns true for Tailscale CGNAT IPv4 addresses (100.64.0.0/10) and Tailscale ULA IPv6.
     */
    public static boolean isTailscaleIp(String hostAddress) {
        if (hostAddress == null || hostAddress.trim().isEmpty()) {
            return false;
        }
        String trimmed = stripBrackets(hostAddress.trim()).toLowerCase(Locale.ROOT);
        if (trimmed.startsWith("fd7a:115c:a1e0:")) {
            return true;
        }
        int[] octets = parseIpv4Octets(trimmed);
        return octets != null && octets[0] == 100 && octets[1] >= 64 && octets[1] <= 127;
    }

    /**
     * Returns true when {@code hostAddress} is an IPv4 link-local / APIPA address
     * ({@code 169.254.0.0/16}, RFC 3927).
     */
    public static boolean isLinkLocalIpv4Address(String hostAddress) {
        if (hostAddress == null) {
            return false;
        }
        String trimmed = stripBrackets(hostAddress.trim()).toLowerCase(Locale.ROOT);
        if (trimmed.isEmpty()) {
            return false;
        }
        int[] octets = parseIpv4Octets(trimmed);
        return octets != null && octets[0] == 169 && octets[1] == 254;
    }

    /**
     * Returns true when {@code hostAddress} is a LAN-scoped IP or local mDNS/single-label
     * hostname (excluding loopback, IPv4 link-local 169.254.0.0/16, and Tailscale CGNAT ranges).
     */
    public static boolean isLanAddress(String hostAddress) {
        if (hostAddress == null) {
            return false;
        }
        String trimmed = stripBrackets(hostAddress.trim()).toLowerCase(Locale.ROOT);
        if (trimmed.isEmpty() || isLoopbackAddress(trimmed) || isTailscaleIp(trimmed)) {
            return false;
        }
        int[] octets = parseIpv4Octets(trimmed);
        if (octets != null) {
            if (octets[0] == 10) {
                return true;
            }
            if (octets[0] == 172 && octets[1] >= 16 && octets[1] <= 31) {
                return true;
            }
            return octets[0] == 192 && octets[1] == 168;
        }
        if (trimmed.contains(":")) {
            return trimmed.startsWith("fe80:")
                    || trimmed.startsWith("fc")
                    || trimmed.startsWith("fd");
        }
        if (trimmed.endsWith(".local")) {
            return true;
        }
        return !trimmed.contains(".");
    }

    /**
     * Returns true when background host polling should preserve the 127.0.0.1 loopback
     * route and ONLINE state for {@code hostUuid} instead of overwriting it with LAN/WAN
     * addresses or flipping it OFFLINE during transient DERP relay latency.
     */
    public static boolean shouldPreserveLoopbackTarget(String hostUuid,
                                                       String activeTargetUuid,
                                                       String activeTargetIp,
                                                       String phase) {
        return PHASE_RUNNING.equals(phase)
                && hostUuid != null && !hostUuid.isEmpty()
                && hostUuid.equals(activeTargetUuid)
                && activeTargetIp != null && !activeTargetIp.isEmpty();
    }

    /**
     * Finds an online Tailnet peer matching the given local host name (comparing
     * normalized hostnames with any {@code -sl-server} or {@code .local} suffix stripped).
     */
    public static Peer findMatchingOnlinePeer(String hostName, List<Peer> peers) {
        return findMatchingOnlinePeer(hostName, null, peers);
    }

    /**
     * Finds an online Tailnet peer for a saved host, preferring persisted peerId / IP /
     * hostname bindings before falling back to normalized host name matching.
     */
    public static Peer findMatchingOnlinePeer(String hostName, PeerBinding binding, List<Peer> peers) {
        if (peers == null || peers.isEmpty()) {
            return null;
        }
        if (binding != null && !binding.peerId.isEmpty()) {
            for (Peer peer : peers) {
                if (peer != null && peer.online && !peer.ip.isEmpty() && binding.peerId.equals(peer.id)) {
                    return peer;
                }
            }
        }
        if (binding != null && !binding.ip.isEmpty()) {
            for (Peer peer : peers) {
                if (peer != null && peer.online && !peer.ip.isEmpty() && binding.ip.equals(peer.ip)) {
                    return peer;
                }
            }
        }
        if (binding != null && !binding.hostname.isEmpty()) {
            String normalizedBindingHost = normalizeHostKey(binding.hostname);
            if (!normalizedBindingHost.isEmpty()) {
                for (Peer peer : peers) {
                    if (peer != null && peer.online && !peer.ip.isEmpty()
                            && normalizedBindingHost.equals(normalizeHostKey(peer.hostname))) {
                        return peer;
                    }
                }
            }
        }
        String normalizedHost = normalizeHostKey(hostName);
        if (!normalizedHost.isEmpty()) {
            for (Peer peer : peers) {
                if (peer != null && peer.online && !peer.ip.isEmpty()
                        && normalizedHost.equals(normalizeHostKey(peer.hostname))) {
                    return peer;
                }
            }
        }
        return null;
    }

    /**
     * Returns true if a host has a persisted Tailscale binding or matches any known
     * Tailnet peer (online or offline), used to decide whether to show Checking/Reconnecting
     * while the Tailscale tunnel is starting or recovering.
     */
    public static boolean hasTailscaleAssociation(String hostName, PeerBinding binding, List<Peer> peers) {
        if (binding != null && binding.hasIdentity()) {
            return true;
        }
        if (peers == null || peers.isEmpty()) {
            return false;
        }
        String normalizedHost = normalizeHostKey(hostName);
        if (normalizedHost.isEmpty()) {
            return false;
        }
        for (Peer peer : peers) {
            if (peer != null && normalizedHost.equals(normalizeHostKey(peer.hostname))) {
                return true;
            }
        }
        return false;
    }

    /**
     * Maps a matched Tailscale peer and current TailscaleState into a HostRoute + relay code.
     */
    public static RouteInfo routeInfoForPeer(Peer peer, TailscaleState state) {
        if (peer == null) {
            return RouteInfo.NONE;
        }
        if (peer.isRelay()) {
            return new RouteInfo(HostRoute.TAILSCALE_RELAY, peer.relay);
        }
        if (peer.isDirect()) {
            return new RouteInfo(HostRoute.TAILSCALE_DIRECT, "");
        }
        if (state != null && !peer.ip.isEmpty() && peer.ip.equals(state.targetIp)) {
            if (MODE_RELAY.equals(state.connectionMode)) {
                return new RouteInfo(HostRoute.TAILSCALE_RELAY, state.relay);
            }
            if (MODE_DIRECT.equals(state.connectionMode)) {
                return new RouteInfo(HostRoute.TAILSCALE_DIRECT, "");
            }
        }
        if (!peer.relay.isEmpty()) {
            return new RouteInfo(HostRoute.TAILSCALE_RELAY, peer.relay);
        }
        return new RouteInfo(HostRoute.TAILSCALE_DIRECT, "");
    }

    /**
     * Executes Section 2.3 route arbitration in strict priority order:
     * 1) LAN -> HostRoute.LAN
     * 2) Tailscale (if enabled):
     *    - STARTING/RECOVERING/needsRecovery with association -> CHECKING (UNKNOWN)
     *    - RUNNING + matching online peer:
     *      - current loopback target -> real loopback probe (never fake-online on failure)
     *      - non-target -> direct peer probe without hijacking 127.0.0.1
     * 3) WAN -> HostRoute.WAN
     * 4) Otherwise -> OFFLINE / HostRoute.NONE
     */
    public static RouteDecision arbitrateRoute(RouteArbitrationInput input, RouteProber prober)
            throws InterruptedException {
        if (prober != null && prober.probeLan()) {
            return new RouteDecision(PollStatus.ONLINE, HostRoute.LAN, "", false, false, null);
        }

        if (input != null && input.tailscaleEnabled) {
            TailscaleState ts = input.tailscaleState;
            boolean associated = input.isCurrentLoopbackTarget
                    || hasTailscaleAssociation(input.hostName, input.binding, ts.peers);
            if ((input.tailscaleNeedsRecovery || ts.isStartingOrRecovering()) && associated) {
                return new RouteDecision(PollStatus.CHECKING, HostRoute.NONE, "", false, false, null);
            }

            if (ts.isRunning()) {
                Peer onlinePeer = findMatchingOnlinePeer(input.hostName, input.binding, ts.peers);
                if (onlinePeer != null && prober != null) {
                    RouteInfo tsRoute = routeInfoForPeer(onlinePeer, ts);
                    if (input.isCurrentLoopbackTarget) {
                        if (prober.probeLoopback()) {
                            return new RouteDecision(
                                    PollStatus.ONLINE, tsRoute.route, tsRoute.relay, true, false, onlinePeer);
                        }
                    } else if (prober.probeTailscalePeer(onlinePeer)) {
                        return new RouteDecision(
                                PollStatus.ONLINE, tsRoute.route, tsRoute.relay, false, true, onlinePeer);
                    }
                }
            }
        }

        if (prober != null && prober.probeWan()) {
            return new RouteDecision(PollStatus.ONLINE, HostRoute.WAN, "", false, false, null);
        }

        return new RouteDecision(PollStatus.OFFLINE, HostRoute.NONE, "", false, false, null);
    }

    public static String encodeBindings(Map<String, PeerBinding> bindings) {
        JSONObject root = new JSONObject();
        if (bindings != null) {
            for (Map.Entry<String, PeerBinding> entry : bindings.entrySet()) {
                String uuid = entry.getKey();
                PeerBinding binding = entry.getValue();
                if (uuid == null || uuid.isEmpty() || binding == null || !binding.hasIdentity()) {
                    continue;
                }
                try {
                    root.put(uuid, binding.toJson());
                } catch (JSONException ignored) {
                }
            }
        }
        return root.toString();
    }

    public static Map<String, PeerBinding> decodeBindings(String json) {
        Map<String, PeerBinding> result = new LinkedHashMap<>();
        if (json == null || json.trim().isEmpty()) {
            return result;
        }
        try {
            JSONObject root = new JSONObject(json);
            Iterator<String> keys = root.keys();
            while (keys.hasNext()) {
                String uuid = keys.next();
                if (uuid == null || uuid.isEmpty()) {
                    continue;
                }
                PeerBinding binding = PeerBinding.fromJson(root.optJSONObject(uuid));
                if (binding != null) {
                    result.put(uuid, binding);
                }
            }
        } catch (JSONException ignored) {
        }
        return result;
    }

    private static String stripBrackets(String host) {
        if (host.startsWith("[") && host.endsWith("]") && host.length() >= 2) {
            return host.substring(1, host.length() - 1);
        }
        return host;
    }

    private static int[] parseIpv4Octets(String host) {
        String[] parts = host.split("\\.", -1);
        if (parts.length != 4) {
            return null;
        }
        int[] octets = new int[4];
        for (int i = 0; i < 4; i++) {
            if (parts[i].isEmpty() || parts[i].length() > 3) {
                return null;
            }
            int val = 0;
            for (int j = 0; j < parts[i].length(); j++) {
                char c = parts[i].charAt(j);
                if (c < '0' || c > '9') {
                    return null;
                }
                val = val * 10 + (c - '0');
            }
            if (val < 0 || val > 255) {
                return null;
            }
            octets[i] = val;
        }
        return octets;
    }

    private static String normalizeHostKey(String name) {
        if (name == null) {
            return "";
        }
        String lower = name.trim().toLowerCase(Locale.ROOT);
        if (lower.endsWith(".local")) {
            lower = lower.substring(0, lower.length() - ".local".length());
        }
        if (lower.endsWith("-sl-server")) {
            lower = lower.substring(0, lower.length() - "-sl-server".length());
        }
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < lower.length(); i++) {
            char c = lower.charAt(i);
            if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) {
                sb.append(c);
            }
        }
        return sb.toString();
    }

    private static String trimTrailingHyphens(String s) {
        int end = s.length();
        while (end > 0 && s.charAt(end - 1) == '-') {
            end--;
        }
        return s.substring(0, end);
    }
}
