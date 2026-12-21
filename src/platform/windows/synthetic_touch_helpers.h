/**
 * @file src/platform/windows/synthetic_touch_helpers.h
 * @brief Platform-independent state machine and frame-building helpers for Windows synthetic touch injection.
 */
#pragma once

// standard includes
#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <optional>
#include <utility>

namespace platf::windows::synthetic_touch_helpers {

  constexpr std::uint32_t flag_none = 0x00000000U;  ///< No pointer flags.
  constexpr std::uint32_t flag_inrange = 0x00000002U;  ///< Mirrors Win32 POINTER_FLAG_INRANGE.
  constexpr std::uint32_t flag_incontact = 0x00000004U;  ///< Mirrors Win32 POINTER_FLAG_INCONTACT.
  constexpr std::uint32_t flag_primary = 0x00002000U;  ///< Mirrors Win32 POINTER_FLAG_PRIMARY.
  constexpr std::uint32_t flag_confidence = 0x00004000U;  ///< Mirrors Win32 POINTER_FLAG_CONFIDENCE.
  constexpr std::uint32_t flag_canceled = 0x00008000U;  ///< Mirrors Win32 POINTER_FLAG_CANCELED.
  constexpr std::uint32_t flag_down = 0x00010000U;  ///< Mirrors Win32 POINTER_FLAG_DOWN.
  constexpr std::uint32_t flag_update = 0x00020000U;  ///< Mirrors Win32 POINTER_FLAG_UPDATE.
  constexpr std::uint32_t flag_up = 0x00040000U;  ///< Mirrors Win32 POINTER_FLAG_UP.

  constexpr std::uint32_t touch_mask_none = 0x00000000U;  ///< Mirrors Win32 TOUCH_MASK_NONE.
  constexpr std::uint32_t touch_mask_contactarea = 0x00000001U;  ///< Mirrors Win32 TOUCH_MASK_CONTACTAREA.
  constexpr std::uint32_t touch_mask_orientation = 0x00000002U;  ///< Mirrors Win32 TOUCH_MASK_ORIENTATION.
  constexpr std::uint32_t touch_mask_pressure = 0x00000004U;  ///< Mirrors Win32 TOUCH_MASK_PRESSURE.

  constexpr std::size_t max_contacts = 10U;  ///< Maximum simultaneous contacts for Windows synthetic touch.
  constexpr float max_contact_axis_px = 64.0F;  ///< Defensive upper bound on contact ellipse axes and box sides in pixels.
  constexpr auto keepalive_interval = std::chrono::milliseconds {50};  ///< Periodic refresh interval for active contacts.
  constexpr auto default_failure_log_interval = std::chrono::seconds {2};  ///< Minimum interval between repeated injection failure warnings.

  /**
   * @brief Screen-space rectangle matching Win32 RECT bounds.
   */
  struct touch_rect_t {
    std::int32_t left = 0;  ///< Inclusive left edge in pixels.
    std::int32_t top = 0;  ///< Inclusive top edge in pixels.
    std::int32_t right = 0;  ///< Right edge in pixels (guaranteed >= left).
    std::int32_t bottom = 0;  ///< Bottom edge in pixels (guaranteed >= top).
  };

  /**
   * @brief Screen-space point matching Win32 POINT coordinates.
   */
  struct touch_point_t {
    std::int32_t x = 0;  ///< Horizontal pixel coordinate.
    std::int32_t y = 0;  ///< Vertical pixel coordinate.
  };

  /**
   * @brief Native desktop viewport used to convert normalized coordinates to pixels.
   */
  struct touch_viewport_t {
    std::int32_t offset_x = 0;  ///< Virtual-desktop origin X in pixels.
    std::int32_t offset_y = 0;  ///< Virtual-desktop origin Y in pixels.
    std::int32_t width = 0;  ///< Viewport width in pixels.
    std::int32_t height = 0;  ///< Viewport height in pixels.
  };

