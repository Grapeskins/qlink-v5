package com.limelight.easytier;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collection;
import java.util.Collections;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Objects;
import java.util.Set;

/**
 * Pure-Java encoder/decoder and BYO Node peer URL validator for SideLantern EasyTier
 * invite tokens ({@code sl-et://v1/<base64url(json)>}).
 *
 * Uses a pure-Java RFC 4648 Base64url implementation so it works identically on Android API 21+
 * and JVM unit tests without requiring API 26 {@code java.util.Base64} or Android stubs.
 */
public final class EasyTierInviteCodec {
    public static final String PREFIX = "sl-et://v1/";
    public static final int VERSION = 1;
    public static final int MAX_NETWORK_NAME_LEN = 64;
    public static final int MAX_NETWORK_SECRET_LEN = 128;

    private static final char[] B64URL_ALPHABET =
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".toCharArray();
    private static final int[] B64URL_DECODE = new int[128];

    static {
        Arrays.fill(B64URL_DECODE, -1);
        for (int i = 0; i < B64URL_ALPHABET.length; i++) {
            B64URL_DECODE[B64URL_ALPHABET[i]] = i;
        }
    }

    private EasyTierInviteCodec() {}

    public static final class InvitePayload {
        public final String networkName;
        public final String networkSecret;
        public final List<String> peers;

        public InvitePayload(String networkName, String networkSecret, List<String> peers) {
            this.networkName = networkName;
            this.networkSecret = networkSecret;
            this.peers = Collections.unmodifiableList(new ArrayList<>(peers));
        }

        @Override
        public boolean equals(Object o) {
            if (this == o) return true;
            if (!(o instanceof InvitePayload)) return false;
            InvitePayload that = (InvitePayload) o;
            return Objects.equals(networkName, that.networkName)
                    && Objects.equals(networkSecret, that.networkSecret)
                    && Objects.equals(peers, that.peers);
        }

        @Override
        public int hashCode() {
            return Objects.hash(networkName, networkSecret, peers);
        }
    }

    /**
     * Encodes EasyTier credentials and BYO Node peer URLs into a Desktop-compatible
     * {@code sl-et://v1/<base64url(json)>} token.
     */
    public static String encode(String networkName, String networkSecret, List<String> peers) {
        String validName = validateNetworkField(networkName, "networkName", MAX_NETWORK_NAME_LEN);
        String validSecret = validateNetworkField(networkSecret, "networkSecret", MAX_NETWORK_SECRET_LEN);
        List<String> normalizedPeers = normalizePeers(peers);
        if (normalizedPeers.isEmpty()) {
            throw new IllegalArgumentException("At least one valid EasyTier node URL (tcp:// or udp://) is required.");
        }
        try {
            JSONObject payload = new JSONObject();
            payload.put("v", VERSION);
            payload.put("n", validName);
            payload.put("s", validSecret);
            JSONArray peersArray = new JSONArray();
            for (String peer : normalizedPeers) {
                peersArray.put(peer);
            }
            payload.put("p", peersArray);
            byte[] utf8 = payload.toString().getBytes(StandardCharsets.UTF_8);
            return PREFIX + base64UrlEncode(utf8);
        } catch (JSONException e) {
            throw new IllegalArgumentException("Failed to encode EasyTier invite token.", e);
        }
    }

