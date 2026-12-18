package com.limelight;

import com.limelight.binding.video.MediaCodecDecoderRenderer;
import com.limelight.easytier.EasyTierManager;
import com.limelight.easytier.EasyTierNative;
import com.limelight.network.MeshRoute;
import com.limelight.nvstream.ClipboardSyncManager;
import com.limelight.nvstream.NvConnection;
import com.limelight.nvstream.NvConnectionListener;
import com.limelight.nvstream.StreamBackgroundStateMachine;
import com.limelight.nvstream.StreamBackgroundStateMachine.Action;
import com.limelight.nvstream.StreamBackgroundStateMachine.State;
import com.limelight.nvstream.av.audio.AudioRenderer;
import com.limelight.nvstream.av.video.VideoDecoderRenderer;
import com.limelight.nvstream.http.ClipboardProtocol;
import com.limelight.nvstream.http.StreamModesResponse;
import com.limelight.nvstream.jni.MoonBridge;

import org.junit.Before;
import org.junit.Test;

import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Queue;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

public class BackgroundResumeTest {

    @Before
    public void setUp() {
        LimeLog.clearRecentLogs();
    }

    // --- StreamBackgroundStateMachine tests ---

    @Test
    public void constantsMatchSpec() {
        assertEquals(20_000L, StreamBackgroundStateMachine.GRACE_TIMEOUT_MS);
        assertEquals(300_000L, StreamBackgroundStateMachine.AUTO_RESUME_TTL_MS);
    }

    @Test
    public void tier1GraceReturnWithin20SecondsRestoresActiveWithoutReload() {
        FakeClock clock = new FakeClock(1_000L);
        StreamBackgroundStateMachine sm = new StreamBackgroundStateMachine(
                clock, StreamBackgroundStateMachine.GRACE_TIMEOUT_MS, StreamBackgroundStateMachine.AUTO_RESUME_TTL_MS);

        assertEquals(State.CONNECTING, sm.getState());
        assertEquals(Action.NONE, sm.onConnectionStarted());
        assertEquals(State.ACTIVE, sm.getState());
        assertFalse(sm.shouldSuppressDisconnectError());

        // Enter background -> BACKGROUND_GRACE
        assertEquals(Action.ENTER_BACKGROUND_GRACE, sm.onEnterBackground());
        assertEquals(State.BACKGROUND_GRACE, sm.getState());
        assertTrue(sm.shouldSuppressDisconnectError());

        // Return after 15 seconds (<= 20s) -> instant return to ACTIVE
        clock.advance(15_000L);
        assertEquals(Action.RESUME_FROM_GRACE, sm.onEnterForeground());
        assertEquals(State.ACTIVE, sm.getState());
        assertFalse(sm.shouldSuppressDisconnectError());

        // Stale grace timeout firing after foreground return must be a no-op
        assertEquals(Action.NONE, sm.onGraceTimeout());
        assertEquals(State.ACTIVE, sm.getState());

        // Exact 20,000 ms boundary still counts as Tier 1 grace return
        assertEquals(Action.ENTER_BACKGROUND_GRACE, sm.onEnterBackground());
        clock.advance(20_000L);
        assertEquals(Action.RESUME_FROM_GRACE, sm.onEnterForeground());
        assertEquals(State.ACTIVE, sm.getState());
    }

    @Test
    public void tier1GraceExpiryTransitionsThroughStoppingToSuspendedAndTier2Resumes() {
        FakeClock clock = new FakeClock(10_000L);
        StreamBackgroundStateMachine sm = new StreamBackgroundStateMachine(
                clock, StreamBackgroundStateMachine.GRACE_TIMEOUT_MS, StreamBackgroundStateMachine.AUTO_RESUME_TTL_MS);

        sm.onConnectionStarted();
        assertEquals(Action.ENTER_BACKGROUND_GRACE, sm.onEnterBackground());
        assertEquals(State.BACKGROUND_GRACE, sm.getState());

        // 20s grace timer expires -> BACKGROUND_STOPPING
        clock.advance(20_000L);
        assertEquals(Action.STOP_CONNECTION, sm.onGraceTimeout());
        assertEquals(State.BACKGROUND_STOPPING, sm.getState());
        assertTrue(sm.shouldSuppressDisconnectError());

        // Stop completes while still in background -> BACKGROUND_SUSPENDED
        clock.advance(250L);
        assertEquals(Action.NONE, sm.onStopComplete());
        assertEquals(State.BACKGROUND_SUSPENDED, sm.getState());
        assertEquals(30_250L, sm.getSuspendedAtMs());
        assertTrue(sm.shouldSuppressDisconnectError());

        // Foreground return within 5 min TTL (at 120s) -> RESUMING
        clock.advance(120_000L);
        assertEquals(Action.START_AUTO_RESUME, sm.onEnterForeground());
        assertEquals(State.RESUMING, sm.getState());
        assertFalse(sm.shouldSuppressDisconnectError());

        // Reconnect succeeds -> ACTIVE
        assertEquals(Action.NONE, sm.onConnectionStarted());
        assertEquals(State.ACTIVE, sm.getState());
    }

    @Test
    public void foregroundReturnDuringBackgroundStoppingSerializesResumeUntilStopComplete() {
        FakeClock clock = new FakeClock(5_000L);
        StreamBackgroundStateMachine sm = new StreamBackgroundStateMachine(
                clock, StreamBackgroundStateMachine.GRACE_TIMEOUT_MS, StreamBackgroundStateMachine.AUTO_RESUME_TTL_MS);

        sm.onConnectionStarted();
        sm.onEnterBackground();
        clock.advance(20_000L);
        assertEquals(Action.STOP_CONNECTION, sm.onGraceTimeout());
        assertEquals(State.BACKGROUND_STOPPING, sm.getState());

        // User switches back BEFORE LiStopConnection() finishes joining C threads!
        // Hard invariant: MUST NOT start a new connection yet!
        clock.advance(100L);
        assertEquals(Action.WAIT_FOR_STOP_THEN_RESUME, sm.onEnterForeground());
        assertEquals(State.BACKGROUND_STOPPING, sm.getState());
        assertTrue(sm.isPendingForegroundResume());

        // Only when onStopComplete() fires may we transition to RESUMING
        clock.advance(300L);
        assertEquals(Action.START_AUTO_RESUME, sm.onStopComplete());
        assertEquals(State.RESUMING, sm.getState());
        assertFalse(sm.isPendingForegroundResume());

        sm.onConnectionStarted();
        assertEquals(State.ACTIVE, sm.getState());
    }

