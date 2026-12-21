/**
 * @file src/platform/windows/synthetic_touch.h
 * @brief Declarations for SideLantern's Windows synthetic touchscreen backend.
 */
#pragma once

#ifdef _WIN32

  // standard includes
  #include <memory>

  // local includes
  #include "src/platform/common.h"

namespace platf::windows {

  /**
   * @brief Per-client Windows synthetic touchscreen backed by user32 synthetic pointer APIs.
   *
   * Dynamically resolves `CreateSyntheticPointerDevice`, `InjectSyntheticPointerInput`,
   * and `DestroySyntheticPointerDevice` from `user32.dll` and maintains a 50ms keepalive
   * refresh thread that preserves `POINTER_FLAG_UPDATE`, `POINTER_FLAG_CONFIDENCE`, and
   * single-contact `POINTER_FLAG_PRIMARY` invariants.
   */
  class synthetic_touch_device_t {
  public:
    /**
     * @brief Return whether Windows synthetic pointer APIs are available on this system.
     *
     * @return True when user32 exposes the synthetic pointer entry points.
     */
    static bool is_available() noexcept;

    /**
     * @brief Create a Windows synthetic touchscreen device when supported by the OS.
     *
     * @return Owning pointer to the device, or nullptr when synthetic touch APIs are unavailable.
     */
    static std::unique_ptr<synthetic_touch_device_t> create();

    /**
     * @brief Destroy the device, stop the keepalive thread, and cancel active contacts.
     */
    ~synthetic_touch_device_t();

    synthetic_touch_device_t(const synthetic_touch_device_t &) = delete;
    synthetic_touch_device_t &operator=(const synthetic_touch_device_t &) = delete;
    synthetic_touch_device_t(synthetic_touch_device_t &&) = delete;
    synthetic_touch_device_t &operator=(synthetic_touch_device_t &&) = delete;

    /**
     * @brief Translate and inject a Moonlight touch event.
     *
     * @param touch_port Target monitor geometry in virtual-desktop coordinates.
     * @param touch Incoming touch event.
     */
    void submit(const touch_port_t &touch_port, const touch_input_t &touch);

    /**
     * @brief Cancel all currently active contacts and clear internal state.
     */
    void cancel_all();

  private:
    struct impl_t;

    explicit synthetic_touch_device_t(std::unique_ptr<impl_t> impl);

    std::unique_ptr<impl_t> impl_;
  };

}  // namespace platf::windows

#endif
