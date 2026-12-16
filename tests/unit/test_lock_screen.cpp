/**
 * @file tests/unit/test_lock_screen.cpp
 * @brief Unit tests for macOS display wake-and-wait and removal of blocking RFB lock-screen endpoints.
 */

// test includes
#include "../certificate_test_utils.h"
#include "../tests_common.h"

// standard includes
#include <atomic>
#include <filesystem>
#include <fstream>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <utility>

// lib includes
#include <boost/property_tree/ptree.hpp>
#include <display_device/settings_manager_interface.h>
#include <Simple-Web-Server/client_https.hpp>

// local includes
#include <src/config.h>
#include <src/crypto.h>
#include <src/display_device.h>
#include <src/nvhttp.h>
#include <src/process.h>
#include <src/utility.h>
#ifdef __APPLE__
  #include <src/platform/macos/lock_screen.h>
  #include <src/platform/macos/virtual_display.h>
#endif

#ifdef __APPLE__
namespace fs = std::filesystem;

namespace {
  /** @brief Write a text fixture file to disk. */
  void write_fixture(const fs::path &path, const std::string &content) {
    std::ofstream out(path, std::ios::binary | std::ios::trunc);
    ASSERT_TRUE(out.is_open());
    out << content;
  }

  /**
   * @brief Build an active display entry for macOS stream-mode tests.
   *
   * @param device_id Stable display ID.
   * @param display_name CoreGraphics display name string.
   * @param primary Whether the display is primary.
   * @param origin_x Horizontal desktop origin in points.
   * @return Enumerated display with active mode metadata.
   */
  display_device::EnumeratedDevice make_active_display(
    const std::string &device_id,
    const std::string &display_name,
    bool primary,
    int origin_x = 0
  ) {
    return display_device::EnumeratedDevice {
      .m_device_id = device_id,
      .m_display_name = display_name,
      .m_friendly_name = device_id,
      .m_info = display_device::EnumeratedDevice::Info {
        .m_resolution = {1920, 1080},
        .m_resolution_scale = display_device::Rational {1, 1},
        .m_refresh_rate = display_device::Rational {60, 1},
        .m_primary = primary,
        .m_origin_point = {origin_x, 0},
        .m_hdr_state = std::nullopt,
      },
    };
  }

  /**
   * @brief Build an online-but-asleep physical display entry (`CGDisplayIsOnline == 1, CGDisplayIsActive == 0`).
   *
   * @param device_id Stable display ID.
   * @param display_name CoreGraphics display name string.
   * @return Enumerated display without active mode metadata.
   */
  display_device::EnumeratedDevice make_asleep_online_display(
    const std::string &device_id,
    const std::string &display_name
  ) {
    return display_device::EnumeratedDevice {
      .m_device_id = device_id,
      .m_display_name = display_name,
      .m_friendly_name = device_id,
      .m_info = std::nullopt,
    };
  }

  /**
   * @brief Scriptable settings manager stub for testing macOS display wake and re-enumeration.
   */
  class wake_test_settings_manager_t final: public display_device::SettingsManagerInterface {
  public:
    /**
     * @brief Construct a stub backed by a dynamic device-enumeration callback.
     *
     * @param enum_fn Callback returning the current display snapshot on each enumeration.
     */
    explicit wake_test_settings_manager_t(std::function<display_device::EnumeratedDeviceList()> enum_fn):
        enum_fn_ {std::move(enum_fn)} {
    }

    /** @copydoc display_device::SettingsManagerInterface::enumAvailableDevices */
    [[nodiscard]] display_device::EnumeratedDeviceList enumAvailableDevices() const override {
      std::lock_guard lock {mutex_};
      return enum_fn_ ? enum_fn_() : display_device::EnumeratedDeviceList {};
    }

    /** @copydoc display_device::SettingsManagerInterface::getDisplayName */
    [[nodiscard]] std::string getDisplayName(const std::string &device_id) const override {
      const auto devices = enumAvailableDevices();
      for (const auto &device : devices) {
        if (device.m_device_id == device_id) {
          return device.m_display_name;
        }
      }
      return {};
    }

    /** @copydoc display_device::SettingsManagerInterface::applySettings */
    [[nodiscard]] ApplyResult applySettings(const display_device::SingleDisplayConfiguration &) override {
      return ApplyResult::Ok;
    }

    /** @copydoc display_device::SettingsManagerInterface::revertSettings */
    [[nodiscard]] RevertResult revertSettings() override {
      return RevertResult::Ok;
    }

