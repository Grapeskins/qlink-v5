/**
 * @file tests/unit/test_win_virtual_mic.cpp
 * @brief Cross-platform unit tests for Windows Steam virtual microphone helpers.
 */

// test includes
#include "../tests_common.h"

// standard includes
#include <cmath>
#include <cstdint>
#include <cstring>
#include <filesystem>
#include <limits>
#include <string>
#include <vector>

// local includes
#include <src/platform/windows/virtual_mic_helpers.h>

namespace helpers = platf::windows::virtual_mic_helpers;

namespace {
  std::int16_t read_i16_le(const std::uint8_t *p) {
    const auto u = static_cast<std::uint16_t>(p[0]) | (static_cast<std::uint16_t>(p[1]) << 8);
    return static_cast<std::int16_t>(u);
  }

  std::int32_t read_i32_le(const std::uint8_t *p) {
    const auto u = static_cast<std::uint32_t>(p[0]) |
                   (static_cast<std::uint32_t>(p[1]) << 8) |
                   (static_cast<std::uint32_t>(p[2]) << 16) |
                   (static_cast<std::uint32_t>(p[3]) << 24);
    return static_cast<std::int32_t>(u);
  }

  std::int32_t read_i24_packed_le(const std::uint8_t *p) {
    std::uint32_t u = static_cast<std::uint32_t>(p[0]) |
                      (static_cast<std::uint32_t>(p[1]) << 8) |
                      (static_cast<std::uint32_t>(p[2]) << 16);
    if ((u & 0x00800000U) != 0) {
      u |= 0xFF000000U;
    }
    return static_cast<std::int32_t>(u);
  }
}  // namespace

TEST(WinVirtualMicHelpersTest, SanitizesAndClampsSamples) {
  EXPECT_FLOAT_EQ(helpers::sanitize_pcm_sample(0.25f), 0.25f);
  EXPECT_FLOAT_EQ(helpers::sanitize_pcm_sample(2.5f), 1.0f);
  EXPECT_FLOAT_EQ(helpers::sanitize_pcm_sample(-3.0f), -1.0f);
  EXPECT_FLOAT_EQ(helpers::sanitize_pcm_sample(std::numeric_limits<float>::quiet_NaN()), 0.0f);
  EXPECT_FLOAT_EQ(helpers::sanitize_pcm_sample(std::numeric_limits<float>::infinity()), 0.0f);
}

TEST(WinVirtualMicHelpersTest, RejectsInvalidMixConversionInputs) {
  std::vector<std::uint8_t> out {1, 2, 3};
  const float sample = 0.5f;
  EXPECT_EQ(helpers::convert_mono_f32_to_mix(nullptr, 1, {}, out), 0U);
  EXPECT_TRUE(out.empty());
  EXPECT_EQ(helpers::convert_mono_f32_to_mix(&sample, 0, {}, out), 0U);
  EXPECT_EQ(helpers::convert_mono_f32_to_mix(&sample, 1, {helpers::mix_sample_format_e::f32, 0, 48000}, out), 0U);
  EXPECT_EQ(helpers::convert_mono_f32_to_mix(&sample, 1, {helpers::mix_sample_format_e::f32, 2, 0}, out), 0U);
}

