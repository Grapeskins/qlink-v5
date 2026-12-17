package com.limelight.nvstream.http;

import org.json.JSONException;
import org.json.JSONObject;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.Locale;

import okhttp3.HttpUrl;
import okhttp3.MediaType;
import okhttp3.Request;
import okhttp3.RequestBody;

/**
 * Wire protocol models, SHA-256 hashing, UTF-8 payload validation, JSON encoding/decoding,
 * and OkHttp request builders for SideLantern's /sidelantern/v1/clipboard bidirectional
 * UTF-8 text clipboard sync API.
 */
public final class ClipboardProtocol {
    public static final int MAX_TEXT_BYTES = 1048576;
    public static final int MAX_REQUEST_BODY_BYTES = 1572864;
    public static final String ENDPOINT_PATH = "/sidelantern/v1/clipboard";
    public static final String CONTENT_TYPE_JSON = "application/json; charset=utf-8";
    public static final String HEADER_REVISION = "X-Clipboard-Revision";

    /**
     * String value of Android 13 (API 33) {@code ClipDescription.EXTRA_IS_SENSITIVE},
     * kept as a literal constant for API 21+ compatibility.
     */
    public static final String EXTRA_IS_SENSITIVE = "android.content.extra.IS_SENSITIVE";

    private static final char[] HEX_LOWER = "0123456789abcdef".toCharArray();

    private ClipboardProtocol() {}

    /**
     * Returns the exact UTF-8 encoded byte length of {@code text}, or 0 if null.
     */
    public static int utf8ByteLength(String text) {
        if (text == null || text.isEmpty()) {
            return 0;
        }
        return text.getBytes(StandardCharsets.UTF_8).length;
    }

    /**
     * Returns true iff {@code text} is non-empty, contains no embedded NUL characters,
     * and encodes to at most {@link #MAX_TEXT_BYTES} UTF-8 bytes.
     */
    public static boolean isValidTextPayload(String text) {
        if (text == null || text.isEmpty()) {
            return false;
        }
        if (text.indexOf('\0') >= 0) {
            return false;
        }
        return utf8ByteLength(text) <= MAX_TEXT_BYTES;
    }

    /**
     * Computes the lowercase 64-character hexadecimal SHA-256 digest of {@code data}.
     */
    public static String sha256Hex(byte[] data) {
        if (data == null) {
            return "";
        }
        try {
            MessageDigest md = MessageDigest.getInstance("SHA-256");
            byte[] digest = md.digest(data);
            char[] out = new char[digest.length * 2];
            for (int i = 0; i < digest.length; i++) {
                int v = digest[i] & 0xFF;
                out[i * 2] = HEX_LOWER[v >>> 4];
                out[i * 2 + 1] = HEX_LOWER[v & 0x0F];
            }
            return new String(out);
        } catch (NoSuchAlgorithmException e) {
            throw new IllegalStateException("SHA-256 unavailable", e);
        }
    }

    /**
     * Computes the lowercase 64-character hexadecimal SHA-256 digest of {@code text}'s
     * UTF-8 byte sequence, or {@code ""} if {@code text} is null.
     */
    public static String sha256Hex(String text) {
        if (text == null) {
            return "";
        }
        return sha256Hex(text.getBytes(StandardCharsets.UTF_8));
    }

    /**
     * Encodes {@code {"text":"..."}} as UTF-8 JSON bytes after validating payload limits.
     * Returns null if {@code text} is invalid or the encoded JSON exceeds {@link #MAX_REQUEST_BODY_BYTES}.
     */
    public static byte[] encodePutBody(String text) {
        if (!isValidTextPayload(text)) {
            return null;
        }
        try {
            JSONObject obj = new JSONObject();
            obj.put("text", text);
            byte[] bytes = obj.toString().getBytes(StandardCharsets.UTF_8);
            if (bytes.length > MAX_REQUEST_BODY_BYTES) {
                return null;
            }
            return bytes;
        } catch (JSONException e) {
            return null;
        }
    }

