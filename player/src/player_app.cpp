/**
 * @file player/src/player_app.cpp
 * @brief Main-thread SDL3 presentation/input loop and moonlight-common-c session lifecycle.
 */
#include "player_app.h"

#include "stats_overlay.h"
#include "stream_config.h"

#include <algorithm>
#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <optional>
#include <utility>
#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <ole2.h>
#include <d3d10.h>
#include <d3d11.h>
#include <d3d11_1.h>
#include <d3d11_4.h>
#include <dxgi1_4.h>
#endif

namespace sidelantern::player {

  namespace {

#ifdef _WIN32
    constexpr IID kIidD3d10Multithread = {
      0x9b7e4e00, 0x342c, 0x4106, { 0xa1, 0x9f, 0x4f, 0x27, 0x04, 0xf6, 0x89, 0xf0 }
    };
    constexpr IID kIidD3d11VideoDevice = {
      0x10ec4d5b, 0x975a, 0x4689, { 0xb9, 0xe4, 0xd0, 0xaa, 0xc3, 0x0f, 0xe3, 0x33 }
    };
    constexpr IID kIidD3d11VideoContext = {
      0x61f21c45, 0x3c0e, 0x4a74, { 0x9c, 0xea, 0x67, 0x10, 0x0d, 0x9a, 0xd5, 0xe4 }
    };
    constexpr IID kIidD3d11VideoContext1 = {
      0xa7f026da, 0xa5f8, 0x4487, { 0xa5, 0x64, 0x15, 0xe3, 0x43, 0x57, 0x65, 0x1e }
    };
#endif

    std::atomic<PlayerApp *> g_active_player {nullptr};

    /**
     * @brief Clamp an integer into the signed 16-bit range.
     *
     * @param value Input integer.
     * @return Clamped `short`.
     */
    short clamp_short(int value) {
      return static_cast<short>(std::clamp(value, -32768, 32767));
    }

    /**
     * @brief Convert an SDL trigger axis (`[0, 32767]`) into Moonlight's `[0, 255]` range.
     *
     * @param axis_value Raw SDL trigger value.
     * @return Scaled unsigned byte.
     */
    uint8_t sdl_trigger_to_byte(int16_t axis_value) {
      if (axis_value <= 0) {
        return 0;
      }
      return static_cast<uint8_t>(std::min(255, (static_cast<int>(axis_value) * 255) / 32767));
    }

    /**
     * @brief Invert an SDL Y-axis stick value (down-positive -> Moonlight up-positive).
     *
     * @param axis_value Raw SDL stick Y value.
     * @return Inverted signed 16-bit stick value.
     */
    int16_t invert_stick_y(int16_t axis_value) {
      if (axis_value == -32768) {
        return 32767;
      }
      return static_cast<int16_t>(-axis_value);
    }

  }  // namespace

  SDL_Rect compute_video_dst_rect(int output_w, int output_h, int video_w, int video_h) {
    if (output_w <= 0 || output_h <= 0) {
      return {0, 0, 0, 0};
    }
    if (video_w <= 0 || video_h <= 0) {
      return {0, 0, output_w, output_h};
    }

    const double out_aspect = static_cast<double>(output_w) / static_cast<double>(output_h);
    const double vid_aspect = static_cast<double>(video_w) / static_cast<double>(video_h);

    SDL_Rect dst {};
    if (out_aspect > vid_aspect) {
      dst.h = output_h;
      dst.w = std::max(1, static_cast<int>(std::lround(static_cast<double>(output_h) * vid_aspect)));
      dst.x = (output_w - dst.w) / 2;
      dst.y = 0;
    } else {
      dst.w = output_w;
      dst.h = std::max(1, static_cast<int>(std::lround(static_cast<double>(output_w) / vid_aspect)));
      dst.x = 0;
      dst.y = (output_h - dst.h) / 2;
    }
    return dst;
  }

  PlayerApp::PlayerApp(std::istream &input, std::ostream &output):
      input_(input),
      shared_(std::make_shared<SharedIpcState>()) {
    shared_->emitter = std::make_shared<IpcEmitter>(output);
  }

  PlayerApp::~PlayerApp() {
    stop_connection_worker();
    shutdown_sdl_session();
    if (stdin_thread_.joinable()) {
      if (exited_by_stdin_) {
        stdin_thread_.join();
      } else {
        stdin_thread_.detach();
      }
    }
  }

  void PlayerApp::push_sdl_wake_event(const std::shared_ptr<SharedIpcState> &shared) {
    std::lock_guard<std::mutex> lock(shared->sdl_mutex);
    if (!shared->sdl_alive || shared->sdl_wake_event == 0) {
      return;
    }
    SDL_Event ev {};
    ev.type = shared->sdl_wake_event;
    SDL_PushEvent(&ev);
  }

  void PlayerApp::push_sdl_captured_key_event(
    const std::shared_ptr<SharedIpcState> &shared,
    const CapturedKeyEvent &key_event
  ) {
    std::lock_guard<std::mutex> lock(shared->sdl_mutex);
    if (!shared->sdl_alive || shared->sdl_captured_key_event == 0) {
      return;
    }
    SDL_Event ev {};
    pack_captured_key_user_event(ev, shared->sdl_captured_key_event, key_event);
    SDL_PushEvent(&ev);
  }

  void PlayerApp::stdin_reader_loop(std::istream *input, std::shared_ptr<SharedIpcState> shared) {
    std::string line;
    while (!shared->stop_requested.load(std::memory_order_acquire) && std::getline(*input, line)) {
      if (!line.empty() && line.back() == '\r') {
        line.pop_back();
      }
      if (line.find_first_not_of(" \t\r\n") == std::string::npos) {
        continue;
      }

      IpcCommand cmd;
      std::string err_code;
      std::string err_msg;
      if (!parse_ipc_command(line, cmd, err_code, err_msg)) {
        shared->emitter->emit_error(err_code, err_msg);
        continue;
      }

      const bool is_stop = cmd.type == IpcCommandType::Stop;
      {
        std::lock_guard<std::mutex> lock(shared->mutex);
        shared->commands.push(std::move(cmd));
      }
      if (is_stop) {
        shared->stop_requested.store(true, std::memory_order_release);
      }
      shared->cv.notify_one();
      push_sdl_wake_event(shared);
      if (is_stop) {
        return;
      }
    }

    {
      std::lock_guard<std::mutex> lock(shared->mutex);
      shared->stdin_eof = true;
    }
    shared->stop_requested.store(true, std::memory_order_release);
    shared->cv.notify_one();
    push_sdl_wake_event(shared);
  }

  int PlayerApp::run() {
    stdin_thread_ = std::thread(&PlayerApp::stdin_reader_loop, &input_, shared_);

    bool have_start = false;
    bool capture_override_seen = false;
    bool capture_override = false;

    // Wait on the main thread for the initial `start` command (or `stop` / stdin EOF)
    // before touching SDL video, keeping headless startup and shutdown clean.
    while (!have_start) {
      std::unique_lock<std::mutex> lock(shared_->mutex);
      shared_->cv.wait(lock, [&]() {
        return !shared_->commands.empty() || shared_->stdin_eof;
      });

      while (!shared_->commands.empty()) {
        IpcCommand cmd = std::move(shared_->commands.front());
        shared_->commands.pop();
        if (cmd.type == IpcCommandType::Stop) {
          exited_by_stdin_ = true;
          lock.unlock();
          std::fprintf(stderr, "[player] received stop before start; exiting cleanly\n");
          std::fflush(stderr);
          shared_->emitter->emit_state("stopped", "Stopped");
          if (stdin_thread_.joinable()) {
            stdin_thread_.join();
          }
          return 0;
        }
        if (cmd.type == IpcCommandType::SetCaptureKeys) {
          capture_override_seen = true;
          capture_override = cmd.capture_keys_enabled;
          continue;
        }
        if (cmd.type == IpcCommandType::Start) {
          active_start_ = std::move(cmd.start);
          if (capture_override_seen) {
            active_start_.capture_system_keys = capture_override;
          }
          have_start = true;
          break;
        }
      }

      if (!have_start && shared_->stdin_eof) {
        exited_by_stdin_ = true;
        lock.unlock();
        std::fprintf(stderr, "[player] stdin EOF before start; exiting cleanly\n");
        std::fflush(stderr);
        shared_->emitter->emit_state("stopped", "Stopped");
        if (stdin_thread_.joinable()) {
          stdin_thread_.join();
        }
        return 0;
      }
    }

    std::fprintf(
      stderr,
      "[player] session start host=%s:%d %dx%d@%dfps bitrate=%dkbps codec=%s hdr=%s mouseMode=%s fullscreen=%s captureSystemKeys=%s showStatsOverlay=%s\n",
      active_start_.host_address.c_str(),
      active_start_.http_port,
      active_start_.width,
      active_start_.height,
      active_start_.fps,
      active_start_.bitrate_kbps,
      active_start_.codec.c_str(),
      active_start_.hdr ? "true" : "false",
      active_start_.mouse_mode.c_str(),
      active_start_.fullscreen ? "true" : "false",
      active_start_.capture_system_keys ? "true" : "false",
      active_start_.show_stats_overlay ? "true" : "false"
    );
    std::fflush(stderr);

    shared_->emitter->emit_state("connecting", "Initializing player...");

    std::string sdl_err;
    if (!init_sdl_session(active_start_, sdl_err)) {
      std::fprintf(stderr, "[player] SDL init failed: %s\n", sdl_err.c_str());
      std::fflush(stderr);
      terminal_event_emitted_.store(true);
      shared_->emitter->emit_error("SDL_INIT_FAILED", sdl_err);
      shared_->stop_requested.store(true);
      return 1;
    }

    start_connection_worker();

    running_ = true;
    last_stats_time_ = std::chrono::steady_clock::now();

    while (running_) {
      drain_ipc_commands();
      if (!running_) {
        break;
      }

      SDL_Event ev {};
      bool force_redraw = false;
      if (SDL_WaitEventTimeout(&ev, 8)) {
        do {
          if (ev.type == SDL_EVENT_WINDOW_EXPOSED || ev.type == SDL_EVENT_WINDOW_RESIZED || ev.type == SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED || ev.type == SDL_EVENT_WINDOW_METAL_VIEW_RESIZED || ev.type == SDL_EVENT_WINDOW_HDR_STATE_CHANGED) {
            force_redraw = true;
          }
          handle_sdl_event(ev);
        } while (running_ && SDL_PollEvent(&ev));
      }

      if (!running_) {
        break;
      }

      drain_ipc_commands();
      render_if_needed(force_redraw);
      maybe_emit_stats();
    }

    shared_->stop_requested.store(true, std::memory_order_release);
    release_pressed_keys();
    stop_connection_worker();
    shutdown_sdl_session();

    if (!terminal_event_emitted_.exchange(true)) {
      shared_->emitter->emit_state("stopped", "Stopped");
    }

    if (stdin_thread_.joinable()) {
      if (exited_by_stdin_) {
        stdin_thread_.join();
      } else {
        stdin_thread_.detach();
      }
    }

    const int final_code = exit_code_.load();
    std::fprintf(stderr, "[player] exiting cleanly (exit_code=%d)\n", final_code);
    std::fflush(stderr);
    return final_code;
  }

