package com.limelight.ui;

/**
 * Pure JVM-testable direct-mode IME buffer and delta engine.
 *
 * <p>Tracks composing spans, batch edits, and a shadow copy of recently committed remote text
 * so Android IMEs (Gboard, WeChat IME, Doubao, iFlytek, Sogou) can freely call
 * {@code setComposingText}, {@code setComposingRegion}, {@code finishComposingText},
 * {@code commitText}, and {@code deleteSurroundingText} — including streaming voice dictation
 * and homophone/punctuation revisions — without leaking intermediate composing hypotheses to
 * the remote host.
 *
 * <p>Privacy: user text is never logged.
 */
public class DirectImeBuffer {
    public static final int MAX_HISTORY_CHARS = 512;
    public static final int TRIM_KEEP_CHARS = 128;

    public interface DeltaListener {
        void onCommitText(String text);
        void onBackspace(int count);
    }

    private DeltaListener listener;
    private final StringBuilder buffer = new StringBuilder();
    private int selStart = 0;
    private int selEnd = 0;
    private int compStart = -1;
    private int compEnd = -1;
    private int batchDepth = 0;
    private int pendingUnderflowBackspaces = 0;
    private boolean consumedComposingDelDown = false;
    private String remoteShadow = "";

    public DirectImeBuffer() {
    }

    public DirectImeBuffer(DeltaListener listener) {
        this.listener = listener;
    }

    public void setListener(DeltaListener listener) {
        this.listener = listener;
    }

    public String getText() {
        return buffer.toString();
    }

    public String getRemoteShadow() {
        return remoteShadow;
    }

    public boolean isComposing() {
        return compStart >= 0 && compEnd > compStart;
    }

    public int getComposingStart() {
        return isComposing() ? compStart : -1;
    }

    public int getComposingEnd() {
        return isComposing() ? compEnd : -1;
    }

    public int getSelectionStart() {
        return selStart;
    }

    public int getSelectionEnd() {
        return selEnd;
    }

    public int getBatchDepth() {
        return batchDepth;
    }

    public void reset() {
        buffer.setLength(0);
        selStart = 0;
        selEnd = 0;
        compStart = -1;
        compEnd = -1;
        batchDepth = 0;
        pendingUnderflowBackspaces = 0;
        consumedComposingDelDown = false;
        remoteShadow = "";
    }

    /**
     * Resets transient per-{@code InputConnection} state ({@code batchDepth}, stale composing
     * spans, pending underflow backspaces, and composing delete tracking) when Android creates
     * a fresh {@code InputConnection}, keeping local text reconciled with {@code remoteShadow}.
     */
    public void resetTransientConnectionState() {
        batchDepth = 0;
        compStart = -1;
        compEnd = -1;
        pendingUnderflowBackspaces = 0;
        consumedComposingDelDown = false;
        if (!buffer.toString().equals(remoteShadow)) {
            buffer.setLength(0);
            buffer.append(remoteShadow);
        }
        selStart = clamp(selStart, 0, buffer.length());
        selEnd = clamp(selEnd, 0, buffer.length());
    }

    /**
     * Returns the UTF-16 index of the Unicode code point immediately before {@code cursor},
     * never splitting a valid UTF-16 surrogate pair.
     */
    public static int previousCodePointIndex(CharSequence text, int cursor) {
        if (text == null || cursor <= 0) {
            return 0;
        }
        int clamped = Math.min(cursor, text.length());
        if (clamped >= 2
                && Character.isLowSurrogate(text.charAt(clamped - 1))
                && Character.isHighSurrogate(text.charAt(clamped - 2))) {
            return clamped - 2;
        }
        return clamped - 1;
    }

