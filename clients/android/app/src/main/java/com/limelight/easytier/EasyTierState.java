package com.limelight.easytier;

import com.limelight.network.MeshRoute;
import com.limelight.network.NetworkRouter;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Locale;

/**
 * Immutable state model, JSON parser, real signaling connectivity gate, CIDR matcher,
 * and peer matching helpers for embedded EasyTier ({@code libeasytier_mobile.so}).
 * Pure Java for JVM unit testing.
 */
public final class EasyTierState {
    public static final String MODE_DIRECT = "direct";
    public static final String MODE_RELAY = "relay";
    public static final String MODE_IDLE = "idle";

    public static final String LOOPBACK_HOST = "127.0.0.1";
    public static final String DEFAULT_CIDR = "10.126.126.0/24";
    public static final int DEFAULT_BASE_PORT = 47989;
    public static final int MIN_BASE_PORT = 1029;
    public static final int MAX_BASE_PORT = 65514;

    private static final String ANDROID_HOSTNAME_SUFFIX = "-sl-android";
    private static final String DEFAULT_HOSTNAME_BASE = "sidelantern";
    private static final int MAX_DNS_LABEL_LEN = 63;

    public enum Phase {
        STOPPED("stopped"),
        STARTING("starting"),
        RECONNECTING("reconnecting"),
        RUNNING("running"),
        ERROR("error");

        private final String wire;

        Phase(String wire) {
            this.wire = wire;
        }

        public String wireValue() {
            return wire;
        }

        public static Phase fromWire(String raw) {
            if (raw == null) {
                return STOPPED;
            }
            String lower = raw.trim().toLowerCase(Locale.ROOT);
            switch (lower) {
                case "starting":
                    return STARTING;
                case "reconnecting":
                case "recovering":
                    return RECONNECTING;
                case "running":
                    return RUNNING;
                case "error":
                    return ERROR;
                case "stopped":
                default:
                    return STOPPED;
            }
        }
    }

    public static final class Peer {
        public final String id;
        public final String hostname;
        public final String ip;
        public final String os;
        public final boolean online;
        public final boolean isSideLantern;
        public final int basePort;
        public final boolean hasDiscoveredBasePort;
        public final String uniqueId;
        public final String connectionMode;
        public final String directIpFamily;
        public final String relay;
        public final int rttMs;

        public Peer(String id,
                    String hostname,
                    String ip,
                    String os,
                    boolean online,
                    boolean isSideLantern,
                    int basePort,
                    boolean hasDiscoveredBasePort,
                    String uniqueId,
                    String connectionMode,
                    String directIpFamily,
                    String relay,
                    int rttMs) {
            this.id = id != null ? id.trim() : "";
            this.hostname = hostname != null ? hostname.trim() : "";
            this.ip = ip != null ? ip.trim() : "";
            this.os = os != null ? os.trim() : "";
            this.online = online;
            this.isSideLantern = isSideLantern;
            boolean validPort = basePort >= MIN_BASE_PORT && basePort <= MAX_BASE_PORT;
            this.basePort = validPort ? basePort : DEFAULT_BASE_PORT;
            this.hasDiscoveredBasePort = hasDiscoveredBasePort && validPort;
            this.uniqueId = uniqueId != null ? uniqueId.trim() : "";
            String normalizedMode = normalizeMode(connectionMode);
            this.connectionMode = normalizedMode.isEmpty() ? MODE_IDLE : normalizedMode;
            this.directIpFamily = normalizeIpFamily(directIpFamily);
            this.relay = relay != null ? relay.trim() : "";
            this.rttMs = Math.max(0, rttMs);
        }

        public boolean isDirect() {
            return MODE_DIRECT.equals(connectionMode);
        }

        public boolean isRelay() {
            return MODE_RELAY.equals(connectionMode);
        }

        public int resolveBasePort(int fallbackBasePort) {
            if (hasDiscoveredBasePort) {
                return basePort;
            }
            return (fallbackBasePort >= MIN_BASE_PORT && fallbackBasePort <= MAX_BASE_PORT)
                    ? fallbackBasePort
                    : DEFAULT_BASE_PORT;
        }

        public String displayName() {
            if (!hostname.isEmpty()) {
                return hostname;
            }
            return ip;
        }
    }

