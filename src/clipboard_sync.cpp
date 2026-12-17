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
    if (has_text_) {
      ++revision_;
    }
    initialized_ = false;
    last_os_change_count_ = 0;
    has_text_ = false;
    scrub_string(current_text_);
    current_text_.shrink_to_fit();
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

    if (read.status == read_result_t::status_e::concealed) {
      if (has_text_) {
        ++revision_;
      }
      has_text_ = false;
      scrub_string(current_text_);
      scrub_string(current_hash_);
      BOOST_LOG(debug) << "Clipboard sync suppressed concealed item [rev=" << revision_ << ']';
      return;
    }

    if (read.status != read_result_t::status_e::ok || read.text.empty() || read.text.size() > MAX_TEXT_BYTES || !is_valid_utf8_without_nul(read.text)) {
      if (has_text_) {
        ++revision_;
      }
      has_text_ = false;
      scrub_string(current_text_);
      scrub_string(current_hash_);
      return;
    }

    auto new_hash = sha256_hex(read.text);
    if (!has_text_ || new_hash != current_hash_) {
      const auto bytes = read.text.size();
      scrub_string(current_text_);
      current_text_ = std::move(read.text);
      scrub_string(current_hash_);
      current_hash_ = std::move(new_hash);
      has_text_ = true;
      ++revision_;
      BOOST_LOG(debug) << "Clipboard sync host snapshot updated [rev=" << revision_ << ", bytes=" << bytes << ']';
    }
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
      {"has_text", has_text_},
      {"mime", MIME_TYPE},
      {"hash", has_text_ ? current_hash_ : std::string {}},
    };
    if (!meta_only) {
      payload["text"] = has_text_ ? current_text_ : std::string {};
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
    if (parsed.is_discarded() || !parsed.is_object() || !parsed.contains("text") || !parsed.at("text").is_string()) {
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
    current_text_ = std::move(text);
    scrub_string(current_hash_);
    current_hash_ = new_hash;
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
