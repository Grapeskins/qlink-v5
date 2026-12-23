/**
 * @file src/platform/windows/file_transfer_fs.cpp
 * @brief Handle-relative Windows filesystem operations for authorized file transfers.
 */
#include "file_transfer_fs.h"

// standard includes
#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <fstream>
#include <limits>
#include <memory>
#include <system_error>
#include <utility>

// lib includes
#include <winsock2.h>
#include <ws2tcpip.h>
#include <Windows.h>
#include <exdisp.h>
#include <nlohmann/json.hpp>
#include <shldisp.h>
#include <shlobj.h>
#include <winternl.h>
#include <wtsapi32.h>

namespace file_transfer::storage {
  namespace {
    constexpr auto stage_prefix = std::wstring_view {L".sidelantern-upload-"};
    constexpr auto max_component = 255;
    constexpr auto directory_access = FILE_TRAVERSE | FILE_READ_ATTRIBUTES | SYNCHRONIZE;
    constexpr auto directory_sharing = FILE_SHARE_READ | FILE_SHARE_WRITE;

    /** @brief Own and close one Windows file handle. */
    struct file_closer {
      void operator()(void *handle) const {
        CloseHandle(handle);
      }
    };

    using file_handle = std::unique_ptr<void, file_closer>;
    using directory_chain = std::vector<file_handle>;

    /** @brief Resolve the native APIs used for handle-relative filesystem operations. */
    struct native_api {
      HMODULE module = GetModuleHandleW(L"ntdll.dll");  ///< Already-loaded Windows runtime.
      decltype(&NtCreateFile) open = std::bit_cast<decltype(open)>(GetProcAddress(module, "NtCreateFile"));  ///< Open or create a child.
      decltype(&NtSetInformationFile) set_info = std::bit_cast<decltype(set_info)>(GetProcAddress(module, "NtSetInformationFile"));  ///< Rename a staged file.
      decltype(&RtlNtStatusToDosError) to_win32 = std::bit_cast<decltype(to_win32)>(GetProcAddress(module, "RtlNtStatusToDosError"));  ///< Translate a native status code.
    };

    /** @brief Return the native filesystem functions or fail closed. */
    const native_api &native() {
      static const native_api api;
      if (!api.open || !api.set_info || !api.to_win32) {
        throw error {error_code::io};
      }
      return api;
    }

    /** @brief Translate a Windows error without exposing the failing path. */
    [[noreturn]] void fail(DWORD windows_error) {
      switch (windows_error) {
        case ERROR_INVALID_NAME:
        case ERROR_FILENAME_EXCED_RANGE:
          throw error {error_code::invalid};
        case ERROR_FILE_NOT_FOUND:
        case ERROR_PATH_NOT_FOUND:
        case ERROR_DIRECTORY:
        case ERROR_NOT_READY:
          throw error {error_code::not_found};
        case ERROR_FILE_EXISTS:
        case ERROR_ALREADY_EXISTS:
          throw error {error_code::conflict};
        case ERROR_ACCESS_DENIED:
        case ERROR_SHARING_VIOLATION:
        case ERROR_DELETE_PENDING:
        case ERROR_CANT_ACCESS_FILE:
        case ERROR_STOPPED_ON_SYMLINK:
          throw error {error_code::forbidden};
        default:
          throw error {error_code::io};
      }
    }

    /** @brief Compare filenames with Windows ordinal case folding. */
    bool equals_ordinal(std::wstring_view left, std::wstring_view right) {
      return left.size() == right.size() && CompareStringOrdinal(left.data(), static_cast<int>(left.size()), right.data(), static_cast<int>(right.size()), TRUE) == CSTR_EQUAL;
    }

    /** @brief Determine if a single Windows path component can be exposed. */
    bool valid_component(std::wstring_view name) {
      if (name.empty() || name.size() > max_component || name.back() == L'.' || name.back() == L' ' || equals_ordinal(name.substr(0, stage_prefix.size()), stage_prefix)) {
        return false;
      }
      constexpr auto special = std::wstring_view {L"<>:\"/\\|?*"};
      if (std::ranges::any_of(name, [&](wchar_t character) {
            return character < 0x20 || (character >= 0x7f && character <= 0x9f) || special.find(character) != std::wstring_view::npos;
          })) {
        return false;
      }
      auto stem = name.substr(0, name.find(L'.'));
      while (!stem.empty() && stem.back() == L' ') {
        stem.remove_suffix(1);
      }
      for (const std::wstring_view device : {L"CON", L"PRN", L"AUX", L"NUL", L"CONIN$", L"CONOUT$", L"CLOCK$"}) {
        if (equals_ordinal(stem, device)) {
          return false;
        }
      }
      constexpr auto device_digits = std::wstring_view {L"123456789\u00b9\u00b2\u00b3"};
      return !(stem.size() == 4 && (equals_ordinal(stem.substr(0, 3), L"COM") || equals_ordinal(stem.substr(0, 3), L"LPT")) && device_digits.find(stem.back()) != std::wstring_view::npos);
    }

