/**
 * @file src/rtsp.h
 * @brief Declarations for RTSP streaming.
 */
#pragma once

// standard includes
#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

// local includes
#include "crypto.h"
#include "thread_safe.h"

namespace stream {
  class congestion_controller_t;
  struct session_t;
}  // namespace stream

namespace video {
  struct config_t;
  class manual_video_settings_t;
}  // namespace video

namespace platf {
  class deinit_t;
}

namespace rtsp_stream {
  constexpr auto RTSP_SETUP_PORT = 21;  ///< GameStream base-port offset used for the RTSP setup listener.
  constexpr int DEFAULT_OVERLAY_MAX_PACKETSIZE = 1168;  ///< Default video RTP packet size cap avoiding fragmentation across 1280-byte overlay MTUs.
  constexpr int TAILSCALE_MAX_PACKETSIZE = DEFAULT_OVERLAY_MAX_PACKETSIZE;  ///< Backward-compatible alias for `DEFAULT_OVERLAY_MAX_PACKETSIZE`.

#pragma pack(push, 1)

  /**
   * @brief Encrypted RTSP message header used by GameStream.
   */
  struct encrypted_rtsp_header_t {
    // We set the MSB in encrypted RTSP messages to allow format-agnostic
    // parsing code to be able to tell encrypted from plaintext messages.
    static constexpr std::uint32_t ENCRYPTED_MESSAGE_TYPE_BIT = 0x80000000;  ///< Protocol or platform constant for encrypted message type bit.

    /**
     * @brief Return a pointer to the protocol payload following the packet header.
     *
     * @return Parsed or serialized payload data.
     */
    uint8_t *payload() {
      return (uint8_t *) (this + 1);
    }

    /**
     * @brief Decode the RTSP interleaved-frame payload length.
     *
     * @return Payload byte count with the encrypted-message flag masked out.
     */
    std::uint32_t payload_length() const {
      return util::endian::big<std::uint32_t>(typeAndLength) & ~ENCRYPTED_MESSAGE_TYPE_BIT;
    }

    /**
     * @brief Inspect the encrypted-message flag without modifying the wire header.
     *
     * @return True when the encrypted-message flag is set.
     */
    bool is_encrypted() const {
      return !!(util::endian::big<std::uint32_t>(typeAndLength) & ENCRYPTED_MESSAGE_TYPE_BIT);
    }

    // This field is the length of the payload + ENCRYPTED_MESSAGE_TYPE_BIT in big-endian
    std::uint32_t typeAndLength;  ///< Type and length.

    // This field is the number used to initialize the bottom 4 bytes of the AES IV in big-endian
    std::uint32_t sequenceNumber;  ///< Sequence number.

    // This field is the AES GCM authentication tag
    std::array<std::uint8_t, 16> tag;  ///< Authentication tag appended to the encrypted payload.
  };

#pragma pack(pop)

  static_assert(sizeof(encrypted_rtsp_header_t) == 24);
  static_assert(offsetof(encrypted_rtsp_header_t, tag) == 8);

  /**
   * @brief RTSP launch session state shared with stream setup.
   */
  struct launch_session_t {
    uint32_t id;  ///< RTSP launch-session identifier assigned before stream startup.

    crypto::aes_t gcm_key;  ///< AES-GCM key negotiated for encrypted RTSP messages.
    crypto::aes_t iv;  ///< Initial RTSP AES-GCM IV supplied by the client.

    std::string av_ping_payload;  ///< AV ping payload.
    uint32_t control_connect_data;  ///< Client-provided token used when connecting the control channel.

    bool host_audio;  ///< Whether host audio should be played locally.
    std::string unique_id;  ///< Moonlight client unique identifier for this launch request.
    int width;  ///< Frame or display width in pixels.
    int height;  ///< Frame or display height in pixels.
    int fps;  ///< Requested video frame rate.
    int gcmap;  ///< Game controller mapping requested by the client.
    int appid;  ///< Application ID requested for launch or resume.
    int surround_info;  ///< Encoded GameStream surround-sound capability flags.
    std::string surround_params;  ///< Client-provided surround-sound layout parameters.
    bool continuous_audio;  ///< Whether audio packets continue during silence.
    bool enable_hdr;  ///< Whether HDR streaming is requested.
    bool enable_sops;  ///< Whether sequence output protection is requested.
    std::string client_name;  ///< Friendly client name from initial pairing.
    std::string client_uuid;  ///< Persistent paired device ID authenticated by the HTTPS connection.
    std::string required_display_id;  ///< Selected display ID carried through RTSP negotiation.
    bool manual_video {};  ///< Client has opted in to in-session video format changes.
    bool via_overlay {};  ///< Session was launched through an embedded mesh overlay proxy.
    int overlay_max_packetsize {DEFAULT_OVERLAY_MAX_PACKETSIZE};  ///< Provider-configured RTP packet size ceiling for overlay sessions.
    std::shared_ptr<platf::deinit_t> display_claim;  ///< Capture claim and optional temporary layout guard.

