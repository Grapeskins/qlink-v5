package com.limelight.ui;

import android.content.Context;
import android.os.Build;
import android.text.Editable;
import android.text.InputType;
import android.text.Selection;
import android.view.KeyEvent;
import android.view.View;
import android.view.inputmethod.BaseInputConnection;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;

/**
 * Invisible 1x1 editor view that bridges Android soft keyboards (IME) and native voice
 * dictation directly to Moonlight's UTF-8 / virtual key stream without fullscreen extract UI.
 *
 * <p>Uses a real {@link Editable} buffer with {@code BaseInputConnection(this, true)} and
 * standard multi-line text {@code inputType} (no password variation) so Gboard, WeChat IME,
 * Doubao, iFlytek, and Sogou expose native voice dictation and full composing/revision flows.
 */
public class ImeProxyView extends View {
    public static final int DIRECT_INPUT_TYPE =
            InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_MULTI_LINE;

    public static final int DIRECT_IME_OPTIONS =
            EditorInfo.IME_FLAG_NO_EXTRACT_UI
                    | EditorInfo.IME_FLAG_NO_FULLSCREEN
                    | EditorInfo.IME_ACTION_NONE;

    public interface Listener {
        void onCommitText(String text);
        void onBackspace(int count);
        boolean onImeKeyEvent(KeyEvent event);
    }

    private Listener listener;
    private final Editable editable = Editable.Factory.getInstance().newEditable("");
    private final DirectImeBuffer directImeBuffer = new DirectImeBuffer(new DirectImeBuffer.DeltaListener() {
        @Override
        public void onCommitText(String text) {
            if (listener != null && text != null && !text.isEmpty()) {
                listener.onCommitText(text);
            }
        }

        @Override
        public void onBackspace(int count) {
            if (listener != null && count > 0) {
                listener.onBackspace(count);
            }
        }
    });

    public ImeProxyView(Context context) {
        super(context);
        setFocusable(true);
        setFocusableInTouchMode(true);
        setClickable(false);
        setImportantForAccessibility(IMPORTANT_FOR_ACCESSIBILITY_NO);
        Selection.setSelection(editable, 0);
    }

    public void setListener(Listener listener) {
        this.listener = listener;
    }

    public void resetBuffer() {
        BaseInputConnection.removeComposingSpans(editable);
        editable.clear();
        Selection.setSelection(editable, 0);
        directImeBuffer.reset();
    }

    @Override
    public boolean onCheckIsTextEditor() {
        return true;
    }

    @Override
    public InputConnection onCreateInputConnection(EditorInfo outAttrs) {
        outAttrs.inputType = DIRECT_INPUT_TYPE;
        outAttrs.imeOptions = DIRECT_IME_OPTIONS;
        if (Selection.getSelectionStart(editable) < 0 || Selection.getSelectionEnd(editable) < 0) {
            Selection.setSelection(editable, editable.length());
        }
        outAttrs.initialSelStart = Selection.getSelectionStart(editable);
        outAttrs.initialSelEnd = Selection.getSelectionEnd(editable);

        return new BaseInputConnection(this, true) {
            @Override
            public Editable getEditable() {
                return editable;
            }

            @Override
            public boolean beginBatchEdit() {
                directImeBuffer.beginBatchEdit();
                return super.beginBatchEdit();
            }

            @Override
            public boolean endBatchEdit() {
                boolean result = super.endBatchEdit();
                directImeBuffer.endBatchEdit(
                        editable,
                        getComposingSpanStart(editable),
                        getComposingSpanEnd(editable));
                trimEditableIfNeeded();
                return result;
            }

            @Override
            public boolean setComposingText(CharSequence text, int newCursorPosition) {
                boolean result = super.setComposingText(text, newCursorPosition);
                syncAndTrim(0);
                return result;
            }

            @Override
            public boolean setComposingRegion(int start, int end) {
                boolean result = super.setComposingRegion(start, end);
                syncAndTrim(0);
                return result;
            }

            @Override
            public boolean finishComposingText() {
                boolean result = super.finishComposingText();
                syncAndTrim(0);
                return result;
            }

            @Override
            public boolean commitText(CharSequence text, int newCursorPosition) {
                boolean result = super.commitText(text, newCursorPosition);
                syncAndTrim(0);
                return result;
            }

            @Override
            public boolean deleteSurroundingText(int beforeLength, int afterLength) {
                int selStart = Math.max(0, Selection.getSelectionStart(editable));
                int selEnd = Math.max(0, Selection.getSelectionEnd(editable));
                int minSel = Math.min(selStart, selEnd);
                int underflow = beforeLength > minSel ? (beforeLength - minSel) : 0;
                boolean result = super.deleteSurroundingText(beforeLength, afterLength);
                syncAndTrim(underflow);
                return result;
            }

            @Override
            public boolean deleteSurroundingTextInCodePoints(int beforeLength, int afterLength) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                    int selStart = Math.max(0, Selection.getSelectionStart(editable));
                    int selEnd = Math.max(0, Selection.getSelectionEnd(editable));
                    int minSel = Math.min(selStart, selEnd);
                    int availCodePoints = minSel > 0
                            ? Character.codePointCount(editable, 0, minSel)
                            : 0;
                    int underflow = beforeLength > availCodePoints
                            ? (beforeLength - availCodePoints)
                            : 0;
                    boolean result = super.deleteSurroundingTextInCodePoints(beforeLength, afterLength);
                    syncAndTrim(underflow);
                    return result;
                }
                return deleteSurroundingText(beforeLength, afterLength);
            }