    @Test
    public void reBackgroundingDuringBackgroundStoppingCancelsPendingForegroundResume() {
        FakeClock clock = new FakeClock(5_000L);
        StreamBackgroundStateMachine sm = new StreamBackgroundStateMachine(
                clock, StreamBackgroundStateMachine.GRACE_TIMEOUT_MS, StreamBackgroundStateMachine.AUTO_RESUME_TTL_MS);

        sm.onConnectionStarted();
        sm.onEnterBackground();
        clock.advance(20_000L);
        sm.onGraceTimeout();

        // Brief foreground return during teardown
        assertEquals(Action.WAIT_FOR_STOP_THEN_RESUME, sm.onEnterForeground());
        assertTrue(sm.isPendingForegroundResume());

        // User immediately switches away again before stop completes
        assertEquals(Action.NONE, sm.onEnterBackground());
        assertEquals(State.BACKGROUND_STOPPING, sm.getState());
        assertFalse(sm.isPendingForegroundResume());

        // When stop completes, must settle in BACKGROUND_SUSPENDED (NOT start a connection in background!)
        assertEquals(Action.NONE, sm.onStopComplete());
        assertEquals(State.BACKGROUND_SUSPENDED, sm.getState());
    }

    @Test
    public void tier2AutoResumeTtlBoundaryAndExpiry() {
        // Exact 300,000 ms (5 min) still resumes
        FakeClock clock1 = new FakeClock(1_000L);
        StreamBackgroundStateMachine sm1 = new StreamBackgroundStateMachine(
                clock1, StreamBackgroundStateMachine.GRACE_TIMEOUT_MS, StreamBackgroundStateMachine.AUTO_RESUME_TTL_MS);
        sm1.onConnectionStarted();
        sm1.onEnterBackground();
        clock1.advance(20_000L);
        sm1.onGraceTimeout();
        sm1.onStopComplete();
        assertEquals(State.BACKGROUND_SUSPENDED, sm1.getState());

        clock1.advance(300_000L);
        assertEquals(Action.START_AUTO_RESUME, sm1.onEnterForeground());
        assertEquals(State.RESUMING, sm1.getState());

        // > 300,000 ms (300,001 ms) exits quietly
        FakeClock clock2 = new FakeClock(1_000L);
        StreamBackgroundStateMachine sm2 = new StreamBackgroundStateMachine(
                clock2, StreamBackgroundStateMachine.GRACE_TIMEOUT_MS, StreamBackgroundStateMachine.AUTO_RESUME_TTL_MS);
        sm2.onConnectionStarted();
        sm2.onEnterBackground();
        clock2.advance(20_000L);
        sm2.onGraceTimeout();
        sm2.onStopComplete();
        assertEquals(State.BACKGROUND_SUSPENDED, sm2.getState());

        clock2.advance(300_001L);
        assertEquals(Action.EXIT, sm2.onEnterForeground());
        assertEquals(State.EXITING, sm2.getState());
    }

    @Test
    public void processFrozenPastGraceAndPastTtlHandledSafelyOnForegroundReturn() {
        // Frozen 45s (> 20s grace, <= 5m TTL) before Handler timer fired -> serialized stop -> RESUMING
        FakeClock clock1 = new FakeClock(1_000L);
        StreamBackgroundStateMachine sm1 = new StreamBackgroundStateMachine(
                clock1, StreamBackgroundStateMachine.GRACE_TIMEOUT_MS, StreamBackgroundStateMachine.AUTO_RESUME_TTL_MS);
        sm1.onConnectionStarted();
        sm1.onEnterBackground();
        clock1.advance(45_000L);

        assertEquals(Action.STOP_CONNECTION, sm1.onEnterForeground());
        assertEquals(State.BACKGROUND_STOPPING, sm1.getState());
        assertTrue(sm1.isPendingForegroundResume());
        assertEquals(Action.START_AUTO_RESUME, sm1.onStopComplete());
        assertEquals(State.RESUMING, sm1.getState());

        // Frozen 10 min (> 5m TTL) before Handler timer fired -> serialized stop -> EXITING
        FakeClock clock2 = new FakeClock(1_000L);
        StreamBackgroundStateMachine sm2 = new StreamBackgroundStateMachine(
                clock2, StreamBackgroundStateMachine.GRACE_TIMEOUT_MS, StreamBackgroundStateMachine.AUTO_RESUME_TTL_MS);
        sm2.onConnectionStarted();
        sm2.onEnterBackground();
        clock2.advance(600_000L);

        assertEquals(Action.STOP_CONNECTION, sm2.onEnterForeground());
        assertEquals(State.BACKGROUND_STOPPING, sm2.getState());
        assertEquals(Action.EXIT, sm2.onStopComplete());
        assertEquals(State.EXITING, sm2.getState());
    }

    @Test
    public void backgroundDisconnectSuppressesErrorDialogAndTransitionsCleanlyToAutoResume() {
        FakeClock clock = new FakeClock(1_000L);
        StreamBackgroundStateMachine sm = new StreamBackgroundStateMachine(
                clock, StreamBackgroundStateMachine.GRACE_TIMEOUT_MS, StreamBackgroundStateMachine.AUTO_RESUME_TTL_MS);

        sm.onConnectionStarted();
        sm.onEnterBackground();
        assertEquals(State.BACKGROUND_GRACE, sm.getState());
        assertTrue(sm.shouldSuppressDisconnectError());

        // Host disconnects unexpectedly while app is in background grace
        clock.advance(11_000L);
        assertEquals(Action.STOP_CONNECTION, sm.onConnectionTerminated(false));
        assertEquals(State.BACKGROUND_STOPPING, sm.getState());
        assertTrue(sm.shouldSuppressDisconnectError());

        // Duplicate termination callback during stopping is suppressed
        assertEquals(Action.NONE, sm.onConnectionTerminated(false));
        assertEquals(State.BACKGROUND_STOPPING, sm.getState());

        // Stop finishes -> BACKGROUND_SUSPENDED
        assertEquals(Action.NONE, sm.onStopComplete());
        assertEquals(State.BACKGROUND_SUSPENDED, sm.getState());
        assertTrue(sm.shouldSuppressDisconnectError());

        // User returns -> smoothly auto-resumes with zero error popup!
        clock.advance(5_000L);
        assertEquals(Action.START_AUTO_RESUME, sm.onEnterForeground());
        assertEquals(State.RESUMING, sm.getState());
    }

