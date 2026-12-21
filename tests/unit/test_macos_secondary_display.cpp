/**
 * @file tests/unit/test_macos_secondary_display.cpp
 * @brief Unit tests for macOS secondary display recovery, dimming, power callbacks, and virtual display guards.
 */

// test includes
#include "../tests_common.h"

// standard includes
#include <cmath>
#include <filesystem>
#include <fstream>
#include <limits>
#include <optional>
#include <string>
#include <vector>

// local includes
#include "src/display_device.h"
#include "src/platform/macos/secondary_display_helpers.h"
#include "src/utility.h"

#ifdef __APPLE__
  // platform includes
  #include <IOKit/IOMessage.h>

  // local includes
  #include "src/platform/macos/secondary_display.h"
#endif

namespace sd = platf::macos::secondary_display;

TEST(MacosSecondaryDisplayHelpersTest, SelectPhysicalDisplaysExcludesVirtualZeroAndDuplicates) {
  const std::vector<sd::online_display_info_t> online {
    {.display_id = 0, .is_builtin = false, .mirror_of = 0, .brightness = 0.5f},
    {.display_id = 42, .is_builtin = false, .mirror_of = 0, .brightness = std::nullopt},
    {.display_id = 1, .is_builtin = true, .mirror_of = 42, .brightness = 0.72f},
    {.display_id = 1, .is_builtin = true, .mirror_of = 0, .brightness = 0.10f},
    {.display_id = 2, .is_builtin = false, .mirror_of = 1, .brightness = 1.4f},
    {.display_id = 3, .is_builtin = false, .mirror_of = 3, .brightness = std::numeric_limits<float>::quiet_NaN()},
  };

  const auto physical = sd::select_physical_displays(online, 42);
  ASSERT_EQ(physical.size(), 3U);

  EXPECT_EQ(physical[0].display_id, 1U);
  EXPECT_TRUE(physical[0].is_builtin);
  ASSERT_TRUE(physical[0].original_brightness.has_value());
  EXPECT_FLOAT_EQ(*physical[0].original_brightness, 0.72f);
  EXPECT_EQ(physical[0].original_mirror_of, 0U);

  EXPECT_EQ(physical[1].display_id, 2U);
  EXPECT_FALSE(physical[1].is_builtin);
  ASSERT_TRUE(physical[1].original_brightness.has_value());
  EXPECT_FLOAT_EQ(*physical[1].original_brightness, 1.0f);
  EXPECT_EQ(physical[1].original_mirror_of, 1U);

  EXPECT_EQ(physical[2].display_id, 3U);
  EXPECT_FALSE(physical[2].is_builtin);
  EXPECT_FALSE(physical[2].original_brightness.has_value());
  EXPECT_EQ(physical[2].original_mirror_of, 0U);
}

TEST(MacosSecondaryDisplayHelpersTest, SelectPhysicalDisplaysHandlesHeadlessEmptyList) {
  EXPECT_TRUE(sd::select_physical_displays({}, 99).empty());
  const std::vector<sd::online_display_info_t> virtual_only {
    {.display_id = 99, .is_builtin = false, .mirror_of = 0, .brightness = std::nullopt},
  };
  EXPECT_TRUE(sd::select_physical_displays(virtual_only, 99).empty());
}

TEST(MacosSecondaryDisplayHelpersTest, ShouldDimDisplaySkipsUnsupportedMonitors) {
  EXPECT_TRUE(sd::should_dim_display({.display_id = 1, .is_builtin = true, .original_brightness = 0.65f, .original_mirror_of = 0}));
  EXPECT_TRUE(sd::should_dim_display({.display_id = 2, .is_builtin = false, .original_brightness = 0.0f, .original_mirror_of = 0}));
  EXPECT_FALSE(sd::should_dim_display({.display_id = 3, .is_builtin = false, .original_brightness = std::nullopt, .original_mirror_of = 0}));
  EXPECT_FALSE(sd::should_dim_display({.display_id = 4, .is_builtin = true, .original_brightness = std::numeric_limits<float>::infinity(), .original_mirror_of = 0}));
}

