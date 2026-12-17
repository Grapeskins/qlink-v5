# SideLantern EasyTier Mobile (iOS & Android) Design Spec

- **Date**: 2026-12-17
- **Status**: Shared Native Core Implemented (`desktop/native/easytier-mobile/`), Ready for iOS & Android Client Integration
- **Scope**: Shared pure-userspace Rust mobile library (`desktop/native/easytier-mobile/`), iOS C ABI (`EasytierMobile.xcframework`), Android JNI (`libeasytier_mobile.so`), Mobile `NetworkRouter` & UX contract
- **Related Specs**:
  - `docs/superpowers/specs/2026-12-15-pluggable-networking-architecture.md`
  - `docs/superpowers/specs/2026-12-16-easytier-desktop-m1.md`
  - `docs/superpowers/specs/2026-12-14-custom-host-port.md`

---

## 1. Motivation & Design Goals

SideLantern Mobile (iOS & Android) embeds `tsnet-mobile` (Tailscale) in pure userspace so users can stream remotely without system VPN profiles, OS VPN permission prompts, or kernel TUN interfaces. **EasyTier Mobile** extends the exact same zero-VPN, pure-userspace architecture to EasyTier (`id: "easytier"`) as a shared Rust native library targeting both **iOS** and **Android**:

1. **Zero System VPN / Zero TUN Privileges**:
   - Runs strictly in userspace (`no_tun = true`, `bind_device = false`) using EasyTier's embedded `smoltcp` DataPlane.
   - **No iOS `NEPacketTunnelProvider`** (no App Group extension, no VPN entitlement, no VPN status icon).
   - **No Android `VpnService`** (no VPN consent dialog, coexists with corporate/personal OS VPNs).
2. **BYO Node (自带节点) & Zero False-Green States**:
   - Ships with **zero hardcoded public relays** (¥0 SideLantern server cost, Mainland China compliance).
   - Users supply their own signaling/relay node URLs (`tcp://` or `udp://`, including bracketed IPv6 literals such as `tcp://[240e:...]:11010`), typically via one-tap `sl-et://v1/...` invite token paste from SideLantern Desktop.
   - **Real Signaling Tunnel Gating**: `phase = "running"` and `signalingConnected = true` are emitted **ONLY** when EasyTier has assigned a virtual IPv4 address **AND** at least one non-closed remote peer/signaling connection (`PeerConnInfo { is_closed: false }`) exists. Local DHCP IPv4 allocation alone NEVER triggers `phase = "running"`.
3. **1:1 `tsnet-mobile` Fixed-Port Loopback Contract (No RTSP Rewriting)**:
   - Mobile devices act strictly as **Clients** (never hosting Sunshine locally).
   - `MobileLoopbackProxy` binds the exact 6 fixed GameStream ports on `127.0.0.1` (`basePort-5`, `basePort`, `basePort+21` TCP; `basePort+9`, `basePort+10`, `basePort+11` UDP).
   - Because local loopback UDP ports match the host's remote UDP ports 1:1, **no RTSP `server_port=` rewriting is required on mobile**, keeping the mobile binary lean and eliminating AES-GCM RTSP inspection overhead.
   - `NetworkRouter` coordinates the single shared loopback slot between `TailscaleProvider` and `EasyTierProvider`, tearing down the previous provider's loopback listeners before calling `select_target` on the newly selected provider.
4. **Zero Re-Pairing Across LAN / Tailscale / EasyTier**:
   - Mobile probes each online SideLantern peer (`*-sl-server` / `*-sl-desktop`) on overlay TCP `47980 GET /info`, parsing `{ basePort, version, uniqueId }`.
   - `NetworkRouter` correlates discovered EasyTier peers with already-paired Sunshine hosts via `uniqueId`, allowing seamless multi-path switching (`LAN > MESH_DIRECT > MESH_RELAY > WAN`) without re-entering a pairing PIN.

