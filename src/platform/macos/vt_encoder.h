/**
 * @file src/platform/macos/vt_encoder.h
 * @brief Declarations for the native VideoToolbox encoder on macOS.
 */
#pragma once

// standard includes
#include <bit>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <memory>
#include <vector>

// platform includes
#include <CoreMedia/CoreMedia.h>

// local includes
#include "src/platform/common.h"

namespace platf::vt {
  /**
   * @brief Callback that configures the capture output resolution and frame rate.
   */
  using capture_config_fn_t = std::function<void(int width, int height, int frame_rate)>;

  /**
   * @brief Callback that selects the capture pixel format.
   */
  using pixel_format_fn_t = std::function<void(int pixel_format)>;

  /**
   * @brief Decide whether to request low-latency rate control before standard rate control.
   *
   * A session without low-latency rate control is always tried next, so encoders that reject
   * it still get a session. FFmpeg only enabled it for HEVC on Apple silicon, so HEVC on Intel
   * goes straight to standard rate control.
   *
   * @param codec CoreMedia codec type of the session.
   * @param arm64 Whether the host is Apple silicon.
   * @return True when low-latency rate control should be tried first.
   */
  bool try_low_latency(CMVideoCodecType codec, bool arm64);

  /**
   * @brief Map the `vt_coder` setting to an H.264 entropy mode.
   *
   * @param coder Value of `config::video.vt.vt_coder` (1 = CABAC, 2 = CAVLC, anything else = auto).
   * @return Entropy mode to set, or null to leave the encoder default.
   */
  CFStringRef h264_entropy_mode(int coder);

  /**
   * @brief Convert one encoded sample buffer from AVCC framing to an Annex-B elementary stream.
   *
   * On IDR frames the parameter sets held out-of-band in the format description are emitted
   * first (H.264: SPS, PPS; HEVC: VPS, SPS, PPS), because Moonlight identifies IDR frames by
   * the leading parameter-set NAL and decodes each packet as a self-contained frame.
   *
   * @param sample_buffer Encoded sample buffer delivered by the compression session.
   * @param idr Whether the sample buffer holds a sync (IDR) frame.
   * @param out Vector that receives the Annex-B bytes; left unchanged when conversion fails.
   * @return True when the complete frame was converted.
   */
  bool append_annexb(CMSampleBufferRef sample_buffer, bool idr, std::vector<uint8_t> &out);

  /**
   * @brief Compute the frame rate to declare to a VideoToolbox compression session.
   *
   * Low-latency H.264 sessions drop every frame when the declared rate exceeds what H.264
   * level 5.2 (the highest level the hardware encoder offers) allows at the session's
   * resolution, so H.264 rates are capped at that limit. Frames are still submitted at the
   * negotiated rate; only the rate-control hint changes. Other codecs are not capped.
   *
   * @param codec CoreMedia codec type of the session.
   * @param width Encoded width in pixels.
   * @param height Encoded height in pixels.
   * @param framerate Negotiated stream frame rate.
   * @return Frame rate to set as `kVTCompressionPropertyKey_ExpectedFrameRate`.
   */
  int expected_frame_rate(CMVideoCodecType codec, int width, int height, int framerate);

  /**
   * @brief Sliding-window tracker for rate-controller frame drops under low-latency mode.
   *
   * Triggers a fallback to standard rate control when drops repeat frequently (at least
   * `FALLBACK_DROP_THRESHOLD` drops within the most recent `WINDOW_SIZE` encode attempts,
   * which also covers `FALLBACK_DROP_THRESHOLD` consecutive drops).
   */
  struct low_latency_drop_tracker_t {
    static constexpr std::size_t WINDOW_SIZE = 15;  ///< Number of recent encode attempts tracked in the sliding window.
    static constexpr std::size_t FALLBACK_DROP_THRESHOLD = 3;  ///< Drops in the window required to trigger standard-rate-control fallback.

    /**
     * @brief Record the outcome of one encode attempt.
     *
     * @param dropped True when VideoToolbox set `kVTEncodeInfo_FrameDropped`.
     * @return True when the drop threshold has been reached and fallback should trigger.
     */
    bool record(bool dropped) {
      constexpr uint32_t window_mask_limit = (1u << WINDOW_SIZE) - 1u;
      window_mask = ((window_mask << 1u) | (dropped ? 1u : 0u)) & window_mask_limit;
      if (dropped) {
        ++consecutive_drops;
      } else {
        consecutive_drops = 0;
      }
      return should_fallback();
    }

    /**
     * @brief Report how many drops occurred inside the current sliding window.
     *
     * @return Number of dropped frames in the last `WINDOW_SIZE` attempts.
     */
    [[nodiscard]] std::size_t recent_drops() const {
      return static_cast<std::size_t>(std::popcount(window_mask));
    }

