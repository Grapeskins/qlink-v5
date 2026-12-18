package com.limelight.nvstream;

/**
 * Pure, thread-safe, serialized state machine enforcing Android two-tier background continuity
 * and auto-resume invariants around the single-instance {@code moonlight-common-c} native engine.
 *
 * <p>Hard invariants enforced:
 * <ul>
 *   <li>A new connection is NEVER started while {@link State#BACKGROUND_STOPPING} is in progress;
 *       foreground returns during teardown set {@code pendingForegroundResume = true} and transition
 *       to {@link State#RESUMING} (or {@link State#EXITING} if TTL exceeded) only inside
 *       {@link #onStopComplete()}.</li>
 *   <li>Disconnect errors during {@link State#BACKGROUND_GRACE}, {@link State#BACKGROUND_STOPPING},
 *       and {@link State#BACKGROUND_SUSPENDED} are suppressed (never showing error dialogs);
 *       grace disconnects transition cleanly to {@link State#BACKGROUND_STOPPING} &rarr;
 *       {@link State#BACKGROUND_SUSPENDED}.</li>
 *   <li>Returning after {@code > AUTO_RESUME_TTL_MS} (5 minutes) in {@link State#BACKGROUND_SUSPENDED}
 *       transitions directly to {@link State#EXITING}.</li>
 *   <li>Explicit user exit from any state transitions cleanly to {@link State#EXITING}.</li>
 * </ul>
 */
public final class StreamBackgroundStateMachine {

    /** Tier 1 short-background grace window (20 seconds). */
    public static final long GRACE_TIMEOUT_MS = 20_000L;

    /** Tier 2 extended-background auto-resume TTL (5 minutes). */
    public static final long AUTO_RESUME_TTL_MS = 300_000L;

    public enum State {
        CONNECTING,
        ACTIVE,
        BACKGROUND_GRACE,
        BACKGROUND_STOPPING,
        BACKGROUND_SUSPENDED,
        RESUMING,
        ERROR_OVERLAY,
        EXITING
    }

    public enum Action {
        /** No lifecycle side effect required. */
        NONE,
        /** Pause local media sinks, defer overlay suspend, and start the grace timer. */
        ENTER_BACKGROUND_GRACE,
        /** Cancel grace timer, restore local media sinks, and request an IDR keyframe. */
        RESUME_FROM_GRACE,
        /** Tear down active/in-flight {@code NvConnection} off main thread and call {@link #onStopComplete()}. */
        STOP_CONNECTION,
        /** Keep waiting for in-flight teardown to finish; show reconnecting overlay without starting a new connection. */
        WAIT_FOR_STOP_THEN_RESUME,
        /** Show reconnecting overlay and launch a fresh serialized {@code NvConnection}. */
        START_AUTO_RESUME,
        /** Show the in-place error overlay with Retry and Exit Stream buttons. */
        SHOW_RESUME_ERROR_OVERLAY,
        /** Foreground stream failure/termination: run standard error dialog handling. */
        SHOW_FOREGROUND_ERROR,
        /** Exit stream activity cleanly back to the device list. */
        EXIT
    }

    public interface Clock {
        long nowMs();
    }

    private static final Clock DEFAULT_CLOCK = () -> System.nanoTime() / 1_000_000L;

    private final Clock clock;
    private final long graceTimeoutMs;
    private final long autoResumeTtlMs;

    private State state = State.CONNECTING;
    private boolean pendingForegroundResume = false;
    private long backgroundedAtMs = 0L;
    private long graceStartedAtMs = 0L;
    private long suspendedAtMs = 0L;

    public StreamBackgroundStateMachine() {
        this(DEFAULT_CLOCK, GRACE_TIMEOUT_MS, AUTO_RESUME_TTL_MS);
    }

    public StreamBackgroundStateMachine(Clock clock, long graceTimeoutMs, long autoResumeTtlMs) {
        this.clock = clock != null ? clock : DEFAULT_CLOCK;
        this.graceTimeoutMs = Math.max(0L, graceTimeoutMs);
        this.autoResumeTtlMs = Math.max(0L, autoResumeTtlMs);
    }

    public synchronized State getState() {
        return state;
    }

    public long getGraceTimeoutMs() {
        return graceTimeoutMs;
    }

