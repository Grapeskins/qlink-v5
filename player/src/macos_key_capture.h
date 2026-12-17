/**
 * @file player/src/macos_key_capture.h
 * @brief Native macOS CGEventTap backend for intercepting system shortcuts and CapsLock.
 */
#pragma once

#if defined(__APPLE__)

  #include "macos_key_capture_logic.h"

  #include <atomic>
  #include <condition_variable>
  #include <CoreFoundation/CoreFoundation.h>
  #include <CoreGraphics/CoreGraphics.h>
  #include <functional>
  #include <mutex>
  #include <thread>

namespace sidelantern::player {

  /**
   * @brief Dedicated-thread macOS `CGEventTap` capturing system shortcuts and CapsLock.
   *
   * Runs its own `CFRunLoop` on a background thread so SDL main-thread rendering never
   * stalls the macOS event tap callback past the OS timeout. Intercepted events are
   * swallowed from macOS and forwarded via a caller-supplied thread-safe push callback.
   */
  class MacosKeyCapture {
  public:
    /// Callback invoked on the tap thread to enqueue an intercepted key event for the main loop.
    using EventPushFn = std::function<void(const CapturedKeyEvent &)>;

    /**
     * @brief Construct an inactive `MacosKeyCapture` instance.
     */
    MacosKeyCapture() = default;

    /**
     * @brief Stop the tap thread and release all CoreFoundation / CoreGraphics resources.
     */
    ~MacosKeyCapture();

    MacosKeyCapture(const MacosKeyCapture &) = delete;
    MacosKeyCapture &operator=(const MacosKeyCapture &) = delete;

    /**
     * @brief Start the background `CFRunLoop` thread and install the session `CGEventTap`.
     *
     * If macOS Accessibility permission has not been granted, logs a single diagnostic
     * message to stderr and returns `false` without crashing or busy-looping.
     *
     * @param push_fn Thread-safe callback used to deliver intercepted events to SDL.
     * @return `true` if the `CGEventTap` was installed successfully, `false` otherwise.
     */
    bool start(EventPushFn push_fn);

    /**
     * @brief Stop the background `CFRunLoop` thread and tear down the `CGEventTap`.
     */
    void stop();

    /**
     * @brief Enable or disable active event interception without restarting the tap thread.
     *
     * When inactive, the callback immediately returns events untouched with zero lock contention.
     *
     * @param active `true` to intercept system shortcuts and CapsLock, `false` to pass everything through.
     */
    void set_active(bool active);

    /**
     * @brief Clear all tracked tap-intercepted keys (e.g. after releasing held remote keys).
     */
    void clear_intercepted_keys();

    /**
     * @brief Check whether the `CGEventTap` is currently installed and running.
     *
     * @return `true` if the tap started successfully and has not been stopped.
     */
    bool is_available() const;

  private:
    /**
     * @brief Background thread entry point owning the `CFMachPort`, `CFRunLoopSource`, and `CFRunLoop`.
     */
    void run_loop_thread();

    /**
     * @brief CoreGraphics `CGEventTap` C callback trampoline.
     *
     * @param proxy Event tap proxy.
     * @param type CoreGraphics event type.
     * @param event Raw CoreGraphics event reference.
     * @param user_info Pointer to owning `MacosKeyCapture` instance.
     * @return `nullptr` to swallow the event, or `event` to pass it through to macOS.
     */
    static CGEventRef tap_callback(
      CGEventTapProxy proxy,
      CGEventType type,
      CGEventRef event,
      void *user_info
    );

    EventPushFn push_fn_;  ///< Main-loop delivery callback (immutable while tap thread runs).
    std::atomic<bool> active_ {false};  ///< Fast-path flag gating interception inside `tap_callback`.
    std::atomic<bool> stopping_ {false};  ///< Signals the background run loop to terminate.
    std::atomic<bool> available_ {false};  ///< `true` once `CGEventTapCreate` succeeded.
    std::atomic<uint64_t> active_generation_ {0};  ///< Bumped on activation transitions to reset tap-thread state.
    std::atomic<bool> pending_alpha_shift_baseline_ {false};  ///< HID AlphaShift state captured on activation/reset.
    uint64_t last_seen_generation_ = 0;  ///< Tap-thread copy of `active_generation_`.

    TapInterceptedScancodeSet intercepted_scancodes_;  ///< Tracks intercepted `KeyDown` scancodes for clean `KeyUp`.
    MacosCapsLockTracker capslock_tracker_;  ///< Tap-thread CapsLock edge tracker.

    std::mutex lifecycle_mutex_;  ///< Coordinates `run_loop_` startup and teardown.
    std::condition_variable ready_cv_;  ///< Notifies `start()` once tap installation completes or fails.
    bool thread_ready_ = false;  ///< Set by `run_loop_thread()` once initialization finishes.
    CFRunLoopRef run_loop_ = nullptr;  ///< Retained reference to the tap thread's `CFRunLoop`.
    CFMachPortRef event_tap_ = nullptr;  ///< Tap-thread-owned `CGEventTap` mach port.
    std::thread tap_thread_;  ///< Dedicated background `CFRunLoop` thread.
  };

}  // namespace sidelantern::player

#endif  // defined(__APPLE__)
