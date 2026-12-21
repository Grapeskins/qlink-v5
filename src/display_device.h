/**
 * @file src/display_device.h
 * @brief Declarations for display device handling.
 */
#pragma once

// standard includes
#include <chrono>
#include <cstdint>
#include <filesystem>
#include <functional>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

// lib includes
#include <display_device/display_power_interface.h>
#include <display_device/types.h>

// forward declarations
namespace platf {
  class deinit_t;
}

namespace config {
  struct video_t;
}

namespace rtsp_stream {
  struct launch_session_t;
}

namespace display_device {
  /**
   * @brief Initialize the implementation and perform the initial state recovery (if needed).
   * @param persistence_filepath File location for reading/saving persistent state.
   * @param video_config User's video related configuration.
   * @returns A deinit_t instance that performs cleanup when destroyed.
   *
   * @examples
   * const config::video_t &video_config { config::video };
   * const auto init_guard { init("/my/persitence/file.state", video_config) };
   * @examples_end
   */
  [[nodiscard]] std::unique_ptr<platf::deinit_t> init(const std::filesystem::path &persistence_filepath, const config::video_t &video_config);

  /**
   * @brief Map the output name to a specific display.
   * @param output_name The user-configurable output name.
   * @returns Mapped display name or empty string if the output name could not be mapped.
   *
   * @examples
   * const auto mapped_name_config { map_output_name(config::video.output_name) };
   * const auto mapped_name_custom { map_output_name("{some-device-id}") };
   * @examples_end
   */
  [[nodiscard]] std::string map_output_name(const std::string &output_name);

  /**
   * @brief Ask the platform to wake displays before detection or capture.
   * @param display_name Platform capture selector.
   * @param timeout Maximum time to wait for platform-specific wake detection.
   * @returns True if the display was already available or the wake request succeeded.
   */
  [[nodiscard]] bool wake_display(const std::string &display_name, std::chrono::milliseconds timeout);

  /**
   * @brief Keep displays awake until the returned guard is destroyed.
   * @param reason Short human-readable reason for the power assertion.
   * @returns A guard owning the platform assertion, or nullptr if unsupported or unavailable.
   */
  [[nodiscard]] std::unique_ptr<DisplayPowerGuardInterface> keep_display_awake(const std::string &reason);

  /**
   * @brief Configure the display device based on the user configuration and the session information.
   * @note This is a convenience method for calling similar method of a different signature.
   *
   * @param video_config User's video related configuration.
   * @param session Session information.
   *
   * @examples
   * const std::shared_ptr<rtsp_stream::launch_session_t> launch_session;
   * const config::video_t &video_config { config::video };
   *
   * configure_display(video_config, *launch_session);
   * @examples_end
   */
  void configure_display(const config::video_t &video_config, const rtsp_stream::launch_session_t &session);

  /**
   * @brief Configure the display device using the provided configuration.
   *
   * In some cases configuring display can fail due to transient issues and
   * we will keep trying every 5 seconds, even if the stream has already started as there was
   * no possibility to apply settings before the stream start.
   *
   * Therefore, there is no return value as we still want to continue with the stream, so that
   * the users can do something about it once they are connected. Otherwise, we might
   * prevent users from logging in at all if we keep failing to apply configuration.
   *
   * @param config Configuration for the display.
   *
   * @examples
   * const SingleDisplayConfiguration valid_config { };
   * configure_display(valid_config);
   * @examples_end
   */
  void configure_display(const SingleDisplayConfiguration &config);

  /**
   * @brief Revert the display configuration and restore the previous state.
   *
   * In case the state could not be restored, by default it will be retried again in 5 seconds
   * (repeating indefinitely until success or until persistence is reset).
   * A recovery that still has settings saved for an unavailable display also keeps retrying
   * until that display returns and those settings are restored.
   *
   * @examples
   * revert_configuration();
   * @examples_end
   */
  void revert_configuration();

  /**
   * @brief Attempt one synchronous bounded revert when no stream capture is claimed and recovery state is pending.
   */
  void flush_pending_revert();

