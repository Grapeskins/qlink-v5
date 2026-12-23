/**
 * @file player/src/stats_overlay.h
 * @brief Lightweight zero-dependency SDL3 bitmap-font performance overlay for sidelantern-player.
 */
#pragma once

#include "mic_forwarder.h"

#include <cstdint>
#include <SDL3/SDL.h>
#include <string>
#include <vector>

namespace sidelantern::player {

  /**
   * @brief Snapshot of live stream metrics rendered by the performance overlay.
   */
  struct OverlayMetrics {
    int width = 0;  ///< Active video frame width in pixels.
    int height = 0;  ///< Active video frame height in pixels.
    double rx_fps = 0.0;  ///< Received frames per second.
    double dec_fps = 0.0;  ///< Decoded frames per second.
    int pending_frames = 0;  ///< Pending video frames queued in moonlight-common-c.
    uint32_t rtt_ms = 0;  ///< Estimated ENet round-trip time in milliseconds.
    uint32_t rtt_variance_ms = 0;  ///< Estimated ENet RTT jitter/variance in milliseconds.
    double bitrate_mbps = 0.0;  ///< Measured incoming video bitrate in Mbps (or target fallback).
    double frame_loss_pct = 0.0;  ///< Frame loss percentage over the latest stats interval.
    uint64_t total_dropped_frames = 0;  ///< Cumulative network-dropped frames in the session.
    double rtp_video_pps = 0.0;  ///< Incoming RTP video packets per second.
    double rtp_fec_pps = 0.0;  ///< Incoming RTP FEC parity packets per second.
    bool stall_detected = false;  ///< `true` when RTP video packets arrived with zero assembled frames.
    double host_latency_ms = -1.0;  ///< Average host capture/encode latency in ms (`< 0` if unavailable).
    double decode_latency_ms = 0.0;  ///< Average client decode + transfer latency in ms.
    double render_latency_ms = 0.0;  ///< Average client texture upload + draw latency in ms (excluding VSync).
    std::string codec_label = "H.264";  ///< Active codec display label (`H.264`, `HEVC`, `AV1`).
    bool hardware_decode = false;  ///< `true` when hardware decoding is active.
    bool zero_copy = false;  ///< `true` when GPU zero-copy D3D11 rendering is active.
    bool hdr_active = false;  ///< `true` when host HDR10 output mode is active.
    bool is_10bit = false;  ///< `true` when decoding a 10-bit (P010) video stream.
    bool anchor_top_left = false;  ///< `false` (default) anchors HUD to top-right; `true` anchors to top-left.
    int top_offset = 0;  ///< Optional vertical pixel offset to avoid overlapping top-right pills.
  };

  /**
   * @brief Map a `moonlight-common-c` `VIDEO_FORMAT_*` constant to a concise HUD codec label.
   *
   * @param video_format Negotiated `VIDEO_FORMAT_*` value.
   * @return Human-readable codec string (`"H.264"`, `"HEVC"`, `"AV1"`, or `"VIDEO"`).
   */
  std::string video_format_label(int video_format);

  /**
   * @brief Format live metrics into concise uppercase ASCII lines for the HUD overlay.
   *
   * @param metrics Current performance metrics snapshot.
   * @return Ordered lines rendered top-to-bottom in the overlay box.
   */
  std::vector<std::string> format_stats_overlay_lines(const OverlayMetrics &metrics);

  /**
   * @brief Render the semi-transparent performance overlay onto the active SDL3 renderer.
   *
   * Must be invoked on the main thread before `SDL_RenderPresent`.
   *
   * @param renderer Active SDL3 renderer.
   * @param output_w Current renderer output width in pixels.
   * @param output_h Current renderer output height in pixels.
   * @param metrics Current performance metrics snapshot.
   */
  void render_stats_overlay(SDL_Renderer *renderer, int output_w, int output_h, const OverlayMetrics &metrics);

  /**
   * @brief Render the compact top-right microphone status pill when the host supports `/sidelantern/v1/mic`.
   *
   * @param renderer Active SDL3 renderer.
   * @param output_w Current renderer output width in pixels.
   * @param output_h Current renderer output height in pixels.
   * @param status Current microphone forwarder snapshot.
   * @return Rendered pill bounds in renderer output coordinates (empty rect when hidden).
   */
  SDL_FRect render_mic_hud_pill(SDL_Renderer *renderer, int output_w, int output_h, const MicStatusSnapshot &status);

  /**
   * @brief On-screen drag-and-drop file transfer progress toast rendered in the bottom-right corner.
   */
  struct TransferToast {
    bool visible = false;  ///< Whether the toast should be drawn.
    std::string text;  ///< Concise ASCII status label (e.g. "SENDING 1/2 (45%)").
    int percent = -1;  ///< Progress percentage `[0, 100]`, or `-1` when indeterminate.
  };

  /**
   * @brief Render the semi-transparent drag-and-drop transfer progress toast.
   *
   * @param renderer Active SDL3 renderer.
   * @param output_w Current renderer output width in pixels.
   * @param output_h Current renderer output height in pixels.
   * @param toast Current transfer toast snapshot.
   */
  void render_transfer_toast(SDL_Renderer *renderer, int output_w, int output_h, const TransferToast &toast);

}  // namespace sidelantern::player