TEST(WinVirtualMicHelpersTest, ConvertsMonoFloat32ToStereoFloat32AndIntFormats) {
  const std::vector<float> input {0.0f, 0.5f, -1.0f, 1.5f};
  std::vector<std::uint8_t> out;

  // Stereo IEEE float32
  {
    const helpers::mix_format_spec_t spec {helpers::mix_sample_format_e::f32, 2, 48000};
    ASSERT_EQ(helpers::convert_mono_f32_to_mix(input.data(), input.size(), spec, out), 4U);
    ASSERT_EQ(out.size(), 4U * 8U);
    for (std::size_t i = 0; i < input.size(); ++i) {
      float left = 0.0f;
      float right = 0.0f;
      std::memcpy(&left, out.data() + i * 8, 4);
      std::memcpy(&right, out.data() + i * 8 + 4, 4);
      const float expected = std::clamp(input[i], -1.0f, 1.0f);
      EXPECT_FLOAT_EQ(left, expected);
      EXPECT_FLOAT_EQ(right, expected);
    }
  }

  // Stereo int16
  {
    const helpers::mix_format_spec_t spec {helpers::mix_sample_format_e::s16, 2, 48000};
    ASSERT_EQ(helpers::convert_mono_f32_to_mix(input.data(), input.size(), spec, out), 4U);
    ASSERT_EQ(out.size(), 4U * 4U);
    EXPECT_EQ(read_i16_le(out.data() + 0), 0);
    EXPECT_EQ(read_i16_le(out.data() + 2), 0);
    EXPECT_NEAR(read_i16_le(out.data() + 4), 16384, 1);
    EXPECT_EQ(read_i16_le(out.data() + 8), -32767);
    EXPECT_EQ(read_i16_le(out.data() + 12), 32767);
  }

  // Mono int24-in-32 (left-justified inside 32-bit word)
  {
    const helpers::mix_format_spec_t spec {helpers::mix_sample_format_e::s24_in_32, 1, 48000};
    ASSERT_EQ(helpers::convert_mono_f32_to_mix(input.data(), input.size(), spec, out), 4U);
    ASSERT_EQ(out.size(), 4U * 4U);
    EXPECT_EQ(out[4], 0U);  // Lowest byte of left-justified 24-in-32 is zero
    EXPECT_EQ(read_i32_le(out.data() + 8), -8388607 * 256);
    EXPECT_EQ(read_i32_le(out.data() + 12), 8388607 * 256);
  }

  // Mono int24 packed (3 bytes)
  {
    const helpers::mix_format_spec_t spec {helpers::mix_sample_format_e::s24_packed, 1, 48000};
    ASSERT_EQ(helpers::convert_mono_f32_to_mix(input.data(), input.size(), spec, out), 4U);
    ASSERT_EQ(out.size(), 4U * 3U);
    EXPECT_EQ(read_i24_packed_le(out.data() + 0), 0);
    EXPECT_NEAR(read_i24_packed_le(out.data() + 3), 4194304, 1);
    EXPECT_EQ(read_i24_packed_le(out.data() + 6), -8388607);
    EXPECT_EQ(read_i24_packed_le(out.data() + 9), 8388607);
  }

  // Mono int32
  {
    const helpers::mix_format_spec_t spec {helpers::mix_sample_format_e::s32, 1, 48000};
    ASSERT_EQ(helpers::convert_mono_f32_to_mix(input.data(), input.size(), spec, out), 4U);
    ASSERT_EQ(out.size(), 4U * 4U);
    EXPECT_EQ(read_i32_le(out.data() + 12), 2147483647);
  }
}

TEST(WinVirtualMicHelpersTest, ResamplesWhenMixRateDiffersFrom48kHz) {
  std::vector<float> ramp(480);
  for (std::size_t i = 0; i < ramp.size(); ++i) {
    ramp[i] = static_cast<float>(i) / 480.0f;
  }
  std::vector<std::uint8_t> out;
  const helpers::mix_format_spec_t spec {helpers::mix_sample_format_e::f32, 1, 96000};
  const std::size_t frames = helpers::convert_mono_f32_to_mix(ramp.data(), ramp.size(), spec, out);
  EXPECT_EQ(frames, 960U);
  ASSERT_EQ(out.size(), 960U * 4U);

  float mid_sample = 0.0f;
  std::memcpy(&mid_sample, out.data() + 1U * 4U, 4);
  EXPECT_NEAR(mid_sample, 0.5f / 480.0f, 1e-5f);
}

