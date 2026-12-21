package com.limelight.nvstream.mic;

import android.os.SystemClock;

import com.limelight.LimeLog;
import com.limelight.nvstream.http.NvHTTP;
import com.limelight.nvstream.http.StreamModesResponse;
import com.limelight.nvstream.jni.MoonBridge;
import com.limelight.nvstream.mic.MicProtocol.MicMode;
import com.limelight.nvstream.mic.MicStateMachine.StatusSnapshot;

import java.io.IOException;
import java.util.concurrent.Executors;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.ScheduledFuture;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicReference;

import okhttp3.HttpUrl;
import okhttp3.OkHttpClient;
import okhttp3.Request;
import okhttp3.Response;
import okhttp3.WebSocket;
import okhttp3.WebSocketListener;
import okio.ByteString;

/**
 * Coordinates capability probing, pinned mTLS WSS control/audio transport, hold-window timing,
 * permission prompting, {@link AudioCapturer} lifecycle, and Opus encoding for Android client
 * microphone forwarding.
 */
public class MicForwarder {
    private static final long INITIAL_PROBE_RETRY_MS = 500L;
    private static final int MAX_PROBE_ATTEMPTS = 5;
    private static final long HOST_DISABLED_REPROBE_MS = 3000L;
    private static final long CAPTURE_ERROR_RETRY_MS = 2500L;
    private static final long RECONNECT_INITIAL_MS = 500L;
    private static final long RECONNECT_MAX_MS = 5000L;
    private static final long MAX_WS_QUEUE_BYTES = 32768L;
    private static final int MAX_OPUS_ENCODE_BUFFER = 512;

    public interface FrameCallback {
        void onPcmFrame(short[] pcm, int length);

        void onCaptureError();
    }

    public interface AudioCapturer {
        boolean start(FrameCallback callback);

        void stop();
    }

    public interface OpusEncoder {
        boolean init();

        int encode(short[] pcm, int pcmOffset, int frameSamples, byte[] outBuffer);

        void reset();

        void release();
    }

    public interface ProbeTransport {
        StreamModesResponse probeStreamModes();
    }

    public interface WebSocketHandle {
        boolean sendText(String text);

        boolean sendBinary(byte[] bytes);

        long queueSizeBytes();

        void close(int code, String reason);

        default void cancel() {
            close(1000, "cancelled");
        }
    }

    public interface WebSocketListenerCallbacks {
        void onOpen(WebSocketHandle handle);

        void onTextMessage(WebSocketHandle handle, String text);

        void onClosed(WebSocketHandle handle, int code, String reason);

        void onFailure(WebSocketHandle handle, int httpStatusCode, String errorMessage);
    }

    public interface WebSocketTransport {
        WebSocketHandle connect(WebSocketListenerCallbacks callbacks) throws IOException;

        default void shutdown() {
        }
    }

    public interface PermissionRequester {
        boolean hasRecordAudioPermission();

        void requestRecordAudioPermission();
    }

    public interface Clock {
        long nowMs();
    }

    public interface TaskScheduler {
        interface Cancellable {
            void cancel();
        }

        void execute(Runnable task);

        Cancellable schedule(long delayMs, Runnable task);

        void shutdown();
    }

    public interface Listener {
        void onStatusChanged(StatusSnapshot snapshot);
    }