    std::optional<crypto::cipher::gcm_t> rtsp_cipher;  ///< AES-GCM cipher used once encrypted RTSP is negotiated.
    std::string rtsp_url_scheme;  ///< URL scheme selected by the RTSP SETUP flow.
    uint32_t rtsp_iv_counter;  ///< Counter value mixed into encrypted RTSP IVs.
    std::string client_cert;  ///< PEM certificate for the paired Moonlight client.
  };

  /**
   * @brief Public identity of a paired client with an active streaming session.
   */
  struct active_session_t {
    std::string device_id;  ///< Persistent paired device UUID.
    std::string name;  ///< Friendly device name supplied during pairing.
  };

  /** @brief Settings handle for a connected, opted-in SideLantern stream. */
  struct manual_video_session_t {
    uint32_t id;  ///< Launch identifier used to reject stale requests.
    std::shared_ptr<video::manual_video_settings_t> settings;  ///< State owned by this stream.
    std::shared_ptr<stream::congestion_controller_t> congestion {};  ///< Optional congestion controller owned by this stream.
  };

  /** @brief Find the manual settings for the authenticated client. @param client_id Paired UUID. @return Connected session if supported. */
  std::optional<manual_video_session_t> manual_video_session(std::string_view client_id);

  /**
   * @brief Queue a launch session until the RTSP client connects.
   *
   * @param launch_session Session state prepared by the GameStream launch handler.
   */
  void launch_session_raise(std::shared_ptr<launch_session_t> launch_session);

  /**
   * @brief Clear state for the specified launch session.
   * @param launch_session_id The ID of the session to clear.
   */
  void launch_session_clear(uint32_t launch_session_id);

  /**
   * @brief Get the number of active sessions.
   * @return Count of active sessions.
   */
  int session_count();

  /** @brief Display selection shared by clients of one capture pipeline. */
  struct capture_display_t {
    std::string required_display_id;  ///< Pinned display ID, or empty for the normal Sunshine source.
    std::shared_ptr<platf::deinit_t> display_claim;  ///< Holds the selected display and any temporary layout.
  };

  /** @brief Retain the current capture selection, including one pending RTSP setup. */
  std::optional<capture_display_t> current_capture_display();

  /**
   * @brief Snapshot the running streams with a connected control peer.
   * @return Paired client identities for the connected streams.
   */
  std::vector<active_session_t> active_sessions();

  /**
   * @brief Check whether the specified paired client currently owns an active streaming session.
   *
   * @param client_id Persistent paired device UUID.
   * @return True when an active session matches `client_id`.
   */
  bool has_active_session(std::string_view client_id);

  /**
   * @brief Terminates all running streaming sessions.
   */
  void terminate_sessions();
  /**
   * @brief Terminate active sessions associated with a client certificate.
   *
   * @param cert Certificate data or object used by the operation.
   */
  void terminate_sessions_by_cert(std::string_view cert);

  /**
   * @brief Runs the RTSP server loop.
   */
  void start();

#ifdef SUNSHINE_TESTS
  namespace test_support {
    /**
     * @brief Insert a threadless session into the production snapshot registry.
     * @param device_id Persistent paired device UUID.
     * @param name Friendly device name.
     * @param connected Whether the session has established its control channel.
     * @param settings Optional manual video state.
     * @param display Display selection retained by the simulated stream.
     * @return Session handle to remove from the registry after the test.
     */
    std::shared_ptr<stream::session_t> insert_session(std::string device_id, std::string name, bool connected, std::shared_ptr<video::manual_video_settings_t> settings = {}, capture_display_t display = {});

    /** @brief Inspect the launch ticket produced by the authenticated HTTPS handler. */
    std::shared_ptr<launch_session_t> pending_launch();

    /**
     * @brief Remove a threadless session after testing the session registry.
     * @param session Session previously returned by insert_session().
     */
    void remove_session(const std::shared_ptr<stream::session_t> &session);

    /**
     * @brief Compute effective video RTP packet size for host limits and overlay MTU clamping.
     *
     * @param requested Packet size requested by the Moonlight client.
     * @param configured_limit Host-configured `stream.packetsize` limit (0 = unset).
     * @param via_overlay True when the session uses an embedded mesh overlay proxy.
     * @param overlay_max_packetsize Maximum packet size in bytes for the active overlay (<= 0 uses default).
     * @return Effective RTP packet size in bytes.
     */
    int clamp_packetsize(
      int requested,
      int configured_limit,
      bool via_overlay,
      int overlay_max_packetsize = DEFAULT_OVERLAY_MAX_PACKETSIZE
    );

    /**
     * @brief Attach per-session manual video settings when the client opted in and the encoder supports live updates.
     *
     * @param monitor Stream video configuration populated from RTSP ANNOUNCE.
     * @param manual_video_enabled Whether the client opted in via `sidelantern_manual_video=1`.
     * @param encoder_supported Whether the active encoder supports live manual video settings.
     * @param max_bitrate_kbps Host-configured maximum bitrate ceiling in kbps (<= 0 disables clamping).
     */
    void configure_manual_video_settings(
      video::config_t &monitor,
      bool manual_video_enabled,
      bool encoder_supported,
      int max_bitrate_kbps
    );
  }  // namespace test_support
#endif
}  // namespace rtsp_stream
