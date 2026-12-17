/**
 * @file player/src/macos_key_capture_logic.cpp
 * @brief Implementation of cross-platform macOS CGEventTap key mapping and interception logic.
 */
#include "macos_key_capture_logic.h"

#include "input_map.h"

namespace sidelantern::player {

  SDL_Scancode macos_keycode_to_sdl_scancode(uint16_t keycode) {
    switch (keycode) {
      // Letters A-Z
      case 0x00:
        return SDL_SCANCODE_A;
      case 0x01:
        return SDL_SCANCODE_S;
      case 0x02:
        return SDL_SCANCODE_D;
      case 0x03:
        return SDL_SCANCODE_F;
      case 0x04:
        return SDL_SCANCODE_H;
      case 0x05:
        return SDL_SCANCODE_G;
      case 0x06:
        return SDL_SCANCODE_Z;
      case 0x07:
        return SDL_SCANCODE_X;
      case 0x08:
        return SDL_SCANCODE_C;
      case 0x09:
        return SDL_SCANCODE_V;
      case 0x0A:
        return SDL_SCANCODE_NONUSBACKSLASH;
      case 0x0B:
        return SDL_SCANCODE_B;
      case 0x0C:
        return SDL_SCANCODE_Q;
      case 0x0D:
        return SDL_SCANCODE_W;
      case 0x0E:
        return SDL_SCANCODE_E;
      case 0x0F:
        return SDL_SCANCODE_R;
      case 0x10:
        return SDL_SCANCODE_Y;
      case 0x11:
        return SDL_SCANCODE_T;
      case 0x1F:
        return SDL_SCANCODE_O;
      case 0x20:
        return SDL_SCANCODE_U;
      case 0x22:
        return SDL_SCANCODE_I;
      case 0x23:
        return SDL_SCANCODE_P;
      case 0x25:
        return SDL_SCANCODE_L;
      case 0x26:
        return SDL_SCANCODE_J;
      case 0x28:
        return SDL_SCANCODE_K;
      case 0x2D:
        return SDL_SCANCODE_N;
      case 0x2E:
        return SDL_SCANCODE_M;

      // Top-row digits 0-9
      case 0x12:
        return SDL_SCANCODE_1;
      case 0x13:
        return SDL_SCANCODE_2;
      case 0x14:
        return SDL_SCANCODE_3;
      case 0x15:
        return SDL_SCANCODE_4;
      case 0x16:
        return SDL_SCANCODE_6;
      case 0x17:
        return SDL_SCANCODE_5;
      case 0x19:
        return SDL_SCANCODE_9;
      case 0x1A:
        return SDL_SCANCODE_7;
      case 0x1C:
        return SDL_SCANCODE_8;
      case 0x1D:
        return SDL_SCANCODE_0;

      // Punctuation
      case 0x18:
        return SDL_SCANCODE_EQUALS;
      case 0x1B:
        return SDL_SCANCODE_MINUS;
      case 0x1E:
        return SDL_SCANCODE_RIGHTBRACKET;
      case 0x21:
        return SDL_SCANCODE_LEFTBRACKET;
      case 0x27:
        return SDL_SCANCODE_APOSTROPHE;
      case 0x29:
        return SDL_SCANCODE_SEMICOLON;
      case 0x2A:
        return SDL_SCANCODE_BACKSLASH;
      case 0x2B:
        return SDL_SCANCODE_COMMA;
      case 0x2C:
        return SDL_SCANCODE_SLASH;
      case 0x2F:
        return SDL_SCANCODE_PERIOD;
      case 0x32:
        return SDL_SCANCODE_GRAVE;

      // Editing & control keys
      case 0x24:
        return SDL_SCANCODE_RETURN;
      case 0x30:
        return SDL_SCANCODE_TAB;
      case 0x31:
        return SDL_SCANCODE_SPACE;
      case 0x33:
        return SDL_SCANCODE_BACKSPACE;
      case 0x35:
        return SDL_SCANCODE_ESCAPE;
      case 0x6E:
        return SDL_SCANCODE_APPLICATION;
      case 0x72:
        return SDL_SCANCODE_INSERT;
      case 0x75:
        return SDL_SCANCODE_DELETE;

      // Modifiers & CapsLock
      case 0x36:
        return SDL_SCANCODE_RGUI;
      case 0x37:
        return SDL_SCANCODE_LGUI;
      case 0x38:
        return SDL_SCANCODE_LSHIFT;
      case 0x39:
        return SDL_SCANCODE_CAPSLOCK;
      case 0x3A:
        return SDL_SCANCODE_LALT;
      case 0x3B:
        return SDL_SCANCODE_LCTRL;
      case 0x3C:
        return SDL_SCANCODE_RSHIFT;
      case 0x3D:
        return SDL_SCANCODE_RALT;
      case 0x3E:
        return SDL_SCANCODE_RCTRL;

      // Navigation & arrows
      case 0x73:
        return SDL_SCANCODE_HOME;
      case 0x74:
        return SDL_SCANCODE_PAGEUP;
      case 0x77:
        return SDL_SCANCODE_END;
      case 0x79:
        return SDL_SCANCODE_PAGEDOWN;
      case 0x7B:
        return SDL_SCANCODE_LEFT;
      case 0x7C:
        return SDL_SCANCODE_RIGHT;
      case 0x7D:
        return SDL_SCANCODE_DOWN;
      case 0x7E:
        return SDL_SCANCODE_UP;

      // Function keys F1-F20
      case 0x7A:
        return SDL_SCANCODE_F1;
      case 0x78:
        return SDL_SCANCODE_F2;
      case 0x63:
        return SDL_SCANCODE_F3;
      case 0x76:
        return SDL_SCANCODE_F4;
      case 0x60:
        return SDL_SCANCODE_F5;
      case 0x61:
        return SDL_SCANCODE_F6;
      case 0x62:
        return SDL_SCANCODE_F7;
      case 0x64:
        return SDL_SCANCODE_F8;
      case 0x65:
        return SDL_SCANCODE_F9;
      case 0x6D:
        return SDL_SCANCODE_F10;
      case 0x67:
        return SDL_SCANCODE_F11;
      case 0x6F:
        return SDL_SCANCODE_F12;
      case 0x69:
        return SDL_SCANCODE_F13;
      case 0x6B:
        return SDL_SCANCODE_F14;
      case 0x71:
        return SDL_SCANCODE_F15;
      case 0x6A:
        return SDL_SCANCODE_F16;
      case 0x40:
        return SDL_SCANCODE_F17;
      case 0x4F:
        return SDL_SCANCODE_F18;
      case 0x50:
        return SDL_SCANCODE_F19;
      case 0x5A:
        return SDL_SCANCODE_F20;

      // Numpad
      case 0x41:
        return SDL_SCANCODE_KP_PERIOD;
      case 0x43:
        return SDL_SCANCODE_KP_MULTIPLY;
      case 0x45:
        return SDL_SCANCODE_KP_PLUS;
      case 0x47:
        return SDL_SCANCODE_NUMLOCKCLEAR;
      case 0x4B:
        return SDL_SCANCODE_KP_DIVIDE;
      case 0x4C:
        return SDL_SCANCODE_KP_ENTER;
      case 0x4E:
        return SDL_SCANCODE_KP_MINUS;
      case 0x51:
        return SDL_SCANCODE_KP_EQUALS;
      case 0x52:
        return SDL_SCANCODE_KP_0;
      case 0x53:
        return SDL_SCANCODE_KP_1;
      case 0x54:
        return SDL_SCANCODE_KP_2;
      case 0x55:
        return SDL_SCANCODE_KP_3;
      case 0x56:
        return SDL_SCANCODE_KP_4;
      case 0x57:
        return SDL_SCANCODE_KP_5;
      case 0x58:
        return SDL_SCANCODE_KP_6;
      case 0x59:
        return SDL_SCANCODE_KP_7;
      case 0x5B:
        return SDL_SCANCODE_KP_8;
      case 0x5C:
        return SDL_SCANCODE_KP_9;

      // Media / volume
      case 0x48:
        return SDL_SCANCODE_VOLUMEUP;
      case 0x49:
        return SDL_SCANCODE_VOLUMEDOWN;
      case 0x4A:
        return SDL_SCANCODE_MUTE;

      default:
        return SDL_SCANCODE_UNKNOWN;
    }
  }