  bool PlayerApp::init_sdl_session(const StartCommand &cmd, std::string &error_out) {
#if defined(__APPLE__)
    SDL_SetHint(SDL_HINT_MAC_CTRL_CLICK_EMULATE_RIGHT_CLICK, "0");
#endif
#ifdef _WIN32
    // Initialize OLE STA on the main thread BEFORE SDL_Init so COM is never locked into MTA,
    // enabling RegisterDragDrop + IDropTargetHelper translucent drag ghost previews.
    const HRESULT ole_hr = OleInitialize(nullptr);
    ole_initialized_ = SUCCEEDED(ole_hr);
    std::fprintf(stderr, "[player] OleInitialize before SDL_Init: hr=0x%08lx ok=%d\n", static_cast<unsigned long>(ole_hr), ole_initialized_ ? 1 : 0);
    std::fflush(stderr);
#endif

    if (!SDL_Init(SDL_INIT_VIDEO | SDL_INIT_AUDIO | SDL_INIT_GAMEPAD)) {
      error_out = std::string("SDL_Init failed: ") + SDL_GetError();
#ifdef _WIN32
      if (ole_initialized_) {
        OleUninitialize();
        ole_initialized_ = false;
      }
#endif
      return false;
    }
    sdl_initialized_ = true;

    const uint32_t registered_base = SDL_RegisterEvents(2);
    if (registered_base != 0 && registered_base != static_cast<uint32_t>(-1)) {
      sdl_wake_event_ = registered_base;
      sdl_captured_key_event_ = registered_base + 1;
    } else {
      sdl_wake_event_ = 0;
      sdl_captured_key_event_ = 0;
    }
    {
      std::lock_guard<std::mutex> lock(shared_->sdl_mutex);
      shared_->sdl_wake_event = sdl_wake_event_;
      shared_->sdl_captured_key_event = sdl_captured_key_event_;
      shared_->sdl_alive = true;
    }

    int win_w = cmd.width;
    int win_h = cmd.height;
    SDL_Rect usable {};
    const SDL_DisplayID primary_display = SDL_GetPrimaryDisplay();
    if (primary_display != 0 && SDL_GetDisplayUsableBounds(primary_display, &usable) && usable.w > 0 && usable.h > 0) {
      const double scale_w = static_cast<double>(usable.w * 9 / 10) / static_cast<double>(win_w);
      const double scale_h = static_cast<double>(usable.h * 9 / 10) / static_cast<double>(win_h);
      const double scale = std::min({1.0, scale_w, scale_h});
      if (scale < 1.0) {
        win_w = std::max(640, static_cast<int>(std::lround(static_cast<double>(win_w) * scale)));
        win_h = std::max(360, static_cast<int>(std::lround(static_cast<double>(win_h) * scale)));
      }
    }

    SDL_WindowFlags flags = SDL_WINDOW_RESIZABLE | SDL_WINDOW_HIGH_PIXEL_DENSITY;
    if (cmd.fullscreen) {
      flags |= SDL_WINDOW_FULLSCREEN;
    }

    const std::string base_title = cmd.title.empty() ? "QLink" : cmd.title;
    const std::string window_title = base_title + " [Ctrl+Alt+Shift+Z: Mouse | Q: Quit | S: HUD]";
    window_ = SDL_CreateWindow(window_title.c_str(), win_w, win_h, flags);
    if (window_ == nullptr) {
      error_out = std::string("SDL_CreateWindow failed: ") + SDL_GetError();
      shutdown_sdl_session();
      return false;
    }
#ifdef _WIN32
    const bool drop_ok = win_drop_target_.attach(
      window_,
      [this](const std::vector<std::string> &paths, double nx, double ny) {
        if (!paths.empty() && shared_ && shared_->emitter) {
          shared_->emitter->emit_drop_files(paths, nx, ny);
          transfer_toast_.visible = true;
          transfer_toast_.text = "PREPARING FILE TRANSFER...";
          transfer_toast_.percent = 0;
          transfer_toast_dirty_ = true;
          render_if_needed(true);
        }
      },
      [this](bool active) {
        transfer_toast_.visible = active;
        transfer_toast_.text = active ? "DROP TO SEND TO REMOTE TARGET" : "";
        transfer_toast_.percent = -1;
        transfer_toast_dirty_ = true;
        render_if_needed(true);
      }
    );
    std::fprintf(stderr, "[player] WinDropTarget attach=%s\n", drop_ok ? "ok (OLE ghost enabled)" : "failed (fallback WM_DROPFILES)");
    std::fflush(stderr);
#endif

    // Disable SDL text-input/IME composition so Windows Chinese IME never intercepts
    // Ctrl+Shift or Ctrl+Alt+Shift+Q/Z/F/S hotkeys or swallows game keystrokes.
    SDL_StopTextInput(window_);

    const auto create_renderer = [&](std::optional<SDL_Colorspace> output_colorspace) -> SDL_Renderer * {
      const auto try_create = [&](const char *driver_name) -> SDL_Renderer * {
        const SDL_PropertiesID props = SDL_CreateProperties();
        if (props == 0) {
          return nullptr;
        }
        SDL_SetPointerProperty(props, SDL_PROP_RENDERER_CREATE_WINDOW_POINTER, window_);
        if (driver_name != nullptr) {
          SDL_SetStringProperty(props, SDL_PROP_RENDERER_CREATE_NAME_STRING, driver_name);
        }
        SDL_SetNumberProperty(props, SDL_PROP_RENDERER_CREATE_PRESENT_VSYNC_NUMBER, 0);
        if (output_colorspace.has_value()) {
          SDL_SetNumberProperty(
            props,
            SDL_PROP_RENDERER_CREATE_OUTPUT_COLORSPACE_NUMBER,
            static_cast<Sint64>(*output_colorspace)
          );
        }
        SDL_Renderer *ren = SDL_CreateRendererWithProperties(props);
        SDL_DestroyProperties(props);
        return ren;
      };
#ifdef _WIN32
      if (SDL_Renderer *d3d11_ren = try_create("direct3d11"); d3d11_ren != nullptr) {
        return d3d11_ren;
      }
#endif
      return try_create(nullptr);
    };

    const char *renderer_colorspace_label = "sdr";
    if (cmd.hdr) {
      renderer_ = create_renderer(SDL_COLORSPACE_HDR10);
      if (renderer_ != nullptr) {
        renderer_colorspace_label = "hdr10";
      } else {
        std::fprintf(
          stderr,
          "[player] HDR10 swapchain unavailable (%s); trying extended linear HDR (EDR/scRGB)\n",
          SDL_GetError()
        );
        std::fflush(stderr);
        renderer_ = create_renderer(SDL_COLORSPACE_SRGB_LINEAR);
        if (renderer_ != nullptr) {
          renderer_colorspace_label = "srgb-linear-hdr";
        } else {
          std::fprintf(
            stderr,
            "[player] extended linear HDR renderer unavailable (%s); falling back to SDR\n",
            SDL_GetError()
          );
          std::fflush(stderr);
        }
      }
    }
    if (renderer_ == nullptr) {
      renderer_ = create_renderer(std::nullopt);
      renderer_colorspace_label = "sdr";
    }
    if (renderer_ == nullptr) {
      error_out = std::string("SDL_CreateRendererWithProperties failed: ") + SDL_GetError();
      shutdown_sdl_session();
      return false;
    }

    const char *renderer_name = SDL_GetRendererName(renderer_);
    std::fprintf(
      stderr,
      "[player] SDL3 renderer=%s colorspace=%s\n",
      renderer_name != nullptr ? renderer_name : "unknown",
      renderer_colorspace_label
    );
    std::fflush(stderr);

    SDL_SetRenderDrawColor(renderer_, 0, 0, 0, 255);
    SDL_RenderClear(renderer_);
    SDL_RenderPresent(renderer_);

    zero_copy_render_active_ = false;
#ifdef _WIN32
    init_d3d11_zero_copy();
#endif

    capture_system_keys_ = cmd.capture_system_keys;
    show_stats_overlay_ = cmd.show_stats_overlay;
    absolute_mouse_mode_ = (cmd.mouse_mode == "absolute");
    fullscreen_ = cmd.fullscreen;
    mouse_captured_ = false;
    window_focused_ = (SDL_GetWindowFlags(window_) & SDL_WINDOW_INPUT_FOCUS) != 0;
#if defined(__APPLE__)
    macos_key_capture_.reset();
    macos_key_capture_attempted_ = false;
#endif
    rel_mouse_x_acc_ = 0.0f;
    rel_mouse_y_acc_ = 0.0f;
    initial_grab_applied_ = false;
    initial_gamepads_announced_ = false;
    hdr_active_.store(false, std::memory_order_release);
    texture_hdr_ = false;
    last_stats_ = PlayerStats {};
    last_stats_.width = cmd.width;
    last_stats_.height = cmd.height;
    stats_clock_initialized_ = false;
    last_rtp_video_packets_ = 0;
    last_rtp_fec_packets_ = 0;
    stall_detected_ = false;
    render_time_us_sum_ = 0;
    render_time_samples_ = 0;
    measured_bitrate_mbps_ = static_cast<double>(cmd.bitrate_kbps) / 1000.0;
    active_video_format_.store(0, std::memory_order_release);
    pressed_keys_.clear();
    apply_input_grab();

    int gamepad_count = 0;
    if (SDL_JoystickID *gamepad_ids = SDL_GetGamepads(&gamepad_count); gamepad_ids != nullptr) {
      for (int i = 0; i < gamepad_count; ++i) {
        add_gamepad(gamepad_ids[i]);
      }
      SDL_free(gamepad_ids);
    }

    auto shared_copy = shared_;
    video_decoder_.set_frame_ready_callback([shared_copy]() {
      push_sdl_wake_event(shared_copy);
    });

    return true;
  }

  void PlayerApp::shutdown_sdl_session() {
#if defined(__APPLE__)
    if (macos_key_capture_) {
      macos_key_capture_->stop();
      macos_key_capture_.reset();
    }
    macos_key_capture_attempted_ = false;
#endif
    {
      std::lock_guard<std::mutex> lock(shared_->sdl_mutex);
      shared_->sdl_alive = false;
      shared_->sdl_wake_event = 0;
      shared_->sdl_captured_key_event = 0;
    }
    sdl_wake_event_ = 0;
    sdl_captured_key_event_ = 0;
    window_focused_ = false;
    video_decoder_.set_frame_ready_callback(nullptr);

    {
      std::lock_guard<std::mutex> lock(gamepads_mutex_);
      for (auto &slot : gamepads_) {
        if (slot.controller != nullptr) {
          SDL_CloseGamepad(slot.controller);
          slot = GamepadSlot {};
        }
      }
    }

    if (window_ != nullptr) {
      SDL_SetWindowRelativeMouseMode(window_, false);
      SDL_SetWindowKeyboardGrab(window_, false);
    }
    render_frame_ = DecodedFrame {};
    zero_copy_render_active_ = false;
#ifdef _WIN32
    video_decoder_.set_d3d11_device(nullptr);
    shutdown_d3d11_zero_copy();
#endif
    if (texture_ != nullptr) {
      SDL_DestroyTexture(texture_);
      texture_ = nullptr;
      texture_width_ = 0;
      texture_height_ = 0;
      texture_format_ = FramePixelFormat::None;
      texture_hdr_ = false;
    }
    if (renderer_ != nullptr) {
      SDL_DestroyRenderer(renderer_);
      renderer_ = nullptr;
    }
    if (window_ != nullptr) {
      SDL_ShowCursor();
#ifdef _WIN32
      win_drop_target_.detach();
#endif
      SDL_DestroyWindow(window_);
      window_ = nullptr;
    }
    if (sdl_initialized_) {
      SDL_Quit();
      sdl_initialized_ = false;
    }
#ifdef _WIN32
    if (ole_initialized_) {
      OleUninitialize();
      ole_initialized_ = false;
    }
#endif
  }