    /** @copydoc display_device::SettingsManagerInterface::resetPersistence */
    [[nodiscard]] bool resetPersistence() override {
      return true;
    }

  private:
    mutable std::mutex mutex_;  ///< Serializes callback invocations across server threads.
    std::function<display_device::EnumeratedDeviceList()> enum_fn_;  ///< Dynamic display snapshot provider.
  };

  /** @brief Ensure test display-device state and wake options are restored on scope exit. */
  struct display_wake_test_guard_t {
    std::string original_output_name {config::video.output_name};  ///< Original configured output_name.

    /** @brief Restore global display-device, output-name, and wake-option state. */
    ~display_wake_test_guard_t() {
      platf::macos::lock_screen::test_support::set_default_wake_options(std::nullopt);
      display_device::test_reset_display_device();
      config::video.output_name = original_output_name;
    }
  };
}  // namespace

TEST(MacOsLockScreenTest, WakeDisplayAndWaitReturnsImmediatelyWhenAwake) {
  std::atomic<int> wake_count {0};
  std::atomic<int> poll_count {0};

  platf::macos::lock_screen::wake_options_t opts;
  opts.timeout_ms = 500;
  opts.poll_interval_ms = 50;
  opts.wake_display_fn = [&]() {
    wake_count.fetch_add(1);
  };
  opts.is_display_asleep_fn = [&]() {
    poll_count.fetch_add(1);
    return false;
  };

  EXPECT_TRUE(platf::macos::lock_screen::wake_display_and_wait(opts));
  EXPECT_EQ(wake_count.load(), 1);
  EXPECT_EQ(poll_count.load(), 1);
}

TEST(MacOsLockScreenTest, WakeDisplayAndWaitPollsUntilDisplayWakes) {
  std::atomic<int> wake_count {0};
  std::atomic<int> poll_count {0};

  platf::macos::lock_screen::wake_options_t opts;
  opts.timeout_ms = 500;
  opts.poll_interval_ms = 5;
  opts.wake_display_fn = [&]() {
    wake_count.fetch_add(1);
  };
  opts.is_display_asleep_fn = [&]() {
    return poll_count.fetch_add(1) < 3;
  };

  EXPECT_TRUE(platf::macos::lock_screen::wake_display_and_wait(opts));
  EXPECT_EQ(wake_count.load(), 1);
  EXPECT_GE(poll_count.load(), 4);
}

TEST(MacOsLockScreenTest, WakeDisplayAndWaitReturnsFalseOnTimeout) {
  std::atomic<int> wake_count {0};

  platf::macos::lock_screen::wake_options_t opts;
  opts.timeout_ms = 30;
  opts.poll_interval_ms = 5;
  opts.wake_display_fn = [&]() {
    wake_count.fetch_add(1);
  };
  opts.is_display_asleep_fn = []() {
    return true;
  };

  EXPECT_FALSE(platf::macos::lock_screen::wake_display_and_wait(opts));
  EXPECT_EQ(wake_count.load(), 1);
}

/** @brief End-to-end mTLS HTTPS tests verifying legacy RFB lock-screen endpoints are removed. */
class LockScreenHttpsTest: public BaseTest {
protected:
  /** @brief Isolate client auth state and reset wake test options. */
  void SetUp() override {
    BaseTest::SetUp();
    original_state_file_ = config::nvhttp.file_state;
    original_fresh_state_ = config::sunshine.flags[config::flag::FRESH_STATE];
    fixture_dir_ = fs::path {SUNSHINE_TEST_BIN_DIR} / "lock_screen_https_test";
    fs::create_directories(fixture_dir_);
    state_file_ = fixture_dir_ / "state.json";

    config::nvhttp.file_state = state_file_.string();
    config::sunshine.flags[config::flag::FRESH_STATE] = false;
    nvhttp::test_support::reset_client_state();
    platf::macos::lock_screen::test_support::set_default_wake_options(std::nullopt);
  }

  /** @brief Restore client auth state, wake options, and clean up temp fixtures. */
  void TearDown() override {
    platf::macos::lock_screen::test_support::set_default_wake_options(std::nullopt);
    nvhttp::test_support::reset_client_state();
    config::nvhttp.file_state = original_state_file_;
    config::sunshine.flags[config::flag::FRESH_STATE] = original_fresh_state_;
    std::error_code ec;
    fs::remove_all(fixture_dir_, ec);
    BaseTest::TearDown();
  }

