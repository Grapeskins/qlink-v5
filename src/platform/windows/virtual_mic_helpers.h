/**
 * @file src/platform/windows/virtual_mic_helpers.h
 * @brief Cross-platform pure helpers for Windows Steam virtual microphone matching, PCM conversion, and state tracking.
 */
#pragma once

// standard includes
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <deque>
#include <filesystem>
#include <fstream>
#include <map>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

namespace platf::windows::virtual_mic_helpers {

  inline constexpr std::uint32_t CANONICAL_SAMPLE_RATE_HZ = 48000;  ///< Incoming relay sample rate in Hz.
  inline constexpr std::uint16_t CANONICAL_CHANNELS = 1;  ///< Incoming relay channel count.
  inline constexpr std::size_t DEFAULT_RING_CAPACITY_FRAMES = 32768;  ///< ~682 ms mono buffer at 48 kHz.
  inline constexpr std::wstring_view STEAM_MIC_ENDPOINT_TOKEN = L"Steam Streaming Microphone";  ///< Device/adapter token created by SteamStreamingMicrophone.inf.
  inline constexpr std::wstring_view STEAM_MIC_INF_NAME = L"SteamStreamingMicrophone.inf";  ///< Steam virtual microphone driver INF filename.

  /**
   * @brief Sample encoding formats supported when converting to a WASAPI shared-mode mix format.
   */
  enum class mix_sample_format_e {
    f32,  ///< 32-bit IEEE float.
    s16,  ///< 16-bit signed integer PCM.
    s32,  ///< 32-bit signed integer PCM.
    s24_in_32,  ///< 24-bit valid signed PCM left-justified inside a 32-bit container.
    s24_packed  ///< 24-bit packed signed integer PCM (3 bytes per sample).
  };

  /**
   * @brief Platform-neutral description of a WASAPI shared-mode render mix format.
   */
  struct mix_format_spec_t {
    mix_sample_format_e sample_format {mix_sample_format_e::f32};  ///< Target sample representation.
    std::uint16_t channels {2};  ///< Target channel count.
    std::uint32_t sample_rate_hz {CANONICAL_SAMPLE_RATE_HZ};  ///< Target sample rate in Hz.

    /**
     * @brief Check whether this mix format specification can be encoded safely.
     *
     * @return True when channels and sample rate are non-zero.
     */
    [[nodiscard]] bool valid() const {
      return channels > 0 && sample_rate_hz > 0;
    }

    /**
     * @brief Return the significant bits per sample corresponding to `sample_format`.
     *
     * @return Valid bit count (16, 24, or 32).
     */
    [[nodiscard]] std::uint16_t valid_bits_per_sample() const {
      switch (sample_format) {
        case mix_sample_format_e::s16:
          return 16;
        case mix_sample_format_e::s24_packed:
        case mix_sample_format_e::s24_in_32:
          return 24;
        case mix_sample_format_e::f32:
        case mix_sample_format_e::s32:
          return 32;
      }
      return 32;
    }

    /**
     * @brief Compute the byte stride of one multi-channel audio frame.
     *
     * @return Frame size in bytes.
     */
    [[nodiscard]] std::size_t frame_bytes() const {
      std::size_t bytes_per_sample = 4;
      switch (sample_format) {
        case mix_sample_format_e::s16:
          bytes_per_sample = 2;
          break;
        case mix_sample_format_e::s24_packed:
          bytes_per_sample = 3;
          break;
        case mix_sample_format_e::f32:
        case mix_sample_format_e::s32:
        case mix_sample_format_e::s24_in_32:
          bytes_per_sample = 4;
          break;
      }
      return bytes_per_sample * channels;
    }
  };

  /**
   * @brief Clamp a float32 PCM sample to `[-1.0, 1.0]` while sanitizing NaN/Inf to `0.0`.
   *
   * @param sample Input float32 sample.
   * @return Sanitized sample in `[-1.0f, 1.0f]`.
   */
  [[nodiscard]] inline float sanitize_pcm_sample(float sample) {
    if (!std::isfinite(sample)) {
      return 0.0f;
    }
    return std::clamp(sample, -1.0f, 1.0f);
  }

