package com.limelight.ui;

import android.app.AlertDialog;
import android.content.Context;
import android.content.res.ColorStateList;
import android.graphics.Color;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.os.Handler;
import android.os.Looper;
import android.text.InputType;
import android.text.TextUtils;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewGroup;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.SeekBar;
import android.widget.TextView;
import android.widget.Toast;

import com.limelight.R;
import com.limelight.binding.input.KeyboardShortcut;
import com.limelight.binding.input.KeyboardShortcutStore;
import com.limelight.nvstream.ManualVideoController;
import com.limelight.nvstream.http.ManualVideoSettings;
import com.limelight.nvstream.mic.MicProtocol.MicMode;
import com.limelight.nvstream.mic.MicProtocol.MicUiState;
import com.limelight.nvstream.mic.MicStateMachine.StatusSnapshot;
import com.limelight.preferences.PreferenceConfiguration;
import com.limelight.utils.UiHelper;

import java.util.ArrayList;
import java.util.List;
import java.util.Locale;

/**
 * SideLantern in-stream right-edge sidebar overlay.
 * Features:
 * - Full-screen transparent dismiss mask (consumes touches outside panel)
 * - Right vertical 76dp dark function rail (Stream Settings, Keyboard toggle, Shortcuts, Show Desktop action)
 * - Top session bar with active section title and red Exit Stream button
 * - Stream Settings tab showing ONLY live hot-switchable items (no descriptions):
 *   Resolution / FPS / Bitrate (when manual video available), Touch Mode, On-Screen Controls (Touchpad only),
 *   Statistics Overlay, plus compact applying/error notice.
 */
public class StreamSidebarOverlay extends FrameLayout {
    public interface Callbacks {
        void onDismissed();
        void onExitStream();
        default void onQuitAppAndExit() {}
        void onRotateScreen();
        void onToggleKeyboard();
        void onResolutionSelected(int width, int height);
        void onFrameRateSelected(int fps);
        default void onBitrateTouchStarted() {}
        void onBitrateCommitted(int bitrateBudgetKbps);
        void onTouchModeChanged(int touchMode);
        void onOnScreenControlsChanged(boolean enabled);
        void onCustomizeGamepadLayout();
        void onStatisticsOverlayChanged(boolean enabled);
        default void onMicModeSelected(MicMode mode) {}
        default void onMicToggleMuteOrManual() {}
        void onTriggerShortcut(KeyboardShortcut shortcut);
        void onShortcutEditorOpened();
    }

    private static final int TAB_STREAM = 0;
    private static final int TAB_SHORTCUTS = 2;
    public static final int TV_PANEL_WIDTH_DP = 372;

    private static final int[][] RESOLUTION_PRESETS = new int[][]{
            {640, 360},
            {854, 480},
            {1280, 720},
            {1920, 1080},
            {2560, 1440},
            {3840, 2160}
    };
    private static final String[] RESOLUTION_LABELS = new String[]{
            "360p", "480p", "720p", "1080p", "1440p", "4K"
    };
    private static final int[][] TV_RESOLUTION_PRESETS = new int[][]{
            {1280, 720},
            {1920, 1080},
            {2560, 1440},
            {3840, 2160}
    };
    private static final String[] TV_RESOLUTION_LABELS = new String[]{
            "720p", "1080p", "1440p", "4K"
    };
    private static final int[] STANDARD_FPS = new int[]{30, 60, 90, 120};

    // Bitrate steps in kbps (matching iOS SideLantern 0.5 Mbps - 150 Mbps curve)
    private static final int[] BITRATE_STEPS = new int[]{
            500, 1000, 1500, 2000, 2500, 3000, 4000, 5000, 6000, 7000, 8000, 9000, 10000,
            12000, 15000, 18000, 20000, 25000, 30000, 35000, 40000, 45000, 50000,
            60000, 70000, 80000, 90000, 100000, 120000, 150000
    };

    private Callbacks callbacks;
    private final LinearLayout panelContainer;
    private final LinearLayout contentColumn;
    private final LinearLayout grabberContainer;
    private final View railDivider;
    private final LinearLayout rail;
    private final TextView headerTitle;
    private final TextView exitButton;
    private final TextView quitAppButton;
    private final TextView desktopButton;

    // Content tabs
    private final ScrollView streamScrollView;
    private final KeyboardShortcutsPanel shortcutsPanel;

    // Rail buttons
    private final LinearLayout railStreamBtn;
    private final LinearLayout railKeyboardBtn;
    private final LinearLayout railShortcutsBtn;
    private final LinearLayout railDesktopBtn;

    // Stream settings controls
    private final boolean isTelevision;
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final TvFocusHelper.NonTouchSeekBarCommitter bitrateCommitter;
    private final TextView statusNoticeView;
    private final LinearLayout manualVideoGroup;
    private final LinearLayout resolutionGridContainer;
    private final LinearLayout fpsRowContainer;
    private final TextView bitrateLabel;
    private final SeekBar bitrateSeekBar;
    private final TextView touchModeHeader;
    private final LinearLayout touchModeRow;
    private final LinearLayout oscGroup;
    private final LinearLayout oscRow;
    private final LinearLayout micGroup;
    private final LinearLayout micModeRow;
    private final TextView micActionButton;
    private final TextView micStatusView;
    private final LinearLayout statsRow;

    private int activeTab = TAB_STREAM;
    private String hostPlatform;
    private boolean keyboardVisible = false;
    private boolean manualVideoAvailable = false;
    private int currentWidth = 1920;
    private int currentHeight = 1080;
    private int currentFps = 60;
    private int currentBitrateBudgetKbps = 20000;
    private boolean remoteRoute = false;
    private int touchMode = PreferenceConfiguration.TOUCH_MODE_TRACKPAD;
    private boolean oscEnabled = false;
    private boolean statsEnabled = false;
    private StatusSnapshot micSnapshot = null;
    private boolean updatingSeekBar = false;
    private String lastErrorNoticeKey = null;
    private int navBottomInset = 0;
    private int imeBottomInset = 0;

    public StreamSidebarOverlay(Context context, KeyboardShortcutStore shortcutStore) {
        super(context);
        this.isTelevision = UiHelper.isTelevision(context);
        setVisibility(GONE);

        // Full-screen transparent dismiss mask
        View dismissMask = new View(context);
        dismissMask.setBackgroundColor(0x01000000);
        dismissMask.setClickable(true);
        dismissMask.setFocusable(false);
        dismissMask.setFocusableInTouchMode(false);
        dismissMask.setOnClickListener(v -> dismiss());
        addView(dismissMask, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));

        // Adaptive SideLantern panel (Bottom Sheet in portrait, Right-Edge Drawer in landscape)
        panelContainer = new LinearLayout(context);
        panelContainer.setOrientation(LinearLayout.HORIZONTAL);
        panelContainer.setClickable(true);
        panelContainer.setFocusable(false);
        panelContainer.setFocusableInTouchMode(false);
        panelContainer.setClipToOutline(true);
        FrameLayout.LayoutParams panelLp = new FrameLayout.LayoutParams(
                dp(420), ViewGroup.LayoutParams.MATCH_PARENT, Gravity.END);
        addView(panelContainer, panelLp);

        // Primary content column
        contentColumn = new LinearLayout(context);
        contentColumn.setOrientation(LinearLayout.VERTICAL);
        panelContainer.addView(contentColumn, new LinearLayout.LayoutParams(
                0, ViewGroup.LayoutParams.MATCH_PARENT, 1f));

