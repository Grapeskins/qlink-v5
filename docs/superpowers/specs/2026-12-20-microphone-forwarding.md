# SideLantern Cross-Platform Client-to-Host Microphone Forwarding

- **Date**: 2026-12-20
- **Status**: Implementing
- **Scope**: Host Engine (`src/`, macOS & Windows), macOS Virtual Microphone (`src/platform/macos/virtual_mic/`), Windows Virtual Microphone Host (`src/platform/windows/virtual_mic_host.*`), Desktop Native Player (`player/`), Desktop App (`desktop/`), with protocol alignment for iOS and Android.

---

## 1. Goals & Design Principles

1. **Zero new network ports & full overlay parity**: Runs over the existing GameStream paired-client HTTPS listener (`PORT_HTTPS = base - 5`, default `47984/tcp`) via HTTP/1.1 `Upgrade: websocket` to `WSS /sidelantern/v1/mic`. Works identically over LAN, Tailscale (`tsnet` / `tsnet-mobile`), EasyTier (`easytier` / `easytier-mobile`), and custom `basePort`, with zero changes to the 4 overlay engines and zero forks of `moonlight-common-c` or `Simple-Web-Server`.
2. **Strict stock Moonlight backward compatibility**: Upstream Moonlight clients never access `/sidelantern/v1/*` and `/serverinfo` is untouched. SideLantern clients probing older hosts or upstream Sunshine detect the absence of `mic_version` on `/sidelantern/v1/stream-modes` (or `404` on `/sidelantern/v1/mic`) and cleanly disable microphone forwarding.
3. **Host privacy toggle & active-stream ownership**: Controlled by `mic_forwarding` in `sunshine.conf` (default `true`). When disabled, the host rejects `/sidelantern/v1/mic` with `403` and never routes audio to or switches the virtual microphone. Even paired devices may only connect while their `client.uuid` owns an active streaming session (`409` otherwise).
4. **On-demand auto-trigger**: Instead of keeping mobile/Bluetooth microphones open continuously (which forces AirPods and Bluetooth headsets from 48 kHz stereo A2DP into 8/16 kHz mono HFP), the host monitors capture activity on the virtual microphone and emits `mic_demand` signals so clients open the mic only while a host application is actively recording.
5. **Input-only virtual mic on macOS**: `SideLanternMic.driver` exposes a single 48 kHz mono Float32 input device (`SideLantern Virtual Mic`) with zero output streams. Host PCM injection uses CoreAudio Custom Properties rather than an output stream so system audio/Process Tap is never polluted and `kAudioDevicePropertyDeviceIsRunningSomewhere` reflects only genuine host-app capture (`StartIO` / `StopIO`).

---

## 2. Host Configuration & Capability Discovery

### 2.1 Host Configuration (`sunshine.conf`)
- Key: `mic_forwarding` (boolean parsed via `bool_f`, stored in `config::stream.mic_forwarding`, default `true`).
- Live config update: `POST /api/config` updates `config::stream.mic_forwarding` immediately and notifies `mic_relay::global_service()->set_enabled(...)` (closing any active mic WSS session and releasing the virtual mic when turned off).
- Desktop Host Settings (`desktop/lib/sunshine-api.cjs`):
  - Read: `micForwarding: !BOOLEAN_DISABLED.has(String(config.mic_forwarding).toLowerCase())` (defaults to `true` when omitted).
  - Write: omits key when `true` unless already explicitly present (`'enabled'`), writes `'disabled'` when `false`.

### 2.2 Capability Attributes on `GET /sidelantern/v1/stream-modes`
Add four backward-compatible attributes on `<root>`:
- `mic_version="1"`
- `mic_enabled="1"` when `config::stream.mic_forwarding` is true, `"0"` when false
- `mic_driver_ready="1"` when the host virtual microphone sink reports driver readiness, `"0"` otherwise
- `mic_auto_trigger="1"` when the host virtual microphone sink supports capture-demand auto-trigger, `"0"` otherwise

---

## 3. Transport & WebSocket Handshake (`WSS /sidelantern/v1/mic`)

### 3.1 `Simple-Web-Server` Upgrade Hook
`SunshineHTTPSServer` (`src/nvhttp.cpp`) registers `https_server.on_upgrade`. `Simple-Web-Server` invokes `on_upgrade(socket, request)` after TLS handshake and mTLS certificate verification (`handle_handshake`) have completed, passing ownership of `std::unique_ptr<SunshineHTTPS>`.

