/**
 * @file tests/unit/test_clipboard_sync.cpp
 * @brief Unit and HTTPS protocol tests for bidirectional UTF-8 clipboard synchronization.
 */

// test includes
#include "../certificate_test_utils.h"
#include "../tests_common.h"

// standard includes
#include <atomic>
#include <chrono>
#include <filesystem>
#include <fstream>
#include <future>
#include <iterator>
#include <memory>
#include <string>
#include <thread>
#include <vector>

// lib includes
#include <boost/asio/io_context.hpp>
#include <nlohmann/json.hpp>
#include <Simple-Web-Server/client_https.hpp>

// local includes
#include <src/clipboard_sync.h>
#include <src/config.h>
#include <src/nvhttp.h>
#include <src/rtsp.h>
#include <src/utility.h>

namespace fs = std::filesystem;

namespace {
  /**
   * @brief Deterministic in-memory clipboard backend for testing without touching the host OS pasteboard.
   */
  class fake_clipboard_backend final: public clipboard_sync::os_backend {
  public:
    uint64_t change_count() override {
      ++change_count_calls;
      return current_change_count;
    }

    clipboard_sync::read_result_t read_text(std::size_t max_bytes) override {
      ++read_calls;
      if (read_unavailable) {
        return {clipboard_sync::read_result_t::status_e::unavailable, {}};
      }
      if (concealed) {
        return {clipboard_sync::read_result_t::status_e::concealed, {}};
      }
      if (text.empty()) {
        return {clipboard_sync::read_result_t::status_e::empty, {}};
      }
      if (text.size() > max_bytes) {
        return {clipboard_sync::read_result_t::status_e::too_large, {}};
      }
      return {clipboard_sync::read_result_t::status_e::ok, text};
    }

    clipboard_sync::write_result_t write_text(std::string_view next_text) override {
      ++write_calls;
      if (write_should_fail) {
        return {false, current_change_count};
      }
      concealed = false;
      text.assign(next_text);
      ++current_change_count;
      return {true, current_change_count};
    }

    /**
     * @brief Simulate a local user copy on the host OS clipboard.
     *
     * @param next_text New clipboard text content.
     */
    void set_host_text(std::string next_text) {
      concealed = false;
      read_unavailable = false;
      text = std::move(next_text);
      ++current_change_count;
    }

    /**
     * @brief Simulate a password manager placing a concealed item on the host clipboard.
     *
     * @param secret Secret text that must never be returned by `read_text()`.
     */
    void set_host_concealed(std::string secret) {
      concealed = true;
      read_unavailable = false;
      text = std::move(secret);
      ++current_change_count;
    }

    uint64_t current_change_count {1};  ///< Simulated OS clipboard change counter.
    bool concealed {false};  ///< Whether the current clipboard entry has a concealed marker.
    bool read_unavailable {false};  ///< Whether reads should fail as unavailable.
    bool write_should_fail {false};  ///< Whether writes should fail as unavailable.
    std::string text;  ///< Simulated clipboard UTF-8 contents.
    std::atomic<int> change_count_calls {0};  ///< Number of `change_count()` calls observed.
    std::atomic<int> read_calls {0};  ///< Number of `read_text()` calls observed.
    std::atomic<int> write_calls {0};  ///< Number of `write_text()` calls observed.
  };

  /**
   * @brief Parse a JSON body from a clipboard reply and assert it is a valid object.
   *
   * @param body Raw HTTP response body string.
   * @return Parsed JSON object.
   */
  nlohmann::json parse_json_body(const std::string &body) {
    const auto parsed = nlohmann::json::parse(body, nullptr, false);
    EXPECT_FALSE(parsed.is_discarded()) << body;
    EXPECT_TRUE(parsed.is_object()) << body;
    return parsed;
  }
}  // namespace

