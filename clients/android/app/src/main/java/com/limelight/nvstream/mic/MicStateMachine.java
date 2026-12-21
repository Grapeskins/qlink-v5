package com.limelight.nvstream.mic;

import com.limelight.nvstream.mic.MicProtocol.MicMode;
import com.limelight.nvstream.mic.MicProtocol.MicUiState;

/**
 * Deterministic state machine for client-side microphone forwarding:
 * - Supports {@code Auto} (on-demand + hold grace window), {@code Manual}, and {@code Off} modes
 * - Enforces Android foreground-only capture ({@code foregroundActive})
 * - Handles host {@code driver_ready}, {@code mic_enabled}, mute overrides, capture errors,
 *   and one-shot {@code RECORD_AUDIO} permission prompting without retry spam.
 */
public class MicStateMachine {

    /**
     * Immutable snapshot of the current microphone state for UI and telemetry.
     */
    public static final class StatusSnapshot {
        public final boolean supported;
        public final boolean hostEnabled;
        public final boolean driverReady;
        public final boolean autoTrigger;
        public final boolean wsConnected;
        public final boolean foregroundActive;
        public final boolean hostDemanded;
        public final boolean holdActive;
        public final boolean capturing;
        public final boolean muted;
        public final boolean hasPermission;
        public final boolean permissionDenied;
        public final boolean captureError;
        public final float inputLevel;
        public final MicMode mode;
        public final MicUiState uiState;

        public StatusSnapshot(boolean supported, boolean hostEnabled, boolean driverReady,
                              boolean autoTrigger, boolean wsConnected, boolean foregroundActive,
                              boolean hostDemanded, boolean holdActive, boolean capturing,
                              boolean muted, boolean hasPermission, boolean permissionDenied,
                              boolean captureError, float inputLevel, MicMode mode,
                              MicUiState uiState) {
            this.supported = supported;
            this.hostEnabled = hostEnabled;
            this.driverReady = driverReady;
            this.autoTrigger = autoTrigger;
            this.wsConnected = wsConnected;
            this.foregroundActive = foregroundActive;
            this.hostDemanded = hostDemanded;
            this.holdActive = holdActive;
            this.capturing = capturing;
            this.muted = muted;
            this.hasPermission = hasPermission;
            this.permissionDenied = permissionDenied;
            this.captureError = captureError;
            this.inputLevel = inputLevel;
            this.mode = mode;
            this.uiState = uiState;
        }
    }

    private boolean supported = false;
    private boolean hostEnabled = false;
    private boolean driverReady = false;
    private boolean autoTrigger = false;
    private boolean wsConnected = false;
    private boolean foregroundActive = false;

    private MicMode mode;
    private boolean muted = false;
    private boolean manualActive = false;
    private boolean hasPermission = false;
    private boolean permissionDenied = false;
    private boolean permissionRequestPending = false;
    private boolean captureError = false;

    private boolean hostDemanded = false;
    private boolean holdActive = false;
    private long holdUntilMs = 0L;

    public MicStateMachine(MicMode initialMode) {
        this.mode = initialMode != null ? initialMode : MicMode.AUTO;
    }

    public synchronized void setHostCaps(boolean supported, boolean hostEnabled,
                                         boolean driverReady, boolean autoTrigger) {
        this.supported = supported;
        this.hostEnabled = hostEnabled;
        this.driverReady = driverReady;
        this.autoTrigger = autoTrigger;
        if (!supported || !hostEnabled) {
            this.hostDemanded = false;
            this.holdActive = false;
            this.captureError = false;
        }
    }

    public synchronized void setStatusState(String statusState) {
        if ("driver_missing".equals(statusState)) {
            this.driverReady = false;
        } else if ("streaming".equals(statusState) || "idle".equals(statusState)) {
            this.driverReady = true;
        }
    }

    public synchronized void setWsConnected(boolean connected) {
        this.wsConnected = connected;
        if (!connected) {
            this.hostDemanded = false;
            this.holdActive = false;
            this.captureError = false;
        }
    }

    public synchronized void setForegroundActive(boolean foregroundActive) {
        this.foregroundActive = foregroundActive;
        if (!foregroundActive) {
            this.holdActive = false;
            this.captureError = false;
        }
    }

    public synchronized void setMode(MicMode nextMode) {
        MicMode normalized = nextMode != null ? nextMode : MicMode.AUTO;
        if (this.mode == normalized) {
            return;
        }
        this.mode = normalized;
        if (normalized != MicMode.MANUAL) {
            this.manualActive = false;
        }
        if (normalized != MicMode.OFF) {
            this.muted = false;
        }
        this.holdActive = false;
        this.captureError = false;
    }

    public synchronized void toggleMuteOrManual() {
        if (permissionDenied && !hasPermission) {
            // Explicit user interaction clears the denial latch so permission can be requested again.
            permissionDenied = false;
            muted = false;
            if (mode == MicMode.MANUAL) {
                manualActive = true;
            } else if (mode == MicMode.OFF) {
                mode = MicMode.MANUAL;
                manualActive = true;
            }
            return;
        }
        if (mode == MicMode.MANUAL) {
            if (muted) {
                muted = false;
                manualActive = true;
            } else {
                manualActive = !manualActive;
            }
            captureError = false;
            return;
        }
        if (mode == MicMode.OFF) {
            mode = MicMode.MANUAL;
            muted = false;
            manualActive = true;
            captureError = false;
            return;
        }
        muted = !muted;
        if (!muted) {
            captureError = false;
        }
    }

