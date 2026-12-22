/**
 * @file src/clipboard_sync.cpp
 * @brief Definitions for bidirectional UTF-8 clipboard synchronization.
 */

// standard includes
#include <algorithm>
#include <array>
#include <cctype>
#include <charconv>
#include <utility>

// lib includes
#include <nlohmann/json.hpp>
#include <openssl/crypto.h>
#include <openssl/evp.h>
#include <openssl/sha.h>

// local includes
#include "clipboard_sync.h"
#include "config.h"
#include "logging.h"
#include "utility.h"

#ifdef __APPLE__
  #include "platform/macos/clipboard.h"
#elif defined(_WIN32)
  #include "platform/windows/clipboard.h"
#endif

namespace clipboard_sync {
  namespace {
    /**
     * @brief Safe no-op clipboard backend used on unsupported platforms or when null is injected.
     */
    class unavailable_backend final: public os_backend {
    public:
      uint64_t change_count() override {
        return 0;
      }

      read_result_t read_text(std::size_t) override {
        return {read_result_t::status_e::unavailable, {}};
      }

      write_result_t write_text(std::string_view) override {
        return {false, 0};
      }
    };

    std::string base64_encode(std::string_view input) {
      if (input.empty()) {
        return {};
      }
      const std::size_t out_len = 4 * ((input.size() + 2) / 3);
      std::string out(out_len, '\0');
      const int written = EVP_EncodeBlock(
        reinterpret_cast<unsigned char *>(out.data()),
        reinterpret_cast<const unsigned char *>(input.data()),
        static_cast<int>(input.size())
      );
      if (written < 0) {
        return {};
      }
      out.resize(static_cast<std::size_t>(written));
      return out;
    }

    bool base64_decode(std::string_view input, std::string &output) {
      output.clear();
      std::string clean;
      clean.reserve(input.size());
      for (char ch : input) {
        if (!std::isspace(static_cast<unsigned char>(ch))) {
          clean.push_back(ch);
        }
      }
      if (clean.empty() || (clean.size() % 4) != 0) {
        return false;
      }
      std::size_t padding = 0;
      if (!clean.empty() && clean.back() == '=') {
        ++padding;
        if (clean.size() >= 2 && clean[clean.size() - 2] == '=') {
          ++padding;
        }
      }
      output.resize((clean.size() / 4) * 3);
      const int decoded = EVP_DecodeBlock(
        reinterpret_cast<unsigned char *>(output.data()),
        reinterpret_cast<const unsigned char *>(clean.data()),
        static_cast<int>(clean.size())
      );
      if (decoded < 0) {
        output.clear();
        return false;
      }
      const std::size_t actual_len = static_cast<std::size_t>(decoded) > padding
        ? static_cast<std::size_t>(decoded) - padding
        : 0;
      output.resize(actual_len);
      return true;
    }

    std::string sanitize_clipboard_filename(std::string_view raw) {
      std::string out;
      out.reserve(std::min<std::size_t>(raw.size(), 180));
      for (char ch : raw) {
        const unsigned char uch = static_cast<unsigned char>(ch);
        if (uch < 0x20 || ch == '/' || ch == '\\' || ch == ':' || ch == '*' || ch == '?' || ch == '"' || ch == '<' || ch == '>' || ch == '|') {
          out.push_back('_');
        } else {
          out.push_back(ch);
        }
        if (out.size() >= 180) {
          break;
        }
      }
      while (!out.empty() && (out.back() == '.' || out.back() == ' ')) {
        out.pop_back();
      }
      if (out.empty() || out == "." || out == "..") {
        return "clipboard-file.bin";
      }
      return out;
    }

    /**
     * @brief Format a JSON HTTP reply with required clipboard security headers.
     *
     * @param status HTTP status code.
     * @param payload JSON object body to serialize.
     * @return Transport-independent HTTP reply.
     */
    reply_t json_reply(int status, const nlohmann::json &payload) {
      return reply_t {
        .status = status,
        .body = payload.dump(),
        .headers = {
          {"Content-Type", "application/json; charset=utf-8"},
          {"Cache-Control", "no-store"},
        },
      };
    }