TEST(WinVirtualMicHelpersTest, BoundedPcmQueueDropsOldestOnOverflow) {
  helpers::bounded_pcm_queue q {4};
  const std::vector<float> first {1.0f, 2.0f, 3.0f};
  EXPECT_EQ(q.push(first.data(), first.size()), 0U);
  EXPECT_EQ(q.size(), 3U);

  const std::vector<float> second {4.0f, 5.0f, 6.0f};
  EXPECT_EQ(q.push(second.data(), second.size()), 2U);
  EXPECT_EQ(q.size(), 4U);

  std::vector<float> popped(4, 0.0f);
  EXPECT_EQ(q.pop(popped.data(), 4), 4U);
  EXPECT_EQ(popped, (std::vector<float> {3.0f, 4.0f, 5.0f, 6.0f}));
  EXPECT_EQ(q.size(), 0U);

  const std::vector<float> giant {10.0f, 11.0f, 12.0f, 13.0f, 14.0f, 15.0f};
  EXPECT_EQ(q.push(giant.data(), giant.size()), 2U);
  EXPECT_EQ(q.pop(popped.data(), 4), 4U);
  EXPECT_EQ(popped, (std::vector<float> {12.0f, 13.0f, 14.0f, 15.0f}));
}

TEST(WinVirtualMicHelpersTest, MatchesSteamMicEndpointsAcrossLocalesAndStates) {
  const std::vector<helpers::endpoint_descriptor_t> endpoints {
    {L"id-inactive", L"Microphone (Steam Streaming Microphone)", L"Steam Streaming Microphone", L"Steam Streaming Microphone", false},
    {L"id-realtek", L"Microphone (Realtek Audio)", L"Realtek High Definition Audio", L"Microphone", true},
    {L"id-friendly-only", L"麦克风 (steam streaming microphone)", L"Other Adapter", L"Desc", true},
    {L"id-exact-adapter", L"扬声器 (Steam Streaming Microphone)", L"Steam Streaming Microphone", L"Speakers", true},
  };

  const auto matched = helpers::find_steam_mic_endpoint(endpoints);
  ASSERT_TRUE(matched.has_value());
  EXPECT_EQ(matched->id, L"id-exact-adapter");

  const std::vector<helpers::endpoint_descriptor_t> only_realtek {endpoints[1]};
  EXPECT_FALSE(helpers::find_steam_mic_endpoint(only_realtek).has_value());
}

TEST(WinVirtualMicHelpersTest, BuildsDeduplicatedSteamInfCandidatesInPriorityOrder) {
  const auto candidates = helpers::build_steam_mic_inf_candidates(
    L"C:\\Program Files (x86)\\Common Files\\",
    L"C:\\Program Files\\Common Files",
    {L"D:/Games/Steam/", L"c:/program files (x86)/common files/Steam"},
    L"x64"
  );
  ASSERT_EQ(candidates.size(), 3U);
  EXPECT_EQ(candidates[0], L"C:\\Program Files (x86)\\Common Files\\Steam\\drivers\\Windows10\\x64\\SteamStreamingMicrophone.inf");
  EXPECT_EQ(candidates[1], L"C:\\Program Files\\Common Files\\Steam\\drivers\\Windows10\\x64\\SteamStreamingMicrophone.inf");
  EXPECT_EQ(candidates[2], L"D:\\Games\\Steam\\drivers\\Windows10\\x64\\SteamStreamingMicrophone.inf");
}

