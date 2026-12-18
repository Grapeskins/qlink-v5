package com.limelight.tailscale;

import android.app.Activity;
import android.app.Application;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.net.ConnectivityManager;
import android.net.LinkAddress;
import android.net.LinkProperties;
import android.net.Network;
import android.net.RouteInfo;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.widget.Toast;

import com.limelight.LimeLog;
import com.limelight.R;
import com.limelight.network.MeshRoute;
import com.limelight.network.NetworkRouter;
import com.limelight.nvstream.http.ComputerDetails;
import com.limelight.nvstream.http.PairingManager;
import com.sidelantern.tsnet.tsnetmobile.Client;
import com.sidelantern.tsnet.tsnetmobile.EventListener;
import com.sidelantern.tsnet.tsnetmobile.Tsnetmobile;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.File;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.util.Arrays;
import java.util.Collection;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * Application-wide singleton managing the embedded tsnet-mobile client,
 * Tailscale auth lifecycle, process-level foreground/background recovery,
 * network-change self-healing, persisted host-to-peer bindings, per-host
 * route tracking, and on-demand 127.0.0.1 loopback proxy targeting.
 */
public final class TailscaleManager {
    private static final String PREFS_NAME = "sidelantern_tailscale";
    private static final String KEY_ENABLED = "enabled";
    private static final String KEY_PEER_BINDINGS = "peer_bindings_json";
    private static final String KEY_LAST_TARGET_UUID = "last_active_target_uuid";
    private static final String KEY_LAST_TARGET_IP = "last_active_target_ip";
    private static final String KEY_LAST_TARGET_PORT = "last_active_target_port";

    private static final long NETWORK_CHANGE_DEBOUNCE_MS = 600L;
    private static final long STARTUP_WAIT_TIMEOUT_MS = 12000L;
    private static final long STARTUP_POLL_INTERVAL_MS = 150L;
    private static final long SELF_HEAL_COOLDOWN_MS = 15000L;
    private static final int DEFAULT_PROBE_TIMEOUT_MS = 2500;

    public interface Listener {
        void onTailscaleStateChanged(TailscaleState state);
    }

    public static final class EnsuredRoute {
        public final TailscaleState.Peer peer;
        public final int basePort;

        public EnsuredRoute(TailscaleState.Peer peer, int basePort) {
            this.peer = peer;
            this.basePort = basePort > 0 ? basePort : TailscaleState.DEFAULT_BASE_PORT;
        }
    }

    private static volatile TailscaleManager instance;

    private static final Object reflectionLock = new Object();
    private static volatile boolean reflectionResolved = false;
    private static volatile Method resumeMethod;
    private static volatile Method probeHostMethod;
    private static volatile Method markStaleMethod;
    private static volatile Method warmupPeersMethod;
    private static volatile Method waitForDirectMethod;
    private static volatile boolean waitForDirectTakesInt = false;

    private final Context appContext;
    private final SharedPreferences prefs;
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final ExecutorService executor = Executors.newSingleThreadExecutor(r -> {
        Thread t = new Thread(r, "TailscaleManager");
        t.setDaemon(true);
        return t;
    });
    private final List<Listener> listeners = new CopyOnWriteArrayList<>();
    private final Object clientLock = new Object();
    private final Object recoveryLock = new Object();
    private final Object bindingsLock = new Object();

    private final ConcurrentHashMap<String, TailscaleState.PeerBinding> peerBindings = new ConcurrentHashMap<>();
    private final ConcurrentHashMap<String, TailscaleState.RouteInfo> hostRoutes = new ConcurrentHashMap<>();
    private final ConcurrentHashMap<String, Long> peerGraceUntilElapsedMs = new ConcurrentHashMap<>();
    private volatile long directGraceUntilElapsedMs = 0L;

    private final AtomicBoolean lifecycleRegistered = new AtomicBoolean(false);
    private final AtomicBoolean networkCallbackRegistered = new AtomicBoolean(false);
    private final AtomicInteger startedActivities = new AtomicInteger(0);

    private Client client;
    private boolean started = false;
    private volatile TailscaleState state = TailscaleState.stopped();
    private volatile String activeTargetIp = "";
    private volatile int activeTargetBasePort = TailscaleState.DEFAULT_BASE_PORT;
    private volatile String activeTargetUuid = null;
    private volatile String lastActiveTargetUuid = null;
    private volatile String lastActiveTargetIp = "";
    private volatile int lastActiveTargetPort = TailscaleState.DEFAULT_BASE_PORT;

    private volatile boolean appInForeground = false;
    private volatile boolean needsRecovery = false;
    private volatile long backgroundedAtElapsedMs = 0L;
    private volatile long lastSelfHealAttemptMs = 0L;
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

    private TailscaleManager(Context context) {
        this.appContext = context.getApplicationContext();
        this.prefs = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
        loadPersistedState();
    }

    public static TailscaleManager getInstance(Context context) {
        if (instance == null) {
            synchronized (TailscaleManager.class) {
                if (instance == null) {
                    instance = new TailscaleManager(context);
                }
            }
        }
        return instance;
    }

    public static TailscaleManager getInstanceIfInitialized() {
        return instance;
    }

    public static boolean isLoopbackTargetForUuid(String uuid) {
        TailscaleManager mgr = instance;
        if (mgr == null || uuid == null || uuid.isEmpty()) {
            return false;
        }
        String targetIp = mgr.activeTargetIp;
        String targetUuid = mgr.activeTargetUuid;
        return targetIp != null && !targetIp.isEmpty() && uuid.equals(targetUuid);
    }

    public static int getActiveTargetBasePort() {
        TailscaleManager mgr = instance;
        return mgr != null ? mgr.activeTargetBasePort : TailscaleState.DEFAULT_BASE_PORT;
    }

    public boolean isNeedsRecovery() {
        return needsRecovery;
    }

    public boolean isAppInForeground() {
        return appInForeground;
    }

    public long getBackgroundedAtElapsedMs() {
        return backgroundedAtElapsedMs;
    }

    public boolean isEnabled() {
        return prefs.getBoolean(KEY_ENABLED, false);
    }

    public TailscaleState getState() {
        return state;
    }

    public String getActiveTargetIp() {
        return activeTargetIp;
    }

    public String getLastActiveTargetUuid() {
        return lastActiveTargetUuid;
    }

