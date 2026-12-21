/**
 * @file src/platform/macos/virtual_display.mm
 * @brief Definitions for macOS CGVirtualDisplay management.
 */

// platform includes
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#include <IOKit/pwr_mgt/IOPMLib.h>

// standard includes
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <mutex>
#include <thread>
#include <vector>

// local includes
#include "src/logging.h"
#include "src/platform/macos/virtual_display.h"

/** @brief Private CoreGraphics descriptor used to configure a virtual display. */
@interface CGVirtualDisplayDescriptor: NSObject
@property (nonatomic, retain) dispatch_queue_t queue;  ///< Dispatch queue for display termination callbacks.
@property (nonatomic, copy) NSString *name;  ///< Display product name exposed to macOS.
@property (nonatomic) unsigned int maxPixelsWide;  ///< Maximum horizontal pixel count.
@property (nonatomic) unsigned int maxPixelsHigh;  ///< Maximum vertical pixel count.
@property (nonatomic) CGSize sizeInMillimeters;  ///< Reported physical panel dimensions.
@property (nonatomic) unsigned int serialNum;  ///< Virtual display serial number.
@property (nonatomic) unsigned int productID;  ///< Virtual display product identifier.
@property (nonatomic) unsigned int vendorID;  ///< Virtual display vendor identifier.
@property (nonatomic, copy) void (^terminationHandler)(id, id);  ///< Callback invoked if WindowServer destroys the display.
@property (nonatomic) CGPoint redPrimary;  ///< CIE chromaticity red primary.
@property (nonatomic) CGPoint greenPrimary;  ///< CIE chromaticity green primary.
@property (nonatomic) CGPoint bluePrimary;  ///< CIE chromaticity blue primary.
@property (nonatomic) CGPoint whitePoint;  ///< CIE chromaticity white point.
@end

/** @brief Private CoreGraphics mode entry attached to a virtual display. */
@interface CGVirtualDisplayMode: NSObject
@property (readonly, nonatomic) CGFloat refreshRate;  ///< Mode refresh rate in Hz.
@property (readonly, nonatomic) NSUInteger width;  ///< Mode width in pixels.
@property (readonly, nonatomic) NSUInteger height;  ///< Mode height in pixels.
- (instancetype)initWithWidth:(NSUInteger)width height:(NSUInteger)height refreshRate:(CGFloat)refreshRate;
@end

/** @brief Private CoreGraphics settings payload applied to a virtual display. */
@interface CGVirtualDisplaySettings: NSObject
@property (nonatomic) unsigned int hiDPI;  ///< Whether HiDPI scaling is requested.
@property (nonatomic, retain) NSArray<CGVirtualDisplayMode *> *modes;  ///< Available display modes, with the preferred mode first.
@end

/** @brief Private CoreGraphics userspace virtual display instance. */
@interface CGVirtualDisplay: NSObject
@property (readonly, nonatomic) CGDirectDisplayID displayID;  ///< Assigned CoreGraphics display identifier.
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

namespace platf::macos::virtual_display {
  using namespace std::literals;

  namespace {
    constexpr unsigned int MIN_VIRTUAL_WIDTH = 640;
    constexpr unsigned int MIN_VIRTUAL_HEIGHT = 480;
    constexpr unsigned int MAX_VIRTUAL_WIDTH = 3840;
    constexpr unsigned int MAX_VIRTUAL_HEIGHT = 2160;
    constexpr unsigned int MIN_VIRTUAL_REFRESH = 30;
    constexpr unsigned int MAX_VIRTUAL_REFRESH = 120;
    constexpr std::uint32_t VENDOR_ID = 0x534C;
    constexpr std::uint32_t PRODUCT_ID = 0x0001;
    constexpr std::uint32_t SERIAL_NUM = 0x0001;

    /** @brief Resolved private CoreGraphics classes, or nil if unavailable. */
    struct runtime_classes_t {
      Class descriptor {Nil};  ///< CGVirtualDisplayDescriptor class.
      Class settings {Nil};  ///< CGVirtualDisplaySettings class.
      Class mode {Nil};  ///< CGVirtualDisplayMode class.
      Class display {Nil};  ///< CGVirtualDisplay class.

      /** @brief Report whether all required classes exist in the Objective-C runtime. */
      [[nodiscard]] bool valid() const {
        return descriptor != Nil && settings != Nil && mode != Nil && display != Nil;
      }
    };

