/**
 * @file src/mic_relay.cpp
 * @brief Client-to-host WebSocket microphone relay and Opus decoder implementation.
 */

// standard includes
#include <algorithm>
#include <array>
#include <cctype>
#include <cmath>
#include <condition_variable>
#include <cstring>
#include <deque>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <thread>
#include <utility>
#include <vector>

// lib includes
#include <boost/asio/bind_executor.hpp>
#include <boost/asio/buffer.hpp>
#include <boost/asio/ip/tcp.hpp>
#include <boost/asio/post.hpp>
#include <boost/asio/steady_timer.hpp>
#include <boost/asio/strand.hpp>
#include <boost/asio/write.hpp>
#include <nlohmann/json.hpp>
#include <openssl/evp.h>
#include <opus/opus.h>

// local includes
#include "config.h"
#include "logging.h"
#include "mic_relay.h"
#include "nvhttp.h"
#ifdef __APPLE__
  #include "platform/macos/virtual_mic_host.h"
#elif defined(_WIN32)
  #include "platform/windows/virtual_mic_host.h"
#endif

namespace mic_relay {
  using namespace std::literals;

  namespace {
    constexpr std::string_view WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

    /**
     * @brief Safe fallback sink for platforms without a virtual microphone backend.
     */
    class noop_virtual_mic_sink final: public virtual_mic_sink {
    public:
      [[nodiscard]] bool is_driver_ready() const override {
        return false;
      }

      [[nodiscard]] bool supports_auto_trigger() const override {
        return false;
      }

      bool on_stream_started() override {
        return false;
      }

      void on_stream_stopped() override {
      }

      void push_pcm(const float *, std::size_t) override {
      }

      void reset() override {
      }

      void set_demand_callback(demand_callback_t) override {
      }
    };

    bool iequals_ascii(std::string_view a, std::string_view b) {
      if (a.size() != b.size()) {
        return false;
      }
      for (std::size_t i = 0; i < a.size(); ++i) {
        if (std::tolower(static_cast<unsigned char>(a[i])) != std::tolower(static_cast<unsigned char>(b[i]))) {
          return false;
        }
      }
      return true;
    }

    bool header_contains_token(std::string_view header_value, std::string_view token) {
      std::size_t pos = 0;
      while (pos < header_value.size()) {
        const auto comma = header_value.find(',', pos);
        auto part = comma == std::string_view::npos ? header_value.substr(pos) : header_value.substr(pos, comma - pos);
        while (!part.empty() && std::isspace(static_cast<unsigned char>(part.front()))) {
          part.remove_prefix(1);
        }
        while (!part.empty() && std::isspace(static_cast<unsigned char>(part.back()))) {
          part.remove_suffix(1);
        }
        if (iequals_ascii(part, token)) {
          return true;
        }
        if (comma == std::string_view::npos) {
          break;
        }
        pos = comma + 1;
      }
      return false;
    }

    std::string trim_ascii(std::string_view value) {
      while (!value.empty() && std::isspace(static_cast<unsigned char>(value.front()))) {
        value.remove_prefix(1);
      }
      while (!value.empty() && std::isspace(static_cast<unsigned char>(value.back()))) {
        value.remove_suffix(1);
      }
      return std::string {value};
    }

    bool is_valid_ws_key(std::string_view key) {
      // RFC 6455 requires a base64-encoded 16-byte nonce (24 chars ending with "==").
      if (key.size() != 24 || key[22] != '=' || key[23] != '=') {
        return false;
      }
      for (std::size_t i = 0; i < 22; ++i) {
        const unsigned char ch = static_cast<unsigned char>(key[i]);
        const bool ok = std::isalnum(ch) || ch == '+' || ch == '/';
        if (!ok) {
          return false;
        }
      }
      return true;
    }

    bool is_valid_opcode(std::uint8_t raw) {
      return raw == 0x0 || raw == 0x1 || raw == 0x2 || raw == 0x8 || raw == 0x9 || raw == 0xA;
    }

    bool is_control_opcode(ws_opcode_e opcode) {
      return opcode == ws_opcode_e::close || opcode == ws_opcode_e::ping || opcode == ws_opcode_e::pong;
    }

    std::string make_hello_json(bool driver_ready, bool auto_trigger) {
      return nlohmann::json {
        {"type", "hello"},
        {"version", PROTOCOL_VERSION},
        {"sample_rate", SAMPLE_RATE_HZ},
        {"channels", CHANNELS},
        {"frame_ms", FRAME_DURATION_MS},
        {"driver_ready", driver_ready},
        {"auto_trigger", auto_trigger}
      }
        .dump();
    }

    std::string make_demand_json(bool active) {
      return nlohmann::json {
        {"type", "mic_demand"},
        {"active", active},
        {"reason", "host_app_capture"},
        {"hold_hint_ms", DEFAULT_HOLD_HINT_MS}
      }
        .dump();
    }

    std::string make_status_json(std::string_view state, std::uint64_t dropped_frames) {
      return nlohmann::json {
        {"type", "status"},
        {"state", state},
        {"dropped_frames", dropped_frames}
      }
        .dump();
    }

