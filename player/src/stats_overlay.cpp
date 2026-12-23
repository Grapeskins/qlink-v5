/**
 * @file player/src/stats_overlay.cpp
 * @brief Lightweight zero-dependency SDL3 bitmap-font performance overlay implementation.
 */

#include "stats_overlay.h"

#include <algorithm>
#include <array>
#include <cctype>
#include <cmath>
#include <cstdio>
#include <Limelight.h>

namespace sidelantern::player {

  namespace {

    constexpr int GLYPH_W = 5;
    constexpr int GLYPH_H = 7;
    constexpr int GLYPH_ADV = 6;
    constexpr int LINE_ADV = 10;

    /**
     * @brief Look up a 5x7 monochrome glyph bitmap (7 rows, bit 4 = leftmost pixel).
     *
     * @param ch ASCII character (lowercase letters are folded to uppercase).
     * @return 7-row bitmask array for `ch`.
     */
    std::array<uint8_t, GLYPH_H> glyph_rows(char ch) {
      const char c = static_cast<char>(std::toupper(static_cast<unsigned char>(ch)));
      switch (c) {
        case '0':
          return {0x0E, 0x11, 0x13, 0x15, 0x19, 0x11, 0x0E};
        case '1':
          return {0x04, 0x0C, 0x04, 0x04, 0x04, 0x04, 0x0E};
        case '2':
          return {0x0E, 0x11, 0x01, 0x06, 0x08, 0x10, 0x1F};
        case '3':
          return {0x1F, 0x02, 0x04, 0x02, 0x01, 0x11, 0x0E};
        case '4':
          return {0x02, 0x06, 0x0A, 0x12, 0x1F, 0x02, 0x02};
        case '5':
          return {0x1F, 0x10, 0x1E, 0x01, 0x01, 0x11, 0x0E};
        case '6':
          return {0x06, 0x08, 0x10, 0x1E, 0x11, 0x11, 0x0E};
        case '7':
          return {0x1F, 0x01, 0x02, 0x04, 0x08, 0x08, 0x08};
        case '8':
          return {0x0E, 0x11, 0x11, 0x0E, 0x11, 0x11, 0x0E};
        case '9':
          return {0x0E, 0x11, 0x11, 0x0F, 0x01, 0x02, 0x0C};
        case 'A':
          return {0x0E, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11};
        case 'B':
          return {0x1E, 0x11, 0x11, 0x1E, 0x11, 0x11, 0x1E};
        case 'C':
          return {0x0E, 0x11, 0x10, 0x10, 0x10, 0x11, 0x0E};
        case 'D':
          return {0x1C, 0x12, 0x11, 0x11, 0x11, 0x12, 0x1C};
        case 'E':
          return {0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x1F};
        case 'F':
          return {0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x10};
        case 'G':
          return {0x0E, 0x11, 0x10, 0x17, 0x11, 0x11, 0x0F};
        case 'H':
          return {0x11, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11};
        case 'I':
          return {0x0E, 0x04, 0x04, 0x04, 0x04, 0x04, 0x0E};
        case 'J':
          return {0x07, 0x02, 0x02, 0x02, 0x02, 0x12, 0x0C};
        case 'K':
          return {0x11, 0x12, 0x14, 0x18, 0x14, 0x12, 0x11};
        case 'L':
          return {0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x1F};
        case 'M':
          return {0x11, 0x1B, 0x15, 0x15, 0x11, 0x11, 0x11};
        case 'N':
          return {0x11, 0x19, 0x15, 0x13, 0x11, 0x11, 0x11};
        case 'O':
          return {0x0E, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E};
        case 'P':
          return {0x1E, 0x11, 0x11, 0x1E, 0x10, 0x10, 0x10};
        case 'Q':
          return {0x0E, 0x11, 0x11, 0x11, 0x15, 0x12, 0x0D};
        case 'R':
          return {0x1E, 0x11, 0x11, 0x1E, 0x14, 0x12, 0x11};
        case 'S':
          return {0x0F, 0x10, 0x10, 0x0E, 0x01, 0x01, 0x1E};
        case 'T':
          return {0x1F, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04};
        case 'U':
          return {0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E};
        case 'V':
          return {0x11, 0x11, 0x11, 0x11, 0x11, 0x0A, 0x04};
        case 'W':
          return {0x11, 0x11, 0x11, 0x15, 0x15, 0x1B, 0x11};
        case 'X':
          return {0x11, 0x11, 0x0A, 0x04, 0x0A, 0x11, 0x11};
        case 'Y':
          return {0x11, 0x11, 0x0A, 0x04, 0x04, 0x04, 0x04};
        case 'Z':
          return {0x1F, 0x01, 0x02, 0x04, 0x08, 0x10, 0x1F};
        case '.':
          return {0x00, 0x00, 0x00, 0x00, 0x00, 0x0C, 0x0C};
        case ',':
          return {0x00, 0x00, 0x00, 0x00, 0x06, 0x04, 0x08};
        case '%':
          return {0x19, 0x1A, 0x02, 0x04, 0x08, 0x0B, 0x13};
        case ':':
          return {0x00, 0x0C, 0x0C, 0x00, 0x0C, 0x0C, 0x00};
        case '/':
          return {0x01, 0x02, 0x02, 0x04, 0x08, 0x08, 0x10};
        case '-':
          return {0x00, 0x00, 0x00, 0x1F, 0x00, 0x00, 0x00};
        case '+':
          return {0x00, 0x04, 0x04, 0x1F, 0x04, 0x04, 0x00};
        case '(':
          return {0x02, 0x04, 0x08, 0x08, 0x08, 0x04, 0x02};
        case ')':
          return {0x08, 0x04, 0x02, 0x02, 0x02, 0x04, 0x08};
        default:
          return {0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00};
      }
    }

