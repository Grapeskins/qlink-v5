/**
 * @file src/platform/macos/virtual_display.h
 * @brief Declarations for macOS CGVirtualDisplay management.
 */
#pragma once

// standard includes
#include <cstdint>
#include <optional>
#include <string_view>
#include <vector>

namespace platf::macos::virtual_display {
  /** @brief Stable SideLantern device identifier assigned to the macOS virtual display. */
  inline constexpr std::string_view VIRTUAL_DISPLAY_ID = "macos-virtual-sidelantern";

  /** @brief Display resolution and refresh rate mode for the virtual display. */
  struct mode_t {
    unsigned int width {0};  ///< Pixel width of the virtual display mode.
    unsigned int height {0};  ///< Pixel height of the virtual display mode.
    unsigned int refresh_rate {60};  ///< Refresh rate in Hz.

    /** @brief Compare two modes by dimensions and refresh rate. */
    bool operator==(const mode_t &) const = default;
  };

  /** @brief Current availability, attachment state, and supported modes of the macOS virtual display. */
  struct status_t {
    bool available {false};  ///< Whether CoreGraphics CGVirtualDisplay classes are available at runtime.
    bool enabled {false};  ///< Whether SideLantern currently owns an active virtual display.
    std::uint32_t display_id {0};  ///< Active CoreGraphics display ID, or zero when disabled.
    std::optional<mode_t> current_mode;  ///< Active display mode, if enabled.
    std::vector<mode_t> modes;  ///< Supported resolution and refresh-rate presets.
  };

  /** @brief Default virtual display mode used when no preference is stored. */
  inline constexpr mode_t DEFAULT_MODE {1920, 1080, 60};

  /**
   * @brief Report whether `CGVirtualDisplay` is available in the current macOS runtime.
   * @return True when all required private CoreGraphics classes are present.
   */
  [[nodiscard]] bool is_available();

  /**
   * @brief List preset modes supported by the SideLantern virtual display.
   * @return Ordered list of preset display modes.
   */
  [[nodiscard]] const std::vector<mode_t> &supported_modes();

  /**
   * @brief Sanitize client-requested stream geometry into a valid `CGVirtualDisplay` mode.
   *
   * Dimensions exceeding `CGVirtualDisplay`'s `3840x2160` ceiling are proportionally scaled down
   * to fit while preserving aspect ratio. Odd dimensions are rounded down to even pixels. Refresh
   * rates outside the supported range are clamped (or defaulted to `DEFAULT_MODE.refresh_rate`
   * when non-positive). Returns `std::nullopt` when width or height is non-positive or falls
   * below minimum bounds after scaling.
   *
   * @param width Client-requested stream width in pixels.
   * @param height Client-requested stream height in pixels.
   * @param refresh_rate Client-requested stream frame rate in Hz.
   * @return Sanitized virtual display mode, or `std::nullopt` when dimensions are invalid.
   */
  [[nodiscard]] std::optional<mode_t> sanitize_requested_mode(int width, int height, int refresh_rate);

  /**
   * @brief Resolve the target virtual display mode for a macOS `extend` stream.
   *
   * Prefers the sanitized client-requested geometry, falling back to a valid saved preference
   * and finally `DEFAULT_MODE`.
   *
   * @param width Client-requested stream width in pixels.
   * @param height Client-requested stream height in pixels.
   * @param refresh_rate Client-requested stream frame rate in Hz.
   * @param preferred_mode Optional saved preference mode to use when client geometry is invalid.
   * @return Valid virtual display mode to apply.
   */
  [[nodiscard]] mode_t resolve_extend_mode(int width, int height, int refresh_rate, std::optional<mode_t> preferred_mode = std::nullopt);

  /**
   * @brief Build the ordered mode list applied to `CGVirtualDisplaySettings` for a primary mode.
   *
   * Places `primary_mode` first and appends all remaining unique presets from `supported_modes()`.
   *
   * @param primary_mode Mode that must be placed first in the settings mode list.
   * @return Deduplicated mode list starting with `primary_mode`.
   */
  [[nodiscard]] std::vector<mode_t> ordered_modes_for_primary(const mode_t &primary_mode);

  /**
   * @brief Read the current virtual display status and supported modes.
   * @return Snapshot of availability, attachment state, active ID, and modes.
   */
  [[nodiscard]] status_t status();

  /**
   * @brief Return the active CoreGraphics display ID owned by SideLantern, if any.
   * @return Active `CGDirectDisplayID`, or `std::nullopt` when disabled.
   */
  [[nodiscard]] std::optional<std::uint32_t> active_display_id();

  /**
   * @brief Create or update the SideLantern virtual display with the requested mode.
   * @param requested_mode Optional width, height, and refresh rate; defaults to 1920x1080@60Hz.
   * @return True if the virtual display is active with valid settings.
   */
  [[nodiscard]] bool enable(std::optional<mode_t> requested_mode = std::nullopt);

  /**
   * @brief Update the resolution and refresh rate of an already-active virtual display without creating one.
   * @param requested_mode Valid target mode to apply.
   * @return True if an active virtual display was updated, false if disabled, invalid, or the update failed.
   */
  [[nodiscard]] bool update_mode(mode_t requested_mode);

  /**
   * @brief Destroy the SideLantern-owned virtual display if currently active.
   * @return True after the virtual display has been released.
   */
  bool disable();
}  // namespace platf::macos::virtual_display
