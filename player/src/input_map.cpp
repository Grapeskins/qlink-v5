/**
 * @file player/src/input_map.cpp
 * @brief SDL3-to-Moonlight input translation tables and local hotkey detection.
 */
#include "input_map.h"

namespace sidelantern::player {

  KeyMapping sdl_scancode_to_vk(SDL_Scancode scancode) {
    // Letters A-Z (0x41 - 0x5A)
    if (scancode >= SDL_SCANCODE_A && scancode <= SDL_SCANCODE_Z) {
      return {static_cast<short>(0x41 + (scancode - SDL_SCANCODE_A)), false};
    }

    // Top-row digits 1-9 (0x31 - 0x39) and 0 (0x30)
    if (scancode >= SDL_SCANCODE_1 && scancode <= SDL_SCANCODE_9) {
      return {static_cast<short>(0x31 + (scancode - SDL_SCANCODE_1)), false};
    }
    if (scancode == SDL_SCANCODE_0) {
      return {0x30, false};
    }

    // Function keys F1-F12 (0x70 - 0x7B) and F13-F24 (0x7C - 0x87)
    if (scancode >= SDL_SCANCODE_F1 && scancode <= SDL_SCANCODE_F12) {
      return {static_cast<short>(0x70 + (scancode - SDL_SCANCODE_F1)), false};
    }
    if (scancode >= SDL_SCANCODE_F13 && scancode <= SDL_SCANCODE_F24) {
      return {static_cast<short>(0x7C + (scancode - SDL_SCANCODE_F13)), false};
    }

    // Numpad digits 1-9 (0x61 - 0x69) and 0 (0x60)
    if (scancode >= SDL_SCANCODE_KP_1 && scancode <= SDL_SCANCODE_KP_9) {
      return {static_cast<short>(0x61 + (scancode - SDL_SCANCODE_KP_1)), false};
    }
    if (scancode == SDL_SCANCODE_KP_0) {
      return {0x60, false};
    }

    switch (scancode) {
      // Editing & whitespace
      case SDL_SCANCODE_RETURN:
        return {0x0D, false};  // VK_RETURN
      case SDL_SCANCODE_ESCAPE:
        return {0x1B, false};  // VK_ESCAPE
      case SDL_SCANCODE_BACKSPACE:
        return {0x08, false};  // VK_BACK
      case SDL_SCANCODE_TAB:
        return {0x09, false};  // VK_TAB
      case SDL_SCANCODE_SPACE:
        return {0x20, false};  // VK_SPACE

      // Punctuation / OEM keys (US layout)
      case SDL_SCANCODE_MINUS:
        return {0xBD, false};  // VK_OEM_MINUS
      case SDL_SCANCODE_EQUALS:
        return {0xBB, false};  // VK_OEM_PLUS
      case SDL_SCANCODE_LEFTBRACKET:
        return {0xDB, false};  // VK_OEM_4
      case SDL_SCANCODE_RIGHTBRACKET:
        return {0xDD, false};  // VK_OEM_6
      case SDL_SCANCODE_BACKSLASH:
      case SDL_SCANCODE_NONUSHASH:
        return {0xDC, false};  // VK_OEM_5
      case SDL_SCANCODE_SEMICOLON:
        return {0xBA, false};  // VK_OEM_1
      case SDL_SCANCODE_APOSTROPHE:
        return {0xDE, false};  // VK_OEM_7
      case SDL_SCANCODE_GRAVE:
        return {0xC0, false};  // VK_OEM_3
      case SDL_SCANCODE_COMMA:
        return {0xBC, false};  // VK_OEM_COMMA
      case SDL_SCANCODE_PERIOD:
        return {0xBE, false};  // VK_OEM_PERIOD
      case SDL_SCANCODE_SLASH:
        return {0xBF, false};  // VK_OEM_2
      case SDL_SCANCODE_NONUSBACKSLASH:
        return {0xE2, false};  // VK_OEM_102

      // Lock & system keys
      case SDL_SCANCODE_CAPSLOCK:
        return {0x14, false};  // VK_CAPITAL
      case SDL_SCANCODE_PRINTSCREEN:
        return {0x2C, true};  // VK_SNAPSHOT
      case SDL_SCANCODE_SCROLLLOCK:
        return {0x91, false};  // VK_SCROLL
      case SDL_SCANCODE_PAUSE:
        return {0x13, false};  // VK_PAUSE
      case SDL_SCANCODE_NUMLOCKCLEAR:
        return {0x90, true};  // VK_NUMLOCK

      // Navigation cluster (extended)
      case SDL_SCANCODE_INSERT:
        return {0x2D, true};  // VK_INSERT
      case SDL_SCANCODE_HOME:
        return {0x24, true};  // VK_HOME
      case SDL_SCANCODE_PAGEUP:
        return {0x21, true};  // VK_PRIOR
      case SDL_SCANCODE_DELETE:
        return {0x2E, true};  // VK_DELETE
      case SDL_SCANCODE_END:
        return {0x23, true};  // VK_END
      case SDL_SCANCODE_PAGEDOWN:
        return {0x22, true};  // VK_NEXT
      case SDL_SCANCODE_RIGHT:
        return {0x27, true};  // VK_RIGHT
      case SDL_SCANCODE_LEFT:
        return {0x25, true};  // VK_LEFT
      case SDL_SCANCODE_DOWN:
        return {0x28, true};  // VK_DOWN
      case SDL_SCANCODE_UP:
        return {0x26, true};  // VK_UP

      // Numpad operators
      case SDL_SCANCODE_KP_DIVIDE:
        return {0x6F, true};  // VK_DIVIDE
      case SDL_SCANCODE_KP_MULTIPLY:
        return {0x6A, false};  // VK_MULTIPLY
      case SDL_SCANCODE_KP_MINUS:
        return {0x6D, false};  // VK_SUBTRACT
      case SDL_SCANCODE_KP_PLUS:
        return {0x6B, false};  // VK_ADD
      case SDL_SCANCODE_KP_ENTER:
        return {0x0D, true};  // VK_RETURN (extended)
      case SDL_SCANCODE_KP_PERIOD:
        return {0x6E, false};  // VK_DECIMAL

      // Modifiers & menu
      case SDL_SCANCODE_LCTRL:
        return {0xA2, false};  // VK_LCONTROL
      case SDL_SCANCODE_LSHIFT:
        return {0xA0, false};  // VK_LSHIFT
      case SDL_SCANCODE_LALT:
        return {0xA4, false};  // VK_LMENU
      case SDL_SCANCODE_LGUI:
        return {0x5B, true};  // VK_LWIN
      case SDL_SCANCODE_RCTRL:
        return {0xA3, true};  // VK_RCONTROL
      case SDL_SCANCODE_RSHIFT:
        return {0xA1, false};  // VK_RSHIFT
      case SDL_SCANCODE_RALT:
        return {0xA5, true};  // VK_RMENU
      case SDL_SCANCODE_RGUI:
        return {0x5C, true};  // VK_RWIN
      case SDL_SCANCODE_APPLICATION:
        return {0x5D, true};  // VK_APPS

      // Media / volume
      case SDL_SCANCODE_MUTE:
        return {0xAD, true};  // VK_VOLUME_MUTE
      case SDL_SCANCODE_VOLUMEDOWN:
        return {0xAE, true};  // VK_VOLUME_DOWN
      case SDL_SCANCODE_VOLUMEUP:
        return {0xAF, true};  // VK_VOLUME_UP
      case SDL_SCANCODE_MEDIA_NEXT_TRACK:
        return {0xB0, true};  // VK_MEDIA_NEXT_TRACK
      case SDL_SCANCODE_MEDIA_PREVIOUS_TRACK:
        return {0xB1, true};  // VK_MEDIA_PREV_TRACK
      case SDL_SCANCODE_MEDIA_STOP:
        return {0xB2, true};  // VK_MEDIA_STOP
      case SDL_SCANCODE_MEDIA_PLAY:
      case SDL_SCANCODE_MEDIA_PLAY_PAUSE:
        return {0xB3, true};  // VK_MEDIA_PLAY_PAUSE

      default:
        return {0, false};
    }
  }

