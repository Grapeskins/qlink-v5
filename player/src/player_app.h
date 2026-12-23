/**
 * @file player/src/player_app.h
 * @brief Main-thread SDL3 window/renderer/input loop and moonlight-common-c session manager.
 */
#pragma once

#include "audio_player.h"
#include "input_map.h"
#include "win_drop_target.h"
#include "ipc.h"
#include "macos_key_capture_logic.h"
#include "mic_forwarder.h"
#include "stats_overlay.h"
#include "video_decoder.h"

#if defined(__APPLE__)
  #include "macos_key_capture.h"
#elif defined(_WIN32)
struct ID3D11Device;
struct ID3D11DeviceContext;
struct ID3D11VideoDevice;
struct ID3D11VideoContext;
struct ID3D11VideoContext1;
struct ID3D11VideoProcessorEnumerator;
struct ID3D11VideoProcessor;
struct ID3D11VideoProcessorOutputView;
#endif

#include <array>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <Limelight.h>
#include <memory>
#include <mutex>
#include <queue>
#include <SDL3/SDL.h>
#include <string>
#include <thread>
#include <unordered_map>

namespace sidelantern::player {

  /**
   * @brief Compute an aspect-ratio-preserving letterbox/pillarbox destination rectangle.
   *
   * @param output_w Render target width in pixels.
   * @param output_h Render target height in pixels.
   * @param video_w Video frame width in pixels.
   * @param video_h Video frame height in pixels.
   * @return Centered destination `SDL_Rect`.
   */
  SDL_Rect compute_video_dst_rect(int output_w, int output_h, int video_w, int video_h);

  /**
   * @brief Coordinates stdin NDJSON IPC, moonlight-common-c streaming, and main-thread SDL3 UI.
   */
  class PlayerApp {
  public:
    /**
     * @brief Construct the player application wired to the given input/output streams.
     *
     * @param input Stdin stream for NDJSON commands (defaults to `std::cin`).
     * @param output Stdout stream for NDJSON events (defaults to `std::cout`).
     */
    explicit PlayerApp(std::istream &input = std::cin, std::ostream &output = std::cout);

    /**
     * @brief Destroy the player application and release any remaining resources.
     */
    ~PlayerApp();

    PlayerApp(const PlayerApp &) = delete;
    PlayerApp &operator=(const PlayerApp &) = delete;

    /**
     * @brief Run the `--ipc-stdio` session lifecycle on the calling (main) thread.
     *
     * @return Process exit code (`0` on clean exit, non-zero on fatal failure).
     */
    int run();

  private:
    /**
     * @brief Shared synchronization state safely held by both `PlayerApp` and the stdin reader thread.
     */
    struct SharedIpcState {
      std::mutex mutex;  ///< Guards `commands` and `stdin_eof`.
      std::condition_variable cv;  ///< Signals newly queued commands or stdin EOF.
      std::queue<IpcCommand> commands;  ///< Pending parsed IPC commands.
      bool stdin_eof = false;  ///< `true` once stdin reaches EOF or error.
      std::atomic<bool> stop_requested {false};  ///< Set when stop/quit has been requested.
      std::mutex sdl_mutex;  ///< Serializes `SDL_PushEvent` calls against `SDL_Quit` teardown.
      bool sdl_alive = false;  ///< `true` while SDL is initialized and safe for `SDL_PushEvent`.
      uint32_t sdl_wake_event = 0;  ///< Registered SDL user event ID for waking main loop.
      uint32_t sdl_captured_key_event = 0;  ///< Registered SDL user event ID for tap-captured macOS keys.
      std::shared_ptr<IpcEmitter> emitter;  ///< Thread-safe stdout NDJSON emitter.
    };

    /**
     * @brief Tracked state for one connected `SDL_Gamepad`.
     */
    struct GamepadSlot {
      SDL_Gamepad *controller = nullptr;  ///< Opened SDL3 gamepad handle.
      SDL_JoystickID instance_id = 0;  ///< SDL joystick instance ID.
      int buttons = 0;  ///< Current Moonlight button bitmask.
      uint8_t left_trigger = 0;  ///< Normalized left trigger `[0, 255]`.
      uint8_t right_trigger = 0;  ///< Normalized right trigger `[0, 255]`.
      int16_t lx = 0;  ///< Left stick X axis.
      int16_t ly = 0;  ///< Left stick Y axis (up-positive for Moonlight).
      int16_t rx = 0;  ///< Right stick X axis.
      int16_t ry = 0;  ///< Right stick Y axis (up-positive for Moonlight).
    };

    /**
     * @brief Wake the main-thread SDL event loop if SDL is active.
     *
     * @param shared Shared IPC state containing the registered SDL event type.
     */
    static void push_sdl_wake_event(const std::shared_ptr<SharedIpcState> &shared);