TEST(MacosSecondaryDisplayHelpersTest, ResolveBrightnessToRestoreRespectsManualAdjustment) {
  const sd::recovery_display_entry_t bright_panel {
    .display_id = 1,
    .is_builtin = true,
    .original_brightness = 0.75f,
    .original_mirror_of = 0,
  };

  // Still dimmed below threshold -> restore original brightness.
  EXPECT_EQ(sd::resolve_brightness_to_restore(bright_panel, 0.0f), 0.75f);
  EXPECT_EQ(sd::resolve_brightness_to_restore(bright_panel, 0.049f), 0.75f);

  // User manually raised brightness >= 0.05 -> preserve user setting.
  EXPECT_EQ(sd::resolve_brightness_to_restore(bright_panel, 0.05f), std::nullopt);
  EXPECT_EQ(sd::resolve_brightness_to_restore(bright_panel, 0.55f), std::nullopt);

  // Unreadable current brightness or non-finite value -> do not write.
  EXPECT_EQ(sd::resolve_brightness_to_restore(bright_panel, std::nullopt), std::nullopt);
  EXPECT_EQ(sd::resolve_brightness_to_restore(bright_panel, std::numeric_limits<float>::quiet_NaN()), std::nullopt);

  // Display was already effectively off before the session -> leave unchanged.
  const sd::recovery_display_entry_t dark_panel {
    .display_id = 1,
    .is_builtin = true,
    .original_brightness = 0.02f,
    .original_mirror_of = 0,
  };
  EXPECT_EQ(sd::resolve_brightness_to_restore(dark_panel, 0.0f), std::nullopt);

  // Unsupported external monitor -> never write brightness.
  const sd::recovery_display_entry_t external_panel {
    .display_id = 2,
    .is_builtin = false,
    .original_brightness = std::nullopt,
    .original_mirror_of = 0,
  };
  EXPECT_EQ(sd::resolve_brightness_to_restore(external_panel, 0.0f), std::nullopt);
}

TEST(MacosSecondaryDisplayHelpersTest, ResolveMirrorTargetToRestoreHandlesTeardownAndCrashRecovery) {
  const sd::recovery_display_entry_t unmirrored_entry {
    .display_id = 1,
    .is_builtin = true,
    .original_brightness = 0.6f,
    .original_mirror_of = 0,
  };
  const sd::recovery_display_entry_t mirrored_entry {
    .display_id = 2,
    .is_builtin = false,
    .original_brightness = std::nullopt,
    .original_mirror_of = 1,
  };

  // Normal teardown unmirrors display pointing at session virtual ID.
  EXPECT_EQ(sd::resolve_mirror_target_to_restore(unmirrored_entry, 42, 42, {1, 2, 42}, false), 0U);
  // Normal teardown restores prior online mirror master.
  EXPECT_EQ(sd::resolve_mirror_target_to_restore(mirrored_entry, 42, 42, {1, 2, 42}, false), 1U);
  // Prior mirror master offline -> unmirror to 0.
  EXPECT_EQ(sd::resolve_mirror_target_to_restore(mirrored_entry, 42, 42, {2, 42}, false), 0U);
  // User switched mirror target to a different online display -> do not override.
  EXPECT_EQ(sd::resolve_mirror_target_to_restore(unmirrored_entry, 5, 42, {1, 5, 42}, false), std::nullopt);
  // Already unmirrored -> no-op.
  EXPECT_EQ(sd::resolve_mirror_target_to_restore(unmirrored_entry, 0, 42, {1, 42}, false), std::nullopt);

  // Crash recovery unmirrors display pointing at a missing/destroyed display even if ID differs.
  EXPECT_EQ(sd::resolve_mirror_target_to_restore(unmirrored_entry, 77, 42, {1}, true), 0U);
  EXPECT_EQ(sd::resolve_mirror_target_to_restore(mirrored_entry, 77, 42, {1, 2}, true), 1U);
  // Crash recovery leaves a display alone if it is mirroring another currently online physical display.
  EXPECT_EQ(sd::resolve_mirror_target_to_restore(unmirrored_entry, 2, 42, {1, 2}, true), std::nullopt);
}

