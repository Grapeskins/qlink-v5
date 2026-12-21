package com.limelight.nvstream.mic;

import org.json.JSONException;
import org.json.JSONObject;

import java.util.Arrays;
import java.util.Locale;

/**
 * Wire protocol constants, 8-byte binary audio framing, and JSON control message codecs
 * for SideLantern client-to-host microphone forwarding ({@code WSS /sidelantern/v1/mic}).
 *
 * <p>Byte-for-byte aligned with {@code src/mic_relay.cpp} and {@code player/src/mic_forwarder.cpp}.
 */
public final class MicProtocol {
    public static final int PROTOCOL_VERSION = 1;
    public static final int SAMPLE_RATE_HZ = 48000;
    public static final int CHANNELS = 1;
    public static final int FRAME_DURATION_MS = 20;
    public static final int FRAME_SAMPLES = 960;
    public static final int AUDIO_HEADER_BYTES = 8;
    public static final int MAX_OPUS_PACKET_BYTES = 1500;
    public static final int OPUS_BITRATE = 32000;
    public static final long DEFAULT_HOLD_HINT_MS = 10000L;
    public static final long PING_INTERVAL_MS = 5000L;

    public static final int FLAG_VAD_SPEECH = 0x01;
    public static final int FLAG_DTX_SILENCE = 0x02;
    public static final int FLAG_END_OF_UTTERANCE = 0x04;

    private MicProtocol() {
    }

    /**
     * User-selectable microphone forwarding mode.
     */
    public enum MicMode {
        AUTO("auto"),
        MANUAL("manual"),
        OFF("off");

        private final String wireValue;

        MicMode(String wireValue) {
            this.wireValue = wireValue;
        }

        public String getWireValue() {
            return wireValue;
        }

        public static MicMode fromWireValue(String text) {
            if (text == null) {
                return AUTO;
            }
            String lower = text.trim().toLowerCase(Locale.US);
            if ("manual".equals(lower) || "ptt".equals(lower)) {
                return MANUAL;
            }
            if ("off".equals(lower) || "disabled".equals(lower)) {
                return OFF;
            }
            return AUTO;
        }
    }

    /**
     * Derived UI presentation state for the sidebar controls and in-stream HUD badge.
     */
    public enum MicUiState {
        UNAVAILABLE,
        DISABLED,
        DRIVER_UNAVAILABLE,
        PERMISSION_REQUIRED,
        IDLE,
        DEMANDED_ACTIVE,
        MANUAL_ACTIVE,
        MUTED,
        ERROR
    }

    /**
     * Parsed 8-byte binary audio frame header.
     */
    public static final class AudioFrameHeader {
        public final int version;
        public final int flags;
        public final int sequence;
        public final long timestampMs;

        public AudioFrameHeader(int version, int flags, int sequence, long timestampMs) {
            this.version = version;
            this.flags = flags;
            this.sequence = sequence & 0xFFFF;
            this.timestampMs = timestampMs & 0xFFFFFFFFL;
        }
    }

    /**
     * Parsed binary audio frame containing header and Opus payload bytes.
     */
    public static final class ParsedAudioFrame {
        public final AudioFrameHeader header;
        public final byte[] opusPayload;

        public ParsedAudioFrame(AudioFrameHeader header, byte[] opusPayload) {
            this.header = header;
            this.opusPayload = opusPayload;
        }
    }

    /**
     * Base type for host-to-client JSON control messages.
     */
    public interface ControlMessage {
        String getType();
    }

    public static final class HelloMessage implements ControlMessage {
        public final int version;
        public final int sampleRate;
        public final int channels;
        public final int frameMs;
        public final Boolean driverReady;
        public final Boolean autoTrigger;

        public HelloMessage(int version, int sampleRate, int channels, int frameMs,
                            Boolean driverReady, Boolean autoTrigger) {
            this.version = version;
            this.sampleRate = sampleRate;
            this.channels = channels;
            this.frameMs = frameMs;
            this.driverReady = driverReady;
            this.autoTrigger = autoTrigger;
        }

        @Override
        public String getType() {
            return "hello";
        }
    }

    public static final class MicDemandMessage implements ControlMessage {
        public final boolean active;
        public final String reason;
        public final long holdHintMs;

        public MicDemandMessage(boolean active, String reason, long holdHintMs) {
            this.active = active;
            this.reason = reason;
            this.holdHintMs = holdHintMs;
        }

        @Override
        public String getType() {
            return "mic_demand";
        }
    }

    public static final class StatusMessage implements ControlMessage {
        public final String state;
        public final long droppedFrames;

        public StatusMessage(String state, long droppedFrames) {
            this.state = state;
            this.droppedFrames = droppedFrames;
        }

        @Override
        public String getType() {
            return "status";
        }
    }

    public static final class PongMessage implements ControlMessage {
        public final long ts;

        public PongMessage(long ts) {
            this.ts = ts;
        }

        @Override
        public String getType() {
            return "pong";
        }
    }

    public static final class UnknownMessage implements ControlMessage {
        private final String type;

        public UnknownMessage(String type) {
            this.type = type;
        }

        @Override
        public String getType() {
            return type;
        }
    }

    /**
     * Packs an 8-byte binary microphone frame header plus optional raw Opus payload.
     */
    public static byte[] buildAudioFrame(int flags, int sequence, long timestampMs, byte[] opusPayload) {
        int len = opusPayload != null ? opusPayload.length : 0;
        return buildAudioFrame(flags, sequence, timestampMs, opusPayload, 0, len);
    }

