/**
 * @file tests/unit/test_mic_relay.cpp
 * @brief Unit and HTTPS/WSS protocol tests for client-to-host microphone forwarding.
 */

// test includes
#include "../certificate_test_utils.h"
#include "../tests_common.h"

// standard includes
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdint>
#include <filesystem>
#include <fstream>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

// lib includes
#include <boost/asio/connect.hpp>
#include <boost/asio/io_context.hpp>
#include <boost/asio/ip/tcp.hpp>
#include <boost/asio/read.hpp>
#include <boost/asio/ssl/context.hpp>
#include <boost/asio/ssl/stream.hpp>
#include <boost/asio/write.hpp>
#include <nlohmann/json.hpp>
#include <opus/opus.h>
#include <Simple-Web-Server/client_https.hpp>

// local includes
#include <src/config.h>
#include <src/mic_relay.h>
#include <src/nvhttp.h>
#include <src/platform/macos/virtual_mic/ring_buffer.h>
#include <src/rtsp.h>
#include <src/utility.h>

namespace fs = std::filesystem;
using namespace std::literals;

namespace {
  /**
   * @brief Deterministic in-memory virtual microphone sink for host unit & WSS tests.
   */
  class fake_virtual_mic_sink final: public mic_relay::virtual_mic_sink {
  public:
    [[nodiscard]] bool is_driver_ready() const override {
      return driver_ready.load(std::memory_order_acquire);
    }

    [[nodiscard]] bool supports_auto_trigger() const override {
      return auto_trigger.load(std::memory_order_acquire);
    }

    bool on_stream_started() override {
      ++stream_started_calls;
      return driver_ready.load(std::memory_order_acquire);
    }

    void on_stream_stopped() override {
      ++stream_stopped_calls;
    }

    void push_pcm(const float *samples, std::size_t sample_count) override {
      std::lock_guard lock {mutex};
      captured_pcm.insert(captured_pcm.end(), samples, samples + sample_count);
      ++push_calls;
      cv.notify_all();
    }

    void reset() override {
      ++reset_calls;
    }

    void set_demand_callback(demand_callback_t callback) override {
      std::lock_guard lock {mutex};
      demand_cb = std::move(callback);
    }

    void emit_demand(bool active) {
      demand_callback_t cb;
      {
        std::lock_guard lock {mutex};
        cb = demand_cb;
      }
      if (cb) {
        cb(active);
      }
    }

    bool wait_for_pcm_samples(std::size_t min_samples, std::chrono::milliseconds timeout = 2000ms) {
      std::unique_lock lock {mutex};
      return cv.wait_for(lock, timeout, [&] {
        return captured_pcm.size() >= min_samples;
      });
    }

    std::atomic<bool> driver_ready {true};
    std::atomic<bool> auto_trigger {true};
    std::atomic<int> stream_started_calls {0};
    std::atomic<int> stream_stopped_calls {0};
    std::atomic<int> push_calls {0};
    std::atomic<int> reset_calls {0};

    std::mutex mutex;
    std::condition_variable cv;
    demand_callback_t demand_cb;
    std::vector<float> captured_pcm;
  };

  std::vector<float> make_sine_frame(double freq_hz, std::uint32_t sample_offset, float amplitude = 0.5f) {
    std::vector<float> out(mic_relay::FRAME_SAMPLES);
    for (std::size_t i = 0; i < out.size(); ++i) {
      const double t = static_cast<double>(sample_offset + i) / static_cast<double>(mic_relay::SAMPLE_RATE_HZ);
      out[i] = amplitude * static_cast<float>(std::sin(2.0 * 3.14159265358979323846 * freq_hz * t));
    }
    return out;
  }

  std::string encode_opus_packet(OpusEncoder *enc, const std::vector<float> &pcm) {
    std::array<unsigned char, 512> encoded {};
    const int n = opus_encode_float(
      enc,
      pcm.data(),
      static_cast<int>(mic_relay::FRAME_SAMPLES),
      encoded.data(),
      static_cast<opus_int32>(encoded.size())
    );
    if (n <= 0) {
      return {};
    }
    return std::string {reinterpret_cast<const char *>(encoded.data()), static_cast<std::size_t>(n)};
  }

  /**
   * @brief Raw mTLS Boost.Asio SSL client for exercising HTTP Upgrade / RFC 6455 WSS directly.
   */
  class test_wss_client {
  public:
    static boost::asio::ssl::context make_client_ssl_ctx(const std::string &cert_path, const std::string &key_path) {
      boost::asio::ssl::context ctx {boost::asio::ssl::context::tls_client};
      ctx.set_verify_mode(boost::asio::ssl::verify_none);
      ctx.use_certificate_chain_file(cert_path);
      ctx.use_private_key_file(key_path, boost::asio::ssl::context::pem);
      return ctx;
    }