    public synchronized void setMuted(boolean muted) {
        this.muted = muted;
        if (!muted) {
            this.captureError = false;
        }
    }

    public synchronized void setPermissionGranted(boolean granted) {
        this.hasPermission = granted;
        if (granted) {
            this.permissionDenied = false;
            this.permissionRequestPending = false;
            this.captureError = false;
        }
    }

    public synchronized void onPermissionRequestDispatched() {
        this.permissionRequestPending = true;
    }

    public synchronized void onPermissionResult(boolean granted) {
        this.permissionRequestPending = false;
        this.hasPermission = granted;
        this.permissionDenied = !granted;
        if (granted) {
            this.captureError = false;
        }
    }

    public synchronized void setCaptureError(boolean failed) {
        this.captureError = failed;
    }

    public synchronized void onHostDemand(boolean active, long holdHintMs, long nowMs) {
        boolean wasDemanded = this.hostDemanded;
        this.hostDemanded = active;
        if (active) {
            this.holdActive = false;
        } else if (wasDemanded && holdHintMs > 0L && mode == MicMode.AUTO && foregroundActive) {
            this.holdActive = true;
            this.holdUntilMs = nowMs + holdHintMs;
        } else {
            this.holdActive = false;
        }
    }

    private void expireHoldIfNeeded(long nowMs) {
        if (holdActive && nowMs >= holdUntilMs) {
            holdActive = false;
        }
    }

    /**
     * Returns true when capture is logically demanded/enabled by host + mode + foreground state,
     * prior to checking Android {@code RECORD_AUDIO} permission or capture device availability.
     */
    private boolean wantsRawCaptureLocked(long nowMs) {
        expireHoldIfNeeded(nowMs);
        if (!supported || !hostEnabled || !driverReady || !wsConnected || !foregroundActive || muted) {
            return false;
        }
        switch (mode) {
            case AUTO:
                return hostDemanded || holdActive;
            case MANUAL:
                return manualActive;
            case OFF:
            default:
                return false;
        }
    }

    /**
     * Returns true when capture wants to start and we should ask the user for {@code RECORD_AUDIO}
     * permission (exactly once per user action / session, never spamming if already denied).
     */
    public synchronized boolean shouldRequestPermission(long nowMs) {
        return wantsRawCaptureLocked(nowMs)
                && !hasPermission
                && !permissionDenied
                && !permissionRequestPending;
    }

    /**
     * Returns true when capture is logically demanded/active with permission granted,
     * independent of transient {@code captureError} backoff state.
     */
    public synchronized boolean isCaptureWanted(long nowMs) {
        boolean wants = wantsRawCaptureLocked(nowMs);
        if (!wants) {
            captureError = false;
            return false;
        }
        return hasPermission;
    }

    /**
     * Evaluates whether {@code AudioRecord} capture should currently be running at {@code nowMs}.
     */
    public synchronized boolean evaluateCapture(long nowMs) {
        return isCaptureWanted(nowMs) && !captureError;
    }

    /**
     * Returns remaining milliseconds until the hold grace window expires, or {@code -1} if inactive.
     */
    public synchronized long nextHoldExpiryDelayMs(long nowMs) {
        expireHoldIfNeeded(nowMs);
        if (!holdActive) {
            return -1L;
        }
        return Math.max(0L, holdUntilMs - nowMs);
    }

    public synchronized MicMode getMode() {
        return mode;
    }

    public synchronized StatusSnapshot snapshot(long nowMs, float inputLevel) {
        boolean wantsRaw = wantsRawCaptureLocked(nowMs);
        if (!wantsRaw) {
            captureError = false;
        }
        boolean capturing = wantsRaw && hasPermission && !captureError;
        float clampedLevel = capturing ? Math.max(0.0f, Math.min(1.0f, inputLevel)) : 0.0f;

        MicUiState uiState;
        if (!supported) {
            uiState = MicUiState.UNAVAILABLE;
        } else if (!hostEnabled || mode == MicMode.OFF) {
            uiState = MicUiState.DISABLED;
        } else if (!driverReady) {
            uiState = MicUiState.DRIVER_UNAVAILABLE;
        } else if (wantsRaw && !hasPermission && permissionDenied) {
            uiState = MicUiState.PERMISSION_REQUIRED;
        } else if (muted && (hostDemanded || holdActive || mode == MicMode.MANUAL)) {
            uiState = MicUiState.MUTED;
        } else if (wantsRaw && captureError) {
            uiState = MicUiState.ERROR;
        } else if (capturing) {
            uiState = (mode == MicMode.MANUAL) ? MicUiState.MANUAL_ACTIVE : MicUiState.DEMANDED_ACTIVE;
        } else {
            uiState = MicUiState.IDLE;
        }

        return new StatusSnapshot(
                supported,
                hostEnabled,
                driverReady,
                autoTrigger,
                wsConnected,
                foregroundActive,
                hostDemanded,
                holdActive,
                capturing,
                muted,
                hasPermission,
                permissionDenied,
                captureError,
                clampedLevel,
                mode,
                uiState
        );
    }
}