  void PlayerApp::start_connection_worker() {
    g_active_player.store(this, std::memory_order_release);
    connecting_.store(true, std::memory_order_release);

    connection_thread_ = std::thread([this]() {
      SERVER_INFORMATION server_info {};
      STREAM_CONFIGURATION stream_config {};
      populate_server_information(active_start_, server_info);
      populate_stream_configuration(active_start_, stream_config);

      CONNECTION_LISTENER_CALLBACKS cl_callbacks {};
      LiInitializeConnectionCallbacks(&cl_callbacks);
      cl_callbacks.stageStarting = &PlayerApp::cb_stage_starting;
      cl_callbacks.stageComplete = &PlayerApp::cb_stage_complete;
      cl_callbacks.stageFailed = &PlayerApp::cb_stage_failed;
      cl_callbacks.connectionStarted = &PlayerApp::cb_connection_started;
      cl_callbacks.connectionTerminated = &PlayerApp::cb_connection_terminated;
      cl_callbacks.logMessage = &PlayerApp::cb_log_message;
      cl_callbacks.setHdrMode = &PlayerApp::cb_set_hdr_mode;
      cl_callbacks.rumble = &PlayerApp::cb_rumble;
      cl_callbacks.rumbleTriggers = &PlayerApp::cb_rumble_triggers;

      DECODER_RENDERER_CALLBACKS dr_callbacks {};
      LiInitializeVideoCallbacks(&dr_callbacks);
      dr_callbacks.setup = &PlayerApp::cb_video_setup;
      dr_callbacks.start = &PlayerApp::cb_video_start;
      dr_callbacks.stop = &PlayerApp::cb_video_stop;
      dr_callbacks.cleanup = &PlayerApp::cb_video_cleanup;
      dr_callbacks.submitDecodeUnit = &PlayerApp::cb_video_submit;
      dr_callbacks.capabilities =
        CAPABILITY_DIRECT_SUBMIT |
        CAPABILITY_REFERENCE_FRAME_INVALIDATION_AVC |
        CAPABILITY_REFERENCE_FRAME_INVALIDATION_HEVC |
        CAPABILITY_REFERENCE_FRAME_INVALIDATION_AV1;

      AUDIO_RENDERER_CALLBACKS ar_callbacks {};
      LiInitializeAudioCallbacks(&ar_callbacks);
      ar_callbacks.init = &PlayerApp::cb_audio_init;
      ar_callbacks.start = &PlayerApp::cb_audio_start;
      ar_callbacks.stop = &PlayerApp::cb_audio_stop;
      ar_callbacks.cleanup = &PlayerApp::cb_audio_cleanup;
      ar_callbacks.decodeAndPlaySample = &PlayerApp::cb_audio_decode_and_play;
      ar_callbacks.capabilities = CAPABILITY_DIRECT_SUBMIT | CAPABILITY_SUPPORTS_ARBITRARY_AUDIO_DURATION;

      const int rc = LiStartConnection(
        &server_info,
        &stream_config,
        &cl_callbacks,
        &dr_callbacks,
        &ar_callbacks,
        this,
        0,
        this,
        0
      );

      // Scrub sensitive key copies from stack struct immediately after handshake setup.
      secure_zero(stream_config.remoteInputAesKey, sizeof(stream_config.remoteInputAesKey));
      secure_zero(stream_config.remoteInputAesIv, sizeof(stream_config.remoteInputAesIv));

      connecting_.store(false, std::memory_order_release);
      if (rc == 0) {
        connection_started_.store(true, std::memory_order_release);
      } else {
        std::fprintf(stderr, "[player] LiStartConnection failed (rc=%d)\n", rc);
        std::fflush(stderr);
        if (!shared_->stop_requested.load(std::memory_order_acquire) && !terminal_event_emitted_.exchange(true)) {
          shared_->emitter->emit_error(
            "CONNECTION_FAILED",
            "LiStartConnection failed with code " + std::to_string(rc)
          );
          exit_code_.store(1, std::memory_order_release);
        }
        shared_->stop_requested.store(true, std::memory_order_release);
        push_sdl_wake_event(shared_);
      }
    });
  }

  void PlayerApp::stop_connection_worker() {
    if (connecting_.load(std::memory_order_acquire)) {
      LiInterruptConnection();
    }
    if (connection_thread_.joinable()) {
      connection_thread_.join();
    }
    if (connection_started_.exchange(false, std::memory_order_acq_rel)) {
      LiStopConnection();
    }
    mic_forwarder_.stop();
    streaming_.store(false, std::memory_order_release);
    g_active_player.store(nullptr, std::memory_order_release);
  }

  void PlayerApp::drain_ipc_commands() {
    std::queue<IpcCommand> pending;
    bool eof = false;
    {
      std::lock_guard<std::mutex> lock(shared_->mutex);
      std::swap(pending, shared_->commands);
      eof = shared_->stdin_eof;
    }

    while (!pending.empty()) {
      IpcCommand cmd = std::move(pending.front());
      pending.pop();
      switch (cmd.type) {
        case IpcCommandType::SetCaptureKeys:
          apply_capture_keys_toggle(
            capture_system_keys_,
            cmd.capture_keys_enabled,
            [this]() {
              release_pressed_keys();
            },
            [this]() {
              apply_input_grab();
            }
          );
          break;
        case IpcCommandType::SetStatsOverlay:
          show_stats_overlay_ = cmd.stats_overlay_enabled;
          render_if_needed(true);
          break;
        case IpcCommandType::SetMicMode:
          mic_forwarder_.set_mode(parse_mic_mode(cmd.mic_mode));
          mic_hud_dirty_.store(true, std::memory_order_release);
          render_if_needed(true);
          break;
        case IpcCommandType::ToggleMicMute:
          mic_forwarder_.toggle_mute_or_manual();
          mic_hud_dirty_.store(true, std::memory_order_release);
          render_if_needed(true);
          break;
        case IpcCommandType::SetTransferToast:
          transfer_toast_.visible = cmd.transfer_toast_visible;
          transfer_toast_.text = std::move(cmd.transfer_toast_text);
          transfer_toast_.percent = cmd.transfer_toast_percent;
          transfer_toast_dirty_ = true;
          render_if_needed(true);
          break;
        case IpcCommandType::Stop:
          exited_by_stdin_ = true;
          running_ = false;
          return;
        case IpcCommandType::Start:
          shared_->emitter->emit_error("ALREADY_STARTED", "Session is already active.");
          break;
      }
    }

    if (eof) {
      exited_by_stdin_ = true;
      running_ = false;
      return;
    }
    if (shared_->stop_requested.load(std::memory_order_acquire)) {
      running_ = false;
    }
  }

  void PlayerApp::apply_input_grab() {
    if (window_ == nullptr) {
      return;
    }
    // Only grab OS system shortcuts (Alt+Tab, Win, Alt+F4) when captureSystemKeys is explicitly enabled;
    // relative mouse capture must never trap Windows users who left captureSystemKeys disabled.
    SDL_SetWindowKeyboardGrab(window_, capture_system_keys_);
    SDL_SetWindowRelativeMouseMode(window_, mouse_captured_);
    if (!mouse_captured_) {
      rel_mouse_x_acc_ = 0.0f;
      rel_mouse_y_acc_ = 0.0f;
    }
    update_cursor_visibility();
#if defined(__APPLE__)
    const bool should_capture = macos_should_capture_system_keys(
      streaming_.load(std::memory_order_acquire),
      capture_system_keys_,
      window_focused_,
      absolute_mouse_mode_,
      mouse_captured_
    );
    if (should_capture) {
      if (!macos_key_capture_attempted_) {
        macos_key_capture_attempted_ = true;
        macos_key_capture_ = std::make_unique<MacosKeyCapture>();
        auto shared_copy = shared_;
        if (!macos_key_capture_->start([shared_copy](const CapturedKeyEvent &key_ev) {
              push_sdl_captured_key_event(shared_copy, key_ev);
            })) {
          macos_key_capture_.reset();
        }
      }
      if (macos_key_capture_) {
        macos_key_capture_->set_active(true);
      }
    } else if (macos_key_capture_) {
      macos_key_capture_->set_active(false);
    }
#endif
  }

  void PlayerApp::toggle_fullscreen() {
    if (window_ == nullptr) {
      return;
    }
    fullscreen_ = !fullscreen_;
    SDL_SetWindowFullscreen(window_, fullscreen_);
  }

  void PlayerApp::update_cursor_visibility() {
    if (window_ == nullptr) return;
    const bool hide_local = absolute_mouse_mode_ &&
      streaming_.load(std::memory_order_acquire) &&
      mouse_inside_window_ &&
      window_focused_;
    if (hide_local) {
      SDL_HideCursor();
    } else if (!mouse_captured_) {
      SDL_ShowCursor();
    }
  }

  void PlayerApp::release_pressed_keys() {
#if defined(__APPLE__)
    if (macos_key_capture_) {
      macos_key_capture_->clear_intercepted_keys();
    }
#endif
    if (pressed_keys_.empty()) {
      return;
    }
    const bool is_streaming = streaming_.load(std::memory_order_acquire);
    for (const auto &entry : pressed_keys_) {
      const KeyMapping &mapping = entry.second;
      if (is_streaming && mapping.vk != 0) {
        const char modifiers = mapping.extended ? MODIFIER_EXTENDED : 0;
        LiSendKeyboardEvent2(static_cast<short>(0x8000 | mapping.vk), KEY_ACTION_UP, modifiers, 0);
      }
    }
    pressed_keys_.clear();
  }

  bool PlayerApp::handle_local_hotkey(SDL_Scancode scancode, uint16_t effective_mod) {
    const LocalHotkey hotkey = detect_local_hotkey(scancode, effective_mod);
    if (hotkey == LocalHotkey::Quit) {
      release_pressed_keys();
      running_ = false;
      return true;
    }
    if (hotkey == LocalHotkey::ToggleGrab) {
      release_pressed_keys();
      mouse_captured_ = !mouse_captured_;
      apply_input_grab();
      return true;
    }
    if (hotkey == LocalHotkey::ToggleFullscreen) {
      release_pressed_keys();
      toggle_fullscreen();
      return true;
    }
    if (hotkey == LocalHotkey::ToggleStatsOverlay) {
      release_pressed_keys();
      show_stats_overlay_ = !show_stats_overlay_;
      render_if_needed(true);
      return true;
    }
    if (show_stats_overlay_ &&
        scancode == SDL_SCANCODE_P &&
        (effective_mod & SDL_KMOD_CTRL) != 0 &&
        (effective_mod & SDL_KMOD_ALT) != 0 &&
        (effective_mod & SDL_KMOD_SHIFT) != 0) {
      release_pressed_keys();
      stats_overlay_top_left_ = !stats_overlay_top_left_;
      render_if_needed(true);
      return true;
    }
    if (hotkey == LocalHotkey::ToggleMic) {
      release_pressed_keys();
      mic_forwarder_.toggle_mute_or_manual();
      mic_hud_dirty_.store(true, std::memory_order_release);
      render_if_needed(true);
      return true;
    }
    return false;
  }