TEST(MacosSecondaryDisplayHelpersTest, RecoveryJsonRoundTripAndValidation) {
  const sd::recovery_state_t original {
    .schema_version = sd::RECOVERY_SCHEMA_VERSION,
    .virtual_display_id = 42,
    .displays = {
      {.display_id = 1, .is_builtin = true, .original_brightness = 0.625f, .original_mirror_of = 0},
      {.display_id = 2, .is_builtin = false, .original_brightness = std::nullopt, .original_mirror_of = 1},
    },
  };

  const auto serialized = sd::serialize_recovery_state(original);
  const auto parsed = sd::parse_recovery_state(serialized);
  ASSERT_TRUE(parsed.has_value());
  EXPECT_EQ(*parsed, original);

  // Reject malformed or unsupported documents.
  EXPECT_EQ(sd::parse_recovery_state("not json"), std::nullopt);
  EXPECT_EQ(sd::parse_recovery_state("[]"), std::nullopt);
  EXPECT_EQ(sd::parse_recovery_state(R"({"schema_version": 2, "virtual_display_id": 42, "displays": []})"), std::nullopt);
  EXPECT_EQ(sd::parse_recovery_state(R"({"schema_version": 1, "virtual_display_id": 42, "displays": [{"display_id": 0, "is_builtin": true}]})"), std::nullopt);
  EXPECT_EQ(sd::parse_recovery_state(R"({"schema_version": 1, "virtual_display_id": 42, "displays": [{"display_id": 1, "is_builtin": "yes"}]})"), std::nullopt);
  EXPECT_EQ(sd::parse_recovery_state(R"({"schema_version": 1, "virtual_display_id": 42, "displays": [{"display_id": 1, "is_builtin": true, "original_brightness": "bright"}]})"), std::nullopt);
  EXPECT_EQ(sd::parse_recovery_state(R"({"schema_version": 1, "virtual_display_id": 42, "displays": [{"display_id": 1, "is_builtin": true, "original_mirror_of": -1}]})"), std::nullopt);
}

TEST(MacosSecondaryDisplayHelpersTest, RecoveryFileAtomicWriteReadAndRemove) {
  const auto dir = std::filesystem::temp_directory_path() / "sidelantern_test_macos_secondary_recovery";
  const auto file = dir / "nested" / "macos_display_recovery.json";
  auto cleanup = util::fail_guard([&] {
    std::error_code ec;
    std::filesystem::remove_all(dir, ec);
  });

  EXPECT_FALSE(sd::write_recovery_file({}, {}));
  EXPECT_EQ(sd::read_recovery_file({}), std::nullopt);
  EXPECT_EQ(sd::read_recovery_file(file), std::nullopt);

  const sd::recovery_state_t state {
    .schema_version = sd::RECOVERY_SCHEMA_VERSION,
    .virtual_display_id = 55,
    .displays = {
      {.display_id = 1, .is_builtin = true, .original_brightness = 0.5f, .original_mirror_of = 0},
    },
  };
  ASSERT_TRUE(sd::write_recovery_file(file, state));
  EXPECT_TRUE(std::filesystem::exists(file));
  EXPECT_FALSE(std::filesystem::exists(file.string() + ".tmp"));

  const auto loaded = sd::read_recovery_file(file);
  ASSERT_TRUE(loaded.has_value());
  EXPECT_EQ(*loaded, state);

  sd::remove_recovery_file(file);
  EXPECT_FALSE(std::filesystem::exists(file));
  sd::remove_recovery_file({});
}

