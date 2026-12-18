package com.limelight;

import android.text.InputType;
import android.view.KeyCharacterMap;
import android.view.KeyEvent;
import android.view.inputmethod.EditorInfo;

import com.limelight.nvstream.Utf8TextSender;
import com.limelight.nvstream.input.KeyboardPacket;
import com.limelight.ui.ComposeInputBar;
import com.limelight.ui.DirectImeBuffer;
import com.limelight.ui.ImeProxyView;
import com.limelight.ui.KeyboardInputModePrefs;

import org.junit.Test;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

public class ComposeVoiceInputTest {

    // -------------------------------------------------------------------------
    // 1. UTF-8 28-byte boundary chunking
    // -------------------------------------------------------------------------

    @Test
    public void chunkLineUtf8HandlesAsciiBoundaries() {
        String exactly28 = "1234567890123456789012345678";
        List<String> exact = Utf8TextSender.chunkLineUtf8(exactly28, Utf8TextSender.MAX_UTF8_CHUNK_BYTES);
        assertEquals(1, exact.size());
        assertEquals(exactly28, exact.get(0));

        String ascii29 = exactly28 + "9";
        List<String> split29 = Utf8TextSender.chunkLineUtf8(ascii29, Utf8TextSender.MAX_UTF8_CHUNK_BYTES);
        assertEquals(2, split29.size());
        assertEquals(exactly28, split29.get(0));
        assertEquals("9", split29.get(1));

        String ascii60 = exactly28 + exactly28 + "abcd";
        List<String> split60 = Utf8TextSender.chunkLineUtf8(ascii60, Utf8TextSender.MAX_UTF8_CHUNK_BYTES);
        assertEquals(3, split60.size());
        assertEquals(28, split60.get(0).getBytes(StandardCharsets.UTF_8).length);
        assertEquals(28, split60.get(1).getBytes(StandardCharsets.UTF_8).length);
        assertEquals(4, split60.get(2).getBytes(StandardCharsets.UTF_8).length);
        assertEquals(ascii60, join(split60));
    }

    @Test
    public void chunkLineUtf8NeverSplits3ByteCjkCharacters() {
        // 9 CJK chars = 27 UTF-8 bytes (<= 28); 10th pushes to 30 > 28 so splits at 9 + 3
        String cjk12 = "一二三四五六七八九十甲乙";
        List<String> chunks = Utf8TextSender.chunkLineUtf8(cjk12, Utf8TextSender.MAX_UTF8_CHUNK_BYTES);
        assertEquals(2, chunks.size());
        assertEquals("一二三四五六七八九", chunks.get(0));
        assertEquals("十甲乙", chunks.get(1));
        assertEquals(27, chunks.get(0).getBytes(StandardCharsets.UTF_8).length);
        assertEquals(9, chunks.get(1).getBytes(StandardCharsets.UTF_8).length);
        assertEquals(cjk12, join(chunks));
    }

    @Test
    public void chunkLineUtf8NeverSplits4ByteEmojiSurrogatePairs() {
        // 7 emojis * 4 bytes = 28 bytes exact; 8th emoji must start chunk 2 intact
        String emojis9 = "😀🎉🚀🔥✨🌟💡🎯🧠";
        List<String> chunks = Utf8TextSender.chunkLineUtf8(emojis9, Utf8TextSender.MAX_UTF8_CHUNK_BYTES);
        for (String chunk : chunks) {
            int utf8Bytes = chunk.getBytes(StandardCharsets.UTF_8).length;
            assertTrue("Chunk exceeded 28 UTF-8 bytes: " + utf8Bytes,
                    utf8Bytes <= Utf8TextSender.MAX_UTF8_CHUNK_BYTES);
            assertNoLoneSurrogates(chunk);
        }
        assertEquals(emojis9, join(chunks));

        // 25 ASCII bytes + 4-byte emoji = 29 > 28 -> emoji must move whole into chunk 2
        String boundary = "1234567890123456789012345😀end";
        List<String> boundaryChunks = Utf8TextSender.chunkLineUtf8(boundary, Utf8TextSender.MAX_UTF8_CHUNK_BYTES);
        assertEquals(2, boundaryChunks.size());
        assertEquals("1234567890123456789012345", boundaryChunks.get(0));
        assertEquals("😀end", boundaryChunks.get(1));
        assertNoLoneSurrogates(boundaryChunks.get(0));
        assertNoLoneSurrogates(boundaryChunks.get(1));
    }

