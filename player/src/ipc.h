/**
 * @file player/src/ipc.h
 * @brief NDJSON stdin/stdout IPC contract for sidelantern-player.
 */
#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <iostream>
#include <mutex>
#include <string>
#include <vector>

namespace sidelantern::player {

  /**
   * @brief Parsed parameters from a `start` NDJSON command.
   */
  struct StartCommand {
    std::string host_address;  ///< Remote host IP or hostname.
    int http_port = 47989;  ///< Remote HTTP port.
    int https_port = 47984;  ///< Remote HTTPS port.
    std::string rtsp_session_url;  ///< RTSP session URL returned by `/launch` or `/resume`.
    std::string app_version = "7.1.431.-1";  ///< Host GameStream `appversion` string.
    std::string gfe_version = "3.23.0.74";  ///< Host GameStream `GfeVersion` string.
    int server_codec_mode_support = 0;  ///< Bitmask of host-supported codec modes (`SCM_*`).
    int width = 1920;  ///< Requested video width in pixels.
    int height = 1080;  ///< Requested video height in pixels.
    int fps = 60;  ///< Requested frame rate in frames per second.
    int bitrate_kbps = 20000;  ///< Requested stream bitrate in kbps.
    std::string codec = "auto";  ///< Preferred codec (`"auto"`, `"h264"`, `"hevc"`, or `"av1"`).
    bool hdr = false;  ///< Whether to request 10-bit HDR10 streaming and HDR renderer output.
    std::array<uint8_t, 16> ri_key {};  ///< Decoded 16-byte AES remote input key.
    uint32_t ri_key_id = 0;  ///< Remote input AES IV identifier.
    std::string route = "auto";  ///< Stream transport route (`"auto"`, `"lan"`, `"local"`, `"tailscale"`, `"remote"`, or `"manual"`).
    int packet_size = 0;  ///< Optional explicit RTP video packet payload size in bytes (`0` derives default from route).
    bool capture_system_keys = false;  ///< Whether to grab OS system shortcuts on the SDL window.
    bool show_stats_overlay = false;  ///< Whether to display the on-screen performance HUD overlay.
    std::string mouse_mode = "relative";  ///< Mouse capture mode (`"relative"` or `"absolute"`).
    bool fullscreen = false;  ///< Whether to open the SDL window in fullscreen desktop mode.
    std::string title = "QLink";  ///< SDL window title.
    std::string host_header;  ///< Optional HTTP Host header for overlay proxy routing.
    std::string client_cert_pem;  ///< Paired client TLS certificate PEM for `/sidelantern/v1/mic`.
    std::string client_key_pem;  ///< Paired client TLS private key PEM (scrubbed on destruction).
    std::string server_cert_pem;  ///< Pinned host TLS certificate PEM.
    std::string mic_mode = "auto";  ///< Client microphone forwarding mode (`"auto"`, `"manual"`, or `"off"`).

    /**
     * @brief Securely cleanse the binary AES key on destruction.
     */
    ~StartCommand();
  };

  /**
   * @brief Command kinds accepted on stdin in `--ipc-stdio` mode.
   */
  enum class IpcCommandType {
    Start,  ///< Start streaming with the provided `StartCommand`.
    SetCaptureKeys,  ///< Dynamically toggle keyboard grab (`SDL_SetWindowKeyboardGrab`).
    SetStatsOverlay,  ///< Dynamically toggle the on-screen performance overlay HUD.
    SetMicMode,  ///< Dynamically update client microphone forwarding mode (`"auto"`, `"manual"`, `"off"`).
    ToggleMicMute,  ///< Dynamically toggle mute or manual microphone capture.
    SetTransferToast,  ///< Dynamically display or hide the on-screen file transfer progress toast.
    Stop,  ///< Gracefully stop streaming and exit.
  };

  /**
   * @brief Decoded NDJSON control command from stdin.
   */
  struct IpcCommand {
    IpcCommandType type = IpcCommandType::Stop;  ///< Discriminator for this command.
    StartCommand start;  ///< Start payload when `type == IpcCommandType::Start`.
    bool capture_keys_enabled = false;  ///< Capture flag when `type == IpcCommandType::SetCaptureKeys`.
    bool stats_overlay_enabled = false;  ///< Overlay flag when `type == IpcCommandType::SetStatsOverlay`.
    std::string mic_mode = "auto";  ///< Mode string when `type == IpcCommandType::SetMicMode`.
    bool transfer_toast_visible = false;  ///< Visibility flag when `type == IpcCommandType::SetTransferToast`.
    std::string transfer_toast_text;  ///< ASCII status label when `type == IpcCommandType::SetTransferToast`.
    int transfer_toast_percent = -1;  ///< Optional progress percentage `[0, 100]`, or `-1` when indeterminate.
  };