    std::string build_close_payload(std::uint16_t code, std::string_view reason) {
      std::string payload;
      payload.reserve(2 + reason.size());
      payload.push_back(static_cast<char>((code >> 8) & 0xFF));
      payload.push_back(static_cast<char>(code & 0xFF));
      if (!reason.empty()) {
        const auto capped = reason.substr(0, 123);  // RFC 6455 control frame max 125 bytes.
        payload.append(capped);
      }
      return payload;
    }
  }  // namespace

  ws_frame_parser::ws_frame_parser(bool require_masked):
      require_masked_(require_masked) {
  }

  void ws_frame_parser::reset() {
    buffer_.clear();
    fragmented_ = false;
    fragmented_opcode_ = ws_opcode_e::text;
    fragmented_payload_.clear();
  }

  bool ws_frame_parser::feed(std::string_view data, std::vector<ws_message_t> &out_messages, std::uint16_t &close_code_out) {
    close_code_out = 1000;
    if (!data.empty()) {
      buffer_.append(data);
    }

    while (buffer_.size() >= 2) {
      const auto b0 = static_cast<std::uint8_t>(buffer_[0]);
      const auto b1 = static_cast<std::uint8_t>(buffer_[1]);

      // RSV1/2/3 must be 0 since no WebSocket extensions are negotiated.
      if ((b0 & 0x70) != 0) {
        close_code_out = 1002;
        return false;
      }

      const bool fin = (b0 & 0x80) != 0;
      const auto raw_opcode = static_cast<std::uint8_t>(b0 & 0x0F);
      if (!is_valid_opcode(raw_opcode)) {
        close_code_out = 1002;
        return false;
      }
      const auto opcode = static_cast<ws_opcode_e>(raw_opcode);
      const bool masked = (b1 & 0x80) != 0;
      if (require_masked_ && !masked) {
        close_code_out = 1002;
        return false;
      }
      if (!require_masked_ && masked) {
        close_code_out = 1002;
        return false;
      }

      std::size_t header_len = 2;
      std::uint64_t payload_len = b1 & 0x7F;
      if (payload_len == 126) {
        if (buffer_.size() < header_len + 2) {
          break;
        }
        payload_len = (static_cast<std::uint64_t>(static_cast<std::uint8_t>(buffer_[2])) << 8) |
                      static_cast<std::uint64_t>(static_cast<std::uint8_t>(buffer_[3]));
        header_len += 2;
      } else if (payload_len == 127) {
        if (buffer_.size() < header_len + 8) {
          break;
        }
        payload_len = 0;
        for (int i = 0; i < 8; ++i) {
          payload_len = (payload_len << 8) | static_cast<std::uint8_t>(buffer_[2 + i]);
        }
        header_len += 8;
      }

      if (is_control_opcode(opcode) && (!fin || payload_len > 125)) {
        close_code_out = 1002;
        return false;
      }
      if (payload_len > MAX_WS_FRAME_BYTES) {
        close_code_out = 1009;
        return false;
      }

      const std::size_t mask_bytes = masked ? 4 : 0;
      const std::size_t total_frame_len = header_len + mask_bytes + static_cast<std::size_t>(payload_len);
      if (buffer_.size() < total_frame_len) {
        break;
      }

      std::string payload;
      payload.resize(static_cast<std::size_t>(payload_len));
      const std::size_t payload_offset = header_len + mask_bytes;
      if (masked) {
        const auto *mask_key = reinterpret_cast<const std::uint8_t *>(buffer_.data() + header_len);
        for (std::size_t i = 0; i < payload.size(); ++i) {
          payload[i] = static_cast<char>(static_cast<std::uint8_t>(buffer_[payload_offset + i]) ^ mask_key[i & 3U]);
        }
      } else if (!payload.empty()) {
        std::memcpy(payload.data(), buffer_.data() + payload_offset, payload.size());
      }

      buffer_.erase(0, total_frame_len);

      if (is_control_opcode(opcode)) {
        out_messages.push_back(ws_message_t {opcode, std::move(payload)});
        continue;
      }

      if (opcode == ws_opcode_e::continuation) {
        if (!fragmented_) {
          close_code_out = 1002;
          return false;
        }
        if (fragmented_payload_.size() + payload.size() > MAX_WS_FRAME_BYTES) {
          close_code_out = 1009;
          return false;
        }
        fragmented_payload_.append(payload);
        if (fin) {
          out_messages.push_back(ws_message_t {fragmented_opcode_, std::move(fragmented_payload_)});
          fragmented_payload_.clear();
          fragmented_ = false;
        }
        continue;
      }

      if (fragmented_) {
        close_code_out = 1002;
        return false;
      }

      if (fin) {
        out_messages.push_back(ws_message_t {opcode, std::move(payload)});
      } else {
        fragmented_ = true;
        fragmented_opcode_ = opcode;
        fragmented_payload_ = std::move(payload);
      }
    }

    return true;
  }

  std::string compute_websocket_accept(std::string_view client_key) {
    std::string combined;
    combined.reserve(client_key.size() + WS_GUID.size());
    combined.append(client_key);
    combined.append(WS_GUID);

    std::array<unsigned char, 20> sha1_digest {};
    unsigned int digest_len = 0;
    if (EVP_Digest(combined.data(), combined.size(), sha1_digest.data(), &digest_len, EVP_sha1(), nullptr) != 1 || digest_len != 20) {
      return {};
    }

    std::array<unsigned char, 32> encoded {};
    const int encoded_len = EVP_EncodeBlock(encoded.data(), sha1_digest.data(), static_cast<int>(sha1_digest.size()));
    if (encoded_len <= 0) {
      return {};
    }
    return std::string {reinterpret_cast<const char *>(encoded.data()), static_cast<std::size_t>(encoded_len)};
  }

