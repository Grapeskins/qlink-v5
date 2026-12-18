package com.limelight.easytier;

import android.app.Activity;
import android.app.Application;
import android.content.Context;
import android.content.SharedPreferences;
import android.net.ConnectivityManager;
import android.net.Network;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;

import com.limelight.LimeLog;
import com.limelight.network.MeshRoute;
import com.limelight.network.NetworkRouter;
import com.limelight.nvstream.http.ComputerDetails;
import com.limelight.nvstream.http.PairingManager;
import com.limelight.tailscale.TailscaleManager;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.File;
import java.security.SecureRandom;
import java.util.ArrayList;
import java.util.Collection;
import java.util.Collections;
import java.util.IdentityHashMap;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.Executor;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicLong;
import java.util.concurrent.locks.ReentrantReadWriteLock;

/**
 * Application-wide singleton managing the embedded pure-userspace EasyTier mobile engine
 * ({@code libeasytier_mobile.so}), BYO Node configuration & credential persistence,
 * foreground/network-change recovery, {@code uniqueId} zero-repairing host binding,
 * and on-demand 127.0.0.1 loopback proxy targeting.
 */
public final class EasyTierManager {
    public static final String PREFS_NAME = "sidelantern_easytier";
    public static final String KEY_ENABLED = "enabled";
    public static final String KEY_NETWORK_NAME = "network_name";
    public static final String KEY_NETWORK_SECRET = "network_secret";
    public static final String KEY_CUSTOM_PEERS = "custom_peers_json";

    private static final long NETWORK_CHANGE_DEBOUNCE_MS = 600L;
    private static final long LONG_BACKGROUND_THRESHOLD_MS = 15000L;
    private static final long STARTUP_WAIT_TIMEOUT_MS = 10000L;
    private static final long STARTUP_POLL_INTERVAL_MS = 150L;
    private static final int DEFAULT_PROBE_TIMEOUT_MS = 2500;
    private static final int MAX_WAIT_DIRECT_TIMEOUT_MS = 3000;
    private static final char[] HEX_CHARS = "0123456789abcdef".toCharArray();
    private static final SecureRandom SECURE_RANDOM = new SecureRandom();

    public interface Listener {
        void onEasyTierStateChanged(EasyTierState state);
    }

    public interface ConfigStore {
        boolean getBoolean(String key, boolean defaultValue);
        void putBoolean(String key, boolean value);
        String getString(String key, String defaultValue);
        void putString(String key, String value);
    }

    public interface NativeBackend {
        boolean isAvailable();
        String getLoadError();
        long create(String stateDir, EasyTierNative.StateListener listener);
        String start(long handle, String configJson);
        void stop(long handle);
        void destroy(long handle);
        String stateJson(long handle);
        void refreshPeers(long handle);
        void warmupPeers(long handle, String ipsJson);
        String waitForDirect(long handle, String targetIp, int timeoutMs);
        boolean probeHost(long handle, String targetIp, int basePort, int timeoutMs);
        String selectTarget(long handle, String targetIp, int basePort);
        void clearTarget(long handle);
        boolean isProxyingLoopback(long handle);
    }

    public static final class EnsuredRoute {
        public final EasyTierState.Peer peer;
        public final int basePort;

        public EnsuredRoute(EasyTierState.Peer peer, int basePort) {
            this.peer = peer;
            this.basePort = (basePort >= EasyTierState.MIN_BASE_PORT && basePort <= EasyTierState.MAX_BASE_PORT)
                    ? basePort
                    : EasyTierState.DEFAULT_BASE_PORT;
        }
    }

    private static final NativeBackend JNI_BACKEND = new NativeBackend() {
        @Override public boolean isAvailable() { return EasyTierNative.isNativeAvailable(); }
        @Override public String getLoadError() { return EasyTierNative.getLoadError(); }
        @Override public long create(String stateDir, EasyTierNative.StateListener listener) {
            return EasyTierNative.nativeCreate(stateDir, listener);
        }
        @Override public String start(long handle, String configJson) {
            return EasyTierNative.nativeStart(handle, configJson);
        }
        @Override public void stop(long handle) { EasyTierNative.nativeStop(handle); }
        @Override public void destroy(long handle) { EasyTierNative.nativeDestroy(handle); }
        @Override public String stateJson(long handle) { return EasyTierNative.nativeStateJson(handle); }
        @Override public void refreshPeers(long handle) { EasyTierNative.nativeRefreshPeers(handle); }
        @Override public void warmupPeers(long handle, String ipsJson) {
            EasyTierNative.nativeWarmupPeers(handle, ipsJson);
        }
        @Override public String waitForDirect(long handle, String targetIp, int timeoutMs) {
            return EasyTierNative.nativeWaitForDirect(handle, targetIp, timeoutMs);
        }
        @Override public boolean probeHost(long handle, String targetIp, int basePort, int timeoutMs) {
            return EasyTierNative.nativeProbeHost(handle, targetIp, basePort, timeoutMs);
        }
        @Override public String selectTarget(long handle, String targetIp, int basePort) {
            return EasyTierNative.nativeSelectTarget(handle, targetIp, basePort);
        }
        @Override public void clearTarget(long handle) { EasyTierNative.nativeClearTarget(handle); }
        @Override public boolean isProxyingLoopback(long handle) {
            return EasyTierNative.nativeIsProxyingLoopback(handle);
        }
    };

    private static volatile EasyTierManager instance;

    private final Context appContext;
    private final ConfigStore store;
    private final NativeBackend backend;
    private final NetworkRouter explicitRouter;
    private final String stateDirPath;
    private final String clientHostname;
    private final Handler mainHandler;
    private final Executor executor;
    private final ExecutorService stateExecutor;

    private final List<Listener> listeners = new CopyOnWriteArrayList<>();
    private final Object configLock = new Object();
    private final Object lifecycleLock = new Object();
    private final Object engineLock = new Object();
    private final Object recoveryLock = new Object();
    private final ReentrantReadWriteLock handleLock = new ReentrantReadWriteLock();
    private final AtomicLong stateEpoch = new AtomicLong(0L);

    private final AtomicBoolean lifecycleRegistered = new AtomicBoolean(false);
    private final AtomicBoolean networkCallbackRegistered = new AtomicBoolean(false);
    private final Set<Activity> activeActivities = Collections.newSetFromMap(new IdentityHashMap<>());
    private boolean changingConfigurations = false;

    private volatile long nativeHandle = 0L;
    private volatile boolean started = false;
    private volatile EasyTierState state = EasyTierState.stopped();
    private volatile String activeTargetIp = "";
    private volatile int activeTargetBasePort = EasyTierState.DEFAULT_BASE_PORT;
    private volatile String activeTargetUuid = null;

