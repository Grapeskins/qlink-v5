/**
 * @file src/platform/macos/virtual_mic/protocol.h
 * @brief Shared constants and CoreAudio custom property selectors for SideLanternMic.driver.
 */
#pragma once

// standard includes
#include <cstdint>

namespace platf::macos::virtual_mic_proto {

  inline constexpr const char *DEVICE_NAME = "SideLantern Virtual Mic";  ///< User-visible CoreAudio device name.
  inline constexpr const char *MANUFACTURER = "SideLantern";  ///< Device manufacturer string.
  inline constexpr const char *DEVICE_UID = "SideLanternVirtualMicDevice_UID";  ///< Stable CoreAudio device UID.
  inline constexpr const char *MODEL_UID = "SideLanternVirtualMicModel_UID";  ///< Stable CoreAudio model UID.
  inline constexpr const char *BUNDLE_ID = "com.sidelantern.audio.SideLanternMic";  ///< HAL plugin bundle identifier.
  inline constexpr const char *DRIVER_BUNDLE_NAME = "SideLanternMic.driver";  ///< Installed HAL plugin bundle name.
  inline constexpr const char *HAL_INSTALL_DIR = "/Library/Audio/Plug-Ins/HAL";  ///< System CoreAudio HAL plugin directory.

  inline constexpr double SAMPLE_RATE = 48000.0;  ///< Canonical sample rate in Hz.
  inline constexpr std::uint32_t CHANNELS = 1;  ///< Mono input channel count.
  inline constexpr std::uint32_t ZERO_TIMESTAMP_PERIOD = 16384;  ///< Clock wrap period in frames.
  inline constexpr std::uint32_t RING_CAPACITY_FRAMES = 32768;  ///< Lock-free SPSC ring buffer capacity (~682 ms at 48 kHz).

  inline constexpr std::uint32_t PROP_PUSH_FRAMES = 'slpf';  ///< Custom CFData property to push float32 PCM frames.
  inline constexpr std::uint32_t PROP_RESET_BUFFER = 'slrs';  ///< Custom CFPropertyList property to flush the ring buffer.
  inline constexpr std::uint32_t PROP_STATS = 'slst';  ///< Custom CFDictionary property reporting ring buffer stats.

}  // namespace platf::macos::virtual_mic_proto