  /**
   * @brief Convert 48 kHz mono float32 PCM frames into the target WASAPI render mix format bytes.
   *
   * Duplicates the mono voice signal across all target channels and performs linear resampling if
   * the endpoint mix sample rate differs from 48000 Hz.
   *
   * @param mono_samples Pointer to 48 kHz mono float32 input samples.
   * @param input_frames Number of mono input frames.
   * @param spec Target mix format specification.
   * @param out_bytes Destination buffer overwritten with encoded little-endian sample bytes.
   * @return Number of output frames written to `out_bytes`, or 0 on invalid arguments.
   */
  inline std::size_t convert_mono_f32_to_mix(
    const float *mono_samples,
    std::size_t input_frames,
    const mix_format_spec_t &spec,
    std::vector<std::uint8_t> &out_bytes
  ) {
    out_bytes.clear();
    if (!mono_samples || input_frames == 0 || !spec.valid()) {
      return 0;
    }

    const std::size_t output_frames = spec.sample_rate_hz == CANONICAL_SAMPLE_RATE_HZ ? input_frames : std::max<std::size_t>(1, static_cast<std::size_t>(std::llround(static_cast<double>(input_frames) * static_cast<double>(spec.sample_rate_hz) / static_cast<double>(CANONICAL_SAMPLE_RATE_HZ))));

    const std::size_t frame_stride = spec.frame_bytes();
    out_bytes.resize(output_frames * frame_stride);

    auto sample_at = [&](std::size_t out_idx) -> float {
      if (spec.sample_rate_hz == CANONICAL_SAMPLE_RATE_HZ || input_frames == 1) {
        const std::size_t idx = std::min(out_idx, input_frames - 1);
        return sanitize_pcm_sample(mono_samples[idx]);
      }
      const double ratio = static_cast<double>(CANONICAL_SAMPLE_RATE_HZ) / static_cast<double>(spec.sample_rate_hz);
      const double pos = static_cast<double>(out_idx) * ratio;
      const auto i0 = static_cast<std::size_t>(pos);
      if (i0 >= input_frames - 1) {
        return sanitize_pcm_sample(mono_samples[input_frames - 1]);
      }
      const double frac = pos - static_cast<double>(i0);
      const float s0 = sanitize_pcm_sample(mono_samples[i0]);
      const float s1 = sanitize_pcm_sample(mono_samples[i0 + 1]);
      return static_cast<float>(static_cast<double>(s0) + (static_cast<double>(s1) - static_cast<double>(s0)) * frac);
    };

    auto write_u16_le = [](std::uint8_t *dst, std::uint16_t v) {
      dst[0] = static_cast<std::uint8_t>(v & 0xFFU);
      dst[1] = static_cast<std::uint8_t>((v >> 8) & 0xFFU);
    };

    auto write_u24_le = [](std::uint8_t *dst, std::uint32_t v) {
      dst[0] = static_cast<std::uint8_t>(v & 0xFFU);
      dst[1] = static_cast<std::uint8_t>((v >> 8) & 0xFFU);
      dst[2] = static_cast<std::uint8_t>((v >> 16) & 0xFFU);
    };

    auto write_u32_le = [](std::uint8_t *dst, std::uint32_t v) {
      dst[0] = static_cast<std::uint8_t>(v & 0xFFU);
      dst[1] = static_cast<std::uint8_t>((v >> 8) & 0xFFU);
      dst[2] = static_cast<std::uint8_t>((v >> 16) & 0xFFU);
      dst[3] = static_cast<std::uint8_t>((v >> 24) & 0xFFU);
    };

    for (std::size_t frame = 0; frame < output_frames; ++frame) {
      const float v = sample_at(frame);
      std::uint8_t *frame_ptr = out_bytes.data() + frame * frame_stride;

      for (std::uint16_t ch = 0; ch < spec.channels; ++ch) {
        switch (spec.sample_format) {
          case mix_sample_format_e::f32:
            {
              std::uint8_t *dst = frame_ptr + static_cast<std::size_t>(ch) * 4;
              std::memcpy(dst, &v, sizeof(float));
              break;
            }
          case mix_sample_format_e::s16:
            {
              std::uint8_t *dst = frame_ptr + static_cast<std::size_t>(ch) * 2;
              const double scaled = std::clamp(static_cast<double>(v) * 32767.0, -32768.0, 32767.0);
              const auto i16 = static_cast<std::int16_t>(std::llround(scaled));
              write_u16_le(dst, static_cast<std::uint16_t>(i16));
              break;
            }
          case mix_sample_format_e::s32:
            {
              std::uint8_t *dst = frame_ptr + static_cast<std::size_t>(ch) * 4;
              const double scaled = std::clamp(static_cast<double>(v) * 2147483647.0, -2147483648.0, 2147483647.0);
              const auto i32 = static_cast<std::int32_t>(std::llround(scaled));
              write_u32_le(dst, static_cast<std::uint32_t>(i32));
              break;
            }
          case mix_sample_format_e::s24_in_32:
            {
              std::uint8_t *dst = frame_ptr + static_cast<std::size_t>(ch) * 4;
              const double scaled = std::clamp(static_cast<double>(v) * 8388607.0, -8388608.0, 8388607.0);
              const auto i24 = static_cast<std::int32_t>(std::llround(scaled));
              const auto u32 = static_cast<std::uint32_t>(i24) << 8;
              write_u32_le(dst, u32);
              break;
            }
          case mix_sample_format_e::s24_packed:
            {
              std::uint8_t *dst = frame_ptr + static_cast<std::size_t>(ch) * 3;
              const double scaled = std::clamp(static_cast<double>(v) * 8388607.0, -8388608.0, 8388607.0);
              const auto i24 = static_cast<std::int32_t>(std::llround(scaled));
              write_u24_le(dst, static_cast<std::uint32_t>(i24));
              break;
            }
        }
      }
    }

    return output_frames;
  }

