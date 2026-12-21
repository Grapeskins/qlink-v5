/**
 * @file tests/unit/platform/macos/test_virtual_display.mm
 * @brief Tests for macOS CGVirtualDisplay management.
 */

#ifdef __APPLE__
  // test includes
  #include "../../../tests_common.h"

  // standard includes
  #include <algorithm>
  #include <filesystem>
  #include <fstream>
  #include <sstream>
  #include <string>
  #include <thread>

  // lib includes
  #include <CoreGraphics/CoreGraphics.h>
  #include <display_device/settings_manager_interface.h>

  // local includes
  #include "src/config.h"
  #include "src/display_device.h"
  #include "src/platform/macos/misc.h"
  #include "src/platform/macos/virtual_display.h"
  #include "src/thread_safe.h"

namespace {
  /**
   * @brief RAII guard ensuring the macOS virtual display is disabled after each test.
   */
  struct virtual_display_guard_t {
    ~virtual_display_guard_t() {
      platf::macos::virtual_display::disable();
    }
  };

  /**
   * @brief Verify that CoreGraphics has published the active display's actual mode.
   * @param display_id The display assigned by CoreGraphics.
   * @param expected The expected physical mode.
   */
  void expect_active_mode(CGDirectDisplayID display_id, const platf::macos::virtual_display::mode_t &expected) {
    auto mode = CGDisplayCopyDisplayMode(display_id);
    ASSERT_NE(mode, nullptr);
    EXPECT_EQ(CGDisplayModeGetPixelWidth(mode), expected.width);
    EXPECT_EQ(CGDisplayModeGetPixelHeight(mode), expected.height);
    CGDisplayModeRelease(mode);
  }
}  // namespace

TEST(MacosVirtualDisplayTest, PresetModesIncludeDefault1080p60) {
  const auto &modes = platf::macos::virtual_display::supported_modes();
  EXPECT_FALSE(modes.empty());
  EXPECT_NE(std::ranges::find(modes, platf::macos::virtual_display::DEFAULT_MODE), modes.end());
  EXPECT_NE(std::ranges::find(modes, platf::macos::virtual_display::mode_t {1920, 1200, 60}), modes.end());
  EXPECT_NE(std::ranges::find(modes, platf::macos::virtual_display::mode_t {2560, 1600, 60}), modes.end());
  EXPECT_NE(std::ranges::find(modes, platf::macos::virtual_display::mode_t {3440, 1440, 60}), modes.end());
  EXPECT_NE(std::ranges::find(modes, platf::macos::virtual_display::mode_t {3840, 2160, 60}), modes.end());
}

TEST(MacosVirtualDisplayTest, SanitizeRequestedModeValidatesCommonAndEdgeCases) {
  using platf::macos::virtual_display::mode_t;
  using platf::macos::virtual_display::sanitize_requested_mode;

  EXPECT_EQ(sanitize_requested_mode(3840, 2160, 60), (mode_t {3840, 2160, 60}));
  EXPECT_EQ(sanitize_requested_mode(3440, 1440, 60), (mode_t {3440, 1440, 60}));
  EXPECT_EQ(sanitize_requested_mode(2560, 1600, 60), (mode_t {2560, 1600, 60}));
  EXPECT_EQ(sanitize_requested_mode(2560, 1440, 120), (mode_t {2560, 1440, 120}));

  // Odd dimensions round down to even pixels; refresh rate clamps to [30, 120] or defaults to 60.
  EXPECT_EQ(sanitize_requested_mode(1921, 1081, 60), (mode_t {1920, 1080, 60}));
  EXPECT_EQ(sanitize_requested_mode(2560, 1440, 0), (mode_t {2560, 1440, 60}));
  EXPECT_EQ(sanitize_requested_mode(2560, 1440, 24), (mode_t {2560, 1440, 30}));
  EXPECT_EQ(sanitize_requested_mode(2560, 1440, 144), (mode_t {2560, 1440, 120}));

  // Dimensions above 3840x2160 scale down proportionally to even pixels within CGVirtualDisplay bounds.
  EXPECT_EQ(sanitize_requested_mode(7680, 4320, 60), (mode_t {3840, 2160, 60}));
  EXPECT_EQ(sanitize_requested_mode(5120, 2160, 60), (mode_t {3840, 1620, 60}));
  EXPECT_EQ(sanitize_requested_mode(5120, 2880, 120), (mode_t {3840, 2160, 120}));
  EXPECT_EQ(sanitize_requested_mode(4096, 2160, 60), (mode_t {3840, 2024, 60}));
  EXPECT_EQ(sanitize_requested_mode(3840, 2400, 60), (mode_t {3456, 2160, 60}));

  // Non-positive, undersized, or extreme-aspect dimensions that scale below minimum height are rejected.
  EXPECT_EQ(sanitize_requested_mode(0, 0, 60), std::nullopt);
  EXPECT_EQ(sanitize_requested_mode(-1920, 1080, 60), std::nullopt);
  EXPECT_EQ(sanitize_requested_mode(320, 240, 60), std::nullopt);
  EXPECT_EQ(sanitize_requested_mode(5000, 500, 60), std::nullopt);
}