  /**
   * @brief Periodic streaming telemetry emitted via stdout `stats` events.
   */
  struct PlayerStats {
    double fps = 0.0;  ///< Received video frames per second.
    double decoded_fps = 0.0;  ///< Decoded and presented video frames per second.
    uint32_t rtt_ms = 0;  ///< Estimated ENet round-trip time in milliseconds.
    int width = 0;  ///< Active video frame width in pixels.
    int height = 0;  ///< Active video frame height in pixels.
    uint32_t rtt_variance_ms = 0;  ///< Estimated ENet RTT jitter/variance in milliseconds.
    double bitrate_mbps = 0.0;  ///< Measured incoming video bitrate in Mbps.
    double frame_loss_pct = 0.0;  ///< Frame loss percentage during the latest interval.
    uint64_t dropped_frames = 0;  ///< Cumulative network-dropped frames in the active session.
    double rtp_video_pps = 0.0;  ///< Incoming RTP video packets per second.
    double rtp_fec_pps = 0.0;  ///< Incoming RTP FEC parity packets per second.
    int pending_frames = 0;  ///< Pending video frames queued in moonlight-common-c.
    double host_latency_ms = -1.0;  ///< Average host capture/encode latency in ms (`< 0` if unavailable).
    double decode_latency_ms = 0.0;  ///< Average client decode + transfer latency in ms.
    double render_latency_ms = 0.0;  ///< Average client texture upload + draw latency in ms (excluding VSync).
    bool zero_copy = false;  ///< `true` when GPU zero-copy D3D11 rendering is active.
  };

  /**
   * @brief Securely overwrite memory containing sensitive key material.
   *
   * @param ptr Pointer to the memory buffer to cleanse.
   * @param len Number of bytes to overwrite.
   */
  void secure_zero(void *ptr, size_t len);

  /**
   * @brief Decode a 32-character hexadecimal AES-128 key into 16 raw bytes.
   *
   * @param hex Input hexadecimal string (must be exactly 32 hex characters).
   * @param out Destination 16-byte buffer.
   * @param error_out Populated with a human-readable error message on failure.
   * @return `true` if `hex` was valid and decoded cleanly, `false` otherwise.
   */
  bool decode_hex_key_16(const std::string &hex, std::array<uint8_t, 16> &out, std::string &error_out);

  /**
   * @brief Parse one NDJSON command line from stdin and cleanse raw secrets afterward.
   *
   * @param raw_line Mutable raw JSON line; scrubbed before returning so `riKeyHex` is not retained.
   * @param out Populated command struct on success.
   * @param error_code Machine-readable error code on failure.
   * @param error_message Human-readable error description on failure.
   * @return `true` when parsing and validation succeed, `false` otherwise.
   */
  bool parse_ipc_command(
    std::string &raw_line,
    IpcCommand &out,
    std::string &error_code,
    std::string &error_message
  );

  /**
   * @brief Serialize a `state` event object as a single-line JSON string.
   *
   * @param phase Lifecycle phase (`"connecting"`, `"streaming"`, or `"stopped"`).
   * @param message Optional status detail message.
   * @return Compact JSON string without trailing newline.
   */
  std::string serialize_state_event(const std::string &phase, const std::string &message = "");

  /**
   * @brief Serialize an `error` event object as a single-line JSON string.
   *
   * @param code Machine-readable error code.
   * @param message Human-readable error message.
   * @return Compact JSON string without trailing newline.
   */
  std::string serialize_error_event(const std::string &code, const std::string &message);

  /**
   * @brief Serialize a `stats` event object as a single-line JSON string.
   *
   * @param stats Telemetry snapshot to encode.
   * @return Compact JSON string without trailing newline.
   */
  std::string serialize_stats_event(const PlayerStats &stats);

  /**
   * @brief Serialize a `drop_files` event carrying local file/folder paths dropped onto the SDL window.
   *
   * @param paths Non-empty list of UTF-8 local filesystem paths.
   * @return Compact JSON string without trailing newline.
   */
  std::string serialize_drop_files_event(const std::vector<std::string> &paths, double drop_x = -1.0, double drop_y = -1.0);

  /**
   * @brief Thread-safe, line-flushed NDJSON event emitter.
   */
  class IpcEmitter {
  public:
    /**
     * @brief Construct an emitter targeting the given output stream.
     *
     * @param output Destination output stream (defaults to `std::cout`).
     */
    explicit IpcEmitter(std::ostream &output = std::cout);

    /**
     * @brief Emit a `state` NDJSON event line.
     *
     * @param phase Lifecycle phase (`"connecting"`, `"streaming"`, or `"stopped"`).
     * @param message Optional status detail message.
     */
    void emit_state(const std::string &phase, const std::string &message = "");

    /**
     * @brief Emit an `error` NDJSON event line.
     *
     * @param code Machine-readable error code.
     * @param message Human-readable error message.
     */
    void emit_error(const std::string &code, const std::string &message);

    /**
     * @brief Emit a `stats` NDJSON event line.
     *
     * @param stats Periodic streaming statistics snapshot.
     */
    void emit_stats(const PlayerStats &stats);

    /**
     * @brief Emit a `drop_files` NDJSON event line when files/folders are dropped onto the window.
     *
     * @param paths Local filesystem paths collected from SDL drop events.
     */
    void emit_drop_files(const std::vector<std::string> &paths, double drop_x = -1.0, double drop_y = -1.0);

  private:
    /**
     * @brief Write one JSON line and flush the stream under the emitter mutex.
     *
     * @param json_line Serialized single-line JSON payload.
     */
    void write_line(const std::string &json_line);

    std::ostream &output_;  ///< Target output stream.
    std::mutex mutex_;  ///< Serializes concurrent event writes.
  };

}  // namespace sidelantern::player
