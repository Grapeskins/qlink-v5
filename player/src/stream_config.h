/**
 * @file player/src/stream_config.h
 * @brief Conversion from IPC StartCommand into moonlight-common-c stream/server structures.
 */
#pragma once

#include "ipc.h"

#include <Limelight.h>
#include <string>

namespace sidelantern::player {

  constexpr int kLanPacketSize = 1392;  ///< Default RTP packet payload size for direct LAN streams.
  constexpr int kWanPacketSize = 1360;  ///< Default RTP packet payload size for direct public WAN streams (fits 1492B PPPoE MTU).
  constexpr int kOverlayPacketSize = 1200;  ///< Default RTP packet payload size for EasyTier overlay streams.
  constexpr int kRemotePacketSize = 1024;  ///< Safe RTP packet payload size for Tailscale/loopback-unknown streams (fits 1280B WireGuard MTU).

  /**
   * @brief Determine whether a `StartCommand` targets a remote / Tailscale transport path.
   *
   * Explicit `"tailscale"` / `"remote"` routes return `true`, and explicit `"lan"` / `"local"` routes
   * return `false`. For `"auto"` / `"manual"` routes, loopback proxy targets (`127.0.0.0/8`, `::1`,
   * `localhost`), Tailscale addresses (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`), and public WAN hosts
   * are treated as remote so `moonlight-common-c` does not misclassify loopback proxies as LAN.
   *
   * @param cmd Start command describing the target host and route.
   * @return `true` if the stream should use `STREAM_CFG_REMOTE` and remote MTU packet sizing.
   */
  bool is_remote_stream_route(const StartCommand &cmd);

  /**
   * @brief Compute the `STREAM_CONFIGURATION.supportedVideoFormats` bitmask for the chosen codec and HDR mode.
   *
   * When `hdr` is `true`, 10-bit profiles (`VIDEO_FORMAT_H265_MAIN10` and optionally `VIDEO_FORMAT_AV1_MAIN10`)
   * are enabled alongside SDR fallbacks for `"auto"`, `"hevc"`, `"h265"`, and `"av1"`. Explicit `"h264"`
   * remains H.264 8-bit since H.264 does not support HDR10.
   *
   * When `hdr` is `false` and `codec` is `"auto"`, HEVC (`VIDEO_FORMAT_H265`) is enabled alongside H.264
   * whenever `server_codec_mode_support` advertises HEVC capability (`SCM_MASK_HEVC`); otherwise H.264 is used.
   *
   * @param codec Preferred codec name (`"h264"`, `"hevc"`, `"h265"`, `"av1"`, or `"auto"`).
   * @param server_codec_mode_support Bitmask from host `/serverinfo` `ServerCodecModeSupport`.
   * @param hdr `true` to negotiate 10-bit HDR10 profiles when compatible with `codec`.
   * @return Bitmask of `VIDEO_FORMAT_*` flags for `moonlight-common-c`.
   */
  int select_supported_video_formats(const std::string &codec, int server_codec_mode_support, bool hdr = false);

  /**
   * @brief Populate a `moonlight-common-c` `STREAM_CONFIGURATION` from a validated `StartCommand`.
   *
   * Copies the 16-byte AES remote input key and encodes `ri_key_id` big-endian into the first
   * 4 bytes of `remoteInputAesIv`.
   *
   * @param cmd Validated start command.
   * @param config Output stream configuration struct.
   */
  void populate_stream_configuration(const StartCommand &cmd, STREAM_CONFIGURATION &config);

  /**
   * @brief Populate a `moonlight-common-c` `SERVER_INFORMATION` from a `StartCommand`.
   *
   * The string pointers inside `info` borrow memory owned by `cmd`, so `cmd` must outlive
   * the `LiStartConnection` call.
   *
   * @param cmd Validated start command whose strings remain alive.
   * @param info Output server information struct.
   */
  void populate_server_information(const StartCommand &cmd, SERVER_INFORMATION &info);

}  // namespace sidelantern::player
