/**
 * @file player/src/macos_key_capture_logic.h
 * @brief Cross-platform testable macOS CGEventTap key mapping, interception policy, and CapsLock tracking.
 */
#pragma once

#include <array>
#include <atomic>
#include <cstdint>
#include <Limelight.h>
#include <SDL3/SDL.h>

namespace sidelantern::player {

  /// Portable mirror of macOS `kCGEventFlagMaskAlphaShift` (`NX_ALPHASHIFTMASK`).
  inline constexpr uint64_t kMacosFlagAlphaShift = 0x00010000ULL;
  /// Portable mirror of macOS `kCGEventFlagMaskShift` (`NX_SHIFTMASK`).
  inline constexpr uint64_t kMacosFlagShift = 0x00020000ULL;
  /// Portable mirror of macOS `kCGEventFlagMaskControl` (`NX_CONTROLMASK`).
  inline constexpr uint64_t kMacosFlagControl = 0x00040000ULL;
  /// Portable mirror of macOS `kCGEventFlagMaskAlternate` (`NX_ALTERNATEMASK`).
  inline constexpr uint64_t kMacosFlagAlternate = 0x00080000ULL;
  /// Portable mirror of macOS `kCGEventFlagMaskCommand` (`NX_COMMANDMASK`).
  inline constexpr uint64_t kMacosFlagCommand = 0x00100000ULL;

  /// Portable mirror of macOS `NX_DEVICELCTLKEYMASK`.
  inline constexpr uint64_t kMacosDeviceLeftControl = 0x00000001ULL;
  /// Portable mirror of macOS `NX_DEVICELSHIFTKEYMASK`.
  inline constexpr uint64_t kMacosDeviceLeftShift = 0x00000002ULL;
  /// Portable mirror of macOS `NX_DEVICERSHIFTKEYMASK`.
  inline constexpr uint64_t kMacosDeviceRightShift = 0x00000004ULL;
  /// Portable mirror of macOS `NX_DEVICELCMDKEYMASK`.
  inline constexpr uint64_t kMacosDeviceLeftCommand = 0x00000008ULL;
  /// Portable mirror of macOS `NX_DEVICERCMDKEYMASK`.
  inline constexpr uint64_t kMacosDeviceRightCommand = 0x00000010ULL;
  /// Portable mirror of macOS `NX_DEVICELALTKEYMASK`.
  inline constexpr uint64_t kMacosDeviceLeftAlternate = 0x00000020ULL;
  /// Portable mirror of macOS `NX_DEVICERALTKEYMASK`.
  inline constexpr uint64_t kMacosDeviceRightAlternate = 0x00000040ULL;
  /// Portable mirror of macOS `NX_DEVICE_ALPHASHIFT_STATELESS_MASK` (used when Caps Lock switches ABC IME).
  inline constexpr uint64_t kMacosDeviceAlphaShiftStateless = 0x00000080ULL;
  /// Portable mirror of macOS `NX_DEVICERCTLKEYMASK`.
  inline constexpr uint64_t kMacosDeviceRightControl = 0x00002000ULL;

  /// Windows Virtual-Key code for CapsLock (`VK_CAPITAL`).
  inline constexpr short kVkCapital = 0x14;

  /**
   * @brief Action associated with a keyboard event intercepted by the macOS `CGEventTap`.
   */
  enum class CapturedKeyAction : uint8_t {
    Down = 0,  ///< Physical key pressed.
    Up = 1,  ///< Physical key released.
    CapsLockTap = 2,  ///< Single physical CapsLock tap to be emitted as a paired DOWN+UP pulse.
  };

  /**
   * @brief Payload transferred from the macOS `CGEventTap` thread to the SDL main event loop.
   */
  struct CapturedKeyEvent {
    SDL_Scancode scancode = SDL_SCANCODE_UNKNOWN;  ///< Mapped SDL physical key scancode.
    CapturedKeyAction action = CapturedKeyAction::Down;  ///< Intercepted key action.
    uint16_t sdl_mod = 0;  ///< SDL `SDL_KMOD_*` modifier bitmask active during the event.
  };