TEST(MacosVirtualDisplayTest, ResolveExtendModePrefersClientThenSavedThenDefault) {
  using platf::macos::virtual_display::DEFAULT_MODE;
  using platf::macos::virtual_display::mode_t;
  using platf::macos::virtual_display::resolve_extend_mode;

  const mode_t saved {2560, 1440, 60};
  EXPECT_EQ(resolve_extend_mode(3840, 2160, 60, saved), (mode_t {3840, 2160, 60}));
  EXPECT_EQ(resolve_extend_mode(3440, 1440, 60, saved), (mode_t {3440, 1440, 60}));
  EXPECT_EQ(resolve_extend_mode(2560, 1600, 60, saved), (mode_t {2560, 1600, 60}));

  // Invalid client geometry falls back to saved preference, then DEFAULT_MODE.
  EXPECT_EQ(resolve_extend_mode(0, 0, 0, saved), saved);
  EXPECT_EQ(resolve_extend_mode(0, 0, 0, std::nullopt), DEFAULT_MODE);
  EXPECT_EQ(resolve_extend_mode(-1, 1080, 60, mode_t {100, 100, 60}), DEFAULT_MODE);
}

TEST(MacosVirtualDisplayTest, OrderedModesPlacesPrimaryFirstWithoutDuplicates) {
  using platf::macos::virtual_display::mode_t;
  using platf::macos::virtual_display::ordered_modes_for_primary;
  using platf::macos::virtual_display::supported_modes;

  const mode_t preset_primary {3840, 2160, 60};
  const auto preset_ordered = ordered_modes_for_primary(preset_primary);
  ASSERT_FALSE(preset_ordered.empty());
  EXPECT_EQ(preset_ordered.front(), preset_primary);
  EXPECT_EQ(std::ranges::count(preset_ordered, preset_primary), 1);
  EXPECT_EQ(preset_ordered.size(), supported_modes().size());

  const mode_t custom_primary {3440, 1440, 75};
  const auto custom_ordered = ordered_modes_for_primary(custom_primary);
  ASSERT_FALSE(custom_ordered.empty());
  EXPECT_EQ(custom_ordered.front(), custom_primary);
  EXPECT_EQ(std::ranges::count(custom_ordered, custom_primary), 1);
  EXPECT_EQ(custom_ordered.size(), supported_modes().size() + 1);
}