  uint16_t macos_flags_to_sdl_mod(uint64_t cg_flags) {
    uint16_t mod = SDL_KMOD_NONE;

    if ((cg_flags & kMacosFlagShift) != 0) {
      const bool left = (cg_flags & kMacosDeviceLeftShift) != 0;
      const bool right = (cg_flags & kMacosDeviceRightShift) != 0;
      if (left) {
        mod = static_cast<uint16_t>(mod | SDL_KMOD_LSHIFT);
      }
      if (right) {
        mod = static_cast<uint16_t>(mod | SDL_KMOD_RSHIFT);
      }
      if (!left && !right) {
        mod = static_cast<uint16_t>(mod | SDL_KMOD_LSHIFT);
      }
    }

    if ((cg_flags & kMacosFlagControl) != 0) {
      const bool left = (cg_flags & kMacosDeviceLeftControl) != 0;
      const bool right = (cg_flags & kMacosDeviceRightControl) != 0;
      if (left) {
        mod = static_cast<uint16_t>(mod | SDL_KMOD_LCTRL);
      }
      if (right) {
        mod = static_cast<uint16_t>(mod | SDL_KMOD_RCTRL);
      }
      if (!left && !right) {
        mod = static_cast<uint16_t>(mod | SDL_KMOD_LCTRL);
      }
    }

    if ((cg_flags & kMacosFlagAlternate) != 0) {
      const bool left = (cg_flags & kMacosDeviceLeftAlternate) != 0;
      const bool right = (cg_flags & kMacosDeviceRightAlternate) != 0;
      if (left) {
        mod = static_cast<uint16_t>(mod | SDL_KMOD_LALT);
      }
      if (right) {
        mod = static_cast<uint16_t>(mod | SDL_KMOD_RALT);
      }
      if (!left && !right) {
        mod = static_cast<uint16_t>(mod | SDL_KMOD_LALT);
      }
    }

    if ((cg_flags & kMacosFlagCommand) != 0) {
      const bool left = (cg_flags & kMacosDeviceLeftCommand) != 0;
      const bool right = (cg_flags & kMacosDeviceRightCommand) != 0;
      if (left) {
        mod = static_cast<uint16_t>(mod | SDL_KMOD_LGUI);
      }
      if (right) {
        mod = static_cast<uint16_t>(mod | SDL_KMOD_RGUI);
      }
      if (!left && !right) {
        mod = static_cast<uint16_t>(mod | SDL_KMOD_LGUI);
      }
    }

    if ((cg_flags & kMacosFlagAlphaShift) != 0) {
      mod = static_cast<uint16_t>(mod | SDL_KMOD_CAPS);
    }

    return mod;
  }