    @Test
    public void chunkLineUtf8HandlesMixedUnicodeAndExactBoundaries() {
        String mixed = "Hello 你好 café 🚀世界 1234567890 测试语音听写功能🎉🔥💡終わり";
        List<String> chunks = Utf8TextSender.chunkLineUtf8(mixed, Utf8TextSender.MAX_UTF8_CHUNK_BYTES);
        assertTrue(chunks.size() >= 3);
        for (String chunk : chunks) {
            int bytes = chunk.getBytes(StandardCharsets.UTF_8).length;
            assertTrue("Empty chunk produced", bytes > 0);
            assertTrue("Chunk exceeded 28 bytes: " + bytes, bytes <= Utf8TextSender.MAX_UTF8_CHUNK_BYTES);
            assertNoLoneSurrogates(chunk);
        }
        assertEquals(mixed, join(chunks));
    }

    // -------------------------------------------------------------------------
    // 2. Multi-line Shift+Return & trailing Return (Send vs Send ↵)
    // -------------------------------------------------------------------------

    @Test
    public void buildPlanEmitsShiftReturnBetweenLinesAndPreservesEmptyLines() {
        List<Utf8TextSender.Step> steps = Utf8TextSender.buildPlan("first\r\n\rthird\nfourth", false);
        // Expected: "first", Shift+Return, Shift+Return, "third", Shift+Return, "fourth"
        int idx = 0;
        idx = assertTextStep(steps, idx, "first");
        idx = assertShiftReturn(steps, idx);
        idx = assertShiftReturn(steps, idx);
        idx = assertTextStep(steps, idx, "third");
        idx = assertShiftReturn(steps, idx);
        idx = assertTextStep(steps, idx, "fourth");
        assertEquals(steps.size(), idx);
    }

    @Test
    public void buildPlanAppendsPlainReturnOnlyWhenSubmitEnterIsTrue() {
        List<Utf8TextSender.Step> sendOnly = Utf8TextSender.buildPlan("hello\nworld", false);
        int idx = 0;
        idx = assertTextStep(sendOnly, idx, "hello");
        idx = assertShiftReturn(sendOnly, idx);
        idx = assertTextStep(sendOnly, idx, "world");
        assertEquals(sendOnly.size(), idx);

        List<Utf8TextSender.Step> sendEnter = Utf8TextSender.buildPlan("hello\nworld", true);
        idx = 0;
        idx = assertTextStep(sendEnter, idx, "hello");
        idx = assertShiftReturn(sendEnter, idx);
        idx = assertTextStep(sendEnter, idx, "world");
        idx = assertPlainReturn(sendEnter, idx);
        assertEquals(sendEnter.size(), idx);
    }

    @Test
    public void buildPlanIgnoresEmptyTextWhenSubmitEnterIsFalse() {
        assertTrue(Utf8TextSender.buildPlan(null, false).isEmpty());
        assertTrue(Utf8TextSender.buildPlan("", false).isEmpty());
    }

    // -------------------------------------------------------------------------
    // 3. Serial execution, cancellation & shutdown
    // -------------------------------------------------------------------------