  void PlayerApp::send_key_event(SDL_Scancode scancode, bool is_down, uint16_t sdl_mod) {
    if (!streaming_.load(std::memory_order_acquire)) {
      if (!is_down) {
        pressed_keys_.erase(static_cast<int>(scancode));
      }
      return;
    }

    const KeyMapping mapping = sdl_scancode_to_vk(scancode);
    if (mapping.vk == 0) {
      return;
    }
    const int scancode_key = static_cast<int>(scancode);
    if (is_down) {
      if (pressed_keys_.find(scancode_key) != pressed_keys_.end()) {
        return;
      }
      pressed_keys_[scancode_key] = mapping;
    } else if (pressed_keys_.erase(scancode_key) == 0) {
      return;
    }
    const char modifiers = sdl_keymod_to_li_modifiers(sdl_mod, mapping.extended);
    const char action = is_down ? KEY_ACTION_DOWN : KEY_ACTION_UP;
    LiSendKeyboardEvent2(static_cast<short>(0x8000 | mapping.vk), action, modifiers, 0);
  }

  void PlayerApp::sync_missing_modifiers_down(uint16_t sdl_mod) {
    if (!streaming_.load(std::memory_order_acquire)) {
      return;
    }
    static constexpr std::array<std::pair<uint16_t, SDL_Scancode>, 8> kModifierScancodes {{
      {SDL_KMOD_LCTRL, SDL_SCANCODE_LCTRL},
      {SDL_KMOD_RCTRL, SDL_SCANCODE_RCTRL},
      {SDL_KMOD_LSHIFT, SDL_SCANCODE_LSHIFT},
      {SDL_KMOD_RSHIFT, SDL_SCANCODE_RSHIFT},
      {SDL_KMOD_LALT, SDL_SCANCODE_LALT},
      {SDL_KMOD_RALT, SDL_SCANCODE_RALT},
      {SDL_KMOD_LGUI, SDL_SCANCODE_LGUI},
      {SDL_KMOD_RGUI, SDL_SCANCODE_RGUI},
    }};
    for (const auto &[mod_bit, mod_scancode] : kModifierScancodes) {
      if ((sdl_mod & mod_bit) != 0 && pressed_keys_.find(static_cast<int>(mod_scancode)) == pressed_keys_.end()) {
        send_key_event(mod_scancode, true, sdl_mod);
      }
    }
  }

  void PlayerApp::send_capslock_tap_pulse() {
    if (!streaming_.load(std::memory_order_acquire)) {
      return;
    }
    emit_capslock_tap_pulse([](short key_code, char action, char modifiers, char flags) {
      LiSendKeyboardEvent2(key_code, action, modifiers, flags);
    });
  }

  void PlayerApp::announce_connected_gamepads() {
    if (!streaming_.load(std::memory_order_acquire)) {
      return;
    }
    uint16_t mask = 0;
    std::array<bool, 16> present {};
    {
      std::lock_guard<std::mutex> lock(gamepads_mutex_);
      mask = active_gamepad_mask();
      for (int i = 0; i < static_cast<int>(gamepads_.size()); ++i) {
        present[i] = (gamepads_[i].controller != nullptr);
      }
    }
    for (int i = 0; i < static_cast<int>(present.size()); ++i) {
      if (!present[i]) {
        continue;
      }
      LiSendControllerArrivalEvent(
        static_cast<uint8_t>(i),
        mask,
        LI_CTYPE_XBOX,
        0xFFFF,
        LI_CCAP_ANALOG_TRIGGERS | LI_CCAP_RUMBLE
      );
      send_gamepad_state(i);
    }
  }

  void PlayerApp::handle_captured_key_event(const CapturedKeyEvent &key_ev) {
    if (key_ev.action == CapturedKeyAction::CapsLockTap) {
      send_capslock_tap_pulse();
      return;
    }
    if (key_ev.action == CapturedKeyAction::Down) {
      if (handle_local_hotkey(key_ev.scancode, key_ev.sdl_mod)) {
        return;
      }
      sync_missing_modifiers_down(key_ev.sdl_mod);
      send_key_event(key_ev.scancode, true, key_ev.sdl_mod);
      return;
    }
    release_captured_key_up(key_ev.scancode, key_ev.sdl_mod, [this](SDL_Scancode sc, uint16_t mod) {
      send_key_event(sc, false, mod);
    });
  }