TEST(ClipboardSyncUnitTest, Sha256AndUtf8Validation) {
  EXPECT_EQ(
    clipboard_sync::sha256_hex("hello"),
    "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
  );
  EXPECT_EQ(
    clipboard_sync::sha256_hex(""),
    "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
  );

  EXPECT_TRUE(clipboard_sync::is_valid_utf8_without_nul("Hello, world! 123"));
  EXPECT_TRUE(clipboard_sync::is_valid_utf8_without_nul("你好，SideLantern 🚀"));
  EXPECT_FALSE(clipboard_sync::is_valid_utf8_without_nul(std::string_view {"abc\0def", 7}));
  EXPECT_FALSE(clipboard_sync::is_valid_utf8_without_nul("\xC0\xAF"));  // Overlong '/'
  EXPECT_FALSE(clipboard_sync::is_valid_utf8_without_nul("\xE0\x80\xAF"));  // Overlong 3-byte
  EXPECT_FALSE(clipboard_sync::is_valid_utf8_without_nul("\xED\xA0\x80"));  // UTF-16 high surrogate
  EXPECT_FALSE(clipboard_sync::is_valid_utf8_without_nul("\xF4\x90\x80\x80"));  // > U+10FFFF
  EXPECT_FALSE(clipboard_sync::is_valid_utf8_without_nul("\xF0\x9F\x9A"));  // Truncated 4-byte
  EXPECT_FALSE(clipboard_sync::is_valid_utf8_without_nul("\x80"));  // Unexpected continuation
}

TEST(ClipboardSyncUnitTest, DisabledToggleAndInactiveStreamNeverTouchBackend) {
  auto backend = std::make_shared<fake_clipboard_backend>();
  backend->set_host_text("secret-before-disable");
  clipboard_sync::service svc {backend, false};
  EXPECT_FALSE(svc.is_enabled());

  const auto get_disabled = svc.handle_get({}, true);
  EXPECT_EQ(get_disabled.status, 403);
  EXPECT_EQ(get_disabled.headers.at("Cache-Control"), "no-store");
  const auto get_disabled_json = parse_json_body(get_disabled.body);
  EXPECT_EQ(get_disabled_json.at("error"), "clipboard_disabled");
  EXPECT_EQ(get_disabled_json.at("enabled"), false);

  const auto put_disabled = svc.handle_put("application/json", R"({"text":"hi"})", true);
  EXPECT_EQ(put_disabled.status, 403);
  const auto put_disabled_json = parse_json_body(put_disabled.body);
  EXPECT_EQ(put_disabled_json.at("error"), "clipboard_disabled");
  EXPECT_EQ(put_disabled_json.at("enabled"), false);

  svc.set_enabled(true);
  EXPECT_TRUE(svc.is_enabled());

  const auto get_inactive = svc.handle_get({}, false);
  EXPECT_EQ(get_inactive.status, 409);
  EXPECT_EQ(parse_json_body(get_inactive.body).at("error"), "no_active_stream");

  const auto put_inactive = svc.handle_put("application/json", R"({"text":"hi"})", false);
  EXPECT_EQ(put_inactive.status, 409);
  EXPECT_EQ(parse_json_body(put_inactive.body).at("error"), "no_active_stream");

  EXPECT_EQ(backend->change_count_calls.load(), 0);
  EXPECT_EQ(backend->read_calls.load(), 0);
  EXPECT_EQ(backend->write_calls.load(), 0);
}

TEST(ClipboardSyncUnitTest, GetMetaOnlySince304AndChangeCountFastPath) {
  auto backend = std::make_shared<fake_clipboard_backend>();
  backend->set_host_text("hello");
  clipboard_sync::service svc {backend};

  const auto meta = svc.handle_get({{"meta_only", "1"}}, true);
  ASSERT_EQ(meta.status, 200);
  EXPECT_EQ(meta.headers.at("Cache-Control"), "no-store");
  EXPECT_EQ(meta.headers.at("Content-Type"), "application/json; charset=utf-8");
  const auto meta_json = parse_json_body(meta.body);
  EXPECT_EQ(meta_json.at("version"), 1);
  EXPECT_EQ(meta_json.at("enabled"), true);
  EXPECT_EQ(meta_json.at("revision"), 1);
  EXPECT_EQ(meta_json.at("has_text"), true);
  EXPECT_EQ(meta_json.at("mime"), "text/plain; charset=utf-8");
  EXPECT_EQ(meta_json.at("hash"), clipboard_sync::sha256_hex("hello"));
  EXPECT_FALSE(meta_json.contains("text"));
  EXPECT_EQ(backend->read_calls.load(), 1);

  const auto not_modified = svc.handle_get({{"since", "1"}}, true);
  EXPECT_EQ(not_modified.status, 304);
  EXPECT_TRUE(not_modified.body.empty());
  EXPECT_EQ(not_modified.headers.at("Cache-Control"), "no-store");
  EXPECT_EQ(not_modified.headers.at("X-Clipboard-Revision"), "1");
  EXPECT_EQ(backend->read_calls.load(), 1);

  const auto full_invalid_since = svc.handle_get({{"since", "not-a-number"}}, true);
  ASSERT_EQ(full_invalid_since.status, 200);
  const auto full_json = parse_json_body(full_invalid_since.body);
  EXPECT_EQ(full_json.at("text"), "hello");
  EXPECT_EQ(backend->read_calls.load(), 1);

  backend->set_host_text("updated text");
  const auto updated = svc.handle_get({{"since", "1"}}, true);
  ASSERT_EQ(updated.status, 200);
  const auto updated_json = parse_json_body(updated.body);
  EXPECT_EQ(updated_json.at("revision"), 2);
  EXPECT_EQ(updated_json.at("text"), "updated text");
  EXPECT_EQ(updated_json.at("hash"), clipboard_sync::sha256_hex("updated text"));
  EXPECT_EQ(backend->read_calls.load(), 2);
}

