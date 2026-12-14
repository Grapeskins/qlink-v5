# SideLantern Android

[English](README.md) | 简体中文

基于 [Moonlight Android](https://github.com/moonlight-stream/moonlight-android) 定制的 Android 串流客户端，专为 [SideLantern](https://github.com/Xu-Perry/SideLantern) 主机优化，同时兼容标准 [Sunshine](https://github.com/LizardByte/Sunshine) 与 GameStream 主机。

## 仓库说明

本客户端现已统一整合至 [Xu-Perry/SideLantern](https://github.com/Xu-Perry/SideLantern) 单一仓库（`clients/android/`）。桌面双角色应用、iOS 客户端与公网 Tailscale P2P 说明请见[根目录 README](../../README.zh-CN.md)。

## 核心特性

- **多屏显示模式**：支持主屏、仅副屏和无线扩展屏，并自动兼容普通 Sunshine 主机。
- **串流中热切换**：不断流实时调整分辨率、帧率、码率和触控模式（触控板、触控屏、原生多点触控），支持横竖屏自由切换。
- **串流键盘与快捷键**：软键盘顶部快捷栏支持修饰键锁定、自定义组合键与一键显示桌面，按 Windows / macOS 主机自动适配。
- **可选内置 Tailscale**：内置用户态 Tailscale（设备名 `<设备名>-sl-android`），展示 P2P/DERP 链路状态并支持退后台与切网自动恢复；局域网与外部 Tailscale 照常可用。
- **文件传输**：通过证书固定 HTTPS 进行支持断点续传的双向文件传输。
- **多语言**：支持简体中文与英文。

## 构建方式

### 环境要求
- JDK 17+
- Android SDK（compileSdk 37）与 Android NDK `29.0.14206865`

### 步骤
1. 克隆仓库（含子模块）并进入 `clients/android` 目录：
   ```bash
   git clone --recursive https://github.com/Xu-Perry/SideLantern.git
   cd SideLantern/clients/android
   ```
   （若克隆时未加 `--recursive`，可在仓库根目录执行 `git submodule update --init --recursive clients/android`。）
2. 构建 APK（Gradle 会自动从 [SideLantern Releases](https://github.com/Xu-Perry/SideLantern/releases) 下载并校验 `tsnet-mobile.aar`）：
   ```bash
   ./gradlew assembleNonRootDebug
   # 或构建 Release：
   ./gradlew assembleNonRootRelease
   ```
   如使用本地编译的 `app/libs/tsnet-mobile.aar`，可附加 `-x fetchTsnetMobileAar`。

### Release 签名

未配置 Release 签名凭据时，`./gradlew assembleNonRootRelease` 默认会构建未签名 APK，以保证本地和 CI 验证构建开箱即用。

如需使用独立的 Release Keystore 进行正式签名（请妥善保管密钥库与密码；`keystore.properties`、`*.jks`、`*.keystore`、`*.p12`、`*.pfx` 均已加入 `.gitignore`，切勿提交至仓库）：

1. 生成一次专用 Release 密钥库并安全备份：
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
2. 通过**环境变量**（推荐用于 CI）或本地 gitignore 忽略的 `clients/android/keystore.properties` 提供签名信息：

   **方式 A — 环境变量：**
   ```bash
   export SIDELANTERN_RELEASE_STORE_FILE="/path/to/sidelantern-release.jks"
   export SIDELANTERN_RELEASE_STORE_PASSWORD="<store-password>"
   export SIDELANTERN_RELEASE_KEY_ALIAS="sidelantern"
   export SIDELANTERN_RELEASE_KEY_PASSWORD="<key-password>"
   SIDELANTERN_REQUIRE_RELEASE_SIGNING=1 ./gradlew assembleNonRootRelease
   ```

   **方式 B — 本地 `clients/android/keystore.properties`：**
   ```properties
   storeFile=sidelantern-release.jks
   storePassword=<store-password>
   keyAlias=sidelantern
   keyPassword=<key-password>
   ```
   （相对路径 `storeFile` 会相对于 `clients/android/` 解析；环境变量优先级高于 `keystore.properties`。）

3. 在正式发布流水线中建议设置 `SIDELANTERN_REQUIRE_RELEASE_SIGNING=1`，若缺少任意签名项或密钥库文件不存在，Gradle 将立即报错中止。

## 上游与协议

基于 [moonlight-stream/moonlight-android](https://github.com/moonlight-stream/moonlight-android) 开发，遵循 **GNU General Public License v3.0** 协议，详见 [LICENSE.txt](LICENSE.txt)。