  bool validate_websocket_upgrade_headers(
    const SimpleWeb::CaseInsensitiveMultimap &headers,
    std::string &accept_key_out
  ) {
    accept_key_out.clear();
    const auto upgrade_it = headers.find("Upgrade");
    if (upgrade_it == headers.end() || !header_contains_token(upgrade_it->second, "websocket")) {
      return false;
    }

    const auto connection_it = headers.find("Connection");
    if (connection_it == headers.end() || !header_contains_token(connection_it->second, "upgrade")) {
      return false;
    }

    const auto version_it = headers.find("Sec-WebSocket-Version");
    if (version_it == headers.end() || trim_ascii(version_it->second) != "13") {
      return false;
    }

    const auto key_it = headers.find("Sec-WebSocket-Key");
    if (key_it == headers.end()) {
      return false;
    }

    const auto trimmed_key = trim_ascii(key_it->second);
    if (!is_valid_ws_key(trimmed_key)) {
      return false;
    }

    accept_key_out = compute_websocket_accept(trimmed_key);
    return !accept_key_out.empty();
  }

  std::string encode_ws_frame(
    ws_opcode_e opcode,
    std::string_view payload,
    bool mask,
    std::uint32_t mask_key
  ) {
    std::string frame;
    frame.reserve(2 + 8 + (mask ? 4 : 0) + payload.size());
    frame.push_back(static_cast<char>(0x80U | static_cast<std::uint8_t>(opcode)));

    const std::uint8_t mask_bit = mask ? 0x80U : 0x00U;
    if (payload.size() < 126) {
      frame.push_back(static_cast<char>(mask_bit | static_cast<std::uint8_t>(payload.size())));
    } else if (payload.size() <= 0xFFFFU) {
      frame.push_back(static_cast<char>(mask_bit | 126U));
      frame.push_back(static_cast<char>((payload.size() >> 8) & 0xFFU));
      frame.push_back(static_cast<char>(payload.size() & 0xFFU));
    } else {
      frame.push_back(static_cast<char>(mask_bit | 127U));
      const std::uint64_t len = payload.size();
      for (int shift = 56; shift >= 0; shift -= 8) {
        frame.push_back(static_cast<char>((len >> shift) & 0xFFU));
      }
    }

    if (mask) {
      const std::array<std::uint8_t, 4> mask_bytes {
        static_cast<std::uint8_t>((mask_key >> 24) & 0xFFU),
        static_cast<std::uint8_t>((mask_key >> 16) & 0xFFU),
        static_cast<std::uint8_t>((mask_key >> 8) & 0xFFU),
        static_cast<std::uint8_t>(mask_key & 0xFFU)
      };
      frame.append(reinterpret_cast<const char *>(mask_bytes.data()), mask_bytes.size());
      for (std::size_t i = 0; i < payload.size(); ++i) {
        frame.push_back(static_cast<char>(static_cast<std::uint8_t>(payload[i]) ^ mask_bytes[i & 3U]));
      }
    } else if (!payload.empty()) {
      frame.append(payload);
    }

    return frame;
  }

  bool parse_audio_frame(
    std::string_view frame,
    audio_frame_header_t &header_out,
    std::string_view &opus_payload_out
  ) {
    if (frame.size() < AUDIO_HEADER_BYTES) {
      return false;
    }

    const auto byte0 = static_cast<std::uint8_t>(frame[0]);
    const auto version = static_cast<std::uint8_t>((byte0 >> 4) & 0x0FU);
    if (version != PROTOCOL_VERSION) {
      return false;
    }

    header_out.version = version;
    header_out.flags = static_cast<std::uint8_t>(byte0 & 0x0FU);
    header_out.sequence = static_cast<std::uint16_t>(
      (static_cast<std::uint16_t>(static_cast<std::uint8_t>(frame[2])) << 8) |
      static_cast<std::uint16_t>(static_cast<std::uint8_t>(frame[3]))
    );
    header_out.timestamp_ms =
      (static_cast<std::uint32_t>(static_cast<std::uint8_t>(frame[4])) << 24) |
      (static_cast<std::uint32_t>(static_cast<std::uint8_t>(frame[5])) << 16) |
      (static_cast<std::uint32_t>(static_cast<std::uint8_t>(frame[6])) << 8) |
      static_cast<std::uint32_t>(static_cast<std::uint8_t>(frame[7]));

    opus_payload_out = frame.substr(AUDIO_HEADER_BYTES);
    if (opus_payload_out.size() > MAX_OPUS_PACKET_BYTES) {
      return false;
    }
    if (opus_payload_out.empty() && (header_out.flags & FLAG_DTX_SILENCE) == 0) {
      return false;
    }
    return true;
  }

