package com.limelight.nvstream;

import android.content.ClipData;
import android.content.ClipDescription;
import android.content.ClipboardManager;
import android.os.Build;
import android.os.PersistableBundle;

import com.limelight.LimeLog;
import com.limelight.nvstream.http.ClipboardProtocol;
import com.limelight.nvstream.http.NvHTTP;

import java.util.concurrent.Executors;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.ScheduledFuture;
import java.util.concurrent.TimeUnit;

/**
 * Bidirectional UTF-8 text clipboard synchronization manager for an active SideLantern stream.
 *
 * <p>Implements baseline priming (zero connect-time clobbering), single-flight Host→Android polling,
 * event-driven and focus-driven Android→Host pushing, SHA-256 + revision echo-loop prevention,
 * API 33+ sensitive clipboard skipping, and graceful 304/403/404/409 handling.
 *
 * <p>All platform clipboard I/O, HTTP transport, and scheduling are injectable so the state machine
 * can be unit-tested purely on the JVM without Android framework mocks.
 */
public class ClipboardSyncManager {
    public static final long POLL_INTERVAL_MS = 750L;
    public static final long DISABLED_BACKOFF_MS = 5000L;

    private enum State {
        STOPPED,
        RUNNING,
        PAUSED
    }

    /**
     * Snapshot of the local clipboard primary clip.
     */
    public static final class LocalClip {
        public final String text;
        public final boolean sensitive;
        public final boolean unreadable;

        public LocalClip(String text, boolean sensitive) {
            this(text, sensitive, false);
        }

        public LocalClip(String text, boolean sensitive, boolean unreadable) {
            this.text = text;
            this.sensitive = sensitive;
            this.unreadable = unreadable;
        }

        public static LocalClip unreadable() {
            return new LocalClip(null, false, true);
        }

        public static LocalClip empty() {
            return new LocalClip(null, false, false);
        }

        public static LocalClip sensitive() {
            return new LocalClip(null, true, false);
        }

        public static LocalClip ofText(String text) {
            return new LocalClip(text, false, false);
        }

        public boolean isUnreadable() {
            return unreadable;
        }
    }

    /**
     * Injectable local clipboard reader/writer abstraction.
     */
    public interface LocalClipboard {
        /**
         * Reads the current primary clip, or returns {@link LocalClip#unreadable()} (or {@code null})
         * if clipboard access is unavailable right now (for example, when unfocused on Android 10+).
         */
        LocalClip readPrimaryClip();

        /**
         * Writes plain text to the local clipboard (dispatched onto the main thread in Android).
         */
        boolean writePrimaryClip(String text);
    }

    /**
     * Injectable HTTP transport for {@code /sidelantern/v1/clipboard}.
     */
    public interface Transport {
        ClipboardProtocol.ClipboardResponse getClipboard(long sinceRevision, boolean metaOnly);

        ClipboardProtocol.ClipboardResponse putClipboard(String text);

        default void cancelAll() {}
    }

    /**
     * Injectable background executor and timer scheduler.
     */
    public interface TaskScheduler {
        interface Cancellable {
            void cancel();
        }

        void execute(Runnable task);

        Cancellable schedule(long delayMs, Runnable task);

        void shutdown();

        default void shutdownGracefully() {
            shutdown();
        }
    }

    private static final class DefaultTaskScheduler implements TaskScheduler {
        private final ScheduledExecutorService executor =
                Executors.newSingleThreadScheduledExecutor(r -> {
                    Thread t = new Thread(r, "SideLantern-ClipboardSync");
                    t.setDaemon(true);
                    return t;
                });

        @Override
        public void execute(Runnable task) {
            if (task == null || executor.isShutdown()) {
                return;
            }
            try {
                executor.execute(task);
            } catch (RejectedExecutionException ignored) {
            }
        }

        @Override
        public Cancellable schedule(long delayMs, Runnable task) {
            if (task == null || executor.isShutdown()) {
                return () -> {};
            }
            try {
                final ScheduledFuture<?> future = executor.schedule(
                        task, Math.max(0L, delayMs), TimeUnit.MILLISECONDS);
                return () -> future.cancel(false);
            } catch (RejectedExecutionException ignored) {
                return () -> {};
            }
        }