    /**
     * @brief Draw one ASCII string using scaled pixel rectangles on `renderer`.
     */
    void draw_text(SDL_Renderer *renderer, int x, int y, int scale, const std::string &text) {
      int cursor_x = x;
      for (const char ch : text) {
        if (ch != ' ') {
          const auto rows = glyph_rows(ch);
          for (int row = 0; row < GLYPH_H; ++row) {
            const uint8_t bits = rows[row];
            for (int col = 0; col < GLYPH_W; ++col) {
              if ((bits & (1u << (GLYPH_W - 1 - col))) != 0) {
                const SDL_FRect px {
                  static_cast<float>(cursor_x + col * scale),
                  static_cast<float>(y + row * scale),
                  static_cast<float>(scale),
                  static_cast<float>(scale),
                };
                SDL_RenderFillRect(renderer, &px);
              }
            }
          }
        }
        cursor_x += GLYPH_ADV * scale;
      }
    }

  }  // namespace

  std::string video_format_label(int video_format) {
    if ((video_format & VIDEO_FORMAT_MASK_H264) != 0) {
      return "H.264";
    }
    if ((video_format & VIDEO_FORMAT_MASK_H265) != 0) {
      return "HEVC";
    }
    if ((video_format & VIDEO_FORMAT_MASK_AV1) != 0) {
      return "AV1";
    }
    return "VIDEO";
  }