  /**
   * @brief Bounded mono float32 sample queue that drops oldest audio on overflow to cap latency.
   */
  class bounded_pcm_queue {
  public:
    /**
     * @brief Construct a bounded queue with the given maximum frame capacity.
     *
     * @param max_frames Maximum buffered mono samples before oldest samples are discarded.
     */
    explicit bounded_pcm_queue(std::size_t max_frames = DEFAULT_RING_CAPACITY_FRAMES):
        capacity_(std::max<std::size_t>(1, max_frames)) {
    }

    /**
     * @brief Append mono float32 samples, dropping oldest samples if capacity is exceeded.
     *
     * @param samples Input mono float32 samples.
     * @param count Number of samples to push.
     * @return Number of oldest samples discarded due to overflow.
     */
    std::size_t push(const float *samples, std::size_t count) {
      if (!samples || count == 0) {
        return 0;
      }
      std::size_t dropped = 0;
      if (count >= capacity_) {
        dropped = queue_.size() + (count - capacity_);
        queue_.clear();
        const float *tail = samples + (count - capacity_);
        queue_.insert(queue_.end(), tail, tail + capacity_);
        return dropped;
      }
      if (queue_.size() + count > capacity_) {
        dropped = (queue_.size() + count) - capacity_;
        queue_.erase(queue_.begin(), queue_.begin() + static_cast<std::ptrdiff_t>(dropped));
      }
      queue_.insert(queue_.end(), samples, samples + count);
      return dropped;
    }

    /**
     * @brief Pop up to `count` mono samples into `out`, zero-filling any short tail only if requested.
     *
     * @param out Destination buffer of at least `count` floats.
     * @param count Requested sample count.
     * @return Number of actual buffered samples copied (remainder is not zero-filled unless caller requests).
     */
    std::size_t pop(float *out, std::size_t count) {
      if (!out || count == 0) {
        return 0;
      }
      const std::size_t available = std::min(count, queue_.size());
      for (std::size_t i = 0; i < available; ++i) {
        out[i] = queue_.front();
        queue_.pop_front();
      }
      return available;
    }

    /**
     * @brief Clear all buffered samples.
     */
    void clear() {
      queue_.clear();
    }

    /**
     * @brief Return the number of currently buffered mono samples.
     *
     * @return Buffered sample count.
     */
    [[nodiscard]] std::size_t size() const {
      return queue_.size();
    }

    /**
     * @brief Return the maximum capacity in mono samples.
     *
     * @return Capacity in frames.
     */
    [[nodiscard]] std::size_t capacity() const {
      return capacity_;
    }

  private:
    std::size_t capacity_;  ///< Maximum buffered samples.
    std::deque<float> queue_;  ///< FIFO storage of mono float32 samples.
  };

