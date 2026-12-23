/**
 * @file player/src/video_decoder.cpp
 * @brief FFmpeg video decoder with VideoToolbox/D3D11VA hardware acceleration and software fallback.
 */
#include "video_decoder.h"

#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <string>
#include <thread>

extern "C" {
#include <libavutil/error.h>
#include <libavutil/pixdesc.h>
}

#if defined(__APPLE__)
  #include <CoreMedia/CMFormatDescription.h>
  #include <VideoToolbox/VideoToolbox.h>
#elif defined(_WIN32)
  #ifndef WIN32_LEAN_AND_MEAN
    #define WIN32_LEAN_AND_MEAN
  #endif
  #ifndef NOMINMAX
    #define NOMINMAX
  #endif
  #include <windows.h>
  #include <d3d10.h>
  #include <d3d11.h>
  extern "C" {
  #include <libavutil/hwcontext_d3d11va.h>
  }
#endif

namespace sidelantern::player {

  namespace {

#ifdef _WIN32
    constexpr IID kIidD3d10Multithread = {
      0x9b7e4e00, 0x342c, 0x4106, { 0xa1, 0x9f, 0x4f, 0x27, 0x04, 0xf6, 0x89, 0xf0 }
    };
#endif

    /**
     * @brief Format an FFmpeg negative error code as a human-readable string.
     *
     * @param errnum FFmpeg error code.
     * @return Formatted error description string.
     */
    std::string ffmpeg_error_string(int errnum) {
      char buf[AV_ERROR_MAX_STRING_SIZE] = {};
      av_strerror(errnum, buf, sizeof(buf));
      return std::string(buf);
    }

    /**
     * @brief Return a readable label for an FFmpeg hardware device type.
     *
     * @param type FFmpeg hardware device type.
     * @return Static C string name for diagnostics.
     */
    const char *hw_device_type_name(AVHWDeviceType type) {
      const char *name = av_hwdevice_get_type_name(type);
      return name != nullptr ? name : "none";
    }

    /**
     * @brief Map a Moonlight `VIDEO_FORMAT_*` constant to an FFmpeg `AVCodecID`.
     *
     * @param video_format Negotiated Moonlight video format.
     * @return Matching FFmpeg codec ID, or `AV_CODEC_ID_NONE` if unsupported.
     */
    AVCodecID moonlight_format_to_avcodec(int video_format) {
      if ((video_format & VIDEO_FORMAT_MASK_H264) != 0) {
        return AV_CODEC_ID_H264;
      }
      if ((video_format & VIDEO_FORMAT_MASK_H265) != 0) {
        return AV_CODEC_ID_HEVC;
      }
      if ((video_format & VIDEO_FORMAT_MASK_AV1) != 0) {
        return AV_CODEC_ID_AV1;
      }
      return AV_CODEC_ID_NONE;
    }

    /**
     * @brief Return the preferred FFmpeg hardware acceleration backend for this OS.
     *
     * @return Platform `AVHWDeviceType` (`VIDEOTOOLBOX`, `D3D11VA`, or `NONE`).
     */
    AVHWDeviceType preferred_hw_device_type() {
#if defined(__APPLE__)
      return AV_HWDEVICE_TYPE_VIDEOTOOLBOX;
#elif defined(_WIN32)
      return AV_HWDEVICE_TYPE_D3D11VA;
#else
      return AV_HWDEVICE_TYPE_NONE;
#endif
    }

    /**
     * @brief Return whether an FFmpeg pixel format carries >8-bit luma samples.
     *
     * @param pix_fmt FFmpeg pixel format enum.
     * @return `true` if the primary component depth exceeds 8 bits.
     */
    bool is_high_bitdepth_pix_fmt(AVPixelFormat pix_fmt) {
      if (pix_fmt == AV_PIX_FMT_P010LE || pix_fmt == AV_PIX_FMT_YUV420P10LE) {
        return true;
      }
      const AVPixFmtDescriptor *desc = av_pix_fmt_desc_get(pix_fmt);
      return desc != nullptr && desc->nb_components > 0 && desc->comp[0].depth > 8;
    }

    /**
     * @brief Copy a 2D pixel plane line-by-line into a tightly packed vector.
     *
     * @param src Source plane pointer.
     * @param src_stride Source row stride in bytes.
     * @param row_bytes Active bytes per row.
     * @param rows Number of rows to copy.
     * @param dst Destination contiguous byte vector.
     */
    void copy_plane_packed(
      const uint8_t *src,
      int src_stride,
      int row_bytes,
      int rows,
      std::vector<uint8_t> &dst
    ) {
      dst.resize(static_cast<size_t>(row_bytes) * static_cast<size_t>(rows));
      for (int y = 0; y < rows; ++y) {
        std::memcpy(
          dst.data() + static_cast<size_t>(y) * static_cast<size_t>(row_bytes),
          src + static_cast<ptrdiff_t>(y) * static_cast<ptrdiff_t>(src_stride),
          static_cast<size_t>(row_bytes)
        );
      }
    }

