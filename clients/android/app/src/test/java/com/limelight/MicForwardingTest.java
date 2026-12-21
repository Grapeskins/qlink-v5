package com.limelight;

import com.limelight.nvstream.http.ComputerDetails;
import com.limelight.nvstream.http.LimelightCryptoProvider;
import com.limelight.nvstream.http.NvHTTP;
import com.limelight.nvstream.http.StreamModesResponse;
import com.limelight.nvstream.mic.MicForwarder;
import com.limelight.nvstream.mic.MicProtocol;
import com.limelight.nvstream.mic.MicProtocol.ControlMessage;
import com.limelight.nvstream.mic.MicProtocol.HelloMessage;
import com.limelight.nvstream.mic.MicProtocol.MicDemandMessage;
import com.limelight.nvstream.mic.MicProtocol.MicMode;
import com.limelight.nvstream.mic.MicProtocol.MicUiState;
import com.limelight.nvstream.mic.MicProtocol.ParsedAudioFrame;
import com.limelight.nvstream.mic.MicProtocol.PongMessage;
import com.limelight.nvstream.mic.MicProtocol.StatusMessage;
import com.limelight.nvstream.mic.MicStateMachine;
import com.limelight.nvstream.mic.MicStateMachine.StatusSnapshot;

import org.bouncycastle.asn1.x500.X500Name;
import org.bouncycastle.cert.X509CertificateHolder;
import org.bouncycastle.cert.jcajce.JcaX509CertificateConverter;
import org.bouncycastle.cert.jcajce.JcaX509v3CertificateBuilder;
import org.bouncycastle.jce.provider.BouncyCastleProvider;
import org.bouncycastle.operator.ContentSigner;
import org.bouncycastle.operator.jcajce.JcaContentSignerBuilder;
import org.json.JSONObject;
import org.junit.Test;

import java.io.IOException;
import java.math.BigInteger;
import java.net.Proxy;
import java.security.KeyPair;
import java.security.KeyPairGenerator;
import java.security.Principal;
import java.security.PrivateKey;
import java.security.cert.Certificate;
import java.security.cert.CertificateException;
import java.security.cert.X509Certificate;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Date;
import java.util.List;
import java.util.Queue;

import javax.net.ssl.HostnameVerifier;
import javax.net.ssl.SSLSession;
import javax.net.ssl.SSLSessionContext;
import javax.net.ssl.X509TrustManager;

import okhttp3.OkHttpClient;

import static org.junit.Assert.assertArrayEquals;
import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertNotNull;
import static org.junit.Assert.assertNull;
import static org.junit.Assert.assertTrue;
import static org.junit.Assert.fail;

public class MicForwardingTest {

    // -------------------------------------------------------------------------
    // 1. 8-byte binary header packing & unpacking (byte-compatible with mic_relay.cpp)
    // -------------------------------------------------------------------------

    @Test
    public void binaryAudioFramePacksExactBigEndianHeaderAndUnpacks() {
        byte[] opus = new byte[]{0x11, (byte) 0xAA, 0x7F, (byte) 0x80, 0x42};
        int flags = MicProtocol.FLAG_VAD_SPEECH;
        int seq = 0xBEEF;
        long tsMs = 0x80001234L;

        byte[] frame = MicProtocol.buildAudioFrame(flags, seq, tsMs, opus);
        assertEquals(MicProtocol.AUDIO_HEADER_BYTES + opus.length, frame.length);

        assertEquals((byte) 0x11, frame[0]); // version=1 (0x10) | VAD_SPEECH (0x01)
        assertEquals((byte) 0x00, frame[1]); // reserved=0
        assertEquals((byte) 0xBE, frame[2]); // seq high byte
        assertEquals((byte) 0xEF, frame[3]); // seq low byte
        assertEquals((byte) 0x80, frame[4]); // ts MSB
        assertEquals((byte) 0x00, frame[5]);
        assertEquals((byte) 0x12, frame[6]);
        assertEquals((byte) 0x34, frame[7]); // ts LSB

        ParsedAudioFrame parsed = MicProtocol.parseAudioFrame(frame);
        assertNotNull(parsed);
        assertEquals(1, parsed.header.version);
        assertEquals(flags, parsed.header.flags);
        assertEquals(seq, parsed.header.sequence);
        assertEquals(tsMs, parsed.header.timestampMs);
        assertArrayEquals(opus, parsed.opusPayload);
    }

    @Test
    public void binaryAudioFrameValidationMatchesHostRules() {
        // Empty payload is allowed when FLAG_DTX_SILENCE is set (e.g. end-of-utterance)
        byte[] eou = MicProtocol.buildAudioFrame(
                MicProtocol.FLAG_DTX_SILENCE | MicProtocol.FLAG_END_OF_UTTERANCE,
                42, 1234L, null, 0, 0);
        assertEquals(8, eou.length);
        assertEquals((byte) 0x16, eou[0]);
        ParsedAudioFrame parsedEou = MicProtocol.parseAudioFrame(eou);
        assertNotNull(parsedEou);
        assertEquals(0, parsedEou.opusPayload.length);
        assertEquals(42, parsedEou.header.sequence);
        assertEquals(1234L, parsedEou.header.timestampMs);

        // Empty payload without DTX_SILENCE flag must be rejected
        byte[] emptyNonDtx = MicProtocol.buildAudioFrame(MicProtocol.FLAG_VAD_SPEECH, 1, 10L, new byte[0]);
        assertNull(MicProtocol.parseAudioFrame(emptyNonDtx));

        // Wrong protocol version must be rejected
        byte[] wrongVersion = MicProtocol.buildAudioFrame(0, 1, 10L, new byte[]{1, 2});
        wrongVersion[0] = (byte) 0x20;
        assertNull(MicProtocol.parseAudioFrame(wrongVersion));

        // Truncated header must be rejected
        assertNull(MicProtocol.parseAudioFrame(new byte[]{0x10, 0, 0, 1, 0, 0, 0}));

        // Oversized payload > 1500 bytes must fail
        try {
            MicProtocol.buildAudioFrame(0, 1, 10L, new byte[MicProtocol.MAX_OPUS_PACKET_BYTES + 1]);
            fail("Expected IllegalArgumentException for oversized Opus payload");
        } catch (IllegalArgumentException expected) {
        }
    }

