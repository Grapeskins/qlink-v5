/**
 * @file player/src/ipc.cpp
 * @brief NDJSON stdin/stdout IPC parser, secret cleansing, and event serialization.
 */
#include "ipc.h"

#include <algorithm>
#include <cctype>
#include <cmath>
#include <nlohmann/json.hpp>
#include <openssl/crypto.h>

namespace sidelantern::player {

  namespace {

    /**
     * @brief Convert a single ASCII hexadecimal character to its 4-bit value.
     *
     * @param ch Hexadecimal character (`0-9`, `a-f`, `A-F`).
     * @return Nibble value in `[0, 15]`, or `-1` if invalid.
     */
    int hex_nibble(char ch) {
      if (ch >= '0' && ch <= '9') {
        return ch - '0';
      }
      if (ch >= 'a' && ch <= 'f') {
        return 10 + (ch - 'a');
      }
      if (ch >= 'A' && ch <= 'F') {
        return 10 + (ch - 'A');
      }
      return -1;
    }

    /**
     * @brief Securely cleanse the contents of a `std::string` and clear it.
     *
     * @param value Mutable string containing sensitive data.
     */
    void cleanse_string(std::string &value) {
      if (!value.empty()) {
        secure_zero(value.data(), value.size());
        value.clear();
      }
    }

    /**
     * @brief Read an optional integer field from a JSON object with fallback.
     *
     * @param obj JSON object to query.
     * @param key Field name.
     * @param fallback Default value when absent or null.
     * @param out Destination integer.
     * @return `true` if absent/null or valid integer, `false` on type mismatch.
     */
    bool read_optional_int(const nlohmann::json &obj, const char *key, int fallback, int &out) {
      auto it = obj.find(key);
      if (it == obj.end() || it->is_null()) {
        out = fallback;
        return true;
      }
      if (!it->is_number_integer()) {
        return false;
      }
      out = it->get<int>();
      return true;
    }

    /**
     * @brief Read an optional string field from a JSON object with fallback.
     *
     * @param obj JSON object to query.
     * @param key Field name.
     * @param fallback Default value when absent or null.
     * @param out Destination string.
     * @return `true` if absent/null or valid string, `false` on type mismatch.
     */
    bool read_optional_string(const nlohmann::json &obj, const char *key, const std::string &fallback, std::string &out) {
      auto it = obj.find(key);
      if (it == obj.end() || it->is_null()) {
        out = fallback;
        return true;
      }
      if (!it->is_string()) {
        return false;
      }
      out = it->get<std::string>();
      return true;
    }

    /**
     * @brief Read an optional boolean field from a JSON object with fallback.
     *
     * @param obj JSON object to query.
     * @param key Field name.
     * @param fallback Default value when absent or null.
     * @param out Destination boolean.
     * @return `true` if absent/null or valid boolean, `false` on type mismatch.
     */
    bool read_optional_bool(const nlohmann::json &obj, const char *key, bool fallback, bool &out) {
      auto it = obj.find(key);
      if (it == obj.end() || it->is_null()) {
        out = fallback;
        return true;
      }
      if (!it->is_boolean()) {
        return false;
      }
      out = it->get<bool>();
      return true;
    }

  }  // namespace

  StartCommand::~StartCommand() {
    secure_zero(ri_key.data(), ri_key.size());
    cleanse_string(client_key_pem);
  }

  void secure_zero(void *ptr, size_t len) {
    if (ptr == nullptr || len == 0) {
      return;
    }
    OPENSSL_cleanse(ptr, len);
  }

  bool decode_hex_key_16(const std::string &hex, std::array<uint8_t, 16> &out, std::string &error_out) {
    if (hex.size() != 32) {
      error_out = "riKeyHex must be exactly 32 hexadecimal characters.";
      return false;
    }
    std::array<uint8_t, 16> decoded {};
    for (size_t i = 0; i < 16; ++i) {
      const int hi = hex_nibble(hex[i * 2]);
      const int lo = hex_nibble(hex[i * 2 + 1]);
      if (hi < 0 || lo < 0) {
        secure_zero(decoded.data(), decoded.size());
        error_out = "riKeyHex contains non-hexadecimal characters.";
        return false;
      }
      decoded[i] = static_cast<uint8_t>((hi << 4) | lo);
    }
    out = decoded;
    secure_zero(decoded.data(), decoded.size());
    return true;
  }

