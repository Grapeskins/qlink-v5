/**
 * @file src/platform/windows/synthetic_touch.cpp
 * @brief Definitions for SideLantern's Windows synthetic touchscreen backend.
 */

#ifdef _WIN32

  #ifndef DOXYGEN
    #if defined(WINVER) && WINVER < 0x0A00
      #undef WINVER
    #endif
    #ifndef WINVER
      #define WINVER 0x0A00
    #endif
    #if defined(_WIN32_WINNT) && _WIN32_WINNT < 0x0A00
      #undef _WIN32_WINNT
    #endif
    #ifndef _WIN32_WINNT
      #define _WIN32_WINNT 0x0A00
    #endif
    #if defined(NTDDI_VERSION) && NTDDI_VERSION < 0x0A000006
      #undef NTDDI_VERSION
    #endif
    #ifndef NTDDI_VERSION
      #define NTDDI_VERSION 0x0A000006
    #endif
  #endif

  // standard includes
  #include <algorithm>
  #include <array>
  #include <chrono>
  #include <condition_variable>
  #include <cstdint>
  #include <memory>
  #include <mutex>
  #include <optional>
  #include <string_view>
  #include <thread>

  // lib includes
  #ifndef NOMINMAX
    #define NOMINMAX
  #endif
  #ifndef WIN32_LEAN_AND_MEAN
    #define WIN32_LEAN_AND_MEAN
  #endif
  #include <windows.h>

extern "C" {
  #include <moonlight-common-c/src/Limelight.h>
}

  // local includes
  #include "src/logging.h"
  #include "src/platform/windows/synthetic_touch.h"
  #include "src/platform/windows/synthetic_touch_helpers.h"

namespace platf::windows {

  namespace helpers = synthetic_touch_helpers;

  static_assert(helpers::flag_inrange == POINTER_FLAG_INRANGE);
  static_assert(helpers::flag_incontact == POINTER_FLAG_INCONTACT);
  static_assert(helpers::flag_primary == POINTER_FLAG_PRIMARY);
  static_assert(helpers::flag_confidence == POINTER_FLAG_CONFIDENCE);
  static_assert(helpers::flag_canceled == POINTER_FLAG_CANCELED);
  static_assert(helpers::flag_down == POINTER_FLAG_DOWN);
  static_assert(helpers::flag_update == POINTER_FLAG_UPDATE);
  static_assert(helpers::flag_up == POINTER_FLAG_UP);
  static_assert(helpers::touch_mask_none == TOUCH_MASK_NONE);
  static_assert(helpers::touch_mask_contactarea == TOUCH_MASK_CONTACTAREA);
  static_assert(helpers::touch_mask_orientation == TOUCH_MASK_ORIENTATION);
  static_assert(helpers::touch_mask_pressure == TOUCH_MASK_PRESSURE);

  namespace {

    using create_fn_t = HSYNTHETICPOINTERDEVICE(WINAPI *)(POINTER_INPUT_TYPE, ULONG, POINTER_FEEDBACK_MODE);
    using inject_fn_t = BOOL(WINAPI *)(HSYNTHETICPOINTERDEVICE, const POINTER_TYPE_INFO *, UINT32);
    using destroy_fn_t = VOID(WINAPI *)(HSYNTHETICPOINTERDEVICE);

    /**
     * @brief Dynamically resolved user32 synthetic pointer functions.
     */
    struct synthetic_pointer_api_t {
      create_fn_t create = nullptr;  ///< CreateSyntheticPointerDevice pointer.
      inject_fn_t inject = nullptr;  ///< InjectSyntheticPointerInput pointer.
      destroy_fn_t destroy = nullptr;  ///< DestroySyntheticPointerDevice pointer.

      /**
       * @brief Return whether all required API functions were resolved.
       *
       * @return True when usable.
       */
      [[nodiscard]] bool available() const noexcept {
        return create != nullptr && inject != nullptr && destroy != nullptr;
      }
    };