    @Test
    public void backgroundBeforeConnectedAndResumeErrorOverlayAndRetry() {
        FakeClock clock = new FakeClock(1_000L);
        StreamBackgroundStateMachine sm = new StreamBackgroundStateMachine(
                clock, StreamBackgroundStateMachine.GRACE_TIMEOUT_MS, StreamBackgroundStateMachine.AUTO_RESUME_TTL_MS);

        // Background while still CONNECTING -> BACKGROUND_STOPPING -> BACKGROUND_SUSPENDED
        assertEquals(State.CONNECTING, sm.getState());
        assertEquals(Action.STOP_CONNECTION, sm.onEnterBackground());
        assertEquals(State.BACKGROUND_STOPPING, sm.getState());
        assertEquals(Action.NONE, sm.onStopComplete());
        assertEquals(State.BACKGROUND_SUSPENDED, sm.getState());

        // Return -> RESUMING
        clock.advance(10_000L);
        assertEquals(Action.START_AUTO_RESUME, sm.onEnterForeground());
        assertEquals(State.RESUMING, sm.getState());

        // Background again during RESUMING -> BACKGROUND_STOPPING -> BACKGROUND_SUSPENDED
        assertEquals(Action.STOP_CONNECTION, sm.onEnterBackground());
        assertEquals(State.BACKGROUND_STOPPING, sm.getState());
        assertEquals(Action.NONE, sm.onStopComplete());
        assertEquals(State.BACKGROUND_SUSPENDED, sm.getState());

        // Return -> RESUMING -> fatal error -> ERROR_OVERLAY
        clock.advance(5_000L);
        assertEquals(Action.START_AUTO_RESUME, sm.onEnterForeground());
        assertEquals(Action.SHOW_RESUME_ERROR_OVERLAY, sm.onResumeFatalError());
        assertEquals(State.ERROR_OVERLAY, sm.getState());

        // User taps Retry -> RESUMING -> succeeds -> ACTIVE
        assertEquals(Action.START_AUTO_RESUME, sm.onUserRetry());
        assertEquals(State.RESUMING, sm.getState());
        sm.onConnectionStarted();
        assertEquals(State.ACTIVE, sm.getState());
    }

    @Test
    public void explicitUserExitTransitionsToExitingFromEveryState() {
        State[] testableStates = new State[] {
                State.CONNECTING,
                State.ACTIVE,
                State.BACKGROUND_GRACE,
                State.BACKGROUND_STOPPING,
                State.BACKGROUND_SUSPENDED,
                State.RESUMING,
                State.ERROR_OVERLAY
        };

        for (State target : testableStates) {
            FakeClock clock = new FakeClock(1_000L);
            StreamBackgroundStateMachine sm = new StreamBackgroundStateMachine(
                    clock, StreamBackgroundStateMachine.GRACE_TIMEOUT_MS, StreamBackgroundStateMachine.AUTO_RESUME_TTL_MS);
            reachState(sm, clock, target);
            assertEquals("Setup failed for " + target, target, sm.getState());

            assertEquals("Exit failed from " + target, Action.EXIT, sm.onUserExit());
            assertEquals(State.EXITING, sm.getState());
            assertFalse(sm.isPendingForegroundResume());

            // Subsequent late events must be ignored once EXITING
            assertEquals(Action.NONE, sm.onStopComplete());
            assertEquals(Action.NONE, sm.onGraceTimeout());
            assertEquals(Action.NONE, sm.onEnterForeground());
            assertEquals(Action.NONE, sm.onUserExit());
            assertEquals(State.EXITING, sm.getState());
        }
    }

    @Test
    public void graceResumeDecoderFallbackSerializesThroughStoppingToResuming() {
        FakeClock clock = new FakeClock(1_000L);
        StreamBackgroundStateMachine sm = new StreamBackgroundStateMachine(
                clock, StreamBackgroundStateMachine.GRACE_TIMEOUT_MS, StreamBackgroundStateMachine.AUTO_RESUME_TTL_MS);

        sm.onConnectionStarted();
        sm.onEnterBackground();
        clock.advance(5_000L);
        assertEquals(Action.RESUME_FROM_GRACE, sm.onEnterForeground());
        assertEquals(State.ACTIVE, sm.getState());

        // If MediaCodec fails to recreate on resume, fall back cleanly through serialized stop -> RESUMING
        assertEquals(Action.STOP_CONNECTION, sm.onGraceResumeDecoderFailed());
        assertEquals(State.BACKGROUND_STOPPING, sm.getState());
        assertTrue(sm.isPendingForegroundResume());

        assertEquals(Action.START_AUTO_RESUME, sm.onStopComplete());
        assertEquals(State.RESUMING, sm.getState());
    }

    // --- ClipboardSyncManager preserved baseline across Tier 2 auto-resume tests ---