  std::string build_audio_frame(const audio_frame_header_t &header, std::string_view opus_payload) {
    std::string out;
    out.reserve(AUDIO_HEADER_BYTES + opus_payload.size());
    out.push_back(static_cast<char>(((header.version & 0x0FU) << 4) | (header.flags & 0x0FU)));
    out.push_back(0);
    out.push_back(static_cast<char>((header.sequence >> 8) & 0xFFU));
    out.push_back(static_cast<char>(header.sequence & 0xFFU));
    out.push_back(static_cast<char>((header.timestamp_ms >> 24) & 0xFFU));
    out.push_back(static_cast<char>((header.timestamp_ms >> 16) & 0xFFU));
    out.push_back(static_cast<char>((header.timestamp_ms >> 8) & 0xFFU));
    out.push_back(static_cast<char>(header.timestamp_ms & 0xFFU));
    if (!opus_payload.empty()) {
      out.append(opus_payload);
    }
    return out;
  }

  std::shared_ptr<virtual_mic_sink> make_platform_sink() {
#ifdef __APPLE__
    return platf::macos::virtual_mic::make_sink();
#elif defined(_WIN32)
    return platf::windows::virtual_mic::make_sink();
#else
    return std::make_shared<noop_virtual_mic_sink>();
#endif
  }

  void write_http_error_and_close(
    std::unique_ptr<nvhttp::SunshineHTTPS> socket,
    int status_code,
    std::string_view status_text,
    std::string_view json_body
  ) {
    if (!socket) {
      return;
    }
    auto shared_socket = std::shared_ptr<nvhttp::SunshineHTTPS>(std::move(socket));
    auto response = std::make_shared<std::string>(
      "HTTP/1.1 " + std::to_string(status_code) + " " + std::string {status_text} +
      "\r\nContent-Type: application/json; charset=utf-8"
      "\r\nCache-Control: no-store"
      "\r\nConnection: close"
      "\r\nContent-Length: " +
      std::to_string(json_body.size()) +
      "\r\n\r\n" +
      std::string {json_body}
    );
    boost::asio::async_write(
      *shared_socket,
      boost::asio::buffer(*response),
      [shared_socket, response](const boost::system::error_code &, std::size_t) {
        boost::system::error_code ec;
        shared_socket->lowest_layer().cancel(ec);
        shared_socket->lowest_layer().close(ec);
      }
    );
  }

  struct service::decoder_state_t {
    OpusDecoder *opus {nullptr};
    bool has_seq {false};
    std::uint16_t last_seq {0};
    bool has_time_anchor {false};
    std::uint32_t anchor_client_ts_ms {0};
    clock_t::time_point anchor_host_time {};
    int fade_samples_remaining {FADE_IN_SAMPLES};

    decoder_state_t() {
      int err = OPUS_OK;
      opus = opus_decoder_create(SAMPLE_RATE_HZ, CHANNELS, &err);
      if (err != OPUS_OK || !opus) {
        BOOST_LOG(error) << "mic_relay: opus_decoder_create failed: "sv << opus_strerror(err);
        opus = nullptr;
      }
    }

    ~decoder_state_t() {
      if (opus) {
        opus_decoder_destroy(opus);
        opus = nullptr;
      }
    }

    void reset() {
      if (opus) {
        opus_decoder_ctl(opus, OPUS_RESET_STATE);
      }
      has_seq = false;
      last_seq = 0;
      has_time_anchor = false;
      anchor_client_ts_ms = 0;
      anchor_host_time = {};
      fade_samples_remaining = FADE_IN_SAMPLES;
    }
  };

  class service::session_impl final: public std::enable_shared_from_this<session_impl> {
  public:
    session_impl(
      std::weak_ptr<service> owner,
      std::unique_ptr<nvhttp::SunshineHTTPS> socket,
      std::string client_uuid
    ):
        owner_(std::move(owner)),
        socket_(std::move(socket)),
        strand_(boost::asio::make_strand(socket_->get_executor())),
        close_timer_(socket_->get_executor()),
        client_uuid_(std::move(client_uuid)) {
    }

    ~session_impl() {
      close_socket_immediately();
    }

    void start(
      std::string accept_key,
      std::string hello_json,
      std::optional<std::string> initial_demand_json,
      std::string initial_status_json
    ) {
      auto self = shared_from_this();
      boost::asio::post(strand_, [self, accept_key = std::move(accept_key), hello_json = std::move(hello_json), initial_demand_json = std::move(initial_demand_json), initial_status_json = std::move(initial_status_json)]() mutable {
        if (self->closed_ || !self->socket_) {
          return;
        }
        boost::system::error_code ec;
        self->socket_->lowest_layer().set_option(boost::asio::ip::tcp::no_delay(true), ec);

        std::string handshake_resp =
          "HTTP/1.1 101 Switching Protocols\r\n"
          "Upgrade: websocket\r\n"
          "Connection: Upgrade\r\n"
          "Sec-WebSocket-Accept: " +
          accept_key +
          "\r\n"
          "Cache-Control: no-store\r\n\r\n";

        self->enqueue_frame_locked(std::move(handshake_resp));
        self->enqueue_frame_locked(encode_ws_frame(ws_opcode_e::text, hello_json));
        if (initial_demand_json) {
          self->enqueue_frame_locked(encode_ws_frame(ws_opcode_e::text, *initial_demand_json));
        }
        self->enqueue_frame_locked(encode_ws_frame(ws_opcode_e::text, initial_status_json));
        self->flush_write_locked();
        self->do_read_locked();
      });
    }