    /**
     * Builds a {@code GET /sidelantern/v1/clipboard} request over the paired HTTPS base URL.
     */
    public static Request buildGetRequest(HttpUrl baseHttpsUrl, long sinceRevision, boolean metaOnly) {
        if (!isValidHttpsBase(baseHttpsUrl)) {
            return null;
        }
        HttpUrl.Builder urlBuilder = baseHttpsUrl.newBuilder()
                .encodedPath(ENDPOINT_PATH)
                .query(null)
                .fragment(null)
                .username("")
                .password("");

        if (sinceRevision > 0L) {
            urlBuilder.addQueryParameter("since", Long.toString(sinceRevision));
        }
        if (metaOnly) {
            urlBuilder.addQueryParameter("meta_only", "1");
        }

        return new Request.Builder()
                .url(urlBuilder.build())
                .get()
                .header("Cache-Control", "no-store")
                .build();
    }

    /**
     * Builds a {@code PUT /sidelantern/v1/clipboard} request over the paired HTTPS base URL.
     */
    public static Request buildPutRequest(HttpUrl baseHttpsUrl, String text) {
        if (!isValidHttpsBase(baseHttpsUrl)) {
            return null;
        }
        byte[] body = encodePutBody(text);
        if (body == null) {
            return null;
        }

        HttpUrl url = baseHttpsUrl.newBuilder()
                .encodedPath(ENDPOINT_PATH)
                .query(null)
                .fragment(null)
                .username("")
                .password("")
                .build();

        MediaType mediaType = MediaType.parse(CONTENT_TYPE_JSON);
        return new Request.Builder()
                .url(url)
                .put(RequestBody.create(body, mediaType))
                .header("Cache-Control", "no-store")
                .build();
    }

    private static boolean isValidHttpsBase(HttpUrl baseHttpsUrl) {
        return baseHttpsUrl != null
                && "https".equals(baseHttpsUrl.scheme())
                && !baseHttpsUrl.host().isEmpty();
    }

    private static long parseNonNegativeLong(Object value, long fallback) {
        if (value == null || value == JSONObject.NULL || value instanceof Boolean) {
            return fallback;
        }
        if (value instanceof Integer || value instanceof Long || value instanceof Short || value instanceof Byte) {
            long l = ((Number) value).longValue();
            return l >= 0L ? l : fallback;
        }
        if (value instanceof Number) {
            double d = ((Number) value).doubleValue();
            if (!Double.isFinite(d) || d < 0.0 || Math.floor(d) != d) {
                return fallback;
            }
            return (long) d;
        }
        return fallback;
    }

    private static long parseHeaderRevision(String headerValue) {
        if (headerValue == null) {
            return 0L;
        }
        String trimmed = headerValue.trim();
        if (trimmed.isEmpty()) {
            return 0L;
        }
        try {
            long parsed = Long.parseLong(trimmed);
            return parsed >= 0L ? parsed : 0L;
        } catch (NumberFormatException e) {
            return 0L;
        }
    }

    /**
     * Parsed response from {@code GET} or {@code PUT /sidelantern/v1/clipboard}.
     * Never exposes clipboard text in {@link #toString()}.
     */
    public static final class ClipboardResponse {
        public final int statusCode;
        public final long revision;
        public final boolean hasText;
        public final String hash;
        public final String text;
        public final String errorCode;
        public final boolean applied;
        public final boolean enabled;

        public ClipboardResponse(int statusCode,
                                 long revision,
                                 boolean hasText,
                                 String hash,
                                 String text,
                                 String errorCode,
                                 boolean applied,
                                 boolean enabled) {
            this.statusCode = statusCode;
            this.revision = Math.max(0L, revision);
            this.hasText = hasText;
            this.hash = hash != null ? hash : "";
            this.text = text;
            this.errorCode = errorCode;
            this.applied = applied;
            this.enabled = enabled;
        }