    test_wss_client(
      std::uint16_t port,
      const std::string &cert_path,
      const std::string &key_path
    ):
        ssl_ctx_(make_client_ssl_ctx(cert_path, key_path)),
        stream_(ioc_, ssl_ctx_) {
      boost::asio::ip::tcp::resolver resolver {ioc_};
      auto endpoints = resolver.resolve("127.0.0.1", std::to_string(port));
      boost::asio::connect(stream_.lowest_layer(), endpoints);
      stream_.lowest_layer().set_option(boost::asio::ip::tcp::no_delay(true));
      stream_.handshake(boost::asio::ssl::stream_base::client);
    }

    std::string send_upgrade_and_read_response_headers(
      const std::string &path,
      const SimpleWeb::CaseInsensitiveMultimap &extra_headers = {}
    ) {
      std::string req = "GET " + path + " HTTP/1.1\r\nHost: 127.0.0.1\r\n";
      for (const auto &[k, v] : extra_headers) {
        req += k + ": " + v + "\r\n";
      }
      req += "\r\n";
      boost::asio::write(stream_, boost::asio::buffer(req));

      std::string accumulated;
      std::array<char, 4096> buf {};
      while (accumulated.find("\r\n\r\n") == std::string::npos) {
        boost::system::error_code ec;
        const std::size_t n = stream_.read_some(boost::asio::buffer(buf), ec);
        if (n > 0) {
          accumulated.append(buf.data(), n);
        }
        if (ec) {
          break;
        }
      }
      const auto hdr_end = accumulated.find("\r\n\r\n");
      if (hdr_end == std::string::npos) {
        return accumulated;
      }
      const auto leftover = accumulated.substr(hdr_end + 4);
      if (!leftover.empty()) {
        std::vector<mic_relay::ws_message_t> msgs;
        std::uint16_t code = 1000;
        parser_.feed(leftover, msgs, code);
        for (auto &m : msgs) {
          pending_.push_back(std::move(m));
        }
      }
      return accumulated.substr(0, hdr_end + 4);
    }

    std::string read_http_body(const std::string &headers) {
      std::size_t content_len = 0;
      const auto pos = headers.find("Content-Length:");
      if (pos != std::string::npos) {
        content_len = std::stoul(headers.substr(pos + 15));
      }
      std::string body;
      if (content_len > 0) {
        body.resize(content_len);
        boost::asio::read(stream_, boost::asio::buffer(body));
      }
      return body;
    }

    void send_ws_frame(mic_relay::ws_opcode_e opcode, std::string_view payload) {
      const auto wire = mic_relay::encode_ws_frame(opcode, payload, true, 0x12345678U);
      boost::asio::write(stream_, boost::asio::buffer(wire));
    }

    void send_raw(std::string_view raw_bytes) {
      boost::asio::write(stream_, boost::asio::buffer(raw_bytes));
    }

    mic_relay::ws_message_t read_next_ws_message() {
      while (pending_.empty()) {
        std::array<char, 4096> buf {};
        boost::system::error_code ec;
        const std::size_t n = stream_.read_some(boost::asio::buffer(buf), ec);
        if (n > 0) {
          std::vector<mic_relay::ws_message_t> msgs;
          std::uint16_t code = 1000;
          if (!parser_.feed(std::string_view {buf.data(), n}, msgs, code)) {
            return {};
          }
          for (auto &m : msgs) {
            pending_.push_back(std::move(m));
          }
        }
        if (ec) {
          break;
        }
      }
      if (pending_.empty()) {
        return {};
      }
      auto msg = std::move(pending_.front());
      pending_.erase(pending_.begin());
      return msg;
    }

    void close() {
      boost::system::error_code ec;
      stream_.lowest_layer().close(ec);
    }

  private:
    boost::asio::io_context ioc_;
    boost::asio::ssl::context ssl_ctx_;
    boost::asio::ssl::stream<boost::asio::ip::tcp::socket> stream_;
    mic_relay::ws_frame_parser parser_ {false};
    std::vector<mic_relay::ws_message_t> pending_;
  };
}  // namespace

TEST(VirtualMicRingBufferTest, PushPopWraparoundFlushAndUnderrun) {
  platf::macos::virtual_mic_proto::spsc_audio_ring_t<16> ring;

  std::array<float, 10> in1 {1, 2, 3, 4, 5, 6, 7, 8, 9, 10};
  EXPECT_EQ(ring.push(in1.data(), in1.size()), 10U);
  EXPECT_EQ(ring.stats().buffered_frames, 10U);

  std::array<float, 6> out1 {};
  EXPECT_EQ(ring.pop(out1.data(), out1.size()), 6U);
  EXPECT_FLOAT_EQ(out1[0], 1.0f);
  EXPECT_FLOAT_EQ(out1[5], 6.0f);

  // Wraparound push of 12 frames (4 + 12 = 16 capacity).
  std::array<float, 14> in2 {};
  for (std::size_t i = 0; i < in2.size(); ++i) {
    in2[i] = static_cast<float>(100 + i);
  }
  EXPECT_EQ(ring.push(in2.data(), in2.size()), 12U);
  EXPECT_EQ(ring.stats().overrun_count, 2U);

  // Flush discards previously pushed frames; consumer's next cycle observes the flush
  // and releases capacity before subsequent writes proceed.
  ring.flush();
  EXPECT_EQ(ring.stats().buffered_frames, 0U);
  std::array<float, 1> flush_cycle {};
  EXPECT_EQ(ring.pop(flush_cycle.data(), flush_cycle.size()), 0U);
  EXPECT_FLOAT_EQ(flush_cycle[0], 0.0f);

  std::array<float, 3> in3 {42.0f, 43.0f, 44.0f};
  EXPECT_EQ(ring.push(in3.data(), in3.size()), 3U);

  std::array<float, 5> out2 {};
  EXPECT_EQ(ring.pop(out2.data(), out2.size()), 3U);
  EXPECT_FLOAT_EQ(out2[0], 42.0f);
  EXPECT_FLOAT_EQ(out2[2], 44.0f);
  EXPECT_FLOAT_EQ(out2[3], 0.0f);
  EXPECT_FLOAT_EQ(out2[4], 0.0f);
  EXPECT_EQ(ring.stats().underrun_count, 2U);
}

