package com.limelight.ui;

import android.content.Context;
import android.graphics.Color;
import android.graphics.Typeface;
import android.text.Editable;
import android.text.InputType;
import android.text.TextWatcher;
import android.view.Gravity;
import android.view.KeyEvent;
import android.view.View;
import android.view.ViewGroup;
import android.view.inputmethod.EditorInfo;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.TextView;

import com.limelight.R;

/**
 * Native Compose Bar docked directly above {@link KeyboardShortcutBar} when Compose Mode is active.
 *
 * <p>Provides a full native multi-line {@link EditText} supporting soft keyboards and native
 * voice dictation (Gboard, WeChat IME, Doubao, iFlytek, Sogou), auto-growing from 1 to 4 lines
 * with internal scrolling beyond 4 lines, a compact Clear {@code ×} button, and {@code Send} /
 * {@code Send ↵} action buttons. Hardware {@code Ctrl+Enter} inside the editor triggers
 * {@code Send ↵}.
 *
 * <p>Privacy: draft contents are never logged.
 */
public class ComposeInputBar extends LinearLayout {
    public static final int COMPOSE_INPUT_TYPE =
            InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_MULTI_LINE;

    public static final int COMPOSE_IME_OPTIONS =
            EditorInfo.IME_FLAG_NO_EXTRACT_UI | EditorInfo.IME_FLAG_NO_FULLSCREEN;

    public interface Callbacks {
        /**
         * Dispatches the composed draft to the active remote session.
         *
         * @return {@code true} if delivery was accepted/queued and the draft should be cleared;
         *         {@code false} if disconnected or rejected so the draft must be preserved.
         */
        boolean onSendText(String text, boolean submitEnter);
    }

    private final EditText editText;
    private final TextView clearButton;
    private final TextView autoSubmitToggle;
    private final TextView sendButton;
    private boolean autoSubmitEnabled;
    private Callbacks callbacks;

    public ComposeInputBar(Context context) {
        super(context);
        setOrientation(VERTICAL);
        setClickable(true);
        setFocusable(false);
        setFocusableInTouchMode(false);
        setBackgroundColor(SideLanternTheme.withAlpha(SideLanternTheme.surface(context), 0xF2));

        // Top subtle hairline separating Compose bar from stream canvas
        View topDivider = new View(context);
        topDivider.setBackgroundColor(SideLanternTheme.divider(context));
        addView(topDivider, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, Math.max(1, dp(0.75f))));

        LinearLayout row = new LinearLayout(context);
        row.setOrientation(HORIZONTAL);
        row.setGravity(Gravity.BOTTOM);
        row.setPadding(dp(8), dp(6), dp(8), dp(6));

        // Rounded input pill containing EditText + Clear '×' button
        LinearLayout inputBox = new LinearLayout(context);
        inputBox.setOrientation(HORIZONTAL);
        inputBox.setGravity(Gravity.CENTER_VERTICAL);
        inputBox.setBackground(SideLanternTheme.roundedRectBordered(
                SideLanternTheme.secondarySurface(context),
                SideLanternTheme.divider(context),
                Math.max(1, dp(1)),
                dp(12)));
        inputBox.setPadding(dp(10), dp(4), dp(6), dp(4));

        editText = new EditText(context);
        editText.setInputType(COMPOSE_INPUT_TYPE);
        editText.setImeOptions(COMPOSE_IME_OPTIONS);
        editText.setMinLines(1);
        editText.setMaxLines(4);
        editText.setHorizontallyScrolling(false);
        editText.setVerticalScrollBarEnabled(true);
        editText.setOverScrollMode(OVER_SCROLL_IF_CONTENT_SCROLLS);
        editText.setGravity(Gravity.TOP | Gravity.START);
        editText.setBackground(null);
        editText.setTextColor(SideLanternTheme.textPrimary(context));
        editText.setHintTextColor(SideLanternTheme.textSecondary(context));
        editText.setTextSize(15);
        editText.setHint(context.getString(R.string.sl_compose_hint));
        editText.setPadding(0, dp(4), dp(4), dp(4));
        editText.setMinHeight(dp(32));
        editText.setOnKeyListener((v, keyCode, event) -> {
            if (event == null) {
                return false;
            }
            boolean isEnter = keyCode == KeyEvent.KEYCODE_ENTER || keyCode == KeyEvent.KEYCODE_NUMPAD_ENTER;
            if (isEnter && event.isCtrlPressed()) {
                if (event.getAction() == KeyEvent.ACTION_DOWN) {
                    triggerSend(true);
                }
                return true;
            }
            return false;
        });

