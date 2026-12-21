/**
 * @file player/src/mic_forwarder.cpp
 * @brief Client-side mTLS WSS microphone forwarding, Opus encoding, and state machine implementation.
 */

#include "mic_forwarder.h"

#include <algorithm>
#include <array>
#include <cctype>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <nlohmann/json.hpp>
#include <openssl/bio.h>
#include <openssl/crypto.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/rand.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>
#include <opus/opus.h>
#include <SDL3/SDL.h>

#ifdef _WIN32
  #ifndef WIN32_LEAN_AND_MEAN
    #define WIN32_LEAN_AND_MEAN
  #endif
  #ifndef NOMINMAX
    #define NOMINMAX
  #endif
  #include <winsock2.h>
  #include <ws2tcpip.h>
#else
  #include <errno.h>
  #include <fcntl.h>
  #include <netdb.h>
  #include <netinet/in.h>
  #include <netinet/tcp.h>
  #include <poll.h>
  #include <sys/socket.h>
  #include <sys/types.h>
  #include <unistd.h>
#endif

namespace sidelantern::player {

  namespace {

    constexpr std::string_view kWsGuid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
    constexpr int kOpusBitrate = 32000;
    constexpr int kPingIntervalMs = 5000;
    constexpr int kFirstAutoBannerMs = 4000;

#ifdef _WIN32
    using SocketHandle = SOCKET;
    constexpr SocketHandle kInvalidSocket = INVALID_SOCKET;

    void close_socket(SocketHandle fd) {
      if (fd != kInvalidSocket) {
        closesocket(fd);
      }
    }

    bool set_nonblocking(SocketHandle fd, bool nonblocking) {
      u_long mode = nonblocking ? 1 : 0;
      return ioctlsocket(fd, FIONBIO, &mode) == 0;
    }

    bool last_connect_in_progress() {
      const int err = WSAGetLastError();
      return err == WSAEWOULDBLOCK || err == WSAEINPROGRESS;
    }

    int poll_socket(SocketHandle fd, bool want_read, bool want_write, int timeout_ms) {
      WSAPOLLFD pfd {};
      pfd.fd = fd;
      pfd.events = static_cast<SHORT>((want_read ? POLLIN : 0) | (want_write ? POLLOUT : 0));
      return WSAPoll(&pfd, 1, timeout_ms);
    }
#else
    using SocketHandle = int;
    constexpr SocketHandle kInvalidSocket = -1;

    void close_socket(SocketHandle fd) {
      if (fd >= 0) {
        close(fd);
      }
    }

    bool set_nonblocking(SocketHandle fd, bool nonblocking) {
      const int flags = fcntl(fd, F_GETFL, 0);
      if (flags < 0) {
        return false;
      }
      const int next = nonblocking ? (flags | O_NONBLOCK) : (flags & ~O_NONBLOCK);
      return fcntl(fd, F_SETFL, next) == 0;
    }

    bool last_connect_in_progress() {
      return errno == EINPROGRESS || errno == EWOULDBLOCK;
    }

    int poll_socket(SocketHandle fd, bool want_read, bool want_write, int timeout_ms) {
      pollfd pfd {};
      pfd.fd = fd;
      pfd.events = static_cast<short>((want_read ? POLLIN : 0) | (want_write ? POLLOUT : 0));
      return poll(&pfd, 1, timeout_ms);
    }
#endif

    std::string to_lower_ascii(std::string_view s) {
      std::string out;
      out.reserve(s.size());
      for (const char ch : s) {
        out.push_back(static_cast<char>(std::tolower(static_cast<unsigned char>(ch))));
      }
      return out;
    }

    std::string extract_xml_attr(std::string_view tag_text, std::string_view name) {
      const std::string needle_dq = std::string(name) + "=\"";
      size_t pos = tag_text.find(needle_dq);
      char quote = '"';
      if (pos == std::string_view::npos) {
        const std::string needle_sq = std::string(name) + "='";
        pos = tag_text.find(needle_sq);
        quote = '\'';
        if (pos == std::string_view::npos) {
          return {};
        }
        pos += needle_sq.size();
      } else {
        pos += needle_dq.size();
      }
      const size_t end = tag_text.find(quote, pos);
      if (end == std::string_view::npos) {
        return {};
      }
      return std::string(tag_text.substr(pos, end - pos));
    }

    std::vector<uint8_t> x509_to_der(X509 *cert) {
      if (cert == nullptr) {
        return {};
      }
      const int len = i2d_X509(cert, nullptr);
      if (len <= 0) {
        return {};
      }
      std::vector<uint8_t> der(static_cast<size_t>(len));
      unsigned char *p = der.data();
      if (i2d_X509(cert, &p) != len) {
        return {};
      }
      return der;
    }

    struct TlsConnection {
      SSL_CTX *ctx = nullptr;
      SSL *ssl = nullptr;
      SocketHandle fd = kInvalidSocket;
      std::vector<uint8_t> expected_server_der;

      ~TlsConnection() {
        close_conn();
      }

      void close_conn() {
        if (ssl != nullptr) {
          SSL_shutdown(ssl);
          SSL_free(ssl);
          ssl = nullptr;
        }
        if (fd != kInvalidSocket) {
          close_socket(fd);
          fd = kInvalidSocket;
        }
        if (ctx != nullptr) {
          SSL_CTX_free(ctx);
          ctx = nullptr;
        }
      }
    };