        @Override
        public void shutdown() {
            executor.shutdownNow();
        }

        @Override
        public void shutdownGracefully() {
            executor.shutdown();
        }
    }

    private final Object lock = new Object();
    private final LocalClipboard localClipboard;
    private final Transport transport;
    private final boolean ownsScheduler;
    private TaskScheduler scheduler;

    private State state = State.STOPPED;
    private int generation = 0;
    private long localChangeSeq = 0L;
    private boolean primed = false;
    private boolean localBaselinePrimed = false;
    private boolean pollInFlight = false;
    private boolean pushInFlight = false;
    private String pendingPushText = null;
    private String pendingPushHash = null;
    private String applyingHostHash = "";
    private TaskScheduler.Cancellable scheduledPoll = null;

    private long currentPollIntervalMs = POLL_INTERVAL_MS;
    private long lastHostRevision = 0L;
    private String lastHostHash = "";
    private String lastLocalHash = "";
    private String lastSentHash = "";
    private String lastAppliedFromHostHash = "";
    private boolean unsupportedByHost = false;
    private boolean hostDisabled = false;

    public ClipboardSyncManager(LocalClipboard localClipboard, Transport transport) {
        this(localClipboard, transport, null);
    }

    public ClipboardSyncManager(LocalClipboard localClipboard,
                                Transport transport,
                                TaskScheduler scheduler) {
        if (localClipboard == null) {
            throw new IllegalArgumentException("localClipboard must not be null");
        }
        if (transport == null) {
            throw new IllegalArgumentException("transport must not be null");
        }
        this.localClipboard = localClipboard;
        this.transport = transport;
        this.ownsScheduler = (scheduler == null);
        this.scheduler = scheduler;
    }

    /**
     * Wraps an {@link NvHTTP} instance as a {@link Transport}.
     */
    public static Transport createNvHttpTransport(final NvHTTP nvHttp) {
        return new Transport() {
            @Override
            public ClipboardProtocol.ClipboardResponse getClipboard(long sinceRevision, boolean metaOnly) {
                return nvHttp.getClipboard(sinceRevision, metaOnly);
            }

            @Override
            public ClipboardProtocol.ClipboardResponse putClipboard(String text) {
                return nvHttp.putClipboard(text);
            }

            @Override
            public void cancelAll() {
                nvHttp.cancelClipboardRequests();
            }
        };
    }

    /**
     * Returns true if {@code description} carries Android's {@code EXTRA_IS_SENSITIVE} flag.
     * Safe to call on API 21+ (guards {@code ClipDescription.getExtras()} for API 24+).
     */
    public static boolean isSensitiveDescription(ClipDescription description) {
        if (description == null) {
            return false;
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            PersistableBundle extras = description.getExtras();
            if (extras != null && extras.getBoolean(ClipboardProtocol.EXTRA_IS_SENSITIVE, false)) {
                return true;
            }
        }
        return false;
    }

    /**
     * Safely reads plain text from Android's {@link ClipboardManager}.
     * Respects Android 10+ window focus restrictions and API 33+ {@code EXTRA_IS_SENSITIVE}.
     */
    public static LocalClip readFromClipboardManager(ClipboardManager clipboardManager, boolean hasWindowFocus) {
        if (clipboardManager == null) {
            return LocalClip.unreadable();
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && !hasWindowFocus) {
            return LocalClip.unreadable();
        }
        try {
            if (!clipboardManager.hasPrimaryClip()) {
                return LocalClip.empty();
            }
            ClipDescription desc = clipboardManager.getPrimaryClipDescription();
            if (isSensitiveDescription(desc)) {
                return LocalClip.sensitive();
            }
            ClipData clip = clipboardManager.getPrimaryClip();
            if (clip == null || clip.getItemCount() == 0) {
                return LocalClip.empty();
            }
            if (isSensitiveDescription(clip.getDescription())) {
                return LocalClip.sensitive();
            }
            ClipData.Item item = clip.getItemAt(0);
            if (item == null) {
                return LocalClip.empty();
            }
            CharSequence cs = item.getText();
            if (cs == null) {
                return LocalClip.empty();
            }
            String text = cs.toString();
            if (text.isEmpty()) {
                return LocalClip.empty();
            }
            return LocalClip.ofText(text);
        } catch (SecurityException e) {
            return LocalClip.unreadable();
        } catch (RuntimeException e) {
            return LocalClip.unreadable();
        }
    }

