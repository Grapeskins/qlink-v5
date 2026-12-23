/**
 * @file player/src/video_decoder.h
 * @brief FFmpeg H.264/HEVC/AV1 video decoder with hardware acceleration and software fallback.
 */
#pragma once

#include <atomic>
#include <chrono>
#include <cstdint>
#include <functional>
#include <Limelight.h>
#include <memory>
#include <mutex>
#include <vector>

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavutil/frame.h>
#include <libavutil/hwcontext.h>
#include <libavutil/imgutils.h>
#include <libswscale/swscale.h>
}

#ifdef _WIN32
struct ID3D11Device;
#endif

namespace sidelantern::player {

  /**
   * @brief Custom deleter for FFmpeg `AVFrame` pointers held across decode/render threads.
   */
  struct AvFrameDeleter {
    void operator()(AVFrame *frame) const noexcept {
      av_frame_free(&frame);
    }
  };

  using AvFramePtr = std::unique_ptr<AVFrame, AvFrameDeleter>;

  /**
   * @brief Pixel layout of a decoded frame ready for SDL texture upload or D3D11 zero-copy blit.
   */
  enum class FramePixelFormat {
    None,  ///< No valid frame data.
    NV12,  ///< 8-bit semi-planar 4:2:0 (Y plane + interleaved UV plane).
    YUV420P,  ///< 8-bit planar 4:2:0 (separate Y, U, and V planes).
    P010,  ///< 10-bit semi-planar 4:2:0 (16-bit Y plane + interleaved 16-bit UV plane).
    D3D11,  ///< Windows D3D11VA hardware surface (`AV_PIX_FMT_D3D11`) for GPU zero-copy blit.
  };

  /**
   * @brief Self-contained decoded video frame transferred from decoder thread to main thread.
   */
  struct DecodedFrame {
    FramePixelFormat format = FramePixelFormat::None;  ///< Pixel format of planes or HW surface below.
    int width = 0;  ///< Frame width in pixels.
    int height = 0;  ///< Frame height in pixels.
    int y_pitch = 0;  ///< Byte stride of Y plane.
    int uv_pitch = 0;  ///< Byte stride of UV plane (NV12/P010) or U/V planes (YUV420P).
    std::vector<uint8_t> y_plane;  ///< Y plane samples.
    std::vector<uint8_t> u_or_uv_plane;  ///< Interleaved UV plane (NV12/P010) or U plane (YUV420P).
    std::vector<uint8_t> v_plane;  ///< V plane samples (YUV420P only).
    AvFramePtr hw_frame;  ///< Referenced `AV_PIX_FMT_D3D11` hardware frame when `format == FramePixelFormat::D3D11`.
    bool is_10bit = false;  ///< `true` when the decoded frame is 10-bit (P010).
    uint64_t frame_index = 0;  ///< Monotonically increasing decoded frame sequence number.
  };

  /**
   * @brief Per-interval video decode telemetry snapshot drained once per second.
   */
  struct VideoDecodeStats {
    uint64_t received_frames = 0;  ///< Decode units submitted during the interval.
    uint64_t decoded_frames = 0;  ///< Frames decoded and published during the interval.
    uint64_t received_bytes = 0;  ///< Encoded video bytes received during the interval.
    uint64_t dropped_frames = 0;  ///< Frames dropped between sequence numbers during the interval.
    uint64_t total_dropped_frames = 0;  ///< Cumulative dropped frames across the active session.
    double host_latency_ms = -1.0;  ///< Average host capture/encode latency in ms (`< 0` if unavailable).
    double decode_latency_ms = 0.0;  ///< Average client decode + transfer latency in ms.
  };

  /**
   * @brief Recovery action selected after a decode error or zero-output stall.
   */
  enum class DecoderRecoveryAction {
    None,  ///< Continue normal decoding (`DR_OK`).
    FlushAndRequestIdr,  ///< Flush FFmpeg decoder buffers and return `DR_NEED_IDR`.
    ReopenHardware,  ///< Reopen the hardware decoder (falling back to SW if open fails) and return `DR_NEED_IDR`.
    FallbackToSoftware,  ///< Reopen in multi-threaded software mode and return `DR_NEED_IDR`.
  };