    // -------------------------------------------------------------------------
    // 2. JSON control message parsing and serialization
    // -------------------------------------------------------------------------

    @Test
    public void controlJsonSerializesAndParsesAllProtocolMessages() throws Exception {
        JSONObject stateJson = new JSONObject(MicProtocol.buildMicStateJson(true, MicMode.AUTO));
        assertEquals("mic_state", stateJson.getString("type"));
        assertTrue(stateJson.getBoolean("capturing"));
        assertEquals("auto", stateJson.getString("mode"));
        assertEquals(48000, stateJson.getInt("sample_rate"));
        assertEquals(1, stateJson.getInt("channels"));
        assertEquals(20, stateJson.getInt("frame_ms"));

        JSONObject pingJson = new JSONObject(MicProtocol.buildPingJson(987654321L));
        assertEquals("ping", pingJson.getString("type"));
        assertEquals(987654321L, pingJson.getLong("ts"));

        ControlMessage helloMsg = MicProtocol.parseControlMessage(
                "{\"type\":\"hello\",\"version\":1,\"sample_rate\":48000,\"channels\":1,\"frame_ms\":20,\"driver_ready\":true,\"auto_trigger\":true}");
        assertTrue(helloMsg instanceof HelloMessage);
        HelloMessage hello = (HelloMessage) helloMsg;
        assertEquals(1, hello.version);
        assertEquals(48000, hello.sampleRate);
        assertEquals(1, hello.channels);
        assertEquals(20, hello.frameMs);
        assertEquals(Boolean.TRUE, hello.driverReady);
        assertEquals(Boolean.TRUE, hello.autoTrigger);

        ControlMessage demandMsg = MicProtocol.parseControlMessage(
                "{\"type\":\"mic_demand\",\"active\":true,\"reason\":\"host_app_capture\",\"hold_hint_ms\":12000}");
        assertTrue(demandMsg instanceof MicDemandMessage);
        MicDemandMessage demand = (MicDemandMessage) demandMsg;
        assertTrue(demand.active);
        assertEquals("host_app_capture", demand.reason);
        assertEquals(12000L, demand.holdHintMs);

        // Omitted hold_hint_ms falls back to 10000 ms default
        MicDemandMessage demandDefaultHold = (MicDemandMessage) MicProtocol.parseControlMessage(
                "{\"type\":\"mic_demand\",\"active\":false}");
        assertNotNull(demandDefaultHold);
        assertFalse(demandDefaultHold.active);
        assertEquals(MicProtocol.DEFAULT_HOLD_HINT_MS, demandDefaultHold.holdHintMs);

        StatusMessage status = (StatusMessage) MicProtocol.parseControlMessage(
                "{\"type\":\"status\",\"state\":\"driver_missing\",\"dropped_frames\":7}");
        assertNotNull(status);
        assertEquals("driver_missing", status.state);
        assertEquals(7L, status.droppedFrames);

        PongMessage pong = (PongMessage) MicProtocol.parseControlMessage("{\"type\":\"pong\",\"ts\":555}");
        assertNotNull(pong);
        assertEquals(555L, pong.ts);

        assertNull(MicProtocol.parseControlMessage("not json"));
        assertNull(MicProtocol.parseControlMessage("{}"));
        assertNotNull(MicProtocol.parseControlMessage("{\"type\":\"future_type\"}"));
    }

    // -------------------------------------------------------------------------
    // 3. MicStateMachine transitions
    // -------------------------------------------------------------------------

    @Test
    public void autoModeHoldWindowAndForegroundEnforcement() {
        MicStateMachine sm = new MicStateMachine(MicMode.AUTO);
        sm.setHostCaps(true, true, true, true);
        sm.setWsConnected(true);
        sm.setForegroundActive(true);
        sm.setPermissionGranted(true);

        long t = 1000L;
        assertFalse(sm.evaluateCapture(t));
        assertEquals(MicUiState.IDLE, sm.snapshot(t, 0f).uiState);

        // Host demands mic
        sm.onHostDemand(true, 10000L, t);
        assertTrue(sm.evaluateCapture(t));
        assertEquals(MicUiState.DEMANDED_ACTIVE, sm.snapshot(t, 0.5f).uiState);
        assertEquals(-1L, sm.nextHoldExpiryDelayMs(t));

        // Host releases demand -> enters 10s hold window
        t += 2000L;
        sm.onHostDemand(false, 10000L, t);
        assertTrue(sm.evaluateCapture(t));
        assertEquals(10000L, sm.nextHoldExpiryDelayMs(t));

        // Still capturing at 9.999s
        assertTrue(sm.evaluateCapture(t + 9999L));
        // Expires at 10.000s
        assertFalse(sm.evaluateCapture(t + 10000L));
        assertEquals(MicUiState.IDLE, sm.snapshot(t + 10000L, 0f).uiState);

        // Leaving foreground immediately stops capture even while demand is active
        sm.onHostDemand(true, 10000L, t + 11000L);
        assertTrue(sm.evaluateCapture(t + 11000L));
        sm.setForegroundActive(false);
        assertFalse(sm.evaluateCapture(t + 11001L));
    }