  bool parse_ipc_command(
    std::string &raw_line,
    IpcCommand &out,
    std::string &error_code,
    std::string &error_message
  ) {
    struct LineScrubber {
      std::string &line;

      ~LineScrubber() {
        cleanse_string(line);
      }
    } scrubber {raw_line};

    nlohmann::json parsed;
    try {
      parsed = nlohmann::json::parse(raw_line);
    } catch (const nlohmann::json::exception &ex) {
      error_code = "INVALID_JSON";
      error_message = std::string("Malformed JSON command: ") + ex.what();
      return false;
    }

    if (!parsed.is_object()) {
      error_code = "INVALID_COMMAND";
      error_message = "Command payload must be a JSON object.";
      return false;
    }

    std::string type;
    if (!parsed.contains("type") || !parsed["type"].is_string()) {
      error_code = "INVALID_COMMAND";
      error_message = "Command is missing string field 'type'.";
      return false;
    }
    type = parsed["type"].get<std::string>();

    if (type == "stop") {
      out = IpcCommand {};
      out.type = IpcCommandType::Stop;
      return true;
    }

    if (type == "set_capture_keys") {
      if (!parsed.contains("enabled") || !parsed["enabled"].is_boolean()) {
        error_code = "INVALID_COMMAND";
        error_message = "set_capture_keys requires boolean field 'enabled'.";
        return false;
      }
      out = IpcCommand {};
      out.type = IpcCommandType::SetCaptureKeys;
      out.capture_keys_enabled = parsed["enabled"].get<bool>();
      return true;
    }

    if (type == "set_stats_overlay") {
      if (!parsed.contains("enabled") || !parsed["enabled"].is_boolean()) {
        error_code = "INVALID_COMMAND";
        error_message = "set_stats_overlay requires boolean field 'enabled'.";
        return false;
      }
      out = IpcCommand {};
      out.type = IpcCommandType::SetStatsOverlay;
      out.stats_overlay_enabled = parsed["enabled"].get<bool>();
      return true;
    }

    if (type == "set_mic_mode") {
      if (!parsed.contains("mode") || !parsed["mode"].is_string()) {
        error_code = "INVALID_COMMAND";
        error_message = "set_mic_mode requires string field 'mode'.";
        return false;
      }
      std::string mode = parsed["mode"].get<std::string>();
      std::transform(mode.begin(), mode.end(), mode.begin(), [](unsigned char ch) {
        return static_cast<char>(std::tolower(ch));
      });
      if (mode != "auto" && mode != "manual" && mode != "off") {
        error_code = "INVALID_COMMAND";
        error_message = "Unsupported mic mode: " + mode;
        return false;
      }
      out = IpcCommand {};
      out.type = IpcCommandType::SetMicMode;
      out.mic_mode = std::move(mode);
      return true;
    }

    if (type == "toggle_mic_mute") {
      out = IpcCommand {};
      out.type = IpcCommandType::ToggleMicMute;
      return true;
    }

    if (type == "set_transfer_toast") {
      out = IpcCommand {};
      out.type = IpcCommandType::SetTransferToast;
      out.transfer_toast_visible = parsed.value("visible", false);
      if (parsed.contains("text") && parsed["text"].is_string()) {
        out.transfer_toast_text = parsed["text"].get<std::string>();
      }
      if (parsed.contains("percent") && parsed["percent"].is_number_integer()) {
        out.transfer_toast_percent = std::clamp(parsed["percent"].get<int>(), -1, 100);
      }
      return true;
    }

    if (type != "start") {
      error_code = "UNKNOWN_COMMAND";
      error_message = "Unsupported command type: " + type;
      return false;
    }

    IpcCommand cmd;
    cmd.type = IpcCommandType::Start;

    if (!parsed.contains("hostAddress") || !parsed["hostAddress"].is_string() || parsed["hostAddress"].get<std::string>().empty()) {
      error_code = "INVALID_START_PARAMS";
      error_message = "start command requires non-empty string 'hostAddress'.";
      return false;
    }
    cmd.start.host_address = parsed["hostAddress"].get<std::string>();

    if (!parsed.contains("rtspSessionUrl") || !parsed["rtspSessionUrl"].is_string() || parsed["rtspSessionUrl"].get<std::string>().empty()) {
      error_code = "INVALID_START_PARAMS";
      error_message = "start command requires non-empty string 'rtspSessionUrl'.";
      return false;
    }
    cmd.start.rtsp_session_url = parsed["rtspSessionUrl"].get<std::string>();

    if (!parsed.contains("riKeyHex") || !parsed["riKeyHex"].is_string()) {
      error_code = "INVALID_RI_KEY";
      error_message = "start command requires 32-char hex string 'riKeyHex'.";
      return false;
    }

    std::string ri_key_hex = parsed["riKeyHex"].get<std::string>();
    if (parsed["riKeyHex"].is_string()) {
      auto &stored = parsed["riKeyHex"].get_ref<std::string &>();
      cleanse_string(stored);
    }

    std::string hex_err;
    const bool key_ok = decode_hex_key_16(ri_key_hex, cmd.start.ri_key, hex_err);
    cleanse_string(ri_key_hex);
    if (!key_ok) {
      error_code = "INVALID_RI_KEY";
      error_message = hex_err;
      return false;
    }

    if (!read_optional_int(parsed, "httpPort", 47989, cmd.start.http_port) || !read_optional_int(parsed, "httpsPort", 47984, cmd.start.https_port) || !read_optional_int(parsed, "serverCodecModeSupport", 0, cmd.start.server_codec_mode_support) || !read_optional_int(parsed, "width", 1920, cmd.start.width) || !read_optional_int(parsed, "height", 1080, cmd.start.height) || !read_optional_int(parsed, "fps", 60, cmd.start.fps) || !read_optional_int(parsed, "bitrateKbps", 20000, cmd.start.bitrate_kbps) || !read_optional_int(parsed, "packetSize", 0, cmd.start.packet_size) || !read_optional_string(parsed, "route", "auto", cmd.start.route) || !read_optional_string(parsed, "appVersion", "7.1.431.-1", cmd.start.app_version) || !read_optional_string(parsed, "gfeVersion", "3.23.0.74", cmd.start.gfe_version) || !read_optional_string(parsed, "codec", "auto", cmd.start.codec) || !read_optional_bool(parsed, "hdr", false, cmd.start.hdr) || !read_optional_string(parsed, "mouseMode", "relative", cmd.start.mouse_mode) || !read_optional_string(parsed, "title", "QLink", cmd.start.title) || !read_optional_bool(parsed, "captureSystemKeys", false, cmd.start.capture_system_keys) || !read_optional_bool(parsed, "showStatsOverlay", false, cmd.start.show_stats_overlay) || !read_optional_bool(parsed, "fullscreen", false, cmd.start.fullscreen) || !read_optional_string(parsed, "hostHeader", "", cmd.start.host_header) || !read_optional_string(parsed, "clientCertPem", "", cmd.start.client_cert_pem) || !read_optional_string(parsed, "clientKeyPem", "", cmd.start.client_key_pem) || !read_optional_string(parsed, "serverCertPem", "", cmd.start.server_cert_pem) || !read_optional_string(parsed, "micMode", "auto", cmd.start.mic_mode)) {
      error_code = "INVALID_START_PARAMS";
      error_message = "One or more start command fields have an invalid type.";
      return false;
    }
    if (auto key_it = parsed.find("clientKeyPem"); key_it != parsed.end() && key_it->is_string()) {
      cleanse_string(key_it->get_ref<std::string &>());
    }
    std::transform(
      cmd.start.mic_mode.begin(),
      cmd.start.mic_mode.end(),
      cmd.start.mic_mode.begin(),
      [](unsigned char ch) {
        return static_cast<char>(std::tolower(ch));
      }
    );
    if (cmd.start.mic_mode.empty() || (cmd.start.mic_mode != "auto" && cmd.start.mic_mode != "manual" && cmd.start.mic_mode != "off")) {
      cmd.start.mic_mode = "auto";
    }

    if (auto it = parsed.find("riKeyId"); it != parsed.end() && !it->is_null()) {
      if (!it->is_number_integer()) {
        error_code = "INVALID_START_PARAMS";
        error_message = "riKeyId must be an integer.";
        return false;
      }
      cmd.start.ri_key_id = static_cast<uint32_t>(it->get<int64_t>());
    }

    if (cmd.start.width <= 0 || cmd.start.height <= 0 || cmd.start.fps <= 0 || cmd.start.bitrate_kbps <= 0) {
      error_code = "INVALID_START_PARAMS";
      error_message = "width, height, fps, and bitrateKbps must be positive integers.";
      return false;
    }
    if (cmd.start.packet_size < 0) {
      cmd.start.packet_size = 0;
    }

    std::transform(
      cmd.start.route.begin(),
      cmd.start.route.end(),
      cmd.start.route.begin(),
      [](unsigned char ch) {
        return static_cast<char>(std::tolower(ch));
      }
    );
    if (cmd.start.route.empty()) {
      cmd.start.route = "auto";
    }
    if (cmd.start.route != "auto" && cmd.start.route != "lan" && cmd.start.route != "local" && cmd.start.route != "wan" && cmd.start.route != "tailscale" && cmd.start.route != "remote" && cmd.start.route != "overlay" && cmd.start.route != "manual" && cmd.start.route.rfind("mesh:", 0) != 0) {
      error_code = "INVALID_START_PARAMS";
      error_message = "Unsupported route: " + cmd.start.route;
      return false;
    }

    std::transform(
      cmd.start.codec.begin(),
      cmd.start.codec.end(),
      cmd.start.codec.begin(),
      [](unsigned char ch) {
        return static_cast<char>(std::tolower(ch));
      }
    );
    if (cmd.start.codec.empty()) {
      cmd.start.codec = "auto";
    }
    if (cmd.start.codec != "auto" && cmd.start.codec != "h264" && cmd.start.codec != "hevc" && cmd.start.codec != "h265" && cmd.start.codec != "av1") {
      error_code = "INVALID_CODEC";
      error_message = "Unsupported codec: " + cmd.start.codec;
      return false;
    }

    std::transform(
      cmd.start.mouse_mode.begin(),
      cmd.start.mouse_mode.end(),
      cmd.start.mouse_mode.begin(),
      [](unsigned char ch) {
        return static_cast<char>(std::tolower(ch));
      }
    );
    if (cmd.start.mouse_mode.empty()) {
      cmd.start.mouse_mode = "relative";
    }
    if (cmd.start.mouse_mode != "relative" && cmd.start.mouse_mode != "absolute") {
      error_code = "INVALID_START_PARAMS";
      error_message = "Unsupported mouseMode: " + cmd.start.mouse_mode;
      return false;
    }

    out = std::move(cmd);
    return true;
  }

