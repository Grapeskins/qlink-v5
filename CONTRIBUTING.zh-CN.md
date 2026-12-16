# 参与 SideLantern 贡献

[English](CONTRIBUTING.md) | 简体中文

感谢你关注并参与 **SideLantern**！我们欢迎任何形式的贡献，包括 Pull Request、问题反馈与修复、文档完善、中英文本地化以及跨平台测试验证。

向本仓库提交贡献即表示你同意你的代码与文档遵循 **GNU General Public License v3.0** 协议发布（详见 [LICENSE](LICENSE)）。

---

## 仓库目录结构（Monorepo）

| 路径 | 模块 | 说明 |
| --- | --- | --- |
| `src/`、`CMakeLists.txt` | **主机串流引擎** | Windows（x64 + MttVDD 虚拟屏）与 macOS（ScreenCaptureKit + VideoToolbox + 虚拟屏）原生采集编码引擎。 |
| `desktop/` | **桌面端应用** | Electron 控制面，统一管理主控 + 被控双角色流程、局域网 mDNS 发现、配对、显示器、权限与诊断日志。 |
| `player/` | **桌面端原生播放器** | 轻量纯 C++ SDL3 客户端（`sidelantern-player`），支持 VideoToolbox / D3D11VA 硬解、原生 10-bit `P010` HDR10 与实时性能 HUD。 |
| `desktop/native/tsnet/` | **桌面端内置 Tailscale** | 用户态 Go `tsnet` 辅助进程，为桌面端提供入站端口转发与出站回环代理。 |
| `desktop/native/tsnet-mobile/` | **移动端内置 Tailscale** | 共享 Go `gomobile` 库，产出 iOS `TsnetMobile.xcframework` 与 Android `tsnet-mobile.aar`。 |
| `clients/ios/` | **iOS / iPadOS 客户端** | 基于 Moonlight 的 iOS/iPadOS 客户端（`Moonlight.xcodeproj`），构建时自动拉取 `TsnetMobile.xcframework`。 |
| `clients/android/` | **Android 客户端** | 基于 Moonlight 的 Android 客户端（Gradle），构建时自动拉取 `tsnet-mobile.aar`。 |
| `docs/superpowers/specs/` | **架构与设计规范** | 跨端协议契约、路由、状态机与功能设计文档。 |
| `website/` | **项目官网** | 静态官网页面与发布版本元数据（`releases.js`）。 |

---

## 环境准备与克隆

请**携带子模块**完整克隆仓库（主机引擎、原生播放器、iOS 与 Android 构建均依赖子模块）：

```bash
git clone --recursive https://github.com/Xu-Perry/SideLantern.git
cd SideLantern
```

如果此前克隆时未加 `--recursive`，或拉取了更新子模块版本的提交，请在仓库根目录执行：

```bash
git submodule update --init --recursive
```

---

## 各模块构建与测试

### 桌面端应用（`desktop/`）

- **环境要求**：Node.js `>=24`（CI 使用 Node.js `24`）。
- **安装依赖并运行测试**：

```bash
cd desktop
npm ci
npm test
```

本地启动 Electron、运行冒烟测试以及打包安装包请参考 [desktop/README.md](desktop/README.md)、[desktop/installer/README.md](desktop/installer/README.md) 与 [desktop/installer/macos/README.md](desktop/installer/macos/README.md)。

---

### 内置 Tailscale（`desktop/native/tsnet/` 与 `desktop/native/tsnet-mobile/`）

- **环境要求**：与 `desktop/native/tsnet/go.mod`、`desktop/native/tsnet-mobile/go.mod` 一致的 Go 工具链（`go 1.27.4`）；如需本地重新编译移动端产物，还需安装 `gomobile`（iOS 需 Xcode，Android 需 Android SDK/NDK）。
- **运行单元测试（开启竞态检测）**：

```bash
(cd desktop/native/tsnet && go test -mod=readonly -race ./...)
(cd desktop/native/tsnet-mobile && go test -mod=readonly -race ./...)
```

- **构建移动端库**（`TsnetMobile.xcframework` / `tsnet-mobile.aar`）：

```bash
cd desktop/native/tsnet-mobile
./build.sh [ios|android|all]
```

构建产物会输出到 `clients/ios/Frameworks/TsnetMobile.xcframework` 和 `clients/android/app/libs/tsnet-mobile.aar`。

---

### 主机串流引擎（`src/`）

所有 CMake 构建目录请统一以 `cmake-build-` 为前缀。本地 CMake 构建会通过 [cmake/prep/build_version.cmake](cmake/prep/build_version.cmake) 自动从 Git 推导版本信息；仅在 CI 或发布构建中同时设置 `BUILD_VERSION`、`BRANCH` 与 `COMMIT` 时才会显式写入版本号。