    /**
     * Decodes and validates a {@code sl-et://v1/<base64url(json)>} invite token.
     * Accepts omitted {@code v} (Desktop M1 compatibility) or {@code v == 1}; rejects any other version.
     */
    public static InvitePayload decode(String rawToken) {
        if (rawToken == null || rawToken.trim().isEmpty()) {
            throw new IllegalArgumentException("Invite token is empty.");
        }
        String trimmed = rawToken.trim();
        if (!trimmed.startsWith(PREFIX)) {
            throw new IllegalArgumentException("Invalid invite token prefix; expected " + PREFIX);
        }
        String body = trimmed.substring(PREFIX.length());
        if (body.isEmpty()) {
            throw new IllegalArgumentException("Invite token payload is empty.");
        }
        byte[] decodedBytes = base64UrlDecode(body);
        String jsonText = new String(decodedBytes, StandardCharsets.UTF_8);

        JSONObject obj;
        try {
            obj = new JSONObject(jsonText);
        } catch (JSONException e) {
            throw new IllegalArgumentException("Malformed invite token JSON.", e);
        }

        if (obj.has("v") && !obj.isNull("v")) {
            Object rawVersion = obj.opt("v");
            if (!(rawVersion instanceof Number)
                    || rawVersion instanceof Double
                    || rawVersion instanceof Float
                    || ((Number) rawVersion).intValue() != VERSION) {
                throw new IllegalArgumentException("Unsupported invite token version: " + rawVersion);
            }
        }

        Object rawName = obj.opt("n");
        Object rawSecret = obj.opt("s");
        if (!(rawName instanceof String) || !(rawSecret instanceof String)) {
            throw new IllegalArgumentException("Invite token is missing valid networkName or networkSecret.");
        }
        String networkName = validateNetworkField((String) rawName, "networkName", MAX_NETWORK_NAME_LEN);
        String networkSecret = validateNetworkField((String) rawSecret, "networkSecret", MAX_NETWORK_SECRET_LEN);

        if (!obj.has("p") || obj.isNull("p")) {
            throw new IllegalArgumentException("Invite token is missing node addresses.");
        }
        Object rawPeersObj = obj.opt("p");
        if (!(rawPeersObj instanceof JSONArray)) {
            throw new IllegalArgumentException("Invite token peers field must be an array.");
        }
        JSONArray peersArr = (JSONArray) rawPeersObj;
        List<String> rawPeers = new ArrayList<>(peersArr.length());
        for (int i = 0; i < peersArr.length(); i++) {
            Object item = peersArr.opt(i);
            if (!(item instanceof String)) {
                throw new IllegalArgumentException("Invite token contains non-string peer entry.");
            }
            rawPeers.add((String) item);
        }
        List<String> normalizedPeers = normalizePeers(rawPeers);
        if (normalizedPeers.isEmpty()) {
            throw new IllegalArgumentException("Invite token must contain at least one valid node address.");
        }

        return new InvitePayload(networkName, networkSecret, normalizedPeers);
    }

    /**
     * Validates a single BYO Node URL. Only {@code tcp://} and {@code udp://} with a valid
     * IPv4 address, hostname, or bracketed IPv6 literal and port {@code 1..65535} are accepted.
     */
    public static String validatePeerUrl(String rawUrl) {
        if (rawUrl == null) {
            throw new IllegalArgumentException("Peer URL must not be null.");
        }
        String trimmed = rawUrl.trim();
        if (trimmed.isEmpty()) {
            throw new IllegalArgumentException("Peer URL must not be empty.");
        }
        int schemeEnd = trimmed.indexOf("://");
        if (schemeEnd <= 0) {
            throw new IllegalArgumentException("Invalid peer URL (expected tcp:// or udp://): " + trimmed);
        }
        String scheme = trimmed.substring(0, schemeEnd).toLowerCase(Locale.ROOT);
        if (!"tcp".equals(scheme) && !"udp".equals(scheme)) {
            throw new IllegalArgumentException("Unsupported peer protocol: " + scheme + ":// (only tcp:// and udp:// are supported)");
        }

        String authority = trimmed.substring(schemeEnd + 3);
        if (authority.isEmpty()) {
            throw new IllegalArgumentException("Peer URL is missing host and port: " + trimmed);
        }
        for (int i = 0; i < authority.length(); i++) {
            char c = authority.charAt(i);
            if (Character.isWhitespace(c) || c == '/' || c == '?' || c == '#' || c == '@') {
                throw new IllegalArgumentException("Peer URL contains invalid characters or path/userinfo: " + trimmed);
            }
        }

        String host;
        String portStr;
        if (authority.startsWith("[")) {
            int closeBracket = authority.indexOf(']');
            if (closeBracket <= 1) {
                throw new IllegalArgumentException("Invalid bracketed IPv6 peer URL: " + trimmed);
            }
            host = authority.substring(1, closeBracket);
            if (!isValidIpv6Literal(host)) {
                throw new IllegalArgumentException("Invalid IPv6 address in peer URL: " + trimmed);
            }
            if (closeBracket + 1 >= authority.length() || authority.charAt(closeBracket + 1) != ':') {
                throw new IllegalArgumentException("IPv6 peer URL is missing port: " + trimmed);
            }
            portStr = authority.substring(closeBracket + 2);
        } else {
            int firstColon = authority.indexOf(':');
            int lastColon = authority.lastIndexOf(':');
            if (firstColon <= 0 || firstColon != lastColon) {
                throw new IllegalArgumentException("Peer URL must specify host:port (wrap IPv6 in brackets): " + trimmed);
            }
            host = authority.substring(0, firstColon);
            portStr = authority.substring(firstColon + 1);
            if (!isValidHostOrIpv4(host)) {
                throw new IllegalArgumentException("Invalid host in peer URL: " + trimmed);
            }
        }

        int port = parsePort(portStr);
        if (port < 1 || port > 65535) {
            throw new IllegalArgumentException("Peer URL port must be in 1..65535: " + trimmed);
        }

        if (authority.startsWith("[")) {
            return scheme + "://[" + host + "]:" + port;
        }
        return scheme + "://" + host + ":" + port;
    }