  /**
   * @brief Platform-neutral representation of a WASAPI audio endpoint for Steam mic matching.
   */
  struct endpoint_descriptor_t {
    std::wstring id;  ///< MMDevice endpoint identifier string.
    std::wstring friendly_name;  ///< `PKEY_Device_FriendlyName` value.
    std::wstring adapter_friendly_name;  ///< `PKEY_DeviceInterface_FriendlyName` value.
    std::wstring device_description;  ///< `PKEY_Device_DeviceDesc` value.
    bool active {false};  ///< True when `DEVICE_STATE_ACTIVE`.
  };

  /**
   * @brief Case-insensitive ASCII equality comparison for narrow strings.
   *
   * @param a First string view.
   * @param b Second string view.
   * @return True when equal ignoring ASCII case.
   */
  [[nodiscard]] inline bool iequals_ascii(std::string_view a, std::string_view b) {
    if (a.size() != b.size()) {
      return false;
    }
    for (std::size_t i = 0; i < a.size(); ++i) {
      const auto ca = static_cast<unsigned char>(a[i]);
      const auto cb = static_cast<unsigned char>(b[i]);
      const auto la = (ca >= 'A' && ca <= 'Z') ? static_cast<unsigned char>(ca - 'A' + 'a') : ca;
      const auto lb = (cb >= 'A' && cb <= 'Z') ? static_cast<unsigned char>(cb - 'A' + 'a') : cb;
      if (la != lb) {
        return false;
      }
    }
    return true;
  }

  /**
   * @brief ASCII case-insensitive wide-character lowercase helper.
   *
   * @param ch Input wide character.
   * @return Lowercase wide character for ASCII range; unchanged otherwise.
   */
  [[nodiscard]] inline wchar_t ascii_tolower_w(wchar_t ch) {
    if (ch >= L'A' && ch <= L'Z') {
      return static_cast<wchar_t>(ch - L'A' + L'a');
    }
    return ch;
  }

  /**
   * @brief Case-insensitive ASCII equality comparison for wide strings.
   *
   * @param a First string view.
   * @param b Second string view.
   * @return True when equal ignoring ASCII case.
   */
  [[nodiscard]] inline bool iequals_ascii_w(std::wstring_view a, std::wstring_view b) {
    if (a.size() != b.size()) {
      return false;
    }
    for (std::size_t i = 0; i < a.size(); ++i) {
      if (ascii_tolower_w(a[i]) != ascii_tolower_w(b[i])) {
        return false;
      }
    }
    return true;
  }

  /**
   * @brief Case-insensitive ASCII substring search for wide strings.
   *
   * @param haystack String to search inside.
   * @param needle Substring to look for.
   * @return True when `needle` occurs inside `haystack`.
   */
  [[nodiscard]] inline bool contains_ascii_icase_w(std::wstring_view haystack, std::wstring_view needle) {
    if (needle.empty()) {
      return true;
    }
    if (haystack.size() < needle.size()) {
      return false;
    }
    for (std::size_t start = 0; start + needle.size() <= haystack.size(); ++start) {
      bool match = true;
      for (std::size_t i = 0; i < needle.size(); ++i) {
        if (ascii_tolower_w(haystack[start + i]) != ascii_tolower_w(needle[i])) {
          match = false;
          break;
        }
      }
      if (match) {
        return true;
      }
    }
    return false;
  }

  /**
   * @brief Determine whether an audio endpoint corresponds to Steam Streaming Microphone.
   *
   * @param ep Endpoint descriptor containing Windows property strings and state.
   * @return True when the endpoint is active and matches `Steam Streaming Microphone`.
   */
  [[nodiscard]] inline bool matches_steam_mic_endpoint(const endpoint_descriptor_t &ep) {
    if (!ep.active) {
      return false;
    }
    return contains_ascii_icase_w(ep.adapter_friendly_name, STEAM_MIC_ENDPOINT_TOKEN) ||
           contains_ascii_icase_w(ep.friendly_name, STEAM_MIC_ENDPOINT_TOKEN) ||
           contains_ascii_icase_w(ep.device_description, STEAM_MIC_ENDPOINT_TOKEN);
  }

