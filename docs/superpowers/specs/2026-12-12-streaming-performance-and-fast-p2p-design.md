# SideLantern Streaming Performance & Fast-P2P Experience Design Spec

- **Date**: 2026-12-12
- **Scope**: Host Engine (`src/`), Embedded Tailscale (`desktop/native/tsnet/`, `desktop/native/tsnet-mobile/`), Desktop App & Player (`desktop/`, `player/`), Android (`clients/android/`), iOS (`clients/ios/`)
- **Backward Compatibility**: Original Moonlight clients MUST continue to pair and stream cleanly with SideLantern Host. Every new config key, NDJSON command, and gomobile binding method MUST degrade gracefully when absent.

---

## 1. Host Engine Performance & Quality Optimizations (`src/`, `tests/`)

### 1.1 Host Encoding Quality Preset (`encoding_quality_preset`)
- **Config key**: `encoding_quality_preset` in `sunshine.conf` (`src/config.h`, `src/config.cpp`, `src/confighttp.cpp`).
- **Valid values**: `"auto"` (default), `"low_latency"`, `"balanced"`, `"high_quality"`. Unknown values log a warning and fall back to `"auto"`.
- **Explicit override precedence**:
  - Track whether the user explicitly specified `nvenc_preset`, `nvenc_spatial_aq`, `nvenc_twopass`, `nvenc_vbv_increase` in `sunshine.conf` (e.g. `bool quality_preset_explicit = false`, `two_pass_explicit = false`, `adaptive_quantization_explicit = false`, `vbv_percentage_increase_explicit = false`).
  - Any explicitly configured field ALWAYS overrides the preset value; non-explicit fields inherit from the resolved preset.
- **Preset Matrix (NVENC)**:
  - `low_latency`: `preset = 1` (P1), `two_pass = quarter_resolution`, `adaptive_quantization = false`, `vbv_percentage_increase = 0`.
  - `balanced`: `preset = 3` (P3), `two_pass = quarter_resolution`, `adaptive_quantization = true`, `vbv_percentage_increase = 20`.
  - `high_quality`: `preset = 5` (P5), `two_pass = full_resolution`, `adaptive_quantization = true`, `vbv_percentage_increase = 30`.
  - `auto` (hardware-capability + bitrate-aware tiering):
    - Inputs to pure helper `nvenc::resolve_effective_nvenc_config(const nvenc_config &cfg, const nvenc_hardware_caps_t &caps, int effective_bitrate_kbps)`:
      - `caps.encoder_engines` (`NV_ENC_CAPS_NUM_ENCODER_ENGINES`, default 1 on SDK < 1300)
      - `caps.supports_av1` (true when GPU supports AV1 encode)
      - `caps.supports_multi_ref` (`NV_ENC_CAPS_SUPPORT_MULTIPLE_REF_FRAMES`)
      - `is_low_bitrate = (effective_bitrate_kbps > 0 && effective_bitrate_kbps <= 35000)`
    - Tier rules:
      1. **High-tier dual-NVENC modern GPU** (`encoder_engines >= 2 && supports_av1`, e.g. RTX 4070 Ti+/50xx):
         - `is_low_bitrate`: `P5 + full_res + Spatial AQ + VBV+30`
         - high bitrate (`> 35 Mbps`, LAN): `P3 + quarter_res + Spatial AQ + VBV+15`
      2. **Mid-tier modern single-NVENC GPU** (`supports_av1 || supports_multi_ref`):
         - `is_low_bitrate`: `P3 + quarter_res + Spatial AQ + VBV+20`
         - high bitrate: `P2 + quarter_res + Spatial AQ=false + VBV+0`
      3. **Legacy / unknown / non-NVENC**:
         - `P1 + quarter_res + Spatial AQ=false + VBV+0` (zero regression for older GPUs or macOS VideoToolbox).
- **Non-NVENC platforms**: Config key parses and persists cleanly; encoders without NVENC tuning ignore NVENC-specific preset overrides without error.