    /** @brief Global state for the single SideLantern-owned macOS virtual display. */
    struct manager_state_t {
      std::mutex op_mutex;  ///< Serializes public lifecycle transitions (`enable`, `update_mode`, `disable`).
      std::mutex mutex;  ///< Leaf mutex guarding state fields shared with WindowServer's `terminationHandler` and status queries.
      CGVirtualDisplay *display {nil};  ///< Retained CGVirtualDisplay instance while active.
      dispatch_queue_t queue {nullptr};  ///< Dedicated serial queue for WindowServer callbacks.
      std::uint32_t display_id {0};  ///< CoreGraphics ID of the active virtual display.
      std::optional<mode_t> current_mode;  ///< Last applied mode for fallback reporting.
      std::uint64_t generation {0};  ///< Monotonic generation protecting stale termination callbacks.
    };

    manager_state_t &state() {
      static auto *instance = new manager_state_t();
      return *instance;
    }

    runtime_classes_t load_classes() {
      return {
        .descriptor = NSClassFromString(@"CGVirtualDisplayDescriptor"),
        .settings = NSClassFromString(@"CGVirtualDisplaySettings"),
        .mode = NSClassFromString(@"CGVirtualDisplayMode"),
        .display = NSClassFromString(@"CGVirtualDisplay"),
      };
    }

    bool valid_mode(const mode_t &mode) {
      return mode.width >= MIN_VIRTUAL_WIDTH && mode.width <= MAX_VIRTUAL_WIDTH &&
             mode.height >= MIN_VIRTUAL_HEIGHT && mode.height <= MAX_VIRTUAL_HEIGHT &&
             (mode.width % 2U) == 0U && (mode.height % 2U) == 0U &&
             mode.refresh_rate >= MIN_VIRTUAL_REFRESH && mode.refresh_rate <= MAX_VIRTUAL_REFRESH;
    }

    std::optional<mode_t> read_active_cg_mode(std::uint32_t display_id, std::optional<unsigned int> fallback_refresh = std::nullopt) {
      if (display_id == 0 || !CGDisplayIsActive(display_id)) {
        return std::nullopt;
      }
      CGDisplayModeRef cg_mode = CGDisplayCopyDisplayMode(display_id);
      if (!cg_mode) {
        // While mirrored on macOS 27.2.1+, CGDisplayCopyDisplayMode can return nullptr even though
        // CGDisplayPixelsWide/High report the exact virtual resolution.
        const auto width = static_cast<unsigned int>(CGDisplayPixelsWide(display_id));
        const auto height = static_cast<unsigned int>(CGDisplayPixelsHigh(display_id));
        if (width == 0 || height == 0) {
          return std::nullopt;
        }
        return mode_t {width, height, fallback_refresh.value_or(DEFAULT_MODE.refresh_rate)};
      }
      auto width = static_cast<unsigned int>(CGDisplayModeGetPixelWidth(cg_mode));
      auto height = static_cast<unsigned int>(CGDisplayModeGetPixelHeight(cg_mode));
      if (width == 0 || height == 0) {
        width = static_cast<unsigned int>(CGDisplayModeGetWidth(cg_mode));
        height = static_cast<unsigned int>(CGDisplayModeGetHeight(cg_mode));
      }
      const double raw_rate = CGDisplayModeGetRefreshRate(cg_mode);
      CGDisplayModeRelease(cg_mode);
      if (width == 0 || height == 0) {
        return std::nullopt;
      }
      const auto refresh = raw_rate > 1.0 ? static_cast<unsigned int>(std::llround(raw_rate)) : fallback_refresh.value_or(DEFAULT_MODE.refresh_rate);
      return mode_t {width, height, refresh};
    }