  /**
   * @brief Report whether a SideLantern secondary display recovery snapshot is currently active.
   * @return True when `secondary_display_recovery.json` is loaded and has not yet been verified restored.
   */
  [[nodiscard]] bool has_secondary_recovery();

  /**
   * @brief Reset persisted display state and the captured initial state.
   *
   * This is normally used to get out of the "broken" state where the algorithm wants
   * to restore the initial display state, but it is no longer possible.
   *
   * This could happen if the display is no longer available or the hardware was changed
   * and the device ids no longer match.
   *
   * The user then accepts that Sunshine is not able to restore the state and "agrees" to
   * do it manually.
   *
   * @return True if persistence was reset, false otherwise.
   * @note Whether the function succeeds or fails, any of the scheduled "retries" from
   *       other methods will be stopped to not interfere with the user actions.
   *
   * @examples
   * const auto result = reset_persistence();
   * @examples_end
   */
  [[nodiscard]] bool reset_persistence();

  /**
   * @brief Enumerate the available devices.
   * @return A list of devices.
   *
   * @examples
   * const auto devices = enumerate_devices();
   * @examples_end
   */
  [[nodiscard]] EnumeratedDeviceList enumerate_devices();

  /** @brief Display modes available to paired SideLantern clients. */
  enum class stream_mode_e {
    primary,  ///< Capture the current primary display.
    secondary,  ///< Capture the configured extended display with the primary display disabled.
    extend,  ///< Capture a separate display, activating it for the session if necessary.
  };

  /** @brief An explicit capture target selected for a SideLantern request. */
  struct stream_display_t {
    std::string device_id;  ///< Stable display ID valid for the lifetime of the request.
    std::string display_name;  ///< Current platform capture name used for encoder probing.
    std::string_view reason;  ///< Empty for a valid target, otherwise the protocol failure reason.
    bool needs_activation {false};  ///< The target is available but not yet active in Windows.
    bool is_mttvdd {false};  ///< The target was matched to the MttVDD hardware ID.
    std::optional<Resolution> current_resolution;  ///< Current desktop resolution when the target is active and reports valid dimensions.
    bool already_sole {false};  ///< True when the target is already the sole active primary display and secondary recovery can restore the original monitor.
  };

  /** @brief Find the IDs of available virtual display targets managed by SideLantern.
   * @return Stable display IDs for active and inactive virtual outputs.
   */
  [[nodiscard]] StringSet enumerate_mttvdd_targets();

  /** @brief Enumerate display devices normalized for SideLantern stream mode selection.
   * @return Display list including inactive/active SideLantern virtual outputs when supported.
   */
  [[nodiscard]] EnumeratedDeviceList enumerate_stream_devices();

  /** @brief Select a capture target from a snapshot of available displays.
   * @param mode Requested display mode.
   * @param devices Enumerated display topology.
   * @param configured_output Host-selected display ID.
   * @param virtual_targets Verified MttVDD outputs eligible for automatic selection.
   * @param has_secondary_recovery True when a SideLantern secondary display recovery snapshot is pending.
   * @return Valid display identity or the reason it could not be selected.
   */
  [[nodiscard]] stream_display_t select_stream_display(
    stream_mode_e mode,
    const EnumeratedDeviceList &devices,
    std::string_view configured_output,
    const StringSet &virtual_targets = {},
    bool has_secondary_recovery = false
  );

  /** @brief Client-requested stream geometry and HDR preference used when configuring temporary virtual displays. */
  struct stream_request_mode_t {
    int width {0};  ///< Client-requested stream width in pixels.
    int height {0};  ///< Client-requested stream height in pixels.
    int fps {0};  ///< Client-requested stream frame rate in Hz.
    std::optional<bool> enable_hdr;  ///< Optional client HDR request (`true` = HDR, `false` = SDR, `std::nullopt` = leave unchanged).
  };

  /** @brief Claim the capture source and apply any temporary display changes required by the mode.
   * @param mode Requested display mode.
   * @param target Selected display identity.
   * @param requested_mode Optional client-requested stream geometry for sizing an `extend` virtual display.
   * @return Lifetime guard, or null when the layout could not be prepared.
   */
  [[nodiscard]] std::shared_ptr<platf::deinit_t> prepare_stream_display(
    stream_mode_e mode,
    const stream_display_t &target,
    std::optional<stream_request_mode_t> requested_mode = std::nullopt
  );