  fs::path fixture_dir_;  ///< Temporary directory for TLS cert fixtures.
  fs::path state_file_;  ///< Isolated client state file.
  std::string original_state_file_;  ///< Restored after test.
  bool original_fresh_state_ {false};  ///< Restored after test.
};

TEST_F(LockScreenHttpsTest, LegacyLockScreenEndpointsAreNotRegistered) {
  const auto server_creds = crypto::gen_creds("Sunshine lock-screen test host", 2048);

  const auto server_cert = fixture_dir_ / "server.pem";
  const auto server_key = fixture_dir_ / "server.key";
  write_fixture(server_cert, server_creds.x509);
  write_fixture(server_key, server_creds.pkey);

  std::shared_ptr<SimpleWeb::ScopeRunner> scope;
  auto https_server = nvhttp::test_support::make_https_server(server_cert.string(), server_key.string(), scope, true);

  EXPECT_NE(https_server->resource.find("^/sidelantern/v1/manual-video$"), https_server->resource.end());
  EXPECT_EQ(https_server->resource.find("^/sidelantern/v1/lock-screen$"), https_server->resource.end());
  EXPECT_EQ(https_server->resource.find("^/sidelantern/v1/lock-screen/unlock$"), https_server->resource.end());
}

TEST(MacOsLockScreenTest, ValidateStreamRequestWakesAsleepDisplayAndRetriesUntilActive) {
  display_wake_test_guard_t guard;
  config::video.output_name = "edid-ext";

  std::atomic<int> wake_count {0};
  std::atomic<bool> wake_triggered {false};
  std::atomic<int> post_wake_polls {0};

  const auto persistence = display_device::test_make_watched_persistence();
  auto manager = std::make_unique<wake_test_settings_manager_t>([&]() -> display_device::EnumeratedDeviceList {
    // Simulate CoreGraphics taking one additional poll after wake to flip CGDisplayIsActive to 1.
    if (wake_triggered.load() && post_wake_polls.fetch_add(1) >= 1) {
      return {
        make_active_display("edid-main", "1", true, 0),
        make_active_display("edid-ext", "2", false, 1920),
      };
    }
    return {
      make_asleep_online_display("edid-main", "1"),
      make_asleep_online_display("edid-ext", "2"),
    };
  });
  display_device::test_install_settings_manager(std::move(manager), persistence);

  platf::macos::lock_screen::wake_options_t opts;
  opts.timeout_ms = 200;
  opts.poll_interval_ms = 5;
  opts.wake_display_fn = [&]() {
    wake_count.fetch_add(1);
    wake_triggered.store(true);
  };
  opts.is_display_asleep_fn = []() {
    return false;
  };
  platf::macos::lock_screen::test_support::set_default_wake_options(opts);

  {
    boost::property_tree::ptree tree;
    const auto result = nvhttp::test_support::validate_stream_request({{"sidelantern_mode", "primary"}}, tree);
    EXPECT_TRUE(result.accepted);
    EXPECT_EQ(result.device_id, "edid-main");
    EXPECT_EQ(result.display_name, "1");
    EXPECT_TRUE(result.display_woken);
    EXPECT_EQ(wake_count.load(), 1);
    EXPECT_GE(post_wake_polls.load(), 2);
  }

  // Reset asleep state and verify `extend` also wakes and succeeds upon re-enumeration.
  wake_count.store(0);
  wake_triggered.store(false);
  post_wake_polls.store(0);

  {
    boost::property_tree::ptree tree;
    const auto result = nvhttp::test_support::validate_stream_request({{"sidelantern_mode", "extend"}}, tree);
    EXPECT_TRUE(result.accepted);
    EXPECT_EQ(result.device_id, "edid-ext");
    EXPECT_EQ(result.display_name, "2");
    EXPECT_TRUE(result.display_woken);
    EXPECT_EQ(wake_count.load(), 1);
    EXPECT_GE(post_wake_polls.load(), 2);
  }

  // Already-awake display succeeds on the first enumeration without triggering validation-time wake.
  wake_count.store(0);
  {
    boost::property_tree::ptree tree;
    const auto result = nvhttp::test_support::validate_stream_request({{"sidelantern_mode", "primary"}}, tree);
    EXPECT_TRUE(result.accepted);
    EXPECT_EQ(result.device_id, "edid-main");
    EXPECT_FALSE(result.display_woken);
    EXPECT_EQ(wake_count.load(), 0);
  }

  // Vanilla Moonlight requests without `sidelantern_mode` pass validation without waking early.
  {
    boost::property_tree::ptree tree;
    const auto result = nvhttp::test_support::validate_stream_request({}, tree);
    EXPECT_TRUE(result.accepted);
    EXPECT_TRUE(result.device_id.empty());
    EXPECT_FALSE(result.display_woken);
    EXPECT_EQ(wake_count.load(), 0);
  }
}

