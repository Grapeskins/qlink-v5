/**
 * @file src/platform/windows/clipboard.cpp
 * @brief Definitions for the Windows Win32 clipboard synchronization backend.
 */

// standard includes
#include <algorithm>
#include <chrono>
#include <limits>
#include <thread>

// platform includes
#ifndef NOMINMAX
  #define NOMINMAX
#endif
#include <windows.h>

// local includes
#include "clipboard.h"
#include "src/utility.h"

namespace platf::windows::clipboard {
  namespace {
    constexpr int OPEN_RETRY_ATTEMPTS = 5;  ///< Maximum attempts to acquire the Win32 clipboard lock.
    constexpr auto OPEN_RETRY_DELAY = std::chrono::milliseconds {5};  ///< Delay between OpenClipboard retries.

    /**
     * @brief Attempt to open the Win32 clipboard with bounded retry to tolerate transient app lock contention.
     *
     * @return True when `OpenClipboard(nullptr)` succeeded and the caller must later call `CloseClipboard()`.
     */
    bool open_clipboard_with_retry() {
      for (int attempt = 0; attempt < OPEN_RETRY_ATTEMPTS; ++attempt) {
        if (OpenClipboard(nullptr) != 0) {
          return true;
        }
        if (attempt + 1 < OPEN_RETRY_ATTEMPTS) {
          std::this_thread::sleep_for(OPEN_RETRY_DELAY);
        }
      }
      return false;
    }

    /**
     * @brief Check whether a DWORD-flag clipboard format is present and set to 0 or unreadable.
     *
     * Fails closed (returns true) whenever the format is present on the clipboard but its DWORD
     * payload cannot be retrieved, is smaller than `sizeof(DWORD)`, or cannot be locked.
     *
     * @param format_name Registered Win32 clipboard format name.
     * @return True when the format is available with a leading DWORD of 0 or cannot be read safely.
     */
    bool has_zero_dword_format(const wchar_t *format_name) {
      const UINT format = RegisterClipboardFormatW(format_name);
      if (format == 0 || IsClipboardFormatAvailable(format) == 0) {
        return false;
      }
      HANDLE handle = GetClipboardData(format);
      if (!handle) {
        return true;
      }
      if (GlobalSize(handle) < sizeof(DWORD)) {
        return true;
      }
      const auto *value = static_cast<const DWORD *>(GlobalLock(handle));
      if (!value) {
        return true;
      }
      const DWORD flag = *value;
      GlobalUnlock(handle);
      return flag == 0;
    }

    /**
     * @brief Check whether an already-open Win32 clipboard carries concealed or monitor-excluded markers.
     *
     * @return True when sensitive/transient markers indicate the clipboard item must not be read.
     */
    bool has_concealed_marker() {
      constexpr const wchar_t *presence_formats[] = {
        L"ExcludeClipboardContentFromMonitorProcessing",
        L"Clipboard Viewer Ignore",
      };
      for (const wchar_t *name : presence_formats) {
        const UINT format = RegisterClipboardFormatW(name);
        if (format != 0 && IsClipboardFormatAvailable(format) != 0) {
          return true;
        }
      }

      if (has_zero_dword_format(L"CanIncludeInClipboardHistory")) {
        return true;
      }
      if (has_zero_dword_format(L"CanUploadToCloudClipboard")) {
        return true;
      }
      return false;
    }

    /**
     * @brief Windows OS clipboard backend powered by Win32 `CF_UNICODETEXT` APIs.
     */
    class windows_clipboard_backend final: public clipboard_sync::os_backend {
    public:
      uint64_t change_count() override {
        return static_cast<uint64_t>(GetClipboardSequenceNumber());
      }