  /**
   * @brief Stateful tracker deciding when decode stalls or mid-stream errors require IDR, HW reopen, or SW fallback.
   *
   * Detects silent FFmpeg stalls where undecodable NALUs are skipped (`avcodec_send_packet == 0`
   * followed by `avcodec_receive_frame == AVERROR(EAGAIN)`) and escalates persistent mid-stream
   * hardware decode failures to hardware reopen and finally software fallback.
   */
  struct DecoderRecoveryTracker {
    static constexpr uint32_t kZeroOutputIdrThreshold = 10;  ///< Consecutive zero-output units before flushing and requesting IDR.
    static constexpr uint32_t kMidstreamIdrErrorReopenThreshold = 3;  ///< Consecutive IDR decode errors before reopening HW decoder.
    static constexpr uint32_t kMidstreamErrorReopenThreshold = 6;  ///< Consecutive mid-stream decode errors before reopening HW decoder.
    static constexpr uint32_t kZeroOutputStallReopenThreshold = 3;  ///< Consecutive zero-output IDR cycles without output before reopening HW.

    /**
     * @brief Clear all recovery counters and reopen state (called on setup/cleanup).
     */
    void reset() {
      consecutive_zero_output = 0;
      consecutive_zero_output_stalls = 0;
      consecutive_midstream_errors = 0;
      consecutive_idr_errors = 0;
      hw_reopen_attempted_without_output = false;
    }

    /**
     * @brief Record that a decoded video frame was successfully published.
     */
    void on_frame_published() {
      reset();
    }

    /**
     * @brief Record that the hardware decoder was reopened after persistent mid-stream failures.
     */
    void on_hw_reopened() {
      consecutive_zero_output = 0;
      consecutive_zero_output_stalls = 0;
      consecutive_midstream_errors = 0;
      consecutive_idr_errors = 0;
      hw_reopen_attempted_without_output = true;
    }

    /**
     * @brief Record that decoding switched to software fallback mode.
     */
    void on_sw_fallback() {
      consecutive_zero_output = 0;
      consecutive_zero_output_stalls = 0;
      consecutive_midstream_errors = 0;
      consecutive_idr_errors = 0;
      hw_reopen_attempted_without_output = false;
    }

    /**
     * @brief Record a decode unit that succeeded in `avcodec_send_packet` but produced zero output frames.
     *
     * @param hw_active `true` if a hardware decoder is currently active.
     * @param has_decoded_hw_frame `true` if the current HW decoder has already decoded at least one frame.
     * @return Recommended recovery action (`None` until `kZeroOutputIdrThreshold` is reached).
     */
    DecoderRecoveryAction on_zero_output_unit(bool hw_active, bool has_decoded_hw_frame) {
      ++consecutive_zero_output;
      if (consecutive_zero_output < kZeroOutputIdrThreshold) {
        return DecoderRecoveryAction::None;
      }

      consecutive_zero_output = 0;
      ++consecutive_zero_output_stalls;
      if (hw_active) {
        if (hw_reopen_attempted_without_output) {
          return DecoderRecoveryAction::FallbackToSoftware;
        }
        if (consecutive_zero_output_stalls >= kZeroOutputStallReopenThreshold) {
          return has_decoded_hw_frame ? DecoderRecoveryAction::ReopenHardware : DecoderRecoveryAction::FallbackToSoftware;
        }
      }
      return DecoderRecoveryAction::FlushAndRequestIdr;
    }

