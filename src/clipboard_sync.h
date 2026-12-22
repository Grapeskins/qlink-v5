/**
 * @file src/clipboard_sync.h
 * @brief Bidirectional UTF-8 clipboard synchronization service for paired active streams.
 */
#pragma once

// standard includes
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>
#include <vector>

namespace clipboard_sync {
  inline constexpr std::size_t MAX_TEXT_BYTES = 1048576;  ///< Maximum UTF-8 decoded clipboard text size (1 MiB).
  inline constexpr std::size_t MAX_IMAGE_BYTES = 8 * 1024 * 1024;  ///< Maximum raw clipboard image size (8 MiB).
  inline constexpr std::size_t MAX_FILES_TOTAL_BYTES = 8 * 1024 * 1024;  ///< Maximum total size of copied files (8 MiB).
  inline constexpr std::size_t MAX_REQUEST_BODY_BYTES = 16 * 1024 * 1024;  ///< Maximum raw JSON request body size on PUT (16 MiB).
  inline constexpr int PROTOCOL_VERSION = 1;  ///< SideLantern clipboard sync protocol version.
  inline constexpr std::string_view MIME_TYPE = "text/plain; charset=utf-8";  ///< MIME type advertised for UTF-8 clipboard payloads.

  using query_t = std::multimap<std::string, std::string, std::less<>>;  ///< Decoded URL query parameters.

  /**
   * @brief Outcome of reading text from the host operating system clipboard.
   */
  struct read_result_t {
    /**
     * @brief Status classification of an OS clipboard read attempt.
     */
    enum class status_e {
      ok,  ///< Valid UTF-8 text was read within the configured byte limit.
      empty,  ///< Clipboard is empty or holds non-text content.
      concealed,  ///< Clipboard holds sensitive or transient data that must not be read.
      too_large,  ///< Clipboard text exceeds the maximum allowed byte length.
      unavailable  ///< Host clipboard could not be accessed at this moment.
    };

    status_e status {status_e::empty};  ///< Classification of the read outcome.
    std::string text;  ///< UTF-8 text when `status == status_e::ok`.
  };

  /**
   * @brief One file payload carried by full-format clipboard synchronization.
   */
  struct clipboard_file_t {
    std::string name;  ///< Sanitized filename (basename only, no path separators).
    std::string bytes;  ///< Raw file content bytes.
  };

  /**
   * @brief Outcome of reading rich (image or files) content from the OS clipboard.
   */
  struct rich_read_result_t {
    enum class kind_e {
      none,
      image,
      files,
    };

    read_result_t::status_e status {read_result_t::status_e::empty};
    kind_e kind {kind_e::none};
    std::string mime;  ///< `"image/png"` or `"image/bmp"` when `kind == kind_e::image`.
    std::string image_bytes;  ///< Raw PNG or BMP bytes when `kind == kind_e::image`.
    std::vector<clipboard_file_t> files;  ///< File payloads when `kind == kind_e::files`.
  };

  /**
   * @brief Outcome of writing text to the host operating system clipboard.
   */
  struct write_result_t {
    bool ok {false};  ///< True when the OS clipboard was updated.
    uint64_t change_count {0};  ///< Post-write OS clipboard sequence/change counter.
  };

  /**
   * @brief Injectable host operating system clipboard backend for production and deterministic unit tests.
   */
  class os_backend {
  public:
    /**
     * @brief Destroy the OS clipboard backend.
     */
    virtual ~os_backend() = default;

    /**
     * @brief Return the current OS clipboard change or sequence counter.
     *
     * @return Monotonic OS clipboard change counter.
     */
    virtual uint64_t change_count() = 0;

    /**
     * @brief Read UTF-8 text from the OS clipboard, respecting concealed/transient markers.
     *
     * @param max_bytes Maximum allowed UTF-8 byte length.
     * @return Classified read outcome without exposing concealed items.
     */
    virtual read_result_t read_text(std::size_t max_bytes) = 0;

    /**
     * @brief Replace the OS clipboard contents with UTF-8 text.
     *
     * @param text Validated UTF-8 text to place on the clipboard.
     * @return Write status and the post-write OS change counter.
     */
    virtual write_result_t write_text(std::string_view text) = 0;

    /**
     * @brief Read image (PNG/DIB) or copied files (CF_HDROP) from the OS clipboard when no text is present.
     */
    virtual rich_read_result_t read_rich(std::size_t /*max_image_bytes*/, std::size_t /*max_files_bytes*/) {
      return {};
    }

    /**
     * @brief Write an image (PNG and/or DIB) to the OS clipboard.
     */
    virtual write_result_t write_image(std::string_view /*png_bytes*/, std::string_view /*dib_bytes*/) {
      return {false, 0};
    }

    /**
     * @brief Write copied files to a temporary staging directory and place them on the OS clipboard (`CF_HDROP`).
     */
    virtual write_result_t write_files(const std::vector<clipboard_file_t> & /*files*/, uint64_t /*revision*/) {
      return {false, 0};
    }
  };

  /**
   * @brief Transport-independent HTTP reply produced by the clipboard service.
   */
  struct reply_t {
    int status {200};  ///< HTTP status code.
    std::string body;  ///< UTF-8 JSON body, or empty for 304 Not Modified.
    std::map<std::string, std::string> headers;  ///< Response headers to send with the reply.
  };

