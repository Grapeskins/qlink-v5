/**
 * @file player/src/stream_config.cpp
 * @brief Builders for moonlight-common-c STREAM_CONFIGURATION and SERVER_INFORMATION.
 */
#include "stream_config.h"

#include <algorithm>
#include <array>
#include <cctype>
#include <cstring>

namespace sidelantern::player {

  namespace {

    /**
     * @brief Trim ASCII whitespace and optional IPv6 brackets from an address string.
     *
     * @param raw Input address or hostname.
     * @return Lowercase trimmed address string.
     */
    std::string normalize_address(const std::string &raw) {
      size_t start = 0;
      size_t end = raw.size();
      while (start < end && std::isspace(static_cast<unsigned char>(raw[start])) != 0) {
        ++start;
      }
      while (end > start && std::isspace(static_cast<unsigned char>(raw[end - 1])) != 0) {
        --end;
      }
      std::string out = raw.substr(start, end - start);
      if (out.size() >= 2 && out.front() == '[' && out.back() == ']') {
        out = out.substr(1, out.size() - 2);
      }
      std::transform(
        out.begin(),
        out.end(),
        out.begin(),
        [](unsigned char ch) {
          return static_cast<char>(std::tolower(ch));
        }
      );
      return out;
    }

    /**
     * @brief Parse a dotted-quad IPv4 literal into four octets.
     *
     * @param addr Normalized address string.
     * @param octets Output array of four octet values on success.
     * @return `true` if `addr` is a valid IPv4 literal, `false` otherwise.
     */
    bool parse_ipv4(const std::string &addr, std::array<int, 4> &octets) {
      size_t pos = 0;
      for (int i = 0; i < 4; ++i) {
        if (pos >= addr.size()) {
          return false;
        }
        int value = 0;
        int digits = 0;
        while (pos < addr.size() && addr[pos] >= '0' && addr[pos] <= '9') {
          value = value * 10 + (addr[pos] - '0');
          if (value > 255) {
            return false;
          }
          ++pos;
          ++digits;
        }
        if (digits == 0) {
          return false;
        }
        octets[static_cast<size_t>(i)] = value;
        if (i < 3) {
          if (pos >= addr.size() || addr[pos] != '.') {
            return false;
          }
          ++pos;
        }
      }
      return pos == addr.size();
    }

    /**
     * @brief Report whether a normalized host string is a loopback address.
     *
     * @param addr Normalized lowercase host address.
     * @return `true` for `127.0.0.0/8`, `::1`, or `localhost`.
     */
    bool is_loopback_address(const std::string &addr) {
      if (addr == "localhost" || addr == "::1") {
        return true;
      }
      std::array<int, 4> octets {};
      return parse_ipv4(addr, octets) && octets[0] == 127;
    }

    /**
     * @brief Report whether a normalized host string belongs to Tailscale's CGNAT or ULA ranges.
     *
     * @param addr Normalized lowercase host address.
     * @return `true` for `100.64.0.0/10` or `fd7a:115c:a1e0::/48`.
     */
    bool is_tailscale_address(const std::string &addr) {
      if (addr.rfind("fd7a:115c:a1e0:", 0) == 0) {
        return true;
      }
      std::array<int, 4> octets {};
      return parse_ipv4(addr, octets) && octets[0] == 100 && octets[1] >= 64 && octets[1] <= 127;
    }

    /**
     * @brief Report whether a normalized host string belongs to EasyTier's overlay subnet (`10.126.126.0/24`).
     *
     * @param addr Normalized lowercase host address.
     * @return `true` for `10.126.126.0/24`.
     */
    bool is_easytier_address(const std::string &addr) {
      std::array<int, 4> octets {};
      return parse_ipv4(addr, octets) && octets[0] == 10 && octets[1] == 126 && octets[2] == 126;
    }

    /**
     * @brief Report whether a normalized host string is a private RFC1918 or link-local LAN IPv4 address.
     *
     * Excludes EasyTier's `10.126.126.0/24` virtual subnet.
     *
     * @param addr Normalized lowercase host address.
     * @return `true` for `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, or `169.254.0.0/16`.
     */
    bool is_rfc1918_lan_address(const std::string &addr) {
      if (is_easytier_address(addr)) {
        return false;
      }
      std::array<int, 4> octets {};
      if (!parse_ipv4(addr, octets)) {
        return false;
      }
      if (octets[0] == 10) {
        return true;
      }
      if (octets[0] == 172 && octets[1] >= 16 && octets[1] <= 31) {
        return true;
      }
      if (octets[0] == 192 && octets[1] == 168) {
        return true;
      }
      if (octets[0] == 169 && octets[1] == 254) {
        return true;
      }
      return false;
    }

    int resolve_default_packet_size(const StartCommand &cmd) {
      std::string route = cmd.route;
      std::transform(
        route.begin(),
        route.end(),
        route.begin(),
        [](unsigned char ch) {
          return static_cast<char>(std::tolower(ch));
        }
      );

      if (route == "tailscale") {
        return kRemotePacketSize;
      }
      if (route == "remote" || route == "overlay" || route.rfind("mesh:", 0) == 0) {
        return kOverlayPacketSize;
      }
      if (route == "wan") {
        return kWanPacketSize;
      }
      if (route == "lan" || route == "local") {
        return kLanPacketSize;
      }

      const std::string addr = normalize_address(cmd.host_address);
      if (is_tailscale_address(addr) || is_loopback_address(addr)) {
        return kRemotePacketSize;
      }
      if (is_easytier_address(addr)) {
        return kOverlayPacketSize;
      }
      if (is_rfc1918_lan_address(addr)) {
        return kLanPacketSize;
      }
      return kWanPacketSize;
    }

  }  // namespace