    /**
     * @brief Record an explicit FFmpeg send, receive, or hardware surface transfer error.
     *
     * @param hw_active `true` if a hardware decoder is currently active.
     * @param has_decoded_hw_frame `true` if the current HW decoder has already decoded at least one frame.
     * @param is_idr `true` if the failing decode unit was marked `FRAME_TYPE_IDR`.
     * @return Recommended recovery action (never `None`).
     */
    DecoderRecoveryAction on_decode_error(bool hw_active, bool has_decoded_hw_frame, bool is_idr) {
      consecutive_zero_output = 0;
      if (hw_active && !has_decoded_hw_frame) {
        return DecoderRecoveryAction::FallbackToSoftware;
      }

      ++consecutive_midstream_errors;
      if (is_idr) {
        ++consecutive_idr_errors;
      }
      if (hw_active && (consecutive_idr_errors >= kMidstreamIdrErrorReopenThreshold || consecutive_midstream_errors >= kMidstreamErrorReopenThreshold)) {
        if (hw_reopen_attempted_without_output) {
          return DecoderRecoveryAction::FallbackToSoftware;
        }
        return DecoderRecoveryAction::ReopenHardware;
      }
      return DecoderRecoveryAction::FlushAndRequestIdr;
    }

    uint32_t consecutive_zero_output = 0;  ///< Consecutive submitted units that produced no decoded frame.
    uint32_t consecutive_zero_output_stalls = 0;  ///< Consecutive zero-output IDR requests without any published frame.
    uint32_t consecutive_midstream_errors = 0;  ///< Consecutive mid-stream decode errors without any published frame.
    uint32_t consecutive_idr_errors = 0;  ///< Consecutive IDR-frame decode errors without any published frame.
    bool hw_reopen_attempted_without_output = false;  ///< `true` after HW reopen until a frame is successfully published.
  };

  /**
   * @brief FFmpeg-backed decoder consuming Annex B decode units from `moonlight-common-c`.
   *
   * Attempts VideoToolbox on macOS and D3D11VA on Windows, transferring hardware surfaces to
   * NV12 (8-bit) or P010 (10-bit HDR10), and falls back automatically to software decoding if
   * hardware initialization or decoding fails.
   */
  class VideoDecoder {
  public:
    /**
     * @brief Construct an uninitialized video decoder.
     */
    VideoDecoder();

    /**
     * @brief Destroy the decoder and release all FFmpeg resources.
     */
    ~VideoDecoder();

    VideoDecoder(const VideoDecoder &) = delete;
    VideoDecoder &operator=(const VideoDecoder &) = delete;

    /**
     * @brief Register a callback invoked on the decode thread whenever a new frame is ready.
     *
     * @param callback Notification callback (typically pushes an SDL user event).
     */
    void set_frame_ready_callback(std::function<void()> callback);

#ifdef _WIN32
    /**
     * @brief Provide SDL3's `ID3D11Device` so FFmpeg D3D11VA shares the same GPU device for zero-copy rendering.
     *
     * @param device Non-null `ID3D11Device*` owned by SDL3 renderer, or `nullptr` to detach before renderer teardown.
     */
    void set_d3d11_device(ID3D11Device *device);
#endif

    /**
     * @brief Disable D3D11VA zero-copy handoff for subsequent frames (falls back to `av_hwframe_transfer_data`).
     */
    void disable_zero_copy_fallback();

    /**
     * @brief Initialize FFmpeg decoder state for the negotiated Moonlight video format.
     *
     * @param video_format Negotiated `VIDEO_FORMAT_*` code.
     * @param width Stream width in pixels.
     * @param height Stream height in pixels.
     * @param fps Stream target frames per second.
     * @return `0` on success, non-zero on failure.
     */
    int setup(int video_format, int width, int height, int fps);

    /**
     * @brief Decode one Moonlight `DECODE_UNIT` buffer chain.
     *
     * @param decode_unit Buffer list supplied by `moonlight-common-c`.
     * @return `DR_OK` on success or `DR_NEED_IDR` to request a fresh keyframe.
     */
    int submit_decode_unit(PDECODE_UNIT decode_unit);

    /**
     * @brief Release all FFmpeg contexts, frames, and conversion state.
     */
    void cleanup();

    /**
     * @brief Move the latest decoded frame into `out` if a newer frame is available.
     *
     * @param out Destination frame buffer (swapped in place to minimize allocations).
     * @return `true` if a fresh frame was returned, `false` otherwise.
     */
    bool consume_latest_frame(DecodedFrame &out);

