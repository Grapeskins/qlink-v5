/**
 * @file player/src/audio_player.h
 * @brief Opus multistream audio decoder and bounded-latency SDL3 audio stream player.
 */
#pragma once

#include <atomic>
#include <cstdint>
#include <Limelight.h>
#include <mutex>
#include <opus/opus_multistream.h>
#include <SDL3/SDL.h>
#include <vector>

namespace sidelantern::player {

  /**
   * @brief Decodes Opus audio packets from `moonlight-common-c` and plays S16 PCM via `SDL_AudioStream`.
   */
  class AudioPlayer {
  public:
    /**
     * @brief Construct an idle audio player.
     */
    AudioPlayer();

    /**
     * @brief Destroy the player and release Opus/SDL audio resources.
     */
    ~AudioPlayer();

    AudioPlayer(const AudioPlayer &) = delete;
    AudioPlayer &operator=(const AudioPlayer &) = delete;

    /**
     * @brief Initialize Opus multistream decoder and open the SDL3 playback stream.
     *
     * @param audio_configuration Negotiated `AUDIO_CONFIGURATION_*` value.
     * @param opus_config Opus multistream parameters from RTSP negotiation.
     * @return `0` on success, non-zero on failure.
     */
    int init(int audio_configuration, const OPUS_MULTISTREAM_CONFIGURATION *opus_config);

    /**
     * @brief Decode one Opus packet to S16 PCM and queue it with bounded latency (~80 ms max).
     *
     * @param sample_data Pointer to compressed Opus payload (or `nullptr` for PLC).
     * @param sample_length Payload size in bytes.
     */
    void decode_and_play(const char *sample_data, int sample_length);

    /**
     * @brief Enable or disable smooth -15 dB playback ducking while client microphone capture is active.
     *
     * @param duck_active True to duck playback volume; false to smoothly restore full gain.
     */
    void set_ducking(bool duck_active);

    /**
     * @brief Return whether playback audio ducking is currently requested.
     *
     * @return True when ducking is active.
     */
    [[nodiscard]] bool is_ducking() const;

    /**
     * @brief Compute one step of smooth ducking gain update (exposed for deterministic unit tests).
     *
     * @param current_gain Current linear gain in `[0.1778, 1.0]`.
     * @param duck_active Target ducking state.
     * @param sample_rate Playback sample rate in Hz.
     * @return Updated linear gain for the next sample.
     */
    static float step_ducking_gain(float current_gain, bool duck_active, int sample_rate);

    /**
     * @brief Stop playback, destroy the SDL3 audio stream, and destroy the Opus decoder.
     */
    void cleanup();

  private:
    /**
     * @brief Release SDL3 audio stream and Opus decoder while `mutex_` is held.
     */
    void cleanup_locked();

    std::mutex mutex_;  ///< Serializes init/decode/cleanup calls.
    OpusMSDecoder *decoder_ = nullptr;  ///< Opus multistream decoder instance.
    SDL_AudioStream *stream_ = nullptr;  ///< Opened SDL3 playback audio stream.
    int channels_ = 2;  ///< Output channel count.
    int samples_per_frame_ = 240;  ///< Expected decoded samples per channel per packet.
    uint32_t max_queued_bytes_ = 0;  ///< Upper latency bound (~80 ms of PCM) before queue reset.
    int sample_rate_ = 48000;  ///< Active playback sample rate in Hz.
    std::atomic<bool> duck_active_ {false};  ///< True while mic capture requests playback ducking.
    float current_gain_ = 1.0f;  ///< Smoothed linear playback gain applied before queuing PCM.
    std::vector<int16_t> pcm_buffer_;  ///< Reusable interleaved S16 PCM decode buffer.
  };

}  // namespace sidelantern::player