TEST(VirtualMicRingBufferTest, FlushPreservesUnpoppedConsumerCapacity) {
  platf::macos::virtual_mic_proto::spsc_audio_ring_t<16> ring;

  std::array<float, 12> batch1 {};
  batch1.fill(1.0f);
  EXPECT_EQ(ring.push(batch1.data(), batch1.size()), 12U);

  // Flush advances only flush_target_pos_; read_pos_ remains 0 until consumer pop() observes it.
  // Pushing 6 more frames must therefore accept only the 4 genuinely free slots (12..15)
  // rather than wrapping over slots 0..11 while pop() may still be active.
  ring.flush();
  std::array<float, 6> batch2 {10.0f, 11.0f, 12.0f, 13.0f, 14.0f, 15.0f};
  EXPECT_EQ(ring.push(batch2.data(), batch2.size()), 4U);
  EXPECT_EQ(ring.stats().overrun_count, 2U);

  std::array<float, 2> out {};
  EXPECT_EQ(ring.pop(out.data(), out.size()), 2U);
  EXPECT_FLOAT_EQ(out[0], 10.0f);
  EXPECT_FLOAT_EQ(out[1], 11.0f);

  std::array<float, 6> batch3 {20.0f, 21.0f, 22.0f, 23.0f, 24.0f, 25.0f};
  EXPECT_EQ(ring.push(batch3.data(), batch3.size()), 6U);
}

TEST(MicRelayProtocolTest, WebSocketAcceptAndHeaderValidation) {
  // RFC 6455 Section 4.2.2 test vector.
  EXPECT_EQ(mic_relay::compute_websocket_accept("dGhlIHNhbXBsZSBub25jZQ=="), "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=");

  std::string accept;
  SimpleWeb::CaseInsensitiveMultimap valid_headers {
    {"Upgrade", "websocket"},
    {"Connection", "keep-alive, Upgrade"},
    {"Sec-WebSocket-Version", "13"},
    {"Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ=="},
  };
  EXPECT_TRUE(mic_relay::validate_websocket_upgrade_headers(valid_headers, accept));
  EXPECT_EQ(accept, "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=");

  SimpleWeb::CaseInsensitiveMultimap bad_version = valid_headers;
  bad_version.erase("Sec-WebSocket-Version");
  bad_version.emplace("Sec-WebSocket-Version", "12");
  EXPECT_FALSE(mic_relay::validate_websocket_upgrade_headers(bad_version, accept));

  SimpleWeb::CaseInsensitiveMultimap bad_key = valid_headers;
  bad_key.erase("Sec-WebSocket-Key");
  bad_key.emplace("Sec-WebSocket-Key", "not-a-valid-key");
  EXPECT_FALSE(mic_relay::validate_websocket_upgrade_headers(bad_key, accept));
}

TEST(MicRelayProtocolTest, WebSocketFrameParserAndAudioHeaderRoundtrip) {
  mic_relay::ws_frame_parser server_parser {true};
  std::vector<mic_relay::ws_message_t> msgs;
  std::uint16_t close_code = 1000;

  // Unmasked client frame is rejected with 1002.
  const auto unmasked = mic_relay::encode_ws_frame(mic_relay::ws_opcode_e::text, "hello", false);
  EXPECT_FALSE(server_parser.feed(unmasked, msgs, close_code));
  EXPECT_EQ(close_code, 1002);

  server_parser.reset();
  msgs.clear();

  // Masked binary frame spanning 16-bit extended length (>125 bytes) fed in two chunks.
  mic_relay::audio_frame_header_t hdr {
    .version = mic_relay::PROTOCOL_VERSION,
    .flags = mic_relay::FLAG_VAD_SPEECH,
    .sequence = 513,
    .timestamp_ms = 987654
  };
  std::string fake_opus(200, '\x5A');
  const auto audio_payload = mic_relay::build_audio_frame(hdr, fake_opus);
  const auto masked = mic_relay::encode_ws_frame(mic_relay::ws_opcode_e::binary, audio_payload, true, 0xA1B2C3D4U);

  EXPECT_TRUE(server_parser.feed(std::string_view {masked}.substr(0, 10), msgs, close_code));
  EXPECT_TRUE(msgs.empty());
  EXPECT_TRUE(server_parser.feed(std::string_view {masked}.substr(10), msgs, close_code));
  ASSERT_EQ(msgs.size(), 1U);
  EXPECT_EQ(msgs[0].opcode, mic_relay::ws_opcode_e::binary);

  mic_relay::audio_frame_header_t parsed_hdr {};
  std::string_view parsed_opus;
  EXPECT_TRUE(mic_relay::parse_audio_frame(msgs[0].payload, parsed_hdr, parsed_opus));
  EXPECT_EQ(parsed_hdr.version, mic_relay::PROTOCOL_VERSION);
  EXPECT_EQ(parsed_hdr.flags, mic_relay::FLAG_VAD_SPEECH);
  EXPECT_EQ(parsed_hdr.sequence, 513);
  EXPECT_EQ(parsed_hdr.timestamp_ms, 987654U);
  EXPECT_EQ(parsed_opus, fake_opus);
}

