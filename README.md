# SideLantern

English | [简体中文](README.zh-CN.md)

A unified, low-latency remote desktop, game streaming, and wireless secondary display suite for **Windows**, **macOS**, **iOS / iPadOS**, and **Android**.

- **Desktop (Windows & macOS)**: Single dual-role app acting as both **Host** (built on [Sunshine](https://github.com/LizardByte/Sunshine)) and **Client** (built-in zero-Qt **SDL3** native player with 10-bit HDR10, AV1/HEVC/H.264 hardware decoding, and live performance HUD).
- **Mobile (iOS / iPadOS & Android)**: Dedicated clients under `clients/ios` and `clients/android` with embedded userspace Tailscale (`tsnet-mobile`), multi-display mode switching, live video controls, and bidirectional file transfer.
- **Open Compatibility**: Fully compatible with standard [Moonlight](https://moonlight-stream.org) clients.

---

## Monorepo Structure

| Path | Component | Description |
| --- | --- | --- |
| `src/`, `CMakeLists.txt` | **Host Engine** | Native Windows (x64, MttVDD virtual display) & macOS (ScreenCaptureKit, VideoToolbox, virtual display) streaming host engine. |
| `desktop/` | **Desktop App** | Electron control plane managing dual-role Host + Client workflows, LAN mDNS discovery, pairing, displays, permissions, and diagnostic logs. |
| `player/` | **Desktop Native Player** | Lightweight C++ **SDL3** client (`sidelantern-player`) with VideoToolbox / D3D11VA hardware decode, native 10-bit `P010` HDR10, custom resolution, and 6-line live HUD (`Ctrl+Alt+Shift+S`). |
| `desktop/native/tsnet/` | **Desktop Embedded Tailscale** | Bidirectional userspace Go `tsnet` helper (`UDP 41642–41649`, 4 MiB netstack UDP buffers, inbound 6-port forwarding + outbound loopback proxy). |
| `desktop/native/tsnet-mobile/` | **Mobile Embedded Tailscale** | Shared Go `gomobile` library built into `TsnetMobile.xcframework` (iOS) and `tsnet-mobile.aar` (Android). |
| `clients/ios/` | **iOS / iPadOS Client** | Moonlight-based iOS/iPadOS client (`Moonlight.xcodeproj`), auto-fetching `TsnetMobile.xcframework` on first build. |
| `clients/android/` | **Android Client** | Moonlight-based Android client (Gradle), auto-fetching `tsnet-mobile.aar` at build time. |
| `docs/superpowers/specs/` | **Architecture & Specs** | Cross-platform protocol, state-machine, and feature specifications. |

---

## Core Features

- **Dual-Role Desktop App (Windows & macOS)**: Host and stream from the same application without installing a separate client.
- **Native SDL3 Player & HDR10**: Hardware-accelerated H.264, HEVC, and AV1 decoding (VideoToolbox on Apple Silicon/macOS, D3D11VA on Windows), native 10-bit `P010` HDR10 output, custom even resolutions, separate **LAN vs. Remote (Tailscale)** bitrates, and a live 6-line performance HUD (FPS, queue depth, codec/HW status, bitrate, RTT ± jitter, frame loss %, RTP/FEC packet rates, and Host/Decode/Render latencies).
- **Wireless Extended Display & Live Controls**: Primary desktop, physical secondary display, and virtual extended display modes with live resolution, frame rate, and bitrate switching.
- **Optional Embedded Tailscale**: Built-in userspace Tailscale on desktop and mobile—no system Tailscale daemon required; LAN and external Tailscale continue to work seamlessly.
- **Direct Lock-Screen Streaming**: Wakes sleeping displays on launch and streams the Windows or macOS lock screen directly so you can unlock with the client keyboard.
- **Bidirectional File Transfer**: Browse host drives and transfer files over certificate-pinned HTTPS using existing device pairing.
- **Unified Diagnostics & Localization**: Redacted rotating logs (`desktop`, `player`, `tsnet`, `sunshine`) viewable and exportable in-app, with English and Simplified Chinese UI and light/dark themes.

---

## Public-Network Tailscale P2P (Direct) Requirements & Limitations

Embedded Tailscale allows remote streaming across the public Internet without exposing Sunshine's management or streaming ports directly. Achieving a **low-latency P2P (`DIRECT`)** connection—rather than falling back to a Tailscale **DERP relay**—depends on the following network conditions and bandwidth limits:

### 1. NAT Traversal & Direct (`DIRECT`) Conditions
- **At least one side must not be behind a strict Symmetric NAT** and must allow outbound UDP. If **both** sides are behind strict Symmetric NAT or UDP-blocking corporate firewalls (for example, a restricted office Wi-Fi plus cellular CGNAT), Tailscale will fall back to a **DERP relay**, increasing latency and severely limiting throughput (typically only usable at **5–15 Mbps**).
- **Recommended Host Router Setup**:
  - Enable **UPnP / NAT-PMP** on the host's home router, **or** configure a manual UDP port forward to the host machine for **`UDP 41642–41649`**.
  - SideLantern's desktop `side-lantern-tsnet` avoids official Tailscale's port `41641` and binds the first available port in **`UDP 41642–41649`** (usually `41642`). Forwarding this small range on the host router dramatically improves P2P `DIRECT` success rates from cellular (4G/5G) and restrictive office networks.
  - Prefer **Full Cone NAT (NAT1)** on the home router if configurable.
- **Firewall Rules**:
  - The Windows installer automatically creates an inbound allow rule (`SideLantern-Tsnet-In-UDP`) for `side-lantern-tsnet.exe` on **`UDP 41642–41649`**. If you use third-party antivirus/firewalls or an enterprise firewall, allow `UDP 41642–41649` accordingly.
  - For local LAN host discovery, the Windows installer creates `SideLantern-Desktop-In-UDP-5353` for `SideLantern.exe` (`UDP 5353`) on Domain/Private profiles from the local subnet only, plus an explicit Public-profile block rule so Windows does not show a first-launch firewall alert while keeping LAN discovery disabled on untrusted Public networks.
- **Account, Warmup & Link Status Badges**:
  - Both host and client must be signed into the same Tailnet (or permitted via Tailscale ACLs). New connections may briefly start over DERP and upgrade to `DIRECT` within a few seconds once hole punching completes.
  - The desktop UI displays live link status badges—**`Direct (IPv6)`**, **`Direct (IPv4)`**, or **`DERP Relay`**—so you can tell immediately whether the stream punched through over IPv6, IPv4, or fell back to a DERP relay.

### 2. Public IPv6 P2P Direct (Without Public IPv4)
- **Public IPv4 is not required for P2P `DIRECT`**. Modern home broadband and 4G/5G cellular networks commonly assign native **public IPv6 unicast** addresses to each device without symmetric NAT.
- Even when **IPv4 is behind carrier-grade NAT (CGNAT)** on both ends, enabling IPv6 on the home router/ISP (and keeping the router's IPv6 firewall permissive for outbound/stateful UDP hole punching or `UDP 41642–41649`) frequently achieves **`Direct (IPv6)`** P2P directly between host and client.
- Corporate or campus networks that provide IPv6 or NAT66 egress can typically also establish **`Direct (IPv6)`** P2P directly to a phone's native 4G/5G public IPv6 endpoint without touching IPv4 NAT, provided outbound UDP is permitted (note that symmetric NAT66 combined with a strict inbound-blocking cellular IPv6 firewall may still fall back to DERP).
- **How to verify**: Check the Tailscale summary card or remote device badge in the desktop app—once connected over IPv6, it shows **`Direct (IPv6)`** (and `tsnet.log` records `mode=direct family=ipv6`).

### 3. Broadband Upload Bandwidth & Bitrate Ceiling
- **The bottleneck is the Host's public upload bandwidth**, not its download bandwidth and not the client's download speed.
- Sunshine video streaming adds approximately **20% FEC (Forward Error Correction)** plus **WireGuard / UDP / IP encapsulation overhead** (~25% total wire overhead above the configured video bitrate). For example, setting `80 Mbps` pushes roughly `~100 Mbps` of physical upload traffic.
- Exceeding the host ISP's upload cap triggers ISP/router token-bucket policing (often in 100 ms windows), causing simultaneous video and audio packet drops and IDR freeze loops even when ping RTT is very low (e.g., 5 ms).
- **Recommended Remote (Tailscale) Bitrate ≈ Host measured upload speed × 70%**:
  - Host upload **30 Mbps** → set **18–22 Mbps**
  - Host upload **50 Mbps** → set **30–35 Mbps**
  - Host upload **100 Mbps** → set **65–75 Mbps**
  - **DERP relay fallback** → **5–15 Mbps**
- **Tip**: Configure **LAN bitrate** and **Remote (Tailscale) bitrate** separately under **Client settings**—SideLantern automatically applies the right bitrate per route. Using **AV1** or **HEVC** hardware encoding gives far better clarity than H.264 under 30–40 Mbps public upload limits.

---

## Quick Start

Clone with submodules (required for host, player, iOS, and Android builds):

```bash
git clone --recursive https://github.com/Xu-Perry/SideLantern.git
```

- **Desktop app & player development**: See [desktop/README.md](desktop/README.md).
- **Windows installer**: See [desktop/installer/README.md](desktop/installer/README.md).
- **macOS app & DMG**: See [desktop/installer/macos/README.md](desktop/installer/macos/README.md).
- **iOS / iPadOS client**: Open `clients/ios/Moonlight.xcodeproj` in Xcode (see [clients/ios/README.md](clients/ios/README.md); `TsnetMobile.xcframework` is fetched automatically on build).
- **Android client**: Open `clients/android/` in Android Studio or run `cd clients/android && ./gradlew assembleNonRootDebug` (see [clients/android/README.md](clients/android/README.md)).
- **Mobile `tsnet` library**: Built from `desktop/native/tsnet-mobile/` via `./build.sh [ios|android|all]`; prebuilt archives are published under [GitHub Releases](https://github.com/Xu-Perry/SideLantern/releases).

> SideLantern uses the same default streaming ports as upstream Sunshine (`47984–48010`). Stop any existing Sunshine instance before connecting to an installed SideLantern host.

---

## Contributing

Contributions—including pull requests, bug reports, fixes, documentation, localization, and cross-platform testing—are welcome. Please read [CONTRIBUTING.md](CONTRIBUTING.md) ([简体中文](CONTRIBUTING.zh-CN.md)) for the monorepo layout, module build/test commands, compatibility guidelines, and pull request conventions.

---

## Upstream & License

Derived from [LizardByte/Sunshine](https://github.com/LizardByte/Sunshine), [moonlight-stream/moonlight-ios](https://github.com/moonlight-stream/moonlight-ios), and [moonlight-stream/moonlight-android](https://github.com/moonlight-stream/moonlight-android), licensed under the **GNU General Public License v3.0**. See [LICENSE](LICENSE).