    public final Phase phase;
    public final boolean signalingConnected;
    public final String ip;
    public final String cidr;
    public final String hostname;
    public final String connectionMode;
    public final String directIpFamily;
    public final String relay;
    public final String targetIp;
    public final int targetBasePort;
    public final String error;
    public final List<Peer> peers;

    public EasyTierState(Phase phase,
                         boolean signalingConnected,
                         String ip,
                         String cidr,
                         String hostname,
                         String connectionMode,
                         String directIpFamily,
                         String relay,
                         String targetIp,
                         int targetBasePort,
                         String error,
                         List<Peer> peers) {
        this.phase = phase != null ? phase : Phase.STOPPED;
        this.signalingConnected = signalingConnected;
        this.ip = ip != null ? ip.trim() : "";
        this.cidr = cidr != null ? cidr.trim() : "";
        this.hostname = hostname != null ? hostname.trim() : "";
        String normalizedMode = normalizeMode(connectionMode);
        this.connectionMode = normalizedMode.isEmpty() ? MODE_IDLE : normalizedMode;
        this.directIpFamily = normalizeIpFamily(directIpFamily);
        this.relay = relay != null ? relay.trim() : "";
        this.targetIp = targetIp != null ? targetIp.trim() : "";
        this.targetBasePort = (targetBasePort >= MIN_BASE_PORT && targetBasePort <= MAX_BASE_PORT)
                ? targetBasePort
                : 0;
        this.error = error != null ? error.trim() : "";
        this.peers = peers != null
                ? Collections.unmodifiableList(new ArrayList<>(peers))
                : Collections.emptyList();
    }

    public static EasyTierState stopped() {
        return new EasyTierState(
                Phase.STOPPED, false, "", "", "", MODE_IDLE, "", "", "", 0, "", Collections.emptyList());
    }

    public static EasyTierState starting() {
        return new EasyTierState(
                Phase.STARTING, false, "", "", "", MODE_IDLE, "", "", "", 0, "", Collections.emptyList());
    }

    public static EasyTierState errorState(String errorMessage) {
        return new EasyTierState(
                Phase.ERROR, false, "", "", "", MODE_IDLE, "", "", "", 0,
                errorMessage != null ? errorMessage : "", Collections.emptyList());
    }

    /**
     * Real signaling connectivity gate: returns {@code true} ONLY when the engine reports
     * {@code RUNNING}, an active non-closed signaling/peer tunnel exists ({@code signalingConnected}),
     * and an overlay IPv4 address has been assigned. Never reports false green on local DHCP alone.
     */
    public boolean isConnected() {
        return phase == Phase.RUNNING && signalingConnected && !ip.isEmpty();
    }

    public boolean isStartingOrReconnecting() {
        return phase == Phase.STARTING
                || phase == Phase.RECONNECTING
                || (phase == Phase.RUNNING && !isConnected());
    }

    public List<Peer> getOnlineSideLanternPeers() {
        List<Peer> out = new ArrayList<>();
        for (Peer peer : peers) {
            if (peer != null && peer.online && peer.isSideLantern && !peer.ip.isEmpty()) {
                out.add(peer);
            }
        }
        return out;
    }

    /**
     * Parses a normalized JSON state snapshot emitted by {@code easytier-mobile}.
     */
    public static EasyTierState fromJson(String stateJson) {
        if (stateJson == null || stateJson.trim().isEmpty()) {
            return stopped();
        }
        try {
            JSONObject obj = new JSONObject(stateJson);
            Phase phase = Phase.fromWire(obj.optString("phase", "stopped"));
            boolean signalingConnected = obj.optBoolean("signalingConnected", false);
            String ip = obj.optString("ip", "");
            String cidr = obj.optString("cidr", "");
            String hostname = obj.optString("hostname", "");
            String connectionMode = obj.optString("connectionMode", MODE_IDLE);
            String directIpFamily = obj.optString("directIpFamily", "");
            String relay = obj.optString("relay", "");
            String targetIp = obj.optString("targetIp", "");
            int targetBasePort = obj.optInt("targetBasePort", 0);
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
                            : isSideLanternHostname(pHostname);
                    int rawBasePort = p.optInt("basePort", DEFAULT_BASE_PORT);
                    boolean validPort = rawBasePort >= MIN_BASE_PORT && rawBasePort <= MAX_BASE_PORT;
                    boolean hasDiscovered = p.has("hasDiscoveredBasePort")
                            ? (p.optBoolean("hasDiscoveredBasePort", false) && validPort)
                            : (p.has("basePort") && !p.isNull("basePort") && validPort);

                    parsedPeers.add(new Peer(
                            p.optString("id", ""),
                            pHostname,
                            p.optString("ip", ""),
                            p.optString("os", ""),
                            p.optBoolean("online", false),
                            isSl,
                            validPort ? rawBasePort : DEFAULT_BASE_PORT,
                            hasDiscovered,
                            p.optString("uniqueId", ""),
                            p.optString("connectionMode", MODE_IDLE),
                            p.optString("directIpFamily", ""),
                            p.optString("relay", ""),
                            p.optInt("rttMs", 0)
                    ));
                }
            }

