/**
 * @file player/tests/test_player.cpp
 * @brief Unit tests for sidelantern-player IPC, stream config, input mapping, and lifecycle.
 */
#include "audio_player.h"
#include "input_map.h"
#include "ipc.h"
#include "macos_key_capture_logic.h"
#include "mic_forwarder.h"
#include "player_app.h"
#include "stats_overlay.h"
#include "stream_config.h"
#include "video_decoder.h"

#if defined(__APPLE__)
  #include "macos_key_capture.h"
#endif

#include <array>
#include <atomic>
#include <chrono>
#include <cstring>
#include <iostream>
#include <nlohmann/json.hpp>
#include <openssl/bio.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/rsa.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>
#include <sstream>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

#ifndef _WIN32
  #include <arpa/inet.h>
  #include <netinet/in.h>
  #include <sys/socket.h>
  #include <unistd.h>
#endif

namespace {

  using namespace sidelantern::player;

  int g_failures = 0;

  /**
   * @brief Record a failed assertion with source line and diagnostic message.
   *
   * @param expr Stringified failing expression.
   * @param line Source line number.
   */
  void fail_check(const char *expr, int line) {
    std::cerr << "FAIL [line " << line << "]: " << expr << '\n';
    ++g_failures;
  }

#define CHECK(expr) \
  do { \
    if (!(expr)) { \
      fail_check(#expr, __LINE__); \
    } \
  } while (false)

  /**
   * @brief Verify hexadecimal 16-byte key decoding and error rejection.
   */
  void test_decode_hex_key_16() {
    std::array<uint8_t, 16> out {};
    std::string err;

    CHECK(decode_hex_key_16("00112233445566778899AABBCCDDEEFF", out, err));
    const std::array<uint8_t, 16> expected {
      0x00,
      0x11,
      0x22,
      0x33,
      0x44,
      0x55,
      0x66,
      0x77,
      0x88,
      0x99,
      0xAA,
      0xBB,
      0xCC,
      0xDD,
      0xEE,
      0xFF,
    };
    CHECK(out == expected);

    CHECK(decode_hex_key_16("deadbeef0123456789abcdefCAFEBABE", out, err));
    CHECK(out[0] == 0xDE && out[1] == 0xAD && out[14] == 0xBA && out[15] == 0xBE);

    CHECK(!decode_hex_key_16("", out, err));
    CHECK(!err.empty());
    CHECK(!decode_hex_key_16("00112233", out, err));
    CHECK(!decode_hex_key_16("00112233445566778899AABBCCDDEEFF00", out, err));
    CHECK(!decode_hex_key_16("00112233445566778899AABBCCDDEEFG", out, err));
  }

  /**
   * @brief Verify NDJSON command parsing, defaults, validation, and secret line cleansing.
   */
  void test_parse_ipc_commands() {
    IpcCommand cmd;
    std::string code;
    std::string msg;

    std::string start_line = R"({
      "type": "start",
      "hostAddress": "127.0.0.1",
      "httpPort": 51001,
      "httpsPort": 51002,
      "rtspSessionUrl": "rtsp://127.0.0.1:51003",
      "appVersion": "7.1.431.-1",
      "gfeVersion": "3.23.0.74",
      "serverCodecModeSupport": 257,
      "width": 2560,
      "height": 1440,
      "fps": 120,
      "bitrateKbps": 45000,
      "codec": "HEVC",
      "hdr": true,
      "riKeyHex": "0123456789ABCDEF0123456789ABCDEF",
      "riKeyId": 305419896,
      "route": "LAN",
      "packetSize": 1392,
      "captureSystemKeys": true,
      "mouseMode": "ABSOLUTE",
      "fullscreen": true,
      "title": "Studio PC · Desktop"
    })";

    CHECK(parse_ipc_command(start_line, cmd, code, msg));
    // Raw line containing riKeyHex must be cleansed.
    CHECK(start_line.empty());
    CHECK(cmd.type == IpcCommandType::Start);
    CHECK(cmd.start.host_address == "127.0.0.1");
    CHECK(cmd.start.http_port == 51001);
    CHECK(cmd.start.https_port == 51002);
    CHECK(cmd.start.rtsp_session_url == "rtsp://127.0.0.1:51003");
    CHECK(cmd.start.server_codec_mode_support == 257);
    CHECK(cmd.start.width == 2560);
    CHECK(cmd.start.height == 1440);
    CHECK(cmd.start.fps == 120);
    CHECK(cmd.start.bitrate_kbps == 45000);
    CHECK(cmd.start.codec == "hevc");
    CHECK(cmd.start.hdr);
    CHECK(cmd.start.ri_key[0] == 0x01 && cmd.start.ri_key[7] == 0xEF && cmd.start.ri_key[15] == 0xEF);
    CHECK(cmd.start.ri_key_id == 0x12345678U);
    CHECK(cmd.start.route == "lan");
    CHECK(cmd.start.packet_size == 1392);
    CHECK(cmd.start.capture_system_keys);
    CHECK(cmd.start.mouse_mode == "absolute");
    CHECK(cmd.start.fullscreen);
    CHECK(cmd.start.title == "Studio PC · Desktop");

    // Minimal valid start command checks defaults.
    std::string minimal_start =
      R"({"type":"start","hostAddress":"192.168.1.5","rtspSessionUrl":"rtsp://192.168.1.5:48010","riKeyHex":"00000000000000000000000000000000"})";
    CHECK(parse_ipc_command(minimal_start, cmd, code, msg));
    CHECK(cmd.start.width == 1920);
    CHECK(cmd.start.height == 1080);
    CHECK(cmd.start.fps == 60);
    CHECK(cmd.start.bitrate_kbps == 20000);
    CHECK(cmd.start.codec == "auto");
    CHECK(!cmd.start.hdr);
    CHECK(cmd.start.mouse_mode == "relative");
    CHECK(cmd.start.route == "auto");
    CHECK(cmd.start.packet_size == 0);
    CHECK(!cmd.start.capture_system_keys);
    CHECK(!cmd.start.fullscreen);

    // set_capture_keys
    std::string cap_on = R"({"type":"set_capture_keys","enabled":true})";
    CHECK(parse_ipc_command(cap_on, cmd, code, msg));
    CHECK(cmd.type == IpcCommandType::SetCaptureKeys);
    CHECK(cmd.capture_keys_enabled);

    std::string cap_bad = R"({"type":"set_capture_keys","enabled":"yes"})";
    CHECK(!parse_ipc_command(cap_bad, cmd, code, msg));
    CHECK(code == "INVALID_COMMAND");

    // stop
    std::string stop_line = R"({"type":"stop"})";
    CHECK(parse_ipc_command(stop_line, cmd, code, msg));
    CHECK(cmd.type == IpcCommandType::Stop);

    // Error cases
    std::string bad_json = "{not json";
    CHECK(!parse_ipc_command(bad_json, cmd, code, msg));
    CHECK(code == "INVALID_JSON");

    std::string unknown_type = R"({"type":"ping"})";
    CHECK(!parse_ipc_command(unknown_type, cmd, code, msg));
    CHECK(code == "UNKNOWN_COMMAND");

    std::string bad_key =
      R"({"type":"start","hostAddress":"127.0.0.1","rtspSessionUrl":"rtsp://127.0.0.1:48010","riKeyHex":"short"})";
    CHECK(!parse_ipc_command(bad_key, cmd, code, msg));
    CHECK(code == "INVALID_RI_KEY");

    std::string bad_codec =
      R"({"type":"start","hostAddress":"127.0.0.1","rtspSessionUrl":"rtsp://127.0.0.1:48010","riKeyHex":"00112233445566778899AABBCCDDEEFF","codec":"vp9"})";
    CHECK(!parse_ipc_command(bad_codec, cmd, code, msg));
    CHECK(code == "INVALID_CODEC");

    std::string bad_dims =
      R"({"type":"start","hostAddress":"127.0.0.1","rtspSessionUrl":"rtsp://127.0.0.1:48010","riKeyHex":"00112233445566778899AABBCCDDEEFF","width":0})";
    CHECK(!parse_ipc_command(bad_dims, cmd, code, msg));
    CHECK(code == "INVALID_START_PARAMS");

    std::string bad_mouse_mode =
      R"({"type":"start","hostAddress":"127.0.0.1","rtspSessionUrl":"rtsp://127.0.0.1:48010","riKeyHex":"00112233445566778899AABBCCDDEEFF","mouseMode":"touchpad"})";
    CHECK(!parse_ipc_command(bad_mouse_mode, cmd, code, msg));
    CHECK(code == "INVALID_START_PARAMS");

    std::string bad_hdr =
      R"({"type":"start","hostAddress":"127.0.0.1","rtspSessionUrl":"rtsp://127.0.0.1:48010","riKeyHex":"00112233445566778899AABBCCDDEEFF","hdr":"yes"})";
    CHECK(!parse_ipc_command(bad_hdr, cmd, code, msg));
    CHECK(code == "INVALID_START_PARAMS");

    std::string wan_start =
      R"({"type":"start","hostAddress":"101.67.158.80","rtspSessionUrl":"rtsp://101.67.158.80:48010","riKeyHex":"00112233445566778899AABBCCDDEEFF","route":"wan"})";
    CHECK(parse_ipc_command(wan_start, cmd, code, msg));
    CHECK(cmd.start.route == "wan");

    std::string mesh_start =
      R"({"type":"start","hostAddress":"127.0.0.1","rtspSessionUrl":"rtsp://127.0.0.1:50003","riKeyHex":"00112233445566778899AABBCCDDEEFF","route":"mesh:easytier"})";
    CHECK(parse_ipc_command(mesh_start, cmd, code, msg));
    CHECK(cmd.start.route == "mesh:easytier");

