# SideLantern Android

English | [简体中文](README.zh-CN.md)

An Android streaming client derived from [Moonlight Android](https://github.com/moonlight-stream/moonlight-android), designed for [SideLantern](https://github.com/Xu-Perry/SideLantern) hosts and compatible with standard [Sunshine](https://github.com/LizardByte/Sunshine) and GameStream hosts.

## Monorepo

This client lives inside the unified [Xu-Perry/SideLantern](https://github.com/Xu-Perry/SideLantern) monorepo (`clients/android/`). See the [root README](../../README.md) for the desktop host/client, iOS client, and public-network Tailscale P2P guide.

## Features

- **Display modes**: Primary desktop, secondary display only, and wireless extended display with automatic fallback for standard hosts.
- **Live stream controls**: Hot-switch resolution, frame rate, bitrate, and touch modes (Touchpad, Touchscreen, Native Multi-Touch) without reconnecting; supports portrait and landscape streaming.
- **Streaming keyboard & shortcuts**: Docked shortcut bar with lockable modifiers, custom shortcuts, and one-shot Show Desktop adapted to Windows and macOS hosts.
- **Optional embedded Tailscale**: Built-in userspace Tailscale (`<device>-sl-android`) with P2P/DERP path status and automatic background/network recovery; LAN and external Tailscale continue to work normally.
- **File transfer**: Transfer files with chunked resume over certificate-pinned HTTPS.
- **Localization**: English and Simplified Chinese (`zh-CN`).

## Building

### Prerequisites
- JDK 17+
- Android SDK (compileSdk 37) and Android NDK `29.0.14206865`

### Steps
1. Clone the monorepo with submodules and enter `clients/android`:
   ```bash
   git clone --recursive https://github.com/Xu-Perry/SideLantern.git
   cd SideLantern/clients/android
   ```
   (If you cloned without `--recursive`, run `git submodule update --init --recursive clients/android` from the repository root.)
2. Build APK (Gradle automatically downloads and verifies `tsnet-mobile.aar` from [SideLantern Releases](https://github.com/Xu-Perry/SideLantern/releases)):
   ```bash
   ./gradlew assembleNonRootDebug
   # or release:
   ./gradlew assembleNonRootRelease
   ```
   Pass `-x fetchTsnetMobileAar` when using a locally built `app/libs/tsnet-mobile.aar`.

### Release Signing

By default, `./gradlew assembleNonRootRelease` builds an unsigned APK when no release signing credentials are configured so local and CI verification builds work out of the box.

To produce a signed release APK with a dedicated release keystore (keep your keystore and passwords private; `keystore.properties`, `*.jks`, `*.keystore`, `*.p12`, and `*.pfx` are gitignored):

1. Generate a release keystore once and back it up securely:
   ```bash
   keytool -genkeypair \
     -v \
     -storetype PKCS12 \
     -keystore sidelantern-release.jks \
     -alias sidelantern \
     -keyalg RSA \
     -keysize 4096 \
     -validity 10000
   ```
2. Provide the signing credentials via **either** environment variables (recommended for CI) **or** a local gitignored `clients/android/keystore.properties` file:

   **Option A — Environment variables:**
   ```bash
   export SIDELANTERN_RELEASE_STORE_FILE="/path/to/sidelantern-release.jks"
   export SIDELANTERN_RELEASE_STORE_PASSWORD="<store-password>"
   export SIDELANTERN_RELEASE_KEY_ALIAS="sidelantern"
   export SIDELANTERN_RELEASE_KEY_PASSWORD="<key-password>"
   SIDELANTERN_REQUIRE_RELEASE_SIGNING=1 ./gradlew assembleNonRootRelease
   ```

   **Option B — Local `clients/android/keystore.properties`:**
   ```properties
   storeFile=sidelantern-release.jks
   storePassword=<store-password>
   keyAlias=sidelantern
   keyPassword=<key-password>
   ```
   (Relative `storeFile` paths resolve against `clients/android/`. Environment variables take precedence over `keystore.properties`.)

3. Set `SIDELANTERN_REQUIRE_RELEASE_SIGNING=1` in release pipelines so Gradle fails immediately if any signing credential is missing or the keystore file does not exist.

## Upstream & License

Derived from [moonlight-stream/moonlight-android](https://github.com/moonlight-stream/moonlight-android) and licensed under the **GNU General Public License v3.0**. See [LICENSE.txt](LICENSE.txt).