    /**
     * @brief Enqueue an intercepted macOS keyboard event onto the main-thread SDL event queue.
     *
     * @param shared Shared IPC state containing SDL liveness guard and custom event type.
     * @param key_event Intercepted key payload from `MacosKeyCapture`.
     */
    static void push_sdl_captured_key_event(
      const std::shared_ptr<SharedIpcState> &shared,
      const CapturedKeyEvent &key_event
    );

    /**
     * @brief Background reader loop parsing NDJSON commands from stdin.
     *
     * @param input Input stream to read lines from.
     * @param shared Shared IPC state for queuing commands and emitting parse errors.
     */
    static void stdin_reader_loop(std::istream *input, std::shared_ptr<SharedIpcState> shared);

    /**
     * @brief Initialize SDL3 window, renderer, texture state, and attached gamepads on the main thread.
     *
     * @param cmd Start parameters controlling title, dimensions, fullscreen, HDR, and key grab.
     * @param error_out Human-readable error message on failure.
     * @return `true` on success, `false` otherwise.
     */
    bool init_sdl_session(const StartCommand &cmd, std::string &error_out);

    /**
     * @brief Tear down SDL3 window, renderer, texture, gamepads, and SDL subsystems on the main thread.
     */
    void shutdown_sdl_session();

    /**
     * @brief Start `LiStartConnection` on a background worker thread.
     */
    void start_connection_worker();

    /**
     * @brief Interrupt and cleanly stop the active `moonlight-common-c` session.
     */
    void stop_connection_worker();

    /**
     * @brief Process queued IPC commands from stdin while the SDL loop is active.
     */
    void drain_ipc_commands();

    /**
     * @brief Handle one SDL event on the main thread.
     *
     * @param event SDL event polled from the OS queue.
     */
    void handle_sdl_event(const SDL_Event &event);

    /**
     * @brief Process a keyboard event captured by the macOS `CGEventTap` on the main thread.
     *
     * @param key_ev Unpacked captured key payload.
     */
    void handle_captured_key_event(const CapturedKeyEvent &key_ev);

    /**
     * @brief Apply keyboard grab and relative mouse mode based on current capture state.
     */
    void apply_input_grab();
    void update_cursor_visibility();

    /**
     * @brief Toggle fullscreen desktop mode on the SDL window.
     */
    void toggle_fullscreen();

#ifdef _WIN32
    void init_d3d11_zero_copy();
    void release_d3d11_video_processor();
    void shutdown_d3d11_zero_copy();
    bool ensure_d3d11_zero_copy_texture(int width, int height, bool hdr);
    bool render_d3d11_zero_copy_frame(const DecodedFrame &frame, bool current_hdr);
    bool fallback_d3d11_frame_to_software(DecodedFrame &frame);
#endif

    /**
     * @brief Upload the latest decoded frame (if any) and present to the SDL renderer.
     *
     * @param force_redraw `true` to re-present the existing texture (e.g. after window resize).
     */
    void render_if_needed(bool force_redraw);

    /**
     * @brief Emit a `stats` NDJSON event once per second while streaming.
     */
    void maybe_emit_stats();

    /**
     * @brief Release all keys currently held down on the remote host.
     */
    void release_pressed_keys();

    /**
     * @brief Check and execute any built-in `Ctrl+Alt+Shift+<key>` local player hotkey.
     *
     * @param scancode Pressed physical key scancode.
     * @param effective_mod Combined active SDL `SDL_KMOD_*` modifier bitmask.
     * @return `true` if a local hotkey was handled and should not be forwarded to the host.
     */
    bool handle_local_hotkey(SDL_Scancode scancode, uint16_t effective_mod);

    /**
     * @brief Forward a key-down or key-up transition to the remote host and update `pressed_keys_`.
     *
     * @param scancode Physical SDL key scancode.
     * @param is_down `true` for key press, `false` for key release.
     * @param sdl_mod Active SDL `SDL_KMOD_*` modifier bitmask.
     */
    void send_key_event(SDL_Scancode scancode, bool is_down, uint16_t sdl_mod);

    /**
     * @brief Ensure modifiers reported in `sdl_mod` are pressed on the remote host before a captured chord key.
     *
     * @param sdl_mod Active SDL `SDL_KMOD_*` modifier bitmask from the intercepted event.
     */
    void sync_missing_modifiers_down(uint16_t sdl_mod);

    /**
     * @brief Emit a complete paired `VK_CAPITAL` key-down and key-up pulse without tracking it as held.
     */
    void send_capslock_tap_pulse();

    /**
     * @brief Announce all pre-connected game controllers to the host once streaming begins.
     */
    void announce_connected_gamepads();

    /**
     * @brief Open a newly attached gamepad and notify the host via Moonlight.
     *
     * @param instance_id SDL joystick instance ID.
     */
    void add_gamepad(SDL_JoystickID instance_id);

