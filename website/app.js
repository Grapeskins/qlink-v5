(function () {
  const release = window.SIDELANTERN_RELEASE;
  if (!release) return;

  const prefersReducedMotion =
    window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches;

  const I18N = {
    zh: {
      pageTitle: "SideLantern — 低延迟远程桌面、游戏串流与无线副屏",
      navFeatures: "核心特性",
      navDownload: "下载安装",
      navQuickstart: "快速上手",
      navFaq: "常见问题",
      navSponsor: "赞赏支持",
      navDownloadCta: "立即下载",
      heroPill: "{version} · 开源免费 · GPLv3",
      heroTitlePrefix: "把每一块屏幕，连成你的",
      heroTitleAccent: "低延迟工作台",
      heroSubtitle:
        "面向 Windows、macOS、iOS / iPadOS 与 Android / Android TV 的一体化远程桌面、游戏串流与无线扩展副屏套件。单应用双角色，内置远程组网与跨端麦克风透传，开箱即连。",
      heroPrimaryFallback: "立即下载 SideLantern",
      heroPrimaryDetected: "下载 {platform} 版",
      heroSecondary: "查看全端下载",
      heroMeta1: "兼容原版 Moonlight",
      heroMeta2: "4K 高刷 · 10-bit HDR10 · AV1 硬解",
      heroMeta3: "内置用户态 Tailscale 远程直连",
      heroMeta4: "跨端麦克风语音透传",
      topoHostTitle: "Windows / macOS 主机",
      topoHostSub: "原生硬编 · 虚拟扩展屏 · 虚拟麦克风 · 锁屏唤醒",
      topoBadge: "LAN / P2P 加密直连",
      topoClientTitle: "全端低延迟接收",
      topoClientSub: "macOS · Windows · iOS / iPadOS · Android\u00a0/\u00a0TV",
      sc1Route: "外出 / 5G 远程",
      sc1Title: "电脑留家里，随时远程连回去",
      sc1Desc: "全端内置用户态 Tailscale，免公网 IPv4 即可优先尝试 P2P 直连，自动按局域网/远程切换两套码率。",
      sc2Route: "iPad / 平板 / 笔记本",
      sc2Title: "一键开启无线扩展副屏",
      sc2Desc: "Windows 内置 MttVDD 虚拟屏，macOS 支持原生虚拟屏；按需扩展独立桌面并自动匹配分辨率、帧率与 HDR，断开后还原原有布局。",
      sc3Route: "Windows ↔ macOS 互连",
      sc3Title: "单应用主控 + 被控双角色",
      sc3Desc: "一个桌面安装包同时充当被控主机与 SDL3 原生客户端，支持休眠唤醒与锁屏界面直接串流解锁。",
      eyebrowFeatures: "核心能力",
      featuresTitle: "把串流、副屏、语音与远程组网装进一个顺手的工具里",
      featuresDesc:
        "基于 Sunshine 与 Moonlight 开源生态深度打磨，去掉繁琐配置，专注画质、低延迟和跨端一致性。",
      f1Title: "内置远程直连，免公网 IP",
      f1Desc:
        "桌面端与移动端均内置用户态 Tailscale，无需额外装系统客户端；支持 IPv4 打洞与原生 IPv6 P2P 直连，局域网/远程双码率自动切换。",
      f1Scope: "适用：Windows / macOS / iOS / Android / TV",
      f2Title: "开箱即用的无线扩展副屏",
      f2Desc:
        "Windows 安装器可选无损内置 MttVDD 虚拟显示器，macOS 支持原生虚拟屏，支持自动匹配客户端分辨率、刷新率与 HDR；一键把 iPad、平板或闲置电脑变成无线副屏。",
      f2Scope: "适用：Windows / macOS 主机",
      f3Title: "纯 C++ SDL3 硬解播放器",
      f3Desc:
        "无 Qt 轻量客户端，支持 VideoToolbox（含 M3/M4 AV1 硬解）与 D3D11VA 硬解、原生 10-bit P010 HDR10 输出及实时 6 行性能浮层。",
      f3Scope: "适用：Windows / macOS 客户端",
      f4Title: "单应用双角色与锁屏直连",
      f4Desc:
        "Windows 和 macOS 一个安装包同时提供主机服务与客户端；发起串流前自动唤醒休眠屏幕，可直接串流锁屏界面输入密码解锁。",
      f4Scope: "适用：Windows / macOS",
      f5Title: "加密双向文件传输",
      f5Desc:
        "移动端连接 Windows 主机时，复用已配对设备证书，通过证书固定的 HTTPS 通道浏览主机目录并双向收发文件。",
      f5Scope: "当前支持：Windows 主机 ↔ iOS / Android 客户端",
      f6Title: "开放生态，兼容原版 Moonlight",
      f6Desc:
        "主机端完全兼容原版 Moonlight 客户端配对与串流；支持在设置中自定义主机基准端口，与原版 Sunshine 同机共存。",
      f6Scope: "适用：Windows / macOS 主机",
      micBadge: "全新特性",
      micTitle: "跨端麦克风透传与远程语音输入",
      micDesc:
        "串流时可直接通过桌面端、iOS / iPadOS 或 Android 设备麦克风向远端主机实时说话——无论是调用 Orca 等 AI 语音输入、发送语音消息、参加线上会议还是游戏内开麦语音，都能随开随用。",
      micScope: "全端客户端 ↔ macOS / Windows 主机",
      micPoint1Title: "按需自动唤醒，保真蓝牙音质",
      micPoint1Desc:
        "检测到主机端应用开始录音时自动启用客户端麦克风，录音结束后自动释放，闲置期间完整保留 AirPods 等蓝牙耳机的 A2DP 立体声音质。",
      micPoint2Title: "macOS & Windows 原生主机支持",
      micPoint2Desc:
        "macOS 提供已公证的纯输入 CoreAudio 虚拟麦克风（支持一键安装）；Windows 自动复用 Steam Streaming Microphone 并完成采样格式归一化。",
      micPoint3Title: "复用 mTLS 加密通道，开箱即用",
      micPoint3Desc:
        "直接走现有 LAN / Tailscale / EasyTier mTLS 加密隧道传输，零额外端口；采用 Opus 48 kHz 语音编码，并支持回声消除（AEC）与自动避让降音。",
      tvBadge: "TV 适配",
      tvTitle: "Android TV 客厅大屏体验",
      tvDesc:
        "同一安装包即可部署到电视与盒子：配备原生 Android TV 桌面横幅、高对比度方向键焦点环与卡片抬升反馈，并保留返回页面后的焦点位置；串流中可通过遥控器返回 / 菜单键或手柄 L1+R1+Start+Select 唤出精简单列侧栏。",
      tvScope: "Android / Android TV 共用 APK",
      eyebrowDownload: "全端下载",
      downloadTitle: "选择你的设备，几分钟开始串流",
      downloadDesc: "当前最新预发布版本：{version}（{date}）。开源免费，全端互通，Android 与 Android TV 共用同一 APK。",
      dlAndroidName: "Android / TV",
      dlAndroidTvBadge: "手机与电视通用",
      dlAndroidTvNote: "适配 Android TV：原生桌面横幅、高对比度遥控器焦点，支持返回 / 菜单键或手柄 L1+R1+Start+Select 唤出精简侧栏",
      recTag: "当前推荐",
      btnDownload: "下载安装包",
      btnTestflight: "通过 TestFlight 安装",
      matrixColFeature: "功能支持一览",
      matrixHost: "被控主机端",
      matrixClient: "主控客户端",
      matrixTailscale: "内置 Tailscale 远程直连",
      matrixVdd: "虚拟扩展副屏（主机）",
      matrixMic: "跨端麦克风透传",
      matrixFiles: "双向文件传输",
      matrixMoonlight: "兼容原版 Moonlight",
      mYes: "支持",
      mMicDesktop: "主机 + 客户端",
      mMicClient: "客户端",
      mFilesWin: "服务端（对移动端）",
      mFilesMobile: "客户端（连 Windows 主机）",
      mNone: "暂未支持",
      mDash: "—",
      dlFooterText: "所有安装包均在 GitHub Releases 公开构建并附带 SHA-256 校验值。",
      dlFooterChecksums: "查看 SHA256SUMS.txt",
      dlFooterAllReleases: "历史版本与更新日志",
      eyebrowQuickstart: "快速上手",
      quickstartTitle: "三步完成首次连接",
      s1Title: "安装并启动主机端",
      s1Desc: "在被控的 Windows 或 macOS 电脑上安装 SideLantern 并启动，主机服务与防火墙规则自动就绪。",
      s2Title: "局域网自动发现，或开启远程访问",
      s2Desc: "同 Wi-Fi 下客户端自动扫描主机；需要跨公网远程时，在两端登录同一 Tailscale 账号即可直连。",
      s3Title: "输入 PIN 配对，一键进入桌面或副屏",
      s3Desc: "主机端弹窗确认配对后，随时选择主显示器、物理副屏或无线扩展屏开始低延迟串流。",
      eyebrowFaq: "常见问题",
      faqTitle: "使用前你可能关心的几个问题",
      q1: "家里没有公网 IPv4，能在外面用 5G 远程连回家吗？",
      a1: "可以。在两端开启内置 Tailscale 后，优先尝试 NAT 打洞与原生公网 IPv6 直连（无需公网 IPv4）。在家庭路由器开启 UPnP，或转发 <code>UDP 41642–41649</code> 端口，可进一步提升手机 5G 下的 P2P 直连成功率。",
      q2: "已经装了原版 Sunshine 或 Moonlight，会冲突吗？",
      a2: "SideLantern 主机端完全兼容原版 Moonlight 客户端。如需与原版 Sunshine 同机共存，只需在桌面端「主机设置」中一键切换共存基准端口（如 <code>48989</code>），移动端与桌面端会自动发现新端口。",
      q3: "文件传输目前支持哪些设备？",
      a3: "当前仅支持 <strong>iOS / iPadOS 或 Android 客户端连接 Windows 主机</strong> 进行双向文件浏览与收发；macOS 主机端与桌面客户端暂未开放文件传输功能。",
      q4: "各端最低系统版本要求是什么？",
      a4: "Windows 需 <code>Windows 10 / 11 (x64)</code>；macOS 需 <code>macOS 15.0+ (Apple Silicon)</code>；iOS / iPadOS 需 <code>15.0+</code>；Android / Android TV 需 <code>5.0+</code>。",
      q5: "画面会经过第三方服务器中转吗？",
      a5: "不会。局域网与 P2P 远程直连场景下，音视频流与文件传输完全在你的设备之间点对点加密直连；仅在两端均被严格防火墙拦截无法打洞时，才会经 Tailscale DERP 加密中继转发。",
      q6: "跨端麦克风透传需要额外开端口，或影响 AirPods 音质吗？",
      a6: "不需要额外端口。麦克风音频流采用 <code>Opus 48 kHz</code> 编码，直接复用现有的 mTLS 加密连接（支持 LAN / Tailscale / EasyTier）传输，并内置回声消除（AEC）与自动避让。客户端仅在主机应用实际开始录音时按需激活麦克风，录音结束后自动释放，因此闲置或纯观影/游戏时可继续保持 AirPods 等蓝牙耳机的 A2DP 高音质立体声播放。主机端在 macOS 上提供一键安装的已公证纯输入 CoreAudio 虚拟麦克风，在 Windows 上则自动复用 Steam Streaming Microphone。",
      eyebrowSponsor: "赞赏支持",
      sponsorTitle: "如果 SideLantern 帮到了你，欢迎请作者喝杯咖啡",
      sponsorDesc: "SideLantern 坚持开源免费，覆盖 Windows、macOS、iOS / iPadOS 与 Android / TV 全端持续打磨。你的每一份鼓励都会化作继续折腾低延迟串流与贡献 Token 的动力。",
      sponsorNote: "说明：赞赏完全出于自愿无偿鼓励，不附带任何付费功能、授权许可或额外服务承诺；所有功能对全部用户永久开放。",
      sponsorQrLabel: "微信扫一扫 · 赞赏码",
      sponsorQrSub: "“感谢老板贡献 token”",
      footerNote: "基于 Sunshine 与 Moonlight 开源项目构建 · 遵循 GNU GPLv3 协议",
      footerSponsor: "赞赏支持",
      footerGithub: "GitHub 仓库",
      footerReleases: "版本发布",
      footerLicense: "GPLv3 协议"
    },
    en: {
      pageTitle: "SideLantern — Low-Latency Remote Desktop, Game Streaming & Wireless Display",
      navFeatures: "Features",
      navDownload: "Download",
      navQuickstart: "Quick Start",
      navFaq: "FAQ",
      navSponsor: "Sponsor",
      navDownloadCta: "Download",
      heroPill: "{version} · Open Source · GPLv3",
      heroTitlePrefix: "Turn every screen into your ",
      heroTitleAccent: "low-latency workspace",
      heroSubtitle:
        "An all-in-one remote desktop, game streaming, and wireless extended display suite for Windows, macOS, iOS / iPadOS, and Android / Android TV — with built-in remote mesh networking and cross-platform mic forwarding.",
      heroPrimaryFallback: "Download SideLantern",
      heroPrimaryDetected: "Download for {platform}",
      heroSecondary: "All Platforms",
      heroMeta1: "Moonlight-compatible",
      heroMeta2: "4K High-Refresh · 10-bit HDR10 · AV1",
      heroMeta3: "Built-in Tailscale P2P",
      heroMeta4: "Cross-Platform Mic",
      topoHostTitle: "Windows / macOS Host",
      topoHostSub: "HW Encode · Virtual Display · Virtual Mic · Wake",
      topoBadge: "Encrypted LAN / P2P",
      topoClientTitle: "Low-Latency Clients",
      topoClientSub: "macOS · Windows · iOS / iPadOS · Android\u00a0/\u00a0TV",
      sc1Route: "Remote / 5G",
      sc1Title: "Leave your workstation at home, stream anywhere",
      sc1Desc: "Built-in user-space Tailscale across all platforms establishes P2P links without public IPv4 and switches LAN/remote bitrates automatically.",
      sc2Route: "iPad / Tablet / Laptop",
      sc2Title: "One-tap wireless extended display",
      sc2Desc: "Bundled MttVDD virtual display on Windows and native virtual display on macOS — auto-match resolution, FPS, and HDR on demand and restore cleanly on exit.",
      sc3Route: "Windows ↔ macOS",
      sc3Title: "One desktop app for both Host & Client",
      sc3Desc: "A single installer runs both the streaming host engine and the pure C++ SDL3 player, with display wake and direct lock-screen unlock.",
      eyebrowFeatures: "Capabilities",
      featuresTitle: "Streaming, virtual displays, voice input, and remote networking in one cohesive app",
      featuresDesc:
        "Built on the open-source Sunshine and Moonlight ecosystem, refined for effortless setup, crisp image quality, and cross-platform consistency.",
      f1Title: "Built-in Remote P2P, No Public IP Needed",
      f1Desc:
        "Embedded user-space Tailscale across desktop and mobile — no separate VPN client required. Supports IPv4 hole-punching, native IPv6 direct P2P, and automatic LAN/remote dual bitrates.",
      f1Scope: "Platforms: Windows / macOS / iOS / Android / TV",
      f2Title: "Out-of-the-Box Wireless Extended Display",
      f2Desc:
        "Optional bundled MttVDD virtual display on Windows and native virtual display on macOS with automatic client resolution, refresh rate, and HDR matching — turn your iPad, tablet, or spare laptop into a wireless second monitor.",
      f2Scope: "Platforms: Windows / macOS Host",
      f3Title: "Pure C++ SDL3 Hardware Player",
      f3Desc:
        "Lightweight Qt-free desktop player with VideoToolbox (including M3/M4 AV1) and D3D11VA hardware decoding, native 10-bit P010 HDR10, and a 6-line live telemetry HUD.",
      f3Scope: "Platforms: Windows / macOS Client",
      f4Title: "Dual-Role Desktop & Lock-Screen Unlock",
      f4Desc:
        "One Windows or macOS installer covers both hosting and controlling remote machines, waking sleeping displays automatically to unlock right from the lock screen.",
      f4Scope: "Platforms: Windows / macOS",
      f5Title: "Encrypted Bidirectional File Transfer",
      f5Desc:
        "When connecting to a Windows host from mobile, reuses paired device certificates over certificate-pinned HTTPS to browse folders and send or receive files.",
      f5Scope: "Supported: Windows Host ↔ iOS / Android Client",
      f6Title: "Open & Moonlight-Compatible",
      f6Desc:
        "Standard Moonlight clients pair and stream seamlessly. Customize the host base port in settings to coexist side-by-side with upstream Sunshine.",
      f6Scope: "Platforms: Windows / macOS Host",
      micBadge: "New",
      micTitle: "Cross-Platform Mic Forwarding & Remote Voice Input",
      micDesc:
        "Speak directly into host apps during a stream from Desktop, iOS / iPadOS, or Android clients — ideal for AI voice input like Orca, voice messages, meetings, and in-game voice chat.",
      micScope: "All Clients ↔ macOS / Windows Host",
      micPoint1Title: "On-Demand Trigger, Preserved A2DP",
      micPoint1Desc:
        "Automatically activates the client mic when a host app starts recording and releases it afterward — keeping AirPods and Bluetooth A2DP stereo quality intact when idle.",
      micPoint2Title: "macOS & Windows Host Ready",
      micPoint2Desc:
        "One-click notarized input-only CoreAudio virtual mic on macOS; automatic Steam Streaming Microphone reuse and format normalization on Windows.",
      micPoint3Title: "Zero Extra Ports, Encrypted Everywhere",
      micPoint3Desc:
        "Travels over the existing encrypted mTLS tunnel (LAN / Tailscale / EasyTier) with Opus 48 kHz voice encoding, echo cancellation (AEC), and auto-ducking.",
      tvBadge: "TV Ready",
      tvTitle: "Built for Android TV & Living Rooms",
      tvDesc:
        "Install the same APK on Android TV devices for a native Leanback launcher banner, high-contrast D-pad focus rings with card elevation and preserved focus, plus a streamlined single-column sidebar via TV remote Back/Menu or gamepad L1+R1+Start+Select.",
      tvScope: "Single APK for Phone, Tablet & TV",
      eyebrowDownload: "Download",
      downloadTitle: "Pick your platform and start streaming in minutes",
      downloadDesc: "Latest pre-release: {version} ({date}). Free, open source, and synced across all platforms — one APK covers Android & Android TV.",
      dlAndroidName: "Android / TV",
      dlAndroidTvBadge: "Phone & TV",
      dlAndroidTvNote: "Android TV ready: Leanback banner, high-contrast D-pad focus, and quick sidebar via remote Back/Menu or gamepad L1+R1+Start+Select",
      recTag: "Recommended",
      btnDownload: "Download",
      btnTestflight: "Install via TestFlight",
      matrixColFeature: "Platform Capability Matrix",
      matrixHost: "Streaming Host",
      matrixClient: "Streaming Client",
      matrixTailscale: "Built-in Tailscale P2P",
      matrixVdd: "Virtual Extended Display (Host)",
      matrixMic: "Cross-Platform Mic Forwarding",
      matrixFiles: "Bidirectional File Transfer",
      matrixMoonlight: "Moonlight Compatibility",
      mYes: "Supported",
      mMicDesktop: "Host & Client",
      mMicClient: "Client",
      mFilesWin: "Host Server (for mobile)",
      mFilesMobile: "Client (to Windows host)",
      mNone: "Not yet",
      mDash: "—",
      dlFooterText: "All binaries are published on GitHub Releases with verifiable SHA-256 checksums.",
      dlFooterChecksums: "View SHA256SUMS.txt",
      dlFooterAllReleases: "All Releases & Changelog",
      eyebrowQuickstart: "Quick Start",
      quickstartTitle: "Connected in three simple steps",
      s1Title: "Install & launch on your host PC or Mac",
      s1Desc: "Run the Windows or macOS installer. The host engine, firewall rules, and optional virtual display are configured automatically.",
      s2Title: "Auto-discover on LAN or sign in for remote P2P",
      s2Desc: "Devices on the same Wi-Fi appear automatically via mDNS. For remote access anywhere, sign into the same Tailscale account on both ends.",
      s3Title: "Pair with PIN and stream desktop or extended display",
      s3Desc: "Approve the host pairing prompt once, then launch your primary screen, physical monitor, or wireless virtual display anytime.",
      eyebrowFaq: "FAQ",
      faqTitle: "Common questions",
      q1: "Can I stream over 5G without a public IPv4 address?",
      a1: "Yes. With built-in Tailscale enabled, SideLantern establishes P2P direct links via NAT traversal or native IPv6. Enabling UPnP or forwarding <code>UDP 41642–41649</code> on your home router further improves cellular direct-connection rates.",
      q2: "Will it conflict with upstream Sunshine or Moonlight?",
      a2: "SideLantern hosts work seamlessly with standard Moonlight clients. To run alongside upstream Sunshine on the same machine, switch to a custom host base port (e.g. <code>48989</code>) in Host Settings — clients discover it automatically.",
      q3: "Which platforms support file transfer?",
      a3: "File transfer currently works between <strong>iOS / iPadOS or Android clients and a Windows host</strong>. macOS hosts and desktop clients do not include file transfer yet.",
      q4: "What are the minimum OS requirements?",
      a4: "Windows: <code>Windows 10 / 11 (x64)</code>; macOS: <code>macOS 15.0+ (Apple Silicon)</code>; iOS / iPadOS: <code>15.0+</code>; Android / Android TV: <code>5.0+</code>.",
      q5: "Does my video stream go through a central server?",
      a5: "No. LAN and direct P2P streams stay encrypted end-to-end between your own devices. Encrypted Tailscale DERP relays are used only as a fallback when strict firewalls block direct UDP.",
      q6: "Does cross-platform mic forwarding require extra ports or degrade AirPods audio?",
      a6: "No extra ports are needed. Voice audio is encoded with <code>Opus 48 kHz</code> and carried over your existing encrypted mTLS tunnel (LAN / Tailscale / EasyTier), with built-in AEC and auto-ducking. On-demand triggering captures the client mic only while a host app is actively recording and releases it immediately afterward, preserving A2DP stereo quality on AirPods and Bluetooth headphones when idle. Hosts use a one-click notarized input-only CoreAudio virtual mic on macOS, or automatically reuse the Steam Streaming Microphone on Windows.",
      eyebrowSponsor: "Sponsor",
      sponsorTitle: "Enjoying SideLantern? Buy the author a coffee",
      sponsorDesc: "SideLantern is free and open source across Windows, macOS, iOS / iPadOS, and Android / TV. Voluntary support helps keep development moving and fuels more low-latency improvements.",
      sponsorNote: "Note: Sponsorship is purely voluntary and carries no paid tiers, exclusive features, or service obligations — every feature remains free and open to everyone.",
      sponsorQrLabel: "WeChat Appreciation Code",
      sponsorQrSub: "Scan with WeChat to support",
      footerNote: "Built on open-source Sunshine & Moonlight · Licensed under GNU GPLv3",
      footerSponsor: "Sponsor",
      footerGithub: "GitHub",
      footerReleases: "Releases",
      footerLicense: "GPLv3 License"
    }
  };

  function detectPlatform() {
    const ua = navigator.userAgent || "";
    const platform = (navigator.userAgentData && navigator.userAgentData.platform) || navigator.platform || "";
    if (/android/i.test(ua)) return "android";
    if (/iphone|ipad|ipod/i.test(ua) || (/mac/i.test(platform) && navigator.maxTouchPoints > 1)) return "ios";
    if (/win/i.test(platform) || /windows/i.test(ua)) return "windows";
    if (/mac/i.test(platform) || /macintosh|mac os x/i.test(ua)) return "macos";
    return null;
  }

  function isDarkMode() {
    if (currentTheme === "dark") return true;
    if (currentTheme === "light") return false;
    return !!(window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches);
  }

  const detectedPlatform = detectPlatform();
  let currentLang = localStorage.getItem("sl_lang") || ((navigator.language || "zh").toLowerCase().startsWith("zh") ? "zh" : "en");
  let currentTheme = localStorage.getItem("sl_theme") || "system";

  function applyTheme(theme) {
    currentTheme = theme;
    const root = document.documentElement;
    if (theme === "light" || theme === "dark") {
      root.setAttribute("data-theme", theme);
      localStorage.setItem("sl_theme", theme);
    } else {
      root.removeAttribute("data-theme");
      localStorage.removeItem("sl_theme");
    }
    const dark = isDarkMode();
    const btn = document.getElementById("theme-toggle");
    if (btn) {
      btn.setAttribute("aria-label", dark ? "Switch to light theme" : "Switch to dark theme");
      btn.querySelector("use").setAttribute("href", dark ? "#i-sun" : "#i-moon");
    }
  }

  function t(key, vars) {
    let text = (I18N[currentLang] && I18N[currentLang][key]) || I18N.zh[key] || key;
    if (vars) {
      Object.keys(vars).forEach((k) => {
        text = text.replaceAll("{" + k + "}", vars[k]);
      });
    }
    return text;
  }

  function attachGlowCards(root) {
    if (prefersReducedMotion || window.matchMedia("(hover: none)").matches) return;
    (root || document).querySelectorAll(".glow-card").forEach((card) => {
      if (card.dataset.glowBound) return;
      card.dataset.glowBound = "1";
      card.addEventListener("pointermove", (e) => {
        const rect = card.getBoundingClientRect();
        const x = e.clientX - rect.left;
        const y = e.clientY - rect.top;
        card.style.setProperty("--mx", x + "px");
        card.style.setProperty("--my", y + "px");
        const rx = ((y / rect.height) - 0.5) * -5;
        const ry = ((x / rect.width) - 0.5) * 5;
        card.style.transform = `perspective(900px) rotateX(${rx.toFixed(2)}deg) rotateY(${ry.toFixed(2)}deg) translateY(-3px)`;
      });
      card.addEventListener("pointerleave", () => {
        card.style.transform = "";
      });
    });
  }

  let revealObserver = null;
  function observeReveals(root) {
    const items = (root || document).querySelectorAll(".reveal:not(.is-visible)");
    if (prefersReducedMotion || !("IntersectionObserver" in window)) {
      items.forEach((el) => el.classList.add("is-visible"));
      return;
    }
    if (!revealObserver) {
      revealObserver = new IntersectionObserver(
        (entries) => {
          entries.forEach((entry) => {
            if (entry.isIntersecting) {
              entry.target.classList.add("is-visible");
              revealObserver.unobserve(entry.target);
            }
          });
        },
        { threshold: 0.12, rootMargin: "0px 0px -36px 0px" }
      );
    }
    items.forEach((el) => revealObserver.observe(el));
  }

  function platformLabel(key) {
    if (key === "android") return t("dlAndroidName");
    return (release.platforms[key] && release.platforms[key].name) || key;
  }

  function renderDownloads() {
    const order = ["macos", "windows", "ios", "android"];
    const iconMap = {
      macos: "#i-apple",
      windows: "#i-windows",
      ios: "#i-phone",
      android: "#i-android"
    };
    const grid = document.getElementById("download-grid");
    grid.innerHTML = order
      .map((key, idx) => {
        const p = release.platforms[key];
        const isRec = detectedPlatform === key;
        const displayName = platformLabel(key);
        const rawBadge = currentLang === "zh" ? p.badgeZh : p.badgeEn;
        const badge =
          key === "android" && !/\bTV\b/i.test(rawBadge)
            ? `${rawBadge} · ${t("dlAndroidTvBadge")}`
            : rawBadge;
        const req = currentLang === "zh" ? p.requirementZh : p.requirementEn;
        const rawNote = currentLang === "zh" ? p.noteZh : p.noteEn;
        const trimmedNote = rawNote.replace(/[。.]+$/, "");
        const note =
          key === "android" && !/\bTV\b/i.test(rawNote)
            ? `${trimmedNote}${currentLang === "zh" ? "。" : ". "}${t("dlAndroidTvNote")}`
            : rawNote;
        const btnLabel = key === "ios" ? t("btnTestflight") : t("btnDownload");
        const secondary = p.secondaryUrl
          ? `<a class="dl-secondary-link" href="${p.secondaryUrl}" target="_blank" rel="noopener">${
              currentLang === "zh" ? p.secondaryLabelZh : p.secondaryLabelEn
            }</a>`
          : "";
        return `
      <article class="download-card glow-card reveal${isRec ? " recommended" : ""}" style="--delay:${idx * 70}ms">
        ${isRec ? `<span class="rec-tag">${t("recTag")}</span>` : ""}
        <div class="dl-head">
          <div class="dl-icon"><svg class="icon" aria-hidden="true"><use href="${iconMap[key]}"/></svg></div>
          <div>
            <div class="dl-name">${displayName}</div>
            <div class="dl-badge">${badge}</div>
          </div>
        </div>
        <p class="dl-note">${note}</p>
        <div class="dl-meta">
          <span>${req}</span>
          <span>${p.size}</span>
        </div>
        <div class="dl-actions">
          <a class="btn ${isRec ? "btn-primary" : "btn-secondary"}" href="${p.url}" target="_blank" rel="noopener">
            <svg class="icon" aria-hidden="true"><use href="#i-download"/></svg>
            <span>${btnLabel}</span>
          </a>
          ${secondary}
        </div>
      </article>`;
      })
      .join("");
    attachGlowCards(grid);
    observeReveals(grid);
  }

  function renderMatrix() {
    const yes = `<span class="m-yes">✓ ${t("mYes")}</span>`;
    const dash = `<span class="m-no">${t("mDash")}</span>`;
    const none = `<span class="m-no">${t("mNone")}</span>`;
    const rows = [
      [t("matrixHost"), yes, yes, dash, dash],
      [t("matrixClient"), yes, yes, yes, yes],
      [t("matrixTailscale"), yes, yes, yes, yes],
      [t("matrixVdd"), yes, yes, dash, dash],
      [
        t("matrixMic"),
        `<span class="m-yes">✓</span> <span class="m-note">${t("mMicDesktop")}</span>`,
        `<span class="m-yes">✓</span> <span class="m-note">${t("mMicDesktop")}</span>`,
        `<span class="m-yes">✓</span> <span class="m-note">${t("mMicClient")}</span>`,
        `<span class="m-yes">✓</span> <span class="m-note">${t("mMicClient")}</span>`
      ],
      [
        t("matrixFiles"),
        none,
        `<span class="m-yes">✓</span> <span class="m-note">${t("mFilesWin")}</span>`,
        `<span class="m-yes">✓</span> <span class="m-note">${t("mFilesMobile")}</span>`,
        `<span class="m-yes">✓</span> <span class="m-note">${t("mFilesMobile")}</span>`
      ],
      [t("matrixMoonlight"), yes, yes, yes, yes]
    ];
    document.getElementById("matrix-body").innerHTML = rows
      .map((r) => `<tr>${r.map((cell) => `<td>${cell}</td>`).join("")}</tr>`)
      .join("");
  }

  function applyLanguage(lang) {
    currentLang = lang;
    localStorage.setItem("sl_lang", lang);
    document.documentElement.lang = lang === "zh" ? "zh-CN" : "en";
    document.title = t("pageTitle");

    const vars = { version: release.version, date: release.releaseDate };
    document.querySelectorAll("[data-i18n]").forEach((el) => {
      el.textContent = t(el.dataset.i18n, vars);
    });
    document.querySelectorAll("[data-i18n-html]").forEach((el) => {
      el.innerHTML = t(el.dataset.i18nHtml, vars);
    });

    const primaryBtn = document.getElementById("hero-primary-btn");
    const primaryLabel = document.getElementById("hero-primary-label");
    if (detectedPlatform && release.platforms[detectedPlatform]) {
      const p = release.platforms[detectedPlatform];
      primaryBtn.href = p.url;
      primaryBtn.target = "_blank";
      primaryBtn.rel = "noopener";
      primaryLabel.textContent = t("heroPrimaryDetected", { platform: platformLabel(detectedPlatform) });
    } else {
      primaryBtn.href = "#download";
      primaryBtn.removeAttribute("target");
      primaryLabel.textContent = t("heroPrimaryFallback");
    }

    document.getElementById("lang-toggle").textContent = lang === "zh" ? "EN" : "中文";
    document.getElementById("checksums-link").href = release.checksumsUrl;
    document.getElementById("all-releases-link").href = release.allReleasesUrl;
    document.getElementById("header-github").href = release.repoUrl;
    document.getElementById("footer-github").href = release.repoUrl;
    document.getElementById("footer-releases").href = release.releasesUrl;
    document.getElementById("footer-license").href = release.repoUrl + "/blob/master/LICENSE";

    renderDownloads();
    renderMatrix();
  }

  /* Interactive Lantern Mesh Canvas */
  function initLanternCanvas() {
    if (prefersReducedMotion) return;
    const canvas = document.getElementById("lantern-canvas");
    const hero = document.querySelector(".hero");
    if (!canvas || !hero) return;
    const ctx = canvas.getContext("2d");
    if (!ctx) return;

    let width = 0;
    let height = 0;
    let dpr = 1;
    let nodes = [];
    let pulses = [];
    let pointer = { x: -9999, y: -9999, active: false };
    let running = true;
    let rafId = 0;

    function resize() {
      const rect = hero.getBoundingClientRect();
      width = Math.max(1, Math.floor(rect.width));
      height = Math.max(1, Math.floor(rect.height));
      dpr = Math.min(window.devicePixelRatio || 1, 2);
      canvas.width = Math.floor(width * dpr);
      canvas.height = Math.floor(height * dpr);
      ctx.setTransform(dpr, 0, 0, dpr, 0, 0);

      const targetCount = Math.max(18, Math.min(44, Math.floor((width * height) / 26000)));
      if (nodes.length !== targetCount) {
        nodes = Array.from({ length: targetCount }, (_, i) => ({
          x: Math.random() * width,
          y: Math.random() * height,
          vx: (Math.random() - 0.5) * 0.34,
          vy: (Math.random() - 0.5) * 0.34,
          r: i % 4 === 0 ? 2.6 : 1.7,
          lantern: i % 4 === 0,
          phase: Math.random() * Math.PI * 2
        }));
      }
    }

    hero.addEventListener("pointermove", (e) => {
      const rect = hero.getBoundingClientRect();
      pointer.x = e.clientX - rect.left;
      pointer.y = e.clientY - rect.top;
      pointer.active = true;
    });
    hero.addEventListener("pointerleave", () => {
      pointer.active = false;
    });

    if ("IntersectionObserver" in window) {
      new IntersectionObserver((entries) => {
        running = entries[0].isIntersecting;
        if (running && !rafId) rafId = requestAnimationFrame(frame);
      }).observe(hero);
    }

    window.addEventListener("resize", resize, { passive: true });
    resize();

    function frame(now) {
      if (!running) {
        rafId = 0;
        return;
      }
      ctx.clearRect(0, 0, width, height);
      const dark = isDarkMode();
      const accentRGB = dark ? "155, 213, 173" : "32, 98, 71";
      const lanternRGB = dark ? "255, 226, 158" : "216, 150, 38";
      const linkDist = width < 700 ? 120 : 168;

      if (pointer.active) {
        const g = ctx.createRadialGradient(pointer.x, pointer.y, 0, pointer.x, pointer.y, 210);
        g.addColorStop(0, `rgba(${lanternRGB}, ${dark ? 0.13 : 0.11})`);
        g.addColorStop(0.5, `rgba(${accentRGB}, ${dark ? 0.06 : 0.05})`);
        g.addColorStop(1, "rgba(0,0,0,0)");
        ctx.fillStyle = g;
        ctx.fillRect(0, 0, width, height);
      }

      for (let i = 0; i < nodes.length; i++) {
        const n = nodes[i];
        n.x += n.vx;
        n.y += n.vy;
        if (n.x < -10) n.x = width + 10;
        if (n.x > width + 10) n.x = -10;
        if (n.y < -10) n.y = height + 10;
        if (n.y > height + 10) n.y = -10;

        if (pointer.active) {
          const dx = pointer.x - n.x;
          const dy = pointer.y - n.y;
          const d = Math.hypot(dx, dy);
          if (d > 24 && d < 190) {
            n.x += (dx / d) * 0.22;
            n.y += (dy / d) * 0.22;
          }
        }
      }

      for (let i = 0; i < nodes.length; i++) {
        const a = nodes[i];
        for (let j = i + 1; j < nodes.length; j++) {
          const b = nodes[j];
          const dx = a.x - b.x;
          const dy = a.y - b.y;
          const dist = Math.hypot(dx, dy);
          if (dist < linkDist) {
            const alpha = (1 - dist / linkDist) * (dark ? 0.22 : 0.16);
            ctx.strokeStyle = `rgba(${accentRGB}, ${alpha.toFixed(3)})`;
            ctx.lineWidth = 1;
            ctx.beginPath();
            ctx.moveTo(a.x, a.y);
            ctx.lineTo(b.x, b.y);
            ctx.stroke();

            if (pulses.length < 7 && Math.random() < 0.0012) {
              pulses.push({ a, b, t: 0, speed: 0.014 + Math.random() * 0.014, gold: a.lantern || b.lantern });
            }
          }
        }
      }

      for (let i = pulses.length - 1; i >= 0; i--) {
        const p = pulses[i];
        p.t += p.speed;
        if (p.t >= 1) {
          pulses.splice(i, 1);
          continue;
        }
        const px = p.a.x + (p.b.x - p.a.x) * p.t;
        const py = p.a.y + (p.b.y - p.a.y) * p.t;
        const rgb = p.gold ? lanternRGB : accentRGB;
        ctx.fillStyle = `rgba(${rgb}, ${dark ? 0.92 : 0.8})`;
        ctx.beginPath();
        ctx.arc(px, py, 2.3, 0, Math.PI * 2);
        ctx.fill();
      }

      for (let i = 0; i < nodes.length; i++) {
        const n = nodes[i];
        const glow = 0.55 + 0.45 * Math.sin(now * 0.002 + n.phase);
        const rgb = n.lantern ? lanternRGB : accentRGB;
        if (n.lantern) {
          ctx.fillStyle = `rgba(${lanternRGB}, ${(glow * (dark ? 0.2 : 0.18)).toFixed(3)})`;
          ctx.beginPath();
          ctx.arc(n.x, n.y, n.r * 3.4, 0, Math.PI * 2);
          ctx.fill();
        }
        ctx.fillStyle = `rgba(${rgb}, ${(0.45 + glow * 0.45).toFixed(3)})`;
        ctx.beginPath();
        ctx.arc(n.x, n.y, n.r, 0, Math.PI * 2);
        ctx.fill();
      }

      rafId = requestAnimationFrame(frame);
    }

    rafId = requestAnimationFrame(frame);
  }

  /* Scroll Progress Bar & Active Nav Link */
  function initScrollEffects() {
    const bar = document.getElementById("scroll-progress");
    const navLinks = Array.from(document.querySelectorAll(".header-nav a[href^='#']"));
    const sections = navLinks
      .map((a) => ({ a, el: document.querySelector(a.getAttribute("href")) }))
      .filter((item) => item.el);

    function onScroll() {
      const max = document.documentElement.scrollHeight - window.innerHeight;
      const ratio = max > 0 ? Math.min(1, Math.max(0, window.scrollY / max)) : 0;
      if (bar) bar.style.transform = `scaleX(${ratio.toFixed(4)})`;

      const marker = window.scrollY + 140;
      let active = null;
      for (const s of sections) {
        if (s.el.offsetTop <= marker) active = s.a;
      }
      navLinks.forEach((a) => a.classList.toggle("active", a === active));
    }

    window.addEventListener("scroll", onScroll, { passive: true });
    onScroll();
  }

  document.getElementById("lang-toggle").addEventListener("click", () => {
    applyLanguage(currentLang === "zh" ? "en" : "zh");
  });

  document.getElementById("theme-toggle").addEventListener("click", () => {
    applyTheme(isDarkMode() ? "light" : "dark");
  });

  applyTheme(currentTheme);
  applyLanguage(currentLang);
  attachGlowCards(document);
  observeReveals(document);
  initLanternCanvas();
  initScrollEffects();
})();
