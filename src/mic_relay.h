/**
 * @file src/mic_relay.h
 * @brief Client-to-host WebSocket microphone relay and virtual microphone sink interface.
 */
#pragma once

// standard includes
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

// lib includes
#include <Simple-Web-Server/utility.hpp>

namespace nvhttp {
  class SunshineHTTPS;
}  // namespace nvhttp

namespace mic_relay {

  inline constexpr int PROTOCOL_VERSION = 1;  ///< SideLantern microphone forwarding protocol version.
  inline constexpr int SAMPLE_RATE_HZ = 48000;  ///< Canonical Opus and virtual mic sample rate in Hz.
  inline constexpr int CHANNELS = 1;  ///< Canonical mono channel count for voice forwarding.
  inline constexpr int FRAME_DURATION_MS = 20;  ///< Canonical Opus frame duration in milliseconds.
  inline constexpr std::size_t FRAME_SAMPLES = 960;  ///< Samples per 20 ms frame at 48 kHz mono.
  inline constexpr std::size_t AUDIO_HEADER_BYTES = 8;  ///< Compact binary frame header size in bytes.
  inline constexpr std::size_t MAX_OPUS_PACKET_BYTES = 1500;  ///< Maximum accepted raw Opus packet payload size.
  inline constexpr std::size_t MAX_WS_FRAME_BYTES = 65536;  ///< Maximum accepted WebSocket message size.
  inline constexpr std::size_t MAX_WS_WRITE_QUEUE = 64;  ///< Maximum pending outbound WebSocket frames per session.
  inline constexpr std::chrono::milliseconds CLOSE_TIMEOUT {500};  ///< Graceful WebSocket close deadline before force-closing.
  inline constexpr std::int64_t STALE_FRAME_THRESHOLD_MS = 200;  ///< Maximum tolerated frame lateness before dropping.
  inline constexpr int FADE_IN_SAMPLES = 240;  ///< 5 ms fade-in length at 48 kHz to avoid DC clicks.
  inline constexpr std::chrono::milliseconds DEFAULT_DEMAND_DEBOUNCE {400};  ///< Debounce delay on capture demand stop.
  inline constexpr int DEFAULT_HOLD_HINT_MS = 10000;  ///< Default client Bluetooth/session hold hint in ms.

  inline constexpr std::uint8_t FLAG_VAD_SPEECH = 0x01;  ///< Frame contains client-detected speech.
  inline constexpr std::uint8_t FLAG_DTX_SILENCE = 0x02;  ///< Frame represents Opus DTX silence (empty payload allowed).
  inline constexpr std::uint8_t FLAG_END_OF_UTTERANCE = 0x04;  ///< Client finished current utterance; fade-in on next speech.

  /**
   * @brief Parsed header of a binary `/sidelantern/v1/mic` audio frame.
   */
  struct audio_frame_header_t {
    std::uint8_t version {0};  ///< Protocol version nibble (must equal `PROTOCOL_VERSION`).
    std::uint8_t flags {0};  ///< Frame flag bits (`FLAG_*`).
    std::uint16_t sequence {0};  ///< Monotonic wrapping 16-bit sequence number.
    std::uint32_t timestamp_ms {0};  ///< Monotonic relative capture timestamp in milliseconds.
  };

  /**
   * @brief RFC 6455 WebSocket frame opcodes handled by the relay.
   */
  enum class ws_opcode_e : std::uint8_t {
    continuation = 0x0,  ///< Continuation frame for fragmented message.
    text = 0x1,  ///< UTF-8 JSON control message.
    binary = 0x2,  ///< Binary Opus audio frame.
    close = 0x8,  ///< Connection close control frame.
    ping = 0x9,  ///< Keepalive ping control frame.
    pong = 0xA  ///< Keepalive pong control frame.
  };

  /**
   * @brief Parsed RFC 6455 WebSocket message emitted by `ws_frame_parser`.
   */
  struct ws_message_t {
    ws_opcode_e opcode {ws_opcode_e::text};  ///< Message opcode.
    std::string payload;  ///< Unmasked payload bytes.
  };

  /**
   * @brief Incremental RFC 6455 WebSocket frame decoder with fragmentation and mask validation.
   */
  class ws_frame_parser {
  public:
    /**
     * @brief Construct a parser specifying whether incoming frames must carry a client mask.
     *
     * @param require_masked True for server-side parsing of client frames; false for client-side parsing.
     */
    explicit ws_frame_parser(bool require_masked = true);

