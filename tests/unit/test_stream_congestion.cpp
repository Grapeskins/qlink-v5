/**
 * @file tests/unit/test_stream_congestion.cpp
 * @brief Unit tests for NVENC quality preset resolution, UDP video pacing planner, and adaptive FEC/ABR congestion control.
 */

// test includes
#include "../tests_common.h"

// standard includes
#include <chrono>
#include <memory>
#include <vector>

// local includes
#include <src/config.h>
#include <src/manual_video_settings.h>
#include <src/nvenc/nvenc_config.h>
#include <src/stream_congestion.h>
#include <src/utility.h>
#include <src/video.h>

using namespace std::chrono_literals;

namespace {

  /**
   * @brief Lightweight mock encode session for testing ABR and manual bitrate reconfigure wiring.
   */
  class mock_encode_session_t: public video::encode_session_t {
  public:
    /**
     * @brief Construct a mock encode session with configurable live reconfigure support and result.
     *
     * @param live_reconfigure_supported Whether the session advertises in-place bitrate reconfiguration.
     * @param reconfigure_succeeds Return value for `reconfigure_bitrate()`.
     */
    explicit mock_encode_session_t(bool live_reconfigure_supported, bool reconfigure_succeeds = true):
        live_supported_ {live_reconfigure_supported},
        reconfigure_succeeds_ {reconfigure_succeeds} {
    }

    int convert(platf::img_t &) override {
      return 0;
    }

    void request_idr_frame() override {}

    void request_normal_frame() override {}

    void invalidate_ref_frames(int64_t, int64_t) override {}

    [[nodiscard]] bool supports_live_bitrate_reconfigure() const override {
      return live_supported_;
    }

    bool reconfigure_bitrate(int bitrate_kbps, bool force_idr = false) override {
      reconfigure_calls.push_back(bitrate_kbps);
      reconfigure_force_idr.push_back(force_idr);
      return reconfigure_succeeds_;
    }

    std::vector<int> reconfigure_calls;  ///< Recorded bitrates passed to `reconfigure_bitrate()`.
    std::vector<bool> reconfigure_force_idr;  ///< Recorded `force_idr` flags passed to `reconfigure_bitrate()`.

  private:
    bool live_supported_;  ///< Whether `supports_live_bitrate_reconfigure()` returns true.
    bool reconfigure_succeeds_;  ///< Return value for `reconfigure_bitrate()`.
  };

}  // namespace

/**
 * @brief Verify fixed encoding quality presets produce the documented NVENC preset matrix.
 */
TEST(NvencQualityPresetTest, ResolvesFixedProfiles) {
  using enum nvenc::nvenc_quality_profile;
  using enum nvenc::nvenc_two_pass;

  const nvenc::nvenc_hardware_caps_t caps {.encoder_engines = 2, .supports_av1 = true, .supports_multi_ref = true};

  nvenc::nvenc_config low_cfg {};
  low_cfg.encoding_quality_preset = low_latency;
  const auto low = nvenc::resolve_effective_nvenc_config(low_cfg, caps, 15000);
  EXPECT_EQ(low.quality_preset, 1);
  EXPECT_EQ(low.two_pass, quarter_resolution);
  EXPECT_FALSE(low.adaptive_quantization);
  EXPECT_EQ(low.vbv_percentage_increase, 0);

  nvenc::nvenc_config bal_cfg {};
  bal_cfg.encoding_quality_preset = balanced;
  const auto bal = nvenc::resolve_effective_nvenc_config(bal_cfg, caps, 15000);
  EXPECT_EQ(bal.quality_preset, 3);
  EXPECT_EQ(bal.two_pass, quarter_resolution);
  EXPECT_TRUE(bal.adaptive_quantization);
  EXPECT_EQ(bal.vbv_percentage_increase, 20);

  nvenc::nvenc_config hq_cfg {};
  hq_cfg.encoding_quality_preset = high_quality;
  const auto hq = nvenc::resolve_effective_nvenc_config(hq_cfg, caps, 80000);
  EXPECT_EQ(hq.quality_preset, 5);
  EXPECT_EQ(hq.two_pass, full_resolution);
  EXPECT_TRUE(hq.adaptive_quantization);
  EXPECT_EQ(hq.vbv_percentage_increase, 30);
}

/**
 * @brief Verify automatic NVENC tiering adapts to GPU capability tiers and low/high bitrate boundaries.
 */