  bool should_macos_tap_intercept_key(SDL_Scancode scancode, uint16_t sdl_mod, bool is_flags_changed) {
    if (scancode == SDL_SCANCODE_UNKNOWN) {
      return false;
    }

    // Always let SideLantern's own local escape hotkeys (Ctrl+Alt+Shift+Q/Z/F/S) reach SDL.
    if (!is_flags_changed && detect_local_hotkey(scancode, sdl_mod) != LocalHotkey::None) {
      return false;
    }

    // Always intercept CapsLock when capture is active so macOS TSM / ABC IME and local LED do not steal it.
    if (scancode == SDL_SCANCODE_CAPSLOCK) {
      return true;
    }

    // Let other modifier FlagsChanged events pass through so SDL keeps accurate modifier state.
    if (is_flags_changed) {
      return false;
    }

    // Intercept all Command-modified shortcuts (Cmd+Space, Cmd+Tab, Cmd+Q, Cmd+H, Cmd+M, Cmd+W, Cmd+`, etc.).
    if ((sdl_mod & SDL_KMOD_GUI) != 0) {
      return true;
    }

    // Intercept macOS Control shortcuts (input-source switch, Spaces/Mission Control, keyboard nav).
    if ((sdl_mod & SDL_KMOD_CTRL) != 0) {
      if (scancode == SDL_SCANCODE_SPACE ||
          scancode == SDL_SCANCODE_LEFT ||
          scancode == SDL_SCANCODE_RIGHT ||
          scancode == SDL_SCANCODE_UP ||
          scancode == SDL_SCANCODE_DOWN ||
          (scancode >= SDL_SCANCODE_F1 && scancode <= SDL_SCANCODE_F8)) {
        return true;
      }
    }

    // Intercept Option/Alt system chords (Alt+Tab, Alt+Space, Alt+Esc).
    if ((sdl_mod & SDL_KMOD_ALT) != 0) {
      if (scancode == SDL_SCANCODE_TAB || scancode == SDL_SCANCODE_SPACE || scancode == SDL_SCANCODE_ESCAPE) {
        return true;
      }
    }

    // Intercept system-bound macOS function keys (Mission Control, Launchpad, Show Desktop, Dashboard).
    if (scancode == SDL_SCANCODE_F3 ||
        scancode == SDL_SCANCODE_F4 ||
        scancode == SDL_SCANCODE_F11 ||
        scancode == SDL_SCANCODE_F12) {
      return true;
    }

    return false;
  }