    /**
     * @brief Feed raw bytes from the transport stream and extract any completed messages.
     *
     * @param data Incoming raw byte view.
     * @param out_messages Appended with decoded complete messages in arrival order.
     * @param close_code_out Populated with an RFC 6455 close code if a protocol violation occurs.
     * @return True if parsing succeeded without protocol errors; false on framing violation.
     */
    bool feed(std::string_view data, std::vector<ws_message_t> &out_messages, std::uint16_t &close_code_out);

    /**
     * @brief Reset any partial frame or fragmented message state.
     */
    void reset();

  private:
    bool require_masked_ {true};  ///< Whether RFC 6455 client masking is enforced.
    std::string buffer_;  ///< Buffered undecoded stream bytes.
    bool fragmented_ {false};  ///< True while assembling a multi-frame message.
    ws_opcode_e fragmented_opcode_ {ws_opcode_e::text};  ///< Initial opcode of an active fragmented message.
    std::string fragmented_payload_;  ///< Accumulated payload across continuation frames.
  };

  /**
   * @brief Compute the RFC 6455 `Sec-WebSocket-Accept` response header for a client key.
   *
   * @param client_key Base64-encoded 16-byte `Sec-WebSocket-Key` header value.
   * @return Base64-encoded SHA-1 digest of `client_key` concatenated with the WebSocket GUID.
   */
  [[nodiscard]] std::string compute_websocket_accept(std::string_view client_key);

  /**
   * @brief Validate RFC 6455 HTTP/1.1 upgrade headers and derive the `Sec-WebSocket-Accept` token.
   *
   * @param headers Case-insensitive HTTP request headers.
   * @param accept_key_out Receives the computed `Sec-WebSocket-Accept` header value on success.
   * @return True when all required WebSocket upgrade headers are valid.
   */
  [[nodiscard]] bool validate_websocket_upgrade_headers(
    const SimpleWeb::CaseInsensitiveMultimap &headers,
    std::string &accept_key_out
  );

  /**
   * @brief Encode a single unfragmented RFC 6455 WebSocket frame.
   *
   * @param opcode Frame opcode.
   * @param payload Raw frame payload bytes.
   * @param mask True to apply a 4-byte masking key (client-to-server); false for server frames.
   * @param mask_key 32-bit mask key used when `mask == true`.
   * @return Wire-formatted RFC 6455 frame bytes.
   */
  [[nodiscard]] std::string encode_ws_frame(
    ws_opcode_e opcode,
    std::string_view payload,
    bool mask = false,
    std::uint32_t mask_key = 0
  );

  /**
   * @brief Parse the 8-byte binary audio frame header and return the Opus payload slice.
   *
   * @param frame Raw WebSocket binary frame payload.
   * @param header_out Populated header fields on success.
   * @param opus_payload_out Receives a view into `frame` containing the Opus packet bytes.
   * @return True when `frame` has a valid version, header size, and non-empty (or DTX) payload.
   */
  [[nodiscard]] bool parse_audio_frame(
    std::string_view frame,
    audio_frame_header_t &header_out,
    std::string_view &opus_payload_out
  );

  /**
   * @brief Serialize an 8-byte binary audio frame header followed by the raw Opus packet.
   *
   * @param header Binary frame header fields.
   * @param opus_payload Raw Opus encoded packet bytes (may be empty if `FLAG_DTX_SILENCE` is set).
   * @return Wire-formatted binary WebSocket message payload.
   */
  [[nodiscard]] std::string build_audio_frame(
    const audio_frame_header_t &header,
    std::string_view opus_payload
  );

  /**
   * @brief Injectable host virtual microphone backend for production HAL/WASAPI drivers and tests.
   */
  class virtual_mic_sink {
  public:
    /**
     * @brief Callback invoked by the sink whenever host application capture demand changes.
     */
    using demand_callback_t = std::function<void(bool active)>;

    /**
     * @brief Destroy the virtual microphone sink.
     */
    virtual ~virtual_mic_sink() = default;

    /**
     * @brief Report whether the platform virtual microphone driver is installed and ready.
     *
     * @return True when the virtual microphone device is available to receive PCM audio.
     */
    [[nodiscard]] virtual bool is_driver_ready() const = 0;

    /**
     * @brief Report whether the platform backend can detect host application capture start/stop.
     *
     * @return True when `mic_demand` auto-trigger events are supported.
     */
    [[nodiscard]] virtual bool supports_auto_trigger() const = 0;