    void send_text(std::string json_text) {
      auto self = shared_from_this();
      boost::asio::post(strand_, [self, frame = encode_ws_frame(ws_opcode_e::text, json_text)]() mutable {
        if (self->closed_ || self->close_requested_ || !self->socket_) {
          return;
        }
        if (self->enqueue_frame_locked(std::move(frame))) {
          self->flush_write_locked();
        }
      });
    }

    void close(std::uint16_t code, std::string_view reason) {
      auto self = shared_from_this();
      auto close_frame = encode_ws_frame(ws_opcode_e::close, build_close_payload(code, reason));
      boost::asio::post(strand_, [self, close_frame = std::move(close_frame)]() mutable {
        self->initiate_close_locked(std::move(close_frame));
      });
    }

    void force_close() {
      auto self = shared_from_this();
      boost::asio::post(strand_, [self]() {
        self->finish_session_locked();
      });
    }

  private:
    void do_read_locked() {
      if (closed_ || close_requested_ || !socket_) {
        return;
      }
      auto self = shared_from_this();
      socket_->async_read_some(
        boost::asio::buffer(read_buf_),
        boost::asio::bind_executor(strand_, [self](const boost::system::error_code &ec, std::size_t bytes) {
          self->on_read_locked(ec, bytes);
        })
      );
    }

    void on_read_locked(const boost::system::error_code &ec, std::size_t bytes) {
      if (closed_ || close_requested_) {
        return;
      }
      const auto owner = owner_.lock();
      if (!owner || !owner->is_active_session(this)) {
        finish_session_locked();
        return;
      }
      if (ec) {
        finish_session_locked();
        return;
      }

      std::vector<ws_message_t> messages;
      std::uint16_t protocol_error = 1000;
      if (!parser_.feed(std::string_view {read_buf_.data(), bytes}, messages, protocol_error)) {
        initiate_close_locked(encode_ws_frame(ws_opcode_e::close, build_close_payload(protocol_error, "protocol_error")));
        return;
      }

      for (const auto &msg : messages) {
        if (closed_ || close_requested_ || !owner->is_active_session(this)) {
          return;
        }
        if (msg.opcode == ws_opcode_e::close) {
          initiate_close_locked(encode_ws_frame(ws_opcode_e::close, build_close_payload(1000, "closed")));
          return;
        }
        if (msg.opcode == ws_opcode_e::ping) {
          if (!enqueue_frame_locked(encode_ws_frame(ws_opcode_e::pong, msg.payload))) {
            return;
          }
          flush_write_locked();
          continue;
        }
        if (msg.opcode == ws_opcode_e::pong) {
          continue;
        }
        if (msg.opcode == ws_opcode_e::text) {
          handle_text_message_locked(*owner, msg.payload);
          continue;
        }
        if (msg.opcode == ws_opcode_e::binary) {
          owner->process_binary_audio_frame(msg.payload);
        }
      }

      do_read_locked();
    }

    void handle_text_message_locked(service &owner, std::string_view text) {
      try {
        const auto json = nlohmann::json::parse(text);
        if (!json.is_object()) {
          return;
        }
        const auto type = json.value("type", std::string {});
        if (type == "ping") {
          nlohmann::json pong {
            {"type", "pong"},
            {"ts", json.value("ts", std::int64_t {0})}
          };
          if (enqueue_frame_locked(encode_ws_frame(ws_opcode_e::text, pong.dump()))) {
            flush_write_locked();
          }
        } else if (type == "mic_state") {
          const bool capturing = json.value("capturing", false);
          if (!capturing && owner.is_active_session(this)) {
            owner.reset_decoder_state();
          }
          BOOST_LOG(debug) << "mic_relay: client " << client_uuid_ << " mic_state capturing=" << capturing;
        }
      } catch (const std::exception &) {
        // Ignore malformed optional client telemetry JSON rather than tearing down audio.
      }
    }

    bool enqueue_frame_locked(std::string frame) {
      if (closed_ || !socket_) {
        return false;
      }
      if (write_queue_.size() >= MAX_WS_WRITE_QUEUE) {
        BOOST_LOG(warning) << "mic_relay: write queue exceeded " << MAX_WS_WRITE_QUEUE
                           << " frames for client " << client_uuid_ << ", closing session";
        finish_session_locked();
        return false;
      }
      write_queue_.push_back(std::make_shared<const std::string>(std::move(frame)));
      return true;
    }

    void initiate_close_locked(std::string close_frame) {
      if (closed_ || !socket_) {
        return;
      }
      if (!close_requested_) {
        close_requested_ = true;
        arm_close_timer_locked();
      }
      if (enqueue_frame_locked(std::move(close_frame))) {
        flush_write_locked();
      }
    }

    void arm_close_timer_locked() {
      auto self = shared_from_this();
      close_timer_.expires_after(CLOSE_TIMEOUT);
      close_timer_.async_wait(
        boost::asio::bind_executor(strand_, [self](const boost::system::error_code &ec) {
          if (!ec && !self->closed_) {
            self->finish_session_locked();
          }
        })
      );
    }