TEST(ClipboardSyncUnitTest, PutAppliesDeduplicatesAndPreventsEchoLoop) {
  auto backend = std::make_shared<fake_clipboard_backend>();
  backend->set_host_text("initial");
  clipboard_sync::service svc {backend};

  const auto put_applied = svc.handle_put("application/json; charset=utf-8", R"({"text":"from client"})", true);
  ASSERT_EQ(put_applied.status, 200);
  const auto put_json = parse_json_body(put_applied.body);
  EXPECT_EQ(put_json.at("version"), 1);
  EXPECT_EQ(put_json.at("enabled"), true);
  EXPECT_EQ(put_json.at("applied"), true);
  EXPECT_EQ(put_json.at("hash"), clipboard_sync::sha256_hex("from client"));
  const uint64_t rev = put_json.at("revision").get<uint64_t>();
  EXPECT_GE(rev, 1U);
  EXPECT_EQ(backend->text, "from client");
  EXPECT_EQ(backend->write_calls.load(), 1);

  const int reads_before_poll = backend->read_calls.load();
  const auto poll_after_put = svc.handle_get({{"since", std::to_string(rev)}}, true);
  EXPECT_EQ(poll_after_put.status, 304);
  EXPECT_EQ(backend->read_calls.load(), reads_before_poll);

  const auto put_dup = svc.handle_put("APPLICATION/JSON", R"({"text":"from client"})", true);
  ASSERT_EQ(put_dup.status, 200);
  const auto dup_json = parse_json_body(put_dup.body);
  EXPECT_EQ(dup_json.at("applied"), false);
  EXPECT_EQ(dup_json.at("revision"), rev);
  EXPECT_EQ(backend->write_calls.load(), 1);
}

TEST(ClipboardSyncUnitTest, ConcealedSuppressionAndCacheClear) {
  auto backend = std::make_shared<fake_clipboard_backend>();
  backend->set_host_text("normal text");
  clipboard_sync::service svc {backend};

  const auto initial = svc.handle_get({}, true);
  ASSERT_EQ(initial.status, 200);
  const uint64_t rev1 = parse_json_body(initial.body).at("revision").get<uint64_t>();

  backend->set_host_concealed("super-secret-password");
  const auto concealed = svc.handle_get({{"since", std::to_string(rev1)}}, true);
  ASSERT_EQ(concealed.status, 200);
  const auto concealed_json = parse_json_body(concealed.body);
  EXPECT_EQ(concealed_json.at("has_text"), false);
  EXPECT_EQ(concealed_json.at("hash"), "");
  EXPECT_EQ(concealed_json.at("text"), "");
  const uint64_t rev2 = concealed_json.at("revision").get<uint64_t>();
  EXPECT_GT(rev2, rev1);
  EXPECT_EQ(concealed.body.find("super-secret-password"), std::string::npos);

  backend->set_host_text("after secret");
  const auto after = svc.handle_get({{"since", std::to_string(rev2)}}, true);
  ASSERT_EQ(after.status, 200);
  const uint64_t rev3 = parse_json_body(after.body).at("revision").get<uint64_t>();
  EXPECT_GT(rev3, rev2);

  svc.clear_cache();
  backend->set_host_text("");
  const auto after_clear = svc.handle_get({{"since", std::to_string(rev3)}}, true);
  ASSERT_EQ(after_clear.status, 200);
  const auto clear_json = parse_json_body(after_clear.body);
  EXPECT_EQ(clear_json.at("has_text"), false);
  EXPECT_GT(clear_json.at("revision").get<uint64_t>(), rev3);
}