TEST(MacOsLockScreenTest, ValidateStreamRequestDoesNotWakeForInvalidOrUnsupportedModes) {
  display_wake_test_guard_t guard;

  std::atomic<int> wake_count {0};
  const auto persistence = display_device::test_make_watched_persistence();
  auto manager = std::make_unique<wake_test_settings_manager_t>([]() -> display_device::EnumeratedDeviceList {
    return {make_asleep_online_display("edid-main", "1")};
  });
  display_device::test_install_settings_manager(std::move(manager), persistence);

  platf::macos::lock_screen::wake_options_t opts;
  opts.timeout_ms = 50;
  opts.poll_interval_ms = 5;
  opts.wake_display_fn = [&]() {
    wake_count.fetch_add(1);
  };
  opts.is_display_asleep_fn = []() {
    return false;
  };
  platf::macos::lock_screen::test_support::set_default_wake_options(opts);

  {
    boost::property_tree::ptree tree;
    const auto result = nvhttp::test_support::validate_stream_request({{"sidelantern_mode", "bogus"}}, tree);
    EXPECT_FALSE(result.accepted);
    EXPECT_EQ(tree.get<int>("root.<xmlattr>.status_code"), 400);
    EXPECT_EQ(tree.get<std::string>("root.sidelantern_reason"), "unknown_mode");
    EXPECT_EQ(wake_count.load(), 0);
  }

  {
    boost::property_tree::ptree tree;
    const auto result = nvhttp::test_support::validate_stream_request({{"sidelantern_mode", "secondary"}}, tree);
    EXPECT_FALSE(result.accepted);
    EXPECT_EQ(tree.get<int>("root.<xmlattr>.status_code"), 501);
    EXPECT_EQ(tree.get<std::string>("root.sidelantern_reason"), "unsupported_platform");
    EXPECT_EQ(wake_count.load(), 0);
  }
}

TEST(MacOsLockScreenTest, ValidateStreamRequestRejects503WhenDisplayRemainsAsleepAfterWakeTimeout) {
  display_wake_test_guard_t guard;

  std::atomic<int> wake_count {0};
  const auto persistence = display_device::test_make_watched_persistence();
  auto manager = std::make_unique<wake_test_settings_manager_t>([]() -> display_device::EnumeratedDeviceList {
    return {make_asleep_online_display("edid-main", "1")};
  });
  display_device::test_install_settings_manager(std::move(manager), persistence);

  platf::macos::lock_screen::wake_options_t opts;
  opts.timeout_ms = 25;
  opts.poll_interval_ms = 5;
  opts.wake_display_fn = [&]() {
    wake_count.fetch_add(1);
  };
  opts.is_display_asleep_fn = []() {
    return false;
  };
  platf::macos::lock_screen::test_support::set_default_wake_options(opts);

  boost::property_tree::ptree tree;
  const auto result = nvhttp::test_support::validate_stream_request({{"sidelantern_mode", "primary"}}, tree);
  EXPECT_FALSE(result.accepted);
  EXPECT_EQ(tree.get<int>("root.<xmlattr>.status_code"), 503);
  EXPECT_EQ(tree.get<std::string>("root.sidelantern_reason"), "primary_display_unavailable");
  EXPECT_EQ(wake_count.load(), 1);
}