TEST(MicRelayServiceTest, OpusDecodeFadeInStaleDropPlcAndDemandDebounce) {
  auto sink = std::make_shared<fake_virtual_mic_sink>();
  auto svc = std::make_shared<mic_relay::service>(sink, true, 300ms);
  svc->on_stream_started();
  EXPECT_EQ(sink->stream_started_calls.load(), 1);

  int err = OPUS_OK;
  OpusEncoder *enc = opus_encoder_create(mic_relay::SAMPLE_RATE_HZ, mic_relay::CHANNELS, OPUS_APPLICATION_VOIP, &err);
  ASSERT_EQ(err, OPUS_OK);
  ASSERT_NE(enc, nullptr);
  auto cleanup_enc = util::fail_guard([&] {
    opus_encoder_destroy(enc);
  });
  opus_encoder_ctl(enc, OPUS_SET_BITRATE(32000));

  const auto base_time = mic_relay::service::clock_t::now();

  // Frame 0 + Frame 1 -> decoded PCM starts with 5ms fade-in (sample 0 == 0.0f) and non-zero sine energy.
  for (std::uint16_t seq = 0; seq < 2; ++seq) {
    const auto pcm = make_sine_frame(440.0, seq * mic_relay::FRAME_SAMPLES, 0.6f);
    const auto opus_pkt = encode_opus_packet(enc, pcm);
    ASSERT_FALSE(opus_pkt.empty());
    const auto frame = mic_relay::build_audio_frame(
      {mic_relay::PROTOCOL_VERSION, mic_relay::FLAG_VAD_SPEECH, seq, static_cast<std::uint32_t>(seq * 20)},
      opus_pkt
    );
    EXPECT_TRUE(svc->process_binary_audio_frame(frame, base_time + std::chrono::milliseconds(seq * 20)));
  }

  ASSERT_EQ(sink->captured_pcm.size(), 2 * mic_relay::FRAME_SAMPLES);
  EXPECT_FLOAT_EQ(sink->captured_pcm[0], 0.0f);
  float peak = 0.0f;
  for (std::size_t i = mic_relay::FADE_IN_SAMPLES; i < sink->captured_pcm.size(); ++i) {
    peak = std::max(peak, std::abs(sink->captured_pcm[i]));
  }
  EXPECT_GT(peak, 0.1f);

  // Duplicate sequence is dropped.
  {
    const auto pcm = make_sine_frame(440.0, 2000, 0.5f);
    const auto frame = mic_relay::build_audio_frame({mic_relay::PROTOCOL_VERSION, mic_relay::FLAG_VAD_SPEECH, 1, 20}, encode_opus_packet(enc, pcm));
    EXPECT_FALSE(svc->process_binary_audio_frame(frame, base_time + 20ms));
    EXPECT_EQ(svc->dropped_frames(), 1U);
  }

  // Missing frame 2 -> seq 3 triggers 1 PLC frame + 1 decoded frame.
  {
    const auto pcm = make_sine_frame(440.0, 3 * mic_relay::FRAME_SAMPLES, 0.5f);
    const auto frame = mic_relay::build_audio_frame({mic_relay::PROTOCOL_VERSION, mic_relay::FLAG_VAD_SPEECH, 3, 60}, encode_opus_packet(enc, pcm));
    EXPECT_TRUE(svc->process_binary_audio_frame(frame, base_time + 60ms));
    EXPECT_EQ(sink->captured_pcm.size(), 4 * mic_relay::FRAME_SAMPLES);
  }

  // Stale frame (>200 ms behind timeline) is dropped.
  {
    const auto pcm = make_sine_frame(440.0, 4 * mic_relay::FRAME_SAMPLES, 0.5f);
    const auto frame = mic_relay::build_audio_frame({mic_relay::PROTOCOL_VERSION, mic_relay::FLAG_VAD_SPEECH, 4, 80}, encode_opus_packet(enc, pcm));
    EXPECT_FALSE(svc->process_binary_audio_frame(frame, base_time + 400ms));
    EXPECT_EQ(svc->dropped_frames(), 2U);
  }

  // Demand debounce: true -> false -> true within 300 ms keeps demand active; final false expires after debounce.
  sink->emit_demand(true);
  EXPECT_TRUE(svc->is_demand_active());
  sink->emit_demand(false);
  std::this_thread::sleep_for(20ms);
  EXPECT_TRUE(svc->is_demand_active());
  sink->emit_demand(true);
  std::this_thread::sleep_for(350ms);
  EXPECT_TRUE(svc->is_demand_active());
  sink->emit_demand(false);
  for (int i = 0; i < 150 && svc->is_demand_active(); ++i) {
    std::this_thread::sleep_for(10ms);
  }
  EXPECT_FALSE(svc->is_demand_active());

  svc->on_stream_stopped();
  EXPECT_EQ(sink->stream_stopped_calls.load(), 1);
}

