package com.limelight;

import com.limelight.nvstream.ManualVideoController;
import com.limelight.nvstream.http.ManualVideoSettings;
import com.limelight.nvstream.http.NvHTTP;

import org.junit.Test;

import java.util.ArrayList;
import java.util.List;

import okhttp3.HttpUrl;
import okhttp3.Request;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertNotNull;
import static org.junit.Assert.assertNull;
import static org.junit.Assert.assertTrue;

public class ManualVideoTest {

    @Test
    public void settingsBoundsValidation() {
        assertTrue(new ManualVideoSettings(1920, 1080, 60, 20000).isValid());
        assertTrue(new ManualVideoSettings(7680, 4320, 240, 250000).isValid());
        assertFalse(new ManualVideoSettings(1921, 1080, 60, 20000).isValid()); // odd width
        assertFalse(new ManualVideoSettings(62, 1080, 60, 20000).isValid()); // too small
        assertFalse(new ManualVideoSettings(7680, 7680, 60, 20000).isValid()); // > 8K pixels
        assertFalse(new ManualVideoSettings(1920, 1080, 0, 20000).isValid());
        assertFalse(new ManualVideoSettings(1920, 1080, 241, 20000).isValid());
        assertFalse(new ManualVideoSettings(1920, 1080, 60, 499).isValid());
        assertFalse(new ManualVideoSettings(1920, 1080, 60, 250001).isValid());
    }

    @Test
    public void bitrateBudgetLearnsFecOverheadAndConvertsAccurately() {
        // 80 Mbps budget with 20% FEC, stereo 96 kbps/ch = 192 kbps audio, 500 kbps transport:
        // video = int(80000 / (100/80)) = 64000; -192 = 63808; -500 = 63308
        ManualVideoSettings.BitrateBudget budget =
                ManualVideoSettings.BitrateBudget.create(80000, 63308, 2);
        assertNotNull(budget);
        assertEquals(63308, budget.encoderBitrateForBudget(80000));
        // 40 Mbps budget should scale with the same FEC/audio overhead:
        // 40000 * 0.8 = 32000; -192 = 31808; -500 = 31308
        assertEquals(31308, budget.encoderBitrateForBudget(40000));
        // Valid lowest slider step (500 kbps) clamps to valid encoder minimum (500 kbps)
        assertEquals(500, budget.encoderBitrateForBudget(500));
        // Out of range returns 0
        assertEquals(0, budget.encoderBitrateForBudget(499));
        assertEquals(0, budget.encoderBitrateForBudget(250001));
    }

    @Test
    public void bitrateBudgetCappedByHostMaxBitrateDoesNotDoubleSubtractOverhead() {
        // Host max_bitrate=10000 capped startup from 80 Mbps budget (FEC loop misses -> fallback fraction=0.125).
        // Subsequent slider changes must scale smoothly without subtracting audio+500 kbps a second time,
        // and valid low slider steps (500..3000 kbps) must clamp to the 500 kbps encoder minimum.
        ManualVideoSettings.BitrateBudget capped80 =
                ManualVideoSettings.BitrateBudget.create(80000, 10000, 2);
        assertNotNull(capped80);
        assertEquals(10000, capped80.encoderBitrateForBudget(80000));
        assertEquals(5000, capped80.encoderBitrateForBudget(40000));
        assertEquals(2500, capped80.encoderBitrateForBudget(20000));
        assertEquals(500, capped80.encoderBitrateForBudget(4000));
        assertEquals(500, capped80.encoderBitrateForBudget(3000));
        assertEquals(500, capped80.encoderBitrateForBudget(2500));
        assertEquals(500, capped80.encoderBitrateForBudget(2000));
        assertEquals(500, capped80.encoderBitrateForBudget(1500));
        assertEquals(500, capped80.encoderBitrateForBudget(1000));
        assertEquals(500, capped80.encoderBitrateForBudget(500));
        // Out-of-range budgets still return 0
        assertEquals(0, capped80.encoderBitrateForBudget(499));
        assertEquals(0, capped80.encoderBitrateForBudget(0));
        assertEquals(0, capped80.encoderBitrateForBudget(250001));

        // 5G Remote default (15 Mbps) capped by host max_bitrate=10000 (fraction=2/3)
        ManualVideoSettings.BitrateBudget capped15 =
                ManualVideoSettings.BitrateBudget.create(15000, 10000, 2);
        assertNotNull(capped15);
        assertEquals(10000, capped15.encoderBitrateForBudget(15000));
        assertEquals(8000, capped15.encoderBitrateForBudget(12000));
        assertEquals(667, capped15.encoderBitrateForBudget(1000));
        assertEquals(500, capped15.encoderBitrateForBudget(500));

        // Uncapped fallback (fraction=1.0) remains monotonic when increasing budget
        ManualVideoSettings.BitrateBudget exact =
                ManualVideoSettings.BitrateBudget.create(10000, 10000, 2);
        assertNotNull(exact);
        assertEquals(10500, exact.encoderBitrateForBudget(10500));
        assertEquals(5000, exact.encoderBitrateForBudget(5000));
        assertEquals(250000, exact.encoderBitrateForBudget(250000));
    }

