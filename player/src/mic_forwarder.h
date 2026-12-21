/**
 * @file player/src/mic_forwarder.h
 * @brief Client-side mTLS WSS microphone capture, Opus encoding, hold-window state machine, and ducking controller.
 */
#pragma once

#include <atomic>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <mutex>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

namespace sidelantern::player {

  inline constexpr int kMicProtocolVersion = 1;  ///< SideLantern mic forwarding protocol version.
  inline constexpr int kMicSampleRate = 48000;  ///< Canonical Opus capture sample rate in Hz.
  inline constexpr int kMicChannels = 1;  ///< Canonical mono channel count.
  inline constexpr int kMicFrameMs = 20;  ///< Canonical Opus frame duration in ms.
  inline constexpr size_t kMicFrameSamples = 960;  ///< Samples per 20 ms frame at 48 kHz mono.
  inline constexpr size_t kMicAudioHeaderBytes = 8;  ///< Compact binary audio frame header size.
  inline constexpr uint32_t kMicDefaultHoldHintMs = 10000;  ///< Default hold grace window after demand stops.

  inline constexpr uint8_t kMicFlagVadSpeech = 0x01;  ///< Binary frame flag: local speech energy detected.
  inline constexpr uint8_t kMicFlagDtxSilence = 0x02;  ///< Binary frame flag: Opus DTX silence.
  inline constexpr uint8_t kMicFlagEndOfUtterance = 0x04;  ///< Binary frame flag: end of capture burst.

  /**
   * @brief User-selectable client microphone forwarding mode.
   */
  enum class MicMode {
    Auto,  ///< Automatically capture when host emits `mic_demand(active:true)`, with hold grace window.
    Manual,  ///< Capture only when toggled active by user hotkey or HUD click.
    Off  ///< Forwarding disabled locally; ignores host capture demands.
  };

  /**
   * @brief Derived HUD presentation state for the microphone status pill.
   */
  enum class MicUiState {
    Unavailable,  ///< Host does not advertise `/sidelantern/v1/mic` capability.
    Disabled,  ///< Host `mic_forwarding` toggle or local mode is `Off`.
    Idle,  ///< Connected and ready; waiting for host demand or manual trigger.
    DemandedActive,  ///< Actively capturing due to host application `mic_demand`.
    ManualActive,  ///< Actively capturing due to manual user toggle.
    Muted,  ///< User muted local microphone despite active demand or manual toggle.
    Error  ///< Local microphone capture device failed to open.
  };

  /**
   * @brief Capability flags discovered from `GET /sidelantern/v1/stream-modes`.
   */
  struct StreamModesMicCaps {
    bool supported = false;  ///< True when host advertises `mic_version`.
    int version = 0;  ///< Advertised `mic_version`.
    bool enabled = false;  ///< Advertised `mic_enabled`.
    bool driver_ready = false;  ///< Advertised `mic_driver_ready`.
    bool auto_trigger = false;  ///< Advertised `mic_auto_trigger`.
  };

  /**
   * @brief Thread-safe snapshot of current microphone forwarding state for HUD rendering.
   */
  struct MicStatusSnapshot {
    bool supported = false;  ///< True when host supports `/sidelantern/v1/mic`.
    bool host_enabled = false;  ///< True when host `mic_forwarding` is enabled.
    bool driver_ready = false;  ///< True when host virtual microphone driver is installed/ready.
    bool auto_trigger = false;  ///< True when host supports on-demand auto-trigger.
    bool ws_connected = false;  ///< True while WSS `/sidelantern/v1/mic` is connected.
    bool host_demanded = false;  ///< True while host application capture demand is active.
    bool capturing = false;  ///< True while local microphone capture + Opus sending is active.
    bool muted = false;  ///< True when user muted the mic.
    bool ducking_active = false;  ///< True while playback audio is ducked (-15 dB).
    bool first_auto_banner = false;  ///< True during the first auto-triggered capture session.
    float input_level = 0.0f;  ///< Normalized live input meter level in `[0.0, 1.0]`.
    MicMode mode = MicMode::Auto;  ///< Active mode.
    MicUiState ui_state = MicUiState::Unavailable;  ///< Derived UI state for HUD pill.
  };