  /**
   * @brief High-level touch transition kind independent of Moonlight headers.
   */
  enum class touch_event_kind_e {
    hover,  ///< Contact hovering near the screen without touching.
    down,  ///< Contact pressed onto the screen.
    move,  ///< Active contact moved while touching.
    up,  ///< Contact lifted from the screen.
    cancel,  ///< Single contact canceled by client or system.
    hover_leave,  ///< Hovering contact left detection range.
    cancel_all,  ///< All active contacts canceled (e.g. focus loss or disconnect).
  };

  /**
   * @brief One incoming touch event translated into pixel-ready inputs.
   */
  struct touch_sample_t {
    touch_event_kind_e kind = touch_event_kind_e::down;  ///< Transition kind to apply.
    std::int32_t pointer_id = 0;  ///< Non-negative contact identifier.
    touch_viewport_t viewport {};  ///< Target monitor viewport in virtual-desktop pixels.
    float x = 0.0F;  ///< Normalized horizontal coordinate [0, 1].
    float y = 0.0F;  ///< Normalized vertical coordinate [0, 1].
    float pressure = 0.0F;  ///< Normalized pressure [0, 1]; 0 indicates unknown.
    float contact_major_px = 0.0F;  ///< Major contact axis in host pixels.
    float contact_minor_px = 0.0F;  ///< Minor contact axis in host pixels.
    int orientation_deg = 0;  ///< Signed orientation degrees (-90..90 or any integer).
  };

  /**
   * @brief Computed contact area rectangle and validity flag.
   */
  struct contact_area_result_t {
    touch_rect_t rect {};  ///< Contact bounding box centered on the touch point.
    bool valid = false;  ///< Whether TOUCH_MASK_CONTACTAREA should be set.
  };

  /**
   * @brief One contact entry ready to serialize into POINTER_TYPE_INFO.
   */
  struct touch_contact_frame_t {
    std::int32_t pointer_id = 0;  ///< Contact identifier.
    std::uint32_t pointer_flags = flag_none;  ///< Win32 POINTER_FLAG_* bitmask.
    touch_point_t pixel_location {};  ///< Screen-space pixel coordinates.
    touch_rect_t contact_rect {};  ///< Screen-space contact bounding box.
    std::uint32_t touch_mask = touch_mask_none;  ///< Win32 TOUCH_MASK_* bitmask.
    std::uint32_t orientation = 0;  ///< Orientation in degrees [0, 359].
    std::uint32_t pressure = 0;  ///< Pressure in Win32 range [0, 1024].
  };

  /**
   * @brief One complete frame passed to InjectSyntheticPointerInput.
   */
  struct touch_frame_t {
    std::array<touch_contact_frame_t, max_contacts> contacts {};  ///< Contact entries in this frame.
    std::size_t count = 0;  ///< Number of populated entries in contacts.

    /**
     * @brief Return whether this frame contains no contacts to inject.
     *
     * @return True when count is zero.
     */
    [[nodiscard]] bool empty() const noexcept {
      return count == 0U;
    }
  };

  /**
   * @brief Outcome of consulting the failure log rate limiter.
   */
  struct failure_log_decision_t {
    bool should_log = false;  ///< True when the caller should emit a warning log now.
    std::uint64_t suppressed_count = 0;  ///< Number of earlier failures suppressed since the last log.
  };

  /**
   * @brief Clamp a floating-point value safely, mapping non-finite inputs to zero.
   *
   * @param value Input value to sanitize.
   * @param min_value Inclusive minimum bound.
   * @param max_value Inclusive maximum bound.
   * @return Finite clamped value.
   */
  [[nodiscard]] inline float clamp_finite(float value, float min_value, float max_value) noexcept {
    if (!std::isfinite(value)) {
      return 0.0F;
    }
    return std::clamp(value, min_value, max_value);
  }