    /**
     * Decides whether a {@code KEYCODE_DEL} event must be consumed locally because composing
     * is active (or because it is the paired {@code ACTION_UP} of a consumed composing
     * {@code KEYCODE_DEL} {@code ACTION_DOWN}).
     */
    public boolean shouldConsumeKeyDel(boolean isActionDown, boolean isActionUp, boolean composing) {
        if (isActionDown) {
            if (composing) {
                consumedComposingDelDown = true;
                return true;
            }
            consumedComposingDelDown = false;
            return false;
        }
        if (isActionUp) {
            if (composing || consumedComposingDelDown) {
                consumedComposingDelDown = false;
                return true;
            }
            return false;
        }
        return composing;
    }

    /**
     * Standalone IME {@code KEYCODE_DEL} handler mirroring {@code ImeProxyView}'s composing
     * delete behavior: when composing, deletes inside the local buffer without leaking a
     * remote {@code VK_BACK} key event (and consumes the paired {@code ACTION_UP} even if
     * the last composing character was deleted on {@code ACTION_DOWN}).
     *
     * @return {@code true} if the event was consumed locally; {@code false} if it should be
     *         forwarded to the remote host as a normal key event.
     */
    public boolean handleKeyDel(boolean isActionDown, boolean isActionUp) {
        boolean composing = isComposing();
        if (!shouldConsumeKeyDel(isActionDown, isActionUp, composing)) {
            return false;
        }
        if (isActionDown && composing) {
            int minSel = Math.min(selStart, selEnd);
            int maxSel = Math.max(selStart, selEnd);
            if (maxSel > minSel) {
                buffer.delete(minSel, maxSel);
                selStart = minSel;
                selEnd = minSel;
                adjustComposingForDelete(minSel, maxSel);
            } else if (minSel > 0) {
                int delStart = previousCodePointIndex(buffer, minSel);
                buffer.delete(delStart, minSel);
                selStart = delStart;
                selEnd = delStart;
                adjustComposingForDelete(delStart, minSel);
            }
            flushIfReady(buffer.toString(), getComposingStart(), getComposingEnd());
        }
        return true;
    }

    /**
     * Standalone IME operation mirroring {@code BaseInputConnection.beginBatchEdit}.
     */
    public void beginBatchEdit() {
        batchDepth++;
    }

    /**
     * Standalone IME operation mirroring {@code BaseInputConnection.endBatchEdit}.
     */
    public void endBatchEdit() {
        if (batchDepth > 0) {
            batchDepth--;
        }
        flushIfReady(buffer.toString(), getComposingStart(), getComposingEnd());
    }

    /**
     * Synchronizes {@code endBatchEdit} when driven by an external Android {@code Editable}.
     */
    public void endBatchEdit(CharSequence editableText, int composingStart, int composingEnd) {
        if (batchDepth > 0) {
            batchDepth--;
        }
        syncState(editableText, composingStart, composingEnd, 0);
    }

    /**
     * Standalone IME operation mirroring {@code BaseInputConnection.setComposingText}.
     */
    public void setComposingText(CharSequence text, int newCursorPosition) {
        String replacement = text != null ? text.toString() : "";
        int start;
        int end;
        if (isComposing()) {
            start = compStart;
            end = compEnd;
        } else {
            start = selStart;
            end = selEnd;
        }
        buffer.replace(start, end, replacement);
        int insertedEnd = start + replacement.length();
        if (replacement.isEmpty()) {
            compStart = -1;
            compEnd = -1;
        } else {
            compStart = start;
            compEnd = insertedEnd;
        }
        updateCursorAfterReplace(start, insertedEnd, newCursorPosition);
        flushIfReady(buffer.toString(), getComposingStart(), getComposingEnd());
    }

    /**
     * Standalone IME operation mirroring {@code BaseInputConnection.setComposingRegion}.
     */
    public void setComposingRegion(int start, int end) {
        int len = buffer.length();
        int a = clamp(Math.min(start, end), 0, len);
        int b = clamp(Math.max(start, end), 0, len);
        if (a == b) {
            compStart = -1;
            compEnd = -1;
        } else {
            compStart = a;
            compEnd = b;
        }
        flushIfReady(buffer.toString(), getComposingStart(), getComposingEnd());
    }

