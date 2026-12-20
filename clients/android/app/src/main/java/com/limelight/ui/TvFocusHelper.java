package com.limelight.ui;

import android.content.Context;
import android.graphics.Color;
import android.graphics.drawable.ColorDrawable;
import android.graphics.drawable.Drawable;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.InsetDrawable;
import android.graphics.drawable.LayerDrawable;
import android.graphics.drawable.StateListDrawable;
import android.os.Build;
import android.util.StateSet;
import android.view.InputDevice;
import android.view.KeyEvent;
import android.view.View;
import android.view.ViewGroup;
import android.view.ViewParent;
import android.view.animation.DecelerateInterpolator;
import android.widget.TextView;

import com.limelight.R;
import com.limelight.utils.UiHelper;

import java.util.List;

/**
 * Shared Android TV & D-pad focus helper:
 * - High-contrast pine accent focus ring (zero visual change in touch mode)
 * - Smooth card scale + elevation lift on focus
 * - Logical focus-key capture/restore/fallback across programmatic list rebuilds
 * - Pure JVM-testable TV in-stream key routing policy and non-touch SeekBar commit debouncer
 */
public final class TvFocusHelper {
    public static final float FOCUS_STROKE_DP = 3f;
    public static final int FOCUS_FILL_ALPHA = 0x1F;
    public static final int HIGH_CONTRAST_BORDER_DARK = Color.WHITE;
    public static final int HIGH_CONTRAST_BORDER_LIGHT = 0xFF17241D;
    public static final float CARD_FOCUS_SCALE = 1.03f;
    public static final float CARD_FOCUS_ELEVATION_DP = 10f;
    public static final long CARD_FOCUS_ANIM_MS = 120L;
    public static final long BITRATE_DPAD_COMMIT_DEBOUNCE_MS = 350L;

    public enum TvKeyAction {
        PASSTHROUGH_TO_STREAM,
        PASSTHROUGH_TO_UI,
        OPEN_SIDEBAR,
        DISMISS_SIDEBAR,
        EXIT_STREAM_FROM_RESUME_OVERLAY,
        CONSUME_NOOP
    }

    private TvFocusHelper() {}

    /**
     * Pure JVM-testable focus border color selector.
     * Normal surfaces use the pine brand accent; views already filled with the solid brand accent
     * use a crisp high-contrast white (dark mode) or deep pine (light mode) border so focus never
     * blends into an active accent chip or button.
     */
    public static int resolveFocusBorderColor(boolean darkMode, boolean highContrastOnAccent) {
        if (highContrastOnAccent) {
            return darkMode ? HIGH_CONTRAST_BORDER_DARK : HIGH_CONTRAST_BORDER_LIGHT;
        }
        return darkMode ? SideLanternTheme.ACCENT_PINE_DARK : SideLanternTheme.ACCENT_PINE_LIGHT;
    }

    /**
     * Builds a StateListDrawable with a 3dp pine-accent border + subtle ~12% accent tint
     * when {@code state_focused}, and transparent in the default state.
     * Insets the stroke by 1px so views using {@code setClipToOutline(true)} never clip
     * any edge of the 3dp focus ring.
     */
    public static StateListDrawable createFocusRingDrawable(Context context, float cornerRadiusDp) {
        return createFocusRingDrawable(context, cornerRadiusDp, false);
    }

    /**
     * Builds a focus ring StateListDrawable, optionally using a high-contrast border color
     * (white in dark mode, deep pine in light mode) for views whose fill is already the solid accent.
     */
    public static StateListDrawable createFocusRingDrawable(Context context,
                                                            float cornerRadiusDp,
                                                            boolean highContrastOnAccent) {
        boolean darkMode = SideLanternTheme.isDarkMode(context);
        int borderColor = resolveFocusBorderColor(darkMode, highContrastOnAccent);
        int fillAlpha = highContrastOnAccent ? 0x24 : FOCUS_FILL_ALPHA;
        int fill = SideLanternTheme.withAlpha(borderColor, fillAlpha);
        int strokePx = Math.max(1, SideLanternTheme.dp(context, FOCUS_STROKE_DP));
        int insetPx = 1;
        float radiusPx = Math.max(0f, SideLanternTheme.dp(context, cornerRadiusDp) - insetPx);

        GradientDrawable focusedShape = SideLanternTheme.roundedRectBordered(fill, borderColor, strokePx, radiusPx);
        Drawable focusedDrawable = new InsetDrawable(focusedShape, insetPx);

        StateListDrawable states = new StateListDrawable();
        states.addState(new int[]{android.R.attr.state_focused}, focusedDrawable);
        states.addState(StateSet.WILD_CARD, new ColorDrawable(Color.TRANSPARENT));
        return states;
    }