#### macOS（arm64，macOS 15.0+）

通过 Homebrew 安装构建依赖：

```bash
brew install boost cmake miniupnpc ninja nlohmann-json openssl@4 opus pkgconf sdl3
```

配置、编译（开启 `-Werror`，构建 `sunshine` 与 `test_sunshine`）并运行单元测试：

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

#### Windows（x64，MSYS2 UCRT64）

在 **MSYS2 UCRT64** 终端中安装编译工具链与依赖：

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

配置并构建（Windows CI 使用 `-DBUILD_TESTS=OFF` 构建主机引擎；本地构建可如下开启 `-DBUILD_TESTS=ON` 以编译并运行 `test_sunshine.exe`）：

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

#### C++ 代码风格、文档与测试规范

修改原生 C/C++ 代码时，请遵循 [AGENTS.md](AGENTS.md)：

- **代码格式化**：遵循 [.clang-format](.clang-format)。可在仓库根目录执行 `uv sync --locked` 后运行 `uv run --locked lb-update-clang-format`，并检查 diff 避免引入无关格式改动。
- **Doxygen 注释**：所有新增或修改的符号均需补充 Doxygen 文档注释（块注释使用 `/** @brief ... */`，行内注释使用 `///< ...`）。
- **测试规范**：测试文件应通过相对路径引入 `tests/tests_common.h`，不要直接 `#include <gtest/gtest.h>`；按 `// test includes`、`// standard includes`、`// lib includes`、`// local includes` 分组排列头文件（省略空分组），并为变更的行为补充或更新回归测试。

---

### 桌面端原生播放器（`player/`）

原生播放器（`sidelantern-player`）使用 CMake + Ninja 构建，会自动发现同级 `cmake-build-*` 主机引擎构建目录下载的预编译 FFmpeg（也可通过 `SUNSHINE_FFMPEG_DIR` 显式指定）。

#### macOS（arm64）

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

#### Windows（MSYS2 UCRT64）

```bash
cmake -S player -B cmake-build-player -G Ninja -DCMAKE_BUILD_TYPE=Release
ninja -C cmake-build-player
ctest --test-dir cmake-build-player --output-on-failure
```

`ctest` 会执行 `test_sidelantern_player` 单元测试（对应 CTest 用例 `sidelantern_player_unit_tests`）。

---

### iOS / iPadOS 客户端（`clients/ios/`）

- **环境要求**：Xcode 15+，详见 [clients/ios/README.zh-CN.md](clients/ios/README.zh-CN.md)。
- **工程入口**：用 Xcode 打开 `clients/ios/Moonlight.xcodeproj`，选择 `Moonlight` scheme（产物名称 `SideLantern`）。
- **`TsnetMobile.xcframework`**：首次构建时由 `clients/ios/scripts/fetch-tsnet-mobile.sh` 自动下载并校验；测试由 `desktop/native/tsnet-mobile/build.sh ios` 本地编译的框架时，可设置 `SKIP_TSNET_FETCH=1`。
- **最低系统版本**：保持显式的 iOS `15.0` 部署目标（`IPHONEOS_DEPLOYMENT_TARGET = 15.0`），切勿无意提高最低系统版本。
- **模拟器编译验证**：修改 `clients/ios/Limelight/` 下的共享代码时，请同时验证 iOS 与 tvOS 模拟器目标：

```bash
xcodebuild -project clients/ios/Moonlight.xcodeproj -scheme Moonlight -sdk iphonesimulator CODE_SIGNING_ALLOWED=NO build
xcodebuild -project clients/ios/Moonlight.xcodeproj -scheme "Moonlight TV" -sdk appletvsimulator CODE_SIGNING_ALLOWED=NO build
```

- **Core Data 数据模型**：切勿破坏 `clients/ios/Limelight/Limelight.xcdatamodeld`，不要原地修改已发布版本的模型结构，确保老版本升级时的轻量级迁移兼容。

---

### Android 客户端（`clients/android/`）

- **环境要求**：JDK 21（CI 使用 Temurin 21；本地支持 JDK 17+）、Android SDK（`compileSdk 37`）与 Android NDK `29.0.14206865`，详见 [clients/android/README.zh-CN.md](clients/android/README.zh-CN.md)。
- **运行单元测试**：

```bash
cd clients/android
./gradlew testNonRootDebugUnitTest --stacktrace
```

- **构建 Debug APK**：

```bash
cd clients/android
./gradlew assembleNonRootDebug
```

Gradle 会自动下载并校验 `tsnet-mobile.aar`；如需使用本地编译的 `clients/android/app/libs/tsnet-mobile.aar`，请在命令中附加 `-x fetchTsnetMobileAar`。

