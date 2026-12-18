# SideLantern Mobile Compose Bar & Native Voice Dictation (iOS / Android)

- **Date**: 2026-12-18
- **Status**: Implementing (Item #83)
- **Scope**: iOS / iPadOS Client (`clients/ios/`), Android Client (`clients/android/`). Host engine (`src/`) requires zero protocol changes (100% compatible with SideLantern & upstream Sunshine).

---

## 1. Motivation & Root Causes Fixed

1. **iOS Direct-Mode Dictation Cutoff (`clients/ios/Limelight/Input/StreamView.m`)**:
   - `onKeyboardPressed:` previously ignored `textField.markedTextRange` and active Dictation (`textInputMode.primaryLanguage == @"dictation"`), immediately executing `textField.text = @"0"` and `setSelectedTextRange:` on the first character. Programmatically mutating `UITextField.text` or selection during iOS Dictation immediately terminates the system dictation session after 1 character.
2. **Android Voice Input Blocked (`clients/android/.../ImeProxyView.java`)**:
   - `ImeProxyView.onCreateInputConnection` set `InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD` (causing Gboard, WeChat IME, Doubao, iFlytek, and Sogou to hide/disable voice dictation) and used `BaseInputConnection(this, false)` without `setComposingText` / `finishComposingText`.
3. **Hidden 32-Byte Protocol Overflow (`moonlight-common-c` `NV_UNICODE_PACKET`)**:
   - `UTF8_TEXT_EVENT_MAX_COUNT` is strictly **32 bytes** (~10 Chinese characters), and `LiSendUtf8TextEvent` copies `length` bytes directly into `char text[32]` without bounds checking (and Sunshine `src/input.cpp:1822` rejects packets > 32 bytes).
   - Direct injection of `\n` via `LiSendUtf8TextEvent` is also ignored or dropped by most Windows (`SendInput KEYEVENTF_UNICODE 0x000A`) and macOS (`CGEventKeyboardSetUnicodeString` with `virtualKey=0`) apps.
4. **Unified Compose Bar for Typing & Voice in the AI Era**:
   - Typing or dictating prompts on a phone into a zoomed-out 4K/2K remote terminal, IDE, or chat window makes typos hard to spot and prevents live IME/voice word revision.
   - A native Compose Bar (`UITextView` / `EditText`) docked above the existing keyboard shortcut bar gives 100% native typing + voice dictation + local editing before sending cleanly to the remote cursor.

---

## 2. Shared UTF-8 Safe Chunked Text Sender (`SLTextInputSender` / `Utf8TextSender`)

Both iOS and Android implement an identical pure, testable sender module:

### 2.1 Chunking & Line-Break Rules
- `MAX_UTF8_CHUNK_BYTES = 28` (strictly `< 32` wire limit `UTF8_TEXT_EVENT_MAX_COUNT`).
- Normalize line endings: `\r\n` and `\r` → `\n`.
- Split text into lines by `\n` (preserving empty lines between consecutive `\n`s).
- Within each non-empty line, split into UTF-8 chunks of at most `28` bytes strictly on **Unicode scalar / codepoint boundaries** (NEVER splitting a multi-byte UTF-8 sequence or a UTF-16 surrogate pair such as a 4-byte emoji!).
- **Single-step event plan**:
  - For each line `i`:
    - Emit each `<= 28`-byte UTF-8 chunk via `LiSendUtf8TextEvent` (`MoonBridge.sendUtf8Text`).
    - If `i + 1 < lineCount`: emit **`Shift + Return`** (`Shift` down → `VK_RETURN (0x0D)` down/up → `Shift` up) so multi-line prompts insert newlines inside Claude Code, ChatGPT, WeChat, Feishu, Slack, VS Code, and Notepad without prematurely submitting mid-draft.
  - If `submitEnter == true` (user tapped **「发送↵ / Send ↵」**):
    - Emit a trailing plain **`VK_RETURN (0x0D)`** down/up at the very end.
- **Pacing & Cancellation**:
  - Dispatch steps sequentially on a dedicated serial background queue with **~8 ms** pacing between packets (prevents overflowing `moonlight-common-c`'s finite ENet `packetQueue` / `LBQ_BOUND_EXCEEDED`).
  - Provide `cancelPending()` called automatically on stream disconnect / background teardown so queued chunks never leak into a closed or subsequent session.
- **Safety Hardening**:
  - Also clamp/chunk any direct `LiSendUtf8TextEvent` / `MoonBridge.sendUtf8Text` call (including Android `simplejni.c` defensive clamp `<= 32` bytes on UTF-8 boundary) so a heap buffer overflow on `NV_UNICODE_PACKET.text[32]` is structurally impossible.
- **Privacy**: NEVER log text content anywhere (log only byte/chunk/line counts if debugging).

---

## 3. Unified UI & Interaction Design (iOS & Android)

### 3.1 Keyboard Input Mode Toggle (Persisted, Default = Compose Mode)
- Two modes:
  - **`Compose` (草稿模式 — Default on fresh install!)**: Shows the Compose Bar docked directly above `KeyboardShortcutBar`.
  - **`Direct` (直输模式)**: Hides the Compose Bar and routes keyboard input directly to the remote host (ideal for vim, shell `Tab`, `Ctrl+C`, arrows, game hotkeys).
- Persisted across sessions (`SLKeyboardComposeModeEnabled` in `NSUserDefaults`, `keyboard_compose_mode` in `SharedPreferences`; default `true`).
- Mode toggle button placed prominently on the leading/pinned edge of `KeyboardShortcutBar` (clear icon/pill switching between `草稿` / `直输` — EN: `Compose` / `Direct`).
- Switching modes transfers focus directly between the Compose editor and the hidden direct-input proxy **without dismissing or bouncing the soft keyboard**.

### 3.2 Compose Bar Layout & Behavior
- **Placement**:
  - **iOS**: Overlay view owned by `StreamFrameViewController` pinned directly above the keyboard frame (including `inputAccessoryView` height) via existing **`SLKeyboardFrameTracker`** (strictly NO `UIView.keyboardLayoutGuide`!). `composeTextView.inputAccessoryView = _keyboardToolbar` so `KeyboardShortcutBar` remains docked directly below the Compose Bar and above the system keyboard.
  - **Android**: Stacked directly above `KeyboardShortcutBar` inside the bottom IME-anchored container in `Game.java` (driven by existing `currentImeHeight`).
- **Controls**:
  - Native `UITextView` (iOS) / `EditText` (Android): dark translucent frosted surface matching `KeyboardShortcutBar`, auto-growing smoothly from **1 to 4 lines**, scrolling internally beyond 4 lines; localized placeholder (`"输入或语音听写…"` / `"Type or dictate…"`).
  - Compact clear `×` button visible only when draft is non-empty.
  - Two compact trailing action buttons (disabled when draft is empty):
    - **「发送」 / `Send`**: sends draft via chunked sender (without trailing Return) and clears draft.
    - **「发送↵」 / `Send ↵`** (accent primary style): sends draft + trailing `Return (0x0D)` and clears draft.
  - Unsent draft text is preserved in memory when hiding/reopening the keyboard or during PR #40 background grace/auto-resume (cleared on send, explicit clear `×`, or stream exit).
  - Optional convenience: hardware keyboard `Cmd+Return` (iOS) / `Ctrl+Return` (Android) inside Compose Bar triggers **Send ↵**.

### 3.3 Direct-Mode Voice Dictation Fix
- **iOS (`StreamView.m`)**:
  - In `onKeyboardPressed:` / `UITextFieldDelegate`:
    - When `textField.markedTextRange != nil` OR `[textField.textInputMode.primaryLanguage isEqualToString:@"dictation"]`: do **NOT** reset `textField.text = @"0"` or mutate `selectedTextRange`!
    - Track committed prefix / wait until `markedTextRange == nil` (or dictation finishes / resigns dictation input mode), then compute the newly committed delta past the `"0"` sentinel and dispatch via `SLTextInputSender` (ASCII single keys still use low-level VK events for single-key shortcuts; multi-char / non-ASCII / dictation strings use `SLTextInputSender` safely!).
    - Only reset back to `"0"` when NOT in marked-text composition and NOT in active dictation!
- **Android (`ImeProxyView.java`)**:
  - Remove `InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD`; use `InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_MULTI_LINE` (keep `IME_FLAG_NO_EXTRACT_UI | IME_FLAG_NO_FULLSCREEN`).
  - Switch to `BaseInputConnection(this, true)` backed by a real `Editable` buffer (`Editable.Factory.getInstance().newEditable("")`) so `setComposingText`, `finishComposingText`, `commitText`, `deleteSurroundingText`, and streaming voice dictation work natively across Gboard, WeChat IME, Doubao, iFlytek, and Sogou.
  - Route committed text deltas safely through `Utf8TextSender` (28-byte UTF-8 chunks) and backspace events cleanly without dropping characters or echoing composing intermediate text!

---

## 4. Platform Constraints & Verification Plan

1. **iOS (`clients/ios/`)**:
   - Preserve `IPHONEOS_DEPLOYMENT_TARGET = 15.0`, tvOS (`#if !TARGET_OS_TV`) builds, `Limelight.xcdatamodeld` untouched, zero `UIView.keyboardLayoutGuide`.
   - Unit tests (`clients/ios/Tests/TextInputComposeCheck.m` + `BuildScripts/check-text-input-compose.sh`): UTF-8 28-byte boundary chunking (ASCII, 3-byte CJK, 4-byte emoji, mixed), multi-line `Shift+Return` + `Send ↵` trailing `Return`, pacing & cancellation, direct-mode dictation/markedText delta tracking never resetting sentinel mid-dictation, mode persistence defaulting to Compose.
   - Verify `Moonlight` (iOS 15.0 Simulator) & `Moonlight TV` (tvOS Simulator) `xcodebuild` pass with zero new warnings.
2. **Android (`clients/android/`)**:
   - Maintain API 21+ compatibility; defensive `<= 32` byte UTF-8 guard in `simplejni.c` / `NvConnection`.
   - JVM unit tests (`clients/android/app/src/test/java/com/limelight/ComposeVoiceInputTest.java`): UTF-8 28-byte boundary chunking (ASCII, 3-byte CJK, 4-byte emoji surrogate pairs), multi-line `Shift+Return` + `Send ↵` trailing `Return`, cancellation, `ImeProxyView` composing/commit/backspace/dictation behavior (non-password `inputType`), mode persistence defaulting to Compose.
   - Verify `ANDROID_HOME=~/Library/Android/sdk ./gradlew testNonRootDebugUnitTest assembleNonRootDebug` passes 100%.