  /**
   * @brief Normalize signed orientation degrees to Win32 range [0, 359].
   *
   * @param orientation_deg Raw orientation degrees.
   * @return Non-negative angle in [0, 359].
   */
  [[nodiscard]] inline std::uint32_t normalize_orientation_deg(int orientation_deg) noexcept {
    const auto wrapped = ((orientation_deg % 360) + 360) % 360;
    return static_cast<std::uint32_t>(wrapped);
  }

  /**
   * @brief Convert normalized [0, 1] coordinates into pixel coordinates inside a viewport.
   *
   * Uses `max(1, width) - 1` so x=1.0 and y=1.0 stay inside the target monitor
   * instead of spilling onto an adjacent display.
   *
   * @param viewport Target display bounds in virtual-desktop pixels.
   * @param x Normalized horizontal coordinate.
   * @param y Normalized vertical coordinate.
   * @return Screen-space pixel coordinates.
   */
  [[nodiscard]] inline touch_point_t compute_pixel_location(const touch_viewport_t &viewport, float x, float y) noexcept {
    const auto safe_x = clamp_finite(x, 0.0F, 1.0F);
    const auto safe_y = clamp_finite(y, 0.0F, 1.0F);
    const auto span_x = viewport.width > 1 ? static_cast<float>(viewport.width - 1) : 0.0F;
    const auto span_y = viewport.height > 1 ? static_cast<float>(viewport.height - 1) : 0.0F;
    return {
      .x = viewport.offset_x + static_cast<std::int32_t>(std::lround(safe_x * span_x)),
      .y = viewport.offset_y + static_cast<std::int32_t>(std::lround(safe_y * span_y)),
    };
  }

  /**
   * @brief Compute a defensively clamped, centered contact rectangle for a touch point.
   *
   * If either axis is missing (zero) while the other is positive, the contact is treated
   * as circular. Non-finite or negative axes disable TOUCH_MASK_CONTACTAREA. Both the
   * input axes and the rotated axis-aligned bounding box are clamped to `max_contact_axis_px`.
   *
   * @param location Center pixel location of the touch contact.
   * @param major_px Major axis length in host pixels.
   * @param minor_px Minor axis length in host pixels.
   * @param orientation_deg Contact rotation in degrees.
   * @return Clamped contact rectangle and validity flag.
   */
  [[nodiscard]] inline contact_area_result_t compute_contact_area(
    const touch_point_t &location,
    float major_px,
    float minor_px,
    int orientation_deg
  ) noexcept {
    const auto safe_major = std::isfinite(major_px) && major_px > 0.0F ? major_px : 0.0F;
    const auto safe_minor = std::isfinite(minor_px) && minor_px > 0.0F ? minor_px : 0.0F;
    if (safe_major <= 0.0F && safe_minor <= 0.0F) {
      return {};
    }

    const auto clamped_major = std::min(safe_major > 0.0F ? safe_major : safe_minor, max_contact_axis_px);
    const auto clamped_minor = std::min(safe_minor > 0.0F ? safe_minor : safe_major, max_contact_axis_px);

    const auto angle = static_cast<float>(orientation_deg) * std::numbers::pi_v<float> / 180.0F;
    const auto minor_angle = angle + (std::numbers::pi_v<float> / 2.0F);
    const auto raw_width =
      std::abs(std::cos(angle) * clamped_major) +
      std::abs(std::cos(minor_angle) * clamped_minor);
    const auto raw_height =
      std::abs(std::sin(angle) * clamped_major) +
      std::abs(std::sin(minor_angle) * clamped_minor);

    const auto width = std::clamp(raw_width, 1.0F, max_contact_axis_px);
    const auto height = std::clamp(raw_height, 1.0F, max_contact_axis_px);

    touch_rect_t rect;
    rect.left = location.x - static_cast<std::int32_t>(std::floor(width / 2.0F));
    rect.right = location.x + static_cast<std::int32_t>(std::ceil(width / 2.0F));
    rect.top = location.y - static_cast<std::int32_t>(std::floor(height / 2.0F));
    rect.bottom = location.y + static_cast<std::int32_t>(std::ceil(height / 2.0F));
    return {.rect = rect, .valid = true};
  }