    /**
     * @brief Report whether platform runtime hardware supports accelerating `codec_id`.
     *
     * On macOS, probes VideoToolbox hardware silicon support (avoiding a guaranteed first-frame
     * fallback on M1/M2/Intel Macs that lack AV1 hardware decode).
     *
     * @param codec_id FFmpeg codec identifier.
     * @return `true` if runtime hardware acceleration should be attempted.
     */
    bool platform_supports_hw_codec(AVCodecID codec_id) {
#if defined(__APPLE__)
      switch (codec_id) {
        case AV_CODEC_ID_H264:
          return VTIsHardwareDecodeSupported(kCMVideoCodecType_H264);
        case AV_CODEC_ID_HEVC:
          return VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC);
        case AV_CODEC_ID_AV1:
          if (__builtin_available(macOS 14.0, *)) {
            constexpr CMVideoCodecType kAv1CodecType = 0x61763031U;  // 'av01'
            return VTIsHardwareDecodeSupported(kAv1CodecType);
          }
          return false;
        default:
          return false;
      }
#elif defined(_WIN32)
      return codec_id == AV_CODEC_ID_H264 || codec_id == AV_CODEC_ID_HEVC || codec_id == AV_CODEC_ID_AV1;
#else
      (void) codec_id;
      return false;
#endif
    }

    /**
     * @brief Select the best registered FFmpeg decoder for `codec_id`, preferring hardware support.
     *
     * For codecs like AV1 where FFmpeg registers a software decoder (`libdav1d`) ahead of the
     * native hwaccel-capable decoder (`av1`), `avcodec_find_decoder()` alone misses VideoToolbox
     * and D3D11VA acceleration. Iterating all decoders selects the hwaccel-capable decoder first.
     *
     * @param codec_id FFmpeg codec identifier.
     * @param hw_type Target hardware device type, or `AV_HWDEVICE_TYPE_NONE` for software decode.
     * @param hw_config_out Optional output receiving the matching `AVCodecHWConfig`.
     * @return Selected `AVCodec`, or `nullptr` if unavailable.
     */
    const AVCodec *find_preferred_decoder(
      AVCodecID codec_id,
      AVHWDeviceType hw_type,
      const AVCodecHWConfig **hw_config_out
    ) {
      if (hw_config_out != nullptr) {
        *hw_config_out = nullptr;
      }

      if (hw_type != AV_HWDEVICE_TYPE_NONE && platform_supports_hw_codec(codec_id)) {
        void *iter = nullptr;
        while (const AVCodec *candidate = av_codec_iterate(&iter)) {
          if (!av_codec_is_decoder(candidate) || candidate->id != codec_id) {
            continue;
          }
          for (int i = 0;; ++i) {
            const AVCodecHWConfig *config = avcodec_get_hw_config(candidate, i);
            if (config == nullptr) {
              break;
            }
            if ((config->methods & AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX) != 0 && config->device_type == hw_type) {
              if (hw_config_out != nullptr) {
                *hw_config_out = config;
              }
              return candidate;
            }
          }
        }
      }

      return avcodec_find_decoder(codec_id);
    }

  }  // namespace

  VideoDecoder::VideoDecoder() = default;

  VideoDecoder::~VideoDecoder() {
    cleanup();
#ifdef _WIN32
    set_d3d11_device(nullptr);
#endif
  }

  void VideoDecoder::set_frame_ready_callback(std::function<void()> callback) {
    std::lock_guard<std::mutex> lock(frame_mutex_);
    on_frame_ready_ = std::move(callback);
  }

#ifdef _WIN32
  void VideoDecoder::set_d3d11_device(ID3D11Device *device) {
    std::lock_guard<std::mutex> lock(decode_mutex_);
    if (shared_d3d11_device_ == device) {
      return;
    }
    if (shared_d3d11_device_ != nullptr) {
      shared_d3d11_device_->Release();
      shared_d3d11_device_ = nullptr;
    }
    if (device != nullptr) {
      device->AddRef();
      shared_d3d11_device_ = device;
    }
  }