  std::vector<std::string> format_stats_overlay_lines(const OverlayMetrics &metrics) {
    char line1[128];
    std::snprintf(
      line1,
      sizeof(line1),
      "VIDEO  %dx%d  %.1f / %.1f FPS  Q:%d",
      metrics.width,
      metrics.height,
      metrics.rx_fps,
      metrics.dec_fps,
      std::max(0, metrics.pending_frames)
    );

    std::string codec_desc = metrics.codec_label.empty() ? "VIDEO" : metrics.codec_label;
    if (metrics.is_10bit) {
      codec_desc += " 10B";
    }
    if (metrics.hdr_active) {
      codec_desc += " HDR";
    }

    const char *decode_mode = "SW";
    if (metrics.hardware_decode) {
      decode_mode = metrics.zero_copy ? "HW ZERO-COPY" : "HW";
    }

    char line2[128];
    std::snprintf(
      line2,
      sizeof(line2),
      "CODEC  %s (%s)  %.1f MBPS",
      codec_desc.c_str(),
      decode_mode,
      metrics.bitrate_mbps
    );

    const double clamped_loss = std::clamp(metrics.frame_loss_pct, 0.0, 100.0);
    char line3[128];
    std::snprintf(
      line3,
      sizeof(line3),
      "NET    RTT %u +/-%u MS  LOSS %.1f%% (DROP %llu)",
      static_cast<unsigned int>(metrics.rtt_ms),
      static_cast<unsigned int>(metrics.rtt_variance_ms),
      clamped_loss,
      static_cast<unsigned long long>(metrics.total_dropped_frames)
    );

    char line4[128];
    if (metrics.stall_detected) {
      std::snprintf(
        line4,
        sizeof(line4),
        "RTP    %.0f PKT/S  FEC %.0f/S  STALL",
        std::max(0.0, metrics.rtp_video_pps),
        std::max(0.0, metrics.rtp_fec_pps)
      );
    } else {
      std::snprintf(
        line4,
        sizeof(line4),
        "RTP    %.0f PKT/S  FEC %.0f/S",
        std::max(0.0, metrics.rtp_video_pps),
        std::max(0.0, metrics.rtp_fec_pps)
      );
    }

    char host_buf[32];
    if (metrics.host_latency_ms >= 0.0) {
      std::snprintf(host_buf, sizeof(host_buf), "%.1f MS", metrics.host_latency_ms);
    } else {
      std::snprintf(host_buf, sizeof(host_buf), "--");
    }

    char line5[128];
    std::snprintf(
      line5,
      sizeof(line5),
      "LAT    HOST %s  DEC %.1f MS  REND %.1f MS",
      host_buf,
      std::max(0.0, metrics.decode_latency_ms),
      std::max(0.0, metrics.render_latency_ms)
    );

    return {
      std::string(line1),
      std::string(line2),
      std::string(line3),
      std::string(line4),
      std::string(line5),
      "HUD    CTRL+ALT+SHIFT+S TOGGLE",
    };
  }

