/**
 * @file src/platform/macos/lock_screen.h
 * @brief Declarations for macOS lock-screen detection and display wake before stream capture.
 */
#pragma once

// standard includes
#include <functional>
#include <optional>
#include <string>

namespace platf::macos::lock_screen {
  /** @brief Default maximum wait duration in milliseconds for the display to wake from sleep. */
  inline constexpr int DEFAULT_WAKE_WAIT_TIMEOUT_MS = 1500;

  /** @brief Default polling interval in milliseconds while waiting for the display to wake. */
  inline constexpr int DEFAULT_WAKE_POLL_INTERVAL_MS = 50;

  /** @brief Options and test hooks controlling display wake-and-wait behavior. */
  struct wake_options_t {
    int timeout_ms {DEFAULT_WAKE_WAIT_TIMEOUT_MS};  ///< Maximum wait for display wake in milliseconds.
    int poll_interval_ms {DEFAULT_WAKE_POLL_INTERVAL_MS};  ///< Poll interval in milliseconds while sleeping.
    std::function<void()> wake_display_fn;  ///< Optional override for triggering display wake in unit tests.
    std::function<bool()> is_display_asleep_fn;  ///< Optional override for querying display sleep state in tests.
  };

  /**
   * @brief Check whether the current macOS console session is locked.
   *
   * Uses `CGSessionCopyCurrentDictionary()` and reads `CGSSessionScreenIsLocked`.
   *
   * @return True when the macOS lock screen is active.
   */
  [[nodiscard]] bool is_screen_locked();

  /**
   * @brief Check whether the main macOS display is currently asleep.
   *
   * Uses `CGDisplayIsAsleep(CGMainDisplayID())`.
   *
   * @return True when the main display is asleep.
   */
  [[nodiscard]] bool is_display_asleep();

  /**
   * @brief Return the CoreGraphics display ID of the current main display as a string when it is online.
   *
   * Uses `CGMainDisplayID()` and `CGDisplayIsOnline()`.
   *
   * @return Decimal display ID string when the main display is online, or an empty string otherwise.
   */
  [[nodiscard]] std::string main_online_display_name();

  /**
   * @brief Wake the macOS display using an IOKit user activity assertion.
   *
   * Calls `IOPMAssertionDeclareUserActivity` with `kIOPMUserActiveLocal`.
   */
  void wake_display();

  /**
   * @brief Wake the macOS display and wait briefly until it is no longer asleep.
   *
   * Returns immediately when the display is already awake so stream launch incurs no extra latency.
   * When the display was asleep, waits up to `options.timeout_ms` so ScreenCaptureKit can find the
   * active display (including the lock screen) on cold stream launch.
   *
   * @param options Optional timeout, polling interval, and unit-test hooks.
   * @return True if the display is awake before the timeout expires.
   */
  bool wake_display_and_wait(const wake_options_t &options = {});

#ifdef SUNSHINE_TESTS
  namespace test_support {
    /**
     * @brief Install test options used by nvhttp display wake during unit tests.
     *
     * @param options Options override, or `std::nullopt` to restore production defaults.
     */
    void set_default_wake_options(std::optional<wake_options_t> options);

    /**
     * @brief Return the active wake options for nvhttp display wake.
     *
     * @return Configured test override or production default options.
     */
    [[nodiscard]] wake_options_t active_wake_options();
  }  // namespace test_support
#endif
}  // namespace platf::macos::lock_screen