        public static ClipboardResponse networkError() {
            return new ClipboardResponse(0, 0L, false, "", null, "network_error", false, false);
        }

        public static ClipboardResponse parse(int statusCode, String jsonBody) {
            return parse(statusCode, jsonBody, null);
        }

        public static ClipboardResponse parse(int statusCode, String jsonBody, String revisionHeader) {
            if (statusCode <= 0) {
                return networkError();
            }

            if (statusCode == 304) {
                long headerRev = parseHeaderRevision(revisionHeader);
                return new ClipboardResponse(304, headerRev, false, "", null, null, false, true);
            }

            JSONObject json = null;
            if (jsonBody != null && !jsonBody.trim().isEmpty()) {
                try {
                    json = new JSONObject(jsonBody);
                } catch (JSONException ignored) {
                    json = null;
                }
            }

            if (statusCode == 200) {
                if (json == null) {
                    return new ClipboardResponse(200, 0L, false, "", null, "invalid_response", false, true);
                }
                long revision = parseNonNegativeLong(json.opt("revision"), -1L);
                if (revision < 0L) {
                    return new ClipboardResponse(200, 0L, false, "", null, "invalid_response", false, true);
                }
                Object enabledObj = json.opt("enabled");
                boolean enabled = (enabledObj instanceof Boolean) ? (Boolean) enabledObj : true;
                Object hasTextObj = json.opt("has_text");
                boolean hasText = (hasTextObj instanceof Boolean) && (Boolean) hasTextObj;
                Object hashObj = json.opt("hash");
                String hash = (hashObj instanceof String)
                        ? ((String) hashObj).trim().toLowerCase(Locale.US)
                        : "";
                String text = null;
                if (json.has("text")) {
                    Object textObj = json.opt("text");
                    if (textObj instanceof String) {
                        text = (String) textObj;
                    }
                }
                if (hasText && text != null && utf8ByteLength(text) > MAX_TEXT_BYTES) {
                    hasText = false;
                    text = null;
                }
                Object appliedObj = json.opt("applied");
                boolean applied = (appliedObj instanceof Boolean) && (Boolean) appliedObj;
                Object errorObj = json.opt("error");
                String errorCode = (errorObj instanceof String && !((String) errorObj).isEmpty())
                        ? (String) errorObj
                        : null;

                return new ClipboardResponse(200, revision, hasText, hash, text, errorCode, applied, enabled);
            }

            long revision = json != null ? parseNonNegativeLong(json.opt("revision"), 0L) : 0L;
            String errorCode = null;
            if (json != null) {
                Object errorObj = json.opt("error");
                if (errorObj instanceof String && !((String) errorObj).isEmpty()) {
                    errorCode = (String) errorObj;
                }
            }
            boolean enabled = statusCode != 403;
            if (json != null && json.opt("enabled") instanceof Boolean) {
                enabled = (Boolean) json.opt("enabled");
            }
            return new ClipboardResponse(statusCode, revision, false, "", null, errorCode, false, enabled);
        }

        public boolean isSuccess() {
            return statusCode >= 200 && statusCode < 300
                    && (errorCode == null || errorCode.isEmpty());
        }

        public boolean isNotModified() {
            return statusCode == 304;
        }

        public boolean isDisabled() {
            return statusCode == 403;
        }

        public boolean isNotSupported() {
            return statusCode == 404 || statusCode == 501;
        }

        public boolean isNoActiveStream() {
            return statusCode == 409;
        }

        public boolean isNetworkError() {
            return statusCode == 0;
        }

        @Override
        public String toString() {
            int bytes = text != null ? utf8ByteLength(text) : 0;
            return "ClipboardResponse{status=" + statusCode
                    + ", revision=" + revision
                    + ", hasText=" + hasText
                    + ", bytes=" + bytes
                    + ", applied=" + applied
                    + ", enabled=" + enabled
                    + ", errorCode=" + errorCode
                    + "}";
        }
    }
}