TEST_F(LockScreenHttpsTest, LaunchResumeAndStreamModesHandleAsleepDisplayCleanly) {
  display_wake_test_guard_t display_guard;
  const int original_lan_encryption_mode = config::stream.lan_encryption_mode;
  auto restore_encryption = util::fail_guard([&]() {
    config::stream.lan_encryption_mode = original_lan_encryption_mode;
  });
  config::stream.lan_encryption_mode = config::ENCRYPTION_MODE_MANDATORY;
  config::video.output_name = "edid-ext";

  const auto server_creds = crypto::gen_creds("Sunshine lock-screen test host", 2048);
  const auto client_creds = test_utils::certificates::generate_ca_credentials("Sunshine lock-screen client");
  const auto client_uuid = nvhttp::test_support::add_client("client", client_creds.x509, true);
  ASSERT_FALSE(client_uuid.empty());

  const auto server_cert = fixture_dir_ / "server.pem";
  const auto server_key = fixture_dir_ / "server.key";
  const auto client_cert = fixture_dir_ / "client.pem";
  const auto client_key = fixture_dir_ / "client.key";
  write_fixture(server_cert, server_creds.x509);
  write_fixture(server_key, server_creds.pkey);
  write_fixture(client_cert, client_creds.x509);
  write_fixture(client_key, client_creds.pkey);

  std::shared_ptr<SimpleWeb::ScopeRunner> scope;
  auto server = nvhttp::test_support::make_https_server(server_cert.string(), server_key.string(), scope, true);
  server->io_service = std::make_shared<boost::asio::io_context>();
  server->config.address = "127.0.0.1";
  server->config.port = 0;
  unsigned short port = 0;
  server->start([&](const unsigned short assigned) {
    port = assigned;
  });
  ASSERT_EQ(server->io_service->poll_one(), 1);
  ASSERT_NE(port, 0);
  std::jthread worker {[&]() {
    server->io_service->run();
  }};
  auto stop_server = util::fail_guard([&]() {
    server->stop();
  });

  const auto address = "127.0.0.1:" + std::to_string(port);
  const auto request_get = [&](const std::string &path) {
    SimpleWeb::Client<SimpleWeb::HTTPS> client {address, false, client_cert.string(), client_key.string()};
    client.config.timeout = client.config.timeout_connect = 2;
    const auto response = client.request("GET", path);
    return response->content.string();
  };

  std::atomic<int> wake_count {0};
  std::atomic<bool> display_awake {false};
  std::atomic<bool> headless {false};
  std::atomic<bool> single_display_only {false};

  const auto persistence = display_device::test_make_watched_persistence();
  auto manager = std::make_unique<wake_test_settings_manager_t>([&]() -> display_device::EnumeratedDeviceList {
    if (headless.load()) {
      return {};
    }
    if (display_awake.load()) {
      if (single_display_only.load()) {
        return {make_active_display("edid-main", "1", true, 0)};
      }
      return {
        make_active_display("edid-main", "1", true, 0),
        make_active_display("edid-ext", "2", false, 1920),
      };
    }
    if (single_display_only.load()) {
      return {make_asleep_online_display("edid-main", "1")};
    }
    return {
      make_asleep_online_display("edid-main", "1"),
      make_asleep_online_display("edid-ext", "2"),
    };
  });
  display_device::test_install_settings_manager(std::move(manager), persistence);

  platf::macos::lock_screen::wake_options_t opts;
  opts.timeout_ms = 200;
  opts.poll_interval_ms = 5;
  opts.wake_display_fn = [&]() {
    wake_count.fetch_add(1);
    display_awake.store(true);
  };
  opts.is_display_asleep_fn = [&]() {
    return !display_awake.load();
  };
  platf::macos::lock_screen::test_support::set_default_wake_options(opts);

  // Passive /sidelantern/v1/stream-modes probe while asleep reports primary (and extend) available without waking.
  {
    const auto modes = request_get("/sidelantern/v1/stream-modes");
    EXPECT_NE(modes.find("status_code=\"200\""), std::string::npos) << modes;
    EXPECT_NE(modes.find("<mode id=\"primary\" available=\"1\" reason=\"\"/>"), std::string::npos) << modes;
    EXPECT_NE(modes.find("<mode id=\"secondary\" available=\"0\" reason=\"unsupported_platform\"/>"), std::string::npos) << modes;
    EXPECT_NE(modes.find("<mode id=\"extend\" available=\"1\" reason=\"\"/>"), std::string::npos) << modes;
    EXPECT_EQ(wake_count.load(), 0);
  }

  // Single asleep built-in display without configured output_name reports primary available and extend according to virtual display availability.
  {
    single_display_only.store(true);
    config::video.output_name.clear();
    const auto modes = request_get("/sidelantern/v1/stream-modes");
    EXPECT_NE(modes.find("<mode id=\"primary\" available=\"1\" reason=\"\"/>"), std::string::npos) << modes;
    if (platf::macos::virtual_display::is_available()) {
      EXPECT_NE(modes.find("<mode id=\"extend\" available=\"1\" reason=\"\"/>"), std::string::npos) << modes;
    } else {
      EXPECT_NE(modes.find("<mode id=\"extend\" available=\"0\" reason=\"secondary_display_unavailable\"/>"), std::string::npos) << modes;
    }
    EXPECT_EQ(wake_count.load(), 0);
    single_display_only.store(false);
    config::video.output_name = "edid-ext";
  }

  // Headless Mac with zero online physical displays still reports primary and extend unavailable.
  {
    headless.store(true);
    const auto modes = request_get("/sidelantern/v1/stream-modes");
    EXPECT_NE(modes.find("<mode id=\"primary\" available=\"0\" reason=\"primary_display_unavailable\"/>"), std::string::npos) << modes;
    EXPECT_NE(modes.find("<mode id=\"extend\" available=\"0\" reason=\"secondary_display_unavailable\"/>"), std::string::npos) << modes;
    EXPECT_EQ(wake_count.load(), 0);
    headless.store(false);
  }

  // Unknown mode on /launch and /resume returns 400 without waking the display.
  for (const auto *path : {"/launch?sidelantern_mode=bogus", "/resume?sidelantern_mode=bogus"}) {
    const auto body = request_get(path);
    EXPECT_NE(body.find("status_code=\"400\""), std::string::npos) << body;
    EXPECT_NE(body.find("unknown_mode"), std::string::npos) << body;
    EXPECT_EQ(wake_count.load(), 0);
  }

  // Missing parameters on /launch or no running app on /resume must not wake the display.
  {
    const auto missing = request_get("/launch?sidelantern_mode=primary");
    EXPECT_NE(missing.find("status_code=\"400\""), std::string::npos) << missing;
    EXPECT_EQ(wake_count.load(), 0);

    const auto no_app = request_get("/resume?sidelantern_mode=primary&rikeyid=1&rikey=46464646464646464646464646464646");
    EXPECT_NE(no_app.find("status_code=\"503\""), std::string::npos) << no_app;
    EXPECT_NE(no_app.find("No running app to resume"), std::string::npos) << no_app;
    EXPECT_EQ(wake_count.load(), 0);
  }

  // /launch with primary and extend while asleep wakes once and advances past mode validation (hitting mandatory encryption 403, not 503).
  for (const auto *mode : {"primary", "extend"}) {
    wake_count.store(0);
    display_awake.store(false);
    const std::string path = std::string {"/launch?sidelantern_mode="} + mode + "&appid=0&localAudioPlayMode=1&rikeyid=1&rikey=46464646464646464646464646464646";
    const auto body = request_get(path);
    EXPECT_EQ(wake_count.load(), 1) << "mode=" << mode << " body=" << body;
    EXPECT_EQ(body.find("primary_display_unavailable"), std::string::npos) << body;
    EXPECT_EQ(body.find("secondary_display_unavailable"), std::string::npos) << body;
    EXPECT_NE(body.find("status_code=\"403\""), std::string::npos) << body;
  }

  // /resume with a running placebo app while asleep wakes once and advances past mode validation.
  {
    auto saved_proc = std::move(proc::proc);
    auto restore_proc = util::fail_guard([&]() {
      proc::proc.terminate();
      proc::proc = std::move(saved_proc);
    });
    proc::ctx_t placebo_app;
    placebo_app.id = "42";
    placebo_app.name = "Placebo";
    proc::proc = proc::proc_t {boost::process::v1::environment {}, {std::move(placebo_app)}};
    auto dummy_session = std::make_shared<rtsp_stream::launch_session_t>();
    ASSERT_EQ(proc::proc.execute(42, dummy_session), 0);
    ASSERT_EQ(proc::proc.running(), 42);

    for (const auto *mode : {"primary", "extend"}) {
      wake_count.store(0);
      display_awake.store(false);
      const std::string path = std::string {"/resume?sidelantern_mode="} + mode + "&rikeyid=1&rikey=46464646464646464646464646464646";
      const auto body = request_get(path);
      EXPECT_EQ(wake_count.load(), 1) << "mode=" << mode << " body=" << body;
      EXPECT_EQ(body.find("primary_display_unavailable"), std::string::npos) << body;
      EXPECT_EQ(body.find("secondary_display_unavailable"), std::string::npos) << body;
      EXPECT_NE(body.find("status_code=\"403\""), std::string::npos) << body;
    }
  }
}
#endif