    /**
     * Safely writes plain text to Android's {@link ClipboardManager} on the calling thread.
     */
    public static boolean writeToClipboardManager(ClipboardManager clipboardManager, String text) {
        if (clipboardManager == null || text == null || text.isEmpty()) {
            return false;
        }
        try {
            clipboardManager.setPrimaryClip(ClipData.newPlainText("SideLantern", text));
            return true;
        } catch (RuntimeException e) {
            return false;
        }
    }

    /**
     * Starts clipboard sync with baseline priming: snapshots current local clipboard hash (if
     * readable while focused) and fetches host metadata ({@code meta_only=1}) without overwriting
     * either clipboard.
     */
    public void start() {
        startWithPreservedBaseline(null);
    }

    /**
     * Starts clipboard sync while optionally preserving a pre-background local clipboard baseline
     * hash across Tier 2 auto-resume reconnect.
     *
     * <p>When {@code preservedLocalHash != null}, seeds {@code lastLocalHash = preservedLocalHash}
     * and {@code localBaselinePrimed = true} instead of overwriting the baseline with the current
     * clipboard, then immediately checks the local clipboard (if currently readable/focused) so
     * text copied in another app while backgrounded pushes to the host as soon as the stream
     * reconnects. Fresh stream starts pass {@code null} to preserve connect-time anti-clobber.
     */
    public void startWithPreservedBaseline(String preservedLocalHash) {
        final boolean hasPreservedBaseline = (preservedLocalHash != null);
        final boolean initialPrimed;
        final String initialLocalHash;
        if (hasPreservedBaseline) {
            initialPrimed = true;
            initialLocalHash = preservedLocalHash;
        } else {
            LocalClip initialClip = safeReadLocalClip();
            initialPrimed = !initialClip.isUnreadable();
            if (initialPrimed && !initialClip.sensitive
                    && ClipboardProtocol.isValidTextPayload(initialClip.text)) {
                initialLocalHash = ClipboardProtocol.sha256Hex(initialClip.text);
            } else {
                initialLocalHash = "";
            }
        }

        final int gen;
        final TaskScheduler activeScheduler;
        synchronized (lock) {
            if (state == State.RUNNING) {
                return;
            }
            cancelScheduledPollLocked();
            generation++;
            gen = generation;
            state = State.RUNNING;
            primed = false;
            localBaselinePrimed = initialPrimed;
            pollInFlight = true;
            pushInFlight = false;
            pendingPushText = null;
            pendingPushHash = null;
            applyingHostHash = "";
            currentPollIntervalMs = POLL_INTERVAL_MS;
            lastHostRevision = 0L;
            lastHostHash = "";
            lastLocalHash = initialLocalHash;
            lastSentHash = "";
            lastAppliedFromHostHash = "";
            unsupportedByHost = false;
            hostDisabled = false;

            if (ownsScheduler && scheduler == null) {
                scheduler = new DefaultTaskScheduler();
            }
            activeScheduler = scheduler;
        }

        LimeLog.info("Clipboard sync started (priming baseline, preserved=" + hasPreservedBaseline + ")");
        activeScheduler.execute(() -> executePoll(gen, 0L, true));

        if (hasPreservedBaseline) {
            // If window focus is already held upon reconnect, immediately push any text copied
            // while backgrounded (if unfocused, safeReadLocalClip returns unreadable and the
            // subsequent onWindowFocusGained() pushes it once focus lands).
            checkAndPushLocalClipboard();
        }
    }