### 1.2 Bitrate-Aware Intra-Frame UDP Packet Pacing (`src/stream.cpp`)
- Replace the hardcoded `80% of 1 Gbps` (`800 Mbps`) pacing rate (`src/stream.cpp:1744`) with a pure, unit-tested helper `compute_video_pacing_plan(...)`:
  - Inputs: `effective_bitrate_kbps`, `fec_percentage`, `framerate`, `blocksize`, `frame_shards_count`.
  - Base wire rate (bps): `wire_bps = effective_bitrate_kbps * 1000 * (100 + fec_percentage) / 100`.
  - Target burst-headroom rate: `target_bps = clamp(wire_bps * 1.45, min_bps, 800_000_000)`.
  - Anti-backlog floor for large frames (e.g. IDR): compute `frame_deadline_bps = (frame_shards_count * blocksize * 8) / (0.65 / framerate)` so even a huge keyframe finishes within 65% of one frame interval and NEVER stalls the next frame.
  - Final pacing rate: `pacing_bps = clamp(max(target_bps, frame_deadline_bps), 2_000_000, 800_000_000)`.
  - Compute `packets_per_ms` and tighten `send_batch_size` to `clamp(packets_per_ms, 2, min(64, 64*1024 / blocksize))` so low-bitrate streams actually emit small smooth micro-batches instead of firing 64 packets at once.
  - Note: High-bitrate LAN streams (`>= 80 Mbps`) automatically pace at `>= 140–250+ Mbps`, adding negligible (<0.2 ms) latency while 10–35 Mbps WAN/5G streams cut residential ONT/router micro-bursts by >10x.

### 1.3 Adaptive FEC & Lightweight Congestion Control (ABR) (`src/stream_congestion.h/.cpp`, `src/stream.cpp`, `src/video.cpp`)
- **Config key**: `adaptive_streaming` (bool, default `true` in `src/config.h`/`src/config.cpp`, exposed via `confighttp`).
- **Pure, unit-tested controller class** `stream::congestion_controller_t`:
  - **Scope**: Active when `config::stream.adaptive_streaming` is true. Never raises bitrate above the user/client's `target_bitrate_kbps` (or `config::video.max_bitrate`).
  - **Inputs** (100% standard Moonlight protocol — works with all SideLantern and original Moonlight clients):
    - `on_loss_stats(loss_count, interval_ms, now)` from `IDX_LOSS_STATS`
    - `on_idr_request(now)` from `IDX_REQUEST_IDR_FRAME`
    - `on_rfi_request(now)` from `IDX_INVALIDATE_REF_FRAMES`
    - `on_rtt_sample(rtt_ms, now)` from ENet peer `roundTripTime`
    - `on_user_target_bitrate_changed(new_target_kbps, now)` when `/sidelantern/v1/manual-video` updates bitrate (immediately resets target ceiling and backoff state so ABR never fights manual user changes).
  - **Adaptive FEC** (`effective_fec_percentage(base_fec)`):
    - If `base_fec == 0`: always return `0` (respect user disabling FEC).
    - Steady clean link (zero loss & zero IDR/RFI for `>= 5s`): ramp down gently to `max(8, base_fec / 2)` (e.g. `20% -> 10%`), saving ~8–10% wire bandwidth for video quality.
    - On any `loss_count > 0` or IDR/RFI event: immediately jump back to `base_fec`.
    - On sustained loss (`loss_count >= 5` in consecutive windows): raise up to `min(35, base_fec + 10)` until clean for 5s.
  - **Lightweight ABR** (`recommended_bitrate_kbps()`):
    - Only applied to encoder when encoder supports zero-disruption in-place bitrate reconfigure (`reconfigure_bitrate`, i.e. Windows NVENC) AND no manual video change is pending.
    - Floor: `min_bitrate = max(3000, min(target_kbps, target_kbps * 40 / 100))`.
    - Backoff trigger (cooldown `>= 1500ms`):
      - `loss_count >= 3` in a loss report, OR 2 consecutive loss reports with `loss_count > 0`, OR sustained RTT inflation (`rtt_ms > min_rtt_ms + max(25, min_rtt_ms * 0.6)` for `>= 2` samples over `>= 1s`).
      - Step down: `current = max(floor, current * 85 / 100)`.
    - Recovery trigger (cooldown `>= 2000ms`):
      - Zero loss & zero IDR/RFI for `>= 6s` AND RTT normal (`<= min_rtt_ms + max(15, min_rtt_ms * 0.3)`).
      - Step up: `current = min(target_kbps, current + max(500, target_kbps * 5 / 100))`.