    @Test
    public void senderDispatchesPlanInOrderThroughTransport() throws Exception {
        final List<String> events = Collections.synchronizedList(new ArrayList<>());
        Utf8TextSender sender = new Utf8TextSender(new Utf8TextSender.Transport() {
            @Override
            public void sendUtf8Text(String chunk) {
                events.add("TEXT:" + chunk);
            }

            @Override
            public void sendKeyboardInput(short keyCode, byte keyDirection, byte modifiers, byte flags) {
                events.add("KEY:" + (keyCode & 0xFFFF) + ":" + keyDirection + ":" + modifiers);
            }
        }, 0L);

        try {
            sender.send("line1\nline2", true);
            assertTrue(sender.awaitIdle(2000));
            assertEquals(8, events.size());
            assertEquals("TEXT:line1", events.get(0));
            assertEquals("KEY:" + (Utf8TextSender.KEY_SHIFT & 0xFFFF) + ":" + KeyboardPacket.KEY_DOWN + ":" + KeyboardPacket.MODIFIER_SHIFT, events.get(1));
            assertEquals("KEY:" + (Utf8TextSender.KEY_RETURN & 0xFFFF) + ":" + KeyboardPacket.KEY_DOWN + ":" + KeyboardPacket.MODIFIER_SHIFT, events.get(2));
            assertEquals("KEY:" + (Utf8TextSender.KEY_RETURN & 0xFFFF) + ":" + KeyboardPacket.KEY_UP + ":" + KeyboardPacket.MODIFIER_SHIFT, events.get(3));
            assertEquals("KEY:" + (Utf8TextSender.KEY_SHIFT & 0xFFFF) + ":" + KeyboardPacket.KEY_UP + ":0", events.get(4));
            assertEquals("TEXT:line2", events.get(5));
            assertEquals("KEY:" + (Utf8TextSender.KEY_RETURN & 0xFFFF) + ":" + KeyboardPacket.KEY_DOWN + ":0", events.get(6));
            assertEquals("KEY:" + (Utf8TextSender.KEY_RETURN & 0xFFFF) + ":" + KeyboardPacket.KEY_UP + ":0", events.get(7));
        } finally {
            sender.shutdown();
        }
    }

    @Test
    public void cancelPendingStopsQueuedChunksAndAllowsSubsequentSend() throws Exception {
        final List<String> delivered = Collections.synchronizedList(new ArrayList<>());
        final CountDownLatch firstDelivered = new CountDownLatch(1);
        Utf8TextSender sender = new Utf8TextSender(new Utf8TextSender.Transport() {
            @Override
            public void sendUtf8Text(String chunk) {
                delivered.add(chunk);
                firstDelivered.countDown();
            }

            @Override
            public void sendKeyboardInput(short keyCode, byte keyDirection, byte modifiers, byte flags) {
                delivered.add("KEY");
            }
        }, 40L);

        try {
            // 10 chunks (~400ms total with 40ms pacing)
            StringBuilder longText = new StringBuilder();
            for (int i = 0; i < 10; i++) {
                longText.append("1234567890123456789012345678");
            }
            sender.send(longText.toString(), true);
            assertTrue("First chunk should be delivered", firstDelivered.await(2, TimeUnit.SECONDS));
            sender.cancelPending();
            assertTrue(sender.awaitIdle(2000));

            int deliveredBeforeCancel = delivered.size();
            assertTrue("Cancellation should stop remaining chunks (got " + deliveredBeforeCancel + ")",
                    deliveredBeforeCancel < 10);

            // Sender remains reusable after cancelPending() (e.g., after PR #40 auto-resume)
            delivered.clear();
            sender.send("after-resume", false);
            assertTrue(sender.awaitIdle(2000));
            assertEquals(Collections.singletonList("after-resume"), delivered);
        } finally {
            sender.shutdown();
        }
    }

    @Test
    public void shutdownIgnoresSubsequentSends() throws Exception {
        final List<String> delivered = Collections.synchronizedList(new ArrayList<>());
        Utf8TextSender sender = new Utf8TextSender(new Utf8TextSender.Transport() {
            @Override
            public void sendUtf8Text(String chunk) {
                delivered.add(chunk);
            }

            @Override
            public void sendKeyboardInput(short keyCode, byte keyDirection, byte modifiers, byte flags) {
                delivered.add("KEY");
            }
        }, 0L);

        sender.shutdown();
        sender.send("should-not-deliver", true);
        assertTrue(delivered.isEmpty());
    }

    // -------------------------------------------------------------------------
    // 4. Direct-mode IME inputType & DirectImeBuffer composing/revision/dictation
    // -------------------------------------------------------------------------