    /**
     * @brief Report whether the tracker has reached the fallback threshold.
     *
     * @return True when recent drops are at or above `FALLBACK_DROP_THRESHOLD`.
     */
    [[nodiscard]] bool should_fallback() const {
      return recent_drops() >= FALLBACK_DROP_THRESHOLD;
    }

    /**
     * @brief Clear all tracked drop history (for example after switching rate control modes).
     */
    void reset() {
      window_mask = 0;
      consecutive_drops = 0;
    }

    uint32_t window_mask = 0;  ///< Bitmask of the last `WINDOW_SIZE` frame outcomes (1 = dropped).
    std::size_t consecutive_drops = 0;  ///< Current streak of consecutive dropped frames.
  };

  /**
   * @brief Safe bounded GOP length for HEVC sessions using standard rate control.
   *
   * Apple silicon VideoToolbox HEVC standard rate control with `DataRateLimits` configures
   * `log2_max_pic_order_cnt_lsb_minus4 = 7` (`MaxPicOrderCntLsb = 2048`) and emits inline 1-ref
   * short-term RPS on P-frames, then erroneously references SPS RPS 0 (requiring 4 negative
   * references including POC 2045) when `slice_pic_order_cnt_lsb` wraps to 0 at frame 2048.
   * Keeping the GOP at 1800 frames (30 s at 60 fps) leaves a 248-frame safety margin below 2048.
   */
  inline constexpr int HEVC_STANDARD_MAX_KEYFRAME_INTERVAL = 1800;

  /**
   * @brief Compute the maximum keyframe interval to declare to a VideoToolbox session.
   *
   * @param codec CoreMedia codec type of the session.
   * @param low_latency Whether the session uses low-latency rate control.
   * @return Frame count to set as `kVTCompressionPropertyKey_MaxKeyFrameInterval`.
   */
  int max_key_frame_interval(CMVideoCodecType codec, bool low_latency);

  /**
   * @brief Tracks frames elapsed since the last IDR and enforces a bounded GOP backstop.
   *
   * When configured with a bounded interval (`0 < interval < INT_MAX`), requests an explicit
   * keyframe once `max_interval` frames have elapsed since the previous IDR so the stream never
   * reaches VideoToolbox's HEVC POC 2048 wrap even if `MaxKeyFrameInterval` is ignored or
   * rate-controller drops skew internal frame counting.
   */
  struct keyframe_interval_tracker_t {
    /**
     * @brief Configure the tracker for a new compression session.
     *
     * @param interval Maximum frames per GOP (`INT_MAX` or `<= 0` disables periodic forced IDRs).
     */
    void configure(int interval) {
      max_interval = (interval > 0 && interval < std::numeric_limits<int>::max()) ? interval : 0;
      frames_in_gop = 0;
    }

    /**
     * @brief Report whether the next submitted frame should force an IDR.
     *
     * @return True when a bounded interval is active and `frames_in_gop >= max_interval`.
     */
    [[nodiscard]] bool should_force_idr() const {
      return max_interval > 0 && frames_in_gop >= max_interval;
    }

    /**
     * @brief Record a successfully encoded frame.
     *
     * @param emitted_idr True when the encoded frame was a sync (IDR) frame.
     */
    void record_encoded(bool emitted_idr) {
      if (emitted_idr) {
        frames_in_gop = 1;
      } else if (frames_in_gop < std::numeric_limits<int>::max()) {
        ++frames_in_gop;
      }
    }

    /**
     * @brief Record a rate-controller frame drop.
     *
     * Conservatively advances the GOP counter once a GOP has started so dropped inputs cannot
     * push an HEVC session past its POC wrap boundary.
     */
    void record_dropped() {
      if (frames_in_gop > 0 && frames_in_gop < std::numeric_limits<int>::max()) {
        ++frames_in_gop;
      }
    }

    int max_interval = 0;  ///< Bounded GOP length in frames (`0` disables periodic forced IDRs).
    int frames_in_gop = 0;  ///< Frames elapsed in the current GOP (`1` immediately after an IDR).
  };

  /**
   * @brief Create a native VideoToolbox encode device bound to the capture display.
   *
   * @param pix_fmt Sunshine pixel format to capture and encode.
   * @param capture_config_fn Callback that configures the capture output dimensions and frame rate.
   * @param pixel_format_fn Callback that selects the capture pixel format; invoked before capture starts.
   * @return Constructed encode device object, or null on failure.
   */
  std::unique_ptr<vt_encode_device_t> make_encode_device(pix_fmt_e pix_fmt, capture_config_fn_t capture_config_fn, const pixel_format_fn_t &pixel_format_fn);
}  // namespace platf::vt