    @Test
    public void nvHttpUsesExtendedTimeoutForTailscaleAndRemoteRoutes() {
        assertFalse(NvHTTP.shouldUseRemoteTimeouts("192.168.1.50", false));
        assertFalse(NvHTTP.shouldUseRemoteTimeouts("10.0.0.5", false));
        assertFalse(NvHTTP.shouldUseRemoteTimeouts("MacBook.local", false));
        assertFalse(NvHTTP.shouldUseRemoteTimeouts("127.0.0.1", false));
        assertEquals(NvHTTP.SIDELANTERN_LOCAL_TIMEOUT_SECONDS, NvHTTP.getSideLanternTimeoutSeconds(false));

        // Non-Tailscale provider loopback proxy (activeLoopbackTarget/overlay metadata) forces remote timeouts.
        assertTrue(NvHTTP.shouldUseRemoteTimeouts("127.0.0.1", true));
        assertTrue(NvHTTP.shouldUseRemoteTimeouts("127.0.0.1", false, true));
        // EasyTier-style 10.126.x overlay IP is RFC1918 but provider overlay metadata classifies remote.
        assertFalse(NvHTTP.shouldUseRemoteTimeouts("10.126.126.42", false, false));
        assertTrue(NvHTTP.shouldUseRemoteTimeouts("10.126.126.42", false, true));
        assertTrue(NvHTTP.shouldUseRemoteTimeouts("100.64.0.5", false));
        assertTrue(NvHTTP.shouldUseRemoteTimeouts("100.127.255.254", false));
        assertTrue(NvHTTP.shouldUseRemoteTimeouts("fd7a:115c:a1e0::1", false));
        assertTrue(NvHTTP.shouldUseRemoteTimeouts("203.0.113.10", false));
        assertTrue(NvHTTP.shouldUseRemoteTimeouts("pc.example.com", false));
        assertEquals(NvHTTP.SIDELANTERN_REMOTE_TIMEOUT_SECONDS, NvHTTP.getSideLanternTimeoutSeconds(true));
        assertTrue(NvHTTP.SIDELANTERN_REMOTE_TIMEOUT_SECONDS >= 25);
    }

    @Test
    public void buildsExactFiveParamPostRequest() {
        HttpUrl base = HttpUrl.parse("https://192.168.1.10:47984");
        Request getReq = ManualVideoSettings.buildRequest(base, null, null);
        assertNotNull(getReq);
        assertEquals("GET", getReq.method());
        assertEquals("/sidelantern/v1/manual-video", getReq.url().encodedPath());
        assertNull(getReq.url().query());

        ManualVideoSettings s = new ManualVideoSettings(2560, 1440, 120, 45000);
        Request postReq = ManualVideoSettings.buildRequest(base, "42", s);
        assertNotNull(postReq);
        assertEquals("POST", postReq.method());
        assertEquals(5, postReq.url().querySize());
        assertEquals("42", postReq.url().queryParameter("session_id"));
        assertEquals("2560", postReq.url().queryParameter("width"));
        assertEquals("1440", postReq.url().queryParameter("height"));
        assertEquals("120", postReq.url().queryParameter("fps"));
        assertEquals("45000", postReq.url().queryParameter("bitrate_kbps"));
    }