### 1.4 External Tailscale (`100.64.0.0/10`) Video Encryption Overhead Avoidance (`src/network.cpp`)
- Embedded `tsnet` arrives from `127.0.0.1` (`net::PC`) and already uses `lan_encryption_mode` (`ENCRYPTION_MODE_NEVER`).
- For external Tailscale clients arriving from RFC 6598 CGNAT (`100.64.0.0/10`, i.e., `100.64.0.0`–`100.127.255.255`) or Tailscale ULA IPv6 (`fd7a:115c:a1e0::/48`):
  - If `wan_encryption_mode == ENCRYPTION_MODE_OPPORTUNISTIC`, avoid redundant double AES-GCM video encryption on WireGuard-encrypted Tailscale addresses (treat like `lan_encryption_mode`), while **strictly honoring `ENCRYPTION_MODE_MANDATORY`** if the host admin mandates app-layer encryption, and keeping normal public WAN addresses encrypted as before.

---

## 2. Embedded Tailscale (`tsnet` & `tsnet-mobile`) Fast-P2P & 4 MiB Buffer (`desktop/native/tsnet/`, `desktop/native/tsnet-mobile/`)

### 2.1 `tsnet-mobile` 4 MiB gVisor UDP Buffer Parity (`desktop/native/tsnet-mobile/udp_buf.go`, `forward.go`)
- Port `desktop/native/tsnet/udp_buf.go` (`tuneUDPConnBuffers` for `*gonet.UDPConn` -> `tcpip.Endpoint` `ReceiveBufferSizeOption` / `SendBufferSizeOption` = 4 MiB) to `desktop/native/tsnet-mobile/udp_buf.go`.
- Invoke `tuneUDPConnBuffers(remoteConn, udpSocketBufferSize)` inside `LoopbackUDPForwarder.getOrCreateSession` immediately after `f.dialer.Dial(dialCtx, "udp4", f.targetAddr)`.
- Add unit tests verifying real `*gonet.UDPConn` (or wrapped endpoint) buffer tuning raises from 212 KiB default to 4 MiB (within endpoint limits).

### 2.2 `tsnet-mobile` Smart Resume (No Unnecessary `Rebind()`) + Snapshot Order Fix + Fast Refresh
- **Fix `runResume` (`desktop/native/tsnet-mobile/client.go`)**:
  1. **Probe before `Rebind`**: Before calling `backend.KickNetwork()` (`Rebind + ReSTUN`), check if the existing runtime is healthy (`backend.Status` returns `Running` & `Self.Online`) and if `savedTargetIP` (or an active peer) answers a quick probe (`tailcfg.PingTSMP` / `probeTargetTCP`, short timeout `800ms`).
     - If the existing path is still alive and healthy, **skip `Rebind + ReSTUN`** (only rebuild loopback proxy if needed) — preserving the existing NAT pinhole for **0-second direct P2P** on short background/foreground switches!
     - If the quick probe fails or backend is unhealthy, call `backend.KickNetwork()`, rebuild loopback proxy, and immediately kick off `tailcfg.PingTSMP` warmup.
  2. **Fix stale-snapshot ordering**: ALWAYS re-fetch `backend.Status()` **after** probing/warmup before calling `applyStatus` so UI does not receive a pre-probe `relay` snapshot.
  3. **Fast-refresh burst window (eliminates 10s UI lag)**:
     - Add a burst refresh helper (`triggerFastStatusBurst(duration = 3s, interval = 400ms)`): started on `Resume()`, `WarmupPeer(s)`, and `SetTarget()`.
     - Polls `RefreshPeers()` every `400ms` for up to `3s`; stops early as soon as all warmed/target peers report `connectionMode == "direct"` (or client stops). Falls back cleanly to the normal `10s` `pollLoop` afterwards.

### 2.3 New `tsnet-mobile` Exported API (gomobile-safe signatures)
- `func (c *Client) WarmupPeers(ipsCSV string)`
  - Accepts comma-separated Tailscale IPs (whitespace trimmed, invalid/empty entries ignored).
  - Non-blocking: spawns bounded async goroutines (deduplicated/throttled per IP within `2s`) calling `lc.Ping(ctx, ip, tailcfg.PingTSMP)` with `3s` timeout (TSMP triggers real WireGuard/disco NAT traversal instead of `PingDisco`-only), and triggers `triggerFastStatusBurst()`.
- `func (c *Client) WaitForDirect(targetIP string, timeoutMs int) string`
  - Synchronous bounded helper (intended for background launch thread, never main UI thread).
  - Clamps `timeoutMs` to `[0, 3000]` (typical caller passes `1500`).
  - Checks current peer mode; if already `"direct"`, returns `"direct"` immediately.
  - Otherwise kicks off `tailcfg.PingTSMP` for `targetIP` and checks every `150ms` until either `connectionMode == "direct"` (refreshes state and returns `"direct"`) or `timeoutMs` expires (refreshes state and returns current mode `"relay"` / `"direct"` / `"idle"`).

