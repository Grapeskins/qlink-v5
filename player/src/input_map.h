/**
 * @file player/src/input_map.h
 * @brief SDL3 keyboard, mouse, hotkey, and gamepad mappings for moonlight-common-c.
 */
#pragma once

#include <cstdint>
#include <Limelight.h>
#include <SDL3/SDL.h>

namespace sidelantern::player {

  /**
   * @brief Windows Virtual-Key mapping for an SDL scancode.
   */
  struct KeyMapping {
    short vk = 0;  ///< Windows Virtual-Key code (`VK_*`), or `0` if unmapped.
    bool extended = false;  ///< Whether the key requires `MODIFIER_EXTENDED` (0xE0 scancode prefix).
  };

  /**
   * @brief Local player hotkeys intercepted before forwarding to the remote host.
   */
  enum class LocalHotkey {
    None,  ///< Not a local hotkey; forward to host.
    Quit,  ///< `Ctrl+Alt+Shift+Q`: disconnect and exit cleanly.
    ToggleGrab,  ///< `Ctrl+Alt+Shift+Z`: toggle mouse/keyboard grab.
    ToggleFullscreen,  ///< `Ctrl+Alt+Shift+F`: toggle fullscreen window mode.
    ToggleStatsOverlay,  ///< `Ctrl+Alt+Shift+S`: toggle on-screen performance overlay HUD.
    ToggleMic,  ///< `Ctrl+Alt+Shift+M`: toggle microphone mute or manual capture.
  };

  /**
   * @brief Map a physical `SDL_Scancode` to its Windows Virtual-Key (`VK_*`) equivalent.
   *
   * @param scancode SDL physical key scancode.
   * @return Populated `KeyMapping` with `vk == 0` when unmapped.
   */
  KeyMapping sdl_scancode_to_vk(SDL_Scancode scancode);

  /**
   * @brief Convert SDL modifier bitmask and extended flag to `moonlight-common-c` modifier flags.
   *
   * @param sdl_mod SDL `SDL_KMOD_*` bitmask.
   * @param extended `true` if the target key is an extended key (`MODIFIER_EXTENDED`).
   * @return Bitmask of `MODIFIER_*` flags.
   */
  char sdl_keymod_to_li_modifiers(uint16_t sdl_mod, bool extended);

  /**
   * @brief Combine SDL event modifiers, live modifier state, and physical Ctrl/Alt/Shift key states.
   *
   * On Windows with IME or Alt-key interception, `ev.key.mod` can miss modifier bits even
   * while the physical Ctrl/Alt/Shift keys are held. Merging physical key state ensures local
   * escape hotkeys (`Ctrl+Alt+Shift+Q/Z/F/S`) always trigger reliably.
   *
   * @param event_mod Modifier bitmask from `SDL_KeyboardEvent::mod`.
   * @param live_mod Modifier bitmask from `SDL_GetModState()`.
   * @param ctrl_down Whether left or right Ctrl physical scancode is currently pressed.
   * @param alt_down Whether left or right Alt physical scancode is currently pressed.
   * @param shift_down Whether left or right Shift physical scancode is currently pressed.
   * @return Combined `SDL_KMOD_*` bitmask suitable for `detect_local_hotkey()`.
   */
  uint16_t combine_physical_modifier_mask(
    uint16_t event_mod,
    uint16_t live_mod,
    bool ctrl_down,
    bool alt_down,
    bool shift_down
  );

  /**
   * @brief Detect built-in `Ctrl+Alt+Shift+<key>` local player hotkeys.
   *
   * @param scancode Pressed key scancode.
   * @param sdl_mod Active SDL `SDL_KMOD_*` modifier bitmask.
   * @return Detected `LocalHotkey`, or `LocalHotkey::None`.
   */
  LocalHotkey detect_local_hotkey(SDL_Scancode scancode, uint16_t sdl_mod);

  /**
   * @brief Map an SDL mouse button constant (`SDL_BUTTON_*`) to a Moonlight `BUTTON_*` constant.
   *
   * @param sdl_button SDL button index.
   * @return Moonlight `BUTTON_*` code, or `0` if unsupported.
   */
  int sdl_mouse_button_to_li(uint8_t sdl_button);

  /**
   * @brief Map an `SDL_GamepadButton` to its Moonlight controller button bitflag.
   *
   * @param button SDL gamepad button enum.
   * @return Moonlight `*_FLAG` bitmask, or `0` if unmapped.
   */
  int sdl_controller_button_to_li_flag(SDL_GamepadButton button);

}  // namespace sidelantern::player