    /**
     * Builds a high-contrast ListView selector drawable for PreferenceFragment / ListView on TV.
     */
    public static StateListDrawable createListSelectorDrawable(Context context) {
        int accent = SideLanternTheme.accent(context);
        int fill = SideLanternTheme.withAlpha(accent, FOCUS_FILL_ALPHA);
        int pressedFill = SideLanternTheme.withAlpha(accent, 0x33);
        int strokePx = Math.max(1, SideLanternTheme.dp(context, FOCUS_STROKE_DP));
        int insetPx = Math.max(1, SideLanternTheme.dp(context, 2));
        float radiusPx = SideLanternTheme.dp(context, 8);

        Drawable focusedDrawable = new InsetDrawable(
                SideLanternTheme.roundedRectBordered(fill, accent, strokePx, radiusPx),
                insetPx, insetPx, insetPx, insetPx);
        Drawable pressedDrawable = new InsetDrawable(
                SideLanternTheme.roundedRect(pressedFill, radiusPx),
                insetPx, insetPx, insetPx, insetPx);

        StateListDrawable states = new StateListDrawable();
        states.addState(new int[]{android.R.attr.state_pressed}, pressedDrawable);
        states.addState(new int[]{android.R.attr.state_focused}, focusedDrawable);
        states.addState(new int[]{android.R.attr.state_selected}, focusedDrawable);
        states.addState(StateSet.WILD_CARD, new ColorDrawable(Color.TRANSPARENT));
        return states;
    }

    /**
     * Makes {@code view} D-pad focusable (without altering phone touch-mode behavior) and attaches
     * a crisp pine-accent focus ring.
     */
    public static void applyFocusRing(View view, float cornerRadiusDp) {
        applyFocusRing(view, cornerRadiusDp, false);
    }