    @Test
    public void preservedBaselineAutoPushesTextCopiedWhileBackgroundedAndSkipsUnchanged() {
        // 1. Original session before backgrounding: local clipboard has "before-bg"
        FakeLocalClipboard local = new FakeLocalClipboard(ClipboardSyncManager.LocalClip.ofText("before-bg"));
        FakeTransport transport1 = new FakeTransport();
        FakeScheduler scheduler1 = new FakeScheduler();
        transport1.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 10L, false, "", null, null, false, true));

        ClipboardSyncManager session1 = new ClipboardSyncManager(local, transport1, scheduler1);
        session1.start();
        scheduler1.runAllImmediate();
        assertTrue(session1.isLocalBaselinePrimed());
        String savedHash = session1.getLastLocalHash();
        assertEquals(ClipboardProtocol.sha256Hex("before-bg"), savedHash);

        // App enters Tier 1 -> Tier 2 suspension; session1 stops while Game holds savedHash
        session1.pause();
        session1.stop();

        // User copies text in WeChat/Browser while suspended
        String wechatText = "secret-copied-in-wechat-8844";
        local.currentClip = ClipboardSyncManager.LocalClip.ofText(wechatText);

        // 2. Tier 2 auto-resume reconnects while Game ALREADY has window focus -> auto-pushes immediately!
        FakeTransport transport2 = new FakeTransport();
        FakeScheduler scheduler2 = new FakeScheduler();
        transport2.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 10L, false, "", null, null, false, true));
        transport2.enqueuePut(new ClipboardProtocol.ClipboardResponse(
                200, 11L, false, ClipboardProtocol.sha256Hex(wechatText), null, null, true, true));

        ClipboardSyncManager session2 = new ClipboardSyncManager(local, transport2, scheduler2);
        session2.startWithPreservedBaseline(savedHash);
        scheduler2.runAllImmediate();

        assertEquals("Text copied while backgrounded must auto-push on Tier 2 reconnect",
                1, transport2.putCalls.size());
        assertEquals(wechatText, transport2.putCalls.get(0));
        assertEquals(11L, session2.getLastHostRevision());

        // Subsequent onWindowFocusGained() must NOT send a duplicate PUT
        session2.onWindowFocusGained();
        scheduler2.runAllImmediate();
        assertEquals(1, transport2.putCalls.size());

        // 3. Tier 2 auto-resume when clipboard is UNCHANGED -> ZERO PUTs
        String updatedHash = session2.getLastLocalHash();
        session2.stop();

        FakeTransport transport3 = new FakeTransport();
        FakeScheduler scheduler3 = new FakeScheduler();
        transport3.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 11L, false, "", null, null, false, true));

        ClipboardSyncManager session3 = new ClipboardSyncManager(local, transport3, scheduler3);
        session3.startWithPreservedBaseline(updatedHash);
        scheduler3.runAllImmediate();
        session3.onWindowFocusGained();
        scheduler3.runAllImmediate();
        assertEquals("Unchanged clipboard across Tier 2 resume must send zero PUTs",
                0, transport3.putCalls.size());

        // 4. Fresh stream start (null preservedLocalHash) still preserves connect-time anti-clobber
        FakeTransport transport4 = new FakeTransport();
        FakeScheduler scheduler4 = new FakeScheduler();
        transport4.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 11L, false, "", null, null, false, true));

        ClipboardSyncManager freshSession = new ClipboardSyncManager(local, transport4, scheduler4);
        freshSession.startWithPreservedBaseline(null);
        scheduler4.runAllImmediate();
        freshSession.onWindowFocusGained();
        scheduler4.runAllImmediate();
        assertEquals("Fresh stream start with null baseline must not push pre-existing clipboard",
                0, transport4.putCalls.size());

        // Verify clipboard text NEVER appears in LimeLog
        for (String entry : LimeLog.getRecentLogs()) {
            assertFalse("Clipboard text leaked into LimeLog", entry.contains(wechatText));
        }
    }

    @Test
    public void preservedBaselineDefersPushUntilWindowFocusWhenUnfocusedAtReconnect() {
        String priorHash = ClipboardProtocol.sha256Hex("before-bg");
        String copiedWhileBg = "copied-in-browser-while-suspended";

        // Unreadable at reconnect time because window focus hasn't landed yet
        FakeLocalClipboard local = new FakeLocalClipboard(ClipboardSyncManager.LocalClip.unreadable());
        FakeTransport transport = new FakeTransport();
        FakeScheduler scheduler = new FakeScheduler();
        transport.enqueueGet(new ClipboardProtocol.ClipboardResponse(
                200, 5L, false, "", null, null, false, true));

        ClipboardSyncManager mgr = new ClipboardSyncManager(local, transport, scheduler);
        mgr.startWithPreservedBaseline(priorHash);
        scheduler.runAllImmediate();

        assertTrue(mgr.isLocalBaselinePrimed());
        assertEquals(priorHash, mgr.getLastLocalHash());
        assertEquals(0, transport.putCalls.size());

        // Window focus lands -> clipboard becomes readable -> pushes immediately!
        local.currentClip = ClipboardSyncManager.LocalClip.ofText(copiedWhileBg);
        transport.enqueuePut(new ClipboardProtocol.ClipboardResponse(
                200, 6L, false, ClipboardProtocol.sha256Hex(copiedWhileBg), null, null, true, true));
        mgr.onWindowFocusGained();
        scheduler.runAllImmediate();

        assertEquals(1, transport.putCalls.size());
        assertEquals(copiedWhileBg, transport.putCalls.get(0));
    }

    // --- EasyTierManager overlay background grace cooperation test ---

    @Test
    public void easyTierStreamBackgroundGraceDefersSuspendAndExecutesOnExpiry() {
        InMemoryConfigStore store = new InMemoryConfigStore();
        StubEasyTierBackend backend = new StubEasyTierBackend();
        EasyTierManager mgr = new EasyTierManager(
                store, backend, null, "/tmp/test-et", "android-test", Runnable::run);
        mgr.setCustomPeers(Collections.singletonList("tcp://example.com:11010"));
        assertTrue(mgr.setEnabled(true));
        assertFalse(mgr.isNeedsRecovery());

        // Tier 1 grace active: onAppBackgrounded() must defer suspend; returning clears grace without needsRecovery
        mgr.beginStreamBackgroundGrace();
        assertTrue(mgr.isStreamBackgroundGraceActive());
        mgr.onAppBackgrounded();
        mgr.endStreamBackgroundGrace(false);
        assertFalse(mgr.isStreamBackgroundGraceActive());
        assertFalse("Returning within grace must not mark EasyTier needsRecovery", mgr.isNeedsRecovery());

        // Tier 1 grace expires while still in background -> marks needsRecovery for Tier 2
        mgr.beginStreamBackgroundGrace();
        mgr.onAppBackgrounded();
        mgr.endStreamBackgroundGrace(true);
        assertFalse(mgr.isStreamBackgroundGraceActive());
        assertTrue("Grace expiry while in background must mark EasyTier needsRecovery", mgr.isNeedsRecovery());
    }

    @Test
    public void easyTierFrozenGraceStillMarksRecoveryWhenOnAppForegroundedRanFirst() {
        InMemoryConfigStore store = new InMemoryConfigStore();
        StubEasyTierBackend backend = new StubEasyTierBackend();
        EasyTierManager mgr = new EasyTierManager(
                store, backend, null, "/tmp/test-et-frozen", "android-test", Runnable::run);
        mgr.setCustomPeers(Collections.singletonList("tcp://example.com:11010"));
        assertTrue(mgr.setEnabled(true));
        assertFalse(mgr.isNeedsRecovery());

        // App backgrounds during Tier 1 grace -> suspend deferred
        mgr.beginStreamBackgroundGrace();
        mgr.onAppBackgrounded();

        // Process wakes after being frozen > 20s: ActivityLifecycleCallbacks runs onAppForegrounded()
        // BEFORE Game.onStart() detects frozen grace expiry and calls endStreamBackgroundGrace(true).
        mgr.onAppForegrounded();
        mgr.endStreamBackgroundGrace(true);
        assertFalse(mgr.isStreamBackgroundGraceActive());
        assertTrue("Frozen grace expiry must still mark EasyTier needsRecovery", mgr.isNeedsRecovery());
    }

    // --- P0-3: NvConnection MoonBridge ownership & stop-before-error-overlay tests ---

    @Test
    public void staleNvConnectionStopNeverKillsFreshBridgeOwnerAndRequestIdrIsOwnershipGuarded() throws Exception {
        RecordingBridgeOps bridge = new RecordingBridgeOps();
        NvConnection conn1 = new NvConnection(bridge);
        NvConnection connNeverStarted = new NvConnection(bridge);
        NvConnection conn2 = new NvConnection(bridge);

        try {
            assertTrue(conn1.startBridgeOnlyForTesting(null, null, null));
            assertTrue(conn1.ownsActiveBridge());
            assertEquals(1, bridge.startCount);

            // Requesting IDR on active owner succeeds; non-owner is ignored
            assertTrue(conn1.requestIdrFrame());
            assertFalse(connNeverStarted.requestIdrFrame());
            assertEquals(1, bridge.requestIdrCount);

            // Stopping an unstarted connection must NEVER interrupt/stop/cleanup conn1's bridge
            connNeverStarted.stop();
            assertEquals(0, bridge.interruptCount);
            assertEquals(0, bridge.stopCount);
            assertEquals(0, bridge.cleanupCount);
            assertTrue(conn1.ownsActiveBridge());

            // Stopping conn1 tears down bridge exactly once and releases permit
            conn1.stop();
            assertFalse(conn1.ownsActiveBridge());
            assertEquals(1, bridge.interruptCount);
            assertEquals(1, bridge.stopCount);
            assertEquals(1, bridge.cleanupCount);

            // Fresh conn2 acquires permit and owns MoonBridge
            assertTrue(conn2.startBridgeOnlyForTesting(null, null, null));
            assertTrue(conn2.ownsActiveBridge());
            assertEquals(2, bridge.startCount);

            // Late / duplicate stop() or requestIdrFrame() on stale conn1 MUST NOT touch conn2!
            conn1.stop();
            assertFalse(conn1.requestIdrFrame());
            assertEquals(1, bridge.interruptCount);
            assertEquals(1, bridge.stopCount);
            assertEquals(1, bridge.cleanupCount);
            assertEquals(1, bridge.requestIdrCount);
            assertTrue(conn2.ownsActiveBridge());

            // Active conn2 can request IDR and stop cleanly
            assertTrue(conn2.requestIdrFrame());
            assertEquals(2, bridge.requestIdrCount);
        } finally {
            conn2.stop();
            conn1.stop();
            connNeverStarted.stop();
        }
        assertEquals(2, bridge.stopCount);
        assertEquals(2, bridge.cleanupCount);
    }

    @Test
    public void failedNvConnectionStartReleasesPermitAndDoesNotAffectNextConnection() throws Exception {
        RecordingBridgeOps bridge = new RecordingBridgeOps();
        bridge.nextStartResult = -1;
        NvConnection failedConn = new NvConnection(bridge);
        NvConnection goodConn = new NvConnection(bridge);

        try {
            assertFalse(failedConn.startBridgeOnlyForTesting(null, null, null));
            assertFalse(failedConn.ownsActiveBridge());
            assertFalse(failedConn.requestIdrFrame());
            assertEquals(1, bridge.cleanupCount);

            bridge.nextStartResult = 0;
            assertTrue(goodConn.startBridgeOnlyForTesting(null, null, null));
            assertTrue(goodConn.ownsActiveBridge());

            // Late stop on failedConn must not affect goodConn
            failedConn.stop();
            assertEquals(0, bridge.interruptCount);
            assertEquals(0, bridge.stopCount);
            assertEquals(1, bridge.cleanupCount);
            assertTrue(goodConn.ownsActiveBridge());
        } finally {
            goodConn.stop();
            failedConn.stop();
        }
    }

    @Test
    public void resumeFatalErrorWithStopRequiredBlocksErrorOverlayAndRetryUntilStopComplete() {
        FakeClock clock = new FakeClock(1_000L);
        StreamBackgroundStateMachine sm = new StreamBackgroundStateMachine(
                clock, StreamBackgroundStateMachine.GRACE_TIMEOUT_MS, StreamBackgroundStateMachine.AUTO_RESUME_TTL_MS);

        reachState(sm, clock, State.RESUMING);
        assertEquals(Action.STOP_CONNECTION, sm.onResumeFatalError(true));
        assertEquals(State.BACKGROUND_STOPPING, sm.getState());
        assertTrue(sm.isPendingErrorOverlay());

        // Retry MUST be rejected while teardown is still in flight
        assertEquals(Action.NONE, sm.onUserRetry());
        assertEquals(State.BACKGROUND_STOPPING, sm.getState());

        // Only after onStopComplete() fires may we enter ERROR_OVERLAY and allow Retry
        assertEquals(Action.SHOW_RESUME_ERROR_OVERLAY, sm.onStopComplete());
        assertEquals(State.ERROR_OVERLAY, sm.getState());
        assertFalse(sm.isPendingErrorOverlay());

        assertEquals(Action.START_AUTO_RESUME, sm.onUserRetry());
        assertEquals(State.RESUMING, sm.getState());

        // If user backgrounds while stopping for resume error, must settle in BACKGROUND_SUSPENDED
        assertEquals(Action.STOP_CONNECTION, sm.onResumeFatalError(true));
        assertEquals(State.BACKGROUND_STOPPING, sm.getState());
        assertEquals(Action.NONE, sm.onEnterBackground());
        assertFalse(sm.isPendingErrorOverlay());
        assertEquals(Action.NONE, sm.onStopComplete());
        assertEquals(State.BACKGROUND_SUSPENDED, sm.getState());
    }

    // --- P1-1: Complete CSD requirement for IDR after surface resume ---

    @Test
    public void completeCsdRequiredForH264AndH265AndSelfContainedForAv1() {
        // H.264 requires SPS + PPS
        assertFalse(MediaCodecDecoderRenderer.hasCompleteCsdForFormat(MoonBridge.VIDEO_FORMAT_H264, 0, 0, 0));
        assertFalse(MediaCodecDecoderRenderer.hasCompleteCsdForFormat(MoonBridge.VIDEO_FORMAT_H264, 0, 1, 0));
        assertFalse(MediaCodecDecoderRenderer.hasCompleteCsdForFormat(MoonBridge.VIDEO_FORMAT_H264, 0, 0, 1));
        assertTrue(MediaCodecDecoderRenderer.hasCompleteCsdForFormat(MoonBridge.VIDEO_FORMAT_H264, 0, 1, 1));

        // HEVC/H.265 requires VPS + SPS + PPS
        assertFalse(MediaCodecDecoderRenderer.hasCompleteCsdForFormat(MoonBridge.VIDEO_FORMAT_H265, 0, 0, 0));
        assertFalse(MediaCodecDecoderRenderer.hasCompleteCsdForFormat(MoonBridge.VIDEO_FORMAT_H265, 0, 1, 1));
        assertFalse(MediaCodecDecoderRenderer.hasCompleteCsdForFormat(MoonBridge.VIDEO_FORMAT_H265, 1, 0, 1));
        assertFalse(MediaCodecDecoderRenderer.hasCompleteCsdForFormat(MoonBridge.VIDEO_FORMAT_H265, 1, 1, 0));
        assertTrue(MediaCodecDecoderRenderer.hasCompleteCsdForFormat(MoonBridge.VIDEO_FORMAT_H265, 1, 1, 1));
        assertTrue(MediaCodecDecoderRenderer.hasCompleteCsdForFormat(MoonBridge.VIDEO_FORMAT_H265_MAIN10, 1, 1, 1));

        // AV1 carries sequence header in PICDATA
        assertTrue(MediaCodecDecoderRenderer.hasCompleteCsdForFormat(MoonBridge.VIDEO_FORMAT_AV1_MAIN8, 0, 0, 0));
        assertTrue(MediaCodecDecoderRenderer.hasCompleteCsdForFormat(MoonBridge.VIDEO_FORMAT_AV1_MAIN10, 0, 0, 0));
    }

    // --- P1-2: singleTask Game.onNewIntent target comparison & state transitions ---

    @Test
    public void streamTargetComparisonDistinguishesHostPortUuidAppAndMode() {
        assertTrue(Game.isSameStreamTarget(
                "uuid-1", "192.168.1.10", 47989, 100, null,
                "uuid-1", "192.168.1.10", 47989, 100, StreamModesResponse.MODE_PRIMARY));
        assertTrue(Game.isSameStreamTarget(
                "uuid-1", "192.168.1.10", 47989, 100, StreamModesResponse.MODE_EXTEND,
                "uuid-1", "192.168.1.10", 47989, 100, StreamModesResponse.MODE_EXTEND));
        assertFalse(Game.isSameStreamTarget(
                "uuid-1", "192.168.1.10", 47989, 100, StreamModesResponse.MODE_PRIMARY,
                "uuid-2", "192.168.1.10", 47989, 100, StreamModesResponse.MODE_PRIMARY));
        assertFalse(Game.isSameStreamTarget(
                "uuid-1", "192.168.1.10", 47989, 100, StreamModesResponse.MODE_PRIMARY,
                "uuid-1", "192.168.1.11", 47989, 100, StreamModesResponse.MODE_PRIMARY));
        assertFalse(Game.isSameStreamTarget(
                "uuid-1", "192.168.1.10", 47989, 100, StreamModesResponse.MODE_PRIMARY,
                "uuid-1", "192.168.1.10", 48989, 100, StreamModesResponse.MODE_PRIMARY));
        assertFalse(Game.isSameStreamTarget(
                "uuid-1", "192.168.1.10", 47989, 100, StreamModesResponse.MODE_PRIMARY,
                "uuid-1", "192.168.1.10", 47989, 200, StreamModesResponse.MODE_PRIMARY));
        assertFalse(Game.isSameStreamTarget(
                "uuid-1", "192.168.1.10", 47989, 100, StreamModesResponse.MODE_PRIMARY,
                "uuid-1", "192.168.1.10", 47989, 100, StreamModesResponse.MODE_EXTEND));
    }

    @Test
    public void switchTargetAndExplicitRelaunchSerializeStopAndBypassStaleTtl() {
        // Switching target from BACKGROUND_GRACE serializes teardown before launching new target
        FakeClock clock = new FakeClock(1_000L);
        StreamBackgroundStateMachine sm = new StreamBackgroundStateMachine(
                clock, StreamBackgroundStateMachine.GRACE_TIMEOUT_MS, StreamBackgroundStateMachine.AUTO_RESUME_TTL_MS);
        reachState(sm, clock, State.BACKGROUND_GRACE);

        assertEquals(Action.STOP_CONNECTION, sm.onSwitchTarget());
        assertEquals(State.BACKGROUND_STOPPING, sm.getState());
        assertTrue(sm.isPendingForegroundResume());
        assertEquals(Action.START_AUTO_RESUME, sm.onStopComplete());
        assertEquals(State.RESUMING, sm.getState());

        // Switching target while BACKGROUND_SUSPENDED even > 5 min past TTL launches immediately
        reachState(sm, clock, State.BACKGROUND_SUSPENDED);
        clock.advance(600_000L);
        assertEquals(Action.START_AUTO_RESUME, sm.onSwitchTarget());
        assertEquals(State.RESUMING, sm.getState());

        // Explicit relaunch of SAME target when suspended > 5 min past TTL resumes instead of exiting
        FakeClock clock2 = new FakeClock(1_000L);
        StreamBackgroundStateMachine sm2 = new StreamBackgroundStateMachine(
                clock2, StreamBackgroundStateMachine.GRACE_TIMEOUT_MS, StreamBackgroundStateMachine.AUTO_RESUME_TTL_MS);
        reachState(sm2, clock2, State.BACKGROUND_SUSPENDED);
        clock2.advance(600_000L);
        assertEquals(Action.START_AUTO_RESUME, sm2.onExplicitRelaunchSameTarget());
        assertEquals(State.RESUMING, sm2.getState());

        // Explicit relaunch of SAME target from ERROR_OVERLAY triggers auto-resume
        assertEquals(Action.SHOW_RESUME_ERROR_OVERLAY, sm2.onResumeFatalError(false));
        assertEquals(State.ERROR_OVERLAY, sm2.getState());
        assertEquals(Action.START_AUTO_RESUME, sm2.onExplicitRelaunchSameTarget());
        assertEquals(State.RESUMING, sm2.getState());
    }

    // --- P1-4: surfaceDestroyed during CONNECTING/RESUMING without onStop ---

    @Test
    public void surfaceLossWhileConnectingRecoversWithoutHangingAndSuspendsIfOnStopFollows() {
        // Case 1: Transient surface loss during CONNECTING without onStop -> stop -> auto-resume
        FakeClock clock1 = new FakeClock(1_000L);
        StreamBackgroundStateMachine sm1 = new StreamBackgroundStateMachine(
                clock1, StreamBackgroundStateMachine.GRACE_TIMEOUT_MS, StreamBackgroundStateMachine.AUTO_RESUME_TTL_MS);
        assertEquals(State.CONNECTING, sm1.getState());
        assertEquals(Action.STOP_CONNECTION, sm1.onSurfaceLostWhileConnecting());
        assertEquals(State.BACKGROUND_STOPPING, sm1.getState());
        assertTrue(sm1.isPendingForegroundResume());

        assertEquals(Action.START_AUTO_RESUME, sm1.onStopComplete());
        assertEquals(State.RESUMING, sm1.getState());

        // Same during RESUMING without onStop
        assertEquals(Action.STOP_CONNECTION, sm1.onSurfaceLostWhileConnecting());
        assertEquals(State.BACKGROUND_STOPPING, sm1.getState());
        assertEquals(Action.START_AUTO_RESUME, sm1.onStopComplete());
        assertEquals(State.RESUMING, sm1.getState());
        sm1.onConnectionStarted();
        assertEquals(State.ACTIVE, sm1.getState());

        // Case 2: surfaceDestroyed during CONNECTING immediately followed by onStop -> BACKGROUND_SUSPENDED
        FakeClock clock2 = new FakeClock(1_000L);
        StreamBackgroundStateMachine sm2 = new StreamBackgroundStateMachine(
                clock2, StreamBackgroundStateMachine.GRACE_TIMEOUT_MS, StreamBackgroundStateMachine.AUTO_RESUME_TTL_MS);
        assertEquals(Action.STOP_CONNECTION, sm2.onSurfaceLostWhileConnecting());
        assertEquals(State.BACKGROUND_STOPPING, sm2.getState());
        assertEquals(Action.NONE, sm2.onEnterBackground());
        assertFalse(sm2.isPendingForegroundResume());
        assertEquals(Action.NONE, sm2.onStopComplete());
        assertEquals(State.BACKGROUND_SUSPENDED, sm2.getState());
    }

    // --- P2-1: WAN route must never be treated as overlay on Tier 2 resume ---

    @Test
    public void wanAndLanRoutesAreNeverTreatedAsOverlayForTier2Resume() {
        assertFalse(Game.isOverlayRouteForResume(true, MeshRoute.WAN, true, true));
        assertFalse(Game.isOverlayRouteForResume(true, MeshRoute.LAN, true, true));
        assertFalse(Game.isOverlayRouteForResume(false, MeshRoute.MESH_DIRECT, true, true));
        assertFalse(Game.isOverlayRouteForResume(true, MeshRoute.MESH_DIRECT, false, true));
        assertTrue(Game.isOverlayRouteForResume(true, MeshRoute.MESH_DIRECT, true, false));
        assertTrue(Game.isOverlayRouteForResume(true, MeshRoute.MESH_RELAY, true, false));
        assertTrue(Game.isOverlayRouteForResume(true, MeshRoute.NONE, true, true));
        assertFalse(Game.isOverlayRouteForResume(true, MeshRoute.NONE, true, false));
    }

    // --- Helpers & fakes ---

    private static void reachState(StreamBackgroundStateMachine sm, FakeClock clock, State target) {
        switch (target) {
            case CONNECTING:
                return;
            case ACTIVE:
                sm.onConnectionStarted();
                return;
            case BACKGROUND_GRACE:
                sm.onConnectionStarted();
                sm.onEnterBackground();
                return;
            case BACKGROUND_STOPPING:
                sm.onConnectionStarted();
                sm.onEnterBackground();
                clock.advance(20_000L);
                sm.onGraceTimeout();
                return;
            case BACKGROUND_SUSPENDED:
                sm.onConnectionStarted();
                sm.onEnterBackground();
                clock.advance(20_000L);
                sm.onGraceTimeout();
                sm.onStopComplete();
                return;
            case RESUMING:
                sm.onConnectionStarted();
                sm.onEnterBackground();
                clock.advance(20_000L);
                sm.onGraceTimeout();
                sm.onStopComplete();
                clock.advance(5_000L);
                sm.onEnterForeground();
                return;
            case ERROR_OVERLAY:
                reachState(sm, clock, State.RESUMING);
                sm.onResumeFatalError();
                return;
            case EXITING:
                sm.onUserExit();
                return;
        }
    }

    private static final class FakeClock implements StreamBackgroundStateMachine.Clock {
        private long nowMs;

        FakeClock(long initialMs) {
            this.nowMs = initialMs;
        }

        void advance(long deltaMs) {
            nowMs += deltaMs;
        }

        @Override
        public long nowMs() {
            return nowMs;
        }
    }

    private static final class FakeLocalClipboard implements ClipboardSyncManager.LocalClipboard {
        ClipboardSyncManager.LocalClip currentClip;

        FakeLocalClipboard(ClipboardSyncManager.LocalClip initial) {
            this.currentClip = initial;
        }

        @Override
        public ClipboardSyncManager.LocalClip readPrimaryClip() {
            return currentClip;
        }

        @Override
        public boolean writePrimaryClip(String text) {
            currentClip = ClipboardSyncManager.LocalClip.ofText(text);
            return true;
        }
    }

    private static final class FakeTransport implements ClipboardSyncManager.Transport {
        final List<String> putCalls = new ArrayList<>();
        final Queue<ClipboardProtocol.ClipboardResponse> getResponses = new ArrayDeque<>();
        final Queue<ClipboardProtocol.ClipboardResponse> putResponses = new ArrayDeque<>();

        void enqueueGet(ClipboardProtocol.ClipboardResponse resp) {
            getResponses.add(resp);
        }

        void enqueuePut(ClipboardProtocol.ClipboardResponse resp) {
            putResponses.add(resp);
        }

        @Override
        public ClipboardProtocol.ClipboardResponse getClipboard(long sinceRevision, boolean metaOnly) {
            ClipboardProtocol.ClipboardResponse resp = getResponses.poll();
            return resp != null ? resp : ClipboardProtocol.ClipboardResponse.parse(304, "");
        }

        @Override
        public ClipboardProtocol.ClipboardResponse putClipboard(String text) {
            putCalls.add(text);
            ClipboardProtocol.ClipboardResponse resp = putResponses.poll();
            return resp != null ? resp : ClipboardProtocol.ClipboardResponse.networkError();
        }
    }

    private static final class FakeScheduler implements ClipboardSyncManager.TaskScheduler {
        final Queue<Runnable> immediateTasks = new ArrayDeque<>();

        @Override
        public void execute(Runnable task) {
            immediateTasks.add(task);
        }

        @Override
        public Cancellable schedule(long delayMs, Runnable task) {
            return () -> {};
        }

        @Override
        public void shutdown() {
            immediateTasks.clear();
        }

        void runAllImmediate() {
            while (!immediateTasks.isEmpty()) {
                immediateTasks.poll().run();
            }
        }
    }

    private static final class InMemoryConfigStore implements EasyTierManager.ConfigStore {
        private final Map<String, Boolean> booleans = new HashMap<>();
        private final Map<String, String> strings = new HashMap<>();

        @Override
        public boolean getBoolean(String key, boolean defaultValue) {
            Boolean v = booleans.get(key);
            return v != null ? v : defaultValue;
        }

        @Override
        public void putBoolean(String key, boolean value) {
            booleans.put(key, value);
        }

        @Override
        public String getString(String key, String defaultValue) {
            String v = strings.get(key);
            return v != null ? v : defaultValue;
        }

        @Override
        public void putString(String key, String value) {
            strings.put(key, value);
        }
    }

    private static final class RecordingBridgeOps implements NvConnection.BridgeOps {
        int setupCount = 0;
        int startCount = 0;
        int interruptCount = 0;
        int stopCount = 0;
        int cleanupCount = 0;
        int requestIdrCount = 0;
        int nextStartResult = 0;

        @Override
        public void setupBridge(VideoDecoderRenderer videoRenderer, AudioRenderer audioRenderer,
                                NvConnectionListener listener) {
            setupCount++;
        }

        @Override
        public int startConnection(String address, String appVersion, String gfeVersion,
                                   String rtspSessionUrl, int serverCodecModeSupport,
                                   int width, int height, int fps,
                                   int bitrate, int packetSize, int streamingRemotely,
                                   int audioConfiguration, int supportedVideoFormats,
                                   int clientRefreshRateX100,
                                   byte[] riAesKey, byte[] riAesIv,
                                   int videoCapabilities,
                                   int colorSpace, int colorRange) {
            startCount++;
            return nextStartResult;
        }

        @Override
        public void interruptConnection() {
            interruptCount++;
        }

        @Override
        public void stopConnection() {
            stopCount++;
        }

        @Override
        public void cleanupBridge() {
            cleanupCount++;
        }

        @Override
        public void requestIdrFrame() {
            requestIdrCount++;
        }
    }

    private static final class StubEasyTierBackend implements EasyTierManager.NativeBackend {
        @Override public boolean isAvailable() { return true; }
        @Override public String getLoadError() { return ""; }
        @Override public long create(String stateDir, EasyTierNative.StateListener listener) { return 1L; }
        @Override public String start(long handle, String configJson) { return ""; }
        @Override public void stop(long handle) {}
        @Override public void destroy(long handle) {}
        @Override public String stateJson(long handle) { return "{\"phase\":\"connected\",\"peers\":[]}"; }
        @Override public void refreshPeers(long handle) {}
        @Override public void warmupPeers(long handle, String ipsJson) {}
        @Override public String waitForDirect(long handle, String targetIp, int timeoutMs) { return "direct"; }
        @Override public boolean probeHost(long handle, String targetIp, int basePort, int timeoutMs) { return true; }
        @Override public String selectTarget(long handle, String targetIp, int basePort) { return ""; }
        @Override public void clearTarget(long handle) {}
        @Override public boolean isProxyingLoopback(long handle) { return false; }
    }
}