### 2.4 Desktop `tsnet` (`desktop/native/tsnet/`) Protocol Extensions
- Inbound NDJSON command `warmup`:
  ```json
  {"cmd":"warmup","targetIps":["100.64.0.10","100.64.0.11"]}
  ```
  - Deduplicated/throttled per IP (`2s`), fires async `lc.Ping(ctx, ip, tailcfg.PingTSMP)` (`3s` timeout) and starts a `3s` / `400ms` fast status refresh burst (stopping early once warmed peers are `"direct"`), emitting standard `state` events immediately on change.
- Inbound NDJSON command `wait_direct`:
  ```json
  {"cmd":"wait_direct","requestId":"req-1","targetIp":"100.64.0.10","timeoutMs":1500}
  ```
  - Responds with:
  ```json
  {"type":"wait_direct_result","requestId":"req-1","targetIp":"100.64.0.10","connectionMode":"direct","relay":"","directIpFamily":"ipv4"}
  ```
  - Backward compatible: old helpers ignore unknown commands safely.

---

## 3. Desktop App & Native Player (`desktop/`, `player/`)

### 3.1 Host Settings UI & API (`desktop/lib/sunshine-api.cjs`, `desktop/renderer/`)
- Read/write `encoding_quality_preset` (`auto` | `low_latency` | `balanced` | `high_quality`) and `adaptive_streaming` (`enabled` | `disabled`) via `sunshine-api.cjs`.
- Add a clean **Encoding Quality Preset** selector in Host Settings (`index.html`, `app.js`, `i18n.js`, both zh-CN and en-US):
  - `auto`: 自动（推荐） / Auto (Recommended) — 按显卡性能与网络场景自动匹配最优画质与延迟
  - `low_latency`: 极速低延迟 / Low Latency — 最低编码开销，适合旧显卡或竞技游戏
  - `balanced`: 均衡 / Balanced — 兼顾低延迟与中低码率清晰度
  - `high_quality`: 高画质压缩 / High Quality — 适合中高端显卡，低码率公网下显著提升清晰度
- Add an **Adaptive Streaming (Congestion & FEC)** toggle (`adaptive_streaming`, default ON).

### 3.2 Desktop Client P2P Warmup & Pre-Launch Relay Protection (`desktop/lib/tailscale.cjs`, `desktop/main.cjs`, `desktop/lib/player-controller.cjs`, `desktop/renderer/`)
- Add `warmupPeers(ips)` and `waitForDirect(ip, timeoutMs = 1500)` to `desktop/lib/tailscale.cjs` (graceful fallback if helper does not reply within `timeoutMs + 250ms`).
- Trigger `warmupPeers` for known Tailscale hosts when:
  - Tailscale enters `running` state
  - User switches to the Remote Devices view or refreshes devices
  - System resumes from sleep (`powerMonitor.on('resume')`)
- Pre-launch protection (in `player-controller.cjs` / stream launch path):
  - When launching a Tailscale-routed host whose peer is not yet `"direct"`, call `waitForDirect(ip, 1500)` before starting `sidelantern-player`.
  - If still `"relay"` after `1500ms`: cap the **session launch bitrate** to `min(configuredRemoteBitrate, 6000)` kbps (WITHOUT modifying persisted user settings!) and emit a clear non-blocking notice to renderer ("当前网络走中继，已自动降低本次码率以保障流畅" / English equivalent).
  - Do NOT implement mid-stream bitrate hot-switch on desktop (per product decision).

### 3.3 Native Player (`player/src/stream_config.cpp`)
- Ensure `player/src/stream_config.cpp` sets `STREAM_CFG_REMOTE` and `packetSize = 1024` whenever the launch options indicate a Tailscale / remote route (e.g. `--route tailscale` or loopback proxy target `127.0.0.1` for a remote host), instead of relying on `STREAM_CFG_AUTO` which misclassifies `127.0.0.1` as LAN and sends 1392B packets through WireGuard's 1280B MTU! Add unit test in `player/tests/`.

---

## 4. Mobile Clients — Android (`clients/android/`) & iOS (`clients/ios/`)

### 4.1 `tsnet-mobile` Bridge Binding (Graceful Compatibility)
- **Android (`TailscaleManager.java`)**: Invoke `warmupPeers(String)` and `waitForDirect(String, long)` on `Client` via cached reflection (same pattern as `setAndroidInterfaces`), falling back gracefully if an older `.aar` lacks the method.
- **iOS (`TailscaleManager.m`)**: Declare category methods `- (void)warmupPeers:(NSString *)ipsCSV;` and `- (NSString *)waitForDirect:(NSString *)targetIP timeoutMs:(long)timeoutMs;` on `SLTsnetTsnetmobileClient` and guard calls with `respondsToSelector:`.

