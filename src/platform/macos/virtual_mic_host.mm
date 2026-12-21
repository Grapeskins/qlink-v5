/**
 * @file src/platform/macos/virtual_mic_host.mm
 * @brief macOS CoreAudio virtual microphone host integration and default-input recovery.
 */

// platform includes
#include <Block.h>
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>

// standard includes
#include <algorithm>
#include <cstdint>
#include <filesystem>
#include <fstream>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

// local includes
#include "src/logging.h"
#include "src/platform/common.h"
#include "src/platform/macos/virtual_mic/protocol.h"
#include "src/platform/macos/virtual_mic_host.h"

namespace platf::macos::virtual_mic {
  using namespace std::literals;
  namespace proto = platf::macos::virtual_mic_proto;
  namespace fs = std::filesystem;

  namespace {
    fs::path restore_file_path() {
      return platf::appdata() / "virtual_mic_restore.txt";
    }

    std::optional<std::string> cfstring_to_utf8(CFStringRef str) {
      if (!str) {
        return std::nullopt;
      }
      const char *direct = CFStringGetCStringPtr(str, kCFStringEncodingUTF8);
      if (direct) {
        return std::string {direct};
      }
      const CFIndex len = CFStringGetLength(str);
      const CFIndex max_bytes = CFStringGetMaximumSizeForEncoding(len, kCFStringEncodingUTF8) + 1;
      if (max_bytes <= 1) {
        return std::string {};
      }
      std::string buf(static_cast<std::size_t>(max_bytes), '\0');
      if (!CFStringGetCString(str, buf.data(), max_bytes, kCFStringEncodingUTF8)) {
        return std::nullopt;
      }
      buf.resize(std::strlen(buf.c_str()));
      return buf;
    }

    std::optional<std::string> get_device_uid(AudioDeviceID device_id) {
      if (device_id == kAudioObjectUnknown) {
        return std::nullopt;
      }
      const AudioObjectPropertyAddress addr {
        kAudioDevicePropertyDeviceUID,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
      };
      CFStringRef uid = nullptr;
      UInt32 size = sizeof(uid);
      if (AudioObjectGetPropertyData(device_id, &addr, 0, nullptr, &size, &uid) != noErr || !uid) {
        return std::nullopt;
      }
      auto result = cfstring_to_utf8(uid);
      CFRelease(uid);
      return result;
    }

    AudioDeviceID find_device_by_uid(std::string_view target_uid) {
      if (target_uid.empty()) {
        return kAudioObjectUnknown;
      }

      const AudioObjectPropertyAddress devices_addr {
        kAudioHardwarePropertyDevices,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
      };
      UInt32 size = 0;
      if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &devices_addr, 0, nullptr, &size) != noErr || size == 0) {
        return kAudioObjectUnknown;
      }