TEST(MacosVirtualDisplayTest, TraylessHostPublishesAndUpdatesVirtualDisplayMode) {
  if (!platf::macos::virtual_display::is_available()) {
    GTEST_SKIP() << "CGVirtualDisplay is unavailable in this environment.";
  }

  // Prime the mode cache before a background request, as on a running host.
  auto main_mode = CGDisplayCopyDisplayMode(CGMainDisplayID());
  ASSERT_NE(main_mode, nullptr);
  CGDisplayModeRelease(main_mode);
  platf::init_background_application();

  safe::event_t<bool> finished;
  const std::jthread request {[&] {
    auto signal_finished = util::fail_guard([&] {
      finished.raise(true);
    });
    [[maybe_unused]] const virtual_display_guard_t guard;
    const auto default_mode = platf::macos::virtual_display::DEFAULT_MODE;
    ASSERT_TRUE(platf::macos::virtual_display::enable(default_mode));
    const auto initial_id = platf::macos::virtual_display::active_display_id();
    ASSERT_TRUE(initial_id.has_value());
    EXPECT_NE(*initial_id, CGMainDisplayID());
    EXPECT_FALSE(CGDisplayIsInMirrorSet(*initial_id));
    expect_active_mode(*initial_id, default_mode);

    const auto enabled_status = platf::macos::virtual_display::status();
    EXPECT_TRUE(enabled_status.available);
    EXPECT_TRUE(enabled_status.enabled);
    EXPECT_EQ(enabled_status.display_id, *initial_id);
    EXPECT_EQ(enabled_status.current_mode, default_mode);

    const platf::macos::virtual_display::mode_t new_mode {2560, 1440, 60};
    ASSERT_TRUE(platf::macos::virtual_display::enable(new_mode));
    expect_active_mode(*initial_id, new_mode);
    const auto updated_status = platf::macos::virtual_display::status();
    EXPECT_EQ(updated_status.display_id, *initial_id);
    EXPECT_EQ(updated_status.current_mode, new_mode);

    EXPECT_TRUE(platf::macos::virtual_display::disable());
    EXPECT_FALSE(platf::macos::virtual_display::active_display_id().has_value());
    EXPECT_FALSE(platf::macos::virtual_display::status().enabled);
  }};
  platf::run_background_event_loop(finished);
}