  /** @brief Report whether an explicit display request still holds the capture claim.
   * @return True while its launch ticket or stream is alive.
   */
  [[nodiscard]] bool stream_display_claimed();

  /** @brief Synchronize the active stream's virtual display mode to a mid-stream encoding change.
   *
   * No-op returning `false` when `config::video.virtual_display_sync_resolution` is disabled,
   * no virtual display claim is active (physical displays are never modified), or the OS mode
   * update fails. Preserves the original pre-stream restore mode saved at launch and updates
   * the initial virtual resolution baseline so `virtual_display_resolutions.json` is not dirtied.
   *
   * @param width Target encoding width in pixels.
   * @param height Target encoding height in pixels.
   * @param fps Target encoding frame rate in Hz.
   * @return True when the active virtual display already matched or was updated to the target mode.
   */
  [[nodiscard]] bool sync_active_virtual_display_mode(int width, int height, int fps);

  /** @brief Discrete resolution and refresh-rate mode for a virtual display. */
  struct virtual_display_mode_t {
    unsigned int width {0};  ///< Pixel width of the display mode.
    unsigned int height {0};  ///< Pixel height of the display mode.
    unsigned int refresh_rate {0};  ///< Refresh rate in Hz.

    /** @brief Compare two modes by dimensions and refresh rate. */
    bool operator==(const virtual_display_mode_t &) const = default;
  };

  /** @brief Classification of the host's controllable virtual display state. */
  enum class virtual_display_state_e {
    unavailable,  ///< No virtual display target is available.
    ready,  ///< Single controllable virtual display is available and currently detached.
    active,  ///< Single controllable virtual display is active as an independent extended display.
    multiple_targets,  ///< Multiple virtual display targets exist and none is uniquely configured.
    primary_or_sole,  ///< Virtual display is currently the primary or sole active display.
    mirrored,  ///< Virtual display is currently mirrored or duplicated with another display.
  };

  /** @brief Convert a virtual display state enum value to its stable API identifier.
   * @param state Virtual display state classification.
   * @return Lowercase snake_case string identifier.
   */
  [[nodiscard]] std::string_view virtual_display_state_name(virtual_display_state_e state);

  /** @brief Snapshot of a host virtual display's availability, control state, and supported modes. */
  struct virtual_display_status_t {
    bool available {false};  ///< True when at least one virtual display target is present.
    bool controllable {false};  ///< True when SideLantern can safely enable, disable, and change modes.
    bool detected {false};  ///< True when the virtual display driver or target is detected.
    bool enabled {false};  ///< True when the virtual display is currently active on the desktop.
    virtual_display_state_e state {virtual_display_state_e::unavailable};  ///< Detailed control state.
    std::string output_id;  ///< Stable display device ID when a single target is selected.
    std::string display_name;  ///< Current platform display name when active.
    std::optional<virtual_display_mode_t> current_mode;  ///< Active mode when enabled.
    std::vector<virtual_display_mode_t> modes;  ///< Deduplicated sorted supported modes.
  };

  /** @brief Request payload to enable, disable, or change mode of a virtual display. */
  struct virtual_display_request_t {
    bool enabled {false};  ///< Desired attachment state of the virtual display.
    std::optional<unsigned int> width;  ///< Optional target pixel width when enabling or updating mode.
    std::optional<unsigned int> height;  ///< Optional target pixel height when enabling or updating mode.
    std::optional<unsigned int> refresh_rate;  ///< Optional target refresh rate in Hz.
  };

  /** @brief Outcome of applying a virtual display configuration request. */
  struct virtual_display_apply_result_t {
    bool ok {false};  ///< True when the requested state or mode was applied.
    int http_status {200};  ///< Suggested HTTP status code (200, 400, or 409).
    std::string error;  ///< Machine-readable error code when `ok` is false.
  };