  /**
   * @brief Select the best active Steam Streaming Microphone endpoint from an enumerated list.
   *
   * Prefers exact `adapter_friendly_name` match (`Steam Streaming Microphone`), followed by
   * adapter substring match, then friendly-name or device-description substring match.
   *
   * @param endpoints Enumerated endpoint descriptors for one data-flow direction.
   * @return Matching endpoint descriptor, or `std::nullopt` if none matched.
   */
  [[nodiscard]] inline std::optional<endpoint_descriptor_t> find_steam_mic_endpoint(
    const std::vector<endpoint_descriptor_t> &endpoints
  ) {
    for (const auto &ep : endpoints) {
      if (ep.active && iequals_ascii_w(ep.adapter_friendly_name, STEAM_MIC_ENDPOINT_TOKEN)) {
        return ep;
      }
    }
    for (const auto &ep : endpoints) {
      if (ep.active && contains_ascii_icase_w(ep.adapter_friendly_name, STEAM_MIC_ENDPOINT_TOKEN)) {
        return ep;
      }
    }
    for (const auto &ep : endpoints) {
      if (matches_steam_mic_endpoint(ep)) {
        return ep;
      }
    }
    return std::nullopt;
  }

  /**
   * @brief Normalize Windows path separators and strip trailing backslashes.
   *
   * @param raw Raw path string (may contain forward slashes from Steam VDF/registry).
   * @return Normalized Windows-style path string.
   */
  [[nodiscard]] inline std::wstring normalize_windows_path(std::wstring_view raw) {
    std::wstring out {raw};
    std::replace(out.begin(), out.end(), L'/', L'\\');
    while (out.size() > 3 && out.back() == L'\\') {
      out.pop_back();
    }
    return out;
  }

  /**
   * @brief Build ordered candidate paths for `SteamStreamingMicrophone.inf`.
   *
   * Mirrors `SteamStreamingSpeakers.inf` lookup order (`%CommonProgramFiles(x86)%` first)
   * followed by `%CommonProgramFiles%` and Steam registry install roots.
   *
   * @param common_program_files_x86 Expanded `CommonProgramFiles(x86)` path.
   * @param common_program_files Expanded `CommonProgramFiles` path.
   * @param steam_install_roots Steam install root paths discovered from registry.
   * @param arch_subdir Driver architecture subdirectory (`x64` or `arm64`).
   * @return Deduplicated list of candidate `.inf` paths in probe order.
   */
  [[nodiscard]] inline std::vector<std::wstring> build_steam_mic_inf_candidates(
    std::wstring_view common_program_files_x86,
    std::wstring_view common_program_files,
    const std::vector<std::wstring> &steam_install_roots,
    std::wstring_view arch_subdir = L"x64"
  ) {
    std::vector<std::wstring> candidates;
    auto push_unique = [&](std::wstring candidate) {
      for (const auto &existing : candidates) {
        if (iequals_ascii_w(existing, candidate)) {
          return;
        }
      }
      candidates.push_back(std::move(candidate));
    };

    auto append_inf = [&](std::wstring_view base_dir) {
      std::wstring normalized = normalize_windows_path(base_dir);
      if (normalized.empty()) {
        return;
      }
      if (!normalized.ends_with(L'\\')) {
        normalized.push_back(L'\\');
      }
      normalized.append(L"drivers\\Windows10\\");
      normalized.append(arch_subdir);
      normalized.push_back(L'\\');
      normalized.append(STEAM_MIC_INF_NAME);
      push_unique(std::move(normalized));
    };

    if (!common_program_files_x86.empty()) {
      auto root = normalize_windows_path(common_program_files_x86);
      if (!root.ends_with(L'\\')) {
        root.push_back(L'\\');
      }
      root.append(L"Steam");
      append_inf(root);
    }
    if (!common_program_files.empty()) {
      auto root = normalize_windows_path(common_program_files);
      if (!root.ends_with(L'\\')) {
        root.push_back(L'\\');
      }
      root.append(L"Steam");
      append_inf(root);
    }
    for (const auto &root : steam_install_roots) {
      append_inf(root);
    }
    return candidates;
  }

  /**
   * @brief Tracks active non-self WASAPI capture sessions to emit `0 -> >0` and `>0 -> 0` demand edges.
   */
  class capture_session_tracker {
  public:
    /**
     * @brief Construct a session tracker excluding sessions belonging to `self_pid`.
     *
     * @param self_pid Current host process ID (0 disables self-PID filtering).
     */
    explicit capture_session_tracker(std::uint32_t self_pid = 0):
        self_pid_(self_pid) {
    }

    /**
     * @brief Update the excluded host process ID.
     *
     * @param self_pid Current host process ID.
     */
    void set_self_pid(std::uint32_t self_pid) {
      self_pid_ = self_pid;
    }