TEST(MacosSecondaryDisplayHelpersTest, FinalizeRecoveryFileRetainsUnrestoredEntriesAndDeletesOnSuccess) {
  const auto dir = std::filesystem::temp_directory_path() / "sidelantern_test_macos_secondary_finalize";
  const auto file = dir / "macos_display_recovery.json";
  auto cleanup = util::fail_guard([&] {
    std::error_code ec;
    std::filesystem::remove_all(dir, ec);
  });

  const sd::recovery_state_t original {
    .schema_version = sd::RECOVERY_SCHEMA_VERSION,
    .virtual_display_id = 42,
    .displays = {
      {.display_id = 1, .is_builtin = true, .original_brightness = 0.75f, .original_mirror_of = 0},
      {.display_id = 2, .is_builtin = false, .original_brightness = 0.60f, .original_mirror_of = 1},
    },
  };

  // Partial brightness failure retains only display 1 with its brightness intact.
  ASSERT_TRUE(sd::write_recovery_file(file, original));
  sd::restoration_failures_t brightness_failure;
  brightness_failure.brightness_failed_ids.insert(1);
  EXPECT_FALSE(sd::finalize_recovery_file(file, original, brightness_failure));
  ASSERT_TRUE(std::filesystem::exists(file));
  const auto after_brightness_failure = sd::read_recovery_file(file);
  ASSERT_TRUE(after_brightness_failure.has_value());
  ASSERT_EQ(after_brightness_failure->displays.size(), 1U);
  EXPECT_EQ(after_brightness_failure->displays[0].display_id, 1U);
  ASSERT_TRUE(after_brightness_failure->displays[0].original_brightness.has_value());
  EXPECT_FLOAT_EQ(*after_brightness_failure->displays[0].original_brightness, 0.75f);

  // Mirror-only failure clears original_brightness for the retained entry so brightness is not re-written later.
  ASSERT_TRUE(sd::write_recovery_file(file, original));
  sd::restoration_failures_t mirror_failure;
  mirror_failure.mirror_failed_ids.insert(2);
  EXPECT_FALSE(sd::finalize_recovery_file(file, original, mirror_failure));
  ASSERT_TRUE(std::filesystem::exists(file));
  const auto after_mirror_failure = sd::read_recovery_file(file);
  ASSERT_TRUE(after_mirror_failure.has_value());
  ASSERT_EQ(after_mirror_failure->displays.size(), 1U);
  EXPECT_EQ(after_mirror_failure->displays[0].display_id, 2U);
  EXPECT_FALSE(after_mirror_failure->displays[0].original_brightness.has_value());
  EXPECT_EQ(after_mirror_failure->displays[0].original_mirror_of, 1U);

  // Complete restoration deletes the recovery file.
  const sd::restoration_failures_t no_failures;
  EXPECT_TRUE(sd::finalize_recovery_file(file, *after_mirror_failure, no_failures));
  EXPECT_FALSE(std::filesystem::exists(file));
}

TEST(MacosSecondaryDisplayHelpersTest, CheckMacosVirtualDisplayMutationGuardBlocksMidActivationAndActiveStreams) {
  // Mid-activation claim blocks both disable and enable/mode change even when active_sessions() is empty.
  const auto claimed_without_stream = display_device::check_macos_virtual_display_mutation_guard(
    std::nullopt,
    {},
    false,
    {},
    true,
    false
  );
  ASSERT_TRUE(claimed_without_stream.has_value());
  EXPECT_EQ(claimed_without_stream->http_status, 409);
  EXPECT_EQ(claimed_without_stream->error, "stream_active");

  // Active secondary display mirror session blocks mutations independently of stream_active.
  const auto secondary_active = display_device::check_macos_virtual_display_mutation_guard(
    42,
    {},
    false,
    {},
    false,
    true
  );
  ASSERT_TRUE(secondary_active.has_value());
  EXPECT_EQ(secondary_active->http_status, 409);
  EXPECT_EQ(secondary_active->error, "stream_active");

  // Active RTSP stream capturing the virtual display blocks mutations.
  const auto stream_capturing_virtual = display_device::check_macos_virtual_display_mutation_guard(
    42,
    {},
    true,
    "42",
    false,
    false
  );
  ASSERT_TRUE(stream_capturing_virtual.has_value());
  EXPECT_EQ(stream_capturing_virtual->http_status, 409);
  EXPECT_EQ(stream_capturing_virtual->error, "stream_active");

  // Active RTSP stream with output_name configured to macOS virtual display blocks mutations.
  const auto stream_configured_virtual = display_device::check_macos_virtual_display_mutation_guard(
    42,
    "macos-virtual-sidelantern",
    true,
    {},
    false,
    false
  );
  ASSERT_TRUE(stream_configured_virtual.has_value());
  EXPECT_EQ(stream_configured_virtual->http_status, 409);
  EXPECT_EQ(stream_configured_virtual->error, "stream_active");

  // Streaming an unrelated physical display with no claim or secondary session allows mutations.
  EXPECT_FALSE(display_device::check_macos_virtual_display_mutation_guard(42, "1", true, "1", false, false).has_value());

  // Idle host allows mutations.
  EXPECT_FALSE(display_device::check_macos_virtual_display_mutation_guard(std::nullopt, {}, false, {}, false, false).has_value());
}