    /**
     * @brief Activate virtual microphone routing for an incoming streaming session.
     *
     * Implementations may save and switch the OS default input device when appropriate.
     *
     * @return True if virtual microphone routing is active or ready; false on fatal error.
     */
    virtual bool on_stream_started() = 0;

    /**
     * @brief Deactivate virtual microphone routing after all streaming sessions end.
     *
     * Implementations should restore any previously saved OS default input device.
     */
    virtual void on_stream_stopped() = 0;

    /**
     * @brief Push decoded 48 kHz mono float32 PCM samples into the virtual microphone.
     *
     * @param samples Pointer to interleaved mono float32 samples in `[-1.0, 1.0]`.
     * @param sample_count Number of samples to enqueue.
     */
    virtual void push_pcm(const float *samples, std::size_t sample_count) = 0;

    /**
     * @brief Flush any buffered audio inside the virtual microphone driver.
     */
    virtual void reset() = 0;

    /**
     * @brief Register or clear the callback invoked when host capture demand changes.
     *
     * @param callback Callback invoked with `true` when host capture starts and `false` when it stops.
     */
    virtual void set_demand_callback(demand_callback_t callback) = 0;
  };

  /**
   * @brief Create the host platform's virtual microphone sink (or a safe no-op stub on unsupported platforms).
   *
   * @return Shared pointer to the platform virtual microphone sink.
   */
  [[nodiscard]] std::shared_ptr<virtual_mic_sink> make_platform_sink();

  /**
   * @brief Send an asynchronous HTTP JSON error response on an unaccepted upgrade socket and close it.
   *
   * @param socket Upgraded TLS socket moved from `Simple-Web-Server::on_upgrade`.
   * @param status_code HTTP status code (e.g. 400, 401, 403, 404, 409).
   * @param status_text HTTP reason phrase (e.g. `"Forbidden"`).
   * @param json_body Compact JSON error body.
   */
  void write_http_error_and_close(
    std::unique_ptr<nvhttp::SunshineHTTPS> socket,
    int status_code,
    std::string_view status_text,
    std::string_view json_body
  );

  /**
   * @brief Asynchronous WSS microphone relay and Opus decoder managing a single active stream session.
   */
  class service: public std::enable_shared_from_this<service> {
  public:
    /**
     * @brief Clock type used by the jitter/staleness guard.
     */
    using clock_t = std::chrono::steady_clock;

    /**
     * @brief Construct a microphone relay service backed by the given virtual microphone sink.
     *
     * @param sink Virtual microphone backend; uses a safe unavailable stub if null.
     * @param initial_enabled Initial host `mic_forwarding` toggle state.
     * @param demand_debounce Debounce duration applied when host capture demand transitions to false.
     */
    explicit service(
      std::shared_ptr<virtual_mic_sink> sink,
      bool initial_enabled = true,
      std::chrono::milliseconds demand_debounce = DEFAULT_DEMAND_DEBOUNCE
    );

    /**
     * @brief Destroy the service and release any active WebSocket session.
     */
    ~service();

    /**
     * @brief Atomically update whether host microphone forwarding is enabled.
     *
     * Disabling immediately closes any active WSS session and releases virtual mic routing.
     *
     * @param enabled True to enable microphone forwarding; false to disable.
     */
    void set_enabled(bool enabled);

    /**
     * @brief Check whether host microphone forwarding is currently enabled.
     *
     * @return True when enabled.
     */
    [[nodiscard]] bool is_enabled() const;

    /**
     * @brief Report whether the underlying virtual microphone driver is installed and ready.
     *
     * @return True when ready.
     */
    [[nodiscard]] bool is_driver_ready() const;

    /**
     * @brief Report whether the underlying sink supports on-demand auto-trigger.
     *
     * @return True when supported.
     */
    [[nodiscard]] bool supports_auto_trigger() const;

    /**
     * @brief Notify the relay that a GameStream session has started.
     *
     * Activates virtual microphone routing when `is_enabled()` is true.
     */
    void on_stream_started();

    /**
     * @brief Notify the relay that all GameStream sessions have ended.
     *
     * Closes any active WSS session, flushes the sink, and restores the OS default input device.
     */
    void on_stream_stopped();

    /**
     * @brief Accept an authenticated WebSocket upgrade and start asynchronous reading/writing.
     *
     * Replaces any existing active WSS session cleanly.
     *
     * @param socket TLS socket moved out of `Simple-Web-Server::on_upgrade`.
     * @param client_uuid Persistent UUID of the authenticated paired client.
     * @param accept_key Precomputed RFC 6455 `Sec-WebSocket-Accept` header value.
     */
    void accept_upgrade(
      std::unique_ptr<nvhttp::SunshineHTTPS> socket,
      std::string client_uuid,
      std::string accept_key
    );

