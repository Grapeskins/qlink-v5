# SideLantern iOS

English | [简体中文](README.zh-CN.md)

An iOS and iPadOS streaming client derived from [Moonlight iOS](https://github.com/moonlight-stream/moonlight-ios), designed for [SideLantern](https://github.com/Xu-Perry/SideLantern) hosts and compatible with standard [Sunshine](https://github.com/LizardByte/Sunshine) and GameStream hosts.

## Monorepo

This client lives inside the unified [Xu-Perry/SideLantern](https://github.com/Xu-Perry/SideLantern) monorepo (`clients/ios/`). See the [root README](../../README.md) for the desktop host/client, Android client, and public-network Tailscale P2P guide.

## Features

- **Display modes**: Primary desktop, secondary display only, and wireless extended display with automatic fallback for standard hosts.
- **Live stream controls**: Hot-switch resolution, frame rate, bitrate, and touch modes (Touchpad, Touchscreen, Native Multi-Touch) without reconnecting; supports portrait and landscape layouts.
- **Platform-aware shortcuts**: Streaming toolbar with lockable modifiers, custom shortcuts, and one-shot Show Desktop adapted to Windows and macOS hosts.
- **Optional embedded Tailscale**: Built-in userspace Tailscale (`<device>-sl-ios`) with P2P/DERP path status and automatic background/network recovery; LAN and external Tailscale continue to work normally.
- **File transfer**: Transfer files over certificate-pinned HTTPS.
- **Localization**: English and Simplified Chinese (`zh-Hans`).

## Building

### Prerequisites
- Xcode 15+ (iOS 15.0+ deployment target)

### Steps
1. Clone the monorepo with submodules and enter `clients/ios`:
   ```bash
   git clone --recursive https://github.com/Xu-Perry/SideLantern.git
   cd SideLantern/clients/ios
   ```
   (If you cloned without `--recursive`, run `git submodule update --init --recursive clients/ios` from the repository root.)
2. Open `Moonlight.xcodeproj` in Xcode and select the `Moonlight` scheme (product name: `SideLantern`).
   - The build phase automatically downloads and verifies `TsnetMobile.xcframework` from [SideLantern Releases](https://github.com/Xu-Perry/SideLantern/releases) via `scripts/fetch-tsnet-mobile.sh` (set `SKIP_TSNET_FETCH=1` when using a locally built framework).
3. For a physical device, update **Team** and **Bundle Identifier** under **Signing & Capabilities**, then build and run.

## Upstream & License

Derived from [moonlight-stream/moonlight-ios](https://github.com/moonlight-stream/moonlight-ios) and licensed under the **GNU General Public License v3.0**. See [LICENSE.txt](LICENSE.txt).