---

## 2. Shared Architecture

```text
┌───────────────────────────────────────────────────────────────────────────┐
│ Mobile App Process (iOS ObjC/Swift  |  Android Java/Kotlin)               │
│  ┌─────────────────────────────────────────────────────────────────────┐  │
│  │ NetworkRouter (Single Loopback Slot & Multi-Path Route Selector)    │  │
│  │  - Priority: TailscaleProvider (Primary, relayRank=100)             │  │
│  │              EasyTierProvider  (Secondary BYO Node, relayRank=50)   │  │
│  │  - Zero re-pairing via host uniqueId from overlay 47980 /info       │  │
│  └──────────────┬───────────────────────────────────────┬──────────────┘  │
│                 │                                       │                 │
│     tsnet-mobile (Go)                    easytier_mobile (Rust)           │
│  (TsnetMobile.xcframework /         (EasytierMobile.xcframework C ABI /   │
│   tsnet-mobile.aar)                  libeasytier_mobile.so JNI cdylib)    │
│                                             │                             │
│         ┌───────────────────────────────────┴──────────────────────────┐  │
│         │ MobileEngine (2-worker Tokio Runtime + CallbackSlot barrier) │  │
│         │                                                              │  │
│         │  ┌─────────────────────────┐   ┌──────────────────────────┐  │  │
│         │  │ EasyTier CoreInstance   │   │ MobileLoopbackProxy      │  │  │
│         │  │ - no_tun = true         │◄─►│ - Fixed 127.0.0.1 6-port │  │  │
│         │  │ - bind_device = false   │   │   TCP: P-5, P, P+21      │  │  │
│         │  │ - AES-GCM encryption    │   │   UDP: P+9, P+10, P+11   │  │  │
│         │  │ - IPv6 underlay punch   │   │ - 4 MiB UDP buffers      │  │  │
│         │  │ - NO KCP / QUIC / FEC   │   │ - TCP_NODELAY            │  │  │
│         │  │ - NO UPnP (iOS-safe)    │   │ - Never binds P+1        │  │  │
│         │  │ - Signaling tunnel gate │   │ - No RTSP rewriting      │  │  │
│         │  └─────────────────────────┘   └──────────────────────────┘  │  │
│         │                                                              │  │
│         │  ┌────────────────────────────────────────────────────────┐  │  │
│         │  │ Overlay Peer Services                                  │  │  │
│         │  │ - 47980 GET /info -> { basePort, version, uniqueId }   │  │  │
│         │  │ - Non-disruptive probe_host (overlay TCP basePort)     │  │  │
│         │  │ - warmup_peers + 3s fast status burst                  │  │  │
│         │  │ - wait_for_direct (bounded <= 3000ms poll)             │  │  │
│         │  └────────────────────────────────────────────────────────┘  │  │
│         └──────────────────────────────────────────────────────────────┘  │
└───────────────────────────────────────────────────────────────────────────┘
```

---

## 3. Streaming-Safe EasyTier Configuration & Minimal Feature Set

GameStream/Sunshine streams latency-sensitive RTP/UDP video with its own adaptive bitrate and Reed-Solomon FEC. `MobileEngine` enforces the following settings unconditionally:

| Setting | Value | Rationale |
|---|---|---|
| `no_tun` | `true` | Pure userspace `smoltcp` DataPlane; zero iOS `NEPacketTunnelProvider` and zero Android `VpnService`. |
| `bind_device` | `false` | Allows iOS/Android OS sockets to route normally across Wi-Fi / 5G / dual-stack interfaces. |
| `dhcp` | `true` (default `10.126.126.0/24`) | Automatic overlay IPv4 assignment unless explicit static CIDR is provided. |
| `enable_encryption` | `true` | End-to-end encrypted overlay. |
| `encryption_algorithm` | `"aes-gcm"` | Hardware-accelerated ARMv8 Crypto AEAD on iOS (Apple Silicon) and Android (ARM64). |
| `enable_ipv6` | `true` | Dual-stack IPv6 underlay hole punching (critical for CGNAT cellular/broadband networks). |
| `enable_kcp_proxy` / `disable_kcp_input` / `disable_relay_kcp` | `false` / `true` / `true` | Prevents KCP retransmission head-of-line blocking with Sunshine video FEC. |
| `enable_quic_proxy` / `disable_quic_input` / `disable_relay_quic` | `false` / `true` / `true` | Same latency guarantee + smaller mobile binary footprint. |
| `enable_udp_fec` / `enable_udp_fec_kcp` / `enable_udp_fec_quic` | `false` | Avoids double-FEC bandwidth overhead. |
| `data_compress_algo` | `CompressionAlgoPb::None` | Video/audio streams are already entropy-coded. |
| `disable_p2p` / `disable_udp_hole_punching` / `disable_tcp_hole_punching` | `false` | Full UDP + TCP hole punching enabled for direct P2P convergence. |
| `disable_upnp` | `true` | `"upnp"` Cargo feature is omitted on mobile (see below). |
| `multi_thread` / `multi_thread_count` | `true` / `2` | Lightweight 2-worker Tokio runtime tuned for mobile battery & memory. |
| Local loopback UDP buffers | `4 MiB` (`SO_RCVBUF` / `SO_SNDBUF`) | Graceful step-down (`4 MiB -> 2 MiB -> 1 MiB -> 512 KiB`) under iOS/Android kernel caps. |
| `mtuPacketCap` | `1024` | Matches Desktop `EasyTierProvider` overlay framing. |

### Critical iOS Feature Exclusion (`upnp`)

EasyTier's `"upnp"` feature transitively pulls in `natpmp -> netdev v0.31.0`, which fails to compile for `aarch64-apple-ios` / `aarch64-apple-ios-sim` due to missing `libc::RTAX_MAX` in iOS SDK headers. `desktop/native/easytier-mobile/Cargo.toml` pins EasyTier at rev `f7d6fc8787a89407ea69a82c8570928bce96fc5f` with `default-features = false` and **ONLY**:

- `easytier`: `["smoltcp", "aes-gcm", "dhcp-ipv4", "tcp-hole-punch", "endpoint-discovery"]`
- `easytier-core`: `["aes-gcm", "dhcp-ipv4", "tcp-hole-punch", "endpoint-discovery", "proxy-smoltcp-stack"]`
- `easytier-proto`: `["core"]`

### `smoltcp` Single-Waker UDP Safety

`tokio_smoltcp::UdpSocket` retains only a single send waker per socket; concurrent `send_to` calls on a shared `DataPlaneUdpSocket` can drop a waker and stall forwarding. `MobileLoopbackProxy` assigns a dedicated `DataPlaneUdpSocket` per local client endpoint AND serializes `send_to` calls via a per-session `tokio::sync::Mutex<()>`, with cancel-safe `tokio::select!` loops and clean `JoinSet` reaping on both TCP and UDP forwarders.

---

## 4. BYO Node Validation & Signaling Connectivity Gating

1. **Strict BYO Node Config Validation (`start(config_json)`)**:
   - `networkName`: required, trimmed, `1..=64` bytes, no ASCII control characters.
   - `networkSecret`: required, trimmed, `1..=128` bytes, no ASCII control characters.
   - `peers`: required non-empty array of URLs; every entry MUST use `tcp://` or `udp://`, specify a valid host (IPv4, domain, or bracketed IPv6 literal e.g. `tcp://[240e:1234::1]:11010`), and specify a port in `1..=65535`. Unsupported schemes (`quic://`, `ws://`, `wss://`, `http://`, `https://`) are rejected immediately.
   - Stable `instance_id` UUID is persisted in `<state_dir>/instance_id` so the node retains a consistent identity across mobile restarts.