TEST(NvencQualityPresetTest, ResolvesAutoProfileAcrossHardwareTiersAndBitrates) {
  using enum nvenc::nvenc_quality_profile;
  using enum nvenc::nvenc_two_pass;

  nvenc::nvenc_config cfg {};
  cfg.encoding_quality_preset = auto_;

  // High-tier dual-NVENC modern GPU (e.g. RTX 4070 Ti+ / 50xx)
  const nvenc::nvenc_hardware_caps_t high_tier {.encoder_engines = 2, .supports_av1 = true, .supports_multi_ref = true};
  const auto high_low_br = nvenc::resolve_effective_nvenc_config(cfg, high_tier, 35000);
  EXPECT_EQ(high_low_br.quality_preset, 5);
  EXPECT_EQ(high_low_br.two_pass, full_resolution);
  EXPECT_TRUE(high_low_br.adaptive_quantization);
  EXPECT_EQ(high_low_br.vbv_percentage_increase, 30);

  const auto high_high_br = nvenc::resolve_effective_nvenc_config(cfg, high_tier, 35001);
  EXPECT_EQ(high_high_br.quality_preset, 3);
  EXPECT_EQ(high_high_br.two_pass, quarter_resolution);
  EXPECT_TRUE(high_high_br.adaptive_quantization);
  EXPECT_EQ(high_high_br.vbv_percentage_increase, 15);

  // Mid-tier single-NVENC modern GPU (AV1 or multi-ref capable)
  const nvenc::nvenc_hardware_caps_t mid_tier_av1 {.encoder_engines = 1, .supports_av1 = true, .supports_multi_ref = false};
  const auto mid_low_br = nvenc::resolve_effective_nvenc_config(cfg, mid_tier_av1, 20000);
  EXPECT_EQ(mid_low_br.quality_preset, 3);
  EXPECT_EQ(mid_low_br.two_pass, quarter_resolution);
  EXPECT_TRUE(mid_low_br.adaptive_quantization);
  EXPECT_EQ(mid_low_br.vbv_percentage_increase, 20);

  const nvenc::nvenc_hardware_caps_t mid_tier_ref {.encoder_engines = 1, .supports_av1 = false, .supports_multi_ref = true};
  const auto mid_high_br = nvenc::resolve_effective_nvenc_config(cfg, mid_tier_ref, 80000);
  EXPECT_EQ(mid_high_br.quality_preset, 2);
  EXPECT_EQ(mid_high_br.two_pass, quarter_resolution);
  EXPECT_FALSE(mid_high_br.adaptive_quantization);
  EXPECT_EQ(mid_high_br.vbv_percentage_increase, 0);

  // Unknown/zero bitrate treats is_low_bitrate as false
  const auto mid_zero_br = nvenc::resolve_effective_nvenc_config(cfg, mid_tier_ref, 0);
  EXPECT_EQ(mid_zero_br.quality_preset, 2);
  EXPECT_FALSE(mid_zero_br.adaptive_quantization);

  // Legacy / unknown GPU falls back to P1 / quarter_res / AQ=false / VBV+0
  const nvenc::nvenc_hardware_caps_t legacy {.encoder_engines = 1, .supports_av1 = false, .supports_multi_ref = false};
  const auto legacy_low_br = nvenc::resolve_effective_nvenc_config(cfg, legacy, 10000);
  EXPECT_EQ(legacy_low_br.quality_preset, 1);
  EXPECT_EQ(legacy_low_br.two_pass, quarter_resolution);
  EXPECT_FALSE(legacy_low_br.adaptive_quantization);
  EXPECT_EQ(legacy_low_br.vbv_percentage_increase, 0);
}

/**
 * @brief Verify explicitly configured NVENC fields always take precedence over preset defaults.
 */
TEST(NvencQualityPresetTest, ExplicitOverridesWinOverPresetDefaults) {
  using enum nvenc::nvenc_quality_profile;
  using enum nvenc::nvenc_two_pass;

  const nvenc::nvenc_hardware_caps_t high_tier {.encoder_engines = 2, .supports_av1 = true, .supports_multi_ref = true};

  // Partial override: explicit preset and VBV, inherit two_pass and AQ from high_quality
  nvenc::nvenc_config partial {};
  partial.encoding_quality_preset = high_quality;
  partial.quality_preset = 7;
  partial.quality_preset_explicit = true;
  partial.vbv_percentage_increase = 5;
  partial.vbv_percentage_increase_explicit = true;
  const auto resolved_partial = nvenc::resolve_effective_nvenc_config(partial, high_tier, 15000);
  EXPECT_EQ(resolved_partial.quality_preset, 7);
  EXPECT_EQ(resolved_partial.vbv_percentage_increase, 5);
  EXPECT_EQ(resolved_partial.two_pass, full_resolution);
  EXPECT_TRUE(resolved_partial.adaptive_quantization);

  // Full override: every explicit field survives even under auto high-tier low-bitrate
  nvenc::nvenc_config full {};
  full.encoding_quality_preset = auto_;
  full.quality_preset = 2;
  full.quality_preset_explicit = true;
  full.two_pass = disabled;
  full.two_pass_explicit = true;
  full.adaptive_quantization = false;
  full.adaptive_quantization_explicit = true;
  full.vbv_percentage_increase = 0;
  full.vbv_percentage_increase_explicit = true;
  const auto resolved_full = nvenc::resolve_effective_nvenc_config(full, high_tier, 15000);
  EXPECT_EQ(resolved_full.quality_preset, 2);
  EXPECT_EQ(resolved_full.two_pass, disabled);
  EXPECT_FALSE(resolved_full.adaptive_quantization);
  EXPECT_EQ(resolved_full.vbv_percentage_increase, 0);
}

