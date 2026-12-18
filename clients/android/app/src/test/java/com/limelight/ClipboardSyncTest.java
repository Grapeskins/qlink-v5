package com.limelight;

import com.limelight.nvstream.ClipboardSyncManager;
import com.limelight.nvstream.http.ClipboardProtocol;

import org.json.JSONObject;
import org.junit.Before;
import org.junit.Test;

import java.nio.charset.StandardCharsets;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Queue;

import okhttp3.HttpUrl;
import okhttp3.Request;
import okio.Buffer;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertNotNull;
import static org.junit.Assert.assertNull;
import static org.junit.Assert.assertTrue;

public class ClipboardSyncTest {

    @Before
    public void setUp() {
        LimeLog.clearRecentLogs();
    }

    // --- Protocol, JSON, SHA-256 & payload limit tests ---

    @Test
    public void sha256HexMatchesKnownVectorsAndUtf8() {
        assertEquals(
                "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
                ClipboardProtocol.sha256Hex("hello"));
        assertEquals(
                "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
                ClipboardProtocol.sha256Hex(""));
        assertEquals("", ClipboardProtocol.sha256Hex((String) null));
        String utf8 = "你好 SideLantern 🚀";
        assertEquals(
                ClipboardProtocol.sha256Hex(utf8.getBytes(StandardCharsets.UTF_8)),
                ClipboardProtocol.sha256Hex(utf8));
        assertEquals(64, ClipboardProtocol.sha256Hex(utf8).length());
    }

    @Test
    public void utf8OneMiBLimitAndNulValidation() {
        assertFalse(ClipboardProtocol.isValidTextPayload(null));
        assertFalse(ClipboardProtocol.isValidTextPayload(""));
        assertFalse(ClipboardProtocol.isValidTextPayload("abc\0def"));

        char[] exactAscii = new char[ClipboardProtocol.MAX_TEXT_BYTES];
        Arrays.fill(exactAscii, 'a');
        String exactOneMiB = new String(exactAscii);
        assertEquals(ClipboardProtocol.MAX_TEXT_BYTES, ClipboardProtocol.utf8ByteLength(exactOneMiB));
        assertTrue(ClipboardProtocol.isValidTextPayload(exactOneMiB));
        assertNotNull(ClipboardProtocol.encodePutBody(exactOneMiB));

        String overOneMiB = exactOneMiB + "b";
        assertEquals(ClipboardProtocol.MAX_TEXT_BYTES + 1, ClipboardProtocol.utf8ByteLength(overOneMiB));
        assertFalse(ClipboardProtocol.isValidTextPayload(overOneMiB));
        assertNull(ClipboardProtocol.encodePutBody(overOneMiB));

        // 3-byte UTF-8 character ('中'): 349,526 chars = 1,048,578 bytes > 1 MiB even though length < 1 MiB
        char[] cjkOver = new char[349526];
        Arrays.fill(cjkOver, '中');
        String cjkOverStr = new String(cjkOver);
        assertTrue(cjkOverStr.length() < ClipboardProtocol.MAX_TEXT_BYTES);
        assertTrue(ClipboardProtocol.utf8ByteLength(cjkOverStr) > ClipboardProtocol.MAX_TEXT_BYTES);
        assertFalse(ClipboardProtocol.isValidTextPayload(cjkOverStr));
        assertNull(ClipboardProtocol.encodePutBody(cjkOverStr));
    }

    @Test
    public void jsonEncodeAndResponseDecode() throws Exception {
        byte[] encoded = ClipboardProtocol.encodePutBody("Line 1\n\"quoted\" & 你好");
        assertNotNull(encoded);
        JSONObject decoded = new JSONObject(new String(encoded, StandardCharsets.UTF_8));
        assertEquals("Line 1\n\"quoted\" & 你好", decoded.getString("text"));

        String get200Json = "{"
                + "\"version\":1,"
                + "\"enabled\":true,"
                + "\"revision\":42,"
                + "\"has_text\":true,"
                + "\"mime\":\"text/plain; charset=utf-8\","
                + "\"hash\":\"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824\","
                + "\"text\":\"hello\""
                + "}";
        ClipboardProtocol.ClipboardResponse getResp = ClipboardProtocol.ClipboardResponse.parse(200, get200Json);
        assertTrue(getResp.isSuccess());
        assertEquals(200, getResp.statusCode);
        assertEquals(42L, getResp.revision);
        assertTrue(getResp.hasText);
        assertTrue(getResp.enabled);
        assertEquals("2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824", getResp.hash);
        assertEquals("hello", getResp.text);
        assertNull(getResp.errorCode);
        assertFalse("toString must never include clipboard text", getResp.toString().contains("hello"));

        String metaOnlyJson = "{\"version\":1,\"enabled\":true,\"revision\":19,\"has_text\":true,\"hash\":\"abcd\"}";
        ClipboardProtocol.ClipboardResponse metaResp = ClipboardProtocol.ClipboardResponse.parse(200, metaOnlyJson);
        assertEquals(19L, metaResp.revision);
        assertTrue(metaResp.hasText);
        assertEquals("abcd", metaResp.hash);
        assertNull(metaResp.text);

        String put200Json = "{\"version\":1,\"enabled\":true,\"revision\":43,\"hash\":\"abcd\",\"applied\":true}";
        ClipboardProtocol.ClipboardResponse putResp = ClipboardProtocol.ClipboardResponse.parse(200, put200Json);
        assertTrue(putResp.isSuccess());
        assertEquals(43L, putResp.revision);
        assertTrue(putResp.applied);
        assertTrue(putResp.enabled);

        ClipboardProtocol.ClipboardResponse notMod = ClipboardProtocol.ClipboardResponse.parse(304, "", "42");
        assertTrue(notMod.isNotModified());
        assertEquals(42L, notMod.revision);
        assertTrue(notMod.enabled);

        ClipboardProtocol.ClipboardResponse disabled = ClipboardProtocol.ClipboardResponse.parse(
                403, "{\"error\":\"clipboard_disabled\",\"enabled\":false}");
        assertTrue(disabled.isDisabled());
        assertFalse(disabled.enabled);
        assertEquals("clipboard_disabled", disabled.errorCode);

        ClipboardProtocol.ClipboardResponse conflict = ClipboardProtocol.ClipboardResponse.parse(
                409, "{\"error\":\"no_active_stream\"}");
        assertTrue(conflict.isNoActiveStream());
        assertEquals("no_active_stream", conflict.errorCode);

        ClipboardProtocol.ClipboardResponse notFound = ClipboardProtocol.ClipboardResponse.parse(404, "");
        assertTrue(notFound.isNotSupported());

        ClipboardProtocol.ClipboardResponse netErr = ClipboardProtocol.ClipboardResponse.networkError();
        assertTrue(netErr.isNetworkError());
        assertEquals(0, netErr.statusCode);
    }