### 3.2 Authentication & Preconditions (Exact Order)
Checked on every upgrade request before switching protocols:
1. **Path check**: Request path must be `/sidelantern/v1/mic` → otherwise `404 Not Found` (`{"error":"not_found"}`).
2. **Paired mTLS client**: `authenticated_request_client(server, *req)` must succeed → otherwise `401 Unauthorized` (`{"error":"device_not_paired"}`).
3. **Host privacy toggle**: `config::stream.mic_forwarding` (and service enabled flag) must be `true` → otherwise `403 Forbidden` (`{"error":"mic_disabled","enabled":false}`).
4. **Active stream ownership**: `rtsp_stream::has_active_session(client->uuid)` must be `true` → otherwise `409 Conflict` (`{"error":"no_active_stream"}`).
5. **RFC 6455 WebSocket headers**:
   - `Upgrade` contains `websocket` (case-insensitive)
   - `Connection` contains `Upgrade` (case-insensitive)
   - `Sec-WebSocket-Version: 13`
   - Valid `Sec-WebSocket-Key` (16-byte base64, 24 chars)
   - Failure → `400 Bad Request` (`{"error":"invalid_websocket_handshake"}`).

On success, compute `Sec-WebSocket-Accept = Base64(SHA1(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))`, send `101 Switching Protocols`, and hand the `SunshineHTTPS` socket to `mic_relay::service`, which drives all I/O purely via asynchronous `boost::asio::async_read` / `async_write` so `nvhttp`'s single-threaded `io_service` never blocks.

### 3.3 Session Lifecycle
- Single active WSS mic session at a time; a newer valid connection gracefully replaces the previous session.
- When the RTSP streaming session ends (`stream::session::join` / `running_sessions == 0`), `mic_relay` closes the active WSS session (WebSocket Close `1000`), flushes/resets the sink, and restores the original OS default input device.

---

## 4. Framing, Control JSON & Audio Codec

### 4.1 Codec Parameters
- **Codec**: Opus (`OPUS_APPLICATION_VOIP`)
- **Sample rate**: `48000 Hz`
- **Channels**: `1` (Mono)
- **Frame duration**: `20 ms` (`960` samples/frame, `50` packets/second)
- **Bitrate**: `32000 bps` (`32 kbps`, CVBR)
- **Resilience & DTX**: `OPUS_SET_INBAND_FEC(1)`, `OPUS_SET_DTX(1)`, `OPUS_SET_SIGNAL(OPUS_SIGNAL_VOICE)`

### 4.2 Control Frames (WebSocket Text Frame, UTF-8 JSON)
**Host → Client**:
- `hello` (sent immediately after 101 upgrade, and whenever driver readiness changes):
  ```json
  {"type":"hello","version":1,"sample_rate":48000,"channels":1,"frame_ms":20,"driver_ready":true,"auto_trigger":true}
  ```
- `mic_demand` (sent when host app capture demand changes, with 400 ms debounce on `false`):
  ```json
  {"type":"mic_demand","active":true,"reason":"host_app_capture","hold_hint_ms":10000}
  ```
- `status` (periodic/state summary):
  ```json
  {"type":"status","state":"streaming","dropped_frames":0}
  ```
  `state` values: `"streaming"`, `"idle"`, `"driver_missing"`.

**Client → Host**:
- `mic_state` (sent when capture mode or capture active state changes):
  ```json
  {"type":"mic_state","capturing":true,"mode":"auto","sample_rate":48000,"channels":1,"frame_ms":20}
  ```
  `mode` values: `"auto"`, `"manual"`, `"off"` (or `"ptt"`).
- `ping` (keepalive every ~5 s; server responds with `pong` or WebSocket Pong):
  ```json
  {"type":"ping","ts":123456789}
  ```

### 4.3 Binary Audio Frames (WebSocket Binary Frame)
Compact 8-byte header (network big-endian) followed by the raw Opus packet:
```text
Byte 0:    version (upper 4 bits = 1) | flags (lower 4 bits: bit0=VAD_SPEECH, bit1=DTX_SILENCE, bit2=END_OF_UTTERANCE)
Byte 1:    reserved (0)
Byte 2-3:  uint16_be sequence_number
Byte 4-7:  uint32_be timestamp_ms (monotonic relative capture timestamp in ms)
Byte 8..N: raw Opus payload (must be non-empty when !DTX_SILENCE; max 1500 bytes)
```

