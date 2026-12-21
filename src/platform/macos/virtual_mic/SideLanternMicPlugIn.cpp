/**
 * @file src/platform/macos/virtual_mic/SideLanternMicPlugIn.cpp
 * @brief Input-only CoreAudio AudioServerPlugIn exposing SideLantern Virtual Mic.
 */

// platform includes
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>

// standard includes
#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <mutex>

// local includes
#include "protocol.h"
#include "ring_buffer.h"

namespace {
  namespace proto = platf::macos::virtual_mic_proto;

  enum : AudioObjectID {
    kObjectID_PlugIn = kAudioObjectPlugInObject,
    kObjectID_Device = 2,
    kObjectID_Stream_Input = 3
  };

  constexpr std::size_t kMaxPushFramesPerCall = 48000;  // 1 second safety cap

  struct plugin_state_t {
    AudioServerPlugInHostRef host {nullptr};
    std::atomic<ULONG> ref_count {1};
    std::mutex io_mutex;
    std::mutex producer_mutex;  ///< Serializes CoreAudio property producers without touching real-time DoIOOperation.
    std::uint32_t io_client_count {0};
    std::atomic<bool> is_running {false};
    std::atomic<std::uint64_t> anchor_host_time {0};
    std::atomic<std::uint64_t> clock_seed {1};
    double host_ticks_per_period {0.0};
    proto::spsc_audio_ring_t<proto::RING_CAPACITY_FRAMES> ring;
  };

  plugin_state_t &state() {
    static auto *instance = new plugin_state_t();
    return *instance;
  }

  AudioStreamBasicDescription make_input_asbd() {
    AudioStreamBasicDescription asbd {};
    asbd.mSampleRate = proto::SAMPLE_RATE;
    asbd.mFormatID = kAudioFormatLinearPCM;
    asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    asbd.mBytesPerPacket = sizeof(float) * proto::CHANNELS;
    asbd.mFramesPerPacket = 1;
    asbd.mBytesPerFrame = sizeof(float) * proto::CHANNELS;
    asbd.mChannelsPerFrame = proto::CHANNELS;
    asbd.mBitsPerChannel = 32;
    return asbd;
  }

  bool is_input_or_global(AudioObjectPropertyScope scope) {
    return scope == kAudioObjectPropertyScopeGlobal || scope == kAudioObjectPropertyScopeInput;
  }

  const std::array<AudioServerPlugInCustomPropertyInfo, 3> kCustomProperties {{
    {proto::PROP_PUSH_FRAMES, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone},
    {proto::PROP_RESET_BUFFER, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone},
    {proto::PROP_STATS, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone},
  }};