    /**
     * @brief Atomically take and reset per-interval frame, drop, byte, and latency telemetry.
     *
     * @return Telemetry snapshot for the elapsed stats interval.
     */
    VideoDecodeStats take_stats();

    /**
     * @brief Report whether this machine and FFmpeg build support hardware decoding for `video_format`.
     *
     * @param video_format Moonlight `VIDEO_FORMAT_*` bitmask.
     * @return `true` if a hardware-accelerated decoder is available for this format.
     */
    static bool supports_hardware_decode(int video_format);

    /**
     * @brief Return the most recently decoded frame width in pixels.
     *
     * @return Frame width in pixels.
     */
    int active_width() const;

    /**
     * @brief Return the most recently decoded frame height in pixels.
     *
     * @return Frame height in pixels.
     */
    int active_height() const;

    /**
     * @brief Report whether the decoder is currently using hardware acceleration.
     *
     * @return `true` if hardware acceleration is active, `false` when using software decode.
     */
    bool using_hardware() const;

    /**
     * @brief Report whether zero-copy GPU surface handoff is currently active.
     *
     * @return `true` when decoded hardware frames are handed off without CPU copy.
     */
    bool using_zero_copy() const;

    /**
     * @brief Report whether the active video stream is 10-bit (P010 / Main10).
     *
     * @return `true` if decoding a 10-bit stream, `false` for 8-bit SDR streams.
     */
    bool is_10bit() const;

  private:
    /**
     * @brief FFmpeg `get_format` callback negotiating the active hardware pixel format.
     *
     * @param ctx Active codec context.
     * @param pix_fmts Zero-terminated list of candidate pixel formats.
     * @return Selected pixel format.
     */
    static AVPixelFormat select_hw_pixel_format(AVCodecContext *ctx, const AVPixelFormat *pix_fmts);

    /**
     * @brief Open the FFmpeg codec context with optional hardware acceleration.
     *
     * @param codec_id FFmpeg codec identifier.
     * @param allow_hw `true` to attempt platform hardware acceleration first.
     * @return `true` on success, `false` otherwise.
     */
    bool open_decoder(AVCodecID codec_id, bool allow_hw);

    /**
     * @brief Release FFmpeg codec/HW/sws contexts without clearing stats or callbacks.
     */
    void release_ffmpeg();

    /**
     * @brief Publish a decoded software AVFrame to the main-thread handoff slot.
     *
     * @param src_frame Software AVFrame (NV12, YUV420P, or convertible format).
     * @return `true` if the frame was published cleanly.
     */
    bool publish_software_frame(const AVFrame *src_frame);

    /**
     * @brief Publish a decoded D3D11VA hardware AVFrame directly for zero-copy GPU rendering.
     *
     * @param src_frame Hardware `AV_PIX_FMT_D3D11` AVFrame.
     * @return `true` if the frame reference was published cleanly.
     */
    bool publish_d3d11_frame(const AVFrame *src_frame);

    /**
     * @brief Check whether a rate-limited recovery diagnostic log should be emitted now.
     *
     * @param suppressed_out Receives the number of suppressed logs since the last emitted warning.
     * @return `true` if the caller should emit a log line now.
     */
    bool should_log_recovery_event(uint32_t &suppressed_out);

    /**
     * @brief Execute a recovery action (flush, HW reopen, or SW fallback) with diagnostic logging.
     *
     * @param action Recovery action chosen by `recovery_`.
     * @param stage Human-readable FFmpeg stage or stall label for diagnostics.
     * @param errnum Negative FFmpeg error code, or `0` for zero-output stall recovery.
     */
    void execute_recovery_action(DecoderRecoveryAction action, const char *stage, int errnum);

