# SideLantern

[English](README.md) | 简体中文

面向 **Windows**、**macOS**、**iOS / iPadOS** 与 **Android** 的一体化低延迟远程桌面、游戏串流与无线扩展副屏套件。

- **桌面端（Windows & macOS）**：单应用双角色，同时作为 **被控主机**（基于 [Sunshine](https://github.com/LizardByte/Sunshine) 内核）与 **主控客户端**（内置无 Qt 的纯 C++ **SDL3** 原生播放器，支持 10-bit HDR10、AV1/HEVC/H.264 硬解与实时性能浮层）。
- **移动端（iOS / iPadOS & Android）**：统一收归在 `clients/ios` 与 `clients/android` 目录下，内置用户态 Tailscale（`tsnet-mobile`）、多屏模式切换、串流参数热切换与双向文件传输。
- **开放兼容**：完整兼容原版 [Moonlight](https://moonlight-stream.org) 客户端配对与串流。

---

## 仓库目录结构（Monorepo）

| 路径 | 模块 | 说明 |
| --- | --- | --- |
| `src/`、`CMakeLists.txt` | **主机串流引擎** | Windows（x64 + MttVDD 虚拟屏）与 macOS（ScreenCaptureKit + VideoToolbox + 虚拟屏）原生采集编码引擎。 |
| `desktop/` | **桌面端控制面** | Electron 双角色应用，统一管理主机被控、远程设备发现（LAN mDNS + Tailscale）、配对、显示器、权限与诊断日志。 |
| `player/` | **桌面端原生播放器** | 轻量纯 C++ **SDL3** 播放器（`sidelantern-player`），支持 VideoToolbox / D3D11VA 硬解、原生 10-bit `P010` HDR10、自定义分辨率与 6 行实时性能 HUD（`Ctrl+Alt+Shift+S`）。 |
| `desktop/native/tsnet/` | **桌面端内置 Tailscale** | 双向用户态 Go `tsnet` 模块（固定小范围 `UDP 41642–41649`、4 MiB netstack UDP 缓冲、入站 6 端口转发 + 出站回环代理）。 |
| `desktop/native/tsnet-mobile/` | **移动端内置 Tailscale** | 基于 `gomobile` 构建的移动端库，产出 iOS `TsnetMobile.xcframework` 与 Android `tsnet-mobile.aar`。 |
| `clients/ios/` | **iOS / iPadOS 客户端** | 基于 Moonlight iOS 的定制客户端（`Moonlight.xcodeproj`），首次构建自动拉取 `TsnetMobile.xcframework`。 |
| `clients/android/` | **Android 客户端** | 基于 Moonlight Android 的定制客户端（Gradle），构建时自动校验并拉取 `tsnet-mobile.aar`。 |
| `docs/superpowers/specs/` | **跨端设计规范** | 协议契约、状态机与架构设计文档。 |

---

## 核心特性

- **桌面端主控 + 被控双角色**：Windows / macOS 一个安装包搞定主机端和客户端，无需额外安装第三方客户端。
- **原生 SDL3 播放器与 HDR10**：支持 H.264 / HEVC / AV1 硬件解码（macOS VideoToolbox 含 M3/M4 AV1 硬解、Windows D3D11VA）、原生 10-bit `P010` HDR10 输出、自定义偶数分辨率、**局域网与远程（Tailscale）双码率自动切换**，以及 6 行实时性能浮层（FPS、帧队列、硬/软解、实时码率、RTT ± 抖动、丢帧率、RTP/FEC 包率与 Host/解码/渲染耗时）。
- **无线扩展副屏与热切换**：支持主显示器、物理副屏与无线扩展虚拟屏，串流中可实时调整分辨率、帧率与码率。
- **可选内置 Tailscale**：桌面端与移动端均内置用户态 Tailscale，无需安装系统版 Tailscale 客户端；同时也完全兼容局域网与外部 Tailscale。
- **锁屏直连解锁**：发起串流前自动唤醒休眠屏幕并直接串流 Windows / macOS 锁屏界面，通过客户端键盘即可直接输入密码解锁。
- **双向文件传输**：复用已配对设备证书，通过证书固定的 HTTPS 浏览主机目录并双向收发文件。
- **统一诊断日志与双语主题**：内置脱敏轮转日志查看与导出（`desktop`、`player`、`tsnet`、`sunshine`），支持中英文与浅色/深色主题。

---

## 公网下通过 Tailscale 实现 P2P（直连）的条件与限制

内置 Tailscale 可以让你在不暴露 Sunshine 串流与管理端口的前提下跨公网远程串流。但要稳定跑出低延迟的 **P2P 直连（`DIRECT`）**（避免回落到延迟高、带宽窄的 **DERP 中继**），需要满足以下网络条件并注意带宽限制：

### 1. NAT 打洞与直连（`DIRECT`）条件
- **至少有一端不能处于严格对称型 NAT（Symmetric NAT）**，且网络未封禁出站 UDP。
  - 如果**两端同时**处于严格对称 NAT 或阻断 UDP 的企业防火墙下（例如公司严格限制 Wi-Fi + 手机蜂窝 CGNAT），打洞会失败并自动回落到 Tailscale **DERP 中继**，延迟显著上升且带宽受限（通常仅够 **5–15 Mbps**）。
- **主机端路由器推荐配置（显著提升手机蜂窝/公司网直连率）**：
  - 在主机所在家用路由器上开启 **UPnP / NAT-PMP**，**或者**给主机手动做一条 **`UDP 41642–41649`** 的端口转发（Port Forwarding）。
  - SideLantern 桌面端 `side-lantern-tsnet` 默认避开官方 Tailscale 的 `41641` 端口，顺序选用 **`UDP 41642–41649`** 内的首个空闲端口（通常为 `41642`）。放行这个小端口段后，外部客户端（包括 4G/5G 蜂窝）打洞直连成功率会大幅提升。
  - 若路由器支持 NAT 类型设置，优先选择 **Full Cone NAT（NAT1）**。
- **主机防火墙放行**：
  - Windows 安装包会自动为 `side-lantern-tsnet.exe` 创建入站放行规则 `SideLantern-Tsnet-In-UDP`（`UDP 41642–41649`）。如安装了第三方安全软件或处于企业内网，请同步放行该 UDP 端口段。
  - 为支持局域网主机发现，Windows 安装包还会为 `SideLantern.exe` 创建入站规则 `SideLantern-Desktop-In-UDP-5353`（`UDP 5353`，仅限域/专用网络与本地子网），并添加公用网络配置文件的显式阻止规则，以避免首次启动时弹出 Windows 防火墙提示；公用网络下不会放行局域网发现流量。
- **账号、建连切换与界面状态徽章**：
  - 两端需登录同一 Tailscale 账号（或通过 ACL 放行互通）。刚建连时可能先经 DERP 握手，几秒内打洞成功后会自动升级为 `DIRECT`。
  - 桌面端界面会实时显示链路状态徽章——**`直连 (IPv6)`**、**`直连 (IPv4)`** 或 **`DERP 中继`**（英文界面对应 **`Direct (IPv6)`** / **`Direct (IPv4)`** / **`DERP Relay`**），一眼即可确认当前是走公网 IPv6 直连、IPv4 打洞直连还是回落到了 DERP 中继。

### 2. 无公网 IPv4 时的公网 IPv6 P2P 直连
- **没有公网 IPv4 也能稳定实现 P2P 直连**：如今大多数家用宽带与 4G/5G 手机蜂窝网络都会默认下发原生的**公网 IPv6 单播地址**，且不存在运营商级对称 NAT（CGNAT）。
- 即使两端 IPv4 都位于运营商 CGNAT 之后，只要在家庭光猫/路由器上开启 **IPv6**（并避免路由器 IPv6 防火墙拦截 UDP 打洞或放行 `UDP 41642–41649`），通常就能直接建立 **`直连 (IPv6)`**（`Direct (IPv6)`）低延迟 P2P 通道。
- 若公司或校园网络具备 IPv6 或 NAT66 出口且未封禁出站 UDP，同样通常可以打通手机 4G/5G 的原生公网 IPv6 地址，实现 **`直连 (IPv6)`**，绕开 IPv4 NAT 限制（但若同时遇到对称型 NAT66 与严格拦截入站的蜂窝 IPv6 防火墙，仍可能回落到 DERP 中继）。
- **如何确认**：查看 SideLantern 的 Tailscale 状态摘要或远程设备卡片徽章——走通 IPv6 直连后会直接显示 **`直连 (IPv6)`**（同时 `tsnet.log` 会记录 `mode=direct family=ipv6`）。

### 3. 公网宽带上行带宽与码率限制
- **跨公网串流的真正瓶颈是「主机（被控端）家里宽带的公网上行带宽」**，而不是主机下行带宽或客户端下载带宽。
- Sunshine 串流会在目标视频码率之上叠加约 **20% 的 FEC 纠错冗余包** 以及 **WireGuard / UDP / IP 封装开销**（实际物理上行线速约为设定码率的 **1.25 倍**）。例如设定 `80 Mbps` 时，实际需要约 `100 Mbps` 的物理上行带宽。
- 一旦超过主机宽带的上行上限，就会触发运营商光猫/BRAS 的周期性限速丢包（常见 100 ms 令牌桶），即便 Ping 延迟只有几毫秒，也会出现视频帧凑不齐包卡死、音频周期性断续的现象。
- **远程（Tailscale）安全码率参考公式：`主机实测公网上行带宽 × 70%`**：
  - 主机上行 **30 Mbps** → 建议设 **18–22 Mbps**
  - 主机上行 **50 Mbps** → 建议设 **30–35 Mbps**
  - 主机上行 **100 Mbps** → 建议设 **65–75 Mbps**
  - 回落 **DERP 中继** 时 → 建议降到 **5–15 Mbps**
- **实用建议**：桌面端已在 **客户端设置** 中拆分为「局域网码率」与「远程（Tailscale）码率」，系统会按路由自动切换，无需来回手动修改；公网受限码率下强烈建议优先使用 **AV1** 或 **HEVC** 硬件编解码，同等码率下清晰度远高于 H.264。

---

## 快速开始

请带子模块完整克隆仓库（主机引擎、播放器、iOS 与 Android 均依赖对应子模块）：

```bash
git clone --recursive https://github.com/Xu-Perry/SideLantern.git
```

- **桌面端与播放器开发**：见 [desktop/README.md](desktop/README.md)
- **Windows 安装包构建**：见 [desktop/installer/README.md](desktop/installer/README.md)
- **macOS 应用与 DMG 构建**：见 [desktop/installer/macos/README.md](desktop/installer/macos/README.md)
- **iOS / iPadOS 客户端**：用 Xcode 打开 `clients/ios/Moonlight.xcodeproj`（详见 [clients/ios/README.md](clients/ios/README.md)，首次编译会自动拉取 `TsnetMobile.xcframework`）
- **Android 客户端**：用 Android Studio 打开 `clients/android/` 或运行 `cd clients/android && ./gradlew assembleNonRootDebug`（详见 [clients/android/README.md](clients/android/README.md)）
- **移动端 `tsnet` 库**：位于 `desktop/native/tsnet-mobile/`，执行 `./build.sh [ios|android|all]` 构建；预编译产物发布在 [GitHub Releases](https://github.com/Xu-Perry/SideLantern/releases)

> 安装版默认使用与原版 Sunshine 相同的串流端口（`47984–48010`）；连接 SideLantern 前请先停止已运行的原版 Sunshine 服务。

---

## 参与贡献

欢迎提交 Pull Request、反馈或修复问题、完善文档、参与中英文本地化及跨平台测试。仓库结构、各模块构建与测试命令、兼容性准则以及 PR 规范请查阅 [CONTRIBUTING.zh-CN.md](CONTRIBUTING.zh-CN.md)（[English](CONTRIBUTING.md)）。

---

## 上游与协议

基于 [LizardByte/Sunshine](https://github.com/LizardByte/Sunshine)、[moonlight-stream/moonlight-ios](https://github.com/moonlight-stream/moonlight-ios) 与 [moonlight-stream/moonlight-android](https://github.com/moonlight-stream/moonlight-android) 开发，遵循 **GNU General Public License v3.0** 协议，详见 [LICENSE](LICENSE)。