TEST(MacosVirtualDisplayTest, ExtendStreamDynamicallyMatchesClientModeAndRestoresPreexisting) {
  if (!platf::macos::virtual_display::is_available()) {
    GTEST_SKIP() << "CGVirtualDisplay is unavailable in this environment.";
  }

  auto main_mode = CGDisplayCopyDisplayMode(CGMainDisplayID());
  ASSERT_NE(main_mode, nullptr);
  CGDisplayModeRelease(main_mode);
  platf::init_background_application();

  safe::event_t<bool> finished;
  const std::jthread request {[&] {
    auto signal_finished = util::fail_guard([&] {
      finished.raise(true);
    });
    [[maybe_unused]] const virtual_display_guard_t guard;

    display_device::stream_display_t target;
    target.device_id = std::string {platf::macos::virtual_display::VIRTUAL_DISPLAY_ID};

    // Case 1: Extend auto-creates virtual display at client's requested 3440x1440@60, then removes on release.
    {
      auto claim = display_device::prepare_stream_display(
        display_device::stream_mode_e::extend,
        target,
        display_device::stream_request_mode_t {3440, 1440, 60, std::nullopt}
      );
      ASSERT_NE(claim, nullptr);
      const auto active_id = platf::macos::virtual_display::active_display_id();
      ASSERT_TRUE(active_id.has_value());
      expect_active_mode(*active_id, {3440, 1440, 60});
    }
    EXPECT_FALSE(platf::macos::virtual_display::active_display_id().has_value());

    // Case 2: Pre-existing manually enabled virtual display at 1920x1080@60 is resized to 2560x1600@60
    // for the extend stream, and restored back to 1920x1080@60 (still enabled) when the stream ends,
    // without overwriting any saved virtual_resolution_file preference.
    const auto temp_res_file = std::filesystem::temp_directory_path() / "sidelantern_test_macos_virtual_res.json";
    const std::string saved_pref = "{\n  \"macos-virtual-sidelantern\": [2560, 1440]\n}\n";
    {
      std::ofstream out {temp_res_file, std::ios::binary | std::ios::trunc};
      out << saved_pref;
    }
    display_device::test_install_settings_manager(nullptr, nullptr, temp_res_file);
    auto cleanup_pref = util::fail_guard([&] {
      display_device::test_reset_display_device();
      std::error_code ec;
      std::filesystem::remove(temp_res_file, ec);
    });

    const platf::macos::virtual_display::mode_t manual_mode {1920, 1080, 60};
    ASSERT_TRUE(platf::macos::virtual_display::enable(manual_mode));
    const auto manual_id = platf::macos::virtual_display::active_display_id();
    ASSERT_TRUE(manual_id.has_value());
    expect_active_mode(*manual_id, manual_mode);

    {
      auto claim = display_device::prepare_stream_display(
        display_device::stream_mode_e::extend,
        target,
        display_device::stream_request_mode_t {2560, 1600, 60, std::nullopt}
      );
      ASSERT_NE(claim, nullptr);
      EXPECT_EQ(platf::macos::virtual_display::active_display_id(), manual_id);
      expect_active_mode(*manual_id, {2560, 1600, 60});
    }

    EXPECT_EQ(platf::macos::virtual_display::active_display_id(), manual_id);
    expect_active_mode(*manual_id, manual_mode);

    {
      std::ifstream in {temp_res_file, std::ios::binary};
      std::ostringstream buffer;
      buffer << in.rdbuf();
      EXPECT_EQ(buffer.str(), saved_pref);
    }

    // Case 3: Toggle OFF keeps existing virtual display resolution untouched and ignores mid-stream sync.
    const bool original_sync = config::video.virtual_display_sync_resolution.load();
    auto restore_sync = util::fail_guard([&] {
      config::video.virtual_display_sync_resolution.store(original_sync);
    });
    config::video.virtual_display_sync_resolution.store(false);
    {
      auto claim = display_device::prepare_stream_display(
        display_device::stream_mode_e::extend,
        target,
        display_device::stream_request_mode_t {3840, 2160, 60, std::nullopt}
      );
      ASSERT_NE(claim, nullptr);
      expect_active_mode(*manual_id, manual_mode);
      EXPECT_FALSE(display_device::sync_active_virtual_display_mode(2560, 1440, 60));
      expect_active_mode(*manual_id, manual_mode);
    }

    // Case 4: Toggle ON mid-stream sync updates mode and preserves original pre-stream restore mode.
    config::video.virtual_display_sync_resolution.store(true);
    {
      auto claim = display_device::prepare_stream_display(
        display_device::stream_mode_e::extend,
        target,
        display_device::stream_request_mode_t {2560, 1440, 60, std::nullopt}
      );
      ASSERT_NE(claim, nullptr);
      expect_active_mode(*manual_id, {2560, 1440, 60});
      EXPECT_TRUE(display_device::sync_active_virtual_display_mode(1280, 720, 60));
      expect_active_mode(*manual_id, {1280, 720, 60});
    }
    EXPECT_EQ(platf::macos::virtual_display::active_display_id(), manual_id);
    expect_active_mode(*manual_id, manual_mode);

    // Case 5: update_mode() returns false and does not create a virtual display when disabled.
    EXPECT_TRUE(platf::macos::virtual_display::disable());
    EXPECT_FALSE(platf::macos::virtual_display::update_mode({1920, 1080, 60}));
    EXPECT_FALSE(platf::macos::virtual_display::active_display_id().has_value());

    // Case 6: Concurrent enable/update_mode/disable/status calls serialize cleanly without deadlock or crash.
    {
      std::jthread t_enable([&] {
        (void) platf::macos::virtual_display::enable(platf::macos::virtual_display::mode_t {1920, 1080, 60});
        (void) platf::macos::virtual_display::update_mode({2560, 1440, 60});
      });
      std::jthread t_disable([&] {
        (void) platf::macos::virtual_display::disable();
      });
      std::jthread t_status([&] {
        for (int i = 0; i < 10; ++i) {
          (void) platf::macos::virtual_display::status();
          (void) platf::macos::virtual_display::active_display_id();
        }
      });
    }
    EXPECT_TRUE(platf::macos::virtual_display::disable());
    EXPECT_FALSE(platf::macos::virtual_display::active_display_id().has_value());
  }};
  platf::run_background_event_loop(finished);
}
#endif