    void flush_write_locked() {
      if (write_in_progress_ || write_queue_.empty() || closed_ || !socket_) {
        return;
      }
      auto payload = std::move(write_queue_.front());
      write_queue_.pop_front();
      write_in_progress_ = true;
      auto self = shared_from_this();
      boost::asio::async_write(
        *socket_,
        boost::asio::buffer(*payload),
        boost::asio::bind_executor(strand_, [self, payload](const boost::system::error_code &ec, std::size_t) {
          self->on_write_locked(ec);
        })
      );
    }

    void on_write_locked(const boost::system::error_code &ec) {
      write_in_progress_ = false;
      if (closed_) {
        return;
      }
      if (ec) {
        finish_session_locked();
        return;
      }
      if (!write_queue_.empty()) {
        flush_write_locked();
        return;
      }
      if (close_requested_) {
        finish_session_locked();
      }
    }

    void close_socket_immediately() {
      closed_ = true;
      write_queue_.clear();
      close_timer_.cancel();
      boost::system::error_code ec;
      if (socket_) {
        socket_->lowest_layer().cancel(ec);
        socket_->lowest_layer().close(ec);
      }
    }

    void finish_session_locked() {
      if (closed_) {
        return;
      }
      close_socket_immediately();
      if (const auto owner = owner_.lock()) {
        std::lock_guard lock {owner->state_mutex_};
        if (owner->active_session_.get() == this) {
          owner->active_session_.reset();
        }
      }
    }

    std::weak_ptr<service> owner_;
    std::unique_ptr<nvhttp::SunshineHTTPS> socket_;
    boost::asio::strand<boost::asio::any_io_executor> strand_;
    boost::asio::steady_timer close_timer_;
    std::string client_uuid_;
    ws_frame_parser parser_ {true};
    std::array<char, 8192> read_buf_ {};
    std::deque<std::shared_ptr<const std::string>> write_queue_;
    bool write_in_progress_ {false};
    bool close_requested_ {false};
    bool closed_ {false};
  };

  service::service(
    std::shared_ptr<virtual_mic_sink> sink,
    bool initial_enabled,
    std::chrono::milliseconds demand_debounce
  ):
      sink_(sink ? std::move(sink) : std::make_shared<noop_virtual_mic_sink>()),
      enabled_(initial_enabled),
      demand_debounce_(demand_debounce),
      decoder_(std::make_unique<decoder_state_t>()) {
    if (demand_debounce_.count() > 0) {
      demand_timer_thread_ = std::thread([this]() {
        demand_timer_loop();
      });
    }
  }

  service::~service() {
    {
      std::lock_guard lock {state_mutex_};
      demand_timer_stop_ = true;
      demand_timer_armed_ = false;
      ++demand_generation_;
    }
    demand_timer_cv_.notify_all();
    if (demand_timer_thread_.joinable()) {
      demand_timer_thread_.join();
    }
    sink_->set_demand_callback({});
    close_active_session(1001, "host_shutdown");
    if (routing_active_.exchange(false)) {
      sink_->on_stream_stopped();
    }
  }

  void service::set_enabled(bool enabled) {
    const bool prev = enabled_.exchange(enabled, std::memory_order_acq_rel);
    if (prev == enabled) {
      return;
    }
    if (!enabled) {
      close_active_session(1000, "mic_disabled");
      if (routing_active_.exchange(false)) {
        sink_->set_demand_callback({});
        sink_->reset();
        sink_->on_stream_stopped();
      }
      {
        std::lock_guard lock {state_mutex_};
        raw_demand_ = false;
        published_demand_ = false;
        demand_timer_armed_ = false;
        ++demand_generation_;
      }
      demand_timer_cv_.notify_one();
      reset_decoder_state();
    } else if (stream_active_.load(std::memory_order_acquire) && !routing_active_.exchange(true)) {
      std::weak_ptr<service> weak_self = shared_from_this();
      sink_->set_demand_callback([weak_self](bool active) {
        if (const auto self = weak_self.lock()) {
          self->handle_sink_demand(active);
        }
      });
      sink_->on_stream_started();
    }
  }

  bool service::is_enabled() const {
    return enabled_.load(std::memory_order_acquire);
  }

  bool service::is_driver_ready() const {
    return sink_->is_driver_ready();
  }

  bool service::supports_auto_trigger() const {
    return sink_->supports_auto_trigger();
  }

  void service::on_stream_started() {
    stream_active_.store(true, std::memory_order_release);
    if (!enabled_.load(std::memory_order_acquire)) {
      return;
    }
    if (!routing_active_.exchange(true)) {
      std::weak_ptr<service> weak_self = shared_from_this();
      sink_->set_demand_callback([weak_self](bool active) {
        if (const auto self = weak_self.lock()) {
          self->handle_sink_demand(active);
        }
      });
      sink_->reset();
      sink_->on_stream_started();
    }
  }

  void service::on_stream_stopped() {
    stream_active_.store(false, std::memory_order_release);
    close_active_session(1000, "stream_ended");
    if (routing_active_.exchange(false)) {
      sink_->set_demand_callback({});
      sink_->reset();
      sink_->on_stream_stopped();
    }
    {
      std::lock_guard lock {state_mutex_};
      raw_demand_ = false;
      published_demand_ = false;
      demand_timer_armed_ = false;
      ++demand_generation_;
    }
    demand_timer_cv_.notify_one();
    reset_decoder_state();
  }