  std::string serialize_state_event(const std::string &phase, const std::string &message) {
    nlohmann::json ev {
      {"type", "state"},
      {"phase", phase},
      {"message", message},
    };
    return ev.dump();
  }

  std::string serialize_error_event(const std::string &code, const std::string &message) {
    nlohmann::json ev {
      {"type", "error"},
      {"code", code},
      {"message", message},
    };
    return ev.dump();
  }

  std::string serialize_stats_event(const PlayerStats &stats) {
    const auto round1 = [](double value) {
      return std::round(value * 10.0) / 10.0;
    };
    nlohmann::json ev {
      {"type", "stats"},
      {"fps", round1(stats.fps)},
      {"decodedFps", round1(stats.decoded_fps)},
      {"rttMs", stats.rtt_ms},
      {"rttVarianceMs", stats.rtt_variance_ms},
      {"bitrateMbps", round1(stats.bitrate_mbps)},
      {"frameLossPct", round1(stats.frame_loss_pct)},
      {"droppedFrames", stats.dropped_frames},
      {"rtpVideoPps", std::round(stats.rtp_video_pps)},
      {"rtpFecPps", std::round(stats.rtp_fec_pps)},
      {"pendingFrames", stats.pending_frames},
      {"decodeLatencyMs", round1(stats.decode_latency_ms)},
      {"renderLatencyMs", round1(stats.render_latency_ms)},
      {"zeroCopy", stats.zero_copy},
      {"width", stats.width},
      {"height", stats.height},
    };
    if (stats.host_latency_ms >= 0.0) {
      ev["hostLatencyMs"] = round1(stats.host_latency_ms);
    }
    return ev.dump();
  }