    /**
     * Pauses polling while preserving baseline hashes and host revision so returning to the
     * activity can immediately push text copied in another app.
     */
    public void pause() {
        synchronized (lock) {
            if (state != State.RUNNING) {
                return;
            }
            state = State.PAUSED;
            cancelScheduledPollLocked();
        }
    }

    /**
     * Resumes polling after {@link #pause()}.
     */
    public void resume() {
        synchronized (lock) {
            if (state != State.PAUSED || unsupportedByHost) {
                return;
            }
            state = State.RUNNING;
            if (!pollInFlight && scheduledPoll == null) {
                scheduleNextPollLocked(generation, currentPollIntervalMs);
            }
        }
    }

    /**
     * Stops clipboard sync permanently for this session, cancels in-flight HTTP calls, and
     * shuts down the background scheduler.
     */
    public void stop() {
        final TaskScheduler toShutdown;
        synchronized (lock) {
            stopInternalLocked();
            toShutdown = scheduler;
            if (ownsScheduler) {
                scheduler = null;
            }
        }
        try {
            transport.cancelAll();
        } catch (RuntimeException ignored) {
        }
        if (toShutdown != null) {
            toShutdown.shutdown();
        }
    }

    /**
     * Invoked when Android's {@link ClipboardManager.OnPrimaryClipChangedListener} fires.
     */
    public void onLocalClipboardChanged() {
        checkAndPushLocalClipboard();
    }

    /**
     * Invoked when the streaming Activity regains window focus so text copied in another app
     * is pushed to the host immediately.
     */
    public void onWindowFocusGained() {
        checkAndPushLocalClipboard();
    }

    private void checkAndPushLocalClipboard() {
        synchronized (lock) {
            if (state != State.RUNNING || unsupportedByHost) {
                return;
            }
        }

        LocalClip clip = safeReadLocalClip();
        if (clip.isUnreadable()) {
            return;
        }

        final boolean hasValidText = !clip.sensitive && ClipboardProtocol.isValidTextPayload(clip.text);
        final String text = hasValidText ? clip.text : null;
        final String hash = hasValidText ? ClipboardProtocol.sha256Hex(text) : "";

        final int gen;
        final TaskScheduler activeScheduler;
        synchronized (lock) {
            if (state != State.RUNNING || unsupportedByHost) {
                return;
            }
            if (hasValidText && hash.equals(applyingHostHash)) {
                return;
            }
            if (!localBaselinePrimed) {
                lastLocalHash = hash;
                localBaselinePrimed = true;
                return;
            }
            if (!hasValidText) {
                if (!lastLocalHash.isEmpty() || !lastAppliedFromHostHash.isEmpty()) {
                    lastLocalHash = "";
                    lastAppliedFromHostHash = "";
                    localChangeSeq++;
                }
                return;
            }
            if (hash.equals(lastLocalHash) || hash.equals(lastAppliedFromHostHash)) {
                return;
            }
            lastAppliedFromHostHash = "";
            lastLocalHash = hash;
            localChangeSeq++;
            gen = generation;
            if (pushInFlight) {
                pendingPushText = text;
                pendingPushHash = hash;
                return;
            }
            pushInFlight = true;
            activeScheduler = scheduler;
        }

        if (activeScheduler != null) {
            activeScheduler.execute(() -> executePush(gen, text, hash));
        }
    }

    private static String localClipStateKey(LocalClip clip) {
        if (clip == null || clip.isUnreadable()) {
            return null;
        }
        if (clip.sensitive) {
            return "<sensitive>";
        }
        if (ClipboardProtocol.isValidTextPayload(clip.text)) {
            return ClipboardProtocol.sha256Hex(clip.text);
        }
        if (clip.text != null && !clip.text.isEmpty()) {
            return "<invalid>";
        }
        return "";
    }