  void render_stats_overlay(SDL_Renderer *renderer, int output_w, int output_h, const OverlayMetrics &metrics) {
    if (renderer == nullptr || output_w <= 0 || output_h <= 0) {
      return;
    }

    const auto lines = format_stats_overlay_lines(metrics);
    if (lines.empty()) {
      return;
    }

    size_t max_chars = 0;
    for (const auto &line : lines) {
      max_chars = std::max(max_chars, line.size());
    }

    const int max_scale = (output_h >= 1440) ? 3 : 2;
    int scale = 1;
    for (int candidate = max_scale; candidate >= 1; --candidate) {
      const int req_w = (static_cast<int>(max_chars) * GLYPH_ADV + 20 + 24) * candidate;
      const int req_h = (((static_cast<int>(lines.size()) - 1) * LINE_ADV + GLYPH_H) + 16 + 24) * candidate;
      if (req_w <= output_w && req_h <= output_h) {
        scale = candidate;
        break;
      }
    }

    const int pad_x = 10 * scale;
    const int pad_y = 8 * scale;
    const int margin = 12 * scale;
    const int content_w = static_cast<int>(max_chars) * GLYPH_ADV * scale;
    const int content_h = (static_cast<int>(lines.size()) - 1) * LINE_ADV * scale + GLYPH_H * scale;
    const int panel_w = std::min(content_w + pad_x * 2, std::max(0, output_w - margin * 2));
    const int panel_h = std::min(content_h + pad_y * 2, std::max(0, output_h - margin * 2));
    if (panel_w <= 0 || panel_h <= 0) {
      return;
    }
    const int panel_x = metrics.anchor_top_left
      ? margin
      : std::max(margin, output_w - margin - panel_w);
    const int panel_y = std::min(margin + std::max(0, metrics.top_offset), std::max(margin, output_h - margin - panel_h));
    const SDL_FRect panel {
      static_cast<float>(panel_x),
      static_cast<float>(panel_y),
      static_cast<float>(panel_w),
      static_cast<float>(panel_h),
    };
    const SDL_Rect panel_clip {
      panel_x,
      panel_y,
      panel_w,
      panel_h,
    };

    SDL_BlendMode prev_blend = SDL_BLENDMODE_NONE;
    SDL_GetRenderDrawBlendMode(renderer, &prev_blend);
    SDL_SetRenderDrawBlendMode(renderer, SDL_BLENDMODE_BLEND);

    SDL_SetRenderDrawColor(renderer, 14, 18, 22, 196);
    SDL_RenderFillRect(renderer, &panel);

    SDL_SetRenderDrawColor(renderer, 255, 255, 255, 52);
    SDL_RenderRect(renderer, &panel);

    const bool had_clip = SDL_RenderClipEnabled(renderer);
    SDL_Rect prev_clip {};
    if (had_clip) {
      SDL_GetRenderClipRect(renderer, &prev_clip);
    }
    SDL_SetRenderClipRect(renderer, &panel_clip);

    const bool loss_alert = metrics.frame_loss_pct >= 1.0 || metrics.stall_detected;
    int y = panel_y + pad_y;
    for (size_t i = 0; i < lines.size(); ++i) {
      if (i + 1 == lines.size()) {
        SDL_SetRenderDrawColor(renderer, 176, 194, 206, 215);
      } else if (loss_alert && (i == 2 || i == 3)) {
        SDL_SetRenderDrawColor(renderer, 255, 196, 92, 248);
      } else {
        SDL_SetRenderDrawColor(renderer, 236, 245, 240, 245);
      }
      draw_text(renderer, panel_x + pad_x, y, scale, lines[i]);
      y += LINE_ADV * scale;
    }

    SDL_SetRenderClipRect(renderer, had_clip ? &prev_clip : nullptr);
    SDL_SetRenderDrawBlendMode(renderer, prev_blend);
  }

