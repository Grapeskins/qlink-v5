/**
 * @file src/platform/macos/virtual_mic/ring_buffer.h
 * @brief Lock-free SPSC float32 audio ring buffer safe for CoreAudio real-time IO threads.
 */
#pragma once

// standard includes
#include <algorithm>
#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <cstring>

namespace platf::macos::virtual_mic_proto {

  /**
   * @brief Snapshot of ring buffer health and throughput counters.
   */
  struct ring_stats_t {
    std::uint32_t capacity_frames {0};  ///< Ring buffer capacity in mono frames.
    std::uint32_t buffered_frames {0};  ///< Currently queued frames awaiting consumption.
    std::uint64_t total_frames_pushed {0};  ///< Total frames accepted by producer.
    std::uint64_t total_frames_read {0};  ///< Total frames consumed by real-time reader.
    std::uint64_t underrun_count {0};  ///< Number of real-time read calls that had insufficient frames.
    std::uint64_t overrun_count {0};  ///< Number of push frames dropped because the ring buffer was full.
  };

  /**
   * @brief Wait-free single-producer single-consumer float32 ring buffer with atomic flush watermark.
   *
   * @tparam Capacity Power-of-two capacity in mono float32 frames.
   */
  template<std::size_t Capacity>
  class spsc_audio_ring_t {
    static_assert((Capacity & (Capacity - 1)) == 0, "Capacity must be a power of two");

  public:
    /**
     * @brief Push mono float32 samples from the producer thread without locking.
     *
     * Drops excess tail frames when full rather than overwriting slots still visible to the consumer.
     *
     * @param samples Pointer to mono float32 samples.
     * @param count Number of frames to push.
     * @return Number of frames actually written into the ring buffer.
     */
    std::size_t push(const float *samples, std::size_t count) noexcept {
      if (!samples || count == 0) {
        return 0;
      }

      const std::uint64_t w = write_pos_.load(std::memory_order_relaxed);
      const std::uint64_t r = read_pos_.load(std::memory_order_acquire);
      const std::uint64_t used = w >= r ? (w - r) : 0;
      const std::size_t free_frames = used < Capacity ? static_cast<std::size_t>(Capacity - used) : 0;

      const std::size_t to_write = std::min(count, free_frames);
      if (to_write < count) {
        overrun_count_.fetch_add(count - to_write, std::memory_order_relaxed);
      }
      if (to_write == 0) {
        return 0;
      }

      const std::size_t start_idx = static_cast<std::size_t>(w & MASK);
      const std::size_t first = std::min(to_write, Capacity - start_idx);
      std::memcpy(&storage_[start_idx], samples, first * sizeof(float));
      if (to_write > first) {
        std::memcpy(&storage_[0], samples + first, (to_write - first) * sizeof(float));
      }

      write_pos_.store(w + to_write, std::memory_order_release);
      total_pushed_.fetch_add(to_write, std::memory_order_relaxed);
      return to_write;
    }

    /**
     * @brief Read mono float32 samples on the real-time audio consumer thread, zero-filling on underrun.
     *
     * @param out Destination buffer for `count` mono float32 samples.
     * @param count Number of frames requested by the audio cycle.
     * @return Number of non-silence frames copied from the ring buffer.
     */
    std::size_t pop(float *out, std::size_t count) noexcept {
      if (!out || count == 0) {
        return 0;
      }

      const std::uint64_t w = write_pos_.load(std::memory_order_acquire);
      const std::uint64_t r0 = read_pos_.load(std::memory_order_relaxed);
      const std::uint64_t flush = flush_target_pos_.load(std::memory_order_acquire);
      const std::uint64_t r = std::max(r0, flush);
      if (r != r0) {
        read_pos_.store(r, std::memory_order_release);
      }

      const std::uint64_t avail_u64 = w > r ? (w - r) : 0;
      const std::size_t avail = static_cast<std::size_t>(std::min<std::uint64_t>(avail_u64, Capacity));
      const std::size_t to_read = std::min(count, avail);

      if (to_read > 0) {
        const std::size_t start_idx = static_cast<std::size_t>(r & MASK);
        const std::size_t first = std::min(to_read, Capacity - start_idx);
        std::memcpy(out, &storage_[start_idx], first * sizeof(float));
        if (to_read > first) {
          std::memcpy(out + first, &storage_[0], (to_read - first) * sizeof(float));
        }
        read_pos_.store(r + to_read, std::memory_order_release);
        total_read_.fetch_add(to_read, std::memory_order_relaxed);
      }

      if (to_read < count) {
        std::memset(out + to_read, 0, (count - to_read) * sizeof(float));
        underrun_count_.fetch_add(1, std::memory_order_relaxed);
      }

      return to_read;
    }

    /**
     * @brief Atomically discard all previously pushed frames without racing the real-time consumer.
     */
    void flush() noexcept {
      const std::uint64_t w = write_pos_.load(std::memory_order_acquire);
      flush_target_pos_.store(w, std::memory_order_release);
    }

    /**
     * @brief Read an approximate snapshot of ring buffer utilization and counters.
     *
     * @return Current ring buffer statistics.
     */
    [[nodiscard]] ring_stats_t stats() const noexcept {
      const std::uint64_t w = write_pos_.load(std::memory_order_acquire);
      const std::uint64_t r = std::max(
        read_pos_.load(std::memory_order_acquire),
        flush_target_pos_.load(std::memory_order_acquire)
      );
      const std::uint64_t buffered = w >= r ? std::min<std::uint64_t>(w - r, Capacity) : 0;
      return ring_stats_t {
        .capacity_frames = static_cast<std::uint32_t>(Capacity),
        .buffered_frames = static_cast<std::uint32_t>(buffered),
        .total_frames_pushed = total_pushed_.load(std::memory_order_relaxed),
        .total_frames_read = total_read_.load(std::memory_order_relaxed),
        .underrun_count = underrun_count_.load(std::memory_order_relaxed),
        .overrun_count = overrun_count_.load(std::memory_order_relaxed)
      };
    }

  private:
    static constexpr std::size_t MASK = Capacity - 1;  ///< Bitmask for fast modular ring indexing.

    alignas(64) std::atomic<std::uint64_t> write_pos_ {0};  ///< Monotonic producer frame cursor.
    alignas(64) std::atomic<std::uint64_t> read_pos_ {0};  ///< Monotonic consumer frame cursor.
    alignas(64) std::atomic<std::uint64_t> flush_target_pos_ {0};  ///< Monotonic producer flush watermark.
    std::atomic<std::uint64_t> total_pushed_ {0};  ///< Cumulative frames pushed.
    std::atomic<std::uint64_t> total_read_ {0};  ///< Cumulative frames consumed.
    std::atomic<std::uint64_t> underrun_count_ {0};  ///< Cumulative real-time underruns.
    std::atomic<std::uint64_t> overrun_count_ {0};  ///< Cumulative dropped push frames.
    std::array<float, Capacity> storage_ {};  ///< Contiguous sample ring storage.
  };

}  // namespace platf::macos::virtual_mic_proto
