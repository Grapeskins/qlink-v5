/**
 * @file tests/unit/test_win_synthetic_touch.cpp
 * @brief Cross-platform unit tests for Windows synthetic touchscreen helpers.
 */

// test includes
#include "../tests_common.h"

// standard includes
#include <chrono>
#include <cstdint>
#include <limits>
#include <optional>

// local includes
#include <src/platform/windows/synthetic_touch_helpers.h>

namespace helpers = platf::windows::synthetic_touch_helpers;

namespace {
  helpers::touch_viewport_t uhd_viewport() {
    return {.offset_x = 0, .offset_y = 0, .width = 3840, .height = 2160};
  }

  std::size_t count_primary_flags(const helpers::touch_frame_t &frame) {
    std::size_t count = 0;
    for (std::size_t index = 0; index < frame.count; ++index) {
      if ((frame.contacts[index].pointer_flags & helpers::flag_primary) != 0U) {
        ++count;
      }
    }
    return count;
  }

  const helpers::touch_contact_frame_t *find_contact(const helpers::touch_frame_t &frame, std::int32_t pointer_id) {
    for (std::size_t index = 0; index < frame.count; ++index) {
      if (frame.contacts[index].pointer_id == pointer_id) {
        return &frame.contacts[index];
      }
    }
    return nullptr;
  }
}  // namespace

TEST(WinSyntheticTouchHelpersTest, SingleTapLifecycleSetsPrimaryConfidenceAndUpdateFlags) {
  helpers::touch_state_machine machine;
  const auto vp = uhd_viewport();

  const auto down = machine.apply_event({
    .kind = helpers::touch_event_kind_e::down,
    .pointer_id = 5,
    .viewport = vp,
    .x = 0.5F,
    .y = 0.5F,
    .pressure = 0.0F,
    .contact_major_px = 24.0F,
    .contact_minor_px = 24.0F,
    .orientation_deg = 0,
  });
  ASSERT_EQ(down.count, 1U);
  EXPECT_EQ(count_primary_flags(down), 1U);
  EXPECT_EQ(machine.primary_pointer_id(), std::optional<std::int32_t> {5});
  EXPECT_EQ(
    down.contacts[0].pointer_flags,
    helpers::flag_inrange | helpers::flag_incontact | helpers::flag_down | helpers::flag_confidence | helpers::flag_primary
  );
  EXPECT_EQ(down.contacts[0].touch_mask, helpers::touch_mask_contactarea);
  EXPECT_EQ(down.contacts[0].pressure, 0U);

  const auto move = machine.apply_event({
    .kind = helpers::touch_event_kind_e::move,
    .pointer_id = 5,
    .viewport = vp,
    .x = 0.51F,
    .y = 0.52F,
    .pressure = 0.5F,
    .contact_major_px = 20.0F,
    .contact_minor_px = 16.0F,
    .orientation_deg = -45,
  });
  ASSERT_EQ(move.count, 1U);
  EXPECT_EQ(
    move.contacts[0].pointer_flags,
    helpers::flag_inrange | helpers::flag_incontact | helpers::flag_update | helpers::flag_confidence | helpers::flag_primary
  );
  EXPECT_EQ(
    move.contacts[0].touch_mask,
    helpers::touch_mask_pressure | helpers::touch_mask_contactarea | helpers::touch_mask_orientation
  );
  EXPECT_EQ(move.contacts[0].pressure, 512U);
  EXPECT_EQ(move.contacts[0].orientation, 315U);

  const auto keepalive = machine.build_keepalive_frame();
  ASSERT_EQ(keepalive.count, 1U);
  EXPECT_EQ(
    keepalive.contacts[0].pointer_flags,
    helpers::flag_inrange | helpers::flag_incontact | helpers::flag_update | helpers::flag_confidence | helpers::flag_primary
  );

  const auto up = machine.apply_event({
    .kind = helpers::touch_event_kind_e::up,
    .pointer_id = 5,
  });
  ASSERT_EQ(up.count, 1U);
  EXPECT_EQ(up.contacts[0].pointer_flags, helpers::flag_up | helpers::flag_confidence | helpers::flag_primary);
  EXPECT_EQ(machine.active_count(), 0U);
  EXPECT_FALSE(machine.primary_pointer_id().has_value());
  EXPECT_TRUE(machine.build_keepalive_frame().empty());
}

