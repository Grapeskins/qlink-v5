# SideLantern iOS

[English](README.md) | 简体中文

基于 [Moonlight iOS](https://github.com/moonlight-stream/moonlight-ios) 定制的 iOS / iPadOS 串流客户端，专为 [SideLantern](https://github.com/Xu-Perry/SideLantern) 主机优化，同时兼容标准 [Sunshine](https://github.com/LizardByte/Sunshine) 与 GameStream 主机。

## 仓库说明

本客户端现已统一整合至 [Xu-Perry/SideLantern](https://github.com/Xu-Perry/SideLantern) 单一仓库（`clients/ios/`）。桌面双角色应用、Android 客户端与公网 Tailscale P2P 说明请见[根目录 README](../../README.zh-CN.md)。

## 核心特性

- **多屏显示模式**：支持主屏、仅副屏和无线扩展屏，并自动兼容普通 Sunshine 主机。
- **串流中热切换**：不断流实时调整分辨率、帧率、码率和触控模式（触控板、触控屏、原生多点触控），支持横竖屏自由切换。
- **跨平台快捷键**：提供带修饰键锁定的快捷键栏、自定义组合键和一键显示桌面，按 Windows / macOS 主机自动适配。
- **可选内置 Tailscale**：内置用户态 Tailscale（设备名 `<设备名>-sl-ios`），展示 P2P/DERP 链路状态并支持退后台与切网自动恢复；局域网与外部 Tailscale 照常可用。
- **文件传输**：通过证书固定 HTTPS 双向传输文件。
- **多语言**：支持简体中文与英文。

## 构建方式

### 环境要求
- Xcode 15+（iOS 15.0+）

### 步骤
1. 克隆仓库（含子模块）并进入 `clients/ios` 目录：
   ```bash
   git clone --recursive https://github.com/Xu-Perry/SideLantern.git
   cd SideLantern/clients/ios
   ```
   （若克隆时未加 `--recursive`，可在仓库根目录执行 `git submodule update --init --recursive clients/ios`。）
2. 用 Xcode 打开 `Moonlight.xcodeproj`，选择 `Moonlight` scheme（产物名称为 `SideLantern`）。
   - 构建脚本会通过 `scripts/fetch-tsnet-mobile.sh` 自动从 [SideLantern Releases](https://github.com/Xu-Perry/SideLantern/releases) 下载并校验 `TsnetMobile.xcframework`（使用本地编译产物时可设置 `SKIP_TSNET_FETCH=1`）。
3. 真机运行前在 **Signing & Capabilities** 中修改自己的 **Team** 和 **Bundle Identifier**，再编译运行。

## 上游与协议

基于 [moonlight-stream/moonlight-ios](https://github.com/moonlight-stream/moonlight-ios) 开发，遵循 **GNU General Public License v3.0** 协议，详见 [LICENSE.txt](LICENSE.txt)。