#ifdef __APPLE__
TEST(MacosSecondaryDisplayTest, RecoverStaleHandlesMissingAndCorruptFilesAndDeactivateIsIdempotent) {
  const auto dir = std::filesystem::temp_directory_path() / "sidelantern_test_macos_secondary_runtime";
  const auto file = dir / "macos_display_recovery.json";
  sd::test_set_recovery_file_path(file);
  auto cleanup = util::fail_guard([&] {
    sd::test_set_ops(std::nullopt);
    sd::test_set_recovery_file_path({});
    std::error_code ec;
    std::filesystem::remove_all(dir, ec);
  });

  EXPECT_FALSE(sd::is_active());
  sd::deactivate_and_restore();
  EXPECT_FALSE(sd::is_active());

  // Missing file is a clean no-op.
  sd::recover_stale_secondary_display();
  EXPECT_FALSE(std::filesystem::exists(file));

  // Corrupt file is deleted safely.
  std::filesystem::create_directories(dir);
  {
    std::ofstream out {file, std::ios::binary | std::ios::trunc};
    out << "{corrupt";
  }
  ASSERT_TRUE(std::filesystem::exists(file));
  sd::recover_stale_secondary_display();
  EXPECT_FALSE(std::filesystem::exists(file));
}

TEST(MacosSecondaryDisplayTest, PowerMonitorRegistersDeregistersAndRestoresSynchronouslyBeforeSleep) {
  // Verify real IORegisterForSystemPower + IONotificationPortSetDispatchQueue + clean teardown.
  EXPECT_TRUE(sd::test_exercise_power_monitor_registration());

  const auto dir = std::filesystem::temp_directory_path() / "sidelantern_test_macos_secondary_power";
  const auto file = dir / "macos_display_recovery.json";
  std::vector<std::string> events;
  float display1_brightness = 0.0f;
  float display2_brightness = 0.35f;  // Manually raised by user >= 0.05f.

  auto cleanup = util::fail_guard([&] {
    sd::deactivate_and_restore();
    sd::test_set_ops(std::nullopt);
    sd::test_set_recovery_file_path({});
    std::error_code ec;
    std::filesystem::remove_all(dir, ec);
  });

  sd::test_ops_t ops;
  ops.online_display_ids = [] {
    return std::vector<std::uint32_t> {1, 2, 42};
  };
  ops.read_brightness = [&](std::uint32_t id) -> std::optional<float> {
    if (id == 1) {
      return display1_brightness;
    }
    if (id == 2) {
      return display2_brightness;
    }
    return std::nullopt;
  };
  ops.write_brightness = [&](std::uint32_t id, float value) {
    events.push_back("brightness:" + std::to_string(id));
    if (id == 1) {
      display1_brightness = value;
      return true;
    }
    if (id == 2) {
      display2_brightness = value;
      return true;
    }
    return false;
  };
  ops.get_mirror_of = [](std::uint32_t) {
    return 0U;
  };
  ops.allow_power_change = [&](std::intptr_t id) {
    events.push_back("allow:" + std::to_string(id));
  };
  sd::test_set_ops(ops);

  const sd::recovery_state_t session {
    .schema_version = sd::RECOVERY_SCHEMA_VERSION,
    .virtual_display_id = 42,
    .displays = {
      {.display_id = 1, .is_builtin = true, .original_brightness = 0.72f, .original_mirror_of = 0},
      {.display_id = 2, .is_builtin = false, .original_brightness = 0.80f, .original_mirror_of = 0},
    },
  };
  sd::test_seed_active_session(session, file);
  ASSERT_TRUE(sd::is_active());

  // kIOMessageCanSystemSleep acknowledges without touching display brightness.
  sd::test_dispatch_power_message(kIOMessageCanSystemSleep, 101);
  ASSERT_EQ(events.size(), 1U);
  EXPECT_EQ(events[0], "allow:101");
  EXPECT_FLOAT_EQ(display1_brightness, 0.0f);
  EXPECT_FLOAT_EQ(display2_brightness, 0.35f);

  // kIOMessageSystemWillSleep restores dimmed panel synchronously BEFORE calling IOAllowPowerChange,
  // while preserving user's manual brightness >= 0.05 on display 2.
  events.clear();
  sd::test_dispatch_power_message(kIOMessageSystemWillSleep, 202);
  ASSERT_EQ(events.size(), 2U);
  EXPECT_EQ(events[0], "brightness:1");
  EXPECT_EQ(events[1], "allow:202");
  EXPECT_FLOAT_EQ(display1_brightness, 0.72f);
  EXPECT_FLOAT_EQ(display2_brightness, 0.35f);
}