    private volatile boolean appInForeground = false;
    private volatile boolean needsRecovery = false;
    private volatile long backgroundedAtMs = 0L;
    private volatile boolean streamBackgroundGraceActive = false;
    private volatile boolean deferredBackgroundSuspend = false;
    private CountDownLatch inFlightRecovery = null;

    private volatile boolean seenInitialNetwork = false;
    private volatile Network lastActiveNetwork = null;
    private final Runnable debouncedNetworkRecoverRunnable = () -> {
        if (isEnabled() && appInForeground) {
            needsRecovery = true;
            recoverIfNeeded();
        }
    };

    private EasyTierManager(Context context) {
        this.appContext = context.getApplicationContext();
        SharedPreferences prefs = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
        this.store = new ConfigStore() {
            @Override
            public boolean getBoolean(String key, boolean defaultValue) {
                return prefs.getBoolean(key, defaultValue);
            }

            @Override
            public void putBoolean(String key, boolean value) {
                prefs.edit().putBoolean(key, value).apply();
            }

            @Override
            public String getString(String key, String defaultValue) {
                String v = prefs.getString(key, defaultValue);
                return v != null ? v : defaultValue;
            }

            @Override
            public void putString(String key, String value) {
                prefs.edit().putString(key, value).apply();
            }
        };
        this.backend = JNI_BACKEND;
        this.explicitRouter = null;
        File dir = new File(appContext.getFilesDir(), "easytier");
        if (!dir.exists()) {
            //noinspection ResultOfMethodCallIgnored
            dir.mkdirs();
        }
        this.stateDirPath = dir.getAbsolutePath();
        this.clientHostname = EasyTierState.formatClientHostname(Build.MODEL);
        this.mainHandler = new Handler(Looper.getMainLooper());
        ExecutorService exec = Executors.newSingleThreadExecutor(r -> {
            Thread t = new Thread(r, "EasyTierManager");
            t.setDaemon(true);
            return t;
        });
        this.executor = exec;
        this.stateExecutor = createStateExecutor();
        initializeConfig();
    }

    /**
     * Testable constructor allowing JVM unit tests to inject in-memory {@link ConfigStore},
     * mock {@link NativeBackend}, and custom {@link NetworkRouter} without Android runtime dependencies.
     */
    public EasyTierManager(ConfigStore store,
                           NativeBackend backend,
                           NetworkRouter router,
                           String stateDirPath,
                           String clientHostname,
                           Executor executor) {
        this.appContext = null;
        this.store = store;
        this.backend = backend != null ? backend : JNI_BACKEND;
        this.explicitRouter = router;
        this.stateDirPath = stateDirPath != null ? stateDirPath : "";
        this.clientHostname = (clientHostname != null && !clientHostname.trim().isEmpty())
                ? clientHostname.trim()
                : EasyTierState.formatClientHostname("android");
        this.mainHandler = null;
        this.executor = executor != null ? executor : Runnable::run;
        this.stateExecutor = createStateExecutor();
        initializeConfig();
    }

    private static ExecutorService createStateExecutor() {
        return Executors.newSingleThreadExecutor(r -> {
            Thread t = new Thread(r, "EasyTierState");
            t.setDaemon(true);
            return t;
        });
    }

    private static long monotonicMillis() {
        return System.nanoTime() / 1_000_000L;
    }

    public static EasyTierManager getInstance(Context context) {
        if (instance == null) {
            synchronized (EasyTierManager.class) {
                if (instance == null) {
                    instance = new EasyTierManager(context);
                }
            }
        }
        return instance;
    }

    public static EasyTierManager getInstanceIfInitialized() {
        return instance;
    }

    public static boolean isLoopbackTargetForUuid(String uuid) {
        EasyTierManager mgr = instance;
        if (mgr == null || uuid == null || uuid.isEmpty()) {
            return false;
        }
        String targetIp = mgr.activeTargetIp;
        String targetUuid = mgr.activeTargetUuid;
        return targetIp != null && !targetIp.isEmpty() && uuid.equals(targetUuid);
    }

    public static int getActiveTargetBasePort() {
        EasyTierManager mgr = instance;
        return mgr != null ? mgr.activeTargetBasePort : EasyTierState.DEFAULT_BASE_PORT;
    }

    private void initializeConfig() {
        synchronized (configLock) {
            String name = store.getString(KEY_NETWORK_NAME, "").trim();
            String secret = store.getString(KEY_NETWORK_SECRET, "").trim();
            if (name.isEmpty()) {
                store.putString(KEY_NETWORK_NAME, generateNetworkName());
            }
            if (secret.isEmpty()) {
                store.putString(KEY_NETWORK_SECRET, generateNetworkSecret());
            }
            // BYO Node enforcement: auto-disable stale enabled=true when no custom peers exist.
            List<String> peers = readCustomPeersLocked();
            if (store.getBoolean(KEY_ENABLED, false) && peers.isEmpty()) {
                store.putBoolean(KEY_ENABLED, false);
            }
        }
    }

    public static String generateNetworkName() {
        return "sl-" + randomHex(8);
    }

    public static String generateNetworkSecret() {
        return randomHex(16);
    }

    private static String randomHex(int byteCount) {
        byte[] bytes = new byte[byteCount];
        SECURE_RANDOM.nextBytes(bytes);
        char[] out = new char[byteCount * 2];
        for (int i = 0; i < byteCount; i++) {
            int v = bytes[i] & 0xff;
            out[i * 2] = HEX_CHARS[v >>> 4];
            out[i * 2 + 1] = HEX_CHARS[v & 0x0f];
        }
        return new String(out);
    }

    public boolean isNativeAvailable() {
        return backend.isAvailable();
    }

    public boolean isEnabled() {
        synchronized (configLock) {
            return store.getBoolean(KEY_ENABLED, false) && !readCustomPeersLocked().isEmpty();
        }
    }

    public String getNetworkName() {
        synchronized (configLock) {
            return store.getString(KEY_NETWORK_NAME, "");
        }
    }

    public String getNetworkSecret() {
        synchronized (configLock) {
            return store.getString(KEY_NETWORK_SECRET, "");
        }
    }

    public List<String> getCustomPeers() {
        synchronized (configLock) {
            return readCustomPeersLocked();
        }
    }

    public EasyTierState getState() {
        return state;
    }

    public boolean isNeedsRecovery() {
        return needsRecovery;
    }

    public String getActiveTargetIp() {
        return activeTargetIp;
    }

    public String getActiveTargetUuid() {
        return activeTargetUuid;
    }

    public void addListener(Listener listener) {
        if (listener != null && !listeners.contains(listener)) {
            listeners.add(listener);
        }
    }