    @Test
    public void idleHostDemandFalseDoesNotEnterHoldWindow() {
        MicStateMachine sm = new MicStateMachine(MicMode.AUTO);
        sm.setHostCaps(true, true, true, true);
        sm.setWsConnected(true);
        sm.setForegroundActive(true);
        sm.setPermissionGranted(false);

        long t = 2000L;
        // Duplicate/initial mic_demand(false) while idle must NOT open hold window or prompt permission
        sm.onHostDemand(false, 10000L, t);
        assertEquals(-1L, sm.nextHoldExpiryDelayMs(t));
        assertFalse(sm.shouldRequestPermission(t));
        assertFalse(sm.evaluateCapture(t));
        assertEquals(MicUiState.IDLE, sm.snapshot(t, 0f).uiState);

        // Even with permission granted, idle mic_demand(false) stays idle
        sm.setPermissionGranted(true);
        sm.onHostDemand(false, 10000L, t + 100L);
        assertEquals(-1L, sm.nextHoldExpiryDelayMs(t + 100L));
        assertFalse(sm.evaluateCapture(t + 100L));
        assertEquals(MicUiState.IDLE, sm.snapshot(t + 100L, 0f).uiState);
    }

    @Test
    public void manualOffMuteDriverMissingAndPermissionDenialNoSpam() {
        MicStateMachine sm = new MicStateMachine(MicMode.MANUAL);
        sm.setHostCaps(true, true, true, true);
        sm.setWsConnected(true);
        sm.setForegroundActive(true);
        sm.setPermissionGranted(true);

        long t = 5000L;
        // Manual ignores host demand when inactive
        sm.onHostDemand(true, 10000L, t);
        assertFalse(sm.evaluateCapture(t));
        assertEquals(MicUiState.IDLE, sm.snapshot(t, 0f).uiState);

        // Toggle active in manual
        sm.toggleMuteOrManual();
        assertTrue(sm.evaluateCapture(t));
        assertEquals(MicUiState.MANUAL_ACTIVE, sm.snapshot(t, 0f).uiState);

        // Switch to Off disables capture
        sm.setMode(MicMode.OFF);
        assertFalse(sm.evaluateCapture(t));
        assertEquals(MicUiState.DISABLED, sm.snapshot(t, 0f).uiState);

        // Auto mode + Mute override
        sm.setMode(MicMode.AUTO);
        sm.onHostDemand(true, 10000L, t);
        assertTrue(sm.evaluateCapture(t));
        sm.toggleMuteOrManual();
        assertFalse(sm.evaluateCapture(t));
        assertEquals(MicUiState.MUTED, sm.snapshot(t, 0f).uiState);
        sm.toggleMuteOrManual();
        assertTrue(sm.evaluateCapture(t));

        // Driver missing -> DRIVER_UNAVAILABLE
        sm.setStatusState("driver_missing");
        assertFalse(sm.evaluateCapture(t));
        assertEquals(MicUiState.DRIVER_UNAVAILABLE, sm.snapshot(t, 0f).uiState);
        sm.setStatusState("streaming");
        assertTrue(sm.evaluateCapture(t));

        // Capture error -> ERROR
        sm.setCaptureError(true);
        assertFalse(sm.evaluateCapture(t));
        assertEquals(MicUiState.ERROR, sm.snapshot(t, 0f).uiState);
        sm.setCaptureError(false);

        // Permission denied: requests once, does NOT spam on repeated demands
        sm.setPermissionGranted(false);
        assertTrue(sm.shouldRequestPermission(t));
        sm.onPermissionRequestDispatched();
        assertFalse(sm.shouldRequestPermission(t));
        sm.onPermissionResult(false);
        assertFalse(sm.shouldRequestPermission(t));
        assertEquals(MicUiState.PERMISSION_REQUIRED, sm.snapshot(t, 0f).uiState);

        // Subsequent host demand must NOT re-trigger permission request
        sm.onHostDemand(false, 0L, t + 100L);
        sm.onHostDemand(true, 10000L, t + 200L);
        assertFalse(sm.shouldRequestPermission(t + 200L));

        // Explicit user tap clears denial latch so permission can be requested again
        sm.toggleMuteOrManual();
        assertTrue(sm.shouldRequestPermission(t + 300L));
    }

    // -------------------------------------------------------------------------
    // 4. MicForwarder deterministic orchestration tests
    // -------------------------------------------------------------------------