  /**
   * @brief Translate a macOS HIToolbox/CoreGraphics `CGKeyCode` into its `SDL_Scancode`.
   *
   * @param keycode macOS hardware virtual keycode (`kVK_*`).
   * @return Matching `SDL_Scancode`, or `SDL_SCANCODE_UNKNOWN` if unmapped.
   */
  SDL_Scancode macos_keycode_to_sdl_scancode(uint16_t keycode);

  /**
   * @brief Convert macOS `CGEventFlags` into an SDL `SDL_KMOD_*` modifier bitmask.
   *
   * Preserves left/right modifier distinction when macOS device-dependent `NX_DEVICE*`
   * flags are present, and falls back to left-side SDL modifier flags when only
   * device-independent flags are set.
   *
   * @param cg_flags Raw 64-bit `CGEventFlags` value.
   * @return Equivalent `SDL_KMOD_*` bitmask.
   */
  uint16_t macos_flags_to_sdl_mod(uint64_t cg_flags);

  /**
   * @brief Decide whether the macOS `CGEventTap` should intercept and swallow a keyboard event.
   *
   * SideLantern's own local escape hotkeys (`Ctrl+Alt+Shift+Q/Z/F/S`) are never intercepted
   * so users can always disconnect, release input grab, toggle fullscreen, or toggle the HUD.
   *
   * @param scancode Physical SDL scancode of the key event.
   * @param sdl_mod Active SDL `SDL_KMOD_*` modifier bitmask.
   * @param is_flags_changed `true` for `kCGEventFlagsChanged`, `false` for `KeyDown`/`KeyUp`.
   * @return `true` if the tap should swallow and forward the event, `false` to pass it through.
   */
  bool should_macos_tap_intercept_key(SDL_Scancode scancode, uint16_t sdl_mod, bool is_flags_changed);

  /**
   * @brief Determine whether macOS system-shortcut capture should be active right now.
   *
   * @param streaming `true` when the Moonlight session is actively streaming.
   * @param capture_system_keys Current `captureSystemKeys` user setting.
   * @param window_focused `true` when the SDL player window holds input focus.
   * @param absolute_mouse_mode `true` when configured for absolute mouse mode.
   * @param mouse_captured `true` when relative mouse grab is currently engaged.
   * @return `true` when the macOS `CGEventTap` should actively intercept system shortcuts.
   */
  bool macos_should_capture_system_keys(
    bool streaming,
    bool capture_system_keys,
    bool window_focused,
    bool absolute_mouse_mode,
    bool mouse_captured
  );

  /**
   * @brief Emit a complete paired `VK_CAPITAL` key-down and key-up pulse via the supplied sender.
   *
   * macOS Cocoa/SDL3 emits only `KEY_DOWN` when CapsLock toggles ON and only `KEY_UP` when
   * CapsLock toggles OFF. Sending a paired DOWN+UP pulse per toggle ensures remote Windows and
   * macOS hosts register every toggle cleanly without leaving CapsLock stuck down.
   *
   * @tparam SendKeyFn Callable accepting `(short key_code, char action, char modifiers, char flags)`.
   * @param send_key Keyboard event transmitter (e.g. `LiSendKeyboardEvent2`).
   */
  template <typename SendKeyFn>
  void emit_capslock_tap_pulse(SendKeyFn &&send_key) {
    const short key_code = static_cast<short>(0x8000 | kVkCapital);
    send_key(key_code, KEY_ACTION_DOWN, 0, 0);
    send_key(key_code, KEY_ACTION_UP, 0, 0);
  }

  /**
   * @brief Pack a `CapturedKeyEvent` into an `SDL_Event` user event without heap allocation.
   *
   * @param ev Output SDL event to populate.
   * @param event_type Registered custom SDL user event type ID.
   * @param key_event Captured key payload to encode.
   */
  void pack_captured_key_user_event(SDL_Event &ev, uint32_t event_type, const CapturedKeyEvent &key_event);