TEST(ClipboardSyncUnitTest, PutValidationAndUnavailableErrors) {
  auto backend = std::make_shared<fake_clipboard_backend>();
  clipboard_sync::service svc {backend};

  EXPECT_EQ(svc.handle_put("text/plain", R"({"text":"hi"})", true).status, 415);
  EXPECT_EQ(svc.handle_put("", R"({"text":"hi"})", true).status, 415);
  EXPECT_EQ(svc.handle_put("application/jsonl", R"({"text":"hi"})", true).status, 415);

  const std::string huge_body(clipboard_sync::MAX_REQUEST_BODY_BYTES + 1, 'a');
  const auto body_too_large = svc.handle_put("application/json", huge_body, true);
  EXPECT_EQ(body_too_large.status, 413);
  EXPECT_EQ(parse_json_body(body_too_large.body).at("error"), "payload_too_large");
  EXPECT_EQ(parse_json_body(body_too_large.body).at("max_bytes"), clipboard_sync::MAX_TEXT_BYTES);

  EXPECT_EQ(svc.handle_put("application/json", "{not json", true).status, 400);
  EXPECT_EQ(svc.handle_put("application/json", R"(["array"])", true).status, 400);
  EXPECT_EQ(svc.handle_put("application/json", R"({"other":"x"})", true).status, 400);
  EXPECT_EQ(svc.handle_put("application/json", R"({"text":123})", true).status, 400);

  const auto nul_payload = svc.handle_put("application/json", R"({"text":"abc\u0000def"})", true);
  EXPECT_EQ(nul_payload.status, 400);
  EXPECT_EQ(parse_json_body(nul_payload.body).at("error"), "invalid_payload");

  const std::string invalid_utf8_json = std::string {"{\"text\":\""} + std::string {"\xFF\xFE", 2} + "\"}";
  const auto invalid_utf8 = svc.handle_put("application/json", invalid_utf8_json, true);
  EXPECT_EQ(invalid_utf8.status, 400);
  EXPECT_EQ(parse_json_body(invalid_utf8.body).at("error"), "invalid_payload");

  const auto empty_text = svc.handle_put("application/json", R"({"text":""})", true);
  EXPECT_EQ(empty_text.status, 400);
  EXPECT_EQ(parse_json_body(empty_text.body).at("error"), "empty_text");

  const std::string oversized_text = nlohmann::json {{"text", std::string(clipboard_sync::MAX_TEXT_BYTES + 1, 'x')}}.dump();
  ASSERT_LE(oversized_text.size(), clipboard_sync::MAX_REQUEST_BODY_BYTES);
  const auto text_too_large = svc.handle_put("application/json", oversized_text, true);
  EXPECT_EQ(text_too_large.status, 413);
  EXPECT_EQ(parse_json_body(text_too_large.body).at("error"), "payload_too_large");

  backend->write_should_fail = true;
  const auto write_failed = svc.handle_put("application/json", R"({"text":"ok"})", true);
  EXPECT_EQ(write_failed.status, 503);
  EXPECT_EQ(parse_json_body(write_failed.body).at("error"), "clipboard_unavailable");
}