  void service::accept_upgrade(
    std::unique_ptr<nvhttp::SunshineHTTPS> socket,
    std::string client_uuid,
    std::string accept_key
  ) {
    if (!socket) {
      return;
    }
    if (!enabled_.load(std::memory_order_acquire)) {
      write_http_error_and_close(std::move(socket), 403, "Forbidden", R"({"error":"mic_disabled","enabled":false})");
      return;
    }

    // Ensure demand monitoring is attached if a test invokes accept_upgrade without stream_started().
    if (!routing_active_.load(std::memory_order_acquire)) {
      std::weak_ptr<service> weak_self = shared_from_this();
      sink_->set_demand_callback([weak_self](bool active) {
        if (const auto self = weak_self.lock()) {
          self->handle_sink_demand(active);
        }
      });
    }

    reset_decoder_state();

    std::shared_ptr<session_impl> old_session;
    std::shared_ptr<session_impl> new_session = std::make_shared<session_impl>(
      shared_from_this(),
      std::move(socket),
      std::move(client_uuid)
    );
    std::optional<std::string> initial_demand;
    {
      std::lock_guard lock {state_mutex_};
      old_session = std::move(active_session_);
      active_session_ = new_session;
      if (published_demand_) {
        initial_demand = make_demand_json(true);
      }
    }

    if (old_session) {
      old_session->close(1000, "replaced");
    }

    const bool driver_ready = sink_->is_driver_ready();
    const bool auto_trigger = sink_->supports_auto_trigger();
    const auto status_state = driver_ready ? "streaming"sv : "driver_missing"sv;
    new_session->start(
      std::move(accept_key),
      make_hello_json(driver_ready, auto_trigger),
      std::move(initial_demand),
      make_status_json(status_state, dropped_frames_.load(std::memory_order_relaxed))
    );
  }

  void service::close_active_session(std::uint16_t close_code, std::string_view reason) {
    std::shared_ptr<session_impl> current;
    {
      std::lock_guard lock {state_mutex_};
      current = std::move(active_session_);
    }
    if (current) {
      current->close(close_code, reason);
    }
  }

  bool service::has_active_ws_session() const {
    std::lock_guard lock {state_mutex_};
    return active_session_ != nullptr;
  }

  std::uint64_t service::dropped_frames() const {
    return dropped_frames_.load(std::memory_order_relaxed);
  }

  std::uint64_t service::decoded_frames() const {
    return decoded_frames_.load(std::memory_order_relaxed);
  }

  bool service::is_demand_active() const {
    std::lock_guard lock {state_mutex_};
    return published_demand_;
  }

  void service::handle_sink_demand(bool active) {
    if (!enabled_.load(std::memory_order_acquire)) {
      return;
    }

    std::shared_ptr<session_impl> session_to_notify;
    bool arm_debounce = false;
    {
      std::lock_guard lock {state_mutex_};
      raw_demand_ = active;
      ++demand_generation_;

      if (active) {
        demand_timer_armed_ = false;
        if (!published_demand_) {
          published_demand_ = true;
          session_to_notify = active_session_;
        }
      } else {
        if (!published_demand_) {
          demand_timer_armed_ = false;
          return;
        }
        if (demand_debounce_.count() <= 0) {
          demand_timer_armed_ = false;
          published_demand_ = false;
          session_to_notify = active_session_;
        } else {
          demand_timer_armed_ = true;
          demand_timer_deadline_ = clock_t::now() + demand_debounce_;
          demand_timer_gen_ = demand_generation_;
          arm_debounce = true;
        }
      }
    }

    if (arm_debounce) {
      demand_timer_cv_.notify_one();
      return;
    }
    if (session_to_notify) {
      session_to_notify->send_text(make_demand_json(active));
    }
  }

  void service::demand_timer_loop() {
    std::unique_lock lock {state_mutex_};
    while (!demand_timer_stop_) {
      if (!demand_timer_armed_) {
        demand_timer_cv_.wait(lock, [this]() {
          return demand_timer_stop_ || demand_timer_armed_;
        });
        continue;
      }

      const auto deadline = demand_timer_deadline_;
      const auto gen = demand_timer_gen_;
      demand_timer_cv_.wait_until(lock, deadline, [this, gen]() {
        return demand_timer_stop_ || !demand_timer_armed_ || demand_timer_gen_ != gen;
      });
      if (demand_timer_stop_) {
        break;
      }
      if (!demand_timer_armed_ || demand_timer_gen_ != gen) {
        continue;
      }
      if (clock_t::now() < deadline) {
        continue;
      }

      demand_timer_armed_ = false;
      std::shared_ptr<session_impl> notify;
      if (demand_generation_ == gen && !raw_demand_ && published_demand_) {
        published_demand_ = false;
        notify = active_session_;
      }
      if (notify) {
        lock.unlock();
        notify->send_text(make_demand_json(false));
        lock.lock();
      }
    }
  }

  bool service::is_active_session(const session_impl *candidate) const {
    std::lock_guard lock {state_mutex_};
    return active_session_.get() == candidate;
  }

  void service::send_text_to_active_session(std::string json_text) {
    std::shared_ptr<session_impl> current;
    {
      std::lock_guard lock {state_mutex_};
      current = active_session_;
    }
    if (current) {
      current->send_text(std::move(json_text));
    }
  }