#endif

  void VideoDecoder::disable_zero_copy_fallback() {
    zero_copy_disabled_.store(true, std::memory_order_release);
    zero_copy_active_.store(false, std::memory_order_release);
  }

  AVPixelFormat VideoDecoder::select_hw_pixel_format(AVCodecContext *ctx, const AVPixelFormat *pix_fmts) {
    const auto *self = static_cast<const VideoDecoder *>(ctx->opaque);
    for (const AVPixelFormat *p = pix_fmts; p != nullptr && *p != AV_PIX_FMT_NONE; ++p) {
      if (self != nullptr && *p == self->hw_pix_fmt_) {
        return *p;
      }
    }
    // Fall back to the first preferred software format offered by FFmpeg.
    for (const AVPixelFormat *p = pix_fmts; p != nullptr && *p != AV_PIX_FMT_NONE; ++p) {
      if (*p == AV_PIX_FMT_P010LE || *p == AV_PIX_FMT_YUV420P10LE || *p == AV_PIX_FMT_NV12 || *p == AV_PIX_FMT_YUV420P) {
        return *p;
      }
    }
    return pix_fmts != nullptr ? pix_fmts[0] : AV_PIX_FMT_NONE;
  }

  bool VideoDecoder::open_decoder(AVCodecID codec_id, bool allow_hw) {
    release_ffmpeg();

    const char *codec_name = avcodec_get_name(codec_id);
    const AVHWDeviceType hw_type = allow_hw ? preferred_hw_device_type() : AV_HWDEVICE_TYPE_NONE;
    const AVCodecHWConfig *hw_config = nullptr;
    const AVCodec *codec = find_preferred_decoder(codec_id, hw_type, &hw_config);
    if (codec == nullptr) {
      std::fprintf(stderr, "[decoder] avcodec_find_decoder failed for codec=%s\n", codec_name);
      std::fflush(stderr);
      return false;
    }

    codec_ctx_ = avcodec_alloc_context3(codec);
    if (codec_ctx_ == nullptr) {
      std::fprintf(stderr, "[decoder] avcodec_alloc_context3 failed for codec=%s\n", codec_name);
      std::fflush(stderr);
      release_ffmpeg();
      return false;
    }

    codec_ctx_->flags |= AV_CODEC_FLAG_LOW_DELAY;
    codec_ctx_->flags2 |= AV_CODEC_FLAG2_FAST;
    codec_ctx_->opaque = this;

    hw_active_.store(false, std::memory_order_release);
    zero_copy_active_.store(false, std::memory_order_release);
    hw_pix_fmt_ = AV_PIX_FMT_NONE;
    has_decoded_hw_frame_ = false;

    if (hw_type != AV_HWDEVICE_TYPE_NONE && hw_config != nullptr) {
      bool hw_ctx_ok = false;
      int hw_err = 0;
#ifdef _WIN32
      if (hw_type == AV_HWDEVICE_TYPE_D3D11VA && shared_d3d11_device_ != nullptr && !zero_copy_disabled_.load(std::memory_order_acquire)) {
        ID3D10Multithread *mt = nullptr;
        if (SUCCEEDED(shared_d3d11_device_->QueryInterface(kIidD3d10Multithread, reinterpret_cast<void **>(&mt))) && mt != nullptr) {
          mt->SetMultithreadProtected(TRUE);
          mt->Release();
        }
        AVBufferRef *shared_hw_ctx = av_hwdevice_ctx_alloc(AV_HWDEVICE_TYPE_D3D11VA);
        if (shared_hw_ctx != nullptr) {
          auto *device_ctx = reinterpret_cast<AVHWDeviceContext *>(shared_hw_ctx->data);
          auto *d3d11_ctx = static_cast<AVD3D11VADeviceContext *>(device_ctx->hwctx);
          d3d11_ctx->device = shared_d3d11_device_;
          shared_d3d11_device_->AddRef();
          const int init_err = av_hwdevice_ctx_init(shared_hw_ctx);
          if (init_err == 0) {
            hw_device_ctx_ = shared_hw_ctx;
            hw_ctx_ok = true;
            zero_copy_active_.store(true, std::memory_order_release);
            codec_ctx_->extra_hw_frames = 4;
          } else {
            const std::string err_str = ffmpeg_error_string(init_err);
            std::fprintf(
              stderr,
              "[decoder] shared D3D11VA hwdevice init failed (%s); falling back to standalone D3D11VA copy\n",
              err_str.c_str()
            );
            std::fflush(stderr);
            av_buffer_unref(&shared_hw_ctx);
          }
        }
      }
#endif
      if (!hw_ctx_ok) {
        hw_err = av_hwdevice_ctx_create(&hw_device_ctx_, hw_type, nullptr, nullptr, 0);
        hw_ctx_ok = (hw_err == 0);
      }
      if (hw_ctx_ok) {
        hw_pix_fmt_ = hw_config->pix_fmt;
        codec_ctx_->hw_device_ctx = av_buffer_ref(hw_device_ctx_);
        codec_ctx_->get_format = &VideoDecoder::select_hw_pixel_format;
        hw_active_.store(true, std::memory_order_release);
      } else {
        const std::string err_str = ffmpeg_error_string(hw_err);
        std::fprintf(
          stderr,
          "[decoder] hw init failed codec=%s decoder=%s hw=%s (%s); falling back to sw\n",
          codec_name,
          codec->name != nullptr ? codec->name : codec_name,
          hw_device_type_name(hw_type),
          err_str.c_str()
        );
        std::fflush(stderr);
        release_ffmpeg();
        return open_decoder(codec_id, false);
      }
    }

    if (!hw_active_.load(std::memory_order_acquire)) {
      const unsigned int cores = std::thread::hardware_concurrency();
      codec_ctx_->thread_type = FF_THREAD_SLICE;
      codec_ctx_->thread_count = static_cast<int>(std::clamp(cores == 0 ? 4U : cores, 1U, 4U));
    } else {
      codec_ctx_->thread_count = 1;
    }

    const int open_err = avcodec_open2(codec_ctx_, codec, nullptr);
    if (open_err < 0) {
      const std::string err_str = ffmpeg_error_string(open_err);
      const bool tried_hw = hw_active_.load(std::memory_order_acquire);
      std::fprintf(
        stderr,
        "[decoder] avcodec_open2 failed codec=%s mode=%s (%s)%s\n",
        codec_name,
        tried_hw ? hw_device_type_name(hw_type) : "sw",
        err_str.c_str(),
        allow_hw ? "; falling back to sw" : ""
      );
      std::fflush(stderr);
      release_ffmpeg();
      if (allow_hw) {
        return open_decoder(codec_id, false);
      }
      return false;
    }

    packet_ = av_packet_alloc();
    frame_ = av_frame_alloc();
    sw_frame_ = av_frame_alloc();
    converted_frame_ = av_frame_alloc();
    if (packet_ == nullptr || frame_ == nullptr || sw_frame_ == nullptr || converted_frame_ == nullptr) {
      std::fprintf(stderr, "[decoder] failed to allocate FFmpeg packet/frame buffers for codec=%s\n", codec_name);
      std::fflush(stderr);
      release_ffmpeg();
      return false;
    }

    codec_id_ = codec_id;
    return true;
  }

  int VideoDecoder::setup(int video_format, int width, int height, int fps) {
    std::lock_guard<std::mutex> lock(decode_mutex_);
    const AVCodecID codec_id = moonlight_format_to_avcodec(video_format);
    if (codec_id == AV_CODEC_ID_NONE) {
      std::fprintf(
        stderr,
        "[decoder] setup failed: unsupported video_format=0x%x %dx%d@%dfps\n",
        video_format,
        width,
        height,
        fps
      );
      std::fflush(stderr);
      return -1;
    }

    const bool negotiated_10bit = (video_format & VIDEO_FORMAT_MASK_10BIT) != 0;
    active_width_.store(width);
    active_height_.store(height);
    {
      std::lock_guard<std::mutex> stats_lock(stats_mutex_);
      stats_ = StatsAccumulator {};
    }
    last_frame_number_ = 0;
    has_last_frame_number_ = false;
    recovery_.reset();
    last_recovery_log_time_ = {};
    suppressed_recovery_logs_ = 0;
    zero_copy_disabled_.store(false, std::memory_order_release);
    is_10bit_.store(negotiated_10bit, std::memory_order_release);

    if (!open_decoder(codec_id, true)) {
      std::fprintf(
        stderr,
        "[decoder] setup failed codec=%s %dx%d@%dfps bitdepth=%d\n",
        avcodec_get_name(codec_id),
        width,
        height,
        fps,
        negotiated_10bit ? 10 : 8
      );
      std::fflush(stderr);
      return -2;
    }

    const bool hw = hw_active_.load(std::memory_order_acquire);
    const bool zc = zero_copy_active_.load(std::memory_order_acquire);
    const char *impl_name = (codec_ctx_ != nullptr && codec_ctx_->codec != nullptr && codec_ctx_->codec->name != nullptr) ? codec_ctx_->codec->name : avcodec_get_name(codec_id);
    std::fprintf(
      stderr,
      "[decoder] setup ok codec=%s decoder=%s %dx%d@%dfps bitdepth=%d mode=%s%s\n",
      avcodec_get_name(codec_id),
      impl_name,
      width,
      height,
      fps,
      negotiated_10bit ? 10 : 8,
      hw ? hw_device_type_name(preferred_hw_device_type()) : "sw",
      (hw && zc) ? "+zero-copy" : ""
    );
    std::fflush(stderr);
    return 0;
  }

  bool VideoDecoder::publish_d3d11_frame(const AVFrame *src_frame) {
    if (src_frame == nullptr || src_frame->width <= 0 || src_frame->height <= 0 || src_frame->data[0] == nullptr) {
      return false;
    }

    bool frame_is_10bit = is_10bit_.load(std::memory_order_acquire);
    if (src_frame->hw_frames_ctx != nullptr && src_frame->hw_frames_ctx->data != nullptr) {
      const auto *hw_frames = reinterpret_cast<const AVHWFramesContext *>(src_frame->hw_frames_ctx->data);
      frame_is_10bit = (hw_frames->sw_format == AV_PIX_FMT_P010LE);
    }

    std::function<void()> callback;
    {
      std::lock_guard<std::mutex> lock(frame_mutex_);
      if (!latest_frame_.hw_frame) {
        latest_frame_.hw_frame.reset(av_frame_alloc());
      } else {
        av_frame_unref(latest_frame_.hw_frame.get());
      }
      if (!latest_frame_.hw_frame || av_frame_ref(latest_frame_.hw_frame.get(), src_frame) < 0) {
        latest_frame_.hw_frame.reset();
        return false;
      }

      latest_frame_.format = FramePixelFormat::D3D11;
      latest_frame_.width = src_frame->width;
      latest_frame_.height = src_frame->height;
      latest_frame_.y_pitch = 0;
      latest_frame_.uv_pitch = 0;
      latest_frame_.y_plane.clear();
      latest_frame_.u_or_uv_plane.clear();
      latest_frame_.v_plane.clear();
      latest_frame_.is_10bit = frame_is_10bit;
      latest_frame_.frame_index = next_frame_index_++;
      has_new_frame_ = true;
      callback = on_frame_ready_;
    }

    is_10bit_.store(frame_is_10bit, std::memory_order_release);
    active_width_.store(src_frame->width);
    active_height_.store(src_frame->height);
    if (callback) {
      callback();
    }
    return true;
  }

  bool VideoDecoder::publish_software_frame(const AVFrame *src_frame) {
    if (src_frame == nullptr || src_frame->width <= 0 || src_frame->height <= 0) {
      return false;
    }

    const auto src_fmt = static_cast<AVPixelFormat>(src_frame->format);
    const AVFrame *ready = src_frame;
    if (src_fmt != AV_PIX_FMT_P010LE && src_fmt != AV_PIX_FMT_NV12 && src_fmt != AV_PIX_FMT_YUV420P) {
      const AVPixelFormat target_fmt = is_high_bitdepth_pix_fmt(src_fmt) ? AV_PIX_FMT_P010LE : AV_PIX_FMT_NV12;
      sws_ctx_ = sws_getCachedContext(
        sws_ctx_,
        src_frame->width,
        src_frame->height,
        src_fmt,
        src_frame->width,
        src_frame->height,
        target_fmt,
        SWS_BILINEAR,
        nullptr,
        nullptr,
        nullptr
      );
      if (sws_ctx_ == nullptr) {
        return false;
      }

      if (converted_frame_->width != src_frame->width || converted_frame_->height != src_frame->height || converted_frame_->format != target_fmt) {
        av_frame_unref(converted_frame_);
        converted_frame_->format = target_fmt;
        converted_frame_->width = src_frame->width;
        converted_frame_->height = src_frame->height;
        if (av_frame_get_buffer(converted_frame_, 32) < 0) {
          return false;
        }
      }

      sws_scale(
        sws_ctx_,
        src_frame->data,
        src_frame->linesize,
        0,
        src_frame->height,
        converted_frame_->data,
        converted_frame_->linesize
      );
      ready = converted_frame_;
    }

    const int width = ready->width;
    const int height = ready->height;
    const int chroma_height = (height + 1) / 2;
    const bool frame_is_10bit = (ready->format == AV_PIX_FMT_P010LE);

    std::function<void()> callback;
    {
      std::lock_guard<std::mutex> lock(frame_mutex_);
      latest_frame_.hw_frame.reset();
      latest_frame_.width = width;
      latest_frame_.height = height;

      if (ready->format == AV_PIX_FMT_P010LE) {
        const int y_row_bytes = width * 2;
        const int uv_row_bytes = ((width + 1) / 2) * 4;
        latest_frame_.format = FramePixelFormat::P010;
        latest_frame_.y_pitch = y_row_bytes;
        latest_frame_.uv_pitch = uv_row_bytes;
        copy_plane_packed(ready->data[0], ready->linesize[0], y_row_bytes, height, latest_frame_.y_plane);
        copy_plane_packed(ready->data[1], ready->linesize[1], uv_row_bytes, chroma_height, latest_frame_.u_or_uv_plane);
        latest_frame_.v_plane.clear();
      } else if (ready->format == AV_PIX_FMT_NV12) {
        latest_frame_.format = FramePixelFormat::NV12;
        latest_frame_.y_pitch = width;
        latest_frame_.uv_pitch = width;
        copy_plane_packed(ready->data[0], ready->linesize[0], width, height, latest_frame_.y_plane);
        copy_plane_packed(ready->data[1], ready->linesize[1], width, chroma_height, latest_frame_.u_or_uv_plane);
        latest_frame_.v_plane.clear();
      } else {
        const int chroma_width = (width + 1) / 2;
        latest_frame_.format = FramePixelFormat::YUV420P;
        latest_frame_.y_pitch = width;
        latest_frame_.uv_pitch = chroma_width;
        copy_plane_packed(ready->data[0], ready->linesize[0], width, height, latest_frame_.y_plane);
        copy_plane_packed(ready->data[1], ready->linesize[1], chroma_width, chroma_height, latest_frame_.u_or_uv_plane);
        copy_plane_packed(ready->data[2], ready->linesize[2], chroma_width, chroma_height, latest_frame_.v_plane);
      }

      latest_frame_.is_10bit = frame_is_10bit;
      latest_frame_.frame_index = next_frame_index_++;
      has_new_frame_ = true;
      callback = on_frame_ready_;
    }

    is_10bit_.store(frame_is_10bit, std::memory_order_release);
    active_width_.store(width);
    active_height_.store(height);
    if (callback) {
      callback();
    }
    return true;
  }

  bool VideoDecoder::should_log_recovery_event(uint32_t &suppressed_out) {
    const auto now = std::chrono::steady_clock::now();
    if (last_recovery_log_time_ == std::chrono::steady_clock::time_point {} || now - last_recovery_log_time_ >= std::chrono::seconds(2)) {
      suppressed_out = suppressed_recovery_logs_;
      last_recovery_log_time_ = now;
      suppressed_recovery_logs_ = 0;
      return true;
    }
    ++suppressed_recovery_logs_;
    return false;
  }

  void VideoDecoder::execute_recovery_action(DecoderRecoveryAction action, const char *stage, int errnum) {
    if (action == DecoderRecoveryAction::None) {
      return;
    }

    const std::string err_str = errnum != 0 ? ffmpeg_error_string(errnum) : "no output frame";
    const char *mode_label = hw_active_.load(std::memory_order_acquire) ? "hw" : "sw";

    switch (action) {
      case DecoderRecoveryAction::FlushAndRequestIdr:
        {
          if (codec_ctx_ != nullptr) {
            avcodec_flush_buffers(codec_ctx_);
          }
          uint32_t suppressed = 0;
          if (should_log_recovery_event(suppressed)) {
            if (errnum == 0) {
              std::fprintf(
                stderr,
                "[decoder] %s %u consecutive decode units produced no output frame (stalls=%u%s%s); flushing buffers and requesting IDR\n",
                mode_label,
                DecoderRecoveryTracker::kZeroOutputIdrThreshold,
                recovery_.consecutive_zero_output_stalls,
                suppressed > 0 ? ", suppressed=" : "",
                suppressed > 0 ? std::to_string(suppressed).c_str() : ""
              );
            } else {
              std::fprintf(
                stderr,
                "[decoder] %s %s failed (%s) (errors=%u idr_errors=%u%s%s); flushing buffers and requesting IDR\n",
                mode_label,
                stage,
                err_str.c_str(),
                recovery_.consecutive_midstream_errors,
                recovery_.consecutive_idr_errors,
                suppressed > 0 ? ", suppressed=" : "",
                suppressed > 0 ? std::to_string(suppressed).c_str() : ""
              );
            }
            std::fflush(stderr);
          }
          break;
        }

      case DecoderRecoveryAction::ReopenHardware:
        {
          const uint32_t suppressed = suppressed_recovery_logs_;
          last_recovery_log_time_ = std::chrono::steady_clock::now();
          suppressed_recovery_logs_ = 0;
          std::fprintf(
            stderr,
            "[decoder] persistent mid-stream hw failure at %s (%s) (errors=%u idr_errors=%u stalls=%u%s%s); reopening hw decoder and requesting IDR\n",
            stage,
            err_str.c_str(),
            recovery_.consecutive_midstream_errors,
            recovery_.consecutive_idr_errors,
            recovery_.consecutive_zero_output_stalls,
            suppressed > 0 ? ", suppressed=" : "",
            suppressed > 0 ? std::to_string(suppressed).c_str() : ""
          );
          std::fflush(stderr);
          if (open_decoder(codec_id_, true) && hw_active_.load(std::memory_order_acquire)) {
            recovery_.on_hw_reopened();
          } else {
            recovery_.on_sw_fallback();
          }
          break;
        }

      case DecoderRecoveryAction::FallbackToSoftware:
        {
          const uint32_t suppressed = suppressed_recovery_logs_;
          last_recovery_log_time_ = std::chrono::steady_clock::now();
          suppressed_recovery_logs_ = 0;
          std::fprintf(
            stderr,
            "[decoder] hw %s failed (%s)%s%s; falling back to sw\n",
            stage,
            err_str.c_str(),
            suppressed > 0 ? " (suppressed=" : "",
            suppressed > 0 ? (std::to_string(suppressed) + ")").c_str() : ""
          );
          std::fflush(stderr);
          open_decoder(codec_id_, false);
          recovery_.on_sw_fallback();
          break;
        }

      case DecoderRecoveryAction::None:
        break;
    }
  }

  int VideoDecoder::submit_decode_unit(PDECODE_UNIT decode_unit) {
    std::lock_guard<std::mutex> lock(decode_mutex_);
    if (codec_ctx_ == nullptr || decode_unit == nullptr || decode_unit->fullLength <= 0) {
      return DR_OK;
    }

    uint64_t dropped_gap = 0;
    if (decode_unit->frameNumber > 0) {
      const uint32_t frame_num = static_cast<uint32_t>(decode_unit->frameNumber);
      if (has_last_frame_number_) {
        const uint32_t delta = frame_num - last_frame_number_;
        // Ignore out-of-order/duplicate frames where unsigned subtraction wraps past half-range.
        if (delta > 1 && delta < 0x80000000U) {
          dropped_gap = static_cast<uint64_t>(delta - 1);
          last_frame_number_ = frame_num;
        } else if (delta == 1) {
          last_frame_number_ = frame_num;
        }
      } else {
        last_frame_number_ = frame_num;
        has_last_frame_number_ = true;
      }
    }
    {
      std::lock_guard<std::mutex> stats_lock(stats_mutex_);
      stats_.received_frames += 1;
      stats_.received_bytes += static_cast<uint64_t>(decode_unit->fullLength);
      if (dropped_gap > 0) {
        stats_.dropped_frames += dropped_gap;
        stats_.total_dropped_frames += dropped_gap;
      }
      if (decode_unit->frameHostProcessingLatency > 0) {
        stats_.host_latency_sum_tenths_ms += decode_unit->frameHostProcessingLatency;
        stats_.host_latency_samples += 1;
      }
    }

    auto frame_start = std::chrono::steady_clock::now();

    const size_t full_len = static_cast<size_t>(decode_unit->fullLength);
    packet_buffer_.resize(full_len + AV_INPUT_BUFFER_PADDING_SIZE);
    size_t offset = 0;
    for (PLENTRY entry = decode_unit->bufferList; entry != nullptr; entry = entry->next) {
      if (entry->data == nullptr || entry->length <= 0) {
        continue;
      }
      const size_t chunk = static_cast<size_t>(entry->length);
      if (offset + chunk > full_len) {
        return DR_NEED_IDR;
      }
      std::memcpy(packet_buffer_.data() + offset, entry->data, chunk);
      offset += chunk;
    }
    std::memset(packet_buffer_.data() + offset, 0, AV_INPUT_BUFFER_PADDING_SIZE);

    const bool is_idr = (decode_unit->frameType == FRAME_TYPE_IDR);
    av_packet_unref(packet_);
    packet_->data = packet_buffer_.data();
    packet_->size = static_cast<int>(offset);
    packet_->pts = static_cast<int64_t>(decode_unit->presentationTimeUs);
    if (is_idr) {
      packet_->flags |= AV_PKT_FLAG_KEY;
    }

    const int send_err = avcodec_send_packet(codec_ctx_, packet_);
    if (send_err < 0) {
      const auto action = recovery_.on_decode_error(
        hw_active_.load(std::memory_order_acquire),
        has_decoded_hw_frame_,
        is_idr
      );
      execute_recovery_action(action, "avcodec_send_packet", send_err);
      return DR_NEED_IDR;
    }

    bool published_any = false;
    while (true) {
      av_frame_unref(frame_);
      const int recv_err = avcodec_receive_frame(codec_ctx_, frame_);
      if (recv_err == AVERROR(EAGAIN) || recv_err == AVERROR_EOF) {
        break;
      }
      if (recv_err < 0) {
        const auto action = recovery_.on_decode_error(
          hw_active_.load(std::memory_order_acquire),
          has_decoded_hw_frame_,
          is_idr
        );
        execute_recovery_action(action, "avcodec_receive_frame", recv_err);
        return DR_NEED_IDR;
      }

      bool published_frame = false;
      const AVFrame *software_frame = frame_;
      if (hw_active_.load(std::memory_order_acquire) && frame_->format == hw_pix_fmt_) {
        if (zero_copy_active_.load(std::memory_order_acquire) && frame_->format == AV_PIX_FMT_D3D11 && publish_d3d11_frame(frame_)) {
          has_decoded_hw_frame_ = true;
          published_frame = true;
        } else {
          if (zero_copy_active_.load(std::memory_order_acquire)) {
            disable_zero_copy_fallback();
          }
          av_frame_unref(sw_frame_);
          AVPixelFormat preferred_sw_fmt = AV_PIX_FMT_NONE;
          if (frame_->hw_frames_ctx != nullptr && frame_->hw_frames_ctx->data != nullptr) {
            const auto *hw_frames = reinterpret_cast<const AVHWFramesContext *>(frame_->hw_frames_ctx->data);
            if (hw_frames->sw_format == AV_PIX_FMT_P010LE || hw_frames->sw_format == AV_PIX_FMT_NV12) {
              preferred_sw_fmt = hw_frames->sw_format;
            }
          }
          sw_frame_->format = preferred_sw_fmt;
          int transfer_err = av_hwframe_transfer_data(sw_frame_, frame_, 0);
          if (transfer_err < 0 && preferred_sw_fmt != AV_PIX_FMT_NONE) {
            av_frame_unref(sw_frame_);
            sw_frame_->format = AV_PIX_FMT_NONE;
            transfer_err = av_hwframe_transfer_data(sw_frame_, frame_, 0);
          }
          if (transfer_err < 0) {
            const auto action = recovery_.on_decode_error(
              hw_active_.load(std::memory_order_acquire),
              has_decoded_hw_frame_,
              is_idr
            );
            execute_recovery_action(action, "av_hwframe_transfer_data", transfer_err);
            return DR_NEED_IDR;
          }
          has_decoded_hw_frame_ = true;
          software_frame = sw_frame_;
          published_frame = publish_software_frame(software_frame);
        }
      } else if (hw_active_.load(std::memory_order_acquire) && !has_decoded_hw_frame_) {
        // FFmpeg negotiated a software pixel format instead of the hardware surface; reopen
        // cleanly in multi-threaded software mode instead of staying pinned to 1 thread.
        std::fprintf(stderr, "[decoder] hw decoder produced software frame; reopening in multi-threaded sw mode\n");
        std::fflush(stderr);
        open_decoder(codec_id_, false);
        recovery_.on_sw_fallback();
        return DR_NEED_IDR;
      } else {
        published_frame = publish_software_frame(software_frame);
      }

      if (published_frame) {
        published_any = true;
        recovery_.on_frame_published();
        const auto now = std::chrono::steady_clock::now();
        const auto decode_us = std::chrono::duration_cast<std::chrono::microseconds>(now - frame_start).count();
        {
          std::lock_guard<std::mutex> stats_lock(stats_mutex_);
          stats_.decoded_frames += 1;
          if (decode_us >= 0) {
            stats_.decode_time_us_sum += static_cast<uint64_t>(decode_us);
            stats_.decode_time_samples += 1;
          }
        }
        frame_start = now;
      }
    }

    if (!published_any) {
      const auto action = recovery_.on_zero_output_unit(
        hw_active_.load(std::memory_order_acquire),
        has_decoded_hw_frame_
      );
      if (action != DecoderRecoveryAction::None) {
        execute_recovery_action(action, "zero-output stall", 0);
        return DR_NEED_IDR;
      }
    }

    return DR_OK;
  }

  void VideoDecoder::release_ffmpeg() {
    if (sws_ctx_ != nullptr) {
      sws_freeContext(sws_ctx_);
      sws_ctx_ = nullptr;
    }
    if (converted_frame_ != nullptr) {
      av_frame_free(&converted_frame_);
    }
    if (sw_frame_ != nullptr) {
      av_frame_free(&sw_frame_);
    }
    if (frame_ != nullptr) {
      av_frame_free(&frame_);
    }
    if (packet_ != nullptr) {
      av_packet_free(&packet_);
    }
    if (codec_ctx_ != nullptr) {
      avcodec_free_context(&codec_ctx_);
    }
    if (hw_device_ctx_ != nullptr) {
      av_buffer_unref(&hw_device_ctx_);
    }
    hw_active_.store(false, std::memory_order_release);
    zero_copy_active_.store(false, std::memory_order_release);
    hw_pix_fmt_ = AV_PIX_FMT_NONE;
    has_decoded_hw_frame_ = false;
  }

  void VideoDecoder::cleanup() {
    std::lock_guard<std::mutex> lock(decode_mutex_);
    {
      std::lock_guard<std::mutex> frame_lock(frame_mutex_);
      has_new_frame_ = false;
      latest_frame_ = DecodedFrame {};
    }
    release_ffmpeg();
    is_10bit_.store(false, std::memory_order_release);
    {
      std::lock_guard<std::mutex> stats_lock(stats_mutex_);
      stats_ = StatsAccumulator {};
    }
    last_frame_number_ = 0;
    has_last_frame_number_ = false;
    recovery_.reset();
    last_recovery_log_time_ = {};
    suppressed_recovery_logs_ = 0;
    packet_buffer_.clear();
    packet_buffer_.shrink_to_fit();
  }

  bool VideoDecoder::consume_latest_frame(DecodedFrame &out) {
    std::lock_guard<std::mutex> lock(frame_mutex_);
    if (!has_new_frame_) {
      return false;
    }
    std::swap(out, latest_frame_);
    has_new_frame_ = false;
    return true;
  }

  VideoDecodeStats VideoDecoder::take_stats() {
    StatsAccumulator cur;
    {
      std::lock_guard<std::mutex> stats_lock(stats_mutex_);
      cur = stats_;
      stats_.received_frames = 0;
      stats_.received_bytes = 0;
      stats_.decoded_frames = 0;
      stats_.dropped_frames = 0;
      stats_.host_latency_sum_tenths_ms = 0;
      stats_.host_latency_samples = 0;
      stats_.decode_time_us_sum = 0;
      stats_.decode_time_samples = 0;
    }

    VideoDecodeStats snap;
    snap.received_frames = cur.received_frames;
    snap.decoded_frames = cur.decoded_frames;
    snap.received_bytes = cur.received_bytes;
    snap.dropped_frames = cur.dropped_frames;
    snap.total_dropped_frames = cur.total_dropped_frames;
    if (cur.host_latency_samples > 0) {
      snap.host_latency_ms =
        static_cast<double>(cur.host_latency_sum_tenths_ms) / (10.0 * static_cast<double>(cur.host_latency_samples));
    }
    if (cur.decode_time_samples > 0) {
      snap.decode_latency_ms =
        static_cast<double>(cur.decode_time_us_sum) / (1000.0 * static_cast<double>(cur.decode_time_samples));
    }
    return snap;
  }

  bool VideoDecoder::supports_hardware_decode(int video_format) {
    const AVCodecID codec_id = moonlight_format_to_avcodec(video_format);
    const AVHWDeviceType hw_type = preferred_hw_device_type();
    if (codec_id == AV_CODEC_ID_NONE || hw_type == AV_HWDEVICE_TYPE_NONE) {
      return false;
    }
    const AVCodecHWConfig *hw_config = nullptr;
    find_preferred_decoder(codec_id, hw_type, &hw_config);
    if (hw_config == nullptr) {
      return false;
    }
    AVBufferRef *probe = nullptr;
    if (av_hwdevice_ctx_create(&probe, hw_type, nullptr, nullptr, 0) != 0) {
      return false;
    }
    av_buffer_unref(&probe);
    return true;
  }

  int VideoDecoder::active_width() const {
    return active_width_.load();
  }

  int VideoDecoder::active_height() const {
    return active_height_.load();
  }

  bool VideoDecoder::using_hardware() const {
    return hw_active_.load(std::memory_order_acquire);
  }

  bool VideoDecoder::using_zero_copy() const {
    return zero_copy_active_.load(std::memory_order_acquire);
  }

  bool VideoDecoder::is_10bit() const {
    return is_10bit_.load(std::memory_order_acquire);
  }

}  // namespace sidelantern::player