  /** @brief Filter, deduplicate, and sort raw virtual display modes.
   * @param raw_modes Unsorted modes that may contain duplicates or invalid values.
   * @return Sorted deduplicated list of valid modes (`width > 0`, `height > 0`, `refresh_rate > 1`).
   */
  [[nodiscard]] std::vector<virtual_display_mode_t> normalize_virtual_display_modes(const std::vector<virtual_display_mode_t> &raw_modes);

  /** @brief Select a supported virtual display mode matching a requested resolution and optional refresh rate.
   * @param supported_modes Supported modes for the virtual display.
   * @param width Requested pixel width.
   * @param height Requested pixel height.
   * @param refresh_rate Optional exact refresh rate in Hz; if omitted, chooses the highest supported refresh rate for `width` x `height`.
   * @return Matching mode, or `std::nullopt` if unsupported.
   */
  [[nodiscard]] std::optional<virtual_display_mode_t> select_virtual_display_mode(
    const std::vector<virtual_display_mode_t> &supported_modes,
    unsigned int width,
    unsigned int height,
    std::optional<unsigned int> refresh_rate = std::nullopt
  );

  /** @brief Select the exact or nearest supported virtual display mode for a client stream request.
   *
   * Rejects non-positive requested dimensions and rounds odd dimensions down to even pixels.
   * Prefers an exact `(width, height)` match, otherwise falls back to same-orientation candidates
   * at least `640x360` ranked by quantized aspect-ratio error (`< 0.03` grouped together), pixel
   * scale error (preferring slight supersampling on ties), and refresh-rate closeness (exact, then
   * smallest `>= req_fps`, then highest `< req_fps`).
   *
   * @param supported_modes Available display modes reported by the virtual display driver.
   * @param req_w Client-requested stream width in pixels.
   * @param req_h Client-requested stream height in pixels.
   * @param req_fps Client-requested stream frame rate in Hz (non-positive selects the highest refresh rate).
   * @return Best matching mode, or `std::nullopt` when inputs are invalid or no eligible mode exists.
   */
  [[nodiscard]] std::optional<virtual_display_mode_t> select_nearest_virtual_display_mode(
    const std::vector<virtual_display_mode_t> &supported_modes,
    int req_w,
    int req_h,
    int req_fps = 0
  );

  /** @brief Compute virtual display control status from a display topology snapshot.
   * @param devices Enumerated display devices.
   * @param virtual_targets Verified virtual display device IDs.
   * @param configured_output Optional configured `output_name` used to disambiguate multiple virtual targets.
   * @param supported_modes Supported modes reported for the active virtual display.
   * @param current_mode Active mode reported for the virtual display, if already queried.
   * @param driver_detected Whether the virtual display driver is present even if no target is currently exposed.
   * @return Evaluated virtual display status snapshot.
   */
  [[nodiscard]] virtual_display_status_t evaluate_virtual_display_status(
    const EnumeratedDeviceList &devices,
    const StringSet &virtual_targets,
    std::string_view configured_output,
    const std::vector<virtual_display_mode_t> &supported_modes = {},
    std::optional<virtual_display_mode_t> current_mode = std::nullopt,
    bool driver_detected = false
  );

  /** @brief Query the current Windows MttVDD virtual display status and supported modes.
   * @param configured_output Configured `output_name` used to disambiguate multiple MttVDD targets.
   * @return Virtual display status snapshot (unavailable on non-Windows platforms).
   */
  [[nodiscard]] virtual_display_status_t windows_virtual_display_status(std::string_view configured_output = {});

  /** @brief Evaluate whether a virtual display mutation must be blocked by active streams or pending layout reverts.
   * @param request Requested virtual display state and optional display mode.
   * @param status Current virtual display status snapshot.
   * @param configured_output Configured `output_name` from Sunshine settings.
   * @param stream_active True when at least one streaming session is currently active.
   * @param active_capture_output Platform display name currently being captured by an active stream.
   * @param display_claimed True when an explicit SideLantern stream display mode holds the capture claim.
   * @param has_pending_restores True when display-device persistence still has unrestored layout state.
   * @return Error result when the mutation must be rejected, or `std::nullopt` when safe to proceed.
   */
  [[nodiscard]] std::optional<virtual_display_apply_result_t> check_virtual_display_mutation_guard(
    const virtual_display_request_t &request,
    const virtual_display_status_t &status,
    std::string_view configured_output,
    bool stream_active,
    std::string_view active_capture_output,
    bool display_claimed,
    bool has_pending_restores
  );

