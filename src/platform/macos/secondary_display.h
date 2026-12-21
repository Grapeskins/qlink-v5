/**
 * @file src/platform/macos/secondary_display.h
 * @brief Declarations for macOS secondary display mode (virtual mirror master + backlight dimming).
 */
#pragma once

// standard includes
#include <cstdint>
#include <filesystem>
#ifdef SUNSHINE_TESTS
  #include <functional>
  #include <optional>
  #include <utility>
  #include <vector>
#endif

// local includes
#include "src/platform/macos/secondary_display_helpers.h"

namespace platf::macos::secondary_display {
  /**
   * @brief Report whether a macOS secondary mirror-and-dim session is currently active.
   *
   * @return True while SideLantern holds an active secondary display mirror session.
   */
  [[nodiscard]] bool is_active();

  /**
   * @brief Query whether `DisplayServices.framework` brightness control is available at runtime.
   *
   * @return True when both `DisplayServicesGetBrightness` and `DisplayServicesSetBrightness` resolved.
   */
  [[nodiscard]] bool is_brightness_control_available();

  /**
   * @brief Read the current hardware backlight brightness for a CoreGraphics display, if supported.
   *
   * @param display_id CoreGraphics display identifier to query.
   * @return Brightness in `[0.0f, 1.0f]`, or `std::nullopt` for unsupported displays (e.g. external HDMI/DP).
   */
  [[nodiscard]] std::optional<float> get_display_brightness(std::uint32_t display_id);

  /**
   * @brief Mirror all online physical displays onto `virtual_id` and dim dimmable panels to zero.
   *
   * Ensures displays are awake, holds an `IOPMAssertion` preventing idle display sleep for the
   * lifetime of the session, atomically writes `macos_display_recovery.json` before mutating
   * display state, configures `virtual_id` as the mirror master, dims displays that expose
   * `DisplayServices` brightness, and registers an `IORegisterForSystemPower` notification port
   * on a dedicated serial GCD queue to restore brightness synchronously before system sleep.
   *
   * @param virtual_id Active `CGDirectDisplayID` of the SideLantern virtual display.
   * @return True on success (including headless Macs with no physical displays), false on failure.
   */
  [[nodiscard]] bool activate_secondary_mirror_and_dim(std::uint32_t virtual_id);

  /**
   * @brief Re-verify mirroring and re-apply zero brightness if macOS raised it during a mode change.
   *
   * Safe no-op when no secondary display session is active.
   */
  void reapply_dim_if_active();

  /**
   * @brief Restore physical display brightness, undo mirroring, release assertions, and finalize recovery state.
   *
   * Removes `macos_display_recovery.json` only when all affected online displays were restored cleanly;
   * retains or rewrites remaining unrestored entries if brightness or mirror restoration fails.
   * Idempotent, thread-safe, and `noexcept` so it can be called safely from destructors and shutdown paths.
   */
  void deactivate_and_restore() noexcept;

  /**
   * @brief Recover brightness and mirror topology left behind by a previous unclean exit.
   *
   * Should be called during macOS platform initialization. Restores brightness only when the saved
   * value was `>= DIM_RESTORE_THRESHOLD` and the display is still dimmed below that threshold,
   * unmirrors displays still bound to a missing/session virtual display, and deletes the recovery file
   * only if restoration succeeded for all affected online displays.
   */
  void recover_stale_secondary_display();

#ifdef SUNSHINE_TESTS
  /** @brief Optional hardware operation overrides used by unit tests to exercise failure and power paths. */
  struct test_ops_t {
    std::function<std::vector<std::uint32_t>()> online_display_ids;  ///< Override for `CGGetOnlineDisplayList`.
    std::function<std::optional<float>(std::uint32_t)> read_brightness;  ///< Override for `DisplayServicesGetBrightness`.
    std::function<bool(std::uint32_t, float)> write_brightness;  ///< Override for `DisplayServicesSetBrightness`.
    std::function<std::uint32_t(std::uint32_t)> get_mirror_of;  ///< Override for `CGDisplayMirrorsDisplay`.
    std::function<bool(const std::vector<std::pair<std::uint32_t, std::uint32_t>> &)> apply_mirror_config;  ///< Override for CoreGraphics mirror reconfiguration.
    std::function<void(std::intptr_t)> allow_power_change;  ///< Override observing `IOAllowPowerChange` acknowledgements.
  };

  /**
   * @brief Override the recovery file path used during unit tests.
   *
   * @param path Custom file path, or empty to restore the default `platf::appdata()` location.
   */
  void test_set_recovery_file_path(const std::filesystem::path &path);

  /**
   * @brief Install or clear hardware operation overrides for unit tests.
   *
   * @param ops Optional callback overrides; pass `std::nullopt` to restore real hardware operations.
   */
  void test_set_ops(std::optional<test_ops_t> ops);

  /**
   * @brief Seed an in-memory active secondary session without touching real displays, for teardown/power tests.
   *
   * @param recovery Simulated recovery state for the active session.
   * @param recovery_path Path to the persisted recovery file associated with the session.
   */
  void test_seed_active_session(const recovery_state_t &recovery, const std::filesystem::path &recovery_path);

  /**
   * @brief Register and immediately tear down a real `IORegisterForSystemPower` GCD monitor.
   *
   * @return True when IOKit registration, dispatch queue attachment, drain, and deregistration succeeded.
   */
  [[nodiscard]] bool test_exercise_power_monitor_registration();

  /**
   * @brief Dispatch a synthetic IOKit system-power message through the real power callback on a serial GCD queue.
   *
   * @param message_type IOKit power message (`kIOMessageCanSystemSleep` or `kIOMessageSystemWillSleep`).
   * @param notification_id Synthetic notification ID passed to `IOAllowPowerChange`.
   */
  void test_dispatch_power_message(std::uint32_t message_type, std::intptr_t notification_id);
#endif
}  // namespace platf::macos::secondary_display