    @Test
    public void inputTypesDoNotSetPasswordVariationOrDisableVoiceDictation() {
        int directVariation = ImeProxyView.DIRECT_INPUT_TYPE & InputType.TYPE_MASK_VARIATION;
        assertFalse("Direct mode must NOT use VISIBLE_PASSWORD (blocks voice mic)",
                directVariation == InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD);
        assertEquals(0, ImeProxyView.DIRECT_INPUT_TYPE & InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        assertEquals(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_MULTI_LINE,
                ImeProxyView.DIRECT_INPUT_TYPE);
        assertEquals(EditorInfo.IME_FLAG_NO_EXTRACT_UI
                        | EditorInfo.IME_FLAG_NO_FULLSCREEN
                        | EditorInfo.IME_ACTION_NONE,
                ImeProxyView.DIRECT_IME_OPTIONS);

        int composeVariation = ComposeInputBar.COMPOSE_INPUT_TYPE & InputType.TYPE_MASK_VARIATION;
        assertFalse("Compose mode must NOT use VISIBLE_PASSWORD",
                composeVariation == InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD);
        assertEquals(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_MULTI_LINE,
                ComposeInputBar.COMPOSE_INPUT_TYPE);
        assertEquals(EditorInfo.IME_FLAG_NO_EXTRACT_UI | EditorInfo.IME_FLAG_NO_FULLSCREEN,
                ComposeInputBar.COMPOSE_IME_OPTIONS);
    }

    @Test
    public void directImeBufferSuppressesIntermediatePinyinAndEmitsFinalCommit() {
        List<String> events = new ArrayList<>();
        DirectImeBuffer ime = new DirectImeBuffer(recordingListener(events));

        ime.setComposingText("n", 1);
        ime.setComposingText("ni", 1);
        ime.setComposingText("nihao", 1);
        assertTrue("Intermediate composing text must not be emitted", events.isEmpty());
        assertTrue(ime.isComposing());

        ime.commitText("你好", 1);
        assertFalse(ime.isComposing());
        assertEquals(Collections.singletonList("COMMIT:你好"), events);
    }

    @Test
    public void directImeBufferHandlesCancelledComposingWithoutRemoteBackspace() {
        List<String> events = new ArrayList<>();
        DirectImeBuffer ime = new DirectImeBuffer(recordingListener(events));

        ime.commitText("hi ", 1);
        assertEquals(Collections.singletonList("COMMIT:hi "), events);
        events.clear();

        ime.setComposingText("ab", 1);
        ime.deleteSurroundingText(1, 0); // deletes 'b' inside composing
        assertTrue("Deleting inside composing must not emit remote backspace", events.isEmpty());
        ime.setComposingText("", 1); // cancels remaining composing
        assertTrue("Cancelling composing must not emit remote events", events.isEmpty());
        assertEquals("hi ", ime.getRemoteShadow());
    }

    @Test
    public void directImeBufferHandlesStreamingVoiceDictationAndRevisions() {
        List<String> events = new ArrayList<>();
        DirectImeBuffer ime = new DirectImeBuffer(recordingListener(events));

        // Streaming composing hypotheses -> finishComposingText
        ime.setComposingText("明天", 1);
        ime.setComposingText("明天上午", 1);
        ime.setComposingText("明天上午九点", 1);
        assertTrue(events.isEmpty());
        ime.finishComposingText();
        assertEquals(Collections.singletonList("COMMIT:明天上午九点"), events);
        events.clear();

        // Suffix extension via setComposingRegion + setComposingText + finishComposingText
        ime.setComposingRegion(0, 6);
        ime.setComposingText("明天上午九点开会", 1);
        assertTrue(events.isEmpty());
        ime.finishComposingText();
        assertEquals("Only delta suffix should be sent with 0 backspaces",
                Collections.singletonList("COMMIT:开会"), events);
        events.clear();

        // Homophone revision via batch deleteSurroundingText + commitText
        ime.beginBatchEdit();
        ime.deleteSurroundingText(2, 0);
        ime.commitText("评审", 1);
        ime.endBatchEdit();
        assertEquals(2, events.size());
        assertEquals("BS:2", events.get(0));
        assertEquals("COMMIT:评审", events.get(1));
        assertEquals("明天上午九点评审", ime.getRemoteShadow());
    }

    @Test
    public void directImeBufferHandlesUnderflowBackspaceAndEmojiSurrogates() {
        List<String> events = new ArrayList<>();
        DirectImeBuffer ime = new DirectImeBuffer(recordingListener(events));

        // Backspace when local buffer is empty still sends remote backspace
        ime.deleteSurroundingText(1, 0);
        assertEquals(Collections.singletonList("BS:1"), events);
        events.clear();

        // Commit emoji then delete it: 1 codepoint = 1 backspace (not 2 UTF-16 chars)
        ime.commitText("a😀", 1);
        assertEquals(Collections.singletonList("COMMIT:a😀"), events);
        events.clear();

        ime.deleteSurroundingText(2, 0); // removes 2 UTF-16 chars of 😀
        assertEquals(Collections.singletonList("BS:1"), events);
        events.clear();

        // Replace one emoji with another sharing the same high surrogate (\uD83D)
        ime.commitText("😀", 1);
        events.clear();
        ime.setComposingRegion(1, 3); // select 😀
        ime.commitText("😂", 1);
        assertEquals(2, events.size());
        assertEquals("BS:1", events.get(0));
        assertEquals("COMMIT:😂", events.get(1));
    }

    @Test
    public void directImeBufferTrimsBoundedHistorySafelyOnSurrogateBoundary() {
        List<String> events = new ArrayList<>();
        DirectImeBuffer ime = new DirectImeBuffer(recordingListener(events));

        // Build > 512 chars filled with 2-char emoji surrogate pairs
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < 300; i++) {
            sb.append("😀");
        }
        ime.commitText(sb.toString(), 1);
        events.clear();

        int trimCount = ime.computeSafeTrimCount(
                ime.getText(), ime.getSelectionStart(), ime.getSelectionEnd(), -1, -1);
        assertTrue("Should trim oversized synced history", trimCount > 0);
        assertEquals("Trim boundary must stay even so surrogate pair is never split", 0, trimCount % 2);
        ime.applyTrimmedPrefix(trimCount);
        assertNoLoneSurrogates(ime.getRemoteShadow());

        // Subsequent commit still emits only new text
        ime.commitText("ok", 1);
        assertEquals(Collections.singletonList("COMMIT:ok"), events);
    }