    private static ManualVideoSettings.Response xmlResp(int http, int code, String sid,
                                                        int w, int h, int fps, int br,
                                                        String status, String reason) {
        StringBuilder sb = new StringBuilder();
        sb.append("<root version=\"1\" status_code=\"").append(code).append("\">");
        sb.append("<session_id>").append(sid).append("</session_id>");
        sb.append("<width>").append(w).append("</width>");
        sb.append("<height>").append(h).append("</height>");
        sb.append("<fps>").append(fps).append("</fps>");
        sb.append("<bitrate_kbps>").append(br).append("</bitrate_kbps>");
        sb.append("<status>").append(status).append("</status>");
        if (reason != null) {
            sb.append("<reason>").append(reason).append("</reason>");
        }
        sb.append("</root>");
        return new ManualVideoSettings.Response(http, sb.toString());
    }

    @Test
    public void controllerFullLifecycleCoalescingAndPolling() {
        final List<ManualVideoSettings.Response> scripted = new ArrayList<>();
        final List<String> calls = new ArrayList<>();
        final List<Runnable> scheduled = new ArrayList<>();
        final long[] now = new long[]{1000L};

        ManualVideoController ctrl = new ManualVideoController(
                (sid, settings, cb) -> {
                    calls.add(settings == null ? "GET" : "POST:" + settings.width + "x" + settings.height + "@" + settings.frameRate);
                    cb.onResponse(scripted.remove(0));
                },
                (delayMs, op) -> {
                    now[0] += delayMs;
                    scheduled.add(op);
                },
                () -> now[0]
        );

        // 1. Initial GET -> idle
        scripted.add(xmlResp(200, 200, "7", 1920, 1080, 60, 15000, "idle", null));
        ctrl.refreshWithBitrateBudget(20000, 2);
        assertEquals(ManualVideoController.State.READY, ctrl.getState());
        assertTrue(ctrl.isAvailable());

        // 2. Request resolution change -> GET idle -> POST 202 -> poll pending -> poll applied
        scripted.add(xmlResp(200, 200, "7", 1920, 1080, 60, 15000, "idle", null));
        scripted.add(xmlResp(202, 202, "7", 1920, 1080, 60, 15000, "pending", null));
        scripted.add(xmlResp(200, 200, "7", 1920, 1080, 60, 15000, "pending", null));
        scripted.add(xmlResp(200, 200, "7", 2560, 1440, 60, 15000, "applied", null));

        final int[] lastAppliedFields = new int[]{0};
        ctrl.setListener(c -> {
            if (c.getAppliedFields() != 0) lastAppliedFields[0] = c.getAppliedFields();
        });

        ctrl.requestSettings(new ManualVideoSettings(2560, 1440, 60, 15000), ManualVideoSettings.FIELD_RESOLUTION);
        assertEquals(ManualVideoController.State.APPLYING, ctrl.getState());
        assertEquals(1, scheduled.size());

        // First poll -> still pending
        scheduled.remove(0).run();
        assertEquals(ManualVideoController.State.APPLYING, ctrl.getState());
        assertEquals(1, scheduled.size());

        // Second poll -> applied!
        scheduled.remove(0).run();
        assertEquals(ManualVideoController.State.READY, ctrl.getState());
        assertEquals(ManualVideoSettings.FIELD_RESOLUTION, lastAppliedFields[0]);
        assertEquals(2560, ctrl.getResponse().settings.width);
    }