    std::string bad_route =
      R"({"type":"start","hostAddress":"127.0.0.1","rtspSessionUrl":"rtsp://127.0.0.1:48010","riKeyHex":"00112233445566778899AABBCCDDEEFF","route":"bluetooth"})";
    CHECK(!parse_ipc_command(bad_route, cmd, code, msg));
    CHECK(code == "INVALID_START_PARAMS");
  }

  /**
   * @brief Verify NDJSON event serialization and IpcEmitter formatting.
   */
  void test_event_serialization() {
    auto state_json = nlohmann::json::parse(serialize_state_event("streaming", "Streaming"));
    CHECK(state_json["type"] == "state");
    CHECK(state_json["phase"] == "streaming");
    CHECK(state_json["message"] == "Streaming");

    auto err_json = nlohmann::json::parse(serialize_error_event("STAGE_FAILED", "RTSP handshake failed"));
    CHECK(err_json["type"] == "error");
    CHECK(err_json["code"] == "STAGE_FAILED");
    CHECK(err_json["message"] == "RTSP handshake failed");

    PlayerStats stats {59.94, 59.86, 12, 1920, 1080};
    stats.rtt_variance_ms = 2;
    stats.bitrate_mbps = 45.26;
    stats.frame_loss_pct = 1.24;
    stats.dropped_frames = 3;
    stats.rtp_video_pps = 4820.4;
    stats.rtp_fec_pps = 964.2;
    stats.pending_frames = 2;
    stats.host_latency_ms = 3.66;
    stats.decode_latency_ms = 1.44;
    stats.render_latency_ms = 0.52;
    stats.zero_copy = true;
    auto stats_json = nlohmann::json::parse(serialize_stats_event(stats));
    CHECK(stats_json["type"] == "stats");
    CHECK(stats_json["fps"] == 59.9);
    CHECK(stats_json["decodedFps"] == 59.9);
    CHECK(stats_json["rttMs"] == 12);
    CHECK(stats_json["rttVarianceMs"] == 2);
    CHECK(stats_json["bitrateMbps"] == 45.3);
    CHECK(stats_json["frameLossPct"] == 1.2);
    CHECK(stats_json["droppedFrames"] == 3);
    CHECK(stats_json["rtpVideoPps"] == 4820.0);
    CHECK(stats_json["rtpFecPps"] == 964.0);
    CHECK(stats_json["pendingFrames"] == 2);
    CHECK(stats_json["hostLatencyMs"] == 3.7);
    CHECK(stats_json["decodeLatencyMs"] == 1.4);
    CHECK(stats_json["renderLatencyMs"] == 0.5);
    CHECK(stats_json["zeroCopy"] == true);
    CHECK(stats_json["width"] == 1920);
    CHECK(stats_json["height"] == 1080);

    std::ostringstream oss;
    IpcEmitter emitter(oss);
    emitter.emit_state("connecting", "Connecting");
    emitter.emit_error("TEST_ERR", "Boom");
    emitter.emit_stats(stats);

    std::istringstream iss(oss.str());
    std::vector<std::string> lines;
    std::string line;
    while (std::getline(iss, line)) {
      lines.push_back(line);
    }
    CHECK(lines.size() == 3);
    CHECK(nlohmann::json::parse(lines[0])["type"] == "state");
    CHECK(nlohmann::json::parse(lines[1])["type"] == "error");
    CHECK(nlohmann::json::parse(lines[2])["type"] == "stats");
  }

  /**
   * @brief Verify codec selection and moonlight-common-c stream/server config builders.
   */
  void test_stream_configuration() {
    CHECK(select_supported_video_formats("h264", SCM_HEVC | SCM_H264) == VIDEO_FORMAT_H264);
    CHECK(select_supported_video_formats("hevc", SCM_H264) == VIDEO_FORMAT_H265);
    CHECK(select_supported_video_formats("h265", 0) == VIDEO_FORMAT_H265);
    CHECK(select_supported_video_formats("av1", SCM_AV1_MAIN8) == VIDEO_FORMAT_AV1_MAIN8);
    CHECK(select_supported_video_formats("auto", SCM_H264 | SCM_HEVC) == (VIDEO_FORMAT_H265 | VIDEO_FORMAT_H264));
    CHECK(select_supported_video_formats("auto", SCM_H264) == VIDEO_FORMAT_H264);
    CHECK(select_supported_video_formats("auto", 0) == VIDEO_FORMAT_H264);

    // HDR10 10-bit format negotiation
    CHECK(select_supported_video_formats("h264", SCM_HEVC_MAIN10 | SCM_H264, true) == VIDEO_FORMAT_H264);
    CHECK(
      select_supported_video_formats("hevc", SCM_H264, true) ==
      (VIDEO_FORMAT_H265_MAIN10 | VIDEO_FORMAT_H265 | VIDEO_FORMAT_H264)
    );
    CHECK(
      select_supported_video_formats("h265", 0, true) ==
      (VIDEO_FORMAT_H265_MAIN10 | VIDEO_FORMAT_H265 | VIDEO_FORMAT_H264)
    );
    CHECK(
      select_supported_video_formats("av1", SCM_AV1_MAIN10, true) ==
      (VIDEO_FORMAT_AV1_MAIN10 | VIDEO_FORMAT_AV1_MAIN8 | VIDEO_FORMAT_H265_MAIN10 | VIDEO_FORMAT_H265 | VIDEO_FORMAT_H264)
    );
    CHECK(
      select_supported_video_formats("auto", SCM_H264 | SCM_HEVC | SCM_HEVC_MAIN10, true) ==
      (VIDEO_FORMAT_H265_MAIN10 | VIDEO_FORMAT_H265 | VIDEO_FORMAT_H264)
    );
    CHECK(
      select_supported_video_formats("auto", SCM_H264 | SCM_HEVC_MAIN10 | SCM_AV1_MAIN10, true) ==
      (VIDEO_FORMAT_AV1_MAIN10 | VIDEO_FORMAT_H265_MAIN10 | VIDEO_FORMAT_H265 | VIDEO_FORMAT_H264)
    );

    StartCommand cmd;
    cmd.host_address = "100.64.0.42";
    cmd.rtsp_session_url = "rtsp://127.0.0.1:52010";
    cmd.app_version = "7.1.431.-1";
    cmd.gfe_version = "3.23.0.74";
    cmd.server_codec_mode_support = SCM_H264 | SCM_HEVC;
    cmd.width = 1920;
    cmd.height = 1080;
    cmd.fps = 60;
    cmd.bitrate_kbps = 25000;
    cmd.codec = "auto";
    cmd.packet_size = 1024;
    cmd.ri_key = {0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80, 0x90, 0xA0, 0xB0, 0xC0, 0xD0, 0xE0, 0xF0, 0x01};
    cmd.ri_key_id = 0x12345678U;

    STREAM_CONFIGURATION sc {};
    populate_stream_configuration(cmd, sc);
    CHECK(sc.width == 1920);
    CHECK(sc.height == 1080);
    CHECK(sc.fps == 60);
    CHECK(sc.bitrate == 25000);
    CHECK(sc.packetSize == 1024);
    CHECK(sc.audioConfiguration == AUDIO_CONFIGURATION_STEREO);
    CHECK(sc.supportedVideoFormats == (VIDEO_FORMAT_H265 | VIDEO_FORMAT_H264));
    CHECK(sc.colorSpace == COLORSPACE_REC_709);
    CHECK(sc.colorRange == COLOR_RANGE_LIMITED);
    CHECK(sc.clientRefreshRateX100 == 6000);
    CHECK(sc.encryptionFlags == ENCFLG_ALL);
    CHECK(std::memcmp(sc.remoteInputAesKey, cmd.ri_key.data(), 16) == 0);
    CHECK(static_cast<uint8_t>(sc.remoteInputAesIv[0]) == 0x12);
    CHECK(static_cast<uint8_t>(sc.remoteInputAesIv[1]) == 0x34);
    CHECK(static_cast<uint8_t>(sc.remoteInputAesIv[2]) == 0x56);
    CHECK(static_cast<uint8_t>(sc.remoteInputAesIv[3]) == 0x78);
    for (int i = 4; i < 16; ++i) {
      CHECK(sc.remoteInputAesIv[i] == 0);
    }

    SERVER_INFORMATION si {};
    populate_server_information(cmd, si);
    CHECK(std::string(si.address) == "100.64.0.42");
    CHECK(std::string(si.rtspSessionUrl) == "rtsp://127.0.0.1:52010");
    CHECK(std::string(si.serverInfoAppVersion) == "7.1.431.-1");
    CHECK(std::string(si.serverInfoGfeVersion) == "3.23.0.74");
    CHECK(si.serverCodecModeSupport == (SCM_H264 | SCM_HEVC));

    // HDR10 stream configuration populates Rec. 2020 + 10-bit profiles
    cmd.hdr = true;
    cmd.server_codec_mode_support = SCM_H264 | SCM_HEVC_MAIN10 | SCM_AV1_MAIN10;
    STREAM_CONFIGURATION hdr_sc {};
    populate_stream_configuration(cmd, hdr_sc);
    CHECK((hdr_sc.supportedVideoFormats & VIDEO_FORMAT_H265_MAIN10) != 0);
    CHECK((hdr_sc.supportedVideoFormats & VIDEO_FORMAT_AV1_MAIN10) != 0);
    CHECK(hdr_sc.colorSpace == COLORSPACE_REC_2020);
    CHECK(hdr_sc.colorRange == COLOR_RANGE_LIMITED);

    // Tailscale loopback proxy (127.0.0.1) MUST use STREAM_CFG_REMOTE + 1024B packets even if 1392B was requested
    StartCommand ts_proxy_cmd;
    ts_proxy_cmd.host_address = "127.0.0.1";
    ts_proxy_cmd.rtsp_session_url = "rtsp://127.0.0.1:52010";
    ts_proxy_cmd.route = "tailscale";
    ts_proxy_cmd.packet_size = 1392;
    STREAM_CONFIGURATION ts_proxy_sc {};
    populate_stream_configuration(ts_proxy_cmd, ts_proxy_sc);
    CHECK(is_remote_stream_route(ts_proxy_cmd));
    CHECK(ts_proxy_sc.streamingRemotely == STREAM_CFG_REMOTE);
    CHECK(ts_proxy_sc.packetSize == kRemotePacketSize);

    // Loopback proxy without explicit route must still resolve to STREAM_CFG_REMOTE + 1024B (never misclassified as LAN)
    StartCommand loopback_auto_cmd;
    loopback_auto_cmd.host_address = "127.0.0.1";
    loopback_auto_cmd.route = "auto";
    STREAM_CONFIGURATION loopback_auto_sc {};
    populate_stream_configuration(loopback_auto_cmd, loopback_auto_sc);
    CHECK(is_remote_stream_route(loopback_auto_cmd));
    CHECK(loopback_auto_sc.streamingRemotely == STREAM_CFG_REMOTE);
    CHECK(loopback_auto_sc.packetSize == kRemotePacketSize);

    // Direct Tailscale CGNAT IPv4 and Tailscale ULA IPv6 resolve to STREAM_CFG_REMOTE + 1024B
    StartCommand ts_cgnat_cmd;
    ts_cgnat_cmd.host_address = "100.100.12.34";
    ts_cgnat_cmd.route = "manual";
    STREAM_CONFIGURATION ts_cgnat_sc {};
    populate_stream_configuration(ts_cgnat_cmd, ts_cgnat_sc);
    CHECK(ts_cgnat_sc.streamingRemotely == STREAM_CFG_REMOTE);
    CHECK(ts_cgnat_sc.packetSize == kRemotePacketSize);

    StartCommand ts_ula_cmd;
    ts_ula_cmd.host_address = "[fd7a:115c:a1e0::42]";
    ts_ula_cmd.route = "auto";
    STREAM_CONFIGURATION ts_ula_sc {};
    populate_stream_configuration(ts_ula_cmd, ts_ula_sc);
    CHECK(ts_ula_sc.streamingRemotely == STREAM_CFG_REMOTE);
    CHECK(ts_ula_sc.packetSize == kRemotePacketSize);

    // Public WAN address resolves to STREAM_CFG_REMOTE + 1360B (kWanPacketSize)
    StartCommand wan_cmd;
    wan_cmd.host_address = "203.0.113.10";
    wan_cmd.route = "manual";
    STREAM_CONFIGURATION wan_sc {};
    populate_stream_configuration(wan_cmd, wan_sc);
    CHECK(wan_sc.streamingRemotely == STREAM_CFG_REMOTE);
    CHECK(wan_sc.packetSize == kWanPacketSize);

    StartCommand explicit_wan_cmd;
    explicit_wan_cmd.host_address = "101.67.158.80";
    explicit_wan_cmd.route = "wan";
    STREAM_CONFIGURATION explicit_wan_sc {};
    populate_stream_configuration(explicit_wan_cmd, explicit_wan_sc);
    CHECK(is_remote_stream_route(explicit_wan_cmd));
    CHECK(explicit_wan_sc.streamingRemotely == STREAM_CFG_REMOTE);
    CHECK(explicit_wan_sc.packetSize == kWanPacketSize);

    // EasyTier / overlay / mesh:* routes resolve to STREAM_CFG_REMOTE + 1200B (kOverlayPacketSize)
    StartCommand overlay_cmd;
    overlay_cmd.host_address = "10.126.126.1";
    overlay_cmd.route = "overlay";
    overlay_cmd.packet_size = 1392;
    STREAM_CONFIGURATION overlay_sc {};
    populate_stream_configuration(overlay_cmd, overlay_sc);
    CHECK(is_remote_stream_route(overlay_cmd));
    CHECK(overlay_sc.streamingRemotely == STREAM_CFG_REMOTE);
    CHECK(overlay_sc.packetSize == kOverlayPacketSize);

    StartCommand mesh_cmd;
    mesh_cmd.host_address = "10.126.126.2";
    mesh_cmd.route = "mesh:easytier";
    STREAM_CONFIGURATION mesh_sc {};
    populate_stream_configuration(mesh_cmd, mesh_sc);
    CHECK(is_remote_stream_route(mesh_cmd));
    CHECK(mesh_sc.streamingRemotely == STREAM_CFG_REMOTE);
    CHECK(mesh_sc.packetSize == kOverlayPacketSize);

    StartCommand easytier_auto_cmd;
    easytier_auto_cmd.host_address = "10.126.126.1";
    easytier_auto_cmd.route = "auto";
    STREAM_CONFIGURATION easytier_auto_sc {};
    populate_stream_configuration(easytier_auto_cmd, easytier_auto_sc);
    CHECK(is_remote_stream_route(easytier_auto_cmd));
    CHECK(easytier_auto_sc.streamingRemotely == STREAM_CFG_REMOTE);
    CHECK(easytier_auto_sc.packetSize == kOverlayPacketSize);

    // Direct LAN connection (explicit route or RFC1918 auto) keeps STREAM_CFG_LOCAL + 1392B packets
    StartCommand lan_cmd;
    lan_cmd.host_address = "192.168.1.28";
    lan_cmd.route = "lan";
    STREAM_CONFIGURATION lan_sc {};
    populate_stream_configuration(lan_cmd, lan_sc);
    CHECK(!is_remote_stream_route(lan_cmd));
    CHECK(lan_sc.streamingRemotely == STREAM_CFG_LOCAL);
    CHECK(lan_sc.packetSize == kLanPacketSize);

    StartCommand lan_auto_cmd;
    lan_auto_cmd.host_address = "10.0.0.42";
    lan_auto_cmd.route = "auto";
    STREAM_CONFIGURATION lan_auto_sc {};
    populate_stream_configuration(lan_auto_cmd, lan_auto_sc);
    CHECK(!is_remote_stream_route(lan_auto_cmd));
    CHECK(lan_auto_sc.streamingRemotely == STREAM_CFG_LOCAL);
    CHECK(lan_auto_sc.packetSize == kLanPacketSize);
  }

  /**
   * @brief Verify SDL scancode -> Windows VK mapping, modifiers, hotkeys, mouse/gamepad maps, and aspect math.
   */
  void test_input_mapping_and_layout() {
    auto a = sdl_scancode_to_vk(SDL_SCANCODE_A);
    CHECK(a.vk == 0x41 && !a.extended);
    auto z = sdl_scancode_to_vk(SDL_SCANCODE_Z);
    CHECK(z.vk == 0x5A && !z.extended);
    auto d0 = sdl_scancode_to_vk(SDL_SCANCODE_0);
    CHECK(d0.vk == 0x30 && !d0.extended);
    auto d9 = sdl_scancode_to_vk(SDL_SCANCODE_9);
    CHECK(d9.vk == 0x39 && !d9.extended);
    auto f1 = sdl_scancode_to_vk(SDL_SCANCODE_F1);
    CHECK(f1.vk == 0x70 && !f1.extended);
    auto f12 = sdl_scancode_to_vk(SDL_SCANCODE_F12);
    CHECK(f12.vk == 0x7B && !f12.extended);
    auto ret = sdl_scancode_to_vk(SDL_SCANCODE_RETURN);
    CHECK(ret.vk == 0x0D && !ret.extended);
    auto kp_ret = sdl_scancode_to_vk(SDL_SCANCODE_KP_ENTER);
    CHECK(kp_ret.vk == 0x0D && kp_ret.extended);
    auto left = sdl_scancode_to_vk(SDL_SCANCODE_LEFT);
    CHECK(left.vk == 0x25 && left.extended);
    auto rctrl = sdl_scancode_to_vk(SDL_SCANCODE_RCTRL);
    CHECK(rctrl.vk == 0xA3 && rctrl.extended);
    auto lshift = sdl_scancode_to_vk(SDL_SCANCODE_LSHIFT);
    CHECK(lshift.vk == 0xA0 && !lshift.extended);
    auto unk = sdl_scancode_to_vk(SDL_SCANCODE_UNKNOWN);
    CHECK(unk.vk == 0 && !unk.extended);

    const char mods = sdl_keymod_to_li_modifiers(SDL_KMOD_LCTRL | SDL_KMOD_RSHIFT | SDL_KMOD_LALT | SDL_KMOD_LGUI, true);
    CHECK(mods == (MODIFIER_CTRL | MODIFIER_SHIFT | MODIFIER_ALT | MODIFIER_META | MODIFIER_EXTENDED));

    const uint16_t chord = SDL_KMOD_LCTRL | SDL_KMOD_LALT | SDL_KMOD_LSHIFT;
    CHECK(detect_local_hotkey(SDL_SCANCODE_Q, chord) == LocalHotkey::Quit);
    CHECK(detect_local_hotkey(SDL_SCANCODE_Z, chord) == LocalHotkey::ToggleGrab);
    CHECK(detect_local_hotkey(SDL_SCANCODE_F, chord) == LocalHotkey::ToggleFullscreen);
    CHECK(detect_local_hotkey(SDL_SCANCODE_Q, SDL_KMOD_LCTRL | SDL_KMOD_LSHIFT) == LocalHotkey::None);
    CHECK(detect_local_hotkey(SDL_SCANCODE_A, chord) == LocalHotkey::None);

    CHECK(sdl_mouse_button_to_li(SDL_BUTTON_LEFT) == BUTTON_LEFT);
    CHECK(sdl_mouse_button_to_li(SDL_BUTTON_RIGHT) == BUTTON_RIGHT);
    CHECK(sdl_mouse_button_to_li(SDL_BUTTON_MIDDLE) == BUTTON_MIDDLE);
    CHECK(sdl_mouse_button_to_li(SDL_BUTTON_X1) == BUTTON_X1);
    CHECK(sdl_mouse_button_to_li(SDL_BUTTON_X2) == BUTTON_X2);
    CHECK(sdl_mouse_button_to_li(99) == 0);

    CHECK(sdl_controller_button_to_li_flag(SDL_GAMEPAD_BUTTON_SOUTH) == A_FLAG);
    CHECK(sdl_controller_button_to_li_flag(SDL_GAMEPAD_BUTTON_EAST) == B_FLAG);
    CHECK(sdl_controller_button_to_li_flag(SDL_GAMEPAD_BUTTON_WEST) == X_FLAG);
    CHECK(sdl_controller_button_to_li_flag(SDL_GAMEPAD_BUTTON_NORTH) == Y_FLAG);
    CHECK(sdl_controller_button_to_li_flag(SDL_GAMEPAD_BUTTON_START) == PLAY_FLAG);
    CHECK(sdl_controller_button_to_li_flag(SDL_GAMEPAD_BUTTON_DPAD_UP) == UP_FLAG);
    CHECK(sdl_controller_button_to_li_flag(SDL_GAMEPAD_BUTTON_GUIDE) == SPECIAL_FLAG);

    // Aspect-ratio-preserving dst rect tests
    auto fit = compute_video_dst_rect(1920, 1080, 1920, 1080);
    CHECK(fit.x == 0 && fit.y == 0 && fit.w == 1920 && fit.h == 1080);

    auto letterbox = compute_video_dst_rect(1920, 1200, 1920, 1080);
    CHECK(letterbox.x == 0 && letterbox.y == 60 && letterbox.w == 1920 && letterbox.h == 1080);

    auto pillarbox = compute_video_dst_rect(2560, 1080, 1920, 1080);
    CHECK(pillarbox.x == 320 && pillarbox.y == 0 && pillarbox.w == 1920 && pillarbox.h == 1080);
  }

  /**
   * @brief Verify headless PlayerApp IPC handling for invalid commands and clean stop/EOF exit.
   */
  void test_player_app_headless_ipc() {
    {
      std::istringstream in("{bad-json}\n{\"type\":\"set_capture_keys\",\"enabled\":true}\n{\"type\":\"stop\"}\n");
      std::ostringstream out;
      PlayerApp app(in, out);
      CHECK(app.run() == 0);

      std::istringstream lines(out.str());
      std::string line1;
      std::string line2;
      CHECK(static_cast<bool>(std::getline(lines, line1)));
      CHECK(static_cast<bool>(std::getline(lines, line2)));
      auto ev1 = nlohmann::json::parse(line1);
      auto ev2 = nlohmann::json::parse(line2);
      CHECK(ev1["type"] == "error" && ev1["code"] == "INVALID_JSON");
      CHECK(ev2["type"] == "state" && ev2["phase"] == "stopped");
    }

    {
      std::istringstream in("");
      std::ostringstream out;
      PlayerApp app(in, out);
      CHECK(app.run() == 0);
      auto ev = nlohmann::json::parse(out.str());
      CHECK(ev["type"] == "state" && ev["phase"] == "stopped");
    }
  }

  /**
   * @brief Verify FFmpeg decoder initialization for H.264, HEVC, AV1, and invalid format handling.
   */
  void test_video_decoder_setup() {
    VideoDecoder decoder;
    CHECK(decoder.setup(0, 1920, 1080, 60) != 0);

    CHECK(decoder.setup(VIDEO_FORMAT_H264, 1920, 1080, 60) == 0);
    CHECK(decoder.active_width() == 1920);
    CHECK(decoder.active_height() == 1080);
    CHECK(!decoder.is_10bit());
    decoder.cleanup();

    CHECK(decoder.setup(VIDEO_FORMAT_H265, 2560, 1440, 60) == 0);
    CHECK(decoder.active_width() == 2560);
    CHECK(decoder.active_height() == 1440);
    CHECK(!decoder.is_10bit());
    decoder.cleanup();

    CHECK(decoder.setup(VIDEO_FORMAT_H265_MAIN10, 3840, 2160, 60) == 0);
    CHECK(decoder.active_width() == 3840);
    CHECK(decoder.active_height() == 2160);
    CHECK(decoder.is_10bit());
    decoder.cleanup();
    CHECK(!decoder.is_10bit());

    CHECK(decoder.setup(VIDEO_FORMAT_AV1_MAIN8, 1920, 1080, 60) == 0);
    CHECK(!decoder.is_10bit());
    if (VideoDecoder::supports_hardware_decode(VIDEO_FORMAT_AV1_MAIN8)) {
      CHECK(decoder.using_hardware());
    }
    decoder.cleanup();

    CHECK(decoder.setup(VIDEO_FORMAT_AV1_MAIN10, 2560, 1440, 60) == 0);
    CHECK(decoder.is_10bit());
    if (VideoDecoder::supports_hardware_decode(VIDEO_FORMAT_AV1_MAIN10)) {
      CHECK(decoder.using_hardware());
    }
    decoder.cleanup();

    // Verify VideoDecoder::take_stats() tracks frame gaps, bytes, host latency, and resets on cleanup.
    CHECK(decoder.setup(VIDEO_FORMAT_H264, 1280, 720, 60) == 0);
    char dummy_nal[8] = {0, 0, 0, 1, 0x09, 0x10, 0, 0};
    LENTRY entry {};
    entry.data = dummy_nal;
    entry.length = static_cast<int>(sizeof(dummy_nal));

    DECODE_UNIT du1 {};
    du1.frameNumber = 10;
    du1.frameHostProcessingLatency = 40;  // 4.0 ms
    du1.fullLength = entry.length;
    du1.bufferList = &entry;
    (void) decoder.submit_decode_unit(&du1);

    DECODE_UNIT du2 {};
    du2.frameNumber = 14;  // 3 frames dropped (11, 12, 13)
    du2.frameHostProcessingLatency = 60;  // 6.0 ms
    du2.fullLength = entry.length;
    du2.bufferList = &entry;
    (void) decoder.submit_decode_unit(&du2);

    const VideoDecodeStats snap1 = decoder.take_stats();
    CHECK(snap1.received_frames == 2);
    CHECK(snap1.received_bytes == static_cast<uint64_t>(sizeof(dummy_nal) * 2));
    CHECK(snap1.dropped_frames == 3);
    CHECK(snap1.total_dropped_frames == 3);
    CHECK(snap1.host_latency_ms > 4.9 && snap1.host_latency_ms < 5.1);

    const VideoDecodeStats snap2 = decoder.take_stats();
    CHECK(snap2.received_frames == 0);
    CHECK(snap2.dropped_frames == 0);
    CHECK(snap2.total_dropped_frames == 3);
    CHECK(snap2.host_latency_ms < 0.0);

    decoder.cleanup();
    const VideoDecodeStats snap_after_cleanup = decoder.take_stats();
    CHECK(snap_after_cleanup.total_dropped_frames == 0);
    CHECK(snap_after_cleanup.received_frames == 0);
  }

  /**
   * @brief Verify DecoderRecoveryTracker state transitions and live VideoDecoder zero-output IDR recovery.
   */
  void test_video_decoder_recovery() {
    // 1. Normal 1-2 frame initial buffering does not false-trigger DR_NEED_IDR.
    {
      DecoderRecoveryTracker tracker;
      CHECK(tracker.on_zero_output_unit(true, false) == DecoderRecoveryAction::None);
      CHECK(tracker.on_zero_output_unit(true, false) == DecoderRecoveryAction::None);
      CHECK(tracker.consecutive_zero_output == 2);
      tracker.on_frame_published();
      CHECK(tracker.consecutive_zero_output == 0);
      CHECK(tracker.consecutive_zero_output_stalls == 0);
    }

    // 2. Consecutive zero-output frames trigger FlushAndRequestIdr at exact threshold and reset on publish.
    {
      DecoderRecoveryTracker tracker;
      for (uint32_t i = 1; i < DecoderRecoveryTracker::kZeroOutputIdrThreshold; ++i) {
        CHECK(tracker.on_zero_output_unit(true, true) == DecoderRecoveryAction::None);
      }
      CHECK(tracker.on_zero_output_unit(true, true) == DecoderRecoveryAction::FlushAndRequestIdr);
      CHECK(tracker.consecutive_zero_output == 0);
      CHECK(tracker.consecutive_zero_output_stalls == 1);
      // Subsequent single zero-output unit does not spam DR_NEED_IDR.
      CHECK(tracker.on_zero_output_unit(true, true) == DecoderRecoveryAction::None);
      // Publishing a decoded frame clears all stall counters.
      tracker.on_frame_published();
      CHECK(tracker.consecutive_zero_output == 0);
      CHECK(tracker.consecutive_zero_output_stalls == 0);
    }

    // 3. Persistent zero-output HW stalls escalate: FlushAndRequestIdr -> ReopenHardware -> FallbackToSoftware.
    {
      DecoderRecoveryTracker tracker;
      for (uint32_t cycle = 1; cycle < DecoderRecoveryTracker::kZeroOutputStallReopenThreshold; ++cycle) {
        for (uint32_t i = 1; i < DecoderRecoveryTracker::kZeroOutputIdrThreshold; ++i) {
          CHECK(tracker.on_zero_output_unit(true, true) == DecoderRecoveryAction::None);
        }
        CHECK(tracker.on_zero_output_unit(true, true) == DecoderRecoveryAction::FlushAndRequestIdr);
      }
      for (uint32_t i = 1; i < DecoderRecoveryTracker::kZeroOutputIdrThreshold; ++i) {
        CHECK(tracker.on_zero_output_unit(true, true) == DecoderRecoveryAction::None);
      }
      CHECK(tracker.on_zero_output_unit(true, true) == DecoderRecoveryAction::ReopenHardware);
      tracker.on_hw_reopened();
      CHECK(tracker.hw_reopen_attempted_without_output);

      // If reopened HW still stalls without producing a frame, escalate to software fallback.
      for (uint32_t i = 1; i < DecoderRecoveryTracker::kZeroOutputIdrThreshold; ++i) {
        CHECK(tracker.on_zero_output_unit(true, false) == DecoderRecoveryAction::None);
      }
      CHECK(tracker.on_zero_output_unit(true, false) == DecoderRecoveryAction::FallbackToSoftware);
      tracker.on_sw_fallback();
      CHECK(!tracker.hw_reopen_attempted_without_output);
    }

    // 4. Startup HW error immediately falls back to software; mid-stream HW errors flush then escalate on persistence.
    {
      DecoderRecoveryTracker tracker;
      CHECK(tracker.on_decode_error(true, false, true) == DecoderRecoveryAction::FallbackToSoftware);

      // Transient mid-stream HW error flushes and requests IDR; publishing a frame resets counters.
      tracker.reset();
      CHECK(tracker.on_decode_error(true, true, false) == DecoderRecoveryAction::FlushAndRequestIdr);
      CHECK(tracker.consecutive_midstream_errors == 1);
      CHECK(tracker.consecutive_idr_errors == 0);
      tracker.on_frame_published();
      CHECK(tracker.consecutive_midstream_errors == 0);

      // Persistent mid-stream IDR errors escalate to HW reopen, then SW fallback if reopen fails.
      for (uint32_t i = 1; i < DecoderRecoveryTracker::kMidstreamIdrErrorReopenThreshold; ++i) {
        CHECK(tracker.on_decode_error(true, true, true) == DecoderRecoveryAction::FlushAndRequestIdr);
      }
      CHECK(tracker.on_decode_error(true, true, true) == DecoderRecoveryAction::ReopenHardware);
      tracker.on_hw_reopened();
      // Freshly reopened HW decoder has has_decoded_hw_frame == false; another error immediately falls back to SW.
      CHECK(tracker.on_decode_error(true, false, true) == DecoderRecoveryAction::FallbackToSoftware);
      tracker.on_sw_fallback();

      // Persistent non-IDR mid-stream HW errors also escalate at kMidstreamErrorReopenThreshold.
      tracker.reset();
      for (uint32_t i = 1; i < DecoderRecoveryTracker::kMidstreamErrorReopenThreshold; ++i) {
        CHECK(tracker.on_decode_error(true, true, false) == DecoderRecoveryAction::FlushAndRequestIdr);
      }
      CHECK(tracker.on_decode_error(true, true, false) == DecoderRecoveryAction::ReopenHardware);

      // Software-mode errors always flush and request IDR (no HW reopen/fallback).
      tracker.reset();
      for (uint32_t i = 0; i < DecoderRecoveryTracker::kMidstreamErrorReopenThreshold + 2; ++i) {
        CHECK(tracker.on_decode_error(false, false, true) == DecoderRecoveryAction::FlushAndRequestIdr);
      }
    }

    // 5. Live VideoDecoder integration: consecutive zero-output HEVC units trigger DR_NEED_IDR at threshold.
    {
      VideoDecoder decoder;
      CHECK(decoder.setup(VIDEO_FORMAT_H265, 640, 360, 60) == 0);

      // HEVC Access Unit Delimiter (NAL type 35): avcodec_send_packet succeeds (0) and
      // avcodec_receive_frame returns AVERROR(EAGAIN), matching FFmpeg skipping undecodable NALUs.
      char hevc_aud_nal[7] = {0, 0, 0, 1, 0x46, 0x01, 0x50};
      LENTRY entry {};
      entry.data = hevc_aud_nal;
      entry.length = static_cast<int>(sizeof(hevc_aud_nal));

      for (uint32_t i = 1; i < DecoderRecoveryTracker::kZeroOutputIdrThreshold; ++i) {
        DECODE_UNIT du {};
        du.frameNumber = static_cast<int>(i);
        du.frameType = (i == 1) ? FRAME_TYPE_IDR : FRAME_TYPE_PFRAME;
        du.fullLength = entry.length;
        du.bufferList = &entry;
        CHECK(decoder.submit_decode_unit(&du) == DR_OK);
      }

      DECODE_UNIT trigger_du {};
      trigger_du.frameNumber = static_cast<int>(DecoderRecoveryTracker::kZeroOutputIdrThreshold);
      trigger_du.frameType = FRAME_TYPE_PFRAME;
      trigger_du.fullLength = entry.length;
      trigger_du.bufferList = &entry;
      CHECK(decoder.submit_decode_unit(&trigger_du) == DR_NEED_IDR);

      // Next unit after recovery trigger does not immediately spam DR_NEED_IDR.
      DECODE_UNIT post_du {};
      post_du.frameNumber = static_cast<int>(DecoderRecoveryTracker::kZeroOutputIdrThreshold + 1);
      post_du.frameType = FRAME_TYPE_PFRAME;
      post_du.fullLength = entry.length;
      post_du.bufferList = &entry;
      CHECK(decoder.submit_decode_unit(&post_du) == DR_OK);

      decoder.cleanup();
    }

    // 6. Live VideoDecoder integration: decoding a real HEVC IDR resets the zero-output streak,
    //    and a subsequent mid-stream error triggers flush + DR_NEED_IDR.
    {
      const AVCodec *enc = avcodec_find_encoder(AV_CODEC_ID_HEVC);
      if (enc != nullptr) {
        AVCodecContext *enc_ctx = avcodec_alloc_context3(enc);
        AVFrame *src = av_frame_alloc();
        AVPacket *pkt = av_packet_alloc();
        if (enc_ctx != nullptr && src != nullptr && pkt != nullptr) {
          enc_ctx->width = 128;
          enc_ctx->height = 128;
          enc_ctx->time_base = AVRational {1, 60};
          enc_ctx->framerate = AVRational {60, 1};
          enc_ctx->pix_fmt = AV_PIX_FMT_YUV420P;
          enc_ctx->gop_size = 1;
          enc_ctx->max_b_frames = 0;
          if (avcodec_open2(enc_ctx, enc, nullptr) == 0) {
            src->format = AV_PIX_FMT_YUV420P;
            src->width = 128;
            src->height = 128;
            if (av_frame_get_buffer(src, 32) == 0) {
              std::memset(src->data[0], 80, static_cast<size_t>(src->linesize[0]) * 128);
              std::memset(src->data[1], 128, static_cast<size_t>(src->linesize[1]) * 64);
              std::memset(src->data[2], 128, static_cast<size_t>(src->linesize[2]) * 64);
              src->pts = 0;
              src->pict_type = AV_PICTURE_TYPE_I;
              std::vector<uint8_t> idr_bytes;
              if (avcodec_send_frame(enc_ctx, src) == 0) {
                avcodec_send_frame(enc_ctx, nullptr);
                if (avcodec_receive_packet(enc_ctx, pkt) == 0 && pkt->size > 0) {
                  idr_bytes.assign(pkt->data, pkt->data + pkt->size);
                }
              }

              if (!idr_bytes.empty()) {
                VideoDecoder decoder;
                CHECK(decoder.setup(VIDEO_FORMAT_H265, 128, 128, 60) == 0);
                char hevc_aud[7] = {0, 0, 0, 1, 0x46, 0x01, 0x50};
                LENTRY aud_entry {};
                aud_entry.data = hevc_aud;
                aud_entry.length = static_cast<int>(sizeof(hevc_aud));

                // Submit 5 zero-output units (below threshold).
                for (int i = 1; i <= 5; ++i) {
                  DECODE_UNIT du {};
                  du.frameNumber = i;
                  du.frameType = FRAME_TYPE_PFRAME;
                  du.fullLength = aud_entry.length;
                  du.bufferList = &aud_entry;
                  CHECK(decoder.submit_decode_unit(&du) == DR_OK);
                }

                // Submit valid HEVC IDR frame; should publish and reset the zero-output counter.
                LENTRY idr_entry {};
                idr_entry.data = reinterpret_cast<char *>(idr_bytes.data());
                idr_entry.length = static_cast<int>(idr_bytes.size());
                DECODE_UNIT idr_du {};
                idr_du.frameNumber = 6;
                idr_du.frameType = FRAME_TYPE_IDR;
                idr_du.fullLength = idr_entry.length;
                idr_du.bufferList = &idr_entry;
                const int idr_rc = decoder.submit_decode_unit(&idr_du);
                if (idr_rc == DR_NEED_IDR) {
                  idr_du.frameNumber = 7;
                  CHECK(decoder.submit_decode_unit(&idr_du) == DR_OK);
                } else {
                  CHECK(idr_rc == DR_OK);
                }

                DecodedFrame out_frame;
                CHECK(decoder.consume_latest_frame(out_frame));
                CHECK(out_frame.width == 128 && out_frame.height == 128);

                // After a published frame, a full kZeroOutputIdrThreshold streak is required before DR_NEED_IDR.
                for (uint32_t i = 1; i < DecoderRecoveryTracker::kZeroOutputIdrThreshold; ++i) {
                  DECODE_UNIT du {};
                  du.frameNumber = static_cast<int>(7 + i);
                  du.frameType = FRAME_TYPE_PFRAME;
                  du.fullLength = aud_entry.length;
                  du.bufferList = &aud_entry;
                  CHECK(decoder.submit_decode_unit(&du) == DR_OK);
                }
                DECODE_UNIT final_du {};
                final_du.frameNumber = static_cast<int>(7 + DecoderRecoveryTracker::kZeroOutputIdrThreshold);
                final_du.frameType = FRAME_TYPE_PFRAME;
                final_du.fullLength = aud_entry.length;
                final_du.bufferList = &aud_entry;
                CHECK(decoder.submit_decode_unit(&final_du) == DR_NEED_IDR);

                decoder.cleanup();
              }
            }
          }
        }
        if (pkt != nullptr) {
          av_packet_free(&pkt);
        }
        if (src != nullptr) {
          av_frame_free(&src);
        }
        if (enc_ctx != nullptr) {
          avcodec_free_context(&enc_ctx);
        }
      }
    }
  }

  /**
   * @brief Verify stats overlay IPC parsing, hotkey detection, and HUD line formatting.
   */
  void test_stats_overlay() {
    IpcCommand cmd;
    std::string code;
    std::string msg;
    std::string raw_ok = R"({"type":"set_stats_overlay","enabled":true})";
    CHECK(parse_ipc_command(raw_ok, cmd, code, msg));
    CHECK(cmd.type == IpcCommandType::SetStatsOverlay);
    CHECK(cmd.stats_overlay_enabled);
    std::string raw_bad = R"({"type":"set_stats_overlay","enabled":"yes"})";
    CHECK(!parse_ipc_command(raw_bad, cmd, code, msg));

    CHECK(
      detect_local_hotkey(SDL_SCANCODE_S, static_cast<uint16_t>(SDL_KMOD_LCTRL | SDL_KMOD_LALT | SDL_KMOD_LSHIFT)) ==
      LocalHotkey::ToggleStatsOverlay
    );
    const uint16_t physical_only_mod = combine_physical_modifier_mask(0, 0, true, true, true);
    CHECK(detect_local_hotkey(SDL_SCANCODE_Q, physical_only_mod) == LocalHotkey::Quit);
    CHECK(detect_local_hotkey(SDL_SCANCODE_Z, physical_only_mod) == LocalHotkey::ToggleGrab);
    CHECK(detect_local_hotkey(SDL_SCANCODE_S, physical_only_mod) == LocalHotkey::ToggleStatsOverlay);
    CHECK(detect_local_hotkey(SDL_SCANCODE_Q, combine_physical_modifier_mask(0, 0, true, true, false)) == LocalHotkey::None);

    CHECK(video_format_label(VIDEO_FORMAT_H264) == "H.264");
    CHECK(video_format_label(VIDEO_FORMAT_H265) == "HEVC");
    CHECK(video_format_label(VIDEO_FORMAT_H265_MAIN10) == "HEVC");
    CHECK(video_format_label(VIDEO_FORMAT_AV1_MAIN8) == "AV1");
    CHECK(video_format_label(VIDEO_FORMAT_AV1_MAIN10) == "AV1");

    OverlayMetrics metrics;
    metrics.width = 2560;
    metrics.height = 1440;
    metrics.rx_fps = 60.0;
    metrics.dec_fps = 59.8;
    metrics.pending_frames = 1;
    metrics.rtt_ms = 3;
    metrics.rtt_variance_ms = 1;
    metrics.bitrate_mbps = 22.5;
    metrics.frame_loss_pct = 0.5;
    metrics.total_dropped_frames = 4;
    metrics.rtp_video_pps = 4820.0;
    metrics.rtp_fec_pps = 960.0;
    metrics.host_latency_ms = 4.2;
    metrics.decode_latency_ms = 1.8;
    metrics.render_latency_ms = 0.6;
    metrics.codec_label = "HEVC";
    metrics.hardware_decode = true;
    const auto lines = format_stats_overlay_lines(metrics);
    CHECK(lines.size() == 6);
    CHECK(lines[0] == "VIDEO  2560x1440  60.0 / 59.8 FPS  Q:1");
    CHECK(lines[1] == "CODEC  HEVC (HW)  22.5 MBPS");
    CHECK(lines[2] == "NET    RTT 3 +/-1 MS  LOSS 0.5% (DROP 4)");
    CHECK(lines[3] == "RTP    4820 PKT/S  FEC 960/S");
    CHECK(lines[4] == "LAT    HOST 4.2 MS  DEC 1.8 MS  REND 0.6 MS");

    metrics.is_10bit = true;
    metrics.host_latency_ms = -1.0;
    metrics.stall_detected = true;
    const auto lines_10b = format_stats_overlay_lines(metrics);
    CHECK(lines_10b[1] == "CODEC  HEVC 10B (HW)  22.5 MBPS");
    CHECK(lines_10b[3] == "RTP    4820 PKT/S  FEC 960/S  STALL");
    CHECK(lines_10b[4] == "LAT    HOST --  DEC 1.8 MS  REND 0.6 MS");

    metrics.hdr_active = true;
    const auto lines_hdr = format_stats_overlay_lines(metrics);
    CHECK(lines_hdr[1] == "CODEC  HEVC 10B HDR (HW)  22.5 MBPS");

    metrics.zero_copy = true;
    const auto lines_zc = format_stats_overlay_lines(metrics);
    CHECK(lines_zc[1] == "CODEC  HEVC 10B HDR (HW ZERO-COPY)  22.5 MBPS");
  }

  /**
   * @brief Verify macOS CGKeyCode/CGEventFlags translation, system-shortcut interception rules,
   *        key-up consistency tracking, capture activation truth table, and CapsLock tap handling.
   */
  void test_macos_key_capture_logic() {
    // 1. Keycode -> SDL_Scancode mapping across ANSI/ISO/Apple keys.
    CHECK(macos_keycode_to_sdl_scancode(0x00) == SDL_SCANCODE_A);
    CHECK(macos_keycode_to_sdl_scancode(0x0B) == SDL_SCANCODE_B);
    CHECK(macos_keycode_to_sdl_scancode(0x08) == SDL_SCANCODE_C);
    CHECK(macos_keycode_to_sdl_scancode(0x06) == SDL_SCANCODE_Z);
    CHECK(macos_keycode_to_sdl_scancode(0x1D) == SDL_SCANCODE_0);
    CHECK(macos_keycode_to_sdl_scancode(0x12) == SDL_SCANCODE_1);
    CHECK(macos_keycode_to_sdl_scancode(0x19) == SDL_SCANCODE_9);
    CHECK(macos_keycode_to_sdl_scancode(0x31) == SDL_SCANCODE_SPACE);
    CHECK(macos_keycode_to_sdl_scancode(0x30) == SDL_SCANCODE_TAB);
    CHECK(macos_keycode_to_sdl_scancode(0x24) == SDL_SCANCODE_RETURN);
    CHECK(macos_keycode_to_sdl_scancode(0x35) == SDL_SCANCODE_ESCAPE);
    CHECK(macos_keycode_to_sdl_scancode(0x33) == SDL_SCANCODE_BACKSPACE);
    CHECK(macos_keycode_to_sdl_scancode(0x75) == SDL_SCANCODE_DELETE);
    CHECK(macos_keycode_to_sdl_scancode(0x39) == SDL_SCANCODE_CAPSLOCK);
    CHECK(macos_keycode_to_sdl_scancode(0x37) == SDL_SCANCODE_LGUI);
    CHECK(macos_keycode_to_sdl_scancode(0x36) == SDL_SCANCODE_RGUI);
    CHECK(macos_keycode_to_sdl_scancode(0x38) == SDL_SCANCODE_LSHIFT);
    CHECK(macos_keycode_to_sdl_scancode(0x3C) == SDL_SCANCODE_RSHIFT);
    CHECK(macos_keycode_to_sdl_scancode(0x3A) == SDL_SCANCODE_LALT);
    CHECK(macos_keycode_to_sdl_scancode(0x3D) == SDL_SCANCODE_RALT);
    CHECK(macos_keycode_to_sdl_scancode(0x3B) == SDL_SCANCODE_LCTRL);
    CHECK(macos_keycode_to_sdl_scancode(0x3E) == SDL_SCANCODE_RCTRL);
    CHECK(macos_keycode_to_sdl_scancode(0x7B) == SDL_SCANCODE_LEFT);
    CHECK(macos_keycode_to_sdl_scancode(0x7C) == SDL_SCANCODE_RIGHT);
    CHECK(macos_keycode_to_sdl_scancode(0x7D) == SDL_SCANCODE_DOWN);
    CHECK(macos_keycode_to_sdl_scancode(0x7E) == SDL_SCANCODE_UP);
    CHECK(macos_keycode_to_sdl_scancode(0x73) == SDL_SCANCODE_HOME);
    CHECK(macos_keycode_to_sdl_scancode(0x77) == SDL_SCANCODE_END);
    CHECK(macos_keycode_to_sdl_scancode(0x74) == SDL_SCANCODE_PAGEUP);
    CHECK(macos_keycode_to_sdl_scancode(0x79) == SDL_SCANCODE_PAGEDOWN);
    CHECK(macos_keycode_to_sdl_scancode(0x7A) == SDL_SCANCODE_F1);
    CHECK(macos_keycode_to_sdl_scancode(0x78) == SDL_SCANCODE_F2);
    CHECK(macos_keycode_to_sdl_scancode(0x63) == SDL_SCANCODE_F3);
    CHECK(macos_keycode_to_sdl_scancode(0x76) == SDL_SCANCODE_F4);
    CHECK(macos_keycode_to_sdl_scancode(0x60) == SDL_SCANCODE_F5);
    CHECK(macos_keycode_to_sdl_scancode(0x61) == SDL_SCANCODE_F6);
    CHECK(macos_keycode_to_sdl_scancode(0x62) == SDL_SCANCODE_F7);
    CHECK(macos_keycode_to_sdl_scancode(0x64) == SDL_SCANCODE_F8);
    CHECK(macos_keycode_to_sdl_scancode(0x65) == SDL_SCANCODE_F9);
    CHECK(macos_keycode_to_sdl_scancode(0x6D) == SDL_SCANCODE_F10);
    CHECK(macos_keycode_to_sdl_scancode(0x67) == SDL_SCANCODE_F11);
    CHECK(macos_keycode_to_sdl_scancode(0x6F) == SDL_SCANCODE_F12);
    CHECK(macos_keycode_to_sdl_scancode(0x1B) == SDL_SCANCODE_MINUS);
    CHECK(macos_keycode_to_sdl_scancode(0x18) == SDL_SCANCODE_EQUALS);
    CHECK(macos_keycode_to_sdl_scancode(0x21) == SDL_SCANCODE_LEFTBRACKET);
    CHECK(macos_keycode_to_sdl_scancode(0x1E) == SDL_SCANCODE_RIGHTBRACKET);
    CHECK(macos_keycode_to_sdl_scancode(0x2A) == SDL_SCANCODE_BACKSLASH);
    CHECK(macos_keycode_to_sdl_scancode(0x29) == SDL_SCANCODE_SEMICOLON);
    CHECK(macos_keycode_to_sdl_scancode(0x27) == SDL_SCANCODE_APOSTROPHE);
    CHECK(macos_keycode_to_sdl_scancode(0x2B) == SDL_SCANCODE_COMMA);
    CHECK(macos_keycode_to_sdl_scancode(0x2F) == SDL_SCANCODE_PERIOD);
    CHECK(macos_keycode_to_sdl_scancode(0x2C) == SDL_SCANCODE_SLASH);
    CHECK(macos_keycode_to_sdl_scancode(0x32) == SDL_SCANCODE_GRAVE);
    CHECK(macos_keycode_to_sdl_scancode(0x52) == SDL_SCANCODE_KP_0);
    CHECK(macos_keycode_to_sdl_scancode(0x4C) == SDL_SCANCODE_KP_ENTER);
    CHECK(macos_keycode_to_sdl_scancode(0xFFFF) == SDL_SCANCODE_UNKNOWN);

    // 2. CGEventFlags -> SDL_Keymod conversion (both generic and left/right device masks).
    CHECK(macos_flags_to_sdl_mod(0) == SDL_KMOD_NONE);
    CHECK(macos_flags_to_sdl_mod(kMacosFlagCommand) == SDL_KMOD_LGUI);
    CHECK(macos_flags_to_sdl_mod(kMacosFlagCommand | kMacosDeviceRightCommand) == SDL_KMOD_RGUI);
    CHECK(macos_flags_to_sdl_mod(kMacosFlagShift | kMacosDeviceRightShift) == SDL_KMOD_RSHIFT);
    CHECK(macos_flags_to_sdl_mod(kMacosFlagControl | kMacosDeviceRightControl) == SDL_KMOD_RCTRL);
    CHECK(macos_flags_to_sdl_mod(kMacosFlagAlternate | kMacosDeviceRightAlternate) == SDL_KMOD_RALT);
    CHECK(
      macos_flags_to_sdl_mod(kMacosFlagCommand | kMacosFlagShift | kMacosFlagAlphaShift) ==
      static_cast<uint16_t>(SDL_KMOD_LGUI | SDL_KMOD_LSHIFT | SDL_KMOD_CAPS)
    );

    // 3. System shortcut interception rules.
    CHECK(should_macos_tap_intercept_key(SDL_SCANCODE_SPACE, SDL_KMOD_LGUI, false));
    CHECK(should_macos_tap_intercept_key(SDL_SCANCODE_TAB, SDL_KMOD_LGUI, false));
    CHECK(should_macos_tap_intercept_key(SDL_SCANCODE_TAB, SDL_KMOD_LGUI | SDL_KMOD_LSHIFT, false));
    CHECK(should_macos_tap_intercept_key(SDL_SCANCODE_Q, SDL_KMOD_LGUI, false));
    CHECK(should_macos_tap_intercept_key(SDL_SCANCODE_H, SDL_KMOD_LGUI, false));
    CHECK(should_macos_tap_intercept_key(SDL_SCANCODE_M, SDL_KMOD_LGUI, false));
    CHECK(should_macos_tap_intercept_key(SDL_SCANCODE_GRAVE, SDL_KMOD_RGUI, false));
    CHECK(should_macos_tap_intercept_key(SDL_SCANCODE_SPACE, SDL_KMOD_LCTRL, false));
    CHECK(should_macos_tap_intercept_key(SDL_SCANCODE_LEFT, SDL_KMOD_LCTRL, false));
    CHECK(should_macos_tap_intercept_key(SDL_SCANCODE_RIGHT, SDL_KMOD_RCTRL, false));
    CHECK(should_macos_tap_intercept_key(SDL_SCANCODE_UP, SDL_KMOD_LCTRL, false));
    CHECK(should_macos_tap_intercept_key(SDL_SCANCODE_DOWN, SDL_KMOD_LCTRL, false));
    CHECK(should_macos_tap_intercept_key(SDL_SCANCODE_F2, SDL_KMOD_LCTRL, false));
    CHECK(should_macos_tap_intercept_key(SDL_SCANCODE_TAB, SDL_KMOD_LALT, false));
    CHECK(should_macos_tap_intercept_key(SDL_SCANCODE_SPACE, SDL_KMOD_LALT, false));
    CHECK(should_macos_tap_intercept_key(SDL_SCANCODE_ESCAPE, SDL_KMOD_RALT, false));
    CHECK(should_macos_tap_intercept_key(SDL_SCANCODE_F3, SDL_KMOD_NONE, false));
    CHECK(should_macos_tap_intercept_key(SDL_SCANCODE_F4, SDL_KMOD_NONE, false));
    CHECK(should_macos_tap_intercept_key(SDL_SCANCODE_F11, SDL_KMOD_NONE, false));
    CHECK(should_macos_tap_intercept_key(SDL_SCANCODE_F12, SDL_KMOD_NONE, false));
    CHECK(should_macos_tap_intercept_key(SDL_SCANCODE_CAPSLOCK, SDL_KMOD_NONE, false));
    CHECK(should_macos_tap_intercept_key(SDL_SCANCODE_CAPSLOCK, SDL_KMOD_NONE, true));

    // SideLantern local escape hotkeys must NEVER be swallowed (even if Command is held too).
    const uint16_t escape_chord = SDL_KMOD_LCTRL | SDL_KMOD_LALT | SDL_KMOD_LSHIFT;
    const uint16_t escape_with_gui = static_cast<uint16_t>(escape_chord | SDL_KMOD_LGUI);
    CHECK(!should_macos_tap_intercept_key(SDL_SCANCODE_Q, escape_chord, false));
    CHECK(!should_macos_tap_intercept_key(SDL_SCANCODE_Z, escape_chord, false));
    CHECK(!should_macos_tap_intercept_key(SDL_SCANCODE_F, escape_chord, false));
    CHECK(!should_macos_tap_intercept_key(SDL_SCANCODE_S, escape_chord, false));
    CHECK(!should_macos_tap_intercept_key(SDL_SCANCODE_Q, escape_with_gui, false));
    CHECK(!should_macos_tap_intercept_key(SDL_SCANCODE_Z, escape_with_gui, false));
    CHECK(!should_macos_tap_intercept_key(SDL_SCANCODE_F, escape_with_gui, false));
    CHECK(!should_macos_tap_intercept_key(SDL_SCANCODE_S, escape_with_gui, false));

    // Non-CapsLock FlagsChanged and normal typing must pass through untouched to SDL.
    CHECK(!should_macos_tap_intercept_key(SDL_SCANCODE_LGUI, SDL_KMOD_LGUI, true));
    CHECK(!should_macos_tap_intercept_key(SDL_SCANCODE_LCTRL, SDL_KMOD_LCTRL, true));
    CHECK(!should_macos_tap_intercept_key(SDL_SCANCODE_A, SDL_KMOD_NONE, false));
    CHECK(!should_macos_tap_intercept_key(SDL_SCANCODE_SPACE, SDL_KMOD_NONE, false));
    CHECK(!should_macos_tap_intercept_key(SDL_SCANCODE_A, SDL_KMOD_LSHIFT, false));
    CHECK(!should_macos_tap_intercept_key(SDL_SCANCODE_RETURN, SDL_KMOD_NONE, false));
    CHECK(!should_macos_tap_intercept_key(SDL_SCANCODE_C, SDL_KMOD_LCTRL, false));
    CHECK(!should_macos_tap_intercept_key(SDL_SCANCODE_F1, SDL_KMOD_NONE, false));
    CHECK(!should_macos_tap_intercept_key(SDL_SCANCODE_UNKNOWN, SDL_KMOD_LGUI, false));

    // 4. Tap-intercepted KeyUp consistency when modifier is released before the main key.
    {
      TapInterceptedScancodeSet tracked;
      // Cmd+Space Down intercepted -> Space marked.
      CHECK(should_macos_tap_intercept_key(SDL_SCANCODE_SPACE, SDL_KMOD_LGUI, false));
      tracked.mark(SDL_SCANCODE_SPACE);
      CHECK(tracked.contains(SDL_SCANCODE_SPACE));
      // User releases Cmd first; Space Up arrives with sdl_mod == 0.
      CHECK(!should_macos_tap_intercept_key(SDL_SCANCODE_SPACE, SDL_KMOD_NONE, false));
      CHECK(tracked.take(SDL_SCANCODE_SPACE));
      CHECK(!tracked.contains(SDL_SCANCODE_SPACE));
      CHECK(!tracked.take(SDL_SCANCODE_SPACE));

      // Non-intercepted key Up must return false.
      CHECK(!tracked.take(SDL_SCANCODE_A));
      // Clear resets all pending tracked keys.
      tracked.mark(SDL_SCANCODE_TAB);
      tracked.mark(SDL_SCANCODE_F11);
      tracked.clear();
      CHECK(!tracked.contains(SDL_SCANCODE_TAB));
      CHECK(!tracked.contains(SDL_SCANCODE_F11));
      // Out-of-range / unknown scancodes are ignored safely.
      tracked.mark(SDL_SCANCODE_UNKNOWN);
      CHECK(!tracked.take(SDL_SCANCODE_UNKNOWN));
    }

    // 5. Exhaustive truth table for macos_should_capture_system_keys().
    for (int mask = 0; mask < 32; ++mask) {
      const bool streaming = (mask & 1) != 0;
      const bool capture_system_keys = (mask & 2) != 0;
      const bool window_focused = (mask & 4) != 0;
      const bool absolute_mouse_mode = (mask & 8) != 0;
      const bool mouse_captured = (mask & 16) != 0;
      const bool expected = streaming && capture_system_keys && window_focused && (absolute_mouse_mode || mouse_captured);
      CHECK(
        macos_should_capture_system_keys(
          streaming,
          capture_system_keys,
          window_focused,
          absolute_mouse_mode,
          mouse_captured
        ) == expected
      );
    }

    // 6. MacosCapsLockTracker edge cases (exactly 1 pulse per physical tap).
    {
      MacosCapsLockTracker tracker;
      // Case A: Press+release pairs where AlphaShift stays latched across release.
      tracker.reset(false);
      CHECK(tracker.on_event(false, false, true, true, kMacosFlagAlphaShift));
      CHECK(!tracker.on_event(false, false, true, false, kMacosFlagAlphaShift));
      CHECK(tracker.on_event(false, false, true, true, 0));
      CHECK(!tracker.on_event(false, false, true, false, 0));

      // Case B: Toggle-only FlagsChanged with HID down on each press.
      tracker.reset(false);
      CHECK(tracker.on_event(false, false, true, true, kMacosFlagAlphaShift));
      CHECK(tracker.on_event(false, false, true, true, 0));

      // Case B2: Standard toggle-only mode (ABC-switch OFF):
      // Press 1 (hid=true, alpha=true) -> pulse; Press 2 (hid=false, alpha=false) -> pulse.
      tracker.reset(false);
      CHECK(tracker.on_event(false, false, true, true, kMacosFlagAlphaShift));
      CHECK(tracker.on_event(false, false, true, false, 0));
      CHECK(tracker.on_event(false, false, true, true, kMacosFlagAlphaShift));
      CHECK(tracker.on_event(false, false, true, false, 0));

      // Case B3: CapsLock starts ON at focus gain (reset(true)): first press (hid=false, alpha=false) -> pulse.
      tracker.reset(true);
      CHECK(tracker.on_event(false, false, true, false, 0));
      CHECK(tracker.on_event(false, false, true, true, kMacosFlagAlphaShift));

      // Case C: Chinese IME "Use Caps Lock key to switch to and from ABC" stateless short tap.
      tracker.reset(false);
      CHECK(tracker.on_event(false, false, true, true, kMacosDeviceAlphaShiftStateless));
      CHECK(!tracker.on_event(false, false, true, false, 0));

      // Case D: Long-press ON transition from stateless ABC flag to held AlphaShift does not double-fire.
      tracker.reset(false);
      CHECK(tracker.on_event(false, false, true, true, kMacosDeviceAlphaShiftStateless));
      CHECK(!tracker.on_event(false, false, true, true, kMacosFlagAlphaShift));
      CHECK(!tracker.on_event(false, false, true, false, kMacosFlagAlphaShift));

      // Case D2: Long-press OFF in ABC-switch mode when CapsLock starts ON does not double-fire.
      tracker.reset(true);
      CHECK(tracker.on_event(false, false, true, true, kMacosDeviceAlphaShiftStateless | kMacosFlagAlphaShift));
      CHECK(!tracker.on_event(false, false, true, true, 0));
      CHECK(!tracker.on_event(false, false, true, false, 0));

      // Case D3: Device-independent kMacosFlagAlphaShiftStateless (0x01000000ULL) behaves identically to 0x80ULL.
      CHECK(kMacosFlagAlphaShiftStateless == 0x01000000ULL);
      tracker.reset(false);
      CHECK(tracker.on_event(false, false, true, true, kMacosFlagAlphaShiftStateless));
      CHECK(!tracker.on_event(false, false, true, false, 0));
      tracker.reset(false);
      CHECK(tracker.on_event(false, false, true, false, kMacosFlagAlphaShiftStateless));
      CHECK(!tracker.on_event(false, false, true, false, 0));
      tracker.reset(false);
      CHECK(tracker.on_event(false, false, true, true, kMacosFlagAlphaShiftStateless));
      CHECK(!tracker.on_event(false, false, true, true, kMacosFlagAlphaShift));
      CHECK(!tracker.on_event(false, false, true, false, kMacosFlagAlphaShift));
      tracker.reset(true);
      CHECK(tracker.on_event(false, false, true, true, kMacosFlagAlphaShiftStateless | kMacosFlagAlphaShift));
      CHECK(!tracker.on_event(false, false, true, true, 0));
      CHECK(!tracker.on_event(false, false, true, false, 0));

      // Case E: Ultra-fast tap where HID is already up when FlagsChanged runs.
      tracker.reset(false);
      CHECK(tracker.on_event(false, false, true, false, kMacosDeviceAlphaShiftStateless));
      CHECK(!tracker.on_event(false, false, true, false, 0));
      CHECK(tracker.on_event(false, false, true, false, kMacosFlagAlphaShift));
      CHECK(tracker.on_event(false, false, true, false, 0));

      // Case F: Explicit KeyDown (with repeat) + KeyUp.
      tracker.reset(false);
      CHECK(tracker.on_event(true, false, false, true, 0));
      CHECK(!tracker.on_event(true, false, false, true, 0));
      CHECK(!tracker.on_event(false, true, false, false, 0));
      CHECK(tracker.on_event(true, false, false, true, 0));
    }

    // 7. SDL user event pack/unpack round-trip.
    {
      SDL_Event ev {};
      const CapturedKeyEvent original {SDL_SCANCODE_SPACE, CapturedKeyAction::Down, SDL_KMOD_LGUI | SDL_KMOD_LSHIFT};
      pack_captured_key_user_event(ev, 0x8123, original);
      CHECK(ev.type == 0x8123);
      const CapturedKeyEvent decoded = unpack_captured_key_user_event(ev);
      CHECK(decoded.scancode == original.scancode);
      CHECK(decoded.action == original.action);
      CHECK(decoded.sdl_mod == original.sdl_mod);

      pack_captured_key_user_event(ev, 0x8123, {SDL_SCANCODE_CAPSLOCK, CapturedKeyAction::CapsLockTap, 0});
      const CapturedKeyEvent caps_decoded = unpack_captured_key_user_event(ev);
      CHECK(caps_decoded.scancode == SDL_SCANCODE_CAPSLOCK);
      CHECK(caps_decoded.action == CapturedKeyAction::CapsLockTap);
      CHECK(caps_decoded.sdl_mod == 0);
    }

    // 8. CapsLock pulse helper emits paired VK_CAPITAL DOWN + UP without sticking in pressed_keys.
    {
      struct SentEvent {
        short key_code;
        char action;
        char modifiers;
        char flags;
      };

      std::vector<SentEvent> sent;
      std::unordered_map<int, KeyMapping> pressed_keys;
      emit_capslock_tap_pulse([&](short key_code, char action, char modifiers, char flags) {
        sent.push_back({key_code, action, modifiers, flags});
      });
      CHECK(sent.size() == 2);
      CHECK(sent[0].key_code == static_cast<short>(0x8000 | kVkCapital));
      CHECK(sent[0].action == KEY_ACTION_DOWN);
      CHECK(sent[0].modifiers == 0 && sent[0].flags == 0);
      CHECK(sent[1].key_code == static_cast<short>(0x8000 | kVkCapital));
      CHECK(sent[1].action == KEY_ACTION_UP);
      CHECK(sent[1].modifiers == 0 && sent[1].flags == 0);
      CHECK(pressed_keys.empty());
    }

    // 9. Modifier release helper clears exact side, clears opposite side when group is cleared,
    //    and stays idempotent when a key is not in pressed_keys.
    {
      CHECK(should_macos_tap_emit_modifier_up(SDL_SCANCODE_LGUI, SDL_KMOD_NONE));
      CHECK(should_macos_tap_emit_modifier_up(SDL_SCANCODE_RGUI, SDL_KMOD_LGUI));
      CHECK(!should_macos_tap_emit_modifier_up(SDL_SCANCODE_LGUI, SDL_KMOD_LGUI));
      CHECK(should_macos_tap_emit_modifier_up(SDL_SCANCODE_LCTRL, SDL_KMOD_NONE));
      CHECK(!should_macos_tap_emit_modifier_up(SDL_SCANCODE_RCTRL, SDL_KMOD_RCTRL));
      CHECK(should_macos_tap_emit_modifier_up(SDL_SCANCODE_LSHIFT, SDL_KMOD_NONE));
      CHECK(!should_macos_tap_emit_modifier_up(SDL_SCANCODE_RSHIFT, SDL_KMOD_RSHIFT));
      CHECK(should_macos_tap_emit_modifier_up(SDL_SCANCODE_LALT, SDL_KMOD_NONE));
      CHECK(!should_macos_tap_emit_modifier_up(SDL_SCANCODE_RALT, SDL_KMOD_RALT));
      CHECK(!should_macos_tap_emit_modifier_up(SDL_SCANCODE_SPACE, SDL_KMOD_NONE));

      std::unordered_map<int, KeyMapping> pressed_keys;
      std::vector<SDL_Scancode> released;
      const auto release_from_map = [&](SDL_Scancode sc, uint16_t /*mod*/) {
        if (pressed_keys.erase(static_cast<int>(sc)) > 0) {
          released.push_back(sc);
        }
      };

      // Exact side release while opposite side remains held: only RGUI is released.
      pressed_keys[static_cast<int>(SDL_SCANCODE_LGUI)] = sdl_scancode_to_vk(SDL_SCANCODE_LGUI);
      pressed_keys[static_cast<int>(SDL_SCANCODE_RGUI)] = sdl_scancode_to_vk(SDL_SCANCODE_RGUI);
      release_captured_key_up(SDL_SCANCODE_RGUI, SDL_KMOD_LGUI, release_from_map);
      CHECK(released.size() == 1 && released[0] == SDL_SCANCODE_RGUI);
      CHECK(pressed_keys.count(static_cast<int>(SDL_SCANCODE_LGUI)) == 1);
      CHECK(pressed_keys.count(static_cast<int>(SDL_SCANCODE_RGUI)) == 0);

      // Device-independent fallback mismatch: LGUI was synthetically inserted by sync_missing_modifiers_down,
      // user releases RGUI with SDL_KMOD_GUI now cleared -> LGUI is released too.
      released.clear();
      release_captured_key_up(SDL_SCANCODE_RGUI, SDL_KMOD_NONE, release_from_map);
      CHECK(released.size() == 1 && released[0] == SDL_SCANCODE_LGUI);
      CHECK(pressed_keys.empty());

      // Full group clear when both sides are present releases both exact and opposite sides.
      released.clear();
      pressed_keys[static_cast<int>(SDL_SCANCODE_LCTRL)] = sdl_scancode_to_vk(SDL_SCANCODE_LCTRL);
      pressed_keys[static_cast<int>(SDL_SCANCODE_RCTRL)] = sdl_scancode_to_vk(SDL_SCANCODE_RCTRL);
      pressed_keys[static_cast<int>(SDL_SCANCODE_LSHIFT)] = sdl_scancode_to_vk(SDL_SCANCODE_LSHIFT);
      release_captured_key_up(SDL_SCANCODE_RCTRL, SDL_KMOD_LSHIFT, release_from_map);
      CHECK(released.size() == 2);
      CHECK(released[0] == SDL_SCANCODE_RCTRL && released[1] == SDL_SCANCODE_LCTRL);
      CHECK(pressed_keys.size() == 1 && pressed_keys.count(static_cast<int>(SDL_SCANCODE_LSHIFT)) == 1);

      // Idempotency: releasing a key/group not in pressed_keys emits zero UP events.
      released.clear();
      release_captured_key_up(SDL_SCANCODE_LALT, SDL_KMOD_NONE, release_from_map);
      release_captured_key_up(SDL_SCANCODE_RGUI, SDL_KMOD_NONE, release_from_map);
      CHECK(released.empty());
      CHECK(pressed_keys.size() == 1 && pressed_keys.count(static_cast<int>(SDL_SCANCODE_LSHIFT)) == 1);
    }

    // 10. Autorepeat of a non-intercepted key while a modifier is held must NOT mark tracked
    //     intercepted scancodes or steal KeyUp from SDL.
    {
      TapInterceptedScancodeSet tracked;
      // Space pressed without modifiers -> PassThrough (owned by SDL, not marked in tracked).
      CHECK(decide_macos_tap_key_down(SDL_SCANCODE_SPACE, SDL_KMOD_NONE, false) == TapKeyDownDecision::PassThrough);
      CHECK(!tracked.contains(SDL_SCANCODE_SPACE));

      // User presses Cmd while still holding Space; autorepeat Space Down arrives with LGUI held.
      const TapKeyDownDecision repeat_decision =
        decide_macos_tap_key_down(SDL_SCANCODE_SPACE, SDL_KMOD_LGUI, true);
      CHECK(repeat_decision == TapKeyDownDecision::SwallowRepeat);
      if (repeat_decision == TapKeyDownDecision::InterceptAndForward) {
        tracked.mark(SDL_SCANCODE_SPACE);
      }
      // Space must remain unmarked so SDL still receives the matching KeyUp.
      CHECK(!tracked.contains(SDL_SCANCODE_SPACE));
      CHECK(!tracked.take(SDL_SCANCODE_SPACE));

      // Conversely, a fresh intercepted Cmd+Space Down IS marked, autorepeat keeps it marked,
      // and matching Space Up is taken by the tap.
      const TapKeyDownDecision fresh_chord =
        decide_macos_tap_key_down(SDL_SCANCODE_SPACE, SDL_KMOD_LGUI, false);
      CHECK(fresh_chord == TapKeyDownDecision::InterceptAndForward);
      if (fresh_chord == TapKeyDownDecision::InterceptAndForward) {
        tracked.mark(SDL_SCANCODE_SPACE);
      }
      CHECK(decide_macos_tap_key_down(SDL_SCANCODE_SPACE, SDL_KMOD_LGUI, true) == TapKeyDownDecision::SwallowRepeat);
      CHECK(tracked.contains(SDL_SCANCODE_SPACE));
      CHECK(tracked.take(SDL_SCANCODE_SPACE));

      // Non-intercepted autorepeat and local escape hotkeys always pass through.
      CHECK(decide_macos_tap_key_down(SDL_SCANCODE_A, SDL_KMOD_NONE, true) == TapKeyDownDecision::PassThrough);
      CHECK(
        decide_macos_tap_key_down(
          SDL_SCANCODE_Q,
          static_cast<uint16_t>(SDL_KMOD_LCTRL | SDL_KMOD_LALT | SDL_KMOD_LSHIFT),
          false
        ) == TapKeyDownDecision::PassThrough
      );
    }

    // 11. IPC set_capture_keys(false) releases held keys strictly before apply_input_grab().
    {
      bool capture_system_keys = true;
      std::vector<std::string> call_order;
      std::unordered_map<int, KeyMapping> pressed_keys;
      pressed_keys[static_cast<int>(SDL_SCANCODE_SPACE)] = sdl_scancode_to_vk(SDL_SCANCODE_SPACE);

      apply_capture_keys_toggle(
        capture_system_keys,
        false,
        [&]() {
          call_order.push_back("release_pressed_keys");
          pressed_keys.clear();
        },
        [&]() {
          call_order.push_back("apply_input_grab");
          CHECK(!capture_system_keys);
          CHECK(pressed_keys.empty());
        }
      );
      CHECK(!capture_system_keys);
      CHECK(call_order.size() == 2);
      CHECK(call_order[0] == "release_pressed_keys");
      CHECK(call_order[1] == "apply_input_grab");

      // Transitions other than true -> false must not spuriously call release_pressed_keys().
      for (const bool next : {false, true, true}) {
        call_order.clear();
        apply_capture_keys_toggle(
          capture_system_keys,
          next,
          [&]() {
            call_order.push_back("release_pressed_keys");
          },
          [&]() {
            call_order.push_back("apply_input_grab");
          }
        );
        CHECK(capture_system_keys == next);
        CHECK(call_order.size() == 1 && call_order[0] == "apply_input_grab");
      }
    }

#if defined(__APPLE__)
    // 12. Native MacosKeyCapture start/set_active/stop lifecycle smoke test (safe with or without Accessibility).
    {
      MacosKeyCapture capture;
      CHECK(!capture.is_available());
      const bool started = capture.start([](const CapturedKeyEvent &) {
      });
      CHECK(capture.is_available() == started);
      capture.set_active(true);
      capture.clear_intercepted_keys();
      capture.set_active(false);
      capture.stop();
      CHECK(!capture.is_available());
    }
#endif
    if (g_failures == 0) {
      std::cout << "PASS: macos_key_capture_logic\n";
    }
  }

  /**
   * @brief Verify MicForwarder protocol framing, stream-modes parsing, hold window, ducking, and mic IPC.
   */
  void test_mic_forwarding_and_ducking() {
    // 1. Stream-modes XML capability parsing (stock Sunshine vs SideLantern host).
    const auto stock_caps = parse_stream_modes_mic_caps(R"(<root status_code="200" version="1"></root>)");
    CHECK(!stock_caps.supported);

    const auto sl_caps = parse_stream_modes_mic_caps(
      R"(<root status_code="200" mic_version="1" mic_enabled="1" mic_driver_ready="1" mic_auto_trigger="1"></root>)"
    );
    CHECK(sl_caps.supported);
    CHECK(sl_caps.version == 1);
    CHECK(sl_caps.enabled);
    CHECK(sl_caps.driver_ready);
    CHECK(sl_caps.auto_trigger);

    // 2. Binary audio frame header & WebSocket client framing / server parser.
    const auto frame = build_mic_audio_frame(kMicFlagVadSpeech, 0x0102, 0x01020304U, "opus");
    CHECK(frame.size() == 12);
    CHECK(static_cast<uint8_t>(frame[0]) == 0x11);
    CHECK(static_cast<uint8_t>(frame[2]) == 0x01 && static_cast<uint8_t>(frame[3]) == 0x02);
    CHECK(static_cast<uint8_t>(frame[4]) == 0x01 && static_cast<uint8_t>(frame[7]) == 0x04);

    const auto masked = encode_client_ws_frame(0x2, frame, 0x11223344U);
    CHECK(masked.size() == 2 + 4 + frame.size());
    CHECK((static_cast<uint8_t>(masked[1]) & 0x80U) != 0);

    CHECK(compute_client_ws_accept("dGhlIHNhbXBsZSBub25jZQ==") == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=");

    // Fragmented unmasked server frame parser.
    ClientWsParser parser;
    std::vector<ClientWsParser::Message> msgs;
    std::string frag1;
    frag1.push_back(0x01);  // FIN=0, text
    frag1.push_back(0x05);
    frag1.append("hello");
    std::string frag2;
    frag2.push_back(static_cast<char>(0x80));  // FIN=1, continuation
    frag2.push_back(0x06);
    frag2.append("_world");
    CHECK(parser.feed(frag1, msgs));
    CHECK(msgs.empty());
    CHECK(parser.feed(frag2, msgs));
    CHECK(msgs.size() == 1);
    CHECK(msgs[0].opcode == 0x1 && msgs[0].payload == "hello_world");

    // 3. MicStateMachine Auto hold window, Manual toggle, Off, Mute, and ducking.
    MicStateMachine sm(MicMode::Auto);
    sm.set_host_caps(true, true, true, true);
    sm.set_ws_connected(true);
    const auto t0 = MicStateMachine::clock_t::now();
    CHECK(!sm.evaluate_capture(t0));

    sm.on_host_demand(true, 10000, t0);
    CHECK(sm.evaluate_capture(t0));
    auto snap = sm.snapshot(t0, 0.5f);
    CHECK(snap.ui_state == MicUiState::DemandedActive);
    CHECK(snap.ducking_active);
    CHECK(snap.first_auto_banner);

    // Demand stops -> remains capturing for 10s hold window, stops after hold expires.
    sm.on_host_demand(false, 10000, t0 + std::chrono::milliseconds(500));
    CHECK(sm.evaluate_capture(t0 + std::chrono::milliseconds(5000)));
    CHECK(!sm.evaluate_capture(t0 + std::chrono::milliseconds(10500)));

    // Mute suppresses capture while demand is active.
    sm.on_host_demand(true, 10000, t0 + std::chrono::milliseconds(11000));
    sm.toggle_mute_or_manual();
    CHECK(!sm.evaluate_capture(t0 + std::chrono::milliseconds(11000)));
    CHECK(sm.snapshot(t0 + std::chrono::milliseconds(11000)).ui_state == MicUiState::Muted);

    // Manual mode toggles independently of host demand.
    sm.set_mode(MicMode::Manual);
    CHECK(!sm.evaluate_capture(t0 + std::chrono::milliseconds(12000)));
    sm.toggle_mute_or_manual();
    CHECK(sm.evaluate_capture(t0 + std::chrono::milliseconds(12000)));
    CHECK(sm.snapshot(t0 + std::chrono::milliseconds(12000)).ui_state == MicUiState::ManualActive);

    // Off mode disables capture completely.
    sm.set_mode(MicMode::Off);
    CHECK(!sm.evaluate_capture(t0 + std::chrono::milliseconds(12000)));
    CHECK(sm.snapshot(t0 + std::chrono::milliseconds(12000)).ui_state == MicUiState::Disabled);

    // 4. AudioPlayer auto-ducking gain ramp (-15 dB ~ 0.1778).
    float gain = 1.0f;
    for (int i = 0; i < 48000; ++i) {
      gain = AudioPlayer::step_ducking_gain(gain, true, 48000);
    }
    CHECK(gain > 0.17f && gain < 0.185f);
    for (int i = 0; i < 48000; ++i) {
      gain = AudioPlayer::step_ducking_gain(gain, false, 48000);
    }
    CHECK(gain > 0.999f && gain <= 1.0f);

    // 5. Hotkey & IPC commands for mic forwarding + secret cleansing.
    CHECK(detect_local_hotkey(SDL_SCANCODE_M, SDL_KMOD_LCTRL | SDL_KMOD_LALT | SDL_KMOD_LSHIFT) == LocalHotkey::ToggleMic);

    std::string line = R"({
      "type":"start",
      "hostAddress":"127.0.0.1",
      "rtspSessionUrl":"rtsp://127.0.0.1:48010",
      "riKeyHex":"0123456789ABCDEF0123456789ABCDEF",
      "clientCertPem":"CERT",
      "clientKeyPem":"SECRET_KEY_MATERIAL",
      "serverCertPem":"SRV",
      "hostHeader":"127.0.0.1:47984",
      "micMode":"manual"
    })";
    IpcCommand cmd;
    std::string code;
    std::string msg;
    CHECK(parse_ipc_command(line, cmd, code, msg));
    CHECK(line.empty());
    CHECK(cmd.start.client_cert_pem == "CERT");
    CHECK(cmd.start.client_key_pem == "SECRET_KEY_MATERIAL");
    CHECK(cmd.start.server_cert_pem == "SRV");
    CHECK(cmd.start.host_header == "127.0.0.1:47984");
    CHECK(cmd.start.mic_mode == "manual");

    std::string set_mode_line = R"({"type":"set_mic_mode","mode":"off"})";
    CHECK(parse_ipc_command(set_mode_line, cmd, code, msg));
    CHECK(cmd.type == IpcCommandType::SetMicMode && cmd.mic_mode == "off");

    std::string toggle_line = R"({"type":"toggle_mic_mute"})";
    CHECK(parse_ipc_command(toggle_line, cmd, code, msg));
    CHECK(cmd.type == IpcCommandType::ToggleMicMute);