    /**
     * @brief Load a typed function symbol from a module handle.
     *
     * @tparam Fn Function pointer type.
     * @param module Loaded module handle.
     * @param name Exported symbol name.
     * @return Resolved function pointer, or nullptr when unavailable.
     */
    template<typename Fn>
    Fn load_user32_fn(HMODULE module, const char *name) noexcept {
      // NOLINTNEXTLINE(cppcoreguidelines-pro-type-reinterpret-cast)
      return reinterpret_cast<Fn>(::GetProcAddress(module, name));
    }

    /**
     * @brief Resolve the user32 synthetic pointer entry points once.
     *
     * @return Function table (empty if Windows version predates 1809).
     */
    const synthetic_pointer_api_t &load_synthetic_pointer_api() noexcept {
      static const synthetic_pointer_api_t api = []() noexcept {
        synthetic_pointer_api_t loaded;
        HMODULE user32 = ::GetModuleHandleW(L"user32.dll");
        if (!user32) {
          user32 = ::LoadLibraryW(L"user32.dll");
        }
        if (!user32) {
          return loaded;
        }
        loaded.create = load_user32_fn<create_fn_t>(user32, "CreateSyntheticPointerDevice");
        loaded.inject = load_user32_fn<inject_fn_t>(user32, "InjectSyntheticPointerInput");
        loaded.destroy = load_user32_fn<destroy_fn_t>(user32, "DestroySyntheticPointerDevice");
        return loaded;
      }();
      return api;
    }

    /**
     * @brief Convert Moonlight rotation values into signed degrees.
     *
     * @param rotation Rotation from Moonlight packet (0..360 or LI_ROT_UNKNOWN).
     * @return Signed orientation angle in degrees.
     */
    int touch_orientation_deg(std::uint16_t rotation) noexcept {
      if (rotation == LI_ROT_UNKNOWN) {
        return 0;
      }

      auto adjusted = static_cast<int>(rotation);
      if (adjusted > 90 && adjusted < 270) {
        adjusted = 180 - adjusted;
      }
      if (adjusted > 90) {
        adjusted -= 360;
      } else if (adjusted < -90) {
        adjusted += 360;
      }
      return adjusted;
    }

    /**
     * @brief Resolve target monitor bounds, falling back to the virtual screen when empty.
     *
     * @param touch_port Viewport supplied by Sunshine's input pipeline.
     * @return Valid pixel-space viewport.
     */
    helpers::touch_viewport_t resolve_viewport(const touch_port_t &touch_port) noexcept {
      if (touch_port.width > 0 && touch_port.height > 0) {
        return {
          .offset_x = touch_port.offset_x,
          .offset_y = touch_port.offset_y,
          .width = touch_port.width,
          .height = touch_port.height,
        };
      }

      return {
        .offset_x = ::GetSystemMetrics(SM_XVIRTUALSCREEN),
        .offset_y = ::GetSystemMetrics(SM_YVIRTUALSCREEN),
        .width = std::max(1, ::GetSystemMetrics(SM_CXVIRTUALSCREEN)),
        .height = std::max(1, ::GetSystemMetrics(SM_CYVIRTUALSCREEN)),
      };
    }

    /**
     * @brief Convert a platform-independent frame into Win32 POINTER_TYPE_INFO entries.
     *
     * @param frame Abstract contact frame produced by touch_state_machine.
     * @param out Destination array for Win32 API injection.
     */
    void serialize_frame(
      const helpers::touch_frame_t &frame,
      std::array<POINTER_TYPE_INFO, helpers::max_contacts> &out
    ) noexcept {
      out = {};
      for (std::size_t index = 0; index < frame.count; ++index) {
        const auto &src = frame.contacts[index];
        auto &dst = out[index];
        dst.type = PT_TOUCH;
        auto &touch_info = dst.touchInfo;
        auto &pointer_info = touch_info.pointerInfo;
        pointer_info.pointerType = PT_TOUCH;
        pointer_info.pointerId = static_cast<UINT32>(src.pointer_id);
        pointer_info.pointerFlags = src.pointer_flags;
        pointer_info.ptPixelLocation.x = src.pixel_location.x;
        pointer_info.ptPixelLocation.y = src.pixel_location.y;
        touch_info.touchMask = src.touch_mask;
        touch_info.orientation = src.orientation;
        touch_info.pressure = src.pressure;
        if ((src.touch_mask & helpers::touch_mask_contactarea) != 0U) {
          touch_info.rcContact.left = src.contact_rect.left;
          touch_info.rcContact.top = src.contact_rect.top;
          touch_info.rcContact.right = src.contact_rect.right;
          touch_info.rcContact.bottom = src.contact_rect.bottom;
        }
      }
    }