    bool init_tls_connection(
      const MicForwarderConfig &cfg,
      const std::atomic<bool> &stop_requested,
      TlsConnection &conn,
      int timeout_ms = 4000
    ) {
      conn.close_conn();
      if (cfg.host_address.empty() || cfg.client_cert_pem.empty() || cfg.client_key_pem.empty() || cfg.server_cert_pem.empty()) {
        std::fprintf(stderr, "[mic] refusing mTLS connection without pinned server certificate and client credentials\n");
        std::fflush(stderr);
        return false;
      }
      conn.ctx = SSL_CTX_new(TLS_client_method());
      if (conn.ctx == nullptr) {
        return false;
      }
      SSL_CTX_set_min_proto_version(conn.ctx, TLS1_2_VERSION);

      // Load paired client cert + private key.
      {
        BIO *cert_bio = BIO_new_mem_buf(cfg.client_cert_pem.data(), static_cast<int>(cfg.client_cert_pem.size()));
        if (cert_bio == nullptr) {
          return false;
        }
        X509 *client_cert = PEM_read_bio_X509(cert_bio, nullptr, nullptr, nullptr);
        if (client_cert == nullptr || SSL_CTX_use_certificate(conn.ctx, client_cert) != 1) {
          if (client_cert != nullptr) {
            X509_free(client_cert);
          }
          BIO_free(cert_bio);
          return false;
        }
        X509_free(client_cert);
        while (X509 *extra = PEM_read_bio_X509(cert_bio, nullptr, nullptr, nullptr)) {
          if (SSL_CTX_add_extra_chain_cert(conn.ctx, extra) != 1) {
            X509_free(extra);
          }
        }
        ERR_clear_error();
        BIO_free(cert_bio);
      }

      {
        BIO *key_bio = BIO_new_mem_buf(cfg.client_key_pem.data(), static_cast<int>(cfg.client_key_pem.size()));
        if (key_bio == nullptr) {
          return false;
        }
        EVP_PKEY *pkey = PEM_read_bio_PrivateKey(key_bio, nullptr, nullptr, nullptr);
        BIO_free(key_bio);
        if (pkey == nullptr || SSL_CTX_use_PrivateKey(conn.ctx, pkey) != 1) {
          if (pkey != nullptr) {
            EVP_PKEY_free(pkey);
          }
          return false;
        }
        EVP_PKEY_free(pkey);
      }

      {
        BIO *srv_bio = BIO_new_mem_buf(cfg.server_cert_pem.data(), static_cast<int>(cfg.server_cert_pem.size()));
        if (srv_bio == nullptr) {
          return false;
        }
        X509 *srv_cert = PEM_read_bio_X509(srv_bio, nullptr, nullptr, nullptr);
        BIO_free(srv_bio);
        conn.expected_server_der = x509_to_der(srv_cert);
        if (srv_cert != nullptr) {
          X509_free(srv_cert);
        }
        if (conn.expected_server_der.empty()) {
          return false;
        }
      }

      // Self-signed paired host cert is pinned manually via exact DER comparison below.
      SSL_CTX_set_verify(conn.ctx, SSL_VERIFY_NONE, nullptr);

      struct addrinfo hints {};
      hints.ai_family = AF_UNSPEC;
      hints.ai_socktype = SOCK_STREAM;
      const std::string port_str = std::to_string(cfg.https_port);
      struct addrinfo *res = nullptr;
      if (getaddrinfo(cfg.host_address.c_str(), port_str.c_str(), &hints, &res) != 0 || res == nullptr) {
        return false;
      }

      for (struct addrinfo *it = res; it != nullptr; it = it->ai_next) {
        SocketHandle fd = socket(it->ai_family, it->ai_socktype, it->ai_protocol);
        if (fd == kInvalidSocket) {
          continue;
        }
        set_nonblocking(fd, true);
        int nodelay = 1;
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, reinterpret_cast<const char *>(&nodelay), sizeof(nodelay));

        const int rc = connect(fd, it->ai_addr, static_cast<int>(it->ai_addrlen));
        if (rc == 0) {
          conn.fd = fd;
          break;
        }
        if (last_connect_in_progress()) {
          const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms);
          bool connected = false;
          while (!stop_requested.load(std::memory_order_acquire)) {
            const auto rem = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - std::chrono::steady_clock::now()).count();
            if (rem <= 0) {
              break;
            }
            const int pr = poll_socket(fd, false, true, static_cast<int>(std::min<long long>(rem, 50)));
            if (pr > 0) {
              int so_err = 0;
              socklen_t len = sizeof(so_err);
              if (getsockopt(fd, SOL_SOCKET, SO_ERROR, reinterpret_cast<char *>(&so_err), &len) == 0 && so_err == 0) {
                connected = true;
              }
              break;
            }
            if (pr < 0) {
              break;
            }
          }
          if (connected) {
            conn.fd = fd;
            break;
          }
        }
        close_socket(fd);
      }
      freeaddrinfo(res);

      if (conn.fd == kInvalidSocket) {
        return false;
      }

      conn.ssl = SSL_new(conn.ctx);
      if (conn.ssl == nullptr) {
        return false;
      }
      SSL_set_fd(conn.ssl, static_cast<int>(conn.fd));
      SSL_set_connect_state(conn.ssl);

      const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms);
      while (!stop_requested.load(std::memory_order_acquire)) {
        const int hs = SSL_connect(conn.ssl);
        if (hs == 1) {
          break;
        }
        const int ssl_err = SSL_get_error(conn.ssl, hs);
        if (ssl_err != SSL_ERROR_WANT_READ && ssl_err != SSL_ERROR_WANT_WRITE) {
          return false;
        }
        const auto rem = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - std::chrono::steady_clock::now()).count();
        if (rem <= 0) {
          return false;
        }
        poll_socket(
          conn.fd,
          ssl_err == SSL_ERROR_WANT_READ,
          ssl_err == SSL_ERROR_WANT_WRITE,
          static_cast<int>(std::min<long long>(rem, 50))
        );
      }

      if (stop_requested.load(std::memory_order_acquire)) {
        return false;
      }

      if (conn.expected_server_der.empty()) {
        return false;
      }
      {
        X509 *peer = SSL_get1_peer_certificate(conn.ssl);
        const auto peer_der = x509_to_der(peer);
        if (peer != nullptr) {
          X509_free(peer);
        }
        if (peer_der != conn.expected_server_der) {
          std::fprintf(stderr, "[mic] pinned server TLS certificate mismatch\n");
          std::fflush(stderr);
          return false;
        }
      }
      return true;
    }

    bool tls_write_all(TlsConnection &conn, std::string_view data, const std::atomic<bool> &stop_requested) {
      size_t sent = 0;
      const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(3);
      while (sent < data.size() && !stop_requested.load(std::memory_order_acquire)) {
        const int n = SSL_write(conn.ssl, data.data() + sent, static_cast<int>(data.size() - sent));
        if (n > 0) {
          sent += static_cast<size_t>(n);
          continue;
        }
        const int err = SSL_get_error(conn.ssl, n);
        if (err != SSL_ERROR_WANT_READ && err != SSL_ERROR_WANT_WRITE) {
          return false;
        }
        const auto rem = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - std::chrono::steady_clock::now()).count();
        if (rem <= 0) {
          return false;
        }
        poll_socket(conn.fd, err == SSL_ERROR_WANT_READ, err == SSL_ERROR_WANT_WRITE, static_cast<int>(std::min<long long>(rem, 50)));
      }
      return sent == data.size();
    }

    bool tls_read_http_response_head(
      TlsConnection &conn,
      const std::atomic<bool> &stop_requested,
      std::string &head_out,
      std::string &leftover_out,
      int timeout_ms = 3000
    ) {
      head_out.clear();
      leftover_out.clear();
      std::string buf;
      std::array<char, 2048> chunk {};
      const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms);
      while (!stop_requested.load(std::memory_order_acquire)) {
        const size_t hdr_end = buf.find("\r\n\r\n");
        if (hdr_end != std::string::npos) {
          head_out = buf.substr(0, hdr_end + 4);
          leftover_out = buf.substr(hdr_end + 4);
          return true;
        }
        const int n = SSL_read(conn.ssl, chunk.data(), static_cast<int>(chunk.size()));
        if (n > 0) {
          buf.append(chunk.data(), static_cast<size_t>(n));
          if (buf.size() > 65536) {
            return false;
          }
          continue;
        }
        const int err = SSL_get_error(conn.ssl, n);
        if (err != SSL_ERROR_WANT_READ && err != SSL_ERROR_WANT_WRITE) {
          return false;
        }
        const auto rem = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - std::chrono::steady_clock::now()).count();
        if (rem <= 0) {
          return false;
        }
        poll_socket(conn.fd, err == SSL_ERROR_WANT_READ, err == SSL_ERROR_WANT_WRITE, static_cast<int>(std::min<long long>(rem, 50)));
      }
      return false;
    }

    std::string parse_http_header_value(std::string_view head, std::string_view header_name) {
      const std::string target_lower = to_lower_ascii(header_name);
      const size_t first_eol = head.find("\r\n");
      if (first_eol == std::string_view::npos) {
        return {};
      }
      size_t pos = first_eol + 2;
      while (pos < head.size()) {
        const size_t eol = head.find("\r\n", pos);
        const size_t line_end = (eol == std::string_view::npos) ? head.size() : eol;
        const std::string_view line = head.substr(pos, line_end - pos);
        if (line.empty()) {
          break;
        }
        const size_t colon = line.find(':');
        if (colon != std::string_view::npos) {
          std::string_view name = line.substr(0, colon);
          while (!name.empty() && (name.back() == ' ' || name.back() == '\t')) {
            name.remove_suffix(1);
          }
          if (to_lower_ascii(name) == target_lower) {
            std::string_view val = line.substr(colon + 1);
            while (!val.empty() && (val.front() == ' ' || val.front() == '\t')) {
              val.remove_prefix(1);
            }
            while (!val.empty() && (val.back() == ' ' || val.back() == '\t')) {
              val.remove_suffix(1);
            }
            return std::string(val);
          }
        }
        if (eol == std::string_view::npos) {
          break;
        }
        pos = eol + 2;
      }
      return {};
    }

    int parse_http_status_code(std::string_view head) {
      const size_t sp = head.find(' ');
      if (sp == std::string_view::npos) {
        return 0;
      }
      int code = 0;
      for (size_t i = sp + 1; i < head.size() && i < sp + 4; ++i) {
        if (!std::isdigit(static_cast<unsigned char>(head[i]))) {
          return 0;
        }
        code = code * 10 + (head[i] - '0');
      }
      return code;
    }

    size_t parse_content_length(std::string_view head) {
      const std::string lower = to_lower_ascii(head);
      const size_t pos = lower.find("content-length:");
      if (pos == std::string::npos) {
        return 0;
      }
      size_t cur = pos + 15;
      while (cur < lower.size() && (lower[cur] == ' ' || lower[cur] == '\t')) {
        ++cur;
      }
      size_t val = 0;
      while (cur < lower.size() && std::isdigit(static_cast<unsigned char>(lower[cur]))) {
        val = val * 10 + static_cast<size_t>(lower[cur] - '0');
        ++cur;
      }
      return val;
    }

    std::string generate_ws_key() {
      std::array<unsigned char, 16> nonce {};
      RAND_bytes(nonce.data(), static_cast<int>(nonce.size()));
      std::array<unsigned char, 32> b64 {};
      const int len = EVP_EncodeBlock(b64.data(), nonce.data(), static_cast<int>(nonce.size()));
      return std::string(reinterpret_cast<const char *>(b64.data()), static_cast<size_t>(std::max(0, len)));
    }

    uint32_t random_mask_key() {
      uint32_t key = 0x13579BDFU;
      RAND_bytes(reinterpret_cast<unsigned char *>(&key), sizeof(key));
      return key;
    }

    bool probe_stream_modes(
      const MicForwarderConfig &cfg,
      const std::atomic<bool> &stop_requested,
      StreamModesMicCaps &caps_out
    ) {
      caps_out = StreamModesMicCaps {};
      TlsConnection conn;
      if (!init_tls_connection(cfg, stop_requested, conn, 3000)) {
        return false;
      }
      const std::string host_hdr = cfg.host_header.empty() ? (cfg.host_address + ":" + std::to_string(cfg.https_port)) : cfg.host_header;
      const std::string req =
        "GET /sidelantern/v1/stream-modes HTTP/1.1\r\n"
        "Host: " +
        host_hdr +
        "\r\nConnection: close\r\n\r\n";
      if (!tls_write_all(conn, req, stop_requested)) {
        return false;
      }

      std::string head;
      std::string body;
      if (!tls_read_http_response_head(conn, stop_requested, head, body, 3000)) {
        return false;
      }
      const int status = parse_http_status_code(head);
      if (status != 200) {
        return status == 404;  // Stock Sunshine without /sidelantern/v1/stream-modes.
      }
      const size_t expected_len = parse_content_length(head);
      std::array<char, 2048> buf {};
      const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
      while (!stop_requested.load(std::memory_order_acquire) && (expected_len == 0 || body.size() < expected_len)) {
        const int n = SSL_read(conn.ssl, buf.data(), static_cast<int>(buf.size()));
        if (n > 0) {
          body.append(buf.data(), static_cast<size_t>(n));
          if (body.size() > 262144) {
            break;
          }
          continue;
        }
        const int err = SSL_get_error(conn.ssl, n);
        if (err == SSL_ERROR_ZERO_RETURN) {
          break;
        }
        if (err != SSL_ERROR_WANT_READ && err != SSL_ERROR_WANT_WRITE) {
          break;
        }
        const auto rem = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - std::chrono::steady_clock::now()).count();
        if (rem <= 0) {
          break;
        }
        poll_socket(conn.fd, err == SSL_ERROR_WANT_READ, err == SSL_ERROR_WANT_WRITE, static_cast<int>(std::min<long long>(rem, 50)));
      }

      caps_out = parse_stream_modes_mic_caps(body);
      return true;
    }

  }  // namespace

  MicForwarderConfig::~MicForwarderConfig() {
    if (!client_key_pem.empty()) {
      OPENSSL_cleanse(client_key_pem.data(), client_key_pem.size());
      client_key_pem.clear();
    }
  }

  MicMode parse_mic_mode(std::string_view text) {
    const std::string lower = to_lower_ascii(text);
    if (lower == "manual" || lower == "ptt") {
      return MicMode::Manual;
    }
    if (lower == "off" || lower == "disabled") {
      return MicMode::Off;
    }
    return MicMode::Auto;
  }

  const char *mic_mode_to_string(MicMode mode) {
    switch (mode) {
      case MicMode::Auto:
        return "auto";
      case MicMode::Manual:
        return "manual";
      case MicMode::Off:
        return "off";
    }
    return "auto";
  }

  StreamModesMicCaps parse_stream_modes_mic_caps(std::string_view xml_body) {
    StreamModesMicCaps caps;
    const size_t root_pos = xml_body.find("<root");
    if (root_pos == std::string_view::npos) {
      return caps;
    }
    const size_t root_end = xml_body.find('>', root_pos);
    if (root_end == std::string_view::npos) {
      return caps;
    }
    const std::string_view root_tag = xml_body.substr(root_pos, root_end - root_pos + 1);
    const std::string ver_str = extract_xml_attr(root_tag, "mic_version");
    if (ver_str.empty()) {
      return caps;
    }
    const int ver = std::atoi(ver_str.c_str());
    if (ver <= 0) {
      return caps;
    }
    caps.supported = true;
    caps.version = ver;
    caps.enabled = extract_xml_attr(root_tag, "mic_enabled") == "1";
    caps.driver_ready = extract_xml_attr(root_tag, "mic_driver_ready") == "1";
    caps.auto_trigger = extract_xml_attr(root_tag, "mic_auto_trigger") == "1";
    return caps;
  }

  std::string build_mic_audio_frame(
    uint8_t flags,
    uint16_t sequence,
    uint32_t timestamp_ms,
    std::string_view opus_payload
  ) {
    std::string out;
    out.reserve(kMicAudioHeaderBytes + opus_payload.size());
    out.push_back(static_cast<char>(((kMicProtocolVersion & 0x0FU) << 4) | (flags & 0x0FU)));
    out.push_back(0);
    out.push_back(static_cast<char>((sequence >> 8) & 0xFFU));
    out.push_back(static_cast<char>(sequence & 0xFFU));
    out.push_back(static_cast<char>((timestamp_ms >> 24) & 0xFFU));
    out.push_back(static_cast<char>((timestamp_ms >> 16) & 0xFFU));
    out.push_back(static_cast<char>((timestamp_ms >> 8) & 0xFFU));
    out.push_back(static_cast<char>(timestamp_ms & 0xFFU));
    if (!opus_payload.empty()) {
      out.append(opus_payload);
    }
    return out;
  }

  std::string encode_client_ws_frame(uint8_t opcode, std::string_view payload, uint32_t mask_key) {
    std::string out;
    out.reserve(2 + 8 + 4 + payload.size());
    out.push_back(static_cast<char>(0x80U | (opcode & 0x0FU)));
    if (payload.size() < 126) {
      out.push_back(static_cast<char>(0x80U | static_cast<uint8_t>(payload.size())));
    } else if (payload.size() <= 0xFFFFU) {
      out.push_back(static_cast<char>(0x80U | 126U));
      out.push_back(static_cast<char>((payload.size() >> 8) & 0xFFU));
      out.push_back(static_cast<char>(payload.size() & 0xFFU));
    } else {
      out.push_back(static_cast<char>(0x80U | 127U));
      const uint64_t len = payload.size();
      for (int shift = 56; shift >= 0; shift -= 8) {
        out.push_back(static_cast<char>((len >> shift) & 0xFFU));
      }
    }
    const std::array<uint8_t, 4> mask_bytes {
      static_cast<uint8_t>((mask_key >> 24) & 0xFFU),
      static_cast<uint8_t>((mask_key >> 16) & 0xFFU),
      static_cast<uint8_t>((mask_key >> 8) & 0xFFU),
      static_cast<uint8_t>(mask_key & 0xFFU)
    };
    out.append(reinterpret_cast<const char *>(mask_bytes.data()), mask_bytes.size());
    for (size_t i = 0; i < payload.size(); ++i) {
      out.push_back(static_cast<char>(static_cast<uint8_t>(payload[i]) ^ mask_bytes[i & 3U]));
    }
    return out;
  }

  std::string compute_client_ws_accept(std::string_view client_key) {
    std::string combined;
    combined.reserve(client_key.size() + kWsGuid.size());
    combined.append(client_key);
    combined.append(kWsGuid);
    std::array<unsigned char, 20> sha1 {};
    unsigned int len = 0;
    if (EVP_Digest(combined.data(), combined.size(), sha1.data(), &len, EVP_sha1(), nullptr) != 1 || len != 20) {
      return {};
    }
    std::array<unsigned char, 32> b64 {};
    const int enc_len = EVP_EncodeBlock(b64.data(), sha1.data(), static_cast<int>(sha1.size()));
    return std::string(reinterpret_cast<const char *>(b64.data()), static_cast<size_t>(std::max(0, enc_len)));
  }

  void ClientWsParser::reset() {
    buffer_.clear();
    fragmented_ = false;
    fragmented_opcode_ = 0x1;
    fragmented_payload_.clear();
  }

  bool ClientWsParser::feed(std::string_view data, std::vector<Message> &out_messages) {
    if (!data.empty()) {
      buffer_.append(data);
    }
    while (buffer_.size() >= 2) {
      const uint8_t b0 = static_cast<uint8_t>(buffer_[0]);
      const uint8_t b1 = static_cast<uint8_t>(buffer_[1]);
      if ((b0 & 0x70U) != 0 || (b1 & 0x80U) != 0) {
        return false;
      }
      const bool fin = (b0 & 0x80U) != 0;
      const uint8_t opcode = static_cast<uint8_t>(b0 & 0x0FU);
      if (opcode != 0x0 && opcode != 0x1 && opcode != 0x2 && opcode != 0x8 && opcode != 0x9 && opcode != 0xA) {
        return false;
      }
      size_t hdr_len = 2;
      uint64_t payload_len = b1 & 0x7FU;
      if (payload_len == 126) {
        if (buffer_.size() < 4) {
          break;
        }
        payload_len = (static_cast<uint64_t>(static_cast<uint8_t>(buffer_[2])) << 8) |
                      static_cast<uint64_t>(static_cast<uint8_t>(buffer_[3]));
        hdr_len = 4;
      } else if (payload_len == 127) {
        if (buffer_.size() < 10) {
          break;
        }
        payload_len = 0;
        for (int i = 0; i < 8; ++i) {
          payload_len = (payload_len << 8) | static_cast<uint8_t>(buffer_[2 + i]);
        }
        hdr_len = 10;
      }
      if (payload_len > 65536) {
        return false;
      }
      if ((opcode == 0x8 || opcode == 0x9 || opcode == 0xA) && (!fin || payload_len > 125)) {
        return false;
      }
      const size_t total = hdr_len + static_cast<size_t>(payload_len);
      if (buffer_.size() < total) {
        break;
      }
      std::string payload = buffer_.substr(hdr_len, static_cast<size_t>(payload_len));
      buffer_.erase(0, total);

      if (opcode == 0x8 || opcode == 0x9 || opcode == 0xA) {
        out_messages.push_back(Message {opcode, std::move(payload)});
        continue;
      }
      if (opcode == 0x0) {
        if (!fragmented_) {
          return false;
        }
        if (fragmented_payload_.size() + payload.size() > 65536) {
          return false;
        }
        fragmented_payload_.append(payload);
        if (fin) {
          out_messages.push_back(Message {fragmented_opcode_, std::move(fragmented_payload_)});
          fragmented_payload_.clear();
          fragmented_ = false;
        }
        continue;
      }
      if (fragmented_) {
        return false;
      }
      if (fin) {
        out_messages.push_back(Message {opcode, std::move(payload)});
      } else {
        fragmented_ = true;
        fragmented_opcode_ = opcode;
        fragmented_payload_ = std::move(payload);
      }
    }
    return true;
  }

  MicStateMachine::MicStateMachine(MicMode initial_mode):
      mode_(initial_mode) {
  }

  void MicStateMachine::set_host_caps(bool supported, bool host_enabled, bool driver_ready, bool auto_trigger) {
    supported_ = supported;
    host_enabled_ = host_enabled;
    driver_ready_ = driver_ready;
    auto_trigger_ = auto_trigger;
  }

  void MicStateMachine::set_ws_connected(bool connected) {
    ws_connected_ = connected;
    if (!connected) {
      host_demanded_ = false;
      hold_active_ = false;
      capture_error_ = false;
    }
  }

  void MicStateMachine::set_mode(MicMode mode) {
    if (mode_ == mode) {
      return;
    }
    mode_ = mode;
    if (mode_ != MicMode::Manual) {
      manual_active_ = false;
    }
    if (mode_ != MicMode::Off) {
      muted_ = false;
    }
  }

  void MicStateMachine::toggle_mute_or_manual() {
    if (mode_ == MicMode::Manual) {
      if (muted_) {
        muted_ = false;
        manual_active_ = true;
      } else {
        manual_active_ = !manual_active_;
      }
      return;
    }
    if (mode_ == MicMode::Off) {
      mode_ = MicMode::Manual;
      muted_ = false;
      manual_active_ = true;
      return;
    }
    muted_ = !muted_;
  }

  void MicStateMachine::set_muted(bool muted) {
    muted_ = muted;
  }

  void MicStateMachine::set_capture_error(bool failed) {
    capture_error_ = failed;
  }

  void MicStateMachine::on_host_demand(bool active, uint32_t hold_hint_ms, clock_t::time_point now) {
    host_demanded_ = active;
    if (active) {
      hold_active_ = false;
      if (mode_ == MicMode::Auto && !muted_ && !first_auto_seen_) {
        first_auto_seen_ = true;
        first_auto_banner_ = true;
        first_auto_banner_until_ = now + std::chrono::milliseconds(kFirstAutoBannerMs);
      }
    } else if (hold_hint_ms > 0) {
      hold_active_ = true;
      hold_until_ = now + std::chrono::milliseconds(hold_hint_ms);
    } else {
      hold_active_ = false;
    }
  }

  bool MicStateMachine::evaluate_capture(clock_t::time_point now) {
    if (hold_active_ && now >= hold_until_) {
      hold_active_ = false;
    }
    if (first_auto_banner_ && now >= first_auto_banner_until_) {
      first_auto_banner_ = false;
    }
    if (!supported_ || !host_enabled_ || !ws_connected_ || muted_) {
      return false;
    }
    switch (mode_) {
      case MicMode::Auto:
        return host_demanded_ || hold_active_;
      case MicMode::Manual:
        return manual_active_;
      case MicMode::Off:
        return false;
    }
    return false;
  }

  MicStatusSnapshot MicStateMachine::snapshot(clock_t::time_point now, float input_level) {
    const bool want_capture = evaluate_capture(now);
    if (!want_capture) {
      capture_error_ = false;
    }
    const bool capturing = want_capture && !capture_error_;
    MicStatusSnapshot snap;
    snap.supported = supported_;
    snap.host_enabled = host_enabled_;
    snap.driver_ready = driver_ready_;
    snap.auto_trigger = auto_trigger_;
    snap.ws_connected = ws_connected_;
    snap.host_demanded = host_demanded_;
    snap.capturing = capturing;
    snap.muted = muted_;
    snap.ducking_active = capturing;
    snap.first_auto_banner = first_auto_banner_ && capturing;
    snap.input_level = capturing ? std::clamp(input_level, 0.0f, 1.0f) : 0.0f;
    snap.mode = mode_;

    if (!supported_) {
      snap.ui_state = MicUiState::Unavailable;
    } else if (!host_enabled_ || mode_ == MicMode::Off) {
      snap.ui_state = MicUiState::Disabled;
    } else if (muted_ && (host_demanded_ || hold_active_ || mode_ == MicMode::Manual)) {
      snap.ui_state = MicUiState::Muted;
    } else if (want_capture && capture_error_) {
      snap.ui_state = MicUiState::Error;
    } else if (capturing) {
      snap.ui_state = mode_ == MicMode::Manual ? MicUiState::ManualActive : MicUiState::DemandedActive;
    } else {
      snap.ui_state = MicUiState::Idle;
    }
    return snap;
  }

  MicForwarder::MicForwarder() = default;

  MicForwarder::~MicForwarder() {
    stop();
  }

  void MicForwarder::start(
    MicForwarderConfig config,
    DuckCallback on_ducking_changed,
    StatusCallback on_status_changed
  ) {
    stop();
    {
      std::lock_guard<std::mutex> lock(mutex_);
      state_machine_ = MicStateMachine(config.initial_mode);
      duck_cb_ = std::move(on_ducking_changed);
      status_cb_ = std::move(on_status_changed);
    }
    stop_requested_.store(false, std::memory_order_release);
    last_duck_.store(false, std::memory_order_release);
    input_level_.store(0.0f, std::memory_order_release);
    worker_ = std::thread(&MicForwarder::worker_loop, this, std::move(config));
  }

  void MicForwarder::stop() {
    stop_requested_.store(true, std::memory_order_release);
    if (worker_.joinable()) {
      worker_.join();
    }
    DuckCallback cb;
    StatusCallback scb;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      state_machine_.set_ws_connected(false);
      cb = duck_cb_;
      scb = status_cb_;
    }
    if (last_duck_.exchange(false, std::memory_order_acq_rel) && cb) {
      cb(false);
    }
    input_level_.store(0.0f, std::memory_order_release);
    if (scb) {
      scb();
    }
  }

  void MicForwarder::set_mode(MicMode mode) {
    StatusCallback scb;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      state_machine_.set_mode(mode);
      scb = status_cb_;
    }
    if (scb) {
      scb();
    }
  }

  void MicForwarder::toggle_mute_or_manual() {
    StatusCallback scb;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      state_machine_.toggle_mute_or_manual();
      scb = status_cb_;
    }
    if (scb) {
      scb();
    }
  }

  MicStatusSnapshot MicForwarder::status() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return const_cast<MicStateMachine &>(state_machine_).snapshot(MicStateMachine::clock_t::now(), input_level_.load(std::memory_order_relaxed));
  }

  void MicForwarder::worker_loop(MicForwarderConfig config) {
    if (config.host_address.empty() || config.client_cert_pem.empty() || config.client_key_pem.empty() || config.server_cert_pem.empty()) {
      std::fprintf(stderr, "[mic] cannot start MicForwarder without pinned server certificate and client credentials\n");
      std::fflush(stderr);
      return;
    }

    auto notify_status = [&]() {
      StatusCallback scb;
      {
        std::lock_guard<std::mutex> lock(mutex_);
        scb = status_cb_;
      }
      if (scb) {
        scb();
      }
    };

    auto notify_duck = [&](bool duck) {
      if (last_duck_.exchange(duck, std::memory_order_acq_rel) == duck) {
        return;
      }
      DuckCallback cb;
      {
        std::lock_guard<std::mutex> lock(mutex_);
        cb = duck_cb_;
      }
      if (cb) {
        cb(duck);
      }
    };

    StreamModesMicCaps caps {};
    bool probed = false;
    for (int attempt = 0; attempt < 5 && !stop_requested_.load(std::memory_order_acquire); ++attempt) {
      if (probe_stream_modes(config, stop_requested_, caps)) {
        probed = true;
        break;
      }
      if (attempt < 4) {
        for (int i = 0; i < 10 && !stop_requested_.load(std::memory_order_acquire); ++i) {
          SDL_Delay(100);
        }
      }
    }
    if (!probed) {
      return;
    }
    {
      std::lock_guard<std::mutex> lock(mutex_);
      state_machine_.set_host_caps(caps.supported, caps.enabled, caps.driver_ready, caps.auto_trigger);
    }
    notify_status();
    if (!caps.supported) {
      return;
    }

    int opus_err = OPUS_OK;
    OpusEncoder *encoder = opus_encoder_create(kMicSampleRate, kMicChannels, OPUS_APPLICATION_VOIP, &opus_err);
    if (encoder == nullptr || opus_err != OPUS_OK) {
      std::fprintf(stderr, "[mic] opus_encoder_create failed (%d)\n", opus_err);
      std::fflush(stderr);
      return;
    }
    opus_encoder_ctl(encoder, OPUS_SET_BITRATE(kOpusBitrate));
    opus_encoder_ctl(encoder, OPUS_SET_VBR(1));
    opus_encoder_ctl(encoder, OPUS_SET_INBAND_FEC(1));
    opus_encoder_ctl(encoder, OPUS_SET_DTX(1));
    opus_encoder_ctl(encoder, OPUS_SET_SIGNAL(OPUS_SIGNAL_VOICE));

    uint16_t seq = 0;
    const auto stream_epoch = MicStateMachine::clock_t::now();

    while (!stop_requested_.load(std::memory_order_acquire)) {
      // Wait if host toggle is currently disabled, re-probing periodically.
      if (!caps.enabled) {
        for (int i = 0; i < 30 && !stop_requested_.load(std::memory_order_acquire); ++i) {
          SDL_Delay(100);
        }
        if (stop_requested_.load(std::memory_order_acquire)) {
          break;
        }
        if (probe_stream_modes(config, stop_requested_, caps)) {
          {
            std::lock_guard<std::mutex> lock(mutex_);
            state_machine_.set_host_caps(caps.supported, caps.enabled, caps.driver_ready, caps.auto_trigger);
          }
          notify_status();
        }
        continue;
      }

      TlsConnection conn;
      if (!init_tls_connection(config, stop_requested_, conn, 3000)) {
        for (int i = 0; i < 10 && !stop_requested_.load(std::memory_order_acquire); ++i) {
          SDL_Delay(100);
        }
        continue;
      }

      const std::string ws_key = generate_ws_key();
      const std::string expected_accept = compute_client_ws_accept(ws_key);
      const std::string host_hdr = config.host_header.empty() ? (config.host_address + ":" + std::to_string(config.https_port)) : config.host_header;
      const std::string upgrade_req =
        "GET /sidelantern/v1/mic HTTP/1.1\r\n"
        "Host: " +
        host_hdr +
        "\r\n"
        "Upgrade: websocket\r\n"
        "Connection: Upgrade\r\n"
        "Sec-WebSocket-Version: 13\r\n"
        "Sec-WebSocket-Key: " +
        ws_key +
        "\r\n\r\n";

      if (!tls_write_all(conn, upgrade_req, stop_requested_)) {
        continue;
      }

      std::string resp_head;
      std::string leftover;
      if (!tls_read_http_response_head(conn, stop_requested_, resp_head, leftover, 3000)) {
        continue;
      }

      const int status_code = parse_http_status_code(resp_head);
      if (status_code == 404 || status_code == 401) {
        break;
      }
      if (status_code == 403) {
        caps.enabled = false;
        {
          std::lock_guard<std::mutex> lock(mutex_);
          state_machine_.set_host_caps(caps.supported, false, caps.driver_ready, caps.auto_trigger);
        }
        notify_status();
        continue;
      }
      const std::string server_accept = parse_http_header_value(resp_head, "Sec-WebSocket-Accept");
      if (status_code != 101 || server_accept != expected_accept) {
        for (int i = 0; i < 5 && !stop_requested_.load(std::memory_order_acquire); ++i) {
          SDL_Delay(100);
        }
        continue;
      }

      {
        std::lock_guard<std::mutex> lock(mutex_);
        state_machine_.set_ws_connected(true);
      }
      notify_status();

      ClientWsParser parser;
      std::vector<ClientWsParser::Message> ws_msgs;
      if (!leftover.empty() && !parser.feed(leftover, ws_msgs)) {
        ws_msgs.clear();
      }

      SDL_AudioStream *rec_stream = nullptr;
      bool was_capturing = false;
      MicStateMachine::clock_t::time_point capture_retry_at {};
      MicMode last_sent_mode = MicMode::Auto;
      bool sent_initial_state = false;
      auto last_ping = MicStateMachine::clock_t::now();
      std::array<float, kMicFrameSamples> pcm_frame {};
      std::array<unsigned char, 512> opus_out {};
      std::array<char, 4096> net_buf {};
      bool session_alive = true;

      while (session_alive && !stop_requested_.load(std::memory_order_acquire)) {
        // 1. Drain any incoming WebSocket messages (non-blocking).
        if (ws_msgs.empty()) {
          poll_socket(conn.fd, true, false, 10);
          while (!stop_requested_.load(std::memory_order_acquire)) {
            const int n = SSL_read(conn.ssl, net_buf.data(), static_cast<int>(net_buf.size()));
            if (n > 0) {
              if (!parser.feed(std::string_view(net_buf.data(), static_cast<size_t>(n)), ws_msgs)) {
                session_alive = false;
                break;
              }
              continue;
            }
            const int err = SSL_get_error(conn.ssl, n);
            if (err == SSL_ERROR_WANT_READ || err == SSL_ERROR_WANT_WRITE) {
              break;
            }
            session_alive = false;
            break;
          }
        }

        const auto now = MicStateMachine::clock_t::now();
        bool status_dirty = false;
        for (const auto &msg : ws_msgs) {
          if (msg.opcode == 0x8) {
            session_alive = false;
            break;
          }
          if (msg.opcode == 0x9) {
            const auto pong_frame = encode_client_ws_frame(0xA, msg.payload, random_mask_key());
            if (!tls_write_all(conn, pong_frame, stop_requested_)) {
              session_alive = false;
              break;
            }
            continue;
          }
          if (msg.opcode == 0x1) {
            try {
              const auto json = nlohmann::json::parse(msg.payload);
              const std::string type = json.value("type", std::string {});
              if (type == "hello") {
                std::lock_guard<std::mutex> lock(mutex_);
                state_machine_.set_host_caps(
                  true,
                  true,
                  json.value("driver_ready", caps.driver_ready),
                  json.value("auto_trigger", caps.auto_trigger)
                );
                status_dirty = true;
              } else if (type == "mic_demand") {
                const bool active = json.value("active", false);
                const uint32_t hold_ms = json.value("hold_hint_ms", kMicDefaultHoldHintMs);
                std::lock_guard<std::mutex> lock(mutex_);
                state_machine_.on_host_demand(active, hold_ms, now);
                status_dirty = true;
              }
            } catch (const std::exception &) {
              // Ignore malformed control JSON.
            }
          }
        }
        ws_msgs.clear();
        if (!session_alive) {
          break;
        }

        // 2. Evaluate capture state, start/stop SDL recording & ducking, and report mic_state changes.
        bool should_capture = false;
        MicMode current_mode = MicMode::Auto;
        {
          std::lock_guard<std::mutex> lock(mutex_);
          should_capture = state_machine_.evaluate_capture(now);
          current_mode = state_machine_.snapshot(now, 0.0f).mode;
        }

        if (should_capture && !was_capturing) {
          if (now >= capture_retry_at) {
            SDL_AudioSpec spec {SDL_AUDIO_F32, kMicChannels, kMicSampleRate};
            rec_stream = SDL_OpenAudioDeviceStream(SDL_AUDIO_DEVICE_DEFAULT_RECORDING, &spec, nullptr, nullptr);
            if (rec_stream != nullptr) {
              SDL_ResumeAudioStreamDevice(rec_stream);
              opus_encoder_ctl(encoder, OPUS_RESET_STATE);
              was_capturing = true;
              capture_retry_at = {};
              {
                std::lock_guard<std::mutex> lock(mutex_);
                state_machine_.set_capture_error(false);
              }
              notify_duck(true);
              status_dirty = true;
            } else {
              capture_retry_at = now + std::chrono::milliseconds(2500);
              {
                std::lock_guard<std::mutex> lock(mutex_);
                state_machine_.set_capture_error(true);
              }
              status_dirty = true;
              std::fprintf(stderr, "[mic] SDL_OpenAudioDeviceStream(recording) failed: %s\n", SDL_GetError());
              std::fflush(stderr);
            }
          }
        } else if (!should_capture) {
          capture_retry_at = {};
          if (was_capturing) {
            if (rec_stream != nullptr) {
              SDL_DestroyAudioStream(rec_stream);
              rec_stream = nullptr;
            }
            was_capturing = false;
            notify_duck(false);
            input_level_.store(0.0f, std::memory_order_relaxed);
            const uint32_t ts_ms = static_cast<uint32_t>(
              std::chrono::duration_cast<std::chrono::milliseconds>(now - stream_epoch).count()
            );
            const auto eou_payload = build_mic_audio_frame(kMicFlagDtxSilence | kMicFlagEndOfUtterance, seq++, ts_ms, {});
            const auto eou_ws = encode_client_ws_frame(0x2, eou_payload, random_mask_key());
            if (!tls_write_all(conn, eou_ws, stop_requested_)) {
              session_alive = false;
            }
            status_dirty = true;
          }
        }

        if (session_alive && (!sent_initial_state || status_dirty || current_mode != last_sent_mode)) {
          sent_initial_state = true;
          last_sent_mode = current_mode;
          const std::string state_json = nlohmann::json {
            {"type", "mic_state"},
            {"capturing", was_capturing},
            {"mode", mic_mode_to_string(current_mode)},
            {"sample_rate", kMicSampleRate},
            {"channels", kMicChannels},
            {"frame_ms", kMicFrameMs}
          }.dump();
          if (!tls_write_all(conn, encode_client_ws_frame(0x1, state_json, random_mask_key()), stop_requested_)) {
            session_alive = false;
          }
        }

        if (status_dirty) {
          notify_status();
        }

        // 3. Encode and ship any available 20 ms PCM frames.
        if (session_alive && was_capturing && rec_stream != nullptr) {
          constexpr int kFrameBytes = static_cast<int>(kMicFrameSamples * sizeof(float));
          while (SDL_GetAudioStreamAvailable(rec_stream) >= kFrameBytes && !stop_requested_.load(std::memory_order_acquire)) {
            const int got = SDL_GetAudioStreamData(rec_stream, pcm_frame.data(), kFrameBytes);
            if (got < kFrameBytes) {
              break;
            }
            double sum_sq = 0.0;
            for (const float s : pcm_frame) {
              sum_sq += static_cast<double>(s) * static_cast<double>(s);
            }
            const float rms = static_cast<float>(std::sqrt(sum_sq / static_cast<double>(kMicFrameSamples)));
            const float norm_level = std::clamp(rms * 6.0f, 0.0f, 1.0f);
            const float prev_level = input_level_.load(std::memory_order_relaxed);
            input_level_.store(prev_level * 0.6f + norm_level * 0.4f, std::memory_order_relaxed);

            const int encoded_bytes = opus_encode_float(
              encoder,
              pcm_frame.data(),
              static_cast<int>(kMicFrameSamples),
              opus_out.data(),
              static_cast<opus_int32>(opus_out.size())
            );
            if (encoded_bytes > 0) {
              uint8_t flags = norm_level > 0.015f ? kMicFlagVadSpeech : 0;
              if (encoded_bytes <= 2) {
                flags |= kMicFlagDtxSilence;
              }
              const uint32_t ts_ms = static_cast<uint32_t>(
                std::chrono::duration_cast<std::chrono::milliseconds>(
                  MicStateMachine::clock_t::now() - stream_epoch
                )
                  .count()
              );
              const auto frame = build_mic_audio_frame(
                flags,
                seq++,
                ts_ms,
                std::string_view(reinterpret_cast<const char *>(opus_out.data()), static_cast<size_t>(encoded_bytes))
              );
              if (!tls_write_all(conn, encode_client_ws_frame(0x2, frame, random_mask_key()), stop_requested_)) {
                session_alive = false;
                break;
              }
              notify_status();
            }
          }
        }

        // 4. Periodic JSON ping keepalive.
        if (session_alive && now - last_ping >= std::chrono::milliseconds(kPingIntervalMs)) {
          last_ping = now;
          const auto ts_ms = std::chrono::duration_cast<std::chrono::milliseconds>(now.time_since_epoch()).count();
          const std::string ping_json = nlohmann::json {{"type", "ping"}, {"ts", ts_ms}}.dump();
          if (!tls_write_all(conn, encode_client_ws_frame(0x1, ping_json, random_mask_key()), stop_requested_)) {
            session_alive = false;
          }
        }
      }

      if (rec_stream != nullptr) {
        SDL_DestroyAudioStream(rec_stream);
        rec_stream = nullptr;
      }
      notify_duck(false);
      input_level_.store(0.0f, std::memory_order_relaxed);
      {
        std::lock_guard<std::mutex> lock(mutex_);
        state_machine_.set_ws_connected(false);
      }
      notify_status();
    }

    opus_encoder_destroy(encoder);
  }

}  // namespace sidelantern::player