    public String getLastActiveTargetIp() {
        return lastActiveTargetIp;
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
     * Idempotently registers process-wide activity lifecycle callbacks (tracking true
     * foreground/background transitions across Activity switches while ignoring
     * configuration changes) and a debounced ConnectivityManager network callback.
     */
    public void registerLifecycleCallbacks(Application application) {
        if (application != null && lifecycleRegistered.compareAndSet(false, true)) {
            application.registerActivityLifecycleCallbacks(new Application.ActivityLifecycleCallbacks() {
                @Override
                public void onActivityCreated(Activity activity, Bundle savedInstanceState) {
                }

                @Override
                public void onActivityStarted(Activity activity) {
                    if (activity != null && activity.isChangingConfigurations()) {
                        return;
                    }
                    int prev = startedActivities.getAndIncrement();
                    if (prev <= 0) {
                        if (prev < 0) {
                            startedActivities.set(1);
                        }
                        appInForeground = true;
                        onAppForegrounded();
                    }
                }

                @Override
                public void onActivityResumed(Activity activity) {
                }

                @Override
                public void onActivityPaused(Activity activity) {
                }

                @Override
                public void onActivityStopped(Activity activity) {
                    if (activity != null && activity.isChangingConfigurations()) {
                        return;
                    }
                    int remaining = startedActivities.decrementAndGet();
                    if (remaining <= 0) {
                        startedActivities.set(0);
                        appInForeground = false;
                        onAppBackgrounded();
                    }
                }

                @Override
                public void onActivitySaveInstanceState(Activity activity, Bundle outState) {
                }

                @Override
                public void onActivityDestroyed(Activity activity) {
                }
            });
        }
        registerNetworkCallbackIfNeeded();
    }

    private void registerNetworkCallbackIfNeeded() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) {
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
                        if (appInForeground) {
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
            LimeLog.warning("Tailscale network callback registration skipped: " + e.getMessage());
        }
    }

    /**
     * Defers background {@code markStale} / forced tunnel recovery while an active stream is
     * inside its 20-second Tier 1 background grace window so live overlay sockets stay intact.
     */
    public void beginStreamBackgroundGrace() {
        streamBackgroundGraceActive = true;
        deferredBackgroundSuspend = false;
    }

    /**
     * Ends Tier 1 stream background grace deferral. If {@code stillInBackground} is {@code true}
     * (grace expired without returning to foreground), executes the deferred background suspend
     * immediately so the tunnel recovers cleanly on future Tier 2 foreground return.
     */
    public void endStreamBackgroundGrace(boolean stillInBackground) {
        boolean hadDeferred = deferredBackgroundSuspend;
        streamBackgroundGraceActive = false;
        deferredBackgroundSuspend = false;
        if (stillInBackground && (hadDeferred || !appInForeground) && isEnabled()) {
            LimeLog.info("Tailscale executing deferred background suspend after stream grace expiry");
            performBackgroundSuspend();
        }
    }

    public boolean isStreamBackgroundGraceActive() {
        return streamBackgroundGraceActive;
    }

    private void performBackgroundSuspend() {
        needsRecovery = true;
        executor.execute(() -> {
            synchronized (clientLock) {
                if (client != null) {
                    invokeMarkStaleQuietly(client);
                }
            }
        });
    }

    public void onAppBackgrounded() {
        backgroundedAtElapsedMs = SystemClock.elapsedRealtime();
        mainHandler.removeCallbacks(debouncedNetworkRecoverRunnable);
        if (!isEnabled()) {
            return;
        }
        if (streamBackgroundGraceActive) {
            deferredBackgroundSuspend = true;
            LimeLog.info("Tailscale deferring background markStale during stream grace window");
            return;
        }
        performBackgroundSuspend();
    }

    public void startIfEnabled() {
        if (isEnabled()) {
            executor.execute(this::ensureStartedLocked);
        }
    }

    public void onAppForegrounded() {
        appInForeground = true;
        if (!isEnabled()) {
            return;
        }
        beginDirectOptimizationGrace();
        if (!started || client == null) {
            startIfEnabled();
        } else if (needsRecovery || TailscaleState.PHASE_ERROR.equals(state.phase)) {
            recoverIfNeeded();
        } else if (state.isRunning()) {
            refreshPeers();
        } else {
            startIfEnabled();
        }
    }

    /**
     * Schedules serialized, coalesced tunnel recovery in the background if Tailscale is
     * enabled and recovery is required.
     */
    public void recoverIfNeeded() {
        if (!isEnabled()) {
            return;
        }
        if (!needsRecovery && started && client != null && state.isRunning()) {
            return;
        }
        executor.execute(() -> recoverIfNeededBlocking(false));
    }