    public void removeListener(Listener listener) {
        listeners.remove(listener);
    }

    /**
     * Enables or disables EasyTier. Refuses enabling when no BYO Node peer URLs are configured.
     *
     * @return {@code true} if the requested state was applied; {@code false} if enabling was
     *         rejected due to missing BYO node configuration.
     */
    public boolean setEnabled(boolean enabled) {
        synchronized (configLock) {
            if (enabled && readCustomPeersLocked().isEmpty()) {
                store.putBoolean(KEY_ENABLED, false);
                return false;
            }
            store.putBoolean(KEY_ENABLED, enabled);
        }
        if (enabled) {
            executor.execute(() -> startOrRestartInternal(false));
        } else {
            needsRecovery = false;
            executor.execute(this::stopInternal);
        }
        return true;
    }

    /**
     * Validates and persists BYO Node peer URLs. If the normalized list is empty, disables and
     * stops EasyTier. If enabled with valid peers, restarts EasyTier with the updated node list.
     */
    public List<String> setCustomPeers(List<String> rawPeers) {
        List<String> normalized = EasyTierInviteCodec.normalizePeers(rawPeers);
        boolean shouldRestart;
        boolean shouldStop;
        synchronized (configLock) {
            writeCustomPeersLocked(normalized);
            boolean currentlyEnabled = store.getBoolean(KEY_ENABLED, false);
            if (normalized.isEmpty() && currentlyEnabled) {
                store.putBoolean(KEY_ENABLED, false);
                shouldStop = true;
                shouldRestart = false;
            } else {
                shouldStop = false;
                shouldRestart = currentlyEnabled && !normalized.isEmpty();
            }
        }
        if (shouldStop) {
            needsRecovery = false;
            executor.execute(this::stopInternal);
        } else if (shouldRestart) {
            executor.execute(() -> startOrRestartInternal(true));
        }
        return normalized;
    }

    /**
     * Generates a fresh networkName and networkSecret, persists them, and restarts EasyTier if enabled.
     */
    public void regenerateCredentials() {
        boolean shouldRestart;
        synchronized (configLock) {
            store.putString(KEY_NETWORK_NAME, generateNetworkName());
            store.putString(KEY_NETWORK_SECRET, generateNetworkSecret());
            shouldRestart = store.getBoolean(KEY_ENABLED, false) && !readCustomPeersLocked().isEmpty();
        }
        if (shouldRestart) {
            executor.execute(() -> startOrRestartInternal(true));
        }
    }

    /**
     * Decodes a Desktop-compatible {@code sl-et://v1/...} invite token, persists credentials and
     * BYO node URLs, enables EasyTier, and starts/restarts the engine immediately.
     */
    public EasyTierInviteCodec.InvitePayload importInviteToken(String rawToken) {
        EasyTierInviteCodec.InvitePayload payload = EasyTierInviteCodec.decode(rawToken);
        synchronized (configLock) {
            store.putString(KEY_NETWORK_NAME, payload.networkName);
            store.putString(KEY_NETWORK_SECRET, payload.networkSecret);
            writeCustomPeersLocked(payload.peers);
            store.putBoolean(KEY_ENABLED, true);
        }
        executor.execute(() -> startOrRestartInternal(true));
        return payload;
    }

    /**
     * Encodes the current credentials and BYO node URLs into a {@code sl-et://v1/...} invite token.
     */
    public String exportInviteToken() {
        synchronized (configLock) {
            String name = store.getString(KEY_NETWORK_NAME, "");
            String secret = store.getString(KEY_NETWORK_SECRET, "");
            List<String> peers = readCustomPeersLocked();
            return EasyTierInviteCodec.encode(name, secret, peers);
        }
    }

    public void registerLifecycleCallbacks(Application application) {
        if (application != null && lifecycleRegistered.compareAndSet(false, true)) {
            application.registerActivityLifecycleCallbacks(new Application.ActivityLifecycleCallbacks() {
                @Override public void onActivityCreated(Activity activity, Bundle savedInstanceState) {}

                @Override
                public void onActivityStarted(Activity activity) {
                    if (activity == null) {
                        return;
                    }
                    boolean becameForeground = false;
                    synchronized (activeActivities) {
                        boolean wasEmpty = activeActivities.isEmpty();
                        activeActivities.add(activity);
                        boolean fromConfigChange = changingConfigurations;
                        changingConfigurations = false;
                        if (wasEmpty && !fromConfigChange) {
                            appInForeground = true;
                            becameForeground = true;
                        }
                    }
                    if (becameForeground) {
                        onAppForegrounded();
                    }
                }

                @Override public void onActivityResumed(Activity activity) {}
                @Override public void onActivityPaused(Activity activity) {}

                @Override
                public void onActivityStopped(Activity activity) {
                    if (activity == null) {
                        return;
                    }
                    boolean becameBackground = false;
                    synchronized (activeActivities) {
                        activeActivities.remove(activity);
                        if (activity.isChangingConfigurations()) {
                            changingConfigurations = true;
                        } else if (activeActivities.isEmpty()) {
                            changingConfigurations = false;
                            appInForeground = false;
                            becameBackground = true;
                        }
                    }
                    if (becameBackground) {
                        onAppBackgrounded();
                    }
                }

                @Override public void onActivitySaveInstanceState(Activity activity, Bundle outState) {}

                @Override
                public void onActivityDestroyed(Activity activity) {
                    if (activity == null) {
                        return;
                    }
                    synchronized (activeActivities) {
                        activeActivities.remove(activity);
                    }
                }
            });
        }
        registerNetworkCallbackIfNeeded();
    }

    private void registerNetworkCallbackIfNeeded() {
        if (appContext == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.N) {
            return;
        }
        if (!networkCallbackRegistered.compareAndSet(false, true)) {
            return;
        }
        try {
            ConnectivityManager connMgr =
                    (ConnectivityManager) appContext.getSystemService(Context.CONNECTIVITY_SERVICE);
            if (connMgr == null) {
                networkCallbackRegistered.set(false);
                return;
            }
            connMgr.registerDefaultNetworkCallback(new ConnectivityManager.NetworkCallback() {
                @Override
                public void onAvailable(Network network) {
                    if (!seenInitialNetwork) {
                        seenInitialNetwork = true;
                        lastActiveNetwork = network;
                        return;
                    }
                    Network previous = lastActiveNetwork;
                    lastActiveNetwork = network;
                    if (previous != null && previous.equals(network)) {
                        return;
                    }
                    if (isEnabled()) {
                        needsRecovery = true;
                        if (appInForeground && mainHandler != null) {
                            mainHandler.removeCallbacks(debouncedNetworkRecoverRunnable);
                            mainHandler.postDelayed(debouncedNetworkRecoverRunnable, NETWORK_CHANGE_DEBOUNCE_MS);
                        }
                    }
                }

                @Override
                public void onLost(Network network) {
                    if (network != null && network.equals(lastActiveNetwork)) {
                        lastActiveNetwork = null;
                    }
                    if (isEnabled()) {
                        needsRecovery = true;
                    }
                }
            });
        } catch (RuntimeException e) {
            networkCallbackRegistered.set(false);
            LimeLog.warning("EasyTier network callback registration skipped: " + e.getMessage());
        }
    }