### 4.4 Host Jitter Guard, PLC & Fade-In
- **Stale frame drop**: Track the monotonic offset between client `timestamp_ms` and host arrival clock; frames arriving more than `200 ms` behind the leading timeline are dropped to prevent unbounded latency buildup over TCP/WSS.
- **Packet Loss Concealment (PLC)**: Small `uint16_t` sequence gaps (`1..3` frames) invoke `opus_decode_float(decoder, nullptr, 0, ...)` to synthesize smooth concealment frames; larger gaps resync cleanly.
- **Fade-in**: Apply a `5 ms` (`240` sample) linear ramp from `0.0` to `1.0` at stream start or after silence/reset to prevent DC clicks from triggering host ASR.

### 4.5 Demand Debounce & Client Modes
- Host applies a **400 ms debounce** when transitioning `active: true -> false` so brief `StartIO -> StopIO -> StartIO` reconfiguration bursts do not oscillate client audio sessions.
- Clients support three modes:
  - `auto` (default): Capture runs while `mic_demand.active == true`, plus a `hold_hint_ms` (default `10000 ms`) grace window after `active: false` to avoid Bluetooth HFP/A2DP thrashing during multi-turn voice dictation.
  - `manual`: User explicitly toggles capture via hotkey or HUD control.
  - `off`: Forwarding disabled locally; ignores `mic_demand`.
- Desktop clients apply **auto-ducking (-15 dB)** to playback audio while actively capturing to prevent speaker-to-mic acoustic feedback, restoring full volume smoothly when capture stops.

---

## 5. Host Virtual Microphone Architecture

### 5.1 Cross-Platform `virtual_mic_sink` Abstraction (`src/mic_relay.h`)
All host relay logic talks to an injectable `mic_relay::virtual_mic_sink` interface:
- `is_driver_ready()` / `supports_auto_trigger()`
- `on_stream_started()` / `on_stream_stopped()` (default capture device switch & restore)
- `push_pcm(const float *samples, std::size_t frame_count)`
- `reset()`
- `set_demand_callback(std::function<void(bool active)> cb)`

Both macOS and Windows provide native `virtual_mic_sink` implementations; Linux/other platforms compile cleanly with a safe no-op/stub sink until a platform backend is plugged in.

### 5.2 macOS Input-Only `AudioServerPlugIn` (`SideLanternMic.driver`)
- Bundle installed to `/Library/Audio/Plug-Ins/HAL/SideLanternMic.driver` (bundled inside `SideLantern.app/Contents/Resources/drivers/SideLanternMic.driver` and signed with Hardened Runtime + timestamp).
- Exposes **1 audio device** (`SideLantern Virtual Mic`, UID `SideLanternVirtualMicDevice_UID`, 48000 Hz, 1-ch Float32, input stream only).
- **`coreaudiod` Seatbelt-safe Custom Property IPC**:
  - Declares custom properties in `kAudioObjectPropertyCustomPropertyInfoList` (`'cust'`) using CoreAudio-marshaled `kAudioServerPlugInCustomPropertyDataTypeCFPropertyList` (`'plst'`):
    - `'slpf'` (settable `CFDataRef`): pushes 48 kHz mono `float32` PCM samples into the plugin's lock-free SPSC ring buffer (~680 ms capacity, 32768 frames).
    - `'slrs'` (settable `CFBooleanRef`/`CFDataRef`): atomically advances the flush watermark without racing the real-time audio thread.
    - `'slst'` (readable `CFDictionaryRef`): reports ring capacity, buffered frames, pushed/read totals, underruns, overruns, active IO client count, and running state.
  - `DoIOOperation` (`kAudioServerPlugInIOOperationReadInput`) is 100% wait-free/lock-free/zero-alloc and outputs silence when the ring buffer is empty.
- **Host Integration (`src/platform/macos/virtual_mic_host.mm`)**:
  - Observes `kAudioDevicePropertyDeviceIsRunningSomewhere` via `AudioObjectAddPropertyListener` to emit `on_demand_changed(bool)`.
  - Persists the original `kAudioHardwarePropertyDefaultInputDevice` UID to disk before switching to `SideLantern Virtual Mic` on stream start, and restores it on stream stop or crash recovery at startup.