    /**
     * @brief Format a 304 Not Modified reply with an empty body and revision header.
     *
     * @param revision Current monotonic host clipboard revision.
     * @return Transport-independent 304 HTTP reply.
     */
    reply_t not_modified_reply(uint64_t revision) {
      return reply_t {
        .status = 304,
        .body = {},
        .headers = {
          {"Cache-Control", "no-store"},
          {"X-Clipboard-Revision", std::to_string(revision)},
        },
      };
    }

    /**
     * @brief Look up the first value for a decoded query parameter key.
     *
     * @param query Decoded URL query map.
     * @param key Parameter name to search.
     * @return First parameter value, or empty view if absent.
     */
    std::string_view query_value(const query_t &query, std::string_view key) {
      const auto it = query.find(key);
      if (it == query.end()) {
        return {};
      }
      return it->second;
    }

    /**
     * @brief Parse an optional unsigned 64-bit `since` revision parameter, defaulting to 0 on invalid input.
     *
     * @param raw Raw `since` query string value.
     * @return Parsed revision number, or 0 when absent or invalid.
     */
    uint64_t parse_since(std::string_view raw) {
      if (raw.empty()) {
        return 0;
      }
      uint64_t value = 0;
      const auto [ptr, ec] = std::from_chars(raw.data(), raw.data() + raw.size(), value);
      if (ec != std::errc {} || ptr != raw.data() + raw.size()) {
        return 0;
      }
      return value;
    }

    /**
     * @brief Check whether two ASCII strings match case-insensitively.
     *
     * @param a First string view.
     * @param b Second string view.
     * @return True when both views have equal length and matching ASCII letters.
     */
    bool ascii_iequals(std::string_view a, std::string_view b) {
      if (a.size() != b.size()) {
        return false;
      }
      for (std::size_t i = 0; i < a.size(); ++i) {
        if (std::tolower(static_cast<unsigned char>(a[i])) != std::tolower(static_cast<unsigned char>(b[i]))) {
          return false;
        }
      }
      return true;
    }

    /**
     * @brief Parse the optional `meta_only` query flag.
     *
     * @param raw Raw `meta_only` query parameter value.
     * @return True when `raw` is `"1"` or `"true"` (case-insensitive).
     */
    bool parse_meta_only(std::string_view raw) {
      return raw == "1" || ascii_iequals(raw, "true");
    }

    /**
     * @brief Overwrite a string's buffer with `OPENSSL_cleanse()` before clearing it.
     *
     * @param value Sensitive string to scrub in place.
     */
    void scrub_string(std::string &value) {
      if (!value.empty()) {
        OPENSSL_cleanse(value.data(), value.size());
        value.clear();
      }
    }

    /**
     * @brief Verify that a `Content-Type` header begins with `application/json` (case-insensitive).
     *
     * @param content_type Raw `Content-Type` header value.
     * @return True when the media type is `application/json` with optional parameters.
     */
    bool is_json_content_type(std::string_view content_type) {
      while (!content_type.empty() && (content_type.front() == ' ' || content_type.front() == '\t')) {
        content_type.remove_prefix(1);
      }
      constexpr std::string_view prefix = "application/json";
      if (content_type.size() < prefix.size()) {
        return false;
      }
      if (!ascii_iequals(content_type.substr(0, prefix.size()), prefix)) {
        return false;
      }
      if (content_type.size() == prefix.size()) {
        return true;
      }
      const char next = content_type[prefix.size()];
      return next == ';' || next == ' ' || next == '\t';
    }
  }  // namespace

