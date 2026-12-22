package com.limelight;


import com.limelight.binding.PlatformBinding;
import com.limelight.binding.audio.AndroidAudioRenderer;
import com.limelight.binding.input.ControllerHandler;
import com.limelight.binding.input.KeyboardShortcut;
import com.limelight.binding.input.KeyboardShortcutStore;
import com.limelight.binding.input.KeyboardTranslator;
import com.limelight.binding.input.StreamGestureGuard;
import com.limelight.binding.input.StreamTouchGestureStateMachine;
import com.limelight.binding.input.capture.InputCaptureManager;
import com.limelight.binding.input.capture.InputCaptureProvider;
import com.limelight.binding.input.touch.AbsoluteTouchContext;
import com.limelight.binding.input.touch.RelativeTouchContext;
import com.limelight.binding.input.driver.UsbDriverService;
import com.limelight.binding.input.evdev.EvdevListener;
import com.limelight.binding.input.touch.TouchContext;
import com.limelight.binding.input.virtual_controller.VirtualController;
import com.limelight.binding.video.CrashListener;
import com.limelight.binding.video.MediaCodecDecoderRenderer;
import com.limelight.binding.video.MediaCodecHelper;
import com.limelight.binding.video.PerfOverlayListener;
import com.limelight.easytier.EasyTierManager;
import com.limelight.network.MeshProvider;
import com.limelight.network.MeshRoute;
import com.limelight.network.NetworkRouter;
import com.limelight.nvstream.ClipboardSyncManager;
import com.limelight.nvstream.ManualVideoController;
import com.limelight.nvstream.NvConnection;
import com.limelight.nvstream.NvConnectionListener;
import com.limelight.nvstream.StreamBackgroundStateMachine;
import com.limelight.nvstream.StreamConfiguration;
import com.limelight.nvstream.Utf8TextSender;
import com.limelight.nvstream.http.ComputerDetails;
import com.limelight.nvstream.http.ManualVideoSettings;
import com.limelight.nvstream.http.NvApp;
import com.limelight.nvstream.http.NvHTTP;
import com.limelight.nvstream.http.StreamModesResponse;
import com.limelight.nvstream.input.ControllerPacket;
import com.limelight.nvstream.input.KeyboardPacket;
import com.limelight.nvstream.input.MouseButtonPacket;
import com.limelight.nvstream.jni.MoonBridge;
import com.limelight.nvstream.mic.MicForwarder;
import com.limelight.nvstream.mic.MicProtocol.MicMode;
import com.limelight.nvstream.mic.MicStateMachine;
import com.limelight.preferences.AppLanguageManager;
import com.limelight.preferences.GlPreferences;
import com.limelight.preferences.PreferenceConfiguration;
import com.limelight.tailscale.TailscaleFastP2pHelper;
import com.limelight.tailscale.TailscaleManager;
import com.limelight.ui.ComposeInputBar;
import com.limelight.ui.GameGestures;
import com.limelight.ui.ImeProxyView;
import com.limelight.ui.KeyboardInputModePrefs;
import com.limelight.ui.KeyboardShortcutBar;
import com.limelight.ui.MicStatusBadgeView;
import com.limelight.ui.SideLanternTheme;
import com.limelight.ui.StreamSettingsButton;
import com.limelight.ui.StreamSidebarOverlay;
import com.limelight.ui.StreamView;
import com.limelight.ui.TvFocusHelper;
import com.limelight.ui.VirtualControllerEditorOverlay;
import com.limelight.utils.Dialog;
import com.limelight.utils.NetHelper;
import com.limelight.utils.ServerHelper;
import com.limelight.utils.ShortcutHelper;
import com.limelight.utils.SpinnerDialog;
import com.limelight.utils.StreamOrientationHelper;
import com.limelight.utils.UiHelper;

import android.Manifest;
import android.annotation.SuppressLint;
import android.annotation.TargetApi;
import android.app.Activity;
import android.app.PictureInPictureParams;
import android.app.Service;
import android.content.ClipboardManager;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.ServiceConnection;
import android.content.SharedPreferences;
import android.content.pm.ActivityInfo;
import android.content.pm.PackageManager;
import android.content.res.Configuration;
import android.graphics.Color;
import android.graphics.Point;
import android.graphics.Rect;
import android.hardware.input.InputManager;
import android.media.AudioManager;
import android.net.ConnectivityManager;
import android.net.wifi.WifiManager;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.SystemClock;
import android.util.Rational;
import android.view.Display;
import android.view.Gravity;
import android.view.InputDevice;
import android.view.KeyCharacterMap;
import android.view.KeyEvent;
import android.view.MotionEvent;
import android.view.ScaleGestureDetector;
import android.view.Surface;
import android.view.SurfaceHolder;
import android.view.View;
import android.view.View.OnGenericMotionListener;
import android.view.View.OnSystemUiVisibilityChangeListener;
import android.view.View.OnTouchListener;
import android.view.ViewConfiguration;
import android.view.ViewGroup;
import android.view.ViewTreeObserver;
import android.view.Window;
import android.view.WindowInsets;
import android.view.WindowManager;
import android.widget.Button;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.view.inputmethod.InputMethodManager;
import android.widget.TextView;
import android.widget.Toast;

import java.io.ByteArrayInputStream;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.security.cert.CertificateException;
import java.security.cert.CertificateFactory;
import java.security.cert.X509Certificate;
import java.util.HashSet;
import java.util.Locale;
import java.util.Objects;
import java.util.Set;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;