    public void markNeedsRecovery() {
        if (isEnabled()) {
            needsRecovery = true;
        }
    }

    /**
     * Defers background recovery/restart while an active stream is inside its 20-second Tier 1
     * background grace window so live EasyTier sockets stay intact.
     */
    public void beginStreamBackgroundGrace() {
        streamBackgroundGraceActive = true;
        deferredBackgroundSuspend = false;
    }

    /**
     * Ends Tier 1 stream background grace deferral. When {@code stillInBackground} is {@code true}
     * (grace expired without returning), marks recovery needed so Tier 2 foreground return heals
     * the EasyTier tunnel cleanly.
     */
    public void endStreamBackgroundGrace(boolean stillInBackground) {
        boolean hadDeferred = deferredBackgroundSuspend;
        streamBackgroundGraceActive = false;
        deferredBackgroundSuspend = false;
        if (stillInBackground && (hadDeferred || !appInForeground) && isEnabled()) {
            needsRecovery = true;
            if (backgroundedAtMs == 0L) {
                backgroundedAtMs = monotonicMillis();
            }
        }
    }

    public boolean isStreamBackgroundGraceActive() {
        return streamBackgroundGraceActive;
    }

    public void onAppBackgrounded() {
        if (mainHandler != null) {
            mainHandler.removeCallbacks(debouncedNetworkRecoverRunnable);
        }
        if (streamBackgroundGraceActive) {
            deferredBackgroundSuspend = true;
            return;
        }
        backgroundedAtMs = monotonicMillis();
    }

    public void onAppForegrounded() {
        appInForeground = true;
        if (!isEnabled()) {
            backgroundedAtMs = 0L;
            return;
        }
        long bgAt = backgroundedAtMs;
        backgroundedAtMs = 0L;
        if (bgAt > 0L && (monotonicMillis() - bgAt) >= LONG_BACKGROUND_THRESHOLD_MS) {
            needsRecovery = true;
        }
        if (!started || nativeHandle == 0L || needsRecovery || !state.isConnected()) {
            recoverIfNeeded();
        } else {
            refreshPeers();
        }
    }

    public void startIfEnabled() {
        if (isEnabled()) {
            executor.execute(() -> startOrRestartInternal(false));
        }
    }

    public void recoverIfNeeded() {
        if (!isEnabled()) {
            return;
        }
        if (!needsRecovery && started && nativeHandle != 0L && state.isConnected()) {
            return;
        }
        executor.execute(() -> recoverIfNeededBlocking(false));
    }

    public boolean recoverIfNeededBlocking() {
        return recoverIfNeededBlocking(false);
    }