    private static final class DefaultTaskScheduler implements TaskScheduler {
        private final ScheduledExecutorService executor = Executors.newSingleThreadScheduledExecutor(r -> {
            Thread t = new Thread(r, "SideLantern-MicForwarder");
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
    }

    public static final class JniOpusEncoder implements OpusEncoder {
        private long handle = 0L;

        @Override
        public synchronized boolean init() {
            if (handle != 0L) {
                return true;
            }
            handle = MoonBridge.nativeCreateMicOpusEncoder(
                    MicProtocol.SAMPLE_RATE_HZ,
                    MicProtocol.CHANNELS,
                    MicProtocol.OPUS_BITRATE);
            return handle != 0L;
        }

        @Override
        public synchronized int encode(short[] pcm, int pcmOffset, int frameSamples, byte[] outBuffer) {
            if (handle == 0L) {
                return -1;
            }
            return MoonBridge.nativeEncodeMicOpusFrame(handle, pcm, pcmOffset, frameSamples, outBuffer);
        }

        @Override
        public synchronized void reset() {
            if (handle != 0L) {
                MoonBridge.nativeResetMicOpusEncoder(handle);
            }
        }

        @Override
        public synchronized void release() {
            if (handle != 0L) {
                long toDestroy = handle;
                handle = 0L;
                MoonBridge.nativeDestroyMicOpusEncoder(toDestroy);
            }
        }
    }

    /**
     * Production {@link MicForwarder} factory wired to {@link NvHTTP}, {@link AndroidMicCapturer},
     * and {@link JniOpusEncoder}.
     */
    public static MicForwarder createAndroid(final NvHTTP nvHttp,
                                             MicMode initialMode,
                                             PermissionRequester permissionRequester,
                                             Listener listener) {
        ProbeTransport probeTransport = nvHttp::getStreamModes;
        final AtomicReference<OkHttpClient> clientRef = new AtomicReference<>();
        WebSocketTransport wsTransport = new WebSocketTransport() {
            @Override
            public WebSocketHandle connect(WebSocketListenerCallbacks callbacks) throws IOException {
                OkHttpClient client = clientRef.get();
                if (client == null) {
                    client = nvHttp.createPinnedMicWebSocketClient();
                    if (!clientRef.compareAndSet(null, client)) {
                        OkHttpClient existing = clientRef.get();
                        if (existing != null) {
                            client.dispatcher().executorService().shutdown();
                            client.connectionPool().evictAll();
                            client = existing;
                        }
                    }
                }
                HttpUrl url = nvHttp.getMicWebSocketUrl();
                Request request = new Request.Builder()
                        .url(url)
                        .header("Cache-Control", "no-store")
                        .build();

                final AtomicReference<WebSocket> wsRef = new AtomicReference<>();
                final WebSocketHandle handle = new WebSocketHandle() {
                    @Override
                    public boolean sendText(String text) {
                        WebSocket active = wsRef.get();
                        return active != null && active.send(text);
                    }

                    @Override
                    public boolean sendBinary(byte[] bytes) {
                        WebSocket active = wsRef.get();
                        return active != null && active.send(ByteString.of(bytes));
                    }

                    @Override
                    public long queueSizeBytes() {
                        WebSocket active = wsRef.get();
                        return active != null ? active.queueSize() : 0L;
                    }

                    @Override
                    public void close(int code, String reason) {
                        WebSocket active = wsRef.get();
                        if (active != null) {
                            active.close(code, reason);
                        }
                    }

                    @Override
                    public void cancel() {
                        WebSocket active = wsRef.get();
                        if (active != null) {
                            active.cancel();
                        }
                    }
                };

                WebSocket ws = client.newWebSocket(request, new WebSocketListener() {
                    @Override
                    public void onOpen(WebSocket webSocket, Response response) {
                        wsRef.compareAndSet(null, webSocket);
                        callbacks.onOpen(handle);
                    }

                    @Override
                    public void onMessage(WebSocket webSocket, String text) {
                        wsRef.compareAndSet(null, webSocket);
                        callbacks.onTextMessage(handle, text);
                    }

                    @Override
                    public void onClosing(WebSocket webSocket, int code, String reason) {
                        webSocket.close(1000, null);
                    }

                    @Override
                    public void onClosed(WebSocket webSocket, int code, String reason) {
                        wsRef.compareAndSet(null, webSocket);
                        callbacks.onClosed(handle, code, reason);
                    }

                    @Override
                    public void onFailure(WebSocket webSocket, Throwable t, Response response) {
                        wsRef.compareAndSet(null, webSocket);
                        int code = response != null ? response.code() : 0;
                        String msg = t != null ? t.getMessage() : ("HTTP " + code);
                        callbacks.onFailure(handle, code, msg);
                    }
                });
                wsRef.compareAndSet(null, ws);
                return handle;
            }

            @Override
            public void shutdown() {
                OkHttpClient client = clientRef.getAndSet(null);
                if (client != null) {
                    client.dispatcher().executorService().shutdown();
                    client.connectionPool().evictAll();
                }
            }
        };

        return new MicForwarder(
                initialMode,
                probeTransport,
                wsTransport,
                new AndroidMicCapturer(),
                new JniOpusEncoder(),
                permissionRequester,
                SystemClock::elapsedRealtime,
                null,
                listener);
    }

    private final MicStateMachine stateMachine;
    private final ProbeTransport probeTransport;
    private final WebSocketTransport wsTransport;
    private final AudioCapturer audioCapturer;
    private final OpusEncoder opusEncoder;
    private final PermissionRequester permissionRequester;
    private final Clock clock;
    private final boolean ownsScheduler;
    private final TaskScheduler scheduler;
    private final Listener listener;

    private final Object capturerLifecycleLock = new Object();
    private final Object captureLock = new Object();
    private final Object wsLifecycleLock = new Object();
    private final byte[] opusEncodeBuffer = new byte[MAX_OPUS_ENCODE_BUFFER];

    private volatile boolean started = false;
    private volatile boolean stopped = false;
    private volatile boolean capturing = false;
    private volatile float inputLevel = 0.0f;
    private volatile WebSocketHandle activeWebSocket = null;
    private volatile WebSocketHandle pendingWebSocket = null;
    private volatile long streamEpochMs = 0L;
    private int frameSequence = 0;

    private boolean sentInitialState = false;
    private boolean lastSentCapturing = false;
    private MicMode lastSentMode = MicMode.AUTO;
    private volatile long captureRetryAtMs = 0L;
    private long reconnectBackoffMs = RECONNECT_INITIAL_MS;
    private int probeAttempts = 0;

    private TaskScheduler.Cancellable pendingConnectTask = null;
    private TaskScheduler.Cancellable pendingPingTask = null;
    private TaskScheduler.Cancellable pendingHoldExpiryTask = null;
    private TaskScheduler.Cancellable pendingCaptureRetryTask = null;

    public MicForwarder(MicMode initialMode,
                        ProbeTransport probeTransport,
                        WebSocketTransport wsTransport,
                        AudioCapturer audioCapturer,
                        OpusEncoder opusEncoder,
                        PermissionRequester permissionRequester,
                        Clock clock,
                        TaskScheduler scheduler,
                        Listener listener) {
        this.stateMachine = new MicStateMachine(initialMode);
        this.probeTransport = probeTransport;
        this.wsTransport = wsTransport;
        this.audioCapturer = audioCapturer;
        this.opusEncoder = opusEncoder;
        this.permissionRequester = permissionRequester;
        this.clock = clock;
        this.ownsScheduler = (scheduler == null);
        this.scheduler = scheduler != null ? scheduler : new DefaultTaskScheduler();
        this.listener = listener;
    }

    public void start(boolean foregroundActive) {
        if (started || stopped) {
            return;
        }
        started = true;
        streamEpochMs = clock.nowMs();
        stateMachine.setForegroundActive(foregroundActive);
        if (permissionRequester != null) {
            stateMachine.setPermissionGranted(permissionRequester.hasRecordAudioPermission());
        }
        scheduler.execute(this::runProbeAttempt);
    }

    public void stop() {
        if (stopped) {
            return;
        }
        stopped = true;
        cancelScheduledTasks();

        WebSocketHandle activeToClose;
        WebSocketHandle pendingToCancel;
        synchronized (wsLifecycleLock) {
            activeToClose = activeWebSocket;
            pendingToCancel = pendingWebSocket;
            pendingWebSocket = null;
        }

        stopCapture(activeToClose != null);

        synchronized (wsLifecycleLock) {
            synchronized (captureLock) {
                activeWebSocket = null;
            }
        }
        opusEncoder.release();

        if (pendingToCancel != null && pendingToCancel != activeToClose) {
            try {
                pendingToCancel.cancel();
            } catch (Throwable ignored) {
            }
        }
        if (activeToClose != null) {
            try {
                activeToClose.close(1000, "stream_ended");
            } catch (Throwable ignored) {
            }
        }
        wsTransport.shutdown();

        stateMachine.setWsConnected(false);
        stateMachine.setForegroundActive(false);
        notifyStatusChanged();
        if (ownsScheduler) {
            scheduler.shutdown();
        }
    }

    public void setForegroundActive(boolean foregroundActive) {
        stateMachine.setForegroundActive(foregroundActive);
        if (foregroundActive && permissionRequester != null) {
            stateMachine.setPermissionGranted(permissionRequester.hasRecordAudioPermission());
        }
        if (!foregroundActive) {
            // Stop AudioRecord synchronously on caller thread (onPause/onStop) for targetSdk 36 compliance,
            // without holding captureLock across AudioRecord thread join.
            stopCapture(activeWebSocket != null);
        }
        if (!stopped) {
            scheduler.execute(this::evaluateAndSyncOnExecutor);
        }
    }

    public void setMode(MicMode mode) {
        stateMachine.setMode(mode);
        captureRetryAtMs = 0L;
        if (!stopped) {
            scheduler.execute(this::evaluateAndSyncOnExecutor);
        } else {
            notifyStatusChanged();
        }
    }

    public void toggleMuteOrManual() {
        stateMachine.toggleMuteOrManual();
        captureRetryAtMs = 0L;
        if (!stopped) {
            scheduler.execute(this::evaluateAndSyncOnExecutor);
        } else {
            notifyStatusChanged();
        }
    }

    public void onPermissionResult(boolean granted) {
        stateMachine.onPermissionResult(granted);
        captureRetryAtMs = 0L;
        if (!stopped) {
            scheduler.execute(this::evaluateAndSyncOnExecutor);
        }
    }

    public StatusSnapshot getStatusSnapshot() {
        return stateMachine.snapshot(clock.nowMs(), inputLevel);
    }

    private void cancelScheduledTasks() {
        if (pendingConnectTask != null) {
            pendingConnectTask.cancel();
            pendingConnectTask = null;
        }
        if (pendingPingTask != null) {
            pendingPingTask.cancel();
            pendingPingTask = null;
        }
        if (pendingHoldExpiryTask != null) {
            pendingHoldExpiryTask.cancel();
            pendingHoldExpiryTask = null;
        }
        if (pendingCaptureRetryTask != null) {
            pendingCaptureRetryTask.cancel();
            pendingCaptureRetryTask = null;
        }
    }

    private void runProbeAttempt() {
        if (stopped) {
            return;
        }
        StreamModesResponse caps = probeTransport.probeStreamModes();
        if (stopped) {
            return;
        }
        if (caps == null || (caps.getHttpStatusCode() == 0 && !caps.isLegacyHost())) {
            probeAttempts++;
            if (probeAttempts < MAX_PROBE_ATTEMPTS) {
                pendingConnectTask = scheduler.schedule(INITIAL_PROBE_RETRY_MS, this::runProbeAttempt);
                return;
            }
            // Host unreachable during probe; keep silently unavailable.
            stateMachine.setHostCaps(false, false, false, false);
            notifyStatusChanged();
            return;
        }

        if (!caps.supportsMicForwarding()) {
            probeAttempts = 0;
            stateMachine.setHostCaps(false, false, false, false);
            notifyStatusChanged();
            return;
        }

        probeAttempts = 0;
        stateMachine.setHostCaps(
                true,
                caps.isMicEnabled(),
                caps.isMicDriverReady(),
                caps.isMicAutoTriggerSupported());
        notifyStatusChanged();

        if (!caps.isMicEnabled()) {
            pendingConnectTask = scheduler.schedule(HOST_DISABLED_REPROBE_MS, this::runProbeAttempt);
            return;
        }
        connectWebSocket();
    }

    private void connectWebSocket() {
        if (stopped) {
            return;
        }
        try {
            WebSocketHandle handle = wsTransport.connect(new WebSocketListenerCallbacks() {
                @Override
                public void onOpen(WebSocketHandle ws) {
                    boolean cancelImmediately = false;
                    synchronized (wsLifecycleLock) {
                        if (stopped) {
                            pendingWebSocket = null;
                            cancelImmediately = true;
                        } else {
                            if (pendingWebSocket == ws) {
                                pendingWebSocket = null;
                            }
                            activeWebSocket = ws;
                        }
                    }
                    if (cancelImmediately) {
                        if (ws != null) {
                            try {
                                ws.cancel();
                            } catch (Throwable ignored) {
                            }
                        }
                        return;
                    }
                    scheduler.execute(() -> handleWsOpen(ws));
                }

                @Override
                public void onTextMessage(WebSocketHandle ws, String text) {
                    if (stopped) {
                        return;
                    }
                    scheduler.execute(() -> handleWsTextMessage(ws, text));
                }

                @Override
                public void onClosed(WebSocketHandle ws, int code, String reason) {
                    synchronized (wsLifecycleLock) {
                        if (pendingWebSocket == ws) {
                            pendingWebSocket = null;
                        }
                    }
                    if (stopped) {
                        return;
                    }
                    scheduler.execute(() -> handleWsClosedOrFailed(ws, code, reason, false));
                }

                @Override
                public void onFailure(WebSocketHandle ws, int httpStatusCode, String errorMessage) {
                    synchronized (wsLifecycleLock) {
                        if (pendingWebSocket == ws) {
                            pendingWebSocket = null;
                        }
                    }
                    if (stopped) {
                        return;
                    }
                    scheduler.execute(() -> handleWsClosedOrFailed(ws, httpStatusCode, errorMessage, true));
                }
            });
            boolean cancelImmediately = false;
            synchronized (wsLifecycleLock) {
                if (stopped) {
                    cancelImmediately = true;
                } else if (handle != null && activeWebSocket != handle) {
                    pendingWebSocket = handle;
                }
            }
            if (cancelImmediately && handle != null) {
                handle.cancel();
            }
        } catch (IOException e) {
            LimeLog.warning("Mic WSS connect failed: " + e.getMessage());
            scheduleReconnect();
        }
    }

    private void handleWsOpen(WebSocketHandle ws) {
        if (stopped || ws == null) {
            if (ws != null) {
                ws.cancel();
            }
            return;
        }
        synchronized (wsLifecycleLock) {
            if (stopped) {
                ws.cancel();
                return;
            }
            pendingWebSocket = null;
            activeWebSocket = ws;
        }
        reconnectBackoffMs = RECONNECT_INITIAL_MS;
        sentInitialState = false;
        stateMachine.setWsConnected(true);
        schedulePing();
        evaluateAndSyncOnExecutor();
    }

    private void handleWsTextMessage(WebSocketHandle ws, String text) {
        if (stopped || ws != activeWebSocket) {
            return;
        }
        MicProtocol.ControlMessage msg = MicProtocol.parseControlMessage(text);
        if (msg == null) {
            return;
        }
        long nowMs = clock.nowMs();
        if (msg instanceof MicProtocol.HelloMessage) {
            MicProtocol.HelloMessage hello = (MicProtocol.HelloMessage) msg;
            StatusSnapshot prev = stateMachine.snapshot(nowMs, inputLevel);
            boolean driverReady = hello.driverReady != null ? hello.driverReady : prev.driverReady;
            boolean autoTrigger = hello.autoTrigger != null ? hello.autoTrigger : prev.autoTrigger;
            stateMachine.setHostCaps(true, true, driverReady, autoTrigger);
            evaluateAndSyncOnExecutor();
        } else if (msg instanceof MicProtocol.MicDemandMessage) {
            MicProtocol.MicDemandMessage demand = (MicProtocol.MicDemandMessage) msg;
            stateMachine.onHostDemand(demand.active, demand.holdHintMs, nowMs);
            scheduleHoldExpiryIfNeeded(nowMs);
            evaluateAndSyncOnExecutor();
        } else if (msg instanceof MicProtocol.StatusMessage) {
            MicProtocol.StatusMessage status = (MicProtocol.StatusMessage) msg;
            stateMachine.setStatusState(status.state);
            evaluateAndSyncOnExecutor();
        }
    }

    private void handleWsClosedOrFailed(WebSocketHandle ws, int code, String detail, boolean isFailure) {
        synchronized (wsLifecycleLock) {
            if (ws != null && activeWebSocket != null && ws != activeWebSocket && ws != pendingWebSocket) {
                return;
            }
            if (ws == null || ws == pendingWebSocket) {
                pendingWebSocket = null;
            }
            if (ws == null || ws == activeWebSocket) {
                activeWebSocket = null;
            }
        }
        if (pendingPingTask != null) {
            pendingPingTask.cancel();
            pendingPingTask = null;
        }
        if (pendingHoldExpiryTask != null) {
            pendingHoldExpiryTask.cancel();
            pendingHoldExpiryTask = null;
        }
        stopCapture(false);
        stateMachine.setWsConnected(false);
        notifyStatusChanged();

        if (stopped) {
            return;
        }
        if (isFailure && (code == 404 || code == 401)) {
            LimeLog.info("Stopping mic forwarding after HTTP " + code + " (" + detail + ")");
            return;
        }
        if ((isFailure && code == 403) || (!isFailure && code == 1000 && "mic_disabled".equals(detail))) {
            StatusSnapshot snap = stateMachine.snapshot(clock.nowMs(), 0f);
            stateMachine.setHostCaps(true, false, snap.driverReady, snap.autoTrigger);
            notifyStatusChanged();
            pendingConnectTask = scheduler.schedule(HOST_DISABLED_REPROBE_MS, this::runProbeAttempt);
            return;
        }
        if (!isFailure && code == 1000 && ("stream_ended".equals(detail) || "replaced".equals(detail))) {
            return;
        }
        scheduleReconnect();
    }

    private void scheduleReconnect() {
        if (stopped) {
            return;
        }
        long delay = reconnectBackoffMs;
        reconnectBackoffMs = Math.min(RECONNECT_MAX_MS, reconnectBackoffMs * 2L);
        if (pendingConnectTask != null) {
            pendingConnectTask.cancel();
        }
        pendingConnectTask = scheduler.schedule(delay, this::connectWebSocket);
    }

    private void schedulePing() {
        if (pendingPingTask != null) {
            pendingPingTask.cancel();
            pendingPingTask = null;
        }
        if (stopped || activeWebSocket == null) {
            return;
        }
        pendingPingTask = scheduler.schedule(MicProtocol.PING_INTERVAL_MS, () -> {
            WebSocketHandle ws = activeWebSocket;
            if (stopped || ws == null) {
                return;
            }
            ws.sendText(MicProtocol.buildPingJson(clock.nowMs()));
            schedulePing();
        });
    }

    private void scheduleHoldExpiryIfNeeded(long nowMs) {
        if (pendingHoldExpiryTask != null) {
            pendingHoldExpiryTask.cancel();
            pendingHoldExpiryTask = null;
        }
        long delay = stateMachine.nextHoldExpiryDelayMs(nowMs);
        if (delay >= 0L && !stopped) {
            pendingHoldExpiryTask = scheduler.schedule(delay + 10L, this::evaluateAndSyncOnExecutor);
        }
    }

    private void evaluateAndSyncOnExecutor() {
        if (stopped) {
            return;
        }
        long nowMs = clock.nowMs();
        if (stateMachine.shouldRequestPermission(nowMs) && permissionRequester != null) {
            if (permissionRequester.hasRecordAudioPermission()) {
                stateMachine.setPermissionGranted(true);
            } else {
                stateMachine.onPermissionRequestDispatched();
                notifyStatusChanged();
                permissionRequester.requestRecordAudioPermission();
                return;
            }
        }

        boolean captureWanted = stateMachine.isCaptureWanted(nowMs);
        if (captureWanted) {
            if (!capturing && nowMs >= captureRetryAtMs) {
                stateMachine.setCaptureError(false);
                synchronized (capturerLifecycleLock) {
                    long latestNowMs = clock.nowMs();
                    if (!stopped && !capturing && stateMachine.isCaptureWanted(latestNowMs)) {
                        if (opusEncoder.init()) {
                            opusEncoder.reset();
                            boolean startedCapture = audioCapturer.start(new FrameCallback() {
                                @Override
                                public void onPcmFrame(short[] pcm, int length) {
                                    handleCapturedPcmFrame(pcm, length);
                                }

                                @Override
                                public void onCaptureError() {
                                    scheduler.execute(() -> {
                                        stopCapture(activeWebSocket != null);
                                        if (stateMachine.isCaptureWanted(clock.nowMs())) {
                                            stateMachine.setCaptureError(true);
                                            captureRetryAtMs = clock.nowMs() + CAPTURE_ERROR_RETRY_MS;
                                            scheduleCaptureRetry(CAPTURE_ERROR_RETRY_MS);
                                        }
                                        evaluateAndSyncOnExecutor();
                                    });
                                }
                            });
                            if (startedCapture) {
                                boolean keepRunning;
                                synchronized (captureLock) {
                                    keepRunning = !stopped && stateMachine.isCaptureWanted(clock.nowMs());
                                    capturing = keepRunning;
                                }
                                if (keepRunning) {
                                    captureRetryAtMs = 0L;
                                    stateMachine.setCaptureError(false);
                                } else {
                                    audioCapturer.stop();
                                }
                            } else {
                                stateMachine.setCaptureError(true);
                                captureRetryAtMs = latestNowMs + CAPTURE_ERROR_RETRY_MS;
                                scheduleCaptureRetry(CAPTURE_ERROR_RETRY_MS);
                            }
                        } else {
                            stateMachine.setCaptureError(true);
                            captureRetryAtMs = latestNowMs + CAPTURE_ERROR_RETRY_MS;
                            scheduleCaptureRetry(CAPTURE_ERROR_RETRY_MS);
                        }
                    }
                }
            }
        } else {
            captureRetryAtMs = 0L;
            if (pendingCaptureRetryTask != null) {
                pendingCaptureRetryTask.cancel();
                pendingCaptureRetryTask = null;
            }
            if (capturing) {
                stopCapture(activeWebSocket != null);
            }
        }

        WebSocketHandle ws = activeWebSocket;
        MicMode currentMode = stateMachine.getMode();
        if (ws != null && (!sentInitialState || capturing != lastSentCapturing || currentMode != lastSentMode)) {
            sentInitialState = true;
            lastSentCapturing = capturing;
            lastSentMode = currentMode;
            ws.sendText(MicProtocol.buildMicStateJson(capturing, currentMode));
        }

        scheduleHoldExpiryIfNeeded(nowMs);
        notifyStatusChanged();
    }

    private void scheduleCaptureRetry(long delayMs) {
        if (pendingCaptureRetryTask != null) {
            pendingCaptureRetryTask.cancel();
        }
        if (!stopped) {
            pendingCaptureRetryTask = scheduler.schedule(delayMs, this::evaluateAndSyncOnExecutor);
        }
    }

    private void stopCapture(boolean sendEou) {
        synchronized (capturerLifecycleLock) {
            synchronized (captureLock) {
                if (capturing) {
                    capturing = false;
                    inputLevel = 0.0f;
                    WebSocketHandle ws = activeWebSocket;
                    if (sendEou && ws != null) {
                        long tsMs = Math.max(0L, clock.nowMs() - streamEpochMs);
                        byte[] eouFrame = MicProtocol.buildAudioFrame(
                                MicProtocol.FLAG_DTX_SILENCE | MicProtocol.FLAG_END_OF_UTTERANCE,
                                frameSequence++,
                                tsMs,
                                null, 0, 0);
                        frameSequence &= 0xFFFF;
                        ws.sendBinary(eouFrame);
                    }
                } else {
                    inputLevel = 0.0f;
                }
            }
            // Release captureLock BEFORE calling audioCapturer.stop() so captureThread can never
            // deadlock waiting on captureLock while stop() joins captureThread.
            audioCapturer.stop();
        }
    }

    private void handleCapturedPcmFrame(short[] pcm, int length) {
        if (stopped || length != MicProtocol.FRAME_SAMPLES) {
            return;
        }
        double sumSq = 0.0;
        for (int i = 0; i < length; i++) {
            double norm = pcm[i] / 32768.0;
            sumSq += norm * norm;
        }
        float rms = (float) Math.sqrt(sumSq / length);
        float normLevel = Math.max(0.0f, Math.min(1.0f, rms * 6.0f));
        inputLevel = inputLevel * 0.6f + normLevel * 0.4f;

        synchronized (captureLock) {
            if (!capturing || stopped || activeWebSocket == null) {
                return;
            }
            if (activeWebSocket.queueSizeBytes() > MAX_WS_QUEUE_BYTES) {
                return;
            }
            int encodedBytes = opusEncoder.encode(pcm, 0, length, opusEncodeBuffer);
            if (encodedBytes <= 0 || encodedBytes > MicProtocol.MAX_OPUS_PACKET_BYTES) {
                return;
            }
            int flags = normLevel > 0.015f ? MicProtocol.FLAG_VAD_SPEECH : 0;
            if (encodedBytes <= 2) {
                flags |= MicProtocol.FLAG_DTX_SILENCE;
            }
            long tsMs = Math.max(0L, clock.nowMs() - streamEpochMs);
            byte[] packet = MicProtocol.buildAudioFrame(
                    flags,
                    frameSequence++,
                    tsMs,
                    opusEncodeBuffer,
                    0,
                    encodedBytes);
            frameSequence &= 0xFFFF;
            activeWebSocket.sendBinary(packet);
        }
    }

    private void notifyStatusChanged() {
        if (listener != null) {
            listener.onStatusChanged(getStatusSnapshot());
        }
    }
}