    /**
     * @brief Map a Moonlight LI_TOUCH_EVENT_* constant to the helper enum.
     *
     * @param event_type Moonlight touch event type.
     * @return Corresponding helper transition kind, or std::nullopt when unsupported.
     */
    std::optional<helpers::touch_event_kind_e> map_event_kind(std::uint8_t event_type) noexcept {
      switch (event_type) {
        case LI_TOUCH_EVENT_HOVER:
          return helpers::touch_event_kind_e::hover;
        case LI_TOUCH_EVENT_DOWN:
          return helpers::touch_event_kind_e::down;
        case LI_TOUCH_EVENT_MOVE:
          return helpers::touch_event_kind_e::move;
        case LI_TOUCH_EVENT_UP:
          return helpers::touch_event_kind_e::up;
        case LI_TOUCH_EVENT_CANCEL:
          return helpers::touch_event_kind_e::cancel;
        case LI_TOUCH_EVENT_HOVER_LEAVE:
          return helpers::touch_event_kind_e::hover_leave;
        case LI_TOUCH_EVENT_CANCEL_ALL:
          return helpers::touch_event_kind_e::cancel_all;
        default:
          return std::nullopt;
      }
    }

  }  // namespace

  /**
   * @brief Private implementation owning the Win32 handle and keepalive thread.
   */
  struct synthetic_touch_device_t::impl_t {
    /**
     * @brief Initialize the implementation and start the 50ms keepalive thread.
     *
     * @param api_ref Resolved user32 synthetic pointer APIs.
     * @param device_handle Created HSYNTHETICPOINTERDEVICE handle.
     */
    impl_t(const synthetic_pointer_api_t &api_ref, HSYNTHETICPOINTERDEVICE device_handle):
        api {api_ref},
        device {device_handle} {
      repeat_thread = std::jthread {[this]() {
        std::unique_lock lock {mutex};
        while (!stop_requested && open) {
          wake_cv.wait_for(lock, helpers::keepalive_interval, [this] {
            return stop_requested || !open;
          });
          if (stop_requested || !open) {
            break;
          }

          const auto frame = state.build_keepalive_frame();
          if (frame.empty()) {
            continue;
          }
          static_cast<void>(inject_locked(frame, "refresh Windows synthetic touch contacts"));
        }
      }};
    }

    /**
     * @brief Wake and stop the keepalive thread, cancel active contacts, and destroy the device handle.
     */
    ~impl_t() {
      {
        std::lock_guard lock {mutex};
        stop_requested = true;
      }
      wake_cv.notify_all();
      if (repeat_thread.joinable()) {
        repeat_thread.join();
      }

      std::lock_guard lock {mutex};
      if (!open) {
        return;
      }
      cancel_all_locked();
      open = false;
      if (device) {
        api.destroy(device);
        device = nullptr;
      }
    }

    /**
     * @brief Inject a serialized frame while holding `mutex`, with rate-limited error logging.
     *
     * @param frame Frame to inject.
     * @param operation Human-readable operation description for warning logs.
     * @return True when Win32 reports success.
     */
    bool inject_locked(const helpers::touch_frame_t &frame, std::string_view operation) {
      if (!open || !device || frame.empty()) {
        return false;
      }

      std::array<POINTER_TYPE_INFO, helpers::max_contacts> native_inputs {};
      serialize_frame(frame, native_inputs);
      if (api.inject(device, native_inputs.data(), static_cast<UINT32>(frame.count)) != FALSE) {
        return true;
      }

      const auto error_code = ::GetLastError();
      const auto decision = log_limiter.record_failure(helpers::failure_log_limiter::clock_t::now());
      if (decision.should_log) {
        if (decision.suppressed_count > 0U) {
          BOOST_LOG(warning) << operation << " failed with Win32 error " << error_code
                             << " (" << decision.suppressed_count << " earlier failures suppressed)";
        } else {
          BOOST_LOG(warning) << operation << " failed with Win32 error " << error_code;
        }
      }
      return false;
    }