      clipboard_sync::read_result_t read_text(std::size_t max_bytes) override {
        if (!open_clipboard_with_retry()) {
          return {clipboard_sync::read_result_t::status_e::unavailable, {}};
        }
        auto close_guard = util::fail_guard([]() {
          CloseClipboard();
        });

        if (has_concealed_marker()) {
          return {clipboard_sync::read_result_t::status_e::concealed, {}};
        }
        if (IsClipboardFormatAvailable(CF_UNICODETEXT) == 0) {
          return {clipboard_sync::read_result_t::status_e::empty, {}};
        }

        HANDLE handle = GetClipboardData(CF_UNICODETEXT);
        if (!handle) {
          return {clipboard_sync::read_result_t::status_e::empty, {}};
        }

        const SIZE_T byte_size = GlobalSize(handle);
        const auto *wide = static_cast<const wchar_t *>(GlobalLock(handle));
        if (!wide) {
          return {clipboard_sync::read_result_t::status_e::unavailable, {}};
        }
        auto unlock_guard = util::fail_guard([handle]() {
          GlobalUnlock(handle);
        });

        const std::size_t max_wchars = byte_size / sizeof(wchar_t);
        const auto *wide_end = std::find(wide, wide + max_wchars, L'\0');
        const std::size_t wide_len = static_cast<std::size_t>(wide_end - wide);
        if (wide_len == 0) {
          return {clipboard_sync::read_result_t::status_e::empty, {}};
        }
        // Every UTF-16 code unit maps to at least one UTF-8 byte (surrogate pairs map 2 units -> 4 bytes).
        if (wide_len > max_bytes || wide_len > static_cast<std::size_t>((std::numeric_limits<int>::max)())) {
          return {clipboard_sync::read_result_t::status_e::too_large, {}};
        }

        const int utf8_len = WideCharToMultiByte(
          CP_UTF8,
          WC_ERR_INVALID_CHARS,
          wide,
          static_cast<int>(wide_len),
          nullptr,
          0,
          nullptr,
          nullptr
        );
        if (utf8_len <= 0) {
          return {clipboard_sync::read_result_t::status_e::empty, {}};
        }
        if (static_cast<std::size_t>(utf8_len) > max_bytes) {
          return {clipboard_sync::read_result_t::status_e::too_large, {}};
        }

        std::string utf8(static_cast<std::size_t>(utf8_len), '\0');
        const int written = WideCharToMultiByte(
          CP_UTF8,
          WC_ERR_INVALID_CHARS,
          wide,
          static_cast<int>(wide_len),
          utf8.data(),
          utf8_len,
          nullptr,
          nullptr
        );
        if (written <= 0) {
          return {clipboard_sync::read_result_t::status_e::empty, {}};
        }
        return {clipboard_sync::read_result_t::status_e::ok, std::move(utf8)};
      }

      clipboard_sync::write_result_t write_text(std::string_view text) override {
        if (text.empty() || text.size() > static_cast<std::size_t>((std::numeric_limits<int>::max)())) {
          return {false, 0};
        }

        const int wide_len = MultiByteToWideChar(
          CP_UTF8,
          MB_ERR_INVALID_CHARS,
          text.data(),
          static_cast<int>(text.size()),
          nullptr,
          0
        );
        if (wide_len <= 0) {
          return {false, 0};
        }

        const SIZE_T alloc_bytes = (static_cast<SIZE_T>(wide_len) + 1) * sizeof(wchar_t);
        HGLOBAL mem = GlobalAlloc(GMEM_MOVEABLE, alloc_bytes);
        if (!mem) {
          return {false, 0};
        }

        auto *dest = static_cast<wchar_t *>(GlobalLock(mem));
        if (!dest) {
          GlobalFree(mem);
          return {false, 0};
        }
        const int converted = MultiByteToWideChar(
          CP_UTF8,
          MB_ERR_INVALID_CHARS,
          text.data(),
          static_cast<int>(text.size()),
          dest,
          wide_len
        );
        if (converted <= 0) {
          GlobalUnlock(mem);
          GlobalFree(mem);
          return {false, 0};
        }
        dest[wide_len] = L'\0';
        GlobalUnlock(mem);

        if (!open_clipboard_with_retry()) {
          GlobalFree(mem);
          return {false, 0};
        }

        bool set_ok = false;
        if (EmptyClipboard() != 0) {
          if (SetClipboardData(CF_UNICODETEXT, mem) != nullptr) {
            set_ok = true;
            mem = nullptr;  // Ownership transferred to the Windows clipboard.
          }
        }
        CloseClipboard();

        if (mem) {
          GlobalFree(mem);
        }
        if (!set_ok) {
          return {false, 0};
        }
        return {true, static_cast<uint64_t>(GetClipboardSequenceNumber())};
      }
    };
  }  // namespace

  std::shared_ptr<clipboard_sync::os_backend> make_backend() {
    return std::make_shared<windows_clipboard_backend>();
  }
}  // namespace platf::windows::clipboard