    // -------------------------------------------------------------------------
    // 5. Default Compose Mode persistence
    // -------------------------------------------------------------------------

    @Test
    public void keyboardInputModeDefaultsToComposeAndPersistsToggle() {
        final Map<String, Boolean> map = new HashMap<>();
        KeyboardInputModePrefs.BooleanStorage storage = new KeyboardInputModePrefs.BooleanStorage() {
            @Override
            public boolean getBoolean(String key, boolean defaultValue) {
                Boolean val = map.get(key);
                return val != null ? val : defaultValue;
            }

            @Override
            public void putBoolean(String key, boolean value) {
                map.put(key, value);
            }
        };

        assertEquals("keyboard_compose_mode", KeyboardInputModePrefs.PREF_KEY_COMPOSE_MODE);
        assertTrue("Fresh install must default to Compose mode",
                KeyboardInputModePrefs.isComposeModeEnabled(storage));

        KeyboardInputModePrefs.setComposeModeEnabled(storage, false);
        assertFalse(KeyboardInputModePrefs.isComposeModeEnabled(storage));
        assertEquals(Boolean.FALSE, map.get("keyboard_compose_mode"));

        KeyboardInputModePrefs.setComposeModeEnabled(storage, true);
        assertTrue(KeyboardInputModePrefs.isComposeModeEnabled(storage));
        assertEquals(Boolean.TRUE, map.get("keyboard_compose_mode"));

        assertEquals("keyboard_compose_auto_submit", KeyboardInputModePrefs.PREF_KEY_COMPOSE_AUTO_SUBMIT);
        assertFalse("Fresh install must default auto-submit to false",
                KeyboardInputModePrefs.isComposeAutoSubmitEnabled(storage));

        KeyboardInputModePrefs.setComposeAutoSubmitEnabled(storage, true);
        assertTrue(KeyboardInputModePrefs.isComposeAutoSubmitEnabled(storage));
        assertEquals(Boolean.TRUE, map.get("keyboard_compose_auto_submit"));

        KeyboardInputModePrefs.setComposeAutoSubmitEnabled(storage, false);
        assertFalse(KeyboardInputModePrefs.isComposeAutoSubmitEnabled(storage));
        assertEquals(Boolean.FALSE, map.get("keyboard_compose_auto_submit"));
    }