    /**
     * @brief Register or update a discovered capture session.
     *
     * @param key Stable session identity token (e.g. `IAudioSessionControl *` cast to `uintptr_t`).
     * @param pid Owning process ID reported by `IAudioSessionControl2::GetProcessId`.
     * @param active True if session state equals `AudioSessionStateActive`.
     * @return New aggregate demand (`true` or `false`) when aggregate activity crosses zero; otherwise `std::nullopt`.
     */
    std::optional<bool> upsert_session(std::uintptr_t key, std::uint32_t pid, bool active) {
      if (self_pid_ != 0 && pid == self_pid_) {
        return std::nullopt;
      }
      const bool was_demand = active_count_ > 0;
      auto [it, inserted] = sessions_.try_emplace(key, session_entry_t {pid, active, false});
      if (inserted) {
        if (active) {
          ++active_count_;
        }
      } else {
        if (it->second.active != active) {
          if (active) {
            ++active_count_;
          } else if (active_count_ > 0) {
            --active_count_;
          }
          it->second.active = active;
        }
        it->second.pid = pid;
      }
      const bool now_demand = active_count_ > 0;
      if (now_demand != was_demand) {
        return now_demand;
      }
      return std::nullopt;
    }

    /**
     * @brief Apply the post-registration initial `GetState()` value only if no event callback has fired yet.
     *
     * Prevents a stale `GetState()` read from clobbering an `OnStateChanged` transition that raced
     * during `RegisterAudioSessionNotification`.
     *
     * @param key Session identity token.
     * @param active True if `GetState()` reported `AudioSessionStateActive`.
     * @return New aggregate demand when crossing zero; otherwise `std::nullopt`.
     */
    std::optional<bool> set_initial_state_if_no_event(std::uintptr_t key, bool active) {
      const auto it = sessions_.find(key);
      if (it == sessions_.end() || it->second.has_state_event) {
        return std::nullopt;
      }
      if (it->second.active == active) {
        return std::nullopt;
      }
      const bool was_demand = active_count_ > 0;
      it->second.active = active;
      if (active) {
        ++active_count_;
      } else if (active_count_ > 0) {
        --active_count_;
      }
      const bool now_demand = active_count_ > 0;
      if (now_demand != was_demand) {
        return now_demand;
      }
      return std::nullopt;
    }

    /**
     * @brief Update the active state of an already-tracked capture session.
     *
     * @param key Session identity token.
     * @param active True when `AudioSessionStateActive`; false otherwise.
     * @return New aggregate demand when crossing zero; otherwise `std::nullopt`.
     */
    std::optional<bool> set_session_active(std::uintptr_t key, bool active) {
      const auto it = sessions_.find(key);
      if (it == sessions_.end()) {
        return std::nullopt;
      }
      it->second.has_state_event = true;
      if (it->second.active == active) {
        return std::nullopt;
      }
      const bool was_demand = active_count_ > 0;
      it->second.active = active;
      if (active) {
        ++active_count_;
      } else if (active_count_ > 0) {
        --active_count_;
      }
      const bool now_demand = active_count_ > 0;
      if (now_demand != was_demand) {
        return now_demand;
      }
      return std::nullopt;
    }

    /**
     * @brief Remove a disconnected or expired capture session.
     *
     * @param key Session identity token.
     * @return `false` if removing the session drops active count to zero; otherwise `std::nullopt`.
     */
    std::optional<bool> remove_session(std::uintptr_t key) {
      const auto it = sessions_.find(key);
      if (it == sessions_.end()) {
        return std::nullopt;
      }
      const bool was_demand = active_count_ > 0;
      if (it->second.active && active_count_ > 0) {
        --active_count_;
      }
      sessions_.erase(it);
      const bool now_demand = active_count_ > 0;
      if (now_demand != was_demand) {
        return now_demand;
      }
      return std::nullopt;
    }

    /**
     * @brief Clear all tracked sessions on shutdown or endpoint teardown.
     *
     * @return `false` if demand was active prior to reset; otherwise `std::nullopt`.
     */
    std::optional<bool> reset() {
      const bool was_demand = active_count_ > 0;
      sessions_.clear();
      active_count_ = 0;
      if (was_demand) {
        return false;
      }
      return std::nullopt;
    }