    /**
     * Packs an 8-byte binary microphone frame header plus a slice of a raw Opus payload buffer.
     */
    public static byte[] buildAudioFrame(int flags, int sequence, long timestampMs,
                                         byte[] opusPayload, int opusOffset, int opusLength) {
        int safeLen = Math.max(0, opusLength);
        if (safeLen > MAX_OPUS_PACKET_BYTES) {
            throw new IllegalArgumentException("Opus payload exceeds max size: " + safeLen);
        }
        if (safeLen > 0 && (opusPayload == null || opusOffset < 0 || opusOffset + safeLen > opusPayload.length)) {
            throw new IllegalArgumentException("Invalid Opus payload slice");
        }
        byte[] out = new byte[AUDIO_HEADER_BYTES + safeLen];
        out[0] = (byte) (((PROTOCOL_VERSION & 0x0F) << 4) | (flags & 0x0F));
        out[1] = 0;
        out[2] = (byte) ((sequence >>> 8) & 0xFF);
        out[3] = (byte) (sequence & 0xFF);
        out[4] = (byte) ((timestampMs >>> 24) & 0xFF);
        out[5] = (byte) ((timestampMs >>> 16) & 0xFF);
        out[6] = (byte) ((timestampMs >>> 8) & 0xFF);
        out[7] = (byte) (timestampMs & 0xFF);
        if (safeLen > 0) {
            System.arraycopy(opusPayload, opusOffset, out, AUDIO_HEADER_BYTES, safeLen);
        }
        return out;
    }

    /**
     * Parses and validates an 8-byte binary microphone frame using the same validation rules
     * as {@code mic_relay::parse_audio_frame}.
     *
     * @return parsed frame, or {@code null} if invalid.
     */
    public static ParsedAudioFrame parseAudioFrame(byte[] frame) {
        if (frame == null || frame.length < AUDIO_HEADER_BYTES) {
            return null;
        }
        int b0 = frame[0] & 0xFF;
        int version = (b0 >>> 4) & 0x0F;
        if (version != PROTOCOL_VERSION) {
            return null;
        }
        int flags = b0 & 0x0F;
        int seq = ((frame[2] & 0xFF) << 8) | (frame[3] & 0xFF);
        long tsMs = ((frame[4] & 0xFFL) << 24)
                | ((frame[5] & 0xFFL) << 16)
                | ((frame[6] & 0xFFL) << 8)
                | (frame[7] & 0xFFL);

        int payloadLen = frame.length - AUDIO_HEADER_BYTES;
        if (payloadLen > MAX_OPUS_PACKET_BYTES) {
            return null;
        }
        if (payloadLen == 0 && (flags & FLAG_DTX_SILENCE) == 0) {
            return null;
        }
        byte[] payload = payloadLen == 0
                ? new byte[0]
                : Arrays.copyOfRange(frame, AUDIO_HEADER_BYTES, frame.length);
        return new ParsedAudioFrame(new AudioFrameHeader(version, flags, seq, tsMs), payload);
    }

    /**
     * Serializes a client-to-host {@code mic_state} control JSON message.
     */
    public static String buildMicStateJson(boolean capturing, MicMode mode) {
        MicMode effectiveMode = mode != null ? mode : MicMode.AUTO;
        try {
            JSONObject obj = new JSONObject();
            obj.put("type", "mic_state");
            obj.put("capturing", capturing);
            obj.put("mode", effectiveMode.getWireValue());
            obj.put("sample_rate", SAMPLE_RATE_HZ);
            obj.put("channels", CHANNELS);
            obj.put("frame_ms", FRAME_DURATION_MS);
            return obj.toString();
        } catch (JSONException e) {
            throw new IllegalStateException("Failed to serialize mic_state JSON", e);
        }
    }

    /**
     * Serializes a client-to-host {@code ping} control JSON message.
     */
    public static String buildPingJson(long tsMs) {
        try {
            JSONObject obj = new JSONObject();
            obj.put("type", "ping");
            obj.put("ts", tsMs);
            return obj.toString();
        } catch (JSONException e) {
            throw new IllegalStateException("Failed to serialize ping JSON", e);
        }
    }

    /**
     * Parses a host-to-client WebSocket text JSON message.
     *
     * @return parsed {@link ControlMessage}, or {@code null} if malformed JSON or missing {@code type}.
     */
    public static ControlMessage parseControlMessage(String jsonText) {
        if (jsonText == null || jsonText.trim().isEmpty()) {
            return null;
        }
        try {
            JSONObject obj = new JSONObject(jsonText);
            String type = obj.optString("type", "");
            if (type.isEmpty()) {
                return null;
            }
            switch (type) {
                case "hello":
                    return new HelloMessage(
                            obj.optInt("version", PROTOCOL_VERSION),
                            obj.optInt("sample_rate", SAMPLE_RATE_HZ),
                            obj.optInt("channels", CHANNELS),
                            obj.optInt("frame_ms", FRAME_DURATION_MS),
                            obj.has("driver_ready") ? obj.optBoolean("driver_ready", false) : null,
                            obj.has("auto_trigger") ? obj.optBoolean("auto_trigger", false) : null
                    );
                case "mic_demand": {
                    boolean active = obj.optBoolean("active", false);
                    String reason = obj.optString("reason", "");
                    long holdMs = obj.has("hold_hint_ms")
                            ? Math.max(0L, obj.optLong("hold_hint_ms", DEFAULT_HOLD_HINT_MS))
                            : DEFAULT_HOLD_HINT_MS;
                    return new MicDemandMessage(active, reason, holdMs);
                }
                case "status":
                    return new StatusMessage(
                            obj.optString("state", ""),
                            Math.max(0L, obj.optLong("dropped_frames", 0L))
                    );
                case "pong":
                    return new PongMessage(obj.optLong("ts", 0L));
                default:
                    return new UnknownMessage(type);
            }
        } catch (JSONException e) {
            return null;
        }
    }
}