    @Test
    public void forwarderSilentlyDisablesWhenHostLacksMicVersion() {
        FakeScheduler scheduler = new FakeScheduler();
        FakeClock clock = new FakeClock(1000L);
        FakeCapturer capturer = new FakeCapturer();
        FakeEncoder encoder = new FakeEncoder();
        FakePermission permission = new FakePermission(false);
        List<StatusSnapshot> statuses = new ArrayList<>();
        final int[] wsConnectCount = {0};

        String stockXml = "<root status_code=\"200\" version=\"1\">"
                + "<mode id=\"primary\" available=\"1\" reason=\"\"/>"
                + "<mode id=\"secondary\" available=\"1\" reason=\"\"/>"
                + "<mode id=\"extend\" available=\"1\" reason=\"\"/>"
                + "</root>";

        MicForwarder forwarder = new MicForwarder(
                MicMode.AUTO,
                () -> new StreamModesResponse(200, stockXml),
                cbs -> {
                    wsConnectCount[0]++;
                    return new FakeWebSocketHandle();
                },
                capturer,
                encoder,
                permission,
                clock,
                scheduler,
                statuses::add);

        forwarder.start(true);
        scheduler.drainAll(clock);

        assertEquals(0, wsConnectCount[0]);
        assertEquals(0, permission.requestCount);
        assertFalse(capturer.running);
        assertFalse(statuses.isEmpty());
        assertEquals(MicUiState.UNAVAILABLE, statuses.get(statuses.size() - 1).uiState);
        forwarder.stop();
    }

    @Test
    public void forwarderFullCaptureEncodeHoldAndPauseFlow() throws Exception {
        FakeScheduler scheduler = new FakeScheduler();
        FakeClock clock = new FakeClock(10000L);
        FakeCapturer capturer = new FakeCapturer();
        FakeEncoder encoder = new FakeEncoder();
        FakePermission permission = new FakePermission(false);
        FakeWebSocketHandle ws = new FakeWebSocketHandle();
        final MicForwarder.WebSocketListenerCallbacks[] wsCbs = new MicForwarder.WebSocketListenerCallbacks[1];

        String supportedXml = "<root status_code=\"200\" version=\"1\" mic_version=\"1\""
                + " mic_enabled=\"1\" mic_driver_ready=\"1\" mic_auto_trigger=\"1\">"
                + "<mode id=\"primary\" available=\"1\" reason=\"\"/>"
                + "<mode id=\"secondary\" available=\"1\" reason=\"\"/>"
                + "<mode id=\"extend\" available=\"1\" reason=\"\"/>"
                + "</root>";

        MicForwarder forwarder = new MicForwarder(
                MicMode.AUTO,
                () -> new StreamModesResponse(200, supportedXml),
                cbs -> {
                    wsCbs[0] = cbs;
                    return ws;
                },
                capturer,
                encoder,
                permission,
                clock,
                scheduler,
                null);

        forwarder.start(true);
        scheduler.runImmediate(clock);
        assertNotNull(wsCbs[0]);
        assertEquals(0, permission.requestCount);

        wsCbs[0].onOpen(ws);
        scheduler.runImmediate(clock);
        // Sent initial mic_state(capturing=false)
        assertEquals(1, ws.sentTexts.size());
        assertFalse(new JSONObject(ws.sentTexts.get(0)).getBoolean("capturing"));

        // Host sends hello & mic_demand(active:true) -> requests permission lazily now
        wsCbs[0].onTextMessage(ws,
                "{\"type\":\"hello\",\"version\":1,\"sample_rate\":48000,\"channels\":1,\"frame_ms\":20,\"driver_ready\":true,\"auto_trigger\":true}");
        wsCbs[0].onTextMessage(ws,
                "{\"type\":\"mic_demand\",\"active\":true,\"hold_hint_ms\":10000}");
        scheduler.runImmediate(clock);
        assertEquals(1, permission.requestCount);
        assertFalse(capturer.running);

        // User grants permission -> capture starts immediately
        permission.granted = true;
        forwarder.onPermissionResult(true);
        scheduler.runImmediate(clock);
        assertTrue(capturer.running);
        assertTrue(new JSONObject(ws.sentTexts.get(ws.sentTexts.size() - 1)).getBoolean("capturing"));

        // Emit one 960-sample PCM frame -> encoded & framed with 8-byte header
        short[] pcm = new short[MicProtocol.FRAME_SAMPLES];
        pcm[0] = 4000;
        capturer.callback.onPcmFrame(pcm, pcm.length);
        assertEquals(1, ws.sentBinaries.size());
        ParsedAudioFrame audioFrame = MicProtocol.parseAudioFrame(ws.sentBinaries.get(0));
        assertNotNull(audioFrame);
        assertEquals(0, audioFrame.header.sequence);
        assertTrue((audioFrame.header.flags & MicProtocol.FLAG_VAD_SPEECH) != 0);
        assertArrayEquals(new byte[]{0x01, 0x02, 0x03, 0x04}, audioFrame.opusPayload);

        // Demand ends -> holds for 10000 ms
        wsCbs[0].onTextMessage(ws, "{\"type\":\"mic_demand\",\"active\":false,\"hold_hint_ms\":10000}");
        scheduler.runImmediate(clock);
        assertTrue(capturer.running);

        // Advance past 10000 ms hold window -> capturer stops and sends EOU frame
        clock.advance(10020L);
        scheduler.runDueTasks(clock);
        assertFalse(capturer.running);
        assertEquals(2, ws.sentBinaries.size());
        ParsedAudioFrame eou = MicProtocol.parseAudioFrame(ws.sentBinaries.get(1));
        assertNotNull(eou);
        assertEquals(MicProtocol.FLAG_DTX_SILENCE | MicProtocol.FLAG_END_OF_UTTERANCE, eou.header.flags);
        assertEquals(0, eou.opusPayload.length);

        // Re-demand -> starts again, then onPause (foreground=false) stops synchronously!
        wsCbs[0].onTextMessage(ws, "{\"type\":\"mic_demand\",\"active\":true,\"hold_hint_ms\":10000}");
        scheduler.runImmediate(clock);
        assertTrue(capturer.running);

        forwarder.setForegroundActive(false);
        assertFalse("AudioCapturer must stop immediately on backgrounding", capturer.running);

        forwarder.stop();
        assertTrue(ws.closed);
        assertTrue(encoder.released);
    }

