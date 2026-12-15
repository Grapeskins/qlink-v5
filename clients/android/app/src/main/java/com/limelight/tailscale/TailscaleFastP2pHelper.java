package com.limelight.tailscale;

import com.limelight.network.MeshRoute;

import java.util.Collection;
import java.util.LinkedHashSet;
import java.util.Locale;
import java.util.Map;
import java.util.Set;

/**
 * Pure Java state and policy helpers for Android Fast-P2P UX:
 * - Warmup peer CSV formatting & waitForDirect timeout clamping
 * - 2-second direct-optimization grace window & plain device-card badge resolution
 * - Pre-launch relay bitrate cap (without modifying persisted settings) &
 *   mid-stream automatic upgrade recovery with manual-override suppression.
 */
public final class TailscaleFastP2pHelper {
    public static final long DIRECT_OPTIMIZATION_GRACE_MS = 2000L;
    public static final int PRE_LAUNCH_WAIT_DIRECT_MS = 1500;
    public static final int MAX_WAIT_DIRECT_TIMEOUT_MS = 3000;
    public static final int RELAY_SAFE_BITRATE_KBPS = 6000;
    public static final long DIRECT_UPGRADE_DEBOUNCE_MS = 1000L;
    public static final int MAX_AUTO_RESTORE_ATTEMPTS = 2;

    private TailscaleFastP2pHelper() {
    }

    /**
     * Plain user-facing status badge kinds for the device browser card.
     */
    public enum CardBadgeKind {
        ONLINE_LAN,
        ONLINE_DIRECT,
        OPTIMIZING_DIRECT,
        ONLINE_RELAY_LIMITED,
        ONLINE_WAN,
        ONLINE_GENERIC,
        RECONNECTING,
        CONNECTING,
        OFFLINE
    }

    /**
     * Formats a collection of Tailscale peer IPs into a deduplicated, trimmed CSV string
     * for {@code Client.warmupPeers(String)}.
     */
    public static String formatWarmupIpsCsv(Collection<String> ips) {
        if (ips == null || ips.isEmpty()) {
            return "";
        }
        Set<String> deduped = new LinkedHashSet<>();
        for (String raw : ips) {
            if (raw == null) {
                continue;
            }
            String trimmed = raw.trim();
            if (!trimmed.isEmpty()) {
                deduped.add(trimmed);
            }
        }
        if (deduped.isEmpty()) {
            return "";
        }
        StringBuilder sb = new StringBuilder();
        for (String ip : deduped) {
            if (sb.length() > 0) {
                sb.append(',');
            }
            sb.append(ip);
        }
        return sb.toString();
    }

    /**
     * Clamps {@code waitForDirect} timeout to the bounded [0, 3000] ms contract.
     */
    public static int clampWaitDirectTimeoutMs(int timeoutMs) {
        if (timeoutMs < 0) {
            return 0;
        }
        return Math.min(timeoutMs, MAX_WAIT_DIRECT_TIMEOUT_MS);
    }

    /**
     * Resolves the current connection mode ("direct", "relay", or "idle") for a peer IP
     * from a {@link TailscaleState} snapshot.
     */
    public static String resolvePeerConnectionMode(TailscaleState state, String peerIp) {
        if (state == null || peerIp == null) {
            return TailscaleState.MODE_IDLE;
        }
        String safeIp = peerIp.trim();
        if (safeIp.isEmpty()) {
            return TailscaleState.MODE_IDLE;
        }
        for (TailscaleState.Peer peer : state.peers) {
            if (peer != null && safeIp.equals(peer.ip)) {
                if (peer.isDirect()) {
                    return TailscaleState.MODE_DIRECT;
                }
                if (peer.isRelay()) {
                    return TailscaleState.MODE_RELAY;
                }
                if (safeIp.equals(state.targetIp)) {
                    String topMode = normalizeMode(state.connectionMode);
                    if (TailscaleState.MODE_DIRECT.equals(topMode) || TailscaleState.MODE_RELAY.equals(topMode)) {
                        return topMode;
                    }
                }
                if (!peer.relay.isEmpty()) {
                    return TailscaleState.MODE_RELAY;
                }
                return normalizeMode(peer.connectionMode);
            }
        }
        if (safeIp.equals(state.targetIp)) {
            String topMode = normalizeMode(state.connectionMode);
            if (!topMode.isEmpty()) {
                return topMode;
            }
        }
        return TailscaleState.MODE_IDLE;
    }