---

## 工程与兼容性准则

- **保持与原版 Moonlight 的开放兼容**：SideLantern 必须持续兼容原版 Moonlight 客户端和标准 Sunshine 主机。新增的接口、参数、请求头或返回字段都必须保持向后兼容，并在对端不支持 SideLantern 扩展时优雅降级。
- **主机自定义端口与 Sunshine 共存**：主机端口处理必须遵循 [docs/superpowers/specs/2026-12-14-custom-host-port.md](docs/superpowers/specs/2026-12-14-custom-host-port.md) 中的不变量：
  - 默认主机基础端口保持为 `47989`，确保与原版 Moonlight 客户端零配置兼容。
  - 共存 / 开发预设端口为 `48989`，便于与上游 Sunshine 或其他分支在同一台机器上并行运行。
  - 合法的自定义基础端口范围为 `1029–65514`（含端点，确保派生端口落在 `1024–65535` 之间）。
  - 内置 `tsnet` 在 Tailnet 虚拟网卡上保留只读发现端口 `47980`，因此桌面端端口校验需排除 `{47959, 47980, 47985}`（其派生 TCP 端口会与 `47980` 冲突）。
- **跨端协议与状态机保持同步**：涉及协议、配对、显示模式、文件传输、路由选择或生命周期状态机的改动，需与 [docs/superpowers/specs/](docs/superpowers/specs/) 中的设计规范保持一致；如变更跨端契约，请同步更新对应规范文档或新增说明。
- **中英文本地化**：SideLantern 直接在 PR 中维护**英文**与**简体中文**文案（不使用外部翻译平台）。新增或修改面向用户的界面文案时，请在同一个 PR 中同步更新中英文：
  - **桌面端**：`desktop/renderer/i18n.js`
  - **iOS / iPadOS**：`clients/ios/Limelight/en.lproj` 与 `clients/ios/Limelight/zh-Hans.lproj`
  - **Android**：`clients/android/app/src/main/res/values-zh-rCN/`（及默认 `values/` 文案）

---

## Pull Request 规范

### PR 标题格式

仓库采用 Squash Merge，并通过 [.github/semantic.yml](.github/semantic.yml) 校验 PR 标题（`titleOnly: true`）。PR 标题必须符合 [Conventional Commits](https://www.conventionalcommits.org/) 规范：

```text
<type>(<可选 scope>): <简明描述>
```

常用类型包括 `feat`、`fix`、`docs`、`refactor`、`perf`、`test`、`build`、`ci`、`chore`。示例：

- `feat(desktop): add separate LAN and remote bitrate presets`
- `fix(ios): recover audio session after phone call interruption`
- `fix(macos,player): bound VT HEVC GOP and recover from decoder stall`
- `docs: add SideLantern contributing guide`

### PR 粒度与说明

- 以 `master` 为目标分支，保持每个 PR 小而专注，只解决一个清晰的问题或需求。
- 在 PR 描述中清楚写明**改动内容**、**原因**以及**验证步骤**（执行的命令、测试结果与验证平台）。
- 如涉及界面改动，请附带改动前后的截图或简短录屏。
- 避免在功能或修复 PR 中夹杂无关的重构、格式化或子模块变更。

### CI 检查概览

所有指向 `master` 的 PR 都会触发 [.github/workflows/ci.yml](.github/workflows/ci.yml) 中的 5 项检查：

| 任务 | 运行环境 | 检查内容 |
| --- | --- | --- |
| **Desktop (Electron) Tests**（`desktop-tests`） | `ubuntu-latest` | Node.js 24，在 `desktop/` 中执行 `npm ci && npm test`。 |
| **Go (tsnet & tsnet-mobile) Tests**（`go-tests`） | `ubuntu-latest` | 在 `desktop/native/tsnet/` 与 `desktop/native/tsnet-mobile/` 中执行 `go test -mod=readonly -race ./...`。 |
| **Android Unit Tests**（`android-unit-tests`） | `ubuntu-latest` | Temurin JDK 21，在 `clients/android/` 中执行 `./gradlew testNonRootDebugUnitTest --stacktrace`。 |
| **macOS Host & Player Build / Tests**（`macos-build-and-test`） | `macos-15` | 构建主机引擎（`arm64`、`-Werror`）并运行 `test_sunshine`，构建原生播放器并运行 `ctest`。 |
| **Windows x64 Host & Player Build**（`windows-build`） | `windows-latest` | MSYS2 UCRT64 构建主机引擎（`x64`、`-Werror`、`-DBUILD_TESTS=OFF`），构建原生播放器并运行 `ctest`。 |

### 开源协议

所有贡献均受 **GNU General Public License v3.0** 协议约束，完整条款见 [LICENSE](LICENSE)。
