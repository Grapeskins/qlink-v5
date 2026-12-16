/**
 * @file src/platform/macos/lock_screen.mm
 * @brief Definitions for macOS lock-screen detection and display wake before stream capture.
 */

// standard includes
#include <algorithm>
#include <chrono>
#include <mutex>
#include <thread>

// platform includes
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CGDirectDisplay.h>
#include <CoreGraphics/CGDisplayConfiguration.h>
#include <CoreGraphics/CGSession.h>
#include <IOKit/pwr_mgt/IOPMLib.h>

// local includes
#include "lock_screen.h"
#include "src/logging.h"
#include "src/utility.h"

namespace platf::macos::lock_screen {
  namespace {
#ifdef SUNSHINE_TESTS
    std::mutex &test_wake_options_mutex() {
      static std::mutex mutex;
      return mutex;
    }

    std::optional<wake_options_t> &test_wake_options_storage() {
      static std::optional<wake_options_t> options;
      return options;
    }
#endif
  }  // namespace

  bool is_screen_locked() {
    CFDictionaryRef session = CGSessionCopyCurrentDictionary();
    if (!session) {
      return false;
    }
    auto release_guard = util::fail_guard([&]() {
      CFRelease(session);
    });
    const void *value = CFDictionaryGetValue(session, CFSTR("CGSSessionScreenIsLocked"));
    if (!value || CFGetTypeID(value) != CFBooleanGetTypeID()) {
      return false;
    }
    return CFBooleanGetValue(static_cast<CFBooleanRef>(value));
  }

  bool is_display_asleep() {
    const CGDirectDisplayID main_display = CGMainDisplayID();
    if (main_display == kCGNullDirectDisplay) {
      return false;
    }
    return CGDisplayIsAsleep(main_display) != 0;
  }

  std::string main_online_display_name() {
    const CGDirectDisplayID main_display = CGMainDisplayID();
    if (main_display == kCGNullDirectDisplay || CGDisplayIsOnline(main_display) == 0) {
      return {};
    }
    return std::to_string(main_display);
  }

  void wake_display() {
    static std::mutex wake_mutex;
    static IOPMAssertionID assertion_id = kIOPMNullAssertionID;
    std::lock_guard lock {wake_mutex};
    const IOReturn rc = IOPMAssertionDeclareUserActivity(
      CFSTR("SideLantern remote display wake"),
      kIOPMUserActiveLocal,
      &assertion_id
    );
    if (rc != kIOReturnSuccess) {
      BOOST_LOG(warning) << "IOPMAssertionDeclareUserActivity failed with status " << rc;
    }
  }

  bool wake_display_and_wait(const wake_options_t &options) {
    const auto trigger_wake = [&]() {
      if (options.wake_display_fn) {
        options.wake_display_fn();
      } else {
        wake_display();
      }
    };
    const auto query_asleep = [&]() -> bool {
      return options.is_display_asleep_fn ? options.is_display_asleep_fn() : is_display_asleep();
    };

    trigger_wake();
    if (!query_asleep()) {
      return true;
    }

    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(std::max(0, options.timeout_ms));
    const auto poll_interval = std::chrono::milliseconds(std::max(1, options.poll_interval_ms));
    while (true) {
      if (!query_asleep()) {
        return true;
      }
      const auto now = std::chrono::steady_clock::now();
      if (now >= deadline) {
        BOOST_LOG(warning) << "macOS display remained asleep past wake wait timeout";
        return false;
      }
      const auto remaining = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now);
      std::this_thread::sleep_for(std::min(poll_interval, remaining));
    }
  }

#ifdef SUNSHINE_TESTS
  namespace test_support {
    void set_default_wake_options(std::optional<wake_options_t> options) {
      std::lock_guard lock {test_wake_options_mutex()};
      test_wake_options_storage() = std::move(options);
    }

    wake_options_t active_wake_options() {
      std::lock_guard lock {test_wake_options_mutex()};
      if (test_wake_options_storage()) {
        return *test_wake_options_storage();
      }
      return {};
    }
  }  // namespace test_support
#endif
}  // namespace platf::macos::lock_screen