  void PlayerApp::handle_sdl_event(const SDL_Event &ev) {
    if (sdl_wake_event_ != 0 && ev.type == sdl_wake_event_) {
      if (streaming_.load(std::memory_order_acquire)) {
        if (!initial_gamepads_announced_) {
          initial_gamepads_announced_ = true;
          announce_connected_gamepads();
        }
        if (!initial_grab_applied_ && window_ != nullptr) {
          window_focused_ = (SDL_GetWindowFlags(window_) & SDL_WINDOW_INPUT_FOCUS) != 0;
          if (window_focused_) {
            initial_grab_applied_ = true;
            if (!absolute_mouse_mode_) {
              mouse_captured_ = true;
            }
            apply_input_grab();
          }
        }
      }
      return;
    }

    if (sdl_captured_key_event_ != 0 && ev.type == sdl_captured_key_event_) {
      handle_captured_key_event(unpack_captured_key_user_event(ev));
      return;
    }

    switch (ev.type) {
      case SDL_EVENT_QUIT:
      case SDL_EVENT_WINDOW_CLOSE_REQUESTED:
        running_ = false;
        return;

      case SDL_EVENT_WINDOW_MOUSE_ENTER:
        mouse_inside_window_ = true;
        update_cursor_visibility();
        return;

      case SDL_EVENT_WINDOW_MOUSE_LEAVE:
        mouse_inside_window_ = false;
        update_cursor_visibility();
        return;

      case SDL_EVENT_WINDOW_FOCUS_GAINED:
        window_focused_ = true;
        mouse_inside_window_ = (SDL_GetWindowFlags(window_) & SDL_WINDOW_MOUSE_FOCUS) != 0;
        apply_input_grab();
        return;

      case SDL_EVENT_WINDOW_FOCUS_LOST:
        window_focused_ = false;
#if defined(__APPLE__)
        if (macos_key_capture_) {
          macos_key_capture_->set_active(false);
        }
#endif
        release_pressed_keys();
        if (mouse_captured_) {
          mouse_captured_ = false;
        }
        apply_input_grab();
        return;

      case SDL_EVENT_KEY_DOWN:
      case SDL_EVENT_KEY_UP:
        {
          const bool is_down = (ev.type == SDL_EVENT_KEY_DOWN);
          if (is_down && ev.key.repeat) {
            return;
          }
          if (is_down) {
            int num_keys = 0;
            const bool *kb = SDL_GetKeyboardState(&num_keys);
            const auto scancode_down = [&](SDL_Scancode sc) -> bool {
              return kb != nullptr && static_cast<int>(sc) < num_keys && kb[sc];
            };
            const uint16_t effective_mod = combine_physical_modifier_mask(
              static_cast<uint16_t>(ev.key.mod),
              static_cast<uint16_t>(SDL_GetModState()),
              scancode_down(SDL_SCANCODE_LCTRL) || scancode_down(SDL_SCANCODE_RCTRL),
              scancode_down(SDL_SCANCODE_LALT) || scancode_down(SDL_SCANCODE_RALT),
              scancode_down(SDL_SCANCODE_LSHIFT) || scancode_down(SDL_SCANCODE_RSHIFT)
            );
            if (handle_local_hotkey(ev.key.scancode, effective_mod)) {
              return;
            }
          }

#if defined(__APPLE__)
          // On macOS, SDL3 emits only KEY_DOWN when CapsLock toggles ON and only KEY_UP
          // when CapsLock toggles OFF. Emit a complete paired VK_CAPITAL DOWN+UP tap on
          // every CapsLock event when CGEventTap is inactive so remote hosts toggle reliably.
          if (ev.key.scancode == SDL_SCANCODE_CAPSLOCK) {
            send_capslock_tap_pulse();
            return;
          }
#endif

          send_key_event(ev.key.scancode, is_down, static_cast<uint16_t>(ev.key.mod));
          return;
        }

      case SDL_EVENT_MOUSE_MOTION:
        {
          if (!streaming_.load(std::memory_order_acquire)) {
            return;
          }
          if (mouse_captured_) {
            rel_mouse_x_acc_ += ev.motion.xrel;
            rel_mouse_y_acc_ += ev.motion.yrel;
            const int dx = static_cast<int>(std::trunc(rel_mouse_x_acc_));
            const int dy = static_cast<int>(std::trunc(rel_mouse_y_acc_));
            rel_mouse_x_acc_ -= static_cast<float>(dx);
            rel_mouse_y_acc_ -= static_cast<float>(dy);
            if (dx != 0 || dy != 0) {
              LiSendMouseMoveEvent(clamp_short(dx), clamp_short(dy));
            }
          } else if (window_ != nullptr) {
            int win_w = 0;
            int win_h = 0;
            SDL_GetWindowSize(window_, &win_w, &win_h);
            const int vid_w = video_decoder_.active_width() > 0 ? video_decoder_.active_width() : active_start_.width;
            const int vid_h = video_decoder_.active_height() > 0 ? video_decoder_.active_height() : active_start_.height;
            const SDL_Rect dst = compute_video_dst_rect(win_w, win_h, vid_w, vid_h);
            if (dst.w > 0 && dst.h > 0) {
              const int mx = static_cast<int>(std::lround(ev.motion.x));
              const int my = static_cast<int>(std::lround(ev.motion.y));
              const int rel_x = std::clamp(mx - dst.x, 0, dst.w);
              const int rel_y = std::clamp(my - dst.y, 0, dst.h);
              LiSendMousePositionEvent(
                clamp_short(rel_x),
                clamp_short(rel_y),
                clamp_short(dst.w),
                clamp_short(dst.h)
              );
            }
          }
          return;
        }

      case SDL_EVENT_MOUSE_BUTTON_DOWN:
      case SDL_EVENT_MOUSE_BUTTON_UP:
        {
          if (!streaming_.load(std::memory_order_acquire)) {
            return;
          }
          if (ev.type == SDL_EVENT_MOUSE_BUTTON_DOWN && !mouse_captured_ && window_ != nullptr && renderer_ != nullptr) {
            int win_w = 0, win_h = 0, out_w = 0, out_h = 0;
            SDL_GetWindowSize(window_, &win_w, &win_h);
            SDL_GetCurrentRenderOutputSize(renderer_, &out_w, &out_h);
            if (win_w > 0 && win_h > 0 && mic_hud_rect_.w > 0.0f && mic_hud_rect_.h > 0.0f) {
              const float rx = ev.button.x * (static_cast<float>(out_w) / static_cast<float>(win_w));
              const float ry = ev.button.y * (static_cast<float>(out_h) / static_cast<float>(win_h));
              if (rx >= mic_hud_rect_.x && rx <= mic_hud_rect_.x + mic_hud_rect_.w && ry >= mic_hud_rect_.y && ry <= mic_hud_rect_.y + mic_hud_rect_.h) {
                mic_forwarder_.toggle_mute_or_manual();
                mic_hud_dirty_.store(true, std::memory_order_release);
                render_if_needed(true);
                return;
              }
            }
          }
          if (ev.type == SDL_EVENT_MOUSE_BUTTON_DOWN && !mouse_captured_ && !absolute_mouse_mode_) {
            mouse_captured_ = true;
            apply_input_grab();
          }
          const int li_button = sdl_mouse_button_to_li(ev.button.button);
          if (li_button != 0) {
            const char action = (ev.type == SDL_EVENT_MOUSE_BUTTON_DOWN) ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE;
            LiSendMouseButtonEvent(action, li_button);
          }
          return;
        }

      case SDL_EVENT_MOUSE_WHEEL:
        {
          if (!streaming_.load(std::memory_order_acquire)) {
            return;
          }
          const float direction = (ev.wheel.direction == SDL_MOUSEWHEEL_FLIPPED) ? -1.0f : 1.0f;
          const int v_delta = static_cast<int>(std::lround(ev.wheel.y * 120.0f * direction));
          const int h_delta = static_cast<int>(std::lround(ev.wheel.x * 120.0f * direction));
          if (v_delta != 0) {
            LiSendHighResScrollEvent(clamp_short(v_delta));
          }
          if (h_delta != 0) {
            LiSendHighResHScrollEvent(clamp_short(h_delta));
          }
          return;
        }

      case SDL_EVENT_GAMEPAD_ADDED:
        add_gamepad(ev.gdevice.which);
        return;

      case SDL_EVENT_GAMEPAD_REMOVED:
        remove_gamepad(ev.gdevice.which);
        return;

      case SDL_EVENT_GAMEPAD_BUTTON_DOWN:
      case SDL_EVENT_GAMEPAD_BUTTON_UP:
        {
          const int slot = find_gamepad_slot(ev.gbutton.which);
          if (slot < 0) {
            return;
          }
          const int flag = sdl_controller_button_to_li_flag(static_cast<SDL_GamepadButton>(ev.gbutton.button));
          if (flag == 0) {
            return;
          }
          if (ev.type == SDL_EVENT_GAMEPAD_BUTTON_DOWN) {
            gamepads_[slot].buttons |= flag;
          } else {
            gamepads_[slot].buttons &= ~flag;
          }
          send_gamepad_state(slot);
          return;
        }

      case SDL_EVENT_GAMEPAD_AXIS_MOTION:
        {
          const int slot = find_gamepad_slot(ev.gaxis.which);
          if (slot < 0) {
            return;
          }
          auto &gp = gamepads_[slot];
          switch (ev.gaxis.axis) {
            case SDL_GAMEPAD_AXIS_LEFTX:
              gp.lx = ev.gaxis.value;
              break;
            case SDL_GAMEPAD_AXIS_LEFTY:
              gp.ly = invert_stick_y(ev.gaxis.value);
              break;
            case SDL_GAMEPAD_AXIS_RIGHTX:
              gp.rx = ev.gaxis.value;
              break;
            case SDL_GAMEPAD_AXIS_RIGHTY:
              gp.ry = invert_stick_y(ev.gaxis.value);
              break;
            case SDL_GAMEPAD_AXIS_LEFT_TRIGGER:
              gp.left_trigger = sdl_trigger_to_byte(ev.gaxis.value);
              break;
            case SDL_GAMEPAD_AXIS_RIGHT_TRIGGER:
              gp.right_trigger = sdl_trigger_to_byte(ev.gaxis.value);
              break;
            default:
              return;
          }
          send_gamepad_state(slot);
          return;
        }

      case SDL_EVENT_DROP_BEGIN:
        pending_drop_paths_.clear();
        transfer_toast_.visible = true;
        transfer_toast_.text = "DROP FILES TO SEND TO REMOTE";
        transfer_toast_.percent = -1;
        transfer_toast_dirty_ = true;
        render_if_needed(true);
        return;

      case SDL_EVENT_DROP_FILE:
        if (ev.drop.data != nullptr && ev.drop.data[0] != '\0') {
          pending_drop_paths_.emplace_back(ev.drop.data);
        }
        return;

      case SDL_EVENT_DROP_COMPLETE:
        if (!pending_drop_paths_.empty()) {
          shared_->emitter->emit_drop_files(pending_drop_paths_);
          transfer_toast_.visible = true;
          transfer_toast_.text = "PREPARING FILE TRANSFER...";
          transfer_toast_.percent = 0;
          pending_drop_paths_.clear();
        } else {
          transfer_toast_.visible = false;
          transfer_toast_.text.clear();
          transfer_toast_.percent = -1;
        }
        transfer_toast_dirty_ = true;
        render_if_needed(true);
        return;

      default:
        return;
    }
  }

#ifdef _WIN32
  void PlayerApp::init_d3d11_zero_copy() {
    shutdown_d3d11_zero_copy();
    if (renderer_ == nullptr) {
      return;
    }
    const SDL_PropertiesID rprops = SDL_GetRendererProperties(renderer_);
    if (rprops == 0) {
      return;
    }
    auto *dev = static_cast<ID3D11Device *>(
      SDL_GetPointerProperty(rprops, SDL_PROP_RENDERER_D3D11_DEVICE_POINTER, nullptr)
    );
    if (dev == nullptr) {
      return;
    }

    dev->AddRef();
    d3d11_device_ = dev;
    d3d11_device_->GetImmediateContext(&d3d11_context_);
    if (d3d11_context_ == nullptr) {
      shutdown_d3d11_zero_copy();
      return;
    }

    ID3D10Multithread *mt = nullptr;
    if (SUCCEEDED(d3d11_device_->QueryInterface(kIidD3d10Multithread, reinterpret_cast<void **>(&mt))) && mt != nullptr) {
      mt->SetMultithreadProtected(TRUE);
      mt->Release();
    }

    if (FAILED(d3d11_device_->QueryInterface(kIidD3d11VideoDevice, reinterpret_cast<void **>(&d3d11_video_device_))) || d3d11_video_device_ == nullptr) {
      std::fprintf(stderr, "[player] ID3D11VideoDevice unavailable; D3D11VA will use CPU copy fallback\n");
      std::fflush(stderr);
      shutdown_d3d11_zero_copy();
      return;
    }
    if (FAILED(d3d11_context_->QueryInterface(kIidD3d11VideoContext, reinterpret_cast<void **>(&d3d11_video_context_))) || d3d11_video_context_ == nullptr) {
      std::fprintf(stderr, "[player] ID3D11VideoContext unavailable; D3D11VA will use CPU copy fallback\n");
      std::fflush(stderr);
      shutdown_d3d11_zero_copy();
      return;
    }
    (void) d3d11_video_context_->QueryInterface(kIidD3d11VideoContext1, reinterpret_cast<void **>(&d3d11_video_context1_));

    video_decoder_.set_d3d11_device(d3d11_device_);
    std::fprintf(stderr, "[player] D3D11 zero-copy GPU rendering armed (shared SDL3 ID3D11Device)\n");
    std::fflush(stderr);
  }

  void PlayerApp::release_d3d11_video_processor() {
    if (d3d11_vp_out_view_ != nullptr) {
      d3d11_vp_out_view_->Release();
      d3d11_vp_out_view_ = nullptr;
    }
    if (d3d11_vp_ != nullptr) {
      d3d11_vp_->Release();
      d3d11_vp_ = nullptr;
    }
    if (d3d11_vp_enum_ != nullptr) {
      d3d11_vp_enum_->Release();
      d3d11_vp_enum_ = nullptr;
    }
  }

  void PlayerApp::shutdown_d3d11_zero_copy() {
    release_d3d11_video_processor();
    if (d3d11_video_context1_ != nullptr) {
      d3d11_video_context1_->Release();
      d3d11_video_context1_ = nullptr;
    }
    if (d3d11_video_context_ != nullptr) {
      d3d11_video_context_->Release();
      d3d11_video_context_ = nullptr;
    }
    if (d3d11_video_device_ != nullptr) {
      d3d11_video_device_->Release();
      d3d11_video_device_ = nullptr;
    }
    if (d3d11_context_ != nullptr) {
      d3d11_context_->Release();
      d3d11_context_ = nullptr;
    }
    if (d3d11_device_ != nullptr) {
      d3d11_device_->Release();
      d3d11_device_ = nullptr;
    }
  }

