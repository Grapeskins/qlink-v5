package com.limelight;

import java.io.File;
import java.io.FileNotFoundException;
import java.io.IOException;
import java.io.StringReader;
import java.net.UnknownHostException;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.atomic.AtomicBoolean;

import com.limelight.binding.PlatformBinding;
import com.limelight.binding.crypto.AndroidCryptoProvider;
import com.limelight.computers.ComputerManagerListener;
import com.limelight.computers.ComputerManagerService;
import com.limelight.files.FileTransferActivity;
import com.limelight.files.FileTransferClient;
import com.limelight.files.FileTransferManager;
import com.limelight.grid.assets.DiskAssetLoader;
import com.limelight.nvstream.http.ComputerDetails;
import com.limelight.nvstream.http.NvApp;
import com.limelight.nvstream.http.NvHTTP;
import com.limelight.nvstream.http.PairingManager;
import com.limelight.nvstream.http.PairingManager.PairState;
import com.limelight.nvstream.wol.WakeOnLanSender;
import com.limelight.preferences.AddComputerManually;
import com.limelight.preferences.AppLanguageManager;
import com.limelight.preferences.AppSettingsActivity;
import com.limelight.preferences.GlPreferences;
import com.limelight.preferences.PreferenceConfiguration;
import com.limelight.ui.DeviceBrowserPrefs;
import com.limelight.ui.SideLanternTheme;
import com.limelight.ui.TvFocusHelper;
import com.limelight.easytier.EasyTierDialog;
import com.limelight.easytier.EasyTierManager;
import com.limelight.easytier.EasyTierProvider;
import com.limelight.easytier.EasyTierState;
import com.limelight.network.MeshRoute;
import com.limelight.network.NetworkRouter;
import com.limelight.tailscale.TailscaleDialog;
import com.limelight.tailscale.TailscaleFastP2pHelper;
import com.limelight.tailscale.TailscaleManager;
import com.limelight.tailscale.TailscaleProvider;
import com.limelight.tailscale.TailscaleState;
import com.limelight.utils.CacheHelper;
import com.limelight.utils.DeviceNameHelper;
import com.limelight.utils.Dialog;
import com.limelight.utils.HelpLauncher;
import com.limelight.utils.ServerHelper;
import com.limelight.utils.ShortcutHelper;
import com.limelight.utils.StreamOrientationHelper;
import com.limelight.utils.UiHelper;

import android.app.Activity;
import android.app.ActivityManager;
import android.app.AlertDialog;
import android.app.Service;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.ServiceConnection;
import android.content.res.Configuration;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.Color;
import android.graphics.Typeface;
import android.opengl.GLSurfaceView;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.SystemClock;
import android.preference.PreferenceManager;
import android.text.TextUtils;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.view.Window;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.ImageButton;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import org.xmlpull.v1.XmlPullParserException;

import javax.microedition.khronos.egl.EGLConfig;
import javax.microedition.khronos.opengles.GL10;

/**
 * SideLantern device browser screen:
 * Grouped vertical list / wide-screen 2-column grid of rounded device cards with
 * Online / Connecting / Offline collapsible groups, All/Online-only filter, and manual add.
 */
public class PcView extends Activity {
    private ShortcutHelper shortcutHelper;
    private ComputerManagerService.ComputerManagerBinder managerBinder;
    private boolean freezeUpdates, runningPolling, inForeground, completeOnCreateCalled;
    private boolean onlineOnly = false;
    private final Map<String, ComputerDetails> computersByUuid = new LinkedHashMap<>();
    private final Map<String, Bitmap> desktopCoverCache = new LinkedHashMap<>();

    private ScrollView scrollView;
    private LinearLayout listStack;
    private TextView filterButton;
    private String lastSignature;
    private String appliedLanguage;
    private int lastRenderedOrientation = Configuration.ORIENTATION_UNDEFINED;
    private final AtomicBoolean tailscaleConnecting = new AtomicBoolean(false);
    private final Handler uiHandler = new Handler(Looper.getMainLooper());
    private final Runnable directGraceRefreshRunnable = () -> {
        if (!inForeground || isFinishing() || isDestroyed()) {
            return;
        }
        lastSignature = null;
        renderDeviceList();
    };
    private TailscaleState tailscaleState = TailscaleState.stopped();
    private EasyTierState easyTierState = EasyTierState.stopped();
    private final TailscaleManager.Listener tailscaleListener = state -> {
        TailscaleState previous = tailscaleState;
        tailscaleState = state != null ? state : TailscaleState.stopped();
        if (tailscaleState.isRecovering()) {
            markTailscaleHostsChecking();
        } else if (tailscaleState.isRunning() && (previous == null || !previous.isRunning())) {
            warmupPairedTailscaleHosts(TailscaleManager.getInstance(PcView.this));
            if (managerBinder != null) {
                managerBinder.refreshDiscovery();
            }
        }
        lastSignature = null;
        renderDeviceList();
    };
    private final EasyTierManager.Listener easyTierListener = state -> {
        EasyTierState previous = easyTierState;
        easyTierState = state != null ? state : EasyTierState.stopped();
        EasyTierManager et = EasyTierManager.getInstance(PcView.this);
        if (easyTierState.phase == EasyTierState.Phase.RECONNECTING) {
            markEasyTierHostsChecking();
        } else if (easyTierState.isConnected()) {
            et.syncUniqueIdBindings(computersByUuid.values(), NetworkRouter.getInstance(PcView.this));
            if (previous == null || !previous.isConnected()) {
                warmupPairedEasyTierHosts(et);
                if (managerBinder != null) {
                    managerBinder.refreshDiscovery();
                }
            }
        }
        lastSignature = null;
        renderDeviceList();
    };

    private interface OnTailscaleHostReady {
        void onReady(ComputerDetails host);
    }

    private final ServiceConnection serviceConnection = new ServiceConnection() {
        public void onServiceConnected(ComponentName className, IBinder binder) {
            final ComputerManagerService.ComputerManagerBinder localBinder =
                    ((ComputerManagerService.ComputerManagerBinder) binder);

            new Thread() {
                @Override
                public void run() {
                    localBinder.waitForReady();
                    managerBinder = localBinder;
                    DeviceNameHelper.initialize(PcView.this, localBinder.getUniqueId());
                    startComputerUpdates();
                    new AndroidCryptoProvider(PcView.this).getClientCertificate();
                }
            }.start();
        }

        public void onServiceDisconnected(ComponentName className) {
            managerBinder = null;
        }
    };

    @Override
    public void onConfigurationChanged(Configuration newConfig) {
        super.onConfigurationChanged(newConfig);
        if (completeOnCreateCalled) {
            lastSignature = null;
            initializeViews();
        }
    }

    private void initializeViews() {
        int bg = SideLanternTheme.background(this);
        int primary = SideLanternTheme.textPrimary(this);
        int blue = SideLanternTheme.accentBlue(this);

        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackgroundColor(bg);

        scrollView = new ScrollView(this);
        scrollView.setFillViewport(true);
        scrollView.setBackgroundColor(bg);
        TvFocusHelper.allowChildFocusOverflow(scrollView);

        listStack = new LinearLayout(this);
        listStack.setOrientation(LinearLayout.VERTICAL);
        listStack.setPadding(dp(18), dp(18), dp(18), dp(32));
        TvFocusHelper.allowChildFocusOverflow(listStack);
        scrollView.addView(listStack, new ViewGroup.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
        root.addView(scrollView, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));

        setContentView(root);
        UiHelper.notifyNewRootView(this);
        SideLanternTheme.applySystemBarAppearance(this);

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            setShouldDockBigOverlays(false);
        }