    /**
     * Standalone IME operation mirroring {@code BaseInputConnection.finishComposingText}.
     */
    public void finishComposingText() {
        compStart = -1;
        compEnd = -1;
        flushIfReady(buffer.toString(), -1, -1);
    }

    /**
     * Standalone IME operation mirroring {@code BaseInputConnection.commitText}.
     */
    public void commitText(CharSequence text, int newCursorPosition) {
        String replacement = text != null ? text.toString() : "";
        int start;
        int end;
        if (isComposing()) {
            start = compStart;
            end = compEnd;
        } else {
            start = selStart;
            end = selEnd;
        }
        buffer.replace(start, end, replacement);
        int insertedEnd = start + replacement.length();
        compStart = -1;
        compEnd = -1;
        updateCursorAfterReplace(start, insertedEnd, newCursorPosition);
        flushIfReady(buffer.toString(), -1, -1);
    }

    /**
     * Standalone IME operation mirroring {@code BaseInputConnection.deleteSurroundingText}.
     */
    public void deleteSurroundingText(int beforeLength, int afterLength) {
        int delBefore = Math.max(0, beforeLength);
        int delAfter = Math.max(0, afterLength);

        int afterEnd = Math.min(buffer.length(), selEnd + delAfter);
        if (afterEnd > selEnd) {
            buffer.delete(selEnd, afterEnd);
            adjustComposingForDelete(selEnd, afterEnd);
        }

        int availableBefore = selStart;
        int localBefore = Math.min(availableBefore, delBefore);
        int underflow = delBefore - localBefore;
        if (localBefore > 0) {
            int delStart = selStart - localBefore;
            buffer.delete(delStart, selStart);
            selStart -= localBefore;
            selEnd -= localBefore;
            adjustComposingForDelete(delStart, delStart + localBefore);
        }

        if (underflow > 0) {
            pendingUnderflowBackspaces += underflow;
        }
        flushIfReady(buffer.toString(), getComposingStart(), getComposingEnd());
    }

    /**
     * Synchronizes remote delta state from an Android {@code Editable} managed by
     * {@code BaseInputConnection}.
     */
    public void syncState(CharSequence editableText, int composingStart, int composingEnd, int underflowBackspaces) {
        if (underflowBackspaces > 0) {
            pendingUnderflowBackspaces += underflowBackspaces;
        }
        String current = editableText != null ? editableText.toString() : "";
        boolean hasComposing = composingStart >= 0 && composingEnd > composingStart;
        flushIfReady(current, hasComposing ? composingStart : -1, hasComposing ? composingEnd : -1);
    }

    /**
     * Updates local shadow after a direct {@code KEYCODE_DEL} was already forwarded to the host,
     * without emitting another backspace.
     *
     * @return the number of UTF-16 chars removed from the end of the shadow (0, 1, or 2).
     */
    public int recordExternalBackspace() {
        if (remoteShadow.isEmpty()) {
            return 0;
        }
        int removeChars = 1;
        int len = remoteShadow.length();
        if (len >= 2 && Character.isLowSurrogate(remoteShadow.charAt(len - 1))
                && Character.isHighSurrogate(remoteShadow.charAt(len - 2))) {
            removeChars = 2;
        }
        remoteShadow = remoteShadow.substring(0, len - removeChars);
        if (buffer.length() >= removeChars) {
            buffer.delete(buffer.length() - removeChars, buffer.length());
            selStart = Math.min(selStart, buffer.length());
            selEnd = Math.min(selEnd, buffer.length());
        }
        return removeChars;
    }