    @Test
    public void controllerHandlesStaleSessionAnd404UnavailableAndTimeout() {
        final List<ManualVideoSettings.Response> scripted = new ArrayList<>();
        final long[] now = new long[]{0L};
        ManualVideoController ctrl = new ManualVideoController(
                (sid, settings, cb) -> cb.onResponse(scripted.remove(0)),
                (delayMs, op) -> {
                    now[0] += delayMs;
                    op.run();
                },
                () -> now[0]
        );

        // 404 marks unavailable
        scripted.add(new ManualVideoSettings.Response(404, ""));
        ctrl.refresh();
        assertEquals(ManualVideoController.State.UNAVAILABLE, ctrl.getState());
        assertEquals("unavailable", ctrl.getErrorReason());

        // Stale session id change marks unavailable
        ManualVideoController ctrl2 = new ManualVideoController(
                (sid, settings, cb) -> cb.onResponse(scripted.remove(0)),
                (delayMs, op) -> {
                    now[0] += delayMs;
                    op.run();
                },
                () -> now[0]
        );
        scripted.add(xmlResp(200, 200, "10", 1920, 1080, 60, 15000, "idle", null));
        ctrl2.refresh();
        assertTrue(ctrl2.isAvailable());

        scripted.add(xmlResp(200, 200, "11", 1920, 1080, 60, 15000, "idle", null));
        ctrl2.requestSettings(new ManualVideoSettings(1920, 1080, 120, 15000), ManualVideoSettings.FIELD_FRAMERATE);
        assertEquals(ManualVideoController.State.UNAVAILABLE, ctrl2.getState());
        assertEquals("stale_session", ctrl2.getErrorReason());
        assertFalse(ctrl2.canRetryRefresh());
        assertFalse(ctrl.canRetryRefresh());
    }

    @Test
    public void controllerSupportsRemoteDeadlineAndRecoversFromTransientFailures() {
        final List<ManualVideoSettings.Response> scripted = new ArrayList<>();
        final List<Runnable> scheduled = new ArrayList<>();
        final long[] now = new long[]{0L};

        ManualVideoController ctrl = new ManualVideoController(
                (sid, settings, cb) -> {
                    if (settings != null) {
                        // Simulate slow 16s POST over 5G/DERP
                        now[0] += 16_000L;
                    }
                    cb.onResponse(scripted.remove(0));
                },
                (delayMs, op) -> {
                    now[0] += delayMs;
                    scheduled.add(op);
                },
                () -> now[0],
                ManualVideoController.REMOTE_DEADLINE_MS
        );

        // Initial GET fails transiently (network timeout -> 0/null)
        scripted.add(new ManualVideoSettings.Response(0, null));
        ctrl.refreshWithBitrateBudget(15000, 2);
        assertEquals(ManualVideoController.State.FAILED, ctrl.getState());
        assertFalse(ctrl.isAvailable());
        assertTrue(ctrl.canRetryRefresh());

        // Retry on sidebar reopen succeeds and still learns BitrateBudget
        scripted.add(xmlResp(200, 200, "21", 1920, 1080, 60, 10000, "idle", null));
        ctrl.refresh();
        assertEquals(ManualVideoController.State.READY, ctrl.getState());
        assertTrue(ctrl.isAvailable());
        assertFalse(ctrl.canRetryRefresh());

        // Slow 16s POST succeeds under 30s remote deadline and completes confirmation poll
        scripted.add(xmlResp(200, 200, "21", 1920, 1080, 60, 10000, "idle", null));
        scripted.add(xmlResp(202, 202, "21", 1920, 1080, 60, 10000, "pending", null));
        scripted.add(xmlResp(200, 200, "21", 1920, 1080, 60, 8000, "applied", null));

        ctrl.requestSettings(ctrl.getResponse().settings, ManualVideoSettings.FIELD_BITRATE, 12000);
        assertEquals(ManualVideoController.State.APPLYING, ctrl.getState());
        assertEquals(1, scheduled.size());
        scheduled.remove(0).run();
        assertEquals(ManualVideoController.State.READY, ctrl.getState());
        assertEquals(8000, ctrl.getResponse().settings.bitrate);
    }
}
