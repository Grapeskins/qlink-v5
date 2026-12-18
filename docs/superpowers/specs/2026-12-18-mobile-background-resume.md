# SideLantern Mobile Two-Tier Background Continuity & Auto-Resume (iOS / Android)

- **Date**: 2026-12-18
- **Status**: Implementing (Item #81)
- **Scope**: iOS / iPadOS Client (`clients/ios/`), Android Client (`clients/android/`). Host engine (`src/`) requires zero changes.

---

## 1. Problem & Target UX

Previously, both mobile clients inherited upstream Moonlight's immediate teardown on backgrounding:
- **iOS**: `StreamFrameViewController.applicationDidEnterBackground:` immediately called `returnToMainFrame`.
- **Android**: `Game.onStop()` immediately called `stopConnection()` + `finish()`.

Switching out briefly to copy text from WeChat/Safari or reply to a message immediately kicked the user back to the device list, and re-entering started a fresh session whose connect-time clipboard baseline priming ignored the text copied while away.

### Target Two-Tier Experience
1. **Tier 1 — Short Background Grace (≤ 20 s): Instant Return, Zero Reload**
   - Keep `MoonBridge` network session alive (control/ENet heartbeat prevents Host 10 s `ping_timeout` and avoids virtual display flicker).
   - Pause **only local media sinks** (video decoder/layer + audio playback + input + clipboard polling), so zero GPU decode / zero VideoToolbox `-12903` black screens / zero `MediaCodec` `Surface`-destroyed crashes / zero background audio leaks or audio-focus theft.
   - Defer `TailscaleManager` / `SLEasyTierManager` background suspend during the active grace window so overlay sockets stay intact.
   - Returning within ≤ 20 s immediately restores local video/audio and requests an IDR keyframe (`LiRequestIdrFrame()` / `DR_NEED_IDR`) → live video resumes in ~30–100 ms with **zero reload spinner and zero RTSP reconnect**.
2. **Tier 2 — Extended Background (> 20 s up to 5 min TTL): Clean Teardown + In-Place Auto-Resume**
   - When the 20 s grace timer expires (or iOS triggers `beginBackgroundTask` `expirationHandler` early under memory pressure):
     - Cleanly tear down `MoonBridge` (zero background traffic/battery drain) and release overlay suspend deferral so `tsnet` / `EasyTier` suspend normally.
     - **Stay on the stream screen** (`StreamFrameViewController` / `Game`), entering `BACKGROUND_SUSPENDED` and recording `suspendedAt` (NEVER pop/finish to the device list yet).
   - Returning within **≤ 5 min** (`AUTO_RESUME_TTL_SEC = 300`):
     - Display a lightweight **"Reconnecting… / 正在恢复连接…"** overlay with an explicit **"Exit Stream / 退出串流"** cancel button.
     - Wait until prior `LiStopConnection()` teardown has 100% completed (strict serialization guarding `moonlight-common-c` global state) and `NetworkRouter` overlay route (if remote) is ready.
     - Automatically execute in-place `/resume` (falling back to `/launch` if the host reports no running app).
   - Returning after **> 5 min**:
     - Quietly exit back to the device list so forgotten background sessions never wake a sleeping host hours later.
3. **Seamless Cross-App Clipboard Sync**
   - **Android**: Because `Game` is not destroyed during Tier 1 or Tier 2, `ClipboardSyncManager` **preserves its pre-background `lastLocalHash`** across pause/resume AND across Tier 2 auto-resume reconnect! When the user copies text in WeChat/Browser and returns to `Game`, `onWindowFocusChanged(true)` (Tier 1) or post-reconnect focus check (Tier 2) immediately detects the hash change and pushes the new text to the Host without clobbering pre-existing clipboards on first launch.
   - **iOS**: Stays in-stream across background switches; upgrades the in-stream "Send Clipboard to Host" control to Apple's official **`UIPasteControl`** on `@available(iOS 16.0, *)` (meeting Apple's contrast & non-obscured visibility rules so tapping it delivers `pasteItemProviders:` with **zero "Allow Paste" system banner**; falls back to the existing `UIButton` on iOS 15.0).

---

## 2. Shared Serialized State Machine (Both iOS & Android)