  /**
   * @brief Unpack a `CapturedKeyEvent` previously encoded by `pack_captured_key_user_event()`.
   *
   * @param ev Custom SDL user event received on the main loop.
   * @return Decoded `CapturedKeyEvent`.
   */
  CapturedKeyEvent unpack_captured_key_user_event(const SDL_Event &ev);

  /**
   * @brief Lock-free fixed-size bitset tracking scancodes whose `KeyDown` was intercepted by the tap.
   *
   * Guarantees matching `KeyUp` events are still intercepted and released cleanly even if
   * the user releases the modifier key (e.g. `Cmd`) before releasing the main key (e.g. `Space`).
   */
  class TapInterceptedScancodeSet {
  public:
    /// Total scancode slots tracked (covers all `SDL_SCANCODE_COUNT` values up to 512).
    static constexpr size_t kMaxScancodes = 512;

    /**
     * @brief Construct an empty tracked scancode set.
     */
    TapInterceptedScancodeSet();

    /**
     * @brief Mark a scancode as currently pressed via tap interception.
     *
     * @param scancode SDL scancode to mark.
     */
    void mark(SDL_Scancode scancode);

    /**
     * @brief Atomically test and clear a scancode from the tracked set.
     *
     * @param scancode SDL scancode to test and clear.
     * @return `true` if the scancode was marked, `false` otherwise.
     */
    bool take(SDL_Scancode scancode);

    /**
     * @brief Check whether a scancode is currently marked without modifying state.
     *
     * @param scancode SDL scancode to query.
     * @return `true` if marked, `false` otherwise.
     */
    bool contains(SDL_Scancode scancode) const;

    /**
     * @brief Clear all tracked scancodes.
     */
    void clear();

  private:
    static constexpr size_t kWordCount = kMaxScancodes / 64;
    std::array<std::atomic<uint64_t>, kWordCount> words_;  ///< Atomic 512-bit scancode bitmask.
  };

  /**
   * @brief State machine converting macOS CapsLock events into exactly one tap pulse per physical press.
   *
   * Handles standard macOS toggle-only `FlagsChanged` events, press+release `FlagsChanged`
   * pairs, Chinese IME "Use Caps Lock key to switch to and from ABC" stateless events
   * (`NX_DEVICE_ALPHASHIFT_STATELESS_MASK`), and synthetic `KeyDown`/`KeyUp` events without
   * dropping taps or emitting duplicate pulses.
   */
  class MacosCapsLockTracker {
  public:
    /**
     * @brief Reset internal edge-tracking state when capture starts or stops.
     */
    void reset();

    /**
     * @brief Process a macOS CapsLock (`kVK_CapsLock`) event and decide whether to emit a tap pulse.
     *
     * @param is_key_down `true` if the event type is `kCGEventKeyDown`.
     * @param is_key_up `true` if the event type is `kCGEventKeyUp`.
     * @param is_flags_changed `true` if the event type is `kCGEventFlagsChanged`.
     * @param hid_key_down Raw physical key state from `CGEventSourceKeyState(kCGEventSourceStateHIDSystemState, 0x39)`.
     * @param cg_flags Raw `CGEventFlags` attached to the event.
     * @return `true` if a single `CapsLockTap` should be emitted to the remote host, `false` otherwise.
     */
    bool on_event(
      bool is_key_down,
      bool is_key_up,
      bool is_flags_changed,
      bool hid_key_down,
      uint64_t cg_flags
    );

  private:
    bool key_down_active_ = false;  ///< Tracks explicit `KeyDown`/`KeyUp` press state.
    bool last_event_was_hid_down_ = false;  ///< `true` when the previous `FlagsChanged` saw HID key down.
    bool stateless_pressed_ = false;  ///< `true` while ABC-switch stateless flag is active for a press.
    bool has_alpha_shift_baseline_ = false;  ///< `true` once `last_alpha_shift_` has been observed.
    bool last_alpha_shift_ = false;  ///< Last observed `kMacosFlagAlphaShift` bit.
  };

}  // namespace sidelantern::player