    @Test
    public void requestBuildersEnforceHttpsAndParameters() throws Exception {
        HttpUrl httpsBase = HttpUrl.parse("https://192.168.1.10:47984");
        HttpUrl httpBase = HttpUrl.parse("http://192.168.1.10:47989");
        assertNotNull(httpsBase);
        assertNotNull(httpBase);

        assertNull(ClipboardProtocol.buildGetRequest(httpBase, 0, true));
        assertNull(ClipboardProtocol.buildPutRequest(httpBase, "hello"));
        assertNull(ClipboardProtocol.buildPutRequest(httpsBase, ""));

        Request primeReq = ClipboardProtocol.buildGetRequest(httpsBase, 0, true);
        assertNotNull(primeReq);
        assertEquals("GET", primeReq.method());
        assertEquals("https://192.168.1.10:47984/sidelantern/v1/clipboard?meta_only=1", primeReq.url().toString());
        assertEquals("no-store", primeReq.header("Cache-Control"));

        Request pollReq = ClipboardProtocol.buildGetRequest(httpsBase, 17, false);
        assertNotNull(pollReq);
        assertEquals("https://192.168.1.10:47984/sidelantern/v1/clipboard?since=17", pollReq.url().toString());

        Request putReq = ClipboardProtocol.buildPutRequest(httpsBase, "copied text");
        assertNotNull(putReq);
        assertEquals("PUT", putReq.method());
        assertEquals("https://192.168.1.10:47984/sidelantern/v1/clipboard", putReq.url().toString());
        assertEquals("no-store", putReq.header("Cache-Control"));
        assertNotNull(putReq.body());
        assertTrue(putReq.body().contentType().toString().startsWith("application/json"));
        Buffer buf = new Buffer();
        putReq.body().writeTo(buf);
        JSONObject sent = new JSONObject(buf.readUtf8());
        assertEquals("copied text", sent.getString("text"));

        assertEquals("android.content.extra.IS_SENSITIVE", ClipboardProtocol.EXTRA_IS_SENSITIVE);
    }

    // --- State machine tests ---