`moonlight-common-c` (`LiStartConnection` / `LiStopConnection`) uses process-global C static state and is **strictly single-instance**. Both platforms MUST implement a testable pure state machine (`SLStreamBackgroundStateMachine` on iOS, `StreamBackgroundStateMachine` on Android) enforcing:

```text
CONNECTING ──(connected)──► ACTIVE
CONNECTING ──(background before connected)──► BACKGROUND_STOPPING ──(stop done)──► BACKGROUND_SUSPENDED
ACTIVE ──(background)──► BACKGROUND_GRACE (20s timer + iOS UIBackgroundTask)
BACKGROUND_GRACE ──(foreground before expiry & conn alive)──► ACTIVE (reattach media + request IDR)
BACKGROUND_GRACE ──(grace timer / iOS expiration / conn died)──► BACKGROUND_STOPPING
BACKGROUND_STOPPING ──(stop done, still in background)──► BACKGROUND_SUSPENDED (record suspendedAt)
BACKGROUND_STOPPING ──(stop done, foreground already returned)──► RESUMING (if within 5m TTL) | EXITING (> 5m)
BACKGROUND_SUSPENDED ──(foreground, elapsed <= 300s)──► RESUMING
BACKGROUND_SUSPENDED ──(foreground, elapsed > 300s)──► EXITING (pop / finish to device list)
RESUMING ──(user taps Exit)──► EXITING
RESUMING ──(connected)──► ACTIVE
RESUMING ──(background again)──► BACKGROUND_STOPPING
RESUMING ──(fatal reconnect error)──► ERROR_OVERLAY (Retry / Exit Stream buttons, never silent hang)
ANY ──(user explicit Exit)──► EXITING
```

### Hard Invariants
1. **Never start a new connection while `BACKGROUND_STOPPING` is in progress**: if the user returns to foreground while `LiStopConnection` is still joining C threads, mark `pendingForegroundResume = true` and start `RESUMING` only AFTER `onStopComplete()` fires!
2. **Suppress unexpected-disconnect error popups during `BACKGROUND_GRACE` / `BACKGROUND_STOPPING` / `BACKGROUND_SUSPENDED`**: if the Host disconnects (`connectionTerminated:`) while the app is in background grace, transition cleanly to `BACKGROUND_STOPPING` → `BACKGROUND_SUSPENDED` WITHOUT showing an error alert, so returning to foreground smoothly auto-resumes!
3. **Never leak `UIBackgroundTaskIdentifier`**: always end the background task idempotently on foreground return, grace expiry completion, or explicit exit.
4. **Never leave audio active in background**: immediately mute/pause local audio playback upon entering `BACKGROUND_GRACE` and resume only on returning to `ACTIVE`.
5. **Grace period & TTL constants**:
   - `GRACE_TIMEOUT_SEC = 20`
   - `AUTO_RESUME_TTL_SEC = 300` (5 minutes)

---

## 3. Platform-Specific Implementation Details

### 3.1 iOS / iPadOS (`clients/ios/`)
- **Constraints**: Preserve `IPHONEOS_DEPLOYMENT_TARGET = 15.0`, tvOS (`#if !TARGET_OS_TV`) compilation, `Limelight.xcdatamodeld` untouched, zero `UIView.keyboardLayoutGuide` usage, zero background `UIPasteboard` polling, zero clipboard text in logs.
- **Media Sink Pause/Resume**:
  - `VideoDecoderRenderer.{h,m}`: add atomic `backgroundPaused` + `needsIdrAfterResume` properties (`pauseForBackground` / `resumeFromBackground`).
    - When `backgroundPaused == YES`, `submitDecodeBuffer:` frees `data` (if `BUFFER_TYPE_PICDATA`) and returns `DR_OK` immediately without touching `AVSampleBufferDisplayLayer` or VideoToolbox.
    - When `resumeFromBackground` runs on main thread: if `displayLayer.status == AVQueuedSampleBufferRenderingStatusFailed` (or always safely flush/reinit if failed), call `[self reinitializeDisplayLayer]`, clear `backgroundPaused = NO`, set `needsIdrAfterResume = YES`, and trigger `LiRequestIdrFrame()` (plus the very next `submitDecodeBuffer:` returns `DR_NEED_IDR` if still waiting for an IDR).
  - `Connection.{h,m}`: add `pauseAudioForBackground` / `resumeAudioFromBackground` calling `SDL_PauseAudioDevice(audioDevice, 1)` / `SDL_PauseAudioDevice(audioDevice, 0)` (guarded safely when audio is disabled / host-audio mode / device ID == 0).