TEST(MicRelayConfigTest, AppliesMicForwardingSettingAndUpdatesGlobalService) {
  const bool original_enabled = config::stream.mic_forwarding.load();
  const auto temp_apps = fs::path {SUNSHINE_TEST_BIN_DIR} / "mic_relay_test_apps.json";
  auto cleanup = util::fail_guard([&] {
    config::stream.mic_forwarding.store(original_enabled);
    mic_relay::global_service()->set_enabled(original_enabled);
    std::error_code ec;
    fs::remove(temp_apps, ec);
  });
  {
    std::ofstream out(temp_apps);
    ASSERT_TRUE(out.good());
    out << R"({"apps":[]})";
  }

  config::stream.mic_forwarding.store(true);
  config::apply_config_for_test("file_apps = " + temp_apps.string() + "\nmic_forwarding = disabled\n");
  EXPECT_FALSE(config::stream.mic_forwarding.load());
  EXPECT_FALSE(mic_relay::global_service()->is_enabled());

  config::apply_config_for_test("file_apps = " + temp_apps.string() + "\nmic_forwarding = enabled\n");
  EXPECT_TRUE(config::stream.mic_forwarding.load());
  EXPECT_TRUE(mic_relay::global_service()->is_enabled());
}

/**
 * @brief Isolate HTTPS/WSS mic relay integration tests from persisted client state.
 */
class MicRelayHttpsTest: public BaseTest {
protected:
  void SetUp() override {
    BaseTest::SetUp();
    original_state_file = config::nvhttp.file_state;
    original_fresh_state = config::sunshine.flags[config::flag::FRESH_STATE];
    original_mic_forwarding = config::stream.mic_forwarding;
    state_file = fs::path {SUNSHINE_TEST_BIN_DIR} / "mic_relay_https_state.json";

    config::nvhttp.file_state = state_file.string();
    config::sunshine.flags[config::flag::FRESH_STATE] = false;
    config::stream.mic_forwarding = true;
    nvhttp::test_support::reset_client_state();

    std::error_code ec;
    fs::remove(state_file, ec);
  }

  void TearDown() override {
    nvhttp::test_support::reset_client_state();
    std::error_code ec;
    fs::remove(state_file, ec);

    config::nvhttp.file_state = original_state_file;
    config::sunshine.flags[config::flag::FRESH_STATE] = original_fresh_state;
    config::stream.mic_forwarding = original_mic_forwarding;
    BaseTest::TearDown();
  }

private:
  fs::path state_file;
  std::string original_state_file;
  bool original_fresh_state {false};
  bool original_mic_forwarding {true};
};