  /**
   * @brief Tracks active Windows synthetic touch contacts and enforces Win32 frame invariants.
   *
   * Guarantees:
   * - At most one contact per emitted frame carries `POINTER_FLAG_PRIMARY`.
   * - `POINTER_FLAG_CONFIDENCE` is set on every non-canceled frame and cleared on canceled frames.
   * - Periodic keepalive frames always carry `POINTER_FLAG_UPDATE` (never bare `INRANGE | INCONTACT`).
   * - Non-target contacts in multi-touch frames carry `POINTER_FLAG_UPDATE`, never stale edge flags.
   * - Releasing or canceling the primary contact clears `primary_pointer_id_` after the frame is built.
   */
  class touch_state_machine {
  public:
    /**
     * @brief Apply an incoming touch event and produce the corresponding Win32 frame.
     *
     * @param sample Incoming touch sample.
     * @return Frame to pass to InjectSyntheticPointerInput (empty when no injection is needed).
     */
    [[nodiscard]] touch_frame_t apply_event(const touch_sample_t &sample) noexcept {
      if (sample.kind == touch_event_kind_e::cancel_all) {
        return apply_cancel_all();
      }
      if (sample.pointer_id < 0) {
        return {};
      }

      switch (sample.kind) {
        case touch_event_kind_e::hover:
          return apply_active_event(sample, false);
        case touch_event_kind_e::down:
        case touch_event_kind_e::move:
          return apply_active_event(sample, true);
        case touch_event_kind_e::up:
          return apply_release_event(sample.pointer_id, release_mode_e::up);
        case touch_event_kind_e::cancel:
          return apply_release_event(sample.pointer_id, release_mode_e::cancel);
        case touch_event_kind_e::hover_leave:
          return apply_release_event(sample.pointer_id, release_mode_e::hover_leave);
        case touch_event_kind_e::cancel_all:
          return apply_cancel_all();
      }
      return {};
    }

    /**
     * @brief Build a 50ms keepalive refresh frame for all active contacts.
     *
     * Every active contact receives `POINTER_FLAG_INRANGE | POINTER_FLAG_UPDATE | POINTER_FLAG_CONFIDENCE`,
     * plus `POINTER_FLAG_INCONTACT` if touching and `POINTER_FLAG_PRIMARY` only for the primary contact.
     *
     * @return Refresh frame, or an empty frame when no contacts are active.
     */
    [[nodiscard]] touch_frame_t build_keepalive_frame() const noexcept {
      touch_frame_t frame;
      if (active_count_ == 0U) {
        return frame;
      }

      for (std::size_t index = 0; index < active_count_; ++index) {
        const auto &slot = contacts_[index];
        auto entry = slot.last_frame;
        entry.pointer_flags = flag_inrange | flag_update | flag_confidence;
        if (slot.touching) {
          entry.pointer_flags |= flag_incontact;
        }
        frame.contacts[index] = entry;
      }
      frame.count = active_count_;
      apply_single_primary(frame);
      return frame;
    }

    /**
     * @brief Return the number of currently tracked active contacts.
     *
     * @return Active contact count.
     */
    [[nodiscard]] std::size_t active_count() const noexcept {
      return active_count_;
    }

    /**
     * @brief Return the active primary contact ID, if one is designated.
     *
     * @return Primary pointer ID or std::nullopt.
     */
    [[nodiscard]] std::optional<std::int32_t> primary_pointer_id() const noexcept {
      return primary_pointer_id_;
    }

    /**
     * @brief Return whether a contact ID is currently tracked as active.
     *
     * @param pointer_id Contact identifier to check.
     * @return True when present.
     */
    [[nodiscard]] bool has_contact(std::int32_t pointer_id) const noexcept {
      return find_slot(pointer_id).has_value();
    }

    /**
     * @brief Clear all tracked contacts and primary designation without building a frame.
     */
    void reset() noexcept {
      contacts_ = {};
      active_count_ = 0U;
      primary_pointer_id_.reset();
      gesture_active_ = false;
    }

