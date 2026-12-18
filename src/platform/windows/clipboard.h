/**
 * @file src/platform/windows/clipboard.h
 * @brief Declarations for the Windows Win32 clipboard synchronization backend.
 */
#pragma once

// standard includes
#include <memory>

// local includes
#include "src/clipboard_sync.h"

namespace platf::windows::clipboard {
  /**
   * @brief Create the Windows Win32 clipboard backend.
   *
   * @return Shared pointer to a Windows OS clipboard backend implementation.
   */
  [[nodiscard]] std::shared_ptr<clipboard_sync::os_backend> make_backend();
}  // namespace platf::windows::clipboard