    std::mutex decode_mutex_;  ///< Serializes setup/submit/cleanup calls.
    AVCodecID codec_id_ = AV_CODEC_ID_NONE;  ///< Active FFmpeg codec ID.
    AVCodecContext *codec_ctx_ = nullptr;  ///< Active FFmpeg decoder context.
    AVBufferRef *hw_device_ctx_ = nullptr;  ///< Hardware device context when HW decode is enabled.
    AVPixelFormat hw_pix_fmt_ = AV_PIX_FMT_NONE;  ///< Negotiated hardware surface pixel format.
    AVPacket *packet_ = nullptr;  ///< Reusable compressed packet wrapper.
    AVFrame *frame_ = nullptr;  ///< Reusable raw decoded frame.
    AVFrame *sw_frame_ = nullptr;  ///< Reusable software transfer frame for HW surfaces.
    AVFrame *converted_frame_ = nullptr;  ///< Reusable NV12 conversion target frame.
    SwsContext *sws_ctx_ = nullptr;  ///< Cached color/pixel-format conversion context.
    std::vector<uint8_t> packet_buffer_;  ///< Contiguous Annex B assembly buffer.
    std::atomic<bool> hw_active_ {false};  ///< `true` when hardware decode is active.
    std::atomic<bool> zero_copy_active_ {false};  ///< `true` when D3D11VA shares SDL3's GPU device without CPU transfer.
    std::atomic<bool> zero_copy_disabled_ {false};  ///< Set if GPU blit fails to lock onto CPU copy fallback.
    std::atomic<bool> is_10bit_ {false};  ///< `true` when decoding a 10-bit (P010 / Main10) stream.
#ifdef _WIN32
    ID3D11Device *shared_d3d11_device_ = nullptr;  ///< AddRef'd SDL3 D3D11 device shared with FFmpeg D3D11VA.
#endif
    bool has_decoded_hw_frame_ = false;  ///< Tracks whether HW decode has produced at least one frame.
    DecoderRecoveryTracker recovery_;  ///< Tracks zero-output stalls and mid-stream decode error escalation.
    std::chrono::steady_clock::time_point last_recovery_log_time_ {};  ///< Last timestamp a rate-limited recovery warning was logged.
    uint32_t suppressed_recovery_logs_ = 0;  ///< Recovery warnings suppressed since `last_recovery_log_time_`.

    std::mutex frame_mutex_;  ///< Protects `latest_frame_` handoff to the main thread.
    DecodedFrame latest_frame_;  ///< Most recent decoded frame waiting for render.
    bool has_new_frame_ = false;  ///< `true` when `latest_frame_` has not yet been consumed.
    uint64_t next_frame_index_ = 1;  ///< Sequence number assigned to published frames.
    std::function<void()> on_frame_ready_;  ///< Wake callback invoked after publishing a frame.

    struct StatsAccumulator {
      uint64_t received_frames = 0;  ///< Decode units received since last stats tick.
      uint64_t received_bytes = 0;  ///< Encoded video bytes received since last stats tick.
      uint64_t decoded_frames = 0;  ///< Frames decoded since last stats tick.
      uint64_t dropped_frames = 0;  ///< Network-dropped frames detected since last stats tick.
      uint64_t total_dropped_frames = 0;  ///< Cumulative network-dropped frames in active session.
      uint64_t host_latency_sum_tenths_ms = 0;  ///< Sum of host latency samples (0.1 ms units).
      uint64_t host_latency_samples = 0;  ///< Number of host latency samples in interval.
      uint64_t decode_time_us_sum = 0;  ///< Sum of decode+transfer durations in microseconds.
      uint64_t decode_time_samples = 0;  ///< Number of decode timing samples in interval.
    };

    std::mutex stats_mutex_;  ///< Lightweight mutex keeping interval counters tear-free.
    StatsAccumulator stats_;  ///< Accumulated telemetry counters drained by `take_stats()`.
    uint32_t last_frame_number_ = 0;  ///< Most recent `DECODE_UNIT::frameNumber` observed on decode thread.
    bool has_last_frame_number_ = false;  ///< `true` once the first valid `frameNumber` has been observed.
    std::atomic<int> active_width_ {0};  ///< Most recent decoded width.
    std::atomic<int> active_height_ {0};  ///< Most recent decoded height.
  };

}  // namespace sidelantern::player