    private void executePoll(final int gen, final long sinceRevision, final boolean metaOnly) {
        final long prePollLocalChangeSeq;
        synchronized (lock) {
            if (gen != generation || state == State.STOPPED) {
                pollInFlight = false;
                return;
            }
            prePollLocalChangeSeq = localChangeSeq;
        }

        final String prePollLocalStateKey = metaOnly ? null : localClipStateKey(safeReadLocalClip());

        ClipboardProtocol.ClipboardResponse resp;
        try {
            resp = transport.getClipboard(sinceRevision, metaOnly);
        } catch (RuntimeException e) {
            resp = ClipboardProtocol.ClipboardResponse.networkError();
        }
        if (resp == null) {
            resp = ClipboardProtocol.ClipboardResponse.networkError();
        }

        final boolean hasCandidateText = !metaOnly
                && resp.isSuccess()
                && resp.hasText
                && ClipboardProtocol.isValidTextPayload(resp.text);
        final String candidateHash = hasCandidateText ? ClipboardProtocol.sha256Hex(resp.text) : "";
        final String postPollLocalStateKey = hasCandidateText ? localClipStateKey(safeReadLocalClip()) : null;

        String textToWrite = null;
        TaskScheduler gracefulShutdown = null;

        synchronized (lock) {
            if (gen != generation) {
                return;
            }
            if (state == State.STOPPED) {
                pollInFlight = false;
                return;
            }

            if (resp.isNotSupported()) {
                pollInFlight = false;
                unsupportedByHost = true;
                stopInternalLocked();
                gracefulShutdown = scheduler;
                if (ownsScheduler) {
                    scheduler = null;
                }
                LimeLog.info("Clipboard sync unsupported by host (HTTP " + resp.statusCode + "); stopped");
            } else if (resp.isDisabled()) {
                pollInFlight = false;
                if (!hostDisabled) {
                    LimeLog.info("Clipboard sync disabled by host (HTTP 403); backing off to "
                            + DISABLED_BACKOFF_MS + " ms");
                }
                hostDisabled = true;
                currentPollIntervalMs = DISABLED_BACKOFF_MS;
                if (state == State.RUNNING) {
                    scheduleNextPollLocked(gen, currentPollIntervalMs);
                }
            } else if (resp.isNoActiveStream()) {
                pollInFlight = false;
                if (state == State.RUNNING) {
                    scheduleNextPollLocked(gen, currentPollIntervalMs);
                }
            } else if (resp.isNotModified()) {
                pollInFlight = false;
                if (hostDisabled) {
                    LimeLog.info("Clipboard sync re-enabled by host");
                }
                hostDisabled = false;
                currentPollIntervalMs = POLL_INTERVAL_MS;
                if (resp.revision > 0L) {
                    lastHostRevision = Math.max(lastHostRevision, resp.revision);
                }
                if (state == State.RUNNING) {
                    scheduleNextPollLocked(gen, currentPollIntervalMs);
                }
            } else if (resp.isSuccess()) {
                if (hostDisabled) {
                    LimeLog.info("Clipboard sync re-enabled by host");
                }
                hostDisabled = false;
                currentPollIntervalMs = POLL_INTERVAL_MS;

                if (metaOnly) {
                    pollInFlight = false;
                    primed = true;
                    if (resp.revision >= lastHostRevision) {
                        lastHostRevision = Math.max(lastHostRevision, resp.revision);
                        lastHostHash = resp.hasText ? resp.hash : "";
                    }
                    LimeLog.info("Clipboard baseline primed (rev=" + resp.revision + ", hasText=" + resp.hasText + ")");
                    if (state == State.RUNNING) {
                        scheduleNextPollLocked(gen, currentPollIntervalMs);
                    }
                } else if (state == State.RUNNING) {
                    boolean staleOrRaced = pushInFlight
                            || resp.revision < lastHostRevision
                            || localChangeSeq != prePollLocalChangeSeq;
                    boolean localChangedDuringGet = false;
                    if (postPollLocalStateKey != null) {
                        if (prePollLocalStateKey != null) {
                            localChangedDuringGet = !postPollLocalStateKey.equals(prePollLocalStateKey);
                        } else if (localBaselinePrimed) {
                            localChangedDuringGet = !postPollLocalStateKey.equals(lastLocalHash);
                        }
                    }

                    if (staleOrRaced || localChangedDuringGet) {
                        pollInFlight = false;
                        scheduleNextPollLocked(gen, currentPollIntervalMs);
                    } else if (hasCandidateText && !candidateHash.isEmpty()) {
                        boolean isDuplicateOrEcho = candidateHash.equals(lastSentHash)
                                || candidateHash.equals(lastLocalHash)
                                || candidateHash.equals(lastAppliedFromHostHash);
                        if (isDuplicateOrEcho) {
                            pollInFlight = false;
                            lastHostRevision = Math.max(lastHostRevision, resp.revision);
                            lastHostHash = candidateHash;
                            scheduleNextPollLocked(gen, currentPollIntervalMs);
                        } else {
                            applyingHostHash = candidateHash;
                            textToWrite = resp.text;
                        }
                    } else {
                        pollInFlight = false;
                        if (!resp.hasText && resp.revision > lastHostRevision) {
                            lastSentHash = "";
                        }
                        lastHostRevision = Math.max(lastHostRevision, resp.revision);
                        lastHostHash = "";
                        scheduleNextPollLocked(gen, currentPollIntervalMs);
                    }
                } else {
                    pollInFlight = false;
                }
            } else {
                // Transient error (network 0, 5xx, 401, malformed 200 JSON, etc.)
                pollInFlight = false;
                if (resp.statusCode == 401) {
                    currentPollIntervalMs = DISABLED_BACKOFF_MS;
                }
                if (state == State.RUNNING) {
                    scheduleNextPollLocked(gen, currentPollIntervalMs);
                }
            }
        }

        if (gracefulShutdown != null) {
            gracefulShutdown.shutdownGracefully();
        }
        if (textToWrite != null) {
            boolean wrote = safeWriteLocalClip(textToWrite);
            synchronized (lock) {
                applyingHostHash = "";
                if (gen != generation) {
                    return;
                }
                pollInFlight = false;
                if (state == State.STOPPED) {
                    return;
                }
                if (wrote) {
                    lastHostRevision = Math.max(lastHostRevision, resp.revision);
                    lastHostHash = candidateHash;
                    lastAppliedFromHostHash = candidateHash;
                    lastLocalHash = candidateHash;
                    localBaselinePrimed = true;
                    lastSentHash = "";
                    LimeLog.info("Clipboard pull applied (rev=" + resp.revision
                            + ", bytes=" + ClipboardProtocol.utf8ByteLength(textToWrite) + ")");
                }
                if (state == State.RUNNING) {
                    scheduleNextPollLocked(gen, currentPollIntervalMs);
                }
            }
        }
    }

