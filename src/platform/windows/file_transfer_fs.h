/**
 * @file src/platform/windows/file_transfer_fs.h
 * @brief Windows filesystem operations for authorized file transfers.
 */
#pragma once

// standard includes
#include <cstdint>
#include <filesystem>
#include <memory>
#include <optional>
#include <stdexcept>
#include <string>
#include <string_view>
#include <vector>

namespace file_transfer::storage {
  /** @brief Storage failures that can be reported without disclosing local paths. */
  enum class error_code {
    invalid,  ///< Invalid path, range, or operation.
    not_found,  ///< The requested file or directory does not exist.
    forbidden,  ///< Access denied or the path is unsafe to open.
    changed,  ///< The requested file revision no longer matches.
    conflict,  ///< The upload would overwrite an existing file.
    io,  ///< Other filesystem failure.
  };

  /** @brief A filesystem failure with a client-safe category. */
  class error: public std::runtime_error {
  public:
    /**
     * @brief Report a filesystem failure without including its path.
     * @param code Category of the failure.
     */
    error(error_code code);

    const error_code code;  ///< Failure category.
  };

  /** @brief One child in a directory listing. */
  struct entry {
    std::string name;  ///< UTF-8 child name.
    bool directory;  ///< Whether the child is a directory.
    uint64_t size;  ///< File size in bytes, or zero for a directory.
    std::string version;  ///< Opaque revision of a regular file.
    std::int64_t modified_unix_ms = 0;  ///< Last modification time in Unix milliseconds.
  };

  /** @brief A bounded directory listing and its continuation offset. */
  struct page {
    std::vector<entry> entries;  ///< Requested children in enumeration order.
    std::optional<uint64_t> next_offset;  ///< Offset of the next page, if present.
  };

  /** @brief Return the drive-letter roots of mounted local volumes. */
  std::vector<std::filesystem::path> local_drive_roots();

  /**
   * @brief Return the signed-in user's configured Windows Downloads folder.
   *
   * The folder may be redirected to another volume. It is only reported when the
   * path is absolute and currently exists as a directory.
   *
   * @return Absolute path, or an empty optional when the folder is unavailable.
   */
  std::optional<std::filesystem::path> downloads_directory();

  /** @brief Return the signed-in user's Windows Desktop folder if available. */
  std::optional<std::filesystem::path> desktop_directory();

  /** @brief Result of resolving a remote screen drop coordinate to a local directory. */
  struct drop_target_result {
    std::filesystem::path directory;  ///< Destination directory on the host.
    bool fallback_to_clipboard = false;  ///< True when dropped on a non-Explorer app window.
    std::string kind;  ///< "explorer", "desktop", or "clipboard_fallback".
    std::string label;  ///< Client-safe destination folder display name.
  };

  /** @brief Interactive Session 1 user quick-jump folders reported by the desktop helper. */
  struct user_quick_folders {
    std::filesystem::path desktop;
    std::filesystem::path downloads;
    std::filesystem::path documents;
  };

  /** @brief Read Session 1 user Desktop/Downloads/Documents paths from helper state file when present. */
  user_quick_folders read_session_quick_folders(const std::filesystem::path &helper_state_file = {});

  /**
   * @brief Resolve normalized screen coordinates (0.0..1.0) to an open Explorer folder or Desktop.
   */
  std::optional<drop_target_result> resolve_drop_directory(double norm_x, double norm_y, const std::filesystem::path &helper_state_file = {});

  /** @brief Copy a committed file path to the Windows clipboard as CF_HDROP. */
  void copy_file_to_clipboard(const std::filesystem::path &file_path, std::string_view batch_id = {}, const std::filesystem::path &helper_state_file = {});

  /**
   * @brief Enumerate children of an authorized Windows directory.
   * @param root Absolute, local path configured by the host.
   * @param relative UTF-8 path beneath the root with slash separators, or empty for the root.
   * @param offset Number of visible children to skip.
   * @param limit Maximum number of children to return.
   * @param private_directory Host-owned directory excluded from browsing, if supplied.
   * @return A listing page with a continuation if more entries exist.
   */
  page list(const std::filesystem::path &root, std::string_view relative, uint64_t offset, size_t limit, const std::filesystem::path &private_directory = {});

  /** @brief A byte range with information identifying the source file. */
  struct download {
    std::string bytes;  ///< Bytes from the requested range.
    uint64_t size;  ///< Full file size in bytes.
    std::string version;  ///< Opaque revision of the file.
  };

  /**
   * @brief Read a range from a regular file under an authorized Windows directory.
   * @param root Absolute, local path configured by the host.
   * @param relative UTF-8 path to the file, with slash separators.
   * @param offset Byte offset from which to start reading.
   * @param limit Maximum number of bytes to read.
   * @param version Expected file revision, or empty to accept the current revision.
   * @param private_directory Host-owned directory excluded from downloads, if supplied.
   * @return File bytes and corresponding metadata.
   */
  download read(const std::filesystem::path &root, std::string_view relative, uint64_t offset, size_t limit, std::string_view version, const std::filesystem::path &private_directory = {});

  /** @brief A pending upload in a pinned inbox directory. */
  class upload {
  public:
    /**
     * @brief Create an exclusive pending file in an authorized inbox.
     * @param inbox Absolute, local path configured by the host.
     * @param name Destination UTF-8 file name.
     * @param id Random upload UUID used for the private staging name.
     */
    upload(const std::filesystem::path &inbox, std::string_view name, std::string_view id, std::string_view relative_dir = {});

    /** @brief Return the full destination path where the file will be published on commit. */
    std::filesystem::path final_path() const;

    /** @brief Close the pending file and discard any unpublished data. */
    ~upload();
    upload(const upload &) = delete;
    upload &operator=(const upload &) = delete;

    /**
     * @brief Append sequential data to the pending file.
     * @param offset Expected byte offset, which must match the staged length.
     * @param data Bytes to append.
     */
    void append(uint64_t offset, std::string_view data);

    /** @brief Flush and publish the complete file without replacing another file. */
    void commit();

  private:
    struct impl;  ///< Native handles and pending upload state.
    std::unique_ptr<impl> data;  ///< Owns staged file and pinned directories.
  };
}  // namespace file_transfer::storage