### 5.3 Windows Host Virtual Microphone (`SteamStreamingMicrophone.inf`, Steam-Only Strategy)
- **Steam-only support policy (strict)**:
  - SideLantern NEVER bundles Valve driver binaries, VB-Cable guides, third-party virtual audio drivers, or unsigned kernel drivers on Windows.
  - Detection inspects `%CommonProgramFiles(x86)%\Steam\drivers\Windows10\x64\SteamStreamingMicrophone.inf` and Steam registry install paths (`HKCU\Software\Valve\Steam\SteamPath`, `HKLM\SOFTWARE\WOW6432Node\Valve\Steam\InstallPath`, `HKLM\SOFTWARE\Valve\Steam\InstallPath`), mirroring `SteamStreamingSpeakers.inf` handling in `src/platform/windows/audio.cpp`.
  - When Steam is **not** installed, Windows host microphone forwarding is unsupported (`mic_driver_ready="0"`, `mic_auto_trigger="0"`), and the Desktop Host Settings UI displays a concise info prompt explaining that Windows host microphone forwarding currently requires Steam to be installed.
  - When Steam **is** installed and the virtual mic endpoints are not yet registered, SideLantern supports on-demand installation of the local `SteamStreamingMicrophone.inf` via `DiInstallDriverW` (`newdev.dll`, triggered through `/api/virtual-mic` when the host runs elevated under `SideLanternService`, or via an elevated desktop helper fallback).
- **Endpoint matching & readiness (`src/platform/windows/virtual_mic_host.{h,cpp}`)**:
  - Enumerates active WASAPI endpoints (`DEVICE_STATE_ACTIVE`) to locate both:
    - Render endpoint (`eRender`): `Speakers (Steam Streaming Microphone)` (or localized display name whose adapter/device name contains `Steam Streaming Microphone`).
    - Capture endpoint (`eCapture`): `Microphone (Steam Streaming Microphone)` (matching `Steam Streaming Microphone`).
  - Exposes structured status (`steam_installed`, `driver_inf_found`, `endpoints_ready`, `driver_inf_path`) for `/sidelantern/v1/stream-modes` (`mic_driver_ready`, `mic_auto_trigger`) and `GET / POST /api/virtual-mic`.
- **WASAPI render injection**:
  - Dedicated `COINIT_MULTITHREADED` worker thread activates `IAudioClient` in shared mode on the `eRender` endpoint, queries `GetMixFormat()`, and converts incoming 48 kHz mono `float32` PCM into the endpoint's mix format (float32, int16, int24/int32, mono or multi-channel).
  - Starts the render stream only while audio frames are queued, writes brief silence on underrun, and stops the WASAPI render client cleanly when idle so no CPU is wasted between utterances.
- **On-demand auto-trigger (`IAudioSessionManager2`)**:
  - Activates `IAudioSessionManager2` on the `eCapture` endpoint, enumerates existing sessions, registers `IAudioSessionNotification`, and attaches `IAudioSessionEvents` to each session.
  - Tracks active non-self capture sessions: `0 -> >0` triggers `on_demand_changed(true)`, `>0 -> 0` triggers `on_demand_changed(false)` (debounced 400 ms in `mic_relay::service`), with clean COM unregistration and release on teardown.
- **Default input device save / switch / restore**:
  - Uses `IPolicyConfig::SetDefaultEndpoint` across `eConsole`, `eMultimedia`, and `eCommunications` on `eCapture`.
  - Saves the original default capture endpoint ID to `virtual_mic_restore.txt` under `platf::appdata()` before switching to `Microphone (Steam Streaming Microphone)` on stream start, restores it on stream stop and at `platf::init()` crash recovery, and leaves user-selected overrides untouched if the user switched default input manually mid-stream.

### 5.4 Future iOS & Android Alignment
- **iOS Client**: `NSURLSessionWebSocketTask` (pinned mTLS) + `AVAudioEngine`/`VoiceProcessingIO` + `libopus.a`, switching `AVAudioSessionCategoryPlayAndRecord` strictly on demand (respecting `hold_hint_ms`) and keeping `AVAudioSessionCategoryPlayback` otherwise so AirPods retain A2DP stereo quality.
- **Android Client**: `OkHttp` `newWebSocket` + `AudioRecord(VOICE_COMMUNICATION)` + `AcousticEchoCanceler` + JNI `libopus.a`, active only while `Game` is in foreground.