    @Test
    public void senderSerializesBackspacesAndTextInStrictFifoOrder() throws Exception {
        final List<String> events = Collections.synchronizedList(new ArrayList<>());
        Utf8TextSender sender = new Utf8TextSender(new Utf8TextSender.Transport() {
            @Override
            public void sendUtf8Text(String chunk) {
                events.add("TEXT:" + chunk);
            }

            @Override
            public void sendKeyboardInput(short keyCode, byte keyDirection, byte modifiers, byte flags) {
                events.add("KEY:" + (keyCode & 0xFFFF) + ":" + keyDirection + ":" + modifiers);
            }
        }, 10L);

        try {
            // Simulate voice/IME revision: commit -> 2 backspaces -> replacement text -> Return
            assertTrue(sender.send("明天上午九点开会", false));
            assertTrue(sender.sendBackspaces(2));
            assertTrue(sender.send("评审", false));
            assertTrue(sender.sendVirtualKeyTap(Utf8TextSender.VK_RETURN, 0));
            assertTrue(sender.awaitIdle(3000));

            int bs = Utf8TextSender.KEY_BACK & 0xFFFF;
            int ret = Utf8TextSender.KEY_RETURN & 0xFFFF;
            assertEquals(8, events.size());
            assertEquals("TEXT:明天上午九点开会", events.get(0));
            assertEquals("KEY:" + bs + ":" + KeyboardPacket.KEY_DOWN + ":0", events.get(1));
            assertEquals("KEY:" + bs + ":" + KeyboardPacket.KEY_UP + ":0", events.get(2));
            assertEquals("KEY:" + bs + ":" + KeyboardPacket.KEY_DOWN + ":0", events.get(3));
            assertEquals("KEY:" + bs + ":" + KeyboardPacket.KEY_UP + ":0", events.get(4));
            assertEquals("TEXT:评审", events.get(5));
            assertEquals("KEY:" + ret + ":" + KeyboardPacket.KEY_DOWN + ":0", events.get(6));
            assertEquals("KEY:" + ret + ":" + KeyboardPacket.KEY_UP + ":0", events.get(7));
        } finally {
            sender.shutdown();
        }
    }

    @Test
    public void senderRejectsBackspacesAndTextAfterShutdown() {
        final List<String> events = Collections.synchronizedList(new ArrayList<>());
        Utf8TextSender sender = new Utf8TextSender(new Utf8TextSender.Transport() {
            @Override
            public void sendUtf8Text(String chunk) {
                events.add("TEXT:" + chunk);
            }

            @Override
            public void sendKeyboardInput(short keyCode, byte keyDirection, byte modifiers, byte flags) {
                events.add("KEY:" + (keyCode & 0xFFFF));
            }
        }, 0L);

        assertFalse(sender.sendBackspaces(0));
        assertFalse(sender.sendVirtualKeyTap(0, 0));

        sender.shutdown();
        assertFalse(sender.send("draft", false));
        assertFalse(sender.sendBackspaces(2));
        assertFalse(sender.sendVirtualKeyTap(Utf8TextSender.VK_RETURN, 0));
        assertTrue(events.isEmpty());
    }