    public static String normalizeMode(String mode) {
        if (mode == null) {
            return TailscaleState.MODE_IDLE;
        }
        String trimmed = mode.trim().toLowerCase(Locale.ROOT);
        return trimmed.isEmpty() ? TailscaleState.MODE_IDLE : trimmed;
    }

    /**
     * Extends a monotonic grace deadline by {@link #DIRECT_OPTIMIZATION_GRACE_MS} without
     * moving an already-later deadline backward.
     */
    public static long computeGraceDeadlineMs(long currentDeadlineMs, long nowMs) {
        long candidate = nowMs + DIRECT_OPTIMIZATION_GRACE_MS;
        return Math.max(currentDeadlineMs, candidate);
    }

    /**
     * Records per-peer grace deadlines for the specified Tailscale IPs without touching
     * unrelated peers or any global resume deadline.
     */
    public static void recordPeerGraceDeadlines(Map<String, Long> peerGraceDeadlines,
                                                Collection<String> ips,
                                                long nowMs) {
        if (peerGraceDeadlines == null || ips == null || ips.isEmpty()) {
            return;
        }
        long nextDeadline = nowMs + DIRECT_OPTIMIZATION_GRACE_MS;
        for (String raw : ips) {
            if (raw == null) {
                continue;
            }
            String trimmed = raw.trim();
            if (!trimmed.isEmpty()) {
                Long existing = peerGraceDeadlines.get(trimmed);
                long updated = existing != null ? Math.max(existing, nextDeadline) : nextDeadline;
                peerGraceDeadlines.put(trimmed, updated);
            }
        }
    }

    /**
     * Computes the effective grace deadline for a peer from the global resume/start deadline
     * and that peer's own warmup grace deadline.
     */
    public static long resolveEffectiveGraceDeadlineMs(long globalGraceUntilMs, Long peerGraceUntilMs) {
        long deadline = Math.max(0L, globalGraceUntilMs);
        if (peerGraceUntilMs != null && peerGraceUntilMs > deadline) {
            deadline = peerGraceUntilMs;
        }
        return deadline;
    }

    /**
     * Resolves the Tailscale peer IP for a stream target address while preventing stale
     * Tailscale {@code hostRoutes} from misclassifying direct LAN or WAN IP launches.
     */
    public static String resolveTailscaleTargetIp(String hostAddress,
                                                  boolean hostRouteIsTailscale,
                                                  boolean isLoopbackTargetForUuid,
                                                  String activeTargetIp,
                                                  String persistedTailscaleIp) {
        String safeActive = activeTargetIp != null ? activeTargetIp.trim() : "";
        String safePersisted = persistedTailscaleIp != null ? persistedTailscaleIp.trim() : "";

        if (TailscaleState.isTailscaleIp(hostAddress)) {
            return hostAddress.trim();
        }
        if (TailscaleState.isLoopbackAddress(hostAddress)) {
            if (isLoopbackTargetForUuid && !safeActive.isEmpty()) {
                return safeActive;
            }
            if (!safePersisted.isEmpty()) {
                return safePersisted;
            }
            return safeActive;
        }
        if (TailscaleState.isLanAddress(hostAddress) || isNumericIpLiteral(hostAddress)) {
            return "";
        }
        if (hostRouteIsTailscale && !safePersisted.isEmpty()) {
            return safePersisted;
        }
        return "";
    }