  /** @brief Enable, disable, or change the mode of the Windows MttVDD virtual display.
   * @param request Requested state and optional display mode.
   * @param configured_output Configured `output_name` used to disambiguate multiple targets and check stream usage.
   * @param stream_active True when at least one streaming session is currently active.
   * @param active_capture_output Platform display name currently being captured by an active stream.
   * @return Result indicating success or a structured HTTP error code and reason.
   */
  [[nodiscard]] virtual_display_apply_result_t set_windows_virtual_display(
    const virtual_display_request_t &request,
    std::string_view configured_output = {},
    bool stream_active = false,
    std::string_view active_capture_output = {}
  );

  /** @brief Evaluate whether a macOS virtual display mutation must be blocked by active streams, display claims, or secondary sessions.
   *
   * Rejects all mutations (disable, enable, or mode change) with HTTP 409 `stream_active` when
   * `display_claimed` or `secondary_display_active` is true — independently of `stream_active` —
   * to prevent races during `prepare_stream_display()` before RTSP sessions are populated.
   * Also rejects mutations when an active RTSP stream is currently using the macOS virtual display.
   *
   * @param active_display_id Active macOS virtual `CGDirectDisplayID`, or `std::nullopt` when disabled.
   * @param configured_output Configured `output_name` from Sunshine settings.
   * @param stream_active True when at least one RTSP streaming session is currently active.
   * @param active_capture_output Platform display name currently being captured by an active stream.
   * @param display_claimed True when an explicit SideLantern stream display mode or launch preparation holds the capture claim.
   * @param secondary_display_active True when a macOS secondary mirror-and-dim session is currently active.
   * @return Error result (`http_status = 409`, `error = "stream_active"`) when the mutation must be rejected, or `std::nullopt` when safe to proceed.
   */
  [[nodiscard]] std::optional<virtual_display_apply_result_t> check_macos_virtual_display_mutation_guard(
    std::optional<std::uint32_t> active_display_id,
    std::string_view configured_output,
    bool stream_active,
    std::string_view active_capture_output,
    bool display_claimed,
    bool secondary_display_active
  );

  /** @brief Enable, disable, or change the mode of the macOS `CGVirtualDisplay` while serializing against stream preparation.
   * @param request Requested state and optional display mode.
   * @param configured_output Configured `output_name` from Sunshine settings.
   * @param stream_active True when at least one RTSP streaming session is currently active.
   * @param active_capture_output Platform display name currently being captured by an active stream.
   * @return Result indicating success or a structured HTTP error code and reason.
   */
  [[nodiscard]] virtual_display_apply_result_t set_macos_virtual_display(
    const virtual_display_request_t &request,
    std::string_view configured_output = {},
    bool stream_active = false,
    std::string_view active_capture_output = {}
  );

  /**
   * @brief A tag structure indicating that configuration parsing has failed.
   */
  struct failed_to_parse_tag_t {};

  /**
   * @brief A tag structure indicating that configuration is disabled.
   */
  struct configuration_disabled_tag_t {};

  /**
   * @brief Parse the user configuration and the session information.
   * @param video_config User's video related configuration.
   * @param session Session information.
   * @return Parsed single display configuration or
   *         a tag indicating that the parsing has failed or
   *         a tag indicating that the user does not want to perform any configuration.
   *
   * @examples
   * const std::shared_ptr<rtsp_stream::launch_session_t> launch_session;
   * const config::video_t &video_config { config::video };
   *
   * const auto config { parse_configuration(video_config, *launch_session) };
   * if (const auto *parsed_config { std::get_if<SingleDisplayConfiguration>(&result) }; parsed_config) {
   *    configure_display(*config);
   * }
   * @examples_end
   */
  [[nodiscard]] std::variant<failed_to_parse_tag_t, configuration_disabled_tag_t, SingleDisplayConfiguration> parse_configuration(const config::video_t &video_config, const rtsp_stream::launch_session_t &session);

#ifdef SUNSHINE_TESTS
  class SettingsManagerInterface;
  class SettingsPersistenceInterface;