  void service::reset_decoder_state() {
    std::lock_guard lock {decoder_mutex_};
    if (decoder_) {
      decoder_->reset();
    }
  }

  bool service::process_binary_audio_frame(std::string_view frame_bytes, clock_t::time_point now) {
    if (!enabled_.load(std::memory_order_acquire)) {
      return false;
    }

    audio_frame_header_t header {};
    std::string_view opus_payload;
    if (!parse_audio_frame(frame_bytes, header, opus_payload)) {
      dropped_frames_.fetch_add(1, std::memory_order_relaxed);
      return false;
    }

    std::lock_guard lock {decoder_mutex_};
    if (!decoder_ || !decoder_->opus) {
      return false;
    }

    // Bounded jitter / stale frame guard (~200 ms behind active client timeline).
    if (!decoder_->has_time_anchor) {
      decoder_->has_time_anchor = true;
      decoder_->anchor_client_ts_ms = header.timestamp_ms;
      decoder_->anchor_host_time = now;
    } else {
      const auto elapsed_ms = std::chrono::duration_cast<std::chrono::milliseconds>(now - decoder_->anchor_host_time).count();
      const std::int64_t expected_ts_ms = static_cast<std::int64_t>(decoder_->anchor_client_ts_ms) + std::max<std::int64_t>(0, elapsed_ms);
      const std::int64_t lateness_ms = expected_ts_ms - static_cast<std::int64_t>(header.timestamp_ms);
      if (lateness_ms < 0) {
        // Advance timeline forward when client clock runs slightly ahead or resumes after DTX pause.
        decoder_->anchor_client_ts_ms = header.timestamp_ms;
        decoder_->anchor_host_time = now;
      } else if (lateness_ms > 2000) {
        // Client restarted capture timestamps; re-anchor cleanly.
        decoder_->anchor_client_ts_ms = header.timestamp_ms;
        decoder_->anchor_host_time = now;
        decoder_->fade_samples_remaining = FADE_IN_SAMPLES;
      } else if (lateness_ms > STALE_FRAME_THRESHOLD_MS) {
        dropped_frames_.fetch_add(1, std::memory_order_relaxed);
        return false;
      }
    }

    std::array<float, FRAME_SAMPLES> pcm {};
    auto apply_fade_and_push = [&](std::size_t count) {
      if (decoder_->fade_samples_remaining > 0) {
        for (std::size_t i = 0; i < count && decoder_->fade_samples_remaining > 0; ++i) {
          const int done = FADE_IN_SAMPLES - decoder_->fade_samples_remaining;
          const float gain = static_cast<float>(done) / static_cast<float>(FADE_IN_SAMPLES);
          pcm[i] *= gain;
          --decoder_->fade_samples_remaining;
        }
      }
      sink_->push_pcm(pcm.data(), count);
      decoded_frames_.fetch_add(1, std::memory_order_relaxed);
    };

    if (decoder_->has_seq) {
      const std::uint16_t delta = static_cast<std::uint16_t>(header.sequence - decoder_->last_seq);
      if (delta == 0 || delta > 32768U) {
        dropped_frames_.fetch_add(1, std::memory_order_relaxed);
        return false;
      }
      if (delta > 1 && delta <= 4) {
        for (std::uint16_t miss = 1; miss < delta; ++miss) {
          const int plc_samples = opus_decode_float(
            decoder_->opus,
            nullptr,
            0,
            pcm.data(),
            static_cast<int>(FRAME_SAMPLES),
            0
          );
          if (plc_samples > 0) {
            apply_fade_and_push(static_cast<std::size_t>(plc_samples));
          }
        }
      } else if (delta > 4) {
        opus_decoder_ctl(decoder_->opus, OPUS_RESET_STATE);
        decoder_->fade_samples_remaining = FADE_IN_SAMPLES;
      }
    }
    decoder_->has_seq = true;
    decoder_->last_seq = header.sequence;

    if (opus_payload.empty() && (header.flags & FLAG_DTX_SILENCE) != 0) {
      if ((header.flags & FLAG_END_OF_UTTERANCE) != 0) {
        decoder_->fade_samples_remaining = FADE_IN_SAMPLES;
      }
      return true;
    }

    const int decoded_samples = opus_decode_float(
      decoder_->opus,
      reinterpret_cast<const unsigned char *>(opus_payload.data()),
      static_cast<opus_int32>(opus_payload.size()),
      pcm.data(),
      static_cast<int>(FRAME_SAMPLES),
      0
    );
    if (decoded_samples <= 0) {
      dropped_frames_.fetch_add(1, std::memory_order_relaxed);
      return false;
    }

    apply_fade_and_push(static_cast<std::size_t>(decoded_samples));
    if ((header.flags & FLAG_END_OF_UTTERANCE) != 0) {
      decoder_->fade_samples_remaining = FADE_IN_SAMPLES;
    }
    return true;
  }

  std::shared_ptr<service> global_service() {
    static const std::shared_ptr<service> instance = std::make_shared<service>(
      make_platform_sink(),
      config::stream.mic_forwarding.load(std::memory_order_acquire)
    );
    return instance;
  }

}  // namespace mic_relay