public class Game extends Activity implements SurfaceHolder.Callback,
        OnGenericMotionListener, OnTouchListener, NvConnectionListener, EvdevListener,
        OnSystemUiVisibilityChangeListener, GameGestures, StreamView.InputCallbacks,
        PerfOverlayListener, UsbDriverService.UsbDriverStateListener, View.OnKeyListener {
    private int lastButtonState = 0;

    // Only 2 touches are supported
    private final TouchContext[] touchContextMap = new TouchContext[2];

    private static final int REFERENCE_HORIZ_RES = 1280;
    private static final int REFERENCE_VERT_RES = 720;

    private static final int STYLUS_DOWN_DEAD_ZONE_DELAY = 100;
    private static final int STYLUS_DOWN_DEAD_ZONE_RADIUS = 20;

    private static final int STYLUS_UP_DEAD_ZONE_DELAY = 150;
    private static final int STYLUS_UP_DEAD_ZONE_RADIUS = 50;

    private static final int THREE_FINGER_TAP_THRESHOLD = 300;

    private ControllerHandler controllerHandler;
    private KeyboardTranslator keyboardTranslator;
    private VirtualController virtualController;

    private PreferenceConfiguration prefConfig;
    private SharedPreferences tombstonePrefs;

    private volatile NvConnection conn;
    private SpinnerDialog spinner;
    private boolean displayedFailureDialog = false;
    private boolean connecting = false;
    private boolean connected = false;
    private boolean autoEnterPip = false;
    private boolean surfaceCreated = false;
    private boolean attemptedConnection = false;
    private int suppressPipRefCount = 0;
    private String pcName;
    private String appName;
    private NvApp app;
    private float desiredRefreshRate;

    private InputCaptureProvider inputCaptureProvider;
    private int modifierFlags = 0;
    private boolean grabbedInput = true;
    private boolean cursorVisible = false;
    private boolean waitingForAllModifiersUp = false;
    private int specialKeyCode = KeyEvent.KEYCODE_UNKNOWN;
    private StreamView streamView;
    private long lastAbsTouchUpTime = 0;
    private long lastAbsTouchDownTime = 0;
    private float lastAbsTouchUpX, lastAbsTouchUpY;
    private float lastAbsTouchDownX, lastAbsTouchDownY;

    private boolean isHidingOverlays;
    private TextView notificationOverlayView;
    private int requestedNotificationOverlayVisibility = View.GONE;
    private TextView performanceOverlayView;

    private MediaCodecDecoderRenderer decoderRenderer;
    private AndroidAudioRenderer audioRenderer;
    private boolean reportedCrash;

    private WifiManager.WifiLock highPerfWifiLock;
    private WifiManager.WifiLock lowLatencyWifiLock;

    private boolean connectedToUsbDriverService = false;
    private ServiceConnection usbDriverServiceConnection = new ServiceConnection() {
        @Override
        public void onServiceConnected(ComponentName componentName, IBinder iBinder) {
            UsbDriverService.UsbDriverBinder binder = (UsbDriverService.UsbDriverBinder) iBinder;
            binder.setListener(controllerHandler);
            binder.setStateListener(Game.this);
            binder.start();
            connectedToUsbDriverService = true;
        }

        @Override
        public void onServiceDisconnected(ComponentName componentName) {
            connectedToUsbDriverService = false;
        }
    };

    public static final String EXTRA_HOST = "Host";
    public static final String EXTRA_PORT = "Port";
    public static final String EXTRA_HTTPS_PORT = "HttpsPort";
    public static final String EXTRA_APP_NAME = "AppName";
    public static final String EXTRA_APP_ID = "AppId";
    public static final String EXTRA_UNIQUEID = "UniqueId";
    public static final String EXTRA_PC_UUID = "UUID";
    public static final String EXTRA_PC_NAME = "PcName";
    public static final String EXTRA_APP_HDR = "HDR";
    public static final String EXTRA_SERVER_CERT = "ServerCert";
    public static final String EXTRA_SIDELANTERN_MODE = "SideLanternMode";
    public static final String EXTRA_RESUME_ANY_SESSION = "ResumeAnySession";
    public static final String EXTRA_HOST_PLATFORM = "HostPlatform";
    public static final String EXTRA_IS_REMOTE_ROUTE = "IsRemoteRoute";

    // SideLantern connection metadata & live controls
    private String hostAddress;
    private int hostPort;
    private int hostHttpsPort = 0;
    private String hostUniqueId;
    private String hostPlatform;
    private String hostPcUuid;
    private String hostSideLanternMode = StreamModesResponse.MODE_PRIMARY;
    private boolean hostResumeAnySession = false;
    private String remoteTargetIp = "";
    private boolean isRemoteRoute = false;
    private X509Certificate hostServerCert;
    private boolean willStreamHdr = false;
    private String glRendererName;
    private float cachedDisplayRefreshRate = 60f;
    private int cachedChosenFrameRate = 60;
    private int cachedSupportedVideoFormats = MoonBridge.VIDEO_FORMAT_H264;
    private int cachedGamepadMask = 0;
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private ManualVideoController manualVideoController;
    private ExecutorService manualVideoExecutor;
    private ClipboardSyncManager clipboardSyncManager;
    private ClipboardManager androidClipboardManager;
    private ClipboardManager.OnPrimaryClipChangedListener primaryClipChangedListener;
    private boolean clipboardSyncPendingStart = false;
    private boolean applyingRemoteClipboard = false;
    private String savedLocalClipboardHash = null;
    private final Runnable clipboardSyncDeferredStartRunnable = () -> {
        if (clipboardSyncPendingStart && connected && clipboardSyncManager != null) {
            clipboardSyncPendingStart = false;
            startClipboardSyncManagerWithBaseline();
        }
    };

    private static final int REQUEST_RECORD_AUDIO_PERMISSION = 1001;
    private MicForwarder micForwarder;
    private MicStatusBadgeView micStatusBadge;
    private boolean isForegroundResumed = false;

    // Two-tier background continuity & serialized auto-resume state
    private final StreamBackgroundStateMachine backgroundStateMachine = new StreamBackgroundStateMachine();
    private SurfaceHolder activeSurfaceHolder = null;
    private boolean pendingGraceMediaResume = false;
    private boolean pendingAutoResumeLaunch = false;
    private boolean restoreInputGrabOnGraceResume = false;
    private String pendingResumeErrorMessage = null;
    private volatile int connectionGeneration = 0;
    private final Runnable graceTimeoutRunnable = this::onBackgroundGraceTimeout;
    private FrameLayout resumeOverlayContainer;
    private ProgressBar resumeOverlayProgress;
    private TextView resumeOverlayStatusText;
    private Button resumeOverlayRetryButton;
    private Button resumeOverlayExitButton;
    private final AtomicBoolean connectionLaunchCancelled = new AtomicBoolean(false);
    private final AtomicBoolean quittingAppAndExiting = new AtomicBoolean(false);
    private final TailscaleFastP2pHelper.RelayBitrateSession relayBitrateSession =
            new TailscaleFastP2pHelper.RelayBitrateSession();
    private boolean networkRouteListenerRegistered = false;
    private final Runnable directUpgradeDebounceRunnable = this::onDirectUpgradeDebounceFired;
    private final NetworkRouter.Listener networkRouteListener =
            hostUuid -> mainHandler.post(() -> onNetworkRouteChanged(hostUuid));

    // SideLantern in-stream UI overlays
    private FrameLayout rootOverlayContainer;
    private StreamSettingsButton settingsButton;
    private StreamSidebarOverlay sidebarOverlay;
    private VirtualControllerEditorOverlay gamepadLayoutEditorOverlay;
    private KeyboardShortcutStore shortcutStore;
    private LinearLayout keyboardDockContainer;
    private ComposeInputBar composeInputBar;
    private KeyboardShortcutBar keyboardShortcutBar;
    private ImeProxyView imeProxyView;
    private Utf8TextSender utf8TextSender;
    private boolean composeModeEnabled = KeyboardInputModePrefs.DEFAULT_COMPOSE_MODE;
    private boolean softKeyboardVisible = false;
    private boolean isTelevision = false;
    private int swallowedBackOrMenuKeyCode = KeyEvent.KEYCODE_UNKNOWN;
    private int swallowedBackOrMenuDeviceId = Integer.MIN_VALUE;
    private int currentImeHeight = 0;
    private int lockedBarModifiers = 0;

    // SideLantern live touch mode switching, orientation override & touchscreen pinch-zoom/pan
    private int manualOrientationOverride = ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED;
    private boolean orientationRestoredForExit = false;
    private boolean waitForAllFingersUp = false;
    private int activeFingerCount = 0;
    private final Set<Integer> activeNativeTouchPointers = new HashSet<>();
    private final StreamTouchGestureStateMachine touchGestureStateMachine = new StreamTouchGestureStateMachine();
    private final float[] twoFingerPanDelta = new float[2];
    private boolean nativeTouchFallbackToAbsolute = false;
    private ScaleGestureDetector scaleGestureDetector;
    private float pinchTouchSlopPx = 16f;
    private float streamZoomScale = 1.0f;
    private float streamPanX = 0f;
    private float streamPanY = 0f;

    @Override
    protected void attachBaseContext(Context newBase) {
        super.attachBaseContext(AppLanguageManager.wrapContext(newBase));
    }

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        UiHelper.setLocale(this);
        isTelevision = UiHelper.isTelevision(this);

        // We don't want a title bar
        requestWindowFeature(Window.FEATURE_NO_TITLE);

        // Full-screen
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_FULLSCREEN);

        // If we're going to use immersive mode, we want to have
        // the entire screen
        getWindow().getDecorView().setSystemUiVisibility(
                View.SYSTEM_UI_FLAG_LAYOUT_STABLE |
                        View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION |
                        View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN);

        getWindow().addFlags(WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN);

        // Listen for UI visibility events
        getWindow().getDecorView().setOnSystemUiVisibilityChangeListener(this);

        // Change volume button behavior
        setVolumeControlStream(AudioManager.STREAM_MUSIC);

        // Inflate the content
        setContentView(R.layout.activity_game);

        // Start the spinner
        spinner = SpinnerDialog.displayDialog(this, getResources().getString(R.string.conn_establishing_title),
                getResources().getString(R.string.conn_establishing_msg), true);

        // Read the stream preferences
        prefConfig = PreferenceConfiguration.readPreferences(this);
        tombstonePrefs = Game.this.getSharedPreferences("DecoderTombstone", 0);

        // Enter landscape unless we're on a square screen
        setPreferredOrientationForCurrentDisplay();

        if (prefConfig.stretchVideo || shouldIgnoreInsetsForResolution(prefConfig.width, prefConfig.height)) {
            // Allow the activity to layout under notches if the fill-screen option
            // was turned on by the user or it's a full-screen native resolution
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                getWindow().getAttributes().layoutInDisplayCutoutMode =
                        WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS;
            }
            else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                getWindow().getAttributes().layoutInDisplayCutoutMode =
                        WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES;
            }
        }

        // Listen for non-touch events on the game surface
        streamView = findViewById(R.id.surfaceView);
        streamView.setOnGenericMotionListener(this);
        streamView.setOnKeyListener(this);
        streamView.setInputCallbacks(this);

        // Listen for touch events on the background touch view to enable trackpad mode
        // to work on areas outside of the StreamView itself. We use a separate View
        // for this rather than just handling it at the Activity level, because that
        // allows proper touch splitting, which the OSC relies upon.
        View backgroundTouchView = findViewById(R.id.backgroundTouchView);
        backgroundTouchView.setOnTouchListener(this);

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            // Request unbuffered input event dispatching for all input classes we handle here.
            // Without this, input events are buffered to be delivered in lock-step with VBlank,
            // artificially increasing input latency while streaming.
            streamView.requestUnbufferedDispatch(
                    InputDevice.SOURCE_CLASS_BUTTON | // Keyboards
                    InputDevice.SOURCE_CLASS_JOYSTICK | // Gamepads
                    InputDevice.SOURCE_CLASS_POINTER | // Touchscreens and mice (w/o pointer capture)
                    InputDevice.SOURCE_CLASS_POSITION | // Touchpads
                    InputDevice.SOURCE_CLASS_TRACKBALL // Mice (pointer capture)
            );
            backgroundTouchView.requestUnbufferedDispatch(
                    InputDevice.SOURCE_CLASS_BUTTON | // Keyboards
                    InputDevice.SOURCE_CLASS_JOYSTICK | // Gamepads
                    InputDevice.SOURCE_CLASS_POINTER | // Touchscreens and mice (w/o pointer capture)
                    InputDevice.SOURCE_CLASS_POSITION | // Touchpads
                    InputDevice.SOURCE_CLASS_TRACKBALL // Mice (pointer capture)
            );
        }

        notificationOverlayView = findViewById(R.id.notificationOverlay);

        performanceOverlayView = findViewById(R.id.performanceOverlay);
        if (performanceOverlayView != null) {
            performanceOverlayView.setOnClickListener(v -> {
                ViewGroup.LayoutParams rawLp = v.getLayoutParams();
                if (rawLp instanceof FrameLayout.LayoutParams) {
                    FrameLayout.LayoutParams lp = (FrameLayout.LayoutParams) rawLp;
                    boolean currentlyRight = (lp.gravity & Gravity.END) == Gravity.END || (lp.gravity & Gravity.RIGHT) == Gravity.RIGHT;
                    int marginPx = Math.round(10f * getResources().getDisplayMetrics().density);
                    if (currentlyRight) {
                        lp.gravity = Gravity.TOP | Gravity.START;
                        lp.setMarginStart(marginPx);
                        lp.setMarginEnd(0);
                        lp.leftMargin = marginPx;
                        lp.rightMargin = 0;
                        performanceOverlayView.setGravity(Gravity.START);
                    } else {
                        lp.gravity = Gravity.TOP | Gravity.END;
                        lp.setMarginStart(0);
                        lp.setMarginEnd(marginPx);
                        lp.leftMargin = 0;
                        lp.rightMargin = marginPx;
                        performanceOverlayView.setGravity(Gravity.END);
                    }
                    v.setLayoutParams(lp);
                }
            });
        }

        inputCaptureProvider = InputCaptureManager.getInputCaptureProvider(this, this);

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            streamView.setOnCapturedPointerListener(new View.OnCapturedPointerListener() {
                @Override
                public boolean onCapturedPointer(View view, MotionEvent motionEvent) {
                    return handleMotionEvent(view, motionEvent);
                }
            });
        }

        // Warn the user if they're on a metered connection
        ConnectivityManager connMgr = (ConnectivityManager) getSystemService(Context.CONNECTIVITY_SERVICE);
        if (connMgr.isActiveNetworkMetered()) {
            displayTransientMessage(getResources().getString(R.string.conn_metered));
        }

        // Make sure Wi-Fi is fully powered up
        WifiManager wifiMgr = (WifiManager) getApplicationContext().getSystemService(Context.WIFI_SERVICE);
        try {
            highPerfWifiLock = wifiMgr.createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "Moonlight High Perf Lock");
            highPerfWifiLock.setReferenceCounted(false);
            highPerfWifiLock.acquire();

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                lowLatencyWifiLock = wifiMgr.createWifiLock(WifiManager.WIFI_MODE_FULL_LOW_LATENCY, "Moonlight Low Latency Lock");
                lowLatencyWifiLock.setReferenceCounted(false);
                lowLatencyWifiLock.acquire();
            }
        } catch (SecurityException e) {
            // Some Samsung Galaxy S10+/S10e devices throw a SecurityException from
            // WifiLock.acquire() even though we have android.permission.WAKE_LOCK in our manifest.
            e.printStackTrace();
        }

        if (!applyIntentTargetMetadata(Game.this.getIntent())) {
            finish();
            return;
        }

        // Initialize the MediaCodec helper before creating the decoder
        GlPreferences glPrefs = GlPreferences.readPreferences(this);
        glRendererName = glPrefs.glRenderer;
        MediaCodecHelper.initialize(this, glRendererName);

        // Check if the user has enabled HDR
        boolean requestedHdr = false;
        if (prefConfig.enableHdr) {
            // Start our HDR checklist
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                Display display = getWindowManager().getDefaultDisplay();
                Display.HdrCapabilities hdrCaps = display.getHdrCapabilities();

                // We must now ensure our display is compatible with HDR10
                if (hdrCaps != null) {
                    // getHdrCapabilities() returns null on Lenovo Lenovo Mirage Solo (vega), Android 8.0
                    for (int hdrType : hdrCaps.getSupportedHdrTypes()) {
                        if (hdrType == Display.HdrCapabilities.HDR_TYPE_HDR10) {
                            requestedHdr = true;
                            break;
                        }
                    }
                }

                if (!requestedHdr) {
                    // Nope, no HDR for us :(
                    Toast.makeText(this, "Display does not support HDR10", Toast.LENGTH_LONG).show();
                }
            }
            else {
                Toast.makeText(this, "HDR requires Android 7.0 or later", Toast.LENGTH_LONG).show();
            }
        }

        // Check if the user has enabled performance stats overlay
        if (prefConfig.enablePerfOverlay) {
            performanceOverlayView.setVisibility(View.VISIBLE);
        }

        willStreamHdr = requestedHdr;
        decoderRenderer = createDecoderRenderer(willStreamHdr);

        // Don't stream HDR if the decoder can't support it
        if (willStreamHdr && !decoderRenderer.isHevcMain10Hdr10Supported() && !decoderRenderer.isAv1Main10Supported()) {
            willStreamHdr = false;
            Toast.makeText(this, "Decoder does not support HDR10 profile", Toast.LENGTH_LONG).show();
        }

        // Display a message to the user if HEVC was forced on but we still didn't find a decoder
        if (prefConfig.videoFormat == PreferenceConfiguration.FormatOption.FORCE_HEVC && !decoderRenderer.isHevcSupported()) {
            Toast.makeText(this, "No HEVC decoder found", Toast.LENGTH_LONG).show();
        }

        // Display a message to the user if AV1 was forced on but we still didn't find a decoder
        if (prefConfig.videoFormat == PreferenceConfiguration.FormatOption.FORCE_AV1 && !decoderRenderer.isAv1Supported()) {
            Toast.makeText(this, "No AV1 decoder found", Toast.LENGTH_LONG).show();
        }

        // H.264 is always supported
        int supportedVideoFormats = MoonBridge.VIDEO_FORMAT_H264;
        if (decoderRenderer.isHevcSupported()) {
            supportedVideoFormats |= MoonBridge.VIDEO_FORMAT_H265;
            if (willStreamHdr && decoderRenderer.isHevcMain10Hdr10Supported()) {
                supportedVideoFormats |= MoonBridge.VIDEO_FORMAT_H265_MAIN10;
            }
        }
        if (decoderRenderer.isAv1Supported()) {
            supportedVideoFormats |= MoonBridge.VIDEO_FORMAT_AV1_MAIN8;
            if (willStreamHdr && decoderRenderer.isAv1Main10Supported()) {
                supportedVideoFormats |= MoonBridge.VIDEO_FORMAT_AV1_MAIN10;
            }
        }

        int gamepadMask = ControllerHandler.getAttachedControllerMask(this);
        if (!prefConfig.multiController) {
            // Always set gamepad 1 present for when multi-controller is
            // disabled for games that don't properly support detection
            // of gamepads removed and replugged at runtime.
            gamepadMask = 1;
        }
        if (prefConfig.onscreenController) {
            // If we're using OSC, always set at least gamepad 1.
            gamepadMask |= 1;
        }

        // Set to the optimal mode for streaming
        float displayRefreshRate = prepareDisplayForRendering();
        LimeLog.info("Display refresh rate: "+displayRefreshRate);

        // If the user requested frame pacing using a capped FPS, we will need to change our
        // desired FPS setting here in accordance with the active display refresh rate.
        int roundedRefreshRate = Math.round(displayRefreshRate);
        int chosenFrameRate = prefConfig.fps;
        if (prefConfig.framePacing == PreferenceConfiguration.FRAME_PACING_CAP_FPS) {
            if (prefConfig.fps >= roundedRefreshRate) {
                if (prefConfig.fps > roundedRefreshRate + 3) {
                    // Use frame drops when rendering above the screen frame rate
                    prefConfig.framePacing = PreferenceConfiguration.FRAME_PACING_BALANCED;
                    LimeLog.info("Using drop mode for FPS > Hz");
                } else if (roundedRefreshRate <= 49) {
                    // Let's avoid clearly bogus refresh rates and fall back to legacy rendering
                    prefConfig.framePacing = PreferenceConfiguration.FRAME_PACING_BALANCED;
                    LimeLog.info("Bogus refresh rate: " + roundedRefreshRate);
                }
                else {
                    chosenFrameRate = roundedRefreshRate - 1;
                    LimeLog.info("Adjusting FPS target for screen to " + chosenFrameRate);
                }
            }
        }

        cachedSupportedVideoFormats = supportedVideoFormats;
        cachedGamepadMask = gamepadMask;
        cachedDisplayRefreshRate = displayRefreshRate;
        cachedChosenFrameRate = chosenFrameRate;

        relayBitrateSession.initSessionBitrate(NetHelper.selectBitrateKbps(
                isRemoteRoute, prefConfig.bitrate, prefConfig.remoteBitrate));
        int activeBitrateKbps = getActiveBitrateKbps();
        LimeLog.info("Starting stream route=" + (isRemoteRoute ? "remote" : "lan")
                + " bitrate=" + activeBitrateKbps + " kbps");

        StreamConfiguration config = buildStreamConfiguration(activeBitrateKbps);

        // Initialize the connection
        conn = createNvConnection(config);
        controllerHandler = new ControllerHandler(this, conn, this, prefConfig);
        keyboardTranslator = new KeyboardTranslator();

        InputManager inputManager = (InputManager) getSystemService(Context.INPUT_SERVICE);
        inputManager.registerInputDeviceListener(keyboardTranslator, null);

        // Initialize touch contexts
        rebuildTouchContexts();

        if (prefConfig.onscreenController && prefConfig.touchscreenTrackpad) {
            // create virtual onscreen controller (touchpad mode only)
            virtualController = new VirtualController(controllerHandler,
                    (FrameLayout)streamView.getParent(),
                    this);
            virtualController.refreshLayout();
            virtualController.show();
        }

        setupSideLanternOverlays();

        if (prefConfig.usbDriver) {
            // Start the USB driver
            bindService(new Intent(this, UsbDriverService.class),
                    usbDriverServiceConnection, Service.BIND_AUTO_CREATE);
        }

        if (!decoderRenderer.isAvcSupported()) {
            if (spinner != null) {
                spinner.dismiss();
                spinner = null;
            }

            // If we can't find an AVC decoder, we can't proceed
            Dialog.displayDialog(this, getResources().getString(R.string.conn_error_title),
                    "This device or ROM doesn't support hardware accelerated H.264 playback.", true);
            return;
        }

        // The connection will be started when the surface gets created
        streamView.getHolder().addCallback(this);
    }

    private void setPreferredOrientationForCurrentDisplay() {
        if (!StreamOrientationHelper.shouldApplyDefaultOrientation(
                manualOrientationOverride, orientationRestoredForExit || isFinishing())) {
            return;
        }
        // SideLantern allows both portrait and landscape orientations during streaming
        // without disconnecting when the user rotates the device.
        setRequestedOrientation(StreamOrientationHelper.defaultStreamOrientation());
    }

    private void restoreOrientationForExit() {
        manualOrientationOverride = ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED;
        if (!orientationRestoredForExit && !isDestroyed()) {
            orientationRestoredForExit = true;
            setRequestedOrientation(StreamOrientationHelper.exitRestoreOrientation());
        }
    }

    @Override
    public void finish() {
        restoreOrientationForExit();
        super.finish();
    }

    @Override
    public void onConfigurationChanged(Configuration newConfig) {
        super.onConfigurationChanged(newConfig);

        // Set requested orientation for possible new screen size unless manually overridden or exiting
        if (StreamOrientationHelper.shouldApplyDefaultOrientation(
                manualOrientationOverride, orientationRestoredForExit || isFinishing())) {
            setPreferredOrientationForCurrentDisplay();
        }

        resetLocalGestureState();
        resetStreamZoom();

        if (virtualController != null) {
            // Refresh layout of OSC for possible new screen size / orientation
            virtualController.refreshLayout();
            bringSideLanternOverlaysToFront();
        }
        if (gamepadLayoutEditorOverlay != null && gamepadLayoutEditorOverlay.isOpen()) {
            gamepadLayoutEditorOverlay.post(gamepadLayoutEditorOverlay::onHostBoundsChanged);
        }

        if (sidebarOverlay != null) {
            sidebarOverlay.post(sidebarOverlay::updatePanelWidth);
        }
        if (rootOverlayContainer != null) {
            rootOverlayContainer.post(this::updateSettingsButtonBounds);
        }

        // Hide on-screen overlays in PiP mode
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            if (isInPictureInPictureMode()) {
                isHidingOverlays = true;

                if (gamepadLayoutEditorOverlay != null && gamepadLayoutEditorOverlay.isOpen()) {
                    gamepadLayoutEditorOverlay.cancelAndClose();
                }
                if (virtualController != null) {
                    virtualController.hide();
                }
                if (settingsButton != null) {
                    settingsButton.setVisibility(View.GONE);
                }
                if (sidebarOverlay != null) {
                    sidebarOverlay.dismiss();
                }
                if (keyboardDockContainer != null) {
                    keyboardDockContainer.setVisibility(View.GONE);
                }

                performanceOverlayView.setVisibility(View.GONE);
                notificationOverlayView.setVisibility(View.GONE);
                if (micStatusBadge != null) {
                    micStatusBadge.setOverlaysHidden(true);
                }

                // Disable sensors while in PiP mode
                controllerHandler.disableSensors();

                // Update GameManager state to indicate we're in PiP (still gaming, but interruptible)
                UiHelper.notifyStreamEnteringPiP(this);
            }
            else {
                isHidingOverlays = false;

                // Restore overlays to previous state when leaving PiP

                if (virtualController != null && prefConfig.onscreenController && prefConfig.touchscreenTrackpad) {
                    virtualController.show();
                }
                if (settingsButton != null
                        && !isTelevision
                        && (gamepadLayoutEditorOverlay == null || !gamepadLayoutEditorOverlay.isOpen())) {
                    settingsButton.setVisibility(View.VISIBLE);
                }

                if (prefConfig.enablePerfOverlay) {
                    performanceOverlayView.setVisibility(View.VISIBLE);
                }

                notificationOverlayView.setVisibility(requestedNotificationOverlayVisibility);
                if (micStatusBadge != null) {
                    micStatusBadge.setOverlaysHidden(false);
                }

                // Enable sensors again after exiting PiP
                controllerHandler.enableSensors();

                // Update GameManager state to indicate we're out of PiP (gaming, non-interruptible)
                UiHelper.notifyStreamExitingPiP(this);
            }
        }
    }

    @TargetApi(Build.VERSION_CODES.O)
    private PictureInPictureParams getPictureInPictureParams(boolean autoEnter) {
        PictureInPictureParams.Builder builder =
                new PictureInPictureParams.Builder()
                        .setAspectRatio(new Rational(prefConfig.width, prefConfig.height))
                        .setSourceRectHint(new Rect(
                                streamView.getLeft(), streamView.getTop(),
                                streamView.getRight(), streamView.getBottom()));

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            builder.setAutoEnterEnabled(autoEnter);
            builder.setSeamlessResizeEnabled(true);
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            if (appName != null) {
                builder.setTitle(appName);
                if (pcName != null) {
                    builder.setSubtitle(pcName);
                }
            }
            else if (pcName != null) {
                builder.setTitle(pcName);
            }
        }

        return builder.build();
    }

    private void updatePipAutoEnter() {
        if (!prefConfig.enablePip) {
            return;
        }

        boolean autoEnter = connected && suppressPipRefCount == 0;

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            setPictureInPictureParams(getPictureInPictureParams(autoEnter));
        }
        else {
            autoEnterPip = autoEnter;
        }
    }

    public void setMetaKeyCaptureState(boolean enabled) {
        // Android has native keyboard capture support starting in API 36.1
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.BAKLAVA && Build.VERSION.SDK_INT_FULL >= Build.VERSION_CODES_FULL.BAKLAVA_1) {
            WindowManager.LayoutParams windowLayoutParams = getWindow().getAttributes();
            windowLayoutParams.setKeyboardCaptureEnabled(enabled);
            getWindow().setAttributes(windowLayoutParams);
        }
        else {
            // This uses custom APIs present on some Samsung devices to allow capture of
            // meta key events while streaming.
            try {
                Class<?> semWindowManager = Class.forName("com.samsung.android.view.SemWindowManager");
                Method getInstanceMethod = semWindowManager.getMethod("getInstance");
                Object manager = getInstanceMethod.invoke(null);

                if (manager != null) {
                    Class<?>[] parameterTypes = new Class<?>[2];
                    parameterTypes[0] = ComponentName.class;
                    parameterTypes[1] = boolean.class;
                    Method requestMetaKeyEventMethod = semWindowManager.getDeclaredMethod("requestMetaKeyEvent", parameterTypes);
                    requestMetaKeyEventMethod.invoke(manager, this.getComponentName(), enabled);
                }
                else {
                    LimeLog.warning("SemWindowManager.getInstance() returned null");
                }
            } catch (ClassNotFoundException ignored) {
            } catch (NoSuchMethodException e) {
                e.printStackTrace();
            } catch (InvocationTargetException e) {
                e.printStackTrace();
            } catch (IllegalAccessException e) {
                e.printStackTrace();
            }
        }
    }

    @Override
    public void onUserLeaveHint() {
        super.onUserLeaveHint();

        // PiP is only supported on Oreo and later, and we don't need to manually enter PiP on
        // Android S and later. On Android R, we will use onPictureInPictureRequested() instead.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            if (autoEnterPip) {
                try {
                    // This has thrown all sorts of weird exceptions on Samsung devices
                    // running Oreo. Just eat them and close gracefully on leave, rather
                    // than crashing.
                    enterPictureInPictureMode(getPictureInPictureParams(false));
                } catch (Exception e) {
                    e.printStackTrace();
                }
            }
        }
    }

    @Override
    @TargetApi(Build.VERSION_CODES.R)
    public boolean onPictureInPictureRequested() {
        // Enter PiP when requested unless we're on Android 12 which supports auto-enter.
        if (autoEnterPip && Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
            enterPictureInPictureMode(getPictureInPictureParams(false));
        }
        return true;
    }

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);

        // We can't guarantee the state of modifiers keys which may have
        // lifted while focus was not on us. Clear the modifier state.
        this.modifierFlags = 0;

        if (!hasFocus) {
            clearSwallowedBackOrMenuKey();
            cancelAllTouches();
            resetLocalGestureState();
            if (virtualController != null) {
                virtualController.resetActiveTouches();
            }
            releaseLockedModifiers();
        }

        // With Android native pointer capture, capture is lost when focus is lost,
        // so it must be requested again when focus is regained.
        inputCaptureProvider.onWindowFocusChanged(hasFocus);

        if (hasFocus && clipboardSyncManager != null) {
            if (clipboardSyncPendingStart) {
                clipboardSyncPendingStart = false;
                mainHandler.removeCallbacks(clipboardSyncDeferredStartRunnable);
                startClipboardSyncManagerWithBaseline();
            } else {
                clipboardSyncManager.onWindowFocusGained();
            }
        }
    }

    @Override
    public void onBackPressed() {
        if (resumeOverlayContainer != null && resumeOverlayContainer.getVisibility() == View.VISIBLE) {
            exitStreamSession();
            return;
        }
        if (gamepadLayoutEditorOverlay != null && gamepadLayoutEditorOverlay.isOpen()) {
            gamepadLayoutEditorOverlay.cancelAndClose();
            return;
        }
        if (sidebarOverlay != null && sidebarOverlay.isOpen()) {
            sidebarOverlay.dismiss();
            return;
        }
        if (softKeyboardVisible) {
            hideSoftKeyboard();
            return;
        }
        if (isTelevision && sidebarOverlay != null) {
            openSidebarOverlay();
            return;
        }
        super.onBackPressed();
    }

    private boolean isRefreshRateEqualMatch(float refreshRate) {
        return refreshRate >= prefConfig.fps &&
                refreshRate <= prefConfig.fps + 3;
    }

    private boolean isRefreshRateGoodMatch(float refreshRate) {
        return refreshRate >= prefConfig.fps &&
                Math.round(refreshRate) % prefConfig.fps <= 3;
    }

    private boolean shouldIgnoreInsetsForResolution(int width, int height) {
        // Never ignore insets for non-native resolutions
        if (!PreferenceConfiguration.isNativeResolution(width, height)) {
            return false;
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            Display display = getWindowManager().getDefaultDisplay();
            for (Display.Mode candidate : display.getSupportedModes()) {
                // Ignore insets if this is an exact match for the display resolution
                if ((width == candidate.getPhysicalWidth() && height == candidate.getPhysicalHeight()) ||
                        (height == candidate.getPhysicalWidth() && width == candidate.getPhysicalHeight())) {
                    return true;
                }
            }
        }

        return false;
    }

    private boolean mayReduceRefreshRate() {
        return prefConfig.framePacing == PreferenceConfiguration.FRAME_PACING_CAP_FPS ||
                prefConfig.framePacing == PreferenceConfiguration.FRAME_PACING_MAX_SMOOTHNESS ||
                (prefConfig.framePacing == PreferenceConfiguration.FRAME_PACING_BALANCED && prefConfig.reduceRefreshRate);
    }

    private float prepareDisplayForRendering() {
        Display display = getWindowManager().getDefaultDisplay();
        WindowManager.LayoutParams windowLayoutParams = getWindow().getAttributes();
        float displayRefreshRate;

        // On M, we can explicitly set the optimal display mode
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            Display.Mode bestMode = display.getMode();
            boolean isNativeResolutionStream = PreferenceConfiguration.isNativeResolution(prefConfig.width, prefConfig.height);
            boolean refreshRateIsGood = isRefreshRateGoodMatch(bestMode.getRefreshRate());
            boolean refreshRateIsEqual = isRefreshRateEqualMatch(bestMode.getRefreshRate());

            LimeLog.info("Current display mode: "+bestMode.getPhysicalWidth()+"x"+
                    bestMode.getPhysicalHeight()+"x"+bestMode.getRefreshRate());

            for (Display.Mode candidate : display.getSupportedModes()) {
                boolean refreshRateReduced = candidate.getRefreshRate() < bestMode.getRefreshRate();
                boolean resolutionReduced = candidate.getPhysicalWidth() < bestMode.getPhysicalWidth() ||
                        candidate.getPhysicalHeight() < bestMode.getPhysicalHeight();
                boolean resolutionFitsStream = candidate.getPhysicalWidth() >= prefConfig.width &&
                        candidate.getPhysicalHeight() >= prefConfig.height;

                LimeLog.info("Examining display mode: "+candidate.getPhysicalWidth()+"x"+
                        candidate.getPhysicalHeight()+"x"+candidate.getRefreshRate());

                if (candidate.getPhysicalWidth() > 4096 && prefConfig.width <= 4096) {
                    // Avoid resolutions options above 4K to be safe
                    continue;
                }

                // On non-4K streams, we force the resolution to never change unless it's above
                // 60 FPS, which may require a resolution reduction due to HDMI bandwidth limitations,
                // or it's a native resolution stream.
                if (prefConfig.width < 3840 && prefConfig.fps <= 60 && !isNativeResolutionStream) {
                    if (display.getMode().getPhysicalWidth() != candidate.getPhysicalWidth() ||
                            display.getMode().getPhysicalHeight() != candidate.getPhysicalHeight()) {
                        continue;
                    }
                }

                // Make sure the resolution doesn't regress unless if it's over 60 FPS
                // where we may need to reduce resolution to achieve the desired refresh rate.
                if (resolutionReduced && !(prefConfig.fps > 60 && resolutionFitsStream)) {
                    continue;
                }

                if (mayReduceRefreshRate() && refreshRateIsEqual && !isRefreshRateEqualMatch(candidate.getRefreshRate())) {
                    // If we had an equal refresh rate and this one is not, skip it. In min latency
                    // mode, we want to always prefer the highest frame rate even though it may cause
                    // microstuttering.
                    continue;
                }
                else if (refreshRateIsGood) {
                    // We've already got a good match, so if this one isn't also good, it's not
                    // worth considering at all.
                    if (!isRefreshRateGoodMatch(candidate.getRefreshRate())) {
                        continue;
                    }

                    if (mayReduceRefreshRate()) {
                        // User asked for the lowest possible refresh rate, so don't raise it if we
                        // have a good match already
                        if (candidate.getRefreshRate() > bestMode.getRefreshRate()) {
                            continue;
                        }
                    }
                    else {
                        // User asked for the highest possible refresh rate, so don't reduce it if we
                        // have a good match already
                        if (refreshRateReduced) {
                            continue;
                        }
                    }
                }
                else if (!isRefreshRateGoodMatch(candidate.getRefreshRate())) {
                    // We didn't have a good match and this match isn't good either, so just don't
                    // reduce the refresh rate.
                    if (refreshRateReduced) {
                        continue;
                    }
                } else {
                    // We didn't have a good match and this match is good. Prefer this refresh rate
                    // even if it reduces the refresh rate. Lowering the refresh rate can be beneficial
                    // when streaming a 60 FPS stream on a 90 Hz device. We want to select 60 Hz to
                    // match the frame rate even if the active display mode is 90 Hz.
                }

                bestMode = candidate;
                refreshRateIsGood = isRefreshRateGoodMatch(candidate.getRefreshRate());
                refreshRateIsEqual = isRefreshRateEqualMatch(candidate.getRefreshRate());
            }

            LimeLog.info("Best display mode: "+bestMode.getPhysicalWidth()+"x"+
                    bestMode.getPhysicalHeight()+"x"+bestMode.getRefreshRate());

            // Only apply new window layout parameters if we've actually changed the display mode
            if (display.getMode().getModeId() != bestMode.getModeId()) {
                // If we only changed refresh rate and we're on an OS that supports Surface.setFrameRate()
                // use that instead of using preferredDisplayModeId to avoid the possibility of triggering
                // bugs that can cause the system to switch from 4K60 to 4K24 on Chromecast 4K.
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
                        display.getMode().getPhysicalWidth() != bestMode.getPhysicalWidth() ||
                        display.getMode().getPhysicalHeight() != bestMode.getPhysicalHeight()) {
                    // Apply the display mode change
                    windowLayoutParams.preferredDisplayModeId = bestMode.getModeId();
                    getWindow().setAttributes(windowLayoutParams);
                }
                else {
                    LimeLog.info("Using setFrameRate() instead of preferredDisplayModeId due to matching resolution");
                }
            }
            else {
                LimeLog.info("Current display mode is already the best display mode");
            }

            displayRefreshRate = bestMode.getRefreshRate();
        }
        // On L, we can at least tell the OS that we want a refresh rate
        else {
            float bestRefreshRate = display.getRefreshRate();
            for (float candidate : display.getSupportedRefreshRates()) {
                LimeLog.info("Examining refresh rate: "+candidate);

                if (candidate > bestRefreshRate) {
                    // Ensure the frame rate stays around 60 Hz for <= 60 FPS streams
                    if (prefConfig.fps <= 60) {
                        if (candidate >= 63) {
                            continue;
                        }
                    }

                    bestRefreshRate = candidate;
                }
            }

            LimeLog.info("Selected refresh rate: "+bestRefreshRate);
            windowLayoutParams.preferredRefreshRate = bestRefreshRate;
            displayRefreshRate = bestRefreshRate;

            // Apply the refresh rate change
            getWindow().setAttributes(windowLayoutParams);
        }

        // Until Marshmallow, we can't ask for a 4K display mode, so we'll
        // need to hint the OS to provide one.
        boolean aspectRatioMatch = false;
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
            // We'll calculate whether we need to scale by aspect ratio. If not, we'll use
            // setFixedSize so we can handle 4K properly. The only known devices that have
            // >= 4K screens have exactly 4K screens, so we'll be able to hit this good path
            // on these devices. On Marshmallow, we can start changing to 4K manually but no
            // 4K devices run 6.0 at the moment.
            Point screenSize = new Point(0, 0);
            display.getSize(screenSize);

            double screenAspectRatio = ((double)screenSize.y) / screenSize.x;
            double streamAspectRatio = ((double)prefConfig.height) / prefConfig.width;
            if (Math.abs(screenAspectRatio - streamAspectRatio) < 0.001) {
                LimeLog.info("Stream has compatible aspect ratio with output display");
                aspectRatioMatch = true;
            }
        }

        if (prefConfig.stretchVideo || aspectRatioMatch) {
            // Set the surface to the size of the video
            streamView.getHolder().setFixedSize(prefConfig.width, prefConfig.height);
        }
        else {
            // Set the surface to scale based on the aspect ratio of the stream
            streamView.setDesiredAspectRatio((double)prefConfig.width / (double)prefConfig.height);
        }

        // Set the desired refresh rate that will get passed into setFrameRate() later
        desiredRefreshRate = displayRefreshRate;

        if (getPackageManager().hasSystemFeature(PackageManager.FEATURE_TELEVISION) ||
                getPackageManager().hasSystemFeature(PackageManager.FEATURE_LEANBACK)) {
            // TVs may take a few moments to switch refresh rates, and we can probably assume
            // it will be eventually activated.
            // TODO: Improve this
            return displayRefreshRate;
        }
        else {
            // Use the lower of the current refresh rate and the selected refresh rate.
            // The preferred refresh rate may not actually be applied (ex: Battery Saver mode).
            return Math.min(getWindowManager().getDefaultDisplay().getRefreshRate(), displayRefreshRate);
        }
    }

    @SuppressLint("InlinedApi")
    private final Runnable hideSystemUi = new Runnable() {
            @Override
            public void run() {
                // TODO: Do we want to use WindowInsetsController here on R+ instead of
                // SYSTEM_UI_FLAG_IMMERSIVE_STICKY? They seem to do the same thing as of S...

                // In multi-window mode on N+, we need to drop our layout flags or we'll
                // be drawing underneath the system UI.
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N && isInMultiWindowMode()) {
                    Game.this.getWindow().getDecorView().setSystemUiVisibility(
                            View.SYSTEM_UI_FLAG_LAYOUT_STABLE);
                }
                else {
                    // Use immersive mode
                    Game.this.getWindow().getDecorView().setSystemUiVisibility(
                            View.SYSTEM_UI_FLAG_LAYOUT_STABLE |
                            View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION |
                            View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN |
                            View.SYSTEM_UI_FLAG_HIDE_NAVIGATION |
                            View.SYSTEM_UI_FLAG_FULLSCREEN |
                            View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY);
                }
            }
    };

    private void hideSystemUi(int delay) {
        Handler h = getWindow().getDecorView().getHandler();
        if (h != null) {
            h.removeCallbacks(hideSystemUi);
            h.postDelayed(hideSystemUi, delay);
        }
    }

    @Override
    @TargetApi(Build.VERSION_CODES.N)
    public void onMultiWindowModeChanged(boolean isInMultiWindowMode) {
        super.onMultiWindowModeChanged(isInMultiWindowMode);

        // In multi-window, we don't want to use the full-screen layout
        // flag. It will cause us to collide with the system UI.
        // This function will also be called for PiP so we can cover
        // that case here too.
        if (isInMultiWindowMode) {
            getWindow().clearFlags(WindowManager.LayoutParams.FLAG_FULLSCREEN);
            decoderRenderer.notifyVideoBackground();
        }
        else {
            getWindow().addFlags(WindowManager.LayoutParams.FLAG_FULLSCREEN);
            decoderRenderer.notifyVideoForeground();
        }

        // Correct the system UI visibility flags
        hideSystemUi(50);
    }

    private boolean isInPictureInPictureModeCompat() {
        return Build.VERSION.SDK_INT >= Build.VERSION_CODES.N && isInPictureInPictureMode();
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        if (intent == null) {
            return;
        }

        String newHost = intent.getStringExtra(EXTRA_HOST);
        int newAppId = intent.getIntExtra(EXTRA_APP_ID, StreamConfiguration.INVALID_APP_ID);
        if (newHost == null || newHost.isEmpty() || newAppId == StreamConfiguration.INVALID_APP_ID) {
            // Task brought to front without explicit stream launch extras; let normal lifecycle resume.
            return;
        }

        String newPcUuid = intent.getStringExtra(EXTRA_PC_UUID);
        int newPort = intent.getIntExtra(EXTRA_PORT, NvHTTP.DEFAULT_HTTP_PORT);
        String newMode = intent.getStringExtra(EXTRA_SIDELANTERN_MODE);
        int currentAppId = app != null ? app.getAppId() : StreamConfiguration.INVALID_APP_ID;

        setIntent(intent);

        if (isSameStreamTarget(hostPcUuid, hostAddress, hostPort, currentAppId, hostSideLanternMode,
                newPcUuid, newHost, newPort, newAppId, newMode)) {
            mainHandler.removeCallbacks(graceTimeoutRunnable);
            StreamBackgroundStateMachine.Action action = backgroundStateMachine.onExplicitRelaunchSameTarget();
            if (action == StreamBackgroundStateMachine.Action.START_AUTO_RESUME
                    || action == StreamBackgroundStateMachine.Action.WAIT_FOR_STOP_THEN_RESUME
                    || action == StreamBackgroundStateMachine.Action.RESUME_FROM_GRACE
                    || action == StreamBackgroundStateMachine.Action.STOP_CONNECTION) {
                handleForegroundReturnAction(action);
            }
            return;
        }

        LimeLog.info("onNewIntent targeting different stream (" + newHost + ", appId=" + newAppId
                + "); switching cleanly");
        mainHandler.removeCallbacks(graceTimeoutRunnable);
        endOverlayBackgroundGrace(false);
        pendingGraceMediaResume = false;
        pendingAutoResumeLaunch = false;
        restoreInputGrabOnGraceResume = false;
        savedLocalClipboardHash = null;
        displayedFailureDialog = false;
        quittingAppAndExiting.set(false);

        if (!applyIntentTargetMetadata(intent)) {
            return;
        }
        relayBitrateSession.initSessionBitrate(NetHelper.selectBitrateKbps(
                isRemoteRoute, prefConfig.bitrate, prefConfig.remoteBitrate));
        if (sidebarOverlay != null) {
            sidebarOverlay.setHostPlatform(hostPlatform);
        }
        updatePipAutoEnter();

        StreamBackgroundStateMachine.Action action = backgroundStateMachine.onSwitchTarget();
        if (action == StreamBackgroundStateMachine.Action.STOP_CONNECTION) {
            showResumeOverlayReconnecting();
            stopConnectionForBackgroundSuspend();
        } else if (action == StreamBackgroundStateMachine.Action.WAIT_FOR_STOP_THEN_RESUME
                || action == StreamBackgroundStateMachine.Action.START_AUTO_RESUME) {
            handleForegroundReturnAction(action);
        }
    }

    @Override
    protected void onStart() {
        super.onStart();

        StreamBackgroundStateMachine.State prevState = backgroundStateMachine.getState();
        if (prevState == StreamBackgroundStateMachine.State.BACKGROUND_GRACE
                || prevState == StreamBackgroundStateMachine.State.BACKGROUND_STOPPING
                || prevState == StreamBackgroundStateMachine.State.BACKGROUND_SUSPENDED
                || prevState == StreamBackgroundStateMachine.State.ERROR_OVERLAY) {
            mainHandler.removeCallbacks(graceTimeoutRunnable);
            StreamBackgroundStateMachine.Action action = backgroundStateMachine.onEnterForeground();
            handleForegroundReturnAction(action);
        }
    }

    @Override
    protected void onDestroy() {
        super.onDestroy();

        mainHandler.removeCallbacks(graceTimeoutRunnable);
        endOverlayBackgroundGrace(false);
        backgroundStateMachine.onUserExit();

        if (conn != null && (connecting || connected)) {
            stopConnection();
        }

        if (controllerHandler != null) {
            controllerHandler.destroy();
        }
        if (keyboardTranslator != null) {
            InputManager inputManager = (InputManager) getSystemService(Context.INPUT_SERVICE);
            inputManager.unregisterInputDeviceListener(keyboardTranslator);
        }

        if (lowLatencyWifiLock != null) {
            lowLatencyWifiLock.release();
        }
        if (highPerfWifiLock != null) {
            highPerfWifiLock.release();
        }

        if (connectedToUsbDriverService) {
            // Unbind from the discovery service
            unbindService(usbDriverServiceConnection);
        }

        // Destroy the capture provider
        inputCaptureProvider.destroy();

        connectionLaunchCancelled.set(true);
        stopDirectUpgradeObservation(true);

        if (manualVideoController != null) {
            manualVideoController.cancel();
            manualVideoController = null;
        }
        if (manualVideoExecutor != null) {
            manualVideoExecutor.shutdownNow();
            manualVideoExecutor = null;
        }
        if (utf8TextSender != null) {
            utf8TextSender.shutdown();
            utf8TextSender = null;
        }
        if (composeInputBar != null) {
            composeInputBar.clearDraft();
        }
        stopClipboardSync();
        stopMicForwarding();
    }

    @Override
    protected void onResume() {
        super.onResume();
        isForegroundResumed = true;
        if (micForwarder != null) {
            micForwarder.setForegroundActive(true);
        }
        if (backgroundStateMachine.getState() == StreamBackgroundStateMachine.State.ACTIVE) {
            startDirectUpgradeObservationIfNeeded();
            if (clipboardSyncManager != null) {
                clipboardSyncManager.resume();
            }
        }
    }

    @Override
    protected void onPause() {
        isForegroundResumed = false;
        if (micForwarder != null) {
            micForwarder.setForegroundActive(false);
        }
        clearSwallowedBackOrMenuKey();
        stopDirectUpgradeObservation(false);
        if (clipboardSyncManager != null) {
            clipboardSyncManager.pause();
        }
        if (isFinishing()) {
            // Stop any further input device notifications before we lose focus (and pointer capture)
            if (controllerHandler != null) {
                controllerHandler.stop();
            }

            // Ungrab input to prevent further input device notifications
            setInputGrabState(false);
        }

        super.onPause();
    }

    @Override
    protected void onStop() {
        boolean realExit = isFinishing()
                || isChangingConfigurations()
                || isInPictureInPictureModeCompat()
                || backgroundStateMachine.getState() == StreamBackgroundStateMachine.State.EXITING;

        if (realExit) {
            stopMicForwarding();
            mainHandler.removeCallbacks(graceTimeoutRunnable);
            endOverlayBackgroundGrace(false);
            backgroundStateMachine.onUserExit();
            super.onStop();

            SpinnerDialog.closeDialogs(this);
            Dialog.closeDialogs();

            if (virtualController != null) {
                virtualController.hide();
            }

            if (conn != null) {
                int videoFormat = decoderRenderer != null ? decoderRenderer.getActiveVideoFormat() : 0;

                displayedFailureDialog = true;
                stopConnection();

                if (prefConfig.enableLatencyToast && decoderRenderer != null) {
                    int averageEndToEndLat = decoderRenderer.getAverageEndToEndLatency();
                    int averageDecoderLat = decoderRenderer.getAverageDecoderLatency();
                    String message = null;
                    if (averageEndToEndLat > 0) {
                        message = getResources().getString(R.string.conn_client_latency)+" "+averageEndToEndLat+" ms";
                        if (averageDecoderLat > 0) {
                            message += " ("+getResources().getString(R.string.conn_client_latency_hw)+" "+averageDecoderLat+" ms)";
                        }
                    }
                    else if (averageDecoderLat > 0) {
                        message = getResources().getString(R.string.conn_hardware_latency)+" "+averageDecoderLat+" ms";
                    }

                    // Add the video codec to the post-stream toast
                    if (message != null) {
                        message += " [";

                        if ((videoFormat & MoonBridge.VIDEO_FORMAT_MASK_H264) != 0) {
                            message += "H.264";
                        }
                        else if ((videoFormat & MoonBridge.VIDEO_FORMAT_MASK_H265) != 0) {
                            message += "HEVC";
                        }
                        else if ((videoFormat & MoonBridge.VIDEO_FORMAT_MASK_AV1) != 0) {
                            message += "AV1";
                        }
                        else {
                            message += "UNKNOWN";
                        }

                        if ((videoFormat & MoonBridge.VIDEO_FORMAT_MASK_10BIT) != 0) {
                            message += " HDR";
                        }

                        message += "]";
                    }

                    if (message != null) {
                        Toast.makeText(this, message, Toast.LENGTH_LONG).show();
                    }
                }

                // Clear the tombstone count if we terminated normally
                if (!reportedCrash && tombstonePrefs.getInt("CrashCount", 0) != 0) {
                    tombstonePrefs.edit()
                            .putInt("CrashCount", 0)
                            .putInt("LastNotifiedCrashCount", 0)
                            .apply();
                }
            }

            finish();
            return;
        }

        // Two-tier background continuity: keep Activity alive, release local media/input safely.
        SpinnerDialog.closeDialogs(this);
        Dialog.closeDialogs();
        cancelAllTouches();
        resetLocalGestureState();
        releaseLockedModifiers();
        hideSoftKeyboard();
        if (sidebarOverlay != null && sidebarOverlay.isOpen()) {
            sidebarOverlay.dismiss();
        }
        if (virtualController != null) {
            virtualController.resetActiveTouches();
            virtualController.hide();
        }
        if (backgroundStateMachine.getState() == StreamBackgroundStateMachine.State.ACTIVE) {
            restoreInputGrabOnGraceResume = grabbedInput;
        } else {
            restoreInputGrabOnGraceResume = false;
        }
        setInputGrabState(false);
        getWindow().clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        if (controllerHandler != null) {
            controllerHandler.disableSensors();
        }

        captureLocalClipboardBaselineHash();
        if (clipboardSyncManager != null) {
            clipboardSyncManager.pause();
        }
        if (micForwarder != null) {
            micForwarder.setForegroundActive(false);
        }

        pendingGraceMediaResume = false;
        pendingAutoResumeLaunch = false;

        StreamBackgroundStateMachine.Action action = backgroundStateMachine.onEnterBackground();
        if (action == StreamBackgroundStateMachine.Action.ENTER_BACKGROUND_GRACE) {
            // Defer overlay background suspend BEFORE super.onStop() dispatches ActivityLifecycleCallbacks
            beginOverlayBackgroundGrace();
            if (audioRenderer != null) {
                audioRenderer.pausePlayback();
            }
            if (decoderRenderer != null) {
                decoderRenderer.pauseForSurfaceLoss();
            }
            mainHandler.removeCallbacks(graceTimeoutRunnable);
            mainHandler.postDelayed(graceTimeoutRunnable, backgroundStateMachine.getGraceTimeoutMs());
            LimeLog.info("Entered Tier 1 background grace (" + backgroundStateMachine.getGraceTimeoutMs() + " ms)");
            super.onStop();
        } else if (action == StreamBackgroundStateMachine.Action.STOP_CONNECTION) {
            restoreInputGrabOnGraceResume = false;
            mainHandler.removeCallbacks(graceTimeoutRunnable);
            endOverlayBackgroundGrace(true);
            super.onStop();
            stopConnectionForBackgroundSuspend();
        } else {
            if (backgroundStateMachine.getState() != StreamBackgroundStateMachine.State.BACKGROUND_GRACE) {
                restoreInputGrabOnGraceResume = false;
            }
            super.onStop();
        }
    }

    private void setInputGrabState(boolean grab) {
        // Grab/ungrab the mouse cursor
        if (grab) {
            inputCaptureProvider.enableCapture();

            // Enabling capture may hide the cursor again, so
            // we will need to show it again.
            if (cursorVisible) {
                inputCaptureProvider.showCursor();
            }
        }
        else {
            inputCaptureProvider.disableCapture();
        }

        // Grab/ungrab system keyboard shortcuts
        setMetaKeyCaptureState(grab);

        grabbedInput = grab;
    }

    private final Runnable toggleGrab = new Runnable() {
        @Override
        public void run() {
            setInputGrabState(!grabbedInput);
        }
    };

    // Returns true if the key stroke was consumed
    private boolean handleSpecialKeys(int androidKeyCode, boolean down) {
        int modifierMask = 0;
        int nonModifierKeyCode = KeyEvent.KEYCODE_UNKNOWN;

        if (androidKeyCode == KeyEvent.KEYCODE_CTRL_LEFT ||
            androidKeyCode == KeyEvent.KEYCODE_CTRL_RIGHT) {
            modifierMask = KeyboardPacket.MODIFIER_CTRL;
        }
        else if (androidKeyCode == KeyEvent.KEYCODE_SHIFT_LEFT ||
                 androidKeyCode == KeyEvent.KEYCODE_SHIFT_RIGHT) {
            modifierMask = KeyboardPacket.MODIFIER_SHIFT;
        }
        else if (androidKeyCode == KeyEvent.KEYCODE_ALT_LEFT ||
                 androidKeyCode == KeyEvent.KEYCODE_ALT_RIGHT) {
            modifierMask = KeyboardPacket.MODIFIER_ALT;
        }
        else if (androidKeyCode == KeyEvent.KEYCODE_META_LEFT ||
                androidKeyCode == KeyEvent.KEYCODE_META_RIGHT) {
            modifierMask = KeyboardPacket.MODIFIER_META;
        }
        else {
            nonModifierKeyCode = androidKeyCode;
        }

        if (down) {
            this.modifierFlags |= modifierMask;
        }
        else {
            this.modifierFlags &= ~modifierMask;
        }

        // Handle the special combos on the key up
        if (waitingForAllModifiersUp || specialKeyCode != KeyEvent.KEYCODE_UNKNOWN) {
            if (specialKeyCode == androidKeyCode) {
                // If this is a key up for the special key itself, eat that because the host never saw the original key down
                return true;
            }
            else if (modifierFlags != 0) {
                // While we're waiting for modifiers to come up, eat all key downs and allow all key ups to pass
                return down;
            }
            else {
                // When all modifiers are up, perform the special action
                switch (specialKeyCode) {
                    // Toggle input grab
                    case KeyEvent.KEYCODE_Z:
                        Handler h = getWindow().getDecorView().getHandler();
                        if (h != null) {
                            h.postDelayed(toggleGrab, 250);
                        }
                        break;

                    // Quit
                    case KeyEvent.KEYCODE_Q:
                        finish();
                        break;

                    // Toggle cursor visibility
                    case KeyEvent.KEYCODE_C:
                        if (!grabbedInput) {
                            inputCaptureProvider.enableCapture();
                            grabbedInput = true;
                        }
                        cursorVisible = !cursorVisible;
                        if (cursorVisible) {
                            inputCaptureProvider.showCursor();
                        } else {
                            inputCaptureProvider.hideCursor();
                        }
                        break;

                    default:
                        break;
                }

                // Reset special key state
                specialKeyCode = KeyEvent.KEYCODE_UNKNOWN;
                waitingForAllModifiersUp = false;
            }
        }
        // Check if Ctrl+Alt+Shift is down when a non-modifier key is pressed
        else if ((modifierFlags & (KeyboardPacket.MODIFIER_CTRL | KeyboardPacket.MODIFIER_ALT | KeyboardPacket.MODIFIER_SHIFT)) ==
                (KeyboardPacket.MODIFIER_CTRL | KeyboardPacket.MODIFIER_ALT | KeyboardPacket.MODIFIER_SHIFT) &&
                (down && nonModifierKeyCode != KeyEvent.KEYCODE_UNKNOWN)) {
            switch (androidKeyCode) {
                case KeyEvent.KEYCODE_Z:
                case KeyEvent.KEYCODE_Q:
                case KeyEvent.KEYCODE_C:
                    // Remember that a special key combo was activated, so we can consume all key
                    // events until the modifiers come up
                    specialKeyCode = androidKeyCode;
                    waitingForAllModifiersUp = true;
                    return true;

                default:
                    // This isn't a special combo that we consume on the client side
                    return false;
            }
        }

        // Not a special combo
        return false;
    }

    // We cannot simply use modifierFlags for all key event processing, because
    // some IMEs will not generate real key events for pressing Shift. Instead
    // they will simply send key events with isShiftPressed() returning true,
    // and we will need to send the modifier flag ourselves.
    private byte getModifierState(KeyEvent event) {
        // Start with the global modifier state to ensure we cover the case
        // detailed in https://github.com/moonlight-stream/moonlight-android/issues/840
        byte modifier = getModifierState();
        if (event.isShiftPressed()) {
            modifier |= KeyboardPacket.MODIFIER_SHIFT;
        }
        if (event.isCtrlPressed()) {
            modifier |= KeyboardPacket.MODIFIER_CTRL;
        }
        if (event.isAltPressed()) {
            modifier |= KeyboardPacket.MODIFIER_ALT;
        }
        if (event.isMetaPressed()) {
            modifier |= KeyboardPacket.MODIFIER_META;
        }
        return applyKeySpecificModifiers(event.getKeyCode(), modifier);
    }

    private byte getModifierState(int keyCode) {
        return applyKeySpecificModifiers(keyCode, getModifierState());
    }

    private byte applyKeySpecificModifiers(int keyCode, byte modifier) {
        if (keyCode == KeyEvent.KEYCODE_PLUS) {
            // The host protocol has a single US =/+ virtual key, so Android's semantic plus key needs Shift.
            modifier |= KeyboardPacket.MODIFIER_SHIFT;
        }
        return modifier;
    }

    private byte getModifierState() {
        return (byte) (modifierFlags | lockedBarModifiers);
    }

    private boolean isComposeEditorActive() {
        return softKeyboardVisible
                && composeModeEnabled
                && composeInputBar != null
                && composeInputBar.isEditorFocused();
    }

    /**
     * Pure JVM-testable Compose key guard decision.
     *
     * <p>When the Compose editor is active, virtual/IME/null-device {@link KeyEvent}s must always
     * bypass stream key capture before consulting {@link ControllerHandler#isGameControllerDevice}
     * (which returns {@code true} for {@code null} and Android 11 virtual devices).
     */
    public static boolean shouldBypassStreamForCompose(boolean composeEditorActive,
                                                       boolean hasDevice,
                                                       int deviceId,
                                                       int eventFlags,
                                                       boolean isRealGameController) {
        if (!composeEditorActive) {
            return false;
        }
        if (!hasDevice
                || deviceId == KeyCharacterMap.VIRTUAL_KEYBOARD
                || (eventFlags & KeyEvent.FLAG_SOFT_KEYBOARD) != 0) {
            return true;
        }
        return !isRealGameController;
    }

    private boolean shouldBypassStreamForCompose(KeyEvent event) {
        if (!isComposeEditorActive()) {
            return false;
        }
        if (event == null) {
            return true;
        }
        InputDevice device = event.getDevice();
        if (device == null
                || event.getDeviceId() == KeyCharacterMap.VIRTUAL_KEYBOARD
                || (event.getFlags() & KeyEvent.FLAG_SOFT_KEYBOARD) != 0) {
            return true;
        }
        return shouldBypassStreamForCompose(
                true,
                true,
                event.getDeviceId(),
                event.getFlags(),
                ControllerHandler.isGameControllerDevice(device));
    }

    private boolean isResumeOverlayVisible() {
        return resumeOverlayContainer != null && resumeOverlayContainer.getVisibility() == View.VISIBLE;
    }

    private boolean isOverlayBlockingStreamInput() {
        return (sidebarOverlay != null && sidebarOverlay.isOpen()) || isResumeOverlayVisible();
    }

    private void clearSwallowedBackOrMenuKey() {
        swallowedBackOrMenuKeyCode = KeyEvent.KEYCODE_UNKNOWN;
        swallowedBackOrMenuDeviceId = Integer.MIN_VALUE;
    }

    private boolean consumeSwallowedKeyUp(int keyCode, KeyEvent event) {
        if (swallowedBackOrMenuKeyCode == KeyEvent.KEYCODE_UNKNOWN || keyCode != swallowedBackOrMenuKeyCode) {
            return false;
        }
        int deviceId = event != null ? event.getDeviceId() : Integer.MIN_VALUE;
        if (deviceId != swallowedBackOrMenuDeviceId) {
            return false;
        }
        clearSwallowedBackOrMenuKey();
        return true;
    }

    private TvFocusHelper.TvKeyAction resolveTvKeyAction(int keyCode, int action, KeyEvent event) {
        int repeatCount = event != null ? event.getRepeatCount() : 0;
        int source = event != null ? event.getSource() : 0;
        boolean physicalGamepad = event != null && ControllerHandler.isPhysicalGamepadDevice(event.getDevice());
        boolean sidebarOpen = sidebarOverlay != null && sidebarOverlay.isOpen();
        boolean gamepadEditorOpen = gamepadLayoutEditorOverlay != null && gamepadLayoutEditorOverlay.isOpen();
        return TvFocusHelper.resolveTvInStreamKeyAction(
                isTelevision,
                keyCode,
                action,
                repeatCount,
                source,
                physicalGamepad,
                sidebarOpen,
                isResumeOverlayVisible(),
                softKeyboardVisible,
                gamepadEditorOpen);
    }

    private void executeTvKeyAction(TvFocusHelper.TvKeyAction tvAction, int keyCode, KeyEvent event) {
        int deviceId = event != null ? event.getDeviceId() : Integer.MIN_VALUE;
        switch (tvAction) {
            case OPEN_SIDEBAR:
                openSidebarOverlay();
                swallowedBackOrMenuKeyCode = keyCode;
                swallowedBackOrMenuDeviceId = deviceId;
                break;
            case DISMISS_SIDEBAR:
                swallowedBackOrMenuKeyCode = keyCode;
                swallowedBackOrMenuDeviceId = deviceId;
                if (sidebarOverlay != null) {
                    sidebarOverlay.dismiss();
                }
                break;
            case EXIT_STREAM_FROM_RESUME_OVERLAY:
                swallowedBackOrMenuKeyCode = keyCode;
                swallowedBackOrMenuDeviceId = deviceId;
                exitStreamSession();
                break;
            default:
                break;
        }
    }

    @Override
    public boolean onKeyDown(int keyCode, KeyEvent event) {
        if (shouldBypassStreamForCompose(event)) {
            return super.onKeyDown(keyCode, event);
        }
        TvFocusHelper.TvKeyAction tvAction = resolveTvKeyAction(keyCode, KeyEvent.ACTION_DOWN, event);
        switch (tvAction) {
            case OPEN_SIDEBAR:
            case DISMISS_SIDEBAR:
            case EXIT_STREAM_FROM_RESUME_OVERLAY:
                executeTvKeyAction(tvAction, keyCode, event);
                return true;
            case CONSUME_NOOP:
                return true;
            case PASSTHROUGH_TO_UI:
                return super.onKeyDown(keyCode, event);
            case PASSTHROUGH_TO_STREAM:
            default:
                return handleKeyDown(event) || super.onKeyDown(keyCode, event);
        }
    }

    @Override
    public boolean handleKeyDown(KeyEvent event) {
        TvFocusHelper.TvKeyAction tvAction = resolveTvKeyAction(event.getKeyCode(), KeyEvent.ACTION_DOWN, event);
        switch (tvAction) {
            case OPEN_SIDEBAR:
            case DISMISS_SIDEBAR:
            case EXIT_STREAM_FROM_RESUME_OVERLAY:
                executeTvKeyAction(tvAction, event.getKeyCode(), event);
                return true;
            case CONSUME_NOOP:
                return true;
            case PASSTHROUGH_TO_UI:
                return false;
            case PASSTHROUGH_TO_STREAM:
            default:
                break;
        }

        // Pass-through virtual navigation keys
        if ((event.getFlags() & KeyEvent.FLAG_VIRTUAL_HARD_KEY) != 0) {
            return false;
        }

        // Handle a synthetic back button event that some Android OS versions
        // create as a result of a right-click. This event WILL repeat if
        // the right mouse button is held down, so we ignore those.
        int eventSource = event.getSource();
        if ((eventSource == InputDevice.SOURCE_MOUSE ||
                eventSource == InputDevice.SOURCE_MOUSE_RELATIVE) &&
                event.getKeyCode() == KeyEvent.KEYCODE_BACK) {

            // Send the right mouse button event if mouse back and forward
            // are disabled. If they are enabled, handleMotionEvent() will take
            // care of this.
            if (!prefConfig.mouseNavButtons && conn != null) {
                conn.sendMouseButtonDown(MouseButtonPacket.BUTTON_RIGHT);
            }

            // Always return true, otherwise the back press will be propagated
            // up to the parent and finish the activity.
            return true;
        }

        boolean handled = false;

        if (ControllerHandler.isGameControllerDevice(event.getDevice())) {
            // Always try the controller handler first, unless it's an alphanumeric keyboard device.
            // Otherwise, controller handler will eat keyboard d-pad events.
            handled = controllerHandler.handleButtonDown(event);
        }

        // Try the keyboard handler if it wasn't handled as a game controller
        if (!handled) {
            // Let this method take duplicate key down events
            if (handleSpecialKeys(event.getKeyCode(), true)) {
                return true;
            }

            // Pass through keyboard input if we're not grabbing
            if (!grabbedInput) {
                return false;
            }

            // We'll send it as a raw key event if we have a key mapping, otherwise we'll send it
            // as UTF-8 text (if it's a printable character).
            short translated = keyboardTranslator.translate(event.getKeyCode(), event.getDeviceId());
            if (translated == 0) {
                // Make sure it has a valid Unicode representation and it's not a dead character
                // (which we don't support). If those are true, we can send it as UTF-8 text.
                //
                // NB: We need to be sure this happens before the getRepeatCount() check because
                // UTF-8 events don't auto-repeat on the host side.
                int unicodeChar = event.getUnicodeChar();
                if ((unicodeChar & KeyCharacterMap.COMBINING_ACCENT) == 0 && (unicodeChar & KeyCharacterMap.COMBINING_ACCENT_MASK) != 0) {
                    if (conn != null) {
                        conn.sendUtf8Text(""+(char)unicodeChar);
                    }
                    return true;
                }

                return false;
            }

            // Eat repeat down events
            if (event.getRepeatCount() > 0) {
                return true;
            }

            if (conn != null) {
                conn.sendKeyboardInput(translated, KeyboardPacket.KEY_DOWN, getModifierState(event),
                        keyboardTranslator.hasNormalizedMapping(event.getKeyCode(), event.getDeviceId()) ? 0 : MoonBridge.SS_KBE_FLAG_NON_NORMALIZED);
            }
        }

        return true;
    }

    @Override
    public boolean onKeyUp(int keyCode, KeyEvent event) {
        if (consumeSwallowedKeyUp(keyCode, event)) {
            return true;
        }
        if (shouldBypassStreamForCompose(event)) {
            return super.onKeyUp(keyCode, event);
        }
        TvFocusHelper.TvKeyAction tvAction = resolveTvKeyAction(keyCode, KeyEvent.ACTION_UP, event);
        switch (tvAction) {
            case CONSUME_NOOP:
                return true;
            case PASSTHROUGH_TO_UI:
                return super.onKeyUp(keyCode, event);
            case PASSTHROUGH_TO_STREAM:
            default:
                return handleKeyUp(event) || super.onKeyUp(keyCode, event);
        }
    }

    @Override
    public boolean handleKeyUp(KeyEvent event) {
        if (consumeSwallowedKeyUp(event.getKeyCode(), event)) {
            return true;
        }
        TvFocusHelper.TvKeyAction tvAction = resolveTvKeyAction(event.getKeyCode(), KeyEvent.ACTION_UP, event);
        switch (tvAction) {
            case CONSUME_NOOP:
                return true;
            case PASSTHROUGH_TO_UI:
                return false;
            case PASSTHROUGH_TO_STREAM:
            default:
                break;
        }

        // Pass-through virtual navigation keys
        if ((event.getFlags() & KeyEvent.FLAG_VIRTUAL_HARD_KEY) != 0) {
            return false;
        }

        // Handle a synthetic back button event that some Android OS versions
        // create as a result of a right-click.
        int eventSource = event.getSource();
        if ((eventSource == InputDevice.SOURCE_MOUSE ||
                eventSource == InputDevice.SOURCE_MOUSE_RELATIVE) &&
                event.getKeyCode() == KeyEvent.KEYCODE_BACK) {

            // Send the right mouse button event if mouse back and forward
            // are disabled. If they are enabled, handleMotionEvent() will take
            // care of this.
            if (!prefConfig.mouseNavButtons && conn != null) {
                conn.sendMouseButtonUp(MouseButtonPacket.BUTTON_RIGHT);
            }

            // Always return true, otherwise the back press will be propagated
            // up to the parent and finish the activity.
            return true;
        }

        boolean handled = false;
        if (ControllerHandler.isGameControllerDevice(event.getDevice())) {
            // Always try the controller handler first, unless it's an alphanumeric keyboard device.
            // Otherwise, controller handler will eat keyboard d-pad events.
            handled = controllerHandler.handleButtonUp(event);
        }

        // Try the keyboard handler if it wasn't handled as a game controller
        if (!handled) {
            if (handleSpecialKeys(event.getKeyCode(), false)) {
                return true;
            }

            // Pass through keyboard input if we're not grabbing
            if (!grabbedInput) {
                return false;
            }

            short translated = keyboardTranslator.translate(event.getKeyCode(), event.getDeviceId());
            if (translated == 0) {
                // If we sent this event as UTF-8 on key down, also report that it was handled
                // when we get the key up event for it.
                int unicodeChar = event.getUnicodeChar();
                return (unicodeChar & KeyCharacterMap.COMBINING_ACCENT) == 0 && (unicodeChar & KeyCharacterMap.COMBINING_ACCENT_MASK) != 0;
            }

            if (conn != null) {
                conn.sendKeyboardInput(translated, KeyboardPacket.KEY_UP, getModifierState(event),
                        keyboardTranslator.hasNormalizedMapping(event.getKeyCode(), event.getDeviceId()) ? 0 : MoonBridge.SS_KBE_FLAG_NON_NORMALIZED);
            }
        }

        return true;
    }

    @Override
    public boolean onKeyMultiple(int keyCode, int repeatCount, KeyEvent event) {
        if (isComposeEditorActive() || isOverlayBlockingStreamInput()) {
            return super.onKeyMultiple(keyCode, repeatCount, event);
        }
        return handleKeyMultiple(event) || super.onKeyMultiple(keyCode, repeatCount, event);
    }

    private boolean handleKeyMultiple(KeyEvent event) {
        if (isOverlayBlockingStreamInput()) {
            return false;
        }
        // We can receive keys from a software keyboard that don't correspond to any existing
        // KEYCODE value. Android will give those to us as an ACTION_MULTIPLE KeyEvent.
        //
        // Despite the fact that the Android docs say this is unused since API level 29, these
        // events are still sent as of Android 13 for the above case.
        //
        // For other cases of ACTION_MULTIPLE, we will not report those as handled so hopefully
        // they will be passed to us again as regular singular key events.
        if (event.getKeyCode() != KeyEvent.KEYCODE_UNKNOWN || event.getCharacters() == null || conn == null) {
            return false;
        }

        if (utf8TextSender != null) {
            utf8TextSender.send(event.getCharacters(), false);
        } else {
            conn.sendUtf8Text(event.getCharacters());
        }
        return true;
    }

    private TouchContext getTouchContext(int actionIndex)
    {
        if (actionIndex < touchContextMap.length) {
            return touchContextMap[actionIndex];
        }
        else {
            return null;
        }
    }

    @Override
    public void toggleKeyboard() {
        LimeLog.info("Toggling keyboard overlay");
        if (softKeyboardVisible) {
            hideSoftKeyboard();
        } else {
            showSoftKeyboard();
        }
    }

    @Override
    public void openSidebarFromGamepad() {
        runOnUiThread(() -> {
            if (isFinishing() || isDestroyed() || isHidingOverlays) {
                return;
            }
            if (sidebarOverlay == null
                    || sidebarOverlay.isOpen()
                    || isResumeOverlayVisible()
                    || (gamepadLayoutEditorOverlay != null && gamepadLayoutEditorOverlay.isOpen())) {
                return;
            }
            openSidebarOverlay();
        });
    }

    private byte getLiTouchTypeFromEvent(MotionEvent event) {
        switch (event.getActionMasked()) {
            case MotionEvent.ACTION_DOWN:
            case MotionEvent.ACTION_POINTER_DOWN:
                return MoonBridge.LI_TOUCH_EVENT_DOWN;

            case MotionEvent.ACTION_UP:
            case MotionEvent.ACTION_POINTER_UP:
                if ((event.getFlags() & MotionEvent.FLAG_CANCELED) != 0) {
                    return MoonBridge.LI_TOUCH_EVENT_CANCEL;
                }
                else {
                    return MoonBridge.LI_TOUCH_EVENT_UP;
                }

            case MotionEvent.ACTION_MOVE:
                return MoonBridge.LI_TOUCH_EVENT_MOVE;

            case MotionEvent.ACTION_CANCEL:
                // ACTION_CANCEL applies to *all* pointers in the gesture, so it maps to CANCEL_ALL
                // rather than CANCEL. For a single pointer cancellation, that's indicated via
                // FLAG_CANCELED on a ACTION_POINTER_UP.
                // https://developer.android.com/develop/ui/views/touch-and-input/gestures/multi
                return MoonBridge.LI_TOUCH_EVENT_CANCEL_ALL;

            case MotionEvent.ACTION_HOVER_ENTER:
            case MotionEvent.ACTION_HOVER_MOVE:
                return MoonBridge.LI_TOUCH_EVENT_HOVER;

            case MotionEvent.ACTION_HOVER_EXIT:
                return MoonBridge.LI_TOUCH_EVENT_HOVER_LEAVE;

            case MotionEvent.ACTION_BUTTON_PRESS:
            case MotionEvent.ACTION_BUTTON_RELEASE:
                return MoonBridge.LI_TOUCH_EVENT_BUTTON_ONLY;

            default:
               return -1;
        }
    }

    private float[] getStreamViewRelativeNormalizedXY(View view, MotionEvent event, int pointerIndex) {
        int streamW = streamView.getWidth();
        int streamH = streamView.getHeight();
        if (streamW <= 0 || streamH <= 0) {
            return new float[] { 0.0f, 0.0f };
        }

        float normalizedX = event.getX(pointerIndex);
        float normalizedY = event.getY(pointerIndex);

        // For the containing background view, we must subtract the origin
        // of the StreamView to get video-relative coordinates.
        if (view != streamView) {
            normalizedX -= streamView.getX();
            normalizedY -= streamView.getY();
        }

        normalizedX = Math.max(normalizedX, 0.0f);
        normalizedY = Math.max(normalizedY, 0.0f);

        normalizedX = Math.min(normalizedX, streamW);
        normalizedY = Math.min(normalizedY, streamH);

        normalizedX /= streamW;
        normalizedY /= streamH;

        return new float[] { normalizedX, normalizedY };
    }

    private static float normalizeValueInRange(float value, InputDevice.MotionRange range) {
        return (value - range.getMin()) / range.getRange();
    }

    private static float getPressureOrDistance(MotionEvent event, int pointerIndex) {
        InputDevice dev = event.getDevice();
        switch (event.getActionMasked()) {
            case MotionEvent.ACTION_HOVER_ENTER:
            case MotionEvent.ACTION_HOVER_MOVE:
            case MotionEvent.ACTION_HOVER_EXIT:
                // Hover events report distance
                if (dev != null) {
                    InputDevice.MotionRange distanceRange = dev.getMotionRange(MotionEvent.AXIS_DISTANCE, event.getSource());
                    if (distanceRange != null) {
                        return normalizeValueInRange(event.getAxisValue(MotionEvent.AXIS_DISTANCE, pointerIndex), distanceRange);
                    }
                }
                return 0.0f;

            default:
                // Other events report pressure
                return event.getPressure(pointerIndex);
        }
    }

    private static short getRotationDegrees(MotionEvent event, int pointerIndex) {
        InputDevice dev = event.getDevice();
        if (dev != null) {
            if (dev.getMotionRange(MotionEvent.AXIS_ORIENTATION, event.getSource()) != null) {
                short rotationDegrees = (short) Math.toDegrees(event.getOrientation(pointerIndex));
                if (rotationDegrees < 0) {
                    rotationDegrees += 360;
                }
                return rotationDegrees;
            }
        }
        return MoonBridge.LI_ROT_UNKNOWN;
    }

    private static float[] polarToCartesian(float r, float theta) {
        return new float[] { (float)(r * Math.cos(theta)), (float)(r * Math.sin(theta)) };
    }

    private static float cartesianToR(float[] point) {
        return (float)Math.sqrt(Math.pow(point[0], 2) + Math.pow(point[1], 2));
    }

    private float[] getStreamViewNormalizedContactArea(MotionEvent event, int pointerIndex) {
        float orientation;

        // If the orientation is unknown, we'll just assume it's at a 45 degree angle and scale it by
        // X and Y scaling factors evenly.
        if (event.getDevice() == null || event.getDevice().getMotionRange(MotionEvent.AXIS_ORIENTATION, event.getSource()) == null) {
            orientation = (float)(Math.PI / 4);
        }
        else {
            orientation = event.getOrientation(pointerIndex);
        }

        float contactAreaMajor, contactAreaMinor;
        switch (event.getActionMasked()) {
            // Hover events report the tool size
            case MotionEvent.ACTION_HOVER_ENTER:
            case MotionEvent.ACTION_HOVER_MOVE:
            case MotionEvent.ACTION_HOVER_EXIT:
                contactAreaMajor = event.getToolMajor(pointerIndex);
                contactAreaMinor = event.getToolMinor(pointerIndex);
                break;

            // Other events report contact area
            default:
                contactAreaMajor = event.getTouchMajor(pointerIndex);
                contactAreaMinor = event.getTouchMinor(pointerIndex);
                break;
        }

        // The contact area major axis is parallel to the orientation, so we simply convert
        // polar to cartesian coordinates using the orientation as theta.
        float[] contactAreaMajorCartesian = polarToCartesian(contactAreaMajor, orientation);

        // The contact area minor axis is perpendicular to the contact area major axis (and thus
        // the orientation), so rotate the orientation angle by 90 degrees.
        float[] contactAreaMinorCartesian = polarToCartesian(contactAreaMinor, (float)(orientation + (Math.PI / 2)));

        // Normalize the contact area to the stream view size
        int streamW = streamView.getWidth();
        int streamH = streamView.getHeight();
        if (streamW <= 0 || streamH <= 0) {
            return new float[] { 0.0f, 0.0f };
        }
        contactAreaMajorCartesian[0] = Math.min(Math.abs(contactAreaMajorCartesian[0]), streamW) / streamW;
        contactAreaMinorCartesian[0] = Math.min(Math.abs(contactAreaMinorCartesian[0]), streamW) / streamW;
        contactAreaMajorCartesian[1] = Math.min(Math.abs(contactAreaMajorCartesian[1]), streamH) / streamH;
        contactAreaMinorCartesian[1] = Math.min(Math.abs(contactAreaMinorCartesian[1]), streamH) / streamH;

        // Convert the normalized values back into polar coordinates
        return new float[] { cartesianToR(contactAreaMajorCartesian), cartesianToR(contactAreaMinorCartesian) };
    }

    private boolean sendPenEventForPointer(View view, MotionEvent event, byte eventType, byte toolType, int pointerIndex) {
        byte penButtons = 0;
        if ((event.getButtonState() & MotionEvent.BUTTON_STYLUS_PRIMARY) != 0) {
            penButtons |= MoonBridge.LI_PEN_BUTTON_PRIMARY;
        }
        if ((event.getButtonState() & MotionEvent.BUTTON_STYLUS_SECONDARY) != 0) {
            penButtons |= MoonBridge.LI_PEN_BUTTON_SECONDARY;
        }

        byte tiltDegrees = MoonBridge.LI_TILT_UNKNOWN;
        InputDevice dev = event.getDevice();
        if (dev != null) {
            if (dev.getMotionRange(MotionEvent.AXIS_TILT, event.getSource()) != null) {
                tiltDegrees = (byte)Math.toDegrees(event.getAxisValue(MotionEvent.AXIS_TILT, pointerIndex));
            }
        }

        float[] normalizedCoords = getStreamViewRelativeNormalizedXY(view, event, pointerIndex);
        float[] normalizedContactArea = getStreamViewNormalizedContactArea(event, pointerIndex);
        return conn.sendPenEvent(eventType, toolType, penButtons,
                normalizedCoords[0], normalizedCoords[1],
                getPressureOrDistance(event, pointerIndex),
                normalizedContactArea[0], normalizedContactArea[1],
                getRotationDegrees(event, pointerIndex), tiltDegrees) != MoonBridge.LI_ERR_UNSUPPORTED;
    }

    private static byte convertToolTypeToStylusToolType(MotionEvent event, int pointerIndex) {
        switch (event.getToolType(pointerIndex)) {
            case MotionEvent.TOOL_TYPE_ERASER:
                return MoonBridge.LI_TOOL_TYPE_ERASER;
            case MotionEvent.TOOL_TYPE_STYLUS:
                return MoonBridge.LI_TOOL_TYPE_PEN;
            default:
                return MoonBridge.LI_TOOL_TYPE_UNKNOWN;
        }
    }

    private boolean trySendPenEvent(View view, MotionEvent event) {
        if (conn == null) {
            return false;
        }
        byte eventType = getLiTouchTypeFromEvent(event);
        if (eventType < 0) {
            return false;
        }

        if (event.getActionMasked() == MotionEvent.ACTION_MOVE) {
            // Move events may impact all active pointers
            boolean handledStylusEvent = false;
            for (int i = 0; i < event.getPointerCount(); i++) {
                byte toolType = convertToolTypeToStylusToolType(event, i);
                if (toolType == MoonBridge.LI_TOOL_TYPE_UNKNOWN) {
                    // Not a stylus pointer, so skip it
                    continue;
                }
                else {
                    // This pointer is a stylus, so we'll report that we handled this event
                    handledStylusEvent = true;
                }

                if (!sendPenEventForPointer(view, event, eventType, toolType, i)) {
                    // Pen events aren't supported by the host
                    return false;
                }
            }
            return handledStylusEvent;
        }
        else if (event.getActionMasked() == MotionEvent.ACTION_CANCEL) {
            // Cancel impacts all active pointers
            return conn.sendPenEvent(MoonBridge.LI_TOUCH_EVENT_CANCEL_ALL, MoonBridge.LI_TOOL_TYPE_UNKNOWN, (byte)0,
                    0, 0, 0, 0, 0,
                    MoonBridge.LI_ROT_UNKNOWN, MoonBridge.LI_TILT_UNKNOWN) != MoonBridge.LI_ERR_UNSUPPORTED;
        }
        else {
            // Up, Down, and Hover events are specific to the action index
            byte toolType = convertToolTypeToStylusToolType(event, event.getActionIndex());
            if (toolType == MoonBridge.LI_TOOL_TYPE_UNKNOWN) {
                // Not a stylus event
                return false;
            }
            return sendPenEventForPointer(view, event, eventType, toolType, event.getActionIndex());
        }
    }

    private boolean sendTouchEventForPointer(View view, MotionEvent event, byte eventType, int pointerIndex) {
        float[] normalizedCoords = getStreamViewRelativeNormalizedXY(view, event, pointerIndex);
        float[] normalizedContactArea = getStreamViewNormalizedContactArea(event, pointerIndex);
        return conn.sendTouchEvent(eventType, event.getPointerId(pointerIndex),
                normalizedCoords[0], normalizedCoords[1],
                getPressureOrDistance(event, pointerIndex),
                normalizedContactArea[0], normalizedContactArea[1],
                getRotationDegrees(event, pointerIndex)) != MoonBridge.LI_ERR_UNSUPPORTED;
    }

    private boolean trySendTouchEvent(View view, MotionEvent event) {
        if (conn == null) {
            return false;
        }
        byte eventType = getLiTouchTypeFromEvent(event);
        if (eventType < 0) {
            return false;
        }

        int masked = event.getActionMasked();
        if (masked == MotionEvent.ACTION_MOVE) {
            // Move events may impact all active tracked pointers
            for (int i = 0; i < event.getPointerCount(); i++) {
                int pointerId = event.getPointerId(i);
                if (!activeNativeTouchPointers.contains(pointerId)) {
                    continue;
                }
                if (!sendTouchEventForPointer(view, event, eventType, i)) {
                    return false;
                }
            }
            return true;
        }
        else if (masked == MotionEvent.ACTION_CANCEL) {
            activeNativeTouchPointers.clear();
            // Cancel impacts all active pointers
            return conn.sendTouchEvent(MoonBridge.LI_TOUCH_EVENT_CANCEL_ALL, 0,
                    0, 0, 0, 0, 0,
                    MoonBridge.LI_ROT_UNKNOWN) != MoonBridge.LI_ERR_UNSUPPORTED;
        }
        else if (masked == MotionEvent.ACTION_DOWN || masked == MotionEvent.ACTION_POINTER_DOWN) {
            int idx = event.getActionIndex();
            int pointerId = event.getPointerId(idx);
            if (!sendTouchEventForPointer(view, event, eventType, idx)) {
                return false;
            }
            activeNativeTouchPointers.add(pointerId);
            return true;
        }
        else if (masked == MotionEvent.ACTION_UP || masked == MotionEvent.ACTION_POINTER_UP) {
            int idx = event.getActionIndex();
            int pointerId = event.getPointerId(idx);
            if (!activeNativeTouchPointers.remove(pointerId)) {
                return true;
            }
            return sendTouchEventForPointer(view, event, eventType, idx);
        }
        else {
            // Hover events
            return sendTouchEventForPointer(view, event, eventType, event.getActionIndex());
        }
    }

    private boolean handleNativeMultiTouchEvent(View view, MotionEvent event) {
        if (trySendTouchEvent(view, event)) {
            return true;
        }
        // Host does not support native touch (LI_ERR_UNSUPPORTED) -> fall back gracefully
        activeNativeTouchPointers.clear();
        if (!nativeTouchFallbackToAbsolute) {
            nativeTouchFallbackToAbsolute = true;
            Toast.makeText(this, R.string.sl_touch_native_unsupported, Toast.LENGTH_LONG).show();
        }
        return false;
    }

    // Returns true if the event was consumed
    // NB: View is only present if called from a view callback
    private boolean handleMotionEvent(View view, MotionEvent event) {
        if (isOverlayBlockingStreamInput()) {
            // Absorb background finger touches on streamView without leaking to host,
            // while returning false for joystick/HAT/mouse/non-touch sources so Android's
            // SyntheticJoystickHandler synthesizes D-pad navigation inside the overlay.
            int src = event.getSource();
            boolean isFingerTouch = (src & InputDevice.SOURCE_TOUCHSCREEN) == InputDevice.SOURCE_TOUCHSCREEN
                    && (src & InputDevice.SOURCE_CLASS_JOYSTICK) == 0
                    && (event.getPointerCount() == 0 || event.getToolType(0) == MotionEvent.TOOL_TYPE_FINGER);
            return view != null && isFingerTouch;
        }

        // Pass through mouse/touch/joystick input if we're not grabbing or connection is suspended
        if (!grabbedInput || conn == null) {
            return false;
        }

        int eventSource = event.getSource();
        int deviceSources = event.getDevice() != null ? event.getDevice().getSources() : 0;
        if ((eventSource & InputDevice.SOURCE_CLASS_JOYSTICK) != 0) {
            if (controllerHandler.handleMotionEvent(event)) {
                return true;
            }
        }
        else if ((deviceSources & InputDevice.SOURCE_CLASS_JOYSTICK) != 0 && controllerHandler.tryHandleTouchpadEvent(event)) {
            return true;
        }
        else if ((eventSource & InputDevice.SOURCE_CLASS_POINTER) != 0 ||
                 (eventSource & InputDevice.SOURCE_CLASS_POSITION) != 0 ||
                 eventSource == InputDevice.SOURCE_MOUSE_RELATIVE)
        {
            // This case is for mice and non-finger touch devices
            if (eventSource == InputDevice.SOURCE_MOUSE ||
                    (eventSource & InputDevice.SOURCE_CLASS_POSITION) != 0 || // SOURCE_TOUCHPAD
                    eventSource == InputDevice.SOURCE_MOUSE_RELATIVE ||
                    (event.getPointerCount() >= 1 &&
                            (event.getToolType(0) == MotionEvent.TOOL_TYPE_MOUSE ||
                                    event.getToolType(0) == MotionEvent.TOOL_TYPE_STYLUS ||
                                    event.getToolType(0) == MotionEvent.TOOL_TYPE_ERASER)) ||
                    eventSource == 12290) // 12290 = Samsung DeX mode desktop mouse
            {
                int buttonState = event.getButtonState();
                int changedButtons = buttonState ^ lastButtonState;

                // The DeX touchpad on the Fold 4 sends proper right click events using BUTTON_SECONDARY,
                // but doesn't send BUTTON_PRIMARY for a regular click. Instead it sends ACTION_DOWN/UP,
                // so we need to fix that up to look like a sane input event to process it correctly.
                if (eventSource == 12290) {
                    if (event.getActionMasked() == MotionEvent.ACTION_DOWN) {
                        buttonState |= MotionEvent.BUTTON_PRIMARY;
                    }
                    else if (event.getAction() == MotionEvent.ACTION_UP) {
                        buttonState &= ~MotionEvent.BUTTON_PRIMARY;
                    }
                    else {
                        // We may be faking the primary button down from a previous event,
                        // so be sure to add that bit back into the button state.
                        buttonState |= (lastButtonState & MotionEvent.BUTTON_PRIMARY);
                    }

                    changedButtons = buttonState ^ lastButtonState;
                }

                // Ignore mouse input if we're not capturing from our input source
                if (!inputCaptureProvider.isCapturingActive()) {
                    // We return true here because otherwise the events may end up causing
                    // Android to synthesize d-pad events.
                    return true;
                }

                // Always update the position before sending any button events. If we're
                // dealing with a stylus without hover support, our position might be
                // significantly different than before.
                if (inputCaptureProvider.eventHasRelativeMouseAxes(event)) {
                    // Send the deltas straight from the motion event
                    short deltaX = (short)inputCaptureProvider.getRelativeAxisX(event);
                    short deltaY = (short)inputCaptureProvider.getRelativeAxisY(event);

                    if (deltaX != 0 || deltaY != 0) {
                        if (prefConfig.absoluteMouseMode) {
                            // NB: view may be null, but we can unconditionally use streamView because we don't need to adjust
                            // relative axis deltas for the position of the streamView within the parent's coordinate system.
                            conn.sendMouseMoveAsMousePosition(deltaX, deltaY, (short)streamView.getWidth(), (short)streamView.getHeight());
                        }
                        else {
                            conn.sendMouseMove(deltaX, deltaY);
                        }
                    }
                }
                else if ((eventSource & InputDevice.SOURCE_CLASS_POSITION) != 0) {
                    // If this input device is not associated with the view itself (like a trackpad),
                    // we'll convert the device-specific coordinates to use to send the cursor position.
                    // This really isn't ideal but it's probably better than nothing.
                    //
                    // Trackpad on newer versions of Android (Oreo and later) should be caught by the
                    // relative axes case above. If we get here, we're on an older version that doesn't
                    // support pointer capture.
                    InputDevice device = event.getDevice();
                    if (device != null) {
                        InputDevice.MotionRange xRange = device.getMotionRange(MotionEvent.AXIS_X, eventSource);
                        InputDevice.MotionRange yRange = device.getMotionRange(MotionEvent.AXIS_Y, eventSource);

                        // All touchpads coordinate planes should start at (0, 0)
                        if (xRange != null && yRange != null && xRange.getMin() == 0 && yRange.getMin() == 0) {
                            int xMax = (int)xRange.getMax();
                            int yMax = (int)yRange.getMax();

                            // Touchpads must be smaller than (65535, 65535)
                            if (xMax <= Short.MAX_VALUE && yMax <= Short.MAX_VALUE) {
                                conn.sendMousePosition((short)event.getX(), (short)event.getY(),
                                                       (short)xMax, (short)yMax);
                            }
                        }
                    }
                }
                else if (view != null && trySendPenEvent(view, event)) {
                    // If our host supports pen events, send it directly
                    return true;
                }
                else if (view != null) {
                    // Otherwise send absolute position based on the view for SOURCE_CLASS_POINTER
                    updateMousePosition(view, event);
                }

                if (event.getActionMasked() == MotionEvent.ACTION_SCROLL) {
                    // Send the vertical scroll packet
                    conn.sendMouseHighResScroll((short)(event.getAxisValue(MotionEvent.AXIS_VSCROLL) * 120));
                    conn.sendMouseHighResHScroll((short)(event.getAxisValue(MotionEvent.AXIS_HSCROLL) * 120));
                }

                if ((changedButtons & MotionEvent.BUTTON_PRIMARY) != 0) {
                    if ((buttonState & MotionEvent.BUTTON_PRIMARY) != 0) {
                        conn.sendMouseButtonDown(MouseButtonPacket.BUTTON_LEFT);
                    }
                    else {
                        conn.sendMouseButtonUp(MouseButtonPacket.BUTTON_LEFT);
                    }
                }

                // Mouse secondary or stylus primary is right click (stylus down is left click)
                if ((changedButtons & (MotionEvent.BUTTON_SECONDARY | MotionEvent.BUTTON_STYLUS_PRIMARY)) != 0) {
                    if ((buttonState & (MotionEvent.BUTTON_SECONDARY | MotionEvent.BUTTON_STYLUS_PRIMARY)) != 0) {
                        conn.sendMouseButtonDown(MouseButtonPacket.BUTTON_RIGHT);
                    }
                    else {
                        conn.sendMouseButtonUp(MouseButtonPacket.BUTTON_RIGHT);
                    }
                }

                // Mouse tertiary or stylus secondary is middle click
                if ((changedButtons & (MotionEvent.BUTTON_TERTIARY | MotionEvent.BUTTON_STYLUS_SECONDARY)) != 0) {
                    if ((buttonState & (MotionEvent.BUTTON_TERTIARY | MotionEvent.BUTTON_STYLUS_SECONDARY)) != 0) {
                        conn.sendMouseButtonDown(MouseButtonPacket.BUTTON_MIDDLE);
                    }
                    else {
                        conn.sendMouseButtonUp(MouseButtonPacket.BUTTON_MIDDLE);
                    }
                }

                if (prefConfig.mouseNavButtons) {
                    if ((changedButtons & MotionEvent.BUTTON_BACK) != 0) {
                        if ((buttonState & MotionEvent.BUTTON_BACK) != 0) {
                            conn.sendMouseButtonDown(MouseButtonPacket.BUTTON_X1);
                        }
                        else {
                            conn.sendMouseButtonUp(MouseButtonPacket.BUTTON_X1);
                        }
                    }

                    if ((changedButtons & MotionEvent.BUTTON_FORWARD) != 0) {
                        if ((buttonState & MotionEvent.BUTTON_FORWARD) != 0) {
                            conn.sendMouseButtonDown(MouseButtonPacket.BUTTON_X2);
                        }
                        else {
                            conn.sendMouseButtonUp(MouseButtonPacket.BUTTON_X2);
                        }
                    }
                }

                // Handle stylus presses
                if (event.getPointerCount() == 1 && event.getActionIndex() == 0) {
                    if (event.getActionMasked() == MotionEvent.ACTION_DOWN) {
                        if (event.getToolType(0) == MotionEvent.TOOL_TYPE_STYLUS) {
                            lastAbsTouchDownTime = event.getEventTime();
                            lastAbsTouchDownX = event.getX(0);
                            lastAbsTouchDownY = event.getY(0);

                            // Stylus is left click
                            conn.sendMouseButtonDown(MouseButtonPacket.BUTTON_LEFT);
                        } else if (event.getToolType(0) == MotionEvent.TOOL_TYPE_ERASER) {
                            lastAbsTouchDownTime = event.getEventTime();
                            lastAbsTouchDownX = event.getX(0);
                            lastAbsTouchDownY = event.getY(0);

                            // Eraser is right click
                            conn.sendMouseButtonDown(MouseButtonPacket.BUTTON_RIGHT);
                        }
                    }
                    else if (event.getActionMasked() == MotionEvent.ACTION_UP || event.getActionMasked() == MotionEvent.ACTION_CANCEL) {
                        if (event.getToolType(0) == MotionEvent.TOOL_TYPE_STYLUS) {
                            lastAbsTouchUpTime = event.getEventTime();
                            lastAbsTouchUpX = event.getX(0);
                            lastAbsTouchUpY = event.getY(0);

                            // Stylus is left click
                            conn.sendMouseButtonUp(MouseButtonPacket.BUTTON_LEFT);
                        } else if (event.getToolType(0) == MotionEvent.TOOL_TYPE_ERASER) {
                            lastAbsTouchUpTime = event.getEventTime();
                            lastAbsTouchUpX = event.getX(0);
                            lastAbsTouchUpY = event.getY(0);

                            // Eraser is right click
                            conn.sendMouseButtonUp(MouseButtonPacket.BUTTON_RIGHT);
                        }
                    }
                }

                lastButtonState = buttonState;
            }
            // This case is for fingers
            else
            {
                if (gamepadLayoutEditorOverlay != null && gamepadLayoutEditorOverlay.isOpen()) {
                    return true;
                }

                if (virtualController != null &&
                        (virtualController.isEditingLayout() ||
                         virtualController.getControllerMode() == VirtualController.ControllerMode.MoveButtons ||
                         virtualController.getControllerMode() == VirtualController.ControllerMode.ResizeButtons)) {
                    // Ignore presses when the virtual controller is being configured
                    return true;
                }

                if (sidebarOverlay != null && sidebarOverlay.isOpen()) {
                    return true;
                }

                int masked = event.getActionMasked();
                if (masked == MotionEvent.ACTION_DOWN || masked == MotionEvent.ACTION_POINTER_DOWN) {
                    activeFingerCount = event.getPointerCount();
                } else if (masked == MotionEvent.ACTION_UP || masked == MotionEvent.ACTION_POINTER_UP) {
                    activeFingerCount = Math.max(0, event.getPointerCount() - 1);
                } else if (masked == MotionEvent.ACTION_CANCEL) {
                    activeFingerCount = 0;
                }

                if (waitForAllFingersUp) {
                    if ((masked == MotionEvent.ACTION_UP && event.getPointerCount() == 1)
                            || masked == MotionEvent.ACTION_CANCEL) {
                        waitForAllFingersUp = false;
                        resetLocalGestureState(masked == MotionEvent.ACTION_CANCEL ? event : null);
                    }
                    return true;
                }

                // Route through gesture state machine: ACTION_CANCEL, OSC deadzone swallowing,
                // suppression, native touch, 3-finger tap, 2-finger pinch/pan, and stable TouchContext slots.
                boolean oscVisibleAndActive = virtualController != null && virtualController.isActiveAndVisible();
                boolean oscHasActiveTouches = oscVisibleAndActive && virtualController.hasActiveTouches();
                int actionIndex = event.getActionIndex();
                int actionPointerId = event.getPointerId(actionIndex);
                boolean isActionPointerInOscZone = (masked == MotionEvent.ACTION_DOWN || masked == MotionEvent.ACTION_POINTER_DOWN)
                        && oscVisibleAndActive
                        && isEventPointInOscZone(view, event, actionIndex);
                boolean isCanceledFlag = Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU
                        && (event.getFlags() & MotionEvent.FLAG_CANCELED) != 0;
                boolean nativeTouchMode = prefConfig.touchMode == PreferenceConfiguration.TOUCH_MODE_NATIVE
                        && !nativeTouchFallbackToAbsolute;
                int unswallowedPointerCount = countUnswallowedPointers(event);

                StreamTouchGestureStateMachine.StepResult step = touchGestureStateMachine.onFingerEvent(
                        masked,
                        event.getPointerCount(),
                        actionPointerId,
                        event.getEventTime(),
                        isCanceledFlag,
                        isActionPointerInOscZone,
                        oscHasActiveTouches,
                        !prefConfig.touchscreenTrackpad,
                        nativeTouchMode,
                        unswallowedPointerCount,
                        THREE_FINGER_TAP_THRESHOLD);

                if (step.shouldCancelScaleDetector) {
                    cancelScaleGestureDetector(masked == MotionEvent.ACTION_CANCEL ? event : null);
                }

                if (step.route == StreamTouchGestureStateMachine.Route.CANCEL_ALL) {
                    cancelAllTouches();
                    return true;
                }

                if (step.route == StreamTouchGestureStateMachine.Route.NATIVE_TOUCH) {
                    if (handleNativeMultiTouchEvent(view, event)) {
                        return true;
                    }
                    // Host rejected native touch -> continue with absolute fallback
                    step = touchGestureStateMachine.continueAfterNativeTouchFallback(
                            masked,
                            event.getPointerCount(),
                            event.getEventTime(),
                            isCanceledFlag,
                            oscHasActiveTouches,
                            !prefConfig.touchscreenTrackpad,
                            countUnswallowedPointers(event),
                            THREE_FINGER_TAP_THRESHOLD,
                            false);
                    if (step.shouldCancelScaleDetector) {
                        cancelScaleGestureDetector(null);
                    }
                }

                if (step.shouldCancelTouches) {
                    cancelAllTouches();
                }

                if (step.route == StreamTouchGestureStateMachine.Route.CONSUMED) {
                    return true;
                }

                if (step.route == StreamTouchGestureStateMachine.Route.TRIGGER_KEYBOARD) {
                    toggleKeyboard();
                    return true;
                }

                if (step.route == StreamTouchGestureStateMachine.Route.TWO_FINGER_GESTURE) {
                    if (step.shouldReanchorTwoFingerFocus) {
                        float fx = (event.getX(0) + event.getX(1)) * 0.5f;
                        float fy = (event.getY(0) + event.getY(1)) * 0.5f;
                        touchGestureStateMachine.anchorTwoFingerFocus(fx, fy);
                    }
                    if (scaleGestureDetector != null) {
                        scaleGestureDetector.onTouchEvent(event);
                    }
                    if (masked == MotionEvent.ACTION_MOVE) {
                        float fx = (event.getX(0) + event.getX(1)) * 0.5f;
                        float fy = (event.getY(0) + event.getY(1)) * 0.5f;
                        if (touchGestureStateMachine.computeTwoFingerPanDelta(
                                fx, fy, streamZoomScale, pinchTouchSlopPx, twoFingerPanDelta)) {
                            streamPanX += twoFingerPanDelta[0];
                            streamPanY += twoFingerPanDelta[1];
                            applyStreamZoomAndPan();
                        }
                    }
                    return true;
                }

                // Route.TOUCH_CONTEXT: stable pointer-ID-to-slot routing
                switch (masked)
                {
                case MotionEvent.ACTION_POINTER_DOWN:
                case MotionEvent.ACTION_DOWN: {
                    int slot = touchGestureStateMachine.allocateSlotForPointer(actionPointerId);
                    if (slot < 0) {
                        return true;
                    }
                    TouchContext context = getTouchContext(slot);
                    if (context == null) {
                        return false;
                    }
                    int activeSlotCount = touchGestureStateMachine.getActiveSlotCount();
                    for (TouchContext touchContext : touchContextMap) {
                        touchContext.setPointerCount(activeSlotCount);
                    }
                    int[] mapped = mapToStreamViewCoords(view, event.getX(actionIndex), event.getY(actionIndex));
                    context.touchDownEvent(mapped[0], mapped[1], event.getEventTime(), true);
                    break;
                }
                case MotionEvent.ACTION_POINTER_UP:
                case MotionEvent.ACTION_UP: {
                    int slot = touchGestureStateMachine.releaseSlotForPointer(actionPointerId);
                    if (slot >= 0) {
                        TouchContext context = getTouchContext(slot);
                        if (context != null) {
                            if (isCanceledFlag) {
                                context.cancelTouch();
                            } else {
                                int[] mapped = mapToStreamViewCoords(view, event.getX(actionIndex), event.getY(actionIndex));
                                context.touchUpEvent(mapped[0], mapped[1], event.getEventTime());
                            }

                            int remainingSlots = touchGestureStateMachine.getActiveSlotCount();
                            for (TouchContext touchContext : touchContextMap) {
                                touchContext.setPointerCount(remainingSlots);
                            }

                            if (slot == 0 && remainingSlots > 0 && !context.isCancelled()) {
                                int promotedPid = touchGestureStateMachine.promoteSecondarySlotToPrimary();
                                if (promotedPid != StreamTouchGestureStateMachine.INVALID_POINTER_ID) {
                                    TouchContext secondaryCtx = getTouchContext(1);
                                    if (secondaryCtx != null) {
                                        secondaryCtx.cancelTouch();
                                    }
                                    int promotedIdx = event.findPointerIndex(promotedPid);
                                    if (promotedIdx >= 0) {
                                        int[] nextMapped = mapToStreamViewCoords(
                                                view, event.getX(promotedIdx), event.getY(promotedIdx));
                                        context.touchDownEvent(
                                                nextMapped[0],
                                                nextMapped[1],
                                                event.getEventTime(),
                                                false);
                                    } else {
                                        touchGestureStateMachine.releaseSlotForPointer(promotedPid);
                                    }
                                }
                            }
                        }
                    }
                    if (masked == MotionEvent.ACTION_UP) {
                        touchGestureStateMachine.clearTouchSlots();
                    }
                    break;
                }
                case MotionEvent.ACTION_MOVE:
                    // Process historical events per stably-bound touch slot
                    for (int i = 0; i < event.getHistorySize(); i++) {
                        for (int s = 0; s < touchContextMap.length; s++) {
                            int pid = touchGestureStateMachine.getPointerIdForSlot(s);
                            if (pid == StreamTouchGestureStateMachine.INVALID_POINTER_ID) {
                                continue;
                            }
                            int idx = event.findPointerIndex(pid);
                            if (idx >= 0) {
                                int[] histMapped = mapToStreamViewCoords(
                                        view,
                                        event.getHistoricalX(idx, i),
                                        event.getHistoricalY(idx, i));
                                touchContextMap[s].touchMoveEvent(
                                        histMapped[0],
                                        histMapped[1],
                                        event.getHistoricalEventTime(i));
                            }
                        }
                    }

                    // Process current values per stably-bound touch slot
                    for (int s = 0; s < touchContextMap.length; s++) {
                        int pid = touchGestureStateMachine.getPointerIdForSlot(s);
                        if (pid == StreamTouchGestureStateMachine.INVALID_POINTER_ID) {
                            continue;
                        }
                        int idx = event.findPointerIndex(pid);
                        if (idx >= 0) {
                            int[] curMapped = mapToStreamViewCoords(
                                    view,
                                    event.getX(idx),
                                    event.getY(idx));
                            touchContextMap[s].touchMoveEvent(
                                    curMapped[0],
                                    curMapped[1],
                                    event.getEventTime());
                        }
                    }
                    break;
                default:
                    return false;
                }
            }

            // Handled a known source
            return true;
        }

        // Unknown class
        return false;
    }

    @Override
    public boolean onGenericMotionEvent(MotionEvent event) {
        if (isOverlayBlockingStreamInput()) {
            return super.onGenericMotionEvent(event);
        }
        return handleMotionEvent(null, event) || super.onGenericMotionEvent(event);
    }

    private void updateMousePosition(View touchedView, MotionEvent event) {
        // X and Y are already relative to the provided view object
        float eventX, eventY;

        // For our StreamView itself, we can use the coordinates unmodified.
        if (touchedView == streamView) {
            eventX = event.getX(0);
            eventY = event.getY(0);
        }
        else {
            // For the containing background view, we must subtract the origin
            // of the StreamView to get video-relative coordinates.
            eventX = event.getX(0) - streamView.getX();
            eventY = event.getY(0) - streamView.getY();
        }

        if (event.getPointerCount() == 1 && event.getActionIndex() == 0 &&
                (event.getToolType(0) == MotionEvent.TOOL_TYPE_ERASER ||
                event.getToolType(0) == MotionEvent.TOOL_TYPE_STYLUS))
        {
            switch (event.getActionMasked()) {
                case MotionEvent.ACTION_DOWN:
                case MotionEvent.ACTION_HOVER_ENTER:
                case MotionEvent.ACTION_HOVER_EXIT:
                case MotionEvent.ACTION_HOVER_MOVE:
                    if (event.getEventTime() - lastAbsTouchUpTime <= STYLUS_UP_DEAD_ZONE_DELAY &&
                            Math.sqrt(Math.pow(eventX - lastAbsTouchUpX, 2) + Math.pow(eventY - lastAbsTouchUpY, 2)) <= STYLUS_UP_DEAD_ZONE_RADIUS) {
                        // Enforce a small deadzone between touch up and hover or touch down to allow more precise double-clicking
                        return;
                    }
                    break;

                case MotionEvent.ACTION_MOVE:
                case MotionEvent.ACTION_UP:
                    if (event.getEventTime() - lastAbsTouchDownTime <= STYLUS_DOWN_DEAD_ZONE_DELAY &&
                            Math.sqrt(Math.pow(eventX - lastAbsTouchDownX, 2) + Math.pow(eventY - lastAbsTouchDownY, 2)) <= STYLUS_DOWN_DEAD_ZONE_RADIUS) {
                        // Enforce a small deadzone between touch down and move or touch up to allow more precise double-clicking
                        return;
                    }
                    break;
            }
        }

        // We may get values slightly outside our view region on ACTION_HOVER_ENTER and ACTION_HOVER_EXIT.
        // Normalize these to the view size. We can't just drop them because we won't always get an event
        // right at the boundary of the view, so dropping them would result in our cursor never really
        // reaching the sides of the screen.
        eventX = Math.min(Math.max(eventX, 0), streamView.getWidth());
        eventY = Math.min(Math.max(eventY, 0), streamView.getHeight());

        if (conn != null) {
            conn.sendMousePosition((short)eventX, (short)eventY, (short)streamView.getWidth(), (short)streamView.getHeight());
        }
    }

    @Override
    public boolean onGenericMotion(View view, MotionEvent event) {
        if (isOverlayBlockingStreamInput()) {
            return false;
        }
        return handleMotionEvent(view, event);
    }

    @SuppressLint("ClickableViewAccessibility")
    @Override
    public boolean onTouch(View view, MotionEvent event) {
        if (event.getAction() == MotionEvent.ACTION_DOWN) {
            // Tell the OS not to buffer input events for us
            //
            // NB: This is still needed even when we call the newer requestUnbufferedDispatch()!
            view.requestUnbufferedDispatch(event);
        }

        return handleMotionEvent(view, event);
    }

    @Override
    public void stageStarting(final String stage) {
        runOnUiThread(new Runnable() {
            @Override
            public void run() {
                if (spinner != null) {
                    spinner.setMessage(getResources().getString(R.string.conn_starting) + " " + stage);
                }
            }
        });
    }

    @Override
    public void stageComplete(String stage) {
    }

    private void stopConnection() {
        connectionGeneration++;
        connectionLaunchCancelled.set(true);
        stopDirectUpgradeObservation(true);
        cancelAllTouches();
        releaseLockedModifiers();
        if (utf8TextSender != null) {
            utf8TextSender.cancelPending();
        }
        if (manualVideoController != null) {
            manualVideoController.cancel();
            manualVideoController = null;
        }
        stopClipboardSync();
        stopMicForwarding();
        if (connecting || connected) {
            connecting = connected = false;
            updatePipAutoEnter();

            if (controllerHandler != null) {
                controllerHandler.stop();
            }

            // Update GameManager state to indicate we're no longer in game
            UiHelper.notifyStreamEnded(this);

            // Stop may take a few hundred ms to do some network I/O to tell
            // the server we're going away and clean up. Let it run in a separate
            // thread to keep things smooth for the UI. Inside moonlight-common,
            // we prevent another thread from starting a connection before and
            // during the process of stopping this one.
            final NvConnection connToStop = conn;
            conn = null;
            if (connToStop != null) {
                new Thread() {
                    public void run() {
                        connToStop.stop();
                    }
                }.start();
            }
        } else {
            conn = null;
        }
    }

    @Override
    public void stageFailed(final String stage, final int portFlags, final int errorCode) {
        handleStageFailedForGen(connectionGeneration, stage, portFlags, errorCode);
    }

    private void handleStageFailedForGen(final int gen, final String stage, final int portFlags, final int errorCode) {
        if (gen != connectionGeneration) {
            return;
        }
        if (backgroundStateMachine.shouldSuppressDisconnectError()) {
            runOnUiThread(() -> {
                if (gen == connectionGeneration) {
                    handleBackgroundStageFailure(stage, errorCode);
                }
            });
            return;
        }

        // Perform a connection test if the failure could be due to a blocked port
        // This does network I/O, so don't do it on the main thread.
        final int portTestResult = MoonBridge.testClientConnectivity(ServerHelper.CONNECTION_TEST_SERVER, 443, portFlags);

        runOnUiThread(new Runnable() {
            @Override
            public void run() {
                if (gen != connectionGeneration) {
                    return;
                }
                if (spinner != null) {
                    spinner.dismiss();
                    spinner = null;
                }

                if (backgroundStateMachine.shouldSuppressDisconnectError()) {
                    handleBackgroundStageFailure(stage, errorCode);
                    return;
                }

                if (backgroundStateMachine.getState() == StreamBackgroundStateMachine.State.RESUMING) {
                    LimeLog.severe("Auto-resume stage " + stage + " failed: " + errorCode);
                    String errText = getResources().getString(R.string.conn_error_msg) + " " + stage + " (error " + errorCode + ")";
                    handleTier2ResumeError(errText, true);
                    return;
                }

                if (!displayedFailureDialog) {
                    displayedFailureDialog = true;
                    backgroundStateMachine.onUserExit();
                    LimeLog.severe(stage + " failed: " + errorCode);

                    // If video initialization failed and the surface is still valid, display extra information for the user
                    if (stage.contains("video") && streamView.getHolder().getSurface().isValid()) {
                        Toast.makeText(Game.this, getResources().getText(R.string.video_decoder_init_failed), Toast.LENGTH_LONG).show();
                    }

                    String dialogText = getResources().getString(R.string.conn_error_msg) + " " + stage +" (error "+errorCode+")";

                    if (portFlags != 0) {
                        dialogText += "\n\n" + getResources().getString(R.string.check_ports_msg) + "\n" +
                                MoonBridge.stringifyPortFlags(portFlags, "\n");
                    }

                    if (portTestResult != MoonBridge.ML_TEST_RESULT_INCONCLUSIVE && portTestResult != 0)  {
                        dialogText += "\n\n" + getResources().getString(R.string.nettest_text_blocked);
                    }

                    Dialog.displayDialog(Game.this, getResources().getString(R.string.conn_error_title), dialogText, true);
                }
            }
        });
    }

    @Override
    public void connectionTerminated(final int errorCode) {
        handleConnectionTerminatedForGen(connectionGeneration, errorCode);
    }

    private void handleConnectionTerminatedForGen(final int gen, final int errorCode) {
        if (gen != connectionGeneration) {
            return;
        }
        if (backgroundStateMachine.shouldSuppressDisconnectError()) {
            runOnUiThread(() -> {
                if (gen == connectionGeneration) {
                    handleBackgroundConnectionTerminated(errorCode);
                }
            });
            return;
        }

        // Perform a connection test if the failure could be due to a blocked port
        // This does network I/O, so don't do it on the main thread.
        final int portFlags = MoonBridge.getPortFlagsFromTerminationErrorCode(errorCode);
        final int portTestResult = MoonBridge.testClientConnectivity(ServerHelper.CONNECTION_TEST_SERVER,443, portFlags);

        runOnUiThread(new Runnable() {
            @Override
            public void run() {
                if (gen != connectionGeneration) {
                    return;
                }
                if (backgroundStateMachine.shouldSuppressDisconnectError()) {
                    handleBackgroundConnectionTerminated(errorCode);
                    return;
                }

                if (backgroundStateMachine.getState() == StreamBackgroundStateMachine.State.RESUMING) {
                    LimeLog.severe("Auto-resume connection terminated: " + errorCode);
                    handleTier2ResumeError(getResources().getString(R.string.sl_bg_reconnect_failed), true);
                    return;
                }

                // Let the display go to sleep now
                getWindow().clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);

                // Stop processing controller input
                controllerHandler.stop();

                // Ungrab input
                setInputGrabState(false);

                if (!displayedFailureDialog) {
                    displayedFailureDialog = true;
                    backgroundStateMachine.onConnectionTerminated(errorCode == MoonBridge.ML_ERROR_GRACEFUL_TERMINATION);
                    LimeLog.severe("Connection terminated: " + errorCode);
                    stopConnection();

                    // Display the error dialog if it was an unexpected termination.
                    // Otherwise, just finish the activity immediately.
                    if (errorCode != MoonBridge.ML_ERROR_GRACEFUL_TERMINATION) {
                        String message;

                        if (portTestResult != MoonBridge.ML_TEST_RESULT_INCONCLUSIVE && portTestResult != 0) {
                            // If we got a blocked result, that supersedes any other error message
                            message = getResources().getString(R.string.nettest_text_blocked);
                        }
                        else {
                            switch (errorCode) {
                                case MoonBridge.ML_ERROR_NO_VIDEO_TRAFFIC:
                                    message = getResources().getString(R.string.no_video_received_error);
                                    break;

                                case MoonBridge.ML_ERROR_NO_VIDEO_FRAME:
                                    message = getResources().getString(R.string.no_frame_received_error);
                                    break;

                                case MoonBridge.ML_ERROR_UNEXPECTED_EARLY_TERMINATION:
                                case MoonBridge.ML_ERROR_PROTECTED_CONTENT:
                                    message = getResources().getString(R.string.early_termination_error);
                                    break;

                                case MoonBridge.ML_ERROR_FRAME_CONVERSION:
                                    message = getResources().getString(R.string.frame_conversion_error);
                                    break;

                                default:
                                    String errorCodeString;
                                    // We'll assume large errors are hex values
                                    if (Math.abs(errorCode) > 1000) {
                                        errorCodeString = Integer.toHexString(errorCode);
                                    }
                                    else {
                                        errorCodeString = Integer.toString(errorCode);
                                    }
                                    message = getResources().getString(R.string.conn_terminated_msg) + "\n\n" +
                                            getResources().getString(R.string.error_code_prefix) + " " + errorCodeString;
                                    break;
                            }
                        }

                        if (portFlags != 0) {
                            message += "\n\n" + getResources().getString(R.string.check_ports_msg) + "\n" +
                                    MoonBridge.stringifyPortFlags(portFlags, "\n");
                        }

                        Dialog.displayDialog(Game.this, getResources().getString(R.string.conn_terminated_title),
                                message, true);
                    }
                    else {
                        finish();
                    }
                }
            }
        });
    }

    @Override
    public void connectionStatusUpdate(final int connectionStatus) {
        runOnUiThread(new Runnable() {
            @Override
            public void run() {
                if (prefConfig.disableWarnings) {
                    return;
                }

                if (connectionStatus == MoonBridge.CONN_STATUS_POOR) {
                    if (getActiveBitrateKbps() > 5000) {
                        notificationOverlayView.setText(getResources().getString(R.string.slow_connection_msg));
                    }
                    else {
                        notificationOverlayView.setText(getResources().getString(R.string.poor_connection_msg));
                    }

                    requestedNotificationOverlayVisibility = View.VISIBLE;
                }
                else if (connectionStatus == MoonBridge.CONN_STATUS_OKAY) {
                    requestedNotificationOverlayVisibility = View.GONE;
                }

                if (!isHidingOverlays) {
                    notificationOverlayView.setVisibility(requestedNotificationOverlayVisibility);
                }
            }
        });
    }

    @Override
    public void connectionStarted() {
        handleConnectionStartedForGen(connectionGeneration);
    }

    private void handleConnectionStartedForGen(final int gen) {
        if (gen != connectionGeneration) {
            return;
        }
        runOnUiThread(new Runnable() {
            @Override
            public void run() {
                if (gen != connectionGeneration) {
                    return;
                }
                if (spinner != null) {
                    spinner.dismiss();
                    spinner = null;
                }

                if (backgroundStateMachine.shouldSuppressDisconnectError()) {
                    // Activity moved to background right as connection established; stop cleanly.
                    return;
                }

                hideResumeOverlay();
                backgroundStateMachine.onConnectionStarted();

                connected = true;
                connecting = false;
                updatePipAutoEnter();

                if (virtualController != null && prefConfig.onscreenController
                        && prefConfig.touchscreenTrackpad && !isHidingOverlays) {
                    virtualController.show();
                    bringSideLanternOverlaysToFront();
                }

                // Hide the mouse cursor now after a short delay.
                // Doing it before dismissing the spinner seems to be undone
                // when the spinner gets displayed. On Android Q, even now
                // is too early to capture. We will delay a second to allow
                // the spinner to dismiss before capturing.
                mainHandler.postDelayed(new Runnable() {
                    @Override
                    public void run() {
                        if (backgroundStateMachine.getState() == StreamBackgroundStateMachine.State.ACTIVE
                                && !isFinishing() && !isDestroyed()) {
                            setInputGrabState(true);
                        }
                    }
                }, 500);

                // Keep the display on
                getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);

                // Update GameManager state to indicate we're in game
                UiHelper.notifyStreamConnected(Game.this);

                // Start live manual-video controller when host supports it
                startManualVideoController();
                startClipboardSync();
                startMicForwarding();
                startDirectUpgradeObservationIfNeeded();

                hideSystemUi(1000);
            }
        });

        // Report this shortcut being used (off the main thread to prevent ANRs)
        ComputerDetails computer = new ComputerDetails();
        computer.name = pcName;
        computer.uuid = Game.this.getIntent().getStringExtra(EXTRA_PC_UUID);
        ShortcutHelper shortcutHelper = new ShortcutHelper(this);
        shortcutHelper.reportComputerShortcutUsed(computer);
        if (appName != null) {
            // This may be null if launched from the "Resume Session" PC context menu item
            shortcutHelper.reportGameLaunched(computer, app);
        }
    }

    @Override
    public void displayMessage(final String message) {
        runOnUiThread(new Runnable() {
            @Override
            public void run() {
                if (backgroundStateMachine.shouldSuppressDisconnectError()) {
                    return;
                }
                Toast.makeText(Game.this, message, Toast.LENGTH_LONG).show();
            }
        });
    }

    @Override
    public void displayTransientMessage(final String message) {
        if (!prefConfig.disableWarnings) {
            runOnUiThread(new Runnable() {
                @Override
                public void run() {
                    if (backgroundStateMachine.shouldSuppressDisconnectError()) {
                        return;
                    }
                    Toast.makeText(Game.this, message, Toast.LENGTH_LONG).show();
                }
            });
        }
    }

    @Override
    public void rumble(short controllerNumber, short lowFreqMotor, short highFreqMotor) {
        LimeLog.info(String.format((Locale)null, "Rumble on gamepad %d: %04x %04x", controllerNumber, lowFreqMotor, highFreqMotor));

        controllerHandler.handleRumble(controllerNumber, lowFreqMotor, highFreqMotor);
    }

    @Override
    public void rumbleTriggers(short controllerNumber, short leftTrigger, short rightTrigger) {
        LimeLog.info(String.format((Locale)null, "Rumble on gamepad triggers %d: %04x %04x", controllerNumber, leftTrigger, rightTrigger));

        controllerHandler.handleRumbleTriggers(controllerNumber, leftTrigger, rightTrigger);
    }

    @Override
    public void setHdrMode(boolean enabled, byte[] hdrMetadata) {
        LimeLog.info("Display HDR mode: " + (enabled ? "enabled" : "disabled"));
        if (decoderRenderer != null) {
            decoderRenderer.setHdrMode(enabled, hdrMetadata);
        }
    }

    @Override
    public void setMotionEventState(short controllerNumber, byte motionType, short reportRateHz) {
        controllerHandler.handleSetMotionEventState(controllerNumber, motionType, reportRateHz);
    }

    @Override
    public void setControllerLED(short controllerNumber, byte r, byte g, byte b) {
        controllerHandler.handleSetControllerLED(controllerNumber, r, g, b);
    }

    @Override
    public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {
        if (!surfaceCreated) {
            throw new IllegalStateException("Surface changed before creation!");
        }
        activeSurfaceHolder = holder;

        if (!attemptedConnection
                && backgroundStateMachine.getState() == StreamBackgroundStateMachine.State.CONNECTING
                && conn != null
                && !pendingGraceMediaResume
                && !pendingAutoResumeLaunch
                && !isFinishing()
                && !isDestroyed()) {
            attemptedConnection = true;
            connecting = true;

            // Update GameManager state to indicate we're "loading" while connecting
            UiHelper.notifyStreamConnecting(Game.this);

            decoderRenderer.setRenderTarget(holder);
            startConnectionWithOverlayPreLaunchCheck(++connectionGeneration);
        } else if (pendingGraceMediaResume) {
            completeGraceMediaResume(holder);
        } else if (pendingAutoResumeLaunch) {
            launchTier2AutoResume(holder);
        }
    }

    private void startConnectionWithOverlayPreLaunchCheck(final int gen) {
        final NvConnection targetConn = conn;
        if (targetConn == null) {
            return;
        }
        connectionLaunchCancelled.set(false);
        final NetworkRouter router = NetworkRouter.getInstance(this);
        final String targetIp = remoteTargetIp;
        final MeshRoute route = router.getHostRoute(hostPcUuid);
        final MeshProvider provider = router.resolveProviderForHostTarget(hostPcUuid, targetIp);
        final boolean isOverlayRoute = isOverlayRouteForResume(
                isRemoteRoute,
                route,
                provider != null && provider.isEnabled(),
                targetIp != null && !targetIp.isEmpty() && provider != null
                        && (provider.isOverlayAddress(targetIp)
                            || router.isOverlayAddressForHost(hostPcUuid, targetIp)));

        if (!isOverlayRoute || provider == null || provider.getPhase() != MeshRoute.Phase.RUNNING) {
            audioRenderer = new AndroidAudioRenderer(Game.this, prefConfig.enableAudioFx);
            targetConn.start(audioRenderer, decoderRenderer, new GenerationConnectionListener(gen));
            return;
        }

        String currentMode = router.getConnectionModeForHost(hostPcUuid, targetIp);
        if (MeshRoute.MODE_DIRECT.equals(currentMode)) {
            audioRenderer = new AndroidAudioRenderer(Game.this, prefConfig.enableAudioFx);
            targetConn.start(audioRenderer, decoderRenderer, new GenerationConnectionListener(gen));
            return;
        }

        // Bounded pre-launch direct wait runs on a background thread (never UI main thread).
        // Final lifecycle verification and conn.start() are serialized back onto the UI thread
        // so they cannot race with onStop() / stopConnection() / surfaceDestroyed().
        new Thread(() -> {
            final String finalMode = router.waitForDirect(
                    hostPcUuid, targetIp, TailscaleFastP2pHelper.PRE_LAUNCH_WAIT_DIRECT_MS);
            runOnUiThread(() -> {
                if (gen != connectionGeneration || connectionLaunchCancelled.get()
                        || isFinishing() || isDestroyed() || !surfaceCreated || conn != targetConn) {
                    return;
                }
                TailscaleFastP2pHelper.PreLaunchResult decision = relayBitrateSession.evaluatePreLaunch(
                        isOverlayRoute, finalMode, prefConfig.remoteBitrate);
                if (decision.capped) {
                    LimeLog.info("Overlay peer " + targetIp + " stayed on relay after pre-launch wait; "
                            + "capping session bitrate to " + decision.launchBitrateKbps
                            + " kbps (persisted target=" + decision.savedTargetRemoteBitrateKbps + " kbps)");
                    targetConn.setSessionBitrateKbps(decision.launchBitrateKbps);
                    Toast.makeText(Game.this, R.string.sl_ts_relay_bitrate_capped, Toast.LENGTH_SHORT).show();
                }
                audioRenderer = new AndroidAudioRenderer(Game.this, prefConfig.enableAudioFx);
                targetConn.start(audioRenderer, decoderRenderer, new GenerationConnectionListener(gen));
            });
        }, "SideLantern-DirectWait").start();
    }

    @Override
    public void surfaceCreated(SurfaceHolder holder) {
        float desiredFrameRate;

        surfaceCreated = true;
        activeSurfaceHolder = holder;

        // Android will pick the lowest matching refresh rate for a given frame rate value, so we want
        // to report the true FPS value if refresh rate reduction is enabled. We also report the true
        // FPS value if there's no suitable matching refresh rate. In that case, Android could try to
        // select a lower refresh rate that avoids uneven pull-down (ex: 30 Hz for a 60 FPS stream on
        // a display that maxes out at 50 Hz).
        if (mayReduceRefreshRate() || desiredRefreshRate < prefConfig.fps) {
            desiredFrameRate = prefConfig.fps;
        }
        else {
            // Otherwise, we will pretend that our frame rate matches the refresh rate we picked in
            // prepareDisplayForRendering(). This will usually be the highest refresh rate that our
            // frame rate evenly divides into, which ensures the lowest possible display latency.
            desiredFrameRate = desiredRefreshRate;
        }

        // Tell the OS about our frame rate to allow it to adapt the display refresh rate appropriately
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            // We want to change frame rate even if it's not seamless, since prepareDisplayForRendering()
            // will not set the display mode on S+ if it only differs by the refresh rate. It depends
            // on us to trigger the frame rate switch here.
            holder.getSurface().setFrameRate(desiredFrameRate,
                    Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE,
                    Surface.CHANGE_FRAME_RATE_ALWAYS);
        }
        else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            holder.getSurface().setFrameRate(desiredFrameRate,
                    Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE);
        }

        // Disable producer throttling on the underlying surface for reduced latency
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.CINNAMON_BUN) {
            holder.getSurface().setProducerThrottlingEnabled(false);
        }

        if (pendingGraceMediaResume
                || (backgroundStateMachine.getState() == StreamBackgroundStateMachine.State.ACTIVE
                    && decoderRenderer != null && decoderRenderer.isSurfacePaused())) {
            completeGraceMediaResume(holder);
        } else if (pendingAutoResumeLaunch) {
            launchTier2AutoResume(holder);
        }
    }

    @Override
    public void surfaceDestroyed(SurfaceHolder holder) {
        if (!surfaceCreated) {
            throw new IllegalStateException("Surface destroyed before creation!");
        }
        surfaceCreated = false;
        activeSurfaceHolder = null;

        if (!attemptedConnection) {
            return;
        }

        StreamBackgroundStateMachine.State bgState = backgroundStateMachine.getState();
        boolean realExit = isFinishing()
                || isChangingConfigurations()
                || isInPictureInPictureModeCompat()
                || bgState == StreamBackgroundStateMachine.State.EXITING;

        if (realExit) {
            connectionLaunchCancelled.set(true);
            // Let the decoder know immediately that the surface is gone
            if (decoderRenderer != null) {
                decoderRenderer.prepareForStop();
            }
            if (connected || connecting) {
                stopConnection();
            }
            return;
        }

        if (bgState == StreamBackgroundStateMachine.State.BACKGROUND_GRACE
                || bgState == StreamBackgroundStateMachine.State.ACTIVE) {
            // Tier 1 background grace (or pre-onStop surface loss): pause MediaCodec cleanly
            // WITHOUT tearing down NvConnection so returning within 20s resumes instantly!
            if (decoderRenderer != null) {
                decoderRenderer.pauseForSurfaceLoss();
            }
        } else if (bgState == StreamBackgroundStateMachine.State.CONNECTING
                || bgState == StreamBackgroundStateMachine.State.RESUMING) {
            // Surface was destroyed before onStop() while launching/resuming. Do NOT leave
            // connectionLaunchCancelled=true without transitioning the state machine; instead
            // serialize teardown via BACKGROUND_STOPPING with pendingForegroundResume=true so
            // either a new foreground Surface resumes cleanly or a subsequent onStop() suspends.
            if (decoderRenderer != null) {
                decoderRenderer.pauseForSurfaceLoss();
            }
            StreamBackgroundStateMachine.Action action = backgroundStateMachine.onSurfaceLostWhileConnecting();
            if (action == StreamBackgroundStateMachine.Action.STOP_CONNECTION) {
                if (bgState == StreamBackgroundStateMachine.State.RESUMING) {
                    showResumeOverlayReconnecting();
                }
                stopConnectionForBackgroundSuspend();
            }
        } else {
            if (decoderRenderer != null) {
                decoderRenderer.pauseForSurfaceLoss();
            }
        }
    }

    @Override
    public void mouseMove(int deltaX, int deltaY) {
        if (conn != null) {
            conn.sendMouseMove((short) deltaX, (short) deltaY);
        }
    }

    @Override
    public void mouseButtonEvent(int buttonId, boolean down) {
        if (conn == null) {
            return;
        }
        byte buttonIndex;

        switch (buttonId)
        {
        case EvdevListener.BUTTON_LEFT:
            buttonIndex = MouseButtonPacket.BUTTON_LEFT;
            break;
        case EvdevListener.BUTTON_MIDDLE:
            buttonIndex = MouseButtonPacket.BUTTON_MIDDLE;
            break;
        case EvdevListener.BUTTON_RIGHT:
            buttonIndex = MouseButtonPacket.BUTTON_RIGHT;
            break;
        case EvdevListener.BUTTON_X1:
            buttonIndex = MouseButtonPacket.BUTTON_X1;
            break;
        case EvdevListener.BUTTON_X2:
            buttonIndex = MouseButtonPacket.BUTTON_X2;
            break;
        default:
            LimeLog.warning("Unhandled button: "+buttonId);
            return;
        }

        if (down) {
            conn.sendMouseButtonDown(buttonIndex);
        }
        else {
            conn.sendMouseButtonUp(buttonIndex);
        }
    }

    @Override
    public void mouseVScroll(byte amount) {
        if (conn != null) {
            conn.sendMouseScroll(amount);
        }
    }

    @Override
    public void mouseHScroll(byte amount) {
        if (conn != null) {
            conn.sendMouseHScroll(amount);
        }
    }

    @Override
    public void keyboardEvent(boolean buttonDown, short keyCode) {
        if (conn == null) {
            return;
        }
        short keyMap = keyboardTranslator.translate(keyCode, -1);
        if (keyMap != 0) {
            // handleSpecialKeys() takes the Android keycode
            if (handleSpecialKeys(keyCode, buttonDown)) {
                return;
            }

            if (buttonDown) {
                conn.sendKeyboardInput(keyMap, KeyboardPacket.KEY_DOWN, getModifierState(keyCode), (byte)0);
            }
            else {
                conn.sendKeyboardInput(keyMap, KeyboardPacket.KEY_UP, getModifierState(keyCode), (byte)0);
            }
        }
    }

    @Override
    public void onSystemUiVisibilityChange(int visibility) {
        // Don't do anything if we're not connected
        if (!connected) {
            return;
        }

        // This flag is set for all devices
        if ((visibility & View.SYSTEM_UI_FLAG_FULLSCREEN) == 0) {
            hideSystemUi(2000);
        }
        else if ((visibility & View.SYSTEM_UI_FLAG_HIDE_NAVIGATION) == 0) {
            hideSystemUi(2000);
        }
    }

    @Override
    public void onPerfUpdate(final String text) {
        runOnUiThread(new Runnable() {
            @Override
            public void run() {
                performanceOverlayView.setText(text);
            }
        });
    }

    @Override
    public void onUsbPermissionPromptStarting() {
        // Disable PiP auto-enter while the USB permission prompt is on-screen. This prevents
        // us from entering PiP while the user is interacting with the OS permission dialog.
        suppressPipRefCount++;
        updatePipAutoEnter();
    }

    @Override
    public void onUsbPermissionPromptCompleted() {
        suppressPipRefCount--;
        updatePipAutoEnter();
    }

    @Override
    public boolean onKey(View view, int keyCode, KeyEvent keyEvent) {
        switch (keyEvent.getAction()) {
            case KeyEvent.ACTION_DOWN:
                return handleKeyDown(keyEvent);
            case KeyEvent.ACTION_UP:
                return handleKeyUp(keyEvent);
            case KeyEvent.ACTION_MULTIPLE:
                return handleKeyMultiple(keyEvent);
            default:
                return false;
        }
    }

    // =========================================================================
    // SideLantern in-stream overlays, live hot settings, manual video & keyboard
    // =========================================================================

    private void setupSideLanternOverlays() {
        rootOverlayContainer = (FrameLayout) streamView.getParent();

        utf8TextSender = new Utf8TextSender(new Utf8TextSender.Transport() {
            @Override
            public void sendUtf8Text(String chunk) {
                NvConnection c = conn;
                if (c != null) {
                    c.sendUtf8Text(chunk);
                }
            }

            @Override
            public void sendKeyboardInput(short keyCode, byte keyDirection, byte modifiers, byte flags) {
                NvConnection c = conn;
                if (c != null) {
                    c.sendKeyboardInput(keyCode, keyDirection, modifiers, flags);
                }
            }
        });

        composeModeEnabled = KeyboardInputModePrefs.isComposeModeEnabled(this);

        // 1x1 IME proxy view for reliable direct-mode soft keyboard + native voice dictation
        imeProxyView = new ImeProxyView(this);
        imeProxyView.setListener(new ImeProxyView.Listener() {
            @Override
            public void onCommitText(String text) {
                if (conn == null || text == null || text.isEmpty()) return;
                if ("\n".equals(text) || "\r".equals(text) || "\r\n".equals(text)) {
                    if (utf8TextSender != null) {
                        utf8TextSender.sendVirtualKeyTap(Utf8TextSender.VK_RETURN, lockedBarModifiers);
                    } else {
                        KeyboardShortcut.sendVirtualKeyTap(conn, Utf8TextSender.VK_RETURN, lockedBarModifiers);
                    }
                    if (imeProxyView != null) {
                        imeProxyView.resetBuffer();
                    }
                    return;
                }
                if (lockedBarModifiers != 0 && text.length() == 1) {
                    int vk = asciiToWinVk(text.charAt(0));
                    if (vk != 0) {
                        if (utf8TextSender != null) {
                            utf8TextSender.sendVirtualKeyTap(vk, lockedBarModifiers);
                        } else {
                            KeyboardShortcut.sendVirtualKeyTap(conn, vk, lockedBarModifiers);
                        }
                        if (imeProxyView != null) {
                            imeProxyView.resetBuffer();
                        }
                        return;
                    }
                }
                if (utf8TextSender != null) {
                    utf8TextSender.send(text, false);
                } else {
                    conn.sendUtf8Text(text);
                }
            }

            @Override
            public void onBackspace(int count) {
                if (conn == null || count <= 0) return;
                if (utf8TextSender != null) {
                    utf8TextSender.sendBackspaces(count, lockedBarModifiers);
                } else {
                    for (int i = 0; i < count; i++) {
                        KeyboardShortcut.sendVirtualKeyTap(conn, Utf8TextSender.VK_BACK, lockedBarModifiers);
                    }
                }
            }

            @Override
            public boolean onImeKeyEvent(KeyEvent event) {
                if (event.getAction() == KeyEvent.ACTION_DOWN) {
                    return handleKeyDown(event);
                } else if (event.getAction() == KeyEvent.ACTION_UP) {
                    return handleKeyUp(event);
                }
                return false;
            }
        });
        rootOverlayContainer.addView(imeProxyView, new FrameLayout.LayoutParams(1, 1));

        shortcutStore = new KeyboardShortcutStore(this);

        // Bottom IME-anchored dock stacking ComposeInputBar directly above KeyboardShortcutBar
        keyboardDockContainer = new LinearLayout(this);
        keyboardDockContainer.setOrientation(LinearLayout.VERTICAL);
        keyboardDockContainer.setClickable(true);
        keyboardDockContainer.setFocusable(false);
        keyboardDockContainer.setFocusableInTouchMode(false);
        keyboardDockContainer.setVisibility(View.GONE);

        composeInputBar = new ComposeInputBar(this);
        composeInputBar.setVisibility(composeModeEnabled ? View.VISIBLE : View.GONE);
        composeInputBar.setCallbacks((text, submitEnter) -> {
            NvConnection c = conn;
            if (c == null || text == null || text.isEmpty()) {
                return false;
            }
            if (utf8TextSender != null) {
                return utf8TextSender.send(text, submitEnter);
            }
            c.sendUtf8Text(text);
            return true;
        });
        keyboardDockContainer.addView(composeInputBar, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        // Keyboard shortcut bar docked directly below ComposeInputBar and above IME
        keyboardShortcutBar = new KeyboardShortcutBar(this, shortcutStore);
        keyboardShortcutBar.setComposeMode(composeModeEnabled);
        keyboardShortcutBar.setCallbacks(new KeyboardShortcutBar.Callbacks() {
            @Override
            public void onKeyPressed(int vkCode, int modifierFlag) {
                if (conn == null) return;
                if (modifierFlag != 0) {
                    handleBarModifierToggle(vkCode, modifierFlag);
                } else {
                    KeyboardShortcut.sendVirtualKeyTap(conn, vkCode, lockedBarModifiers);
                    if (imeProxyView != null) {
                        imeProxyView.resetBuffer();
                    }
                }
            }

            @Override
            public void onShortcutPressed(KeyboardShortcut shortcut) {
                if (conn == null || shortcut == null) return;
                releaseLockedModifiers();
                KeyboardShortcut.sendShortcut(conn, shortcut);
                if (imeProxyView != null) {
                    imeProxyView.resetBuffer();
                }
            }

            @Override
            public void onToggleInputMode() {
                toggleKeyboardInputMode();
            }

            @Override
            public void onDismissKeyboard() {
                hideSoftKeyboard();
            }
        });
        keyboardDockContainer.addView(keyboardShortcutBar, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, SideLanternTheme.dp(this, 48)));

        keyboardDockContainer.addOnLayoutChangeListener((v, l, t, r, b, ol, ot, or, ob) -> {
            if ((b - t) != (ob - ot)) {
                updateSettingsButtonBounds();
            }
        });

        FrameLayout.LayoutParams dockLp = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.BOTTOM);
        rootOverlayContainer.addView(keyboardDockContainer, dockLp);

        // Floating draggable gear settings button (hidden on TV — remote BACK/MENU opens sidebar)
        settingsButton = new StreamSettingsButton(this);
        settingsButton.setOnSettingsClickListener(this::openSidebarOverlay);
        if (isTelevision) {
            settingsButton.setVisibility(View.GONE);
        }
        rootOverlayContainer.addView(settingsButton);

        micStatusBadge = new MicStatusBadgeView(this);
        if (!isTelevision) {
            micStatusBadge.setOnClickListener(v -> {
                if (micForwarder != null) {
                    micForwarder.toggleMuteOrManual();
                }
            });
        }
        FrameLayout.LayoutParams micBadgeLp = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
                Gravity.TOP | Gravity.CENTER_HORIZONTAL);
        micBadgeLp.topMargin = SideLanternTheme.dp(this, 12);
        rootOverlayContainer.addView(micStatusBadge, micBadgeLp);

        // Right-edge sidebar overlay
        sidebarOverlay = new StreamSidebarOverlay(this, shortcutStore);
        sidebarOverlay.setHostPlatform(hostPlatform);
        sidebarOverlay.setRemoteRoute(isRemoteRoute);
        sidebarOverlay.updateControlState(
                prefConfig.touchMode,
                prefConfig.onscreenController,
                prefConfig.enablePerfOverlay);
        sidebarOverlay.setCallbacks(new StreamSidebarOverlay.Callbacks() {
            @Override
            public void onDismissed() {
                syncControllerOverlayBlocking(true);
                restoreStreamViewFocus();
                hideSystemUi(300);
            }

            @Override
            public void onExitStream() {
                exitStreamSession();
            }

            @Override
            public void onQuitAppAndExit() {
                quitAppAndExitStream();
            }

            @Override
            public void onRotateScreen() {
                int nextOrientation = StreamOrientationHelper.nextManualOrientation(
                        getResources().getConfiguration().orientation);
                manualOrientationOverride = nextOrientation;
                setRequestedOrientation(nextOrientation);
            }

            @Override
            public void onToggleKeyboard() {
                if (softKeyboardVisible) {
                    hideSoftKeyboard();
                } else {
                    if (sidebarOverlay != null) {
                        sidebarOverlay.dismiss();
                    }
                    showSoftKeyboard();
                }
            }

            @Override
            public void onResolutionSelected(int width, int height) {
                if (manualVideoController == null || !manualVideoController.isAvailable()) return;
                ManualVideoSettings cur = manualVideoController.getResponse().settings;
                ManualVideoSettings next = new ManualVideoSettings(width, height, cur.frameRate, cur.bitrate);
                manualVideoController.requestSettings(next, ManualVideoSettings.FIELD_RESOLUTION);
            }

            @Override
            public void onFrameRateSelected(int fps) {
                if (manualVideoController == null || !manualVideoController.isAvailable()) return;
                ManualVideoSettings cur = manualVideoController.getResponse().settings;
                ManualVideoSettings next = new ManualVideoSettings(cur.width, cur.height, fps, cur.bitrate);
                manualVideoController.requestSettings(next, ManualVideoSettings.FIELD_FRAMERATE);
            }

            @Override
            public void onBitrateTouchStarted() {
                mainHandler.removeCallbacks(directUpgradeDebounceRunnable);
                relayBitrateSession.onUserManualBitrateInteraction(0);
                stopDirectUpgradeObservation(false);
            }

            @Override
            public void onBitrateCommitted(int bitrateBudgetKbps) {
                mainHandler.removeCallbacks(directUpgradeDebounceRunnable);
                relayBitrateSession.onUserManualBitrateInteraction(bitrateBudgetKbps);
                stopDirectUpgradeObservation(false);
                if (isRemoteRoute) {
                    prefConfig.remoteBitrate = bitrateBudgetKbps;
                } else {
                    prefConfig.bitrate = bitrateBudgetKbps;
                }
                PreferenceConfiguration.saveLiveVideoSettings(
                        Game.this, null, null, null, bitrateBudgetKbps, isRemoteRoute);
                if (manualVideoController == null || !manualVideoController.isAvailable()) return;
                ManualVideoSettings cur = manualVideoController.getResponse().settings;
                manualVideoController.requestSettings(cur, ManualVideoSettings.FIELD_BITRATE, bitrateBudgetKbps);
            }

            @Override
            public void onTouchModeChanged(int touchMode) {
                applyTouchMode(touchMode);
            }

            @Override
            public void onOnScreenControlsChanged(boolean enabled) {
                applyOnScreenControls(enabled);
            }

            @Override
            public void onCustomizeGamepadLayout() {
                openGamepadLayoutEditor();
            }

            @Override
            public void onStatisticsOverlayChanged(boolean enabled) {
                applyStatisticsOverlay(enabled);
            }

            @Override
            public void onMicModeSelected(MicMode mode) {
                if (prefConfig != null) {
                    prefConfig.micForwardingMode = mode;
                }
                PreferenceConfiguration.saveMicForwardingMode(Game.this, mode);
                if (micForwarder != null) {
                    micForwarder.setMode(mode);
                }
            }

            @Override
            public void onMicToggleMuteOrManual() {
                if (micForwarder != null) {
                    micForwarder.toggleMuteOrManual();
                }
            }

            @Override
            public void onTriggerShortcut(KeyboardShortcut shortcut) {
                if (conn == null || shortcut == null) return;
                releaseLockedModifiers();
                KeyboardShortcut.sendShortcut(conn, shortcut);
            }

            @Override
            public void onShortcutEditorOpened() {
                hideSoftKeyboard();
            }
        });
        rootOverlayContainer.addView(sidebarOverlay, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));

        // Virtual gamepad layout editor overlay
        gamepadLayoutEditorOverlay = new VirtualControllerEditorOverlay(this);
        gamepadLayoutEditorOverlay.setCallbacks(saved -> {
            if (saved) {
                prefConfig.oscOpacity = PreferenceConfiguration.readPreferences(Game.this).oscOpacity;
            }
            if (settingsButton != null && !isHidingOverlays && !isTelevision) {
                settingsButton.setVisibility(View.VISIBLE);
            }
            bringSideLanternOverlaysToFront();
            hideSystemUi(300);
        });
        rootOverlayContainer.addView(gamepadLayoutEditorOverlay, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));

        setupResumeOverlay();

        // Touchscreen 2-finger pinch-zoom detector (only active in Touchscreen mode)
        pinchTouchSlopPx = ViewConfiguration.get(this).getScaledTouchSlop();
        scaleGestureDetector = new ScaleGestureDetector(this, new ScaleGestureDetector.SimpleOnScaleGestureListener() {
            @Override
            public boolean onScaleBegin(ScaleGestureDetector detector) {
                if (shouldSuppressPinchZoom()) {
                    return false;
                }
                touchGestureStateMachine.onScaleBegin(detector.getCurrentSpan());
                return true;
            }

            @Override
            public boolean onScale(ScaleGestureDetector detector) {
                if (shouldSuppressPinchZoom()) {
                    touchGestureStateMachine.onScaleEnd();
                    return false;
                }
                StreamTouchGestureStateMachine.ScaleStepResult scaleStep = touchGestureStateMachine.onScaleStep(
                        detector.getScaleFactor(),
                        detector.getCurrentSpan(),
                        detector.getPreviousSpan(),
                        pinchTouchSlopPx);
                if (!scaleStep.handled) {
                    return false;
                }
                if (scaleStep.appliedScaleFactor != 1.0f) {
                    float newScale = Math.max(1.0f, Math.min(4.0f, streamZoomScale * scaleStep.appliedScaleFactor));
                    if (newScale != streamZoomScale) {
                        streamZoomScale = newScale;
                        applyStreamZoomAndPan();
                    }
                }
                return true;
            }

            @Override
            public void onScaleEnd(ScaleGestureDetector detector) {
                touchGestureStateMachine.onScaleEnd();
            }
        });
        scaleGestureDetector.setQuickScaleEnabled(false);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            scaleGestureDetector.setStylusScaleEnabled(false);
        }

        // Position floating button, refresh OSC bounds & track IME visibility/height
        rootOverlayContainer.addOnLayoutChangeListener((v, l, t, r, b, ol, ot, or2, ob) -> {
            if ((r - l) != (or2 - ol) || (b - t) != (ob - ot)) {
                v.post(() -> {
                    updateSettingsButtonBounds();
                    if (virtualController != null) {
                        virtualController.onContainerSizeChanged();
                    }
                    if (gamepadLayoutEditorOverlay != null && gamepadLayoutEditorOverlay.isOpen()) {
                        gamepadLayoutEditorOverlay.onHostBoundsChanged();
                    }
                    if (sidebarOverlay != null) {
                        sidebarOverlay.updatePanelWidth();
                    }
                    bringSideLanternOverlaysToFront();
                });
            }
        });

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            rootOverlayContainer.setOnApplyWindowInsetsListener((v, insets) -> {
                int imeBottom = insets.getInsets(WindowInsets.Type.ime()).bottom;
                onImeHeightChanged(imeBottom);
                if (virtualController != null) {
                    rootOverlayContainer.post(() -> {
                        if (virtualController != null) {
                            virtualController.onContainerSizeChanged();
                        }
                        if (gamepadLayoutEditorOverlay != null && gamepadLayoutEditorOverlay.isOpen()) {
                            gamepadLayoutEditorOverlay.onHostBoundsChanged();
                        }
                    });
                }
                return insets;
            });
        } else {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                rootOverlayContainer.setOnApplyWindowInsetsListener((v, insets) -> {
                    if (virtualController != null) {
                        rootOverlayContainer.post(() -> {
                            if (virtualController != null) {
                                virtualController.onContainerSizeChanged();
                            }
                            if (gamepadLayoutEditorOverlay != null && gamepadLayoutEditorOverlay.isOpen()) {
                                gamepadLayoutEditorOverlay.onHostBoundsChanged();
                            }
                        });
                    }
                    return insets;
                });
            }
            rootOverlayContainer.getViewTreeObserver().addOnGlobalLayoutListener(new ViewTreeObserver.OnGlobalLayoutListener() {
                private final Rect visibleRect = new Rect();

                @Override
                public void onGlobalLayout() {
                    if (rootOverlayContainer == null) return;
                    rootOverlayContainer.getWindowVisibleDisplayFrame(visibleRect);
                    int screenH = rootOverlayContainer.getRootView().getHeight();
                    int diff = screenH - visibleRect.bottom;
                    int imeH = diff > SideLanternTheme.dp(Game.this, 100) ? diff : 0;
                    onImeHeightChanged(imeH);
                }
            });
        }

        rootOverlayContainer.post(this::updateSettingsButtonBounds);
    }

    private void rebuildTouchContexts() {
        if (conn == null) {
            for (int i = 0; i < touchContextMap.length; i++) {
                touchContextMap[i] = null;
            }
            return;
        }
        for (int i = 0; i < touchContextMap.length; i++) {
            if (!prefConfig.touchscreenTrackpad) {
                touchContextMap[i] = new AbsoluteTouchContext(conn, i, streamView);
            } else {
                touchContextMap[i] = new RelativeTouchContext(conn, i,
                        REFERENCE_HORIZ_RES, REFERENCE_VERT_RES,
                        streamView, prefConfig);
            }
        }
    }

    private void cancelAllTouches() {
        touchGestureStateMachine.clearTouchSlots();
        for (TouchContext ctx : touchContextMap) {
            if (ctx != null) {
                ctx.cancelTouch();
                ctx.setPointerCount(0);
            }
        }
        if (!activeNativeTouchPointers.isEmpty()) {
            activeNativeTouchPointers.clear();
            if (conn != null) {
                conn.sendTouchEvent(MoonBridge.LI_TOUCH_EVENT_CANCEL_ALL, 0,
                        0, 0, 0, 0, 0, MoonBridge.LI_ROT_UNKNOWN);
            }
        }
    }

    private void applyTouchMode(int touchMode) {
        if (prefConfig.touchMode == touchMode) {
            return;
        }
        boolean trackpadMode = (touchMode == PreferenceConfiguration.TOUCH_MODE_TRACKPAD);
        prefConfig.touchMode = touchMode;
        prefConfig.touchscreenTrackpad = trackpadMode;
        nativeTouchFallbackToAbsolute = false;

        // Cancel active gestures (both emulated and native touch) & block new touches until all fingers lift
        cancelAllTouches();
        resetLocalGestureState();
        if (activeFingerCount > 0) {
            waitForAllFingersUp = true;
        }

        // Reset touchscreen zoom/pan
        resetStreamZoom();

        // Rebuild touch contexts live without reconnecting or rebuilding decoder
        rebuildTouchContexts();

        // Toggle OSC availability (only available in touchpad mode)
        if (!trackpadMode) {
            if (gamepadLayoutEditorOverlay != null && gamepadLayoutEditorOverlay.isOpen()) {
                gamepadLayoutEditorOverlay.cancelAndClose();
            }
            if (virtualController != null) {
                virtualController.hide();
            }
        } else if (prefConfig.onscreenController) {
            ensureVirtualControllerVisible();
        }

        PreferenceConfiguration.saveLiveStreamControls(this, touchMode, null, null);
        if (sidebarOverlay != null) {
            sidebarOverlay.updateControlState(
                    prefConfig.touchMode,
                    prefConfig.onscreenController,
                    prefConfig.enablePerfOverlay);
        }
    }

    private void applyOnScreenControls(boolean enabled) {
        prefConfig.onscreenController = enabled;
        PreferenceConfiguration.saveLiveStreamControls(this, null, enabled, null);
        resetLocalGestureState();
        if (enabled && prefConfig.touchscreenTrackpad) {
            ensureVirtualControllerVisible();
        } else if (virtualController != null) {
            virtualController.hide();
        }
        if (sidebarOverlay != null) {
            sidebarOverlay.updateControlState(
                    prefConfig.touchMode,
                    prefConfig.onscreenController,
                    prefConfig.enablePerfOverlay);
        }
    }

    private void syncControllerOverlayBlocking(boolean clearState) {
        if (controllerHandler == null) {
            return;
        }
        boolean blocking = isOverlayBlockingStreamInput();
        if (blocking) {
            controllerHandler.setOverlayBlockingInput(true);
            if (clearState) {
                controllerHandler.clearInputState();
            }
        } else {
            if (clearState) {
                controllerHandler.clearInputState();
            }
            controllerHandler.setOverlayBlockingInput(false);
        }
    }

    private void openSidebarOverlay() {
        clearSwallowedBackOrMenuKey();
        cancelAllTouches();
        hideSoftKeyboard();
        if (manualVideoController != null && manualVideoController.canRetryRefresh()) {
            manualVideoController.refresh();
        }
        if (sidebarOverlay != null) {
            if (controllerHandler != null) {
                controllerHandler.setOverlayBlockingInput(true);
                controllerHandler.clearInputState();
            }
            sidebarOverlay.updateControlState(
                    prefConfig.touchMode,
                    prefConfig.onscreenController,
                    prefConfig.enablePerfOverlay);
            if (streamView != null) {
                streamView.setFocusable(false);
                streamView.setFocusableInTouchMode(false);
                streamView.clearFocus();
            }
            sidebarOverlay.open();
        }
    }

    private void restoreStreamViewFocus() {
        if (streamView != null
                && !softKeyboardVisible
                && (sidebarOverlay == null || !sidebarOverlay.isOpen())
                && !isResumeOverlayVisible()) {
            streamView.setFocusable(true);
            streamView.setFocusableInTouchMode(true);
            streamView.requestFocus();
        }
    }

    private void openGamepadLayoutEditor() {
        if (!prefConfig.touchscreenTrackpad) {
            return;
        }
        if (sidebarOverlay != null && sidebarOverlay.isOpen()) {
            sidebarOverlay.dismiss();
        }
        cancelAllTouches();
        resetLocalGestureState();
        hideSoftKeyboard();

        if (!prefConfig.onscreenController) {
            applyOnScreenControls(true);
        } else {
            ensureVirtualControllerVisible();
        }

        if (settingsButton != null) {
            settingsButton.setVisibility(View.GONE);
        }
        if (gamepadLayoutEditorOverlay != null && virtualController != null) {
            gamepadLayoutEditorOverlay.open(virtualController);
            bringSideLanternOverlaysToFront();
        }
    }

    private void ensureVirtualControllerVisible() {
        if (virtualController == null) {
            virtualController = new VirtualController(controllerHandler, rootOverlayContainer, this);
        }
        virtualController.refreshLayout();
        virtualController.show();
        bringSideLanternOverlaysToFront();
    }

    private void bringSideLanternOverlaysToFront() {
        // Keep SideLantern overlays above virtual controller
        if (micStatusBadge != null) micStatusBadge.bringToFront();
        if (gamepadLayoutEditorOverlay != null) gamepadLayoutEditorOverlay.bringToFront();
        if (keyboardDockContainer != null) keyboardDockContainer.bringToFront();
        if (settingsButton != null) settingsButton.bringToFront();
        if (sidebarOverlay != null) sidebarOverlay.bringToFront();
        if (resumeOverlayContainer != null) resumeOverlayContainer.bringToFront();
    }

    private float getOscDeadzonePaddingPx() {
        return SideLanternTheme.dp(this, 16);
    }

    private boolean isEventPointInOscZone(View view, MotionEvent event, int pointerIndex) {
        if (virtualController == null || !virtualController.isActiveAndVisible()) {
            return false;
        }
        float x = event.getX(pointerIndex);
        float y = event.getY(pointerIndex);
        View oscContainer = virtualController.getLayout() != null
                ? virtualController.getLayout()
                : rootOverlayContainer;
        if (view != null && oscContainer != null && view != oscContainer) {
            int[] viewLoc = new int[2];
            int[] containerLoc = new int[2];
            view.getLocationInWindow(viewLoc);
            oscContainer.getLocationInWindow(containerLoc);
            x += (viewLoc[0] - containerLoc[0]);
            y += (viewLoc[1] - containerLoc[1]);
        }
        return virtualController.isPointInControlOrDeadzone(x, y, getOscDeadzonePaddingPx());
    }

    private boolean shouldSuppressPinchZoom() {
        if (gamepadLayoutEditorOverlay != null && gamepadLayoutEditorOverlay.isOpen()) {
            return true;
        }
        if (prefConfig.touchscreenTrackpad
                || (prefConfig.touchMode == PreferenceConfiguration.TOUCH_MODE_NATIVE && !nativeTouchFallbackToAbsolute)) {
            return true;
        }
        boolean oscActiveTouches = virtualController != null
                && virtualController.isActiveAndVisible()
                && virtualController.hasActiveTouches();
        return StreamGestureGuard.shouldSuppressMultiTouchGestures(
                oscActiveTouches, touchGestureStateMachine.hasSwallowedPointers());
    }

    private void cancelScaleGestureDetector(MotionEvent cancelEvent) {
        if (scaleGestureDetector == null) {
            return;
        }
        if (cancelEvent != null && cancelEvent.getActionMasked() == MotionEvent.ACTION_CANCEL) {
            scaleGestureDetector.onTouchEvent(cancelEvent);
            return;
        }
        if (scaleGestureDetector.isInProgress()) {
            long now = SystemClock.uptimeMillis();
            MotionEvent syntheticCancel = MotionEvent.obtain(now, now, MotionEvent.ACTION_CANCEL, 0f, 0f, 0);
            try {
                scaleGestureDetector.onTouchEvent(syntheticCancel);
            } finally {
                syntheticCancel.recycle();
            }
        }
    }

    private int countUnswallowedPointers(MotionEvent event) {
        if (!touchGestureStateMachine.hasSwallowedPointers()) {
            return event.getPointerCount();
        }
        int count = 0;
        for (int i = 0; i < event.getPointerCount(); i++) {
            if (!touchGestureStateMachine.isPointerSwallowed(event.getPointerId(i))) {
                count++;
            }
        }
        return count;
    }

    private void resetLocalGestureState() {
        resetLocalGestureState(null);
    }

    private void resetLocalGestureState(MotionEvent cancelEvent) {
        boolean wasTwoFinger = touchGestureStateMachine.resetAll();
        if (wasTwoFinger
                || cancelEvent != null
                || (scaleGestureDetector != null && scaleGestureDetector.isInProgress())) {
            cancelScaleGestureDetector(cancelEvent);
        }
    }

    private void applyStatisticsOverlay(boolean enabled) {
        prefConfig.enablePerfOverlay = enabled;
        PreferenceConfiguration.saveLiveStreamControls(this, null, null, enabled);
        if (performanceOverlayView != null) {
            performanceOverlayView.setVisibility((enabled && !isHidingOverlays) ? View.VISIBLE : View.GONE);
        }
        if (sidebarOverlay != null) {
            sidebarOverlay.updateControlState(
                    prefConfig.touchMode,
                    prefConfig.onscreenController,
                    prefConfig.enablePerfOverlay);
        }
    }

    private int getActiveBitrateKbps() {
        int sessionKbps = relayBitrateSession.getActiveSessionBitrateKbps();
        if (sessionKbps > 0) {
            return sessionKbps;
        }
        return NetHelper.selectBitrateKbps(isRemoteRoute, prefConfig.bitrate, prefConfig.remoteBitrate);
    }

    private void startDirectUpgradeObservationIfNeeded() {
        if (!connected || isFinishing() || isDestroyed()) {
            return;
        }
        if (!relayBitrateSession.shouldObserveDirectUpgrade()) {
            return;
        }
        if (remoteTargetIp == null || remoteTargetIp.isEmpty()) {
            return;
        }
        NetworkRouter router = NetworkRouter.getInstanceIfInitialized();
        if (router == null) {
            return;
        }
        if (!networkRouteListenerRegistered) {
            router.addListener(networkRouteListener);
            networkRouteListenerRegistered = true;
        }
        onNetworkRouteChanged(hostPcUuid);
    }

    private void stopDirectUpgradeObservation(boolean resetSession) {
        mainHandler.removeCallbacks(directUpgradeDebounceRunnable);
        if (networkRouteListenerRegistered) {
            NetworkRouter router = NetworkRouter.getInstanceIfInitialized();
            if (router != null) {
                router.removeListener(networkRouteListener);
            }
            networkRouteListenerRegistered = false;
        }
        if (resetSession) {
            relayBitrateSession.reset();
        } else {
            relayBitrateSession.onActivityPaused();
        }
    }

    private void onNetworkRouteChanged(String hostUuid) {
        if (!connected || isFinishing() || isDestroyed()) {
            return;
        }
        if (remoteTargetIp == null || remoteTargetIp.isEmpty()) {
            return;
        }
        if (hostUuid != null && !hostUuid.isEmpty()
                && hostPcUuid != null && !hostPcUuid.isEmpty()
                && !hostPcUuid.equals(hostUuid)) {
            return;
        }
        NetworkRouter router = NetworkRouter.getInstanceIfInitialized();
        String mode = router != null
                ? router.getConnectionModeForHost(hostPcUuid, remoteTargetIp)
                : MeshRoute.MODE_IDLE;
        TailscaleFastP2pHelper.DirectObservationAction action =
                relayBitrateSession.onPeerConnectionModeObserved(mode);
        if (action == TailscaleFastP2pHelper.DirectObservationAction.SCHEDULE_DEBOUNCE) {
            mainHandler.removeCallbacks(directUpgradeDebounceRunnable);
            mainHandler.postDelayed(
                    directUpgradeDebounceRunnable,
                    TailscaleFastP2pHelper.DIRECT_UPGRADE_DEBOUNCE_MS);
        } else if (action == TailscaleFastP2pHelper.DirectObservationAction.CANCEL_DEBOUNCE) {
            mainHandler.removeCallbacks(directUpgradeDebounceRunnable);
        }
    }

    private void onDirectUpgradeDebounceFired() {
        if (!connected || isFinishing() || isDestroyed()) {
            return;
        }
        NetworkRouter router = NetworkRouter.getInstanceIfInitialized();
        if (router == null || remoteTargetIp == null || remoteTargetIp.isEmpty()) {
            return;
        }
        String currentMode = router.getConnectionModeForHost(hostPcUuid, remoteTargetIp);
        boolean manualAvailable = manualVideoController != null && manualVideoController.isAvailable();
        int restoreTargetKbps = relayBitrateSession.onDirectDebounceElapsed(currentMode, manualAvailable);
        if (restoreTargetKbps > 0) {
            dispatchAutomaticBitrateRestore(restoreTargetKbps);
        }
    }

    private void dispatchAutomaticBitrateRestore(int targetBitrateKbps) {
        if (manualVideoController == null || !manualVideoController.isAvailable()) {
            relayBitrateSession.onManualVideoRestoreFailed(false, null);
            if (!relayBitrateSession.shouldObserveDirectUpgrade()) {
                stopDirectUpgradeObservation(false);
            }
            return;
        }
        ManualVideoSettings.Response resp = manualVideoController.getResponse();
        if (resp == null || resp.settings == null) {
            relayBitrateSession.onManualVideoRestoreFailed(false, null);
            if (!relayBitrateSession.shouldObserveDirectUpgrade()) {
                stopDirectUpgradeObservation(false);
            }
            return;
        }
        LimeLog.info("Overlay peer " + remoteTargetIp + " upgraded to direct; "
                + "auto-restoring remote bitrate to " + targetBitrateKbps + " kbps");
        boolean scheduled = manualVideoController.requestSettings(
                resp.settings, ManualVideoSettings.FIELD_BITRATE, targetBitrateKbps);
        if (!scheduled) {
            boolean alreadyAtTarget = manualVideoController.getState() == ManualVideoController.State.READY;
            relayBitrateSession.onManualVideoRestoreNotScheduled(alreadyAtTarget);
            stopDirectUpgradeObservation(false);
            if (sidebarOverlay != null) {
                ManualVideoSettings cur = resp.settings;
                sidebarOverlay.updateVideoState(
                        manualVideoController.isAvailable(),
                        cur.width,
                        cur.height,
                        cur.frameRate,
                        getActiveBitrateKbps(),
                        manualVideoController.getState(),
                        manualVideoController.getErrorReason());
            }
        }
    }

    private void startManualVideoController() {
        int activeBitrateKbps = getActiveBitrateKbps();
        if (conn == null || !conn.isManualVideoEnabled()) {
            if (sidebarOverlay != null) {
                sidebarOverlay.updateVideoState(
                        false, prefConfig.width, prefConfig.height, prefConfig.fps,
                        activeBitrateKbps, ManualVideoController.State.UNAVAILABLE, null);
            }
            return;
        }
        if (manualVideoController != null) {
            manualVideoController.cancel();
        }
        if (manualVideoExecutor == null || manualVideoExecutor.isShutdown()) {
            manualVideoExecutor = Executors.newSingleThreadExecutor(r -> {
                Thread t = new Thread(r, "SideLantern-ManualVideo");
                t.setDaemon(true);
                return t;
            });
        }

        final int effectiveHttpsPort = conn.getHttpsPort();
        final NvHTTP manualHttp;
        try {
            manualHttp = new NvHTTP(
                    this,
                    new ComputerDetails.AddressTuple(hostAddress, hostPort),
                    effectiveHttpsPort,
                    hostUniqueId,
                    hostServerCert,
                    PlatformBinding.getCryptoProvider(this));
            if (isRemoteRoute) {
                manualHttp.setUseRemoteTimeouts(true);
            }
        } catch (java.io.IOException e) {
            LimeLog.warning("Failed to initialize manual-video HTTP client: " + e.getMessage());
            if (sidebarOverlay != null) {
                sidebarOverlay.updateVideoState(
                        false, prefConfig.width, prefConfig.height, prefConfig.fps,
                        activeBitrateKbps, ManualVideoController.State.UNAVAILABLE, null);
            }
            return;
        }

        long manualDeadlineMs = isRemoteRoute
                ? ManualVideoController.REMOTE_DEADLINE_MS
                : ManualVideoController.DEFAULT_DEADLINE_MS;
        manualVideoController = new ManualVideoController(
                (sessionId, settings, callback) -> manualVideoExecutor.execute(() -> {
                    ManualVideoSettings.Response resp = manualHttp.executeManualVideoRequest(sessionId, settings);
                    mainHandler.post(() -> callback.onResponse(resp));
                }),
                (delayMs, op) -> mainHandler.postDelayed(op, delayMs),
                System::currentTimeMillis,
                manualDeadlineMs
        );
        manualVideoController.setListener(this::onManualVideoStateChanged);
        manualVideoController.refreshWithBitrateBudget(
                activeBitrateKbps, prefConfig.audioConfiguration.channelCount);
    }

    private void startClipboardSync() {
        stopClipboardSync();
        if (prefConfig == null || !prefConfig.clipboardSync
                || conn == null || hostServerCert == null || hostAddress == null) {
            return;
        }

        ClipboardManager cm = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
        if (cm == null) {
            return;
        }

        final int effectiveHttpsPort = conn.getHttpsPort();
        final NvHTTP clipboardHttp;
        try {
            clipboardHttp = new NvHTTP(
                    this,
                    new ComputerDetails.AddressTuple(hostAddress, hostPort),
                    effectiveHttpsPort,
                    hostUniqueId,
                    hostServerCert,
                    PlatformBinding.getCryptoProvider(this));
            if (isRemoteRoute) {
                clipboardHttp.setUseRemoteTimeouts(true);
            }
        } catch (java.io.IOException e) {
            LimeLog.warning("Failed to initialize clipboard HTTP client: " + e.getClass().getSimpleName());
            return;
        }

        androidClipboardManager = cm;
        ClipboardSyncManager.LocalClipboard localClipboard = new ClipboardSyncManager.LocalClipboard() {
            @Override
            public ClipboardSyncManager.LocalClip readPrimaryClip() {
                return ClipboardSyncManager.readFromClipboardManager(androidClipboardManager, hasWindowFocus());
            }

            @Override
            public boolean writePrimaryClip(final String text) {
                if (androidClipboardManager == null) {
                    return false;
                }
                return mainHandler.post(() -> {
                    if (clipboardSyncManager == null || !clipboardSyncManager.isRunning() || androidClipboardManager == null) {
                        return;
                    }
                    applyingRemoteClipboard = true;
                    try {
                        ClipboardSyncManager.writeToClipboardManager(androidClipboardManager, text);
                    } finally {
                        applyingRemoteClipboard = false;
                    }
                });
            }
        };

        clipboardSyncManager = new ClipboardSyncManager(
                localClipboard,
                ClipboardSyncManager.createNvHttpTransport(clipboardHttp));

        primaryClipChangedListener = () -> {
            if (applyingRemoteClipboard || clipboardSyncManager == null) {
                return;
            }
            clipboardSyncManager.onLocalClipboardChanged();
        };
        try {
            androidClipboardManager.addPrimaryClipChangedListener(primaryClipChangedListener);
        } catch (RuntimeException e) {
            LimeLog.warning("Failed to register clipboard listener: " + e.getClass().getSimpleName());
            primaryClipChangedListener = null;
        }

        if (hasWindowFocus()) {
            clipboardSyncPendingStart = false;
            startClipboardSyncManagerWithBaseline();
        } else {
            // SpinnerDialog may still be detaching on this frame; start once focus lands
            // (with a short fallback for multi-window mode).
            clipboardSyncPendingStart = true;
            mainHandler.postDelayed(clipboardSyncDeferredStartRunnable, 500);
        }
    }

    private void stopClipboardSync() {
        clipboardSyncPendingStart = false;
        mainHandler.removeCallbacks(clipboardSyncDeferredStartRunnable);
        if (androidClipboardManager != null && primaryClipChangedListener != null) {
            try {
                androidClipboardManager.removePrimaryClipChangedListener(primaryClipChangedListener);
            } catch (RuntimeException ignored) {
            }
        }
        primaryClipChangedListener = null;
        androidClipboardManager = null;
        if (clipboardSyncManager != null) {
            clipboardSyncManager.stop();
            clipboardSyncManager = null;
        }
    }

    private void startMicForwarding() {
        stopMicForwarding();
        if (conn == null || hostServerCert == null || hostAddress == null || prefConfig == null) {
            return;
        }

        final int effectiveHttpsPort = conn.getHttpsPort();
        final NvHTTP micHttp;
        try {
            micHttp = new NvHTTP(
                    this,
                    new ComputerDetails.AddressTuple(hostAddress, hostPort),
                    effectiveHttpsPort,
                    hostUniqueId,
                    hostServerCert,
                    PlatformBinding.getCryptoProvider(this));
            if (isRemoteRoute) {
                micHttp.setUseRemoteTimeouts(true);
            }
        } catch (java.io.IOException e) {
            LimeLog.warning("Failed to initialize mic HTTP client: " + e.getMessage());
            return;
        }

        MicMode initialMode = prefConfig.micForwardingMode != null
                ? prefConfig.micForwardingMode
                : MicMode.AUTO;

        MicForwarder.PermissionRequester permissionRequester = new MicForwarder.PermissionRequester() {
            @Override
            public boolean hasRecordAudioPermission() {
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
                    return true;
                }
                return checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED;
            }

            @Override
            public void requestRecordAudioPermission() {
                mainHandler.post(() -> {
                    if (isFinishing() || isDestroyed() || micForwarder == null) {
                        return;
                    }
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                        requestPermissions(new String[]{Manifest.permission.RECORD_AUDIO}, REQUEST_RECORD_AUDIO_PERMISSION);
                    } else if (micForwarder != null) {
                        micForwarder.onPermissionResult(true);
                    }
                });
            }
        };

        final MicForwarder[] createdRef = new MicForwarder[1];
        MicForwarder created = MicForwarder.createAndroid(micHttp, initialMode, permissionRequester, snapshot ->
                mainHandler.post(() -> {
                    if (micForwarder != createdRef[0] || isFinishing() || isDestroyed()) {
                        return;
                    }
                    if (micStatusBadge != null) {
                        micStatusBadge.update(snapshot);
                    }
                    if (sidebarOverlay != null) {
                        sidebarOverlay.updateMicState(snapshot);
                    }
                }));
        createdRef[0] = created;
        micForwarder = created;
        created.start(isForegroundResumed);
    }

    private void stopMicForwarding() {
        if (micForwarder != null) {
            micForwarder.stop();
            micForwarder = null;
        }
        if (micStatusBadge != null) {
            micStatusBadge.update(null);
        }
        if (sidebarOverlay != null) {
            sidebarOverlay.updateMicState(null);
        }
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
        if (requestCode == REQUEST_RECORD_AUDIO_PERMISSION && micForwarder != null) {
            boolean granted = grantResults != null
                    && grantResults.length > 0
                    && grantResults[0] == PackageManager.PERMISSION_GRANTED;
            micForwarder.onPermissionResult(granted);
        }
    }

    private void onManualVideoStateChanged(ManualVideoController ctrl) {
        ManualVideoSettings.Response resp = ctrl.getResponse();
        int appliedFields = ctrl.getAppliedFields();

        int displayWidth = prefConfig.width;
        int displayHeight = prefConfig.height;
        int displayFps = prefConfig.fps;

        if (resp != null && resp.settings != null) {
            displayWidth = resp.settings.width;
            displayHeight = resp.settings.height;
            displayFps = resp.settings.frameRate;

            if ((appliedFields & ManualVideoSettings.FIELD_FRAMERATE) != 0) {
                prefConfig.fps = displayFps;
                if (decoderRenderer != null) {
                    decoderRenderer.updateFrameRate(displayFps);
                }
                updateSurfaceFrameRate(displayFps);
            }

            if ((appliedFields & (ManualVideoSettings.FIELD_RESOLUTION | ManualVideoSettings.FIELD_FRAMERATE)) != 0) {
                Integer saveW = (appliedFields & ManualVideoSettings.FIELD_RESOLUTION) != 0 ? displayWidth : null;
                Integer saveH = (appliedFields & ManualVideoSettings.FIELD_RESOLUTION) != 0 ? displayHeight : null;
                Integer saveFps = (appliedFields & ManualVideoSettings.FIELD_FRAMERATE) != 0 ? displayFps : null;
                // Never overwrite user's configured bitrate budget with the host's encoder bitrate
                PreferenceConfiguration.saveLiveVideoSettings(this, saveW, saveH, saveFps, null, isRemoteRoute);
            }
        }

        if ((appliedFields & ManualVideoSettings.FIELD_BITRATE) != 0) {
            if (relayBitrateSession.onManualVideoBitrateApplied()) {
                stopDirectUpgradeObservation(false);
                if (!isFinishing() && !isDestroyed()) {
                    Toast.makeText(Game.this, R.string.sl_ts_direct_quality_restored, Toast.LENGTH_SHORT).show();
                }
            }
        } else if (ctrl.getState() == ManualVideoController.State.FAILED
                || ctrl.getState() == ManualVideoController.State.UNAVAILABLE) {
            if (relayBitrateSession.isRestoreInFlight() || relayBitrateSession.isRestoreWaitingForManualVideo()) {
                boolean permanent = ctrl.getState() == ManualVideoController.State.UNAVAILABLE;
                relayBitrateSession.onManualVideoRestoreFailed(permanent, ctrl.getErrorReason());
                if (!relayBitrateSession.shouldObserveDirectUpgrade()) {
                    stopDirectUpgradeObservation(false);
                }
            }
        } else if (ctrl.isAvailable() && relayBitrateSession.isRestoreWaitingForManualVideo()) {
            NetworkRouter router = NetworkRouter.getInstanceIfInitialized();
            String currentMode = router != null
                    ? router.getConnectionModeForHost(hostPcUuid, remoteTargetIp)
                    : MeshRoute.MODE_IDLE;
            int restoreTargetKbps = relayBitrateSession.onManualVideoBecameAvailable(currentMode);
            if (restoreTargetKbps > 0) {
                dispatchAutomaticBitrateRestore(restoreTargetKbps);
            }
        }

        if (sidebarOverlay != null) {
            sidebarOverlay.updateVideoState(
                    ctrl.isAvailable(),
                    displayWidth,
                    displayHeight,
                    displayFps,
                    getActiveBitrateKbps(),
                    ctrl.getState(),
                    ctrl.getErrorReason());
        }
    }

    private void updateSurfaceFrameRate(int fps) {
        if (streamView == null || !surfaceCreated || fps <= 0) return;
        Surface surface = streamView.getHolder().getSurface();
        if (surface == null || !surface.isValid()) return;
        float desiredFrameRate = (mayReduceRefreshRate() || desiredRefreshRate < fps) ? fps : desiredRefreshRate;
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            surface.setFrameRate(desiredFrameRate,
                    Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE,
                    Surface.CHANGE_FRAME_RATE_ALWAYS);
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            surface.setFrameRate(desiredFrameRate,
                    Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE);
        }
    }

    private void onDecoderVideoSizeChanged(int newWidth, int newHeight) {
        if (newWidth <= 0 || newHeight <= 0) return;
        if (prefConfig.width == newWidth && prefConfig.height == newHeight) return;

        prefConfig.width = newWidth;
        prefConfig.height = newHeight;

        cancelAllTouches();
        resetStreamZoom();

        if (prefConfig.stretchVideo) {
            streamView.getHolder().setFixedSize(newWidth, newHeight);
        } else {
            streamView.setDesiredAspectRatio((double) newWidth / (double) newHeight);
            streamView.requestLayout();
        }
    }

    private View getActiveImeTargetView() {
        if (composeModeEnabled && composeInputBar != null) {
            return composeInputBar.getEditText();
        }
        return imeProxyView;
    }

    private void focusAndShowSoftInput(final View target) {
        if (target == null) return;
        target.requestFocus();
        final InputMethodManager imm = (InputMethodManager) getSystemService(Context.INPUT_METHOD_SERVICE);
        if (imm != null) {
            if (!imm.showSoftInput(target, InputMethodManager.SHOW_IMPLICIT)) {
                if (!imm.showSoftInput(target, InputMethodManager.SHOW_FORCED)) {
                    target.post(() -> {
                        if (softKeyboardVisible && target == getActiveImeTargetView()) {
                            target.requestFocus();
                            if (!imm.showSoftInput(target, InputMethodManager.SHOW_IMPLICIT)) {
                                imm.showSoftInput(target, InputMethodManager.SHOW_FORCED);
                            }
                        }
                    });
                }
            }
        }
    }

    private void showSoftKeyboard() {
        View target = getActiveImeTargetView();
        if (target == null) return;
        if (sidebarOverlay != null && sidebarOverlay.isOpen()) {
            sidebarOverlay.dismiss();
        }
        if (composeInputBar != null) {
            composeInputBar.setVisibility(composeModeEnabled ? View.VISIBLE : View.GONE);
        }
        if (keyboardShortcutBar != null) {
            keyboardShortcutBar.setComposeMode(composeModeEnabled);
        }
        softKeyboardVisible = true;
        if (keyboardDockContainer != null && !isHidingOverlays) {
            keyboardDockContainer.setVisibility(View.VISIBLE);
            keyboardDockContainer.bringToFront();
        }
        focusAndShowSoftInput(target);
        if (sidebarOverlay != null) {
            sidebarOverlay.setKeyboardVisible(true);
        }
        updateSettingsButtonBounds();
    }

    private void toggleKeyboardInputMode() {
        boolean nextComposeMode = !composeModeEnabled;
        composeModeEnabled = nextComposeMode;
        KeyboardInputModePrefs.setComposeModeEnabled(this, composeModeEnabled);
        if (keyboardShortcutBar != null) {
            keyboardShortcutBar.setComposeMode(composeModeEnabled);
        }
        if (imeProxyView != null) {
            imeProxyView.resetBuffer();
        }

        if (composeModeEnabled) {
            releaseLockedModifiers();
            if (composeInputBar != null) {
                // Make Compose editor visible BEFORE transferring focus so the IME never dismisses.
                composeInputBar.setVisibility(View.VISIBLE);
                EditText editor = composeInputBar.getEditText();
                focusAndShowSoftInput(editor);
            }
        } else {
            // Focus direct proxy BEFORE hiding ComposeInputBar so window focus never drops and
            // the soft keyboard stays open without bouncing.
            if (imeProxyView != null) {
                focusAndShowSoftInput(imeProxyView);
            }
            if (composeInputBar != null) {
                composeInputBar.setVisibility(View.GONE);
            }
        }

        if (keyboardDockContainer != null && softKeyboardVisible && !isHidingOverlays) {
            keyboardDockContainer.setVisibility(View.VISIBLE);
            keyboardDockContainer.bringToFront();
        }
        updateSettingsButtonBounds();
    }

    private void hideSoftKeyboard() {
        releaseLockedModifiers();
        if (imeProxyView != null) {
            imeProxyView.resetBuffer();
        }
        InputMethodManager imm = (InputMethodManager) getSystemService(Context.INPUT_METHOD_SERVICE);
        if (imm != null) {
            View tokenView = getCurrentFocus();
            if (tokenView == null) {
                tokenView = getActiveImeTargetView();
            }
            if (tokenView == null) {
                tokenView = streamView;
            }
            if (tokenView != null) {
                imm.hideSoftInputFromWindow(tokenView.getWindowToken(), 0);
            }
        }
        softKeyboardVisible = false;
        currentImeHeight = 0;
        if (keyboardDockContainer != null) {
            FrameLayout.LayoutParams lp = (FrameLayout.LayoutParams) keyboardDockContainer.getLayoutParams();
            lp.bottomMargin = 0;
            keyboardDockContainer.setLayoutParams(lp);
            keyboardDockContainer.setVisibility(View.GONE);
        }
        if (sidebarOverlay != null) {
            sidebarOverlay.setKeyboardVisible(false);
        }
        if (streamView != null) {
            streamView.requestFocus();
        }
        updateSettingsButtonBounds();
        hideSystemUi(300);
    }

    private void onImeHeightChanged(int imeHeightPx) {
        if (imeHeightPx == currentImeHeight) return;
        currentImeHeight = imeHeightPx;
        boolean visible = imeHeightPx > SideLanternTheme.dp(this, 60);
        if (visible) {
            softKeyboardVisible = true;
            if (sidebarOverlay != null && sidebarOverlay.isOpen()) {
                sidebarOverlay.dismiss();
            }
            if (composeInputBar != null) {
                composeInputBar.setVisibility(composeModeEnabled ? View.VISIBLE : View.GONE);
            }
            if (keyboardDockContainer != null && !isHidingOverlays) {
                FrameLayout.LayoutParams lp = (FrameLayout.LayoutParams) keyboardDockContainer.getLayoutParams();
                lp.bottomMargin = imeHeightPx;
                keyboardDockContainer.setLayoutParams(lp);
                keyboardDockContainer.setVisibility(View.VISIBLE);
                keyboardDockContainer.bringToFront();
            }
        } else if (softKeyboardVisible) {
            softKeyboardVisible = false;
            releaseLockedModifiers();
            if (imeProxyView != null) {
                imeProxyView.resetBuffer();
            }
            if (keyboardDockContainer != null) {
                FrameLayout.LayoutParams lp = (FrameLayout.LayoutParams) keyboardDockContainer.getLayoutParams();
                lp.bottomMargin = 0;
                keyboardDockContainer.setLayoutParams(lp);
                keyboardDockContainer.setVisibility(View.GONE);
            }
            if (streamView != null) {
                streamView.requestFocus();
            }
            hideSystemUi(300);
        }
        if (sidebarOverlay != null) {
            sidebarOverlay.setKeyboardVisible(softKeyboardVisible);
        }
        updateSettingsButtonBounds();
    }

    private void handleBarModifierToggle(int vkCode, int modifierFlag) {
        if (conn == null) {
            return;
        }
        boolean nowActive = (lockedBarModifiers & modifierFlag) == 0;
        if (nowActive) {
            lockedBarModifiers |= modifierFlag;
            KeyboardShortcut.sendVirtualKeyEdge(conn, vkCode, true, lockedBarModifiers);
        } else {
            lockedBarModifiers &= ~modifierFlag;
            KeyboardShortcut.sendVirtualKeyEdge(conn, vkCode, false, lockedBarModifiers);
        }
        if (keyboardShortcutBar != null) {
            keyboardShortcutBar.setActiveModifiers(lockedBarModifiers);
        }
    }

    private void releaseLockedModifiers() {
        if (lockedBarModifiers == 0) return;
        int[][] mods = new int[][]{
                {KeyboardShortcut.MOD_WIN, KeyboardShortcut.VK_WIN},
                {KeyboardShortcut.MOD_ALT, KeyboardShortcut.VK_ALT},
                {KeyboardShortcut.MOD_CTRL, KeyboardShortcut.VK_CTRL},
                {KeyboardShortcut.MOD_SHIFT, KeyboardShortcut.VK_SHIFT}
        };
        int remaining = lockedBarModifiers;
        lockedBarModifiers = 0;
        if (conn != null) {
            for (int[] m : mods) {
                if ((remaining & m[0]) != 0) {
                    remaining &= ~m[0];
                    KeyboardShortcut.sendVirtualKeyEdge(conn, m[1], false, remaining);
                }
            }
        }
        if (keyboardShortcutBar != null) {
            keyboardShortcutBar.setActiveModifiers(0);
        }
    }

    private static int asciiToWinVk(char c) {
        if (c >= 'a' && c <= 'z') return Character.toUpperCase(c);
        if (c >= 'A' && c <= 'Z') return c;
        if (c >= '0' && c <= '9') return c;
        switch (c) {
            case ' ': return 0x20;
            case '\n': case '\r': return 0x0D;
            case '\t': return 0x09;
            case '-': case '_': return 0xBD;
            case '=': case '+': return 0xBB;
            case '[': case '{': return 0xDB;
            case ']': case '}': return 0xDD;
            case '\\': case '|': return 0xDC;
            case ';': case ':': return 0xBA;
            case '\'': case '"': return 0xDE;
            case '`': case '~': return 0xC0;
            case ',': case '<': return 0xBC;
            case '.': case '>': return 0xBE;
            case '/': case '?': return 0xBF;
            default: return 0;
        }
    }

    private void resetStreamZoom() {
        streamZoomScale = 1.0f;
        streamPanX = 0f;
        streamPanY = 0f;
        applyStreamZoomAndPan();
    }

    private void applyStreamZoomAndPan() {
        if (streamView == null) return;
        if (streamZoomScale <= 1.0f) {
            streamZoomScale = 1.0f;
            streamPanX = 0f;
            streamPanY = 0f;
        } else {
            float maxPanX = streamView.getWidth() * (streamZoomScale - 1.0f) * 0.5f;
            float maxPanY = streamView.getHeight() * (streamZoomScale - 1.0f) * 0.5f;
            streamPanX = Math.max(-maxPanX, Math.min(maxPanX, streamPanX));
            streamPanY = Math.max(-maxPanY, Math.min(maxPanY, streamPanY));
        }
        streamView.setScaleX(streamZoomScale);
        streamView.setScaleY(streamZoomScale);
        streamView.setTranslationX(streamPanX);
        streamView.setTranslationY(streamPanY);
    }

    private int[] mapToStreamViewCoords(View sourceView, float rawX, float rawY) {
        if (prefConfig.touchscreenTrackpad) {
            return new int[]{(int) rawX, (int) rawY};
        }
        if (sourceView == streamView) {
            return new int[]{(int) rawX, (int) rawY};
        }
        float w = streamView.getWidth();
        float h = streamView.getHeight();
        if (w <= 0 || h <= 0) {
            return new int[]{(int) rawX, (int) rawY};
        }
        float cx = streamView.getLeft() + w * 0.5f + streamView.getTranslationX();
        float cy = streamView.getTop() + h * 0.5f + streamView.getTranslationY();
        float localX = (rawX - cx) / streamZoomScale + w * 0.5f;
        float localY = (rawY - cy) / streamZoomScale + h * 0.5f;
        return new int[]{Math.round(localX), Math.round(localY)};
    }

    private void updateSettingsButtonBounds() {
        if (settingsButton == null || rootOverlayContainer == null) return;
        int w = rootOverlayContainer.getWidth();
        int h = rootOverlayContainer.getHeight();
        if (w <= 0 || h <= 0) return;
        int margin = SideLanternTheme.dp(this, 8);
        int dockHeight = 0;
        if (softKeyboardVisible) {
            int measured = keyboardDockContainer != null ? keyboardDockContainer.getHeight() : 0;
            dockHeight = measured > 0 ? measured : SideLanternTheme.dp(this, composeModeEnabled ? 108 : 56);
        }
        int bottomReserve = currentImeHeight + dockHeight;
        int bottom = Math.max(margin + settingsButton.getButtonSizePx(), h - margin - bottomReserve);
        settingsButton.updateMovementBounds(new Rect(margin, margin, Math.max(margin + settingsButton.getButtonSizePx(), w - margin), bottom));
    }

    private void quitAppAndExitStream() {
        if (!quittingAppAndExiting.compareAndSet(false, true)) {
            return;
        }
        // Suppress connection-terminated error dialogs while Sunshine tears down the stream for quitApp().
        displayedFailureDialog = true;

        final String address = hostAddress;
        final int port = hostPort;
        final int httpsPort = (conn != null && conn.getHttpsPort() > 0) ? conn.getHttpsPort() : hostHttpsPort;
        final String uniqueId = hostUniqueId;
        final X509Certificate serverCert = hostServerCert;
        final boolean remote = isRemoteRoute;
        final String activeAppName = (appName != null && !appName.isEmpty())
                ? appName
                : (app != null && app.getAppName() != null ? app.getAppName() : "");

        if (address == null || address.isEmpty()) {
            exitStreamSession();
            return;
        }

        final Context appContext = getApplicationContext();
        final String quitFailPrefix = appContext.getString(R.string.applist_quit_fail);
        final Handler uiHandler = new Handler(Looper.getMainLooper());
        final java.lang.ref.WeakReference<Game> activityRef = new java.lang.ref.WeakReference<>(this);

        Thread quitThread = new Thread(() -> {
            boolean quitSucceeded = false;
            String failureMessage = null;
            try {
                NvHTTP quitHttp = new NvHTTP(
                        appContext,
                        new ComputerDetails.AddressTuple(address, port),
                        httpsPort,
                        uniqueId,
                        serverCert,
                        PlatformBinding.getCryptoProvider(appContext));
                if (remote) {
                    quitHttp.setUseRemoteTimeouts(true);
                }
                quitSucceeded = quitHttp.quitApp();
                if (!quitSucceeded) {
                    failureMessage = quitFailPrefix
                            + (activeAppName.isEmpty() ? "" : (" " + activeAppName));
                }
            } catch (Exception e) {
                LimeLog.warning("Failed to quit app before exiting stream: " + e.getMessage());
                failureMessage = (e.getMessage() != null && !e.getMessage().isEmpty())
                        ? e.getMessage()
                        : (quitFailPrefix
                                + (activeAppName.isEmpty() ? "" : (" " + activeAppName)));
            }

            final boolean ok = quitSucceeded;
            final String toastMsg = failureMessage;
            uiHandler.post(() -> {
                Game activity = activityRef.get();
                if (activity == null || activity.isFinishing() || activity.isDestroyed()) {
                    return;
                }
                if (!ok && toastMsg != null && !toastMsg.isEmpty()) {
                    Toast.makeText(activity, toastMsg, Toast.LENGTH_SHORT).show();
                }
                activity.exitStreamSession();
            });
        }, "SideLantern-QuitApp");
        quitThread.setDaemon(true);
        quitThread.start();
    }

    private void exitStreamSession() {
        mainHandler.removeCallbacks(graceTimeoutRunnable);
        endOverlayBackgroundGrace(false);
        backgroundStateMachine.onUserExit();
        pendingGraceMediaResume = false;
        pendingAutoResumeLaunch = false;
        restoreInputGrabOnGraceResume = false;
        pendingResumeErrorMessage = null;
        hideResumeOverlay();
        cancelAllTouches();
        resetLocalGestureState();
        releaseLockedModifiers();
        hideSoftKeyboard();
        if (composeInputBar != null) {
            composeInputBar.clearDraft();
        }
        if (sidebarOverlay != null) {
            sidebarOverlay.dismiss();
        }
        displayedFailureDialog = true;
        stopConnection();
        restoreOrientationForExit();
        finish();
    }

    // =========================================================================
    // Two-tier background continuity & serialized auto-resume helpers
    // =========================================================================

    static boolean isSameStreamTarget(String currentPcUuid, String currentHost, int currentPort,
                                      int currentAppId, String currentMode,
                                      String newPcUuid, String newHost, int newPort,
                                      int newAppId, String newMode) {
        String normCurrentMode = (currentMode == null || currentMode.isEmpty())
                ? StreamModesResponse.MODE_PRIMARY : currentMode;
        String normNewMode = (newMode == null || newMode.isEmpty())
                ? StreamModesResponse.MODE_PRIMARY : newMode;
        return Objects.equals(currentPcUuid, newPcUuid)
                && Objects.equals(currentHost, newHost)
                && currentPort == newPort
                && currentAppId == newAppId
                && Objects.equals(normCurrentMode, normNewMode);
    }

    static boolean isOverlayRouteForResume(boolean isRemoteRoute, MeshRoute route,
                                           boolean providerEnabled, boolean isOverlayTarget) {
        return isRemoteRoute
                && providerEnabled
                && route != MeshRoute.LAN
                && route != MeshRoute.WAN
                && ((route != null && route.isMesh()) || isOverlayTarget);
    }

    private boolean applyIntentTargetMetadata(Intent intent) {
        if (intent == null) {
            return false;
        }
        appName = intent.getStringExtra(EXTRA_APP_NAME);
        pcName = intent.getStringExtra(EXTRA_PC_NAME);

        String host = intent.getStringExtra(EXTRA_HOST);
        int port = intent.getIntExtra(EXTRA_PORT, NvHTTP.DEFAULT_HTTP_PORT);
        int httpsPort = intent.getIntExtra(EXTRA_HTTPS_PORT, 0); // 0 is treated as unknown
        int appId = intent.getIntExtra(EXTRA_APP_ID, StreamConfiguration.INVALID_APP_ID);
        String uniqueId = intent.getStringExtra(EXTRA_UNIQUEID);
        String pcUuid = intent.getStringExtra(EXTRA_PC_UUID);
        boolean appSupportsHdr = intent.getBooleanExtra(EXTRA_APP_HDR, false);
        byte[] derCertData = intent.getByteArrayExtra(EXTRA_SERVER_CERT);
        String sideLanternMode = intent.getStringExtra(EXTRA_SIDELANTERN_MODE);
        if (sideLanternMode == null || sideLanternMode.isEmpty()) {
            sideLanternMode = StreamModesResponse.MODE_PRIMARY;
        }
        boolean resumeAnySession = intent.getBooleanExtra(EXTRA_RESUME_ANY_SESSION, false);
        hostPlatform = intent.getStringExtra(EXTRA_HOST_PLATFORM);
        boolean explicitRemoteRoute = intent.getBooleanExtra(EXTRA_IS_REMOTE_ROUTE, false);
        NetworkRouter networkRouter = NetworkRouter.getInstance(this);
        isRemoteRoute = NetHelper.isRemoteRoute(this, host, pcUuid, explicitRemoteRoute);

        hostAddress = host;
        hostPort = port;
        hostHttpsPort = httpsPort;
        hostUniqueId = uniqueId;
        hostPcUuid = pcUuid;
        hostSideLanternMode = sideLanternMode;
        hostResumeAnySession = resumeAnySession;
        remoteTargetIp = isRemoteRoute ? networkRouter.resolveTargetIpForHost(pcUuid, host) : "";

        app = new NvApp(appName != null ? appName : "app", appId, appSupportsHdr);

        X509Certificate serverCert = null;
        try {
            if (derCertData != null) {
                serverCert = (X509Certificate) CertificateFactory.getInstance("X.509")
                        .generateCertificate(new ByteArrayInputStream(derCertData));
            }
        } catch (CertificateException e) {
            e.printStackTrace();
        }
        hostServerCert = serverCert;

        return appId != StreamConfiguration.INVALID_APP_ID;
    }

    private MediaCodecDecoderRenderer createDecoderRenderer(boolean requestedHdr) {
        ConnectivityManager connMgr = (ConnectivityManager) getSystemService(Context.CONNECTIVITY_SERVICE);
        boolean metered = connMgr != null && connMgr.isActiveNetworkMetered();
        MediaCodecDecoderRenderer renderer = new MediaCodecDecoderRenderer(
                this,
                prefConfig,
                new CrashListener() {
                    @Override
                    public void notifyCrash(Exception e) {
                        // We must use commit because the app will crash when we return from this function
                        tombstonePrefs.edit().putInt("CrashCount", tombstonePrefs.getInt("CrashCount", 0) + 1).commit();
                        reportedCrash = true;
                    }
                },
                tombstonePrefs.getInt("CrashCount", 0),
                metered,
                requestedHdr,
                glRendererName,
                this);
        renderer.setVideoSizeListener((newWidth, newHeight) ->
                runOnUiThread(() -> onDecoderVideoSizeChanged(newWidth, newHeight)));
        return renderer;
    }

    private StreamConfiguration buildStreamConfiguration(int activeBitrateKbps) {
        return new StreamConfiguration.Builder()
                .setResolution(prefConfig.width, prefConfig.height)
                .setLaunchRefreshRate(prefConfig.fps)
                .setRefreshRate(cachedChosenFrameRate)
                .setApp(app)
                .setBitrate(activeBitrateKbps)
                .setEnableSops(prefConfig.enableSops)
                .enableLocalAudioPlayback(prefConfig.playHostAudio)
                .setMaxPacketSize(NetHelper.maxPacketSizeForRoute(isRemoteRoute))
                .setRemoteConfiguration(isRemoteRoute
                        ? StreamConfiguration.STREAM_CFG_REMOTE
                        : StreamConfiguration.STREAM_CFG_AUTO)
                .setSupportedVideoFormats(cachedSupportedVideoFormats)
                .setAttachedGamepadMask(cachedGamepadMask)
                .setClientRefreshRateX100((int) (cachedDisplayRefreshRate * 100))
                .setAudioConfiguration(prefConfig.audioConfiguration)
                .setColorSpace(decoderRenderer.getPreferredColorSpace())
                .setColorRange(decoderRenderer.getPreferredColorRange())
                .setPersistGamepadsAfterDisconnect(!prefConfig.multiController)
                .setSideLanternMode(hostSideLanternMode)
                .setResumeAnyRunningSession(hostResumeAnySession)
                .build();
    }

    private NvConnection createNvConnection(StreamConfiguration config) {
        return new NvConnection(getApplicationContext(),
                new ComputerDetails.AddressTuple(hostAddress, hostPort),
                hostHttpsPort, hostUniqueId, config,
                PlatformBinding.getCryptoProvider(this), hostServerCert);
    }

    private void captureLocalClipboardBaselineHash() {
        if (clipboardSyncManager != null && clipboardSyncManager.isLocalBaselinePrimed()) {
            savedLocalClipboardHash = clipboardSyncManager.getLastLocalHash();
        }
    }

    private void startClipboardSyncManagerWithBaseline() {
        if (clipboardSyncManager == null) {
            return;
        }
        String preserved = savedLocalClipboardHash;
        savedLocalClipboardHash = null;
        clipboardSyncManager.startWithPreservedBaseline(preserved);
    }

    private void beginOverlayBackgroundGrace() {
        TailscaleManager ts = TailscaleManager.getInstanceIfInitialized();
        if (ts != null) {
            ts.beginStreamBackgroundGrace();
        }
        EasyTierManager et = EasyTierManager.getInstanceIfInitialized();
        if (et != null) {
            et.beginStreamBackgroundGrace();
        }
    }

    private void endOverlayBackgroundGrace(boolean stillInBackground) {
        TailscaleManager ts = TailscaleManager.getInstanceIfInitialized();
        if (ts != null) {
            ts.endStreamBackgroundGrace(stillInBackground);
        }
        EasyTierManager et = EasyTierManager.getInstanceIfInitialized();
        if (et != null) {
            et.endStreamBackgroundGrace(stillInBackground);
        }
    }

    private void handleForegroundReturnAction(StreamBackgroundStateMachine.Action action) {
        switch (action) {
            case RESUME_FROM_GRACE:
                endOverlayBackgroundGrace(false);
                if (surfaceCreated && activeSurfaceHolder != null
                        && activeSurfaceHolder.getSurface() != null
                        && activeSurfaceHolder.getSurface().isValid()) {
                    completeGraceMediaResume(activeSurfaceHolder);
                } else {
                    pendingGraceMediaResume = true;
                }
                break;

            case STOP_CONNECTION:
                // Grace window expired while process was frozen; mark deferred background suspend
                // so Tailscale/EasyTier execute tunnel recovery before Tier 2 reconnects.
                endOverlayBackgroundGrace(true);
                showResumeOverlayReconnecting();
                stopConnectionForBackgroundSuspend();
                break;

            case WAIT_FOR_STOP_THEN_RESUME:
                // Prior NvConnection.stop() is still joining C threads; wait for onBackgroundStopComplete()
                showResumeOverlayReconnecting();
                break;

            case START_AUTO_RESUME:
                showResumeOverlayReconnecting();
                if (surfaceCreated && activeSurfaceHolder != null
                        && activeSurfaceHolder.getSurface() != null
                        && activeSurfaceHolder.getSurface().isValid()) {
                    launchTier2AutoResume(activeSurfaceHolder);
                } else {
                    pendingAutoResumeLaunch = true;
                }
                break;

            case SHOW_RESUME_ERROR_OVERLAY: {
                String msg = pendingResumeErrorMessage;
                pendingResumeErrorMessage = null;
                if (msg == null || msg.isEmpty()) {
                    msg = getResources().getString(R.string.sl_bg_reconnect_failed);
                }
                showResumeOverlayError(msg);
                break;
            }

            case EXIT:
                endOverlayBackgroundGrace(false);
                LimeLog.info("Background auto-resume TTL expired (> 5 min); exiting quietly");
                finish();
                break;

            default:
                break;
        }
    }

    private void completeGraceMediaResume(SurfaceHolder holder) {
        pendingGraceMediaResume = false;
        if (isFinishing() || isDestroyed()
                || backgroundStateMachine.getState() != StreamBackgroundStateMachine.State.ACTIVE) {
            return;
        }

        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        if (controllerHandler != null) {
            controllerHandler.enableSensors();
        }
        if (virtualController != null && prefConfig.onscreenController
                && prefConfig.touchscreenTrackpad && !isHidingOverlays) {
            virtualController.show();
            bringSideLanternOverlaysToFront();
        }

        boolean resumed = decoderRenderer != null && decoderRenderer.resumeWithRenderTarget(holder);
        if (!resumed) {
            restoreInputGrabOnGraceResume = false;
            LimeLog.warning("Tier 1 decoder resume failed; falling back to serialized Tier 2 reconnect");
            StreamBackgroundStateMachine.Action fallback = backgroundStateMachine.onGraceResumeDecoderFailed();
            if (fallback == StreamBackgroundStateMachine.Action.STOP_CONNECTION) {
                showResumeOverlayReconnecting();
                stopConnectionForBackgroundSuspend();
            }
            return;
        }

        // Actively request an IDR frame on a background thread so a static host desktop
        // (which is not emitting P-frames) renders immediately instead of staying black.
        final NvConnection activeConn = conn;
        if (activeConn != null) {
            new Thread(activeConn::requestIdrFrame, "SideLantern-RequestIdr").start();
        }

        if (audioRenderer != null) {
            audioRenderer.resumePlayback();
        }
        final boolean shouldRestoreGrab = restoreInputGrabOnGraceResume;
        restoreInputGrabOnGraceResume = false;
        if (shouldRestoreGrab) {
            setInputGrabState(true);
            mainHandler.postDelayed(() -> {
                if (backgroundStateMachine.getState() == StreamBackgroundStateMachine.State.ACTIVE
                        && grabbedInput
                        && !isFinishing() && !isDestroyed()) {
                    setInputGrabState(true);
                }
            }, 200);
        }
        if (clipboardSyncManager != null) {
            clipboardSyncManager.resume();
            if (hasWindowFocus()) {
                clipboardSyncManager.onWindowFocusGained();
            }
        }
        if (micForwarder != null) {
            micForwarder.setForegroundActive(isForegroundResumed);
        }
        startDirectUpgradeObservationIfNeeded();
        hideSystemUi(300);
        LimeLog.info("Resumed live stream from Tier 1 background grace with zero reload");
    }

    private void onBackgroundGraceTimeout() {
        StreamBackgroundStateMachine.Action action = backgroundStateMachine.onGraceTimeout();
        if (action != StreamBackgroundStateMachine.Action.STOP_CONNECTION) {
            return;
        }
        LimeLog.info("Tier 1 background grace expired; tearing down connection for Tier 2 suspension");
        endOverlayBackgroundGrace(true);
        stopConnectionForBackgroundSuspend();
    }

    private void handleBackgroundStageFailure(String stage, int errorCode) {
        LimeLog.info("Suppressing stageFailed(" + stage + ", " + errorCode + ") while backgrounded");
        StreamBackgroundStateMachine.Action action = backgroundStateMachine.onResumeFatalError();
        if (action == StreamBackgroundStateMachine.Action.STOP_CONNECTION) {
            mainHandler.removeCallbacks(graceTimeoutRunnable);
            endOverlayBackgroundGrace(true);
            stopConnectionForBackgroundSuspend();
        }
    }

    private void handleBackgroundConnectionTerminated(int errorCode) {
        LimeLog.info("Suppressing connectionTerminated(" + errorCode + ") while backgrounded");
        StreamBackgroundStateMachine.Action action = backgroundStateMachine.onConnectionTerminated(
                errorCode == MoonBridge.ML_ERROR_GRACEFUL_TERMINATION);
        if (action == StreamBackgroundStateMachine.Action.STOP_CONNECTION) {
            mainHandler.removeCallbacks(graceTimeoutRunnable);
            endOverlayBackgroundGrace(true);
            stopConnectionForBackgroundSuspend();
        }
    }

    private void handleTier2ResumeError(String errorMessage, boolean stopActiveConn) {
        final String displayMsg = (errorMessage != null && !errorMessage.isEmpty())
                ? errorMessage
                : getResources().getString(R.string.sl_bg_reconnect_failed);
        final boolean needStop = stopActiveConn && conn != null;
        StreamBackgroundStateMachine.Action action = backgroundStateMachine.onResumeFatalError(needStop);
        if (action == StreamBackgroundStateMachine.Action.STOP_CONNECTION) {
            // Keep ERROR_OVERLAY / Retry locked until stopConnectionForBackgroundSuspend() has
            // 100% finished joining native threads and triggers onBackgroundStopComplete().
            pendingResumeErrorMessage = displayMsg;
            showResumeOverlayReconnecting();
            stopConnectionForBackgroundSuspend();
            return;
        }
        if (action != StreamBackgroundStateMachine.Action.SHOW_RESUME_ERROR_OVERLAY) {
            return;
        }
        connectionGeneration++;
        connectionLaunchCancelled.set(true);
        connecting = false;
        connected = false;
        updatePipAutoEnter();
        showResumeOverlayError(displayMsg);
    }

    private void stopConnectionForBackgroundSuspend() {
        captureLocalClipboardBaselineHash();
        connectionGeneration++;
        connectionLaunchCancelled.set(true);
        stopDirectUpgradeObservation(true);
        cancelAllTouches();
        releaseLockedModifiers();
        if (utf8TextSender != null) {
            utf8TextSender.cancelPending();
        }
        if (manualVideoController != null) {
            manualVideoController.cancel();
            manualVideoController = null;
        }
        stopClipboardSync();
        stopMicForwarding();
        connecting = false;
        connected = false;
        updatePipAutoEnter();
        UiHelper.notifyStreamEnded(this);

        final NvConnection connToStop = conn;
        conn = null;
        if (connToStop != null) {
            new Thread(() -> {
                try {
                    connToStop.stop();
                } catch (Exception e) {
                    LimeLog.warning("Background stopConnection error: " + e.getMessage());
                }
                mainHandler.post(this::onBackgroundStopComplete);
            }, "SideLantern-BgStop").start();
        } else {
            mainHandler.post(this::onBackgroundStopComplete);
        }
    }

    private void onBackgroundStopComplete() {
        if (isFinishing() || isDestroyed()) {
            return;
        }
        StreamBackgroundStateMachine.Action action = backgroundStateMachine.onStopComplete();
        handleForegroundReturnAction(action);
    }

    private static boolean isLoopbackHost(String address) {
        if (address == null) {
            return false;
        }
        String host = NetworkRouter.hostOnly(address).toLowerCase(Locale.ROOT);
        return "localhost".equals(host) || "::1".equals(host) || host.startsWith("127.");
    }

    private boolean isCurrentTargetOverlayRoute(NetworkRouter router) {
        String targetIp = remoteTargetIp;
        MeshRoute route = router.getHostRoute(hostPcUuid);
        MeshProvider provider = router.resolveProviderForHostTarget(hostPcUuid, targetIp);
        boolean isOverlayTarget = provider != null && targetIp != null && !targetIp.isEmpty()
                && (provider.isOverlayAddress(targetIp)
                    || router.isOverlayAddressForHost(hostPcUuid, targetIp)
                    || isLoopbackHost(hostAddress));
        return isOverlayRouteForResume(
                isRemoteRoute,
                route,
                provider != null && provider.isEnabled(),
                isOverlayTarget);
    }

    private boolean recoverOverlayRouteForResumeBlocking() {
        if (!isRemoteRoute) {
            return true;
        }
        NetworkRouter router = NetworkRouter.getInstance(this);
        if (!isCurrentTargetOverlayRoute(router)) {
            // Plain WAN / LAN remote route: never gate or fail resume on overlay tunnel state.
            return true;
        }
        MeshProvider provider = router.resolveProviderForHostTarget(hostPcUuid, remoteTargetIp);
        if (provider == null || !provider.isEnabled()) {
            return true;
        }

        String providerId = provider.getId();
        if ("tailscale".equals(providerId)) {
            TailscaleManager ts = TailscaleManager.getInstance(this);
            if (ts.isNeedsRecovery() || !ts.getState().isRunning()) {
                ts.recoverIfNeededBlocking(false);
            }
        } else if ("easytier".equals(providerId)) {
            EasyTierManager et = EasyTierManager.getInstance(this);
            if (et.isNeedsRecovery() || !et.getState().isConnected()) {
                et.recoverIfNeededBlocking(false);
            }
        }

        if (provider.getPhase() != MeshRoute.Phase.RUNNING) {
            LimeLog.warning("Overlay provider " + providerId + " not ready for auto-resume");
            return false;
        }

        MeshRoute.HostBinding binding = router.getBinding(hostPcUuid, providerId);
        String targetIp = (remoteTargetIp != null && !remoteTargetIp.isEmpty())
                ? remoteTargetIp
                : (binding != null ? binding.peerIp : "");
        int basePort = (binding != null && binding.basePort > 0) ? binding.basePort : hostPort;

        if (!targetIp.isEmpty() && isLoopbackHost(hostAddress)
                && (!router.isLoopbackTargetForHost(hostPcUuid) || !provider.isProxyingLoopback())) {
            if (!router.selectTarget(hostPcUuid, providerId, targetIp, basePort)) {
                LimeLog.warning("Failed to re-select overlay loopback target for auto-resume");
                return false;
            }
        }

        return true;
    }

    private void launchTier2AutoResume(SurfaceHolder holder) {
        pendingAutoResumeLaunch = false;
        if (isFinishing() || isDestroyed()
                || backgroundStateMachine.getState() != StreamBackgroundStateMachine.State.RESUMING) {
            return;
        }

        attemptedConnection = true;
        pendingResumeErrorMessage = null;
        showResumeOverlayReconnecting();
        SpinnerDialog.closeDialogs(this);
        Dialog.closeDialogs();
        displayedFailureDialog = false;

        final int gen = ++connectionGeneration;
        connectionLaunchCancelled.set(false);
        final NetworkRouter preCheckRouter = NetworkRouter.getInstance(this);
        final boolean needOverlayRecovery = isCurrentTargetOverlayRoute(preCheckRouter);

        if (!needOverlayRecovery) {
            startFreshConnectionForTier2Resume(holder, gen, 0);
            return;
        }

        new Thread(() -> {
            boolean routeReady = recoverOverlayRouteForResumeBlocking();
            if (!routeReady) {
                runOnUiThread(() -> {
                    if (gen != connectionGeneration || connectionLaunchCancelled.get()
                            || isFinishing() || isDestroyed()) {
                        return;
                    }
                    handleTier2ResumeError(getResources().getString(R.string.sl_bg_reconnect_failed), false);
                });
                return;
            }

            int cappedBitrate = 0;
            NetworkRouter router = NetworkRouter.getInstance(Game.this);
            String targetIp = remoteTargetIp;
            if (isCurrentTargetOverlayRoute(router) && targetIp != null && !targetIp.isEmpty()) {
                String finalMode = router.waitForDirect(
                        hostPcUuid, targetIp, TailscaleFastP2pHelper.PRE_LAUNCH_WAIT_DIRECT_MS);
                TailscaleFastP2pHelper.PreLaunchResult decision = relayBitrateSession.evaluatePreLaunch(
                        true, finalMode, prefConfig.remoteBitrate);
                if (decision.capped) {
                    cappedBitrate = decision.launchBitrateKbps;
                }
            }
            final int effectiveCap = cappedBitrate;
            runOnUiThread(() -> {
                if (gen != connectionGeneration || connectionLaunchCancelled.get()
                        || isFinishing() || isDestroyed()
                        || backgroundStateMachine.getState() != StreamBackgroundStateMachine.State.RESUMING) {
                    return;
                }
                if (!surfaceCreated || activeSurfaceHolder == null
                        || activeSurfaceHolder.getSurface() == null
                        || !activeSurfaceHolder.getSurface().isValid()) {
                    pendingAutoResumeLaunch = true;
                    return;
                }
                startFreshConnectionForTier2Resume(activeSurfaceHolder, gen, effectiveCap);
            });
        }, "SideLantern-AutoResume").start();
    }

    private void startFreshConnectionForTier2Resume(SurfaceHolder holder, int gen, int cappedBitrateKbps) {
        if (gen != connectionGeneration || isFinishing() || isDestroyed()
                || backgroundStateMachine.getState() != StreamBackgroundStateMachine.State.RESUMING) {
            return;
        }

        decoderRenderer = createDecoderRenderer(willStreamHdr);
        decoderRenderer.setRenderTarget(holder);
        audioRenderer = new AndroidAudioRenderer(Game.this, prefConfig.enableAudioFx);

        int activeBitrateKbps = getActiveBitrateKbps();
        StreamConfiguration config = buildStreamConfiguration(activeBitrateKbps);
        conn = createNvConnection(config);
        if (cappedBitrateKbps > 0) {
            conn.setSessionBitrateKbps(cappedBitrateKbps);
        }
        rebuildTouchContexts();
        if (controllerHandler != null) {
            controllerHandler.enableSensors();
        }

        connecting = true;
        connected = false;
        UiHelper.notifyStreamConnecting(Game.this);
        LimeLog.info("Launching Tier 2 in-place auto-resume connection (gen=" + gen + ")");
        conn.start(audioRenderer, decoderRenderer, new GenerationConnectionListener(gen));
    }

    private void setupResumeOverlay() {
        if (rootOverlayContainer == null) {
            return;
        }
        resumeOverlayContainer = new FrameLayout(this);
        resumeOverlayContainer.setBackgroundColor(Color.argb(185, 10, 14, 12));
        resumeOverlayContainer.setClickable(true);
        resumeOverlayContainer.setFocusable(false);
        resumeOverlayContainer.setVisibility(View.GONE);

        LinearLayout card = new LinearLayout(this);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setGravity(Gravity.CENTER_HORIZONTAL);
        int padH = SideLanternTheme.dp(this, 24);
        int padV = SideLanternTheme.dp(this, 20);
        card.setPadding(padH, padV, padH, padV);
        card.setBackground(SideLanternTheme.roundedRectBordered(
                Color.argb(235, 24, 32, 28),
                Color.argb(90, 155, 213, 173),
                SideLanternTheme.dp(this, 1),
                SideLanternTheme.dp(this, 16)));

        resumeOverlayProgress = new ProgressBar(this);
        resumeOverlayProgress.setIndeterminate(true);
        LinearLayout.LayoutParams progressLp = new LinearLayout.LayoutParams(
                SideLanternTheme.dp(this, 36), SideLanternTheme.dp(this, 36));
        progressLp.bottomMargin = SideLanternTheme.dp(this, 14);
        card.addView(resumeOverlayProgress, progressLp);

        resumeOverlayStatusText = new TextView(this);
        resumeOverlayStatusText.setText(R.string.sl_bg_reconnecting);
        resumeOverlayStatusText.setTextColor(0xFFEBF2EC);
        resumeOverlayStatusText.setTextSize(15f);
        resumeOverlayStatusText.setGravity(Gravity.CENTER);
        LinearLayout.LayoutParams textLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        textLp.bottomMargin = SideLanternTheme.dp(this, 16);
        card.addView(resumeOverlayStatusText, textLp);

        LinearLayout buttonRow = new LinearLayout(this);
        buttonRow.setOrientation(LinearLayout.HORIZONTAL);
        buttonRow.setGravity(Gravity.CENTER);
        TvFocusHelper.allowChildFocusOverflow(buttonRow);

        resumeOverlayRetryButton = new Button(this);
        resumeOverlayRetryButton.setText(R.string.sl_bg_retry);
        resumeOverlayRetryButton.setAllCaps(false);
        resumeOverlayRetryButton.setTextColor(0xFF0E1210);
        resumeOverlayRetryButton.setBackground(SideLanternTheme.roundedRect(
                SideLanternTheme.ACCENT_PINE_DARK, SideLanternTheme.dp(this, 10)));
        resumeOverlayRetryButton.setPadding(
                SideLanternTheme.dp(this, 18), SideLanternTheme.dp(this, 8),
                SideLanternTheme.dp(this, 18), SideLanternTheme.dp(this, 8));
        resumeOverlayRetryButton.setVisibility(View.GONE);
        TvFocusHelper.applyFocusRing(resumeOverlayRetryButton, 10f, true);
        resumeOverlayRetryButton.setOnClickListener(v -> {
            StreamBackgroundStateMachine.Action action = backgroundStateMachine.onUserRetry();
            if (action == StreamBackgroundStateMachine.Action.START_AUTO_RESUME) {
                if (surfaceCreated && activeSurfaceHolder != null
                        && activeSurfaceHolder.getSurface() != null
                        && activeSurfaceHolder.getSurface().isValid()) {
                    launchTier2AutoResume(activeSurfaceHolder);
                } else {
                    showResumeOverlayReconnecting();
                    pendingAutoResumeLaunch = true;
                }
            }
        });
        LinearLayout.LayoutParams retryLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        retryLp.rightMargin = SideLanternTheme.dp(this, 12);
        buttonRow.addView(resumeOverlayRetryButton, retryLp);

        resumeOverlayExitButton = new Button(this);
        resumeOverlayExitButton.setText(R.string.sl_bg_exit_stream);
        resumeOverlayExitButton.setAllCaps(false);
        resumeOverlayExitButton.setTextColor(0xFFEBF2EC);
        resumeOverlayExitButton.setBackground(SideLanternTheme.roundedRectBordered(
                Color.argb(60, 255, 255, 255),
                Color.argb(110, 255, 255, 255),
                SideLanternTheme.dp(this, 1),
                SideLanternTheme.dp(this, 10)));
        resumeOverlayExitButton.setPadding(
                SideLanternTheme.dp(this, 18), SideLanternTheme.dp(this, 8),
                SideLanternTheme.dp(this, 18), SideLanternTheme.dp(this, 8));
        TvFocusHelper.applyFocusRing(resumeOverlayExitButton, 10f);
        resumeOverlayExitButton.setOnClickListener(v -> exitStreamSession());
        buttonRow.addView(resumeOverlayExitButton, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        card.addView(buttonRow, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        FrameLayout.LayoutParams cardLp = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.CENTER);
        int margin = SideLanternTheme.dp(this, 24);
        cardLp.setMargins(margin, margin, margin, margin);
        resumeOverlayContainer.addView(card, cardLp);

        rootOverlayContainer.addView(resumeOverlayContainer, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
    }

    private void showResumeOverlayReconnecting() {
        if (resumeOverlayContainer == null) {
            return;
        }
        if (controllerHandler != null) {
            controllerHandler.setOverlayBlockingInput(true);
            controllerHandler.clearInputState();
        }
        if (streamView != null) {
            streamView.setFocusable(false);
            streamView.setFocusableInTouchMode(false);
            streamView.clearFocus();
        }
        resumeOverlayProgress.setVisibility(View.VISIBLE);
        resumeOverlayStatusText.setText(R.string.sl_bg_reconnecting);
        resumeOverlayRetryButton.setVisibility(View.GONE);
        resumeOverlayContainer.setVisibility(View.VISIBLE);
        resumeOverlayContainer.bringToFront();
        resumeOverlayContainer.post(() -> TvFocusHelper.requestInitialTvFocus(resumeOverlayContainer, resumeOverlayExitButton));
    }

    private void showResumeOverlayError(String message) {
        if (resumeOverlayContainer == null) {
            return;
        }
        if (controllerHandler != null) {
            controllerHandler.setOverlayBlockingInput(true);
            controllerHandler.clearInputState();
        }
        if (streamView != null) {
            streamView.setFocusable(false);
            streamView.setFocusableInTouchMode(false);
            streamView.clearFocus();
        }
        resumeOverlayProgress.setVisibility(View.GONE);
        resumeOverlayStatusText.setText(message);
        resumeOverlayRetryButton.setVisibility(View.VISIBLE);
        resumeOverlayContainer.setVisibility(View.VISIBLE);
        resumeOverlayContainer.bringToFront();
        resumeOverlayContainer.post(() -> TvFocusHelper.requestInitialTvFocus(resumeOverlayContainer, resumeOverlayRetryButton));
    }

    private void hideResumeOverlay() {
        if (resumeOverlayContainer != null) {
            resumeOverlayContainer.setVisibility(View.GONE);
            syncControllerOverlayBlocking(true);
            restoreStreamViewFocus();
        }
    }

    /**
     * Guards {@link NvConnectionListener} callbacks with the connection's generation token so
     * stale events from a torn-down {@link NvConnection} can never affect a freshly resumed one.
     */
    private final class GenerationConnectionListener implements NvConnectionListener {
        private final int gen;

        GenerationConnectionListener(int gen) {
            this.gen = gen;
        }

        private boolean isCurrent() {
            return gen == connectionGeneration;
        }

        @Override
        public void stageStarting(String stage) {
            if (isCurrent()) {
                Game.this.stageStarting(stage);
            }
        }

        @Override
        public void stageComplete(String stage) {
            if (isCurrent()) {
                Game.this.stageComplete(stage);
            }
        }

        @Override
        public void stageFailed(String stage, int portFlags, int errorCode) {
            if (isCurrent()) {
                Game.this.handleStageFailedForGen(gen, stage, portFlags, errorCode);
            }
        }

        @Override
        public void connectionStarted() {
            if (isCurrent()) {
                Game.this.handleConnectionStartedForGen(gen);
            }
        }

        @Override
        public void connectionTerminated(int errorCode) {
            if (isCurrent()) {
                Game.this.handleConnectionTerminatedForGen(gen, errorCode);
            }
        }

        @Override
        public void connectionStatusUpdate(int connectionStatus) {
            if (isCurrent()) {
                Game.this.connectionStatusUpdate(connectionStatus);
            }
        }

        @Override
        public void displayMessage(String message) {
            if (isCurrent()) {
                Game.this.displayMessage(message);
            }
        }

        @Override
        public void displayTransientMessage(String message) {
            if (isCurrent()) {
                Game.this.displayTransientMessage(message);
            }
        }

        @Override
        public void rumble(short controllerNumber, short lowFreqMotor, short highFreqMotor) {
            if (isCurrent()) {
                Game.this.rumble(controllerNumber, lowFreqMotor, highFreqMotor);
            }
        }

        @Override
        public void rumbleTriggers(short controllerNumber, short leftTrigger, short rightTrigger) {
            if (isCurrent()) {
                Game.this.rumbleTriggers(controllerNumber, leftTrigger, rightTrigger);
            }
        }

        @Override
        public void setHdrMode(boolean enabled, byte[] hdrMetadata) {
            if (isCurrent()) {
                Game.this.setHdrMode(enabled, hdrMetadata);
            }
        }

        @Override
        public void setMotionEventState(short controllerNumber, byte motionType, short reportRateHz) {
            if (isCurrent()) {
                Game.this.setMotionEventState(controllerNumber, motionType, reportRateHz);
            }
        }

        @Override
        public void setControllerLED(short controllerNumber, byte r, byte g, byte b) {
            if (isCurrent()) {
                Game.this.setControllerLED(controllerNumber, r, g, b);
            }
        }
    }
}