    /**
     * @brief Return the number of currently active non-self capture sessions.
     *
     * @return Active session count.
     */
    [[nodiscard]] std::size_t active_count() const {
      return active_count_;
    }

    /**
     * @brief Report whether at least one non-self capture session is active.
     *
     * @return True when aggregate demand is active.
     */
    [[nodiscard]] bool is_demand_active() const {
      return active_count_ > 0;
    }

  private:
    struct session_entry_t {
      std::uint32_t pid {0};  ///< Owning process ID.
      bool active {false};  ///< Whether session is currently in active capture state.
      bool has_state_event {false};  ///< True once `OnStateChanged` delivered an authoritative state.
    };

    std::uint32_t self_pid_ {0};  ///< Excluded host process ID.
    std::map<std::uintptr_t, session_entry_t> sessions_;  ///< Tracked capture sessions keyed by COM object identity.
    std::size_t active_count_ {0};  ///< Cached count of active sessions.
  };

  /**
   * @brief Decision returned by the default capture device restore evaluator.
   */
  struct restore_decision_t {
    bool should_restore {false};  ///< True when default capture should be switched back to `target_device_id`.
    std::string target_device_id;  ///< Saved original Windows capture endpoint ID.
    bool should_delete_file {false};  ///< True when the restore persistence file should be cleared.
  };

  /**
   * @brief Decide whether to restore a saved original default capture endpoint.
   *
   * Restores only if the current default capture endpoint is still the Steam virtual microphone,
   * preserving manual user changes made during the stream.
   *
   * @param saved_device_id Persisted original default capture device ID.
   * @param current_default_id Current Windows default capture device ID.
   * @param steam_capture_id Steam Streaming Microphone capture endpoint ID.
   * @return Structured restore decision.
   */
  [[nodiscard]] inline restore_decision_t evaluate_capture_restore(
    std::string_view saved_device_id,
    std::string_view current_default_id,
    std::string_view steam_capture_id
  ) {
    if (saved_device_id.empty()) {
      return {false, {}, true};
    }
    if (!steam_capture_id.empty() && iequals_ascii(current_default_id, steam_capture_id) && !iequals_ascii(saved_device_id, steam_capture_id)) {
      return {true, std::string {saved_device_id}, true};
    }
    return {false, {}, true};
  }

  /**
   * @brief Atomically persist a Windows endpoint ID to the restore state file.
   *
   * @param path Restore file path under `platf::appdata()`.
   * @param device_id Windows endpoint ID string to persist.
   * @return True if written and renamed successfully.
   */
  inline bool write_restore_id_file(const std::filesystem::path &path, std::string_view device_id) {
    if (device_id.empty()) {
      return false;
    }
    std::error_code ec;
    std::filesystem::create_directories(path.parent_path(), ec);
    auto tmp = path;
    tmp += ".tmp";
    {
      std::ofstream out(tmp, std::ios::trunc);
      if (!out.good()) {
        return false;
      }
      out << device_id << '\n';
      if (!out.good()) {
        return false;
      }
    }
    std::filesystem::rename(tmp, path, ec);
    if (ec) {
      std::filesystem::remove(tmp, ec);
      return false;
    }
    return true;
  }

  /**
   * @brief Read a persisted default capture endpoint ID from the restore file.
   *
   * @param path Restore file path under `platf::appdata()`.
   * @return Saved endpoint ID if present and non-empty; otherwise `std::nullopt`.
   */
  [[nodiscard]] inline std::optional<std::string> read_restore_id_file(const std::filesystem::path &path) {
    std::error_code ec;
    if (!std::filesystem::exists(path, ec)) {
      return std::nullopt;
    }
    std::ifstream in(path);
    if (!in.good()) {
      return std::nullopt;
    }
    std::string line;
    std::getline(in, line);
    while (!line.empty() && (line.back() == '\r' || line.back() == '\n' || line.back() == ' ')) {
      line.pop_back();
    }
    if (line.empty()) {
      return std::nullopt;
    }
    return line;
  }

  /**
   * @brief Remove the default capture device restore state file if it exists.
   *
   * @param path Restore file path under `platf::appdata()`.
   */
  inline void remove_restore_id_file(const std::filesystem::path &path) {
    std::error_code ec;
    std::filesystem::remove(path, ec);
  }