  SDL_FRect render_mic_hud_pill(SDL_Renderer *renderer, int output_w, int output_h, const MicStatusSnapshot &status) {
    if (renderer == nullptr || output_w <= 0 || output_h <= 0 || !status.supported) {
      return SDL_FRect {0.0f, 0.0f, 0.0f, 0.0f};
    }

    std::string label;
    uint8_t bg_r = 16, bg_g = 20, bg_b = 26, bg_a = 178;
    uint8_t border_r = 255, border_g = 255, border_b = 255, border_a = 56;
    uint8_t fg_r = 218, fg_g = 228, fg_b = 236, fg_a = 235;

    switch (status.ui_state) {
      case MicUiState::Unavailable:
        return SDL_FRect {0.0f, 0.0f, 0.0f, 0.0f};
      case MicUiState::Disabled:
        label = "MIC OFF";
        fg_r = 154;
        fg_g = 166;
        fg_b = 178;
        break;
      case MicUiState::Muted:
        label = "MIC MUTED";
        bg_r = 56;
        bg_g = 38;
        bg_b = 12;
        bg_a = 210;
        border_r = 255;
        border_g = 186;
        border_b = 64;
        border_a = 180;
        fg_r = 255;
        fg_g = 214;
        fg_b = 120;
        break;
      case MicUiState::Error:
        label = "MIC ERR";
        bg_r = 68;
        bg_g = 18;
        bg_b = 18;
        bg_a = 216;
        border_r = 248;
        border_g = 96;
        border_b = 96;
        border_a = 195;
        fg_r = 255;
        fg_g = 186;
        fg_b = 186;
        break;
      case MicUiState::DemandedActive:
        label = status.first_auto_banner ? "MIC LIVE (CTRL+ALT+SHIFT+M)" : "MIC LIVE";
        bg_r = 14;
        bg_g = 48;
        bg_b = 30;
        bg_a = 214;
        border_r = 68;
        border_g = 214;
        border_b = 132;
        border_a = 195;
        fg_r = 184;
        fg_g = 255;
        fg_b = 212;
        break;
      case MicUiState::ManualActive:
        label = "MIC ON";
        bg_r = 16;
        bg_g = 44;
        bg_b = 58;
        bg_a = 214;
        border_r = 86;
        border_g = 196;
        border_b = 255;
        border_a = 195;
        fg_r = 200;
        fg_g = 240;
        fg_b = 255;
        break;
      case MicUiState::Idle:
        if (!status.driver_ready) {
          label = "MIC NO DRV";
        } else if (status.mode == MicMode::Manual) {
          label = "MIC MANUAL";
        } else {
          label = "MIC AUTO";
        }
        break;
    }

    const int scale = (output_h >= 1440) ? 3 : 2;
    const int margin = 12 * scale;
    const int pad_x = 8 * scale;
    const int pad_y = 5 * scale;
    const int dot_size = 4 * scale;
    const int dot_w = status.capturing ? (dot_size + 4 * scale) : 0;
    const int meter_bars = status.capturing ? 5 : 0;
    const int meter_w = meter_bars > 0 ? (meter_bars * 3 + (meter_bars - 1) * 2 + 6) * scale : 0;
    const int text_w = static_cast<int>(label.size()) * GLYPH_ADV * scale;
    const int pill_w = std::min(dot_w + text_w + meter_w + pad_x * 2, std::max(0, output_w - margin * 2));
    const int pill_h = GLYPH_H * scale + pad_y * 2;
    if (pill_w <= 0 || pill_h <= 0) {
      return SDL_FRect {0.0f, 0.0f, 0.0f, 0.0f};
    }

    const SDL_FRect pill {
      static_cast<float>(output_w - margin - pill_w),
      static_cast<float>(margin),
      static_cast<float>(pill_w),
      static_cast<float>(pill_h),
    };

    SDL_BlendMode prev_blend = SDL_BLENDMODE_NONE;
    SDL_GetRenderDrawBlendMode(renderer, &prev_blend);
    SDL_SetRenderDrawBlendMode(renderer, SDL_BLENDMODE_BLEND);

    SDL_SetRenderDrawColor(renderer, bg_r, bg_g, bg_b, bg_a);
    SDL_RenderFillRect(renderer, &pill);
    SDL_SetRenderDrawColor(renderer, border_r, border_g, border_b, border_a);
    SDL_RenderRect(renderer, &pill);

    const int dot_y = margin + (pill_h - dot_size) / 2;
    if (status.capturing) {
      SDL_SetRenderDrawColor(renderer, 74, 232, 138, 245);
      const SDL_FRect dot {static_cast<float>(pill.x + pad_x), static_cast<float>(dot_y), static_cast<float>(dot_size), static_cast<float>(dot_size)};
      SDL_RenderFillRect(renderer, &dot);
    }

    const int text_x = static_cast<int>(pill.x) + pad_x + dot_w;
    SDL_SetRenderDrawColor(renderer, fg_r, fg_g, fg_b, fg_a);
    draw_text(renderer, text_x, margin + pad_y, scale, label);

    if (meter_bars > 0) {
      const int meter_x = text_x + text_w + 6 * scale;
      const int active_bars = static_cast<int>(std::lround(std::clamp(status.input_level, 0.0f, 1.0f) * static_cast<float>(meter_bars)));
      for (int b = 0; b < meter_bars; ++b) {
        const int bar_h = (3 + b) * scale;
        const int bar_x = meter_x + b * 5 * scale;
        const int bar_y = margin + pad_y + (GLYPH_H * scale - bar_h);
        if (b < active_bars) {
          SDL_SetRenderDrawColor(renderer, 90, 245, 150, 250);
        } else {
          SDL_SetRenderDrawColor(renderer, 120, 150, 140, 110);
        }
        const SDL_FRect bar {static_cast<float>(bar_x), static_cast<float>(bar_y), static_cast<float>(3 * scale), static_cast<float>(bar_h)};
        SDL_RenderFillRect(renderer, &bar);
      }
    }

    SDL_SetRenderDrawBlendMode(renderer, prev_blend);
    return pill;
  }