TEST(WinVirtualMicHelpersTest, CaptureSessionTrackerEmitsCleanDemandEdgesAndExcludesSelfPid) {
  helpers::capture_session_tracker tracker {4242};

  // Self-PID session never triggers demand.
  EXPECT_FALSE(tracker.upsert_session(1, 4242, true).has_value());
  EXPECT_EQ(tracker.active_count(), 0U);

  // First external inactive session does not trigger yet.
  EXPECT_FALSE(tracker.upsert_session(2, 1001, false).has_value());
  EXPECT_FALSE(tracker.is_demand_active());

  // Transition 0 -> 1 emits true.
  const auto edge1 = tracker.set_session_active(2, true);
  ASSERT_TRUE(edge1.has_value());
  EXPECT_TRUE(*edge1);
  EXPECT_EQ(tracker.active_count(), 1U);

  // Second active session 1 -> 2 emits no duplicate edge.
  EXPECT_FALSE(tracker.upsert_session(3, 1002, true).has_value());
  EXPECT_EQ(tracker.active_count(), 2U);

  // Disconnecting one active session 2 -> 1 keeps demand active.
  EXPECT_FALSE(tracker.remove_session(2).has_value());
  EXPECT_EQ(tracker.active_count(), 1U);

  // Last active session becoming inactive 1 -> 0 emits false.
  const auto edge0 = tracker.set_session_active(3, false);
  ASSERT_TRUE(edge0.has_value());
  EXPECT_FALSE(*edge0);
  EXPECT_EQ(tracker.active_count(), 0U);

  // Active session followed by reset() reports false.
  EXPECT_TRUE(tracker.upsert_session(4, 1003, true).value_or(false));
  const auto reset_edge = tracker.reset();
  ASSERT_TRUE(reset_edge.has_value());
  EXPECT_FALSE(*reset_edge);

  // Initial-state query applies active state if no callback arrived, but does not overwrite delivered events.
  EXPECT_FALSE(tracker.upsert_session(5, 1004, false).has_value());
  const auto init_active = tracker.set_initial_state_if_no_event(5, true);
  ASSERT_TRUE(init_active.has_value());
  EXPECT_TRUE(*init_active);
  const auto cleared = tracker.reset();
  ASSERT_TRUE(cleared.has_value());
  EXPECT_FALSE(*cleared);

  EXPECT_FALSE(tracker.upsert_session(6, 1005, false).has_value());
  EXPECT_TRUE(tracker.set_session_active(6, true).value_or(false));  // Simulated OnStateChanged(Active) race
  EXPECT_FALSE(tracker.set_initial_state_if_no_event(6, false).has_value());  // Stale GetState(Inactive) ignored
  EXPECT_TRUE(tracker.is_demand_active());
}

TEST(WinVirtualMicHelpersTest, DefaultCaptureRestoreRespectsUserOverrideAndPersistsFile) {
  const auto restore = helpers::evaluate_capture_restore("realtek-id", "STEAM-MIC-ID", "steam-mic-id");
  EXPECT_TRUE(restore.should_restore);
  EXPECT_EQ(restore.target_device_id, "realtek-id");
  EXPECT_TRUE(restore.should_delete_file);

  const auto already_restored = helpers::evaluate_capture_restore("STEAM-MIC-ID", "steam-mic-id", "steam-mic-id");
  EXPECT_FALSE(already_restored.should_restore);
  EXPECT_TRUE(already_restored.should_delete_file);

  const auto user_changed = helpers::evaluate_capture_restore("realtek-id", "usb-headset-id", "steam-mic-id");
  EXPECT_FALSE(user_changed.should_restore);
  EXPECT_TRUE(user_changed.should_delete_file);

  const auto tmp_dir = std::filesystem::temp_directory_path() / L"sunshine_test_win_vmic_\u6d4b\u8bd5_\u00e9";
  std::filesystem::remove_all(tmp_dir);
  const auto restore_file = tmp_dir / "virtual_mic_restore.txt";

  ASSERT_TRUE(helpers::write_restore_id_file(restore_file, "{0.0.1.00000000}.{1234}"));
  const auto read_back = helpers::read_restore_id_file(restore_file);
  ASSERT_TRUE(read_back.has_value());
  EXPECT_EQ(*read_back, "{0.0.1.00000000}.{1234}");

  helpers::remove_restore_id_file(restore_file);
  EXPECT_FALSE(helpers::read_restore_id_file(restore_file).has_value());
  std::filesystem::remove_all(tmp_dir);
}