        PreferenceManager.setDefaultValues(this, R.xml.preferences, false);
        lastRenderedOrientation = getResources().getConfiguration().orientation;
        lastSignature = null;
        renderDeviceList();
    }

    @Override
    protected void attachBaseContext(Context newBase) {
        super.attachBaseContext(AppLanguageManager.wrapContext(newBase));
    }

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        appliedLanguage = AppLanguageManager.getLanguage(this);
        requestWindowFeature(Window.FEATURE_NO_TITLE);
        inForeground = true;
        TailscaleManager.getInstance(this).registerLifecycleCallbacks(getApplication());
        EasyTierManager.getInstance(this).registerLifecycleCallbacks(getApplication());
        NetworkRouter.getInstance(this);

        final GlPreferences glPrefs = GlPreferences.readPreferences(this);
        if (!glPrefs.savedFingerprint.equals(Build.FINGERPRINT) || glPrefs.glRenderer.isEmpty()) {
            GLSurfaceView surfaceView = new GLSurfaceView(this);
            surfaceView.setRenderer(new GLSurfaceView.Renderer() {
                @Override
                public void onSurfaceCreated(GL10 gl10, EGLConfig eglConfig) {
                    glPrefs.glRenderer = gl10.glGetString(GL10.GL_RENDERER);
                    glPrefs.savedFingerprint = Build.FINGERPRINT;
                    glPrefs.writePreferences();
                    LimeLog.info("Fetched GL Renderer: " + glPrefs.glRenderer);
                    runOnUiThread(() -> completeOnCreate());
                }

                @Override
                public void onSurfaceChanged(GL10 gl10, int i, int i1) {}

                @Override
                public void onDrawFrame(GL10 gl10) {}
            });
            setContentView(surfaceView);
        } else {
            LimeLog.info("Cached GL Renderer: " + glPrefs.glRenderer);
            completeOnCreate();
        }
    }

    private void completeOnCreate() {
        QLinkApkUpdater updater = QLinkApkUpdater.getInstance(this);
        updater.cleanupOldApks();
        updater.checkAsyncWithDialog(this, false);
        completeOnCreateCalled = true;
        shortcutHelper = new ShortcutHelper(this);
        UiHelper.setLocale(this);
        bindService(new Intent(PcView.this, ComputerManagerService.class), serviceConnection,
                Service.BIND_AUTO_CREATE);
        initializeViews();
    }

    private void startComputerUpdates() {
        if (managerBinder != null && !runningPolling && inForeground) {
            freezeUpdates = false;
            managerBinder.startPolling(new ComputerManagerListener() {
                @Override
                public void notifyComputerUpdated(final ComputerDetails details) {
                    if (!freezeUpdates) {
                        PcView.this.runOnUiThread(() -> updateComputer(details));
                        if (details.pairState == PairState.PAIRED) {
                            shortcutHelper.createAppViewShortcutForOnlineHost(details);
                        }
                    }
                }
            });
            runningPolling = true;
        }
    }

    private void stopComputerUpdates(boolean wait) {
        if (managerBinder != null) {
            if (!runningPolling) {
                return;
            }
            freezeUpdates = true;
            managerBinder.stopPolling();
            if (wait) {
                managerBinder.waitForPollingStopped();
            }
            runningPolling = false;
        }
    }

    @Override
    public void onDestroy() {
        super.onDestroy();
        uiHandler.removeCallbacks(directGraceRefreshRunnable);
        if (managerBinder != null) {
            unbindService(serviceConnection);
        }
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (appliedLanguage != null && !appliedLanguage.equals(AppLanguageManager.getLanguage(this))) {
            recreate();
            return;
        }
        if (getRequestedOrientation() != StreamOrientationHelper.exitRestoreOrientation()) {
            setRequestedOrientation(StreamOrientationHelper.exitRestoreOrientation());
        }
        SideLanternTheme.applySystemBarAppearance(this);
        UiHelper.showDecoderCrashDialog(this);
        QLinkApkUpdater.getInstance(this).resumePendingInstallIfPermitted(this);
        inForeground = true;
        TailscaleManager ts = TailscaleManager.getInstance(this);
        ts.registerLifecycleCallbacks(getApplication());
        tailscaleState = ts.getState();
        ts.addListener(tailscaleListener);
        if (ts.isEnabled()) {
            if (ts.isNeedsRecovery() || tailscaleState.isRecovering()) {
                markTailscaleHostsChecking();
                ts.recoverIfNeeded();
            } else if (!tailscaleState.isRunning()) {
                ts.startIfEnabled();
            } else {
                ts.refreshPeers();
                warmupPairedTailscaleHosts(ts);
            }
        }
        EasyTierManager et = EasyTierManager.getInstance(this);
        et.registerLifecycleCallbacks(getApplication());
        easyTierState = et.getState();
        et.addListener(easyTierListener);
        if (et.isEnabled()) {
            if (et.isNeedsRecovery() || easyTierState.phase == EasyTierState.Phase.RECONNECTING) {
                markEasyTierHostsChecking();
                et.recoverIfNeeded();
            } else if (!easyTierState.isConnected()) {
                et.startIfEnabled();
            } else {
                et.syncUniqueIdBindings(computersByUuid.values(), NetworkRouter.getInstance(this));
                et.refreshPeers();
                warmupPairedEasyTierHosts(et);
            }
        }
        startComputerUpdates();
        if (managerBinder != null) {
            managerBinder.refreshDiscovery();
        }
        if (completeOnCreateCalled) {
            int currentOrientation = getResources().getConfiguration().orientation;
            if (StreamOrientationHelper.needsOrientationReconcile(currentOrientation, lastRenderedOrientation)) {
                initializeViews();
            } else {
                lastSignature = null;
                renderDeviceList();
            }
            View decor = getWindow().getDecorView();
            if (decor != null) {
                decor.requestApplyInsets();
            }
        }
    }

    @Override
    protected void onPause() {
        super.onPause();
        inForeground = false;
        uiHandler.removeCallbacks(directGraceRefreshRunnable);
        TailscaleManager.getInstance(this).removeListener(tailscaleListener);
        EasyTierManager.getInstance(this).removeListener(easyTierListener);
        stopComputerUpdates(false);
    }

    private void warmupPairedTailscaleHosts(TailscaleManager ts) {
        if (ts == null || !ts.isEnabled() || !ts.getState().isRunning()) {
            return;
        }
        Set<String> ips = ts.collectPairedTailscaleIps(computersByUuid.values());
        if (!ips.isEmpty()) {
            ts.warmupPeers(ips);
        }
    }

    private void warmupPairedEasyTierHosts(EasyTierManager et) {
        if (et == null || !et.isEnabled() || !et.getState().isConnected()) {
            return;
        }
        Set<String> ips = et.collectPairedEasyTierIps(computersByUuid.values());
        if (!ips.isEmpty()) {
            et.warmupPeers(ips);
        }
    }

    @Override
    protected void onStop() {
        super.onStop();
        Dialog.closeDialogs();
    }

    private void updateComputer(ComputerDetails details) {
        if (details == null || details.uuid == null) return;
        computersByUuid.put(details.uuid, details);
        EasyTierManager et = EasyTierManager.getInstance(this);
        if (et.isEnabled() && et.getState().isConnected()) {
            et.syncUniqueIdBindings(Collections.singletonList(details), NetworkRouter.getInstance(this));
        }
        loadCachedCoverAsync(details);
        renderDeviceList();
    }

    private void loadCachedCoverAsync(final ComputerDetails computer) {
        if (computer == null || computer.uuid == null || desktopCoverCache.containsKey(computer.uuid)) {
            return;
        }
        new Thread(() -> {
            Bitmap bmp = loadDesktopArtworkFromDisk(computer.uuid);
            if (bmp != null) {
                runOnUiThread(() -> {
                    desktopCoverCache.put(computer.uuid, bmp);
                    lastSignature = null;
                    renderDeviceList();
                });
            }
        }).start();
    }

    private Bitmap loadDesktopArtworkFromDisk(String uuid) {
        try {
            String raw = CacheHelper.readInputStreamToString(
                    CacheHelper.openCacheFileForInput(getCacheDir(), "applist", uuid));
            List<NvApp> apps = NvHTTP.getAppListByReader(new StringReader(raw));
            NvApp desktop = DeviceBrowserPrefs.findDesktopApp(this, uuid, apps);
            if (desktop == null) return null;
            File art = CacheHelper.openPath(false, getCacheDir(), "boxart", uuid, desktop.getAppId() + ".png");
            if (art == null || !art.isFile()) return null;
            Bitmap bmp = BitmapFactory.decodeFile(art.getAbsolutePath());
            if (bmp == null) return null;
            // Ignore placeholder 130x180 / 628x888 GFE/Sunshine stub boxart
            if ((bmp.getWidth() == 130 && bmp.getHeight() == 180)
                    || (bmp.getWidth() == 628 && bmp.getHeight() == 888)) {
                return null;
            }
            return bmp;
        } catch (Exception e) {
            return null;
        }
    }

    private void renderDeviceList() {
        if (listStack == null) return;
        TailscaleManager ts = TailscaleManager.getInstance(this);
        EasyTierManager et = EasyTierManager.getInstance(this);
        NetworkRouter router = NetworkRouter.getInstance(this);
        List<ComputerDetails> sorted = new ArrayList<>(computersByUuid.values());
        Collections.sort(sorted, (a, b) -> {
            String na = a.name != null ? a.name : "";
            String nb = b.name != null ? b.name : "";
            return na.compareToIgnoreCase(nb);
        });

        int widthDp = getResources().getConfiguration().screenWidthDp;
        int columns = widthDp >= 720 ? 2 : 1;
        StringBuilder sig = new StringBuilder();
        sig.append(onlineOnly).append('-').append(columns)
                .append('-').append(tailscaleState.phase)
                .append('-').append(ts.isNeedsRecovery())
                .append('-').append(easyTierState.phase)
                .append('-').append(easyTierState.signalingConnected)
                .append('-').append(et.isNeedsRecovery());
        final long renderNowMs = SystemClock.elapsedRealtime();
        long minGraceRemainingMs = Long.MAX_VALUE;
        for (ComputerDetails c : sorted) {
            TailscaleState.RouteInfo routeInfo = ts.getHostRouteInfo(c.uuid);
            MeshRoute routerRoute = router.getHostRoute(c.uuid);
            String routerProvider = router.getHostProviderId(c.uuid);
            String routerRelay = router.getHostRelay(c.uuid);
            boolean optimizingDirect = !EasyTierProvider.PROVIDER_ID.equals(routerProvider)
                    && ts.isOptimizingDirect(c, renderNowMs);
            if (optimizingDirect) {
                long remaining = ts.getDirectGraceRemainingMs(ts.resolvePeerIpForComputer(c), renderNowMs);
                if (remaining > 0L && remaining < minGraceRemainingMs) {
                    minGraceRemainingMs = remaining;
                }
            }
            sig.append('|').append(c.uuid).append(':').append(c.name)
                    .append(':').append(c.state).append(':').append(c.pairState)
                    .append(':').append(routeInfo.route).append(':').append(routeInfo.relay)
                    .append(':').append(routerRoute).append(':').append(routerProvider).append(':').append(routerRelay)
                    .append(':').append(optimizingDirect)
                    .append(':').append(desktopCoverCache.containsKey(c.uuid));
        }
        String nextSig = sig.toString();
        if (nextSig.equals(lastSignature)) {
            return;
        }
        lastSignature = nextSig;

        uiHandler.removeCallbacks(directGraceRefreshRunnable);
        if (minGraceRemainingMs < Long.MAX_VALUE && inForeground) {
            uiHandler.postDelayed(directGraceRefreshRunnable, minGraceRemainingMs + 25L);
        }

        final int scrollY = scrollView != null ? scrollView.getScrollY() : 0;
        final String previousFocusKey = TvFocusHelper.captureFocusKey(listStack);
        final boolean manageFocus = !listStack.isInTouchMode() || UiHelper.isTelevision(this);
        final List<String> availableFocusKeys = new ArrayList<>();
        String firstOnlineHostKey = null;
        String firstAnyHostKey = null;
        boolean hasEmptyAddBtn = false;

        listStack.removeAllViews();

        int primary = SideLanternTheme.textPrimary(this);
        int secondary = SideLanternTheme.textSecondary(this);
        int blue = SideLanternTheme.accentBlue(this);

        // Header row: "My Devices" + Remote Access + Add (+)
        LinearLayout heading = new LinearLayout(this);
        heading.setOrientation(LinearLayout.HORIZONTAL);
        heading.setGravity(Gravity.CENTER_VERTICAL);
        TvFocusHelper.allowChildFocusOverflow(heading);
        LinearLayout.LayoutParams headingLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        headingLp.bottomMargin = dp(12);

        TextView titleTv = new TextView(this);
        titleTv.setText(R.string.sl_devices_title);
        titleTv.setTextColor(primary);
        titleTv.setTextSize(28);
        titleTv.setTypeface(null, Typeface.BOLD);
        heading.addView(titleTv, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        LinearLayout remoteBtn = new LinearLayout(this);
        remoteBtn.setId(R.id.sl_pcview_remote_btn);
        remoteBtn.setOrientation(LinearLayout.HORIZONTAL);
        remoteBtn.setGravity(Gravity.CENTER_VERTICAL);
        remoteBtn.setBackground(SideLanternTheme.pillButtonBg(this));
        remoteBtn.setPadding(dp(12), dp(8), dp(12), dp(8));
        TvFocusHelper.applyFocusRing(remoteBtn, 999f);
        TvFocusHelper.setFocusKey(remoteBtn, "btn:remote");
        remoteBtn.setNextFocusRightId(R.id.sl_pcview_more_btn);
        availableFocusKeys.add("btn:remote");
        boolean anyRemoteConnected = tailscaleState.isRunning() || easyTierState.isConnected();
        boolean anyRemoteConnecting = tailscaleState.isStartingOrRecovering()
                || (ts.isEnabled() && ts.isNeedsRecovery())
                || (et.isEnabled() && (easyTierState.isStartingOrReconnecting() || et.isNeedsRecovery()));
        if (anyRemoteConnected) {
            View tsDot = new View(this);
            tsDot.setBackground(SideLanternTheme.roundedRect(SideLanternTheme.STATUS_GREEN_BRIGHT, dp(4)));
            LinearLayout.LayoutParams tsDotLp = new LinearLayout.LayoutParams(dp(7), dp(7));
            tsDotLp.rightMargin = dp(6);
            remoteBtn.addView(tsDot, tsDotLp);
        } else if (anyRemoteConnecting) {
            View tsDot = new View(this);
            tsDot.setBackground(SideLanternTheme.roundedRect(SideLanternTheme.STATUS_ORANGE, dp(4)));
            LinearLayout.LayoutParams tsDotLp = new LinearLayout.LayoutParams(dp(7), dp(7));
            tsDotLp.rightMargin = dp(6);
            remoteBtn.addView(tsDot, tsDotLp);
        }
        TextView remoteTv = new TextView(this);
        remoteTv.setText(R.string.sl_et_entry_title);
        remoteTv.setTextColor(blue);
        remoteTv.setTextSize(13);
        remoteTv.setTypeface(null, Typeface.BOLD);
        remoteBtn.addView(remoteTv);
        remoteBtn.setOnClickListener(v -> EasyTierDialog.show(this, managerBinder, computer -> {
            updateComputer(computer);
            if (computer.pairState == PairState.PAIRED) {
                doAppList(computer, false, false);
            } else {
                doPair(computer);
            }
        }));
        LinearLayout.LayoutParams remoteLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        remoteLp.rightMargin = dp(6);
        heading.addView(remoteBtn, remoteLp);

        ImageButton moreBtn = new ImageButton(this);
        moreBtn.setId(R.id.sl_pcview_more_btn);
        moreBtn.setImageResource(R.drawable.ic_sl_more);
        moreBtn.setColorFilter(primary);
        moreBtn.setBackgroundColor(Color.TRANSPARENT);
        moreBtn.setContentDescription(getString(R.string.sl_more));
        TvFocusHelper.applyFocusRing(moreBtn, 20f);
        TvFocusHelper.setFocusKey(moreBtn, "btn:more");
        moreBtn.setNextFocusLeftId(R.id.sl_pcview_remote_btn);
        availableFocusKeys.add("btn:more");
        moreBtn.setOnClickListener(v -> {
            if (UiHelper.isTelevision(PcView.this) || !v.isInTouchMode()) {
                String[] options = new String[]{
                        getString(R.string.sl_devices_add),
                        getString(R.string.sl_app_settings_title)
                };
                new AlertDialog.Builder(PcView.this)
                        .setTitle(R.string.sl_more)
                        .setItems(options, (d, which) -> {
                            if (which == 0) {
                                startActivity(new Intent(PcView.this, AddComputerManually.class));
                            } else if (which == 1) {
                                startActivity(new Intent(PcView.this, AppSettingsActivity.class));
                            }
                        })
                        .setNegativeButton(R.string.sl_cancel, null)
                        .show();
                return;
            }
            android.widget.PopupMenu popup = new android.widget.PopupMenu(PcView.this, v);
            popup.getMenu().add(0, 1, 0, R.string.sl_devices_add);
            popup.getMenu().add(0, 2, 1, R.string.sl_app_settings_title);
            popup.setOnMenuItemClickListener(item -> {
                if (item.getItemId() == 1) {
                    startActivity(new Intent(PcView.this, AddComputerManually.class));
                    return true;
                }
                if (item.getItemId() == 2) {
                    startActivity(new Intent(PcView.this, AppSettingsActivity.class));
                    return true;
                }
                return false;
            });
            popup.show();
        });
        heading.addView(moreBtn, new LinearLayout.LayoutParams(dp(40), dp(40)));
        listStack.addView(heading, headingLp);

        // Pure filter row: All / Online Only
        LinearLayout filterRow = new LinearLayout(this);
        filterRow.setOrientation(LinearLayout.HORIZONTAL);
        filterRow.setGravity(Gravity.CENTER_VERTICAL);
        TvFocusHelper.allowChildFocusOverflow(filterRow);
        LinearLayout.LayoutParams filterRowLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        filterRowLp.bottomMargin = dp(12);

        TextView allPill = makeFilterPill(R.string.sl_devices_all, !onlineOnly, blue, secondary);
        TvFocusHelper.applyFocusRing(allPill, 999f);
        TvFocusHelper.setFocusKey(allPill, "pill:all");
        availableFocusKeys.add("pill:all");
        allPill.setOnClickListener(v -> {
            if (onlineOnly) {
                onlineOnly = false;
                lastSignature = null;
                renderDeviceList();
            }
        });
        LinearLayout.LayoutParams allPillLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        allPillLp.rightMargin = dp(8);
        filterRow.addView(allPill, allPillLp);

        TextView onlinePill = makeFilterPill(R.string.sl_devices_online_only, onlineOnly, blue, secondary);
        TvFocusHelper.applyFocusRing(onlinePill, 999f);
        TvFocusHelper.setFocusKey(onlinePill, "pill:online");
        availableFocusKeys.add("pill:online");
        onlinePill.setOnClickListener(v -> {
            if (!onlineOnly) {
                onlineOnly = true;
                lastSignature = null;
                renderDeviceList();
            }
        });
        filterRow.addView(onlinePill);
        filterButton = onlineOnly ? onlinePill : allPill;
        listStack.addView(filterRow, filterRowLp);

        int onlineCount = 0;
        for (int group = 0; group < 3; group++) {
            if (onlineOnly && group != 0) continue;
            ComputerDetails.State targetState = group == 0 ? ComputerDetails.State.ONLINE
                    : (group == 1 ? ComputerDetails.State.UNKNOWN : ComputerDetails.State.OFFLINE);
            List<ComputerDetails> groupHosts = new ArrayList<>();
            for (ComputerDetails c : sorted) {
                if (c.state == targetState) {
                    groupHosts.add(c);
                }
            }
            if (group == 0) onlineCount = groupHosts.size();
            if (groupHosts.isEmpty() && group != 0) continue;

            int headerRes = group == 0 ? R.string.sl_devices_online_count
                    : (group == 1 ? R.string.sl_devices_connecting_count : R.string.sl_devices_offline_count);

            LinearLayout sectionHeader = new LinearLayout(this);
            sectionHeader.setOrientation(LinearLayout.HORIZONTAL);
            sectionHeader.setGravity(Gravity.CENTER_VERTICAL);
            sectionHeader.setPadding(dp(2), dp(8), dp(2), dp(8));
            TextView sectionTitle = new TextView(this);
            sectionTitle.setText(getString(headerRes, groupHosts.size()));
            sectionTitle.setTextColor(secondary);
            sectionTitle.setTextSize(14);
            sectionTitle.setTypeface(null, Typeface.BOLD);
            sectionHeader.addView(sectionTitle, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
            listStack.addView(sectionHeader);

            for (int i = 0; i < groupHosts.size(); i += columns) {
                LinearLayout row = new LinearLayout(this);
                row.setOrientation(LinearLayout.HORIZONTAL);
                row.setBaselineAligned(false);
                TvFocusHelper.allowChildFocusOverflow(row);
                LinearLayout.LayoutParams rowLp = new LinearLayout.LayoutParams(
                        ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
                rowLp.bottomMargin = dp(12);
                for (int col = 0; col < columns; col++) {
                    LinearLayout.LayoutParams cellLp = new LinearLayout.LayoutParams(
                            0, dp(columns == 2 ? 124 : 108), 1f);
                    if (col > 0) cellLp.leftMargin = dp(14);
                    if (i + col < groupHosts.size()) {
                        ComputerDetails host = groupHosts.get(i + col);
                        String hostKey = "host:" + host.uuid;
                        availableFocusKeys.add(hostKey);
                        if (group == 0 && firstOnlineHostKey == null) {
                            firstOnlineHostKey = hostKey;
                        }
                        if (firstAnyHostKey == null) {
                            firstAnyHostKey = hostKey;
                        }
                        row.addView(createDeviceCard(host, renderNowMs), cellLp);
                    } else {
                        row.addView(new View(this), cellLp);
                    }
                }
                listStack.addView(row, rowLp);
            }
        }

        if (sorted.isEmpty() || (onlineOnly && onlineCount == 0)) {
            TextView emptyTv = new TextView(this);
            emptyTv.setText(onlineOnly ? R.string.sl_devices_none_online : R.string.sl_devices_none);
            emptyTv.setTextColor(secondary);
            emptyTv.setTextSize(15);
            emptyTv.setGravity(Gravity.CENTER);
            emptyTv.setPadding(dp(16), dp(28), dp(16), dp(16));
            listStack.addView(emptyTv);

            Button addBtn = new Button(this);
            addBtn.setAllCaps(false);
            addBtn.setText(R.string.sl_devices_add);
            addBtn.setTextColor(blue);
            addBtn.setBackground(SideLanternTheme.pillButtonBg(this));
            addBtn.setPadding(dp(20), dp(10), dp(20), dp(10));
            TvFocusHelper.applyFocusRing(addBtn, 999f);
            TvFocusHelper.setFocusKey(addBtn, "btn:add_empty");
            availableFocusKeys.add("btn:add_empty");
            hasEmptyAddBtn = true;
            addBtn.setOnClickListener(v -> startActivity(new Intent(PcView.this, AddComputerManually.class)));
            LinearLayout.LayoutParams addLp = new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
            addLp.gravity = Gravity.CENTER_HORIZONTAL;
            listStack.addView(addBtn, addLp);
        }

        List<String> fallbackKeys = new ArrayList<>();
        if (firstOnlineHostKey != null) {
            fallbackKeys.add(firstOnlineHostKey);
        }
        if (firstAnyHostKey != null) {
            fallbackKeys.add(firstAnyHostKey);
        }
        if (hasEmptyAddBtn) {
            fallbackKeys.add("btn:add_empty");
        }
        fallbackKeys.add("btn:remote");

        final String targetFocusKey = manageFocus
                ? TvFocusHelper.resolveFocusKey(previousFocusKey, availableFocusKeys, fallbackKeys)
                : null;
        if (targetFocusKey != null) {
            TvFocusHelper.restoreFocusKey(listStack, targetFocusKey);
        }

        if (scrollView != null) {
            scrollView.post(() -> {
                scrollView.scrollTo(0, scrollY);
                if (targetFocusKey != null
                        && (!listStack.isInTouchMode() || UiHelper.isTelevision(PcView.this))
                        && listStack.findFocus() == null) {
                    TvFocusHelper.restoreFocusKey(listStack, targetFocusKey);
                }
            });
        }
    }

    private View createDeviceCard(final ComputerDetails computer, long renderNowMs) {
        int surface = SideLanternTheme.surface(this);
        int primary = SideLanternTheme.textPrimary(this);
        int secondary = SideLanternTheme.textSecondary(this);
        int blue = SideLanternTheme.accentBlue(this);

        LinearLayout card = new LinearLayout(this);
        card.setOrientation(LinearLayout.HORIZONTAL);
        card.setBaselineAligned(false);
        card.setBackground(SideLanternTheme.roundedRect(surface, dp(14)));
        card.setClipToOutline(true);
        card.setAlpha(computer.state == ComputerDetails.State.OFFLINE ? 0.72f : 1.0f);

        // Left cover (35% width)
        FrameLayout coverBox = SideLanternTheme.createFullBleedFrameLayout(this);
        coverBox.setBackground(SideLanternTheme.coverPlaceholderGradient());

        Bitmap coverBmp = desktopCoverCache.get(computer.uuid);
        if (coverBmp != null) {
            ImageView img = new ImageView(this);
            img.setAdjustViewBounds(false);
            img.setImageBitmap(coverBmp);
            img.setScaleType(ImageView.ScaleType.CENTER_CROP);
            coverBox.addView(img, new FrameLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT, Gravity.FILL));
        } else {
            ImageView icon = new ImageView(this);
            icon.setImageResource(R.drawable.ic_computer);
            icon.setColorFilter(Color.argb(195, 255, 255, 255));
            FrameLayout.LayoutParams iconLp = new FrameLayout.LayoutParams(dp(44), dp(44), Gravity.CENTER);
            coverBox.addView(icon, iconLp);
        }

        // Top-left status badge
        LinearLayout statusPill = createStatusPill(computer, renderNowMs);
        FrameLayout.LayoutParams pillLp = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT,
                Gravity.TOP | Gravity.START);
        pillLp.setMargins(dp(7), dp(7), dp(7), dp(7));
        coverBox.addView(statusPill, pillLp);

        card.addView(coverBox, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 0.35f));

        // Right info
        LinearLayout info = new LinearLayout(this);
        info.setOrientation(LinearLayout.HORIZONTAL);
        info.setGravity(Gravity.CENTER_VERTICAL);
        info.setPadding(dp(16), dp(12), dp(14), dp(12));

        LinearLayout textCol = new LinearLayout(this);
        textCol.setOrientation(LinearLayout.VERTICAL);

        TextView nameTv = new TextView(this);
        nameTv.setText(computer.name);
        nameTv.setTextColor(primary);
        nameTv.setTextSize(18);
        nameTv.setTypeface(null, Typeface.BOLD);
        nameTv.setMaxLines(1);
        nameTv.setEllipsize(TextUtils.TruncateAt.END);
        textCol.addView(nameTv);

        LinearLayout subRow = new LinearLayout(this);
        subRow.setOrientation(LinearLayout.HORIZONTAL);
        subRow.setGravity(Gravity.CENTER_VERTICAL);
        subRow.setPadding(0, dp(6), 0, 0);

        ImageView sysIcon = new ImageView(this);
        sysIcon.setImageResource(R.drawable.ic_computer);
        sysIcon.setColorFilter(blue);
        LinearLayout.LayoutParams sysLp = new LinearLayout.LayoutParams(dp(16), dp(16));
        sysLp.rightMargin = dp(6);
        subRow.addView(sysIcon, sysLp);

        TextView pairTv = new TextView(this);
        pairTv.setText(computer.pairState == PairState.PAIRED ? R.string.sl_paired : R.string.sl_pair_device);
        pairTv.setTextColor(secondary);
        pairTv.setTextSize(13);
        subRow.addView(pairTv);
        textCol.addView(subRow);

        info.addView(textCol, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        TextView arrow = new TextView(this);
        arrow.setText("›");
        arrow.setTextColor(secondary);
        arrow.setTextSize(22);
        arrow.setPadding(dp(8), 0, 0, 0);
        info.addView(arrow);

        card.addView(info, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 0.65f));

        card.setOnClickListener(v -> onDeviceCardClicked(computer));
        card.setOnLongClickListener(v -> {
            showHostActions(computer);
            return true;
        });
        TvFocusHelper.applyCardFocus(card, 14f);
        TvFocusHelper.setFocusKey(card, "host:" + computer.uuid);
        return card;
    }

    private LinearLayout createStatusPill(ComputerDetails computer, long renderNowMs) {
        TailscaleManager ts = TailscaleManager.getInstance(this);
        TailscaleState.RouteInfo routeInfo = ts.getHostRouteInfo(computer.uuid);

        LinearLayout pill = new LinearLayout(this);
        pill.setOrientation(LinearLayout.HORIZONTAL);
        pill.setGravity(Gravity.CENTER_VERTICAL);
        pill.setBackground(SideLanternTheme.roundedRect(0xB8000000, dp(12)));
        pill.setPadding(dp(7), dp(3), dp(8), dp(3));

        View dot = new View(this);
        int dotColor = computer.state == ComputerDetails.State.ONLINE ? SideLanternTheme.STATUS_GREEN
                : (computer.state == ComputerDetails.State.OFFLINE ? SideLanternTheme.STATUS_GRAY : SideLanternTheme.STATUS_ORANGE);
        dot.setBackground(SideLanternTheme.roundedRect(dotColor, dp(4)));
        LinearLayout.LayoutParams dotLp = new LinearLayout.LayoutParams(dp(7), dp(7));
        dotLp.rightMargin = dp(5);
        pill.addView(dot, dotLp);

        TextView tv = new TextView(this);
        tv.setText(formatStatusLabel(computer, routeInfo, ts, renderNowMs));
        tv.setTextColor(Color.WHITE);
        tv.setTextSize(11);
        tv.setSingleLine(true);
        tv.setEllipsize(TextUtils.TruncateAt.END);
        pill.addView(tv);
        return pill;
    }

    private String formatStatusLabel(ComputerDetails computer,
                                     TailscaleState.RouteInfo routeInfo,
                                     TailscaleManager ts,
                                     long renderNowMs) {
        NetworkRouter router = NetworkRouter.getInstance(this);
        EasyTierManager et = EasyTierManager.getInstance(this);
        String routerProvider = router.getHostProviderId(computer.uuid);
        MeshRoute routerRoute = router.getHostRoute(computer.uuid);
        boolean ownedByEasyTier = EasyTierProvider.PROVIDER_ID.equals(routerProvider);
        TailscaleState.HostRoute effectiveRoute;
        if (ownedByEasyTier) {
            if (routerRoute == MeshRoute.MESH_DIRECT) {
                effectiveRoute = TailscaleState.HostRoute.TAILSCALE_DIRECT;
            } else if (routerRoute == MeshRoute.MESH_RELAY) {
                effectiveRoute = TailscaleState.HostRoute.TAILSCALE_RELAY;
            } else {
                effectiveRoute = TailscaleState.HostRoute.NONE;
            }
        } else {
            effectiveRoute = routeInfo != null ? routeInfo.route : TailscaleState.HostRoute.NONE;
            if (effectiveRoute == TailscaleState.HostRoute.NONE) {
                if (routerRoute == MeshRoute.LAN) {
                    effectiveRoute = TailscaleState.HostRoute.LAN;
                } else if (routerRoute == MeshRoute.MESH_DIRECT) {
                    effectiveRoute = TailscaleState.HostRoute.TAILSCALE_DIRECT;
                } else if (routerRoute == MeshRoute.MESH_RELAY) {
                    effectiveRoute = TailscaleState.HostRoute.TAILSCALE_RELAY;
                } else if (routerRoute == MeshRoute.WAN) {
                    effectiveRoute = TailscaleState.HostRoute.WAN;
                }
            }
        }
        boolean reconnecting = ownedByEasyTier
                ? isHostReconnectingViaEasyTier(computer, et)
                : (isHostReconnectingViaTailscale(computer, ts)
                    || isHostReconnectingViaEasyTier(computer, et));
        boolean optimizingDirect = !ownedByEasyTier && ts.isOptimizingDirect(computer, renderNowMs);
        TailscaleFastP2pHelper.CardBadgeKind badge = TailscaleFastP2pHelper.resolveCardBadge(
                computer.state == ComputerDetails.State.ONLINE,
                computer.state == ComputerDetails.State.OFFLINE,
                reconnecting,
                effectiveRoute,
                optimizingDirect);
        switch (badge) {
            case ONLINE_LAN:
                return getString(R.string.sl_status_online_lan);
            case ONLINE_DIRECT:
                return getString(R.string.sl_status_online_direct);
            case OPTIMIZING_DIRECT:
                return getString(R.string.sl_status_optimizing_direct);
            case ONLINE_RELAY_LIMITED:
                return getString(R.string.sl_status_online_relay);
            case ONLINE_WAN:
                return getString(R.string.sl_status_online_wan);
            case ONLINE_GENERIC:
                return getString(R.string.sl_online);
            case OFFLINE:
                return getString(R.string.sl_offline);
            case RECONNECTING:
                return getString(R.string.sl_status_reconnecting);
            case CONNECTING:
            default:
                return getString(R.string.sl_connecting);
        }
    }

    private boolean isHostReconnectingViaTailscale(ComputerDetails computer, TailscaleManager ts) {
        if (computer == null || ts == null || !ts.isEnabled()) {
            return false;
        }
        return (tailscaleState.isStartingOrRecovering() || ts.isNeedsRecovery())
                && ts.hasTailscaleAssociationForHost(computer);
    }

    private boolean isHostReconnectingViaEasyTier(ComputerDetails computer, EasyTierManager et) {
        if (computer == null || et == null || !et.isEnabled()) {
            return false;
        }
        return (easyTierState.isStartingOrReconnecting() || et.isNeedsRecovery())
                && et.hasEasyTierAssociationForHost(computer);
    }

    private boolean needsEasyTierMount(ComputerDetails computer, EasyTierManager et) {
        if (computer == null || et == null || !et.isEnabled()) {
            return false;
        }
        NetworkRouter router = NetworkRouter.getInstance(this);
        String providerId = router.getHostProviderId(computer.uuid);
        MeshRoute route = router.getHostRoute(computer.uuid);
        boolean easyTierRouted = (EasyTierProvider.PROVIDER_ID.equals(providerId) && route.isMesh())
                || (computer.activeAddress == null
                    && !TailscaleProvider.PROVIDER_ID.equals(providerId)
                    && et.hasEasyTierAssociationForHost(computer));
        if (!easyTierRouted) {
            return false;
        }
        boolean mountedAndReady = EasyTierManager.isLoopbackTargetForUuid(computer.uuid)
                && EasyTierProvider.PROVIDER_ID.equals(router.getActiveProviderId())
                && computer.activeAddress != null
                && EasyTierState.LOOPBACK_HOST.equals(computer.activeAddress.address)
                && !et.isNeedsRecovery()
                && et.getState().isConnected();
        return !mountedAndReady;
    }

    private void markEasyTierHostsChecking() {
        EasyTierManager et = EasyTierManager.getInstance(this);
        NetworkRouter router = NetworkRouter.getInstance(this);
        if (managerBinder != null) {
            managerBinder.invalidateEasyTierHosts();
        }
        for (ComputerDetails c : computersByUuid.values()) {
            boolean etRouted = EasyTierProvider.PROVIDER_ID.equals(router.getHostProviderId(c.uuid));
            MeshRoute route = router.getHostRoute(c.uuid);
            if (etRouted || (route != MeshRoute.LAN && et.hasEasyTierAssociationForHost(c))) {
                c.state = ComputerDetails.State.UNKNOWN;
                if (etRouted) {
                    router.clearHostRouteForProvider(c.uuid, EasyTierProvider.PROVIDER_ID);
                }
            }
        }
    }

    private boolean needsTailscaleMount(ComputerDetails computer, TailscaleManager ts) {
        if (computer == null || ts == null || !ts.isEnabled()) {
            return false;
        }
        NetworkRouter router = NetworkRouter.getInstance(this);
        String providerId = router.getHostProviderId(computer.uuid);
        if (EasyTierProvider.PROVIDER_ID.equals(providerId)) {
            return false;
        }
        TailscaleState.HostRoute route = ts.getHostRoute(computer.uuid);
        MeshRoute routerRoute = router.getHostRoute(computer.uuid);
        boolean tailscaleRouted = (TailscaleProvider.PROVIDER_ID.equals(providerId) && routerRoute.isMesh())
                || route.isTailscale()
                || (computer.activeAddress == null && ts.hasTailscaleAssociationForHost(computer));
        if (!tailscaleRouted) {
            return false;
        }
        boolean mountedAndReady = TailscaleManager.isLoopbackTargetForUuid(computer.uuid)
                && TailscaleProvider.PROVIDER_ID.equals(router.getActiveProviderId())
                && computer.activeAddress != null
                && TailscaleState.LOOPBACK_HOST.equals(computer.activeAddress.address)
                && !ts.isNeedsRecovery()
                && ts.getState().isRunning();
        return !mountedAndReady;
    }

    private void markTailscaleHostsChecking() {
        TailscaleManager ts = TailscaleManager.getInstance(this);
        if (managerBinder != null) {
            managerBinder.invalidateTailscaleHosts();
        }
        for (ComputerDetails c : computersByUuid.values()) {
            TailscaleState.HostRoute route = ts.getHostRoute(c.uuid);
            if (route.isTailscale()
                    || (route != TailscaleState.HostRoute.LAN && ts.hasTailscaleAssociationForHost(c))) {
                c.state = ComputerDetails.State.UNKNOWN;
                if (route.isTailscale()) {
                    ts.clearHostRoute(c.uuid);
                }
            }
        }
    }

    private TextView makeFilterPill(int textRes, boolean selected, int accent, int secondary) {
        TextView tv = new TextView(this);
        tv.setText(textRes);
        tv.setTextSize(13);
        tv.setTypeface(null, selected ? Typeface.BOLD : Typeface.NORMAL);
        tv.setTextColor(selected ? accent : secondary);
        tv.setBackground(selected
                ? SideLanternTheme.pillButtonBg(this)
                : SideLanternTheme.roundedRect(SideLanternTheme.secondarySurface(this), dp(999)));
        tv.setPadding(dp(14), dp(6), dp(14), dp(6));
        return tv;
    }

    private void onDeviceCardClicked(ComputerDetails computer) {
        TailscaleManager ts = TailscaleManager.getInstance(this);
        EasyTierManager et = EasyTierManager.getInstance(this);
        if (computer.state != ComputerDetails.State.ONLINE) {
            String ownerProvider = NetworkRouter.getInstance(this).getHostProviderId(computer.uuid);
            if (computer.state == ComputerDetails.State.UNKNOWN
                    && EasyTierProvider.PROVIDER_ID.equals(ownerProvider)
                    && isHostReconnectingViaEasyTier(computer, et)) {
                connectHostViaEasyTier(computer, null);
                return;
            }
            if (computer.state == ComputerDetails.State.UNKNOWN
                    && isHostReconnectingViaTailscale(computer, ts)) {
                connectHostViaTailscale(computer, null);
                return;
            }
            if (computer.state == ComputerDetails.State.UNKNOWN
                    && isHostReconnectingViaEasyTier(computer, et)) {
                connectHostViaEasyTier(computer, null);
                return;
            }
            showOfflineHostDialog(computer);
        } else if (needsEasyTierMount(computer, et)) {
            connectHostViaEasyTier(computer, null);
        } else if (needsTailscaleMount(computer, ts)) {
            connectHostViaTailscale(computer, null);
        } else if (computer.pairState == PairState.PAIRED) {
            doAppList(computer, false, false);
        } else {
            doPair(computer);
        }
    }

    private void showOfflineHostDialog(final ComputerDetails computer) {
        final TailscaleManager ts = TailscaleManager.getInstance(this);
        final EasyTierManager et = EasyTierManager.getInstance(this);
        final TailscaleState.Peer matchingPeer = tailscaleState.isRunning()
                ? ts.findMatchingOnlinePeerForHost(computer)
                : null;
        final EasyTierState.Peer matchingEtPeer = easyTierState.isConnected()
                ? et.findMatchingOnlinePeerForHost(computer)
                : null;

        List<String> labels = new ArrayList<>();
        List<Runnable> actions = new ArrayList<>();

        if (matchingPeer != null) {
            labels.add(getString(R.string.sl_offline_connect_remote));
            actions.add(() -> connectOfflinePeerViaTailscale(matchingPeer));
        }
        if (matchingEtPeer != null) {
            labels.add(getString(R.string.sl_et_connect_via_easytier));
            actions.add(() -> connectOfflinePeerViaEasyTier(matchingEtPeer));
        }

        labels.add("远程唤醒开机 (WoL / 巴法云)");
        actions.add(() -> QLinkPowerWake.triggerWake(PcView.this, computer, () -> {
            if (managerBinder != null) {
                managerBinder.invalidateStateForComputer(computer.uuid);
                managerBinder.refreshDiscovery();
            }
        }));

        labels.add("配置远程开机卡");
        actions.add(() -> QLinkPowerWake.showConfigDialog(PcView.this, computer));

        labels.add(getString(R.string.sl_offline_check_again));
        actions.add(() -> {
            if (managerBinder != null) {
                managerBinder.invalidateStateForComputer(computer.uuid);
                managerBinder.refreshDiscovery();
            }
            Toast.makeText(PcView.this, R.string.sl_offline_checking, Toast.LENGTH_SHORT).show();
        });

        labels.add(getString(R.string.sl_remove_device));
        actions.add(() -> {
            if (ActivityManager.isUserAMonkey()) return;
            UiHelper.displayDeletePcConfirmationDialog(PcView.this, computer, () -> {
                if (managerBinder != null) {
                    removeComputer(computer);
                }
            }, null);
        });

        new AlertDialog.Builder(this)
                .setTitle(computer.name + " · " + getString(R.string.sl_offline))
                .setItems(labels.toArray(new String[0]), (d, which) -> actions.get(which).run())
                .setNegativeButton(R.string.sl_cancel, null)
                .show();
    }

    private void connectOfflinePeerViaTailscale(final TailscaleState.Peer peer) {
        if (managerBinder == null || peer == null || peer.ip.isEmpty()) {
            return;
        }
        if (!tailscaleConnecting.compareAndSet(false, true)) {
            return;
        }
        Toast.makeText(this, getString(R.string.sl_ts_peer_connecting, peer.displayName()), Toast.LENGTH_SHORT).show();
        final TailscaleManager manager = TailscaleManager.getInstance(this);
        new Thread(() -> {
            ComputerDetails connected = null;
            try {
                if (manager.isNeedsRecovery() || !manager.getState().isRunning()) {
                    manager.recoverIfNeededBlocking();
                }
                int basePort = peer.basePort > 0 ? peer.basePort : TailscaleState.DEFAULT_BASE_PORT;
                NetworkRouter router = NetworkRouter.getInstance(PcView.this);
                if (!router.selectTarget("", TailscaleProvider.PROVIDER_ID, peer.ip, basePort)) {
                    manager.setTargetBlocking(peer.ip, basePort);
                }
                connected = managerBinder.connectViaLoopbackProxy(basePort);
                if (connected != null && connected.uuid != null) {
                    manager.bindHostUuid(connected.uuid, peer);
                    manager.setActiveTargetUuid(connected.uuid, peer.ip);
                    TailscaleState.RouteInfo routeInfo = TailscaleState.routeInfoForPeer(peer, manager.getState());
                    manager.setHostRoute(connected.uuid, routeInfo.route, routeInfo.relay);
                    router.setHostRoute(connected.uuid, TailscaleState.toMeshRoute(routeInfo.route),
                            TailscaleProvider.PROVIDER_ID, routeInfo.relay);
                }
            } catch (Exception ignored) {
                connected = null;
            }
            final ComputerDetails result = connected;
            runOnUiThread(() -> {
                tailscaleConnecting.set(false);
                if (isFinishing() || isDestroyed()) return;
                if (result != null) {
                    updateComputer(result);
                    if (result.pairState == PairState.PAIRED) {
                        doAppList(result, false, false);
                    } else {
                        doPair(result);
                    }
                } else {
                    Toast.makeText(PcView.this,
                            getString(R.string.sl_ts_peer_connect_failed, peer.displayName()),
                            Toast.LENGTH_LONG).show();
                }
            });
        }, "TailscaleOfflineConnect").start();
    }

    private void connectHostViaTailscale(final ComputerDetails computer,
                                         final OnTailscaleHostReady onReady) {
        if (managerBinder == null || computer == null) {
            return;
        }
        if (!tailscaleConnecting.compareAndSet(false, true)) {
            return;
        }
        final TailscaleManager manager = TailscaleManager.getInstance(this);
        int toastRes = (manager.isNeedsRecovery() || tailscaleState.isStartingOrRecovering())
                ? R.string.sl_ts_reconnecting_host
                : R.string.sl_ts_peer_connecting;
        Toast.makeText(this, getString(toastRes, computer.name), Toast.LENGTH_SHORT).show();

        new Thread(() -> {
            ComputerDetails connected = null;
            try {
                TailscaleManager.EnsuredRoute ensured = manager.ensureRouteForHostBlocking(computer);
                connected = managerBinder.connectViaLoopbackProxy(ensured.basePort);
                if (connected == null && manager.recoverIfNeededBlocking(true)) {
                    manager.setTargetBlocking(ensured.peer.ip, ensured.basePort);
                    connected = managerBinder.connectViaLoopbackProxy(ensured.basePort);
                }
                if (connected != null && connected.uuid != null) {
                    manager.bindHostUuid(connected.uuid, ensured.peer);
                    manager.setActiveTargetUuid(connected.uuid, ensured.peer.ip);
                    TailscaleState.RouteInfo routeInfo =
                            TailscaleState.routeInfoForPeer(ensured.peer, manager.getState());
                    manager.setHostRoute(connected.uuid, routeInfo.route, routeInfo.relay);
                    NetworkRouter.getInstance(PcView.this).setHostRoute(
                            connected.uuid, TailscaleState.toMeshRoute(routeInfo.route),
                            TailscaleProvider.PROVIDER_ID, routeInfo.relay);
                }
            } catch (Exception e) {
                LimeLog.warning("Tailscale seamless connect failed for " + computer.name + ": " + e.getMessage());
                connected = null;
            }

            final ComputerDetails result = connected;
            runOnUiThread(() -> {
                tailscaleConnecting.set(false);
                if (isFinishing() || isDestroyed()) {
                    return;
                }
                if (result != null) {
                    updateComputer(result);
                    if (onReady != null) {
                        onReady.onReady(result);
                    } else if (result.pairState == PairState.PAIRED) {
                        doAppList(result, false, false);
                    } else {
                        doPair(result);
                    }
                } else {
                    if (computer.uuid != null && managerBinder != null) {
                        manager.clearHostRoute(computer.uuid);
                        managerBinder.invalidateStateForComputer(computer.uuid);
                    }
                    Toast.makeText(PcView.this,
                            getString(R.string.sl_ts_peer_connect_failed, computer.name),
                            Toast.LENGTH_LONG).show();
                }
            });
        }, "TailscaleSeamlessConnect").start();
    }

    private void connectOfflinePeerViaEasyTier(final EasyTierState.Peer peer) {
        if (managerBinder == null || peer == null || peer.ip.isEmpty()) {
            return;
        }
        if (!tailscaleConnecting.compareAndSet(false, true)) {
            return;
        }
        Toast.makeText(this, getString(R.string.sl_ts_peer_connecting, peer.displayName()), Toast.LENGTH_SHORT).show();
        final EasyTierManager manager = EasyTierManager.getInstance(this);
        new Thread(() -> {
            ComputerDetails connected = null;
            try {
                if (!manager.getState().isConnected()) {
                    manager.recoverIfNeededBlocking();
                }
                int basePort = peer.resolveBasePort(EasyTierState.DEFAULT_BASE_PORT);
                NetworkRouter router = NetworkRouter.getInstance(PcView.this);
                if (router.selectTarget(peer.uniqueId, EasyTierProvider.PROVIDER_ID, peer.ip, basePort)) {
                    connected = managerBinder.connectViaLoopbackProxy(basePort);
                    if (connected != null && connected.uuid != null) {
                        manager.bindHostUuid(connected.uuid, peer);
                        manager.setActiveTargetUuid(connected.uuid, peer.ip);
                        TailscaleManager.getInstance(PcView.this).clearHostRoute(connected.uuid);
                        MeshRoute route = peer.isRelay() ? MeshRoute.MESH_RELAY : MeshRoute.MESH_DIRECT;
                        router.setHostRoute(connected.uuid, route, EasyTierProvider.PROVIDER_ID, peer.relay);
                    }
                }
            } catch (Exception ignored) {
                connected = null;
            }
            final ComputerDetails result = connected;
            runOnUiThread(() -> {
                tailscaleConnecting.set(false);
                if (isFinishing() || isDestroyed()) return;
                if (result != null) {
                    updateComputer(result);
                    if (result.pairState == PairState.PAIRED) {
                        doAppList(result, false, false);
                    } else {
                        doPair(result);
                    }
                } else {
                    Toast.makeText(PcView.this,
                            getString(R.string.sl_et_peer_connect_failed, peer.displayName()),
                            Toast.LENGTH_LONG).show();
                }
            });
        }, "EasyTierOfflineConnect").start();
    }

    private void connectHostViaEasyTier(final ComputerDetails computer,
                                        final OnTailscaleHostReady onReady) {
        if (managerBinder == null || computer == null) {
            return;
        }
        if (!tailscaleConnecting.compareAndSet(false, true)) {
            return;
        }
        final EasyTierManager manager = EasyTierManager.getInstance(this);
        int toastRes = (manager.isNeedsRecovery() || easyTierState.isStartingOrReconnecting())
                ? R.string.sl_ts_reconnecting_host
                : R.string.sl_ts_peer_connecting;
        Toast.makeText(this, getString(toastRes, computer.name), Toast.LENGTH_SHORT).show();

        new Thread(() -> {
            ComputerDetails connected = null;
            try {
                EasyTierManager.EnsuredRoute ensured = manager.ensureRouteForHostBlocking(computer);
                connected = managerBinder.connectViaLoopbackProxy(ensured.basePort);
                if (connected == null && manager.recoverIfNeededBlocking(true)) {
                    NetworkRouter router = NetworkRouter.getInstance(PcView.this);
                    if (router.selectTarget(computer.uuid, EasyTierProvider.PROVIDER_ID,
                            ensured.peer.ip, ensured.basePort)) {
                        connected = managerBinder.connectViaLoopbackProxy(ensured.basePort);
                    }
                }
                if (connected != null && connected.uuid != null) {
                    manager.bindHostUuid(connected.uuid, ensured.peer);
                    manager.setActiveTargetUuid(connected.uuid, ensured.peer.ip);
                    TailscaleManager.getInstance(PcView.this).clearHostRoute(connected.uuid);
                    MeshRoute route = ensured.peer.isRelay() ? MeshRoute.MESH_RELAY : MeshRoute.MESH_DIRECT;
                    NetworkRouter.getInstance(PcView.this).setHostRoute(
                            connected.uuid, route, EasyTierProvider.PROVIDER_ID, ensured.peer.relay);
                }
            } catch (Exception e) {
                LimeLog.warning("EasyTier seamless connect failed for " + computer.name + ": " + e.getMessage());
                connected = null;
            }

            final ComputerDetails result = connected;
            runOnUiThread(() -> {
                tailscaleConnecting.set(false);
                if (isFinishing() || isDestroyed()) {
                    return;
                }
                if (result != null) {
                    updateComputer(result);
                    if (onReady != null) {
                        onReady.onReady(result);
                    } else if (result.pairState == PairState.PAIRED) {
                        doAppList(result, false, false);
                    } else {
                        doPair(result);
                    }
                } else {
                    if (computer.uuid != null && managerBinder != null) {
                        NetworkRouter.getInstance(PcView.this)
                                .clearHostRouteForProvider(computer.uuid, EasyTierProvider.PROVIDER_ID);
                        managerBinder.invalidateStateForComputer(computer.uuid);
                    }
                    Toast.makeText(PcView.this,
                            getString(R.string.sl_et_peer_connect_failed, computer.name),
                            Toast.LENGTH_LONG).show();
                }
            });
        }, "EasyTierSeamlessConnect").start();
    }

    private void showHostActions(final ComputerDetails computer) {
        TailscaleManager ts = TailscaleManager.getInstance(this);
        EasyTierManager et = EasyTierManager.getInstance(this);
        if (computer.state != ComputerDetails.State.ONLINE) {
            showOfflineHostDialog(computer);
            return;
        }
        if (needsEasyTierMount(computer, et)) {
            connectHostViaEasyTier(computer, this::showHostActions);
            return;
        }
        if (needsTailscaleMount(computer, ts)) {
            connectHostViaTailscale(computer, this::showHostActions);
            return;
        }
        if (computer.pairState == PairState.PAIRED && computer.serverCert != null) {
            FileTransferManager ft = FileTransferClient.managerForHost(this, computer);
            if (ft != null && !ft.isCapabilitiesProbed()) {
                ft.refreshCapabilities(() -> runOnUiThread(() -> {
                    if (!isFinishing()) presentHostActions(computer);
                }));
                return;
            }
            if (ft != null && ft.getCapabilityError() != null) {
                ft.refreshCapabilities(null);
            }
        }
        presentHostActions(computer);
    }

    private void presentHostActions(final ComputerDetails computer) {
        if (computer.state != ComputerDetails.State.ONLINE) {
            showOfflineHostDialog(computer);
            return;
        }
        List<String> labels = new ArrayList<>();
        List<Runnable> actions = new ArrayList<>();

        if (computer.pairState != PairState.PAIRED) {
            labels.add(getString(R.string.pcview_menu_pair_pc));
            actions.add(() -> doPair(computer));
        } else {
            if (computer.runningGameId != 0) {
                labels.add(getString(R.string.applist_menu_resume));
                actions.add(() -> {
                    if (managerBinder != null) {
                        ServerHelper.doStart(PcView.this, new NvApp("app", computer.runningGameId, false), computer, managerBinder);
                    }
                });
                labels.add(getString(R.string.applist_menu_quit));
                actions.add(() -> {
                    if (managerBinder != null) {
                        UiHelper.displayQuitConfirmationDialog(PcView.this,
                                () -> ServerHelper.doQuit(PcView.this, computer, new NvApp("app", 0, false), managerBinder, null),
                                null);
                    }
                });
            }
            FileTransferManager ft = FileTransferClient.managerForHost(this, computer);
            if (ft != null && ft.getCapabilities() != null) {
                labels.add(getString(R.string.sl_ft_title));
                actions.add(() -> {
                    Intent i = new Intent(PcView.this, FileTransferActivity.class);
                    i.putExtra(FileTransferActivity.EXTRA_HOST_UUID, computer.uuid);
                    i.putExtra(FileTransferActivity.EXTRA_HOST_NAME, computer.name);
                    startActivity(i);
                });
            }
            labels.add(getString(R.string.pcview_menu_app_list));
            actions.add(() -> doAppList(computer, false, true));
            labels.add(getString(R.string.pcview_menu_unpair_pc));
            actions.add(() -> doUnpair(computer));
        }

        labels.add(getString(R.string.sl_remove_device));
        actions.add(() -> {
            if (ActivityManager.isUserAMonkey()) return;
            UiHelper.displayDeletePcConfirmationDialog(PcView.this, computer, () -> {
                if (managerBinder != null) {
                    removeComputer(computer);
                }
            }, null);
        });

        new AlertDialog.Builder(this)
                .setTitle(computer.name + " · " + getString(R.string.sl_online))
                .setItems(labels.toArray(new String[0]), (d, which) -> actions.get(which).run())
                .setNegativeButton(R.string.sl_cancel, null)
                .show();
    }

    private void doPair(final ComputerDetails computer) {
        if (computer.state == ComputerDetails.State.OFFLINE || computer.activeAddress == null) {
            Toast.makeText(PcView.this, getResources().getString(R.string.pair_pc_offline), Toast.LENGTH_SHORT).show();
            return;
        }
        if (managerBinder == null) {
            Toast.makeText(PcView.this, getResources().getString(R.string.error_manager_not_running), Toast.LENGTH_LONG).show();
            return;
        }

        Toast.makeText(PcView.this, getResources().getString(R.string.pairing), Toast.LENGTH_SHORT).show();
        new Thread(() -> {
            NvHTTP httpConn;
            String message;
            boolean success = false;
            try {
                stopComputerUpdates(true);

                httpConn = new NvHTTP(PcView.this, ServerHelper.getCurrentAddressFromComputer(computer),
                        computer.httpsPort, managerBinder.getUniqueId(), computer.serverCert,
                        PlatformBinding.getCryptoProvider(PcView.this));
                if (httpConn.getPairState() == PairState.PAIRED) {
                    message = null;
                    success = true;
                } else {
                    final String pinStr = PairingManager.generatePinString();
                    Dialog.displayDialog(PcView.this, getResources().getString(R.string.pair_pairing_title),
                            getResources().getString(R.string.pair_pairing_msg) + " " + pinStr + "\n\n" +
                                    getResources().getString(R.string.pair_pairing_help), false);

                    PairingManager pm = httpConn.getPairingManager();
                    PairState pairState = pm.pair(httpConn.getServerInfo(true), pinStr);
                    if (pairState == PairState.PIN_WRONG) {
                        message = getResources().getString(R.string.pair_incorrect_pin);
                    } else if (pairState == PairState.FAILED) {
                        message = computer.runningGameId != 0
                                ? getResources().getString(R.string.pair_pc_ingame)
                                : getResources().getString(R.string.pair_fail);
                    } else if (pairState == PairState.ALREADY_IN_PROGRESS) {
                        message = getResources().getString(R.string.pair_already_in_progress);
                    } else if (pairState == PairState.PAIRED) {
                        message = null;
                        success = true;
                        managerBinder.getComputer(computer.uuid).serverCert = pm.getPairedCert();
                        managerBinder.invalidateStateForComputer(computer.uuid);
                    } else {
                        message = null;
                    }
                }
            } catch (UnknownHostException e) {
                message = getResources().getString(R.string.error_unknown_host);
            } catch (FileNotFoundException e) {
                message = getResources().getString(R.string.error_404);
            } catch (XmlPullParserException | IOException e) {
                e.printStackTrace();
                message = e.getMessage();
            }

            Dialog.closeDialogs();

            final String toastMessage = message;
            final boolean toastSuccess = success;
            runOnUiThread(() -> {
                if (toastMessage != null) {
                    Toast.makeText(PcView.this, toastMessage, Toast.LENGTH_LONG).show();
                }
                if (toastSuccess) {
                    doAppList(computer, true, false);
                } else {
                    startComputerUpdates();
                }
            });
        }).start();
    }

    private void doWakeOnLan(final ComputerDetails computer) {
        if (computer.state == ComputerDetails.State.ONLINE) {
            Toast.makeText(PcView.this, getResources().getString(R.string.wol_pc_online), Toast.LENGTH_SHORT).show();
            return;
        }
        if (computer.macAddress == null) {
            Toast.makeText(PcView.this, getResources().getString(R.string.wol_no_mac), Toast.LENGTH_SHORT).show();
            return;
        }
        new Thread(() -> {
            String message;
            try {
                WakeOnLanSender.sendWolPacket(computer);
                message = getResources().getString(R.string.wol_waking_msg);
            } catch (IOException e) {
                message = getResources().getString(R.string.wol_fail);
            }
            final String toastMessage = message;
            runOnUiThread(() -> Toast.makeText(PcView.this, toastMessage, Toast.LENGTH_LONG).show());
        }).start();
    }

    private void doUnpair(final ComputerDetails computer) {
        if (computer.state == ComputerDetails.State.OFFLINE || computer.activeAddress == null) {
            Toast.makeText(PcView.this, getResources().getString(R.string.error_pc_offline), Toast.LENGTH_SHORT).show();
            return;
        }
        if (managerBinder == null) {
            Toast.makeText(PcView.this, getResources().getString(R.string.error_manager_not_running), Toast.LENGTH_LONG).show();
            return;
        }
        Toast.makeText(PcView.this, getResources().getString(R.string.unpairing), Toast.LENGTH_SHORT).show();
        new Thread(() -> {
            String message;
            try {
                NvHTTP httpConn = new NvHTTP(PcView.this, ServerHelper.getCurrentAddressFromComputer(computer),
                        computer.httpsPort, managerBinder.getUniqueId(), computer.serverCert,
                        PlatformBinding.getCryptoProvider(PcView.this));
                if (httpConn.getPairState() == PairState.PAIRED) {
                    httpConn.unpair();
                    message = httpConn.getPairState() == PairState.NOT_PAIRED
                            ? getResources().getString(R.string.unpair_success)
                            : getResources().getString(R.string.unpair_fail);
                } else {
                    message = getResources().getString(R.string.unpair_error);
                }
            } catch (UnknownHostException e) {
                message = getResources().getString(R.string.error_unknown_host);
            } catch (FileNotFoundException e) {
                message = getResources().getString(R.string.error_404);
            } catch (XmlPullParserException | IOException e) {
                message = e.getMessage();
            }
            final String toastMessage = message;
            runOnUiThread(() -> Toast.makeText(PcView.this, toastMessage, Toast.LENGTH_LONG).show());
        }).start();
    }

    private void doAppList(ComputerDetails computer, boolean newlyPaired, boolean showHiddenGames) {
        if (managerBinder == null) {
            Toast.makeText(PcView.this, getResources().getString(R.string.error_manager_not_running), Toast.LENGTH_LONG).show();
            return;
        }
        Intent i = new Intent(this, AppView.class);
        i.putExtra(AppView.NAME_EXTRA, computer.name);
        i.putExtra(AppView.UUID_EXTRA, computer.uuid);
        i.putExtra(AppView.NEW_PAIR_EXTRA, newlyPaired);
        i.putExtra(AppView.SHOW_HIDDEN_APPS_EXTRA, showHiddenGames);
        startActivity(i);
    }

    private void removeComputer(ComputerDetails details) {
        managerBinder.removeComputer(details);
        new DiskAssetLoader(this).deleteAssetsForComputer(details.uuid);
        DeviceBrowserPrefs.clearForHost(this, details.uuid);
        getSharedPreferences(AppView.HIDDEN_APPS_PREF_FILENAME, MODE_PRIVATE)
                .edit()
                .remove(details.uuid)
                .apply();
        shortcutHelper.disableComputerShortcut(details, getResources().getString(R.string.scut_deleted_pc));
        computersByUuid.remove(details.uuid);
        desktopCoverCache.remove(details.uuid);
        lastSignature = null;
        renderDeviceList();
    }

    private int dp(float v) {
        return SideLanternTheme.dp(this, v);
    }

    public static class ComputerObject {
        public ComputerDetails details;

        public ComputerObject(ComputerDetails details) {
            if (details == null) {
                throw new IllegalArgumentException("details must not be null");
            }
            this.details = details;
        }

        @Override
        public String toString() {
            return details.name;
        }
    }
}