    /**
     * Returns true when {@code hostAddress} is a numeric IPv4 or IPv6 literal (with optional brackets).
     */
    public static boolean isNumericIpLiteral(String hostAddress) {
        if (hostAddress == null) {
            return false;
        }
        String trimmed = hostAddress.trim();
        if (trimmed.startsWith("[") && trimmed.endsWith("]") && trimmed.length() >= 2) {
            trimmed = trimmed.substring(1, trimmed.length() - 1);
        }
        if (trimmed.isEmpty()) {
            return false;
        }
        if (trimmed.indexOf(':') >= 0) {
            // IPv6 literal (hex digits, colons, optional dots/zone)
            for (int i = 0; i < trimmed.length(); i++) {
                char c = trimmed.charAt(i);
                if (c == '%') {
                    break;
                }
                boolean hex = (c >= '0' && c <= '9')
                        || (c >= 'a' && c <= 'f')
                        || (c >= 'A' && c <= 'F');
                if (!hex && c != ':' && c != '.') {
                    return false;
                }
            }
            return true;
        }
        String[] parts = trimmed.split("\\.", -1);
        if (parts.length != 4) {
            return false;
        }
        for (int i = 0; i < 4; i++) {
            if (parts[i].isEmpty() || parts[i].length() > 3) {
                return false;
            }
            int val = 0;
            for (int j = 0; j < parts[i].length(); j++) {
                char c = parts[i].charAt(j);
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

    /**
     * Returns true when a manual-video failure should immediately terminate automatic
     * bitrate restore attempts for this session instead of retrying.
     */
    public static boolean isNonRetryableManualVideoFailure(String errorReason, boolean permanentUnavailable) {
        if (permanentUnavailable) {
            return true;
        }
        if (errorReason == null) {
            return false;
        }
        return "encoder_rejected".equals(errorReason)
                || "invalid_video_settings".equals(errorReason)
                || "host_video_limit".equals(errorReason)
                || "stale_session".equals(errorReason)
                || "unavailable".equals(errorReason);
    }

    /**
     * Returns true while {@code nowMs} is strictly before the active grace deadline.
     */
    public static boolean isInDirectOptimizationGrace(long graceUntilMs, long nowMs) {
        return graceUntilMs > 0L && nowMs < graceUntilMs;
    }

    /**
     * Returns remaining milliseconds in the grace window, or 0 if expired/inactive.
     */
    public static long remainingGraceMs(long graceUntilMs, long nowMs) {
        return (graceUntilMs > 0L && nowMs < graceUntilMs) ? (graceUntilMs - nowMs) : 0L;
    }

    /**
     * Resolves the plain user-facing badge for a device card, hiding transient DERP relay
     * behind "Optimizing direct link..." during the 2-second grace window.
     */
    public static CardBadgeKind resolveCardBadge(boolean online,
                                                 boolean offline,
                                                 boolean reconnectingViaTailscale,
                                                 TailscaleState.HostRoute route,
                                                 boolean inDirectGrace) {
        if (online) {
            TailscaleState.HostRoute effective = route != null ? route : TailscaleState.HostRoute.NONE;
            switch (effective) {
                case LAN:
                    return CardBadgeKind.ONLINE_LAN;
                case TAILSCALE_DIRECT:
                    return CardBadgeKind.ONLINE_DIRECT;
                case TAILSCALE_RELAY:
                    return inDirectGrace
                            ? CardBadgeKind.OPTIMIZING_DIRECT
                            : CardBadgeKind.ONLINE_RELAY_LIMITED;
                case WAN:
                    return CardBadgeKind.ONLINE_WAN;
                default:
                    return CardBadgeKind.ONLINE_GENERIC;
            }
        }
        if (offline) {
            return CardBadgeKind.OFFLINE;
        }
        return reconnectingViaTailscale ? CardBadgeKind.RECONNECTING : CardBadgeKind.CONNECTING;
    }

    /**
     * Computes the session-only bitrate cap for confirmed DERP relay streams.
     */
    public static int computeRelayCappedBitrateKbps(int userRemoteBitrateKbps) {
        if (userRemoteBitrateKbps <= 0) {
            return RELAY_SAFE_BITRATE_KBPS;
        }
        return Math.min(userRemoteBitrateKbps, RELAY_SAFE_BITRATE_KBPS);
    }

    /**
     * Pre-launch relay bitrate decision.
     */
    public static final class PreLaunchResult {
        public final int launchBitrateKbps;
        public final boolean capped;
        public final int savedTargetRemoteBitrateKbps;

        public PreLaunchResult(int launchBitrateKbps, boolean capped, int savedTargetRemoteBitrateKbps) {
            this.launchBitrateKbps = launchBitrateKbps;
            this.capped = capped;
            this.savedTargetRemoteBitrateKbps = savedTargetRemoteBitrateKbps;
        }
    }

    /**
     * Action the streaming activity should take when observing a Tailscale peer mode update.
     */
    public enum DirectObservationAction {
        NONE,
        SCHEDULE_DEBOUNCE,
        CANCEL_DEBOUNCE
    }

    /**
     * Per-stream state machine tracking relay bitrate capping, 1-second debounced
     * upgrade recovery from relay -> direct, and manual user override suppression.
     */
    public static final class RelayBitrateSession {
        private boolean relayBitrateCapped = false;
        private int savedTargetRemoteBitrateKbps = 0;
        private int activeSessionBitrateKbps = 0;
        private boolean userManuallyAdjustedBitrate = false;
        private boolean directUpgradePendingDebounce = false;
        private boolean restoreWaitingForManualVideo = false;
        private boolean restoreInFlight = false;
        private int restoreAttempts = 0;

        public synchronized void initSessionBitrate(int initialBitrateKbps) {
            this.activeSessionBitrateKbps = initialBitrateKbps;
        }

        /**
         * Evaluates pre-launch bitrate cap after {@code waitForDirect} settles.
         * Never mutates persisted preferences; only determines the session launch bitrate.
         */
        public synchronized PreLaunchResult evaluatePreLaunch(boolean isOverlayRoute,
                                                              String connectionMode,
                                                              int userRemoteBitrateKbps) {
            this.userManuallyAdjustedBitrate = false;
            this.directUpgradePendingDebounce = false;
            this.restoreWaitingForManualVideo = false;
            this.restoreInFlight = false;
            this.restoreAttempts = 0;
            this.savedTargetRemoteBitrateKbps = userRemoteBitrateKbps;

            String normalizedMode = normalizeMode(connectionMode);
            if (isOverlayRoute && TailscaleState.MODE_RELAY.equals(normalizedMode)) {
                int cappedBitrate = computeRelayCappedBitrateKbps(userRemoteBitrateKbps);
                if (userRemoteBitrateKbps > RELAY_SAFE_BITRATE_KBPS && cappedBitrate < userRemoteBitrateKbps) {
                    this.relayBitrateCapped = true;
                    this.activeSessionBitrateKbps = cappedBitrate;
                    return new PreLaunchResult(cappedBitrate, true, userRemoteBitrateKbps);
                }
            }

            this.relayBitrateCapped = false;
            this.activeSessionBitrateKbps = userRemoteBitrateKbps;
            return new PreLaunchResult(userRemoteBitrateKbps, false, userRemoteBitrateKbps);
        }

        /**
         * Evaluates pre-launch relay capping from a normalized {@link MeshRoute} decision
         * so any overlay provider (Tailscale, EasyTier, etc.) receives identical protection.
         */
        public synchronized PreLaunchResult evaluatePreLaunch(MeshRoute normalizedRoute,
                                                              String connectionMode,
                                                              int userRemoteBitrateKbps) {
            return evaluatePreLaunch(isOverlayRoute(normalizedRoute), connectionMode, userRemoteBitrateKbps);
        }

        public synchronized boolean shouldObserveDirectUpgrade() {
            return relayBitrateCapped
                    && !userManuallyAdjustedBitrate
                    && !restoreInFlight
                    && restoreAttempts < MAX_AUTO_RESTORE_ATTEMPTS;
        }

        /**
         * Processes a peer connection mode update during an active stream.
         */
        public synchronized DirectObservationAction onPeerConnectionModeObserved(String connectionMode) {
            if (!shouldObserveDirectUpgrade()) {
                if (directUpgradePendingDebounce) {
                    directUpgradePendingDebounce = false;
                    return DirectObservationAction.CANCEL_DEBOUNCE;
                }
                return DirectObservationAction.NONE;
            }
            String normalizedMode = normalizeMode(connectionMode);
            if (TailscaleState.MODE_DIRECT.equals(normalizedMode)) {
                if (!directUpgradePendingDebounce && !restoreWaitingForManualVideo) {
                    directUpgradePendingDebounce = true;
                    return DirectObservationAction.SCHEDULE_DEBOUNCE;
                }
                return DirectObservationAction.NONE;
            }
            restoreWaitingForManualVideo = false;
            if (directUpgradePendingDebounce) {
                directUpgradePendingDebounce = false;
                return DirectObservationAction.CANCEL_DEBOUNCE;
            }
            return DirectObservationAction.NONE;
        }

        /**
         * Called when the 1-second stable-direct debounce expires.
         * Returns the target bitrate (kbps) to restore via manual-video, or 0 if no restore should be sent yet.
         */
        public synchronized int onDirectDebounceElapsed(String currentConnectionMode,
                                                        boolean manualVideoAvailable) {
            directUpgradePendingDebounce = false;
            if (!relayBitrateCapped
                    || userManuallyAdjustedBitrate
                    || restoreInFlight
                    || restoreAttempts >= MAX_AUTO_RESTORE_ATTEMPTS) {
                return 0;
            }
            if (!TailscaleState.MODE_DIRECT.equals(normalizeMode(currentConnectionMode))) {
                return 0;
            }
            if (!manualVideoAvailable) {
                restoreWaitingForManualVideo = true;
                return 0;
            }
            restoreWaitingForManualVideo = false;
            restoreInFlight = true;
            restoreAttempts++;
            return savedTargetRemoteBitrateKbps;
        }

        /**
         * Called when {@code ManualVideoController} becomes available after a debounced direct
         * upgrade was already waiting for it.
         * Returns the target bitrate (kbps) to restore, or 0 if nothing is pending.
         */
        public synchronized int onManualVideoBecameAvailable(String currentConnectionMode) {
            if (!restoreWaitingForManualVideo) {
                return 0;
            }
            restoreWaitingForManualVideo = false;
            if (!relayBitrateCapped
                    || userManuallyAdjustedBitrate
                    || restoreInFlight
                    || restoreAttempts >= MAX_AUTO_RESTORE_ATTEMPTS) {
                return 0;
            }
            if (!TailscaleState.MODE_DIRECT.equals(normalizeMode(currentConnectionMode))) {
                return 0;
            }
            restoreInFlight = true;
            restoreAttempts++;
            return savedTargetRemoteBitrateKbps;
        }

        /**
         * Confirms that the host applied the auto-restored bitrate.
         * Returns true if this completed an automatic relay-to-direct quality restore.
         */
        public synchronized boolean onManualVideoBitrateApplied() {
            if (!restoreInFlight || userManuallyAdjustedBitrate) {
                restoreInFlight = false;
                return false;
            }
            restoreInFlight = false;
            relayBitrateCapped = false;
            activeSessionBitrateKbps = savedTargetRemoteBitrateKbps;
            return true;
        }

        /**
         * Handles the case where {@code ManualVideoController.requestSettings()} did not schedule
         * a host update (for example, host encoder bitrate already matched the mapped target budget
         * or the controller rejected the request synchronously). Ensures {@code restoreInFlight}
         * never remains stuck true.
         */
        public synchronized void onManualVideoRestoreNotScheduled(boolean alreadyAtTarget) {
            restoreInFlight = false;
            restoreWaitingForManualVideo = false;
            relayBitrateCapped = false;
            if (alreadyAtTarget && !userManuallyAdjustedBitrate && savedTargetRemoteBitrateKbps > 0) {
                activeSessionBitrateKbps = savedTargetRemoteBitrateKbps;
            }
        }

        /**
         * Clears in-flight state if the automatic manual-video restore failed or is unsupported.
         */
        public synchronized void onManualVideoRestoreFailed(boolean permanentUnavailable) {
            onManualVideoRestoreFailed(permanentUnavailable, null);
        }

        /**
         * Clears in-flight state and terminates retries when the failure is non-retryable or
         * the maximum retry count has been exhausted.
         */
        public synchronized void onManualVideoRestoreFailed(boolean permanentUnavailable, String errorReason) {
            restoreInFlight = false;
            restoreWaitingForManualVideo = false;
            if (isNonRetryableManualVideoFailure(errorReason, permanentUnavailable)
                    || restoreAttempts >= MAX_AUTO_RESTORE_ATTEMPTS) {
                relayBitrateCapped = false;
            }
        }

        /**
         * Records that the user touched or committed the manual bitrate SeekBar.
         * Immediately suppresses any pending or future automatic bitrate restore for this session.
         *
         * @param committedBitrateKbps > 0 when the user committed a new value, or 0 on touch start.
         * @return true if a debounced auto-restore was pending and should be cancelled.
         */
        public synchronized boolean onUserManualBitrateInteraction(int committedBitrateKbps) {
            userManuallyAdjustedBitrate = true;
            relayBitrateCapped = false;
            restoreWaitingForManualVideo = false;
            restoreInFlight = false;
            if (committedBitrateKbps > 0) {
                activeSessionBitrateKbps = committedBitrateKbps;
            }
            boolean hadPending = directUpgradePendingDebounce;
            directUpgradePendingDebounce = false;
            return hadPending;
        }

        /**
         * Cancels pending debounce/waiting states when the activity pauses without losing
         * the capped/manual flags if the activity later resumes.
         */
        public synchronized void onActivityPaused() {
            directUpgradePendingDebounce = false;
            restoreWaitingForManualVideo = false;
        }

        public synchronized void reset() {
            relayBitrateCapped = false;
            savedTargetRemoteBitrateKbps = 0;
            activeSessionBitrateKbps = 0;
            userManuallyAdjustedBitrate = false;
            directUpgradePendingDebounce = false;
            restoreWaitingForManualVideo = false;
            restoreInFlight = false;
            restoreAttempts = 0;
        }

        public synchronized int getRestoreAttempts() {
            return restoreAttempts;
        }

        public synchronized boolean isRelayBitrateCapped() {
            return relayBitrateCapped;
        }

        public synchronized int getSavedTargetRemoteBitrateKbps() {
            return savedTargetRemoteBitrateKbps;
        }

        public synchronized int getActiveSessionBitrateKbps() {
            return activeSessionBitrateKbps;
        }

        public synchronized boolean isUserManuallyAdjustedBitrate() {
            return userManuallyAdjustedBitrate;
        }

        public synchronized boolean isDirectUpgradePendingDebounce() {
            return directUpgradePendingDebounce;
        }

        public synchronized boolean isRestoreWaitingForManualVideo() {
            return restoreWaitingForManualVideo;
        }

        public synchronized boolean isRestoreInFlight() {
            return restoreInFlight;
        }
    }

    public static boolean isOverlayRoute(MeshRoute route) {
        return route != null && route.isMesh();
    }
}