    CGVirtualDisplaySettings *build_settings(const runtime_classes_t &classes, const mode_t &primary_mode) {
      NSMutableArray<CGVirtualDisplayMode *> *mode_list = [[NSMutableArray alloc] init];
      for (const auto &candidate : ordered_modes_for_primary(primary_mode)) {
        CGVirtualDisplayMode *item = [[classes.mode alloc]
          initWithWidth:candidate.width
                 height:candidate.height
            refreshRate:static_cast<CGFloat>(candidate.refresh_rate)];
        if (item) {
          [mode_list addObject:item];
          [item release];
        }
      }

      CGVirtualDisplaySettings *settings = [[classes.settings alloc] init];
      // Keep hiDPI disabled so CGVirtualDisplayMode dimensions map 1:1 to physical pixels
      // (up to maxPixelsWide x maxPixelsHigh) and ScreenCaptureKit captures crisp full-res frames
      // for 4K, ultrawide (3440x1440), and 16:10 (2560x1600) modes without half-res downscaling.
      settings.hiDPI = 0;
      settings.modes = mode_list;
      [mode_list release];
      return settings;
    }

    bool is_display_in_online_list(std::uint32_t display_id) {
      if (display_id == 0) {
        return false;
      }
      std::uint32_t count = 0;
      if (CGGetOnlineDisplayList(0, nullptr, &count) != kCGErrorSuccess || count == 0) {
        return false;
      }
      std::vector<CGDirectDisplayID> ids(count);
      if (CGGetOnlineDisplayList(count, ids.data(), &count) != kCGErrorSuccess || count == 0) {
        return false;
      }
      ids.resize(count);
      return std::ranges::find(ids, display_id) != ids.end();
    }

    bool wait_for_display_active(std::uint32_t display_id) {
      if (display_id == 0) {
        return false;
      }
      const auto deadline = std::chrono::steady_clock::now() + 2s;
      while (std::chrono::steady_clock::now() < deadline) {
        if (CGDisplayIsActive(display_id)) {
          return true;
        }
        std::this_thread::sleep_for(50ms);
      }
      return CGDisplayIsActive(display_id) != 0;
    }

    bool apply_cg_display_mode(std::uint32_t display_id, const mode_t &target) {
      if (const auto current = read_active_cg_mode(display_id); current && *current == target) {
        return true;
      }

      const auto deadline = std::chrono::steady_clock::now() + 1s;
      while (std::chrono::steady_clock::now() < deadline) {
        CFArrayRef modes_ref = CGDisplayCopyAllDisplayModes(display_id, nullptr);
        if (modes_ref) {
          CGDisplayModeRef match = nullptr;
          const CFIndex count = CFArrayGetCount(modes_ref);
          for (CFIndex i = 0; i < count; ++i) {
            auto candidate = static_cast<CGDisplayModeRef>(const_cast<void *>(CFArrayGetValueAtIndex(modes_ref, i)));
            if (!candidate) {
              continue;
            }
            auto w = static_cast<unsigned int>(CGDisplayModeGetPixelWidth(candidate));
            auto h = static_cast<unsigned int>(CGDisplayModeGetPixelHeight(candidate));
            if (w == 0 || h == 0) {
              w = static_cast<unsigned int>(CGDisplayModeGetWidth(candidate));
              h = static_cast<unsigned int>(CGDisplayModeGetHeight(candidate));
            }
            const double raw_rate = CGDisplayModeGetRefreshRate(candidate);
            const auto refresh = raw_rate > 1.0 ? static_cast<unsigned int>(std::llround(raw_rate)) : 60U;
            if (w == target.width && h == target.height && refresh == target.refresh_rate) {
              match = candidate;
              break;
            }
          }
          if (match) {
            const CGError err = CGDisplaySetDisplayMode(display_id, match, nullptr);
            CFRelease(modes_ref);
            if (err == kCGErrorSuccess) {
              // Wait briefly for CoreGraphics to publish the switched mode on macOS 27.2.1+.
              const auto confirm_deadline = std::chrono::steady_clock::now() + 500ms;
              while (std::chrono::steady_clock::now() < confirm_deadline) {
                if (const auto active = read_active_cg_mode(display_id, target.refresh_rate); active && active->width == target.width && active->height == target.height) {
                  return true;
                }
                std::this_thread::sleep_for(25ms);
              }
              return true;
            }
            BOOST_LOG(warning) << "CGDisplaySetDisplayMode failed for virtual display "sv << display_id << ": "sv << err;
            return false;
          }
          CFRelease(modes_ref);
        }
        std::this_thread::sleep_for(50ms);
      }
      // While mirrored, CGDisplayCopyDisplayMode/AllDisplayModes may be unavailable even though
      // CoreGraphics reports the exact pixel dimensions on the active virtual display.
      if (CGDisplayIsActive(display_id) && CGDisplayIsInMirrorSet(display_id)) {
        const auto width = static_cast<unsigned int>(CGDisplayPixelsWide(display_id));
        const auto height = static_cast<unsigned int>(CGDisplayPixelsHigh(display_id));
        if (width == target.width && height == target.height) {
          BOOST_LOG(debug) << "Mirrored virtual display "sv << display_id
                           << " reports matching pixel dimensions "sv << width << 'x' << height
                           << " without explicit CGDisplayMode switch."sv;
          return true;
        }
      }
      return false;
    }