/**
 * @brief Verify low-bitrate WAN streams pace smoothly with tight micro-batches instead of 64-packet bursts.
 */
TEST(VideoPacingPlanTest, SmoothlyPacesLowBitrateWanStreams) {
  // 10 Mbps WAN stream, 20% FEC, 60 fps, 1040B blocksize (1024 + 16 RTP), typical P-frame (20 shards)
  const auto plan = stream::compute_video_pacing_plan(10000, 20, 60, 1040, 20);
  // wire_bps = 12 Mbps, target_bps = 17.4 Mbps, deadline_bps = 15.36 Mbps -> pacing = 17.4 Mbps
  EXPECT_EQ(plan.pacing_bps, 17'400'000ULL);
  EXPECT_NEAR(plan.packets_per_ms, 2.0913, 0.01);
  EXPECT_EQ(plan.send_batch_size, 2U);
  EXPECT_EQ(plan.pacing_group_packets, 2U);
  EXPECT_GT(plan.ns_per_packet, 400'000);
  EXPECT_LT(plan.ns_per_packet, 550'000);

  // 3 Mbps cellular stream, 10% FEC -> target_bps = 4.785 Mbps, micro-batch clamped to minimum 2
  const auto cellular = stream::compute_video_pacing_plan(3000, 10, 60, 1040, 6);
  EXPECT_EQ(cellular.pacing_bps, 4'785'000ULL);
  EXPECT_EQ(cellular.send_batch_size, 2U);
  EXPECT_EQ(cellular.pacing_group_packets, 1U);
}

/**
 * @brief Verify huge IDR keyframes trigger the 65% frame-deadline floor so they never stall the next frame.
 */
TEST(VideoPacingPlanTest, EnforcesFrameDeadlineFloorForLargeIdrFrames) {
  // 10 Mbps stream at 60 fps with a huge 150-shard IDR keyframe
  const auto plan = stream::compute_video_pacing_plan(10000, 20, 60, 1040, 150);
  // frame_deadline_bps = (150 * 1040 * 8) / (0.65 / 60) = 115.2 Mbps
  EXPECT_EQ(plan.pacing_bps, 115'200'000ULL);
  EXPECT_GT(plan.send_batch_size, 2U);
  EXPECT_LE(plan.send_batch_size, 63U);

  // Total frame transmission duration must stay within ~65% of one 60 fps frame interval (10.83 ms)
  const double total_frame_ms = (static_cast<double>(plan.ns_per_packet) * 150.0) / 1'000'000.0;
  EXPECT_LE(total_frame_ms, 10.9);
}

/**
 * @brief Verify high-bitrate LAN streams pace rapidly with large batches and respect the 800 Mbps cap.
 */
TEST(VideoPacingPlanTest, PacesHighBitrateLanStreamsAndClampsAtCeiling) {
  // 100 Mbps LAN stream, 20% FEC, 120 fps, 1408B blocksize, 80 shards
  const auto lan = stream::compute_video_pacing_plan(100000, 20, 120, 1408, 80);
  // wire_bps = 120 Mbps, target_bps = 174 Mbps, deadline_bps = 166.36 Mbps -> 174 Mbps
  EXPECT_EQ(lan.pacing_bps, 174'000'000ULL);
  EXPECT_GE(lan.send_batch_size, 15U);
  EXPECT_LE(lan.send_batch_size, 46U);  // 64 KiB / 1408 = 46

  // Extreme bitrate clamps at 800 Mbps and batch size never exceeds 64 KiB / blocksize or 64 packets
  const auto extreme = stream::compute_video_pacing_plan(700000, 20, 120, 1408, 200);
  EXPECT_EQ(extreme.pacing_bps, stream::MAX_VIDEO_PACING_BPS);
  EXPECT_EQ(extreme.send_batch_size, 46U);

  // Small packet size clamps send_batch_size at 64 packets (Linux GSO limit)
  const auto small_pkt = stream::compute_video_pacing_plan(700000, 20, 120, 516, 200);
  EXPECT_EQ(small_pkt.pacing_bps, stream::MAX_VIDEO_PACING_BPS);
  EXPECT_EQ(small_pkt.send_batch_size, 64U);

  // Zero/invalid inputs clamp safely to minimum 2 Mbps floor without dividing by zero
  const auto edge = stream::compute_video_pacing_plan(0, -10, 0, 0, 0);
  EXPECT_EQ(edge.pacing_bps, stream::MIN_VIDEO_PACING_BPS);
  EXPECT_GE(edge.send_batch_size, 1U);
  EXPECT_GE(edge.ns_per_packet, 1);
}

/**
 * @brief Verify direct Gigabit LAN stays at 800 Mbps zero-latency pacing while WAN, external Tailscale, and embedded tsnet loopback use smooth micro-batching.
 */
TEST(VideoPacingPlanTest, RouteClassifierSeparatesDirectLanFromWanTailscaleAndLoopbackTsnet) {
  // 1. Direct non-overlay LAN (192.168.x.x / 10.x.x.x / 172.16.x.x): unconstrained 800 Mbps pacing
  const bool lan_tight = stream::should_use_tight_video_pacing(
    /*is_wan_peer=*/false,
    /*is_loopback_peer=*/false,
    /*is_overlay_peer=*/false,
    /*via_overlay_proxy=*/false,
    /*packetsize=*/1392,
    /*effective_bitrate_kbps=*/100000
  );
  EXPECT_FALSE(lan_tight);
  const auto lan_plan = stream::compute_video_pacing_plan(100000, 20, 60, 1408, 210, lan_tight);
  EXPECT_EQ(lan_plan.pacing_bps, stream::MAX_VIDEO_PACING_BPS);
  EXPECT_EQ(lan_plan.send_batch_size, 46U);  // 64 KiB / 1408 = 46 (full batch)
  const double lan_frame_ms = (static_cast<double>(lan_plan.ns_per_packet) * 210.0) / 1'000'000.0;
  EXPECT_LT(lan_frame_ms, 3.1);  // ~2.96 ms, zero 65% frame stretching

  // 2. External Tailscale peer (100.64.0.10 or fd7a:115c:a1e0::1) and public WAN: tight smooth pacing
  EXPECT_TRUE(stream::should_use_tight_video_pacing(false, false, true, false, 1024, 20000));
  EXPECT_TRUE(stream::should_use_tight_video_pacing(true, false, false, false, 1392, 20000));
  const auto wan_plan = stream::compute_video_pacing_plan(10000, 20, 60, 1040, 20, true);
  EXPECT_EQ(wan_plan.pacing_bps, 17'400'000ULL);
  EXPECT_EQ(wan_plan.send_batch_size, 2U);

  // 3. Embedded tsnet loopback proxy (127.0.0.1): tight smooth pacing whether via_tailscale flag is set
  //    or detected from remote packet size (<= 1024) / remote bitrate (<= 50 Mbps)
  EXPECT_TRUE(stream::should_use_tight_video_pacing(false, true, false, true, 1392, 80000));
  EXPECT_TRUE(stream::should_use_tight_video_pacing(false, true, false, false, 1024, 80000));
  EXPECT_TRUE(stream::should_use_tight_video_pacing(false, true, false, false, 1392, 25000));
  // Local loopback test at high LAN packet size + high LAN bitrate without tsnet stays unconstrained
  EXPECT_FALSE(stream::should_use_tight_video_pacing(false, true, false, false, 1392, 100000));
}

/**
 * @brief Verify adaptive FEC ramps down on clean links, jumps back on impairments, and boosts on sustained loss.
 */
TEST(CongestionControllerTest, AdaptiveFecRampsDownJumpsBackAndBoostsOnSustainedLoss) {
  const auto t0 = stream::congestion_controller_t::time_point {100s};
  stream::congestion_controller_t ctrl {20000, 0, t0};

  // Disabled FEC (base_fec == 0) always stays 0
  EXPECT_EQ(ctrl.effective_fec_percentage(0, t0), 0);
  EXPECT_EQ(ctrl.effective_fec_percentage(0, t0 + 10s), 0);

  // Before 5s clean: stays at base_fec
  EXPECT_EQ(ctrl.effective_fec_percentage(20, t0 + 4900ms), 20);

  // Steady clean link >= 5s: ramps down to max(8, base_fec / 2) without exceeding base_fec
  EXPECT_EQ(ctrl.effective_fec_percentage(20, t0 + 5s), 10);
  EXPECT_EQ(ctrl.effective_fec_percentage(12, t0 + 5s), 8);
  EXPECT_EQ(ctrl.effective_fec_percentage(5, t0 + 5s), 5);

  // Any loss immediately jumps back to base_fec
  ctrl.on_loss_stats(1, 500, t0 + 6s);
  EXPECT_EQ(ctrl.effective_fec_percentage(20, t0 + 6s), 20);
  EXPECT_EQ(ctrl.effective_fec_percentage(20, t0 + 11s), 10);

  // IDR request immediately jumps back to base_fec
  ctrl.on_idr_request(t0 + 12s);
  EXPECT_EQ(ctrl.effective_fec_percentage(20, t0 + 12s), 20);
  EXPECT_EQ(ctrl.effective_fec_percentage(20, t0 + 17s), 10);

  // RFI request immediately jumps back to base_fec
  ctrl.on_rfi_request(t0 + 18s);
  EXPECT_EQ(ctrl.effective_fec_percentage(20, t0 + 18s), 20);

  // Sustained loss (loss_count >= 5 in consecutive windows) boosts up to min(35, base_fec + 10)
  ctrl.on_loss_stats(5, 500, t0 + 19s);
  EXPECT_EQ(ctrl.effective_fec_percentage(20, t0 + 19s), 20);  // Only 1 window so far
  ctrl.on_loss_stats(6, 500, t0 + 20s);
  EXPECT_EQ(ctrl.effective_fec_percentage(20, t0 + 20s), 30);
  EXPECT_EQ(ctrl.effective_fec_percentage(30, t0 + 20s), 35);
  EXPECT_EQ(ctrl.effective_fec_percentage(40, t0 + 20s), 40);  // Never lower than base_fec

  // Boost persists until clean for 5s, then steps to base_fec, then low_fec after 10s clean
  EXPECT_EQ(ctrl.effective_fec_percentage(20, t0 + 24900ms), 30);
  EXPECT_EQ(ctrl.effective_fec_percentage(20, t0 + 25s), 20);
  EXPECT_EQ(ctrl.effective_fec_percentage(20, t0 + 30s), 10);

  // A single loss after the boost expired returns to base_fec (not boosted 30%)
  ctrl.on_loss_stats(1, 500, t0 + 31s);
  EXPECT_EQ(ctrl.effective_fec_percentage(20, t0 + 31s), 20);
}

/**
 * @brief Verify ABR backoff triggers, cooldown, floor clamping, and host max_bitrate ceiling.
 */
TEST(CongestionControllerTest, AbrBacksOffOnLossAndRttInflationRespectingCooldownAndFloor) {
  const auto t0 = stream::congestion_controller_t::time_point {100s};
  // User requests 25 Mbps, host max_bitrate clamps ceiling to 20 Mbps -> floor = 8 Mbps (40%)
  stream::congestion_controller_t ctrl {25000, 20000, t0};
  EXPECT_EQ(ctrl.target_bitrate_kbps(), 20000);
  EXPECT_EQ(ctrl.recommended_bitrate_kbps(t0), 20000);

  // Single light loss (< 3) does NOT trigger backoff
  ctrl.on_loss_stats(2, 500, t0 + 1s);
  EXPECT_EQ(ctrl.recommended_bitrate_kbps(t0 + 1s), 20000);

  // Second consecutive loss triggers 15% backoff: 20000 * 85% = 17000
  ctrl.on_loss_stats(1, 500, t0 + 1500ms);
  EXPECT_EQ(ctrl.recommended_bitrate_kbps(t0 + 1500ms), 17000);

  // Within 1500ms cooldown, heavy loss does not step down again
  ctrl.on_loss_stats(10, 500, t0 + 2500ms);
  EXPECT_EQ(ctrl.recommended_bitrate_kbps(t0 + 2500ms), 17000);

  // After 1500ms cooldown, single heavy loss (>= 3) steps down: 17000 * 85% = 14450
  ctrl.on_loss_stats(3, 500, t0 + 3s);
  EXPECT_EQ(ctrl.recommended_bitrate_kbps(t0 + 3s), 14450);

  // Sustained RTT inflation (>= 2 samples over >= 1s above min_rtt + max(25, 0.6*min_rtt)) backs off
  ctrl.on_rtt_sample(20, t0 + 4s);  // min_rtt = 20, threshold = 20 + 25 = 45
  ctrl.on_rtt_sample(60, t0 + 5s);  // sample 1 inflated (elapsed 0s)
  EXPECT_EQ(ctrl.recommended_bitrate_kbps(t0 + 5s), 14450);
  ctrl.on_rtt_sample(65, t0 + 5500ms);  // sample 2 inflated, only 0.5s elapsed -> no backoff yet
  EXPECT_EQ(ctrl.recommended_bitrate_kbps(t0 + 5500ms), 14450);
  ctrl.on_rtt_sample(70, t0 + 6100ms);  // >= 1s sustained inflation -> backoff: 14450 * 85% = 12282
  EXPECT_EQ(ctrl.recommended_bitrate_kbps(t0 + 6100ms), 12282);

  // Repeated losses clamp at floor = max(3000, 20000 * 40%) = 8000
  auto t = t0 + 8s;
  for (int i = 0; i < 10; ++i) {
    ctrl.on_loss_stats(5, 500, t);
    t += 2s;
  }
  EXPECT_EQ(ctrl.recommended_bitrate_kbps(t), 8000);

  // Low target bitrate (< 3000) never raises floor above user target
  stream::congestion_controller_t low_ctrl {2000, 0, t0};
  low_ctrl.on_loss_stats(5, 500, t0 + 2s);
  EXPECT_EQ(low_ctrl.recommended_bitrate_kbps(t0 + 2s), 2000);
}

/**
 * @brief Verify ABR recovers gradually only after 6s clean + normal RTT and never exceeds user target.
 */
TEST(CongestionControllerTest, AbrRecoversGraduallyWhenCleanAndRttNormal) {
  const auto t0 = stream::congestion_controller_t::time_point {100s};
  stream::congestion_controller_t ctrl {20000, 0, t0};

  ctrl.on_rtt_sample(20, t0);  // min_rtt = 20, normal <= 35
  ctrl.on_loss_stats(4, 500, t0 + 1s);
  ASSERT_EQ(ctrl.recommended_bitrate_kbps(t0 + 1s), 17000);

  // Clean for 5.9s -> not yet recovered
  EXPECT_EQ(ctrl.recommended_bitrate_kbps(t0 + 6900ms), 17000);

  // Inflated RTT (> 35ms) blocks recovery even after 6s clean
  ctrl.on_rtt_sample(40, t0 + 7s);
  EXPECT_EQ(ctrl.recommended_bitrate_kbps(t0 + 7s), 17000);

  // Normal RTT restores recovery: step = max(500, 20000 * 5%) = 1000 -> 18000
  ctrl.on_rtt_sample(25, t0 + 7500ms);
  EXPECT_EQ(ctrl.recommended_bitrate_kbps(t0 + 7500ms), 18000);

  // Recovery cooldown (2000ms) prevents immediate second step
  EXPECT_EQ(ctrl.recommended_bitrate_kbps(t0 + 9s), 18000);

  // Next steps at +2s intervals cap at user target (20000)
  EXPECT_EQ(ctrl.recommended_bitrate_kbps(t0 + 9500ms), 19000);
  EXPECT_EQ(ctrl.recommended_bitrate_kbps(t0 + 11500ms), 20000);
  EXPECT_EQ(ctrl.recommended_bitrate_kbps(t0 + 15s), 20000);
}

/**
 * @brief Verify manual user bitrate changes immediately reset target ceiling and ABR backoff state.
 */
TEST(CongestionControllerTest, ManualTargetBitrateChangeResetsCeilingAndBackoff) {
  const auto t0 = stream::congestion_controller_t::time_point {100s};
  stream::congestion_controller_t ctrl {20000, 30000, t0};

  ctrl.on_loss_stats(6, 500, t0 + 1s);
  ctrl.on_loss_stats(6, 500, t0 + 3s);
  ASSERT_LT(ctrl.recommended_bitrate_kbps(t0 + 3s), 20000);
  ASSERT_EQ(ctrl.effective_fec_percentage(20, t0 + 3s), 30);

  // User manually selects 12000 kbps: immediately resets target, current bitrate, and sustained FEC boost
  ctrl.on_user_target_bitrate_changed(12000, t0 + 4s);
  EXPECT_EQ(ctrl.target_bitrate_kbps(), 12000);
  EXPECT_EQ(ctrl.recommended_bitrate_kbps(t0 + 4s), 12000);
  EXPECT_EQ(ctrl.active_encoder_bitrate_kbps(), 12000);
  EXPECT_EQ(ctrl.effective_fec_percentage(20, t0 + 4s), 20);

  // User request above host max_bitrate (30000) is clamped to 30000
  ctrl.on_user_target_bitrate_changed(50000, t0 + 5s);
  EXPECT_EQ(ctrl.target_bitrate_kbps(), 30000);
  EXPECT_EQ(ctrl.recommended_bitrate_kbps(t0 + 5s), 30000);
}

/**
 * @brief Verify RTT baseline ages out after a permanent Wi-Fi-to-5G shift and resets on manual bitrate overrides.
 */
TEST(CongestionControllerTest, AbrRecalibratesMinRttAcrossRouteShiftAndResetsRttOnManualBitrate) {
  const auto t0 = stream::congestion_controller_t::time_point {100s};
  stream::congestion_controller_t ctrl {20000, 0, t0};

  // Start on Wi-Fi with 8 ms RTT (inflation threshold = 8 + 25 = 33 ms).
  ctrl.on_rtt_sample(8, t0);

  // Switch permanently to a healthy 0%-loss 5G link at 45 ms RTT.
  ctrl.on_rtt_sample(45, t0 + 10s);
  ctrl.on_rtt_sample(45, t0 + 11500ms);
  const int backed_off = ctrl.recommended_bitrate_kbps(t0 + 11500ms);
  ASSERT_LT(backed_off, 20000);

  // Keep observing 45 ms RTT across the second half of the 30s baseline window (t0 + 16s..30s).
  ctrl.on_rtt_sample(45, t0 + 20s);
  const int before_recalibration = ctrl.recommended_bitrate_kbps(t0 + 20s);
  ASSERT_LE(before_recalibration, backed_off);

  ctrl.on_rtt_sample(45, t0 + 30s);  // Baseline expires and recalibrates min_rtt_ms_ -> 45 ms.
  EXPECT_GT(ctrl.recommended_bitrate_kbps(t0 + 30s), before_recalibration);

  // With baseline recalibrated to 45 ms and zero loss, ABR recovers all the way back to 100% target (20000).
  for (int sec = 32; sec <= 44; sec += 2) {
    ctrl.on_rtt_sample(45, t0 + std::chrono::seconds(sec));
  }
  EXPECT_EQ(ctrl.recommended_bitrate_kbps(t0 + 44s), 20000);

  // Manual bitrate override must immediately reset min_rtt_ms_ so a higher-RTT link never clobbers the user choice.
  stream::congestion_controller_t manual_ctrl {20000, 0, t0};
  manual_ctrl.on_rtt_sample(8, t0);
  manual_ctrl.on_user_target_bitrate_changed(15000, t0 + 2s);
  manual_ctrl.on_rtt_sample(45, t0 + 2500ms);
  manual_ctrl.on_rtt_sample(45, t0 + 3500ms);
  manual_ctrl.on_rtt_sample(45, t0 + 4500ms);
  EXPECT_EQ(manual_ctrl.recommended_bitrate_kbps(t0 + 4500ms), 15000);
}

/**
 * @brief Verify isolated losses separated by >= 5 seconds expire consecutive loss window counters.
 */
TEST(CongestionControllerTest, IsolatedLossesSeparatedByFiveSecondsExpireConsecutiveCounters) {
  const auto t0 = stream::congestion_controller_t::time_point {100s};
  stream::congestion_controller_t ctrl {20000, 0, t0};

  // Two isolated 1-packet losses 6s apart (with no zero-loss report in between) must NOT trigger ABR backoff.
  ctrl.on_loss_stats(1, 500, t0 + 1s);
  EXPECT_EQ(ctrl.recommended_bitrate_kbps(t0 + 1s), 20000);
  ctrl.on_loss_stats(1, 500, t0 + 7s);
  EXPECT_EQ(ctrl.recommended_bitrate_kbps(t0 + 7s), 20000);

  // Two isolated 5-packet losses 6s apart must NOT trigger sustained-loss FEC boost (30%).
  stream::congestion_controller_t fec_ctrl {20000, 0, t0};
  fec_ctrl.on_loss_stats(5, 500, t0 + 1s);
  EXPECT_EQ(fec_ctrl.effective_fec_percentage(20, t0 + 1s), 20);
  fec_ctrl.on_loss_stats(5, 500, t0 + 7s);
  EXPECT_EQ(fec_ctrl.effective_fec_percentage(20, t0 + 7s), 20);
}

/**
 * @brief Verify encode-loop ABR helper applies bitrate only on supported encoders when enabled and no manual update is pending.
 */
TEST(AdaptiveBitrateEncodeLoopTest, RespectsConfigEncoderSupportPendingManualAndFailureBackoff) {
  const auto original_stream = config::stream;
  const auto restore_stream = util::fail_guard([original_stream]() {
    config::stream = original_stream;
  });

  const auto t0 = stream::congestion_controller_t::time_point {100s};
  auto controller = std::make_shared<stream::congestion_controller_t>(20000, 0, t0);
  controller->on_loss_stats(5, 500, t0 + 1s);
  ASSERT_EQ(controller->recommended_bitrate_kbps(t0 + 1s), 17000);

  video::config_t cfg {};
  cfg.width = 1920;
  cfg.height = 1080;
  cfg.framerate = 60;
  cfg.bitrate = 20000;
  cfg.congestion = controller;
  cfg.manual_settings = std::make_shared<video::manual_video_settings_t>(
    video::video_settings_t {1920, 1080, 60, 20000}
  );

  int applied_kbps = 20000;
  int last_failed_kbps = 0;
  bool requested_idr = false;

  // 1. Disabled config prevents ABR
  config::stream.adaptive_streaming = false;
  mock_encode_session_t supported_session {true, true};
  EXPECT_FALSE(video::test_support::apply_adaptive_bitrate_change(&supported_session, cfg, applied_kbps, last_failed_kbps, requested_idr, t0 + 1s));
  EXPECT_TRUE(supported_session.reconfigure_calls.empty());

  // 2. Encoder without live bitrate reconfigure support skips ABR
  config::stream.adaptive_streaming = true;
  mock_encode_session_t unsupported_session {false, false};
  EXPECT_FALSE(video::test_support::apply_adaptive_bitrate_change(&unsupported_session, cfg, applied_kbps, last_failed_kbps, requested_idr, t0 + 1s));
  EXPECT_TRUE(unsupported_session.reconfigure_calls.empty());

  // 3. Pending manual video change defers ABR so ABR never fights user override
  ASSERT_TRUE(cfg.manual_settings->request({1920, 1080, 60, 15000}));
  EXPECT_FALSE(video::test_support::apply_adaptive_bitrate_change(&supported_session, cfg, applied_kbps, last_failed_kbps, requested_idr, t0 + 1s));
  EXPECT_TRUE(supported_session.reconfigure_calls.empty());

  // Applying manual change forces an IDR frame and resets congestion target ceiling & state
  auto raw_manual_session = std::make_unique<mock_encode_session_t>(true, true);
  auto *manual_session_ptr = raw_manual_session.get();
  std::unique_ptr<video::encode_session_t> manual_session = std::move(raw_manual_session);
  EXPECT_TRUE(video::test_support::apply_manual_video_change(manual_session, cfg, [](const video::config_t &) {
    return nullptr;
  },
                                                             [](video::encode_session_t &) {
                                                               return false;
                                                             },
                                                             [](std::unique_ptr<video::encode_session_t>) {
                                                             },
                                                             [](const video::config_t &) {
                                                             },
                                                             requested_idr));
  EXPECT_TRUE(requested_idr);
  ASSERT_EQ(manual_session_ptr->reconfigure_force_idr.size(), 1U);
  EXPECT_TRUE(manual_session_ptr->reconfigure_force_idr[0]);
  EXPECT_EQ(controller->target_bitrate_kbps(), 15000);
  EXPECT_EQ(controller->recommended_bitrate_kbps(t0 + 2s), 15000);

  // 4. Subsequent loss triggers smooth ABR reconfigure WITHOUT forcing an IDR frame
  applied_kbps = 15000;
  requested_idr = false;
  controller->on_loss_stats(5, 500, t0 + 4s);
  const int expected_backoff = controller->recommended_bitrate_kbps(t0 + 4s);
  ASSERT_LT(expected_backoff, 15000);

  EXPECT_TRUE(video::test_support::apply_adaptive_bitrate_change(&supported_session, cfg, applied_kbps, last_failed_kbps, requested_idr, t0 + 4s));
  EXPECT_EQ(applied_kbps, expected_backoff);
  EXPECT_EQ(controller->active_encoder_bitrate_kbps(), expected_backoff);
  EXPECT_FALSE(requested_idr);
  ASSERT_EQ(supported_session.reconfigure_calls.size(), 1U);
  EXPECT_EQ(supported_session.reconfigure_calls[0], expected_backoff);
  ASSERT_EQ(supported_session.reconfigure_force_idr.size(), 1U);
  EXPECT_FALSE(supported_session.reconfigure_force_idr[0]);

  // 5. Re-requesting the same target bitrate (15000) with force_reapply while ABR is backed off restores the encoder
  ASSERT_TRUE(cfg.manual_settings->request({1920, 1080, 60, 15000}, /*force_reapply=*/true));
  requested_idr = false;
  EXPECT_TRUE(video::test_support::apply_manual_video_change(manual_session, cfg, [](const video::config_t &) {
    return nullptr;
  },
                                                             [](video::encode_session_t &) {
                                                               return false;
                                                             },
                                                             [](std::unique_ptr<video::encode_session_t>) {
                                                             },
                                                             [](const video::config_t &) {
                                                             },
                                                             requested_idr));
  EXPECT_EQ(controller->active_encoder_bitrate_kbps(), 15000);
  ASSERT_EQ(manual_session_ptr->reconfigure_calls.size(), 2U);
  EXPECT_EQ(manual_session_ptr->reconfigure_calls[1], 15000);

  // 6. Driver rejection records last_failed_bitrate_kbps so it is not spammed every frame
  mock_encode_session_t failing_session {true, false};
  applied_kbps = 15000;
  controller->on_loss_stats(5, 500, t0 + 6s);
  const int next_target = controller->recommended_bitrate_kbps(t0 + 6s);
  ASSERT_LT(next_target, 15000);

  EXPECT_FALSE(video::test_support::apply_adaptive_bitrate_change(&failing_session, cfg, applied_kbps, last_failed_kbps, requested_idr, t0 + 6s));
  EXPECT_EQ(last_failed_kbps, next_target);
  EXPECT_EQ(failing_session.reconfigure_calls.size(), 1U);

  EXPECT_FALSE(video::test_support::apply_adaptive_bitrate_change(&failing_session, cfg, applied_kbps, last_failed_kbps, requested_idr, t0 + 6100ms));
  EXPECT_EQ(failing_session.reconfigure_calls.size(), 1U);
}