    /**
     * Makes {@code view} D-pad focusable and attaches a focus ring, optionally using a high-contrast
     * border when {@code view} already has a solid brand-accent fill.
     */
    public static void applyFocusRing(View view, float cornerRadiusDp, boolean highContrastOnAccent) {
        if (view == null) {
            return;
        }
        view.setFocusable(true);
        view.setFocusableInTouchMode(false);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            view.setDefaultFocusHighlightEnabled(false);
        }
        attachFocusRingDrawable(view, cornerRadiusDp, highContrastOnAccent);
    }

    /**
     * Re-attaches only the focus ring drawable after a view replaces its background.
     */
    public static void attachFocusRingDrawable(View view, float cornerRadiusDp) {
        attachFocusRingDrawable(view, cornerRadiusDp, false);
    }

    /**
     * Attaches the focus ring drawable. For {@link TextView} instances (and all views on API < 23),
     * layers the ring on the view background (preserving padding) instead of {@code setForeground}
     * because AOSP {@code View.onDrawForeground()} does not translate by {@code mScrollX}, which
     * renders foreground drawables off-screen on horizontally-scrolled centered TextViews.
     */
    public static void attachFocusRingDrawable(View view, float cornerRadiusDp, boolean highContrastOnAccent) {
        if (view == null) {
            return;
        }
        Drawable ring = createFocusRingDrawable(view.getContext(), cornerRadiusDp, highContrastOnAccent);
        boolean useBackgroundLayer = (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) || (view instanceof TextView);
        if (!useBackgroundLayer) {
            view.setForeground(ring);
        } else {
            int padLeft = view.getPaddingLeft();
            int padTop = view.getPaddingTop();
            int padRight = view.getPaddingRight();
            int padBottom = view.getPaddingBottom();
            Drawable existing = view.getBackground();
            if (existing != null) {
                view.setBackground(new LayerDrawable(new Drawable[]{existing, ring}));
            } else {
                view.setBackground(ring);
            }
            view.setPadding(padLeft, padTop, padRight, padBottom);
        }
    }

    /**
     * Applies {@link #applyFocusRing(View, float)} plus smooth 1.03x scale + 10dp elevation lift
     * when focused via D-pad.
     */
    public static void applyCardFocus(View card, float cornerRadiusDp) {
        if (card == null) {
            return;
        }
        applyFocusRing(card, cornerRadiusDp);
        final float focusedElevation = SideLanternTheme.dp(card.getContext(), CARD_FOCUS_ELEVATION_DP);
        final View.OnFocusChangeListener existing = card.getOnFocusChangeListener();
        card.setOnFocusChangeListener((v, hasFocus) -> {
            if (existing != null) {
                existing.onFocusChange(v, hasFocus);
            }
            float targetScale = hasFocus ? CARD_FOCUS_SCALE : 1.0f;
            v.animate().cancel();
            v.animate()
                    .scaleX(targetScale)
                    .scaleY(targetScale)
                    .setDuration(CARD_FOCUS_ANIM_MS)
                    .setInterpolator(new DecelerateInterpolator())
                    .start();
            v.setElevation(hasFocus ? focusedElevation : 0f);
            v.setTranslationZ(hasFocus ? focusedElevation : 0f);
        });
    }

    /**
     * Disables child/padding clipping on a container so scaled cards and focus rings never clip.
     */
    public static void allowChildFocusOverflow(ViewGroup container) {
        if (container == null) {
            return;
        }
        container.setClipChildren(false);
        container.setClipToPadding(false);
    }

    public static void setFocusKey(View view, String key) {
        if (view != null) {
            view.setTag(R.id.sl_tv_focus_key, key);
        }
    }

    public static String getFocusKey(View view) {
        if (view == null) {
            return null;
        }
        Object tag = view.getTag(R.id.sl_tv_focus_key);
        return tag instanceof String ? (String) tag : null;
    }

    /**
     * Captures the logical focus key of the currently focused descendant inside {@code root},
     * walking up to {@code root} if a child inside a tagged interactive row holds focus.
     */
    public static String captureFocusKey(ViewGroup root) {
        if (root == null) {
            return null;
        }
        View focused = root.findFocus();
        while (focused != null) {
            String key = getFocusKey(focused);
            if (key != null) {
                return key;
            }
            if (focused == root) {
                break;
            }
            ViewParent parent = focused.getParent();
            focused = parent instanceof View ? (View) parent : null;
        }
        return null;
    }

    public static View findViewByFocusKey(ViewGroup root, String key) {
        if (root == null || key == null) {
            return null;
        }
        if (key.equals(getFocusKey(root)) && isEligibleFocusTarget(root)) {
            return root;
        }
        int count = root.getChildCount();
        for (int i = 0; i < count; i++) {
            View child = root.getChildAt(i);
            if (child == null || child.getVisibility() != View.VISIBLE) {
                continue;
            }
            if (key.equals(getFocusKey(child)) && isEligibleFocusTarget(child)) {
                return child;
            }
            if (child instanceof ViewGroup) {
                View found = findViewByFocusKey((ViewGroup) child, key);
                if (found != null) {
                    return found;
                }
            }
        }
        return null;
    }

    public static boolean restoreFocusKey(ViewGroup root, String key) {
        View target = findViewByFocusKey(root, key);
        return target != null && target.requestFocus();
    }

    public static View findFirstFocusableView(ViewGroup root) {
        if (root == null) {
            return null;
        }
        int count = root.getChildCount();
        for (int i = 0; i < count; i++) {
            View child = root.getChildAt(i);
            if (child == null || child.getVisibility() != View.VISIBLE) {
                continue;
            }
            if (isEligibleFocusTarget(child)) {
                return child;
            }
            if (child instanceof ViewGroup) {
                View found = findFirstFocusableView((ViewGroup) child);
                if (found != null) {
                    return found;
                }
            }
        }
        return null;
    }

    /**
     * Requests initial focus on {@code preferredView} (falling back to the first focusable descendant
     * in {@code root}) when running in non-touch mode or on Android TV.
     */
    public static boolean requestInitialTvFocus(ViewGroup root, View preferredView) {
        if (root == null) {
            return false;
        }
        if (root.isInTouchMode() && !UiHelper.isTelevision(root.getContext())) {
            return false;
        }
        if (preferredView != null && isEligibleFocusTarget(preferredView) && preferredView.requestFocus()) {
            return true;
        }
        View first = findFirstFocusableView(root);
        return first != null && first.requestFocus();
    }

    /**
     * Pure JVM-testable initial focus promotion policy (e.g. AppView promoting focus to
     * {@code hero:desktop} once async app-list loading finishes, unless the user already moved focus).
     */
    public static boolean shouldPromoteInitialFocus(boolean manageFocus,
                                                    boolean preferredAvailable,
                                                    boolean hasCompletedPromotion,
                                                    boolean userMovedFocus) {
        return manageFocus && preferredAvailable && !hasCompletedPromotion && !userMovedFocus;
    }

    /**
     * Pure JVM-testable focus restoration/fallback policy used across dynamic list rebuilds.
     *
     * <ol>
     *   <li>If {@code previousFocusKey} is still present in {@code availableKeys}, keep it.</li>
     *   <li>Otherwise return the first key from {@code fallbackPreferenceOrder} present in {@code availableKeys}.</li>
     *   <li>Otherwise return the first key in {@code availableKeys}, or {@code null} if empty.</li>
     * </ol>
     */
    public static String resolveFocusKey(String previousFocusKey,
                                         List<String> availableKeys,
                                         List<String> fallbackPreferenceOrder) {
        if (availableKeys == null || availableKeys.isEmpty()) {
            return null;
        }
        if (previousFocusKey != null && availableKeys.contains(previousFocusKey)) {
            return previousFocusKey;
        }
        if (fallbackPreferenceOrder != null) {
            for (String candidate : fallbackPreferenceOrder) {
                if (candidate != null && availableKeys.contains(candidate)) {
                    return candidate;
                }
            }
        }
        for (String key : availableKeys) {
            if (key != null) {
                return key;
            }
        }
        return null;
    }

    /**
     * Pure JVM-testable routing decision for in-stream TV remote / sidebar key events.
     */
    public static TvKeyAction resolveTvInStreamKeyAction(boolean isTelevision,
                                                         int keyCode,
                                                         int action,
                                                         int repeatCount,
                                                         int eventSource,
                                                         boolean isPhysicalGamepad,
                                                         boolean sidebarOpen,
                                                         boolean resumeOverlayVisible,
                                                         boolean softKeyboardVisible,
                                                         boolean gamepadEditorOpen) {
        // While the in-stream sidebar is open, never forward keys to the PC or gamepad handler.
        if (sidebarOpen) {
            if (keyCode == KeyEvent.KEYCODE_BACK
                    || keyCode == KeyEvent.KEYCODE_MENU
                    || keyCode == KeyEvent.KEYCODE_BUTTON_B) {
                if (action == KeyEvent.ACTION_DOWN) {
                    return repeatCount == 0 ? TvKeyAction.DISMISS_SIDEBAR : TvKeyAction.CONSUME_NOOP;
                }
                return TvKeyAction.CONSUME_NOOP;
            }
            return TvKeyAction.PASSTHROUGH_TO_UI;
        }

        if (!isTelevision) {
            return TvKeyAction.PASSTHROUGH_TO_STREAM;
        }

        // Preserve synthetic mouse right-click BACK handling on TV with a USB/BT mouse.
        boolean isMouseBack = keyCode == KeyEvent.KEYCODE_BACK
                && (eventSource == InputDevice.SOURCE_MOUSE
                    || eventSource == InputDevice.SOURCE_MOUSE_RELATIVE);
        if (isMouseBack) {
            return TvKeyAction.PASSTHROUGH_TO_STREAM;
        }

        // When the background-resume overlay is visible on TV, BACK exits the stream and
        // D-pad/OK keys navigate the Retry/Exit buttons.
        if (resumeOverlayVisible) {
            if (keyCode == KeyEvent.KEYCODE_BACK) {
                if (action == KeyEvent.ACTION_DOWN) {
                    return repeatCount == 0
                            ? TvKeyAction.EXIT_STREAM_FROM_RESUME_OVERLAY
                            : TvKeyAction.CONSUME_NOOP;
                }
                return TvKeyAction.CONSUME_NOOP;
            }
            return TvKeyAction.PASSTHROUGH_TO_UI;
        }

        if (softKeyboardVisible || gamepadEditorOpen) {
            if (keyCode == KeyEvent.KEYCODE_BACK) {
                return TvKeyAction.PASSTHROUGH_TO_UI;
            }
            return TvKeyAction.PASSTHROUGH_TO_STREAM;
        }

        // Keep physical gamepad Select/Start and Select+Start+LB+RB sidebar shortcut combos intact.
        if (isPhysicalGamepad) {
            return TvKeyAction.PASSTHROUGH_TO_STREAM;
        }

        if (keyCode == KeyEvent.KEYCODE_BACK || keyCode == KeyEvent.KEYCODE_MENU) {
            if (action == KeyEvent.ACTION_DOWN) {
                return repeatCount == 0 ? TvKeyAction.OPEN_SIDEBAR : TvKeyAction.CONSUME_NOOP;
            }
            return TvKeyAction.CONSUME_NOOP;
        }

        return TvKeyAction.PASSTHROUGH_TO_STREAM;
    }

    private static boolean isEligibleFocusTarget(View view) {
        return view != null
                && view.getVisibility() == View.VISIBLE
                && view.isEnabled()
                && view.isFocusable();
    }

    /**
     * Pure JVM-testable debouncer for non-touch (D-pad / keyboard) SeekBar adjustments while
     * keeping touch drag start/stop commit behavior immediate.
     */
    public static final class NonTouchSeekBarCommitter {
        public interface Scheduler {
            void schedule(Runnable action, long delayMs);
            void cancel(Runnable action);
        }

        public interface Listener {
            void onInteractionStarted();
            void onCommitValue(int value);
        }

        private final Scheduler scheduler;
        private final long debounceMs;
        private final Listener listener;
        private boolean touchTracking = false;
        private boolean pendingNonTouchCommit = false;
        private int pendingValue = 0;
        private final Runnable commitRunnable;

        public NonTouchSeekBarCommitter(Scheduler scheduler, long debounceMs, Listener listener) {
            this.scheduler = scheduler;
            this.debounceMs = Math.max(0L, debounceMs);
            this.listener = listener;
            this.commitRunnable = () -> {
                if (!pendingNonTouchCommit) {
                    return;
                }
                pendingNonTouchCommit = false;
                if (this.listener != null) {
                    this.listener.onCommitValue(pendingValue);
                }
            };
        }

        public boolean isTouchTracking() {
            return touchTracking;
        }

        public boolean isInteractionActive() {
            return touchTracking || pendingNonTouchCommit;
        }

        public void onTouchStart() {
            cancelPendingNonTouch();
            touchTracking = true;
            if (listener != null) {
                listener.onInteractionStarted();
            }
        }

        public void onTouchStop(int value) {
            cancelPendingNonTouch();
            touchTracking = false;
            if (listener != null) {
                listener.onCommitValue(value);
            }
        }

        public void onProgressChanged(int value, boolean fromUser) {
            if (!fromUser || touchTracking) {
                return;
            }
            boolean firstStep = !pendingNonTouchCommit;
            pendingValue = value;
            pendingNonTouchCommit = true;
            scheduler.cancel(commitRunnable);
            if (firstStep && listener != null) {
                listener.onInteractionStarted();
            }
            scheduler.schedule(commitRunnable, debounceMs);
        }

        public void cancel() {
            touchTracking = false;
            cancelPendingNonTouch();
        }

        private void cancelPendingNonTouch() {
            if (pendingNonTouchCommit) {
                pendingNonTouchCommit = false;
                scheduler.cancel(commitRunnable);
            }
        }
    }
}