TEST(WinSyntheticTouchHelpersTest, MultiTouchPreservesSinglePrimaryAndClearsOnPrimaryRelease) {
  helpers::touch_state_machine machine;
  const auto vp = uhd_viewport();

  const auto down1 = machine.apply_event({
    .kind = helpers::touch_event_kind_e::down,
    .pointer_id = 10,
    .viewport = vp,
    .x = 0.25F,
    .y = 0.25F,
  });
  ASSERT_EQ(down1.count, 1U);
  EXPECT_EQ(machine.primary_pointer_id(), std::optional<std::int32_t> {10});

  const auto down2 = machine.apply_event({
    .kind = helpers::touch_event_kind_e::down,
    .pointer_id = 20,
    .viewport = vp,
    .x = 0.75F,
    .y = 0.75F,
  });
  ASSERT_EQ(down2.count, 2U);
  EXPECT_EQ(count_primary_flags(down2), 1U);
  const auto *c1 = find_contact(down2, 10);
  const auto *c2 = find_contact(down2, 20);
  ASSERT_NE(c1, nullptr);
  ASSERT_NE(c2, nullptr);
  EXPECT_EQ(
    c1->pointer_flags,
    helpers::flag_inrange | helpers::flag_incontact | helpers::flag_update | helpers::flag_confidence | helpers::flag_primary
  );
  EXPECT_EQ(
    c2->pointer_flags,
    helpers::flag_inrange | helpers::flag_incontact | helpers::flag_down | helpers::flag_confidence
  );

  const auto keepalive = machine.build_keepalive_frame();
  ASSERT_EQ(keepalive.count, 2U);
  EXPECT_EQ(count_primary_flags(keepalive), 1U);
  EXPECT_NE(find_contact(keepalive, 10)->pointer_flags & helpers::flag_update, 0U);
  EXPECT_NE(find_contact(keepalive, 10)->pointer_flags & helpers::flag_primary, 0U);
  EXPECT_NE(find_contact(keepalive, 20)->pointer_flags & helpers::flag_update, 0U);
  EXPECT_EQ(find_contact(keepalive, 20)->pointer_flags & helpers::flag_primary, 0U);

  const auto up1 = machine.apply_event({.kind = helpers::touch_event_kind_e::up, .pointer_id = 10});
  ASSERT_EQ(up1.count, 2U);
  EXPECT_EQ(count_primary_flags(up1), 1U);
  EXPECT_EQ(find_contact(up1, 10)->pointer_flags, helpers::flag_up | helpers::flag_confidence | helpers::flag_primary);
  EXPECT_EQ(find_contact(up1, 20)->pointer_flags, helpers::flag_inrange | helpers::flag_incontact | helpers::flag_update | helpers::flag_confidence);
  EXPECT_FALSE(machine.primary_pointer_id().has_value());
  EXPECT_EQ(machine.active_count(), 1U);

  const auto keepalive_after = machine.build_keepalive_frame();
  ASSERT_EQ(keepalive_after.count, 1U);
  EXPECT_EQ(count_primary_flags(keepalive_after), 0U);
  EXPECT_NE(keepalive_after.contacts[0].pointer_flags & helpers::flag_update, 0U);

  // While finger 2 remains active, a new finger 3 must NOT re-acquire PRIMARY mid-gesture.
  const auto down3 = machine.apply_event({
    .kind = helpers::touch_event_kind_e::down,
    .pointer_id = 30,
    .viewport = vp,
    .x = 0.5F,
    .y = 0.5F,
  });
  ASSERT_EQ(down3.count, 2U);
  EXPECT_EQ(count_primary_flags(down3), 0U);
  EXPECT_FALSE(machine.primary_pointer_id().has_value());
  EXPECT_EQ(find_contact(down3, 30)->pointer_flags & helpers::flag_primary, 0U);
  EXPECT_EQ(find_contact(down3, 20)->pointer_flags & helpers::flag_primary, 0U);

  // Once ALL contacts lift (active count reaches 0), the next gesture acquires PRIMARY.
  static_cast<void>(machine.apply_event({.kind = helpers::touch_event_kind_e::up, .pointer_id = 20}));
  EXPECT_EQ(machine.active_count(), 1U);
  static_cast<void>(machine.apply_event({.kind = helpers::touch_event_kind_e::up, .pointer_id = 30}));
  EXPECT_EQ(machine.active_count(), 0U);

  const auto down4 = machine.apply_event({
    .kind = helpers::touch_event_kind_e::down,
    .pointer_id = 40,
    .viewport = vp,
    .x = 0.6F,
    .y = 0.6F,
  });
  ASSERT_EQ(down4.count, 1U);
  EXPECT_EQ(count_primary_flags(down4), 1U);
  EXPECT_EQ(machine.primary_pointer_id(), std::optional<std::int32_t> {40});
  EXPECT_NE(find_contact(down4, 40)->pointer_flags & helpers::flag_primary, 0U);
}