    /**
     * Synchronously performs or coalesces with an in-flight Tailscale tunnel recovery.
     * Returns true when Tailscale ends in PHASE_RUNNING.
     */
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
            } else if (!force && !needsRecovery && started && client != null && state.isRunning()) {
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
            return state.isRunning() && !needsRecovery;
        }

        try {
            TailscaleState priorState = state;
            boolean awaitingInitialStart = started && client != null
                    && TailscaleState.PHASE_STARTING.equals(priorState.phase)
                    && !needsRecovery
                    && !force;
            if (!awaitingInitialStart) {
                publishState(TailscaleState.recoveringFrom(priorState));
            }
            synchronized (clientLock) {
                if (!isEnabled()) {
                    needsRecovery = false;
                    return false;
                }
                boolean wasCold = !started || client == null
                        || TailscaleState.PHASE_STOPPED.equals(priorState.phase);
                if (wasCold) {
                    ensureStartedLocked();
                    waitForStartupSettledLocked();
                } else if (awaitingInitialStart) {
                    waitForStartupSettledLocked();
                } else {
                    invokeResumeLocked();
                }

                if (client != null && state.isRunning()) {
                    try {
                        client.refreshPeers();
                        publishState(TailscaleState.parse(client.getStateJSON()));
                    } catch (Exception e) {
                        LimeLog.warning("Tailscale peer refresh after recovery failed: " + e.getMessage());
                    }
                }
            }

            TailscaleState current = state;
            if (current.isRunning()) {
                needsRecovery = false;
                beginDirectOptimizationGrace();
                Set<String> boundIps = collectPairedTailscaleIps(null);
                if (!boundIps.isEmpty()) {
                    warmupPeers(boundIps);
                }
                return true;
            }
            if (current.needsLogin()
                    || TailscaleState.PHASE_NEEDS_MACHINE_AUTH.equals(current.phase)
                    || TailscaleState.PHASE_ERROR.equals(current.phase)
                    || TailscaleState.PHASE_STOPPED.equals(current.phase)) {
                needsRecovery = false;
            }
            return false;
        } catch (Exception e) {
            LimeLog.warning("Tailscale recovery failed: " + e.getMessage());
            needsRecovery = false;
            publishState(TailscaleState.errorState(e.getMessage()));
            return false;
        } finally {
            synchronized (recoveryLock) {
                inFlightRecovery = null;
                myLatch.countDown();
            }
        }
    }

    /**
     * Rate-limited self-heal triggered when an active 127.0.0.1 probe fails unexpectedly.
     */
    public boolean trySelfHealActiveTargetBlocking() {
        if (!isEnabled()) {
            return false;
        }
        long now = SystemClock.elapsedRealtime();
        if (now - lastSelfHealAttemptMs < SELF_HEAL_COOLDOWN_MS) {
            return false;
        }
        lastSelfHealAttemptMs = now;
        needsRecovery = true;
        return recoverIfNeededBlocking(true);
    }

    public void setEnabled(boolean enabled) {
        prefs.edit().putBoolean(KEY_ENABLED, enabled).apply();
        executor.execute(() -> {
            if (enabled) {
                ensureStartedLocked();
            } else {
                needsRecovery = false;
                clearAllTailscaleRoutes();
                stopLocked();
            }
        });
    }

    public void login() {
        executor.execute(() -> {
            synchronized (clientLock) {
                ensureStartedLocked();
                if (client == null) {
                    return;
                }
                try {
                    client.login();
                    publishState(TailscaleState.parse(client.getStateJSON()));
                } catch (Exception e) {
                    LimeLog.warning("Tailscale login failed: " + e.getMessage());
                    publishState(TailscaleState.errorState(e.getMessage()));
                }
            }
        });
    }

    public void logout() {
        executor.execute(() -> {
            synchronized (clientLock) {
                needsRecovery = false;
                clearDirectOptimizationGrace();
                clearTargetMetadata(true);
                clearAllTailscaleRoutes();
                if (client == null) {
                    return;
                }
                try {
                    client.logout();
                    publishState(TailscaleState.parse(client.getStateJSON()));
                } catch (Exception e) {
                    LimeLog.warning("Tailscale logout failed: " + e.getMessage());
                    publishState(TailscaleState.errorState(e.getMessage()));
                }
            }
        });
    }

    public void refreshPeers() {
        executor.execute(() -> {
            synchronized (clientLock) {
                if (client == null) {
                    return;
                }
                try {
                    client.refreshPeers();
                    publishState(TailscaleState.parse(client.getStateJSON()));
                } catch (Exception e) {
                    LimeLog.warning("Tailscale refreshPeers failed: " + e.getMessage());
                }
            }
        });
    }

    /**
     * Triggers non-blocking DISCO P2P pre-warming for the given Tailscale peer IPs and
     * extends the 2-second direct-optimization grace window for smooth UI transitions.
     * Falls back gracefully when running against an older tsnet-mobile.aar lacking warmupPeers.
     */
    public void warmupPeers(Collection<String> ips) {
        if (!isEnabled() || ips == null || ips.isEmpty()) {
            return;
        }
        final String csv = TailscaleFastP2pHelper.formatWarmupIpsCsv(ips);
        if (csv.isEmpty()) {
            return;
        }
        beginDirectOptimizationGraceForIps(Arrays.asList(csv.split(",")));
        executor.execute(() -> invokeWarmupPeersQuietly(csv));
    }

    /**
     * Synchronously waits up to {@code timeoutMs} (clamped to [0, 3000] ms) for the given
     * Tailscale peer to reach direct P2P mode. Must only be called on a background thread.
     * Falls back gracefully when running against an older tsnet-mobile.aar lacking waitForDirect.
     */
    public String waitForDirect(String targetIp, int timeoutMs) {
        if (targetIp == null || targetIp.trim().isEmpty()) {
            return TailscaleState.MODE_IDLE;
        }
        final String safeIp = targetIp.trim();
        final int safeTimeout = TailscaleFastP2pHelper.clampWaitDirectTimeoutMs(timeoutMs);

        TailscaleState current = state;
        String currentMode = TailscaleFastP2pHelper.resolvePeerConnectionMode(current, safeIp);
        if (Looper.myLooper() == Looper.getMainLooper()) {
            LimeLog.warning("Tailscale waitForDirect(" + safeIp
                    + ") called on main thread; returning current mode immediately");
            return currentMode;
        }
        if (TailscaleState.MODE_DIRECT.equals(currentMode)) {
            return TailscaleState.MODE_DIRECT;
        }
        if (!isEnabled() || current == null || !current.isRunning()) {
            return currentMode;
        }

        Client localClient;
        synchronized (clientLock) {
            localClient = client;
        }
        if (localClient == null) {
            return currentMode;
        }

        ensureReflectionResolved();
        Method waitMethod = waitForDirectMethod;
        if (waitMethod != null) {
            try {
                Object result = waitForDirectTakesInt
                        ? waitMethod.invoke(localClient, safeIp, safeTimeout)
                        : waitMethod.invoke(localClient, safeIp, (long) safeTimeout);
                try {
                    String latestJson = localClient.getStateJSON();
                    if (latestJson != null && !latestJson.isEmpty()) {
                        publishState(TailscaleState.parse(latestJson));
                    }
                } catch (Exception ignored) {
                }
                if (result instanceof String) {
                    String mode = TailscaleFastP2pHelper.normalizeMode((String) result);
                    if (!mode.isEmpty()) {
                        return mode;
                    }
                }
                return TailscaleFastP2pHelper.resolvePeerConnectionMode(state, safeIp);
            } catch (InvocationTargetException e) {
                Throwable cause = e.getCause();
                LimeLog.warning("Tailscale waitForDirect(" + safeIp + ") failed: "
                        + (cause != null ? cause.getMessage() : e.getMessage()));
            } catch (Exception e) {
                LimeLog.warning("Tailscale waitForDirect reflection error: " + e.getMessage());
            }
        }

        // Fallback for older tsnet-mobile.aar lacking waitForDirect(): refresh peers once.
        try {
            localClient.refreshPeers();
            publishState(TailscaleState.parse(localClient.getStateJSON()));
        } catch (Exception e) {
            LimeLog.warning("Tailscale waitForDirect fallback refreshPeers failed: " + e.getMessage());
        }
        return TailscaleFastP2pHelper.resolvePeerConnectionMode(state, safeIp);
    }

    public void beginDirectOptimizationGrace() {
        long now = SystemClock.elapsedRealtime();
        directGraceUntilElapsedMs = TailscaleFastP2pHelper.computeGraceDeadlineMs(directGraceUntilElapsedMs, now);
    }

    private void beginDirectOptimizationGraceForIps(Collection<String> ips) {
        long now = SystemClock.elapsedRealtime();
        TailscaleFastP2pHelper.recordPeerGraceDeadlines(peerGraceUntilElapsedMs, ips, now);
    }

    private void clearDirectOptimizationGrace() {
        directGraceUntilElapsedMs = 0L;
        peerGraceUntilElapsedMs.clear();
    }

    private long getEffectiveGraceDeadlineMs(String peerIp) {
        Long peerDeadline = (peerIp != null && !peerIp.trim().isEmpty())
                ? peerGraceUntilElapsedMs.get(peerIp.trim())
                : null;
        return TailscaleFastP2pHelper.resolveEffectiveGraceDeadlineMs(directGraceUntilElapsedMs, peerDeadline);
    }

    public boolean isInDirectOptimizationGrace(String peerIp, long nowElapsedMs) {
        return TailscaleFastP2pHelper.isInDirectOptimizationGrace(getEffectiveGraceDeadlineMs(peerIp), nowElapsedMs);
    }

    public long getDirectGraceRemainingMs(String peerIp) {
        return getDirectGraceRemainingMs(peerIp, SystemClock.elapsedRealtime());
    }

    public long getDirectGraceRemainingMs(String peerIp, long nowElapsedMs) {
        return TailscaleFastP2pHelper.remainingGraceMs(getEffectiveGraceDeadlineMs(peerIp), nowElapsedMs);
    }

    public boolean isOptimizingDirect(ComputerDetails computer) {
        return isOptimizingDirect(computer, SystemClock.elapsedRealtime());
    }

    public boolean isOptimizingDirect(ComputerDetails computer, long nowElapsedMs) {
        if (computer == null || computer.state != ComputerDetails.State.ONLINE) {
            return false;
        }
        if (getHostRoute(computer.uuid) != TailscaleState.HostRoute.TAILSCALE_RELAY) {
            return false;
        }
        String peerIp = resolvePeerIpForComputer(computer);
        return isInDirectOptimizationGrace(peerIp, nowElapsedMs);
    }

    public String getPeerConnectionMode(String peerIp) {
        return TailscaleFastP2pHelper.resolvePeerConnectionMode(state, peerIp);
    }

    public String resolvePeerIpForComputer(ComputerDetails computer) {
        if (computer == null) {
            return "";
        }
        if (computer.activeAddress != null && TailscaleState.isTailscaleIp(computer.activeAddress.address)) {
            return computer.activeAddress.address.trim();
        }
        TailscaleState.Peer matched = findMatchingOnlinePeerForHost(computer);
        if (matched != null && !matched.ip.isEmpty()) {
            return matched.ip;
        }
        String persisted = getPersistedTailscaleIp(computer.uuid);
        if (!persisted.isEmpty()) {
            return persisted;
        }
        if (isLoopbackTargetForUuid(computer.uuid) && activeTargetIp != null && !activeTargetIp.isEmpty()) {
            return activeTargetIp;
        }
        if (computer.manualAddress != null && TailscaleState.isTailscaleIp(computer.manualAddress.address)) {
            return computer.manualAddress.address.trim();
        }
        return "";
    }

    /**
     * Collects known Tailscale IPs for paired hosts (plus persisted peer bindings not explicitly
     * marked unpaired) so foreground/device-list triggers can pre-warm DISCO paths.
     */
    public Set<String> collectPairedTailscaleIps(Collection<ComputerDetails> computers) {
        Set<String> ips = new LinkedHashSet<>();
        Set<String> unpairedUuids = new LinkedHashSet<>();
        if (computers != null) {
            for (ComputerDetails c : computers) {
                if (c == null) {
                    continue;
                }
                if (c.pairState != PairingManager.PairState.PAIRED) {
                    if (c.uuid != null && !c.uuid.isEmpty()) {
                        unpairedUuids.add(c.uuid);
                    }
                    continue;
                }
                String ip = resolvePeerIpForComputer(c);
                if (!ip.isEmpty()) {
                    ips.add(ip);
                }
            }
        }
        for (Map.Entry<String, TailscaleState.PeerBinding> entry : peerBindings.entrySet()) {
            if (unpairedUuids.contains(entry.getKey())) {
                continue;
            }
            TailscaleState.PeerBinding binding = entry.getValue();
            if (binding != null && !binding.ip.isEmpty()) {
                ips.add(binding.ip);
            }
        }
        if (activeTargetIp != null && !activeTargetIp.isEmpty()
                && (activeTargetUuid == null || !unpairedUuids.contains(activeTargetUuid))) {
            ips.add(activeTargetIp);
        }
        return ips;
    }

    private void invokeWarmupPeersQuietly(String csv) {
        Client localClient;
        synchronized (clientLock) {
            localClient = client;
        }
        if (localClient == null || !state.isRunning()) {
            return;
        }
        ensureReflectionResolved();
        Method warmup = warmupPeersMethod;
        if (warmup != null) {
            try {
                warmup.invoke(localClient, csv);
                return;
            } catch (InvocationTargetException e) {
                Throwable cause = e.getCause();
                LimeLog.warning("Tailscale warmupPeers failed: "
                        + (cause != null ? cause.getMessage() : e.getMessage()));
            } catch (Exception e) {
                LimeLog.warning("Tailscale warmupPeers reflection error: " + e.getMessage());
            }
        }
        // Fallback for older tsnet-mobile.aar lacking warmupPeers(): refresh peers once.
        try {
            localClient.refreshPeers();
            publishState(TailscaleState.parse(localClient.getStateJSON()));
        } catch (Exception e) {
            LimeLog.warning("Tailscale warmup fallback refreshPeers failed: " + e.getMessage());
        }
    }

    /**
     * Points the local 127.0.0.1 loopback forwarder to the given Tailnet peer IP.
     * Blocks on the calling background thread so callers can immediately probe 127.0.0.1.
     */
    public void setTargetBlocking(String targetIp, int basePort) throws Exception {
        final String safeIp = targetIp != null ? targetIp.trim() : "";
        final int safePort = basePort > 0 ? basePort : TailscaleState.DEFAULT_BASE_PORT;
        String recordedTargetIp = "";
        String recordedTargetUuid = null;
        synchronized (clientLock) {
            if (client == null) {
                throw new IllegalStateException("Tailscale client is not running");
            }
            if (!safeIp.equals(activeTargetIp)) {
                activeTargetUuid = null;
            }
            client.setTarget(safeIp, safePort);
            activeTargetIp = safeIp;
            activeTargetBasePort = safePort;
            if (!safeIp.isEmpty()) {
                persistLastTarget(activeTargetUuid, safeIp, safePort);
            }
            publishState(TailscaleState.parse(client.getStateJSON()));
            recordedTargetIp = activeTargetIp;
            recordedTargetUuid = activeTargetUuid;
        }
        NetworkRouter router = getRouter();
        if (router != null) {
            if (safeIp.isEmpty() || !state.isRunning()) {
                router.clearActiveTargetForProvider(TailscaleProvider.PROVIDER_ID);
            } else {
                router.recordActiveTarget(recordedTargetUuid, TailscaleProvider.PROVIDER_ID, recordedTargetIp);
            }
        }
    }

    public void setActiveTargetUuid(String uuid, String targetIp) {
        if (targetIp != null && targetIp.equals(activeTargetIp)) {
            activeTargetUuid = uuid;
            persistLastTarget(uuid, targetIp, activeTargetBasePort);
            NetworkRouter router = getRouter();
            if (router != null) {
                if (state.isRunning()) {
                    router.recordActiveTarget(uuid, TailscaleProvider.PROVIDER_ID, targetIp);
                } else {
                    router.clearActiveTargetForProvider(TailscaleProvider.PROVIDER_ID);
                }
            }
        }
    }

    public void clearActiveTargetUuidIfMatches(String uuid) {
        if (uuid != null && uuid.equals(activeTargetUuid)) {
            activeTargetUuid = null;
        }
    }

    /**
     * Releases the active 127.0.0.1 loopback proxy target so another mesh provider can bind it.
     */
    public void clearTarget() {
        synchronized (clientLock) {
            if (client != null) {
                try {
                    client.setTarget("", 0);
                    publishState(TailscaleState.parse(client.getStateJSON()));
                } catch (Exception e) {
                    LimeLog.warning("Tailscale clearTarget failed: " + e.getMessage());
                }
            }
            clearTargetMetadata(false);
        }
        NetworkRouter router = getRouter();
        if (router != null) {
            router.clearActiveTargetForProvider(TailscaleProvider.PROVIDER_ID);
        }
    }

    /**
     * Probes a remote Tailnet host directly via tsnet without modifying the active
     * 127.0.0.1 loopback proxy target.
     */
    public boolean probeHostBlocking(String ip, int basePort, int timeoutMs) {
        if (ip == null || ip.trim().isEmpty()) {
            return false;
        }
        TailscaleState current = state;
        if (!isEnabled() || current == null || !current.isRunning() || needsRecovery) {
            return false;
        }
        Client localClient = client;
        if (localClient == null) {
            return false;
        }
        String safeIp = ip.trim();
        int safePort = basePort > 0 ? basePort : TailscaleState.DEFAULT_BASE_PORT;
        int safeTimeout = timeoutMs > 0 ? timeoutMs : DEFAULT_PROBE_TIMEOUT_MS;

        ensureReflectionResolved();
        Method probe = probeHostMethod;
        if (probe != null) {
            try {
                probe.invoke(localClient, safeIp, (long) safePort, (long) safeTimeout);
                return true;
            } catch (InvocationTargetException e) {
                Throwable cause = e.getCause();
                LimeLog.info("Tailscale probeHost(" + safeIp + ":" + safePort + ") failed: "
                        + (cause != null ? cause.getMessage() : e.getMessage()));
                return false;
            } catch (Exception e) {
                LimeLog.warning("Tailscale probeHost reflection error: " + e.getMessage());
                return false;
            }
        }

        // Pre-rebuild AAR fallback: check current online peer table without hijacking 127.0.0.1.
        for (TailscaleState.Peer peer : current.peers) {
            if (peer != null && peer.online && safeIp.equals(peer.ip)) {
                return true;
            }
        }
        return false;
    }

    /**
     * Ensures the embedded Tailscale tunnel is recovered and running, locates the matching
     * online Tailnet peer for {@code computer}, points the 127.0.0.1 loopback proxy at it,
     * and persists the host UUID binding.
     */
    public EnsuredRoute ensureRouteForHostBlocking(ComputerDetails computer) throws Exception {
        if (computer == null) {
            throw new IllegalArgumentException("computer must not be null");
        }
        if (!isEnabled()) {
            throw new IllegalStateException("Tailscale remote access is disabled");
        }

        if (!started || client == null || needsRecovery || !state.isRunning()) {
            if (!recoverIfNeededBlocking(false)) {
                if (state.isStartingOrRecovering()) {
                    synchronized (clientLock) {
                        waitForStartupSettledLocked();
                    }
                }
            }
        }

        if (!state.isRunning()) {
            throw new IllegalStateException("Tailscale is not running (" + state.phase + ")");
        }

        synchronized (clientLock) {
            if (client != null) {
                try {
                    client.refreshPeers();
                    publishState(TailscaleState.parse(client.getStateJSON()));
                } catch (Exception e) {
                    LimeLog.warning("Tailscale peer refresh during ensureRoute failed: " + e.getMessage());
                }
            }
        }

        TailscaleState.Peer peer = findMatchingOnlinePeerForHost(computer);
        if (peer == null || peer.ip.isEmpty()) {
            throw new IllegalStateException("No online Tailscale peer matched " + computer.name);
        }

        TailscaleState.PeerBinding existingBinding = getPeerBinding(computer.uuid);
        int basePort = TailscaleState.resolvePeerBasePort(peer, existingBinding);

        NetworkRouter router = getRouter();
        if (router != null) {
            if (!router.selectTarget(computer.uuid, TailscaleProvider.PROVIDER_ID, peer.ip, basePort)) {
                setTargetBlocking(peer.ip, basePort);
            }
        } else {
            setTargetBlocking(peer.ip, basePort);
        }
        if (computer.uuid != null && !computer.uuid.isEmpty()) {
            bindHostUuid(computer.uuid, peer.ip, peer.id, peer.hostname, basePort);
            setActiveTargetUuid(computer.uuid, peer.ip);
            TailscaleState.RouteInfo routeInfo = TailscaleState.routeInfoForPeer(peer, state);
            setHostRoute(computer.uuid, routeInfo.route, routeInfo.relay);
        }
        return new EnsuredRoute(peer, basePort);
    }

    public void bindHostUuid(String uuid, TailscaleState.Peer peer) {
        if (uuid == null || uuid.isEmpty() || peer == null) {
            return;
        }
        TailscaleState.PeerBinding existing = peerBindings.get(uuid);
        int basePort = TailscaleState.resolvePeerBasePort(peer, existing);
        bindHostUuid(uuid, peer.ip, peer.id, peer.hostname, basePort);
    }

    public void bindHostUuid(String uuid, String ip, String peerId, String hostname, int basePort) {
        if (uuid == null || uuid.isEmpty()) {
            return;
        }
        TailscaleState.PeerBinding binding = new TailscaleState.PeerBinding(ip, peerId, hostname, basePort);
        if (!binding.hasIdentity()) {
            return;
        }
        synchronized (bindingsLock) {
            TailscaleState.PeerBinding previous = peerBindings.get(uuid);
            if (!binding.equals(previous)) {
                peerBindings.put(uuid, binding);
                prefs.edit().putString(KEY_PEER_BINDINGS, TailscaleState.encodeBindings(peerBindings)).apply();
            }
        }
        NetworkRouter router = getRouter();
        if (router != null) {
            router.bindHost(uuid, new MeshRoute.HostBinding(
                    TailscaleProvider.PROVIDER_ID,
                    binding.ip,
                    binding.peerId,
                    binding.hostname,
                    binding.basePort));
        }
    }

    private NetworkRouter getRouter() {
        NetworkRouter router = NetworkRouter.getInstanceIfInitialized();
        if (router == null && appContext != null) {
            router = NetworkRouter.getInstance(appContext);
        }
        return router;
    }

    private static MeshRoute mapHostRouteToMeshRoute(TailscaleState.HostRoute route) {
        return TailscaleState.toMeshRoute(route);
    }

    private void syncHostRouteToRouter(String uuid,
                                       TailscaleState.HostRoute route,
                                       String relay,
                                       boolean forceOwnership) {
        if (uuid == null || uuid.isEmpty()) {
            return;
        }
        NetworkRouter router = getRouter();
        if (router == null) {
            return;
        }
        if (route == null || route == TailscaleState.HostRoute.NONE) {
            router.clearHostRouteForProvider(uuid, TailscaleProvider.PROVIDER_ID);
            return;
        }
        MeshRoute meshRoute = mapHostRouteToMeshRoute(route);
        if (forceOwnership) {
            String providerId = route.isTailscale() ? TailscaleProvider.PROVIDER_ID : "";
            String effectiveRelay = route.isTailscale() ? relay : "";
            router.setHostRoute(uuid, meshRoute, providerId, effectiveRelay);
        } else {
            router.setHostRouteForProvider(uuid, meshRoute,
                    TailscaleProvider.PROVIDER_ID, relay, TailscaleProvider.PROVIDER_ID);
        }
    }

    public void bindHostUuidFromActiveTarget(String uuid, String fallbackHostname, int basePort) {
        if (uuid == null || uuid.isEmpty()) {
            return;
        }
        String ip = activeTargetIp;
        if (ip == null || ip.isEmpty()) {
            return;
        }
        TailscaleState current = state;
        TailscaleState.Peer matched = null;
        if (current != null) {
            for (TailscaleState.Peer peer : current.peers) {
                if (peer != null && ip.equals(peer.ip)) {
                    matched = peer;
                    break;
                }
            }
        }
        if (matched != null) {
            bindHostUuid(uuid, matched.ip, matched.id, matched.hostname, basePort);
            TailscaleState.RouteInfo info = TailscaleState.routeInfoForPeer(matched, current);
            setHostRoute(uuid, info.route, info.relay);
        } else {
            bindHostUuid(uuid, ip, "", fallbackHostname != null ? fallbackHostname : "", basePort);
            setHostRoute(uuid, TailscaleState.HostRoute.TAILSCALE_DIRECT, "");
        }
    }

    public void removeHostBinding(String uuid) {
        if (uuid == null || uuid.isEmpty()) {
            return;
        }
        hostRoutes.remove(uuid);
        synchronized (bindingsLock) {
            if (peerBindings.remove(uuid) != null) {
                prefs.edit().putString(KEY_PEER_BINDINGS, TailscaleState.encodeBindings(peerBindings)).apply();
            }
        }
        if (uuid.equals(activeTargetUuid)) {
            activeTargetUuid = null;
        }
        if (uuid.equals(lastActiveTargetUuid)) {
            persistLastTarget(null, "", TailscaleState.DEFAULT_BASE_PORT);
        }
        NetworkRouter router = getRouter();
        if (router != null) {
            router.removeBinding(uuid, TailscaleProvider.PROVIDER_ID);
        }
    }

    public TailscaleState.PeerBinding getPeerBinding(String uuid) {
        if (uuid == null || uuid.isEmpty()) {
            return null;
        }
        return peerBindings.get(uuid);
    }

    public String getPersistedTailscaleIp(String uuid) {
        TailscaleState.PeerBinding binding = getPeerBinding(uuid);
        return binding != null ? binding.ip : "";
    }

    public TailscaleState.Peer findMatchingOnlinePeerForHost(ComputerDetails computer) {
        if (computer == null) {
            return null;
        }
        TailscaleState current = state;
        if (current == null) {
            return null;
        }
        TailscaleState.PeerBinding binding = getPeerBinding(computer.uuid);
        return TailscaleState.findMatchingOnlinePeer(computer.name, binding, current.peers);
    }

    public boolean hasTailscaleAssociationForHost(ComputerDetails computer) {
        if (computer == null) {
            return false;
        }
        if (isLoopbackTargetForUuid(computer.uuid)) {
            return true;
        }
        if (computer.uuid != null && computer.uuid.equals(lastActiveTargetUuid)
                && lastActiveTargetIp != null && !lastActiveTargetIp.isEmpty()) {
            return true;
        }
        TailscaleState current = state;
        return TailscaleState.hasTailscaleAssociation(
                computer.name,
                getPeerBinding(computer.uuid),
                current != null ? current.peers : null);
    }

    public TailscaleState.HostRoute getHostRoute(String uuid) {
        return getHostRouteInfo(uuid).route;
    }

    public TailscaleState.RouteInfo getHostRouteInfo(String uuid) {
        if (uuid == null || uuid.isEmpty()) {
            return TailscaleState.RouteInfo.NONE;
        }
        TailscaleState.RouteInfo info = hostRoutes.get(uuid);
        return info != null ? info : TailscaleState.RouteInfo.NONE;
    }

    public String getHostRelay(String uuid) {
        return getHostRouteInfo(uuid).relay;
    }

    public void setHostRoute(String uuid, TailscaleState.HostRoute route, String relay) {
        if (uuid == null || uuid.isEmpty()) {
            return;
        }
        if (route == null || route == TailscaleState.HostRoute.NONE) {
            hostRoutes.remove(uuid);
        } else {
            hostRoutes.put(uuid, new TailscaleState.RouteInfo(route, relay));
        }
        syncHostRouteToRouter(uuid, route, relay, true);
    }

    public void clearHostRoute(String uuid) {
        if (uuid != null && !uuid.isEmpty()) {
            hostRoutes.remove(uuid);
            NetworkRouter router = getRouter();
            if (router != null) {
                router.clearHostRouteForProvider(uuid, TailscaleProvider.PROVIDER_ID);
            }
        }
    }

    public void clearAllTailscaleRoutes() {
        List<String> removed = new java.util.ArrayList<>();
        for (Map.Entry<String, TailscaleState.RouteInfo> entry : hostRoutes.entrySet()) {
            TailscaleState.RouteInfo info = entry.getValue();
            if (info != null && info.route.isTailscale()) {
                removed.add(entry.getKey());
            }
        }
        for (String uuid : removed) {
            hostRoutes.remove(uuid);
        }
        NetworkRouter router = getRouter();
        if (router != null) {
            for (String uuid : removed) {
                router.clearHostRouteForProvider(uuid, TailscaleProvider.PROVIDER_ID);
            }
        }
    }

    public void openAuthUrl(Activity activity, String authUrl) {
        if (activity == null || !TailscaleState.isValidAuthUrl(authUrl)) {
            if (activity != null) {
                Toast.makeText(activity, R.string.sl_ts_auth_url_invalid, Toast.LENGTH_SHORT).show();
            }
            return;
        }
        try {
            Intent intent = new Intent(Intent.ACTION_VIEW, Uri.parse(authUrl));
            activity.startActivity(intent);
        } catch (Exception e) {
            LimeLog.warning("Failed to open Tailscale auth URL: " + e.getMessage());
            Toast.makeText(activity, R.string.sl_ts_auth_url_invalid, Toast.LENGTH_SHORT).show();
        }
    }

    private void syncAndroidNetworkInterfaces() {
        try {
            String defaultIfName = "";
            String defaultGateway = "";
            JSONArray ifaces = new JSONArray();

            JSONObject loObj = new JSONObject();
            loObj.put("name", "lo");
            loObj.put("index", 1);
            loObj.put("mtu", 65536);
            loObj.put("up", true);
            loObj.put("loopback", true);
            loObj.put("multicast", false);
            JSONArray loAddrs = new JSONArray();
            loAddrs.put("127.0.0.1/8");
            loObj.put("addrs", loAddrs);
            ifaces.put(loObj);

            ConnectivityManager cm = (ConnectivityManager) appContext.getSystemService(Context.CONNECTIVITY_SERVICE);
            if (cm != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                Network active = cm.getActiveNetwork();
                LinkProperties lp = active != null ? cm.getLinkProperties(active) : null;
                if (lp != null) {
                    String ifName = lp.getInterfaceName();
                    if (ifName != null && !ifName.trim().isEmpty()) {
                        defaultIfName = ifName.trim();
                    }
                    JSONArray addrs = new JSONArray();
                    for (LinkAddress la : lp.getLinkAddresses()) {
                        InetAddress addr = la.getAddress();
                        if (addr != null && addr.getHostAddress() != null) {
                            String host = addr.getHostAddress();
                            int zone = host.indexOf('%');
                            if (zone >= 0) {
                                host = host.substring(0, zone);
                            }
                            addrs.put(host + "/" + la.getPrefixLength());
                        }
                    }
                    for (RouteInfo route : lp.getRoutes()) {
                        if (route.isDefaultRoute() && route.getGateway() instanceof Inet4Address) {
                            String gw = route.getGateway().getHostAddress();
                            if (gw != null && !gw.isEmpty()) {
                                defaultGateway = gw;
                                break;
                            }
                        }
                    }
                    if (!defaultIfName.isEmpty() && addrs.length() > 0) {
                        JSONObject netObj = new JSONObject();
                        netObj.put("name", defaultIfName);
                        netObj.put("index", 2);
                        netObj.put("mtu", lp.getMtu() > 0 ? lp.getMtu() : 1500);
                        netObj.put("up", true);
                        netObj.put("loopback", false);
                        netObj.put("multicast", true);
                        netObj.put("addrs", addrs);
                        ifaces.put(netObj);
                    }
                }
            }

            Method setIfaces = Tsnetmobile.class.getMethod("setAndroidInterfaces", String.class, String.class, String.class);
            setIfaces.invoke(null, ifaces.toString(), defaultIfName, defaultGateway);
        } catch (Throwable t) {
            LimeLog.warning("syncAndroidNetworkInterfaces skipped: " + t.getMessage());
        }
    }

    private void ensureStartedLocked() {
        registerNetworkCallbackIfNeeded();
        syncAndroidNetworkInterfaces();
        synchronized (clientLock) {
            if (started && client != null
                    && !TailscaleState.PHASE_STOPPED.equals(state.phase)
                    && !TailscaleState.PHASE_ERROR.equals(state.phase)) {
                return;
            }
            try {
                if (client == null) {
                    File stateDir = new File(appContext.getFilesDir(), "tailscale");
                    if (!stateDir.exists()) {
                        //noinspection ResultOfMethodCallIgnored
                        stateDir.mkdirs();
                    }
                    String hostname = TailscaleState.formatClientHostname(Build.MODEL);
                    EventListener listener = stateJSON -> {
                        TailscaleState parsed = TailscaleState.parse(stateJSON);
                        activeTargetIp = parsed.targetIp;
                        activeTargetBasePort = parsed.targetBasePort;
                        if (parsed.targetIp.isEmpty()) {
                            activeTargetUuid = null;
                        }
                        publishState(parsed);
                    };
                    client = Tsnetmobile.newClient(stateDir.getAbsolutePath(), hostname, listener);
                }
                client.start();
                started = true;
                publishState(TailscaleState.parse(client.getStateJSON()));
            } catch (Exception e) {
                started = false;
                LimeLog.warning("Failed to start embedded Tailscale: " + e.getMessage());
                publishState(TailscaleState.errorState(e.getMessage()));
            }
        }
    }

    private void invokeResumeLocked() throws Exception {
        if (client == null) {
            ensureStartedLocked();
            waitForStartupSettledLocked();
            return;
        }
        final String savedTargetIp = !activeTargetIp.isEmpty() ? activeTargetIp : lastActiveTargetIp;
        final int savedBasePort = activeTargetBasePort > 0 ? activeTargetBasePort : lastActiveTargetPort;
        final String savedTargetUuid = activeTargetUuid != null ? activeTargetUuid : lastActiveTargetUuid;

        syncAndroidNetworkInterfaces();
        ensureReflectionResolved();
        Method resume = resumeMethod;
        if (resume != null) {
            try {
                resume.invoke(client);
            } catch (InvocationTargetException e) {
                Throwable cause = e.getCause();
                if (cause instanceof Exception) {
                    throw (Exception) cause;
                }
                throw new RuntimeException(cause != null ? cause : e);
            }
            TailscaleState parsed = TailscaleState.parse(client.getStateJSON());
            activeTargetIp = parsed.targetIp;
            activeTargetBasePort = parsed.targetBasePort;
            if (!activeTargetIp.isEmpty() && savedTargetUuid != null && activeTargetIp.equals(savedTargetIp)) {
                activeTargetUuid = savedTargetUuid;
            }
            publishState(parsed);
            return;
        }

        // Fallback for older tsnet-mobile.aar lacking native resume(): stop -> start -> setTarget.
        LimeLog.info("Tailscale native resume() unavailable; falling back to stop+start+setTarget");
        try {
            client.stop();
        } catch (Exception e) {
            LimeLog.warning("Tailscale fallback stop failed: " + e.getMessage());
        }
        started = false;
        client.start();
        started = true;
        publishState(TailscaleState.parse(client.getStateJSON()));
        waitForStartupSettledLocked();

        if (state.isRunning() && savedTargetIp != null && !savedTargetIp.isEmpty()) {
            int safePort = savedBasePort > 0 ? savedBasePort : TailscaleState.DEFAULT_BASE_PORT;
            client.setTarget(savedTargetIp, safePort);
            activeTargetIp = savedTargetIp;
            activeTargetBasePort = safePort;
            activeTargetUuid = savedTargetUuid;
            publishState(TailscaleState.parse(client.getStateJSON()));
        }
    }

    private void waitForStartupSettledLocked() {
        long deadline = SystemClock.elapsedRealtime() + STARTUP_WAIT_TIMEOUT_MS;
        while (SystemClock.elapsedRealtime() < deadline) {
            if (client != null) {
                TailscaleState current = TailscaleState.parse(client.getStateJSON());
                publishState(current);
                if (!current.isStartingOrRecovering()) {
                    return;
                }
            } else {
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

    private void stopLocked() {
        synchronized (clientLock) {
            started = false;
            clearDirectOptimizationGrace();
            clearTargetMetadata(true);
            if (client != null) {
                try {
                    client.stop();
                } catch (Exception e) {
                    LimeLog.warning("Failed to stop embedded Tailscale: " + e.getMessage());
                }
            }
            publishState(TailscaleState.stopped());
        }
    }

    private void clearTargetMetadata(boolean clearPersisted) {
        activeTargetIp = "";
        activeTargetBasePort = TailscaleState.DEFAULT_BASE_PORT;
        activeTargetUuid = null;
        if (clearPersisted) {
            persistLastTarget(null, "", TailscaleState.DEFAULT_BASE_PORT);
        }
        NetworkRouter router = getRouter();
        if (router != null) {
            router.clearActiveTargetForProvider(TailscaleProvider.PROVIDER_ID);
        }
    }

    private void loadPersistedState() {
        synchronized (bindingsLock) {
            peerBindings.clear();
            peerBindings.putAll(TailscaleState.decodeBindings(prefs.getString(KEY_PEER_BINDINGS, "")));
        }
        lastActiveTargetUuid = prefs.getString(KEY_LAST_TARGET_UUID, null);
        lastActiveTargetIp = prefs.getString(KEY_LAST_TARGET_IP, "");
        lastActiveTargetPort = prefs.getInt(KEY_LAST_TARGET_PORT, TailscaleState.DEFAULT_BASE_PORT);
    }

    private void persistLastTarget(String uuid, String ip, int port) {
        lastActiveTargetUuid = (uuid != null && !uuid.isEmpty()) ? uuid : null;
        lastActiveTargetIp = ip != null ? ip : "";
        lastActiveTargetPort = port > 0 ? port : TailscaleState.DEFAULT_BASE_PORT;
        SharedPreferences.Editor editor = prefs.edit();
        if (lastActiveTargetUuid != null) {
            editor.putString(KEY_LAST_TARGET_UUID, lastActiveTargetUuid);
        } else {
            editor.remove(KEY_LAST_TARGET_UUID);
        }
        editor.putString(KEY_LAST_TARGET_IP, lastActiveTargetIp);
        editor.putInt(KEY_LAST_TARGET_PORT, lastActiveTargetPort);
        editor.apply();
    }

    private static void ensureReflectionResolved() {
        if (reflectionResolved) {
            return;
        }
        synchronized (reflectionLock) {
            if (reflectionResolved) {
                return;
            }
            try {
                resumeMethod = Client.class.getMethod("resume");
            } catch (NoSuchMethodException ignored) {
                resumeMethod = null;
            }
            try {
                probeHostMethod = Client.class.getMethod("probeHost", String.class, long.class, long.class);
            } catch (NoSuchMethodException ignored) {
                probeHostMethod = null;
            }
            try {
                markStaleMethod = Client.class.getMethod("markStale");
            } catch (NoSuchMethodException ignored) {
                markStaleMethod = null;
            }
            try {
                warmupPeersMethod = Client.class.getMethod("warmupPeers", String.class);
            } catch (NoSuchMethodException ignored) {
                warmupPeersMethod = null;
            }
            try {
                Method waitLong = Client.class.getMethod("waitForDirect", String.class, long.class);
                waitForDirectTakesInt = false;
                waitForDirectMethod = waitLong;
            } catch (NoSuchMethodException ignored) {
                try {
                    Method waitInt = Client.class.getMethod("waitForDirect", String.class, int.class);
                    waitForDirectTakesInt = true;
                    waitForDirectMethod = waitInt;
                } catch (NoSuchMethodException ignored2) {
                    waitForDirectTakesInt = false;
                    waitForDirectMethod = null;
                }
            }
            reflectionResolved = true;
        }
    }

    private static void invokeMarkStaleQuietly(Client client) {
        if (client == null) {
            return;
        }
        ensureReflectionResolved();
        Method markStale = markStaleMethod;
        if (markStale == null) {
            return;
        }
        try {
            markStale.invoke(client);
        } catch (Exception e) {
            LimeLog.warning("Tailscale markStale failed: " + e.getMessage());
        }
    }

    private void syncTailscaleHostRoutes(TailscaleState current) {
        if (current == null || !current.isRunning() || current.peers.isEmpty()) {
            return;
        }
        for (Map.Entry<String, TailscaleState.RouteInfo> entry : hostRoutes.entrySet()) {
            String uuid = entry.getKey();
            TailscaleState.RouteInfo existing = entry.getValue();
            if (existing == null || !existing.route.isTailscale()) {
                continue;
            }
            TailscaleState.Peer matched = findOnlinePeerByUuidOrTarget(uuid, current);
            if (matched != null) {
                TailscaleState.RouteInfo updated = TailscaleState.routeInfoForPeer(matched, current);
                if (!updated.equals(existing)) {
                    hostRoutes.put(uuid, updated);
                }
                syncHostRouteToRouter(uuid, updated.route, updated.relay, false);
            }
        }
    }

    private TailscaleState.Peer findOnlinePeerByUuidOrTarget(String uuid, TailscaleState current) {
        TailscaleState.PeerBinding binding = getPeerBinding(uuid);
        TailscaleState.Peer matched = TailscaleState.findMatchingOnlinePeer("", binding, current.peers);
        if (matched != null) {
            return matched;
        }
        if (uuid != null && uuid.equals(activeTargetUuid) && activeTargetIp != null && !activeTargetIp.isEmpty()) {
            for (TailscaleState.Peer peer : current.peers) {
                if (peer != null && peer.online && activeTargetIp.equals(peer.ip)) {
                    return peer;
                }
            }
        }
        return null;
    }

    private void publishState(TailscaleState next) {
        TailscaleState previous = this.state;
        TailscaleState resolved = next != null ? next : TailscaleState.stopped();
        this.state = resolved;
        if (resolved.isRunning() && (previous == null || !previous.isRunning())) {
            beginDirectOptimizationGrace();
        }
        syncTailscaleHostRoutes(resolved);
        String currentTargetIp = activeTargetIp;
        String currentTargetUuid = activeTargetUuid;
        syncProviderStateToRouter(getRouter(), resolved.isRunning(), currentTargetUuid, currentTargetIp);
        mainHandler.post(() -> {
            for (Listener l : listeners) {
                l.onTailscaleStateChanged(resolved);
            }
        });
    }

    /**
     * Syncs provider target metadata and emits a generic router state notification so
     * upgrade observers work even when the host has no synced route entry yet.
     */
    static void syncProviderStateToRouter(NetworkRouter router,
                                          boolean stateRunning,
                                          String targetUuid,
                                          String targetIp) {
        if (router == null) {
            return;
        }
        if (stateRunning && targetIp != null && !targetIp.isEmpty()) {
            router.recordActiveTarget(targetUuid, TailscaleProvider.PROVIDER_ID, targetIp);
        } else {
            router.clearActiveTargetForProvider(TailscaleProvider.PROVIDER_ID);
        }
        router.notifyProviderStateChanged(TailscaleProvider.PROVIDER_ID);
    }
}