TEST_F(MicRelayHttpsTest, EnforcesAuthOrderAndStreamsOpusOverWssUpgrade) {
  const auto server_creds = crypto::gen_creds("SideLantern Mic Host", 2048);
  const auto paired_creds = test_utils::certificates::generate_ca_credentials("Paired Mic Client");
  const auto unknown_creds = test_utils::certificates::generate_ca_credentials("Unknown Mic Client");

  const auto paired_id = nvhttp::test_support::add_client("paired-mic", paired_creds.x509, true);
  ASSERT_FALSE(paired_id.empty());

  const auto dir = fs::path {SUNSHINE_TEST_BIN_DIR} / "mic_relay_https_certs";
  ASSERT_TRUE(fs::create_directories(dir) || fs::is_directory(dir));
  auto cleanup_dir = util::fail_guard([&] {
    std::error_code ec;
    fs::remove_all(dir, ec);
  });
  std::ofstream {dir / "host.cert"} << server_creds.x509;
  std::ofstream {dir / "host.key"} << server_creds.pkey;
  std::ofstream {dir / "paired.cert"} << paired_creds.x509;
  std::ofstream {dir / "paired.key"} << paired_creds.pkey;
  std::ofstream {dir / "unknown.cert"} << unknown_creds.x509;
  std::ofstream {dir / "unknown.key"} << unknown_creds.pkey;

  auto sink = std::make_shared<fake_virtual_mic_sink>();
  auto mic_svc = std::make_shared<mic_relay::service>(sink, true, 30ms);

  std::shared_ptr<SimpleWeb::ScopeRunner> scope;
  auto server = nvhttp::test_support::make_https_server(
    (dir / "host.cert").string(),
    (dir / "host.key").string(),
    scope,
    true,
    {},
    {},
    mic_svc
  );
  server->io_service = std::make_shared<boost::asio::io_context>();
  server->config.address = "127.0.0.1";
  server->config.port = 0;
  unsigned short port = 0;
  server->start([&](const unsigned short assigned) {
    port = assigned;
  });
  ASSERT_EQ(server->io_service->poll_one(), 1);
  ASSERT_NE(port, 0);
  std::jthread worker {[&] {
    server->io_service->run();
  }};
  auto stop_server = util::fail_guard([&] {
    mic_svc->close_active_session();
    server->stop();
  });

  const SimpleWeb::CaseInsensitiveMultimap ws_headers {
    {"Upgrade", "websocket"},
    {"Connection", "Upgrade"},
    {"Sec-WebSocket-Version", "13"},
    {"Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ=="},
  };

  // 1. /sidelantern/v1/stream-modes advertises mic attributes.
  {
    SimpleWeb::Client<SimpleWeb::HTTPS> https_client {
      "127.0.0.1:" + std::to_string(port),
      false,
      (dir / "paired.cert").string(),
      (dir / "paired.key").string()
    };
    const auto resp = https_client.request("GET", "/sidelantern/v1/stream-modes");
    ASSERT_EQ(resp->status_code, "200 OK");
    const std::string body {std::istreambuf_iterator<char>(resp->content), {}};
    EXPECT_NE(body.find(R"(mic_version="1")"), std::string::npos) << body;
    EXPECT_NE(body.find(R"(mic_enabled="1")"), std::string::npos) << body;
    EXPECT_NE(body.find(R"(mic_driver_ready="1")"), std::string::npos) << body;
    EXPECT_NE(body.find(R"(mic_auto_trigger="1")"), std::string::npos) << body;
  }

  // 2. Unknown client gets 401 on upgrade.
  {
    test_wss_client client {port, (dir / "unknown.cert").string(), (dir / "unknown.key").string()};
    const auto hdr = client.send_upgrade_and_read_response_headers("/sidelantern/v1/mic", ws_headers);
    EXPECT_NE(hdr.find("401 Unauthorized"), std::string::npos) << hdr;
    client.close();
  }

  // 3. Disabled mic forwarding gets 403 even before active session check.
  mic_svc->set_enabled(false);
  {
    test_wss_client client {port, (dir / "paired.cert").string(), (dir / "paired.key").string()};
    const auto hdr = client.send_upgrade_and_read_response_headers("/sidelantern/v1/mic", ws_headers);
    EXPECT_NE(hdr.find("403 Forbidden"), std::string::npos) << hdr;
    client.close();
  }
  mic_svc->set_enabled(true);

  // 4. Paired client without active stream gets 409.
  {
    test_wss_client client {port, (dir / "paired.cert").string(), (dir / "paired.key").string()};
    const auto hdr = client.send_upgrade_and_read_response_headers("/sidelantern/v1/mic", ws_headers);
    EXPECT_NE(hdr.find("409 Conflict"), std::string::npos) << hdr;
    client.close();
  }

  // 5. Activate RTSP session, verify bad upgrade path (404) & bad WS headers (400), then full WSS Opus roundtrip.
  const auto session = rtsp_stream::test_support::insert_session(paired_id, "paired-mic", true);
  auto remove_session = util::fail_guard([&] {
    rtsp_stream::test_support::remove_session(session);
  });
  mic_svc->on_stream_started();

  {
    test_wss_client client {port, (dir / "paired.cert").string(), (dir / "paired.key").string()};
    const auto hdr = client.send_upgrade_and_read_response_headers("/sidelantern/v1/other", ws_headers);
    EXPECT_NE(hdr.find("404 Not Found"), std::string::npos) << hdr;
    client.close();
  }
  {
    test_wss_client client {port, (dir / "paired.cert").string(), (dir / "paired.key").string()};
    const auto hdr = client.send_upgrade_and_read_response_headers(
      "/sidelantern/v1/mic",
      {{"Upgrade", "websocket"}, {"Connection", "Upgrade"}}
    );
    EXPECT_NE(hdr.find("400 Bad Request"), std::string::npos) << hdr;
    client.close();
  }

  // 6. Full WSS connection: hello -> mic_demand(true) -> Opus audio frames -> decoded PCM -> mic_demand(false).
  test_wss_client wss {port, (dir / "paired.cert").string(), (dir / "paired.key").string()};
  const auto hdr = wss.send_upgrade_and_read_response_headers("/sidelantern/v1/mic", ws_headers);
  ASSERT_NE(hdr.find("101 Switching Protocols"), std::string::npos) << hdr;
  ASSERT_NE(hdr.find("s3pPLMBiTxaQ9kYGzzhZRbK+xOo="), std::string::npos) << hdr;

  const auto hello_msg = wss.read_next_ws_message();
  ASSERT_EQ(hello_msg.opcode, mic_relay::ws_opcode_e::text);
  const auto hello_json = nlohmann::json::parse(hello_msg.payload);
  EXPECT_EQ(hello_json.at("type"), "hello");
  EXPECT_EQ(hello_json.at("driver_ready"), true);
  EXPECT_EQ(hello_json.at("auto_trigger"), true);

  const auto status_msg = wss.read_next_ws_message();
  ASSERT_EQ(status_msg.opcode, mic_relay::ws_opcode_e::text);
  EXPECT_EQ(nlohmann::json::parse(status_msg.payload).at("type"), "status");

  // Trigger host app demand -> client receives mic_demand(active:true).
  sink->emit_demand(true);
  const auto demand_on = wss.read_next_ws_message();
  ASSERT_EQ(demand_on.opcode, mic_relay::ws_opcode_e::text);
  const auto demand_on_json = nlohmann::json::parse(demand_on.payload);
  EXPECT_EQ(demand_on_json.at("type"), "mic_demand");
  EXPECT_EQ(demand_on_json.at("active"), true);

  // Encode 3 Opus frames and send over WSS binary frames.
  int err = OPUS_OK;
  OpusEncoder *enc = opus_encoder_create(mic_relay::SAMPLE_RATE_HZ, mic_relay::CHANNELS, OPUS_APPLICATION_VOIP, &err);
  ASSERT_EQ(err, OPUS_OK);
  auto cleanup_enc = util::fail_guard([&] {
    opus_encoder_destroy(enc);
  });
  for (std::uint16_t seq = 0; seq < 3; ++seq) {
    const auto pcm = make_sine_frame(660.0, seq * mic_relay::FRAME_SAMPLES, 0.5f);
    const auto frame = mic_relay::build_audio_frame(
      {mic_relay::PROTOCOL_VERSION, mic_relay::FLAG_VAD_SPEECH, seq, static_cast<std::uint32_t>(seq * 20)},
      encode_opus_packet(enc, pcm)
    );
    wss.send_ws_frame(mic_relay::ws_opcode_e::binary, frame);
  }

  ASSERT_TRUE(sink->wait_for_pcm_samples(3 * mic_relay::FRAME_SAMPLES));
  EXPECT_EQ(mic_svc->decoded_frames(), 3U);

  // Host app stops -> after 30 ms debounce client receives mic_demand(active:false).
  sink->emit_demand(false);
  const auto demand_off = wss.read_next_ws_message();
  ASSERT_EQ(demand_off.opcode, mic_relay::ws_opcode_e::text);
  const auto demand_off_json = nlohmann::json::parse(demand_off.payload);
  EXPECT_EQ(demand_off_json.at("type"), "mic_demand");
  EXPECT_EQ(demand_off_json.at("active"), false);

  mic_svc->on_stream_stopped();
  wss.close();
}