    /**
     * Trims, validates, and deduplicates a collection of peer URLs (ignoring empty entries).
     */
    public static List<String> normalizePeers(Collection<String> rawPeers) {
        if (rawPeers == null) {
            return Collections.emptyList();
        }
        Set<String> seen = new LinkedHashSet<>();
        for (String item : rawPeers) {
            if (item == null) {
                continue;
            }
            String trimmed = item.trim();
            if (trimmed.isEmpty()) {
                continue;
            }
            seen.add(validatePeerUrl(trimmed));
        }
        return Collections.unmodifiableList(new ArrayList<>(seen));
    }

    /**
     * Parses newline- or comma-separated peer URLs from user input text.
     */
    public static List<String> parsePeersText(String rawText) {
        if (rawText == null || rawText.trim().isEmpty()) {
            return Collections.emptyList();
        }
        String[] parts = rawText.split("[\\r\\n,]+");
        return normalizePeers(Arrays.asList(parts));
    }

    public static String validateNetworkField(String value, String label, int maxLen) {
        if (value == null) {
            throw new IllegalArgumentException(label + " is required.");
        }
        for (int i = 0; i < value.length(); i++) {
            char c = value.charAt(i);
            if (c < 0x20 || c == 0x7f) {
                throw new IllegalArgumentException(label + " contains invalid control characters.");
            }
        }
        String trimmed = value.trim();
        if (trimmed.isEmpty() || trimmed.length() > maxLen) {
            throw new IllegalArgumentException(label + " must be 1.." + maxLen + " characters.");
        }
        return trimmed;
    }

    public static String base64UrlEncode(byte[] input) {
        if (input == null || input.length == 0) {
            return "";
        }
        StringBuilder out = new StringBuilder(((input.length + 2) / 3) * 4);
        int i = 0;
        int len = input.length;
        while (i + 2 < len) {
            int n = ((input[i] & 0xff) << 16)
                    | ((input[i + 1] & 0xff) << 8)
                    | (input[i + 2] & 0xff);
            out.append(B64URL_ALPHABET[(n >>> 18) & 0x3f]);
            out.append(B64URL_ALPHABET[(n >>> 12) & 0x3f]);
            out.append(B64URL_ALPHABET[(n >>> 6) & 0x3f]);
            out.append(B64URL_ALPHABET[n & 0x3f]);
            i += 3;
        }
        int rem = len - i;
        if (rem == 1) {
            int n = (input[i] & 0xff) << 16;
            out.append(B64URL_ALPHABET[(n >>> 18) & 0x3f]);
            out.append(B64URL_ALPHABET[(n >>> 12) & 0x3f]);
        } else if (rem == 2) {
            int n = ((input[i] & 0xff) << 16) | ((input[i + 1] & 0xff) << 8);
            out.append(B64URL_ALPHABET[(n >>> 18) & 0x3f]);
            out.append(B64URL_ALPHABET[(n >>> 12) & 0x3f]);
            out.append(B64URL_ALPHABET[(n >>> 6) & 0x3f]);
        }
        return out.toString();
    }

    public static byte[] base64UrlDecode(String input) {
        if (input == null || input.isEmpty()) {
            throw new IllegalArgumentException("Base64url input is empty.");
        }
        int len = input.length();
        int rem = len % 4;
        if (rem == 1) {
            throw new IllegalArgumentException("Invalid base64url length.");
        }
        int outLen = (len / 4) * 3 + (rem == 2 ? 1 : (rem == 3 ? 2 : 0));
        byte[] out = new byte[outLen];

        int inIdx = 0;
        int outIdx = 0;
        int fullQuads = (len / 4) * 4;
        while (inIdx < fullQuads) {
            int c0 = decodeB64Char(input.charAt(inIdx++));
            int c1 = decodeB64Char(input.charAt(inIdx++));
            int c2 = decodeB64Char(input.charAt(inIdx++));
            int c3 = decodeB64Char(input.charAt(inIdx++));
            int n = (c0 << 18) | (c1 << 12) | (c2 << 6) | c3;
            out[outIdx++] = (byte) ((n >>> 16) & 0xff);
            out[outIdx++] = (byte) ((n >>> 8) & 0xff);
            out[outIdx++] = (byte) (n & 0xff);
        }

        if (rem == 2) {
            int c0 = decodeB64Char(input.charAt(inIdx++));
            int c1 = decodeB64Char(input.charAt(inIdx));
            int n = (c0 << 18) | (c1 << 12);
            out[outIdx] = (byte) ((n >>> 16) & 0xff);
        } else if (rem == 3) {
            int c0 = decodeB64Char(input.charAt(inIdx++));
            int c1 = decodeB64Char(input.charAt(inIdx++));
            int c2 = decodeB64Char(input.charAt(inIdx));
            int n = (c0 << 18) | (c1 << 12) | (c2 << 6);
            out[outIdx++] = (byte) ((n >>> 16) & 0xff);
            out[outIdx] = (byte) ((n >>> 8) & 0xff);
        }
        return out;
    }