            return new EasyTierState(
                    phase,
                    signalingConnected,
                    ip,
                    cidr,
                    hostname,
                    connectionMode,
                    directIpFamily,
                    relay,
                    targetIp,
                    targetBasePort,
                    error,
                    parsedPeers);
        } catch (JSONException e) {
            return stopped();
        }
    }

    /**
     * Checks whether {@code addressPortString} belongs to EasyTier's overlay address space
     * (matching the active CIDR or default {@code 10.126.126.0/24}, self IP, or any known peer IP).
     */
    public boolean isOverlayAddress(String addressPortString) {
        String host = NetworkRouter.hostOnly(addressPortString);
        if (host.isEmpty()) {
            return false;
        }
        if (!ip.isEmpty() && host.equals(ip)) {
            return true;
        }
        String effectiveCidr = !cidr.isEmpty() ? cidr : DEFAULT_CIDR;
        if (isIpInCidr(host, effectiveCidr)) {
            return true;
        }
        if (!DEFAULT_CIDR.equals(effectiveCidr) && isIpInCidr(host, DEFAULT_CIDR)) {
            return true;
        }
        for (Peer peer : peers) {
            if (peer != null && !peer.ip.isEmpty() && host.equals(peer.ip)) {
                return true;
            }
        }
        return false;
    }

    public static boolean isIpInCidr(String ipStr, String cidrStr) {
        if (ipStr == null || cidrStr == null) {
            return false;
        }
        int slash = cidrStr.indexOf('/');
        if (slash <= 0 || slash >= cidrStr.length() - 1) {
            return false;
        }
        long ipVal = parseIpv4ToLong(ipStr.trim());
        long netVal = parseIpv4ToLong(cidrStr.substring(0, slash).trim());
        if (ipVal < 0 || netVal < 0) {
            return false;
        }
        int prefix;
        try {
            prefix = Integer.parseInt(cidrStr.substring(slash + 1).trim());
        } catch (NumberFormatException e) {
            return false;
        }
        if (prefix < 0 || prefix > 32) {
            return false;
        }
        long mask = prefix == 0 ? 0L : (0xffffffffL << (32 - prefix)) & 0xffffffffL;
        return (ipVal & mask) == (netVal & mask);
    }

    public static boolean isSideLanternHostname(String hostname) {
        if (hostname == null) {
            return false;
        }
        String lower = hostname.trim().toLowerCase(Locale.ROOT);
        return lower.endsWith("-sl-server") || lower.endsWith("-sl-desktop");
    }

    /**
     * Resolves an online peer for a saved host:
     * 1) exact case-insensitive {@code uniqueId} match against {@code hostUuid} (zero re-pairing),
     * 2) persisted {@link MeshRoute.HostBinding} peerId / IP / hostname,
     * 3) normalized host name fallback.
     */
    public static Peer findMatchingOnlinePeer(String hostUuid,
                                              String hostName,
                                              MeshRoute.HostBinding binding,
                                              List<Peer> peers) {
        if (peers == null || peers.isEmpty()) {
            return null;
        }
        String trimmedUuid = hostUuid != null ? hostUuid.trim() : "";
        if (!trimmedUuid.isEmpty()) {
            for (Peer peer : peers) {
                if (peer != null && peer.online && !peer.ip.isEmpty()
                        && !peer.uniqueId.isEmpty()
                        && trimmedUuid.equalsIgnoreCase(peer.uniqueId)) {
                    return peer;
                }
            }
        }
        if (binding != null && !binding.peerId.isEmpty()) {
            for (Peer peer : peers) {
                if (peer != null && peer.online && !peer.ip.isEmpty()
                        && !hasConflictingUniqueId(trimmedUuid, peer)
                        && binding.peerId.equals(peer.id)) {
                    return peer;
                }
            }
        }
        if (binding != null && !binding.peerIp.isEmpty()) {
            for (Peer peer : peers) {
                if (peer != null && peer.online && !peer.ip.isEmpty()
                        && !hasConflictingUniqueId(trimmedUuid, peer)
                        && binding.peerIp.equals(peer.ip)) {
                    return peer;
                }
            }
        }
        if (binding != null && !binding.hostname.isEmpty()) {
            String normalizedBindingHost = normalizeHostKey(binding.hostname);
            if (!normalizedBindingHost.isEmpty()) {
                for (Peer peer : peers) {
                    if (peer != null && peer.online && !peer.ip.isEmpty()
                            && !hasConflictingUniqueId(trimmedUuid, peer)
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
                        && !hasConflictingUniqueId(trimmedUuid, peer)
                        && normalizedHost.equals(normalizeHostKey(peer.hostname))) {
                    return peer;
                }
            }
        }
        return null;
    }

    private static boolean hasConflictingUniqueId(String trimmedHostUuid, Peer peer) {
        return !trimmedHostUuid.isEmpty()
                && !peer.uniqueId.isEmpty()
                && !trimmedHostUuid.equalsIgnoreCase(peer.uniqueId);
    }

    public static String resolvePeerConnectionMode(EasyTierState state, String peerIp) {
        if (state == null || peerIp == null) {
            return MODE_IDLE;
        }
        String safeIp = peerIp.trim();
        if (safeIp.isEmpty()) {
            return MODE_IDLE;
        }
        for (Peer peer : state.peers) {
            if (peer != null && safeIp.equals(peer.ip)) {
                if (peer.isDirect()) {
                    return MODE_DIRECT;
                }
                if (peer.isRelay()) {
                    return MODE_RELAY;
                }
                if (safeIp.equals(state.targetIp)) {
                    String topMode = normalizeMode(state.connectionMode);
                    if (MODE_DIRECT.equals(topMode) || MODE_RELAY.equals(topMode)) {
                        return topMode;
                    }
                }
                if (!peer.relay.isEmpty()) {
                    return MODE_RELAY;
                }
                return peer.connectionMode;
            }
        }
        if (safeIp.equals(state.targetIp)) {
            return state.connectionMode;
        }
        return MODE_IDLE;
    }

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

    public static String normalizeMode(String raw) {
        if (raw == null) {
            return MODE_IDLE;
        }
        String lower = raw.trim().toLowerCase(Locale.ROOT);
        if (MODE_DIRECT.equals(lower) || MODE_RELAY.equals(lower) || MODE_IDLE.equals(lower)) {
            return lower;
        }
        return MODE_IDLE;
    }

    private static String normalizeIpFamily(String raw) {
        if (raw == null) {
            return "";
        }
        String lower = raw.trim().toLowerCase(Locale.ROOT);
        return ("ipv4".equals(lower) || "ipv6".equals(lower)) ? lower : "";
    }

    private static long parseIpv4ToLong(String ip) {
        String[] parts = ip.split("\\.", -1);
        if (parts.length != 4) {
            return -1L;
        }
        long result = 0L;
        for (String part : parts) {
            if (part.isEmpty() || part.length() > 3) {
                return -1L;
            }
            int octet = 0;
            for (int i = 0; i < part.length(); i++) {
                char c = part.charAt(i);
                if (c < '0' || c > '9') {
                    return -1L;
                }
                octet = octet * 10 + (c - '0');
            }
            if (octet < 0 || octet > 255) {
                return -1L;
            }
            result = (result << 8) | octet;
        }
        return result;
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
        } else if (lower.endsWith("-sl-desktop")) {
            lower = lower.substring(0, lower.length() - "-sl-desktop".length());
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