    @Test
    public void directImeBufferConsumesComposingKeyDelWithoutLeakingRemoteBackspace() {
        List<String> events = new ArrayList<>();
        DirectImeBuffer ime = new DirectImeBuffer(recordingListener(events));

        ime.commitText("hi ", 1);
        assertEquals(Collections.singletonList("COMMIT:hi "), events);
        events.clear();

        // Start composing with ASCII + 4-byte emoji surrogate pair
        ime.setComposingText("a😀", 1);
        assertTrue(ime.isComposing());

        // First KEYCODE_DEL removes whole emoji (2 UTF-16 chars) inside composing, emits nothing
        assertTrue(ime.handleKeyDel(true, false));
        assertTrue(ime.handleKeyDel(false, true));
        assertEquals("hi a", ime.getText());
        assertTrue(ime.isComposing());
        assertTrue("Composing DEL must not emit remote backspace", events.isEmpty());

        // Second KEYCODE_DEL removes the last composing char 'a'; composing ends
        assertTrue(ime.handleKeyDel(true, false));
        assertEquals("hi ", ime.getText());
        assertFalse(ime.isComposing());
        assertTrue("Clearing composing via DEL must not emit remote backspace", events.isEmpty());

        // Paired ACTION_UP immediately after clearing composing must STILL be consumed locally
        assertTrue("Paired ACTION_UP after composing DEL must not leak VK_BACK UP",
                ime.handleKeyDel(false, true));
        assertTrue(events.isEmpty());

        // Subsequent non-composing KEYCODE_DEL is NOT consumed locally (forwarded normally)
        assertFalse(ime.handleKeyDel(true, false));
        assertFalse(ime.handleKeyDel(false, true));
    }

    @Test
    public void composeKeyGuardBypassesStreamForNullAndVirtualImeDevices() {
        // Inactive Compose editor never bypasses stream handling
        assertFalse(Game.shouldBypassStreamForCompose(false, false, -1, 0, true));
        assertFalse(Game.shouldBypassStreamForCompose(false, true, 4, 0, false));

        // Active Compose editor with device == null (virtual IME KeyEvent): MUST bypass stream
        // even though ControllerHandler.isGameControllerDevice(null) returns true!
        assertTrue(Game.shouldBypassStreamForCompose(true, false, 0, 0, true));

        // Active Compose editor with KeyCharacterMap.VIRTUAL_KEYBOARD (-1): MUST bypass stream
        assertTrue(Game.shouldBypassStreamForCompose(
                true, true, KeyCharacterMap.VIRTUAL_KEYBOARD, 0, true));

        // Active Compose editor with FLAG_SOFT_KEYBOARD: MUST bypass stream
        assertTrue(Game.shouldBypassStreamForCompose(
                true, true, 7, KeyEvent.FLAG_SOFT_KEYBOARD, true));

        // Active Compose editor with physical keyboard: MUST bypass stream
        assertTrue(Game.shouldBypassStreamForCompose(true, true, 4, 0, false));

        // Active Compose editor with real physical gamepad: still routes to controller handler
        assertFalse(Game.shouldBypassStreamForCompose(true, true, 5, 0, true));
    }

    @Test
    public void directImeBufferResetTransientConnectionStateClearsStuckBatchDepthAndStaleComposing() {
        List<String> events = new ArrayList<>();
        DirectImeBuffer ime = new DirectImeBuffer(recordingListener(events));

        ime.commitText("hello ", 1);
        assertEquals(Collections.singletonList("COMMIT:hello "), events);
        events.clear();

        // Simulate an abandoned InputConnection that began nested batch edits and started composing
        // without calling endBatchEdit() or finishComposingText().
        ime.beginBatchEdit();
        ime.beginBatchEdit();
        ime.setComposingText("nihao", 1);
        assertEquals(2, ime.getBatchDepth());
        assertTrue(ime.isComposing());
        assertTrue(events.isEmpty());

        // New InputConnection created -> transient state reset; committed remote shadow preserved
        ime.resetTransientConnectionState();
        assertEquals(0, ime.getBatchDepth());
        assertFalse(ime.isComposing());
        assertEquals("hello ", ime.getText());
        assertEquals("hello ", ime.getRemoteShadow());

        // Subsequent commit flushes immediately and does NOT leak abandoned "nihao"
        ime.commitText("world", 1);
        assertEquals(Collections.singletonList("COMMIT:world"), events);
        assertEquals("hello world", ime.getRemoteShadow());
    }