    @Test
    public void baselinePrimingDoesNotClobberLocalOrHostClipboard() {
        FakeLocalClipboard local = new FakeLocalClipboard(ClipboardSyncManager.LocalClip.ofText("preexisting-android"));
        FakeTransport transport = new FakeTransport();
        FakeScheduler scheduler = new FakeScheduler();

        String hostHash = ClipboardProtocol.sha256Hex("preexisting-host");
        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 10L, true, hostHash, null, null, false, true));

        ClipboardSyncManager mgr = new ClipboardSyncManager(local, transport, scheduler);
        mgr.start();
        scheduler.runAllImmediate();

        assertEquals(1, transport.getCalls.size());
        assertTrue("baseline prime must request meta_only=1", transport.getCalls.get(0).metaOnly);
        assertEquals(0L, transport.getCalls.get(0).sinceRevision);
        assertEquals(0, transport.putCalls.size());
        assertEquals(0, local.writes.size());
        assertEquals(10L, mgr.getLastHostRevision());
        assertEquals(ClipboardProtocol.sha256Hex("preexisting-android"), mgr.getLastLocalHash());

        // Focus gained without any new copy must NOT push preexisting local clipboard
        mgr.onWindowFocusGained();
        scheduler.runAllImmediate();
        assertEquals(0, transport.putCalls.size());
        assertEquals(ClipboardSyncManager.POLL_INTERVAL_MS, scheduler.lastScheduledDelayMs());
    }

    @Test
    public void hostToAndroidPullAppliesTextAndPreventsEchoLoop() {
        FakeLocalClipboard local = new FakeLocalClipboard(ClipboardSyncManager.LocalClip.ofText("initial"));
        FakeTransport transport = new FakeTransport();
        FakeScheduler scheduler = new FakeScheduler();

        ClipboardSyncManager mgr = new ClipboardSyncManager(local, transport, scheduler);
        // Simulate Android's OnPrimaryClipChangedListener firing synchronously on setPrimaryClip
        local.onWriteCallback = mgr::onLocalClipboardChanged;

        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 5L, false, "", null, null, false, true));

        mgr.start();
        scheduler.runAllImmediate();

        // Host copies new text at revision 6
        String hostSecretText = "host-copied-secret-payload-9911";
        String hostHash = ClipboardProtocol.sha256Hex(hostSecretText);
        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 6L, true, hostHash, hostSecretText, null, false, true));

        scheduler.fireNextScheduled();
        scheduler.runAllImmediate();

        assertEquals(2, transport.getCalls.size());
        assertEquals(5L, transport.getCalls.get(1).sinceRevision);
        assertFalse(transport.getCalls.get(1).metaOnly);

        assertEquals(1, local.writes.size());
        assertEquals(hostSecretText, local.writes.get(0));
        assertEquals(6L, mgr.getLastHostRevision());
        assertEquals(hostHash, mgr.getLastAppliedFromHostHash());
        assertEquals(hostHash, mgr.getLastLocalHash());

        // Anti-loop: local listener fired during write, and calling again must send ZERO PUTs
        mgr.onLocalClipboardChanged();
        mgr.onWindowFocusGained();
        scheduler.runAllImmediate();
        assertEquals(0, transport.putCalls.size());

        // Verify clipboard text is NEVER logged in LimeLog
        for (String logEntry : LimeLog.getRecentLogs()) {
            assertFalse("Clipboard text leaked into LimeLog", logEntry.contains(hostSecretText));
        }
    }

    @Test
    public void androidToHostPushUpdatesRevisionAndPreventsEcho() {
        FakeLocalClipboard local = new FakeLocalClipboard(ClipboardSyncManager.LocalClip.ofText("baseline"));
        FakeTransport transport = new FakeTransport();
        FakeScheduler scheduler = new FakeScheduler();

        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 20L, false, "", null, null, false, true));

        ClipboardSyncManager mgr = new ClipboardSyncManager(local, transport, scheduler);
        mgr.start();
        scheduler.runAllImmediate();

        String androidCopy = "android-copied-secret-4242";
        String androidHash = ClipboardProtocol.sha256Hex(androidCopy);
        local.currentClip = ClipboardSyncManager.LocalClip.ofText(androidCopy);
        transport.enqueuePut(new ClipboardProtocol.ClipboardResponse(
                200, 21L, false, androidHash, null, null, true, true));

        mgr.onLocalClipboardChanged();
        scheduler.runAllImmediate();

        assertEquals(1, transport.putCalls.size());
        assertEquals(androidCopy, transport.putCalls.get(0));
        assertEquals(21L, mgr.getLastHostRevision());
        assertEquals(androidHash, mgr.getLastSentHash());

        // Next poll uses since=21 (returned by PUT), and even if host returned 200 with same hash it is NOT re-written
        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 21L, true, androidHash, androidCopy, null, false, true));
        scheduler.fireNextScheduled();
        scheduler.runAllImmediate();

        assertEquals(21L, transport.getCalls.get(1).sinceRevision);
        assertEquals(0, local.writes.size());

        // Verify clipboard text is NEVER logged in LimeLog
        for (String logEntry : LimeLog.getRecentLogs()) {
            assertFalse("Clipboard text leaked into LimeLog", logEntry.contains(androidCopy));
        }
    }

    @Test
    public void sensitiveClipAndOversizedClipAreSkipped() {
        FakeLocalClipboard local = new FakeLocalClipboard(ClipboardSyncManager.LocalClip.empty());
        FakeTransport transport = new FakeTransport();
        FakeScheduler scheduler = new FakeScheduler();

        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 1L, false, "", null, null, false, true));

        ClipboardSyncManager mgr = new ClipboardSyncManager(local, transport, scheduler);
        mgr.start();
        scheduler.runAllImmediate();

        // Password manager marks clip EXTRA_IS_SENSITIVE
        local.currentClip = new ClipboardSyncManager.LocalClip("my-super-secret-password", true);
        mgr.onLocalClipboardChanged();
        mgr.onWindowFocusGained();
        scheduler.runAllImmediate();
        assertEquals(0, transport.putCalls.size());

        // Oversized > 1 MiB clip is also skipped
        char[] big = new char[ClipboardProtocol.MAX_TEXT_BYTES + 10];
        Arrays.fill(big, 'x');
        local.currentClip = ClipboardSyncManager.LocalClip.ofText(new String(big));
        mgr.onLocalClipboardChanged();
        scheduler.runAllImmediate();
        assertEquals(0, transport.putCalls.size());

        // Normal clip afterward still pushes normally
        local.currentClip = ClipboardSyncManager.LocalClip.ofText("normal-text");
        transport.enqueuePut(new ClipboardProtocol.ClipboardResponse(
                200, 2L, false, ClipboardProtocol.sha256Hex("normal-text"), null, null, true, true));
        mgr.onLocalClipboardChanged();
        scheduler.runAllImmediate();
        assertEquals(1, transport.putCalls.size());
        assertEquals("normal-text", transport.putCalls.get(0));
    }

    @Test
    public void handles304NotModified403BackoffRecovery409RetryAnd404Stop() {
        FakeLocalClipboard local = new FakeLocalClipboard(ClipboardSyncManager.LocalClip.empty());
        FakeTransport transport = new FakeTransport();
        FakeScheduler scheduler = new FakeScheduler();

        ClipboardSyncManager mgr = new ClipboardSyncManager(local, transport, scheduler);

        // 1. Prime gets 409 (no_active_stream) first → transient retry at 750ms, still priming
        transport.enqueueGet(ClipboardProtocol.ClipboardResponse.parse(409, "{\"error\":\"no_active_stream\"}"));
        mgr.start();
        scheduler.runAllImmediate();
        assertTrue(mgr.isRunning());
        assertEquals(ClipboardSyncManager.POLL_INTERVAL_MS, scheduler.lastScheduledDelayMs());

        // Retry prime succeeds with revision 10
        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 10L, false, "", null, null, false, true));
        scheduler.fireNextScheduled();
        assertTrue(transport.getCalls.get(1).metaOnly);
        assertEquals(10L, mgr.getLastHostRevision());
        assertEquals(ClipboardSyncManager.POLL_INTERVAL_MS, scheduler.lastScheduledDelayMs());

        // 2. Normal poll gets 304 Not Modified → no-op, stays at 750ms
        transport.enqueueGet(ClipboardProtocol.ClipboardResponse.parse(304, "", "10"));
        scheduler.fireNextScheduled();
        assertEquals(0, local.writes.size());
        assertEquals(ClipboardSyncManager.POLL_INTERVAL_MS, scheduler.lastScheduledDelayMs());

        // 3. Host turns toggle OFF → 403 backs off to 5000ms
        transport.enqueueGet(ClipboardProtocol.ClipboardResponse.parse(
                403, "{\"error\":\"clipboard_disabled\",\"enabled\":false}"));
        scheduler.fireNextScheduled();
        assertTrue(mgr.isHostDisabled());
        assertEquals(ClipboardSyncManager.DISABLED_BACKOFF_MS, mgr.getCurrentPollIntervalMs());
        assertEquals(ClipboardSyncManager.DISABLED_BACKOFF_MS, scheduler.lastScheduledDelayMs());

        // 4. Host re-enables → 200 recovers polling back to 750ms and applies new text
        String recoveredText = "host-re-enabled-text";
        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 11L, true, ClipboardProtocol.sha256Hex(recoveredText), recoveredText, null, false, true));
        scheduler.fireNextScheduled();
        assertFalse(mgr.isHostDisabled());
        assertEquals(ClipboardSyncManager.POLL_INTERVAL_MS, mgr.getCurrentPollIntervalMs());
        assertEquals(ClipboardSyncManager.POLL_INTERVAL_MS, scheduler.lastScheduledDelayMs());
        assertEquals(1, local.writes.size());
        assertEquals(recoveredText, local.writes.get(0));

        // 5. Transient 409 during active polling retries without stopping
        transport.enqueueGet(ClipboardProtocol.ClipboardResponse.parse(409, "{\"error\":\"no_active_stream\"}"));
        scheduler.fireNextScheduled();
        assertTrue(mgr.isRunning());
        assertEquals(ClipboardSyncManager.POLL_INTERVAL_MS, scheduler.lastScheduledDelayMs());

        // 6. 404 (legacy host / upstream Sunshine) stops cleanly and cancels further work
        transport.enqueueGet(ClipboardProtocol.ClipboardResponse.parse(404, ""));
        scheduler.fireNextScheduled();
        assertTrue(mgr.isStopped());
        assertTrue(mgr.isUnsupportedByHost());
        assertTrue(scheduler.gracefulShutdownCalled);
        assertEquals(0, scheduler.pendingScheduledCount());

        // Further calls after 404 are clean no-ops
        local.currentClip = ClipboardSyncManager.LocalClip.ofText("ignored-after-404");
        mgr.onLocalClipboardChanged();
        mgr.resume();
        scheduler.runAllImmediate();
        assertEquals(0, transport.putCalls.size());
        assertTrue(mgr.isStopped());
    }

    @Test
    public void pauseResumeFocusPushAndStopLifecycle() {
        FakeLocalClipboard local = new FakeLocalClipboard(ClipboardSyncManager.LocalClip.ofText("start"));
        FakeTransport transport = new FakeTransport();
        FakeScheduler scheduler = new FakeScheduler();

        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 3L, false, "", null, null, false, true));

        ClipboardSyncManager mgr = new ClipboardSyncManager(local, transport, scheduler);
        mgr.start();
        scheduler.runAllImmediate();
        assertEquals(1, scheduler.pendingScheduledCount());

        // User leaves Game activity to copy text in another app
        mgr.pause();
        assertTrue(mgr.isPaused());
        assertEquals(0, scheduler.pendingScheduledCount());

        // Clipboard changes while paused; must not push while paused
        local.currentClip = ClipboardSyncManager.LocalClip.ofText("copied-in-browser");
        mgr.onLocalClipboardChanged();
        scheduler.runAllImmediate();
        assertEquals(0, transport.putCalls.size());

        // User returns to Game: onResume() then onWindowFocusChanged(true)
        transport.enqueuePut(new ClipboardProtocol.ClipboardResponse(
                200, 4L, false, ClipboardProtocol.sha256Hex("copied-in-browser"), null, null, true, true));
        mgr.resume();
        assertTrue(mgr.isRunning());
        assertEquals(1, scheduler.pendingScheduledCount());

        mgr.onWindowFocusGained();
        scheduler.runAllImmediate();
        assertEquals(1, transport.putCalls.size());
        assertEquals("copied-in-browser", transport.putCalls.get(0));
        assertEquals(4L, mgr.getLastHostRevision());

        // Stop cleans up scheduler and cancels in-flight HTTP
        mgr.stop();
        assertTrue(mgr.isStopped());
        assertEquals(0, scheduler.pendingScheduledCount());
        assertTrue(transport.cancelAllCalled);
        assertTrue(scheduler.shutdownCalled);
    }

    @Test
    public void unfocusedNullAndSecurityExceptionAreHandledGracefully() {
        ClipboardSyncManager.LocalClipboard throwingLocal = new ClipboardSyncManager.LocalClipboard() {
            @Override
            public ClipboardSyncManager.LocalClip readPrimaryClip() {
                throw new SecurityException("Android 10 clipboard access denied without window focus");
            }

            @Override
            public boolean writePrimaryClip(String text) {
                return true;
            }
        };
        FakeTransport transport = new FakeTransport();
        FakeScheduler scheduler = new FakeScheduler();
        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 1L, false, "", null, null, false, true));

        ClipboardSyncManager mgr = new ClipboardSyncManager(throwingLocal, transport, scheduler);
        mgr.start();
        scheduler.runAllImmediate();
        mgr.onLocalClipboardChanged();
        mgr.onWindowFocusGained();
        scheduler.runAllImmediate();

        assertTrue(mgr.isRunning());
        assertEquals(0, transport.putCalls.size());
        mgr.stop();
    }

    @Test
    public void inFlightGetDoesNotClobberLocalPushOrFreshLocalChange() {
        FakeLocalClipboard local = new FakeLocalClipboard(ClipboardSyncManager.LocalClip.ofText("initial"));
        FakeTransport transport = new FakeTransport();
        FakeScheduler scheduler = new FakeScheduler();

        ClipboardSyncManager mgr = new ClipboardSyncManager(local, transport, scheduler);
        local.onWriteCallback = mgr::onLocalClipboardChanged;

        // Baseline prime at revision 10
        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 10L, false, "", null, null, false, true));
        mgr.start();
        scheduler.runAllImmediate();
        assertEquals(10L, mgr.getLastHostRevision());

        // 1. Local clipboard changes & starts push WHILE GET is in flight -> GET must not clobber local clipboard
        transport.onGetHook = () -> {
            local.currentClip = ClipboardSyncManager.LocalClip.ofText("local-fresh");
            mgr.onLocalClipboardChanged();
        };
        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 11L, true, ClipboardProtocol.sha256Hex("stale-host"), "stale-host", null, false, true));
        transport.enqueuePut(new ClipboardProtocol.ClipboardResponse(
                200, 12L, false, ClipboardProtocol.sha256Hex("local-fresh"), null, null, true, true));

        scheduler.fireNextScheduled();
        transport.onGetHook = null;
        assertEquals("Stale GET must not overwrite local clipboard while push is in flight",
                0, local.writes.size());
        assertEquals("Skipped stale GET must not advance lastHostRevision",
                10L, mgr.getLastHostRevision());

        // Drain queued push -> advances lastHostRevision to 12
        scheduler.runAllImmediate();
        assertEquals(1, transport.putCalls.size());
        assertEquals("local-fresh", transport.putCalls.get(0));
        assertEquals(12L, mgr.getLastHostRevision());

        // 2. Local clipboard changes during GET WITHOUT listener firing yet -> fresh read differs from pre-fetch
        transport.onGetHook = () -> {
            local.currentClip = ClipboardSyncManager.LocalClip.ofText("unnotified-local-edit");
        };
        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 13L, true, ClipboardProtocol.sha256Hex("stale-host-2"), "stale-host-2", null, false, true));
        scheduler.fireNextScheduled();
        transport.onGetHook = null;
        assertEquals("GET must skip write when fresh focused read differs from pre-fetch hash",
                0, local.writes.size());
        assertEquals(12L, mgr.getLastHostRevision());

        // Restore local clip so pre/post match
        local.currentClip = ClipboardSyncManager.LocalClip.ofText("local-fresh");

        // 3. Out-of-order GET with revision < lastHostRevision -> ignored, never regresses revision
        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 9L, true, ClipboardProtocol.sha256Hex("older-rev"), "older-rev", null, false, true));
        scheduler.fireNextScheduled();
        assertEquals(0, local.writes.size());
        assertEquals(12L, mgr.getLastHostRevision());

        // 4. Echo with bogus/uppercase server hash -> local SHA-256 of response.text still prevents echo
        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 13L, true, "BOGUS_SERVER_HASH", "local-fresh", null, false, true));
        scheduler.fireNextScheduled();
        assertEquals(0, local.writes.size());
        assertEquals(13L, mgr.getLastHostRevision());

        // 5. Failed writePrimaryClip must NOT advance lastHostRevision; retry succeeds & stores local SHA-256
        local.writeShouldSucceed = false;
        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 14L, true, "WRONG_UPPERCASE_HASH", "host-retry-text", null, false, true));
        scheduler.fireNextScheduled();
        assertEquals("lastHostRevision must not advance when writePrimaryClip fails",
                13L, mgr.getLastHostRevision());
        assertEquals(0, local.writes.size());

        local.writeShouldSucceed = true;
        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 14L, true, "WRONG_UPPERCASE_HASH", "host-retry-text", null, false, true));
        scheduler.fireNextScheduled();
        assertEquals(1, local.writes.size());
        assertEquals("host-retry-text", local.writes.get(0));
        assertEquals(14L, mgr.getLastHostRevision());
        assertEquals(ClipboardProtocol.sha256Hex("host-retry-text"), mgr.getLastAppliedFromHostHash());
    }

    @Test
    public void recopyABASequenceWorksInBothDirectionsAndAfterClear() {
        FakeLocalClipboard local = new FakeLocalClipboard(ClipboardSyncManager.LocalClip.ofText("init"));
        FakeTransport transport = new FakeTransport();
        FakeScheduler scheduler = new FakeScheduler();

        ClipboardSyncManager mgr = new ClipboardSyncManager(local, transport, scheduler);
        local.onWriteCallback = mgr::onLocalClipboardChanged;

        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 10L, false, "", null, null, false, true));
        mgr.start();
        scheduler.runAllImmediate();

        // Direction 1: Android sends A -> Host copies B -> Android copies A again
        local.currentClip = ClipboardSyncManager.LocalClip.ofText("A");
        transport.enqueuePut(new ClipboardProtocol.ClipboardResponse(
                200, 11L, false, ClipboardProtocol.sha256Hex("A"), null, null, true, true));
        mgr.onLocalClipboardChanged();
        scheduler.runAllImmediate();
        assertEquals(1, transport.putCalls.size());
        assertEquals("A", transport.putCalls.get(0));
        assertEquals(ClipboardProtocol.sha256Hex("A"), mgr.getLastSentHash());

        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 12L, true, ClipboardProtocol.sha256Hex("B"), "B", null, false, true));
        scheduler.fireNextScheduled();
        assertEquals(1, local.writes.size());
        assertEquals("B", local.writes.get(0));
        assertEquals("Applying different host text must clear stale lastSentHash", "", mgr.getLastSentHash());

        local.currentClip = ClipboardSyncManager.LocalClip.ofText("A");
        transport.enqueuePut(new ClipboardProtocol.ClipboardResponse(
                200, 13L, false, ClipboardProtocol.sha256Hex("A"), null, null, true, true));
        mgr.onLocalClipboardChanged();
        scheduler.runAllImmediate();
        assertEquals(2, transport.putCalls.size());
        assertEquals("A", transport.putCalls.get(1));

        // Direction 2: Host copies X -> Android copies Y -> Host copies X again
        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 14L, true, ClipboardProtocol.sha256Hex("X"), "X", null, false, true));
        scheduler.fireNextScheduled();
        assertEquals(2, local.writes.size());
        assertEquals("X", local.writes.get(1));
        assertEquals(ClipboardProtocol.sha256Hex("X"), mgr.getLastAppliedFromHostHash());

        local.currentClip = ClipboardSyncManager.LocalClip.ofText("Y");
        transport.enqueuePut(new ClipboardProtocol.ClipboardResponse(
                200, 15L, false, ClipboardProtocol.sha256Hex("Y"), null, null, true, true));
        mgr.onLocalClipboardChanged();
        scheduler.runAllImmediate();
        assertEquals(3, transport.putCalls.size());
        assertEquals("Y", transport.putCalls.get(2));
        assertEquals("Local transition must clear stale lastAppliedFromHostHash",
                "", mgr.getLastAppliedFromHostHash());

        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 16L, true, ClipboardProtocol.sha256Hex("X"), "X", null, false, true));
        scheduler.fireNextScheduled();
        assertEquals(3, local.writes.size());
        assertEquals("X", local.writes.get(2));

        // Direction 3: Android sends M -> Host copies N -> Host copies M again
        local.currentClip = ClipboardSyncManager.LocalClip.ofText("M");
        transport.enqueuePut(new ClipboardProtocol.ClipboardResponse(
                200, 17L, false, ClipboardProtocol.sha256Hex("M"), null, null, true, true));
        mgr.onLocalClipboardChanged();
        scheduler.runAllImmediate();
        assertEquals(4, transport.putCalls.size());
        assertEquals("M", transport.putCalls.get(3));

        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 18L, true, ClipboardProtocol.sha256Hex("N"), "N", null, false, true));
        scheduler.fireNextScheduled();
        assertEquals(4, local.writes.size());
        assertEquals("N", local.writes.get(3));

        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 19L, true, ClipboardProtocol.sha256Hex("M"), "M", null, false, true));
        scheduler.fireNextScheduled();
        assertEquals(5, local.writes.size());
        assertEquals("M", local.writes.get(4));

        // Direction 4: Local clipboard clears after host pull -> re-copying same text pushes again
        local.currentClip = ClipboardSyncManager.LocalClip.empty();
        mgr.onLocalClipboardChanged();
        assertEquals("", mgr.getLastAppliedFromHostHash());
        assertEquals("", mgr.getLastLocalHash());

        local.currentClip = ClipboardSyncManager.LocalClip.ofText("M");
        transport.enqueuePut(new ClipboardProtocol.ClipboardResponse(
                200, 20L, false, ClipboardProtocol.sha256Hex("M"), null, null, true, true));
        mgr.onLocalClipboardChanged();
        scheduler.runAllImmediate();
        assertEquals(5, transport.putCalls.size());
        assertEquals("M", transport.putCalls.get(4));
    }

    @Test
    public void unfocusedStartPreservesConnectTimeBaselineUntilFirstFocus() {
        // Case A: start() runs while unfocused -> LocalClip.unreadable()
        FakeLocalClipboard local = new FakeLocalClipboard(ClipboardSyncManager.LocalClip.unreadable());
        FakeTransport transport = new FakeTransport();
        FakeScheduler scheduler = new FakeScheduler();

        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 10L, true, ClipboardProtocol.sha256Hex("host-initial"), null, null, false, true));

        ClipboardSyncManager mgr = new ClipboardSyncManager(local, transport, scheduler);
        mgr.start();
        scheduler.runAllImmediate();
        assertFalse("Unfocused start must leave localBaselinePrimed false", mgr.isLocalBaselinePrimed());
        assertEquals(0, transport.putCalls.size());

        // Still unfocused on early callback -> remains unprimed, zero PUTs
        mgr.onWindowFocusGained();
        scheduler.runAllImmediate();
        assertFalse(mgr.isLocalBaselinePrimed());
        assertEquals(0, transport.putCalls.size());

        // Activity gains focus for the first time with pre-existing clipboard text -> snapshot only, NO PUT!
        local.currentClip = ClipboardSyncManager.LocalClip.ofText("preexisting-before-connect");
        mgr.onWindowFocusGained();
        scheduler.runAllImmediate();
        assertTrue("First focused read must prime localBaselinePrimed", mgr.isLocalBaselinePrimed());
        assertEquals(ClipboardProtocol.sha256Hex("preexisting-before-connect"), mgr.getLastLocalHash());
        assertEquals("First focus after unfocused start must NOT push pre-existing clipboard text",
                0, transport.putCalls.size());

        // Subsequent new copy pushes normally
        local.currentClip = ClipboardSyncManager.LocalClip.ofText("copied-after-focus");
        transport.enqueuePut(new ClipboardProtocol.ClipboardResponse(
                200, 11L, false, ClipboardProtocol.sha256Hex("copied-after-focus"), null, null, true, true));
        mgr.onLocalClipboardChanged();
        scheduler.runAllImmediate();
        assertEquals(1, transport.putCalls.size());
        assertEquals("copied-after-focus", transport.putCalls.get(0));

        // Case B: start() while focused with EMPTY clipboard DOES count as primed
        FakeLocalClipboard emptyLocal = new FakeLocalClipboard(ClipboardSyncManager.LocalClip.empty());
        FakeTransport transport2 = new FakeTransport();
        FakeScheduler scheduler2 = new FakeScheduler();
        transport2.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 1L, false, "", null, null, false, true));

        ClipboardSyncManager mgr2 = new ClipboardSyncManager(emptyLocal, transport2, scheduler2);
        mgr2.start();
        scheduler2.runAllImmediate();
        assertTrue("Empty clipboard when focused must count as localBaselinePrimed", mgr2.isLocalBaselinePrimed());

        emptyLocal.currentClip = ClipboardSyncManager.LocalClip.ofText("first-copy-from-empty");
        transport2.enqueuePut(new ClipboardProtocol.ClipboardResponse(
                200, 2L, false, ClipboardProtocol.sha256Hex("first-copy-from-empty"), null, null, true, true));
        mgr2.onLocalClipboardChanged();
        scheduler2.runAllImmediate();
        assertEquals(1, transport2.putCalls.size());
        assertEquals("first-copy-from-empty", transport2.putCalls.get(0));
    }

    @Test
    public void malformed200JsonIsNotSuccessAndDoesNotResetLastHostRevision() {
        ClipboardProtocol.ClipboardResponse badJson = ClipboardProtocol.ClipboardResponse.parse(200, "{not-valid-json");
        assertEquals(200, badJson.statusCode);
        assertEquals("invalid_response", badJson.errorCode);
        assertFalse("Malformed 200 JSON must not be treated as success", badJson.isSuccess());

        assertFalse(ClipboardProtocol.ClipboardResponse.parse(200, "").isSuccess());
        assertFalse(ClipboardProtocol.ClipboardResponse.parse(200, "{}").isSuccess());
        assertFalse(ClipboardProtocol.ClipboardResponse.parse(200, "{\"revision\":\"oops\"}").isSuccess());
        assertFalse(ClipboardProtocol.ClipboardResponse.parse(
                200, "{\"version\":1,\"revision\":5,\"error\":\"internal_error\"}").isSuccess());

        // Verify state machine preserves lastHostRevision (never resets to 0) on malformed 200 JSON
        FakeLocalClipboard local = new FakeLocalClipboard(ClipboardSyncManager.LocalClip.ofText("baseline"));
        FakeTransport transport = new FakeTransport();
        FakeScheduler scheduler = new FakeScheduler();

        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 42L, false, "", null, null, false, true));

        ClipboardSyncManager mgr = new ClipboardSyncManager(local, transport, scheduler);
        mgr.start();
        scheduler.runAllImmediate();
        assertEquals(42L, mgr.getLastHostRevision());

        // Malformed 200 response arrives
        transport.enqueueGet(ClipboardProtocol.ClipboardResponse.parse(200, "not-json-at-all"));
        scheduler.fireNextScheduled();
        assertEquals("Malformed 200 JSON must never reset lastHostRevision to 0", 42L, mgr.getLastHostRevision());
        assertTrue(mgr.isRunning());

        // Next poll still passes since=42
        transport.enqueueGet(ClipboardProtocol.ClipboardResponse.parse(304, "", "42"));
        scheduler.fireNextScheduled();
        assertEquals(42L, transport.getCalls.get(2).sinceRevision);
        assertEquals(42L, mgr.getLastHostRevision());
    }

    @Test
    public void startWithPreservedBaselinePushesBackgroundCopyAndPreservesNullAntiClobber() {
        String oldHash = ClipboardProtocol.sha256Hex("before-background");
        FakeLocalClipboard local = new FakeLocalClipboard(ClipboardSyncManager.LocalClip.ofText("copied-away"));
        FakeTransport transport = new FakeTransport();
        FakeScheduler scheduler = new FakeScheduler();

        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 15L, false, "", null, null, false, true));
        transport.enqueuePut(new ClipboardProtocol.ClipboardResponse(
                200, 16L, false, ClipboardProtocol.sha256Hex("copied-away"), null, null, true, true));

        ClipboardSyncManager resumed = new ClipboardSyncManager(local, transport, scheduler);
        resumed.startWithPreservedBaseline(oldHash);
        scheduler.runAllImmediate();

        assertEquals(1, transport.putCalls.size());
        assertEquals("copied-away", transport.putCalls.get(0));
        assertEquals(16L, resumed.getLastHostRevision());

        // Passing null keeps connect-time anti-clobber
        FakeTransport freshTransport = new FakeTransport();
        FakeScheduler freshScheduler = new FakeScheduler();
        freshTransport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 16L, false, "", null, null, false, true));

        ClipboardSyncManager fresh = new ClipboardSyncManager(local, freshTransport, freshScheduler);
        fresh.startWithPreservedBaseline(null);
        freshScheduler.runAllImmediate();
        fresh.onWindowFocusGained();
        freshScheduler.runAllImmediate();
        assertEquals(0, freshTransport.putCalls.size());
    }

    // --- Test fakes ---

    private static final class FakeLocalClipboard implements ClipboardSyncManager.LocalClipboard {
        ClipboardSyncManager.LocalClip currentClip;
        final List<String> writes = new ArrayList<>();
        Runnable onWriteCallback;
        boolean writeShouldSucceed = true;

        FakeLocalClipboard(ClipboardSyncManager.LocalClip initial) {
            this.currentClip = initial;
        }

        @Override
        public ClipboardSyncManager.LocalClip readPrimaryClip() {
            return currentClip;
        }

        @Override
        public boolean writePrimaryClip(String text) {
            if (!writeShouldSucceed) {
                return false;
            }
            writes.add(text);
            currentClip = ClipboardSyncManager.LocalClip.ofText(text);
            if (onWriteCallback != null) {
                onWriteCallback.run();
            }
            return true;
        }
    }

    private static final class GetCall {
        final long sinceRevision;
        final boolean metaOnly;

        GetCall(long sinceRevision, boolean metaOnly) {
            this.sinceRevision = sinceRevision;
            this.metaOnly = metaOnly;
        }
    }

    private static final class FakeTransport implements ClipboardSyncManager.Transport {
        final List<GetCall> getCalls = new ArrayList<>();
        final List<String> putCalls = new ArrayList<>();
        final Queue<ClipboardProtocol.ClipboardResponse> getResponses = new ArrayDeque<>();
        final Queue<ClipboardProtocol.ClipboardResponse> putResponses = new ArrayDeque<>();
        Runnable onGetHook;
        boolean cancelAllCalled = false;

        void enqueueGet(ClipboardProtocol.ClipboardResponse resp) {
            getResponses.add(resp);
        }

        void enqueuePut(ClipboardProtocol.ClipboardResponse resp) {
            putResponses.add(resp);
        }

        @Override
        public ClipboardProtocol.ClipboardResponse getClipboard(long sinceRevision, boolean metaOnly) {
            getCalls.add(new GetCall(sinceRevision, metaOnly));
            if (onGetHook != null) {
                onGetHook.run();
            }
            ClipboardProtocol.ClipboardResponse resp = getResponses.poll();
            return resp != null ? resp : ClipboardProtocol.ClipboardResponse.parse(304, "");
        }

        @Override
        public ClipboardProtocol.ClipboardResponse putClipboard(String text) {
            putCalls.add(text);
            ClipboardProtocol.ClipboardResponse resp = putResponses.poll();
            return resp != null ? resp : ClipboardProtocol.ClipboardResponse.networkError();
        }

        @Override
        public void cancelAll() {
            cancelAllCalled = true;
        }
    }

    private static final class ScheduledEntry {
        final long delayMs;
        final Runnable task;
        boolean cancelled = false;

        ScheduledEntry(long delayMs, Runnable task) {
            this.delayMs = delayMs;
            this.task = task;
        }
    }

    private static final class FakeScheduler implements ClipboardSyncManager.TaskScheduler {
        final Queue<Runnable> immediateTasks = new ArrayDeque<>();
        final List<ScheduledEntry> scheduled = new ArrayList<>();
        boolean shutdownCalled = false;
        boolean gracefulShutdownCalled = false;

        @Override
        public void execute(Runnable task) {
            immediateTasks.add(task);
        }

        @Override
        public Cancellable schedule(long delayMs, Runnable task) {
            final ScheduledEntry entry = new ScheduledEntry(delayMs, task);
            scheduled.add(entry);
            return () -> entry.cancelled = true;
        }

        @Override
        public void shutdown() {
            shutdownCalled = true;
            for (ScheduledEntry e : scheduled) {
                e.cancelled = true;
            }
        }

        @Override
        public void shutdownGracefully() {
            gracefulShutdownCalled = true;
            for (ScheduledEntry e : scheduled) {
                e.cancelled = true;
            }
        }

        void runAllImmediate() {
            while (!immediateTasks.isEmpty()) {
                immediateTasks.poll().run();
            }
        }

        void fireNextScheduled() {
            for (int i = 0; i < scheduled.size(); i++) {
                ScheduledEntry entry = scheduled.get(i);
                if (!entry.cancelled) {
                    scheduled.remove(i);
                    entry.task.run();
                    return;
                }
            }
            throw new AssertionError("No active scheduled task to fire");
        }

        int pendingScheduledCount() {
            int count = 0;
            for (ScheduledEntry e : scheduled) {
                if (!e.cancelled) {
                    count++;
                }
            }
            return count;
        }

        long lastScheduledDelayMs() {
            for (int i = scheduled.size() - 1; i >= 0; i--) {
                ScheduledEntry e = scheduled.get(i);
                if (!e.cancelled) {
                    return e.delayMs;
                }
            }
            return -1L;
        }
    }
}