        LinearLayout.LayoutParams editLp = new LinearLayout.LayoutParams(
                0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        inputBox.addView(editText, editLp);

        clearButton = new TextView(context);
        clearButton.setText("×");
        clearButton.setTextColor(SideLanternTheme.textSecondary(context));
        clearButton.setTextSize(17);
        clearButton.setTypeface(null, Typeface.BOLD);
        clearButton.setGravity(Gravity.CENTER);
        clearButton.setFocusable(false);
        clearButton.setFocusableInTouchMode(false);
        clearButton.setVisibility(View.GONE);
        clearButton.setContentDescription(context.getString(R.string.sl_compose_clear));
        clearButton.setBackground(SideLanternTheme.roundedRect(
                SideLanternTheme.withAlpha(SideLanternTheme.divider(context), 0x80), dp(14)));
        clearButton.setOnClickListener(v -> clearDraft());
        LinearLayout.LayoutParams clearLp = new LinearLayout.LayoutParams(dp(26), dp(26));
        clearLp.leftMargin = dp(4);
        inputBox.addView(clearButton, clearLp);

        LinearLayout.LayoutParams inputBoxLp = new LinearLayout.LayoutParams(
                0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        row.addView(inputBox, inputBoxLp);

        int onAccent = SideLanternTheme.isDarkMode(context) ? 0xFF0E1210 : Color.WHITE;
        autoSubmitEnabled = KeyboardInputModePrefs.isComposeAutoSubmitEnabled(context);

        autoSubmitToggle = makeActionButton(
                "",
                SideLanternTheme.textSecondary(context),
                SideLanternTheme.secondarySurface(context));
        autoSubmitToggle.setPadding(dp(9), dp(6), dp(9), dp(6));
        autoSubmitToggle.setOnClickListener(v -> setAutoSubmitEnabled(!autoSubmitEnabled));
        LinearLayout.LayoutParams autoSubmitLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, dp(38));
        autoSubmitLp.leftMargin = dp(6);
        row.addView(autoSubmitToggle, autoSubmitLp);

        sendButton = makeActionButton(
                context.getString(R.string.sl_compose_send),
                onAccent,
                SideLanternTheme.accent(context));
        sendButton.setOnClickListener(v -> triggerSend(autoSubmitEnabled));
        LinearLayout.LayoutParams sendLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, dp(38));
        sendLp.leftMargin = dp(6);
        row.addView(sendButton, sendLp);

        updateAutoSubmitAppearance();

        addView(row, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        // Bottom hairline separating Compose bar from KeyboardShortcutBar
        View bottomDivider = new View(context);
        bottomDivider.setBackgroundColor(SideLanternTheme.divider(context));
        addView(bottomDivider, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, Math.max(1, dp(0.75f))));

        editText.addTextChangedListener(new TextWatcher() {
            @Override
            public void beforeTextChanged(CharSequence s, int start, int count, int after) {
            }

            @Override
            public void onTextChanged(CharSequence s, int start, int before, int count) {
            }

            @Override
            public void afterTextChanged(Editable s) {
                updateActionButtonStates();
            }
        });

        updateActionButtonStates();
    }

    public void setCallbacks(Callbacks callbacks) {
        this.callbacks = callbacks;
    }

    public EditText getEditText() {
        return editText;
    }

    public boolean hasDraft() {
        Editable text = editText.getText();
        return text != null && text.length() > 0;
    }

    public boolean isEditorFocused() {
        return editText.hasFocus();
    }

    public void clearDraft() {
        if (hasDraft()) {
            editText.setText("");
        }
        updateActionButtonStates();
    }

    /**
     * Pure JVM-testable send dispatch helper that only returns {@code true} (clear draft)
     * when {@link Callbacks#onSendText(String, boolean)} actually accepted the send.
     */
    public static boolean dispatchDraft(String draft, boolean submitEnter, Callbacks callbacks) {
        if (draft == null || draft.isEmpty() || callbacks == null) {
            return false;
        }
        return callbacks.onSendText(draft, submitEnter);
    }

    private void triggerSend(boolean submitEnter) {
        Editable editable = editText.getText();
        if (editable == null || editable.length() == 0) {
            return;
        }
        String draft = editable.toString();
        if (dispatchDraft(draft, submitEnter, callbacks)) {
            editText.setText("");
            updateActionButtonStates();
        }
    }

    public boolean isAutoSubmitEnabled() {
        return autoSubmitEnabled;
    }

    public void setAutoSubmitEnabled(boolean enabled) {
        if (this.autoSubmitEnabled == enabled) {
            return;
        }
        this.autoSubmitEnabled = enabled;
        KeyboardInputModePrefs.setComposeAutoSubmitEnabled(getContext(), enabled);
        updateAutoSubmitAppearance();
    }

    private void updateAutoSubmitAppearance() {
        Context ctx = getContext();
        String label = ctx.getString(R.string.sl_compose_auto_submit);
        autoSubmitToggle.setText((autoSubmitEnabled ? "☑ " : "☐ ") + label);
        autoSubmitToggle.setSelected(autoSubmitEnabled);
        if (autoSubmitEnabled) {
            autoSubmitToggle.setTextColor(SideLanternTheme.accent(ctx));
            autoSubmitToggle.setBackground(SideLanternTheme.roundedRectBordered(
                    SideLanternTheme.withAlpha(SideLanternTheme.accent(ctx), 0x28),
                    SideLanternTheme.accent(ctx),
                    Math.max(1, dp(1)),
                    dp(10)));
        } else {
            autoSubmitToggle.setTextColor(SideLanternTheme.textSecondary(ctx));
            autoSubmitToggle.setBackground(SideLanternTheme.roundedRectBordered(
                    SideLanternTheme.secondarySurface(ctx),
                    SideLanternTheme.divider(ctx),
                    Math.max(1, dp(1)),
                    dp(10)));
        }
    }

    private void updateActionButtonStates() {
        boolean hasText = hasDraft();
        clearButton.setVisibility(hasText ? View.VISIBLE : View.GONE);
        sendButton.setEnabled(hasText);
        sendButton.setAlpha(hasText ? 1.0f : 0.4f);
    }

    private TextView makeActionButton(String label, int textColor, int fillColor) {
        Context ctx = getContext();
        TextView btn = new TextView(ctx);
        btn.setText(label);
        btn.setTextColor(textColor);
        btn.setTextSize(13);
        btn.setTypeface(null, Typeface.BOLD);
        btn.setGravity(Gravity.CENTER);
        btn.setSingleLine(true);
        btn.setFocusable(false);
        btn.setFocusableInTouchMode(false);
        btn.setMinWidth(dp(48));
        btn.setPadding(dp(11), dp(6), dp(11), dp(6));
        btn.setBackground(SideLanternTheme.roundedRect(fillColor, dp(10)));
        return btn;
    }

    private int dp(float v) {
        return SideLanternTheme.dp(getContext(), v);
    }
}