  char sdl_keymod_to_li_modifiers(uint16_t sdl_mod, bool extended) {
    char modifiers = 0;
    if ((sdl_mod & SDL_KMOD_SHIFT) != 0) {
      modifiers |= MODIFIER_SHIFT;
    }
    if ((sdl_mod & SDL_KMOD_CTRL) != 0) {
      modifiers |= MODIFIER_CTRL;
    }
    if ((sdl_mod & SDL_KMOD_ALT) != 0) {
      modifiers |= MODIFIER_ALT;
    }
    if ((sdl_mod & SDL_KMOD_GUI) != 0) {
      modifiers |= MODIFIER_META;
    }
    if (extended) {
      modifiers |= MODIFIER_EXTENDED;
    }
    return modifiers;
  }

  uint16_t combine_physical_modifier_mask(
    uint16_t event_mod,
    uint16_t live_mod,
    bool ctrl_down,
    bool alt_down,
    bool shift_down
  ) {
    uint16_t combined = static_cast<uint16_t>(event_mod | live_mod);
    if (ctrl_down) {
      combined = static_cast<uint16_t>(combined | SDL_KMOD_LCTRL);
    }
    if (alt_down) {
      combined = static_cast<uint16_t>(combined | SDL_KMOD_LALT);
    }
    if (shift_down) {
      combined = static_cast<uint16_t>(combined | SDL_KMOD_LSHIFT);
    }
    return combined;
  }

