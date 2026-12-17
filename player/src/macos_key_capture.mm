/**
 * @file player/src/macos_key_capture.mm
 * @brief Native macOS CGEventTap implementation for intercepting system shortcuts and CapsLock.
 */
#include "macos_key_capture.h"

#if defined(__APPLE__)

  #include <cstdio>
  #include <utility>

namespace sidelantern::player {

  MacosKeyCapture::~MacosKeyCapture() {
    stop();
  }

  bool MacosKeyCapture::start(EventPushFn push_fn) {
    stop();

    push_fn_ = std::move(push_fn);
    active_.store(false, std::memory_order_release);
    stopping_.store(false, std::memory_order_release);
    available_.store(false, std::memory_order_release);
    active_generation_.fetch_add(1, std::memory_order_acq_rel);
    intercepted_scancodes_.clear();

    {
      std::lock_guard<std::mutex> lock(lifecycle_mutex_);
      thread_ready_ = false;
      run_loop_ = nullptr;
    }

    tap_thread_ = std::thread(&MacosKeyCapture::run_loop_thread, this);

    std::unique_lock<std::mutex> lock(lifecycle_mutex_);
    ready_cv_.wait(lock, [this]() {
      return thread_ready_;
    });

    const bool ok = available_.load(std::memory_order_acquire);
    lock.unlock();
    if (!ok && tap_thread_.joinable()) {
      tap_thread_.join();
    }
    return ok;
  }

  void MacosKeyCapture::stop() {
    active_.store(false, std::memory_order_release);
    stopping_.store(true, std::memory_order_release);
    intercepted_scancodes_.clear();

    {
      std::lock_guard<std::mutex> lock(lifecycle_mutex_);
      if (run_loop_ != nullptr) {
        CFRunLoopRef rl = run_loop_;
        // Queue the stop onto the run loop itself so stopping is race-free even if
        // `stop()` is invoked just before `CFRunLoopRun()` begins waiting.
        CFRunLoopPerformBlock(rl, kCFRunLoopCommonModes, ^{
          CFRunLoopStop(rl);
        });
        CFRunLoopStop(rl);
        CFRunLoopWakeUp(rl);
      }
    }

    if (tap_thread_.joinable()) {
      tap_thread_.join();
    }

    available_.store(false, std::memory_order_release);
    push_fn_ = nullptr;
  }

  void MacosKeyCapture::set_active(bool active) {
    const bool prev = active_.exchange(active, std::memory_order_acq_rel);
    if (prev != active) {
      active_generation_.fetch_add(1, std::memory_order_release);
      if (!active) {
        intercepted_scancodes_.clear();
      }
    }
  }

  void MacosKeyCapture::clear_intercepted_keys() {
    intercepted_scancodes_.clear();
    active_generation_.fetch_add(1, std::memory_order_release);
  }

  bool MacosKeyCapture::is_available() const {
    return available_.load(std::memory_order_acquire);
  }

  void MacosKeyCapture::run_loop_thread() {
    const CGEventMask mask =
      CGEventMaskBit(kCGEventKeyDown) |
      CGEventMaskBit(kCGEventKeyUp) |
      CGEventMaskBit(kCGEventFlagsChanged);

    CFMachPortRef tap = CGEventTapCreate(
      kCGSessionEventTap,
      kCGHeadInsertEventTap,
      kCGEventTapOptionDefault,
      mask,
      &MacosKeyCapture::tap_callback,
      this
    );
    if (tap == nullptr) {
      std::fprintf(
        stderr,
        "[player] macOS CGEventTap unavailable (grant Accessibility permission in System Settings -> Privacy & Security -> Accessibility to capture system shortcuts)\n"
      );
      std::fflush(stderr);
      {
        std::lock_guard<std::mutex> lock(lifecycle_mutex_);
        thread_ready_ = true;
      }
      ready_cv_.notify_one();
      return;
    }

    CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0);
    if (source == nullptr) {
      CFMachPortInvalidate(tap);
      CFRelease(tap);
      {
        std::lock_guard<std::mutex> lock(lifecycle_mutex_);
        thread_ready_ = true;
      }
      ready_cv_.notify_one();
      return;
    }