- **Overlay Grace Cooperation (`TailscaleManager.{h,m}`, `SLEasyTierManager.{h,m}`)**:
  - Add `BOOL streamBackgroundGraceActive` (or explicit `beginStreamBackgroundGrace` / `endStreamBackgroundGrace`).
  - When `UIApplicationDidEnterBackgroundNotification` fires while `streamBackgroundGraceActive == YES`, defer `Suspend()` / `_needsRecovery = YES`!
  - If grace expires while still in background (`endStreamBackgroundGraceWithStillInBackground:YES`), execute the deferred background suspend immediately.
  - If foreground returns during grace (`endStreamBackgroundGraceWithStillInBackground:NO`), skip unnecessary recovery tear-down so the live `MoonBridge` connection stays untouched!
- **In-Place Auto-Resume (`StreamFrameViewController.m`)**:
  - Replace immediate `[self returnToMainFrame]` in `applicationDidEnterBackground:` with the two-tier state machine (`SLStreamBackgroundStateMachine`).
  - In `BACKGROUND_GRACE`: pause video + audio + clipboard sync + release held touches/keys, start `UIBackgroundTask` + 20 s dispatch timer.
  - On `BACKGROUND_STOPPING`: stop `StreamManager` off main thread (or via existing stop completion), call `endStreamBackgroundGraceWithStillInBackground:YES`, notify state machine `onStopComplete`.
  - On `RESUMING`: show lightweight translucent resume overlay (`"正在恢复连接…"` / `"Reconnecting…"` + `"退出串流"` / `"Exit Stream"` button; on error show `"重连"` / `"Retry"` + `"退出"` / `"Exit"`), wait for `SLNetworkRouter` if remote route is recovering, then launch a fresh `StreamManager` using the saved `StreamConfiguration` (which uses `/resume` when host app is running and falls back to `/launch` when idle).
- **iOS 16+ `UIPasteControl` Zero-Prompt Clipboard Send**:
  - In the in-stream settings menu (`SettingsViewController` / `StreamSettingsContainerViewController`):
    - Under `@available(iOS 16.0, *)`, render a native `UIPasteControl` configured with `UIPasteControlConfiguration` (`.iconAndLabel` or `.labelOnly`, high-contrast background/foreground matching the menu theme, unobstructed frame, `target` conforming to `UIPasteConfigurationSupporting` with `UTTypePlainText` / `UTTypeUTF8PlainText`).
    - In `pasteItemProviders:`, load UTF-8 plain text (`loadObjectOfClass:NSString.class` or `loadDataRepresentationForTypeIdentifier:`) and pass directly to `SLClipboardSyncManager.sendTextToHost:completion:` with the same localized status feedback — **ZERO "Allow Paste" system banner**!
    - On iOS 15 (`#else` / runtime fallback), keep the existing explicit `UIButton` calling `sendCurrentPasteboardToHostWithCompletion:`.

### 3.2 Android (`clients/android/`)
- **Constraints**: Maintain API 21 (Android 5.0+) compatibility, zero dummy-Surface ROM hacks, zero clipboard text in logs, clean listener/handler/thread teardown on real exit (`isFinishing()` / `onDestroy()`).
- **Media Sink Pause/Resume**:
  - `MediaCodecDecoderRenderer.java`: add `pauseForSurfaceLoss()` and `resumeWithRenderTarget(SurfaceHolder holder)`:
    - `pauseForSurfaceLoss()`: sets `volatile boolean surfacePaused = true`, safely tears down active `MediaCodec` + choreographer callback (without tearing down `NvConnection`!). While `surfacePaused == true`, `submitDecodeUnit()` returns `MoonBridge.DR_OK` immediately without touching `MediaCodec` or any `Surface`.
    - `resumeWithRenderTarget(SurfaceHolder newHolder)`: updates `renderTarget = newHolder`, sets `needsIdrAfterSurfaceResume = true`, recreates/configures/starts `MediaCodec` using saved `(videoFormat, initialWidth, initialHeight, refreshRate)`, clears `surfacePaused = false`. On the first resumed `submitDecodeUnit()` while `needsIdrAfterSurfaceResume`, returns `MoonBridge.DR_NEED_IDR` (once, or until an IDR arrives) so Host immediately sends a keyframe!
  - `AndroidAudioRenderer.java`: add `pausePlayback()` / `resumePlayback()` pausing `AudioTrack` and dropping incoming PCM samples while paused so zero audio plays in background.
