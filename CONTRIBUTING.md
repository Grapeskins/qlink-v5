# Contributing to SideLantern

English | [简体中文](CONTRIBUTING.zh-CN.md)

Thank you for your interest in contributing to **SideLantern**! Pull requests, bug reports, fixes, documentation improvements, localization updates, and cross-platform testing are all welcome.

By contributing to this repository, you agree that your contributions will be licensed under the **GNU General Public License v3.0** (see [LICENSE](LICENSE)).

---

## Monorepo Layout

| Path | Module | Description |
| --- | --- | --- |
| `src/`, `CMakeLists.txt` | **Host Engine** | Native Windows (x64, MttVDD virtual display) and macOS (ScreenCaptureKit, VideoToolbox, virtual display) streaming host engine. |
| `desktop/` | **Desktop App** | Electron control plane managing dual-role Host + Client workflows, LAN mDNS discovery, pairing, displays, permissions, and diagnostic logs. |
| `player/` | **Native Player** | Lightweight C++ SDL3 client (`sidelantern-player`) with VideoToolbox / D3D11VA hardware decoding, 10-bit `P010` HDR10, and live HUD. |
| `desktop/native/tsnet/` | **Desktop Embedded Tailscale** | Userspace Go `tsnet` helper providing inbound forwarding and outbound loopback proxy for the desktop app. |
| `desktop/native/tsnet-mobile/` | **Mobile Embedded Tailscale** | Shared Go `gomobile` library built into `TsnetMobile.xcframework` (iOS) and `tsnet-mobile.aar` (Android). |
| `clients/ios/` | **iOS / iPadOS Client** | Moonlight-based iOS/iPadOS client (`Moonlight.xcodeproj`), auto-fetching `TsnetMobile.xcframework` on build. |
| `clients/android/` | **Android Client** | Moonlight-based Android client (Gradle), auto-fetching `tsnet-mobile.aar` on build. |
| `docs/superpowers/specs/` | **Architecture & Specs** | Cross-platform protocol, routing, state-machine, and feature design specifications. |
| `website/` | **Website** | Static project website and release metadata (`releases.js`). |

---

## Prerequisites & Cloning

Clone the repository **with submodules** (required for the host engine, native player, iOS, and Android builds):

```bash
git clone --recursive https://github.com/Xu-Perry/SideLantern.git
cd SideLantern
```

If you already cloned without `--recursive`, or after pulling commits that update submodule revisions, run:

```bash
git submodule update --init --recursive
```

---

## Building & Testing by Module

### Desktop App (`desktop/`)

- **Prerequisites**: Node.js `>=24` (CI uses Node.js `24`).
- **Install & test**:

```bash
cd desktop
npm ci
npm test
```

For running the Electron app locally, smoke tests, and platform installer builds, see [desktop/README.md](desktop/README.md), [desktop/installer/README.md](desktop/installer/README.md), and [desktop/installer/macos/README.md](desktop/installer/macos/README.md).

---

### Embedded Tailscale (`desktop/native/tsnet/` & `desktop/native/tsnet-mobile/`)

- **Prerequisites**: Go toolchain matching `desktop/native/tsnet/go.mod` and `desktop/native/tsnet-mobile/go.mod` (`go 1.27.4`); `gomobile` (plus Xcode for iOS and Android SDK/NDK for Android) when rebuilding mobile artifacts.
- **Run unit tests (with race detector)**:

```bash
(cd desktop/native/tsnet && go test -mod=readonly -race ./...)
(cd desktop/native/tsnet-mobile && go test -mod=readonly -race ./...)
```

- **Build mobile artifacts** (`TsnetMobile.xcframework` and/or `tsnet-mobile.aar`):

```bash
cd desktop/native/tsnet-mobile
./build.sh [ios|android|all]
```

This writes `clients/ios/Frameworks/TsnetMobile.xcframework` and `clients/android/app/libs/tsnet-mobile.aar`.

---

### Host Engine (`src/`)