    CFRunLoopRef rl = CFRunLoopGetCurrent();
    CFRetain(rl);
    event_tap_ = tap;
    last_seen_generation_ = active_generation_.load(std::memory_order_acquire);
    capslock_tracker_.reset();

    CFRunLoopAddSource(rl, source, kCFRunLoopCommonModes);
    CGEventTapEnable(tap, true);

    {
      std::lock_guard<std::mutex> lock(lifecycle_mutex_);
      run_loop_ = rl;
      available_.store(true, std::memory_order_release);
      thread_ready_ = true;
    }
    ready_cv_.notify_one();

    if (!stopping_.load(std::memory_order_acquire)) {
      CFRunLoopRun();
    }

    CGEventTapEnable(tap, false);
    CFRunLoopRemoveSource(rl, source, kCFRunLoopCommonModes);
    CFMachPortInvalidate(tap);
    CFRelease(source);
    CFRelease(tap);
    event_tap_ = nullptr;

    {
      std::lock_guard<std::mutex> lock(lifecycle_mutex_);
      run_loop_ = nullptr;
    }
    CFRelease(rl);
  }

  CGEventRef MacosKeyCapture::tap_callback(
    CGEventTapProxy /*proxy*/,
    CGEventType type,
    CGEventRef event,
    void *user_info
  ) {
    auto *self = static_cast<MacosKeyCapture *>(user_info);
    if (self == nullptr || self->stopping_.load(std::memory_order_acquire)) {
      return event;
    }

    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
      if (self->event_tap_ != nullptr && !self->stopping_.load(std::memory_order_acquire)) {
        CGEventTapEnable(self->event_tap_, true);
      }
      return event;
    }

    if (!self->active_.load(std::memory_order_acquire)) {
      return event;
    }

    const uint64_t gen = self->active_generation_.load(std::memory_order_acquire);
    if (gen != self->last_seen_generation_) {
      self->last_seen_generation_ = gen;
      self->capslock_tracker_.reset();
      self->intercepted_scancodes_.clear();
    }

    const bool is_key_down = (type == kCGEventKeyDown);
    const bool is_key_up = (type == kCGEventKeyUp);
    const bool is_flags_changed = (type == kCGEventFlagsChanged);
    if (!is_key_down && !is_key_up && !is_flags_changed) {
      return event;
    }

    const auto keycode = static_cast<uint16_t>(CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode));
    const SDL_Scancode scancode = macos_keycode_to_sdl_scancode(keycode);
    if (scancode == SDL_SCANCODE_UNKNOWN) {
      return event;
    }

    const uint64_t cg_flags = static_cast<uint64_t>(CGEventGetFlags(event));
    const uint16_t sdl_mod = macos_flags_to_sdl_mod(cg_flags);

    if (scancode == SDL_SCANCODE_CAPSLOCK) {
      const bool hid_down = CGEventSourceKeyState(
        kCGEventSourceStateHIDSystemState,
        static_cast<CGKeyCode>(keycode)
      );
      if (self->capslock_tracker_.on_event(is_key_down, is_key_up, is_flags_changed, hid_down, cg_flags)) {
        if (self->push_fn_) {
          self->push_fn_({SDL_SCANCODE_CAPSLOCK, CapturedKeyAction::CapsLockTap, sdl_mod});
        }
      }
      return nullptr;
    }

    if (is_key_up) {
      if (self->intercepted_scancodes_.take(scancode)) {
        if (self->push_fn_) {
          self->push_fn_({scancode, CapturedKeyAction::Up, sdl_mod});
        }
        return nullptr;
      }
      return event;
    }

    if (is_key_down) {
      if (!should_macos_tap_intercept_key(scancode, sdl_mod, false)) {
        return event;
      }
      self->intercepted_scancodes_.mark(scancode);
      const bool is_autorepeat = CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat) != 0;
      if (!is_autorepeat && self->push_fn_) {
        self->push_fn_({scancode, CapturedKeyAction::Down, sdl_mod});
      }
      return nullptr;
    }

    // Other FlagsChanged events (Shift/Ctrl/Alt/Cmd) pass through so SDL keeps accurate modifier state.
    return event;
  }

}  // namespace sidelantern::player

#endif  // defined(__APPLE__)