    public boolean recoverIfNeededBlocking(boolean force) {
        if (!isEnabled()) {
            needsRecovery = false;
            return false;
        }
        CountDownLatch waitLatch = null;
        CountDownLatch myLatch = null;
        synchronized (recoveryLock) {
            if (inFlightRecovery != null) {
                waitLatch = inFlightRecovery;
            } else if (!force && !needsRecovery && started && nativeHandle != 0L && state.isConnected()) {
                return true;
            } else {
                myLatch = new CountDownLatch(1);
                inFlightRecovery = myLatch;
            }
        }
        if (waitLatch != null) {
            try {
                waitLatch.await();
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
            return state.isConnected();
        }

        try {
            boolean restartRequested = force || needsRecovery;
            boolean shouldRestart = restartRequested || !started || nativeHandle == 0L
                    || (!state.isConnected() && state.phase != EasyTierState.Phase.STARTING);
            if (shouldRestart) {
                startOrRestartInternal(restartRequested || (started && nativeHandle != 0L));
                waitForConnectedSettled();
            } else if (!state.isConnected()) {
                waitForConnectedSettled();
            } else {
                refreshPeersBlocking();
            }
            if (state.isConnected()) {
                needsRecovery = false;
                return true;
            }
            return false;
        } finally {
            synchronized (recoveryLock) {
                inFlightRecovery = null;
                myLatch.countDown();
            }
        }
    }

    public void refreshPeers() {
        executor.execute(this::refreshPeersBlocking);
    }

    private void refreshPeersBlocking() {
        EasyTierState updated = null;
        handleLock.readLock().lock();
        try {
            long handle = nativeHandle;
            if (handle == 0L || !backend.isAvailable()) {
                return;
            }
            backend.refreshPeers(handle);
            String json = backend.stateJson(handle);
            if (json != null && !json.isEmpty()) {
                updated = EasyTierState.fromJson(json);
            }
        } finally {
            handleLock.readLock().unlock();
        }
        if (updated != null) {
            publishState(updated);
        }
    }

    public void warmupPeers(Collection<String> targetIps) {
        if (!isEnabled() || targetIps == null || targetIps.isEmpty() || !backend.isAvailable()) {
            return;
        }
        JSONArray arr = new JSONArray();
        Set<String> dedup = new LinkedHashSet<>();
        for (String raw : targetIps) {
            if (raw != null) {
                String trimmed = raw.trim();
                if (!trimmed.isEmpty() && dedup.add(trimmed)) {
                    arr.put(trimmed);
                }
            }
        }
        if (arr.length() == 0) {
            return;
        }
        final String ipsJson = arr.toString();
        executor.execute(() -> {
            handleLock.readLock().lock();
            try {
                long handle = nativeHandle;
                if (handle == 0L || !state.isConnected() || !backend.isAvailable()) {
                    return;
                }
                backend.warmupPeers(handle, ipsJson);
            } finally {
                handleLock.readLock().unlock();
            }
        });
    }

    public String waitForDirect(String targetIp, int timeoutMs) {
        if (targetIp == null || targetIp.trim().isEmpty()) {
            return EasyTierState.MODE_IDLE;
        }
        String safeIp = targetIp.trim();
        int clamped = Math.max(0, Math.min(MAX_WAIT_DIRECT_TIMEOUT_MS, timeoutMs));
        EasyTierState current = state;
        String currentMode = EasyTierState.resolvePeerConnectionMode(current, safeIp);

        if (isMainThread()) {
            LimeLog.warning("EasyTier waitForDirect called on main thread; returning current mode");
            return currentMode;
        }
        if (EasyTierState.MODE_DIRECT.equals(currentMode)) {
            return EasyTierState.MODE_DIRECT;
        }
        if (!isEnabled() || !current.isConnected() || !backend.isAvailable()) {
            return currentMode;
        }

        String mode;
        EasyTierState updated = null;
        handleLock.readLock().lock();
        try {
            long handle = nativeHandle;
            if (handle == 0L) {
                return currentMode;
            }
            mode = backend.waitForDirect(handle, safeIp, clamped);
            String latestJson = backend.stateJson(handle);
            if (latestJson != null && !latestJson.isEmpty()) {
                updated = EasyTierState.fromJson(latestJson);
            }
        } finally {
            handleLock.readLock().unlock();
        }
        if (updated != null) {
            publishState(updated);
        }
        if (mode != null && !mode.trim().isEmpty()) {
            return EasyTierState.normalizeMode(mode);
        }
        return EasyTierState.resolvePeerConnectionMode(state, safeIp);
    }

    public boolean probeHost(String targetIp, int basePort, int timeoutMs) {
        if (targetIp == null || targetIp.trim().isEmpty()) {
            return false;
        }
        if (!isEnabled() || !state.isConnected() || !backend.isAvailable()) {
            return false;
        }
        int safePort = (basePort >= EasyTierState.MIN_BASE_PORT && basePort <= EasyTierState.MAX_BASE_PORT)
                ? basePort
                : EasyTierState.DEFAULT_BASE_PORT;
        int safeTimeout = timeoutMs > 0 ? timeoutMs : DEFAULT_PROBE_TIMEOUT_MS;
        handleLock.readLock().lock();
        try {
            long handle = nativeHandle;
            if (handle == 0L) {
                return false;
            }
            return backend.probeHost(handle, targetIp.trim(), safePort, safeTimeout);
        } finally {
            handleLock.readLock().unlock();
        }
    }

    public boolean selectTarget(String targetIp, int basePort) {
        if (targetIp == null || targetIp.trim().isEmpty()) {
            clearTarget();
            return false;
        }
        if (!backend.isAvailable()) {
            return false;
        }
        String safeIp = targetIp.trim();
        int safePort = (basePort >= EasyTierState.MIN_BASE_PORT && basePort <= EasyTierState.MAX_BASE_PORT)
                ? basePort
                : EasyTierState.DEFAULT_BASE_PORT;

        EasyTierState refreshed = null;
        String recordedUuid;
        handleLock.readLock().lock();
        try {
            long handle = nativeHandle;
            if (handle == 0L || !state.isConnected()) {
                return false;
            }
            stateEpoch.incrementAndGet();
            String err = backend.selectTarget(handle, safeIp, safePort);
            if (err != null && !err.isEmpty()) {
                LimeLog.warning("EasyTier selectTarget(" + safeIp + ":" + safePort + ") failed: " + err);
                return false;
            }
            stateEpoch.incrementAndGet();
            synchronized (engineLock) {
                if (!safeIp.equals(activeTargetIp)) {
                    activeTargetUuid = null;
                }
                activeTargetIp = safeIp;
                activeTargetBasePort = safePort;
                recordedUuid = activeTargetUuid;
            }
            String json = backend.stateJson(handle);
            if (json != null && !json.isEmpty()) {
                refreshed = EasyTierState.fromJson(json);
            }
        } finally {
            handleLock.readLock().unlock();
        }
        if (refreshed != null) {
            publishState(refreshed);
        } else {
            NetworkRouter router = getRouter();
            if (router != null) {
                if (state.isConnected()) {
                    router.recordActiveTarget(recordedUuid, EasyTierProvider.PROVIDER_ID, safeIp);
                } else {
                    router.clearActiveTargetForProvider(EasyTierProvider.PROVIDER_ID);
                }
            }
        }
        return true;
    }

    public void setActiveTargetUuid(String uuid, String targetIp) {
        boolean matched;
        synchronized (engineLock) {
            matched = targetIp != null && targetIp.equals(activeTargetIp);
            if (matched) {
                activeTargetUuid = uuid;
            }
        }
        if (matched) {
            NetworkRouter router = getRouter();
            if (router != null) {
                if (state.isConnected()) {
                    router.recordActiveTarget(uuid, EasyTierProvider.PROVIDER_ID, targetIp);
                } else {
                    router.clearActiveTargetForProvider(EasyTierProvider.PROVIDER_ID);
                }
            }
        }
    }

    public void clearActiveTargetUuidIfMatches(String uuid) {
        synchronized (engineLock) {
            if (uuid != null && uuid.equals(activeTargetUuid)) {
                activeTargetUuid = null;
            }
        }
    }

    public void clearTarget() {
        EasyTierState refreshed = null;
        handleLock.readLock().lock();
        try {
            long handle = nativeHandle;
            stateEpoch.incrementAndGet();
            if (handle != 0L && backend.isAvailable()) {
                backend.clearTarget(handle);
                stateEpoch.incrementAndGet();
                String json = backend.stateJson(handle);
                if (json != null && !json.isEmpty()) {
                    refreshed = EasyTierState.fromJson(json);
                }
            }
            synchronized (engineLock) {
                activeTargetIp = "";
                activeTargetBasePort = EasyTierState.DEFAULT_BASE_PORT;
                activeTargetUuid = null;
            }
        } finally {
            handleLock.readLock().unlock();
        }
        if (refreshed != null) {
            publishState(refreshed);
        } else {
            NetworkRouter router = getRouter();
            if (router != null) {
                router.clearActiveTargetForProvider(EasyTierProvider.PROVIDER_ID);
            }
        }
    }

    public boolean isProxyingLoopback() {
        handleLock.readLock().lock();
        try {
            long handle = nativeHandle;
            if (handle == 0L || !backend.isAvailable()) {
                return false;
            }
            return backend.isProxyingLoopback(handle);
        } finally {
            handleLock.readLock().unlock();
        }
    }

    public void destroy() {
        // First stop under readLock to cancel any in-flight waitForDirect/probeHost calls
        // before acquiring the exclusive writeLock for teardown.
        handleLock.readLock().lock();
        try {
            long handle = nativeHandle;
            if (handle != 0L && backend.isAvailable()) {
                stateEpoch.incrementAndGet();
                backend.stop(handle);
            }
        } finally {
            handleLock.readLock().unlock();
        }

        handleLock.writeLock().lock();
        try {
            long handle = nativeHandle;
            nativeHandle = 0L;
            started = false;
            stateEpoch.incrementAndGet();
            synchronized (engineLock) {
                activeTargetIp = "";
                activeTargetBasePort = EasyTierState.DEFAULT_BASE_PORT;
                activeTargetUuid = null;
            }
            if (handle != 0L && backend.isAvailable()) {
                backend.destroy(handle);
            }
        } finally {
            handleLock.writeLock().unlock();
        }
        publishState(EasyTierState.stopped());
    }

    public String getPeerConnectionMode(String targetIp) {
        return EasyTierState.resolvePeerConnectionMode(state, targetIp);
    }

    /**
     * Zero re-pairing via {@code uniqueId}: correlates discovered online SideLantern peers
     * with already-paired {@link ComputerDetails} hosts by case-insensitive UUID match,
     * persisting the EasyTier peer binding inside {@link NetworkRouter}.
     *
     * @return number of hosts matched and bound/updated.
     */
    public int syncUniqueIdBindings(Collection<ComputerDetails> computers, NetworkRouter router) {
        if (computers == null || computers.isEmpty() || router == null) {
            return 0;
        }
        List<String> knownUuids = new ArrayList<>();
        for (ComputerDetails computer : computers) {
            if (computer != null && computer.uuid != null && !computer.uuid.trim().isEmpty()) {
                knownUuids.add(computer.uuid.trim());
            }
        }
        return bindDiscoveredPeersByUniqueId(knownUuids, state.peers, router);
    }

    /**
     * Pure-Java helper matching discovered online SideLantern peers against known host UUIDs
     * by case-insensitive {@code uniqueId} and recording bindings under {@code "easytier"}.
     */
    public static int bindDiscoveredPeersByUniqueId(Collection<String> knownHostUuids,
                                                    List<EasyTierState.Peer> peers,
                                                    NetworkRouter router) {
        if (knownHostUuids == null || knownHostUuids.isEmpty()
                || peers == null || peers.isEmpty() || router == null) {
            return 0;
        }
        Map<String, String> lowerToCanonicalUuid = new LinkedHashMap<>();
        for (String uuid : knownHostUuids) {
            if (uuid != null && !uuid.trim().isEmpty()) {
                String trimmed = uuid.trim();
                lowerToCanonicalUuid.put(trimmed.toLowerCase(Locale.ROOT), trimmed);
            }
        }
        if (lowerToCanonicalUuid.isEmpty()) {
            return 0;
        }

        int boundCount = 0;
        for (EasyTierState.Peer peer : peers) {
            if (peer == null || !peer.online || !peer.isSideLantern
                    || peer.ip.isEmpty() || peer.uniqueId.isEmpty()) {
                continue;
            }
            String canonicalUuid = lowerToCanonicalUuid.get(peer.uniqueId.toLowerCase(Locale.ROOT));
            if (canonicalUuid == null) {
                continue;
            }
            MeshRoute.HostBinding existing = router.getBinding(canonicalUuid, EasyTierProvider.PROVIDER_ID);
            int fallbackPort = existing != null ? existing.basePort : EasyTierState.DEFAULT_BASE_PORT;
            int resolvedPort = peer.resolveBasePort(fallbackPort);
            MeshRoute.HostBinding updated = new MeshRoute.HostBinding(
                    EasyTierProvider.PROVIDER_ID,
                    peer.ip,
                    peer.id,
                    peer.hostname,
                    resolvedPort);
            if (!updated.equals(existing)) {
                router.bindHost(canonicalUuid, updated);
            }
            boundCount++;
        }
        return boundCount;
    }

    public void bindHostUuid(String uuid, EasyTierState.Peer peer) {
        if (uuid == null || uuid.trim().isEmpty() || peer == null || peer.ip.isEmpty()) {
            return;
        }
        NetworkRouter router = getRouter();
        if (router == null) {
            return;
        }
        MeshRoute.HostBinding existing = router.getBinding(uuid, EasyTierProvider.PROVIDER_ID);
        int fallbackPort = existing != null ? existing.basePort : EasyTierState.DEFAULT_BASE_PORT;
        int resolvedPort = peer.resolveBasePort(fallbackPort);
        router.bindHost(uuid, new MeshRoute.HostBinding(
                EasyTierProvider.PROVIDER_ID,
                peer.ip,
                peer.id,
                peer.hostname,
                resolvedPort));
    }

    public void bindHostUuidFromActiveTarget(String uuid, String fallbackHostname, int basePort) {
        if (uuid == null || uuid.trim().isEmpty()) {
            return;
        }
        String ip = activeTargetIp;
        if (ip == null || ip.isEmpty()) {
            return;
        }
        NetworkRouter router = getRouter();
        if (router == null) {
            return;
        }
        EasyTierState current = state;
        EasyTierState.Peer matched = null;
        for (EasyTierState.Peer peer : current.peers) {
            if (peer != null && ip.equals(peer.ip)) {
                matched = peer;
                break;
            }
        }
        if (matched != null) {
            int port = matched.resolveBasePort(basePort);
            router.bindHost(uuid, new MeshRoute.HostBinding(
                    EasyTierProvider.PROVIDER_ID, matched.ip, matched.id, matched.hostname, port));
            clearTailscaleHostRoute(uuid);
            MeshRoute route = matched.isRelay() ? MeshRoute.MESH_RELAY : MeshRoute.MESH_DIRECT;
            router.setHostRoute(uuid, route, EasyTierProvider.PROVIDER_ID, matched.relay);
        } else {
            router.bindHost(uuid, new MeshRoute.HostBinding(
                    EasyTierProvider.PROVIDER_ID,
                    ip,
                    "",
                    fallbackHostname != null ? fallbackHostname : "",
                    basePort));
            clearTailscaleHostRoute(uuid);
            MeshRoute route = EasyTierState.MODE_RELAY.equals(current.connectionMode)
                    ? MeshRoute.MESH_RELAY
                    : MeshRoute.MESH_DIRECT;
            router.setHostRoute(uuid, route, EasyTierProvider.PROVIDER_ID, current.relay);
        }
    }

    private void clearTailscaleHostRoute(String uuid) {
        if (uuid == null || uuid.isEmpty()) {
            return;
        }
        TailscaleManager ts = appContext != null
                ? TailscaleManager.getInstance(appContext)
                : TailscaleManager.getInstanceIfInitialized();
        if (ts != null) {
            ts.clearHostRoute(uuid);
        }
    }

    public void removeHostBinding(String uuid) {
        if (uuid == null || uuid.isEmpty()) {
            return;
        }
        clearActiveTargetUuidIfMatches(uuid);
        NetworkRouter router = getRouter();
        if (router != null) {
            router.removeBinding(uuid, EasyTierProvider.PROVIDER_ID);
        }
    }

    public EasyTierState.Peer findMatchingOnlinePeerForHost(ComputerDetails computer) {
        if (computer == null) {
            return null;
        }
        NetworkRouter router = getRouter();
        MeshRoute.HostBinding binding = (router != null && computer.uuid != null)
                ? router.getBinding(computer.uuid, EasyTierProvider.PROVIDER_ID)
                : null;
        return EasyTierState.findMatchingOnlinePeer(computer.uuid, computer.name, binding, state.peers);
    }

    public boolean hasEasyTierAssociationForHost(ComputerDetails computer) {
        if (computer == null) {
            return false;
        }
        if (isLoopbackTargetForUuid(computer.uuid)) {
            return true;
        }
        NetworkRouter router = getRouter();
        if (router != null && computer.uuid != null
                && router.getBinding(computer.uuid, EasyTierProvider.PROVIDER_ID) != null) {
            return true;
        }
        return findMatchingOnlinePeerForHost(computer) != null;
    }

    public Set<String> collectPairedEasyTierIps(Collection<ComputerDetails> computers) {
        Set<String> ips = new LinkedHashSet<>();
        NetworkRouter router = getRouter();
        if (computers != null) {
            for (ComputerDetails c : computers) {
                if (c == null || c.pairState != PairingManager.PairState.PAIRED) {
                    continue;
                }
                EasyTierState.Peer matched = findMatchingOnlinePeerForHost(c);
                if (matched != null && !matched.ip.isEmpty()) {
                    ips.add(matched.ip);
                } else if (router != null && c.uuid != null) {
                    MeshRoute.HostBinding b = router.getBinding(c.uuid, EasyTierProvider.PROVIDER_ID);
                    if (b != null && !b.peerIp.isEmpty()) {
                        ips.add(b.peerIp);
                    }
                }
            }
        }
        if (activeTargetIp != null && !activeTargetIp.isEmpty()) {
            ips.add(activeTargetIp);
        }
        return ips;
    }

    /**
     * Ensures EasyTier is connected, locates the matching online peer for {@code computer},
     * switches the single loopback slot through {@link NetworkRouter#selectTarget} (releasing
     * any previous provider cleanly), and persists the binding + route.
     */
    public EnsuredRoute ensureRouteForHostBlocking(ComputerDetails computer) throws Exception {
        if (computer == null) {
            throw new IllegalArgumentException("computer must not be null");
        }
        if (!isEnabled()) {
            throw new IllegalStateException("EasyTier is disabled");
        }
        if (!state.isConnected() || needsRecovery) {
            recoverIfNeededBlocking(false);
        }
        if (!state.isConnected()) {
            throw new IllegalStateException("EasyTier is not connected (" + state.phase.wireValue() + ")");
        }
        refreshPeersBlocking();
        EasyTierState.Peer peer = findMatchingOnlinePeerForHost(computer);
        if (peer == null || peer.ip.isEmpty()) {
            throw new IllegalStateException("No online EasyTier peer matched " + computer.name);
        }
        NetworkRouter router = getRouter();
        MeshRoute.HostBinding existing = (router != null && computer.uuid != null)
                ? router.getBinding(computer.uuid, EasyTierProvider.PROVIDER_ID)
                : null;
        int fallbackPort = existing != null ? existing.basePort : EasyTierState.DEFAULT_BASE_PORT;
        int basePort = peer.resolveBasePort(fallbackPort);

        boolean ok;
        if (router != null) {
            ok = router.selectTarget(computer.uuid, EasyTierProvider.PROVIDER_ID, peer.ip, basePort);
        } else {
            ok = selectTarget(peer.ip, basePort);
        }
        if (!ok) {
            throw new IllegalStateException("Failed to mount EasyTier loopback proxy for " + peer.ip);
        }
        if (computer.uuid != null && !computer.uuid.isEmpty()) {
            bindHostUuid(computer.uuid, peer);
            setActiveTargetUuid(computer.uuid, peer.ip);
            clearTailscaleHostRoute(computer.uuid);
            if (router != null) {
                MeshRoute route = peer.isRelay() ? MeshRoute.MESH_RELAY : MeshRoute.MESH_DIRECT;
                router.setHostRoute(computer.uuid, route, EasyTierProvider.PROVIDER_ID, peer.relay);
            }
        }
        return new EnsuredRoute(peer, basePort);
    }

    private void handleNativeStateJson(String stateJson, long callbackEpoch) {
        if (callbackEpoch < stateEpoch.get()) {
            return;
        }
        EasyTierState parsed = EasyTierState.fromJson(stateJson);
        synchronized (engineLock) {
            if (callbackEpoch < stateEpoch.get()) {
                return;
            }
            if (parsed.targetIp.isEmpty()) {
                activeTargetIp = "";
                activeTargetUuid = null;
            } else {
                if (!parsed.targetIp.equals(activeTargetIp)) {
                    activeTargetUuid = null;
                }
                activeTargetIp = parsed.targetIp;
                if (parsed.targetBasePort > 0) {
                    activeTargetBasePort = parsed.targetBasePort;
                }
            }
        }
        publishState(parsed);
    }

    private void startOrRestartInternal(boolean forceRestart) {
        String configJson;
        synchronized (configLock) {
            if (!store.getBoolean(KEY_ENABLED, false)) {
                return;
            }
            List<String> peers = readCustomPeersLocked();
            if (peers.isEmpty()) {
                store.putBoolean(KEY_ENABLED, false);
                publishState(EasyTierState.stopped());
                return;
            }
            String networkName = store.getString(KEY_NETWORK_NAME, "");
            String networkSecret = store.getString(KEY_NETWORK_SECRET, "");
            configJson = buildStartConfigJson(networkName, networkSecret, peers, clientHostname);
        }

        if (!backend.isAvailable()) {
            String err = backend.getLoadError();
            String msg = (err != null && !err.isEmpty())
                    ? ("EasyTier native library unavailable: " + err)
                    : "EasyTier native library unavailable";
            LimeLog.warning(msg);
            publishState(EasyTierState.errorState(msg));
            return;
        }

        EasyTierState nextState = null;
        synchronized (lifecycleLock) {
            if (!forceRestart && started && nativeHandle != 0L
                    && state.phase != EasyTierState.Phase.STOPPED
                    && state.phase != EasyTierState.Phase.ERROR) {
                return;
            }
            long handle = nativeHandle;
            if (handle == 0L) {
                handleLock.writeLock().lock();
                try {
                    if (nativeHandle == 0L) {
                        // CRITICAL: NEVER acquire engineLock or call publishState / NetworkRouter
                        // synchronously on the Tokio JNI callback thread. Dispatch asynchronously
                        // to the dedicated single-thread stateExecutor so lock-order inversion is
                        // impossible between Rust CallbackSlot and Java locks.
                        EasyTierNative.StateListener nativeListener = stateJson -> {
                            final long epoch = stateEpoch.get();
                            stateExecutor.execute(() -> handleNativeStateJson(stateJson, epoch));
                        };
                        nativeHandle = backend.create(stateDirPath, nativeListener);
                    }
                    handle = nativeHandle;
                } finally {
                    handleLock.writeLock().unlock();
                }
                if (handle == 0L) {
                    started = false;
                    nextState = EasyTierState.errorState("Failed to initialize EasyTier mobile engine");
                }
            } else if (forceRestart) {
                stateEpoch.incrementAndGet();
                handleLock.readLock().lock();
                try {
                    long cur = nativeHandle;
                    if (cur != 0L && backend.isAvailable()) {
                        backend.stop(cur);
                    }
                } finally {
                    handleLock.readLock().unlock();
                }
                started = false;
                synchronized (engineLock) {
                    activeTargetIp = "";
                    activeTargetBasePort = EasyTierState.DEFAULT_BASE_PORT;
                    activeTargetUuid = null;
                }
            }

            if (nextState == null) {
                stateEpoch.incrementAndGet();
                handleLock.readLock().lock();
                try {
                    long cur = nativeHandle;
                    if (cur == 0L) {
                        started = false;
                        nextState = EasyTierState.errorState("Failed to initialize EasyTier mobile engine");
                    } else {
                        String startErr = backend.start(cur, configJson);
                        if (startErr != null && !startErr.isEmpty()) {
                            started = false;
                            LimeLog.warning("EasyTier start failed: " + startErr);
                            nextState = EasyTierState.errorState(startErr);
                        } else {
                            started = true;
                            stateEpoch.incrementAndGet();
                            String json = backend.stateJson(cur);
                            nextState = (json != null && !json.isEmpty())
                                    ? EasyTierState.fromJson(json)
                                    : EasyTierState.starting();
                        }
                    }
                } finally {
                    handleLock.readLock().unlock();
                }
            }
        }

        if (nextState != null) {
            publishState(nextState);
        }
    }

    private void stopInternal() {
        synchronized (lifecycleLock) {
            started = false;
            stateEpoch.incrementAndGet();
            synchronized (engineLock) {
                activeTargetIp = "";
                activeTargetBasePort = EasyTierState.DEFAULT_BASE_PORT;
                activeTargetUuid = null;
            }
            handleLock.readLock().lock();
            try {
                long handle = nativeHandle;
                if (handle != 0L && backend.isAvailable()) {
                    backend.stop(handle);
                }
            } finally {
                handleLock.readLock().unlock();
            }
        }
        publishState(EasyTierState.stopped());
    }

    private void waitForConnectedSettled() {
        long deadline = System.currentTimeMillis() + STARTUP_WAIT_TIMEOUT_MS;
        while (System.currentTimeMillis() < deadline) {
            EasyTierState current = state;
            if (current.isConnected()
                    || current.phase == EasyTierState.Phase.ERROR
                    || current.phase == EasyTierState.Phase.STOPPED) {
                return;
            }
            try {
                Thread.sleep(STARTUP_POLL_INTERVAL_MS);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                return;
            }
        }
    }

    private void publishState(EasyTierState next) {
        EasyTierState resolved = next != null ? next : EasyTierState.stopped();
        this.state = resolved;

        NetworkRouter router = getRouter();
        if (router != null) {
            String targetIp;
            String targetUuid;
            synchronized (engineLock) {
                targetIp = activeTargetIp;
                targetUuid = activeTargetUuid;
            }
            if (resolved.isConnected() && targetIp != null && !targetIp.isEmpty()) {
                router.recordActiveTarget(targetUuid, EasyTierProvider.PROVIDER_ID, targetIp);
            } else {
                router.clearActiveTargetForProvider(EasyTierProvider.PROVIDER_ID);
            }
            router.notifyProviderStateChanged(EasyTierProvider.PROVIDER_ID);
        }

        Runnable notify = () -> {
            for (Listener l : listeners) {
                l.onEasyTierStateChanged(resolved);
            }
        };
        if (mainHandler != null) {
            mainHandler.post(notify);
        } else {
            notify.run();
        }
    }

    private NetworkRouter getRouter() {
        if (explicitRouter != null) {
            return explicitRouter;
        }
        NetworkRouter router = NetworkRouter.getInstanceIfInitialized();
        if (router == null && appContext != null) {
            router = NetworkRouter.getInstance(appContext);
        }
        return router;
    }

    private List<String> readCustomPeersLocked() {
        String raw = store.getString(KEY_CUSTOM_PEERS, "");
        if (raw == null || raw.trim().isEmpty()) {
            return Collections.emptyList();
        }
        try {
            JSONArray arr = new JSONArray(raw);
            List<String> items = new ArrayList<>(arr.length());
            for (int i = 0; i < arr.length(); i++) {
                String entry = arr.optString(i, "").trim();
                if (!entry.isEmpty()) {
                    try {
                        items.add(EasyTierInviteCodec.validatePeerUrl(entry));
                    } catch (IllegalArgumentException ignored) {
                        // Drop corrupted legacy entries safely.
                    }
                }
            }
            return Collections.unmodifiableList(items);
        } catch (JSONException e) {
            return Collections.emptyList();
        }
    }

    private void writeCustomPeersLocked(List<String> peers) {
        JSONArray arr = new JSONArray();
        if (peers != null) {
            for (String p : peers) {
                arr.put(p);
            }
        }
        store.putString(KEY_CUSTOM_PEERS, arr.toString());
    }

    static String buildStartConfigJson(String networkName,
                                       String networkSecret,
                                       List<String> peers,
                                       String hostname) {
        try {
            JSONObject obj = new JSONObject();
            obj.put("networkName", networkName != null ? networkName : "");
            obj.put("networkSecret", networkSecret != null ? networkSecret : "");
            JSONArray peersArr = new JSONArray();
            if (peers != null) {
                for (String peer : peers) {
                    peersArr.put(peer);
                }
            }
            obj.put("peers", peersArr);
            obj.put("hostname", hostname != null ? hostname : "");
            return obj.toString();
        } catch (JSONException e) {
            throw new IllegalStateException("Failed to build EasyTier start config JSON", e);
        }
    }

    private boolean isMainThread() {
        if (mainHandler == null) {
            return false;
        }
        try {
            return Looper.myLooper() == Looper.getMainLooper();
        } catch (RuntimeException e) {
            return false;
        }
    }
}