TEST(MacosSecondaryDisplayTest, DeactivateAndRecoverRetainRecoveryFileOnFailureAndDeleteOnSuccess) {
  const auto dir = std::filesystem::temp_directory_path() / "sidelantern_test_macos_secondary_retain";
  const auto file = dir / "macos_display_recovery.json";
  sd::test_set_recovery_file_path(file);

  auto cleanup = util::fail_guard([&] {
    sd::deactivate_and_restore();
    sd::test_set_ops(std::nullopt);
    sd::test_set_recovery_file_path({});
    std::error_code ec;
    std::filesystem::remove_all(dir, ec);
  });

  bool fail_brightness_display1 = true;
  bool fail_mirror_apply = false;
  float display1_brightness = 0.0f;
  float display2_brightness = 0.0f;
  std::uint32_t display1_mirror = 42;
  std::uint32_t display2_mirror = 42;

  sd::test_ops_t ops;
  ops.online_display_ids = [] {
    return std::vector<std::uint32_t> {1, 2};
  };
  ops.read_brightness = [&](std::uint32_t id) -> std::optional<float> {
    if (id == 1) {
      return display1_brightness;
    }
    if (id == 2) {
      return display2_brightness;
    }
    return std::nullopt;
  };
  ops.write_brightness = [&](std::uint32_t id, float value) {
    if (id == 1) {
      if (fail_brightness_display1) {
        return false;
      }
      display1_brightness = value;
      return true;
    }
    if (id == 2) {
      display2_brightness = value;
      return true;
    }
    return false;
  };
  ops.get_mirror_of = [&](std::uint32_t id) {
    return id == 1 ? display1_mirror : display2_mirror;
  };
  ops.apply_mirror_config = [&](const std::vector<std::pair<std::uint32_t, std::uint32_t>> &targets) {
    if (fail_mirror_apply) {
      return false;
    }
    for (const auto &[id, master] : targets) {
      if (id == 1) {
        display1_mirror = master;
      } else if (id == 2) {
        display2_mirror = master;
      }
    }
    return true;
  };
  sd::test_set_ops(ops);

  const sd::recovery_state_t session {
    .schema_version = sd::RECOVERY_SCHEMA_VERSION,
    .virtual_display_id = 42,
    .displays = {
      {.display_id = 1, .is_builtin = true, .original_brightness = 0.70f, .original_mirror_of = 0},
      {.display_id = 2, .is_builtin = false, .original_brightness = 0.60f, .original_mirror_of = 0},
    },
  };
  ASSERT_TRUE(sd::write_recovery_file(file, session));
  sd::test_seed_active_session(session, file);

  // Teardown where display 1 brightness write fails retains recovery file with only display 1.
  sd::deactivate_and_restore();
  EXPECT_FALSE(sd::is_active());
  EXPECT_FLOAT_EQ(display2_brightness, 0.60f);
  EXPECT_EQ(display1_mirror, 0U);
  EXPECT_EQ(display2_mirror, 0U);
  ASSERT_TRUE(std::filesystem::exists(file));
  const auto retained = sd::read_recovery_file(file);
  ASSERT_TRUE(retained.has_value());
  ASSERT_EQ(retained->displays.size(), 1U);
  EXPECT_EQ(retained->displays[0].display_id, 1U);

  // Crash recovery with mirror failure still retains the file.
  display1_mirror = 42;
  fail_brightness_display1 = false;
  fail_mirror_apply = true;
  sd::recover_stale_secondary_display();
  EXPECT_FLOAT_EQ(display1_brightness, 0.70f);
  ASSERT_TRUE(std::filesystem::exists(file));

  // Subsequent startup recovery where mirror succeeds completes restoration and deletes the file.
  fail_mirror_apply = false;
  sd::recover_stale_secondary_display();
  EXPECT_EQ(display1_mirror, 0U);
  EXPECT_FALSE(std::filesystem::exists(file));

  // Transient read_brightness() failure on an online dimmed display must also retain the recovery file
  // instead of silently deleting it before verifying or restoring brightness.
  bool fail_brightness_read_display1 = true;
  display1_brightness = 0.0f;
  display1_mirror = 0;
  ops.read_brightness = [&](std::uint32_t id) -> std::optional<float> {
    if (id == 1) {
      return fail_brightness_read_display1 ? std::nullopt : std::optional<float> {display1_brightness};
    }
    if (id == 2) {
      return display2_brightness;
    }
    return std::nullopt;
  };
  sd::test_set_ops(ops);

  const sd::recovery_state_t read_fail_session {
    .schema_version = sd::RECOVERY_SCHEMA_VERSION,
    .virtual_display_id = 42,
    .displays = {
      {.display_id = 1, .is_builtin = true, .original_brightness = 0.70f, .original_mirror_of = 0},
    },
  };
  ASSERT_TRUE(sd::write_recovery_file(file, read_fail_session));
  sd::test_seed_active_session(read_fail_session, file);

  sd::deactivate_and_restore();
  EXPECT_FLOAT_EQ(display1_brightness, 0.0f);
  ASSERT_TRUE(std::filesystem::exists(file));
  const auto retained_after_read_fail = sd::read_recovery_file(file);
  ASSERT_TRUE(retained_after_read_fail.has_value());
  ASSERT_EQ(retained_after_read_fail->displays.size(), 1U);
  EXPECT_EQ(retained_after_read_fail->displays[0].display_id, 1U);

  // Once DisplayServices brightness becomes readable again, startup recovery restores it and deletes the file.
  fail_brightness_read_display1 = false;
  sd::recover_stale_secondary_display();
  EXPECT_FLOAT_EQ(display1_brightness, 0.70f);
  EXPECT_FALSE(std::filesystem::exists(file));
}