    /**
     * @brief Close a detached gamepad and notify the host of removal.
     *
     * @param instance_id SDL joystick instance ID.
     */
    void remove_gamepad(SDL_JoystickID instance_id);

    /**
     * @brief Find the slot index for an attached controller instance ID.
     *
     * @param instance_id SDL joystick instance ID.
     * @return Slot index in `[0, 15]`, or `-1` if not found.
     */
    int find_gamepad_slot(SDL_JoystickID instance_id) const;

    /**
     * @brief Compute the 16-bit active gamepad bitmask across all attached slots.
     *
     * @return Bitmask of connected controller slots.
     */
    uint16_t active_gamepad_mask() const;

    /**
     * @brief Transmit current state for the specified controller slot to the host.
     *
     * @param slot_index Slot index in `[0, 15]`.
     */
    void send_gamepad_state(int slot_index);

    // moonlight-common-c static callback trampolines
    static void cb_stage_starting(int stage);
    static void cb_stage_complete(int stage);
    static void cb_stage_failed(int stage, int error_code);
    static void cb_connection_started();
    static void cb_connection_terminated(int error_code);
    static void cb_log_message(const char *format, ...);
    static void cb_set_hdr_mode(bool hdr_enabled);
    static void cb_rumble(unsigned short controller_number, unsigned short low_freq, unsigned short high_freq);
    static void cb_rumble_triggers(uint16_t controller_number, uint16_t left_trigger, uint16_t right_trigger);

    static int cb_video_setup(int video_format, int width, int height, int redraw_rate, void *context, int dr_flags);
    static void cb_video_start();
    static void cb_video_stop();
    static void cb_video_cleanup();
    static int cb_video_submit(PDECODE_UNIT decode_unit);

    static int cb_audio_init(int audio_config, const POPUS_MULTISTREAM_CONFIGURATION opus_config, void *context, int ar_flags);
    static void cb_audio_start();
    static void cb_audio_stop();
    static void cb_audio_cleanup();
    static void cb_audio_decode_and_play(char *sample_data, int sample_length);

    std::istream &input_;  ///< Stdin reference for the reader thread.
    std::shared_ptr<SharedIpcState> shared_;  ///< Shared IPC queue & emitter state.
    std::thread stdin_thread_;  ///< Dedicated stdin NDJSON reader thread.
    std::thread connection_thread_;  ///< Background `LiStartConnection` worker thread.

    StartCommand active_start_;  ///< Active session parameters (kept alive for `SERVER_INFORMATION`).
    VideoDecoder video_decoder_;  ///< FFmpeg video decoder.
    AudioPlayer audio_player_;  ///< Opus + SDL3 audio player.
    MicForwarder mic_forwarder_;  ///< mTLS WSS microphone forwarding client.
    SDL_FRect mic_hud_rect_ {};  ///< Last rendered mic pill rect in renderer output coordinates.
    std::atomic<bool> mic_hud_dirty_ {false};  ///< True when mic HUD state changed and needs redraw.
    std::vector<std::string> pending_drop_paths_;  ///< Files/folders collected between DROP_BEGIN and DROP_COMPLETE.
#ifdef _WIN32
    WinDropTarget win_drop_target_;  ///< Native Windows OLE drag-and-drop handler with translucent ghost preview.
    bool ole_initialized_ = false;  ///< `true` when `OleInitialize` succeeded before `SDL_Init`.
    ID3D11Device *d3d11_device_ = nullptr;  ///< AddRef'd SDL3 D3D11 device for zero-copy rendering.
    ID3D11DeviceContext *d3d11_context_ = nullptr;  ///< Immediate D3D11 context.
    ID3D11VideoDevice *d3d11_video_device_ = nullptr;  ///< D3D11 video device interface for VideoProcessorBlt.
    ID3D11VideoContext *d3d11_video_context_ = nullptr;  ///< D3D11 video context interface.
    ID3D11VideoContext1 *d3d11_video_context1_ = nullptr;  ///< Optional D3D11.1 video context for DXGI colorspace control.
    ID3D11VideoProcessorEnumerator *d3d11_vp_enum_ = nullptr;  ///< Cached video processor enumerator.
    ID3D11VideoProcessor *d3d11_vp_ = nullptr;  ///< Cached hardware video processor.
    ID3D11VideoProcessorOutputView *d3d11_vp_out_view_ = nullptr;  ///< Output view bound to `texture_`.
#endif
    bool zero_copy_render_active_ = false;  ///< `true` when the active frame was presented via GPU zero-copy.
    TransferToast transfer_toast_ {};  ///< Current drag-and-drop transfer progress toast.
    bool transfer_toast_dirty_ = false;  ///< True when transfer toast changed and needs redraw.