  /**
   * @brief Check whether render and capture endpoint device formats match cleanly.
   *
   * Compares validity, channel count, sample rate, sample format representation, and valid bits per sample.
   *
   * @param a Render (or first) endpoint format specification.
   * @param b Capture (or second) endpoint format specification.
   * @return True when both formats are valid and identically matched.
   */
  [[nodiscard]] inline bool device_format_matches(const mix_format_spec_t &a, const mix_format_spec_t &b) {
    return a.valid() &&
           b.valid() &&
           a.channels == b.channels &&
           a.sample_rate_hz == b.sample_rate_hz &&
           a.sample_format == b.sample_format &&
           a.valid_bits_per_sample() == b.valid_bits_per_sample();
  }

  /**
   * @brief Determine whether Steam render/capture device formats require normalization to 48 kHz.
   *
   * @param render_spec Parsed render endpoint `PKEY_AudioEngine_DeviceFormat` (if readable).
   * @param capture_spec Parsed capture endpoint `PKEY_AudioEngine_DeviceFormat` (if readable).
   * @return True if either endpoint format is missing, mismatched, or not running at 48000 Hz.
   */
  [[nodiscard]] inline bool device_format_needs_normalization(
    const std::optional<mix_format_spec_t> &render_spec,
    const std::optional<mix_format_spec_t> &capture_spec
  ) {
    if (!render_spec || !capture_spec) {
      return true;
    }
    if (!device_format_matches(*render_spec, *capture_spec)) {
      return true;
    }
    return render_spec->sample_rate_hz != CANONICAL_SAMPLE_RATE_HZ;
  }

  /**
   * @brief Format a `mix_format_spec_t` as a concise diagnostic label (e.g., `"2ch 48000Hz s32"`).
   *
   * @param spec Format specification to describe.
   * @return Human-readable format string for logs.
   */
  [[nodiscard]] inline std::string format_mix_spec(const mix_format_spec_t &spec) {
    const char *fmt_name = "unknown";
    switch (spec.sample_format) {
      case mix_sample_format_e::f32:
        fmt_name = "f32";
        break;
      case mix_sample_format_e::s32:
        fmt_name = "s32";
        break;
      case mix_sample_format_e::s24_in_32:
        fmt_name = "s24in32";
        break;
      case mix_sample_format_e::s24_packed:
        fmt_name = "s24packed";
        break;
      case mix_sample_format_e::s16:
        fmt_name = "s16";
        break;
    }
    return std::to_string(spec.channels) + "ch " + std::to_string(spec.sample_rate_hz) + "Hz " + fmt_name;
  }

  /**
   * @brief Return ordered 48 kHz integer PCM candidates probed during Steam mic normalization.
   *
   * Prefers stereo 48 kHz formats first (matching `Steam Streaming Microphone` default render pin),
   * then falls back to mono 48 kHz integer PCM formats.
   *
   * @return Ordered list of candidate device format specs.
   */
  [[nodiscard]] inline const std::vector<mix_format_spec_t> &canonical_device_format_candidates() {
    static const std::vector<mix_format_spec_t> candidates {
      {mix_sample_format_e::s32, 2, CANONICAL_SAMPLE_RATE_HZ},
      {mix_sample_format_e::s24_in_32, 2, CANONICAL_SAMPLE_RATE_HZ},
      {mix_sample_format_e::s16, 2, CANONICAL_SAMPLE_RATE_HZ},
      {mix_sample_format_e::s32, 1, CANONICAL_SAMPLE_RATE_HZ},
      {mix_sample_format_e::s16, 1, CANONICAL_SAMPLE_RATE_HZ},
    };
    return candidates;
  }

  /**
   * @brief Select the highest-priority 48 kHz integer PCM format accepted by a probe predicate.
   *
   * @tparam ProbeFn Callable accepting `const mix_format_spec_t &` and returning `bool`.
   * @param is_supported_on_both Predicate returning true when both render and capture endpoints accept the format.
   * @return First matching candidate, or `std::nullopt` if none are supported.
   */
  template<typename ProbeFn>
  [[nodiscard]] inline std::optional<mix_format_spec_t> select_common_steam_mic_format(ProbeFn &&is_supported_on_both) {
    for (const auto &candidate : canonical_device_format_candidates()) {
      if (is_supported_on_both(candidate)) {
        return candidate;
      }
    }
    return std::nullopt;
  }

}  // namespace platf::windows::virtual_mic_helpers