    @Test
    public void forwarderHandles403DisabledAnd404Stop() {
        FakeScheduler scheduler = new FakeScheduler();
        FakeClock clock = new FakeClock(1000L);
        FakeCapturer capturer = new FakeCapturer();
        FakeEncoder encoder = new FakeEncoder();
        FakePermission permission = new FakePermission(true);
        FakeWebSocketHandle ws = new FakeWebSocketHandle();

        String supportedXml = "<root status_code=\"200\" version=\"1\" mic_version=\"1\""
                + " mic_enabled=\"1\" mic_driver_ready=\"1\" mic_auto_trigger=\"1\">"
                + "<mode id=\"primary\" available=\"1\" reason=\"\"/>"
                + "<mode id=\"secondary\" available=\"1\" reason=\"\"/>"
                + "<mode id=\"extend\" available=\"1\" reason=\"\"/>"
                + "</root>";

        final int[] connectAttempts = {0};
        final MicForwarder.WebSocketListenerCallbacks[] lastCbs = new MicForwarder.WebSocketListenerCallbacks[1];
        MicForwarder forwarder = new MicForwarder(
                MicMode.AUTO,
                () -> new StreamModesResponse(200, supportedXml),
                cbs -> {
                    connectAttempts[0]++;
                    lastCbs[0] = cbs;
                    return ws;
                },
                capturer,
                encoder,
                permission,
                clock,
                scheduler,
                null);

        forwarder.start(true);
        scheduler.runImmediate(clock);
        assertEquals(1, connectAttempts[0]);

        // 403 -> disabled, schedules re-probe after 3000ms
        lastCbs[0].onFailure(ws, 403, "Forbidden");
        scheduler.runImmediate(clock);
        assertEquals(MicUiState.DISABLED, forwarder.getStatusSnapshot().uiState);
        clock.advance(3000L);
        scheduler.runDueTasks(clock);
        assertEquals(2, connectAttempts[0]);

        // 404 -> permanent stop, no further reconnect scheduled
        lastCbs[0].onFailure(ws, 404, "Not Found");
        scheduler.runImmediate(clock);
        clock.advance(10000L);
        scheduler.runDueTasks(clock);
        assertEquals(2, connectAttempts[0]);

        forwarder.stop();
    }

    @Test
    public void forwarderRecoversFromStartFailureAndMidStreamCaptureErrorAfterBackoff() throws Exception {
        FakeScheduler scheduler = new FakeScheduler();
        FakeClock clock = new FakeClock(1000L);
        FakeCapturer capturer = new FakeCapturer();
        capturer.startSuccess = false;
        FakeEncoder encoder = new FakeEncoder();
        FakePermission permission = new FakePermission(true);
        FakeWebSocketHandle ws = new FakeWebSocketHandle();
        final MicForwarder.WebSocketListenerCallbacks[] wsCbs = new MicForwarder.WebSocketListenerCallbacks[1];

        String supportedXml = "<root status_code=\"200\" version=\"1\" mic_version=\"1\""
                + " mic_enabled=\"1\" mic_driver_ready=\"1\" mic_auto_trigger=\"1\">"
                + "<mode id=\"primary\" available=\"1\" reason=\"\"/>"
                + "<mode id=\"secondary\" available=\"1\" reason=\"\"/>"
                + "<mode id=\"extend\" available=\"1\" reason=\"\"/>"
                + "</root>";

        MicForwarder forwarder = new MicForwarder(
                MicMode.AUTO,
                () -> new StreamModesResponse(200, supportedXml),
                cbs -> {
                    wsCbs[0] = cbs;
                    return ws;
                },
                capturer,
                encoder,
                permission,
                clock,
                scheduler,
                null);

        forwarder.start(true);
        scheduler.runImmediate(clock);
        wsCbs[0].onOpen(ws);
        scheduler.runImmediate(clock);

        // Demand arrives while capturer.start() fails -> enters ERROR, schedules 2500ms retry
        wsCbs[0].onTextMessage(ws, "{\"type\":\"mic_demand\",\"active\":true,\"hold_hint_ms\":10000}");
        scheduler.runImmediate(clock);
        assertEquals(1, capturer.startCalls);
        assertFalse(capturer.running);
        assertEquals(MicUiState.ERROR, forwarder.getStatusSnapshot().uiState);

        // Before 2500ms expires, extra status messages do NOT cancel retry or tight-loop start()
        clock.advance(1000L);
        wsCbs[0].onTextMessage(ws, "{\"type\":\"status\",\"state\":\"streaming\",\"dropped_frames\":0}");
        scheduler.runDueTasks(clock);
        assertEquals(1, capturer.startCalls);
        assertEquals(MicUiState.ERROR, forwarder.getStatusSnapshot().uiState);

        // At +2500ms, retry fires automatically and recovers!
        capturer.startSuccess = true;
        clock.advance(1500L);
        scheduler.runDueTasks(clock);
        assertEquals(2, capturer.startCalls);
        assertTrue(capturer.running);
        assertEquals(MicUiState.DEMANDED_ACTIVE, forwarder.getStatusSnapshot().uiState);
        assertTrue(new JSONObject(ws.sentTexts.get(ws.sentTexts.size() - 1)).getBoolean("capturing"));

        // Mid-stream capture error stops capture, reports ERROR, and recovers 2500ms later
        capturer.startSuccess = true;
        capturer.callback.onCaptureError();
        scheduler.runImmediate(clock);
        assertFalse(capturer.running);
        assertEquals(MicUiState.ERROR, forwarder.getStatusSnapshot().uiState);

        clock.advance(2500L);
        scheduler.runDueTasks(clock);
        assertEquals(3, capturer.startCalls);
        assertTrue(capturer.running);
        assertEquals(MicUiState.DEMANDED_ACTIVE, forwarder.getStatusSnapshot().uiState);

        forwarder.stop();
    }