    /**
     * Computes how many leading UTF-16 characters can be safely trimmed from a synced buffer
     * without splitting a surrogate pair. Returns 0 if trimming is not needed or unsafe.
     */
    public int computeSafeTrimCount(CharSequence currentText, int selectionStart, int selectionEnd,
                                    int composingStart, int composingEnd) {
        if (batchDepth > 0 || currentText == null) {
            return 0;
        }
        if (composingStart >= 0 && composingEnd > composingStart) {
            return 0;
        }
        int len = currentText.length();
        if (len <= MAX_HISTORY_CHARS || selectionStart != len || selectionEnd != len) {
            return 0;
        }
        int trimCount = len - TRIM_KEEP_CHARS;
        if (trimCount <= 0 || trimCount > remoteShadow.length()) {
            return 0;
        }
        if (Character.isLowSurrogate(currentText.charAt(trimCount))) {
            trimCount--;
        }
        return Math.max(0, trimCount);
    }

    /**
     * Drops an already-synced leading prefix from {@code remoteShadow} (and internal buffer)
     * after the owning {@code Editable} deletes the same prefix.
     */
    public void applyTrimmedPrefix(int trimCount) {
        if (trimCount <= 0) {
            return;
        }
        if (trimCount <= remoteShadow.length()) {
            remoteShadow = remoteShadow.substring(trimCount);
        } else {
            remoteShadow = "";
        }
        if (trimCount <= buffer.length()) {
            buffer.delete(0, trimCount);
            selStart = Math.max(0, selStart - trimCount);
            selEnd = Math.max(0, selEnd - trimCount);
        }
    }

    private void flushIfReady(String currentText, int composingStart, int composingEnd) {
        if (batchDepth > 0) {
            return;
        }
        if (composingStart >= 0 && composingEnd > composingStart) {
            return;
        }

        int common = commonPrefixLengthSafe(remoteShadow, currentText);
        int deleteCodePoints = 0;
        if (common < remoteShadow.length()) {
            deleteCodePoints = Character.codePointCount(remoteShadow, common, remoteShadow.length());
        }
        int totalBackspaces = deleteCodePoints + pendingUnderflowBackspaces;
        pendingUnderflowBackspaces = 0;

        String insertText = common < currentText.length() ? currentText.substring(common) : "";
        remoteShadow = currentText;

        if (totalBackspaces > 0 && listener != null) {
            listener.onBackspace(totalBackspaces);
        }
        if (!insertText.isEmpty() && listener != null) {
            listener.onCommitText(insertText);
        }
    }

    private static int commonPrefixLengthSafe(String a, String b) {
        int max = Math.min(a.length(), b.length());
        int i = 0;
        while (i < max && a.charAt(i) == b.charAt(i)) {
            i++;
        }
        // Never split a UTF-16 surrogate pair when two supplementary characters share a high surrogate.
        if (i > 0 && Character.isHighSurrogate(a.charAt(i - 1))) {
            i--;
        }
        return i;
    }

    private void updateCursorAfterReplace(int start, int insertedEnd, int newCursorPosition) {
        int target;
        if (newCursorPosition > 0) {
            target = insertedEnd + newCursorPosition - 1;
        } else {
            target = start + newCursorPosition;
        }
        int clamped = clamp(target, 0, buffer.length());
        selStart = clamped;
        selEnd = clamped;
    }

    private void adjustComposingForDelete(int delStart, int delEnd) {
        if (!isComposing()) {
            return;
        }
        int delLen = delEnd - delStart;
        if (delEnd <= compStart) {
            compStart -= delLen;
            compEnd -= delLen;
        } else if (delStart >= compEnd) {
            // Deletion is strictly after composing span.
        } else {
            int newStart = Math.min(compStart, delStart);
            int overlapEnd = Math.min(compEnd, delEnd);
            int overlapStart = Math.max(compStart, delStart);
            int removedFromComp = Math.max(0, overlapEnd - overlapStart);
            int newEnd = compEnd - (Math.max(0, compStart - newStart)) - removedFromComp;
            if (newEnd <= newStart) {
                compStart = -1;
                compEnd = -1;
            } else {
                compStart = newStart;
                compEnd = newEnd;
            }
        }
    }

    private static int clamp(int value, int min, int max) {
        return Math.max(min, Math.min(max, value));
    }
}