  std::string serialize_drop_files_event(const std::vector<std::string> &paths, double drop_x, double drop_y) {
    nlohmann::json ev {
      {"type", "drop_files"},
      {"paths", paths},
    };
    if (drop_x >= 0.0 && drop_y >= 0.0) {
      ev["dropX"] = drop_x;
      ev["dropY"] = drop_y;
    }
    return ev.dump();
  }

  IpcEmitter::IpcEmitter(std::ostream &output):
      output_(output) {
  }

  void IpcEmitter::emit_state(const std::string &phase, const std::string &message) {
    write_line(serialize_state_event(phase, message));
  }

  void IpcEmitter::emit_error(const std::string &code, const std::string &message) {
    write_line(serialize_error_event(code, message));
  }

  void IpcEmitter::emit_stats(const PlayerStats &stats) {
    write_line(serialize_stats_event(stats));
  }

  void IpcEmitter::emit_drop_files(const std::vector<std::string> &paths, double drop_x, double drop_y) {
    if (paths.empty()) {
      return;
    }
    write_line(serialize_drop_files_event(paths, drop_x, drop_y));
  }

  void IpcEmitter::write_line(const std::string &json_line) {
    std::lock_guard<std::mutex> lock(mutex_);
    output_ << json_line << '\n';
    output_.flush();
  }

}  // namespace sidelantern::player