  void add_cf_number_u64(CFMutableDictionaryRef dict, CFStringRef key, std::uint64_t value) {
    const auto signed_val = static_cast<std::int64_t>(value);
    CFNumberRef num = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &signed_val);
    if (num) {
      CFDictionarySetValue(dict, key, num);
      CFRelease(num);
    }
  }

  // Forward declarations for AudioServerPlugInDriverInterface vtable
  HRESULT STDMETHODCALLTYPE plugin_query_interface(void *inDriver, REFIID inUUID, LPVOID *outInterface);
  ULONG STDMETHODCALLTYPE plugin_add_ref(void *inDriver);
  ULONG STDMETHODCALLTYPE plugin_release(void *inDriver);
  OSStatus STDMETHODCALLTYPE plugin_initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
  OSStatus STDMETHODCALLTYPE plugin_create_device(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo *inClientInfo, AudioObjectID *outDeviceObjectID);
  OSStatus STDMETHODCALLTYPE plugin_destroy_device(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID);
  OSStatus STDMETHODCALLTYPE plugin_add_device_client(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo *inClientInfo);
  OSStatus STDMETHODCALLTYPE plugin_remove_device_client(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo *inClientInfo);
  OSStatus STDMETHODCALLTYPE plugin_perform_device_configuration_change(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo);
  OSStatus STDMETHODCALLTYPE plugin_abort_device_configuration_change(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo);
  Boolean STDMETHODCALLTYPE plugin_has_property(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress);
  OSStatus STDMETHODCALLTYPE plugin_is_property_settable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, Boolean *outIsSettable);
  OSStatus STDMETHODCALLTYPE plugin_get_property_data_size(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 *outDataSize);
  OSStatus STDMETHODCALLTYPE plugin_get_property_data(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize, UInt32 *outDataSize, void *outData);
  OSStatus STDMETHODCALLTYPE plugin_set_property_data(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize, const void *inData);
  OSStatus STDMETHODCALLTYPE plugin_start_io(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
  OSStatus STDMETHODCALLTYPE plugin_stop_io(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
  OSStatus STDMETHODCALLTYPE plugin_get_zero_time_stamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed);
  OSStatus STDMETHODCALLTYPE plugin_will_do_io_operation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean *outWillDo, Boolean *outWillDoInPlace);
  OSStatus STDMETHODCALLTYPE plugin_begin_io_operation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo);
  OSStatus STDMETHODCALLTYPE plugin_do_io_operation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo, void *ioMainBuffer, void *ioSecondaryBuffer);
  OSStatus STDMETHODCALLTYPE plugin_end_io_operation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo);

  AudioServerPlugInDriverInterface gDriverInterface {
    nullptr,
    plugin_query_interface,
    plugin_add_ref,
    plugin_release,
    plugin_initialize,
    plugin_create_device,
    plugin_destroy_device,
    plugin_add_device_client,
    plugin_remove_device_client,
    plugin_perform_device_configuration_change,
    plugin_abort_device_configuration_change,
    plugin_has_property,
    plugin_is_property_settable,
    plugin_get_property_data_size,
    plugin_get_property_data,
    plugin_set_property_data,
    plugin_start_io,
    plugin_stop_io,
    plugin_get_zero_time_stamp,
    plugin_will_do_io_operation,
    plugin_begin_io_operation,
    plugin_do_io_operation,
    plugin_end_io_operation
  };

  AudioServerPlugInDriverInterface *gDriverInterfacePtr = &gDriverInterface;

  HRESULT STDMETHODCALLTYPE plugin_query_interface(void *inDriver, REFIID inUUID, LPVOID *outInterface) {
    if (!outInterface) {
      return kAudioHardwareIllegalOperationError;
    }
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(kCFAllocatorDefault, inUUID);
    const bool matches = requested &&
                         (CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID));
    if (requested) {
      CFRelease(requested);
    }
    if (!matches) {
      *outInterface = nullptr;
      return E_NOINTERFACE;
    }
    plugin_add_ref(inDriver);
    *outInterface = &gDriverInterfacePtr;
    return S_OK;
  }

  ULONG STDMETHODCALLTYPE plugin_add_ref(void *) {
    return state().ref_count.fetch_add(1, std::memory_order_relaxed) + 1;
  }

  ULONG STDMETHODCALLTYPE plugin_release(void *) {
    const ULONG prev = state().ref_count.fetch_sub(1, std::memory_order_acq_rel);
    return prev > 0 ? prev - 1 : 0;
  }

  OSStatus STDMETHODCALLTYPE plugin_initialize(AudioServerPlugInDriverRef, AudioServerPlugInHostRef inHost) {
    auto &st = state();
    st.host = inHost;
    mach_timebase_info_data_t tb {};
    mach_timebase_info(&tb);
    const double ns_per_tick = tb.denom > 0 ? static_cast<double>(tb.numer) / static_cast<double>(tb.denom) : 1.0;
    const double ticks_per_sec = 1000000000.0 / ns_per_tick;
    st.host_ticks_per_period = (ticks_per_sec * static_cast<double>(proto::ZERO_TIMESTAMP_PERIOD)) / proto::SAMPLE_RATE;
    st.anchor_host_time.store(mach_absolute_time(), std::memory_order_relaxed);
    return kAudioHardwareNoError;
  }

  OSStatus STDMETHODCALLTYPE plugin_create_device(AudioServerPlugInDriverRef, CFDictionaryRef, const AudioServerPlugInClientInfo *, AudioObjectID *) {
    return kAudioHardwareUnsupportedOperationError;
  }

  OSStatus STDMETHODCALLTYPE plugin_destroy_device(AudioServerPlugInDriverRef, AudioObjectID) {
    return kAudioHardwareUnsupportedOperationError;
  }

  OSStatus STDMETHODCALLTYPE plugin_add_device_client(AudioServerPlugInDriverRef, AudioObjectID, const AudioServerPlugInClientInfo *) {
    return kAudioHardwareNoError;
  }

  OSStatus STDMETHODCALLTYPE plugin_remove_device_client(AudioServerPlugInDriverRef, AudioObjectID, const AudioServerPlugInClientInfo *) {
    return kAudioHardwareNoError;
  }

  OSStatus STDMETHODCALLTYPE plugin_perform_device_configuration_change(AudioServerPlugInDriverRef, AudioObjectID, UInt64, void *) {
    return kAudioHardwareNoError;
  }

  OSStatus STDMETHODCALLTYPE plugin_abort_device_configuration_change(AudioServerPlugInDriverRef, AudioObjectID, UInt64, void *) {
    return kAudioHardwareNoError;
  }

  Boolean STDMETHODCALLTYPE plugin_has_property(
    AudioServerPlugInDriverRef,
    AudioObjectID inObjectID,
    pid_t,
    const AudioObjectPropertyAddress *inAddress
  ) {
    if (!inAddress || inAddress->mElement != kAudioObjectPropertyElementMain) {
      return false;
    }

    if (inObjectID == kObjectID_PlugIn) {
      switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyManufacturer:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList:
        case kAudioPlugInPropertyTranslateUIDToDevice:
        case kAudioPlugInPropertyBoxList:
        case kAudioPlugInPropertyClockDeviceList:
        case kAudioPlugInPropertyResourceBundle:
          return inAddress->mScope == kAudioObjectPropertyScopeGlobal;
        default:
          return false;
      }
    }

    if (inObjectID == kObjectID_Device) {
      switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
        case kAudioObjectPropertyCustomPropertyInfoList:
        case kAudioDevicePropertyDeviceUID:
        case kAudioDevicePropertyModelUID:
        case kAudioDevicePropertyTransportType:
        case kAudioDevicePropertyRelatedDevices:
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyDeviceIsAlive:
        case kAudioDevicePropertyDeviceIsRunning:
        case kAudioDevicePropertyNominalSampleRate:
        case kAudioDevicePropertyAvailableNominalSampleRates:
        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertyZeroTimeStampPeriod:
        case kAudioDevicePropertyClockAlgorithm:
        case kAudioDevicePropertyClockIsStable:
          return is_input_or_global(inAddress->mScope);
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams:
        case kAudioObjectPropertyControlList:
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset:
          return true;
        case kAudioDevicePropertyPreferredChannelsForStereo:
        case kAudioDevicePropertyPreferredChannelLayout:
          return inAddress->mScope == kAudioObjectPropertyScopeInput;
        case proto::PROP_PUSH_FRAMES:
        case proto::PROP_RESET_BUFFER:
        case proto::PROP_STATS:
          return is_input_or_global(inAddress->mScope);
        default:
          return false;
      }
    }

    if (inObjectID == kObjectID_Stream_Input) {
      switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyTerminalType:
        case kAudioStreamPropertyStartingChannel:
        case kAudioStreamPropertyLatency:
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyPhysicalFormat:
        case kAudioStreamPropertyAvailablePhysicalFormats:
          return inAddress->mScope == kAudioObjectPropertyScopeGlobal;
        default:
          return false;
      }
    }

    return false;
  }

  OSStatus STDMETHODCALLTYPE plugin_is_property_settable(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inObjectID,
    pid_t inClientProcessID,
    const AudioObjectPropertyAddress *inAddress,
    Boolean *outIsSettable
  ) {
    if (!inAddress || !outIsSettable) {
      return kAudioHardwareIllegalOperationError;
    }
    if (!plugin_has_property(inDriver, inObjectID, inClientProcessID, inAddress)) {
      return kAudioHardwareUnknownPropertyError;
    }

    *outIsSettable = false;
    if (inObjectID == kObjectID_Device) {
      if (inAddress->mSelector == proto::PROP_PUSH_FRAMES || inAddress->mSelector == proto::PROP_RESET_BUFFER) {
        *outIsSettable = true;
      }
    }
    return kAudioHardwareNoError;
  }

  OSStatus STDMETHODCALLTYPE plugin_get_property_data_size(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inObjectID,
    pid_t inClientProcessID,
    const AudioObjectPropertyAddress *inAddress,
    UInt32,
    const void *,
    UInt32 *outDataSize
  ) {
    if (!inAddress || !outDataSize) {
      return kAudioHardwareIllegalOperationError;
    }
    if (!plugin_has_property(inDriver, inObjectID, inClientProcessID, inAddress)) {
      return kAudioHardwareUnknownPropertyError;
    }

    if (inObjectID == kObjectID_PlugIn) {
      switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
          *outDataSize = sizeof(AudioClassID);
          return kAudioHardwareNoError;
        case kAudioObjectPropertyManufacturer:
        case kAudioPlugInPropertyResourceBundle:
          *outDataSize = sizeof(CFStringRef);
          return kAudioHardwareNoError;
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList:
        case kAudioPlugInPropertyTranslateUIDToDevice:
          *outDataSize = sizeof(AudioObjectID);
          return kAudioHardwareNoError;
        case kAudioPlugInPropertyBoxList:
        case kAudioPlugInPropertyClockDeviceList:
          *outDataSize = 0;
          return kAudioHardwareNoError;
        default:
          return kAudioHardwareUnknownPropertyError;
      }
    }

    if (inObjectID == kObjectID_Device) {
      switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioDevicePropertyTransportType:
        case kAudioDevicePropertyRelatedDevices:
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyDeviceIsAlive:
        case kAudioDevicePropertyDeviceIsRunning:
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset:
        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertyZeroTimeStampPeriod:
        case kAudioDevicePropertyClockAlgorithm:
        case kAudioDevicePropertyClockIsStable:
          *outDataSize = sizeof(UInt32);
          return kAudioHardwareNoError;
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
        case kAudioDevicePropertyDeviceUID:
        case kAudioDevicePropertyModelUID:
          *outDataSize = sizeof(CFStringRef);
          return kAudioHardwareNoError;
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams:
          *outDataSize = is_input_or_global(inAddress->mScope) ? sizeof(AudioObjectID) : 0;
          return kAudioHardwareNoError;
        case kAudioObjectPropertyControlList:
          *outDataSize = 0;
          return kAudioHardwareNoError;
        case kAudioObjectPropertyCustomPropertyInfoList:
          *outDataSize = static_cast<UInt32>(sizeof(kCustomProperties));
          return kAudioHardwareNoError;
        case kAudioDevicePropertyNominalSampleRate:
          *outDataSize = sizeof(Float64);
          return kAudioHardwareNoError;
        case kAudioDevicePropertyAvailableNominalSampleRates:
          *outDataSize = sizeof(AudioValueRange);
          return kAudioHardwareNoError;
        case kAudioDevicePropertyPreferredChannelsForStereo:
          *outDataSize = 2 * sizeof(UInt32);
          return kAudioHardwareNoError;
        case kAudioDevicePropertyPreferredChannelLayout:
          *outDataSize = offsetof(AudioChannelLayout, mChannelDescriptions);
          return kAudioHardwareNoError;
        case proto::PROP_PUSH_FRAMES:
        case proto::PROP_RESET_BUFFER:
        case proto::PROP_STATS:
          *outDataSize = sizeof(CFPropertyListRef);
          return kAudioHardwareNoError;
        default:
          return kAudioHardwareUnknownPropertyError;
      }
    }

    if (inObjectID == kObjectID_Stream_Input) {
      switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyTerminalType:
        case kAudioStreamPropertyStartingChannel:
        case kAudioStreamPropertyLatency:
          *outDataSize = sizeof(UInt32);
          return kAudioHardwareNoError;
        case kAudioObjectPropertyOwnedObjects:
          *outDataSize = 0;
          return kAudioHardwareNoError;
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
          *outDataSize = sizeof(AudioStreamBasicDescription);
          return kAudioHardwareNoError;
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
          *outDataSize = sizeof(AudioStreamRangedDescription);
          return kAudioHardwareNoError;
        default:
          return kAudioHardwareUnknownPropertyError;
      }
    }

    return kAudioHardwareUnknownPropertyError;
  }

  OSStatus STDMETHODCALLTYPE plugin_get_property_data(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inObjectID,
    pid_t inClientProcessID,
    const AudioObjectPropertyAddress *inAddress,
    UInt32 inQualifierDataSize,
    const void *inQualifierData,
    UInt32 inDataSize,
    UInt32 *outDataSize,
    void *outData
  ) {
    if (!inAddress || !outDataSize || (!outData && inDataSize > 0)) {
      return kAudioHardwareIllegalOperationError;
    }
    if (!plugin_has_property(inDriver, inObjectID, inClientProcessID, inAddress)) {
      return kAudioHardwareUnknownPropertyError;
    }

    if (inObjectID == kObjectID_PlugIn) {
      switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
          if (inDataSize < sizeof(AudioClassID)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<AudioClassID *>(outData) = kAudioObjectClassID;
          *outDataSize = sizeof(AudioClassID);
          return kAudioHardwareNoError;
        case kAudioObjectPropertyClass:
          if (inDataSize < sizeof(AudioClassID)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<AudioClassID *>(outData) = kAudioPlugInClassID;
          *outDataSize = sizeof(AudioClassID);
          return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
          if (inDataSize < sizeof(AudioObjectID)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<AudioObjectID *>(outData) = kAudioObjectUnknown;
          *outDataSize = sizeof(AudioObjectID);
          return kAudioHardwareNoError;
        case kAudioObjectPropertyManufacturer:
          if (inDataSize < sizeof(CFStringRef)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<CFStringRef *>(outData) = CFStringCreateWithCString(kCFAllocatorDefault, proto::MANUFACTURER, kCFStringEncodingUTF8);
          *outDataSize = sizeof(CFStringRef);
          return kAudioHardwareNoError;
        case kAudioPlugInPropertyResourceBundle:
          if (inDataSize < sizeof(CFStringRef)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<CFStringRef *>(outData) = CFStringCreateWithCString(kCFAllocatorDefault, "", kCFStringEncodingUTF8);
          *outDataSize = sizeof(CFStringRef);
          return kAudioHardwareNoError;
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList:
          if (inDataSize < sizeof(AudioObjectID)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<AudioObjectID *>(outData) = kObjectID_Device;
          *outDataSize = sizeof(AudioObjectID);
          return kAudioHardwareNoError;
        case kAudioPlugInPropertyTranslateUIDToDevice:
          {
            if (inDataSize < sizeof(AudioObjectID)) {
              return kAudioHardwareBadPropertySizeError;
            }
            if (inQualifierDataSize != sizeof(CFStringRef) || !inQualifierData) {
              return kAudioHardwareBadPropertySizeError;
            }
            CFStringRef uid = *static_cast<const CFStringRef *>(inQualifierData);
            CFStringRef expected = CFStringCreateWithCString(kCFAllocatorDefault, proto::DEVICE_UID, kCFStringEncodingUTF8);
            const bool match = uid && expected && CFStringCompare(uid, expected, 0) == kCFCompareEqualTo;
            if (expected) {
              CFRelease(expected);
            }
            *static_cast<AudioObjectID *>(outData) = match ? kObjectID_Device : kAudioObjectUnknown;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
          }
        case kAudioPlugInPropertyBoxList:
        case kAudioPlugInPropertyClockDeviceList:
          *outDataSize = 0;
          return kAudioHardwareNoError;
        default:
          return kAudioHardwareUnknownPropertyError;
      }
    }

    if (inObjectID == kObjectID_Device) {
      switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
          if (inDataSize < sizeof(AudioClassID)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<AudioClassID *>(outData) = kAudioObjectClassID;
          *outDataSize = sizeof(AudioClassID);
          return kAudioHardwareNoError;
        case kAudioObjectPropertyClass:
          if (inDataSize < sizeof(AudioClassID)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<AudioClassID *>(outData) = kAudioDeviceClassID;
          *outDataSize = sizeof(AudioClassID);
          return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
          if (inDataSize < sizeof(AudioObjectID)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<AudioObjectID *>(outData) = kObjectID_PlugIn;
          *outDataSize = sizeof(AudioObjectID);
          return kAudioHardwareNoError;
        case kAudioObjectPropertyName:
          if (inDataSize < sizeof(CFStringRef)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<CFStringRef *>(outData) = CFStringCreateWithCString(kCFAllocatorDefault, proto::DEVICE_NAME, kCFStringEncodingUTF8);
          *outDataSize = sizeof(CFStringRef);
          return kAudioHardwareNoError;
        case kAudioObjectPropertyManufacturer:
          if (inDataSize < sizeof(CFStringRef)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<CFStringRef *>(outData) = CFStringCreateWithCString(kCFAllocatorDefault, proto::MANUFACTURER, kCFStringEncodingUTF8);
          *outDataSize = sizeof(CFStringRef);
          return kAudioHardwareNoError;
        case kAudioDevicePropertyDeviceUID:
          if (inDataSize < sizeof(CFStringRef)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<CFStringRef *>(outData) = CFStringCreateWithCString(kCFAllocatorDefault, proto::DEVICE_UID, kCFStringEncodingUTF8);
          *outDataSize = sizeof(CFStringRef);
          return kAudioHardwareNoError;
        case kAudioDevicePropertyModelUID:
          if (inDataSize < sizeof(CFStringRef)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<CFStringRef *>(outData) = CFStringCreateWithCString(kCFAllocatorDefault, proto::MODEL_UID, kCFStringEncodingUTF8);
          *outDataSize = sizeof(CFStringRef);
          return kAudioHardwareNoError;
        case kAudioDevicePropertyTransportType:
          if (inDataSize < sizeof(UInt32)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<UInt32 *>(outData) = kAudioDeviceTransportTypeVirtual;
          *outDataSize = sizeof(UInt32);
          return kAudioHardwareNoError;
        case kAudioDevicePropertyRelatedDevices:
          if (inDataSize < sizeof(AudioObjectID)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<AudioObjectID *>(outData) = kObjectID_Device;
          *outDataSize = sizeof(AudioObjectID);
          return kAudioHardwareNoError;
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset:
        case kAudioDevicePropertyIsHidden:
          if (inDataSize < sizeof(UInt32)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<UInt32 *>(outData) = 0;
          *outDataSize = sizeof(UInt32);
          return kAudioHardwareNoError;
        case kAudioDevicePropertyDeviceIsAlive:
        case kAudioDevicePropertyClockIsStable:
          if (inDataSize < sizeof(UInt32)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<UInt32 *>(outData) = 1;
          *outDataSize = sizeof(UInt32);
          return kAudioHardwareNoError;
        case kAudioDevicePropertyDeviceIsRunning:
          if (inDataSize < sizeof(UInt32)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<UInt32 *>(outData) = state().is_running.load(std::memory_order_acquire) ? 1U : 0U;
          *outDataSize = sizeof(UInt32);
          return kAudioHardwareNoError;
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
          if (inDataSize < sizeof(UInt32)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<UInt32 *>(outData) = is_input_or_global(inAddress->mScope) ? 1U : 0U;
          *outDataSize = sizeof(UInt32);
          return kAudioHardwareNoError;
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams:
          if (!is_input_or_global(inAddress->mScope)) {
            *outDataSize = 0;
            return kAudioHardwareNoError;
          }
          if (inDataSize < sizeof(AudioObjectID)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<AudioObjectID *>(outData) = kObjectID_Stream_Input;
          *outDataSize = sizeof(AudioObjectID);
          return kAudioHardwareNoError;
        case kAudioObjectPropertyControlList:
          *outDataSize = 0;
          return kAudioHardwareNoError;
        case kAudioObjectPropertyCustomPropertyInfoList:
          {
            const UInt32 needed = static_cast<UInt32>(sizeof(kCustomProperties));
            const UInt32 to_copy = std::min(inDataSize, needed);
            if (to_copy > 0) {
              std::memcpy(outData, kCustomProperties.data(), to_copy);
            }
            *outDataSize = to_copy;
            return kAudioHardwareNoError;
          }
        case kAudioDevicePropertyNominalSampleRate:
          if (inDataSize < sizeof(Float64)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<Float64 *>(outData) = proto::SAMPLE_RATE;
          *outDataSize = sizeof(Float64);
          return kAudioHardwareNoError;
        case kAudioDevicePropertyAvailableNominalSampleRates:
          if (inDataSize < sizeof(AudioValueRange)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<AudioValueRange *>(outData) = AudioValueRange {proto::SAMPLE_RATE, proto::SAMPLE_RATE};
          *outDataSize = sizeof(AudioValueRange);
          return kAudioHardwareNoError;
        case kAudioDevicePropertyZeroTimeStampPeriod:
          if (inDataSize < sizeof(UInt32)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<UInt32 *>(outData) = proto::ZERO_TIMESTAMP_PERIOD;
          *outDataSize = sizeof(UInt32);
          return kAudioHardwareNoError;
        case kAudioDevicePropertyClockAlgorithm:
          if (inDataSize < sizeof(UInt32)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<UInt32 *>(outData) = kAudioDeviceClockAlgorithmRaw;
          *outDataSize = sizeof(UInt32);
          return kAudioHardwareNoError;
        case kAudioDevicePropertyPreferredChannelsForStereo:
          {
            if (inDataSize < 2 * sizeof(UInt32)) {
              return kAudioHardwareBadPropertySizeError;
            }
            auto *channels = static_cast<UInt32 *>(outData);
            channels[0] = 1;
            channels[1] = 1;
            *outDataSize = 2 * sizeof(UInt32);
            return kAudioHardwareNoError;
          }
        case kAudioDevicePropertyPreferredChannelLayout:
          {
            const UInt32 needed = offsetof(AudioChannelLayout, mChannelDescriptions);
            if (inDataSize < needed) {
              return kAudioHardwareBadPropertySizeError;
            }
            auto *layout = static_cast<AudioChannelLayout *>(outData);
            std::memset(layout, 0, needed);
            layout->mChannelLayoutTag = kAudioChannelLayoutTag_Mono;
            *outDataSize = needed;
            return kAudioHardwareNoError;
          }
        case proto::PROP_PUSH_FRAMES:
          if (inDataSize < sizeof(CFDataRef)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<CFDataRef *>(outData) = CFDataCreate(kCFAllocatorDefault, nullptr, 0);
          *outDataSize = sizeof(CFDataRef);
          return kAudioHardwareNoError;
        case proto::PROP_RESET_BUFFER:
          if (inDataSize < sizeof(CFBooleanRef)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<CFBooleanRef *>(outData) = kCFBooleanTrue;
          CFRetain(kCFBooleanTrue);
          *outDataSize = sizeof(CFBooleanRef);
          return kAudioHardwareNoError;
        case proto::PROP_STATS:
          {
            if (inDataSize < sizeof(CFDictionaryRef)) {
              return kAudioHardwareBadPropertySizeError;
            }
            auto &st = state();
            const auto stats = st.ring.stats();
            std::uint32_t clients = 0;
            {
              std::lock_guard lock {st.io_mutex};
              clients = st.io_client_count;
            }
            CFMutableDictionaryRef dict = CFDictionaryCreateMutable(
              kCFAllocatorDefault,
              8,
              &kCFTypeDictionaryKeyCallBacks,
              &kCFTypeDictionaryValueCallBacks
            );
            if (!dict) {
              return kAudioHardwareUnspecifiedError;
            }
            add_cf_number_u64(dict, CFSTR("ring_capacity_frames"), stats.capacity_frames);
            add_cf_number_u64(dict, CFSTR("ring_buffered_frames"), stats.buffered_frames);
            add_cf_number_u64(dict, CFSTR("total_frames_pushed"), stats.total_frames_pushed);
            add_cf_number_u64(dict, CFSTR("total_frames_read"), stats.total_frames_read);
            add_cf_number_u64(dict, CFSTR("underrun_count"), stats.underrun_count);
            add_cf_number_u64(dict, CFSTR("overrun_count"), stats.overrun_count);
            add_cf_number_u64(dict, CFSTR("active_io_clients"), clients);
            add_cf_number_u64(dict, CFSTR("is_running"), st.is_running.load(std::memory_order_acquire) ? 1ULL : 0ULL);
            *static_cast<CFDictionaryRef *>(outData) = dict;
            *outDataSize = sizeof(CFDictionaryRef);
            return kAudioHardwareNoError;
          }
        default:
          return kAudioHardwareUnknownPropertyError;
      }
    }

    if (inObjectID == kObjectID_Stream_Input) {
      switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
          if (inDataSize < sizeof(AudioClassID)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<AudioClassID *>(outData) = kAudioObjectClassID;
          *outDataSize = sizeof(AudioClassID);
          return kAudioHardwareNoError;
        case kAudioObjectPropertyClass:
          if (inDataSize < sizeof(AudioClassID)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<AudioClassID *>(outData) = kAudioStreamClassID;
          *outDataSize = sizeof(AudioClassID);
          return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
          if (inDataSize < sizeof(AudioObjectID)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<AudioObjectID *>(outData) = kObjectID_Device;
          *outDataSize = sizeof(AudioObjectID);
          return kAudioHardwareNoError;
        case kAudioObjectPropertyOwnedObjects:
          *outDataSize = 0;
          return kAudioHardwareNoError;
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyStartingChannel:
          if (inDataSize < sizeof(UInt32)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<UInt32 *>(outData) = 1;
          *outDataSize = sizeof(UInt32);
          return kAudioHardwareNoError;
        case kAudioStreamPropertyTerminalType:
          if (inDataSize < sizeof(UInt32)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<UInt32 *>(outData) = kAudioStreamTerminalTypeMicrophone;
          *outDataSize = sizeof(UInt32);
          return kAudioHardwareNoError;
        case kAudioStreamPropertyLatency:
          if (inDataSize < sizeof(UInt32)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<UInt32 *>(outData) = 0;
          *outDataSize = sizeof(UInt32);
          return kAudioHardwareNoError;
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
          if (inDataSize < sizeof(AudioStreamBasicDescription)) {
            return kAudioHardwareBadPropertySizeError;
          }
          *static_cast<AudioStreamBasicDescription *>(outData) = make_input_asbd();
          *outDataSize = sizeof(AudioStreamBasicDescription);
          return kAudioHardwareNoError;
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
          {
            if (inDataSize < sizeof(AudioStreamRangedDescription)) {
              return kAudioHardwareBadPropertySizeError;
            }
            AudioStreamRangedDescription ranged {};
            ranged.mFormat = make_input_asbd();
            ranged.mSampleRateRange = AudioValueRange {proto::SAMPLE_RATE, proto::SAMPLE_RATE};
            *static_cast<AudioStreamRangedDescription *>(outData) = ranged;
            *outDataSize = sizeof(AudioStreamRangedDescription);
            return kAudioHardwareNoError;
          }
        default:
          return kAudioHardwareUnknownPropertyError;
      }
    }

    return kAudioHardwareUnknownPropertyError;
  }

  OSStatus STDMETHODCALLTYPE plugin_set_property_data(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inObjectID,
    pid_t inClientProcessID,
    const AudioObjectPropertyAddress *inAddress,
    UInt32,
    const void *,
    UInt32 inDataSize,
    const void *inData
  ) {
    if (!inAddress || !inData) {
      return kAudioHardwareIllegalOperationError;
    }
    if (!plugin_has_property(inDriver, inObjectID, inClientProcessID, inAddress)) {
      return kAudioHardwareUnknownPropertyError;
    }
    if (inObjectID != kObjectID_Device) {
      return kAudioHardwareUnsupportedOperationError;
    }

    if (inAddress->mSelector == proto::PROP_PUSH_FRAMES) {
      if (inDataSize != sizeof(CFPropertyListRef)) {
        return kAudioHardwareBadPropertySizeError;
      }
      CFPropertyListRef plist = *static_cast<const CFPropertyListRef *>(inData);
      if (!plist || CFGetTypeID(plist) != CFDataGetTypeID()) {
        return kAudioHardwareIllegalOperationError;
      }
      auto cf_data = static_cast<CFDataRef>(plist);
      const CFIndex byte_len = CFDataGetLength(cf_data);
      if (byte_len < 0 || (static_cast<std::size_t>(byte_len) % sizeof(float)) != 0) {
        return kAudioHardwareBadPropertySizeError;
      }
      const std::size_t frame_count = static_cast<std::size_t>(byte_len) / sizeof(float);
      if (frame_count > kMaxPushFramesPerCall) {
        return kAudioHardwareBadPropertySizeError;
      }
      if (frame_count > 0) {
        const auto *samples = reinterpret_cast<const float *>(CFDataGetBytePtr(cf_data));
        std::lock_guard lock {state().producer_mutex};
        state().ring.push(samples, frame_count);
      }
      return kAudioHardwareNoError;
    }

    if (inAddress->mSelector == proto::PROP_RESET_BUFFER) {
      std::lock_guard lock {state().producer_mutex};
      state().ring.flush();
      return kAudioHardwareNoError;
    }

    return kAudioHardwareUnsupportedOperationError;
  }

  OSStatus STDMETHODCALLTYPE plugin_start_io(AudioServerPlugInDriverRef, AudioObjectID inDeviceObjectID, UInt32) {
    if (inDeviceObjectID != kObjectID_Device) {
      return kAudioHardwareBadObjectError;
    }

    auto &st = state();
    {
      std::lock_guard lock {st.io_mutex};
      if (st.io_client_count == 0) {
        st.anchor_host_time.store(mach_absolute_time(), std::memory_order_release);
        st.clock_seed.fetch_add(1, std::memory_order_relaxed);
        st.is_running.store(true, std::memory_order_release);
      }
      ++st.io_client_count;
    }

    return kAudioHardwareNoError;
  }

  OSStatus STDMETHODCALLTYPE plugin_stop_io(AudioServerPlugInDriverRef, AudioObjectID inDeviceObjectID, UInt32) {
    if (inDeviceObjectID != kObjectID_Device) {
      return kAudioHardwareBadObjectError;
    }

    auto &st = state();
    {
      std::lock_guard lock {st.io_mutex};
      if (st.io_client_count > 0) {
        --st.io_client_count;
        if (st.io_client_count == 0) {
          st.is_running.store(false, std::memory_order_release);
        }
      }
    }

    return kAudioHardwareNoError;
  }

  OSStatus STDMETHODCALLTYPE plugin_get_zero_time_stamp(
    AudioServerPlugInDriverRef,
    AudioObjectID inDeviceObjectID,
    UInt32,
    Float64 *outSampleTime,
    UInt64 *outHostTime,
    UInt64 *outSeed
  ) {
    if (inDeviceObjectID != kObjectID_Device || !outSampleTime || !outHostTime || !outSeed) {
      return kAudioHardwareBadObjectError;
    }

    const auto &st = state();
    const std::uint64_t anchor = st.anchor_host_time.load(std::memory_order_acquire);
    const std::uint64_t now = mach_absolute_time();
    const double period_ticks = st.host_ticks_per_period > 0.0 ? st.host_ticks_per_period : 1.0;
    const std::uint64_t elapsed = now >= anchor ? (now - anchor) : 0;
    const std::uint64_t cycles = static_cast<std::uint64_t>(static_cast<double>(elapsed) / period_ticks);

    *outSampleTime = static_cast<Float64>(cycles) * static_cast<Float64>(proto::ZERO_TIMESTAMP_PERIOD);
    *outHostTime = anchor + static_cast<std::uint64_t>(static_cast<double>(cycles) * period_ticks);
    *outSeed = st.clock_seed.load(std::memory_order_relaxed);
    return kAudioHardwareNoError;
  }

  OSStatus STDMETHODCALLTYPE plugin_will_do_io_operation(
    AudioServerPlugInDriverRef,
    AudioObjectID inDeviceObjectID,
    UInt32,
    UInt32 inOperationID,
    Boolean *outWillDo,
    Boolean *outWillDoInPlace
  ) {
    if (inDeviceObjectID != kObjectID_Device || !outWillDo || !outWillDoInPlace) {
      return kAudioHardwareBadObjectError;
    }
    *outWillDo = (inOperationID == kAudioServerPlugInIOOperationReadInput);
    *outWillDoInPlace = true;
    return kAudioHardwareNoError;
  }

  OSStatus STDMETHODCALLTYPE plugin_begin_io_operation(
    AudioServerPlugInDriverRef,
    AudioObjectID,
    UInt32,
    UInt32,
    UInt32,
    const AudioServerPlugInIOCycleInfo *
  ) {
    return kAudioHardwareNoError;
  }

  OSStatus STDMETHODCALLTYPE plugin_do_io_operation(
    AudioServerPlugInDriverRef,
    AudioObjectID inDeviceObjectID,
    AudioObjectID inStreamObjectID,
    UInt32,
    UInt32 inOperationID,
    UInt32 inIOBufferFrameSize,
    const AudioServerPlugInIOCycleInfo *,
    void *ioMainBuffer,
    void *
  ) {
    if (inDeviceObjectID != kObjectID_Device) {
      return kAudioHardwareBadObjectError;
    }
    if (inOperationID == kAudioServerPlugInIOOperationReadInput && inStreamObjectID == kObjectID_Stream_Input) {
      if (ioMainBuffer && inIOBufferFrameSize > 0) {
        state().ring.pop(static_cast<float *>(ioMainBuffer), static_cast<std::size_t>(inIOBufferFrameSize));
      }
    }
    return kAudioHardwareNoError;
  }

  OSStatus STDMETHODCALLTYPE plugin_end_io_operation(
    AudioServerPlugInDriverRef,
    AudioObjectID,
    UInt32,
    UInt32,
    UInt32,
    const AudioServerPlugInIOCycleInfo *
  ) {
    return kAudioHardwareNoError;
  }
}  // namespace

extern "C" __attribute__((visibility("default"))) void *SideLanternMicFactory(
  CFAllocatorRef,
  CFUUIDRef inRequestedTypeUUID
) {
  if (!inRequestedTypeUUID || !CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) {
    return nullptr;
  }
  return &gDriverInterfacePtr;
}