    SDL_Window *window_ = nullptr;  ///< Main SDL3 presentation window.
    SDL_Renderer *renderer_ = nullptr;  ///< Accelerated/vsync SDL3 renderer.
    SDL_Texture *texture_ = nullptr;  ///< Streaming P010/NV12/IYUV video texture.
    int texture_width_ = 0;  ///< Current texture width in pixels.
    int texture_height_ = 0;  ///< Current texture height in pixels.
    FramePixelFormat texture_format_ = FramePixelFormat::None;  ///< Current texture pixel format.
    bool texture_hdr_ = false;  ///< Whether `texture_` was created with HDR10 (BT.2020 PQ) colorspace.
    DecodedFrame render_frame_;  ///< Main-thread reusable frame buffer.
    bool sdl_initialized_ = false;  ///< `true` when `SDL_Init` succeeded.
    uint32_t sdl_wake_event_ = 0;  ///< Main-thread cached SDL wake event ID.
    uint32_t sdl_captured_key_event_ = 0;  ///< Main-thread cached SDL event ID for tap-captured macOS keys.

    bool capture_system_keys_ = false;  ///< Current `captureSystemKeys` setting.
    bool show_stats_overlay_ = false;  ///< Current `showStatsOverlay` HUD visibility flag.
    bool stats_overlay_top_left_ = false;  ///< `false` (default) = top-right; `true` = top-left.
    bool absolute_mouse_mode_ = false;  ///< `true` when configured for absolute mouse mode.
    bool mouse_captured_ = false;  ///< Current relative mouse capture toggle.
    bool window_focused_ = false;  ///< `true` while the SDL player window holds input focus.
    bool mouse_inside_window_ = false;  ///< `true` while the pointer is inside the SDL player window.
#if defined(__APPLE__)
    std::unique_ptr<MacosKeyCapture> macos_key_capture_;  ///< Native macOS `CGEventTap` shortcut/CapsLock capture.
    bool macos_key_capture_attempted_ = false;  ///< Ensures Accessibility warning is only triggered once per session.
#endif
    float rel_mouse_x_acc_ = 0.0f;  ///< Sub-pixel fractional X delta accumulator for relative mouse motion.
    float rel_mouse_y_acc_ = 0.0f;  ///< Sub-pixel fractional Y delta accumulator for relative mouse motion.
    bool initial_grab_applied_ = false;  ///< Ensures auto-capture runs only once on stream start.
    bool initial_gamepads_announced_ = false;  ///< Ensures pre-connected gamepads are announced once on stream start.
    bool fullscreen_ = false;  ///< Current fullscreen mode state.
    bool running_ = false;  ///< Main-thread SDL event loop active flag.
    bool exited_by_stdin_ = false;  ///< `true` when exit originated from stdin `stop` or EOF.
    std::unordered_map<int, KeyMapping> pressed_keys_;  ///< Scancodes currently pressed on the remote host.

    std::atomic<bool> connecting_ {false};  ///< `true` while `LiStartConnection` is in progress.
    std::atomic<bool> streaming_ {false};  ///< `true` while connected and streaming media.
    std::atomic<bool> connection_started_ {false};  ///< `true` if `LiStartConnection` succeeded.
    std::atomic<bool> hdr_active_ {false};  ///< `true` when host reports active HDR10 output.
    std::atomic<bool> terminal_event_emitted_ {false};  ///< Prevents duplicate `stopped`/`error` events.
    std::atomic<int> exit_code_ {0};  ///< Process return code.

    std::chrono::steady_clock::time_point last_stats_time_;  ///< Timestamp of last emitted `stats` event.
    bool stats_clock_initialized_ = false;  ///< `true` once `last_stats_time_` has been anchored post-connect.
    PlayerStats last_stats_ {};  ///< Most recently computed stats snapshot for the on-screen HUD.
    double measured_bitrate_mbps_ = 0.0;  ///< Most recently measured incoming video bitrate in Mbps.
    uint32_t last_rtp_video_packets_ = 0;  ///< Previous cumulative RTP video packet counter.
    uint32_t last_rtp_fec_packets_ = 0;  ///< Previous cumulative RTP FEC packet counter.
    bool stall_detected_ = false;  ///< `true` when RTP video packets arrived with zero assembled frames.
    uint64_t render_time_us_sum_ = 0;  ///< Sum of frame upload/draw submission times in microseconds (excl. VSync).
    uint64_t render_time_samples_ = 0;  ///< Number of frame render timing samples in the current stats interval.
    std::atomic<int> active_video_format_ {0};  ///< Negotiated `VIDEO_FORMAT_*` from `cb_video_setup`.
    mutable std::mutex gamepads_mutex_;  ///< Guards `gamepads_` against rumble callbacks.
    std::array<GamepadSlot, 16> gamepads_ {};  ///< Connected SDL game controller slots.
  };

}  // namespace sidelantern::player