  bool PlayerApp::ensure_d3d11_zero_copy_texture(int width, int height, bool hdr) {
    if (d3d11_video_device_ == nullptr || d3d11_video_context_ == nullptr || width <= 0 || height <= 0) {
      return false;
    }

    const bool need_recreate =
      texture_ == nullptr ||
      texture_width_ != width ||
      texture_height_ != height ||
      texture_format_ != FramePixelFormat::D3D11 ||
      texture_hdr_ != hdr ||
      d3d11_vp_out_view_ == nullptr;

    if (!need_recreate) {
      return true;
    }

    release_d3d11_video_processor();
    if (texture_ != nullptr) {
      SDL_DestroyTexture(texture_);
      texture_ = nullptr;
      texture_width_ = 0;
      texture_height_ = 0;
      texture_format_ = FramePixelFormat::None;
      texture_hdr_ = false;
    }

    const SDL_PixelFormat sdl_fmt = hdr ? SDL_PIXELFORMAT_ABGR2101010 : SDL_PIXELFORMAT_BGRA32;
    const SDL_Colorspace tex_cs = hdr ? SDL_COLORSPACE_HDR10 : SDL_COLORSPACE_SRGB;
    const SDL_PropertiesID tex_props = SDL_CreateProperties();
    if (tex_props != 0) {
      SDL_SetNumberProperty(tex_props, SDL_PROP_TEXTURE_CREATE_FORMAT_NUMBER, static_cast<Sint64>(sdl_fmt));
      SDL_SetNumberProperty(tex_props, SDL_PROP_TEXTURE_CREATE_ACCESS_NUMBER, SDL_TEXTUREACCESS_TARGET);
      SDL_SetNumberProperty(tex_props, SDL_PROP_TEXTURE_CREATE_WIDTH_NUMBER, width);
      SDL_SetNumberProperty(tex_props, SDL_PROP_TEXTURE_CREATE_HEIGHT_NUMBER, height);
      SDL_SetNumberProperty(tex_props, SDL_PROP_TEXTURE_CREATE_COLORSPACE_NUMBER, static_cast<Sint64>(tex_cs));
      texture_ = SDL_CreateTextureWithProperties(renderer_, tex_props);
      SDL_DestroyProperties(tex_props);
    }
    if (texture_ == nullptr) {
      std::fprintf(stderr, "[player] D3D11 zero-copy SDL_CreateTextureWithProperties failed: %s\n", SDL_GetError());
      std::fflush(stderr);
      return false;
    }
    SDL_SetTextureScaleMode(texture_, SDL_SCALEMODE_LINEAR);
    SDL_SetTextureBlendMode(texture_, SDL_BLENDMODE_NONE);

    const SDL_PropertiesID tprops = SDL_GetTextureProperties(texture_);
    auto *dst_tex = tprops != 0
      ? static_cast<ID3D11Texture2D *>(SDL_GetPointerProperty(tprops, SDL_PROP_TEXTURE_D3D11_TEXTURE_POINTER, nullptr))
      : nullptr;
    if (dst_tex == nullptr) {
      SDL_DestroyTexture(texture_);
      texture_ = nullptr;
      return false;
    }

    D3D11_VIDEO_PROCESSOR_CONTENT_DESC content_desc {};
    content_desc.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
    content_desc.InputWidth = static_cast<UINT>(width);
    content_desc.InputHeight = static_cast<UINT>(height);
    content_desc.OutputWidth = static_cast<UINT>(width);
    content_desc.OutputHeight = static_cast<UINT>(height);
    content_desc.Usage = D3D11_VIDEO_USAGE_PLAYBACK_NORMAL;

    HRESULT hr = d3d11_video_device_->CreateVideoProcessorEnumerator(&content_desc, &d3d11_vp_enum_);
    if (FAILED(hr) || d3d11_vp_enum_ == nullptr) {
      release_d3d11_video_processor();
      SDL_DestroyTexture(texture_);
      texture_ = nullptr;
      return false;
    }
    hr = d3d11_video_device_->CreateVideoProcessor(d3d11_vp_enum_, 0, &d3d11_vp_);
    if (FAILED(hr) || d3d11_vp_ == nullptr) {
      release_d3d11_video_processor();
      SDL_DestroyTexture(texture_);
      texture_ = nullptr;
      return false;
    }

    D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC out_desc {};
    out_desc.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
    out_desc.Texture2D.MipSlice = 0;
    hr = d3d11_video_device_->CreateVideoProcessorOutputView(dst_tex, d3d11_vp_enum_, &out_desc, &d3d11_vp_out_view_);
    if (FAILED(hr) || d3d11_vp_out_view_ == nullptr) {
      release_d3d11_video_processor();
      SDL_DestroyTexture(texture_);
      texture_ = nullptr;
      return false;
    }

    const RECT rect {0, 0, static_cast<LONG>(width), static_cast<LONG>(height)};
    d3d11_video_context_->VideoProcessorSetStreamFrameFormat(d3d11_vp_, 0, D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE);
    d3d11_video_context_->VideoProcessorSetStreamAutoProcessingMode(d3d11_vp_, 0, FALSE);
    d3d11_video_context_->VideoProcessorSetOutputAlphaFillMode(d3d11_vp_, D3D11_VIDEO_PROCESSOR_ALPHA_FILL_MODE_OPAQUE, 0);
    d3d11_video_context_->VideoProcessorSetStreamSourceRect(d3d11_vp_, 0, TRUE, &rect);
    d3d11_video_context_->VideoProcessorSetStreamDestRect(d3d11_vp_, 0, TRUE, &rect);
    d3d11_video_context_->VideoProcessorSetOutputTargetRect(d3d11_vp_, TRUE, &rect);

    if (d3d11_video_context1_ != nullptr) {
      d3d11_video_context1_->VideoProcessorSetStreamColorSpace1(
        d3d11_vp_,
        0,
        hdr ? DXGI_COLOR_SPACE_YCBCR_STUDIO_G2084_LEFT_P2020 : DXGI_COLOR_SPACE_YCBCR_STUDIO_G22_LEFT_P709
      );
      d3d11_video_context1_->VideoProcessorSetOutputColorSpace1(
        d3d11_vp_,
        hdr ? DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020 : DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709
      );
    } else {
      if (hdr) {
        // Require ID3D11VideoContext1 for exact BT.2020 PQ colorspace signaling; otherwise fall back to CPU P010 upload.
        release_d3d11_video_processor();
        SDL_DestroyTexture(texture_);
        texture_ = nullptr;
        return false;
      }
      D3D11_VIDEO_PROCESSOR_COLOR_SPACE in_cs {};
      in_cs.YCbCr_Matrix = 1;  // BT.709
      D3D11_VIDEO_PROCESSOR_COLOR_SPACE out_cs {};
      out_cs.RGB_Range = 0;  // Full 0-255
      d3d11_video_context_->VideoProcessorSetStreamColorSpace(d3d11_vp_, 0, &in_cs);
      d3d11_video_context_->VideoProcessorSetOutputColorSpace(d3d11_vp_, &out_cs);
    }

    texture_width_ = width;
    texture_height_ = height;
    texture_format_ = FramePixelFormat::D3D11;
    texture_hdr_ = hdr;
    return true;
  }

  bool PlayerApp::render_d3d11_zero_copy_frame(const DecodedFrame &frame, bool current_hdr) {
    if (!frame.hw_frame || frame.hw_frame->data[0] == nullptr) {
      return false;
    }
    if (!ensure_d3d11_zero_copy_texture(frame.width, frame.height, current_hdr)) {
      return false;
    }

    auto *src_tex = reinterpret_cast<ID3D11Texture2D *>(frame.hw_frame->data[0]);
    const UINT array_slice = static_cast<UINT>(reinterpret_cast<uintptr_t>(frame.hw_frame->data[1]));

    D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC in_desc {};
    in_desc.FourCC = 0;
    in_desc.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
    in_desc.Texture2D.MipSlice = 0;
    in_desc.Texture2D.ArraySlice = array_slice;

    ID3D11VideoProcessorInputView *in_view = nullptr;
    HRESULT hr = d3d11_video_device_->CreateVideoProcessorInputView(src_tex, d3d11_vp_enum_, &in_desc, &in_view);
    if (FAILED(hr) || in_view == nullptr) {
      std::fprintf(stderr, "[player] CreateVideoProcessorInputView failed (hr=0x%08lx)\n", static_cast<unsigned long>(hr));
      std::fflush(stderr);
      return false;
    }

    D3D11_VIDEO_PROCESSOR_STREAM stream {};
    stream.Enable = TRUE;
    stream.pInputSurface = in_view;
    hr = d3d11_video_context_->VideoProcessorBlt(d3d11_vp_, d3d11_vp_out_view_, 0, 1, &stream);
    in_view->Release();
    if (FAILED(hr)) {
      std::fprintf(stderr, "[player] VideoProcessorBlt failed (hr=0x%08lx)\n", static_cast<unsigned long>(hr));
      std::fflush(stderr);
      return false;
    }
    return true;
  }

  bool PlayerApp::fallback_d3d11_frame_to_software(DecodedFrame &frame) {
    if (!frame.hw_frame) {
      return false;
    }
    AvFramePtr sw(av_frame_alloc());
    if (!sw) {
      frame.hw_frame.reset();
      frame.format = FramePixelFormat::None;
      return false;
    }
    const AVPixelFormat preferred_fmt = frame.is_10bit ? AV_PIX_FMT_P010LE : AV_PIX_FMT_NV12;
    sw->format = preferred_fmt;
    int err = av_hwframe_transfer_data(sw.get(), frame.hw_frame.get(), 0);
    if (err < 0) {
      av_frame_unref(sw.get());
      sw->format = AV_PIX_FMT_NONE;
      err = av_hwframe_transfer_data(sw.get(), frame.hw_frame.get(), 0);
    }
    frame.hw_frame.reset();
    if (err < 0 || (sw->format != AV_PIX_FMT_NV12 && sw->format != AV_PIX_FMT_P010LE)) {
      frame.format = FramePixelFormat::None;
      return false;
    }

    const int w = sw->width;
    const int h = sw->height;
    const int chroma_h = (h + 1) / 2;
    const int y_row = (sw->format == AV_PIX_FMT_P010LE) ? w * 2 : w;
    const int uv_row = (sw->format == AV_PIX_FMT_P010LE) ? ((w + 1) / 2) * 4 : w;
    frame.format = (sw->format == AV_PIX_FMT_P010LE) ? FramePixelFormat::P010 : FramePixelFormat::NV12;
    frame.width = w;
    frame.height = h;
    frame.y_pitch = y_row;
    frame.uv_pitch = uv_row;
    frame.y_plane.resize(static_cast<size_t>(y_row) * static_cast<size_t>(h));
    for (int row = 0; row < h; ++row) {
      std::memcpy(
        frame.y_plane.data() + static_cast<size_t>(row) * static_cast<size_t>(y_row),
        sw->data[0] + static_cast<ptrdiff_t>(row) * static_cast<ptrdiff_t>(sw->linesize[0]),
        static_cast<size_t>(y_row)
      );
    }
    frame.u_or_uv_plane.resize(static_cast<size_t>(uv_row) * static_cast<size_t>(chroma_h));
    for (int row = 0; row < chroma_h; ++row) {
      std::memcpy(
        frame.u_or_uv_plane.data() + static_cast<size_t>(row) * static_cast<size_t>(uv_row),
        sw->data[1] + static_cast<ptrdiff_t>(row) * static_cast<ptrdiff_t>(sw->linesize[1]),
        static_cast<size_t>(uv_row)
      );
    }
    frame.v_plane.clear();
    return true;
  }
#endif