      std::vector<AudioDeviceID> devices(size / sizeof(AudioDeviceID));
      if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &devices_addr, 0, nullptr, &size, devices.data()) != noErr) {
        return kAudioObjectUnknown;
      }
      devices.resize(size / sizeof(AudioDeviceID));

      for (const AudioDeviceID dev : devices) {
        if (const auto uid = get_device_uid(dev); uid && *uid == target_uid) {
          return dev;
        }
      }
      return kAudioObjectUnknown;
    }

    AudioDeviceID get_default_input_device() {
      const AudioObjectPropertyAddress addr {
        kAudioHardwarePropertyDefaultInputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
      };
      AudioDeviceID dev = kAudioObjectUnknown;
      UInt32 size = sizeof(dev);
      if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, nullptr, &size, &dev) != noErr) {
        return kAudioObjectUnknown;
      }
      return dev;
    }

    bool set_default_input_device(AudioDeviceID dev) {
      if (dev == kAudioObjectUnknown) {
        return false;
      }
      const AudioObjectPropertyAddress addr {
        kAudioHardwarePropertyDefaultInputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
      };
      const OSStatus status = AudioObjectSetPropertyData(kAudioObjectSystemObject, &addr, 0, nullptr, sizeof(dev), &dev);
      return status == noErr;
    }

    bool is_device_running_somewhere(AudioDeviceID dev) {
      if (dev == kAudioObjectUnknown) {
        return false;
      }
      const AudioObjectPropertyAddress addr {
        kAudioDevicePropertyDeviceIsRunningSomewhere,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
      };
      UInt32 running = 0;
      UInt32 size = sizeof(running);
      if (AudioObjectGetPropertyData(dev, &addr, 0, nullptr, &size, &running) != noErr) {
        return false;
      }
      return running != 0;
    }

    bool write_restore_uid(std::string_view uid) {
      const auto path = restore_file_path();
      std::error_code ec;
      fs::create_directories(path.parent_path(), ec);
      const auto tmp = fs::path {path.string() + ".tmp"};
      {
        std::ofstream out(tmp, std::ios::trunc);
        if (!out.good()) {
          return false;
        }
        out << uid << '\n';
        if (!out.good()) {
          return false;
        }
      }
      fs::rename(tmp, path, ec);
      if (ec) {
        fs::remove(tmp, ec);
        return false;
      }
      return true;
    }

    std::optional<std::string> read_restore_uid() {
      const auto path = restore_file_path();
      std::error_code ec;
      if (!fs::exists(path, ec)) {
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

    void remove_restore_file() {
      std::error_code ec;
      fs::remove(restore_file_path(), ec);
    }

    /**
     * @brief Shared state guarded across CoreAudio property listener callbacks and mic_relay calls.
     */
    struct sink_state_t {
      std::mutex mutex;
      AudioDeviceID cached_device_id {kAudioObjectUnknown};
      AudioDeviceID listened_device_id {kAudioObjectUnknown};
      dispatch_queue_t listener_queue {nullptr};
      AudioObjectPropertyListenerBlock listener_block {nullptr};
      mic_relay::virtual_mic_sink::demand_callback_t demand_callback;
      bool last_running {false};
      bool routing_active {false};

      sink_state_t() {
        listener_queue = dispatch_queue_create("com.sidelantern.virtualmic.listener", DISPATCH_QUEUE_SERIAL);
      }

      ~sink_state_t() {
        if (listener_block) {
          Block_release(listener_block);
          listener_block = nullptr;
        }
        if (listener_queue) {
          dispatch_release(listener_queue);
          listener_queue = nullptr;
        }
      }
    };

    class macos_virtual_mic_sink final: public mic_relay::virtual_mic_sink {
    public:
      macos_virtual_mic_sink():
          state_(std::make_shared<sink_state_t>()) {
      }

      ~macos_virtual_mic_sink() override {
        detach_listener();
      }

      [[nodiscard]] bool is_driver_ready() const override {
        return find_device_by_uid(proto::DEVICE_UID) != kAudioObjectUnknown;
      }

      [[nodiscard]] bool supports_auto_trigger() const override {
        return true;
      }

      bool on_stream_started() override {
        recover_default_input_device();

        const AudioDeviceID vmic_id = find_device_by_uid(proto::DEVICE_UID);
        if (vmic_id == kAudioObjectUnknown) {
          std::lock_guard lock {state_->mutex};
          state_->cached_device_id = kAudioObjectUnknown;
          state_->routing_active = false;
          return false;
        }

        const AudioDeviceID current_default = get_default_input_device();
        const auto current_uid = get_device_uid(current_default);
        if (current_uid && *current_uid != proto::DEVICE_UID) {
          if (write_restore_uid(*current_uid)) {
            if (set_default_input_device(vmic_id)) {
              BOOST_LOG(info) << "virtual_mic: switched default input device to SideLantern Virtual Mic (previous="sv << *current_uid << ")"sv;
            } else {
              BOOST_LOG(warning) << "virtual_mic: failed to switch default input device to SideLantern Virtual Mic"sv;
              remove_restore_file();
            }
          }
        }

        reset_device_buffer(vmic_id);
        attach_listener(vmic_id);
        return true;
      }

      void on_stream_stopped() override {
        detach_listener();
        AudioDeviceID dev = kAudioObjectUnknown;
        {
          std::lock_guard lock {state_->mutex};
          state_->routing_active = false;
          state_->last_running = false;
          dev = state_->cached_device_id;
        }
        if (dev != kAudioObjectUnknown) {
          reset_device_buffer(dev);
        }
        recover_default_input_device();
      }

      void push_pcm(const float *samples, std::size_t sample_count) override {
        if (!samples || sample_count == 0) {
          return;
        }

        AudioDeviceID dev = kAudioObjectUnknown;
        {
          std::lock_guard lock {state_->mutex};
          dev = state_->cached_device_id;
        }
        if (dev == kAudioObjectUnknown) {
          dev = find_device_by_uid(proto::DEVICE_UID);
          if (dev == kAudioObjectUnknown) {
            return;
          }
          std::lock_guard lock {state_->mutex};
          state_->cached_device_id = dev;
        }

        CFDataRef cf_data = CFDataCreate(
          kCFAllocatorDefault,
          reinterpret_cast<const UInt8 *>(samples),
          static_cast<CFIndex>(sample_count * sizeof(float))
        );
        if (!cf_data) {
          return;
        }

        const AudioObjectPropertyAddress addr {
          proto::PROP_PUSH_FRAMES,
          kAudioObjectPropertyScopeGlobal,
          kAudioObjectPropertyElementMain
        };
        CFPropertyListRef plist = cf_data;
        const OSStatus status = AudioObjectSetPropertyData(dev, &addr, 0, nullptr, sizeof(plist), &plist);
        CFRelease(cf_data);

        if (status == kAudioHardwareBadObjectError) {
          std::lock_guard lock {state_->mutex};
          state_->cached_device_id = kAudioObjectUnknown;
        }
      }

      void reset() override {
        AudioDeviceID dev = kAudioObjectUnknown;
        {
          std::lock_guard lock {state_->mutex};
          dev = state_->cached_device_id;
        }
        if (dev == kAudioObjectUnknown) {
          dev = find_device_by_uid(proto::DEVICE_UID);
        }
        if (dev != kAudioObjectUnknown) {
          reset_device_buffer(dev);
        }
      }

      void set_demand_callback(demand_callback_t callback) override {
        std::lock_guard lock {state_->mutex};
        state_->demand_callback = std::move(callback);
      }

    private:
      static void reset_device_buffer(AudioDeviceID dev) {
        if (dev == kAudioObjectUnknown) {
          return;
        }
        const AudioObjectPropertyAddress addr {
          proto::PROP_RESET_BUFFER,
          kAudioObjectPropertyScopeGlobal,
          kAudioObjectPropertyElementMain
        };
        CFPropertyListRef plist = kCFBooleanTrue;
        AudioObjectSetPropertyData(dev, &addr, 0, nullptr, sizeof(plist), &plist);
      }

      void attach_listener(AudioDeviceID dev) {
        detach_listener();

        demand_callback_t initial_cb;
        bool initial_running = false;
        {
          std::lock_guard lock {state_->mutex};
          state_->cached_device_id = dev;
          state_->listened_device_id = dev;
          state_->routing_active = true;

          std::weak_ptr<sink_state_t> weak_state = state_;
          state_->listener_block = Block_copy(^(UInt32, const AudioObjectPropertyAddress *) {
            const auto st = weak_state.lock();
            if (!st) {
              return;
            }
            demand_callback_t cb;
            bool running_now = false;
            bool changed = false;
            {
              std::lock_guard inner_lock {st->mutex};
              if (!st->routing_active || st->listened_device_id == kAudioObjectUnknown) {
                return;
              }
              running_now = is_device_running_somewhere(st->listened_device_id);
              if (running_now != st->last_running) {
                st->last_running = running_now;
                cb = st->demand_callback;
                changed = true;
              }
            }
            if (changed && cb) {
              cb(running_now);
            }
          });

          const AudioObjectPropertyAddress addr {
            kAudioDevicePropertyDeviceIsRunningSomewhere,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
          };
          const OSStatus status = AudioObjectAddPropertyListenerBlock(
            dev,
            &addr,
            state_->listener_queue,
            state_->listener_block
          );
          if (status != noErr) {
            BOOST_LOG(warning) << "virtual_mic: AudioObjectAddPropertyListenerBlock failed: "sv << status;
            Block_release(state_->listener_block);
            state_->listener_block = nullptr;
            state_->listened_device_id = kAudioObjectUnknown;
          }

          initial_running = is_device_running_somewhere(dev);
          state_->last_running = initial_running;
          if (initial_running) {
            initial_cb = state_->demand_callback;
          }
        }

        if (initial_running && initial_cb) {
          initial_cb(true);
        }
      }

      void detach_listener() {
        AudioDeviceID dev = kAudioObjectUnknown;
        AudioObjectPropertyListenerBlock block = nullptr;
        dispatch_queue_t queue = nullptr;
        {
          std::lock_guard lock {state_->mutex};
          dev = state_->listened_device_id;
          block = state_->listener_block;
          queue = state_->listener_queue;
          state_->listened_device_id = kAudioObjectUnknown;
          state_->listener_block = nullptr;
        }
        if (dev != kAudioObjectUnknown && block) {
          const AudioObjectPropertyAddress addr {
            kAudioDevicePropertyDeviceIsRunningSomewhere,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
          };
          AudioObjectRemovePropertyListenerBlock(dev, &addr, queue, block);
        }
        if (block) {
          Block_release(block);
        }
      }

      std::shared_ptr<sink_state_t> state_;
    };
  }  // namespace

  std::shared_ptr<mic_relay::virtual_mic_sink> make_sink() {
    return std::make_shared<macos_virtual_mic_sink>();
  }

  void recover_default_input_device() {
    const auto saved_uid = read_restore_uid();
    if (!saved_uid) {
      return;
    }

    const AudioDeviceID current_default = get_default_input_device();
    const auto current_uid = get_device_uid(current_default);
    if (current_uid && *current_uid == proto::DEVICE_UID) {
      const AudioDeviceID original_id = find_device_by_uid(*saved_uid);
      if (original_id != kAudioObjectUnknown && set_default_input_device(original_id)) {
        BOOST_LOG(info) << "virtual_mic: restored default input device to "sv << *saved_uid;
      } else {
        BOOST_LOG(warning) << "virtual_mic: could not restore saved default input device "sv << *saved_uid;
      }
    }
    remove_restore_file();
  }

}  // namespace platf::macos::virtual_mic