    private void executePush(final int gen, final String text, final String hash) {
        ClipboardProtocol.ClipboardResponse resp;
        try {
            resp = transport.putClipboard(text);
        } catch (RuntimeException e) {
            resp = ClipboardProtocol.ClipboardResponse.networkError();
        }
        if (resp == null) {
            resp = ClipboardProtocol.ClipboardResponse.networkError();
        }

        String nextText = null;
        String nextHash = null;
        TaskScheduler activeScheduler = null;
        TaskScheduler gracefulShutdown = null;

        synchronized (lock) {
            if (gen != generation) {
                return;
            }
            pushInFlight = false;
            localChangeSeq++;
            if (state == State.STOPPED) {
                return;
            }

            if (resp.isNotSupported()) {
                unsupportedByHost = true;
                stopInternalLocked();
                gracefulShutdown = scheduler;
                if (ownsScheduler) {
                    scheduler = null;
                }
                LimeLog.info("Clipboard push unsupported by host (HTTP " + resp.statusCode + "); stopped");
            } else if (resp.isDisabled()) {
                if (!hostDisabled) {
                    LimeLog.info("Clipboard push rejected: host disabled (HTTP 403); backing off to "
                            + DISABLED_BACKOFF_MS + " ms");
                }
                hostDisabled = true;
                currentPollIntervalMs = DISABLED_BACKOFF_MS;
            } else if (resp.isSuccess()) {
                if (hostDisabled) {
                    LimeLog.info("Clipboard sync re-enabled by host");
                }
                hostDisabled = false;
                currentPollIntervalMs = POLL_INTERVAL_MS;
                lastSentHash = hash;
                if (resp.revision > 0L) {
                    lastHostRevision = Math.max(lastHostRevision, resp.revision);
                }
                lastHostHash = hash;
                LimeLog.info("Clipboard push ok (rev=" + resp.revision
                        + ", bytes=" + ClipboardProtocol.utf8ByteLength(text)
                        + ", applied=" + resp.applied + ")");
            } else if (!resp.isNoActiveStream()) {
                LimeLog.warning("Clipboard push failed (status=" + resp.statusCode
                        + ", error=" + resp.errorCode + ")");
            }

            if (state == State.RUNNING && !unsupportedByHost && pendingPushText != null) {
                nextText = pendingPushText;
                nextHash = pendingPushHash;
                pendingPushText = null;
                pendingPushHash = null;
                pushInFlight = true;
                localChangeSeq++;
                activeScheduler = scheduler;
            }
        }

        if (gracefulShutdown != null) {
            gracefulShutdown.shutdownGracefully();
        }
        if (nextText != null && activeScheduler != null) {
            final String dispatchText = nextText;
            final String dispatchHash = nextHash;
            activeScheduler.execute(() -> executePush(gen, dispatchText, dispatchHash));
        }
    }