  bool is_remote_stream_route(const StartCommand &cmd) {
    std::string route = cmd.route;
    std::transform(
      route.begin(),
      route.end(),
      route.begin(),
      [](unsigned char ch) {
        return static_cast<char>(std::tolower(ch));
      }
    );

    if (route == "tailscale" || route == "remote" || route == "overlay" || route == "wan" || route.rfind("mesh:", 0) == 0) {
      return true;
    }
    if (route == "lan" || route == "local") {
      return false;
    }

    const std::string addr = normalize_address(cmd.host_address);
    if (is_loopback_address(addr) || is_tailscale_address(addr) || is_easytier_address(addr)) {
      return true;
    }
    return !is_rfc1918_lan_address(addr);
  }

  int select_supported_video_formats(const std::string &codec, int server_codec_mode_support, bool hdr) {
    std::string normalized = codec;
    std::transform(
      normalized.begin(),
      normalized.end(),
      normalized.begin(),
      [](unsigned char ch) {
        return static_cast<char>(std::tolower(ch));
      }
    );

    if (normalized == "h264") {
      return VIDEO_FORMAT_H264;
    }
    if (normalized == "hevc" || normalized == "h265") {
      if (hdr) {
        return VIDEO_FORMAT_H265_MAIN10 | VIDEO_FORMAT_H265 | VIDEO_FORMAT_H264;
      }
      return VIDEO_FORMAT_H265;
    }
    if (normalized == "av1") {
      if (hdr) {
        return VIDEO_FORMAT_AV1_MAIN10 | VIDEO_FORMAT_AV1_MAIN8 | VIDEO_FORMAT_H265_MAIN10 | VIDEO_FORMAT_H265 | VIDEO_FORMAT_H264;
      }
      return VIDEO_FORMAT_AV1_MAIN8;
    }

    if (hdr) {
      int formats = VIDEO_FORMAT_H265_MAIN10 | VIDEO_FORMAT_H265 | VIDEO_FORMAT_H264;
      if ((server_codec_mode_support & SCM_AV1_MAIN10) != 0) {
        formats |= VIDEO_FORMAT_AV1_MAIN10;
      }
      return formats;
    }

    // "auto" SDR: prefer HEVC when advertised by host, with H.264 fallback.
    if ((server_codec_mode_support & SCM_MASK_HEVC) != 0) {
      return VIDEO_FORMAT_H265 | VIDEO_FORMAT_H264;
    }
    return VIDEO_FORMAT_H264;
  }

  void populate_stream_configuration(const StartCommand &cmd, STREAM_CONFIGURATION &config) {
    LiInitializeStreamConfiguration(&config);
    config.width = cmd.width;
    config.height = cmd.height;
    config.fps = cmd.fps;
    config.bitrate = cmd.bitrate_kbps;
    const bool remote = is_remote_stream_route(cmd);
    const int default_pkt_size = resolve_default_packet_size(cmd);
    config.streamingRemotely = remote ? STREAM_CFG_REMOTE : STREAM_CFG_LOCAL;
    if (remote) {
      config.packetSize = (cmd.packet_size > 0 && cmd.packet_size <= default_pkt_size)
        ? cmd.packet_size
        : default_pkt_size;
    } else {
      config.packetSize = cmd.packet_size > 0 ? cmd.packet_size : kLanPacketSize;
    }
    config.audioConfiguration = AUDIO_CONFIGURATION_STEREO;
    config.supportedVideoFormats = select_supported_video_formats(cmd.codec, cmd.server_codec_mode_support, cmd.hdr);
    config.clientRefreshRateX100 = cmd.fps * 100;
    const bool use_rec2020 = cmd.hdr && ((config.supportedVideoFormats & VIDEO_FORMAT_MASK_10BIT) != 0);
    config.colorSpace = use_rec2020 ? COLORSPACE_REC_2020 : COLORSPACE_REC_709;
    config.colorRange = COLOR_RANGE_LIMITED;
    config.encryptionFlags = ENCFLG_ALL;

    std::memcpy(config.remoteInputAesKey, cmd.ri_key.data(), sizeof(config.remoteInputAesKey));
    std::memset(config.remoteInputAesIv, 0, sizeof(config.remoteInputAesIv));
    config.remoteInputAesIv[0] = static_cast<char>((cmd.ri_key_id >> 24) & 0xFFU);
    config.remoteInputAesIv[1] = static_cast<char>((cmd.ri_key_id >> 16) & 0xFFU);
    config.remoteInputAesIv[2] = static_cast<char>((cmd.ri_key_id >> 8) & 0xFFU);
    config.remoteInputAesIv[3] = static_cast<char>(cmd.ri_key_id & 0xFFU);
  }

  void populate_server_information(const StartCommand &cmd, SERVER_INFORMATION &info) {
    LiInitializeServerInformation(&info);
    info.address = cmd.host_address.c_str();
    info.serverInfoAppVersion = cmd.app_version.c_str();
    info.serverInfoGfeVersion = cmd.gfe_version.empty() ? nullptr : cmd.gfe_version.c_str();
    info.rtspSessionUrl = cmd.rtsp_session_url.c_str();
    info.serverCodecModeSupport = cmd.server_codec_mode_support;
  }

}  // namespace sidelantern::player