  LocalHotkey detect_local_hotkey(SDL_Scancode scancode, uint16_t sdl_mod) {
    const bool has_ctrl = (sdl_mod & SDL_KMOD_CTRL) != 0;
    const bool has_alt = (sdl_mod & SDL_KMOD_ALT) != 0;
    const bool has_shift = (sdl_mod & SDL_KMOD_SHIFT) != 0;
    if (!has_ctrl || !has_alt || !has_shift) {
      return LocalHotkey::None;
    }
    switch (scancode) {
      case SDL_SCANCODE_Q:
        return LocalHotkey::Quit;
      case SDL_SCANCODE_Z:
        return LocalHotkey::ToggleGrab;
      case SDL_SCANCODE_F:
        return LocalHotkey::ToggleFullscreen;
      case SDL_SCANCODE_S:
        return LocalHotkey::ToggleStatsOverlay;
      case SDL_SCANCODE_M:
        return LocalHotkey::ToggleMic;
      default:
        return LocalHotkey::None;
    }
  }

  int sdl_mouse_button_to_li(uint8_t sdl_button) {
    switch (sdl_button) {
      case SDL_BUTTON_LEFT:
        return BUTTON_LEFT;
      case SDL_BUTTON_MIDDLE:
        return BUTTON_MIDDLE;
      case SDL_BUTTON_RIGHT:
        return BUTTON_RIGHT;
      case SDL_BUTTON_X1:
        return BUTTON_X1;
      case SDL_BUTTON_X2:
        return BUTTON_X2;
      default:
        return 0;
    }
  }

  int sdl_controller_button_to_li_flag(SDL_GamepadButton button) {
    switch (button) {
      case SDL_GAMEPAD_BUTTON_SOUTH:
        return A_FLAG;
      case SDL_GAMEPAD_BUTTON_EAST:
        return B_FLAG;
      case SDL_GAMEPAD_BUTTON_WEST:
        return X_FLAG;
      case SDL_GAMEPAD_BUTTON_NORTH:
        return Y_FLAG;
      case SDL_GAMEPAD_BUTTON_BACK:
        return BACK_FLAG;
      case SDL_GAMEPAD_BUTTON_GUIDE:
        return SPECIAL_FLAG;
      case SDL_GAMEPAD_BUTTON_START:
        return PLAY_FLAG;
      case SDL_GAMEPAD_BUTTON_LEFT_STICK:
        return LS_CLK_FLAG;
      case SDL_GAMEPAD_BUTTON_RIGHT_STICK:
        return RS_CLK_FLAG;
      case SDL_GAMEPAD_BUTTON_LEFT_SHOULDER:
        return LB_FLAG;
      case SDL_GAMEPAD_BUTTON_RIGHT_SHOULDER:
        return RB_FLAG;
      case SDL_GAMEPAD_BUTTON_DPAD_UP:
        return UP_FLAG;
      case SDL_GAMEPAD_BUTTON_DPAD_DOWN:
        return DOWN_FLAG;
      case SDL_GAMEPAD_BUTTON_DPAD_LEFT:
        return LEFT_FLAG;
      case SDL_GAMEPAD_BUTTON_DPAD_RIGHT:
        return RIGHT_FLAG;
      case SDL_GAMEPAD_BUTTON_MISC1:
        return MISC_FLAG;
      case SDL_GAMEPAD_BUTTON_RIGHT_PADDLE1:
        return PADDLE1_FLAG;
      case SDL_GAMEPAD_BUTTON_LEFT_PADDLE1:
        return PADDLE2_FLAG;
      case SDL_GAMEPAD_BUTTON_RIGHT_PADDLE2:
        return PADDLE3_FLAG;
      case SDL_GAMEPAD_BUTTON_LEFT_PADDLE2:
        return PADDLE4_FLAG;
      case SDL_GAMEPAD_BUTTON_TOUCHPAD:
        return TOUCHPAD_FLAG;
      default:
        return 0;
    }
  }

}  // namespace sidelantern::player