  private:
    enum class release_mode_e {
      up,
      cancel,
      hover_leave,
    };

    struct contact_slot_t {
      std::int32_t pointer_id = 0;
      bool touching = false;
      touch_contact_frame_t last_frame {};
    };

    [[nodiscard]] std::optional<std::size_t> find_slot(std::int32_t pointer_id) const noexcept {
      for (std::size_t index = 0; index < active_count_; ++index) {
        if (contacts_[index].pointer_id == pointer_id) {
          return index;
        }
      }
      return std::nullopt;
    }

    void erase_slot(std::size_t slot) noexcept {
      const auto erased_id = contacts_[slot].pointer_id;
      for (std::size_t index = slot; index + 1U < active_count_; ++index) {
        contacts_[index] = contacts_[index + 1U];
      }
      contacts_[active_count_ - 1U] = {};
      --active_count_;
      if (primary_pointer_id_.has_value() && *primary_pointer_id_ == erased_id) {
        primary_pointer_id_.reset();
      }
      if (active_count_ == 0U) {
        gesture_active_ = false;
      }
    }

    void apply_single_primary(touch_frame_t &frame) const noexcept {
      bool primary_assigned = false;
      for (std::size_t index = 0; index < frame.count; ++index) {
        auto &flags = frame.contacts[index].pointer_flags;
        flags &= ~flag_primary;
        if (!primary_assigned && primary_pointer_id_.has_value() && frame.contacts[index].pointer_id == *primary_pointer_id_) {
          flags |= flag_primary;
          primary_assigned = true;
        }
      }
    }

    [[nodiscard]] touch_frame_t apply_active_event(const touch_sample_t &sample, bool touching) noexcept {
      auto slot_index = find_slot(sample.pointer_id);
      if (!slot_index.has_value()) {
        if (active_count_ >= max_contacts) {
          return {};
        }
        slot_index = active_count_++;
        contacts_[*slot_index] = contact_slot_t {.pointer_id = sample.pointer_id, .touching = false};
      }

      auto &target = contacts_[*slot_index];
      const bool was_touching = target.touching;
      const bool is_down_transition = touching && !was_touching;

      if (is_down_transition) {
        if (!gesture_active_) {
          primary_pointer_id_ = sample.pointer_id;
          gesture_active_ = true;
        }
      }

      touch_contact_frame_t entry;
      entry.pointer_id = sample.pointer_id;
      entry.pixel_location = compute_pixel_location(sample.viewport, sample.x, sample.y);
      entry.pointer_flags = flag_inrange | flag_confidence;
      if (touching) {
        entry.pointer_flags |= flag_incontact;
        entry.pointer_flags |= is_down_transition ? flag_down : flag_update;
      } else {
        entry.pointer_flags |= flag_update;
      }

      entry.touch_mask = touch_mask_none;
      if (touching) {
        const auto safe_pressure = clamp_finite(sample.pressure, 0.0F, 1.0F);
        if (safe_pressure > 0.0F) {
          entry.touch_mask |= touch_mask_pressure;
          entry.pressure = static_cast<std::uint32_t>(std::lround(safe_pressure * 1024.0F));
        }

        const auto area = compute_contact_area(
          entry.pixel_location,
          sample.contact_major_px,
          sample.contact_minor_px,
          sample.orientation_deg
        );
        if (area.valid) {
          entry.touch_mask |= touch_mask_contactarea;
          entry.contact_rect = area.rect;
        }
      }

      if (sample.orientation_deg != 0) {
        entry.touch_mask |= touch_mask_orientation;
        entry.orientation = normalize_orientation_deg(sample.orientation_deg);
      }

      target.touching = touching;
      target.last_frame = entry;
      // Clear edge flags from cached state so subsequent frames always start cleanly.
      target.last_frame.pointer_flags = flag_inrange | flag_update | flag_confidence | (touching ? flag_incontact : flag_none);

      touch_frame_t frame;
      for (std::size_t index = 0; index < active_count_; ++index) {
        if (index == *slot_index) {
          frame.contacts[index] = entry;
        } else {
          auto other = contacts_[index].last_frame;
          other.pointer_flags = flag_inrange | flag_update | flag_confidence | (contacts_[index].touching ? flag_incontact : flag_none);
          frame.contacts[index] = other;
        }
      }
      frame.count = active_count_;
      apply_single_primary(frame);
      return frame;
    }