Always prefix CMake build directories with `cmake-build-`. Local CMake builds automatically derive version metadata from Git via [cmake/prep/build_version.cmake](cmake/prep/build_version.cmake); explicit `BUILD_VERSION` stamping is only used in CI and release builds when `BRANCH` and `COMMIT` are set alongside it.

#### macOS (arm64, macOS 15.0+)

Install Homebrew dependencies:

```bash
brew install boost cmake miniupnpc ninja nlohmann-json openssl@4 opus pkgconf sdl3
```

Configure, build (`sunshine` and `test_sunshine` with `-Werror`), and run unit tests:

```bash
icu4c_formula="$(brew deps boost | awk '!found && /^icu4c/ { f = $0; found = 1 } END { print (found ? f : "icu4c") }')"
icu4c_root="$(brew --prefix "${icu4c_formula}")"
openssl_root="$(brew --prefix openssl@4)"
opus_root="$(brew --prefix opus)"

export CPPFLAGS="${CPPFLAGS:+${CPPFLAGS} }-I${icu4c_root}/include"
export LDFLAGS="${LDFLAGS:+${LDFLAGS} }-L${icu4c_root}/lib"
export LIBRARY_PATH="${icu4c_root}/lib${LIBRARY_PATH:+:${LIBRARY_PATH}}"

cmake \
  -B cmake-build-ci \
  -G Ninja \
  -S . \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DBUILD_DOCS=OFF \
  -DBUILD_TESTS=ON \
  -DBUILD_WERROR=ON \
  -DSUNSHINE_ENABLE_TRAY=OFF \
  -DICU_ROOT="${icu4c_root}" \
  -DOPENSSL_ROOT_DIR="${openssl_root}" \
  -DOpus_ROOT_DIR="${opus_root}"

cmake --build cmake-build-ci --target sunshine test_sunshine -j "$(sysctl -n hw.ncpu)"
(cd cmake-build-ci/tests && ./test_sunshine --gtest_color=yes)
```

#### Windows (x64, MSYS2 UCRT64)

In an **MSYS2 UCRT64** shell, install the toolchain and dependencies:

```bash
pacman -S --needed \
  git \
  mingw-w64-ucrt-x86_64-boost \
  mingw-w64-ucrt-x86_64-cmake \
  mingw-w64-ucrt-x86_64-cppwinrt \
  mingw-w64-ucrt-x86_64-curl-winssl \
  mingw-w64-ucrt-x86_64-gcc \
  mingw-w64-ucrt-x86_64-miniupnpc \
  mingw-w64-ucrt-x86_64-MinHook \
  mingw-w64-ucrt-x86_64-nlohmann-json \
  mingw-w64-ucrt-x86_64-onevpl \
  mingw-w64-ucrt-x86_64-openssl \
  mingw-w64-ucrt-x86_64-opus \
  mingw-w64-ucrt-x86_64-sdl3 \
  mingw-w64-ucrt-x86_64-toolchain
```

Configure and build (Windows CI configures the host engine with `-DBUILD_TESTS=OFF`; local builds can enable `-DBUILD_TESTS=ON` as shown below to build and run `test_sunshine.exe`):

```bash
cmake \
  -B cmake-build-ci \
  -G Ninja \
  -S . \
  -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_DOCS=OFF \
  -DBUILD_TESTS=ON \
  -DBUILD_WERROR=ON \
  -DSUNSHINE_ENABLE_TRAY=OFF \
  -DSUNSHINE_BUILD_WIX_PACKAGE=OFF \
  -DSUNSHINE_ASSETS_DIR=assets

ninja -C cmake-build-ci sunshine test_sunshine
(cd cmake-build-ci/tests && ./test_sunshine.exe --gtest_color=yes)
```

#### C++ Style, Documentation, and Test Conventions

Follow [AGENTS.md](AGENTS.md) for all native C/C++ changes:

- **Formatting**: Match [.clang-format](.clang-format). From the repository root, run `uv sync --locked` and then `uv run --locked lb-update-clang-format`, and inspect the diff to avoid unrelated changes.
- **Doxygen**: Document all new or modified symbols with Doxygen comments (`/** @brief ... */` blocks and `///< ...` for inline comments).
- **Tests**: Include `tests/tests_common.h` using the appropriate relative path instead of including `<gtest/gtest.h>` directly. Group includes under `// test includes`, `// standard includes`, `// lib includes`, and `// local includes` (omitting empty groups), and add or update regression tests for modified behavior.

---

### Native Player (`player/`)

The native player (`sidelantern-player`) uses CMake + Ninja and automatically picks up the prebuilt FFmpeg downloaded by a sibling `cmake-build-*` host build (or set `SUNSHINE_FFMPEG_DIR`).

#### macOS (arm64)

```bash
cmake \
  -S player \
  -B cmake-build-player \
  -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DOPENSSL_ROOT_DIR="$(brew --prefix openssl@4)"

cmake --build cmake-build-player -j "$(sysctl -n hw.ncpu)"
ctest --test-dir cmake-build-player --output-on-failure
```

#### Windows (MSYS2 UCRT64)

```bash
cmake -S player -B cmake-build-player -G Ninja -DCMAKE_BUILD_TYPE=Release
ninja -C cmake-build-player
ctest --test-dir cmake-build-player --output-on-failure
```

`ctest` runs the `test_sidelantern_player` unit test executable (`sidelantern_player_unit_tests`).

---

### iOS / iPadOS Client (`clients/ios/`)

- **Prerequisites**: Xcode 15+. See [clients/ios/README.md](clients/ios/README.md).
- **Project**: Open `clients/ios/Moonlight.xcodeproj` and select the `Moonlight` scheme (product name: `SideLantern`).
- **`TsnetMobile.xcframework`**: Automatically downloaded and verified on first build via `clients/ios/scripts/fetch-tsnet-mobile.sh`. Set `SKIP_TSNET_FETCH=1` when testing a locally built framework from `desktop/native/tsnet-mobile/build.sh ios`.
- **Deployment Target**: Keep the explicit iOS `15.0` deployment target (`IPHONEOS_DEPLOYMENT_TARGET = 15.0`); do not bump it implicitly.
- **Simulator Verification**: Verify changes against both the iOS and tvOS simulator targets when modifying shared code under `clients/ios/Limelight/`:

```bash
xcodebuild -project clients/ios/Moonlight.xcodeproj -scheme Moonlight -sdk iphonesimulator CODE_SIGNING_ALLOWED=NO build
xcodebuild -project clients/ios/Moonlight.xcodeproj -scheme "Moonlight TV" -sdk appletvsimulator CODE_SIGNING_ALLOWED=NO build
```

- **Core Data Model**: Do not break `clients/ios/Limelight/Limelight.xcdatamodeld`. Never edit an already-shipped model version in place; preserve lightweight migration compatibility for existing installations.

---

### Android Client (`clients/android/`)

- **Prerequisites**: JDK 21 (CI uses Temurin 21; JDK 17+ works locally), Android SDK (`compileSdk 37`), and Android NDK `29.0.14206865`. See [clients/android/README.md](clients/android/README.md).
- **Unit tests**:

```bash
cd clients/android
./gradlew testNonRootDebugUnitTest --stacktrace
```

- **Debug APK build**:

```bash
cd clients/android
./gradlew assembleNonRootDebug
```

Gradle automatically downloads and verifies `tsnet-mobile.aar`. Pass `-x fetchTsnetMobileAar` when testing a locally built `clients/android/app/libs/tsnet-mobile.aar`.

---

## Engineering & Compatibility Guidelines