TEST(ClipboardSyncUnitTest, SetEnabledFalseDuringBlockedReadScrubsCacheAndBlocksSubsequentAccess) {
  /**
   * @brief Backend that blocks on the first read so another thread can call `set_enabled(false)` mid-flight.
   */
  class blocking_read_backend final: public clipboard_sync::os_backend {
  public:
    uint64_t change_count() override {
      ++change_count_calls;
      return current_change_count.load();
    }

    clipboard_sync::read_result_t read_text(std::size_t) override {
      const int call = ++read_calls;
      if (call == 1) {
        read_entered.set_value();
        release_read.get_future().wait();
        return {clipboard_sync::read_result_t::status_e::ok, "in-flight-secret"};
      }
      return {clipboard_sync::read_result_t::status_e::empty, {}};
    }

    clipboard_sync::write_result_t write_text(std::string_view) override {
      ++write_calls;
      return {true, ++current_change_count};
    }

    std::atomic<uint64_t> current_change_count {1};  ///< Simulated OS change count.
    std::atomic<int> change_count_calls {0};  ///< Count of `change_count()` calls.
    std::atomic<int> read_calls {0};  ///< Count of `read_text()` calls.
    std::atomic<int> write_calls {0};  ///< Count of `write_text()` calls.
    std::promise<void> read_entered;  ///< Signaled once the first `read_text()` is inside `mutex_`.
    std::promise<void> release_read;  ///< Released by the test thread to let `read_text()` return.
  };

  auto backend = std::make_shared<blocking_read_backend>();
  clipboard_sync::service svc {backend, true};

  auto in_flight_get = std::async(std::launch::async, [&] {
    return svc.handle_get({}, true);
  });
  backend->read_entered.get_future().wait();

  // Disable while the first GET holds mutex_; set_enabled(false) must wait for GET to finish and scrub cache.
  std::atomic<bool> disable_done {false};
  auto disable_future = std::async(std::launch::async, [&] {
    svc.set_enabled(false);
    disable_done.store(true);
  });

  // Give disable_future a brief moment to block on mutex_, then release the blocked read.
  std::this_thread::sleep_for(std::chrono::milliseconds {20});
  EXPECT_FALSE(disable_done.load());
  backend->release_read.set_value();

  const auto first_reply = in_flight_get.get();
  EXPECT_EQ(first_reply.status, 200);
  const uint64_t rev1 = parse_json_body(first_reply.body).at("revision").get<uint64_t>();
  disable_future.get();
  EXPECT_FALSE(svc.is_enabled());

  // While disabled, neither GET nor PUT may touch the backend.
  const int reads_after_disable = backend->read_calls.load();
  const int writes_after_disable = backend->write_calls.load();
  EXPECT_EQ(svc.handle_get({}, true).status, 403);
  EXPECT_EQ(svc.handle_put("application/json", R"({"text":"blocked"})", true).status, 403);
  EXPECT_EQ(backend->read_calls.load(), reads_after_disable);
  EXPECT_EQ(backend->write_calls.load(), writes_after_disable);

  // Re-enable: cache was scrubbed when disabled, so revision advanced and old text is gone.
  svc.set_enabled(true);
  const auto after_reenable = svc.handle_get({}, true);
  ASSERT_EQ(after_reenable.status, 200);
  const auto json = parse_json_body(after_reenable.body);
  EXPECT_EQ(json.at("has_text"), false);
  EXPECT_EQ(json.at("text"), "");
  EXPECT_GT(json.at("revision").get<uint64_t>(), rev1);
}

TEST(ClipboardSyncUnitTest, ConcurrentDisablePreventsToctouBackendAccessAndCacheRepopulation) {
  auto backend = std::make_shared<fake_clipboard_backend>();
  backend->set_host_text("initial");
  clipboard_sync::service svc {backend, true};

  const std::string large_put_body = nlohmann::json {{"text", std::string(16384, 'Z')}}.dump();

  for (int round = 0; round < 5; ++round) {
    svc.set_enabled(true);
    std::atomic<bool> stop_workers {false};
    std::atomic<bool> disabled_phase {false};
    std::atomic<int> unexpected_200_after_disable {0};

    std::vector<std::jthread> workers;
    workers.reserve(4);
    for (int i = 0; i < 4; ++i) {
      workers.emplace_back([&, i] {
        while (!stop_workers.load(std::memory_order_relaxed)) {
          const bool was_disabled_before_call = disabled_phase.load(std::memory_order_acquire);
          const auto reply = (i % 2 == 0) ? svc.handle_get({}, true) : svc.handle_put("application/json", large_put_body, true);
          if (was_disabled_before_call && reply.status != 403) {
            ++unexpected_200_after_disable;
          }
        }
      });
    }

    std::this_thread::sleep_for(std::chrono::milliseconds {10});
    svc.set_enabled(false);
    const int change_counts_after_disable = backend->change_count_calls.load();
    const int reads_after_disable = backend->read_calls.load();
    const int writes_after_disable = backend->write_calls.load();
    disabled_phase.store(true, std::memory_order_release);

    // Keep workers hammering GET/PUT while disabled; zero backend calls may happen after set_enabled(false) returns.
    std::this_thread::sleep_for(std::chrono::milliseconds {15});
    stop_workers.store(true, std::memory_order_relaxed);
    workers.clear();

    EXPECT_EQ(unexpected_200_after_disable.load(), 0);
    EXPECT_EQ(backend->change_count_calls.load(), change_counts_after_disable);
    EXPECT_EQ(backend->read_calls.load(), reads_after_disable);
    EXPECT_EQ(backend->write_calls.load(), writes_after_disable);
  }
}