    [[nodiscard]] touch_frame_t apply_release_event(std::int32_t pointer_id, release_mode_e mode) noexcept {
      const auto slot_index = find_slot(pointer_id);
      if (!slot_index.has_value()) {
        return {};
      }

      touch_frame_t frame;
      for (std::size_t index = 0; index < active_count_; ++index) {
        auto entry = contacts_[index].last_frame;
        if (index == *slot_index) {
          const bool was_touching = contacts_[index].touching;
          switch (mode) {
            case release_mode_e::up:
              entry.pointer_flags = (was_touching ? flag_up : flag_update) | flag_confidence;
              break;
            case release_mode_e::cancel:
              entry.pointer_flags = flag_canceled | (was_touching ? flag_up : flag_update);
              break;
            case release_mode_e::hover_leave:
              entry.pointer_flags = flag_update | flag_confidence;
              break;
          }
        } else {
          entry.pointer_flags = flag_inrange | flag_update | flag_confidence | (contacts_[index].touching ? flag_incontact : flag_none);
        }
        frame.contacts[index] = entry;
      }
      frame.count = active_count_;
      apply_single_primary(frame);

      erase_slot(*slot_index);
      return frame;
    }

    [[nodiscard]] touch_frame_t apply_cancel_all() noexcept {
      touch_frame_t frame;
      if (active_count_ == 0U) {
        primary_pointer_id_.reset();
        return frame;
      }

      for (std::size_t index = 0; index < active_count_; ++index) {
        auto entry = contacts_[index].last_frame;
        entry.pointer_flags = flag_canceled | (contacts_[index].touching ? flag_up : flag_update);
        frame.contacts[index] = entry;
      }
      frame.count = active_count_;
      apply_single_primary(frame);

      reset();
      return frame;
    }

    std::array<contact_slot_t, max_contacts> contacts_ {};
    std::size_t active_count_ = 0U;
    std::optional<std::int32_t> primary_pointer_id_ {};
    bool gesture_active_ = false;
  };

  /**
   * @brief Rate-limits repeated warning logs for failing injection calls.
   */
  class failure_log_limiter {
  public:
    using clock_t = std::chrono::steady_clock;  ///< Monotonic clock used for interval checks.

    /**
     * @brief Construct a limiter with the minimum spacing between emitted logs.
     *
     * @param interval Minimum delay between warning log messages.
     */
    explicit failure_log_limiter(std::chrono::milliseconds interval = default_failure_log_interval) noexcept:
        interval_ {interval} {}

    /**
     * @brief Record an injection failure and decide whether to emit a warning log.
     *
     * @param now Current monotonic timestamp.
     * @return Decision indicating whether to log and how many prior failures were suppressed.
     */
    [[nodiscard]] failure_log_decision_t record_failure(clock_t::time_point now) noexcept {
      if (!has_logged_ || (now - last_log_time_) >= interval_) {
        const auto suppressed = suppressed_count_;
        suppressed_count_ = 0U;
        last_log_time_ = now;
        has_logged_ = true;
        return {.should_log = true, .suppressed_count = suppressed};
      }

      ++suppressed_count_;
      return {.should_log = false, .suppressed_count = 0U};
    }

  private:
    std::chrono::milliseconds interval_;
    clock_t::time_point last_log_time_ {};
    bool has_logged_ = false;
    std::uint64_t suppressed_count_ = 0U;
  };

}  // namespace platf::windows::synthetic_touch_helpers