- **Open Compatibility with Standard Moonlight Clients**: SideLantern must remain compatible with standard Moonlight clients and standard Sunshine hosts. New API endpoints, query parameters, headers, or payload fields must preserve backward compatibility and degrade gracefully when either peer does not implement SideLantern extensions.
- **Host Custom Port & Sunshine Coexistence**: Keep host port handling aligned with [docs/superpowers/specs/2026-12-14-custom-host-port.md](docs/superpowers/specs/2026-12-14-custom-host-port.md):
  - The default host base port remains `47989` for zero-config compatibility with standard Moonlight clients.
  - The coexistence / development preset is `48989` for running alongside upstream Sunshine or another fork.
  - Valid custom base ports are `1029–65514` (inclusive, guaranteeing derived ports stay within `1024–65535`).
  - Embedded `tsnet` reserves read-only discovery port `47980` on the Tailnet virtual interface, so desktop port validation excludes `{47959, 47980, 47985}` (whose derived TCP ports collide with `47980`).
- **Cross-Platform Specs**: Protocol, pairing, display-mode, file-transfer, routing, and lifecycle state-machine changes must stay aligned with the design documents in [docs/superpowers/specs/](docs/superpowers/specs/). Update the corresponding specification (or add a new one) when changing cross-platform contracts.
- **Localization (English & Simplified Chinese)**: SideLantern maintains **English** and **Simplified Chinese** directly in pull requests—no external translation service is used. When adding or modifying user-facing UI strings, update both languages in the same PR:
  - **Desktop**: `desktop/renderer/i18n.js`
  - **iOS / iPadOS**: `clients/ios/Limelight/en.lproj` and `clients/ios/Limelight/zh-Hans.lproj`
  - **Android**: `clients/android/app/src/main/res/values-zh-rCN/` (alongside default `values/` strings)

---

## Pull Request Guidelines

### PR Title Format

Pull requests are squash-merged and checked by [.github/semantic.yml](.github/semantic.yml) (`titleOnly: true`). Your PR title must follow the [Conventional Commits](https://www.conventionalcommits.org/) format:

```text
<type>(<optional-scope>): <short description>
```

Common types include `feat`, `fix`, `docs`, `refactor`, `perf`, `test`, `build`, `ci`, and `chore`. Examples:

- `feat(desktop): add separate LAN and remote bitrate presets`
- `fix(ios): recover audio session after phone call interruption`
- `fix(macos,player): bound VT HEVC GOP and recover from decoder stall`
- `docs: add SideLantern contributing guide`

### PR Scope & Description

- Target the `master` branch and keep each PR small and focused on one logical change.
- Describe **what** changed, **why** it is needed, and **how** you verified it (commands run, test results, platforms tested).
- Include before/after screenshots or short recordings for user-visible UI changes.
- Avoid mixing unrelated refactoring, formatting, or submodule updates into a feature or bug-fix PR.

### CI Checks

Every pull request targeting `master` runs the following 5 jobs defined in [.github/workflows/ci.yml](.github/workflows/ci.yml):

| Job | Runner | What it verifies |
| --- | --- | --- |
| **Desktop (Electron) Tests** (`desktop-tests`) | `ubuntu-latest` | Node.js 24, `npm ci && npm test` in `desktop/`. |
| **Go (tsnet & tsnet-mobile) Tests** (`go-tests`) | `ubuntu-latest` | `go test -mod=readonly -race ./...` in `desktop/native/tsnet/` and `desktop/native/tsnet-mobile/`. |
| **Android Unit Tests** (`android-unit-tests`) | `ubuntu-latest` | Temurin JDK 21, `./gradlew testNonRootDebugUnitTest --stacktrace` in `clients/android/`. |
| **macOS Host & Player Build / Tests** (`macos-build-and-test`) | `macos-15` | Host engine (`arm64`, `-Werror`) + `test_sunshine`, native player + `ctest`. |
| **Windows x64 Host & Player Build** (`windows-build`) | `windows-latest` | MSYS2 UCRT64 host engine (`x64`, `-Werror`, `-DBUILD_TESTS=OFF`), native player + `ctest`. |

### License

All contributions are subject to the **GNU General Public License v3.0**. See [LICENSE](LICENSE) for full terms.