- **Two-Tier `Game.java` Lifecycle (`StreamBackgroundStateMachine`)**:
  - Do NOT call `finish()` unconditionally in `onStop()`, and do NOT call `stopConnection()` immediately in `surfaceDestroyed()` when entering Tier 1 background grace (unless `isFinishing()` or PiP / user-initiated exit!).
  - On `onStop()` (when `!isFinishing()` and `!isChangingConfigurations()` and not in PiP):
    - Enter `BACKGROUND_GRACE`: cancel touches/locked modifiers, pause `ClipboardSyncManager` (preserving `lastLocalHash`!), pause audio + `decoderRenderer.pauseForSurfaceLoss()`, schedule 20 s grace timer on main `Handler`.
  - On `onStart()` / `surfaceCreated(holder)` during `BACKGROUND_GRACE`:
    - Cancel 20 s timer, call `decoderRenderer.resumeWithRenderTarget(holder)` + `audioRenderer.resumePlayback()` + `clipboardSyncManager.resume()`, return to `ACTIVE` with **zero reload**!
  - On 20 s grace timeout (or connection death while in background):
    - Transition to `BACKGROUND_STOPPING`: run `stopConnection()` (preserving `clipboardSyncManager`'s `lastLocalHash` via a `String savedLocalClipboardHash` field on `Game`!), transition to `BACKGROUND_SUSPENDED` (record `suspendedAtMs`, do NOT call `finish()`!).
  - On `onStart()` / `surfaceCreated(holder)` while `BACKGROUND_SUSPENDED`:
    - If `now - suspendedAtMs > 300_000` (5 min): call `finish()` quietly back to `PcView`.
    - Else: show lightweight resume overlay (`"正在恢复连接…"` / `"Reconnecting…"` + `"退出串流"` / `"Exit"` button), wait for any in-flight `stopConnection()` to finish + `NetworkRouter` overlay route readiness if remote, create fresh `NvConnection` (which calls `/resume` and falls back cleanly to `/launch` if needed), and pass `savedLocalClipboardHash` into `ClipboardSyncManager.startWithPreservedBaseline(savedLocalClipboardHash)` so text copied in WeChat/Browser during backgrounding **automatically pushes to Host** as soon as the stream reconnects!
- **Clipboard Baseline Preservation (`ClipboardSyncManager.java`)**:
  - Add `getLastLocalHash()` and `startWithPreservedBaseline(@Nullable String preservedLocalHash)`:
    - When `preservedLocalHash != null` (resuming an existing stream session after background), seed `lastLocalHash = preservedLocalHash` and `localBaselinePrimed = true`!
    - Fresh new streams still pass `null`, keeping connect-time anti-clobber intact!

---

## 4. Verification Plan
1. **iOS**:
   - Pure unit tests (`clients/ios/Tests/BackgroundResumeCheck.m`) verifying ALL state transitions: Tier 1 grace return (<20s), Tier 1 expiry / early iOS expiration → `BACKGROUND_STOPPING` → `BACKGROUND_SUSPENDED`, foreground return during `BACKGROUND_STOPPING` queuing serialized resume (zero concurrent `LiStartConnection`), Tier 2 return ≤ 5 min → `RESUMING`, Tier 2 return > 5 min → `EXITING`, disconnect during background suppressing error popup, explicit user exit cancelling everything, and `Tailscale`/`EasyTier` grace deferral.
   - Verify `ClipboardSyncCheck` still passes + iOS Simulator (`IPHONEOS_DEPLOYMENT_TARGET = 15.0`) & tvOS Simulator `xcodebuild` both pass cleanly.
2. **Android**:
   - JVM unit tests (`clients/android/app/src/test/java/com/limelight/BackgroundResumeTest.java` + updated `ClipboardSyncTest.java`) verifying ALL state transitions above + `ClipboardSyncManager.startWithPreservedBaseline(...)` auto-pushing text copied while backgrounded while still skipping unchanged pre-existing text.
   - Verify `./gradlew testNonRootDebugUnitTest assembleNonRootDebug` passes 100%.