#ifndef _WIN32
    // 6. Live mTLS HTTPS -> /sidelantern/v1/stream-modes -> WSS /sidelantern/v1/mic loopback via MicForwarder.
    {
      auto gen_pem_pair = [](const char *cn, std::string &cert_pem, std::string &key_pem) -> bool {
        EVP_PKEY *pkey = EVP_RSA_gen(2048);
        if (!pkey) {
          return false;
        }
        X509 *x509 = X509_new();
        ASN1_INTEGER_set(X509_get_serialNumber(x509), 1);
        X509_gmtime_adj(X509_get_notBefore(x509), 0);
        X509_gmtime_adj(X509_get_notAfter(x509), 31536000L);
        X509_set_pubkey(x509, pkey);
        X509_NAME *name = X509_NAME_new();
        X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC, reinterpret_cast<const unsigned char *>(cn), -1, -1, 0);
        X509_set_subject_name(x509, name);
        X509_set_issuer_name(x509, name);
        X509_NAME_free(name);
        X509_sign(x509, pkey, EVP_sha256());

        BIO *cbio = BIO_new(BIO_s_mem());
        PEM_write_bio_X509(cbio, x509);
        char *cdata = nullptr;
        const long clen = BIO_get_mem_data(cbio, &cdata);
        cert_pem.assign(cdata, static_cast<size_t>(clen));
        BIO_free(cbio);

        BIO *kbio = BIO_new(BIO_s_mem());
        PEM_write_bio_PrivateKey(kbio, pkey, nullptr, nullptr, 0, nullptr, nullptr);
        char *kdata = nullptr;
        const long klen = BIO_get_mem_data(kbio, &kdata);
        key_pem.assign(kdata, static_cast<size_t>(klen));
        BIO_free(kbio);

        X509_free(x509);
        EVP_PKEY_free(pkey);
        return true;
      };

      std::string srv_cert, srv_key, cli_cert, cli_key;
      CHECK(gen_pem_pair("SideLantern Loopback Server", srv_cert, srv_key));
      CHECK(gen_pem_pair("SideLantern Loopback Client", cli_cert, cli_key));

      SSL_CTX *ctx = SSL_CTX_new(TLS_server_method());
      CHECK(ctx != nullptr);
      BIO *sc_bio = BIO_new_mem_buf(srv_cert.data(), static_cast<int>(srv_cert.size()));
      X509 *sx = PEM_read_bio_X509(sc_bio, nullptr, nullptr, nullptr);
      SSL_CTX_use_certificate(ctx, sx);
      X509_free(sx);
      BIO_free(sc_bio);
      BIO *sk_bio = BIO_new_mem_buf(srv_key.data(), static_cast<int>(srv_key.size()));
      EVP_PKEY *sp = PEM_read_bio_PrivateKey(sk_bio, nullptr, nullptr, nullptr);
      SSL_CTX_use_PrivateKey(ctx, sp);
      EVP_PKEY_free(sp);
      BIO_free(sk_bio);
      SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER | SSL_VERIFY_FAIL_IF_NO_PEER_CERT, [](int, X509_STORE_CTX *) {
        return 1;
      });

      const int listen_fd = socket(AF_INET, SOCK_STREAM, 0);
      CHECK(listen_fd >= 0);
      int yes = 1;
      setsockopt(listen_fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
      sockaddr_in addr {};
      addr.sin_family = AF_INET;
      addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
      addr.sin_port = 0;
      CHECK(bind(listen_fd, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) == 0);
      CHECK(listen(listen_fd, 4) == 0);
      socklen_t addr_len = sizeof(addr);
      CHECK(getsockname(listen_fd, reinterpret_cast<sockaddr *>(&addr), &addr_len) == 0);
      const int port = ntohs(addr.sin_port);

      // 6a. Empty server_cert_pem must fail closed without contacting any server.
      {
        MicForwarder fail_closed;
        MicForwarderConfig bad_cfg;
        bad_cfg.host_address = "127.0.0.1";
        bad_cfg.https_port = port;
        bad_cfg.client_cert_pem = cli_cert;
        bad_cfg.client_key_pem = cli_key;
        bad_cfg.server_cert_pem.clear();
        std::atomic<int> bad_status_calls {0};
        fail_closed.start(
          std::move(bad_cfg),
          [](bool) {
          },
          [&]() {
            bad_status_calls.fetch_add(1);
          }
        );
        SDL_Delay(60);
        CHECK(!fail_closed.status().ws_connected);
        CHECK(!fail_closed.status().supported);
        fail_closed.stop();
        // Only the final stop() notification should run; no probe or WS connection happened.
        CHECK(bad_status_calls.load() <= 1);
      }

      std::atomic<bool> got_client_mic_state {false};
      std::atomic<bool> saw_client_cert {false};
      std::thread srv_thread([&]() {
        auto make_server_ws_text = [](std::string_view payload) {
          std::string out;
          out.push_back(static_cast<char>(0x81));
          if (payload.size() < 126) {
            out.push_back(static_cast<char>(payload.size()));
          } else {
            out.push_back(static_cast<char>(126));
            out.push_back(static_cast<char>((payload.size() >> 8) & 0xFF));
            out.push_back(static_cast<char>(payload.size() & 0xFF));
          }
          out.append(payload);
          return out;
        };

        // Connection 1: /sidelantern/v1/stream-modes, Connection 2: WSS /sidelantern/v1/mic.
        for (int conn_idx = 0; conn_idx < 2; ++conn_idx) {
          const int cfd = accept(listen_fd, nullptr, nullptr);
          if (cfd < 0) {
            break;
          }
          SSL *ssl = SSL_new(ctx);
          SSL_set_fd(ssl, cfd);
          if (SSL_accept(ssl) != 1) {
            SSL_free(ssl);
            close(cfd);
            break;
          }
          X509 *peer = SSL_get1_peer_certificate(ssl);
          if (peer) {
            saw_client_cert.store(true);
            X509_free(peer);
          }

          std::string req;
          char rbuf[2048];
          while (req.find("\r\n\r\n") == std::string::npos) {
            const int n = SSL_read(ssl, rbuf, sizeof(rbuf));
            if (n <= 0) {
              break;
            }
            req.append(rbuf, static_cast<size_t>(n));
          }

          if (req.find("GET /sidelantern/v1/stream-modes") != std::string::npos) {
            const std::string body =
              R"(<?xml version="1.0"?><root status_code="200" mic_version="1" mic_enabled="1" mic_driver_ready="1" mic_auto_trigger="1"/>)";
            const std::string resp =
              "HTTP/1.1 200 OK\r\nContent-Length: " + std::to_string(body.size()) + "\r\nConnection: close\r\n\r\n" + body;
            SSL_write(ssl, resp.data(), static_cast<int>(resp.size()));
            SSL_shutdown(ssl);
            SSL_free(ssl);
            close(cfd);
            continue;
          }

          const auto key_pos = req.find("Sec-WebSocket-Key: ");
          std::string ws_key;
          if (key_pos != std::string::npos) {
            const auto line_end = req.find("\r\n", key_pos);
            ws_key = req.substr(key_pos + 19, line_end - (key_pos + 19));
          }
          const std::string accept_key = compute_client_ws_accept(ws_key);
          const std::string hs =
            "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " +
            accept_key + "\r\n\r\n";
          SSL_write(ssl, hs.data(), static_cast<int>(hs.size()));

          const auto hello_f = make_server_ws_text(R"({"type":"hello","version":1,"driver_ready":true,"auto_trigger":true})");
          const auto demand_f = make_server_ws_text(R"({"type":"mic_demand","active":true,"hold_hint_ms":10000})");
          SSL_write(ssl, hello_f.data(), static_cast<int>(hello_f.size()));
          SSL_write(ssl, demand_f.data(), static_cast<int>(demand_f.size()));

          // Wait briefly for client's mic_state frame, then hold WSS open until client stops.
          char ws_buf[2048];
          while (true) {
            const int n = SSL_read(ssl, ws_buf, sizeof(ws_buf));
            if (n <= 0) {
              break;
            }
            if (n > 6) {
              const uint8_t b1 = static_cast<uint8_t>(ws_buf[1]);
              const size_t plen = b1 & 0x7FU;
              if ((b1 & 0x80U) != 0 && static_cast<size_t>(n) >= 6 + plen) {
                std::string decoded(plen, '\0');
                for (size_t i = 0; i < plen; ++i) {
                  decoded[i] = static_cast<char>(static_cast<uint8_t>(ws_buf[6 + i]) ^ static_cast<uint8_t>(ws_buf[2 + (i & 3U)]));
                }
                if (decoded.find("mic_state") != std::string::npos) {
                  got_client_mic_state.store(true);
                }
              }
            }
          }
          SSL_shutdown(ssl);
          SSL_free(ssl);
          close(cfd);
        }
      });

      MicForwarder forwarder;
      MicForwarderConfig cfg;
      cfg.host_address = "127.0.0.1";
      cfg.https_port = port;
      cfg.client_cert_pem = cli_cert;
      cfg.client_key_pem = cli_key;
      cfg.server_cert_pem = srv_cert;
      cfg.initial_mode = MicMode::Auto;

      std::atomic<int> status_updates {0};
      forwarder.start(
        std::move(cfg),
        [](bool) {
        },
        [&]() {
          status_updates.fetch_add(1);
        }
      );

      for (int i = 0; i < 60 && !got_client_mic_state.load(); ++i) {
        SDL_Delay(25);
      }
      const auto live_snap = forwarder.status();
      CHECK(saw_client_cert.load());
      CHECK(got_client_mic_state.load());
      CHECK(live_snap.supported);
      CHECK(live_snap.driver_ready);
      CHECK(live_snap.auto_trigger);
      // Audio subsystem is uninitialized in unit tests so SDL recording fails cleanly with UiState::Error & no ducking.
      CHECK(live_snap.ui_state == MicUiState::Error);
      CHECK(!live_snap.capturing);
      CHECK(!live_snap.ducking_active);
      CHECK(status_updates.load() > 0);

      forwarder.stop();
      srv_thread.join();
      close(listen_fd);
      SSL_CTX_free(ctx);
    }

    // 7. Security & state hardening: ClientWsParser fragmentation caps, capture-error HUD, and case-sensitive Sec-WebSocket-Accept.
    {
      const auto err_now = MicStateMachine::clock_t::now();
      MicStateMachine err_sm(MicMode::Auto);
      err_sm.set_host_caps(true, true, true, true);
      err_sm.set_ws_connected(true);
      err_sm.on_host_demand(true, 10000, err_now);
      err_sm.set_capture_error(true);
      const auto err_snap = err_sm.snapshot(err_now, 0.8f);
      CHECK(err_snap.ui_state == MicUiState::Error);
      CHECK(!err_snap.capturing);
      CHECK(!err_snap.ducking_active);
      CHECK(err_snap.input_level == 0.0f);
      err_sm.set_capture_error(false);
      CHECK(err_sm.snapshot(err_now, 0.5f).ui_state == MicUiState::DemandedActive);
      CHECK(err_sm.snapshot(err_now, 0.5f).ducking_active);

      ClientWsParser parser;
      std::vector<ClientWsParser::Message> msgs;
      // Reserved opcode 0x3 rejected.
      CHECK(!parser.feed(std::string("\x83\x00", 2), msgs));
      parser.reset();
      // Fragmented control frame (!fin ping) rejected.
      CHECK(!parser.feed(std::string("\x09\x00", 2), msgs));
      parser.reset();
      // Oversized control frame (126-byte ping) rejected.
      std::string big_ping("\x89\x7E\x00\x7E", 4);
      big_ping.append(126, 'p');
      CHECK(!parser.feed(big_ping, msgs));
      parser.reset();
      // Fragmented continuation total > 65536 rejected.
      std::string frag1("\x01\x7E", 2);
      frag1.push_back(static_cast<char>((40000 >> 8) & 0xFF));
      frag1.push_back(static_cast<char>(40000 & 0xFF));
      frag1.append(40000, 'a');
      std::string frag2("\x80\x7E", 2);
      frag2.push_back(static_cast<char>((25537 >> 8) & 0xFF));
      frag2.push_back(static_cast<char>(25537 & 0xFF));
      frag2.append(25537, 'b');
      CHECK(parser.feed(frag1, msgs));
      CHECK(msgs.empty());
      CHECK(!parser.feed(frag2, msgs));
    }

    // 8. Transient initial probe retry + case-sensitive Sec-WebSocket-Accept + disabled re-probe without deadlock.
    {
      auto gen_pem_pair = [](const char *cn, std::string &cert_pem, std::string &key_pem) -> bool {
        EVP_PKEY *pkey = EVP_RSA_gen(2048);
        if (!pkey) {
          return false;
        }
        X509 *x509 = X509_new();
        ASN1_INTEGER_set(X509_get_serialNumber(x509), 2);
        X509_gmtime_adj(X509_get_notBefore(x509), 0);
        X509_gmtime_adj(X509_get_notAfter(x509), 31536000L);
        X509_set_pubkey(x509, pkey);
        X509_NAME *name = X509_NAME_new();
        X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC, reinterpret_cast<const unsigned char *>(cn), -1, -1, 0);
        X509_set_subject_name(x509, name);
        X509_set_issuer_name(x509, name);
        X509_NAME_free(name);
        X509_sign(x509, pkey, EVP_sha256());

        BIO *cbio = BIO_new(BIO_s_mem());
        PEM_write_bio_X509(cbio, x509);
        char *cdata = nullptr;
        const long clen = BIO_get_mem_data(cbio, &cdata);
        cert_pem.assign(cdata, static_cast<size_t>(clen));
        BIO_free(cbio);

        BIO *kbio = BIO_new(BIO_s_mem());
        PEM_write_bio_PrivateKey(kbio, pkey, nullptr, nullptr, 0, nullptr, nullptr);
        char *kdata = nullptr;
        const long klen = BIO_get_mem_data(kbio, &kdata);
        key_pem.assign(kdata, static_cast<size_t>(klen));
        BIO_free(kbio);

        X509_free(x509);
        EVP_PKEY_free(pkey);
        return true;
      };

      std::string srv_cert, srv_key, cli_cert, cli_key;
      CHECK(gen_pem_pair("SideLantern Retry Server", srv_cert, srv_key));
      CHECK(gen_pem_pair("SideLantern Retry Client", cli_cert, cli_key));

      SSL_CTX *ctx = SSL_CTX_new(TLS_server_method());
      CHECK(ctx != nullptr);
      BIO *sc_bio = BIO_new_mem_buf(srv_cert.data(), static_cast<int>(srv_cert.size()));
      X509 *sx = PEM_read_bio_X509(sc_bio, nullptr, nullptr, nullptr);
      SSL_CTX_use_certificate(ctx, sx);
      X509_free(sx);
      BIO_free(sc_bio);
      BIO *sk_bio = BIO_new_mem_buf(srv_key.data(), static_cast<int>(srv_key.size()));
      EVP_PKEY *sp = PEM_read_bio_PrivateKey(sk_bio, nullptr, nullptr, nullptr);
      SSL_CTX_use_PrivateKey(ctx, sp);
      EVP_PKEY_free(sp);
      BIO_free(sk_bio);
      SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER | SSL_VERIFY_FAIL_IF_NO_PEER_CERT, [](int, X509_STORE_CTX *) {
        return 1;
      });

      const int listen_fd = socket(AF_INET, SOCK_STREAM, 0);
      CHECK(listen_fd >= 0);
      int yes = 1;
      setsockopt(listen_fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
      sockaddr_in addr {};
      addr.sin_family = AF_INET;
      addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
      addr.sin_port = 0;
      CHECK(bind(listen_fd, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) == 0);
      CHECK(listen(listen_fd, 4) == 0);
      socklen_t addr_len = sizeof(addr);
      CHECK(getsockname(listen_fd, reinterpret_cast<sockaddr *>(&addr), &addr_len) == 0);
      const int port = ntohs(addr.sin_port);

      std::atomic<bool> saw_bad_case_reject {false};
      std::atomic<bool> connected_after_retry {false};
      std::thread srv_thread([&]() {
        // Conn 0: drop immediately (simulates transient initial probe failure).
        // Conn 1: /stream-modes succeeds.
        // Conn 2: WS upgrade with lowercased Sec-WebSocket-Accept (must be rejected!).
        // Conn 3: WS upgrade with exact Sec-WebSocket-Accept (succeeds).
        for (int idx = 0; idx < 4; ++idx) {
          const int cfd = accept(listen_fd, nullptr, nullptr);
          if (cfd < 0) {
            break;
          }
          if (idx == 0) {
            close(cfd);
            continue;
          }
          SSL *ssl = SSL_new(ctx);
          SSL_set_fd(ssl, cfd);
          if (SSL_accept(ssl) != 1) {
            SSL_free(ssl);
            close(cfd);
            continue;
          }
          std::string req;
          char rbuf[2048];
          while (req.find("\r\n\r\n") == std::string::npos) {
            const int n = SSL_read(ssl, rbuf, sizeof(rbuf));
            if (n <= 0) {
              break;
            }
            req.append(rbuf, static_cast<size_t>(n));
          }
          if (req.find("GET /sidelantern/v1/stream-modes") != std::string::npos) {
            const std::string body =
              R"(<?xml version="1.0"?><root status_code="200" mic_version="1" mic_enabled="1" mic_driver_ready="1" mic_auto_trigger="1"/>)";
            const std::string resp =
              "HTTP/1.1 200 OK\r\nContent-Length: " + std::to_string(body.size()) + "\r\nConnection: close\r\n\r\n" + body;
            SSL_write(ssl, resp.data(), static_cast<int>(resp.size()));
            SSL_shutdown(ssl);
            SSL_free(ssl);
            close(cfd);
            continue;
          }
          const auto key_pos = req.find("Sec-WebSocket-Key: ");
          std::string ws_key;
          if (key_pos != std::string::npos) {
            const auto line_end = req.find("\r\n", key_pos);
            ws_key = req.substr(key_pos + 19, line_end - (key_pos + 19));
          }
          std::string accept_key = compute_client_ws_accept(ws_key);
          if (idx == 2) {
            for (char &ch : accept_key) {
              ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
            }
            saw_bad_case_reject.store(true);
          } else {
            connected_after_retry.store(true);
          }
          const std::string hs =
            "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " +
            accept_key + "\r\n\r\n";
          SSL_write(ssl, hs.data(), static_cast<int>(hs.size()));
          if (idx == 3) {
            const std::string hello = "\x81\x10{\"type\":\"hello\"}";
            SSL_write(ssl, hello.data(), static_cast<int>(hello.size()));
            char tmp[256];
            SSL_read(ssl, tmp, sizeof(tmp));
          }
          SSL_shutdown(ssl);
          SSL_free(ssl);
          close(cfd);
        }
      });

      MicForwarder forwarder;
      MicForwarderConfig cfg;
      cfg.host_address = "127.0.0.1";
      cfg.https_port = port;
      cfg.client_cert_pem = cli_cert;
      cfg.client_key_pem = cli_key;
      cfg.server_cert_pem = srv_cert;
      forwarder.start(std::move(cfg), {}, {});

      for (int i = 0; i < 120 && !connected_after_retry.load(); ++i) {
        SDL_Delay(25);
      }
      CHECK(saw_bad_case_reject.load());
      CHECK(connected_after_retry.load());
      forwarder.stop();
      srv_thread.join();
      close(listen_fd);
      SSL_CTX_free(ctx);
    }