  /**
   * @brief Connection parameters needed by `MicForwarder` to authenticate over mTLS HTTPS/WSS.
   */
  struct MicForwarderConfig {
    std::string host_address;  ///< Target host IP or loopback overlay address.
    int https_port = 47984;  ///< Target GameStream HTTPS port.
    std::string host_header;  ///< Optional HTTP `Host` header for overlay proxies.
    std::string client_cert_pem;  ///< Paired client certificate PEM.
    std::string client_key_pem;  ///< Paired client private key PEM.
    std::string server_cert_pem;  ///< Expected pinned host TLS certificate PEM.
    MicMode initial_mode = MicMode::Auto;  ///< Initial user microphone mode.

    /**
     * @brief Cleanse private key material upon destruction.
     */
    ~MicForwarderConfig();
  };

  /**
   * @brief Deterministic state machine managing Auto/Manual/Off modes, hold grace window, mute, and ducking.
   */
  class MicStateMachine {
  public:
    using clock_t = std::chrono::steady_clock;  ///< Steady clock used for hold-window evaluation.

    /**
     * @brief Construct a state machine in the requested initial mode.
     *
     * @param initial_mode Initial microphone mode.
     */
    explicit MicStateMachine(MicMode initial_mode = MicMode::Auto);

    /**
     * @brief Update host capability flags from `/sidelantern/v1/stream-modes` or `hello`.
     */
    void set_host_caps(bool supported, bool host_enabled, bool driver_ready, bool auto_trigger);

    /**
     * @brief Update WebSocket connection state.
     */
    void set_ws_connected(bool connected);

    /**
     * @brief Set user mode (`Auto`, `Manual`, or `Off`), resetting transient mute/hold as appropriate.
     */
    void set_mode(MicMode mode);

    /**
     * @brief Toggle local mute (in `Auto`/`Off`) or active capture (in `Manual`).
     */
    void toggle_mute_or_manual();

    /**
     * @brief Set explicit mute state.
     */
    void set_muted(bool muted);

    /**
     * @brief Record whether opening the local microphone capture device failed.
     *
     * Prevents false-positive `DemandedActive` / `ManualActive` HUD states and ducking when
     * `SDL_OpenAudioDeviceStream` fails.
     *
     * @param failed True when local capture initialization failed; false once capture runs or stops.
     */
    void set_capture_error(bool failed);

    /**
     * @brief Apply a host `mic_demand` update at timestamp `now`.
     *
     * @param active True when a host app started capturing; false when capture stopped.
     * @param hold_hint_ms Grace hold duration in ms when `active == false`.
     * @param now Current steady clock timestamp.
     */
    void on_host_demand(bool active, uint32_t hold_hint_ms, clock_t::time_point now);

    /**
     * @brief Advance time to expire any elapsed hold window and compute whether capture should run.
     *
     * @param now Current steady clock timestamp.
     * @return True when local microphone capture (and playback ducking) should be active.
     */
    bool evaluate_capture(clock_t::time_point now);

    /**
     * @brief Build a UI snapshot for the HUD at timestamp `now`.
     */
    [[nodiscard]] MicStatusSnapshot snapshot(clock_t::time_point now, float input_level = 0.0f);

  private:
    bool supported_ = false;
    bool host_enabled_ = false;
    bool driver_ready_ = false;
    bool auto_trigger_ = false;
    bool ws_connected_ = false;
    MicMode mode_ = MicMode::Auto;
    bool muted_ = false;
    bool manual_active_ = false;
    bool capture_error_ = false;
    bool host_demanded_ = false;
    bool hold_active_ = false;
    clock_t::time_point hold_until_ {};
    bool first_auto_seen_ = false;
    bool first_auto_banner_ = false;
    clock_t::time_point first_auto_banner_until_ {};
  };

  /**
   * @brief Parse a string mode name (`"auto"`, `"manual"`, `"off"`) into `MicMode`.
   */
  MicMode parse_mic_mode(std::string_view text);