  /**
   * @brief Compute the 64-character lowercase hexadecimal SHA-256 digest of a byte sequence.
   *
   * @param data Input bytes to hash.
   * @return 64-character lowercase hexadecimal SHA-256 digest.
   */
  [[nodiscard]] std::string sha256_hex(std::string_view data);

  /**
   * @brief Validate that a byte sequence is well-formed UTF-8 with no embedded NUL bytes.
   *
   * @param text Byte sequence to validate.
   * @return True when `text` is strictly valid UTF-8 and contains no `'\0'` bytes.
   */
  [[nodiscard]] bool is_valid_utf8_without_nul(std::string_view text);

  /**
   * @brief Create the host platform's native OS clipboard backend (or a safe unavailable stub).
   *
   * @return Shared pointer to the platform clipboard backend.
   */
  [[nodiscard]] std::shared_ptr<os_backend> make_platform_backend();

  /**
   * @brief Build a standard `403 Forbidden` reply indicating host clipboard sync is disabled.
   *
   * @return Transport-independent HTTP 403 reply with `Cache-Control: no-store`.
   */
  [[nodiscard]] reply_t disabled_reply();

  /**
   * @brief Serialized clipboard synchronization service shared by paired HTTPS routes.
   */
  class service {
  public:
    /**
     * @brief Construct a clipboard synchronization service backed by the given OS adapter.
     *
     * @param backend OS clipboard adapter; uses a safe unavailable stub if null.
     * @param initial_enabled Initial host clipboard synchronization toggle state.
     */
    explicit service(std::shared_ptr<os_backend> backend, bool initial_enabled = true);

    /**
     * @brief Atomically update whether host clipboard synchronization is enabled.
     *
     * Acquires the service mutex before updating the toggle so no concurrent `handle_get()`
     * or `handle_put()` can touch the OS clipboard or re-populate the cache after disabling.
     * When disabling, cached text and hashes are scrubbed via `OPENSSL_cleanse()`.
     *
     * @param enabled True to enable host clipboard sync; false to disable and scrub cache.
     */
    void set_enabled(bool enabled);

    /**
     * @brief Read the current host clipboard synchronization toggle state atomically.
     *
     * @return True when host clipboard synchronization is currently enabled.
     */
    [[nodiscard]] bool is_enabled() const;

    /**
     * @brief Handle `GET /sidelantern/v1/clipboard` for an authenticated paired client.
     *
     * Re-checks the live enabled flag while holding the service mutex before refreshing from
     * the OS clipboard backend, returning `403 clipboard_disabled` without touching the OS
     * clipboard when disabled.
     *
     * @param query Decoded URL query parameters (`since`, `meta_only`).
     * @param has_active_stream Whether the authenticated client currently owns an active stream.
     * @return HTTP reply with exact status code, headers, and JSON body (or empty body on 304).
     */
    [[nodiscard]] reply_t handle_get(const query_t &query, bool has_active_stream);

    /**
     * @brief Handle `PUT /sidelantern/v1/clipboard` for an authenticated paired client.
     *
     * Re-checks the live enabled flag while holding the service mutex before refreshing or
     * writing to the OS clipboard backend, returning `403 clipboard_disabled` without touching
     * the OS clipboard when disabled.
     *
     * @param content_type Value of the request `Content-Type` header, if present.
     * @param body Raw HTTP request body.
     * @param has_active_stream Whether the authenticated client currently owns an active stream.
     * @return HTTP reply with exact status code, headers, and JSON body.
     */
    [[nodiscard]] reply_t handle_put(std::string_view content_type, std::string_view body, bool has_active_stream);

    /**
     * @brief Clear the in-memory clipboard text and hash cache without touching the OS clipboard.
     *
     * Scrubs cached clipboard text via `OPENSSL_cleanse()` while keeping the revision counter
     * strictly monotonic.
     */
    void clear_cache();

  private:
    /**
     * @brief Scrub and reset cached clipboard state while `mutex_` is held.
     */
    void clear_cache_locked();

    /**
     * @brief Refresh cached clipboard state from the OS backend while `mutex_` is held.
     */
    void refresh_locked();

    std::shared_ptr<os_backend> backend_;  ///< Injected or native OS clipboard backend.
    std::mutex mutex_;  ///< Serializes OS clipboard access, live toggle updates, and cache updates.
    std::atomic<bool> enabled_ {true};  ///< Live host clipboard sync toggle synchronized under `mutex_`.
    bool initialized_ {false};  ///< Whether `last_os_change_count_` has been initialized from the backend.
    uint64_t last_os_change_count_ {0};  ///< Last observed OS clipboard change counter.
    uint64_t revision_ {0};  ///< Monotonic host clipboard revision counter.
    bool has_text_ {false};  ///< Whether `current_text_` currently holds valid non-concealed text.
    std::string current_text_;  ///< Cached UTF-8 clipboard text (never logged).
    std::string current_hash_;  ///< Cached SHA-256 hex digest of active clipboard content.
    std::string current_kind_ {"none"};  ///< Active clipboard kind (`"none"`, `"text"`, `"image"`, `"files"`).
    std::string current_mime_;  ///< MIME type for active image payload.
    std::string current_image_b64_;  ///< Cached base64-encoded image payload.
    std::vector<std::pair<std::string, std::string>> current_files_b64_;  ///< Cached `(name, base64)` file payloads.
  };

  /**
   * @brief Access the process-wide clipboard synchronization service instance.
   *
   * @return Shared pointer to the global clipboard service.
   */
  const std::shared_ptr<service> &global_service();
}  // namespace clipboard_sync