#endif
  }

  void test_drop_files_and_transfer_toast() {
    IpcCommand cmd;
    std::string code;
    std::string msg;
    std::string toast_line = R"json({"type":"set_transfer_toast","visible":true,"text":"SENDING 1/2 (42%)","percent":42})json";
    CHECK(parse_ipc_command(toast_line, cmd, code, msg));
    CHECK(cmd.type == IpcCommandType::SetTransferToast);
    CHECK(cmd.transfer_toast_visible == true);
    CHECK(cmd.transfer_toast_text == "SENDING 1/2 (42%)");
    CHECK(cmd.transfer_toast_percent == 42);

    std::string hide_line = R"({"type":"set_transfer_toast","visible":false})";
    CHECK(parse_ipc_command(hide_line, cmd, code, msg));
    CHECK(cmd.type == IpcCommandType::SetTransferToast);
    CHECK(cmd.transfer_toast_visible == false);
    CHECK(cmd.transfer_toast_percent == -1);

    const std::string drop_json = serialize_drop_files_event({"C:\\Users\\demo\\a.txt", "D:\\docs\\b.pdf"});
    const auto parsed = nlohmann::json::parse(drop_json);
    CHECK(parsed["type"] == "drop_files");
    CHECK(parsed["paths"].is_array());
    CHECK(parsed["paths"].size() == 2);
    CHECK(parsed["paths"][0] == "C:\\Users\\demo\\a.txt");
    CHECK(parsed["paths"][1] == "D:\\docs\\b.pdf");
  }

}  // namespace

/**
 * @brief Run all sidelantern-player C++ unit tests.
 *
 * @return `0` if every test passes, `1` otherwise.
 */
int main() {
  test_decode_hex_key_16();
  test_parse_ipc_commands();
  test_event_serialization();
  test_stream_configuration();
  test_input_mapping_and_layout();
  test_player_app_headless_ipc();
  test_video_decoder_setup();
  test_video_decoder_recovery();
  test_stats_overlay();
  test_macos_key_capture_logic();
  test_mic_forwarding_and_ducking();
  test_drop_files_and_transfer_toast();

  if (g_failures == 0) {
    std::cout << "All sidelantern-player unit tests passed.\n";
    return 0;
  }
  std::cerr << g_failures << " sidelantern-player unit test assertion(s) failed.\n";
  return 1;
}