  /**
   * @brief Convert `MicMode` to canonical lowercase protocol string (`"auto"`, `"manual"`, `"off"`).
   */
  const char *mic_mode_to_string(MicMode mode);

  /**
   * @brief Parse microphone capability attributes from `/sidelantern/v1/stream-modes` XML.
   */
  StreamModesMicCaps parse_stream_modes_mic_caps(std::string_view xml_body);

  /**
   * @brief Encode an 8-byte binary microphone frame header plus raw Opus packet.
   */
  std::string build_mic_audio_frame(
    uint8_t flags,
    uint16_t sequence,
    uint32_t timestamp_ms,
    std::string_view opus_payload
  );

  /**
   * @brief Encode a client-to-server masked RFC 6455 WebSocket frame.
   */
  std::string encode_client_ws_frame(
    uint8_t opcode,
    std::string_view payload,
    uint32_t mask_key
  );

  /**
   * @brief Compute RFC 6455 `Sec-WebSocket-Accept` digest for handshake verification.
   */
  std::string compute_client_ws_accept(std::string_view client_key);

  /**
   * @brief Incremental RFC 6455 frame parser for unmasked server-to-client WebSocket frames.
   */
  class ClientWsParser {
  public:
    /**
     * @brief Parsed WebSocket message emitted by `feed()`.
     */
    struct Message {
      uint8_t opcode = 0;  ///< Frame opcode (`0x1`=text, `0x2`=binary, `0x8`=close, `0x9`=ping, `0xA`=pong).
      std::string payload;  ///< Message payload bytes.
    };

    /**
     * @brief Feed incoming TCP/TLS bytes and extract complete WebSocket messages.
     */
    bool feed(std::string_view data, std::vector<Message> &out_messages);

    /**
     * @brief Clear buffered partial frame state.
     */
    void reset();

  private:
    std::string buffer_;
    bool fragmented_ = false;
    uint8_t fragmented_opcode_ = 0x1;
    std::string fragmented_payload_;
  };

  /**
   * @brief Manages background mTLS WSS connection, SDL3 microphone capture, Opus encoding, and ducking callbacks.
   */
  class MicForwarder {
  public:
    using DuckCallback = std::function<void(bool duck_active)>;  ///< Invoked when playback ducking changes.
    using StatusCallback = std::function<void()>;  ///< Invoked when HUD status should be redrawn.

    /**
     * @brief Construct an idle microphone forwarder.
     */
    MicForwarder();

    /**
     * @brief Stop the worker thread and release all TLS/SDL/Opus resources.
     */
    ~MicForwarder();

    MicForwarder(const MicForwarder &) = delete;
    MicForwarder &operator=(const MicForwarder &) = delete;

    /**
     * @brief Start probing `/sidelantern/v1/stream-modes` and maintaining `/sidelantern/v1/mic` WSS for a stream.
     *
     * @param config Connection and mTLS credentials (cleansed on worker stop).
     * @param on_ducking_changed Callback notified whenever playback audio ducking toggles.
     * @param on_status_changed Callback notified whenever HUD state changes.
     */
    void start(
      MicForwarderConfig config,
      DuckCallback on_ducking_changed,
      StatusCallback on_status_changed
    );

    /**
     * @brief Gracefully close the WSS session, stop audio capture, and restore playback ducking.
     */
    void stop();

    /**
     * @brief Update the client microphone mode live during a stream.
     */
    void set_mode(MicMode mode);

    /**
     * @brief Toggle mute (in `Auto`/`Off`) or manual capture (in `Manual`).
     */
    void toggle_mute_or_manual();

    /**
     * @brief Return a thread-safe snapshot of current mic status for HUD rendering.
     */
    [[nodiscard]] MicStatusSnapshot status() const;

  private:
    void worker_loop(MicForwarderConfig config);

    mutable std::mutex mutex_;
    MicStateMachine state_machine_;
    DuckCallback duck_cb_;
    StatusCallback status_cb_;
    std::atomic<bool> stop_requested_ {false};
    std::atomic<bool> last_duck_ {false};
    std::atomic<float> input_level_ {0.0f};
    std::thread worker_;
  };

}  // namespace sidelantern::player