    private static int decodeB64Char(char c) {
        if (c >= 128 || B64URL_DECODE[c] < 0) {
            throw new IllegalArgumentException("Invalid base64url character: " + c);
        }
        return B64URL_DECODE[c];
    }

    private static int parsePort(String portStr) {
        if (portStr == null || portStr.isEmpty() || portStr.length() > 5) {
            return -1;
        }
        int val = 0;
        for (int i = 0; i < portStr.length(); i++) {
            char c = portStr.charAt(i);
            if (c < '0' || c > '9') {
                return -1;
            }
            val = val * 10 + (c - '0');
        }
        return val;
    }

    private static boolean isValidHostOrIpv4(String host) {
        if (host == null || host.isEmpty() || host.length() > 253) {
            return false;
        }
        if (host.startsWith(".") || host.endsWith(".")) {
            return false;
        }
        String[] labels = host.split("\\.", -1);
        boolean allDigitsOnly = true;
        for (String label : labels) {
            if (label.isEmpty() || label.length() > 63) {
                return false;
            }
            if (label.startsWith("-") || label.endsWith("-")) {
                return false;
            }
            for (int i = 0; i < label.length(); i++) {
                char c = label.charAt(i);
                boolean isDigit = c >= '0' && c <= '9';
                boolean isAlpha = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
                if (!isDigit) {
                    allDigitsOnly = false;
                }
                if (!isDigit && !isAlpha && c != '-') {
                    return false;
                }
            }
        }
        if (allDigitsOnly) {
            return isValidIpv4Literal(host);
        }
        return true;
    }

    static boolean isValidIpv4Literal(String ip) {
        if (ip == null || ip.isEmpty()) {
            return false;
        }
        String[] parts = ip.split("\\.", -1);
        if (parts.length != 4) {
            return false;
        }
        for (String part : parts) {
            if (part.isEmpty() || part.length() > 3) {
                return false;
            }
            int val = 0;
            for (int i = 0; i < part.length(); i++) {
                char c = part.charAt(i);
                if (c < '0' || c > '9') {
                    return false;
                }
                val = val * 10 + (c - '0');
            }
            if (val < 0 || val > 255) {
                return false;
            }
        }
        return true;
    }

    static boolean isValidIpv6Literal(String ip) {
        if (ip == null || ip.isEmpty() || ip.indexOf('%') >= 0) {
            return false;
        }
        int doubleColon = ip.indexOf("::");
        if (doubleColon >= 0 && ip.indexOf("::", doubleColon + 2) >= 0) {
            return false;
        }
        if (ip.contains(":::")) {
            return false;
        }

        boolean compressed = doubleColon >= 0;
        if (!compressed) {
            if (ip.startsWith(":") || ip.endsWith(":")) {
                return false;
            }
            return countIpv6Groups(ip, true) == 8;
        }

        String leftPart = ip.substring(0, doubleColon);
        String rightPart = ip.substring(doubleColon + 2);
        if (leftPart.startsWith(":") || leftPart.endsWith(":")
                || rightPart.startsWith(":") || rightPart.endsWith(":")) {
            return false;
        }

        int leftGroups = countIpv6Groups(leftPart, false);
        if (leftGroups < 0) {
            return false;
        }
        int rightGroups = countIpv6Groups(rightPart, true);
        if (rightGroups < 0) {
            return false;
        }
        return (leftGroups + rightGroups) < 8;
    }

    private static int countIpv6Groups(String segment, boolean allowIpv4Tail) {
        if (segment == null || segment.isEmpty()) {
            return 0;
        }
        String[] parts = segment.split(":", -1);
        int count = 0;
        for (int i = 0; i < parts.length; i++) {
            String part = parts[i];
            if (part.isEmpty()) {
                return -1;
            }
            if (part.indexOf('.') >= 0) {
                if (!allowIpv4Tail || i != parts.length - 1 || !isValidIpv4Literal(part)) {
                    return -1;
                }
                count += 2;
            } else {
                if (part.length() > 4) {
                    return -1;
                }
                for (int j = 0; j < part.length(); j++) {
                    char c = part.charAt(j);
                    boolean hex = (c >= '0' && c <= '9')
                            || (c >= 'a' && c <= 'f')
                            || (c >= 'A' && c <= 'F');
                    if (!hex) {
                        return -1;
                    }
                }
                count++;
            }
        }
        return count;
    }
}