    /**
     * @brief Tear down the active virtual display and wait for WindowServer removal.
     *
     * Caller must hold `state().op_mutex` and must NOT hold `state().mutex`.
     *
     * @return True after teardown completes.
     */
    bool disable_locked() {
      std::uint32_t old_id = 0;
      CGVirtualDisplay *old_display = nil;
      {
        std::lock_guard lock {state().mutex};
        ++state().generation;
        if (state().display) {
          old_id = state().display_id;
          old_display = state().display;
          state().display = nil;
          state().display_id = 0;
          state().current_mode.reset();
        }
      }

      if (old_display) {
        @autoreleasepool {
          [old_display release];
        }
        BOOST_LOG(info) << "Disabled macOS virtual display (CGDirectDisplayID="sv << old_id << ")"sv;
      }

      if (old_id != 0 && is_display_in_online_list(old_id)) {
        // Hold display-sleep prevention while polling async WindowServer teardown.
        // Check CGGetOnlineDisplayList instead of CGDisplayIsOnline because CGDisplayIsOnline
        // can stay non-zero for seconds after macOS 27.2.1 removes the virtual display.
        IOPMAssertionID assertion = kIOPMNullAssertionID;
        const IOReturn rc = IOPMAssertionCreateWithName(
          kIOPMAssertPreventUserIdleDisplaySleep,
          kIOPMAssertionLevelOn,
          CFSTR("SideLantern virtual display teardown"),
          &assertion
        );
        const auto start = std::chrono::steady_clock::now();
        const auto deadline = start + 2000ms;
        while (is_display_in_online_list(old_id) && std::chrono::steady_clock::now() < deadline) {
          std::this_thread::sleep_for(50ms);
        }
        const auto elapsed_ms = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - start).count();
        if (is_display_in_online_list(old_id)) {
          BOOST_LOG(warning) << "Timed out after "sv << elapsed_ms
                             << "ms waiting for macOS virtual display "sv << old_id << " to leave online display list."sv;
        } else {
          BOOST_LOG(debug) << "macOS virtual display "sv << old_id << " went offline in "sv << elapsed_ms << "ms."sv;
        }
        if (rc == kIOReturnSuccess && assertion != kIOPMNullAssertionID) {
          (void) IOPMAssertionRelease(assertion);
        }
      }
      return true;
    }
  }  // namespace

  bool is_available() {
    @autoreleasepool {
      return load_classes().valid();
    }
  }

  const std::vector<mode_t> &supported_modes() {
    static const std::vector<mode_t> presets {
      {1280, 720, 60},
      {1600, 900, 60},
      {1920, 1080, 60},
      {1920, 1080, 120},
      {1920, 1200, 60},
      {2388, 1668, 60},
      {2388, 1668, 120},
      {2560, 1440, 60},
      {2560, 1440, 120},
      {2560, 1600, 60},
      {2560, 1600, 120},
      {2732, 2048, 60},
      {2732, 2048, 120},
      {3440, 1440, 60},
      {3440, 1440, 120},
      {3840, 2160, 60},
      {3840, 2160, 120},
    };
    return presets;
  }

  std::optional<mode_t> sanitize_requested_mode(int width, int height, int refresh_rate) {
    if (width <= 0 || height <= 0) {
      return std::nullopt;
    }

    double scaled_width = static_cast<double>(width);
    double scaled_height = static_cast<double>(height);
    if (scaled_width > static_cast<double>(MAX_VIRTUAL_WIDTH) || scaled_height > static_cast<double>(MAX_VIRTUAL_HEIGHT)) {
      const double scale = std::min(
        static_cast<double>(MAX_VIRTUAL_WIDTH) / scaled_width,
        static_cast<double>(MAX_VIRTUAL_HEIGHT) / scaled_height
      );
      scaled_width = std::floor(scaled_width * scale);
      scaled_height = std::floor(scaled_height * scale);
    }

    const unsigned int even_width = static_cast<unsigned int>(scaled_width) & ~1U;
    const unsigned int even_height = static_cast<unsigned int>(scaled_height) & ~1U;
    const unsigned int clamped_refresh = refresh_rate > 0 ?
                                           std::clamp(static_cast<unsigned int>(refresh_rate), MIN_VIRTUAL_REFRESH, MAX_VIRTUAL_REFRESH) :
                                           DEFAULT_MODE.refresh_rate;

    const mode_t candidate {even_width, even_height, clamped_refresh};
    if (!valid_mode(candidate)) {
      return std::nullopt;
    }
    return candidate;
  }

  mode_t resolve_extend_mode(int width, int height, int refresh_rate, std::optional<mode_t> preferred_mode) {
    if (const auto sanitized = sanitize_requested_mode(width, height, refresh_rate)) {
      return *sanitized;
    }
    if (preferred_mode && valid_mode(*preferred_mode)) {
      return *preferred_mode;
    }
    return DEFAULT_MODE;
  }

  std::vector<mode_t> ordered_modes_for_primary(const mode_t &primary_mode) {
    std::vector<mode_t> ordered;
    const auto &presets = supported_modes();
    ordered.reserve(presets.size() + 1);
    ordered.push_back(primary_mode);
    for (const auto &preset : presets) {
      if (preset != primary_mode) {
        ordered.push_back(preset);
      }
    }
    return ordered;
  }

  status_t status() {
    status_t result;
    result.available = is_available();
    result.modes = supported_modes();

    std::lock_guard lock {state().mutex};
    if (state().display && state().display_id != 0) {
      result.enabled = true;
      result.display_id = state().display_id;
      const auto fallback_refresh = state().current_mode ? std::optional {state().current_mode->refresh_rate} : std::nullopt;
      result.current_mode = read_active_cg_mode(state().display_id, fallback_refresh).or_else([&] {
        return state().current_mode;
      });
    }
    return result;
  }

  std::optional<std::uint32_t> active_display_id() {
    std::lock_guard lock {state().mutex};
    if (!state().display || state().display_id == 0) {
      return std::nullopt;
    }
    return state().display_id;
  }

  bool enable(std::optional<mode_t> requested_mode) {
    const mode_t mode = requested_mode.value_or(DEFAULT_MODE);
    if (!valid_mode(mode)) {
      BOOST_LOG(warning) << "Rejected invalid macOS virtual display mode: "sv << mode.width << 'x' << mode.height << '@' << mode.refresh_rate;
      return false;
    }

    @autoreleasepool {
      const auto classes = load_classes();
      if (!classes.valid()) {
        BOOST_LOG(warning) << "CGVirtualDisplay runtime classes are unavailable on this macOS host."sv;
        return false;
      }

      std::lock_guard op_lock {state().op_mutex};
      std::uint32_t display_id {0};
      CGVirtualDisplay *failed_display = nil;
      {
        std::lock_guard lock {state().mutex};
        CGVirtualDisplaySettings *settings = build_settings(classes, mode);
        if (!settings) {
          return false;
        }

        if (state().display) {
          const BOOL applied = [state().display applySettings:settings];
          [settings release];
          if (!applied) {
            BOOST_LOG(error) << "Failed to update macOS virtual display settings."sv;
            return false;
          }
          state().current_mode = mode;
          display_id = state().display_id;
        } else {
          if (!state().queue) {
            state().queue = dispatch_queue_create("com.sidelantern.virtual-display", DISPATCH_QUEUE_SERIAL);
          }
          const std::uint64_t expected_generation = ++state().generation;

          CGVirtualDisplayDescriptor *descriptor = [[classes.descriptor alloc] init];
          descriptor.name = @"SideLantern Virtual Display";
          descriptor.maxPixelsWide = MAX_VIRTUAL_WIDTH;
          descriptor.maxPixelsHigh = MAX_VIRTUAL_HEIGHT;
          descriptor.sizeInMillimeters = CGSizeMake(597.0, 336.0);
          descriptor.serialNum = SERIAL_NUM;
          descriptor.productID = PRODUCT_ID;
          descriptor.vendorID = VENDOR_ID;
          descriptor.queue = state().queue;
          if ([descriptor respondsToSelector:@selector(setRedPrimary:)]) {
            descriptor.redPrimary = CGPointMake(0.64, 0.33);
            descriptor.greenPrimary = CGPointMake(0.30, 0.60);
            descriptor.bluePrimary = CGPointMake(0.15, 0.06);
            descriptor.whitePoint = CGPointMake(0.3127, 0.3290);
          }
          descriptor.terminationHandler = ^(id, id) {
            CGVirtualDisplay *terminated_display = nil;
            {
              std::lock_guard handler_lock {state().mutex};
              if (state().generation == expected_generation && state().display) {
                terminated_display = state().display;
                state().display = nil;
                state().display_id = 0;
                state().current_mode.reset();
              }
            }
            if (terminated_display) {
              @autoreleasepool {
                [terminated_display release];
              }
            }
          };

          CGVirtualDisplay *created = [[classes.display alloc] initWithDescriptor:descriptor];
          [descriptor release];
          if (!created) {
            [settings release];
            BOOST_LOG(error) << "Failed to instantiate macOS CGVirtualDisplay."sv;
            return false;
          }

          const BOOL applied = [created applySettings:settings];
          [settings release];
          if (!applied || created.displayID == 0) {
            failed_display = created;
            BOOST_LOG(error) << "Failed to apply initial settings to macOS CGVirtualDisplay."sv;
          } else {
            state().display = created;
            state().display_id = created.displayID;
            state().current_mode = mode;
            display_id = created.displayID;
          }
        }
      }
      if (failed_display) {
        [failed_display release];
        return false;
      }

      if (!wait_for_display_active(display_id)) {
        BOOST_LOG(error) << "Timed out waiting for macOS virtual display "sv << display_id << " to become active."sv;
        disable_locked();
        return false;
      }

      if (!apply_cg_display_mode(display_id, mode)) {
        BOOST_LOG(warning) << "Could not switch macOS virtual display "sv << display_id << " to "sv
                           << mode.width << 'x' << mode.height << '@' << mode.refresh_rate << "Hz."sv;
      }

      BOOST_LOG(info) << "macOS virtual display active (CGDirectDisplayID="sv << display_id << ", "sv
                      << mode.width << 'x' << mode.height << '@' << mode.refresh_rate << "Hz)"sv;
      return true;
    }
  }

  bool update_mode(mode_t requested_mode) {
    if (!valid_mode(requested_mode)) {
      BOOST_LOG(warning) << "Rejected invalid macOS virtual display mode update: "sv
                         << requested_mode.width << 'x' << requested_mode.height << '@' << requested_mode.refresh_rate;
      return false;
    }

    @autoreleasepool {
      const auto classes = load_classes();
      if (!classes.valid()) {
        return false;
      }

      std::lock_guard op_lock {state().op_mutex};
      std::uint32_t display_id {0};
      {
        std::lock_guard lock {state().mutex};
        if (!state().display || state().display_id == 0) {
          return false;
        }
        CGVirtualDisplaySettings *settings = build_settings(classes, requested_mode);
        if (!settings) {
          return false;
        }
        const BOOL applied = [state().display applySettings:settings];
        [settings release];
        if (!applied) {
          BOOST_LOG(warning) << "Failed to update active macOS virtual display settings."sv;
          return false;
        }
        state().current_mode = requested_mode;
        display_id = state().display_id;
      }

      if (!wait_for_display_active(display_id)) {
        BOOST_LOG(warning) << "Timed out waiting for macOS virtual display "sv << display_id
                           << " to remain active after mode update."sv;
        return false;
      }

      if (!apply_cg_display_mode(display_id, requested_mode)) {
        BOOST_LOG(warning) << "Could not switch macOS virtual display "sv << display_id << " to "sv
                           << requested_mode.width << 'x' << requested_mode.height << '@' << requested_mode.refresh_rate << "Hz."sv;
      }

      BOOST_LOG(info) << "Updated macOS virtual display mode (CGDirectDisplayID="sv << display_id << ", "sv
                      << requested_mode.width << 'x' << requested_mode.height << '@' << requested_mode.refresh_rate << "Hz)"sv;
      return true;
    }
  }

  bool disable() {
    std::lock_guard op_lock {state().op_mutex};
    return disable_locked();
  }
}  // namespace platf::macos::virtual_display