TEST_F(MicRelayHttpsTest, RejectsNonGetAndIsolatesReplacedAndFloodedSessions) {
  const auto server_creds = crypto::gen_creds("SideLantern Hardening Host", 2048);
  const auto paired_creds = test_utils::certificates::generate_ca_credentials("Paired Hardening Client");
  const auto paired_id = nvhttp::test_support::add_client("paired-hardening", paired_creds.x509, true);
  ASSERT_FALSE(paired_id.empty());

  const auto dir = fs::path {SUNSHINE_TEST_BIN_DIR} / "mic_relay_hardening_certs";
  ASSERT_TRUE(fs::create_directories(dir) || fs::is_directory(dir));
  auto cleanup_dir = util::fail_guard([&] {
    std::error_code ec;
    fs::remove_all(dir, ec);
  });
  std::ofstream {dir / "host.cert"} << server_creds.x509;
  std::ofstream {dir / "host.key"} << server_creds.pkey;
  std::ofstream {dir / "paired.cert"} << paired_creds.x509;
  std::ofstream {dir / "paired.key"} << paired_creds.pkey;

  auto sink = std::make_shared<fake_virtual_mic_sink>();
  auto mic_svc = std::make_shared<mic_relay::service>(sink, true, 30ms);

  std::shared_ptr<SimpleWeb::ScopeRunner> scope;
  auto server = nvhttp::test_support::make_https_server(
    (dir / "host.cert").string(),
    (dir / "host.key").string(),
    scope,
    true,
    {},
    {},
    mic_svc
  );
  server->io_service = std::make_shared<boost::asio::io_context>();
  server->config.address = "127.0.0.1";
  server->config.port = 0;
  unsigned short port = 0;
  server->start([&](const unsigned short assigned) {
    port = assigned;
  });
  ASSERT_EQ(server->io_service->poll_one(), 1);
  ASSERT_NE(port, 0);
  std::jthread worker {[&] {
    server->io_service->run();
  }};
  auto stop_server = util::fail_guard([&] {
    mic_svc->close_active_session();
    server->stop();
  });

  const auto session = rtsp_stream::test_support::insert_session(paired_id, "paired-hardening", true);
  auto remove_session = util::fail_guard([&] {
    rtsp_stream::test_support::remove_session(session);
  });
  mic_svc->on_stream_started();

  const SimpleWeb::CaseInsensitiveMultimap ws_headers {
    {"Upgrade", "websocket"},
    {"Connection", "Upgrade"},
    {"Sec-WebSocket-Version", "13"},
    {"Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ=="},
  };

  // 1. Non-GET WebSocket upgrade receives 405 Method Not Allowed.
  {
    boost::asio::io_context ioc;
    boost::asio::ssl::context ssl_ctx {boost::asio::ssl::context::tls_client};
    ssl_ctx.set_verify_mode(boost::asio::ssl::verify_none);
    ssl_ctx.use_certificate_chain_file((dir / "paired.cert").string());
    ssl_ctx.use_private_key_file((dir / "paired.key").string(), boost::asio::ssl::context::pem);
    boost::asio::ssl::stream<boost::asio::ip::tcp::socket> raw {ioc, ssl_ctx};
    boost::asio::ip::tcp::resolver resolver {ioc};
    boost::asio::connect(raw.lowest_layer(), resolver.resolve("127.0.0.1", std::to_string(port)));
    raw.handshake(boost::asio::ssl::stream_base::client);
    const std::string post_req =
      "POST /sidelantern/v1/mic HTTP/1.1\r\n"
      "Host: 127.0.0.1\r\n"
      "Upgrade: websocket\r\n"
      "Connection: Upgrade\r\n"
      "Sec-WebSocket-Version: 13\r\n"
      "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n";
    boost::asio::write(raw, boost::asio::buffer(post_req));
    std::array<char, 1024> buf {};
    boost::system::error_code ec;
    const std::size_t n = raw.read_some(boost::asio::buffer(buf), ec);
    const std::string resp_hdr {buf.data(), n};
    EXPECT_NE(resp_hdr.find("405 Method Not Allowed"), std::string::npos) << resp_hdr;
  }

  // 2. Replaced session A cannot inject Opus frames into replaced service after session B takes over.
  test_wss_client wss_a {port, (dir / "paired.cert").string(), (dir / "paired.key").string()};
  const auto hdr_a = wss_a.send_upgrade_and_read_response_headers("/sidelantern/v1/mic", ws_headers);
  ASSERT_NE(hdr_a.find("101 Switching Protocols"), std::string::npos);
  EXPECT_EQ(nlohmann::json::parse(wss_a.read_next_ws_message().payload).at("type"), "hello");
  EXPECT_EQ(nlohmann::json::parse(wss_a.read_next_ws_message().payload).at("type"), "status");

  test_wss_client wss_b {port, (dir / "paired.cert").string(), (dir / "paired.key").string()};
  const auto hdr_b = wss_b.send_upgrade_and_read_response_headers("/sidelantern/v1/mic", ws_headers);
  ASSERT_NE(hdr_b.find("101 Switching Protocols"), std::string::npos);
  EXPECT_EQ(nlohmann::json::parse(wss_b.read_next_ws_message().payload).at("type"), "hello");
  EXPECT_EQ(nlohmann::json::parse(wss_b.read_next_ws_message().payload).at("type"), "status");

  int err = OPUS_OK;
  OpusEncoder *enc = opus_encoder_create(mic_relay::SAMPLE_RATE_HZ, mic_relay::CHANNELS, OPUS_APPLICATION_VOIP, &err);
  ASSERT_EQ(err, OPUS_OK);
  auto cleanup_enc = util::fail_guard([&] {
    opus_encoder_destroy(enc);
  });
  const auto pcm = make_sine_frame(500.0, 0, 0.5f);
  const auto stale_frame = mic_relay::build_audio_frame(
    {mic_relay::PROTOCOL_VERSION, mic_relay::FLAG_VAD_SPEECH, 0, 0},
    encode_opus_packet(enc, pcm)
  );
  wss_a.send_ws_frame(mic_relay::ws_opcode_e::binary, stale_frame);
  const auto a_close = wss_a.read_next_ws_message();
  EXPECT_EQ(a_close.opcode, mic_relay::ws_opcode_e::close);
  EXPECT_EQ(mic_svc->decoded_frames(), 0U);
  wss_a.close();

  // 3. Bursting > MAX_WS_WRITE_QUEUE pings triggers bounded write-queue cap teardown without unbounded queuing.
  ASSERT_TRUE(mic_svc->has_active_ws_session());
  std::string ping_burst;
  const std::string one_ping = mic_relay::encode_ws_frame(mic_relay::ws_opcode_e::ping, "x", true, 0x11223344U);
  for (std::size_t i = 0; i < mic_relay::MAX_WS_WRITE_QUEUE + 16; ++i) {
    ping_burst.append(one_ping);
  }
  wss_b.send_raw(ping_burst);
  for (int i = 0; i < 60 && mic_svc->has_active_ws_session(); ++i) {
    std::this_thread::sleep_for(20ms);
  }
  EXPECT_FALSE(mic_svc->has_active_ws_session());
  wss_b.close();
}