    @Test
    public void forwarderCancelsInFlightHandshakeOnStopAndAvoidsDeadlockOnJoin() throws Exception {
        FakeScheduler scheduler = new FakeScheduler();
        FakeClock clock = new FakeClock(1000L);
        FakeCapturer capturer = new FakeCapturer();
        FakeEncoder encoder = new FakeEncoder();
        FakePermission permission = new FakePermission(true);
        FakeWebSocketHandle ws = new FakeWebSocketHandle();
        final MicForwarder.WebSocketListenerCallbacks[] wsCbs = new MicForwarder.WebSocketListenerCallbacks[1];
        final boolean[] transportShutdown = {false};

        String supportedXml = "<root status_code=\"200\" version=\"1\" mic_version=\"1\""
                + " mic_enabled=\"1\" mic_driver_ready=\"1\" mic_auto_trigger=\"1\">"
                + "<mode id=\"primary\" available=\"1\" reason=\"\"/>"
                + "<mode id=\"secondary\" available=\"1\" reason=\"\"/>"
                + "<mode id=\"extend\" available=\"1\" reason=\"\"/>"
                + "</root>";

        MicForwarder forwarder = new MicForwarder(
                MicMode.AUTO,
                () -> new StreamModesResponse(200, supportedXml),
                new MicForwarder.WebSocketTransport() {
                    @Override
                    public MicForwarder.WebSocketHandle connect(MicForwarder.WebSocketListenerCallbacks cbs) {
                        wsCbs[0] = cbs;
                        return ws;
                    }

                    @Override
                    public void shutdown() {
                        transportShutdown[0] = true;
                    }
                },
                capturer,
                encoder,
                permission,
                clock,
                scheduler,
                null);

        // Start and connect, but stop() BEFORE onOpen() arrives (in-flight handshake)
        forwarder.start(true);
        scheduler.runImmediate(clock);
        assertNotNull(wsCbs[0]);
        assertFalse(ws.cancelled);

        forwarder.stop();
        assertTrue("Pending in-flight WebSocket must be cancelled on stop()", ws.cancelled);
        assertTrue("WebSocketTransport must be shut down on stop()", transportShutdown[0]);

        // Even if late onOpen fires from OkHttp after stop(), it synchronously cancels without leaking
        FakeWebSocketHandle lateWs = new FakeWebSocketHandle();
        wsCbs[0].onOpen(lateWs);
        assertTrue("Late onOpen after stop() must cancel synchronously", lateWs.cancelled);
    }

    @Test
    public void stopDoesNotDeadlockWhenCapturerStopJoinsPcmCallbackThread() throws Exception {
        FakeScheduler scheduler = new FakeScheduler();
        FakeClock clock = new FakeClock(1000L);
        FakeEncoder encoder = new FakeEncoder();
        FakePermission permission = new FakePermission(true);
        FakeWebSocketHandle ws = new FakeWebSocketHandle();
        final MicForwarder.WebSocketListenerCallbacks[] wsCbs = new MicForwarder.WebSocketListenerCallbacks[1];

        // Simulates AndroidMicCapturer.stop() joining a capture thread that calls onPcmFrame()
        MicForwarder.AudioCapturer joiningCapturer = new MicForwarder.AudioCapturer() {
            MicForwarder.FrameCallback cb;
            boolean active;

            @Override
            public boolean start(MicForwarder.FrameCallback callback) {
                this.cb = callback;
                this.active = true;
                return true;
            }

            @Override
            public void stop() {
                if (!active) {
                    return;
                }
                active = false;
                Thread worker = new Thread(() -> cb.onPcmFrame(new short[MicProtocol.FRAME_SAMPLES], MicProtocol.FRAME_SAMPLES));
                worker.start();
                try {
                    worker.join(2000L);
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                }
            }
        };

        String supportedXml = "<root status_code=\"200\" version=\"1\" mic_version=\"1\""
                + " mic_enabled=\"1\" mic_driver_ready=\"1\" mic_auto_trigger=\"1\">"
                + "<mode id=\"primary\" available=\"1\" reason=\"\"/>"
                + "<mode id=\"secondary\" available=\"1\" reason=\"\"/>"
                + "<mode id=\"extend\" available=\"1\" reason=\"\"/>"
                + "</root>";

        MicForwarder forwarder = new MicForwarder(
                MicMode.AUTO,
                () -> new StreamModesResponse(200, supportedXml),
                cbs -> {
                    wsCbs[0] = cbs;
                    return ws;
                },
                joiningCapturer,
                encoder,
                permission,
                clock,
                scheduler,
                null);

        forwarder.start(true);
        scheduler.runImmediate(clock);
        wsCbs[0].onOpen(ws);
        wsCbs[0].onTextMessage(ws, "{\"type\":\"mic_demand\",\"active\":true,\"hold_hint_ms\":10000}");
        scheduler.runImmediate(clock);

        // Must complete cleanly without deadlock
        forwarder.setForegroundActive(false);
        forwarder.stop();
        assertTrue(encoder.released);
    }