### 4.2 Foreground & Device-List Pre-Warming
- Automatically call `warmupPeers` with all paired Tailscale host IPs on:
  - App foreground resume (`onResume` / `willEnterForeground`) once Tailscale is running/recovered
  - Tailscale transition into `running` state
  - Entering host detail / app list view

### 4.3 Non-Technical User UX: 2-Second Direct-Optimization Transition & Plain Copy
- Track a per-resume / per-warmup timestamp (`directGraceUntilMs = now + 2000ms`).
- While a Tailscale-routed online host is in `relay` mode AND `now < directGraceUntilMs`:
  - Show a calm transitional badge: **「正在优化直连…」 / "Optimizing direct link..."** (instead of flashing scary `DERP` relay).
  - Schedule a UI refresh right at `directGraceUntilMs` so if it truly stays relay past 2s, it cleanly transitions to the plain relay label.
- Plain user-facing status labels on the device card:
  - LAN: `在线 · 局域网` / `Online · LAN`
  - Direct P2P: `在线 · 远程直连` / `Online · Direct`
  - Confirmed Relay (>2s): `在线 · 远程中继（画质受限）` / `Online · Relay (Limited)`
  - Keep technical details (`DERP (hkg)`, IPv4/IPv6 family) in host detail / diagnostics view.

### 4.4 Pre-Launch Direct Wait + Relay Bitrate Protection + Automatic Upgrade Recovery
- **Pre-launch** (on background connection thread before `LiStartConnection`):
  - If the normalized `NetworkRouter` / `SLNetworkRouter` route/target resolves to an enabled, `RUNNING` overlay provider and the provider connection mode for the resolved target IP is not `"direct"`, call `waitForDirect(targetIP, 1500)` through the router/provider abstraction (bounded/clamped `[0, 3000]` ms). Recovering/disabled providers and LAN routes skip the wait; the same flow applies to any future provider without streaming-layer changes.
  - If still `"relay"` after `1500ms`:
    - Launch with session bitrate capped to `RELAY_SAFE_BITRATE_KBPS = 6000` (`min(userRemoteBitrateKbps, 6000)`), WITHOUT overwriting the user's persisted remote bitrate preference.
    - Show a non-blocking subtle toast/banner: `当前网络走中继，已自动降低码率保障流畅` / `Using relay — bitrate reduced for smoothness`.
    - Mark session state `relayBitrateCapped = true`, `savedTargetRemoteBitrateKbps = userRemoteBitrateKbps`, `userManuallyAdjustedBitrate = false`.
- **Mid-stream automatic upgrade recovery**:
  - While streaming with `relayBitrateCapped == true` and `!userManuallyAdjustedBitrate`:
    - Listen for generic router/provider route updates (`SLNetworkRouterDidUpdateStateNotification` on iOS, `NetworkRouter.Listener` on Android) upgrading the provider connection mode from `relay` -> `direct`; provider state publication emits a notification even if the host has no synced route entry, so persisted-binding/route-less launches still auto-restore.
    - Once upgraded to `direct` (debounced e.g. `1s` stable direct), automatically send `/sidelantern/v1/manual-video` to restore `savedTargetRemoteBitrateKbps`!
    - On success, clear `relayBitrateCapped` and show subtle toast: `已切换为直连，已恢复清晰画质` / `Direct P2P active — full quality restored`.
    - If the user manually moves the in-stream bitrate slider at any time, set `userManuallyAdjustedBitrate = true` and NEVER override their manual choice.
- **Route-synced remote classification**: `TailscaleManager` (and any future provider) syncs normalized host routes (`LAN`, `MESH_DIRECT`, `MESH_RELAY`, `WAN`, `NONE`) and active loopback target metadata into the router; mobile streaming launch uses router route/binding/provider metadata (plus legacy address heuristics as fallback) to choose remote bitrate and 1024B packet size, including non-Tailscale overlay IPs such as EasyTier `10.x`.
- **RFI Audit**: Verify Android (`NvConnection` / `MoonBridge`) and iOS (`Connection.m`) advertise `CAPABILITY_REFERENCE_FRAME_INVALIDATION_HEVC` and `CAPABILITY_REFERENCE_FRAME_INVALIDATION_AV1` appropriately when supported by decoder.