            @Override
            public boolean sendKeyEvent(KeyEvent event) {
                if (event != null) {
                    int compStart = getComposingSpanStart(editable);
                    int compEnd = getComposingSpanEnd(editable);
                    boolean composing = compStart >= 0 && compEnd > compStart;

                    if (event.getKeyCode() == KeyEvent.KEYCODE_DEL && composing) {
                        boolean handled = super.sendKeyEvent(event);
                        syncAndTrim(0);
                        return handled;
                    }

                    if (listener != null && listener.onImeKeyEvent(event)) {
                        if (event.getAction() == KeyEvent.ACTION_DOWN) {
                            if (event.getKeyCode() == KeyEvent.KEYCODE_DEL) {
                                int removed = directImeBuffer.recordExternalBackspace();
                                if (removed > 0 && editable.length() >= removed) {
                                    editable.delete(editable.length() - removed, editable.length());
                                    Selection.setSelection(editable, editable.length());
                                }
                            } else if (isCursorResetKey(event.getKeyCode())) {
                                resetBuffer();
                            }
                        }
                        return true;
                    }
                }
                return super.sendKeyEvent(event);
            }

            private void syncAndTrim(int underflowBackspaces) {
                directImeBuffer.syncState(
                        editable,
                        getComposingSpanStart(editable),
                        getComposingSpanEnd(editable),
                        underflowBackspaces);
                trimEditableIfNeeded();
            }

            private void trimEditableIfNeeded() {
                int trimCount = directImeBuffer.computeSafeTrimCount(
                        editable,
                        Selection.getSelectionStart(editable),
                        Selection.getSelectionEnd(editable),
                        getComposingSpanStart(editable),
                        getComposingSpanEnd(editable));
                if (trimCount > 0 && trimCount <= editable.length()) {
                    editable.delete(0, trimCount);
                    Selection.setSelection(editable, editable.length());
                    directImeBuffer.applyTrimmedPrefix(trimCount);
                }
            }
        };
    }

    private static boolean isCursorResetKey(int keyCode) {
        switch (keyCode) {
            case KeyEvent.KEYCODE_ENTER:
            case KeyEvent.KEYCODE_NUMPAD_ENTER:
            case KeyEvent.KEYCODE_TAB:
            case KeyEvent.KEYCODE_ESCAPE:
            case KeyEvent.KEYCODE_DPAD_UP:
            case KeyEvent.KEYCODE_DPAD_DOWN:
            case KeyEvent.KEYCODE_DPAD_LEFT:
            case KeyEvent.KEYCODE_DPAD_RIGHT:
            case KeyEvent.KEYCODE_MOVE_HOME:
            case KeyEvent.KEYCODE_MOVE_END:
            case KeyEvent.KEYCODE_PAGE_UP:
            case KeyEvent.KEYCODE_PAGE_DOWN:
                return true;
            default:
                return false;
        }
    }
}