  /**
   * @brief Create in-memory persistence that records whether settings are still stored.
   * @return Persistence object observed by the revert retry loop.
   */
  [[nodiscard]] std::shared_ptr<SettingsPersistenceInterface> test_make_watched_persistence();

  /**
   * @brief Install a settings manager and the persistence object the revert loop watches.
   * @param manager Settings manager used by later revert calls.
   * @param persistence Persistence object returned by `test_make_watched_persistence()`.
   * @param resolution_file Optional per-profile virtual display settings file.
   * @param apply_virtual_resolution Optional direct virtual display resolution applier.
   */
  void test_install_settings_manager(
    std::unique_ptr<SettingsManagerInterface> manager,
    const std::shared_ptr<SettingsPersistenceInterface> &persistence,
    const std::filesystem::path &resolution_file = {},
    std::function<bool(const std::string &, const Resolution &)> apply_virtual_resolution = {}
  );

  /**
   * @brief Install optional virtual display mode hooks for unit tests.
   * @param enumerate_virtual_modes Live mode enumeration callback keyed by stable device ID.
   * @param apply_virtual_mode Direct resolution and optional refresh-rate applier.
   * @param set_pending_single_display_mode Optional callback receiving the atomic single-display hint.
   */
  void test_set_virtual_display_hooks(
    std::function<std::vector<virtual_display_mode_t>(const std::string &, std::optional<virtual_display_mode_t> &)> enumerate_virtual_modes,
    std::function<bool(const std::string &, const Resolution &, std::optional<unsigned int>)> apply_virtual_mode,
    std::function<void(std::optional<std::pair<std::string, Resolution>>)> set_pending_single_display_mode = {}
  );

  /**
   * @brief Install optional virtual display HDR hooks for unit tests.
   * @param get_virtual_hdr_state Callback returning the virtual display's current HDR state.
   * @param set_virtual_hdr_state Callback applying a requested HDR state to the virtual display.
   */
  void test_set_virtual_display_hdr_hooks(
    std::function<std::optional<HdrState>(const std::string &)> get_virtual_hdr_state,
    std::function<bool(const std::string &, HdrState)> set_virtual_hdr_state
  );

  /**
   * @brief Install optional revert recovery hooks for unit tests.
   * @param try_restore_supplied_topology Callback attempting to restore a saved active topology.
   * @param set_as_primary Callback promoting an active display to primary.
   */
  void test_set_revert_hooks(
    std::function<bool(const std::vector<std::vector<std::string>> &)> try_restore_supplied_topology,
    std::function<bool(const std::string &)> set_as_primary
  );

  /**
   * @brief Override the secondary display recovery snapshot path used by unit tests.
   * @param recovery_file Path to the recovery JSON file, or empty to disable disk persistence in tests.
   */
  void test_set_secondary_recovery_file(const std::filesystem::path &recovery_file);

  /**
   * @brief Report whether a SideLantern secondary recovery snapshot is currently active.
   * @return True when a recovery snapshot is held in memory.
   */
  [[nodiscard]] bool test_has_secondary_recovery();

  /**
   * @brief Override how long the revert loop waits between device checks.
   * @param interval Delay between attempts. Must be greater than zero.
   */
  void test_set_retry_interval(std::chrono::milliseconds interval);

  /**
   * @brief Override the delayed revert wait duration used by `revert_configuration()`.
   * @param delay Delay applied before the first scheduled attempt of a delayed revert.
   */
  void test_set_config_revert_delay(std::chrono::milliseconds delay);

  /**
   * @brief Report whether another revert attempt is still scheduled.
   * @return True when the revert scheduler will run again.
   */
  [[nodiscard]] bool test_revert_retry_is_scheduled();

  /**
   * @brief Stop the revert scheduler and drop the test settings manager.
   */
  void test_reset_display_device();
#endif
}  // namespace display_device
