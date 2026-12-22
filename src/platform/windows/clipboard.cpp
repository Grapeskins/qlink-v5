/**
 * @file src/platform/windows/clipboard.cpp
 * @brief Definitions for the Windows Win32 clipboard synchronization backend.
 */

// standard includes
#include <algorithm>
#include <chrono>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <limits>
#include <thread>

// platform includes
#ifndef NOMINMAX
  #define NOMINMAX
#endif
#include <windows.h>
#include <shellapi.h>
#include <shlobj.h>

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

      clipboard_sync::rich_read_result_t read_rich(std::size_t max_image_bytes, std::size_t max_files_bytes) override {
        if (!open_clipboard_with_retry()) {
          return {clipboard_sync::read_result_t::status_e::unavailable};
        }
        auto close_guard = util::fail_guard([]() {
          CloseClipboard();
        });

        if (has_concealed_marker()) {
          return {clipboard_sync::read_result_t::status_e::concealed};
        }

        // 1. Check copied files (CF_HDROP) first so file copy takes priority over shell thumbnail icons.
        if (IsClipboardFormatAvailable(CF_HDROP) != 0) {
          HANDLE handle = GetClipboardData(CF_HDROP);
          if (handle) {
            auto hdrop = static_cast<HDROP>(handle);
            const UINT count = DragQueryFileW(hdrop, 0xFFFFFFFF, nullptr, 0);
            if (count > 0 && count <= 32) {
              clipboard_sync::rich_read_result_t res;
              res.status = clipboard_sync::read_result_t::status_e::ok;
              res.kind = clipboard_sync::rich_read_result_t::kind_e::files;
              std::size_t total_bytes = 0;
              bool oversized = false;
              for (UINT i = 0; i < count; ++i) {
                const UINT len = DragQueryFileW(hdrop, i, nullptr, 0);
                if (len == 0) {
                  continue;
                }
                std::wstring wide_path(len + 1, L'\0');
                if (DragQueryFileW(hdrop, i, wide_path.data(), len + 1) == 0) {
                  continue;
                }
                wide_path.resize(len);
                std::error_code ec;
                const std::filesystem::path fs_path(wide_path);
                if (!std::filesystem::is_regular_file(fs_path, ec) || ec) {
                  continue;
                }
                const auto fsize = std::filesystem::file_size(fs_path, ec);
                if (ec || fsize > max_files_bytes || total_bytes + fsize > max_files_bytes) {
                  oversized = true;
                  break;
                }
                std::ifstream ifs(fs_path, std::ios::binary);
                if (!ifs) {
                  continue;
                }
                std::string bytes(static_cast<std::size_t>(fsize), '\0');
                if (fsize > 0 && !ifs.read(bytes.data(), static_cast<std::streamsize>(fsize))) {
                  continue;
                }
                const auto u8name = fs_path.filename().u8string();
                std::string name(reinterpret_cast<const char *>(u8name.data()), u8name.size());
                total_bytes += bytes.size();
                res.files.push_back({std::move(name), std::move(bytes)});
              }
              if (oversized) {
                return {clipboard_sync::read_result_t::status_e::too_large};
              }
              if (!res.files.empty()) {
                return res;
              }
            }
          }
        }

        // 2. Check registered "PNG" clipboard format (Chrome, WeChat, Snipping Tool, Office, Electron).
        const UINT png_fmt = RegisterClipboardFormatW(L"PNG");
        if (png_fmt != 0 && IsClipboardFormatAvailable(png_fmt) != 0) {
          HANDLE handle = GetClipboardData(png_fmt);
          if (handle) {
            const SIZE_T sz = GlobalSize(handle);
            if (sz > max_image_bytes) {
              return {clipboard_sync::read_result_t::status_e::too_large};
            }
            if (sz > 8) {
              const void *ptr = GlobalLock(handle);
              if (ptr) {
                auto unlock_guard = util::fail_guard([handle]() {
                  GlobalUnlock(handle);
                });
                clipboard_sync::rich_read_result_t res;
                res.status = clipboard_sync::read_result_t::status_e::ok;
                res.kind = clipboard_sync::rich_read_result_t::kind_e::image;
                res.mime = "image/png";
                res.image_bytes.assign(static_cast<const char *>(ptr), sz);
                return res;
              }
            }
          }
        }

        // 3. Fallback to CF_DIB wrapped as a standard BMP file so clients can decode natively.
        if (IsClipboardFormatAvailable(CF_DIB) != 0) {
          HANDLE handle = GetClipboardData(CF_DIB);
          if (handle) {
            const SIZE_T dib_sz = GlobalSize(handle);
            if (dib_sz > max_image_bytes || dib_sz + sizeof(BITMAPFILEHEADER) > max_image_bytes) {
              return {clipboard_sync::read_result_t::status_e::too_large};
            }
            if (dib_sz >= sizeof(BITMAPINFOHEADER)) {
              const auto *ptr = static_cast<const char *>(GlobalLock(handle));
              if (ptr) {
                auto unlock_guard = util::fail_guard([handle]() {
                  GlobalUnlock(handle);
                });
                BITMAPINFOHEADER bih {};
                std::memcpy(&bih, ptr, sizeof(BITMAPINFOHEADER));
                DWORD color_table_bytes = 0;
                if (bih.biBitCount <= 8) {
                  const DWORD colors = bih.biClrUsed != 0 ? bih.biClrUsed : (1u << bih.biBitCount);
                  color_table_bytes = colors * sizeof(RGBQUAD);
                } else if (bih.biCompression == BI_BITFIELDS && bih.biSize == sizeof(BITMAPINFOHEADER)) {
                  // Only plain BITMAPINFOHEADER (40 bytes) has 3 extra DWORD bitfield masks after the header;
                  // BITMAPV4HEADER / BITMAPV5HEADER already embed the masks inside biSize.
                  color_table_bytes = 3 * sizeof(DWORD);
                }
                BITMAPFILEHEADER bfh {};
                bfh.bfType = 0x4D42;  // 'BM'
                bfh.bfSize = static_cast<DWORD>(sizeof(BITMAPFILEHEADER) + dib_sz);
                bfh.bfOffBits = static_cast<DWORD>(sizeof(BITMAPFILEHEADER) + bih.biSize + color_table_bytes);

                clipboard_sync::rich_read_result_t res;
                res.status = clipboard_sync::read_result_t::status_e::ok;
                res.kind = clipboard_sync::rich_read_result_t::kind_e::image;
                res.mime = "image/bmp";
                res.image_bytes.resize(sizeof(BITMAPFILEHEADER) + dib_sz);
                std::memcpy(res.image_bytes.data(), &bfh, sizeof(BITMAPFILEHEADER));
                std::memcpy(res.image_bytes.data() + sizeof(BITMAPFILEHEADER), ptr, dib_sz);
                return res;
              }
            }
          }
        }

        return {clipboard_sync::read_result_t::status_e::empty};
      }

      clipboard_sync::write_result_t write_image(std::string_view png_bytes, std::string_view dib_bytes) override {
        if (png_bytes.empty() && dib_bytes.empty()) {
          return {false, 0};
        }
        auto alloc_global = [](std::string_view bytes) -> HGLOBAL {
          HGLOBAL h = GlobalAlloc(GMEM_MOVEABLE, bytes.size());
          if (!h) {
            return nullptr;
          }
          void *dst = GlobalLock(h);
          if (!dst) {
            GlobalFree(h);
            return nullptr;
          }
          std::memcpy(dst, bytes.data(), bytes.size());
          GlobalUnlock(h);
          return h;
        };

        HGLOBAL png_mem = !png_bytes.empty() ? alloc_global(png_bytes) : nullptr;
        HGLOBAL dib_mem = !dib_bytes.empty() ? alloc_global(dib_bytes) : nullptr;
        if ((!png_bytes.empty() && !png_mem) || (!dib_bytes.empty() && !dib_mem)) {
          if (png_mem) GlobalFree(png_mem);
          if (dib_mem) GlobalFree(dib_mem);
          return {false, 0};
        }

        if (!open_clipboard_with_retry()) {
          if (png_mem) GlobalFree(png_mem);
          if (dib_mem) GlobalFree(dib_mem);
          return {false, 0};
        }

        bool any_ok = false;
        if (EmptyClipboard() != 0) {
          if (png_mem) {
            const UINT png_fmt = RegisterClipboardFormatW(L"PNG");
            if (png_fmt != 0 && SetClipboardData(png_fmt, png_mem) != nullptr) {
              any_ok = true;
              png_mem = nullptr;
            }
          }
          if (dib_mem) {
            if (SetClipboardData(CF_DIB, dib_mem) != nullptr) {
              any_ok = true;
              dib_mem = nullptr;
            }
          }
        }
        CloseClipboard();

        if (png_mem) GlobalFree(png_mem);
        if (dib_mem) GlobalFree(dib_mem);
        if (!any_ok) {
          return {false, 0};
        }
        return {true, static_cast<uint64_t>(GetClipboardSequenceNumber())};
      }

      clipboard_sync::write_result_t write_files(const std::vector<clipboard_sync::clipboard_file_t> &files, uint64_t revision) override {
        if (files.empty()) {
          return {false, 0};
        }
        std::error_code ec;
        const auto stage_dir = std::filesystem::temp_directory_path(ec) / L"QLink-Clipboard" / std::to_wstring(revision);
        if (ec) {
          return {false, 0};
        }
        std::filesystem::create_directories(stage_dir, ec);
        if (ec) {
          return {false, 0};
        }

        std::vector<std::wstring> written_paths;
        written_paths.reserve(files.size());
        for (const auto &f : files) {
          const auto wide_name = std::filesystem::path(
            std::u8string(reinterpret_cast<const char8_t *>(f.name.data()), f.name.size())
          );
          const auto target = stage_dir / wide_name;
          std::ofstream ofs(target, std::ios::binary | std::ios::trunc);
          if (!ofs) {
            continue;
          }
          if (!f.bytes.empty()) {
            ofs.write(f.bytes.data(), static_cast<std::streamsize>(f.bytes.size()));
          }
          ofs.close();
          if (ofs) {
            written_paths.push_back(target.wstring());
          }
        }
        if (written_paths.empty()) {
          return {false, 0};
        }

        std::size_t chars_needed = 1;  // final double-NUL
        for (const auto &p : written_paths) {
          chars_needed += p.size() + 1;
        }
        const SIZE_T total_bytes = sizeof(DROPFILES) + chars_needed * sizeof(wchar_t);
        HGLOBAL hdrop = GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT, total_bytes);
        if (!hdrop) {
          return {false, 0};
        }
        auto *df = static_cast<DROPFILES *>(GlobalLock(hdrop));
        if (!df) {
          GlobalFree(hdrop);
          return {false, 0};
        }
        df->pFiles = sizeof(DROPFILES);
        df->fWide = TRUE;
        auto *cursor = reinterpret_cast<wchar_t *>(reinterpret_cast<char *>(df) + sizeof(DROPFILES));
        for (const auto &p : written_paths) {
          std::memcpy(cursor, p.data(), p.size() * sizeof(wchar_t));
          cursor += p.size();
          *cursor++ = L'\0';
        }
        *cursor = L'\0';
        GlobalUnlock(hdrop);

        if (!open_clipboard_with_retry()) {
          GlobalFree(hdrop);
          return {false, 0};
        }
        bool set_ok = false;
        if (EmptyClipboard() != 0) {
          if (SetClipboardData(CF_HDROP, hdrop) != nullptr) {
            set_ok = true;
            hdrop = nullptr;
          }
        }
        CloseClipboard();
        if (hdrop) {
          GlobalFree(hdrop);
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