TEST(MacosSecondaryDisplayTest, SetMacosVirtualDisplayBlocksWhileStreamClaimedOrSecondaryActive) {
  auto cleanup = util::fail_guard([] {
    sd::deactivate_and_restore();
    sd::test_set_ops(std::nullopt);
  });

  // Hold a display preparation / launch claim with zero active RTSP sessions.
  {
    auto claim = display_device::prepare_stream_display(
      display_device::stream_mode_e::primary,
      {.device_id = "main", .display_name = "main"}
    );
    ASSERT_NE(claim, nullptr);

    const auto blocked_disable = display_device::set_macos_virtual_display({.enabled = false});
    EXPECT_FALSE(blocked_disable.ok);
    EXPECT_EQ(blocked_disable.http_status, 409);
    EXPECT_EQ(blocked_disable.error, "stream_active");

    const auto blocked_enable = display_device::set_macos_virtual_display({
      .enabled = true,
      .width = 1920,
      .height = 1080,
      .refresh_rate = 60,
    });
    EXPECT_FALSE(blocked_enable.ok);
    EXPECT_EQ(blocked_enable.http_status, 409);
    EXPECT_EQ(blocked_enable.error, "stream_active");
  }

  // Active secondary display session also blocks mutations independently of RTSP sessions.
  sd::test_ops_t ops;
  ops.online_display_ids = [] {
    return std::vector<std::uint32_t> {};
  };
  sd::test_set_ops(ops);
  sd::test_seed_active_session({.schema_version = sd::RECOVERY_SCHEMA_VERSION, .virtual_display_id = 42, .displays = {}}, {});
  ASSERT_TRUE(sd::is_active());

  const auto blocked_disable = display_device::set_macos_virtual_display({.enabled = false});
  EXPECT_FALSE(blocked_disable.ok);
  EXPECT_EQ(blocked_disable.http_status, 409);
  EXPECT_EQ(blocked_disable.error, "stream_active");

  const auto blocked_enable = display_device::set_macos_virtual_display({.enabled = true});
  EXPECT_FALSE(blocked_enable.ok);
  EXPECT_EQ(blocked_enable.http_status, 409);
  EXPECT_EQ(blocked_enable.error, "stream_active");
}
#endif
