package com.limelight.ui;

import android.content.Context;
import android.graphics.Color;
import android.graphics.Typeface;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.widget.LinearLayout;
import android.widget.TextView;

import com.limelight.R;
import com.limelight.nvstream.mic.MicProtocol.MicUiState;
import com.limelight.nvstream.mic.MicStateMachine.StatusSnapshot;
import com.limelight.utils.UiHelper;

/**
 * Subtle non-intrusive HUD status badge shown at the top of the stream when the microphone
 * is actively capturing, muted, missing permission, or unavailable on host/device.
 */
public class MicStatusBadgeView extends LinearLayout {
    private final View dotView;
    private final TextView labelView;
    private boolean overlaysHidden = false;
    private StatusSnapshot lastSnapshot;

    public MicStatusBadgeView(Context context) {
        super(context);
        setOrientation(HORIZONTAL);
        setGravity(Gravity.CENTER_VERTICAL);
        setFocusable(false);
        setFocusableInTouchMode(false);
        boolean isTv = UiHelper.isTelevision(context);
        setClickable(!isTv);

        int padH = SideLanternTheme.dp(context, 10);
        int padV = SideLanternTheme.dp(context, 5);
        setPadding(padH, padV, padH, padV);
        setElevation(SideLanternTheme.dp(context, 6));

        int dotSize = SideLanternTheme.dp(context, 7);
        dotView = new View(context);
        LayoutParams dotLp = new LayoutParams(dotSize, dotSize);
        dotLp.rightMargin = SideLanternTheme.dp(context, 6);
        addView(dotView, dotLp);

        labelView = new TextView(context);
        labelView.setTextSize(12);
        labelView.setTypeface(null, Typeface.BOLD);
        labelView.setTextColor(0xFFF2F6F3);
        labelView.setMaxLines(1);
        addView(labelView, new LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        setVisibility(GONE);
    }

    public void setOverlaysHidden(boolean hidden) {
        this.overlaysHidden = hidden;
        applyVisibilityAndStyle();
    }

    public void update(StatusSnapshot snapshot) {
        this.lastSnapshot = snapshot;
        applyVisibilityAndStyle();
    }

    private void applyVisibilityAndStyle() {
        if (overlaysHidden || lastSnapshot == null) {
            setVisibility(GONE);
            return;
        }
        MicUiState state = lastSnapshot.uiState;
        int textRes;
        int dotColor;
        int borderColor;

        switch (state) {
            case DEMANDED_ACTIVE:
            case MANUAL_ACTIVE:
                textRes = R.string.sl_mic_badge_live;
                dotColor = SideLanternTheme.STATUS_GREEN_BRIGHT;
                borderColor = SideLanternTheme.withAlpha(SideLanternTheme.STATUS_GREEN_BRIGHT, 0x88);
                break;
            case MUTED:
                textRes = R.string.sl_mic_badge_muted;
                dotColor = SideLanternTheme.DANGER_RED_DARK;
                borderColor = SideLanternTheme.withAlpha(SideLanternTheme.DANGER_RED_DARK, 0x88);
                break;
            case DRIVER_UNAVAILABLE:
                textRes = R.string.sl_mic_badge_driver_unavailable;
                dotColor = SideLanternTheme.ACCENT_GOLD_DARK;
                borderColor = SideLanternTheme.withAlpha(SideLanternTheme.ACCENT_GOLD_DARK, 0x88);
                break;
            case PERMISSION_REQUIRED:
                textRes = R.string.sl_mic_badge_permission;
                dotColor = SideLanternTheme.ACCENT_GOLD_DARK;
                borderColor = SideLanternTheme.withAlpha(SideLanternTheme.ACCENT_GOLD_DARK, 0x88);
                break;
            case ERROR:
                textRes = R.string.sl_mic_badge_error;
                dotColor = SideLanternTheme.DANGER_RED_DARK;
                borderColor = SideLanternTheme.withAlpha(SideLanternTheme.DANGER_RED_DARK, 0x88);
                break;
            case UNAVAILABLE:
            case DISABLED:
            case IDLE:
            default:
                setVisibility(GONE);
                return;
        }

        int bgColor = Color.argb(205, 18, 24, 21);
        setBackground(SideLanternTheme.roundedRectBordered(
                bgColor, borderColor, SideLanternTheme.dp(getContext(), 1), SideLanternTheme.dp(getContext(), 999)));
        dotView.setBackground(SideLanternTheme.roundedRect(dotColor, SideLanternTheme.dp(getContext(), 99)));
        labelView.setText(textRes);
        setVisibility(VISIBLE);
    }
}