    // -------------------------------------------------------------------------
    // 5. Fail-closed pinned mTLS & Proxy.NO_PROXY checks
    // -------------------------------------------------------------------------

    @Test
    public void pinnedTrustManagerAndHostnameVerifierFailClosed() throws Exception {
        X509Certificate hostCert = generateSelfSignedCert("CN=Host");
        X509Certificate rogueCert = generateSelfSignedCert("CN=Rogue");

        X509TrustManager tm = NvHTTP.createFailClosedPinnedTrustManager(hostCert);
        // Exact cert succeeds
        tm.checkServerTrusted(new X509Certificate[]{hostCert}, "RSA");

        // Mismatched or empty/null certs fail closed
        try {
            tm.checkServerTrusted(new X509Certificate[]{rogueCert}, "RSA");
            fail("Expected CertificateException for mismatched cert");
        } catch (CertificateException expected) {
        }
        try {
            tm.checkServerTrusted(new X509Certificate[0], "RSA");
            fail("Expected CertificateException for empty chain");
        } catch (CertificateException expected) {
        }

        HostnameVerifier hv = NvHTTP.createFailClosedPinnedHostnameVerifier(hostCert);
        // 127.0.0.1 loopback overlay is allowed ONLY when exact pinned cert matches
        assertTrue(hv.verify("127.0.0.1", sessionWithCert(hostCert)));
        assertFalse(hv.verify("127.0.0.1", sessionWithCert(rogueCert)));
        assertFalse(hv.verify("127.0.0.1", sessionWithCert(null)));
    }

    @Test
    public void nvHttpMicWebSocketClientUsesNoProxyAndRefusesMissingServerCert() throws Exception {
        X509Certificate clientCert = generateSelfSignedCert("CN=Client");
        KeyPair kp = generateKeyPair();
        LimelightCryptoProvider crypto = new LimelightCryptoProvider() {
            @Override
            public X509Certificate getClientCertificate() {
                return clientCert;
            }

            @Override
            public PrivateKey getClientPrivateKey() {
                return kp.getPrivate();
            }

            @Override
            public byte[] getPemEncodedClientCertificate() {
                return new byte[0];
            }

            @Override
            public String encodeBase64String(byte[] data) {
                return "";
            }
        };

        NvHTTP missingCertHttp = new NvHTTP(
                new ComputerDetails.AddressTuple("127.0.0.1", 47989),
                47984, "0123456789ABCDEF", null, crypto);
        try {
            missingCertHttp.createPinnedMicWebSocketClient();
            fail("Expected IOException when pinned serverCert is null");
        } catch (IOException expected) {
        }

        X509Certificate serverCert = generateSelfSignedCert("CN=Server");
        NvHTTP pinnedHttp = new NvHTTP(
                new ComputerDetails.AddressTuple("127.0.0.1", 47989),
                47984, "0123456789ABCDEF", serverCert, crypto);
        OkHttpClient client = pinnedHttp.createPinnedMicWebSocketClient();
        assertEquals(Proxy.NO_PROXY, client.proxy());
        assertEquals("https://127.0.0.1:47984/sidelantern/v1/mic",
                pinnedHttp.getMicWebSocketUrl().toString());
    }

    // -------------------------------------------------------------------------
    // Test helpers
    // -------------------------------------------------------------------------

    private static KeyPair generateKeyPair() throws Exception {
        KeyPairGenerator kpg = KeyPairGenerator.getInstance("RSA");
        kpg.initialize(2048);
        return kpg.generateKeyPair();
    }

    private static X509Certificate generateSelfSignedCert(String dn) throws Exception {
        KeyPair kp = generateKeyPair();
        long now = System.currentTimeMillis();
        X500Name name = new X500Name(dn);
        JcaX509v3CertificateBuilder builder = new JcaX509v3CertificateBuilder(
                name, BigInteger.valueOf(now),
                new Date(now - 60000L), new Date(now + 86400000L),
                name, kp.getPublic());
        ContentSigner signer = new JcaContentSignerBuilder("SHA256withRSA")
                .setProvider(new BouncyCastleProvider())
                .build(kp.getPrivate());
        X509CertificateHolder holder = builder.build(signer);
        return new JcaX509CertificateConverter()
                .setProvider(new BouncyCastleProvider())
                .getCertificate(holder);
    }

    private static SSLSession sessionWithCert(final X509Certificate cert) {
        return new SSLSession() {
            @Override
            public Certificate[] getPeerCertificates() {
                return cert != null ? new Certificate[]{cert} : new Certificate[0];
            }

            @Override public byte[] getId() { return new byte[0]; }
            @Override public SSLSessionContext getSessionContext() { return null; }
            @Override public long getCreationTime() { return 0; }
            @Override public long getLastAccessedTime() { return 0; }
            @Override public void invalidate() {}
            @Override public boolean isValid() { return true; }
            @Override public void putValue(String s, Object o) {}
            @Override public Object getValue(String s) { return null; }
            @Override public void removeValue(String s) {}
            @Override public String[] getValueNames() { return new String[0]; }
            @Override public Certificate[] getLocalCertificates() { return new Certificate[0]; }
            @Override public javax.security.cert.X509Certificate[] getPeerCertificateChain() { return null; }
            @Override public Principal getPeerPrincipal() { return null; }
            @Override public Principal getLocalPrincipal() { return null; }
            @Override public String getCipherSuite() { return ""; }
            @Override public String getProtocol() { return "TLSv1.3"; }
            @Override public String getPeerHost() { return "127.0.0.1"; }
            @Override public int getPeerPort() { return 47984; }
            @Override public int getPacketBufferSize() { return 0; }
            @Override public int getApplicationBufferSize() { return 0; }
        };
    }