        // Grabber pill (shown only in portrait bottom-sheet mode)
        grabberContainer = new LinearLayout(context);
        grabberContainer.setOrientation(LinearLayout.HORIZONTAL);
        grabberContainer.setGravity(Gravity.CENTER);
        grabberContainer.setBackgroundColor(SideLanternTheme.surface(context));
        grabberContainer.setPadding(0, dp(8), 0, dp(2));
        View grabberPill = new View(context);
        grabberPill.setBackground(SideLanternTheme.roundedRect(
                SideLanternTheme.withAlpha(SideLanternTheme.textSecondary(context), 0x66), dp(2)));
        grabberContainer.addView(grabberPill, new LinearLayout.LayoutParams(dp(38), dp(4)));
        grabberContainer.setVisibility(GONE);
        contentColumn.addView(grabberContainer, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        // Top header bar (clean title only)
        LinearLayout topBar = new LinearLayout(context);
        topBar.setOrientation(LinearLayout.HORIZONTAL);
        topBar.setGravity(Gravity.CENTER_VERTICAL);
        topBar.setBackgroundColor(SideLanternTheme.surface(context));
        topBar.setPadding(dp(16), dp(12), dp(16), dp(12));

        headerTitle = new TextView(context);
        headerTitle.setTextColor(SideLanternTheme.textPrimary(context));
        headerTitle.setTextSize(17);
        headerTitle.setTypeface(null, Typeface.BOLD);
        topBar.addView(headerTitle, new LinearLayout.LayoutParams(
                0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        contentColumn.addView(topBar, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        View topDivider = new View(context);
        topDivider.setBackgroundColor(SideLanternTheme.divider(context));
        contentColumn.addView(topDivider, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, dp(1)));

        // Dedicated quick action row above settings content:
        // Phone/tablet: Rotate Screen | Exit Stream (unchanged)
        // Android TV:   [Exit Stream | Quit App & Exit] + [Show Desktop]
        LinearLayout quickActionRow = new LinearLayout(context);
        quickActionRow.setOrientation(isTelevision ? LinearLayout.VERTICAL : LinearLayout.HORIZONTAL);
        quickActionRow.setGravity(Gravity.CENTER_VERTICAL);
        quickActionRow.setPadding(dp(16), dp(10), dp(16), dp(10));
        TvFocusHelper.allowChildFocusOverflow(quickActionRow);

        TextView rotateButton = new TextView(context);
        rotateButton.setText(R.string.sl_sidebar_rotate_screen);
        rotateButton.setTextColor(SideLanternTheme.textPrimary(context));
        rotateButton.setTextSize(13);
        rotateButton.setTypeface(null, Typeface.BOLD);
        rotateButton.setGravity(Gravity.CENTER);
        rotateButton.setMaxLines(1);
        rotateButton.setEllipsize(TextUtils.TruncateAt.END);
        rotateButton.setPadding(dp(10), dp(10), dp(10), dp(10));
        rotateButton.setBackground(SideLanternTheme.roundedRectBordered(
                SideLanternTheme.surface(context), SideLanternTheme.divider(context), dp(1), dp(10)));
        rotateButton.setOnClickListener(v -> {
            if (callbacks != null) {
                callbacks.onRotateScreen();
            }
        });
        TvFocusHelper.applyFocusRing(rotateButton, 10f);
        TvFocusHelper.setFocusKey(rotateButton, "sidebar:rotate");

        int dangerColor = SideLanternTheme.dangerRed(context);
        exitButton = new TextView(context);
        exitButton.setText(R.string.sl_sidebar_exit_stream);
        exitButton.setTextColor(dangerColor);
        exitButton.setTextSize(13);
        exitButton.setTypeface(null, Typeface.BOLD);
        exitButton.setGravity(Gravity.CENTER);
        exitButton.setMaxLines(1);
        exitButton.setEllipsize(TextUtils.TruncateAt.END);
        exitButton.setPadding(dp(10), dp(10), dp(10), dp(10));
        exitButton.setBackground(SideLanternTheme.roundedRectBordered(
                SideLanternTheme.withAlpha(dangerColor, 0x22),
                SideLanternTheme.withAlpha(dangerColor, 0x55),
                dp(1), dp(10)));
        exitButton.setOnClickListener(v -> {
            disableExitButtons();
            if (callbacks != null) {
                callbacks.onExitStream();
            }
        });
        TvFocusHelper.applyFocusRing(exitButton, 10f);
        TvFocusHelper.setFocusKey(exitButton, "sidebar:exit");

        quitAppButton = new TextView(context);
        quitAppButton.setText(R.string.sl_sidebar_quit_app);
        quitAppButton.setTextColor(dangerColor);
        quitAppButton.setTextSize(13);
        quitAppButton.setTypeface(null, Typeface.BOLD);
        quitAppButton.setGravity(Gravity.CENTER);
        quitAppButton.setMaxLines(1);
        quitAppButton.setEllipsize(TextUtils.TruncateAt.END);
        quitAppButton.setPadding(dp(10), dp(10), dp(10), dp(10));
        quitAppButton.setBackground(SideLanternTheme.roundedRectBordered(
                SideLanternTheme.withAlpha(dangerColor, 0x16),
                SideLanternTheme.withAlpha(dangerColor, 0x55),
                dp(1), dp(10)));
        quitAppButton.setOnClickListener(v -> {
            disableExitButtons();
            if (callbacks != null) {
                callbacks.onQuitAppAndExit();
            }
        });
        TvFocusHelper.applyFocusRing(quitAppButton, 10f);
        TvFocusHelper.setFocusKey(quitAppButton, "sidebar:quit_app");

        desktopButton = new TextView(context);
        desktopButton.setText(R.string.sl_sidebar_desktop);
        desktopButton.setTextColor(SideLanternTheme.textPrimary(context));
        desktopButton.setTextSize(13);
        desktopButton.setTypeface(null, Typeface.BOLD);
        desktopButton.setGravity(Gravity.CENTER);
        desktopButton.setMaxLines(1);
        desktopButton.setEllipsize(TextUtils.TruncateAt.END);
        desktopButton.setPadding(dp(10), dp(10), dp(10), dp(10));
        desktopButton.setBackground(SideLanternTheme.roundedRectBordered(
                SideLanternTheme.surface(context), SideLanternTheme.divider(context), dp(1), dp(10)));
        desktopButton.setOnClickListener(v -> {
            if (callbacks != null) {
                callbacks.onTriggerShortcut(KeyboardShortcut.showDesktopShortcut(context, hostPlatform));
            }
            dismiss();
        });
        TvFocusHelper.applyFocusRing(desktopButton, 10f);
        TvFocusHelper.setFocusKey(desktopButton, "sidebar:desktop");

        if (isTelevision) {
            rotateButton.setVisibility(GONE);

            LinearLayout tvExitRow = new LinearLayout(context);
            tvExitRow.setOrientation(LinearLayout.HORIZONTAL);
            tvExitRow.setGravity(Gravity.CENTER_VERTICAL);
            TvFocusHelper.allowChildFocusOverflow(tvExitRow);

            LinearLayout.LayoutParams exitLp = new LinearLayout.LayoutParams(
                    0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
            exitLp.rightMargin = dp(8);
            tvExitRow.addView(exitButton, exitLp);
            tvExitRow.addView(quitAppButton, new LinearLayout.LayoutParams(
                    0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
            quickActionRow.addView(tvExitRow, new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

            LinearLayout.LayoutParams desktopLp = new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
            desktopLp.topMargin = dp(8);
            quickActionRow.addView(desktopButton, desktopLp);
        } else {
            quitAppButton.setVisibility(GONE);
            desktopButton.setVisibility(GONE);

            LinearLayout.LayoutParams rotateLp = new LinearLayout.LayoutParams(
                    0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
            rotateLp.rightMargin = dp(8);
            quickActionRow.addView(rotateButton, rotateLp);
            quickActionRow.addView(exitButton, new LinearLayout.LayoutParams(
                    0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        }

        // Actions row sits directly under the grabber, above the section title (iOS order)
        contentColumn.addView(quickActionRow, 1, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        View actionDivider = new View(context);
        actionDivider.setBackgroundColor(SideLanternTheme.divider(context));
        contentColumn.addView(actionDivider, 2, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, dp(1)));

        // Content stack
        FrameLayout contentStack = new FrameLayout(context);
        contentColumn.addView(contentStack, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f));

        // Tab 0: Live Stream Settings
        streamScrollView = new ScrollView(context);
        TvFocusHelper.allowChildFocusOverflow(streamScrollView);
        LinearLayout settingsBody = new LinearLayout(context);
        settingsBody.setOrientation(LinearLayout.VERTICAL);
        settingsBody.setPadding(dp(16), dp(12), dp(16), dp(24));
        TvFocusHelper.allowChildFocusOverflow(settingsBody);

        int goldColor = SideLanternTheme.accentGold(context);
        statusNoticeView = new TextView(context);
        statusNoticeView.setTextSize(12);
        statusNoticeView.setTextColor(goldColor);
        statusNoticeView.setBackground(SideLanternTheme.roundedRect(
                SideLanternTheme.withAlpha(goldColor, 0x26), dp(8)));
        statusNoticeView.setPadding(dp(10), dp(8), dp(10), dp(8));
        statusNoticeView.setVisibility(GONE);
        LinearLayout.LayoutParams noticeLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        noticeLp.bottomMargin = dp(10);
        settingsBody.addView(statusNoticeView, noticeLp);

        // Manual Video Group (only visible when supported by host)
        manualVideoGroup = new LinearLayout(context);
        manualVideoGroup.setOrientation(LinearLayout.VERTICAL);
        manualVideoGroup.setVisibility(GONE);
        TvFocusHelper.allowChildFocusOverflow(manualVideoGroup);

        manualVideoGroup.addView(makeSectionLabel(context.getString(R.string.sl_settings_resolution)));
        resolutionGridContainer = new LinearLayout(context);
        resolutionGridContainer.setOrientation(LinearLayout.VERTICAL);
        TvFocusHelper.allowChildFocusOverflow(resolutionGridContainer);
        manualVideoGroup.addView(resolutionGridContainer);

        manualVideoGroup.addView(makeSectionLabel(context.getString(R.string.sl_settings_framerate)));
        fpsRowContainer = new LinearLayout(context);
        fpsRowContainer.setOrientation(LinearLayout.HORIZONTAL);
        TvFocusHelper.allowChildFocusOverflow(fpsRowContainer);
        manualVideoGroup.addView(fpsRowContainer);

        bitrateLabel = makeSectionLabel(formatBitrateLabel(currentBitrateBudgetKbps));
        manualVideoGroup.addView(bitrateLabel);

        bitrateCommitter = new TvFocusHelper.NonTouchSeekBarCommitter(
                new TvFocusHelper.NonTouchSeekBarCommitter.Scheduler() {
                    @Override
                    public void schedule(Runnable action, long delayMs) {
                        mainHandler.postDelayed(action, delayMs);
                    }

                    @Override
                    public void cancel(Runnable action) {
                        mainHandler.removeCallbacks(action);
                    }
                },
                TvFocusHelper.BITRATE_DPAD_COMMIT_DEBOUNCE_MS,
                new TvFocusHelper.NonTouchSeekBarCommitter.Listener() {
                    @Override
                    public void onInteractionStarted() {
                        if (callbacks != null) {
                            callbacks.onBitrateTouchStarted();
                        }
                    }

                    @Override
                    public void onCommitValue(int kbps) {
                        currentBitrateBudgetKbps = kbps;
                        bitrateLabel.setText(formatBitrateLabel(kbps));
                        if (callbacks != null) {
                            callbacks.onBitrateCommitted(kbps);
                        }
                    }
                });

        bitrateSeekBar = new SeekBar(context);
        bitrateSeekBar.setMax(BITRATE_STEPS.length - 1);
        bitrateSeekBar.setProgress(findClosestBitrateIndex(currentBitrateBudgetKbps));
        ColorStateList accentTint = ColorStateList.valueOf(SideLanternTheme.accent(context));
        bitrateSeekBar.setProgressTintList(accentTint);
        bitrateSeekBar.setThumbTintList(accentTint);
        bitrateSeekBar.setPadding(dp(12), dp(8), dp(12), dp(8));
        TvFocusHelper.applyFocusRing(bitrateSeekBar, 8f);
        TvFocusHelper.setFocusKey(bitrateSeekBar, "sidebar:bitrate");
        bitrateSeekBar.setOnTouchListener((v, event) -> {
            int action = event.getActionMasked();
            if (action == MotionEvent.ACTION_DOWN) {
                if (v.getParent() != null) {
                    v.getParent().requestDisallowInterceptTouchEvent(true);
                }
            } else if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_CANCEL) {
                if (v.getParent() != null) {
                    v.getParent().requestDisallowInterceptTouchEvent(false);
                }
            }
            return false;
        });
        bitrateSeekBar.setOnSeekBarChangeListener(new SeekBar.OnSeekBarChangeListener() {
            @Override
            public void onProgressChanged(SeekBar seekBar, int progress, boolean fromUser) {
                if (updatingSeekBar) return;
                int kbps = BITRATE_STEPS[Math.max(0, Math.min(progress, BITRATE_STEPS.length - 1))];
                bitrateLabel.setText(formatBitrateLabel(kbps));
                bitrateCommitter.onProgressChanged(kbps, fromUser);
            }

            @Override
            public void onStartTrackingTouch(SeekBar seekBar) {
                bitrateCommitter.onTouchStart();
            }

            @Override
            public void onStopTrackingTouch(SeekBar seekBar) {
                if (seekBar.getParent() != null) {
                    seekBar.getParent().requestDisallowInterceptTouchEvent(false);
                }
                int idx = Math.max(0, Math.min(seekBar.getProgress(), BITRATE_STEPS.length - 1));
                int kbps = BITRATE_STEPS[idx];
                bitrateCommitter.onTouchStop(kbps);
            }
        });
        LinearLayout.LayoutParams seekLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        seekLp.bottomMargin = dp(8);
        manualVideoGroup.addView(bitrateSeekBar, seekLp);

        settingsBody.addView(manualVideoGroup);

        // Touch Mode (hidden on TV)
        touchModeHeader = makeSectionLabel(context.getString(R.string.sl_settings_touch));
        settingsBody.addView(touchModeHeader);
        touchModeRow = new LinearLayout(context);
        touchModeRow.setOrientation(LinearLayout.HORIZONTAL);
        TvFocusHelper.allowChildFocusOverflow(touchModeRow);
        settingsBody.addView(touchModeRow);
        if (isTelevision) {
            touchModeHeader.setVisibility(GONE);
            touchModeRow.setVisibility(GONE);
        }

        // On-Screen Controls (Touchpad mode only, hidden on TV)
        oscGroup = new LinearLayout(context);
        oscGroup.setOrientation(LinearLayout.VERTICAL);
        TvFocusHelper.allowChildFocusOverflow(oscGroup);
        oscGroup.addView(makeSectionLabel(context.getString(R.string.sl_settings_controls)));
        oscRow = new LinearLayout(context);
        oscRow.setOrientation(LinearLayout.HORIZONTAL);
        TvFocusHelper.allowChildFocusOverflow(oscRow);
        oscGroup.addView(oscRow);

        TextView customizeOscButton = new TextView(context);
        customizeOscButton.setText(R.string.sl_osc_customize_layout);
        customizeOscButton.setTextColor(SideLanternTheme.accent(context));
        customizeOscButton.setTextSize(13);
        customizeOscButton.setTypeface(null, Typeface.BOLD);
        customizeOscButton.setGravity(Gravity.CENTER);
        customizeOscButton.setMaxLines(1);
        customizeOscButton.setEllipsize(TextUtils.TruncateAt.END);
        customizeOscButton.setPadding(dp(10), dp(10), dp(10), dp(10));
        customizeOscButton.setBackground(SideLanternTheme.roundedRectBordered(
                SideLanternTheme.surface(context),
                SideLanternTheme.withAlpha(SideLanternTheme.accent(context), 0x66),
                dp(1), dp(8)));
        customizeOscButton.setOnClickListener(v -> {
            if (callbacks != null) {
                callbacks.onCustomizeGamepadLayout();
            }
        });
        TvFocusHelper.applyFocusRing(customizeOscButton, 8f);
        TvFocusHelper.setFocusKey(customizeOscButton, "sidebar:osc:customize");
        LinearLayout.LayoutParams custOscLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        custOscLp.topMargin = dp(8);
        oscGroup.addView(customizeOscButton, custOscLp);
        // QLink v5.0: hide virtual gamepad controls on mobile to keep the stream toolbar clean.
        oscGroup.setVisibility(GONE);
        settingsBody.addView(oscGroup);

        // Microphone Forwarding (shown only when host supports /sidelantern/v1/mic)
        micGroup = new LinearLayout(context);
        micGroup.setOrientation(LinearLayout.VERTICAL);
        micGroup.setVisibility(GONE);
        TvFocusHelper.allowChildFocusOverflow(micGroup);
        micGroup.addView(makeSectionLabel(context.getString(R.string.sl_settings_mic)));

        micModeRow = new LinearLayout(context);
        micModeRow.setOrientation(LinearLayout.HORIZONTAL);
        TvFocusHelper.allowChildFocusOverflow(micModeRow);
        micGroup.addView(micModeRow);

        micActionButton = new TextView(context);
        micActionButton.setTextSize(13);
        micActionButton.setTypeface(null, Typeface.BOLD);
        micActionButton.setGravity(Gravity.CENTER);
        micActionButton.setMaxLines(1);
        micActionButton.setEllipsize(TextUtils.TruncateAt.END);
        micActionButton.setPadding(dp(10), dp(10), dp(10), dp(10));
        micActionButton.setOnClickListener(v -> {
            if (callbacks != null) {
                callbacks.onMicToggleMuteOrManual();
            }
        });
        TvFocusHelper.applyFocusRing(micActionButton, 8f);
        TvFocusHelper.setFocusKey(micActionButton, "sidebar:mic:toggle");
        LinearLayout.LayoutParams micBtnLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        micBtnLp.topMargin = dp(8);
        micGroup.addView(micActionButton, micBtnLp);

        micStatusView = new TextView(context);
        micStatusView.setTextSize(12);
        micStatusView.setPadding(dp(2), dp(6), dp(2), 0);
        micGroup.addView(micStatusView, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        settingsBody.addView(micGroup);

        // Statistics Overlay
        settingsBody.addView(makeSectionLabel(context.getString(R.string.sl_settings_statistics)));
        statsRow = new LinearLayout(context);
        statsRow.setOrientation(LinearLayout.HORIZONTAL);
        TvFocusHelper.allowChildFocusOverflow(statsRow);
        settingsBody.addView(statsRow);

        streamScrollView.addView(settingsBody, new ViewGroup.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
        contentStack.addView(streamScrollView, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));

        // Tab 2: Shortcuts panel
        shortcutsPanel = new KeyboardShortcutsPanel(context, shortcutStore);
        shortcutsPanel.setCallbacks(new KeyboardShortcutsPanel.Callbacks() {
            @Override
            public void onTriggerShortcut(KeyboardShortcut shortcut) {
                if (callbacks != null) {
                    callbacks.onTriggerShortcut(shortcut);
                }
            }

            @Override
            public void onEditingStarted() {
                if (callbacks != null) {
                    callbacks.onShortcutEditorOpened();
                }
            }
        });
        shortcutsPanel.setVisibility(GONE);
        contentStack.addView(shortcutsPanel, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));

        // Divider between content and function rail (horizontal in portrait, vertical in landscape)
        railDivider = new View(context);
        railDivider.setBackgroundColor(SideLanternTheme.divider(context));
        panelContainer.addView(railDivider, new LinearLayout.LayoutParams(
                dp(1), ViewGroup.LayoutParams.MATCH_PARENT));

        // Function rail (bottom tab bar in portrait, right vertical rail in landscape)
        rail = new LinearLayout(context);
        rail.setOrientation(LinearLayout.VERTICAL);
        rail.setBackgroundColor(SideLanternTheme.surface(context));
        rail.setPadding(dp(6), dp(14), dp(6), dp(14));
        rail.setGravity(Gravity.CENTER_HORIZONTAL);
        TvFocusHelper.allowChildFocusOverflow(rail);
        panelContainer.addView(rail, new LinearLayout.LayoutParams(
                dp(76), ViewGroup.LayoutParams.MATCH_PARENT));

        railStreamBtn = makeRailButton("⚙", context.getString(R.string.sl_sidebar_stream), "sidebar:rail:stream", () -> selectTab(TAB_STREAM));
        railKeyboardBtn = makeRailButton("⌨", context.getString(R.string.sl_sidebar_keyboard), "sidebar:rail:keyboard", () -> {
            if (callbacks != null) {
                callbacks.onToggleKeyboard();
            }
        });
        railShortcutsBtn = makeRailButton("⌘", context.getString(R.string.sl_sidebar_shortcuts), "sidebar:rail:shortcuts", () -> selectTab(TAB_SHORTCUTS));
        railDesktopBtn = makeRailButton("🖥", context.getString(R.string.sl_sidebar_desktop), "sidebar:rail:desktop", () -> {
            if (callbacks != null) {
                callbacks.onTriggerShortcut(KeyboardShortcut.showDesktopShortcut(context, hostPlatform));
            }
        });

        rail.addView(railStreamBtn);
        rail.addView(railKeyboardBtn);
        rail.addView(railShortcutsBtn);
        rail.addView(railDesktopBtn);

        if (isTelevision) {
            railDivider.setVisibility(GONE);
            rail.setVisibility(GONE);
        }

        rebuildResolutionGrid();
        rebuildFpsRow();
        rebuildControlToggles();
        selectTab(TAB_STREAM);
        updatePanelWidth();
    }

    public void setCallbacks(Callbacks callbacks) {
        this.callbacks = callbacks;
    }

    public void setHostPlatform(String hostPlatform) {
        this.hostPlatform = hostPlatform;
        shortcutsPanel.setHostPlatform(hostPlatform);
    }

    public void setRemoteRoute(boolean remoteRoute) {
        this.remoteRoute = remoteRoute;
        if (!bitrateCommitter.isInteractionActive()) {
            bitrateLabel.setText(formatBitrateLabel(currentBitrateBudgetKbps));
        }
    }

    public boolean isOpen() {
        return getVisibility() == VISIBLE;
    }

    public void open() {
        updatePanelWidth();
        resetExitButton();
        setVisibility(VISIBLE);
        bringToFront();
        post(() -> {
            if (!isOpen()) {
                return;
            }
            TvFocusHelper.requestInitialTvFocus(panelContainer, findInitialFocusTarget());
        });
    }

    public void dismiss() {
        bitrateCommitter.cancel();
        if (bitrateSeekBar.getParent() != null) {
            bitrateSeekBar.getParent().requestDisallowInterceptTouchEvent(false);
        }
        if (getVisibility() != GONE) {
            setVisibility(GONE);
            if (callbacks != null) {
                callbacks.onDismissed();
            }
        }
    }

    @Override
    protected void onDetachedFromWindow() {
        super.onDetachedFromWindow();
        bitrateCommitter.cancel();
    }

    private void disableExitButtons() {
        exitButton.setEnabled(false);
        exitButton.setAlpha(0.5f);
        quitAppButton.setEnabled(false);
        quitAppButton.setAlpha(0.5f);
    }

    public void resetExitButton() {
        exitButton.setEnabled(true);
        exitButton.setAlpha(1f);
        quitAppButton.setEnabled(true);
        quitAppButton.setAlpha(1f);
    }

    public static int[][] getResolutionPresets(boolean television) {
        return television ? TV_RESOLUTION_PRESETS : RESOLUTION_PRESETS;
    }

    public static String[] getResolutionLabels(boolean television) {
        return television ? TV_RESOLUTION_LABELS : RESOLUTION_LABELS;
    }

    public static String resolveInitialFocusKey(boolean television,
                                                boolean shortcutsTabActive,
                                                boolean manualVideoAvailable,
                                                boolean touchModeVisible,
                                                boolean statsVisible) {
        if (television) {
            return "sidebar:exit";
        }
        if (shortcutsTabActive) {
            return "sc:first";
        }
        if (manualVideoAvailable) {
            return "sidebar:res:first";
        }
        if (touchModeVisible) {
            return "sidebar:touch:first";
        }
        if (statsVisible) {
            return "sidebar:stats:first";
        }
        return "sidebar:exit";
    }

    private View findInitialFocusTarget() {
        if (isTelevision) {
            return exitButton;
        }
        if (activeTab == TAB_SHORTCUTS) {
            View target = shortcutsPanel.getPreferredFocusTarget();
            if (target != null) {
                return target;
            }
        } else {
            if (manualVideoAvailable && manualVideoGroup.getVisibility() == VISIBLE) {
                View chip = TvFocusHelper.findFirstFocusableView(resolutionGridContainer);
                if (chip != null) {
                    return chip;
                }
            }
            if (touchModeRow.getVisibility() == VISIBLE) {
                View chip = TvFocusHelper.findFirstFocusableView(touchModeRow);
                if (chip != null) {
                    return chip;
                }
            }
            View statsChip = TvFocusHelper.findFirstFocusableView(statsRow);
            if (statsChip != null) {
                return statsChip;
            }
        }
        return exitButton;
    }

    @Override
    protected void onSizeChanged(int w, int h, int oldw, int oldh) {
        super.onSizeChanged(w, h, oldw, oldh);
        if (w > 0 && h > 0) {
            post(() -> updatePanelLayout(w, h));
        }
    }

    @Override
    public android.view.WindowInsets onApplyWindowInsets(android.view.WindowInsets insets) {
        int nav;
        int ime = 0;
        if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.R) {
            nav = insets.getInsets(android.view.WindowInsets.Type.navigationBars()).bottom;
            ime = insets.getInsets(android.view.WindowInsets.Type.ime()).bottom;
        } else {
            nav = insets.getStableInsetBottom();
            int sys = insets.getSystemWindowInsetBottom();
            ime = sys > nav ? sys : 0;
        }
        if (nav != navBottomInset || ime != imeBottomInset) {
            navBottomInset = nav;
            imeBottomInset = ime;
            updatePanelWidth();
        }
        return super.onApplyWindowInsets(insets);
    }

    public void updatePanelWidth() {
        int parentW = getWidth();
        int parentH = getHeight();
        if (parentW <= 0 || parentH <= 0) {
            parentW = getResources().getDisplayMetrics().widthPixels;
            parentH = getResources().getDisplayMetrics().heightPixels;
        }
        updatePanelLayout(parentW, parentH);
    }

    private void updatePanelLayout(int parentW, int parentH) {
        Context ctx = getContext();
        boolean portrait = !isTelevision && parentW < parentH;
        LinearLayout[] railButtons = new LinearLayout[]{
                railStreamBtn, railKeyboardBtn, railShortcutsBtn, railDesktopBtn
        };

        if (portrait) {
            // Lift the sheet above the IME; otherwise pad the bottom bar by the nav-bar inset.
            int bottomLift = imeBottomInset > 0 ? imeBottomInset : 0;
            int bottomPad = imeBottomInset > 0 ? 0 : navBottomInset;
            int available = Math.max(dp(160), parentH - bottomLift - dp(24));
            int desiredHeight = Math.min(available, Math.max(dp(420), Math.round(parentH * 0.68f)) + bottomPad);
            panelContainer.setOrientation(LinearLayout.VERTICAL);
            GradientDrawable sheetBg = new GradientDrawable();
            sheetBg.setColor(SideLanternTheme.background(ctx));
            float r = dp(18);
            sheetBg.setCornerRadii(new float[]{r, r, r, r, 0f, 0f, 0f, 0f});
            sheetBg.setStroke(dp(1), SideLanternTheme.divider(ctx));
            panelContainer.setBackground(sheetBg);
            FrameLayout.LayoutParams sheetLp = new FrameLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, desiredHeight, Gravity.BOTTOM);
            sheetLp.bottomMargin = bottomLift;
            panelContainer.setLayoutParams(sheetLp);

            grabberContainer.setVisibility(VISIBLE);
            contentColumn.setLayoutParams(new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f));
            railDivider.setVisibility(VISIBLE);
            rail.setVisibility(VISIBLE);
            railDivider.setLayoutParams(new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, dp(1)));
            rail.setOrientation(LinearLayout.HORIZONTAL);
            rail.setGravity(Gravity.CENTER_VERTICAL);
            rail.setPadding(dp(8), dp(8), dp(8), dp(8) + bottomPad); // 44 + 8 + 8 = 60dp + inset
            rail.setLayoutParams(new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
            for (LinearLayout btn : railButtons) {
                LinearLayout.LayoutParams blp = new LinearLayout.LayoutParams(
                        0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
                btn.setLayoutParams(blp);
                btn.setMinimumHeight(dp(44));
                btn.setPadding(dp(4), dp(2), dp(4), dp(2));
            }
        } else {
            int desiredWidth = Math.min(dp(isTelevision ? TV_PANEL_WIDTH_DP : 420), parentW);
            panelContainer.setOrientation(LinearLayout.HORIZONTAL);
            panelContainer.setBackground(SideLanternTheme.roundedRectBordered(
                    SideLanternTheme.background(ctx), SideLanternTheme.divider(ctx), dp(1), 0));
            panelContainer.setLayoutParams(new FrameLayout.LayoutParams(
                    desiredWidth, ViewGroup.LayoutParams.MATCH_PARENT, Gravity.END));

            grabberContainer.setVisibility(GONE);
            contentColumn.setLayoutParams(new LinearLayout.LayoutParams(
                    0, ViewGroup.LayoutParams.MATCH_PARENT, 1f));
            if (isTelevision) {
                railDivider.setVisibility(GONE);
                rail.setVisibility(GONE);
            } else {
                railDivider.setVisibility(VISIBLE);
                rail.setVisibility(VISIBLE);
                railDivider.setLayoutParams(new LinearLayout.LayoutParams(
                        dp(1), ViewGroup.LayoutParams.MATCH_PARENT));
                rail.setOrientation(LinearLayout.VERTICAL);
                rail.setGravity(Gravity.CENTER_HORIZONTAL);
                rail.setPadding(dp(6), dp(14), dp(6), dp(14));
                rail.setLayoutParams(new LinearLayout.LayoutParams(
                        dp(76), ViewGroup.LayoutParams.MATCH_PARENT));
                for (LinearLayout btn : railButtons) {
                    LinearLayout.LayoutParams blp = new LinearLayout.LayoutParams(
                            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
                    blp.bottomMargin = dp(8);
                    btn.setLayoutParams(blp);
                    btn.setMinimumHeight(0);
                    btn.setPadding(dp(4), dp(10), dp(4), dp(10));
                }
            }
        }
    }

    public void setKeyboardVisible(boolean visible) {
        this.keyboardVisible = visible;
        refreshRailHighlights();
    }

    public void updateVideoState(boolean available, int width, int height, int fps,
                                 int bitrateBudgetKbps, ManualVideoController.State state,
                                 String errorReason) {
        this.manualVideoAvailable = available;
        if (width > 0 && height > 0) {
            this.currentWidth = width;
            this.currentHeight = height;
        }
        if (fps > 0) {
            this.currentFps = fps;
        }
        if (bitrateBudgetKbps > 0) {
            this.currentBitrateBudgetKbps = bitrateBudgetKbps;
        }

        manualVideoGroup.setVisibility(available ? VISIBLE : GONE);
        if (!available) {
            bitrateCommitter.cancel();
            if (bitrateSeekBar.getParent() != null) {
                bitrateSeekBar.getParent().requestDisallowInterceptTouchEvent(false);
            }
        } else {
            rebuildResolutionGrid();
            rebuildFpsRow();
            if (!bitrateCommitter.isInteractionActive()) {
                updatingSeekBar = true;
                bitrateSeekBar.setProgress(findClosestBitrateIndex(currentBitrateBudgetKbps));
                bitrateLabel.setText(formatBitrateLabel(currentBitrateBudgetKbps));
                updatingSeekBar = false;
            }
        }

        int goldColor = SideLanternTheme.accentGold(getContext());
        int dangerColor = SideLanternTheme.dangerRed(getContext());
        String errorNoticeKey = null;
        if (state == ManualVideoController.State.APPLYING || state == ManualVideoController.State.LOADING) {
            statusNoticeView.setText(available ? R.string.sl_manual_compact_applying : R.string.sl_manual_loading);
            statusNoticeView.setTextColor(goldColor);
            statusNoticeView.setBackground(SideLanternTheme.roundedRect(
                    SideLanternTheme.withAlpha(goldColor, 0x26), dp(8)));
            statusNoticeView.setVisibility(VISIBLE);
        } else if (state == ManualVideoController.State.FAILED) {
            String detail = getContext().getString(ManualVideoSettings.getErrorMessageResId(errorReason));
            String prefix = "unconfirmed".equals(errorReason)
                    ? getContext().getString(R.string.sl_manual_compact_unconfirmed)
                    : getContext().getString(R.string.sl_manual_compact_failed);
            String fullMessage = prefix + " — " + detail;
            statusNoticeView.setText(fullMessage);
            statusNoticeView.setTextColor(dangerColor);
            statusNoticeView.setBackground(SideLanternTheme.roundedRect(
                    SideLanternTheme.withAlpha(dangerColor, 0x26), dp(8)));
            statusNoticeView.setVisibility(VISIBLE);
            errorNoticeKey = "FAILED:" + (errorReason != null ? errorReason : "");
        } else if ("unconfirmed".equals(errorReason)) {
            String detail = getContext().getString(ManualVideoSettings.getErrorMessageResId(errorReason));
            String prefix = getContext().getString(R.string.sl_manual_compact_unconfirmed);
            statusNoticeView.setText(prefix + " — " + detail);
            statusNoticeView.setTextColor(goldColor);
            statusNoticeView.setBackground(SideLanternTheme.roundedRect(
                    SideLanternTheme.withAlpha(goldColor, 0x26), dp(8)));
            statusNoticeView.setVisibility(VISIBLE);
            errorNoticeKey = "UNCONFIRMED";
        } else {
            statusNoticeView.setVisibility(GONE);
        }

        if (errorNoticeKey != null && !errorNoticeKey.equals(lastErrorNoticeKey) && isOpen()) {
            streamScrollView.smoothScrollTo(0, 0);
        }
        lastErrorNoticeKey = errorNoticeKey;
    }

    public void updateControlState(int touchMode, boolean osc, boolean stats) {
        this.touchMode = touchMode;
        this.oscEnabled = osc;
        this.statsEnabled = stats;
        rebuildControlToggles();
    }

    public void updateMicState(StatusSnapshot snapshot) {
        this.micSnapshot = snapshot;
        rebuildMicSection();
    }

    private void selectTab(int tab) {
        if (isTelevision) {
            tab = TAB_STREAM;
        }
        activeTab = tab;
        streamScrollView.setVisibility(tab == TAB_STREAM ? VISIBLE : GONE);
        shortcutsPanel.setVisibility(tab == TAB_SHORTCUTS ? VISIBLE : GONE);
        if (tab == TAB_STREAM) {
            headerTitle.setText(R.string.sl_settings_title);
        } else {
            headerTitle.setText(R.string.sl_sidebar_shortcuts);
        }
        refreshRailHighlights();
    }

    private void refreshRailHighlights() {
        applyRailButtonStyle(railStreamBtn, activeTab == TAB_STREAM);
        applyRailButtonStyle(railKeyboardBtn, keyboardVisible);
        applyRailButtonStyle(railShortcutsBtn, activeTab == TAB_SHORTCUTS);
        applyRailButtonStyle(railDesktopBtn, false);
    }

    private void applyRailButtonStyle(LinearLayout btn, boolean active) {
        Context ctx = getContext();
        int fg = active
                ? (SideLanternTheme.isDarkMode(ctx) ? 0xFF0E1210 : Color.WHITE)
                : SideLanternTheme.textPrimary(ctx);
        btn.setBackground(SideLanternTheme.roundedRect(
                active ? SideLanternTheme.accent(ctx) : Color.TRANSPARENT, dp(10)));
        TvFocusHelper.attachFocusRingDrawable(btn, 10f, active);
        for (int i = 0; i < btn.getChildCount(); i++) {
            View child = btn.getChildAt(i);
            if (child instanceof TextView) {
                ((TextView) child).setTextColor(fg);
            }
        }
    }

    private LinearLayout makeRailButton(String glyph, String label, String focusKey, Runnable onClick) {
        LinearLayout btn = new LinearLayout(getContext());
        btn.setOrientation(LinearLayout.VERTICAL);
        btn.setGravity(Gravity.CENTER);
        btn.setPadding(dp(4), dp(10), dp(4), dp(10));
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        lp.bottomMargin = dp(8);
        btn.setLayoutParams(lp);

        int primary = SideLanternTheme.textPrimary(getContext());
        TextView iconTv = new TextView(getContext());
        iconTv.setText(glyph);
        iconTv.setTextColor(primary);
        iconTv.setTextSize(18);
        iconTv.setIncludeFontPadding(false);
        iconTv.setGravity(Gravity.CENTER);
        btn.addView(iconTv);

        TextView labelTv = new TextView(getContext());
        labelTv.setText(label);
        labelTv.setTextColor(primary);
        labelTv.setTextSize(11);
        labelTv.setGravity(Gravity.CENTER);
        labelTv.setPadding(0, dp(2), 0, 0);
        labelTv.setMaxLines(1);
        labelTv.setEllipsize(TextUtils.TruncateAt.END);
        btn.addView(labelTv);

        btn.setOnClickListener(v -> onClick.run());
        TvFocusHelper.applyFocusRing(btn, 10f);
        TvFocusHelper.setFocusKey(btn, focusKey);
        return btn;
    }

    private void rebuildResolutionGrid() {
        String prevFocusKey = isOpen() ? TvFocusHelper.captureFocusKey(resolutionGridContainer) : null;
        resolutionGridContainer.removeAllViews();
        int[][] presets = getResolutionPresets(isTelevision);
        String[] labels = getResolutionLabels(isTelevision);
        boolean matchedPreset = false;
        for (int[] preset : presets) {
            if (preset[0] == currentWidth && preset[1] == currentHeight) {
                matchedPreset = true;
                break;
            }
        }

        // Phone/tablet: Row 1 = 360p, 480p, 720p, 1080p; Row 2 = 1440p, 4K, Custom
        // Android TV:   Row 1 = 720p, 1080p, 1440p;       Row 2 = 4K, Custom
        int row1Count = isTelevision ? 3 : 4;
        LinearLayout row1 = new LinearLayout(getContext());
        row1.setOrientation(LinearLayout.HORIZONTAL);
        TvFocusHelper.allowChildFocusOverflow(row1);
        for (int i = 0; i < row1Count; i++) {
            final int w = presets[i][0];
            final int h = presets[i][1];
            boolean selected = (w == currentWidth && h == currentHeight);
            TextView chip = makeOptionChip(labels[i], selected, "sidebar:res:" + w + "x" + h);
            chip.setOnClickListener(v -> {
                if (callbacks != null) callbacks.onResolutionSelected(w, h);
            });
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
            if (i > 0) lp.leftMargin = dp(6);
            row1.addView(chip, lp);
        }
        LinearLayout.LayoutParams r1Lp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        r1Lp.bottomMargin = dp(6);
        resolutionGridContainer.addView(row1, r1Lp);

        LinearLayout row2 = new LinearLayout(getContext());
        row2.setOrientation(LinearLayout.HORIZONTAL);
        TvFocusHelper.allowChildFocusOverflow(row2);
        for (int i = row1Count; i < presets.length; i++) {
            final int w = presets[i][0];
            final int h = presets[i][1];
            boolean selected = (w == currentWidth && h == currentHeight);
            TextView chip = makeOptionChip(labels[i], selected, "sidebar:res:" + w + "x" + h);
            chip.setOnClickListener(v -> {
                if (callbacks != null) callbacks.onResolutionSelected(w, h);
            });
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
            if (i > row1Count) lp.leftMargin = dp(6);
            row2.addView(chip, lp);
        }

        String customLabel = matchedPreset
                ? getContext().getString(R.string.sl_settings_custom)
                : (currentWidth + "×" + currentHeight);
        TextView customChip = makeOptionChip(customLabel, !matchedPreset, "sidebar:res:custom");
        customChip.setOnClickListener(v -> showCustomResolutionDialog());
        LinearLayout.LayoutParams custLp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1.4f);
        custLp.leftMargin = dp(6);
        row2.addView(customChip, custLp);
        resolutionGridContainer.addView(row2);

        restoreContainerFocusIfNeeded(resolutionGridContainer, prevFocusKey);
    }

    private void rebuildFpsRow() {
        String prevFocusKey = isOpen() ? TvFocusHelper.captureFocusKey(fpsRowContainer) : null;
        fpsRowContainer.removeAllViews();
        List<Integer> values = new ArrayList<>();
        boolean foundCurrent = false;
        for (int fps : STANDARD_FPS) {
            values.add(fps);
            if (fps == currentFps) foundCurrent = true;
        }
        if (!foundCurrent && currentFps > 0) {
            values.add(currentFps);
        }
        for (int i = 0; i < values.size(); i++) {
            final int fps = values.get(i);
            TextView chip = makeOptionChip(Integer.toString(fps), fps == currentFps, "sidebar:fps:" + fps);
            chip.setOnClickListener(v -> {
                if (callbacks != null) callbacks.onFrameRateSelected(fps);
            });
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
            if (i > 0) lp.leftMargin = dp(6);
            fpsRowContainer.addView(chip, lp);
        }
        restoreContainerFocusIfNeeded(fpsRowContainer, prevFocusKey);
    }

    private void rebuildControlToggles() {
        String prevTouchFocusKey = isOpen() ? TvFocusHelper.captureFocusKey(touchModeRow) : null;
        String prevOscFocusKey = isOpen() ? TvFocusHelper.captureFocusKey(oscRow) : null;
        String prevStatsFocusKey = isOpen() ? TvFocusHelper.captureFocusKey(statsRow) : null;

        // Touch mode: Touchpad | Touchscreen | Native Multi-Touch (hidden on TV)
        touchModeRow.removeAllViews();
        int[][] modes = new int[][]{
                {PreferenceConfiguration.TOUCH_MODE_TRACKPAD, R.string.sl_settings_touchpad},
                {PreferenceConfiguration.TOUCH_MODE_TOUCHSCREEN, R.string.sl_settings_touchscreen},
                {PreferenceConfiguration.TOUCH_MODE_NATIVE, R.string.sl_settings_touch_native}
        };
        for (int i = 0; i < modes.length; i++) {
            final int modeVal = modes[i][0];
            TextView chip = makeOptionChip(
                    getContext().getString(modes[i][1]),
                    touchMode == modeVal,
                    "sidebar:touch:" + modeVal);
            chip.setOnClickListener(v -> {
                if (touchMode != modeVal && callbacks != null) {
                    callbacks.onTouchModeChanged(modeVal);
                }
            });
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
            if (i > 0) lp.leftMargin = dp(6);
            touchModeRow.addView(chip, lp);
        }
        restoreContainerFocusIfNeeded(touchModeRow, prevTouchFocusKey);

        // OSC (visible ONLY in touchpad mode and never on TV)
        // QLink v5.0: virtual gamepad overlay controls stay hidden per commercial mobile spec.
        oscGroup.setVisibility(GONE);
        oscRow.removeAllViews();
        TextView oscOff = makeOptionChip(getContext().getString(R.string.sl_settings_off), !oscEnabled, "sidebar:osc:off");
        oscOff.setOnClickListener(v -> {
            if (oscEnabled && callbacks != null) callbacks.onOnScreenControlsChanged(false);
        });
        TextView oscOn = makeOptionChip(getContext().getString(R.string.sl_settings_on), oscEnabled, "sidebar:osc:on");
        oscOn.setOnClickListener(v -> {
            if (!oscEnabled && callbacks != null) callbacks.onOnScreenControlsChanged(true);
        });
        oscRow.addView(oscOff, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        LinearLayout.LayoutParams ooLp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        ooLp.leftMargin = dp(6);
        oscRow.addView(oscOn, ooLp);
        restoreContainerFocusIfNeeded(oscRow, prevOscFocusKey);

        // Stats overlay
        statsRow.removeAllViews();
        TextView stOff = makeOptionChip(getContext().getString(R.string.sl_settings_off), !statsEnabled, "sidebar:stats:off");
        stOff.setOnClickListener(v -> {
            if (statsEnabled && callbacks != null) callbacks.onStatisticsOverlayChanged(false);
        });
        TextView stOn = makeOptionChip(getContext().getString(R.string.sl_settings_on), statsEnabled, "sidebar:stats:on");
        stOn.setOnClickListener(v -> {
            if (!statsEnabled && callbacks != null) callbacks.onStatisticsOverlayChanged(true);
        });
        statsRow.addView(stOff, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        LinearLayout.LayoutParams soLp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        soLp.leftMargin = dp(6);
        statsRow.addView(stOn, soLp);
        restoreContainerFocusIfNeeded(statsRow, prevStatsFocusKey);
    }

    private void rebuildMicSection() {
        if (micSnapshot == null || !micSnapshot.supported) {
            micGroup.setVisibility(GONE);
            return;
        }
        String prevFocusKey = isOpen() ? TvFocusHelper.captureFocusKey(micGroup) : null;
        micGroup.setVisibility(VISIBLE);

        Context ctx = getContext();
        MicMode activeMode = micSnapshot.mode != null ? micSnapshot.mode : MicMode.AUTO;
        micModeRow.removeAllViews();
        MicMode[] modes = new MicMode[]{MicMode.AUTO, MicMode.MANUAL, MicMode.OFF};
        int[] labels = new int[]{R.string.sl_mic_mode_auto, R.string.sl_mic_mode_manual, R.string.sl_mic_mode_off};
        for (int i = 0; i < modes.length; i++) {
            final MicMode m = modes[i];
            TextView chip = makeOptionChip(
                    ctx.getString(labels[i]),
                    activeMode == m,
                    "sidebar:mic:" + m.getWireValue());
            chip.setOnClickListener(v -> {
                if (activeMode != m && callbacks != null) {
                    callbacks.onMicModeSelected(m);
                }
            });
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
            if (i > 0) lp.leftMargin = dp(6);
            micModeRow.addView(chip, lp);
        }

        MicUiState uiState = micSnapshot.uiState;
        if (!micSnapshot.hostEnabled || activeMode == MicMode.OFF || uiState == MicUiState.DRIVER_UNAVAILABLE) {
            micActionButton.setVisibility(GONE);
        } else if (uiState == MicUiState.PERMISSION_REQUIRED) {
            micActionButton.setVisibility(VISIBLE);
            micActionButton.setText(R.string.sl_mic_action_grant_permission);
            int gold = SideLanternTheme.accentGold(ctx);
            micActionButton.setTextColor(gold);
            micActionButton.setBackground(SideLanternTheme.roundedRectBordered(
                    SideLanternTheme.withAlpha(gold, 0x22),
                    SideLanternTheme.withAlpha(gold, 0x66),
                    dp(1), dp(8)));
            TvFocusHelper.attachFocusRingDrawable(micActionButton, 8f, false);
        } else if (activeMode == MicMode.MANUAL) {
            micActionButton.setVisibility(VISIBLE);
            boolean active = micSnapshot.capturing;
            micActionButton.setText(active ? R.string.sl_mic_action_stop : R.string.sl_mic_action_start);
            int accent = active ? SideLanternTheme.dangerRed(ctx) : SideLanternTheme.accent(ctx);
            micActionButton.setTextColor(accent);
            micActionButton.setBackground(SideLanternTheme.roundedRectBordered(
                    SideLanternTheme.withAlpha(accent, 0x1F),
                    SideLanternTheme.withAlpha(accent, 0x66),
                    dp(1), dp(8)));
            TvFocusHelper.attachFocusRingDrawable(micActionButton, 8f, false);
        } else {
            micActionButton.setVisibility(VISIBLE);
            boolean muted = micSnapshot.muted;
            micActionButton.setText(muted ? R.string.sl_mic_action_unmute : R.string.sl_mic_action_mute);
            int color = muted ? SideLanternTheme.accentGold(ctx) : SideLanternTheme.textPrimary(ctx);
            micActionButton.setTextColor(color);
            micActionButton.setBackground(SideLanternTheme.roundedRectBordered(
                    SideLanternTheme.surface(ctx),
                    muted ? SideLanternTheme.withAlpha(color, 0x66) : SideLanternTheme.divider(ctx),
                    dp(1), dp(8)));
            TvFocusHelper.attachFocusRingDrawable(micActionButton, 8f, false);
        }

        int statusRes = 0;
        int statusColor = SideLanternTheme.textSecondary(ctx);
        if (!micSnapshot.hostEnabled) {
            statusRes = R.string.sl_mic_status_host_disabled;
            statusColor = SideLanternTheme.accentGold(ctx);
        } else if (uiState == MicUiState.DRIVER_UNAVAILABLE) {
            statusRes = R.string.sl_mic_status_driver_unavailable;
            statusColor = SideLanternTheme.accentGold(ctx);
        } else if (uiState == MicUiState.PERMISSION_REQUIRED) {
            statusRes = R.string.sl_mic_status_permission_required;
            statusColor = SideLanternTheme.accentGold(ctx);
        } else if (uiState == MicUiState.ERROR) {
            statusRes = R.string.sl_mic_status_error;
            statusColor = SideLanternTheme.dangerRed(ctx);
        } else if (uiState == MicUiState.MUTED || (activeMode == MicMode.AUTO && micSnapshot.muted)) {
            statusRes = R.string.sl_mic_status_muted;
            statusColor = SideLanternTheme.dangerRed(ctx);
        } else if (uiState == MicUiState.DEMANDED_ACTIVE) {
            statusRes = R.string.sl_mic_status_recording_auto;
            statusColor = SideLanternTheme.accent(ctx);
        } else if (uiState == MicUiState.MANUAL_ACTIVE) {
            statusRes = R.string.sl_mic_status_recording_manual;
            statusColor = SideLanternTheme.accent(ctx);
        } else if (activeMode == MicMode.AUTO) {
            statusRes = R.string.sl_mic_status_idle_auto;
        } else if (activeMode == MicMode.MANUAL) {
            statusRes = R.string.sl_mic_status_idle_manual;
        }

        if (statusRes != 0) {
            micStatusView.setVisibility(VISIBLE);
            micStatusView.setText(statusRes);
            micStatusView.setTextColor(statusColor);
        } else {
            micStatusView.setVisibility(GONE);
        }

        restoreContainerFocusIfNeeded(micGroup, prevFocusKey);
    }

    private void restoreContainerFocusIfNeeded(ViewGroup container, String prevFocusKey) {
        if (prevFocusKey == null || container.getVisibility() != VISIBLE) {
            return;
        }
        if (!TvFocusHelper.restoreFocusKey(container, prevFocusKey)) {
            View fallback = TvFocusHelper.findFirstFocusableView(container);
            if (fallback != null) {
                fallback.requestFocus();
            }
        }
    }

    private void showCustomResolutionDialog() {
        Context ctx = getContext();
        LinearLayout box = new LinearLayout(ctx);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setPadding(dp(20), dp(12), dp(20), dp(4));

        final EditText wInput = new EditText(ctx);
        wInput.setInputType(InputType.TYPE_CLASS_NUMBER);
        wInput.setHint(R.string.sl_settings_custom_width_hint);
        wInput.setText(Integer.toString(currentWidth));
        box.addView(wInput);

        final EditText hInput = new EditText(ctx);
        hInput.setInputType(InputType.TYPE_CLASS_NUMBER);
        hInput.setHint(R.string.sl_settings_custom_height_hint);
        hInput.setText(Integer.toString(currentHeight));
        box.addView(hInput);

        new AlertDialog.Builder(ctx)
                .setTitle(R.string.sl_settings_custom_resolution_title)
                .setView(box)
                .setNegativeButton(R.string.sl_cancel, null)
                .setPositiveButton(R.string.sl_ok, (d, which) -> {
                    try {
                        int w = Integer.parseInt(wInput.getText().toString().trim());
                        int h = Integer.parseInt(hInput.getText().toString().trim());
                        ManualVideoSettings check = new ManualVideoSettings(w, h, Math.max(1, currentFps), 10000);
                        if (!check.isValid()) {
                            Toast.makeText(ctx, R.string.sl_manual_error_invalid_video_settings, Toast.LENGTH_SHORT).show();
                            return;
                        }
                        if (callbacks != null) {
                            callbacks.onResolutionSelected(w, h);
                        }
                    } catch (NumberFormatException e) {
                        Toast.makeText(ctx, R.string.sl_manual_error_invalid_video_settings, Toast.LENGTH_SHORT).show();
                    }
                })
                .show();
    }

    private TextView makeSectionLabel(String text) {
        TextView tv = new TextView(getContext());
        tv.setText(text);
        tv.setTextColor(SideLanternTheme.textSecondary(getContext()));
        tv.setTextSize(13);
        tv.setTypeface(null, Typeface.BOLD);
        tv.setPadding(0, dp(14), 0, dp(8));
        return tv;
    }

    private TextView makeOptionChip(String text, boolean selected, String focusKey) {
        Context ctx = getContext();
        int onAccent = SideLanternTheme.isDarkMode(ctx) ? 0xFF0E1210 : Color.WHITE;
        TextView tv = new TextView(ctx);
        tv.setText(text);
        tv.setTextColor(selected ? onAccent : SideLanternTheme.textPrimary(ctx));
        tv.setTextSize(13);
        tv.setTypeface(null, selected ? Typeface.BOLD : Typeface.NORMAL);
        tv.setGravity(Gravity.CENTER);
        tv.setMaxLines(1);
        tv.setEllipsize(TextUtils.TruncateAt.END);
        tv.setPadding(dp(6), dp(10), dp(6), dp(10));
        tv.setBackground(SideLanternTheme.roundedRect(
                selected ? SideLanternTheme.accent(ctx) : SideLanternTheme.surface(ctx), dp(8)));
        TvFocusHelper.applyFocusRing(tv, 8f, selected);
        TvFocusHelper.setFocusKey(tv, focusKey);
        return tv;
    }

    private String formatBitrateLabel(int kbps) {
        int formatRes = remoteRoute
                ? R.string.sl_settings_remote_bitrate_format
                : R.string.sl_settings_lan_bitrate_format;
        return getContext().getString(formatRes, kbps / 1000.0f);
    }

    private static int findClosestBitrateIndex(int kbps) {
        int bestIdx = 0;
        int bestDiff = Integer.MAX_VALUE;
        for (int i = 0; i < BITRATE_STEPS.length; i++) {
            int diff = Math.abs(BITRATE_STEPS[i] - kbps);
            if (diff < bestDiff) {
                bestDiff = diff;
                bestIdx = i;
            }
        }
        return bestIdx;
    }

    private int dp(float v) {
        return SideLanternTheme.dp(getContext(), v);
    }
}