  TapKeyDownDecision decide_macos_tap_key_down(
    SDL_Scancode scancode,
    uint16_t sdl_mod,
    bool is_autorepeat
  ) {
    if (!should_macos_tap_intercept_key(scancode, sdl_mod, false)) {
      return TapKeyDownDecision::PassThrough;
    }
    if (is_autorepeat) {
      return TapKeyDownDecision::SwallowRepeat;
    }
    return TapKeyDownDecision::InterceptAndForward;
  }

  ModifierKeyInfo macos_modifier_key_info(SDL_Scancode scancode) {
    switch (scancode) {
      case SDL_SCANCODE_LCTRL:
        return {SDL_KMOD_LCTRL, SDL_KMOD_CTRL, SDL_SCANCODE_RCTRL};
      case SDL_SCANCODE_RCTRL:
        return {SDL_KMOD_RCTRL, SDL_KMOD_CTRL, SDL_SCANCODE_LCTRL};
      case SDL_SCANCODE_LSHIFT:
        return {SDL_KMOD_LSHIFT, SDL_KMOD_SHIFT, SDL_SCANCODE_RSHIFT};
      case SDL_SCANCODE_RSHIFT:
        return {SDL_KMOD_RSHIFT, SDL_KMOD_SHIFT, SDL_SCANCODE_LSHIFT};
      case SDL_SCANCODE_LALT:
        return {SDL_KMOD_LALT, SDL_KMOD_ALT, SDL_SCANCODE_RALT};
      case SDL_SCANCODE_RALT:
        return {SDL_KMOD_RALT, SDL_KMOD_ALT, SDL_SCANCODE_LALT};
      case SDL_SCANCODE_LGUI:
        return {SDL_KMOD_LGUI, SDL_KMOD_GUI, SDL_SCANCODE_RGUI};
      case SDL_SCANCODE_RGUI:
        return {SDL_KMOD_RGUI, SDL_KMOD_GUI, SDL_SCANCODE_LGUI};
      default:
        return {};
    }
  }

  bool should_macos_tap_emit_modifier_up(SDL_Scancode scancode, uint16_t sdl_mod) {
    const ModifierKeyInfo info = macos_modifier_key_info(scancode);
    return info.mod_bit != 0 && (sdl_mod & info.mod_bit) == 0;
  }

  bool macos_should_capture_system_keys(
    bool streaming,
    bool capture_system_keys,
    bool window_focused,
    bool absolute_mouse_mode,
    bool mouse_captured
  ) {
    return streaming && capture_system_keys && window_focused && (absolute_mouse_mode || mouse_captured);
  }

  void pack_captured_key_user_event(SDL_Event &ev, uint32_t event_type, const CapturedKeyEvent &key_event) {
    ev = SDL_Event {};
    ev.type = event_type;
    ev.user.code = static_cast<Sint32>(key_event.action);
    ev.user.data1 = reinterpret_cast<void *>(static_cast<uintptr_t>(key_event.scancode));
    ev.user.data2 = reinterpret_cast<void *>(static_cast<uintptr_t>(key_event.sdl_mod));
  }

  CapturedKeyEvent unpack_captured_key_user_event(const SDL_Event &ev) {
    CapturedKeyEvent out {};
    const auto raw_action = static_cast<uint8_t>(ev.user.code);
    if (raw_action <= static_cast<uint8_t>(CapturedKeyAction::CapsLockTap)) {
      out.action = static_cast<CapturedKeyAction>(raw_action);
    } else {
      out.action = CapturedKeyAction::Down;
    }
    const auto raw_scancode = static_cast<uintptr_t>(reinterpret_cast<uintptr_t>(ev.user.data1));
    if (raw_scancode < static_cast<uintptr_t>(SDL_SCANCODE_COUNT)) {
      out.scancode = static_cast<SDL_Scancode>(raw_scancode);
    } else {
      out.scancode = SDL_SCANCODE_UNKNOWN;
    }
    out.sdl_mod = static_cast<uint16_t>(reinterpret_cast<uintptr_t>(ev.user.data2) & 0xFFFFU);
    return out;
  }

  TapInterceptedScancodeSet::TapInterceptedScancodeSet() {
    clear();
  }