  std::string sha256_hex(std::string_view data) {
    std::array<unsigned char, SHA256_DIGEST_LENGTH> digest {};
    unsigned int digest_len = 0;
    EVP_Digest(data.data(), data.size(), digest.data(), &digest_len, EVP_sha256(), nullptr);

    static constexpr char hex_digits[] = "0123456789abcdef";
    std::string out;
    out.reserve(digest.size() * 2);
    for (const unsigned char byte : digest) {
      out.push_back(hex_digits[byte >> 4]);
      out.push_back(hex_digits[byte & 0x0F]);
    }
    return out;
  }

  bool is_valid_utf8_without_nul(std::string_view text) {
    const std::size_t n = text.size();
    std::size_t i = 0;
    while (i < n) {
      const unsigned char b0 = static_cast<unsigned char>(text[i]);
      if (b0 == 0x00) {
        return false;
      }
      if (b0 <= 0x7F) {
        ++i;
        continue;
      }
      if (b0 >= 0xC2 && b0 <= 0xDF) {
        if (i + 1 >= n) {
          return false;
        }
        const unsigned char b1 = static_cast<unsigned char>(text[i + 1]);
        if ((b1 & 0xC0) != 0x80) {
          return false;
        }
        i += 2;
        continue;
      }
      if (b0 == 0xE0) {
        if (i + 2 >= n) {
          return false;
        }
        const unsigned char b1 = static_cast<unsigned char>(text[i + 1]);
        const unsigned char b2 = static_cast<unsigned char>(text[i + 2]);
        if (b1 < 0xA0 || b1 > 0xBF || (b2 & 0xC0) != 0x80) {
          return false;
        }
        i += 3;
        continue;
      }
      if ((b0 >= 0xE1 && b0 <= 0xEC) || (b0 >= 0xEE && b0 <= 0xEF)) {
        if (i + 2 >= n) {
          return false;
        }
        const unsigned char b1 = static_cast<unsigned char>(text[i + 1]);
        const unsigned char b2 = static_cast<unsigned char>(text[i + 2]);
        if ((b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80) {
          return false;
        }
        i += 3;
        continue;
      }
      if (b0 == 0xED) {
        if (i + 2 >= n) {
          return false;
        }
        const unsigned char b1 = static_cast<unsigned char>(text[i + 1]);
        const unsigned char b2 = static_cast<unsigned char>(text[i + 2]);
        if (b1 < 0x80 || b1 > 0x9F || (b2 & 0xC0) != 0x80) {
          return false;
        }
        i += 3;
        continue;
      }
      if (b0 == 0xF0) {
        if (i + 3 >= n) {
          return false;
        }
        const unsigned char b1 = static_cast<unsigned char>(text[i + 1]);
        const unsigned char b2 = static_cast<unsigned char>(text[i + 2]);
        const unsigned char b3 = static_cast<unsigned char>(text[i + 3]);
        if (b1 < 0x90 || b1 > 0xBF || (b2 & 0xC0) != 0x80 || (b3 & 0xC0) != 0x80) {
          return false;
        }
        i += 4;
        continue;
      }
      if (b0 >= 0xF1 && b0 <= 0xF3) {
        if (i + 3 >= n) {
          return false;
        }
        const unsigned char b1 = static_cast<unsigned char>(text[i + 1]);
        const unsigned char b2 = static_cast<unsigned char>(text[i + 2]);
        const unsigned char b3 = static_cast<unsigned char>(text[i + 3]);
        if ((b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80 || (b3 & 0xC0) != 0x80) {
          return false;
        }
        i += 4;
        continue;
      }
      if (b0 == 0xF4) {
        if (i + 3 >= n) {
          return false;
        }
        const unsigned char b1 = static_cast<unsigned char>(text[i + 1]);
        const unsigned char b2 = static_cast<unsigned char>(text[i + 2]);
        const unsigned char b3 = static_cast<unsigned char>(text[i + 3]);
        if (b1 < 0x80 || b1 > 0x8F || (b2 & 0xC0) != 0x80 || (b3 & 0xC0) != 0x80) {
          return false;
        }
        i += 4;
        continue;
      }
      return false;
    }
    return true;
  }

  std::shared_ptr<os_backend> make_platform_backend() {
#ifdef __APPLE__
    return platf::macos::clipboard::make_backend();
#elif defined(_WIN32)
    return platf::windows::clipboard::make_backend();
#else
    return std::make_shared<unavailable_backend>();
#endif
  }

  reply_t disabled_reply() {
    return json_reply(403, {{"error", "clipboard_disabled"}, {"enabled", false}});
  }

  service::service(std::shared_ptr<os_backend> backend, bool initial_enabled):
      backend_(backend ? std::move(backend) : std::make_shared<unavailable_backend>()),
      enabled_(initial_enabled) {
  }

  void service::set_enabled(bool enabled) {
    std::lock_guard lock {mutex_};
    enabled_.store(enabled, std::memory_order_release);
    if (!enabled) {
      clear_cache_locked();
    }
  }

  bool service::is_enabled() const {
    return enabled_.load(std::memory_order_acquire);
  }

  void service::clear_cache_locked() {
    if (has_text_ || current_kind_ != "none") {
      ++revision_;
    }
    initialized_ = false;
    last_os_change_count_ = 0;
    has_text_ = false;
    current_kind_ = "none";
    current_mime_.clear();
    scrub_string(current_text_);
    current_text_.shrink_to_fit();
    scrub_string(current_image_b64_);
    current_image_b64_.shrink_to_fit();
    for (auto &entry : current_files_b64_) {
      scrub_string(entry.second);
    }
    current_files_b64_.clear();
    scrub_string(current_hash_);
    current_hash_.shrink_to_fit();
  }

  void service::refresh_locked() {
    const uint64_t count = backend_->change_count();
    if (initialized_ && count == last_os_change_count_) {
      return;
    }

    auto read = backend_->read_text(MAX_TEXT_BYTES);
    auto scrub_read = util::fail_guard([&read] {
      scrub_string(read.text);
    });
    if (read.status == read_result_t::status_e::unavailable) {
      initialized_ = false;
      BOOST_LOG(debug) << "Clipboard sync read temporarily unavailable";
      return;
    }

    initialized_ = true;
    last_os_change_count_ = count;

    auto clear_payloads = [this]() {
      has_text_ = false;
      current_kind_ = "none";
      current_mime_.clear();
      scrub_string(current_text_);
      scrub_string(current_image_b64_);
      for (auto &entry : current_files_b64_) {
        scrub_string(entry.second);
      }
      current_files_b64_.clear();
      scrub_string(current_hash_);
    };

    if (read.status == read_result_t::status_e::concealed) {
      if (has_text_ || current_kind_ != "none") {
        ++revision_;
      }
      clear_payloads();
      BOOST_LOG(debug) << "Clipboard sync suppressed concealed item [rev=" << revision_ << ']';
      return;
    }

    if (read.status == read_result_t::status_e::ok && !read.text.empty() && read.text.size() <= MAX_TEXT_BYTES && is_valid_utf8_without_nul(read.text)) {
      auto new_hash = sha256_hex(read.text);
      if (!has_text_ || current_kind_ != "text" || new_hash != current_hash_) {
        const auto bytes = read.text.size();
        clear_payloads();
        current_text_ = std::move(read.text);
        current_hash_ = std::move(new_hash);
        current_kind_ = "text";
        current_mime_ = std::string {MIME_TYPE};
        has_text_ = true;
        ++revision_;
        BOOST_LOG(debug) << "Clipboard sync host snapshot updated [rev=" << revision_ << ", kind=text, bytes=" << bytes << ']';
      }
      return;
    }

    // No plain text (or non-text item): probe rich formats (image / copied files).
    auto rich = backend_->read_rich(MAX_IMAGE_BYTES, MAX_FILES_TOTAL_BYTES);
    if (rich.status == read_result_t::status_e::concealed) {
      if (has_text_ || current_kind_ != "none") {
        ++revision_;
      }
      clear_payloads();
      return;
    }
    if (rich.status == read_result_t::status_e::ok && rich.kind == rich_read_result_t::kind_e::image && !rich.image_bytes.empty() && rich.image_bytes.size() <= MAX_IMAGE_BYTES) {
      auto new_hash = sha256_hex(std::string("img:") + rich.mime + ":" + rich.image_bytes);
      if (current_kind_ != "image" || new_hash != current_hash_) {
        clear_payloads();
        current_kind_ = "image";
        current_mime_ = rich.mime.empty() ? "image/png" : rich.mime;
        current_image_b64_ = base64_encode(rich.image_bytes);
        current_hash_ = std::move(new_hash);
        ++revision_;
        BOOST_LOG(debug) << "Clipboard sync host snapshot updated [rev=" << revision_ << ", kind=image, bytes=" << rich.image_bytes.size() << ']';
      }
      return;
    }
    if (rich.status == read_result_t::status_e::ok && rich.kind == rich_read_result_t::kind_e::files && !rich.files.empty()) {
      std::string digest_input = "files:";
      for (const auto &f : rich.files) {
        digest_input += f.name;
        digest_input.push_back('\0');
        digest_input += f.bytes;
        digest_input.push_back('\0');
      }
      auto new_hash = sha256_hex(digest_input);
      if (current_kind_ != "files" || new_hash != current_hash_) {
        clear_payloads();
        current_kind_ = "files";
        current_mime_ = "application/x-qlink-files";
        current_files_b64_.reserve(rich.files.size());
        for (const auto &f : rich.files) {
          current_files_b64_.emplace_back(sanitize_clipboard_filename(f.name), base64_encode(f.bytes));
        }
        current_hash_ = std::move(new_hash);
        ++revision_;
        BOOST_LOG(debug) << "Clipboard sync host snapshot updated [rev=" << revision_ << ", kind=files, count=" << current_files_b64_.size() << ']';
      }
      return;
    }

    if (has_text_ || current_kind_ != "none") {
      ++revision_;
    }
    clear_payloads();
  }

  reply_t service::handle_get(const query_t &query, bool has_active_stream) {
    if (!is_enabled()) {
      return disabled_reply();
    }
    if (!has_active_stream) {
      return json_reply(409, {{"error", "no_active_stream"}});
    }

    const uint64_t since = parse_since(query_value(query, "since"));
    const bool meta_only = parse_meta_only(query_value(query, "meta_only"));

    std::lock_guard lock {mutex_};
    if (!enabled_.load(std::memory_order_acquire)) {
      return disabled_reply();
    }
    refresh_locked();

    if (since > 0 && since == revision_) {
      return not_modified_reply(revision_);
    }

    nlohmann::json payload = {
      {"version", PROTOCOL_VERSION},
      {"enabled", true},
      {"revision", revision_},
      {"kind", current_kind_},
      {"has_text", has_text_},
      {"has_image", current_kind_ == "image"},
      {"has_files", current_kind_ == "files"},
      {"mime", current_mime_.empty() ? std::string {MIME_TYPE} : current_mime_},
      {"hash", (has_text_ || current_kind_ != "none") ? current_hash_ : std::string {}},
    };
    if (!meta_only) {
      payload["text"] = has_text_ ? current_text_ : std::string {};
      if (current_kind_ == "image") {
        payload["image_base64"] = current_image_b64_;
      } else if (current_kind_ == "files") {
        nlohmann::json files_json = nlohmann::json::array();
        for (const auto &entry : current_files_b64_) {
          files_json.push_back({{"name", entry.first}, {"data_base64", entry.second}});
        }
        payload["files"] = std::move(files_json);
      }
    }
    return json_reply(200, payload);
  }

  reply_t service::handle_put(std::string_view content_type, std::string_view body, bool has_active_stream) {
    if (!is_enabled()) {
      return disabled_reply();
    }
    if (!has_active_stream) {
      return json_reply(409, {{"error", "no_active_stream"}});
    }
    if (!is_json_content_type(content_type)) {
      return json_reply(415, {{"error", "unsupported_media_type"}});
    }
    if (body.size() > MAX_REQUEST_BODY_BYTES) {
      return json_reply(413, {{"error", "payload_too_large"}, {"max_bytes", MAX_TEXT_BYTES}});
    }

    const auto parsed = nlohmann::json::parse(body.begin(), body.end(), nullptr, false);
    if (parsed.is_discarded() || !parsed.is_object()) {
      return json_reply(400, {{"error", "invalid_payload"}});
    }

    const std::string kind = (parsed.contains("kind") && parsed.at("kind").is_string())
      ? parsed.at("kind").get<std::string>()
      : std::string {"text"};

    if (kind == "image") {
      if (!parsed.contains("image_png_base64") || !parsed.at("image_png_base64").is_string()) {
        return json_reply(400, {{"error", "invalid_payload"}});
      }
      std::string png_bytes;
      if (!base64_decode(parsed.at("image_png_base64").get<std::string>(), png_bytes) || png_bytes.empty()) {
        return json_reply(400, {{"error", "invalid_payload"}});
      }
      if (png_bytes.size() > MAX_IMAGE_BYTES) {
        return json_reply(413, {{"error", "payload_too_large"}, {"max_bytes", MAX_IMAGE_BYTES}});
      }
      std::string dib_bytes;
      if (parsed.contains("image_dib_base64") && parsed.at("image_dib_base64").is_string()) {
        (void) base64_decode(parsed.at("image_dib_base64").get<std::string>(), dib_bytes);
      }
      const auto new_hash = sha256_hex(std::string("img:image/png:") + png_bytes);

      std::lock_guard lock {mutex_};
      if (!enabled_.load(std::memory_order_acquire)) {
        return disabled_reply();
      }
      refresh_locked();

      if (current_kind_ == "image" && current_hash_ == new_hash) {
        return json_reply(200, {{"version", PROTOCOL_VERSION}, {"enabled", true}, {"revision", revision_}, {"hash", new_hash}, {"applied", false}});
      }

      const auto write = backend_->write_image(png_bytes, dib_bytes);
      if (!write.ok) {
        return json_reply(503, {{"error", "clipboard_unavailable"}});
      }

      initialized_ = true;
      last_os_change_count_ = write.change_count;
      has_text_ = false;
      scrub_string(current_text_);
      current_files_b64_.clear();
      current_kind_ = "image";
      current_mime_ = "image/png";
      current_image_b64_ = base64_encode(png_bytes);
      current_hash_ = new_hash;
      ++revision_;
      return json_reply(200, {{"version", PROTOCOL_VERSION}, {"enabled", true}, {"revision", revision_}, {"hash", current_hash_}, {"applied", true}});
    }

    if (kind == "files") {
      if (!parsed.contains("files") || !parsed.at("files").is_array() || parsed.at("files").empty()) {
        return json_reply(400, {{"error", "invalid_payload"}});
      }
      std::vector<clipboard_file_t> files;
      std::size_t total_bytes = 0;
      std::string digest_input = "files:";
      for (const auto &item : parsed.at("files")) {
        if (!item.is_object() || !item.contains("name") || !item.at("name").is_string() || !item.contains("data_base64") || !item.at("data_base64").is_string()) {
          return json_reply(400, {{"error", "invalid_payload"}});
        }
        std::string decoded;
        if (!base64_decode(item.at("data_base64").get<std::string>(), decoded)) {
          return json_reply(400, {{"error", "invalid_payload"}});
        }
        total_bytes += decoded.size();
        if (total_bytes > MAX_FILES_TOTAL_BYTES) {
          return json_reply(413, {{"error", "payload_too_large"}, {"max_bytes", MAX_FILES_TOTAL_BYTES}});
        }
        const std::string safe_name = sanitize_clipboard_filename(item.at("name").get<std::string>());
        digest_input += safe_name;
        digest_input.push_back('\0');
        digest_input += decoded;
        digest_input.push_back('\0');
        files.push_back({safe_name, std::move(decoded)});
      }
      const auto new_hash = sha256_hex(digest_input);

      std::lock_guard lock {mutex_};
      if (!enabled_.load(std::memory_order_acquire)) {
        return disabled_reply();
      }
      refresh_locked();

      if (current_kind_ == "files" && current_hash_ == new_hash) {
        return json_reply(200, {{"version", PROTOCOL_VERSION}, {"enabled", true}, {"revision", revision_}, {"hash", new_hash}, {"applied", false}});
      }

      const uint64_t next_rev = revision_ + 1;
      const auto write = backend_->write_files(files, next_rev);
      if (!write.ok) {
        return json_reply(503, {{"error", "clipboard_unavailable"}});
      }

      initialized_ = true;
      last_os_change_count_ = write.change_count;
      has_text_ = false;
      scrub_string(current_text_);
      scrub_string(current_image_b64_);
      current_files_b64_.clear();
      for (const auto &f : files) {
        current_files_b64_.emplace_back(f.name, base64_encode(f.bytes));
      }
      current_kind_ = "files";
      current_mime_ = "application/x-qlink-files";
      current_hash_ = new_hash;
      revision_ = next_rev;
      return json_reply(200, {{"version", PROTOCOL_VERSION}, {"enabled", true}, {"revision", revision_}, {"hash", current_hash_}, {"applied", true}});
    }

    if (!parsed.contains("text") || !parsed.at("text").is_string()) {
      return json_reply(400, {{"error", "invalid_payload"}});
    }

    std::string text = parsed.at("text").get<std::string>();
    auto scrub_text = util::fail_guard([&text] {
      scrub_string(text);
    });
    if (!is_valid_utf8_without_nul(text)) {
      return json_reply(400, {{"error", "invalid_payload"}});
    }
    if (text.empty()) {
      return json_reply(400, {{"error", "empty_text"}});
    }
    if (text.size() > MAX_TEXT_BYTES) {
      return json_reply(413, {{"error", "payload_too_large"}, {"max_bytes", MAX_TEXT_BYTES}});
    }

    const auto new_hash = sha256_hex(text);

    std::lock_guard lock {mutex_};
    if (!enabled_.load(std::memory_order_acquire)) {
      return disabled_reply();
    }
    refresh_locked();

    if (has_text_ && current_hash_ == new_hash) {
      return json_reply(200, {
                               {"version", PROTOCOL_VERSION},
                               {"enabled", true},
                               {"revision", revision_},
                               {"hash", new_hash},
                               {"applied", false},
                             });
    }

    const auto write = backend_->write_text(text);
    if (!write.ok) {
      BOOST_LOG(debug) << "Clipboard sync host write failed [bytes=" << text.size() << ']';
      return json_reply(503, {{"error", "clipboard_unavailable"}});
    }

    const auto bytes = text.size();
    initialized_ = true;
    last_os_change_count_ = write.change_count;
    scrub_string(current_text_);
    scrub_string(current_image_b64_);
    current_files_b64_.clear();
    current_text_ = std::move(text);
    scrub_string(current_hash_);
    current_hash_ = new_hash;
    current_kind_ = "text";
    current_mime_ = std::string {MIME_TYPE};
    has_text_ = true;
    ++revision_;
    BOOST_LOG(debug) << "Clipboard sync host write applied [rev=" << revision_ << ", bytes=" << bytes << ']';

    return json_reply(200, {
                             {"version", PROTOCOL_VERSION},
                             {"enabled", true},
                             {"revision", revision_},
                             {"hash", current_hash_},
                             {"applied", true},
                           });
  }

  void service::clear_cache() {
    std::lock_guard lock {mutex_};
    clear_cache_locked();
  }

  const std::shared_ptr<service> &global_service() {
    static const auto instance = std::make_shared<service>(
      make_platform_backend(),
      config::stream.clipboard_sync.load()
    );
    return instance;
  }
}  // namespace clipboard_sync