  void render_transfer_toast(SDL_Renderer *renderer, int output_w, int output_h, const TransferToast &toast) {
    if (renderer == nullptr || output_w <= 0 || output_h <= 0 || !toast.visible || toast.text.empty()) {
      return;
    }

    const int scale = (output_h >= 1440) ? 3 : 2;
    const int margin = 14 * scale;
    const int pad_x = 10 * scale;
    const int pad_y = 7 * scale;
    const bool has_bar = toast.percent >= 0 && toast.percent <= 100;
    const int bar_h = has_bar ? (4 * scale) : 0;
    const int bar_gap = has_bar ? (5 * scale) : 0;

    std::string label = toast.text;
    if (label.size() > 48) {
      label.resize(45);
      label += "...";
    }

    const int text_w = static_cast<int>(label.size()) * GLYPH_ADV * scale;
    const int min_bar_w = has_bar ? (120 * scale) : 0;
    const int content_w = std::max(text_w, min_bar_w);
    const int panel_w = std::min(content_w + pad_x * 2, std::max(0, output_w - margin * 2));
    const int panel_h = GLYPH_H * scale + bar_gap + bar_h + pad_y * 2;
    if (panel_w <= 0 || panel_h <= 0) {
      return;
    }

    const int panel_x = std::max(margin, output_w - margin - panel_w);
    const int panel_y = std::max(margin, output_h - margin - panel_h);
    const SDL_FRect panel {
      static_cast<float>(panel_x),
      static_cast<float>(panel_y),
      static_cast<float>(panel_w),
      static_cast<float>(panel_h),
    };

    SDL_BlendMode prev_blend = SDL_BLENDMODE_NONE;
    SDL_GetRenderDrawBlendMode(renderer, &prev_blend);
    SDL_SetRenderDrawBlendMode(renderer, SDL_BLENDMODE_BLEND);

    SDL_SetRenderDrawColor(renderer, 12, 24, 34, 218);
    SDL_RenderFillRect(renderer, &panel);
    SDL_SetRenderDrawColor(renderer, 56, 189, 248, 190);
    SDL_RenderRect(renderer, &panel);

    SDL_SetRenderDrawColor(renderer, 224, 246, 255, 248);
    draw_text(renderer, panel_x + pad_x, panel_y + pad_y, scale, label);

    if (has_bar) {
      const int bar_x = panel_x + pad_x;
      const int bar_y = panel_y + pad_y + GLYPH_H * scale + bar_gap;
      const int bar_w = std::max(0, panel_w - pad_x * 2);
      const SDL_FRect track {
        static_cast<float>(bar_x),
        static_cast<float>(bar_y),
        static_cast<float>(bar_w),
        static_cast<float>(bar_h),
      };
      SDL_SetRenderDrawColor(renderer, 255, 255, 255, 48);
      SDL_RenderFillRect(renderer, &track);

      const int fill_w = (bar_w * std::clamp(toast.percent, 0, 100)) / 100;
      if (fill_w > 0) {
        const SDL_FRect fill {
          static_cast<float>(bar_x),
          static_cast<float>(bar_y),
          static_cast<float>(fill_w),
          static_cast<float>(bar_h),
        };
        SDL_SetRenderDrawColor(renderer, 56, 189, 248, 245);
        SDL_RenderFillRect(renderer, &fill);
      }
    }

    SDL_SetRenderDrawBlendMode(renderer, prev_blend);
  }

}  // namespace sidelantern::player