TEST(ClipboardSyncUnitTest, ConfigParsingAndDefault) {
  const auto original_stream = config::stream;
  const bool original_service_enabled = clipboard_sync::global_service()->is_enabled();
  const auto temp_apps = fs::path {SUNSHINE_TEST_BIN_DIR} / "clipboard_sync_test_apps.json";
  auto restore = util::fail_guard([&] {
    config::stream = original_stream;
    clipboard_sync::global_service()->set_enabled(original_service_enabled);
    std::error_code ec;
    fs::remove(temp_apps, ec);
  });
  {
    std::ofstream out {temp_apps};
    ASSERT_TRUE(out.good());
    out << "{}";
  }
  config::stream.file_apps = temp_apps.string();

  config::stream.clipboard_sync.store(true);
  config::apply_config_for_test("clipboard_sync = disabled\n");
  EXPECT_FALSE(config::stream.clipboard_sync.load());
  EXPECT_FALSE(clipboard_sync::global_service()->is_enabled());

  config::apply_config_for_test("clipboard_sync = enabled\n");
  EXPECT_TRUE(config::stream.clipboard_sync.load());
  EXPECT_TRUE(clipboard_sync::global_service()->is_enabled());

  config::apply_config_for_test("clipboard_sync = false\n");
  EXPECT_FALSE(config::stream.clipboard_sync.load());
  EXPECT_FALSE(clipboard_sync::global_service()->is_enabled());

  config::apply_config_for_test("clipboard_sync = 1\n");
  EXPECT_TRUE(config::stream.clipboard_sync.load());
  EXPECT_TRUE(clipboard_sync::global_service()->is_enabled());
}

/**
 * @brief Isolate HTTPS clipboard route tests from persisted client state and global config.
 */
class ClipboardSyncHttpsTest: public BaseTest {
protected:
  void SetUp() override {
    BaseTest::SetUp();
    original_state_file = config::nvhttp.file_state;
    original_fresh_state = config::sunshine.flags[config::flag::FRESH_STATE];
    original_clipboard_sync = config::stream.clipboard_sync;
    state_file = fs::path {SUNSHINE_TEST_BIN_DIR} / "clipboard_sync_https_state.json";

    config::nvhttp.file_state = state_file.string();
    config::sunshine.flags[config::flag::FRESH_STATE] = false;
    config::stream.clipboard_sync = true;
    nvhttp::test_support::reset_client_state();

    std::error_code remove_error;
    fs::remove(state_file, remove_error);
  }

  void TearDown() override {
    nvhttp::test_support::reset_client_state();
    std::error_code remove_error;
    fs::remove(state_file, remove_error);

    config::nvhttp.file_state = original_state_file;
    config::sunshine.flags[config::flag::FRESH_STATE] = original_fresh_state;
    config::stream.clipboard_sync = original_clipboard_sync;
    BaseTest::TearDown();
  }

private:
  fs::path state_file;  ///< Per-test paired state file path.
  std::string original_state_file;  ///< Saved state file path.
  bool original_fresh_state {false};  ///< Saved fresh-state flag.
  bool original_clipboard_sync {true};  ///< Saved host clipboard toggle.
};