    private static final class FakeClock implements MicForwarder.Clock {
        long now;

        FakeClock(long initialMs) {
            this.now = initialMs;
        }

        void advance(long deltaMs) {
            this.now += deltaMs;
        }

        @Override
        public long nowMs() {
            return now;
        }
    }

    private static final class ScheduledItem {
        final long runAtMs;
        final Runnable task;
        boolean cancelled;

        ScheduledItem(long runAtMs, Runnable task) {
            this.runAtMs = runAtMs;
            this.task = task;
        }
    }

    private static final class FakeScheduler implements MicForwarder.TaskScheduler {
        final Queue<Runnable> immediate = new ArrayDeque<>();
        final List<ScheduledItem> scheduled = new ArrayList<>();
        long clockRef = 0L;

        @Override
        public void execute(Runnable task) {
            if (task != null) {
                immediate.add(task);
            }
        }

        @Override
        public Cancellable schedule(long delayMs, Runnable task) {
            ScheduledItem item = new ScheduledItem(clockRef + Math.max(0L, delayMs), task);
            scheduled.add(item);
            return () -> item.cancelled = true;
        }

        @Override
        public void shutdown() {
            immediate.clear();
            scheduled.clear();
        }

        void runImmediate(FakeClock clock) {
            clockRef = clock.nowMs();
            while (!immediate.isEmpty()) {
                immediate.poll().run();
            }
        }

        void runDueTasks(FakeClock clock) {
            clockRef = clock.nowMs();
            boolean progressed = true;
            while (progressed) {
                progressed = false;
                runImmediate(clock);
                List<ScheduledItem> due = new ArrayList<>();
                for (ScheduledItem item : scheduled) {
                    if (!item.cancelled && item.runAtMs <= clockRef) {
                        due.add(item);
                    }
                }
                if (!due.isEmpty()) {
                    scheduled.removeAll(due);
                    for (ScheduledItem item : due) {
                        if (!item.cancelled) {
                            item.task.run();
                            progressed = true;
                        }
                    }
                }
                runImmediate(clock);
            }
        }

        void drainAll(FakeClock clock) {
            runImmediate(clock);
            for (int guard = 0; guard < 10 && !scheduled.isEmpty(); guard++) {
                long nextTime = Long.MAX_VALUE;
                for (ScheduledItem item : scheduled) {
                    if (!item.cancelled && item.runAtMs < nextTime) {
                        nextTime = item.runAtMs;
                    }
                }
                if (nextTime == Long.MAX_VALUE) {
                    break;
                }
                if (nextTime > clock.nowMs()) {
                    clock.now = nextTime;
                }
                runDueTasks(clock);
            }
        }
    }

    private static final class FakeCapturer implements MicForwarder.AudioCapturer {
        boolean running = false;
        boolean startSuccess = true;
        int startCalls = 0;
        MicForwarder.FrameCallback callback;

        @Override
        public boolean start(MicForwarder.FrameCallback callback) {
            startCalls++;
            if (!startSuccess) {
                return false;
            }
            this.callback = callback;
            this.running = true;
            return true;
        }

        @Override
        public void stop() {
            this.running = false;
        }
    }

    private static final class FakeEncoder implements MicForwarder.OpusEncoder {
        boolean initialized = false;
        boolean released = false;

        @Override
        public boolean init() {
            initialized = true;
            return true;
        }

        @Override
        public int encode(short[] pcm, int pcmOffset, int frameSamples, byte[] outBuffer) {
            outBuffer[0] = 0x01;
            outBuffer[1] = 0x02;
            outBuffer[2] = 0x03;
            outBuffer[3] = 0x04;
            return 4;
        }

        @Override
        public void reset() {
        }

        @Override
        public void release() {
            released = true;
        }
    }

    private static final class FakePermission implements MicForwarder.PermissionRequester {
        boolean granted;
        int requestCount = 0;

        FakePermission(boolean granted) {
            this.granted = granted;
        }

        @Override
        public boolean hasRecordAudioPermission() {
            return granted;
        }

        @Override
        public void requestRecordAudioPermission() {
            requestCount++;
        }
    }

    private static final class FakeWebSocketHandle implements MicForwarder.WebSocketHandle {
        final List<String> sentTexts = new ArrayList<>();
        final List<byte[]> sentBinaries = new ArrayList<>();
        boolean closed = false;
        boolean cancelled = false;

        @Override
        public boolean sendText(String text) {
            sentTexts.add(text);
            return true;
        }

        @Override
        public boolean sendBinary(byte[] bytes) {
            sentBinaries.add(bytes);
            return true;
        }

        @Override
        public long queueSizeBytes() {
            return 0;
        }

        @Override
        public void close(int code, String reason) {
            closed = true;
        }

        @Override
        public void cancel() {
            cancelled = true;
        }
    }
}