    /**
     * @brief Close the active WebSocket session, if any.
     *
     * @param close_code RFC 6455 close status code.
     * @param reason Short UTF-8 close reason string.
     */
    void close_active_session(std::uint16_t close_code = 1000, std::string_view reason = "stream_ended");

    /**
     * @brief Report whether a WebSocket microphone session is currently active.
     *
     * @return True when an active session is open.
     */
    [[nodiscard]] bool has_active_ws_session() const;

    /**
     * @brief Return the cumulative number of dropped stale/duplicate/invalid audio frames.
     *
     * @return Dropped frame counter across sessions served by this instance.
     */
    [[nodiscard]] std::uint64_t dropped_frames() const;

    /**
     * @brief Return the cumulative number of decoded Opus/PLC audio frames pushed to the sink.
     *
     * @return Decoded frame counter across sessions served by this instance.
     */
    [[nodiscard]] std::uint64_t decoded_frames() const;

    /**
     * @brief Return the current debounced host capture demand state.
     *
     * @return True when host capture demand is currently advertised as active.
     */
    [[nodiscard]] bool is_demand_active() const;

    /**
     * @brief Decode and process one binary audio frame directly (for unit tests and internal pipeline).
     *
     * @param frame_bytes Raw binary WebSocket payload (8-byte header + Opus packet).
     * @param now Timestamp of arrival used by the jitter/staleness guard.
     * @return True when the frame was accepted/decoded; false if malformed or dropped as stale/duplicate.
     */
    bool process_binary_audio_frame(
      std::string_view frame_bytes,
      clock_t::time_point now = clock_t::now()
    );

    /**
     * @brief Reset decoder and jitter-guard state for a fresh audio stream.
     */
    void reset_decoder_state();

  private:
    class session_impl;
    struct decoder_state_t;

    void handle_sink_demand(bool active);
    void demand_timer_loop();
    void send_text_to_active_session(std::string json_text);
    [[nodiscard]] bool is_active_session(const session_impl *candidate) const;

    std::shared_ptr<virtual_mic_sink> sink_;  ///< Host virtual microphone backend.
    std::atomic<bool> enabled_ {true};  ///< Live host mic forwarding toggle.
    std::atomic<bool> stream_active_ {false};  ///< True while at least one GameStream session is running.
    std::atomic<bool> routing_active_ {false};  ///< True while the sink's stream routing is active.
    std::chrono::milliseconds demand_debounce_;  ///< Debounce delay before emitting `mic_demand(active:false)`.

    mutable std::mutex state_mutex_;  ///< Protects active session pointer, demand state, and debounce timer.
    std::shared_ptr<session_impl> active_session_;  ///< Currently connected WSS microphone session, if any.
    bool raw_demand_ {false};  ///< Latest instantaneous demand reported by the sink.
    bool published_demand_ {false};  ///< Debounced demand state published to the active WSS client.
    std::uint64_t demand_generation_ {0};  ///< Generation counter cancelling superseded stop-debounce callbacks.
    std::condition_variable demand_timer_cv_;  ///< Wakes the service-owned demand debounce thread.
    bool demand_timer_stop_ {false};  ///< Signals the demand debounce thread to exit during destruction.
    bool demand_timer_armed_ {false};  ///< True when a stop-debounce deadline is pending.
    clock_t::time_point demand_timer_deadline_ {};  ///< Deadline for the pending stop-debounce transition.
    std::uint64_t demand_timer_gen_ {0};  ///< Generation token matching the armed debounce deadline.
    std::thread demand_timer_thread_;  ///< Service-owned cancellation-safe demand debounce worker.

    std::mutex decoder_mutex_;  ///< Serializes Opus decoder state and frame sequencing.
    std::unique_ptr<decoder_state_t> decoder_;  ///< Opus decoder and jitter/fade-in state.
    std::atomic<std::uint64_t> dropped_frames_ {0};  ///< Total dropped/stale/invalid frames.
    std::atomic<std::uint64_t> decoded_frames_ {0};  ///< Total decoded/PLC frames pushed to sink.
  };

  /**
   * @brief Access the process-wide singleton microphone relay service.
   *
   * @return Shared pointer to the global `mic_relay::service`.
   */
  [[nodiscard]] std::shared_ptr<service> global_service();

}  // namespace mic_relay