TEST(WinSyntheticTouchHelpersTest, CancelAndCancelAllClearConfidenceAndPrimary) {
  helpers::touch_state_machine machine;
  const auto vp = uhd_viewport();

  static_cast<void>(machine.apply_event({.kind = helpers::touch_event_kind_e::down, .pointer_id = 1, .viewport = vp, .x = 0.1F, .y = 0.1F}));
  const auto cancel_one = machine.apply_event({.kind = helpers::touch_event_kind_e::cancel, .pointer_id = 1});
  ASSERT_EQ(cancel_one.count, 1U);
  EXPECT_EQ(cancel_one.contacts[0].pointer_flags, helpers::flag_canceled | helpers::flag_up | helpers::flag_primary);
  EXPECT_EQ(cancel_one.contacts[0].pointer_flags & helpers::flag_confidence, 0U);
  EXPECT_FALSE(machine.primary_pointer_id().has_value());
  EXPECT_EQ(machine.active_count(), 0U);

  static_cast<void>(machine.apply_event({.kind = helpers::touch_event_kind_e::down, .pointer_id = 2, .viewport = vp, .x = 0.2F, .y = 0.2F}));
  static_cast<void>(machine.apply_event({.kind = helpers::touch_event_kind_e::hover, .pointer_id = 3, .viewport = vp, .x = 0.3F, .y = 0.3F}));
  const auto cancel_all = machine.apply_event({.kind = helpers::touch_event_kind_e::cancel_all});
  ASSERT_EQ(cancel_all.count, 2U);
  EXPECT_EQ(count_primary_flags(cancel_all), 1U);
  EXPECT_EQ(find_contact(cancel_all, 2)->pointer_flags, helpers::flag_canceled | helpers::flag_up | helpers::flag_primary);
  EXPECT_EQ(find_contact(cancel_all, 3)->pointer_flags, helpers::flag_canceled | helpers::flag_update);
  EXPECT_EQ(find_contact(cancel_all, 2)->pointer_flags & helpers::flag_confidence, 0U);
  EXPECT_EQ(find_contact(cancel_all, 3)->pointer_flags & helpers::flag_confidence, 0U);
  EXPECT_EQ(machine.active_count(), 0U);
  EXPECT_FALSE(machine.primary_pointer_id().has_value());
  EXPECT_TRUE(machine.apply_event({.kind = helpers::touch_event_kind_e::cancel_all}).empty());
}

TEST(WinSyntheticTouchHelpersTest, HoverTransitionsDoNotClaimPrimaryUntilDown) {
  helpers::touch_state_machine machine;
  const auto vp = uhd_viewport();

  const auto hover = machine.apply_event({
    .kind = helpers::touch_event_kind_e::hover,
    .pointer_id = 7,
    .viewport = vp,
    .x = 0.4F,
    .y = 0.4F,
    .pressure = 0.5F,
    .contact_major_px = 30.0F,
    .contact_minor_px = 30.0F,
  });
  ASSERT_EQ(hover.count, 1U);
  EXPECT_EQ(hover.contacts[0].pointer_flags, helpers::flag_inrange | helpers::flag_update | helpers::flag_confidence);
  EXPECT_EQ(hover.contacts[0].touch_mask, helpers::touch_mask_none);
  EXPECT_FALSE(machine.primary_pointer_id().has_value());

  const auto hover_keepalive = machine.build_keepalive_frame();
  EXPECT_EQ(hover_keepalive.contacts[0].pointer_flags, helpers::flag_inrange | helpers::flag_update | helpers::flag_confidence);

  const auto down = machine.apply_event({
    .kind = helpers::touch_event_kind_e::down,
    .pointer_id = 7,
    .viewport = vp,
    .x = 0.4F,
    .y = 0.4F,
  });
  EXPECT_EQ(
    down.contacts[0].pointer_flags,
    helpers::flag_inrange | helpers::flag_incontact | helpers::flag_down | helpers::flag_confidence | helpers::flag_primary
  );
  EXPECT_EQ(machine.primary_pointer_id(), std::optional<std::int32_t> {7});

  static_cast<void>(machine.apply_event({.kind = helpers::touch_event_kind_e::hover, .pointer_id = 8, .viewport = vp, .x = 0.6F, .y = 0.6F}));
  const auto leave = machine.apply_event({.kind = helpers::touch_event_kind_e::hover_leave, .pointer_id = 8});
  EXPECT_EQ(find_contact(leave, 8)->pointer_flags, helpers::flag_update | helpers::flag_confidence);
  EXPECT_FALSE(machine.has_contact(8));
}