  void PlayerApp::render_if_needed(bool force_redraw) {
    if (renderer_ == nullptr) {
      return;
    }

    const bool current_hdr = hdr_active_.load(std::memory_order_acquire);
    const bool got_frame = video_decoder_.consume_latest_frame(render_frame_);
    const bool mic_dirty = mic_hud_dirty_.exchange(false, std::memory_order_acq_rel);
    const bool toast_dirty = transfer_toast_dirty_;
    transfer_toast_dirty_ = false;
    const bool hdr_changed = (texture_ != nullptr && texture_hdr_ != current_hdr);
    if (!got_frame && !force_redraw && !hdr_changed && !mic_dirty && !toast_dirty) {
      return;
    }

    const auto render_start = got_frame ? std::chrono::steady_clock::now() : std::chrono::steady_clock::time_point {};

    if ((got_frame || hdr_changed) && render_frame_.width > 0 && render_frame_.height > 0 && render_frame_.format != FramePixelFormat::None) {
#ifdef _WIN32
      if (render_frame_.format == FramePixelFormat::D3D11) {
        if (render_d3d11_zero_copy_frame(render_frame_, current_hdr)) {
          zero_copy_render_active_ = true;
        } else {
          std::fprintf(stderr, "[player] D3D11 zero-copy blit unavailable; switching to CPU copy fallback\n");
          std::fflush(stderr);
          video_decoder_.disable_zero_copy_fallback();
          release_d3d11_video_processor();
          zero_copy_render_active_ = false;
          if (texture_ != nullptr) {
            SDL_DestroyTexture(texture_);
            texture_ = nullptr;
            texture_width_ = 0;
            texture_height_ = 0;
            texture_format_ = FramePixelFormat::None;
            texture_hdr_ = false;
          }
          (void) fallback_d3d11_frame_to_software(render_frame_);
        }
      } else {
        zero_copy_render_active_ = false;
      }
#else
      zero_copy_render_active_ = false;
#endif
    }

    if ((got_frame || hdr_changed) && render_frame_.width > 0 && render_frame_.height > 0 && render_frame_.format != FramePixelFormat::None && render_frame_.format != FramePixelFormat::D3D11) {
      if (texture_ == nullptr || texture_width_ != render_frame_.width || texture_height_ != render_frame_.height || texture_format_ != render_frame_.format || texture_hdr_ != current_hdr) {
#ifdef _WIN32
        release_d3d11_video_processor();
#endif
        if (texture_ != nullptr) {
          SDL_DestroyTexture(texture_);
          texture_ = nullptr;
        }
        SDL_PixelFormat sdl_fmt = SDL_PIXELFORMAT_IYUV;
        if (render_frame_.format == FramePixelFormat::P010) {
          sdl_fmt = SDL_PIXELFORMAT_P010;
        } else if (render_frame_.format == FramePixelFormat::NV12) {
          sdl_fmt = SDL_PIXELFORMAT_NV12;
        }
        const SDL_Colorspace tex_colorspace = current_hdr ? SDL_COLORSPACE_BT2020_LIMITED : SDL_COLORSPACE_BT709_LIMITED;
        const SDL_PropertiesID tex_props = SDL_CreateProperties();
        if (tex_props != 0) {
          SDL_SetNumberProperty(tex_props, SDL_PROP_TEXTURE_CREATE_FORMAT_NUMBER, static_cast<Sint64>(sdl_fmt));
          SDL_SetNumberProperty(tex_props, SDL_PROP_TEXTURE_CREATE_ACCESS_NUMBER, SDL_TEXTUREACCESS_STREAMING);
          SDL_SetNumberProperty(tex_props, SDL_PROP_TEXTURE_CREATE_WIDTH_NUMBER, render_frame_.width);
          SDL_SetNumberProperty(tex_props, SDL_PROP_TEXTURE_CREATE_HEIGHT_NUMBER, render_frame_.height);
          SDL_SetNumberProperty(tex_props, SDL_PROP_TEXTURE_CREATE_COLORSPACE_NUMBER, static_cast<Sint64>(tex_colorspace));
          texture_ = SDL_CreateTextureWithProperties(renderer_, tex_props);
          SDL_DestroyProperties(tex_props);
        }
        if (texture_ != nullptr) {
          SDL_SetTextureScaleMode(texture_, SDL_SCALEMODE_LINEAR);
    SDL_SetTextureBlendMode(texture_, SDL_BLENDMODE_NONE);
          texture_width_ = render_frame_.width;
          texture_height_ = render_frame_.height;
          texture_format_ = render_frame_.format;
          texture_hdr_ = current_hdr;
        } else {
          std::fprintf(
            stderr,
            "[player] SDL_CreateTextureWithProperties failed (%dx%d fmt=%d hdr=%s): %s\n",
            render_frame_.width,
            render_frame_.height,
            static_cast<int>(render_frame_.format),
            current_hdr ? "true" : "false",
            SDL_GetError()
          );
          std::fflush(stderr);
          texture_width_ = 0;
          texture_height_ = 0;
          texture_format_ = FramePixelFormat::None;
          texture_hdr_ = false;
        }
      }

      if (texture_ != nullptr) {
        if (render_frame_.format == FramePixelFormat::P010 || render_frame_.format == FramePixelFormat::NV12) {
          SDL_UpdateNVTexture(
            texture_,
            nullptr,
            render_frame_.y_plane.data(),
            render_frame_.y_pitch,
            render_frame_.u_or_uv_plane.data(),
            render_frame_.uv_pitch
          );
        } else {
          SDL_UpdateYUVTexture(
            texture_,
            nullptr,
            render_frame_.y_plane.data(),
            render_frame_.y_pitch,
            render_frame_.u_or_uv_plane.data(),
            render_frame_.uv_pitch,
            render_frame_.v_plane.data(),
            render_frame_.uv_pitch
          );
        }
      }
    }

    int out_w = 0;
    int out_h = 0;
    SDL_GetCurrentRenderOutputSize(renderer_, &out_w, &out_h);
    SDL_SetRenderDrawColor(renderer_, 0, 0, 0, 255);
    SDL_RenderClear(renderer_);
    if (texture_ != nullptr && texture_width_ > 0 && texture_height_ > 0) {
      const SDL_Rect dst = compute_video_dst_rect(out_w, out_h, texture_width_, texture_height_);
      const SDL_FRect dst_f {
        static_cast<float>(dst.x),
        static_cast<float>(dst.y),
        static_cast<float>(dst.w),
        static_cast<float>(dst.h),
      };
      SDL_RenderTexture(renderer_, texture_, nullptr, &dst_f);
    }
    // Measure client upload + draw submission time before HUD drawing and VSync present wait.
    if (got_frame) {
      const auto render_us = std::chrono::duration_cast<std::chrono::microseconds>(
                               std::chrono::steady_clock::now() - render_start
      )
                               .count();
      if (render_us >= 0) {
        render_time_us_sum_ += static_cast<uint64_t>(render_us);
        render_time_samples_ += 1;
      }
    }
    mic_hud_rect_ = render_mic_hud_pill(renderer_, out_w, out_h, mic_forwarder_.status());
    if (show_stats_overlay_) {
      OverlayMetrics metrics;
      metrics.width = last_stats_.width > 0 ? last_stats_.width : (texture_width_ > 0 ? texture_width_ : active_start_.width);
      metrics.height = last_stats_.height > 0 ? last_stats_.height : (texture_height_ > 0 ? texture_height_ : active_start_.height);
      metrics.rx_fps = last_stats_.fps;
      metrics.dec_fps = last_stats_.decoded_fps;
      metrics.pending_frames = last_stats_.pending_frames;
      metrics.rtt_ms = last_stats_.rtt_ms;
      metrics.rtt_variance_ms = last_stats_.rtt_variance_ms;
      metrics.bitrate_mbps = measured_bitrate_mbps_;
      metrics.frame_loss_pct = last_stats_.frame_loss_pct;
      metrics.total_dropped_frames = last_stats_.dropped_frames;
      metrics.rtp_video_pps = last_stats_.rtp_video_pps;
      metrics.rtp_fec_pps = last_stats_.rtp_fec_pps;
      metrics.stall_detected = stall_detected_;
      metrics.host_latency_ms = last_stats_.host_latency_ms;
      metrics.decode_latency_ms = last_stats_.decode_latency_ms;
      metrics.render_latency_ms = last_stats_.render_latency_ms;
      metrics.codec_label = video_format_label(active_video_format_.load(std::memory_order_acquire));
      metrics.hardware_decode = video_decoder_.using_hardware();
      metrics.zero_copy = metrics.hardware_decode && zero_copy_render_active_;
      metrics.hdr_active = current_hdr;
      metrics.is_10bit = video_decoder_.is_10bit();
      metrics.anchor_top_left = stats_overlay_top_left_;
      metrics.top_offset = (!stats_overlay_top_left_ && mic_hud_rect_.h > 0.0f)
        ? static_cast<int>(mic_hud_rect_.h) + 8
        : 0;
      render_stats_overlay(renderer_, out_w, out_h, metrics);
    }
    if (transfer_toast_.visible) {
      render_transfer_toast(renderer_, out_w, out_h, transfer_toast_);
    }
    SDL_RenderPresent(renderer_);
  }

  void PlayerApp::maybe_emit_stats() {
    if (!streaming_.load(std::memory_order_acquire)) {
      return;
    }
    const auto now = std::chrono::steady_clock::now();
    if (!stats_clock_initialized_) {
      // Anchor the first stats interval once streaming begins so handshake time doesn't skew tick #1.
      last_stats_time_ = now;
      stats_clock_initialized_ = true;
      (void) video_decoder_.take_stats();
      RTP_VIDEO_STATS baseline {};
      LiGetRTPVideoStats(&baseline);
      last_rtp_video_packets_ = baseline.packetCountVideo;
      last_rtp_fec_packets_ = baseline.packetCountFec;
      render_time_us_sum_ = 0;
      render_time_samples_ = 0;
      return;
    }

    const auto elapsed_ms = std::chrono::duration_cast<std::chrono::milliseconds>(now - last_stats_time_).count();
    if (elapsed_ms < 1000) {
      return;
    }

    const double elapsed_sec = static_cast<double>(elapsed_ms) / 1000.0;
    const VideoDecodeStats dec_stats = video_decoder_.take_stats();

    uint32_t rtt_ms = 0;
    uint32_t rtt_var = 0;
    LiGetEstimatedRttInfo(&rtt_ms, &rtt_var);

    RTP_VIDEO_STATS rtp_stats {};
    LiGetRTPVideoStats(&rtp_stats);
    const uint32_t delta_video_pkts = rtp_stats.packetCountVideo - last_rtp_video_packets_;
    const uint32_t delta_fec_pkts = rtp_stats.packetCountFec - last_rtp_fec_packets_;
    last_rtp_video_packets_ = rtp_stats.packetCountVideo;
    last_rtp_fec_packets_ = rtp_stats.packetCountFec;

    const int pending_frames = std::max(0, LiGetPendingVideoFrames());

    double frame_loss_pct = 0.0;
    bool stall_detected = false;
    const uint64_t total_expected = dec_stats.received_frames + dec_stats.dropped_frames;
    if (total_expected > 0) {
      frame_loss_pct = (static_cast<double>(dec_stats.dropped_frames) * 100.0) / static_cast<double>(total_expected);
    } else if (delta_video_pkts > 0) {
      // RTP video packets arrived during this interval yet zero complete frames assembled (FEC blackout).
      frame_loss_pct = 100.0;
      stall_detected = true;
    }
    stall_detected_ = stall_detected;

    double render_latency_ms = 0.0;
    if (render_time_samples_ > 0) {
      render_latency_ms = static_cast<double>(render_time_us_sum_) / (1000.0 * static_cast<double>(render_time_samples_));
    }
    render_time_us_sum_ = 0;
    render_time_samples_ = 0;

    measured_bitrate_mbps_ = (static_cast<double>(dec_stats.received_bytes) * 8.0) / (elapsed_sec * 1000000.0);

    PlayerStats stats;
    stats.fps = static_cast<double>(dec_stats.received_frames) / elapsed_sec;
    stats.decoded_fps = static_cast<double>(dec_stats.decoded_frames) / elapsed_sec;
    stats.rtt_ms = rtt_ms;
    stats.width = video_decoder_.active_width() > 0 ? video_decoder_.active_width() : active_start_.width;
    stats.height = video_decoder_.active_height() > 0 ? video_decoder_.active_height() : active_start_.height;
    stats.rtt_variance_ms = rtt_var;
    stats.bitrate_mbps = measured_bitrate_mbps_;
    stats.frame_loss_pct = frame_loss_pct;
    stats.dropped_frames = dec_stats.total_dropped_frames;
    stats.rtp_video_pps = static_cast<double>(delta_video_pkts) / elapsed_sec;
    stats.rtp_fec_pps = static_cast<double>(delta_fec_pkts) / elapsed_sec;
    stats.pending_frames = pending_frames;
    stats.host_latency_ms = dec_stats.host_latency_ms;
    stats.decode_latency_ms = dec_stats.decode_latency_ms;
    stats.render_latency_ms = render_latency_ms;
    stats.zero_copy = video_decoder_.using_hardware() && zero_copy_render_active_;
    last_stats_ = stats;
    shared_->emitter->emit_stats(stats);
    last_stats_time_ = now;
    // Only force an idle redraw when no frames decoded in this interval; active streams
    // pick up the refreshed HUD values on the next decoded frame without adding a VSync stall.
    if (show_stats_overlay_ && dec_stats.decoded_frames == 0) {
      render_if_needed(true);
    }
  }