    public long getAutoResumeTtlMs() {
        return autoResumeTtlMs;
    }

    public synchronized boolean isPendingForegroundResume() {
        return pendingForegroundResume;
    }

    public synchronized long getSuspendedAtMs() {
        return suspendedAtMs;
    }

    /**
     * Returns true when disconnect/stage failure dialogs must be suppressed because the stream
     * is in a background lifecycle state or already exiting.
     */
    public synchronized boolean shouldSuppressDisconnectError() {
        return state == State.BACKGROUND_GRACE
                || state == State.BACKGROUND_STOPPING
                || state == State.BACKGROUND_SUSPENDED
                || state == State.EXITING;
    }

    /**
     * Called when the stream connection finishes establishing and begins active streaming.
     */
    public synchronized Action onConnectionStarted() {
        if (state == State.CONNECTING || state == State.RESUMING) {
            state = State.ACTIVE;
            pendingForegroundResume = false;
            backgroundedAtMs = 0L;
            graceStartedAtMs = 0L;
            suspendedAtMs = 0L;
        }
        return Action.NONE;
    }

    /**
     * Called when the stream activity moves to background (not finishing, not PiP, not config change).
     */
    public synchronized Action onEnterBackground() {
        long now = clock.nowMs();
        switch (state) {
            case ACTIVE:
                state = State.BACKGROUND_GRACE;
                pendingForegroundResume = false;
                backgroundedAtMs = now;
                graceStartedAtMs = now;
                return Action.ENTER_BACKGROUND_GRACE;

            case CONNECTING:
            case RESUMING:
                state = State.BACKGROUND_STOPPING;
                pendingForegroundResume = false;
                backgroundedAtMs = now;
                graceStartedAtMs = 0L;
                return Action.STOP_CONNECTION;

            case BACKGROUND_STOPPING:
                // User returned briefly during teardown and backgrounded again before stop completed.
                pendingForegroundResume = false;
                return Action.NONE;

            case ERROR_OVERLAY:
                state = State.BACKGROUND_SUSPENDED;
                pendingForegroundResume = false;
                suspendedAtMs = now;
                if (backgroundedAtMs == 0L) {
                    backgroundedAtMs = now;
                }
                return Action.NONE;

            case BACKGROUND_GRACE:
            case BACKGROUND_SUSPENDED:
            case EXITING:
            default:
                return Action.NONE;
        }
    }

    /**
     * Called when the 20-second Tier 1 grace timer expires while still in background.
     */
    public synchronized Action onGraceTimeout() {
        if (state != State.BACKGROUND_GRACE) {
            return Action.NONE;
        }
        state = State.BACKGROUND_STOPPING;
        pendingForegroundResume = false;
        graceStartedAtMs = 0L;
        return Action.STOP_CONNECTION;
    }

    /**
     * Called strictly AFTER {@code NvConnection.stop()} has finished joining all native C threads.
     */
    public synchronized Action onStopComplete() {
        if (state != State.BACKGROUND_STOPPING) {
            return Action.NONE;
        }
        long now = clock.nowMs();
        if (pendingForegroundResume) {
            pendingForegroundResume = false;
            long elapsedSinceBg = backgroundedAtMs > 0L ? Math.max(0L, now - backgroundedAtMs) : 0L;
            if (elapsedSinceBg > autoResumeTtlMs) {
                state = State.EXITING;
                return Action.EXIT;
            }
            state = State.RESUMING;
            return Action.START_AUTO_RESUME;
        }
        state = State.BACKGROUND_SUSPENDED;
        suspendedAtMs = now;
        return Action.NONE;
    }