TEST(WinSyntheticTouchHelpersTest, RejectsNegativeIdsUnknownReleasesAndContactOverflow) {
  helpers::touch_state_machine machine;
  const auto vp = uhd_viewport();

  EXPECT_TRUE(machine.apply_event({.kind = helpers::touch_event_kind_e::down, .pointer_id = -1, .viewport = vp}).empty());
  EXPECT_TRUE(machine.apply_event({.kind = helpers::touch_event_kind_e::up, .pointer_id = 99}).empty());
  EXPECT_TRUE(machine.apply_event({.kind = helpers::touch_event_kind_e::cancel, .pointer_id = 99}).empty());

  for (std::int32_t id = 0; id < static_cast<std::int32_t>(helpers::max_contacts); ++id) {
    EXPECT_FALSE(machine.apply_event({.kind = helpers::touch_event_kind_e::down, .pointer_id = id, .viewport = vp}).empty());
  }
  EXPECT_EQ(machine.active_count(), helpers::max_contacts);
  EXPECT_TRUE(machine.apply_event({.kind = helpers::touch_event_kind_e::down, .pointer_id = 100, .viewport = vp}).empty());

  machine.reset();
  EXPECT_EQ(machine.active_count(), 0U);
  EXPECT_FALSE(machine.primary_pointer_id().has_value());
}

TEST(WinSyntheticTouchHelpersTest, ComputesPixelLocationsInsideViewportBounds) {
  const helpers::touch_viewport_t secondary {.offset_x = -1920, .offset_y = -1080, .width = 3840, .height = 2160};
  const auto top_left = helpers::compute_pixel_location(secondary, -0.5F, std::numeric_limits<float>::quiet_NaN());
  EXPECT_EQ(top_left.x, -1920);
  EXPECT_EQ(top_left.y, -1080);

  const auto bottom_right = helpers::compute_pixel_location(secondary, 1.5F, 1.0F);
  EXPECT_EQ(bottom_right.x, 1919);
  EXPECT_EQ(bottom_right.y, 1079);

  const auto single_px = helpers::compute_pixel_location({.offset_x = 10, .offset_y = 20, .width = 1, .height = 1}, 1.0F, 1.0F);
  EXPECT_EQ(single_px.x, 10);
  EXPECT_EQ(single_px.y, 20);
}

TEST(WinSyntheticTouchHelpersTest, ClampsAndCentersContactAreaAcrossEdgeCases) {
  const helpers::touch_point_t center {.x = 1920, .y = 1080};

  const auto zero = helpers::compute_contact_area(center, 0.0F, 0.0F, 0);
  EXPECT_FALSE(zero.valid);

  const auto negative = helpers::compute_contact_area(center, -5.0F, -2.0F, 0);
  EXPECT_FALSE(negative.valid);

  const auto nan_area = helpers::compute_contact_area(center, std::numeric_limits<float>::quiet_NaN(), 0.0F, 0);
  EXPECT_FALSE(nan_area.valid);

  const auto circular = helpers::compute_contact_area(center, 20.0F, 0.0F, 0);
  ASSERT_TRUE(circular.valid);
  EXPECT_EQ(circular.rect.left, 1910);
  EXPECT_EQ(circular.rect.right, 1930);
  EXPECT_EQ(circular.rect.top, 1070);
  EXPECT_EQ(circular.rect.bottom, 1090);

  const auto oversized = helpers::compute_contact_area(center, 560.0F, 480.0F, 45);
  ASSERT_TRUE(oversized.valid);
  EXPECT_LE(oversized.rect.left, center.x);
  EXPECT_LE(center.x, oversized.rect.right);
  EXPECT_LE(oversized.rect.top, center.y);
  EXPECT_LE(center.y, oversized.rect.bottom);
  EXPECT_LE(oversized.rect.right - oversized.rect.left, static_cast<std::int32_t>(helpers::max_contact_axis_px));
  EXPECT_LE(oversized.rect.bottom - oversized.rect.top, static_cast<std::int32_t>(helpers::max_contact_axis_px));
}

TEST(WinSyntheticTouchHelpersTest, RateLimitsFailureLogsAndCountsSuppressedEvents) {
  using clock_t = helpers::failure_log_limiter::clock_t;
  helpers::failure_log_limiter limiter {std::chrono::milliseconds {2000}};
  const auto t0 = clock_t::now();

  const auto first = limiter.record_failure(t0);
  EXPECT_TRUE(first.should_log);
  EXPECT_EQ(first.suppressed_count, 0U);

  EXPECT_FALSE(limiter.record_failure(t0 + std::chrono::milliseconds {50}).should_log);
  EXPECT_FALSE(limiter.record_failure(t0 + std::chrono::milliseconds {500}).should_log);
  EXPECT_FALSE(limiter.record_failure(t0 + std::chrono::milliseconds {1999}).should_log);

  const auto second = limiter.record_failure(t0 + std::chrono::milliseconds {2000});
  EXPECT_TRUE(second.should_log);
  EXPECT_EQ(second.suppressed_count, 3U);
}