  void PlayerApp::add_gamepad(SDL_JoystickID instance_id) {
    SDL_Gamepad *controller = SDL_OpenGamepad(instance_id);
    if (controller == nullptr) {
      return;
    }
    const SDL_JoystickID opened_id = SDL_GetGamepadID(controller);
    int free_slot = -1;
    uint16_t mask = 0;
    {
      std::lock_guard<std::mutex> lock(gamepads_mutex_);
      if (find_gamepad_slot(opened_id) >= 0) {
        SDL_CloseGamepad(controller);
        return;
      }
      for (int i = 0; i < static_cast<int>(gamepads_.size()); ++i) {
        if (gamepads_[i].controller == nullptr) {
          free_slot = i;
          break;
        }
      }
      if (free_slot < 0) {
        SDL_CloseGamepad(controller);
        return;
      }

      gamepads_[free_slot] = GamepadSlot {};
      gamepads_[free_slot].controller = controller;
      gamepads_[free_slot].instance_id = opened_id;
      mask = active_gamepad_mask();
    }

    if (streaming_.load(std::memory_order_acquire)) {
      LiSendControllerArrivalEvent(
        static_cast<uint8_t>(free_slot),
        mask,
        LI_CTYPE_XBOX,
        0xFFFF,
        LI_CCAP_ANALOG_TRIGGERS | LI_CCAP_RUMBLE
      );
      send_gamepad_state(free_slot);
    }
  }

  void PlayerApp::remove_gamepad(SDL_JoystickID instance_id) {
    int slot = -1;
    uint16_t mask = 0;
    {
      std::lock_guard<std::mutex> lock(gamepads_mutex_);
      slot = find_gamepad_slot(instance_id);
      if (slot < 0) {
        return;
      }
      SDL_CloseGamepad(gamepads_[slot].controller);
      gamepads_[slot] = GamepadSlot {};
      mask = active_gamepad_mask();
    }

    if (streaming_.load(std::memory_order_acquire)) {
      LiSendMultiControllerEvent(
        static_cast<uint8_t>(slot),
        mask,
        0,
        0,
        0,
        0,
        0,
        0,
        0
      );
    }
  }

  int PlayerApp::find_gamepad_slot(SDL_JoystickID instance_id) const {
    for (int i = 0; i < static_cast<int>(gamepads_.size()); ++i) {
      if (gamepads_[i].controller != nullptr && gamepads_[i].instance_id == instance_id) {
        return i;
      }
    }
    return -1;
  }

  uint16_t PlayerApp::active_gamepad_mask() const {
    uint16_t mask = 0;
    for (int i = 0; i < static_cast<int>(gamepads_.size()); ++i) {
      if (gamepads_[i].controller != nullptr) {
        mask |= static_cast<uint16_t>(1U << i);
      }
    }
    return mask;
  }

  void PlayerApp::send_gamepad_state(int slot_index) {
    if (!streaming_.load(std::memory_order_acquire) || slot_index < 0 || slot_index >= static_cast<int>(gamepads_.size())) {
      return;
    }
    const auto &gp = gamepads_[slot_index];
    LiSendMultiControllerEvent(
      static_cast<uint8_t>(slot_index),
      active_gamepad_mask(),
      gp.buttons,
      gp.left_trigger,
      gp.right_trigger,
      gp.lx,
      gp.ly,
      gp.rx,
      gp.ry
    );
  }

  void PlayerApp::cb_stage_starting(int stage) {
    auto *self = g_active_player.load(std::memory_order_acquire);
    if (self == nullptr) {
      return;
    }
    const char *name = LiGetStageName(stage);
    self->shared_->emitter->emit_state("connecting", name != nullptr ? name : "Connecting");
  }

  void PlayerApp::cb_stage_complete(int /*stage*/) {
  }

  void PlayerApp::cb_stage_failed(int stage, int error_code) {
    auto *self = g_active_player.load(std::memory_order_acquire);
    if (self == nullptr) {
      return;
    }
    const char *name = LiGetStageName(stage);
    std::fprintf(
      stderr,
      "[player] stage failed: %s (stage=%d, error=%d)\n",
      name != nullptr ? name : "unknown",
      stage,
      error_code
    );
    std::fflush(stderr);
    if (!self->shared_->stop_requested.load(std::memory_order_acquire) && !self->terminal_event_emitted_.exchange(true)) {
      std::string msg = std::string("Stage ") + (name != nullptr ? name : std::to_string(stage)) +
                        " failed (error " + std::to_string(error_code) + ")";
      self->shared_->emitter->emit_error("STAGE_FAILED", msg);
      self->exit_code_.store(1, std::memory_order_release);
    }
    self->shared_->stop_requested.store(true, std::memory_order_release);
    push_sdl_wake_event(self->shared_);
  }

  void PlayerApp::cb_connection_started() {
    auto *self = g_active_player.load(std::memory_order_acquire);
    if (self == nullptr || self->shared_->stop_requested.load(std::memory_order_acquire)) {
      return;
    }
    std::fprintf(stderr, "[player] connection started\n");
    std::fflush(stderr);
    self->streaming_.store(true, std::memory_order_release);
    if (!self->active_start_.client_cert_pem.empty() && !self->active_start_.client_key_pem.empty()) {
      MicForwarderConfig mic_cfg;
      mic_cfg.host_address = self->active_start_.host_address;
      mic_cfg.https_port = self->active_start_.https_port;
      mic_cfg.host_header = self->active_start_.host_header;
      mic_cfg.client_cert_pem = self->active_start_.client_cert_pem;
      mic_cfg.client_key_pem = self->active_start_.client_key_pem;
      mic_cfg.server_cert_pem = self->active_start_.server_cert_pem;
      mic_cfg.initial_mode = parse_mic_mode(self->active_start_.mic_mode);
      auto shared_copy = self->shared_;
      self->mic_forwarder_.start(
        std::move(mic_cfg),
        [self](bool duck) {
          self->audio_player_.set_ducking(duck);
        },
        [self, shared_copy]() {
          self->mic_hud_dirty_.store(true, std::memory_order_release);
          push_sdl_wake_event(shared_copy);
        }
      );
    }
    self->shared_->emitter->emit_state("streaming", "Streaming");
    push_sdl_wake_event(self->shared_);
  }

  void PlayerApp::cb_connection_terminated(int error_code) {
    auto *self = g_active_player.load(std::memory_order_acquire);
    if (self == nullptr) {
      return;
    }
    std::fprintf(stderr, "[player] connection terminated (code=%d)\n", error_code);
    std::fflush(stderr);
    self->streaming_.store(false, std::memory_order_release);
    self->audio_player_.set_ducking(false);
    if (!self->terminal_event_emitted_.exchange(true)) {
      if (error_code == ML_ERROR_GRACEFUL_TERMINATION) {
        self->shared_->emitter->emit_state("stopped", "Stream ended by host");
      } else {
        self->shared_->emitter->emit_error(
          "CONNECTION_TERMINATED",
          "Connection terminated (error " + std::to_string(error_code) + ")"
        );
        self->exit_code_.store(1, std::memory_order_release);
      }
    }
    self->shared_->stop_requested.store(true, std::memory_order_release);
    push_sdl_wake_event(self->shared_);
  }

  void PlayerApp::cb_log_message(const char *format, ...) {
    va_list args;
    va_start(args, format);
    std::vfprintf(stderr, format, args);
    va_end(args);
  }

  void PlayerApp::cb_set_hdr_mode(bool hdr_enabled) {
    auto *self = g_active_player.load(std::memory_order_acquire);
    if (self == nullptr) {
      return;
    }
    self->hdr_active_.store(hdr_enabled, std::memory_order_release);
    std::fprintf(stderr, "[player] HDR mode %s by host\n", hdr_enabled ? "enabled" : "disabled");
    std::fflush(stderr);
    push_sdl_wake_event(self->shared_);
  }

  void PlayerApp::cb_rumble(unsigned short controller_number, unsigned short low_freq, unsigned short high_freq) {
    auto *self = g_active_player.load(std::memory_order_acquire);
    if (self == nullptr || controller_number >= self->gamepads_.size()) {
      return;
    }
    std::lock_guard<std::mutex> lock(self->gamepads_mutex_);
    if (SDL_Gamepad *ctrl = self->gamepads_[controller_number].controller; ctrl != nullptr) {
      SDL_RumbleGamepad(ctrl, low_freq, high_freq, 10000);
    }
  }

  void PlayerApp::cb_rumble_triggers(uint16_t controller_number, uint16_t left_trigger, uint16_t right_trigger) {
    auto *self = g_active_player.load(std::memory_order_acquire);
    if (self == nullptr || controller_number >= self->gamepads_.size()) {
      return;
    }
    std::lock_guard<std::mutex> lock(self->gamepads_mutex_);
    if (SDL_Gamepad *ctrl = self->gamepads_[controller_number].controller; ctrl != nullptr) {
      SDL_RumbleGamepadTriggers(ctrl, left_trigger, right_trigger, 10000);
    }
  }

  int PlayerApp::cb_video_setup(int video_format, int width, int height, int redraw_rate, void *context, int /*dr_flags*/) {
    auto *self = static_cast<PlayerApp *>(context);
    if (self == nullptr) {
      self = g_active_player.load(std::memory_order_acquire);
    }
    if (self == nullptr) {
      return -1;
    }
    self->active_video_format_.store(video_format, std::memory_order_release);
    return self->video_decoder_.setup(video_format, width, height, redraw_rate);
  }

  void PlayerApp::cb_video_start() {
  }

  void PlayerApp::cb_video_stop() {
  }

  void PlayerApp::cb_video_cleanup() {
    auto *self = g_active_player.load(std::memory_order_acquire);
    if (self != nullptr) {
      self->video_decoder_.cleanup();
    }
  }

  int PlayerApp::cb_video_submit(PDECODE_UNIT decode_unit) {
    auto *self = g_active_player.load(std::memory_order_acquire);
    return self != nullptr ? self->video_decoder_.submit_decode_unit(decode_unit) : DR_OK;
  }

  int PlayerApp::cb_audio_init(
    int audio_config,
    const POPUS_MULTISTREAM_CONFIGURATION opus_config,
    void *context,
    int /*ar_flags*/
  ) {
    auto *self = static_cast<PlayerApp *>(context);
    if (self == nullptr) {
      self = g_active_player.load(std::memory_order_acquire);
    }
    return self != nullptr ? self->audio_player_.init(audio_config, opus_config) : -1;
  }

  void PlayerApp::cb_audio_start() {
  }

  void PlayerApp::cb_audio_stop() {
  }

  void PlayerApp::cb_audio_cleanup() {
    auto *self = g_active_player.load(std::memory_order_acquire);
    if (self != nullptr) {
      self->audio_player_.cleanup();
    }
  }

  void PlayerApp::cb_audio_decode_and_play(char *sample_data, int sample_length) {
    auto *self = g_active_player.load(std::memory_order_acquire);
    if (self != nullptr) {
      self->audio_player_.decode_and_play(sample_data, sample_length);
    }
  }

}  // namespace sidelantern::player