  void TapInterceptedScancodeSet::mark(SDL_Scancode scancode) {
    const auto index = static_cast<size_t>(scancode);
    if (scancode <= SDL_SCANCODE_UNKNOWN || index >= kMaxScancodes) {
      return;
    }
    const uint64_t bit = uint64_t {1} << (index % 64);
    words_[index / 64].fetch_or(bit, std::memory_order_acq_rel);
  }

  bool TapInterceptedScancodeSet::take(SDL_Scancode scancode) {
    const auto index = static_cast<size_t>(scancode);
    if (scancode <= SDL_SCANCODE_UNKNOWN || index >= kMaxScancodes) {
      return false;
    }
    const uint64_t bit = uint64_t {1} << (index % 64);
    const uint64_t prev = words_[index / 64].fetch_and(~bit, std::memory_order_acq_rel);
    return (prev & bit) != 0;
  }

  bool TapInterceptedScancodeSet::contains(SDL_Scancode scancode) const {
    const auto index = static_cast<size_t>(scancode);
    if (scancode <= SDL_SCANCODE_UNKNOWN || index >= kMaxScancodes) {
      return false;
    }
    const uint64_t bit = uint64_t {1} << (index % 64);
    return (words_[index / 64].load(std::memory_order_acquire) & bit) != 0;
  }

  void TapInterceptedScancodeSet::clear() {
    for (auto &word : words_) {
      word.store(0, std::memory_order_release);
    }
  }

  void MacosCapsLockTracker::reset(bool initial_alpha_shift) {
    key_down_active_ = false;
    last_event_was_hid_down_ = false;
    stateless_pressed_ = false;
    has_alpha_shift_baseline_ = true;
    last_alpha_shift_ = initial_alpha_shift;
  }

  bool MacosCapsLockTracker::on_event(
    bool is_key_down,
    bool is_key_up,
    bool is_flags_changed,
    bool hid_key_down,
    uint64_t cg_flags
  ) {
    if (is_key_down) {
      if (key_down_active_) {
        return false;
      }
      key_down_active_ = true;
      return true;
    }

    if (is_key_up) {
      key_down_active_ = false;
      return false;
    }

    if (!is_flags_changed) {
      return false;
    }

    const bool alpha_shift = (cg_flags & kMacosFlagAlphaShift) != 0;
    const bool stateless = (cg_flags & (kMacosFlagAlphaShiftStateless | kMacosDeviceAlphaShiftStateless)) != 0;

    if (hid_key_down) {
      // If macOS ABC-switch mode transitions from short-tap stateless flag to held AlphaShift
      // (either turning CapsLock ON or OFF) on the same physical hold, do not emit a second duplicate tap.
      if (stateless_pressed_ && !stateless) {
        stateless_pressed_ = false;
        has_alpha_shift_baseline_ = true;
        last_alpha_shift_ = alpha_shift;
        last_event_was_hid_down_ = true;
        return false;
      }
      stateless_pressed_ = stateless;
      has_alpha_shift_baseline_ = true;
      last_alpha_shift_ = alpha_shift;
      last_event_was_hid_down_ = true;
      return true;
    }

    // Physical HID key is up when this FlagsChanged event is processed.
    if (stateless && !stateless_pressed_) {
      // Ultra-fast ABC-switch tap where HID already released before callback ran.
      stateless_pressed_ = true;
      has_alpha_shift_baseline_ = true;
      last_alpha_shift_ = alpha_shift;
      last_event_was_hid_down_ = false;
      return true;
    }

    if (last_event_was_hid_down_ && (stateless_pressed_ || alpha_shift == last_alpha_shift_)) {
      // Matching physical key-up event for the press we already emitted.
      last_event_was_hid_down_ = false;
      stateless_pressed_ = false;
      has_alpha_shift_baseline_ = true;
      last_alpha_shift_ = alpha_shift;
      return false;
    }

    if (stateless_pressed_ && !stateless) {
      // Matching release event for an ultra-fast stateless tap.
      stateless_pressed_ = false;
      has_alpha_shift_baseline_ = true;
      last_alpha_shift_ = alpha_shift;
      return false;
    }

    // Toggle-only FlagsChanged (e.g. standard toggle-OFF press, Bluetooth keyboard, or fast tap)
    // with an AlphaShift edge.
    last_event_was_hid_down_ = false;
    const bool alpha_changed = !has_alpha_shift_baseline_ ? alpha_shift : (alpha_shift != last_alpha_shift_);
    has_alpha_shift_baseline_ = true;
    last_alpha_shift_ = alpha_shift;
    return alpha_changed;
  }

}  // namespace sidelantern::player
