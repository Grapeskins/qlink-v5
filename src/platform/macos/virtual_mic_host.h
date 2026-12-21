/**
 * @file src/platform/macos/virtual_mic_host.h
 * @brief macOS CoreAudio virtual microphone sink and default-input lifecycle management.
 */
#pragma once

// standard includes
#include <memory>

// local includes
#include "src/mic_relay.h"

namespace platf::macos::virtual_mic {

  /**
   * @brief Create the macOS virtual microphone sink backed by SideLanternMic.driver.
   *
   * @return Shared pointer to the macOS `mic_relay::virtual_mic_sink` implementation.
   */
  [[nodiscard]] std::shared_ptr<mic_relay::virtual_mic_sink> make_sink();

  /**
   * @brief Restore a previously saved default input device if Sunshine left SideLantern Virtual Mic active.
   *
   * Safe to call on startup for crash recovery and on stream teardown.
   */
  void recover_default_input_device();

}  // namespace platf::macos::virtual_mic