    private void scheduleNextPollLocked(final int gen, final long delayMs) {
        cancelScheduledPollLocked();
        if (state != State.RUNNING || unsupportedByHost || scheduler == null) {
            return;
        }
        scheduledPoll = scheduler.schedule(delayMs, () -> {
            final long since;
            final boolean isPriming;
            synchronized (lock) {
                scheduledPoll = null;
                if (gen != generation || state != State.RUNNING || unsupportedByHost || pollInFlight) {
                    return;
                }
                pollInFlight = true;
                isPriming = !primed;
                since = isPriming ? 0L : lastHostRevision;
            }
            executePoll(gen, since, isPriming);
        });
    }

    private void cancelScheduledPollLocked() {
        if (scheduledPoll != null) {
            scheduledPoll.cancel();
            scheduledPoll = null;
        }
    }

    private void stopInternalLocked() {
        generation++;
        state = State.STOPPED;
        pollInFlight = false;
        pushInFlight = false;
        pendingPushText = null;
        pendingPushHash = null;
        applyingHostHash = "";
        cancelScheduledPollLocked();
    }

    private LocalClip safeReadLocalClip() {
        try {
            LocalClip clip = localClipboard.readPrimaryClip();
            return clip != null ? clip : LocalClip.unreadable();
        } catch (RuntimeException e) {
            return LocalClip.unreadable();
        }
    }

    private boolean safeWriteLocalClip(String text) {
        try {
            return localClipboard.writePrimaryClip(text);
        } catch (RuntimeException e) {
            return false;
        }
    }

    public boolean isRunning() {
        synchronized (lock) {
            return state == State.RUNNING;
        }
    }

    public boolean isPaused() {
        synchronized (lock) {
            return state == State.PAUSED;
        }
    }

    public boolean isStopped() {
        synchronized (lock) {
            return state == State.STOPPED;
        }
    }

    public boolean isUnsupportedByHost() {
        synchronized (lock) {
            return unsupportedByHost;
        }
    }

    public boolean isHostDisabled() {
        synchronized (lock) {
            return hostDisabled;
        }
    }

    public long getLastHostRevision() {
        synchronized (lock) {
            return lastHostRevision;
        }
    }

    public long getCurrentPollIntervalMs() {
        synchronized (lock) {
            return currentPollIntervalMs;
        }
    }

    public String getLastLocalHash() {
        synchronized (lock) {
            return lastLocalHash;
        }
    }

    public String getLastSentHash() {
        synchronized (lock) {
            return lastSentHash;
        }
    }

    public String getLastAppliedFromHostHash() {
        synchronized (lock) {
            return lastAppliedFromHostHash;
        }
    }

    public boolean isLocalBaselinePrimed() {
        synchronized (lock) {
            return localBaselinePrimed;
        }
    }
}
