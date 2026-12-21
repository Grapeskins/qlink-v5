/**
 * @file src/platform/windows/virtual_mic_host.h
 * @brief Windows Steam virtual microphone sink, driver detection, and default-input lifecycle management.
 */
#pragma once

// standard includes
#include <cstdint>
#include <memory>
#include <string>

// local includes
#include "src/mic_relay.h"

namespace platf::windows::virtual_mic {

  /**
   * @brief Structured readiness status for Windows Steam-only virtual microphone forwarding.
   */
  struct status_t {
    bool steam_installed {false};  ///< True when Steam appears installed on this Windows host.
    bool driver_inf_found {false};  ///< True when `SteamStreamingMicrophone.inf` was found locally.
    bool endpoints_ready {false};  ///< True when both render and capture Steam Streaming Microphone endpoints are active.
    bool render_endpoint_ready {false};  ///< True when the Steam Streaming Microphone render endpoint is active.
    bool capture_endpoint_ready {false};  ///< True when the Steam Streaming Microphone capture endpoint is active.
    std::string driver_inf_path;  ///< UTF-8 path to the local `SteamStreamingMicrophone.inf`, if found.
  };

  /**
   * @brief Result of attempting to register `SteamStreamingMicrophone.inf` via `DiInstallDriverW`.
   */
  struct install_result_t {
    bool ok {false};  ///< True when the driver is installed and endpoints are ready.
    bool requires_elevation {false};  ///< True when `DiInstallDriverW` failed with access denied / elevation required.
    std::uint32_t win32_error {0};  ///< Win32 error code on failure, or 0 on success.
    std::string error;  ///< Concise diagnostic message when `ok` is false.
    status_t status;  ///< Updated virtual microphone readiness status after the operation.
  };

  /**
   * @brief Query current Windows Steam virtual microphone driver and WASAPI endpoint readiness.
   *
   * @return Structured Steam virtual microphone status.
   */
  [[nodiscard]] status_t status();

  /**
   * @brief Attempt to install the local Steam `SteamStreamingMicrophone.inf` driver via `DiInstallDriverW`.
   *
   * Never bundles or installs third-party drivers. Requires Steam to be installed locally and
   * administrator/service privileges when the endpoints are not yet registered.
   *
   * @return Structured install result and post-install status.
   */
  [[nodiscard]] install_result_t install_driver();

  /**
   * @brief Create the Windows virtual microphone sink backed by Steam Streaming Microphone.
   *
   * @return Shared pointer to the Windows `mic_relay::virtual_mic_sink` implementation.
   */
  [[nodiscard]] std::shared_ptr<mic_relay::virtual_mic_sink> make_sink();

  /**
   * @brief Restore a previously saved default capture device if Sunshine left Steam Streaming Microphone active.
   *
   * Safe to call on startup (`platf::init()`) for crash recovery and on stream teardown.
   */
  void recover_default_input_device();

}  // namespace platf::windows::virtual_mic