2. **Signaling Tunnel Gating**:
   - `has_active_connection` checks `peer_snapshots` for at least one remote peer (`snap.peer_id != self.peer_id`) having at least one open `PeerConnInfo` (`!conn.is_closed`). Stale OSPF routes alone NEVER satisfy this gate.
   - `phase = "running"` and `signalingConnected = true` are reported **ONLY** when `node.ipv4_addr.is_some() && has_active_connection`.
   - If signaling has not yet connected (even after local DHCP allocates `10.126.126.x`): `phase = "starting"`, `signalingConnected = false`, `connectionMode = "idle"`.
   - If signaling previously reached `running` and later drops all open tunnels: `phase = "reconnecting"`, `signalingConnected = false`, `connectionMode = "idle"`.
   - After 6 seconds without an open signaling tunnel, `error` is populated with a diagnostic message (including EasyTier's `GlobalCtxEvent::ConnectError` detail when available).

---

## 5. Desktop-Compatible Invite Token (`sl-et://v1/...`)

Mobile and Desktop share the exact same invite token URI format for one-tap clipboard onboarding:

```text
sl-et://v1/<base64url-no-padding(UTF-8 JSON)>
```

### Payload Schema

```json
{
  "v": 1,
  "n": "sl-a8f39c12e4b0",
  "s": "k9P2mX7vQ4rL8wN1zT6yB3cF5hJ0dE2g",
  "p": ["tcp://my-node.example.com:11010", "udp://[240e:1234::1]:11010"]
}
```

| Field | Required | Notes |
|---|---|---|
| `v` | Optional on decode (`1` if present) | Schema version (`1`). Desktop M1 tokens may omit `v`; mobile decoders accept omitted `v` or `v === 1` and reject any other value. |
| `n` | Yes | EasyTier `networkName` (`1..=64` printable ASCII chars). |
| `s` | Yes | EasyTier `networkSecret` (`1..=128` printable ASCII chars). |
| `p` | Yes | Non-empty array of `tcp://` or `udp://` signaling node URLs with valid host (including bracketed IPv6) and port `1..=65535`. |

---

## 6. Overlay `47980 /info` Peer Discovery & Zero Re-Pairing

For every online peer whose hostname ends with `-sl-server` or `-sl-desktop` (case-insensitive), `MobileEngine` queries overlay TCP `<peer_ip>:47980` (`GET /info HTTP/1.0`, 1500 ms timeout, 15 s cooldown, bypassed on explicit `refresh_peers`):

```json
{
  "basePort": 47989,
  "version": 1,
  "uniqueId": "HOST-SUNSHINE-UNIQUE-ID"
}
```

- **Backward compatibility**: Older hosts returning `{ "basePort": 47989, "version": 1 }` without `uniqueId` parse cleanly (`hasDiscoveredBasePort: true`, `uniqueId: ""`).
- **Transient-empty preservation**: If a subsequent probe returns the same `basePort` with an empty/omitted `uniqueId` (e.g., while Sunshine is briefly restarting), the previously cached `uniqueId` is preserved. If `basePort` changes, stale `uniqueId` is NOT carried over.
- **Error classification**: Transient network errors/timeouts leave the discovery cache intact; active refusals (`ConnectionRefused` or invalid JSON/`basePort`) evict the stale cache entry.
- **Zero re-pairing**: iOS `SLNetworkRouter` and Android `NetworkRouter` match `peer.uniqueId` against saved `ComputerDetails.uuid`, automatically binding the EasyTier peer IP and `basePort` without asking the user to re-pair.

---

## 7. Normalized JSON State Snapshot Schema

Every state change callback (`sl_et_state_cb` / `onStateChanged`) and state poll (`sl_et_state_json` / `nativeStateJson`) emits this normalized JSON object:

```json
{
  "phase": "stopped|starting|reconnecting|running|error",
  "signalingConnected": true,
  "ip": "10.126.126.4",
  "cidr": "10.126.126.0/24",
  "hostname": "iphone-sl-mobile",
  "connectionMode": "direct|relay|idle",
  "directIpFamily": "ipv4|ipv6|",
  "relay": "",
  "targetIp": "",
  "targetBasePort": 0,
  "error": "",
  "peers": [
    {
      "id": "12345",
      "hostname": "HomePC-sl-server",
      "ip": "10.126.126.2",
      "os": "",
      "online": true,
      "isSideLantern": true,
      "basePort": 47989,
      "hasDiscoveredBasePort": true,
      "uniqueId": "HOST-UID-...",
      "connectionMode": "direct|relay|idle",
      "directIpFamily": "ipv4|ipv6|",
      "relay": "",
      "rttMs": 8
    }
  ]
}
```

- `peers` is ALWAYS a JSON array (`[]` when empty, never `null`).
- Peers are sorted: SideLantern hosts (`isSideLantern == true`) first, then `online`, then case-insensitive `hostname`, then `id`.
- Public relay servers (`feature_flag.is_public_server == true`) are excluded from `peers` while their hostnames are used to label relayed peers' `relay` field.

---

## 8. Native FFI Contracts

### 8.1 iOS C ABI (`desktop/native/easytier-mobile/include/easytier_mobile.h`)

All functions catch Rust panics (`std::panic::catch_unwind`) and validate NULL pointers cleanly.

```c
typedef void (*sl_et_state_cb)(void *user_data, const char *state_json);

void   *sl_et_create(const char *state_dir, sl_et_state_cb cb, void *user_data);
char   *sl_et_start(void *handle, const char *config_json);         // NULL = ok, heap error string = err
void    sl_et_stop(void *handle);
void    sl_et_destroy(void *handle);                                // stops runtime; guarantees cb NEVER fires post-return
char   *sl_et_state_json(void *handle);                             // caller frees with sl_et_string_free
void    sl_et_refresh_peers(void *handle);
void    sl_et_warmup_peers(void *handle, const char *ips_json);     // JSON string array of IPv4 addresses
char   *sl_et_wait_for_direct(void *handle, const char *target_ip, int32_t timeout_ms);
int32_t sl_et_probe_host(void *handle, const char *target_ip, int32_t base_port, int32_t timeout_ms);
char   *sl_et_select_target(void *handle, const char *target_ip, int32_t base_port); // NULL = ok
void    sl_et_clear_target(void *handle);
int32_t sl_et_is_proxying_loopback(void *handle);                   // 1 = active, 0 = inactive
void    sl_et_string_free(char *ptr);
```

**Required iOS link flags** when embedding `EasytierMobile.xcframework`:
`-framework Security -framework Foundation -framework SystemConfiguration -lresolv`.

### 8.2 Android JNI Contract (`com.limelight.easytier.EasyTierNative`)

Native library name: `libeasytier_mobile.so` (`System.loadLibrary("easytier_mobile")`).

```java
package com.limelight.easytier;

public final class EasyTierNative {
    public interface StateListener {
        void onStateChanged(String stateJson);
    }

    static {
        System.loadLibrary("easytier_mobile");
    }

    public static native long    nativeCreate(String stateDir, StateListener listener);
    public static native String  nativeStart(long handle, String configJson); // null on success, error message on failure
    public static native void    nativeStop(long handle);
    public static native void    nativeDestroy(long handle);                  // stops runtime, clears callback, drops GlobalRef
    public static native String  nativeStateJson(long handle);
    public static native void    nativeRefreshPeers(long handle);
    public static native void    nativeWarmupPeers(long handle, String ipsJson);
    public static native String  nativeWaitForDirect(long handle, String targetIp, int timeoutMs);
    public static native boolean nativeProbeHost(long handle, String targetIp, int basePort, int timeoutMs);
    public static native String  nativeSelectTarget(long handle, String targetIp, int basePort); // null on success
    public static native void    nativeClearTarget(long handle);
    public static native boolean nativeIsProxyingLoopback(long handle);
}
```

**Teardown safety**: Both `sl_et_destroy` and `nativeDestroy` atomically take the callback closure out of a mutex-protected `CallbackSlot` BEFORE stopping the Tokio runtime and dropping the callback (which drops the JNI `GlobalRef` on the caller's attached JVM thread). This acts as a strict synchronization barrier guaranteeing zero post-destroy callbacks and zero leaked JNI global references.

---

## 9. Mobile UX & Provider Hierarchy

1. **Provider Priority**:
   - **Tailscale (`id: "tailscale"`)** remains the **Primary** remote access provider at the top of Remote Access settings (`relayPreferenceRank: 100`, OAuth sign-in, managed global DERP fallback).
   - **EasyTier (`id: "easytier"`)** is the **Secondary (BYO Node / 自带节点)** remote access provider (`relayPreferenceRank: 50`, `mtuPacketCap: 1024`), positioned below Tailscale.
   - `NetworkRouter` route resolution continues to follow `LAN > MESH_DIRECT (lowest RTT) > MESH_RELAY (highest relayPreferenceRank) > WAN`, so an EasyTier `direct` P2P path automatically beats a Tailscale `relay` path while Tailscale DERP beats EasyTier relay when both are relayed.
2. **One-Tap Onboarding**:
   - Primary setup flow: **"Paste Invite Token (`sl-et://v1/...`)"** button (or QR scan) that decodes `{ v, n, s, p }`, saves credentials + node URLs securely (Keychain on iOS / EncryptedSharedPreferences or private prefs on Android), and starts EasyTier immediately.
   - Manual/advanced editing allows viewing/updating node URLs (`tcp://` / `udp://`, IPv4/domain/IPv6) and toggling EasyTier on/off without losing saved config.
3. **Zero False-Green UI States**:
   - Green "Connected" badge is displayed ONLY when `phase == "running" && signalingConnected == true`.
   - `starting` displays an amber/spinner "Connecting to node..." state; `reconnecting` displays "Reconnecting to node..." with the `error` diagnostic banner whenever a node is unreachable.

---

## 10. Build & Packaging (`desktop/native/easytier-mobile/build.sh`)

```bash
cd desktop/native/easytier-mobile
./build.sh ios      # Builds aarch64-apple-ios + aarch64-apple-ios-sim (iOS 15.0+) -> EasytierMobile.xcframework
./build.sh android  # Builds arm64-v8a + armeabi-v7a + x86_64 (API 24+, 16 KB ELF aligned) -> stripped libeasytier_mobile.so
./build.sh all      # Builds and installs both platforms
```

- **iOS output**: `build/EasytierMobile.xcframework` (installed to `clients/ios/Frameworks/EasytierMobile.xcframework`), compiled with `cargo rustc --release --lib --crate-type staticlib` so full Rust LTO emits native Mach-O object code compatible with Apple's Xcode linker (zero Rust/Apple LLVM bitcode mismatch).
- **Android output**: `build/android-jniLibs/{arm64-v8a,armeabi-v7a,x86_64}/libeasytier_mobile.so` (stripped via NDK `llvm-strip --strip-unneeded`, installed to `clients/android/app/src/main/jniLibs/<abi>/libeasytier_mobile.so`), with `-Wl,-z,max-page-size=16384` on 64-bit ABIs for Android 15+ 16 KB page-size compliance.
- Generated mobile binaries (`clients/ios/Frameworks/EasytierMobile.xcframework`, `clients/android/app/src/main/jniLibs/*/libeasytier_mobile.so`, `desktop/native/easytier-mobile/build/`, and `desktop/native/easytier-mobile/target/`) are `.gitignore`d to keep the repository clean, matching `TsnetMobile.xcframework` and `tsnet-mobile.aar`.