TEST_F(ClipboardSyncHttpsTest, EnforcesAuthToggleActiveStreamAndProtocolOverHttps) {
  const auto server_creds = crypto::gen_creds("SideLantern Clipboard Host", 2048);
  const auto paired_creds = test_utils::certificates::generate_ca_credentials("Paired Client");
  const auto other_creds = test_utils::certificates::generate_ca_credentials("Other Paired Client");
  const auto unknown_creds = test_utils::certificates::generate_ca_credentials("Unknown Client");

  const auto paired_id = nvhttp::test_support::add_client("paired", paired_creds.x509, true);
  const auto other_id = nvhttp::test_support::add_client("other", other_creds.x509, true);
  ASSERT_FALSE(paired_id.empty());
  ASSERT_FALSE(other_id.empty());

  const auto dir = fs::path {SUNSHINE_TEST_BIN_DIR} / "clipboard_sync_https_certs";
  ASSERT_TRUE(fs::create_directories(dir) || fs::is_directory(dir));
  auto cleanup = util::fail_guard([&] {
    std::error_code ec;
    fs::remove_all(dir, ec);
  });
  std::ofstream {dir / "host.cert"} << server_creds.x509;
  std::ofstream {dir / "host.key"} << server_creds.pkey;
  std::ofstream {dir / "paired.cert"} << paired_creds.x509;
  std::ofstream {dir / "paired.key"} << paired_creds.pkey;
  std::ofstream {dir / "other.cert"} << other_creds.x509;
  std::ofstream {dir / "other.key"} << other_creds.pkey;
  std::ofstream {dir / "unknown.cert"} << unknown_creds.x509;
  std::ofstream {dir / "unknown.key"} << unknown_creds.pkey;

  auto backend = std::make_shared<fake_clipboard_backend>();
  backend->set_host_text("host-clipboard-initial");
  auto clipboard_svc = std::make_shared<clipboard_sync::service>(backend);

  std::shared_ptr<SimpleWeb::ScopeRunner> scope;
  auto server = nvhttp::test_support::make_https_server(
    (dir / "host.cert").string(),
    (dir / "host.key").string(),
    scope,
    true,
    {},
    clipboard_svc
  );
  server->io_service = std::make_shared<boost::asio::io_context>();
  server->config.address = "127.0.0.1";
  server->config.port = 0;
  unsigned short port = 0;
  server->start([&](const unsigned short assigned) {
    port = assigned;
  });
  ASSERT_EQ(server->io_service->poll_one(), 1);
  ASSERT_NE(port, 0);
  std::jthread worker {[&] {
    server->io_service->run();
  }};
  auto stop = util::fail_guard([&] {
    server->stop();
  });

  const auto address = "127.0.0.1:" + std::to_string(port);
  auto request = [&](const std::string &who, const std::string &method, const std::string &path, const std::string &body = {}, SimpleWeb::CaseInsensitiveMultimap headers = {}) {
    SimpleWeb::Client<SimpleWeb::HTTPS> client {address, false, (dir / (who + ".cert")).string(), (dir / (who + ".key")).string()};
    const auto response = client.request(method, path, body, headers);
    return std::make_pair(response->status_code, std::string {std::istreambuf_iterator<char>(response->content), {}});
  };

  // 1. Stream modes advertises clipboard_version and clipboard_enabled.
  {
    const auto [status, body] = request("paired", "GET", "/sidelantern/v1/stream-modes");
    EXPECT_EQ(status, "200 OK");
    EXPECT_NE(body.find(R"(clipboard_version="1")"), std::string::npos) << body;
    EXPECT_NE(body.find(R"(clipboard_enabled="1")"), std::string::npos) << body;
  }

  // 2. Unpaired client is rejected with 401 Unauthorized on both GET and PUT without touching backend.
  {
    const auto [get_status, _get_body] = request("unknown", "GET", "/sidelantern/v1/clipboard");
    EXPECT_EQ(get_status, "401 Unauthorized");

    const auto [put_status, _put_body] = request("unknown", "PUT", "/sidelantern/v1/clipboard", R"({"text":"x"})", {{"Content-Type", "application/json"}});
    EXPECT_EQ(put_status, "401 Unauthorized");
    EXPECT_EQ(backend->read_calls.load(), 0);
    EXPECT_EQ(backend->write_calls.load(), 0);
  }

  // 2b. Client disabled mid-connection on keep-alive receives 401 JSON {"error":"device_not_paired"}.
  {
    SimpleWeb::Client<SimpleWeb::HTTPS> keepalive {address, false, (dir / "other.cert").string(), (dir / "other.key").string()};
    const auto ok_resp = keepalive.request("GET", "/test-verified-client");
    ASSERT_EQ(ok_resp->status_code, "200 OK");
    ASSERT_TRUE(nvhttp::set_client_enabled(other_id, false));
    auto reenable = util::fail_guard([&] {
      nvhttp::set_client_enabled(other_id, true);
    });
    const auto denied = keepalive.request("GET", "/sidelantern/v1/clipboard");
    EXPECT_EQ(denied->status_code, "401 Unauthorized");
    const std::string denied_body {std::istreambuf_iterator<char>(denied->content), {}};
    EXPECT_EQ(parse_json_body(denied_body).at("error"), "device_not_paired");
    EXPECT_EQ(backend->read_calls.load(), 0);
  }

  // 3. Paired client without active stream gets 409.
  {
    const auto [status, body] = request("paired", "GET", "/sidelantern/v1/clipboard");
    EXPECT_EQ(status, "409 Conflict");
    EXPECT_EQ(parse_json_body(body).at("error"), "no_active_stream");
    EXPECT_EQ(backend->read_calls.load(), 0);
  }

  // 4. Insert active stream for paired_id.
  const auto session = rtsp_stream::test_support::insert_session(paired_id, "paired", true);
  auto remove_session = util::fail_guard([&] {
    rtsp_stream::test_support::remove_session(session);
  });
  EXPECT_TRUE(rtsp_stream::has_active_session(paired_id));
  EXPECT_FALSE(rtsp_stream::has_active_session(other_id));

  // Another paired client that does NOT own the active stream still gets 409.
  {
    const auto [status, body] = request("other", "GET", "/sidelantern/v1/clipboard");
    EXPECT_EQ(status, "409 Conflict");
    EXPECT_EQ(parse_json_body(body).at("error"), "no_active_stream");
  }

  // 5. Active stream owner gets 200, then 304, then PUTs new text and verifies update.
  {
    const auto [status, body] = request("paired", "GET", "/sidelantern/v1/clipboard?meta_only=1");
    EXPECT_EQ(status, "200 OK");
    const auto json = parse_json_body(body);
    EXPECT_EQ(json.at("revision"), 1);
    EXPECT_EQ(json.at("has_text"), true);
    EXPECT_FALSE(json.contains("text"));

    const auto [status304, body304] = request("paired", "GET", "/sidelantern/v1/clipboard?since=1");
    EXPECT_EQ(status304, "304 Not Modified");
    EXPECT_TRUE(body304.empty());

    const auto [put_status, put_body] = request("paired", "PUT", "/sidelantern/v1/clipboard", R"({"text":"synced via https"})", {{"Content-Type", "application/json; charset=utf-8"}});
    EXPECT_EQ(put_status, "200 OK");
    const auto put_json = parse_json_body(put_body);
    EXPECT_EQ(put_json.at("applied"), true);
    EXPECT_EQ(put_json.at("revision"), 2);
    EXPECT_EQ(backend->text, "synced via https");

    // Large UTF-8 payload (> 64 KiB, <= 1 MiB) succeeds over paired HTTPS.
    const std::string large_text(131072, 'A');
    const auto [large_status, large_body] = request(
      "paired",
      "PUT",
      "/sidelantern/v1/clipboard",
      nlohmann::json {{"text", large_text}}.dump(),
      {{"Content-Type", "application/json"}}
    );
    EXPECT_EQ(large_status, "200 OK");
    EXPECT_EQ(parse_json_body(large_body).at("applied"), true);
    EXPECT_EQ(backend->text.size(), large_text.size());

    // Payload exceeding 1 MiB text limit returns 413 JSON over paired HTTPS.
    const auto [oversized_status, oversized_body] = request(
      "paired",
      "PUT",
      "/sidelantern/v1/clipboard",
      nlohmann::json {{"text", std::string(clipboard_sync::MAX_TEXT_BYTES + 1, 'B')}}.dump(),
      {{"Content-Type", "application/json"}}
    );
    EXPECT_EQ(oversized_status, "413 Payload Too Large");
    EXPECT_EQ(parse_json_body(oversized_body).at("error"), "payload_too_large");
  }

  // 6. Host toggle OFF atomically disables the service, scrubs cache, returns 403, and updates stream-modes without touching backend.
  clipboard_svc->set_enabled(false);
  const int reads_before_disable = backend->read_calls.load();
  const int writes_before_disable = backend->write_calls.load();
  {
    const auto [modes_status, modes_body] = request("paired", "GET", "/sidelantern/v1/stream-modes");
    EXPECT_EQ(modes_status, "200 OK");
    EXPECT_NE(modes_body.find(R"(clipboard_enabled="0")"), std::string::npos) << modes_body;

    const auto [get_status, get_body] = request("paired", "GET", "/sidelantern/v1/clipboard");
    EXPECT_EQ(get_status, "403 Forbidden");
    EXPECT_EQ(parse_json_body(get_body).at("error"), "clipboard_disabled");

    const auto [put_status, put_body] = request("paired", "PUT", "/sidelantern/v1/clipboard", R"({"text":"blocked"})", {{"Content-Type", "application/json"}});
    EXPECT_EQ(put_status, "403 Forbidden");
    EXPECT_EQ(parse_json_body(put_body).at("error"), "clipboard_disabled");
  }
  EXPECT_EQ(backend->read_calls.load(), reads_before_disable);
  EXPECT_EQ(backend->write_calls.load(), writes_before_disable);
}