    /**
     * Called when the stream activity returns to the foreground.
     */
    public synchronized Action onEnterForeground() {
        long now = clock.nowMs();
        switch (state) {
            case BACKGROUND_GRACE: {
                long elapsedGrace = graceStartedAtMs > 0L ? Math.max(0L, now - graceStartedAtMs) : 0L;
                graceStartedAtMs = 0L;
                if (elapsedGrace <= graceTimeoutMs) {
                    state = State.ACTIVE;
                    backgroundedAtMs = 0L;
                    pendingForegroundResume = false;
                    return Action.RESUME_FROM_GRACE;
                }
                // Process was frozen/dozed past the grace window before the Handler timer fired.
                // Tear down the stale connection first and serialize resume/exit on onStopComplete().
                state = State.BACKGROUND_STOPPING;
                pendingForegroundResume = true;
                return Action.STOP_CONNECTION;
            }

            case BACKGROUND_STOPPING:
                // Hard invariant: never start a new connection while prior stop is still running.
                pendingForegroundResume = true;
                return Action.WAIT_FOR_STOP_THEN_RESUME;

            case BACKGROUND_SUSPENDED: {
                long elapsedSuspended = suspendedAtMs > 0L ? Math.max(0L, now - suspendedAtMs) : 0L;
                if (elapsedSuspended > autoResumeTtlMs) {
                    state = State.EXITING;
                    pendingForegroundResume = false;
                    return Action.EXIT;
                }
                state = State.RESUMING;
                pendingForegroundResume = false;
                return Action.START_AUTO_RESUME;
            }

            case CONNECTING:
            case ACTIVE:
            case RESUMING:
            case ERROR_OVERLAY:
            case EXITING:
            default:
                return Action.NONE;
        }
    }

    /**
     * Called when {@code connectionTerminated(errorCode)} fires for the current connection generation.
     */
    public synchronized Action onConnectionTerminated(boolean graceful) {
        switch (state) {
            case BACKGROUND_GRACE:
                // Suppress error dialog; tear down cleanly so returning to foreground auto-resumes.
                state = State.BACKGROUND_STOPPING;
                pendingForegroundResume = false;
                graceStartedAtMs = 0L;
                return Action.STOP_CONNECTION;

            case BACKGROUND_STOPPING:
            case BACKGROUND_SUSPENDED:
            case EXITING:
                return Action.NONE;

            case RESUMING:
                state = State.ERROR_OVERLAY;
                pendingForegroundResume = false;
                return Action.SHOW_RESUME_ERROR_OVERLAY;

            case ACTIVE:
            case CONNECTING:
                state = State.EXITING;
                pendingForegroundResume = false;
                return graceful ? Action.EXIT : Action.SHOW_FOREGROUND_ERROR;

            case ERROR_OVERLAY:
            default:
                return Action.NONE;
        }
    }

    /**
     * Called when a fatal stage/route error occurs during connection or auto-resume.
     */
    public synchronized Action onResumeFatalError() {
        switch (state) {
            case RESUMING:
                state = State.ERROR_OVERLAY;
                pendingForegroundResume = false;
                return Action.SHOW_RESUME_ERROR_OVERLAY;

            case BACKGROUND_GRACE:
                state = State.BACKGROUND_STOPPING;
                pendingForegroundResume = false;
                graceStartedAtMs = 0L;
                return Action.STOP_CONNECTION;

            case BACKGROUND_STOPPING:
            case BACKGROUND_SUSPENDED:
            case ERROR_OVERLAY:
            case EXITING:
                return Action.NONE;

            case CONNECTING:
            case ACTIVE:
            default:
                state = State.EXITING;
                pendingForegroundResume = false;
                return Action.SHOW_FOREGROUND_ERROR;
        }
    }

    /**
     * Fallback when Tier 1 local decoder recreation fails on a device ROM after surface return:
     * transitions cleanly through serialized teardown into Tier 2 auto-resume.
     */
    public synchronized Action onGraceResumeDecoderFailed() {
        if (state != State.ACTIVE) {
            return Action.NONE;
        }
        state = State.BACKGROUND_STOPPING;
        pendingForegroundResume = true;
        backgroundedAtMs = clock.nowMs();
        return Action.STOP_CONNECTION;
    }

    /**
     * Called when the user taps Retry on the in-place error overlay.
     */
    public synchronized Action onUserRetry() {
        if (state != State.ERROR_OVERLAY) {
            return Action.NONE;
        }
        state = State.RESUMING;
        pendingForegroundResume = false;
        return Action.START_AUTO_RESUME;
    }

    /**
     * Called when the user explicitly chooses Exit Stream / Back-exit or the activity finishes.
     */
    public synchronized Action onUserExit() {
        if (state == State.EXITING) {
            return Action.NONE;
        }
        state = State.EXITING;
        pendingForegroundResume = false;
        graceStartedAtMs = 0L;
        return Action.EXIT;
    }
}