    /** @brief Decode a network path and reject malformed UTF-8. */
    std::wstring decode(std::string_view name) {
      if (name.empty()) {
        return {};
      }
      if (name.size() > 32767) {
        throw error {error_code::invalid};
      }
      const auto bytes = static_cast<int>(name.size());
      const int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, name.data(), bytes, nullptr, 0);
      std::wstring result(count, L'\0');
      if (count == 0 || MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, name.data(), bytes, result.data(), count) != count) {
        throw error {error_code::invalid};
      }
      return result;
    }

    /** @brief Encode a Windows component only when its UTF-16 is valid. */
    std::optional<std::string> encode(std::wstring_view name) {
      const auto length = static_cast<int>(name.size());
      const int count = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, name.data(), length, nullptr, 0, nullptr, nullptr);
      std::string result(count, '\0');
      if (count == 0 || WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, name.data(), length, result.data(), count, nullptr, nullptr) != count) {
        return std::nullopt;
      }
      return result;
    }

    /** @brief Validate and split a path into components for individual native opens. */
    std::vector<std::wstring_view> components(std::wstring_view path, std::wstring_view separators) {
      std::vector<std::wstring_view> result;
      while (!path.empty()) {
        const auto separator = path.find_first_of(separators);
        const auto component = path.substr(0, separator);
        if (!valid_component(component) || !encode(component)) {
          throw error {error_code::invalid};
        }
        result.push_back(component);
        if (separator == std::wstring_view::npos) {
          break;
        }
        path.remove_prefix(separator + 1);
        if (path.empty()) {
          throw error {error_code::invalid};
        }
      }
      return result;
    }

    /** @brief Query typed metadata from a pinned handle. */
    template<typename T>
    T info(HANDLE handle, FILE_INFO_BY_HANDLE_CLASS kind) {
      T result {};
      if (!GetFileInformationByHandleEx(handle, kind, &result, sizeof(result))) {
        fail(GetLastError());
      }
      return result;
    }

    /** @brief Require a local disk object with no reparse behavior. */
    void verify_disk_handle(HANDLE handle) {
      if (GetFileType(handle) != FILE_TYPE_DISK || (info<FILE_ATTRIBUTE_TAG_INFO>(handle, FileAttributeTagInfo).FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT)) {
        throw error {error_code::forbidden};
      }
    }

    /** @brief Open or create one already-validated name relative to a pinned directory. */
    file_handle open_child(HANDLE parent, std::wstring_view name, ACCESS_MASK access, ULONG sharing, ULONG disposition, ULONG options) {
      const auto length = static_cast<USHORT>(name.size() * sizeof(wchar_t));
      UNICODE_STRING filename {length, length, const_cast<wchar_t *>(name.data())};
      OBJECT_ATTRIBUTES attributes {};
      InitializeObjectAttributes(&attributes, &filename, OBJ_CASE_INSENSITIVE, parent, nullptr);
      IO_STATUS_BLOCK status_block {};
      HANDLE handle = nullptr;
      const auto &api = native();
      const auto status = api.open(&handle, access | SYNCHRONIZE, &attributes, &status_block, nullptr, FILE_ATTRIBUTE_NORMAL, sharing, disposition, options | FILE_OPEN_REPARSE_POINT | FILE_SYNCHRONOUS_IO_NONALERT, nullptr, 0);
      if (status < 0) {
        fail(api.to_win32(status));
      }
      file_handle result {handle};
      verify_disk_handle(handle);
      return result;
    }

    /** @brief Recognize the separators permitted in a configured DOS drive path. */
    bool root_separator(wchar_t value) {
      return value == L'\\' || value == L'/';
    }

    /** @brief Resolve a mounted local drive letter without following network or DOS drive aliases. */
    bool local_volume_name(const wchar_t *drive, wchar_t (&volume)[MAX_PATH]) {
      const auto type = GetDriveTypeW(drive);
      return (type == DRIVE_FIXED || type == DRIVE_REMOVABLE || type == DRIVE_CDROM || type == DRIVE_RAMDISK) &&
             GetVolumeNameForVolumeMountPointW(drive, volume, MAX_PATH);
    }

    /** @brief Check whether a Windows object is the excluded directory. */
    bool is_private(std::uint64_t volume, const FILE_ID_128 &id, const FILE_ID_INFO *private_id) {
      return private_id && volume == private_id->VolumeSerialNumber &&
             std::ranges::equal(id.Identifier, private_id->FileId.Identifier);
    }

    /** @brief Prevent traversal into app data by directory identity, including alternate spellings. */
    void require_public(HANDLE directory, const FILE_ID_INFO *private_id) {
      if (private_id) {
        const auto id = info<FILE_ID_INFO>(directory, FileIdInfo);
        if (is_private(id.VolumeSerialNumber, id.FileId, private_id)) {
          throw error {error_code::forbidden};
        }
      }
    }

    /** @brief Pin the actual volume root and every directory up to the destination. */
    directory_chain open_directories(const std::filesystem::path &root, const std::vector<std::wstring_view> &relative, ACCESS_MASK final_access = 0, const FILE_ID_INFO *private_id = nullptr) {
      const std::wstring_view path = root.native();
      if (path.size() < 3 || !((path[0] >= L'A' && path[0] <= L'Z') || (path[0] >= L'a' && path[0] <= L'z')) || path[1] != L':' || !root_separator(path[2])) {
        throw error {error_code::invalid};
      }
      auto subpath = path.substr(3);
      if (!subpath.empty() && root_separator(subpath.back())) {
        subpath.remove_suffix(1);
        if (subpath.empty()) {
          throw error {error_code::invalid};
        }
      }
      auto names = components(subpath, L"\\/");
      names.insert(names.end(), relative.begin(), relative.end());

      const wchar_t drive[] {path[0], L':', L'\\', L'\0'};
      // A volume GUID names the mounted drive itself and avoids DOS device aliases.
      wchar_t volume[MAX_PATH] {};
      if (!local_volume_name(drive, volume)) {
        throw error {error_code::forbidden};
      }
      const auto handle = CreateFileW(volume, directory_access | (names.empty() ? final_access : 0), directory_sharing, nullptr, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
      if (handle == INVALID_HANDLE_VALUE) {
        fail(GetLastError());
      }
      file_handle volume_root {handle};
      verify_disk_handle(handle);
      require_public(handle, private_id);
      directory_chain result;
      result.reserve(names.size() + 1);
      result.push_back(std::move(volume_root));
      for (size_t index = 0; index < names.size(); ++index) {
        const auto access = directory_access | (index + 1 == names.size() ? final_access : 0);
        result.push_back(open_child(result.back().get(), names[index], access, directory_sharing, FILE_OPEN, FILE_DIRECTORY_FILE));
        require_public(result.back().get(), private_id);
      }
      return result;
    }

    /** @brief Keep the excluded directory stable during a browse or download request. */
    struct private_directory_guard {
      directory_chain handles;  ///< Pin the private directory and its ancestors.
      std::optional<FILE_ID_INFO> id;  ///< Private directory identity, if applicable.

      /** @brief Resolve the private directory once for this operation. */
      explicit private_directory_guard(const std::filesystem::path &path) {
        if (!path.empty()) {
          handles = open_directories(path, {});
          id = info<FILE_ID_INFO>(handles.back().get(), FileIdInfo);
        }
      }

      /** @brief Obtain the identity for traversal checks. */
      const FILE_ID_INFO *get() const {
        return id ? &*id : nullptr;
      }
    };

    /** @brief Append fixed-width hexadecimal bytes to an opaque revision string. */
    void append_hex(std::string &result, const auto &value) {
      constexpr auto digits = "0123456789abcdef";
      for (const auto byte : std::bit_cast<std::array<uint8_t, sizeof(value)>>(value)) {
        result.push_back(digits[byte >> 4]);
        result.push_back(digits[byte & 0xf]);
      }
    }

    /** @brief Identify a particular file and revision on its volume. */
    std::string revision(uint64_t serial, const FILE_ID_128 &id, uint64_t size, LARGE_INTEGER created, LARGE_INTEGER written, LARGE_INTEGER changed) {
      std::string result;
      result.reserve(112);
      append_hex(result, serial);
      append_hex(result, id.Identifier);
      append_hex(result, size);
      append_hex(result, created.QuadPart);
      append_hex(result, written.QuadPart);
      append_hex(result, changed.QuadPart);
      return result;
    }

    /** @brief Convert Windows 100-nanosecond timestamps into Unix milliseconds. */
    std::int64_t modified_unix_ms(LARGE_INTEGER written) {
      constexpr std::int64_t unix_epoch_ms = 11644473600000;
      return written.QuadPart / 10000 - unix_epoch_ms;
    }

    /** @brief Size and revision collected from a readable, single-link regular file. */
    struct file_revision {
      uint64_t size;  ///< Size observed on the open file handle.
      std::string version;  ///< Revision token observed on the open file handle.
    };

    /** @brief Read revision metadata and reject hard links and special files. */
    file_revision verify_file(HANDLE file) {
      const auto standard = info<FILE_STANDARD_INFO>(file, FileStandardInfo);
      const auto basic = info<FILE_BASIC_INFO>(file, FileBasicInfo);
      if (standard.Directory || standard.DeletePending || standard.NumberOfLinks != 1 || (basic.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT)) {
        throw error {error_code::forbidden};
      }
      const auto id = info<FILE_ID_INFO>(file, FileIdInfo);
      const auto size = static_cast<uint64_t>(standard.EndOfFile.QuadPart);
      return {size, revision(id.VolumeSerialNumber, id.FileId, size, basic.CreationTime, basic.LastWriteTime, basic.ChangeTime)};
    }

    /** @brief Set an absolute byte offset on a synchronous file handle. */
    void seek(HANDLE file, uint64_t offset) {
      LARGE_INTEGER position {};
      position.QuadPart = static_cast<LONGLONG>(offset);
      if (!SetFilePointerEx(file, position, nullptr, FILE_BEGIN)) {
        fail(GetLastError());
      }
    }

    /** @brief Recognize the upload UUID format before using it in a native path. */
    bool valid_upload_id(std::string_view id) {
      if (id.size() != 36) {
        return false;
      }
      constexpr auto hex = std::string_view {"0123456789abcdefABCDEF"};
      for (size_t index = 0; index < id.size(); ++index) {
        const bool separator = index == 8 || index == 13 || index == 18 || index == 23;
        if (separator ? id[index] != '-' : hex.find(id[index]) == std::string_view::npos) {
          return false;
        }
      }
      return true;
    }

    /** @brief Publish under a single name within the pinned inbox, with replacement disabled. */
    void rename_upload(HANDLE file, HANDLE inbox, std::wstring_view name) {
      struct {
        BOOLEAN replace;
        HANDLE directory;
        ULONG name_length;
        wchar_t name[max_component];
      } rename {};
      static_assert(offsetof(decltype(rename), name) == offsetof(FILE_RENAME_INFO, FileName));
      rename.directory = inbox;
      rename.name_length = static_cast<ULONG>(name.size() * sizeof(wchar_t));
      std::ranges::copy(name, rename.name);
      IO_STATUS_BLOCK status_block {};
      const auto &api = native();
      const auto status = api.set_info(file, &status_block, &rename, sizeof(rename), FileRenameInformation);
      if (status < 0) {
        fail(api.to_win32(status));
      }
    }
    std::optional<std::filesystem::path> known_folder_directory(REFKNOWNFOLDERID folder_id) {
      const auto initialized = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
      struct com_scope {
        HRESULT result;
        ~com_scope() {
          if (SUCCEEDED(result)) {
            CoUninitialize();
          }
        }
      } com {initialized};
      if (FAILED(initialized) && initialized != RPC_E_CHANGED_MODE) {
        return std::nullopt;
      }
      HANDLE user_token = nullptr;
      DWORD session_id = 0;
      if (ProcessIdToSessionId(GetCurrentProcessId(), &session_id) && session_id != 0) {
        if (!WTSQueryUserToken(session_id, &user_token)) {
          user_token = nullptr;
        }
      }
      const file_handle token_guard {user_token};
      PWSTR raw = nullptr;
      const auto result = SHGetKnownFolderPath(folder_id, KF_FLAG_DEFAULT, user_token, &raw);
      struct free_path {
        void operator()(wchar_t *path) const {
          CoTaskMemFree(path);
        }
      };
      const std::unique_ptr<wchar_t, free_path> path {raw};
      if (FAILED(result) || !path) {
        return std::nullopt;
      }
      const std::filesystem::path directory {path.get()};
      std::error_code ec;
      if (!directory.is_absolute() || !std::filesystem::is_directory(directory, ec)) {
        return std::nullopt;
      }
      return directory;
    }

    std::optional<std::filesystem::path> explorer_window_directory(HWND target_hwnd) {
      const auto initialized = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
      struct com_scope {
        HRESULT result;
        ~com_scope() {
          if (SUCCEEDED(result)) {
            CoUninitialize();
          }
        }
      } com {initialized};
      if (FAILED(initialized) && initialized != RPC_E_CHANGED_MODE) {
        return std::nullopt;
      }
      IShellWindows *shell_windows = nullptr;
      if (FAILED(CoCreateInstance(CLSID_ShellWindows, nullptr, CLSCTX_ALL, IID_IShellWindows, reinterpret_cast<void **>(&shell_windows))) || !shell_windows) {
        return std::nullopt;
      }
      struct com_release {
        void operator()(IUnknown *p) const {
          if (p) p->Release();
        }
      };
      std::unique_ptr<IShellWindows, com_release> sw_guard {shell_windows};
      long count = 0;
      if (FAILED(shell_windows->get_Count(&count)) || count <= 0) {
        return std::nullopt;
      }
      for (long i = 0; i < count; ++i) {
        VARIANT idx;
        VariantInit(&idx);
        idx.vt = VT_I4;
        idx.lVal = i;
        IDispatch *disp = nullptr;
        if (FAILED(shell_windows->Item(idx, &disp)) || !disp) {
          continue;
        }
        std::unique_ptr<IDispatch, com_release> disp_guard {disp};
        IWebBrowser2 *browser = nullptr;
        if (FAILED(disp->QueryInterface(IID_IWebBrowser2, reinterpret_cast<void **>(&browser))) || !browser) {
          continue;
        }
        std::unique_ptr<IWebBrowser2, com_release> browser_guard {browser};
        SHANDLE_PTR raw_hwnd = 0;
        if (FAILED(browser->get_HWND(&raw_hwnd)) || reinterpret_cast<HWND>(raw_hwnd) != target_hwnd) {
          continue;
        }
        IDispatch *doc_disp = nullptr;
        if (FAILED(browser->get_Document(&doc_disp)) || !doc_disp) {
          continue;
        }
        std::unique_ptr<IDispatch, com_release> doc_guard {doc_disp};
        IShellFolderViewDual *view = nullptr;
        if (FAILED(doc_disp->QueryInterface(IID_IShellFolderViewDual, reinterpret_cast<void **>(&view))) || !view) {
          continue;
        }
        std::unique_ptr<IShellFolderViewDual, com_release> view_guard {view};
        Folder *folder = nullptr;
        if (FAILED(view->get_Folder(&folder)) || !folder) {
          continue;
        }
        std::unique_ptr<Folder, com_release> folder_guard {folder};
        Folder2 *folder2 = nullptr;
        if (FAILED(folder->QueryInterface(IID_Folder2, reinterpret_cast<void **>(&folder2))) || !folder2) {
          continue;
        }
        std::unique_ptr<Folder2, com_release> folder2_guard {folder2};
        FolderItem *self_item = nullptr;
        if (FAILED(folder2->get_Self(&self_item)) || !self_item) {
          continue;
        }
        std::unique_ptr<FolderItem, com_release> item_guard {self_item};
        BSTR bstr_path = nullptr;
        if (FAILED(self_item->get_Path(&bstr_path)) || !bstr_path) {
          continue;
        }
        std::filesystem::path candidate {std::wstring_view {bstr_path, SysStringLen(bstr_path)}};
        SysFreeString(bstr_path);
        std::error_code ec;
        if (candidate.is_absolute() && std::filesystem::is_directory(candidate, ec)) {
          return candidate;
        }
      }
      return std::nullopt;
    }
    struct helper_endpoint {
      int port = 0;
      std::string token;
      std::filesystem::path desktop;
      std::filesystem::path downloads;
      std::filesystem::path documents;
    };

    std::filesystem::path utf8_to_fs_path(const std::string &text) {
      if (text.empty()) return {};
      return std::filesystem::path {
        std::u8string(reinterpret_cast<const char8_t *>(text.data()), text.size())
      };
    }

    std::string fs_path_to_utf8(const std::filesystem::path &p) {
      const auto u8 = p.u8string();
      return std::string(reinterpret_cast<const char *>(u8.data()), u8.size());
    }

    std::optional<helper_endpoint> load_helper_endpoint(const std::filesystem::path &state_file) {
      if (state_file.empty()) return std::nullopt;
      std::ifstream in {state_file, std::ios::binary};
      if (!in) return std::nullopt;
      std::string raw(8192, '\0');
      in.read(raw.data(), static_cast<std::streamsize>(raw.size()));
      raw.resize(static_cast<size_t>(in.gcount()));
      if (raw.empty()) return std::nullopt;
      try {
        const auto doc = nlohmann::json::parse(raw);
        if (!doc.is_object()) return std::nullopt;
        helper_endpoint ep;
        if (doc.contains("port") && doc["port"].is_number_integer()) {
          ep.port = doc["port"].get<int>();
        }
        if (doc.contains("token") && doc["token"].is_string()) {
          ep.token = doc["token"].get<std::string>();
        }
        if (doc.contains("desktop") && doc["desktop"].is_string()) {
          ep.desktop = utf8_to_fs_path(doc["desktop"].get<std::string>());
        }
        if (doc.contains("downloads") && doc["downloads"].is_string()) {
          ep.downloads = utf8_to_fs_path(doc["downloads"].get<std::string>());
        }
        if (doc.contains("documents") && doc["documents"].is_string()) {
          ep.documents = utf8_to_fs_path(doc["documents"].get<std::string>());
        }
        return ep;
      } catch (...) {
        return std::nullopt;
      }
    }

    std::optional<nlohmann::json> post_session_drop_helper(
      const std::filesystem::path &state_file,
      std::string_view endpoint_path,
      const nlohmann::json &payload
    ) {
      const auto ep = load_helper_endpoint(state_file);
      if (!ep || ep->port <= 0 || ep->port > 65535 || ep->token.empty()) {
        return std::nullopt;
      }
      static const bool wsa_ready = [] {
        WSADATA wsa {};
        return WSAStartup(MAKEWORD(2, 2), &wsa) == 0;
      }();
      if (!wsa_ready) return std::nullopt;

      SOCKET sock = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
      if (sock == INVALID_SOCKET) return std::nullopt;
      struct socket_guard {
        SOCKET s;
        ~socket_guard() {
          if (s != INVALID_SOCKET) closesocket(s);
        }
      } guard {sock};

      const DWORD send_timeout = 1500;
      const DWORD recv_timeout = 2500;
      setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, reinterpret_cast<const char *>(&send_timeout), sizeof(send_timeout));
      setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, reinterpret_cast<const char *>(&recv_timeout), sizeof(recv_timeout));

      sockaddr_in addr {};
      addr.sin_family = AF_INET;
      addr.sin_port = htons(static_cast<u_short>(ep->port));
      addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
      if (connect(sock, reinterpret_cast<const sockaddr *>(&addr), sizeof(addr)) != 0) {
        return std::nullopt;
      }

      const std::string body = payload.dump();
      std::string req;
      req.reserve(256 + body.size());
      req += "POST ";
      req += endpoint_path;
      req += " HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nX-QLink-Helper-Token: ";
      req += ep->token;
      req += "\r\nContent-Length: ";
      req += std::to_string(body.size());
      req += "\r\nConnection: close\r\n\r\n";
      req += body;

      size_t sent = 0;
      while (sent < req.size()) {
        const int n = send(sock, req.data() + sent, static_cast<int>(req.size() - sent), 0);
        if (n <= 0) return std::nullopt;
        sent += static_cast<size_t>(n);
      }

      std::string resp;
      resp.reserve(1024);
      char buf[1024];
      while (resp.size() < 16384) {
        const int n = recv(sock, buf, sizeof(buf), 0);
        if (n <= 0) break;
        resp.append(buf, static_cast<size_t>(n));
      }
      const auto sep = resp.find("\r\n\r\n");
      if (sep == std::string::npos) return std::nullopt;
      const std::string_view status_line {resp.data(), std::min(resp.find("\r\n"), sep)};
      if (status_line.find(" 200 ") == std::string_view::npos && !status_line.ends_with(" 200")) {
        return std::nullopt;
      }
      try {
        return nlohmann::json::parse(resp.substr(sep + 4));
      } catch (...) {
        return std::nullopt;
      }
    }
  }  // namespace

  error::error(error_code code):
      std::runtime_error {"File transfer storage error"},
      code {code} {
  }

  std::vector<std::filesystem::path> local_drive_roots() {
    std::vector<std::filesystem::path> result;
    const auto drives = GetLogicalDrives();
    for (unsigned int bit = 0; bit < 26; ++bit) {
      if (drives & (1UL << bit)) {
        const wchar_t drive[] {static_cast<wchar_t>(L'A' + bit), L':', L'\\', L'\0'};
        wchar_t volume[MAX_PATH] {};
        if (local_volume_name(drive, volume)) {
          result.emplace_back(drive);
        }
      }
    }
    return result;
  }

  std::optional<std::filesystem::path> downloads_directory() {
    return known_folder_directory(FOLDERID_Downloads);
  }

  std::optional<std::filesystem::path> desktop_directory() {
    return known_folder_directory(FOLDERID_Desktop);
  }

  user_quick_folders read_session_quick_folders(const std::filesystem::path &helper_state_file) {
    user_quick_folders out;
    if (const auto ep = load_helper_endpoint(helper_state_file)) {
      std::error_code ec;
      if (!ep->desktop.empty() && std::filesystem::is_directory(ep->desktop, ec)) out.desktop = ep->desktop;
      ec.clear();
      if (!ep->downloads.empty() && std::filesystem::is_directory(ep->downloads, ec)) out.downloads = ep->downloads;
      ec.clear();
      if (!ep->documents.empty() && std::filesystem::is_directory(ep->documents, ec)) out.documents = ep->documents;
    }
    return out;
  }

  std::optional<drop_target_result> resolve_drop_directory(double norm_x, double norm_y, const std::filesystem::path &helper_state_file) {
    // 1. Prefer Session 1 interactive QLink desktop helper (solves Session 0 service isolation)
    if (!helper_state_file.empty()) {
      if (auto reply = post_session_drop_helper(
            helper_state_file,
            "/resolve-drop",
            {{"norm_x", norm_x}, {"norm_y", norm_y}}
          )) {
        if (reply->value("ok", false) && reply->contains("directory") && (*reply)["directory"].is_string()) {
          const auto dir = utf8_to_fs_path((*reply)["directory"].get<std::string>());
          std::error_code ec;
          if (dir.is_absolute() && std::filesystem::is_directory(dir, ec)) {
            return drop_target_result {
              dir,
              reply->value("fallback_to_clipboard", false),
              reply->value("kind", std::string {"desktop"}),
              reply->value("label", std::string {"Desktop"})
            };
          }
        }
      }
    }

    // 2. Fallback: in-process Win32 resolution (works when Sunshine runs in interactive session)
    const double cx = std::clamp(norm_x, 0.0, 1.0);
    const double cy = std::clamp(norm_y, 0.0, 1.0);
    const int vx = GetSystemMetrics(SM_XVIRTUALSCREEN);
    const int vy = GetSystemMetrics(SM_YVIRTUALSCREEN);
    const int vw = GetSystemMetrics(SM_CXVIRTUALSCREEN);
    const int vh = GetSystemMetrics(SM_CYVIRTUALSCREEN);
    if (vw > 0 && vh > 0) {
      const POINT pt {
        vx + static_cast<LONG>(cx * static_cast<double>(vw - 1)),
        vy + static_cast<LONG>(cy * static_cast<double>(vh - 1)),
      };
      if (HWND hit = WindowFromPoint(pt)) {
        HWND root = GetAncestor(hit, GA_ROOT);
        if (!root) root = hit;
        wchar_t cls[128] {};
        const int len = GetClassNameW(root, cls, static_cast<int>(std::size(cls)));
        const std::wstring_view class_name {cls, len > 0 ? static_cast<size_t>(len) : 0};
        if (class_name == L"CabinetWClass" || class_name == L"ExploreWClass") {
          if (auto dir = explorer_window_directory(root)) {
            const auto label = fs_path_to_utf8(dir->filename());
            return drop_target_result {std::move(*dir), false, "explorer", label.empty() ? "Folder" : label};
          }
        }
        if (class_name == L"Progman" || class_name == L"WorkerW") {
          if (auto desk = desktop_directory()) {
            return drop_target_result {std::move(*desk), false, "desktop", "Desktop"};
          }
        }
        if (auto desk = desktop_directory()) {
          return drop_target_result {std::move(*desk), true, "clipboard_fallback", "Desktop"};
        }
      }
    }
    if (auto desk = desktop_directory()) {
      return drop_target_result {std::move(*desk), false, "desktop", "Desktop"};
    }
    return std::nullopt;
  }

  void copy_file_to_clipboard(const std::filesystem::path &file_path, std::string_view batch_id, const std::filesystem::path &helper_state_file) {
    if (!helper_state_file.empty() && !file_path.empty()) {
      nlohmann::json payload = {
        {"paths", nlohmann::json::array({fs_path_to_utf8(file_path)})}
      };
      if (!batch_id.empty()) {
        payload["batch_id"] = std::string {batch_id};
      }
      if (auto reply = post_session_drop_helper(helper_state_file, "/clipboard-files", payload)) {
        if (reply->value("ok", false)) {
          return;
        }
      }
    }

    const std::wstring wpath = file_path.wstring();
    if (wpath.empty()) return;
    const size_t bytes = sizeof(DROPFILES) + (wpath.size() + 2) * sizeof(wchar_t);
    HGLOBAL mem = GlobalAlloc(GHND, bytes);
    if (!mem) return;
    auto *df = static_cast<DROPFILES *>(GlobalLock(mem));
    if (!df) {
      GlobalFree(mem);
      return;
    }
    df->pFiles = sizeof(DROPFILES);
    df->fWide = TRUE;
    auto *dst = reinterpret_cast<wchar_t *>(reinterpret_cast<std::byte *>(df) + sizeof(DROPFILES));
    std::ranges::copy(wpath, dst);
    dst[wpath.size()] = L'\0';
    dst[wpath.size() + 1] = L'\0';
    GlobalUnlock(mem);

    if (!OpenClipboard(nullptr)) {
      GlobalFree(mem);
      return;
    }
    EmptyClipboard();
    if (!SetClipboardData(CF_HDROP, mem)) {
      GlobalFree(mem);
    }
    CloseClipboard();
  }

  page list(const std::filesystem::path &root, std::string_view relative, uint64_t offset, size_t limit, const std::filesystem::path &private_directory) {
    if (limit == 0) {
      throw error {error_code::invalid};
    }
    const auto path = decode(relative);
    const private_directory_guard private_scope {private_directory};
    const auto directories = open_directories(root, components(path, L"/"), FILE_LIST_DIRECTORY, private_scope.get());
    const auto directory = directories.back().get();
    const auto serial = info<FILE_ID_INFO>(directory, FileIdInfo).VolumeSerialNumber;
    alignas(FILE_ID_EXTD_DIR_INFO) std::array<std::byte, 16384> buffer;
    uint64_t skipped = 0;
    page result;
    while (GetFileInformationByHandleEx(directory, FileIdExtdDirectoryInfo, buffer.data(), static_cast<DWORD>(buffer.size()))) {
      const auto *record = reinterpret_cast<const FILE_ID_EXTD_DIR_INFO *>(buffer.data());
      while (true) {
        const auto attributes = record->FileAttributes;
        const std::wstring_view name {record->FileName, record->FileNameLength / sizeof(wchar_t)};
        if ((attributes & FILE_ATTRIBUTE_REPARSE_POINT) == 0 && valid_component(name) &&
            !is_private(serial, record->FileId, private_scope.get())) {
          if (auto encoded = encode(name)) {
            if (skipped < offset) {
              ++skipped;
            } else {
              if (result.entries.size() == limit) {
                result.next_offset = offset + limit;
                return result;
              }
              const bool is_directory = (attributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
              const auto size = is_directory ? 0 : static_cast<uint64_t>(record->EndOfFile.QuadPart);
              result.entries.push_back({
                std::move(*encoded),
                is_directory,
                size,
                is_directory ? std::string {} : revision(serial, record->FileId, size, record->CreationTime, record->LastWriteTime, record->ChangeTime),
                modified_unix_ms(record->LastWriteTime),
              });
            }
          }
        }
        if (record->NextEntryOffset == 0) {
          break;
        }
        record = reinterpret_cast<const FILE_ID_EXTD_DIR_INFO *>(reinterpret_cast<const std::byte *>(record) + record->NextEntryOffset);
      }
    }
    const auto query_error = GetLastError();
    if (query_error != ERROR_NO_MORE_FILES) {
      fail(query_error);
    }
    return result;
  }

  download read(const std::filesystem::path &root, std::string_view relative, uint64_t offset, size_t limit, std::string_view version, const std::filesystem::path &private_directory) {
    const auto path = decode(relative);
    auto parts = components(path, L"/");
    if (parts.empty() || limit == 0 || limit > MAXDWORD) {
      throw error {error_code::invalid};
    }
    const auto filename = parts.back();
    parts.pop_back();
    const private_directory_guard private_scope {private_directory};
    const auto directories = open_directories(root, parts, 0, private_scope.get());
    const auto file = open_child(directories.back().get(), filename, FILE_READ_DATA | FILE_READ_ATTRIBUTES, FILE_SHARE_READ, FILE_OPEN, 0);
    auto metadata = verify_file(file.get());
    if (!version.empty() && metadata.version != version) {
      throw error {error_code::changed};
    }
    if (offset > metadata.size) {
      throw error {error_code::invalid};
    }
    const auto count = static_cast<DWORD>((std::min)(metadata.size - offset, static_cast<uint64_t>(limit)));
    std::string bytes(count, '\0');
    if (count != 0) {
      seek(file.get(), offset);
      DWORD received = 0;
      if (!ReadFile(file.get(), bytes.data(), count, &received, nullptr)) {
        fail(GetLastError());
      }
      if (received != count || verify_file(file.get()).version != metadata.version) {
        throw error {error_code::changed};
      }
    }
    return {std::move(bytes), metadata.size, std::move(metadata.version)};
  }

  /** @brief Directory handles outlive the exclusive staged file handle. */
  struct upload::impl {
    std::wstring destination;  ///< Validated leaf name for the commit.
    std::filesystem::path full_destination;  ///< Full destination path on disk.
    directory_chain directories;  ///< Pins the target directory and its ancestors.
    file_handle file;  ///< Exclusive, delete-on-close staged file.
    uint64_t size = 0;  ///< Number of successfully staged bytes.
  };

  upload::upload(const std::filesystem::path &inbox, std::string_view name, std::string_view id, std::string_view relative_dir) {
    auto destination = decode(name);
    if (!valid_component(destination) || !valid_upload_id(id)) {
      throw error {error_code::invalid};
    }
    auto directories = open_directories(inbox, {}, FILE_ADD_FILE | FILE_ADD_SUBDIRECTORY);
    std::filesystem::path full_dir = inbox;
    if (!relative_dir.empty()) {
      const auto decoded_rel = decode(relative_dir);
      const auto sub_parts = components(decoded_rel, L"\\/");
      for (const auto &part : sub_parts) {
        directories.push_back(open_child(
          directories.back().get(),
          part,
          directory_access | FILE_ADD_FILE | FILE_ADD_SUBDIRECTORY,
          directory_sharing,
          FILE_OPEN_IF,
          FILE_DIRECTORY_FILE
        ));
        full_dir /= std::wstring {part};
      }
    }
    const auto staging_name = std::wstring {stage_prefix} + decode(id);
    auto file = open_child(directories.back().get(), staging_name, FILE_WRITE_DATA | FILE_READ_ATTRIBUTES | DELETE, 0, FILE_CREATE, FILE_NON_DIRECTORY_FILE | FILE_DELETE_ON_CLOSE);
    data = std::make_unique<impl>(std::move(destination), full_dir / destination, std::move(directories), std::move(file));
  }

  std::filesystem::path upload::final_path() const {
    return data ? data->full_destination : std::filesystem::path {};
  }

  upload::~upload() = default;

  void upload::append(uint64_t offset, std::string_view content) {
    if (!data || offset != data->size || content.size() > MAXDWORD || content.size() > (std::numeric_limits<LONGLONG>::max)() - offset) {
      throw error {error_code::invalid};
    }
    if (content.empty()) {
      return;
    }
    const auto file = data->file.get();
    seek(file, offset);
    DWORD written = 0;
    const bool success = WriteFile(file, content.data(), static_cast<DWORD>(content.size()), &written, nullptr);
    if (!success || written != content.size()) {
      const auto write_error = success ? ERROR_WRITE_FAULT : GetLastError();
      FILE_END_OF_FILE_INFO eof {};
      eof.EndOfFile.QuadPart = static_cast<LONGLONG>(offset);
      SetFileInformationByHandle(file, FileEndOfFileInfo, &eof, sizeof(eof));
      fail(write_error);
    }
    data->size += written;
  }

  void upload::commit() {
    if (!data) {
      throw error {error_code::invalid};
    }
    const auto file = data->file.get();
    if (!FlushFileBuffers(file)) {
      fail(GetLastError());
    }
    rename_upload(file, data->directories.back().get(), data->destination);

    // Only disarm automatic deletion after the complete file has been renamed.
    FILE_DISPOSITION_INFO_EX disposition {FILE_DISPOSITION_FLAG_ON_CLOSE};
    if (!SetFileInformationByHandle(file, FileDispositionInfoEx, &disposition, sizeof(disposition))) {
      fail(GetLastError());
    }
    data.reset();
  }
}  // namespace file_transfer::storage
