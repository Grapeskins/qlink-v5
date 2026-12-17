/**
 * @file src/platform/macos/clipboard.h
 * @brief Declarations for the macOS NSPasteboard clipboard synchronization backend.
 */
#pragma once

// standard includes
#include <memory>

// local includes
#include "src/clipboard_sync.h"

namespace platf::macos::clipboard {
  /**
   * @brief Create the macOS `NSPasteboard.generalPasteboard` clipboard backend.
   *
   * @return Shared pointer to a macOS OS clipboard backend implementation.
   */
  [[nodiscard]] std::shared_ptr<clipboard_sync::os_backend> make_backend();
}  // namespace platf::macos::clipboard