    /**
     * @brief Cancel every active contact while holding `mutex` and reset state unconditionally.
     */
    void cancel_all_locked() {
      const auto frame = state.apply_event({.kind = helpers::touch_event_kind_e::cancel_all});
      if (!frame.empty()) {
        static_cast<void>(inject_locked(frame, "cancel Windows synthetic touch contacts"));
      }
    }

    const synthetic_pointer_api_t &api;  ///< Resolved user32 function table.
    HSYNTHETICPOINTERDEVICE device = nullptr;  ///< Owned Win32 synthetic pointer device handle.
    std::mutex mutex;  ///< Serializes state transitions, injections, and keepalive refreshes.
    std::condition_variable wake_cv;  ///< Wakes the keepalive worker immediately during teardown.
    helpers::touch_state_machine state;  ///< Active contact state and frame builder.
    helpers::failure_log_limiter log_limiter;  ///< Rate limiter for injection failure warnings.
    bool open = true;  ///< Whether `device` is still valid.
    bool stop_requested = false;  ///< Signals the keepalive worker to exit promptly.
    std::jthread repeat_thread;  ///< 50ms keepalive refresh worker.
  };

  synthetic_touch_device_t::synthetic_touch_device_t(std::unique_ptr<impl_t> impl):
      impl_ {std::move(impl)} {}

  synthetic_touch_device_t::~synthetic_touch_device_t() = default;

  bool synthetic_touch_device_t::is_available() noexcept {
    return load_synthetic_pointer_api().available();
  }

  std::unique_ptr<synthetic_touch_device_t> synthetic_touch_device_t::create() {
    const auto &api = load_synthetic_pointer_api();
    if (!api.available()) {
      BOOST_LOG(warning) << "Windows synthetic pointer APIs are unavailable; native touch injection disabled";
      return nullptr;
    }

    const auto device = api.create(PT_TOUCH, static_cast<ULONG>(helpers::max_contacts), POINTER_FEEDBACK_DEFAULT);
    if (!device) {
      BOOST_LOG(warning) << "CreateSyntheticPointerDevice(PT_TOUCH) failed with Win32 error " << ::GetLastError();
      return nullptr;
    }

    return std::unique_ptr<synthetic_touch_device_t> {
      new synthetic_touch_device_t {std::make_unique<impl_t>(api, device)}
    };
  }

  void synthetic_touch_device_t::submit(const touch_port_t &touch_port, const touch_input_t &touch) {
    if (!impl_) {
      return;
    }

    const auto kind = map_event_kind(touch.eventType);
    if (!kind.has_value()) {
      return;
    }

    if (*kind == helpers::touch_event_kind_e::cancel_all) {
      cancel_all();
      return;
    }

    std::lock_guard lock {impl_->mutex};
    if (!impl_->open) {
      return;
    }

    const helpers::touch_sample_t sample {
      .kind = *kind,
      .pointer_id = static_cast<std::int32_t>(touch.pointerId),
      .viewport = resolve_viewport(touch_port),
      .x = touch.x,
      .y = touch.y,
      .pressure = touch.pressureOrDistance,
      .contact_major_px = touch.contactAreaMajor,
      .contact_minor_px = touch.contactAreaMinor,
      .orientation_deg = touch_orientation_deg(touch.rotation),
    };

    auto next_state = impl_->state;
    const auto frame = next_state.apply_event(sample);
    if (frame.empty()) {
      return;
    }

    const bool is_release =
      *kind == helpers::touch_event_kind_e::up ||
      *kind == helpers::touch_event_kind_e::cancel ||
      *kind == helpers::touch_event_kind_e::hover_leave;
    if (impl_->inject_locked(frame, "submit Windows synthetic touch contact") || is_release) {
      impl_->state = next_state;
    }
  }

  void synthetic_touch_device_t::cancel_all() {
    if (!impl_) {
      return;
    }

    std::lock_guard lock {impl_->mutex};
    if (!impl_->open) {
      return;
    }
    impl_->cancel_all_locked();
  }

}  // namespace platf::windows

#endif