    @Test
    public void composeDispatchDraftPreservesDraftWhenDisconnectedAndClearsOnSuccess() {
        final List<String> sent = new ArrayList<>();
        final boolean[] connected = new boolean[]{false};

        ComposeInputBar.Callbacks callbacks = (text, submitEnter) -> {
            if (!connected[0] || text == null || text.isEmpty()) {
                return false;
            }
            sent.add(text + ":" + submitEnter);
            return true;
        };

        // When conn == null (disconnected), callback returns false -> draft must be preserved
        assertFalse(ComposeInputBar.dispatchDraft("important dictation", true, callbacks));
        assertTrue(sent.isEmpty());

        // Null callback or empty draft must also return false
        assertFalse(ComposeInputBar.dispatchDraft("important dictation", false, null));
        assertFalse(ComposeInputBar.dispatchDraft("", false, callbacks));

        // Once connected, callback returns true -> draft may be cleared
        connected[0] = true;
        assertTrue(ComposeInputBar.dispatchDraft("important dictation", true, callbacks));
        assertEquals(Collections.singletonList("important dictation:true"), sent);
    }

    // -------------------------------------------------------------------------
    // Helpers
    // -------------------------------------------------------------------------

    private static DirectImeBuffer.DeltaListener recordingListener(final List<String> events) {
        return new DirectImeBuffer.DeltaListener() {
            @Override
            public void onCommitText(String text) {
                events.add("COMMIT:" + text);
            }

            @Override
            public void onBackspace(int count) {
                events.add("BS:" + count);
            }
        };
    }

    private static String join(List<String> parts) {
        StringBuilder sb = new StringBuilder();
        for (String p : parts) {
            sb.append(p);
        }
        return sb.toString();
    }

    private static void assertNoLoneSurrogates(String s) {
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            if (Character.isHighSurrogate(c)) {
                assertTrue("Lone high surrogate at index " + i,
                        i + 1 < s.length() && Character.isLowSurrogate(s.charAt(i + 1)));
                i++;
            } else {
                assertFalse("Lone low surrogate at index " + i, Character.isLowSurrogate(c));
            }
        }
    }

    private static int assertTextStep(List<Utf8TextSender.Step> steps, int idx, String expected) {
        Utf8TextSender.Step step = steps.get(idx);
        assertEquals(Utf8TextSender.StepType.UTF8_TEXT, step.type);
        assertEquals(expected, step.text);
        return idx + 1;
    }

    private static int assertShiftReturn(List<Utf8TextSender.Step> steps, int idx) {
        assertKeyStep(steps.get(idx++), Utf8TextSender.KEY_SHIFT, KeyboardPacket.KEY_DOWN, KeyboardPacket.MODIFIER_SHIFT);
        assertKeyStep(steps.get(idx++), Utf8TextSender.KEY_RETURN, KeyboardPacket.KEY_DOWN, KeyboardPacket.MODIFIER_SHIFT);
        assertKeyStep(steps.get(idx++), Utf8TextSender.KEY_RETURN, KeyboardPacket.KEY_UP, KeyboardPacket.MODIFIER_SHIFT);
        assertKeyStep(steps.get(idx++), Utf8TextSender.KEY_SHIFT, KeyboardPacket.KEY_UP, (byte) 0);
        return idx;
    }

    private static int assertPlainReturn(List<Utf8TextSender.Step> steps, int idx) {
        assertKeyStep(steps.get(idx++), Utf8TextSender.KEY_RETURN, KeyboardPacket.KEY_DOWN, (byte) 0);
        assertKeyStep(steps.get(idx++), Utf8TextSender.KEY_RETURN, KeyboardPacket.KEY_UP, (byte) 0);
        return idx;
    }

    private static void assertKeyStep(Utf8TextSender.Step step, short expectedKey, byte expectedDir, byte expectedMod) {
        assertEquals(Utf8TextSender.StepType.KEY_EVENT, step.type);
        assertEquals(expectedKey, step.keyCode);
        assertEquals(expectedDir, step.keyDirection);
        assertEquals(expectedMod, step.modifiers);
    }
}