TEST(WinVirtualMicHelpersTest, DetectsDeviceFormatMismatchesAndNon48kRates) {
  // Exact live FUXI bug: Render = 2ch 48000 Hz s32, Capture = 1ch 44100 Hz s32 -> mismatch.
  const helpers::mix_format_spec_t fuxi_render {helpers::mix_sample_format_e::s32, 2, 48000};
  const helpers::mix_format_spec_t fuxi_capture {helpers::mix_sample_format_e::s32, 1, 44100};
  EXPECT_FALSE(helpers::device_format_matches(fuxi_render, fuxi_capture));
  EXPECT_TRUE(helpers::device_format_needs_normalization(fuxi_render, fuxi_capture));

  // Matching bit depth / channels difference (2ch s32 vs 2ch s24_in_32) -> mismatch.
  const helpers::mix_format_spec_t render_s24 {helpers::mix_sample_format_e::s24_in_32, 2, 48000};
  EXPECT_FALSE(helpers::device_format_matches(fuxi_render, render_s24));
  EXPECT_TRUE(helpers::device_format_needs_normalization(fuxi_render, render_s24));

  // Matching 48 kHz endpoints -> no-op.
  const helpers::mix_format_spec_t capture_48k_s32 {helpers::mix_sample_format_e::s32, 2, 48000};
  EXPECT_TRUE(helpers::device_format_matches(fuxi_render, capture_48k_s32));
  EXPECT_FALSE(helpers::device_format_needs_normalization(fuxi_render, capture_48k_s32));

  // Matching non-48 kHz endpoints (e.g., both 44.1 kHz) -> triggers normalization to 48 kHz.
  const helpers::mix_format_spec_t matched_44k_a {helpers::mix_sample_format_e::s16, 2, 44100};
  const helpers::mix_format_spec_t matched_44k_b {helpers::mix_sample_format_e::s16, 2, 44100};
  EXPECT_TRUE(helpers::device_format_matches(matched_44k_a, matched_44k_b));
  EXPECT_TRUE(helpers::device_format_needs_normalization(matched_44k_a, matched_44k_b));

  // Unreadable format triggers normalization probe safely.
  EXPECT_TRUE(helpers::device_format_needs_normalization(fuxi_render, std::nullopt));
  EXPECT_TRUE(helpers::device_format_needs_normalization(std::nullopt, capture_48k_s32));
}

TEST(WinVirtualMicHelpersTest, SelectsCommonSteamMicFormatInPriorityOrder) {
  // Prefer highest candidate supported on both endpoints (2ch s32 -> 2ch s24in32 -> 2ch s16 -> 1ch s32 -> 1ch s16).
  std::vector<std::string> probe_log;
  const auto first = helpers::select_common_steam_mic_format([&](const helpers::mix_format_spec_t &cand) {
    probe_log.push_back(helpers::format_mix_spec(cand));
    return true;
  });
  ASSERT_TRUE(first.has_value());
  EXPECT_EQ(helpers::format_mix_spec(*first), "2ch 48000Hz s32");
  EXPECT_EQ(probe_log.size(), 1U);

  // Fallback through full priority chain down to 1ch 48000Hz s16.
  probe_log.clear();
  const auto fallback_1ch_s16 = helpers::select_common_steam_mic_format([&](const helpers::mix_format_spec_t &cand) {
    probe_log.push_back(helpers::format_mix_spec(cand));
    return cand.channels == 1 && cand.sample_format == helpers::mix_sample_format_e::s16;
  });
  ASSERT_TRUE(fallback_1ch_s16.has_value());
  EXPECT_EQ(helpers::format_mix_spec(*fallback_1ch_s16), "1ch 48000Hz s16");
  EXPECT_EQ(
    probe_log,
    (std::vector<std::string> {
      "2ch 48000Hz s32",
      "2ch 48000Hz s24in32",
      "2ch 48000Hz s16",
      "1ch 48000Hz s32",
      "1ch 48000Hz s16",
    })
  );

  // Fallback when only 2ch s16 is common.
  const auto fallback_2ch_s16 = helpers::select_common_steam_mic_format([](const helpers::mix_format_spec_t &cand) {
    return cand.channels == 2 && cand.sample_format == helpers::mix_sample_format_e::s16;
  });
  ASSERT_TRUE(fallback_2ch_s16.has_value());
  EXPECT_EQ(helpers::format_mix_spec(*fallback_2ch_s16), "2ch 48000Hz s16");

  // Returns nullopt if no candidate is supported.
  const auto none = helpers::select_common_steam_mic_format([](const helpers::mix_format_spec_t &) {
    return false;
  });
  EXPECT_FALSE(none.has_value());
}
