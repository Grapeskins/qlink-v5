// SideLantern release metadata.
// Update this single file on new releases, or swap URLs to a Cloudflare R2 custom domain
// (e.g. "https://dl.yourdomain.com/v0.0.4-rc.1/...") for faster mainland China downloads.
window.SIDELANTERN_RELEASE = {
  version: "v0.0.4-rc.8",
  releaseDate: "2026-12-19",
  repoUrl: "https://github.com/Xu-Perry/SideLantern",
  releasesUrl: "https://github.com/Xu-Perry/SideLantern/releases/tag/v0.0.4-rc.8",
  allReleasesUrl: "https://github.com/Xu-Perry/SideLantern/releases",
  checksumsUrl: "https://github.com/Xu-Perry/SideLantern/releases/download/v0.0.4-rc.8/SHA256SUMS.txt",
  platforms: {
    macos: {
      id: "macos",
      name: "macOS",
      badgeZh: "Apple Silicon · 已公证",
      badgeEn: "Apple Silicon · Notarized",
      requirementZh: "macOS 15.0+ (arm64)",
      requirementEn: "macOS 15.0+ (arm64)",
      filename: "SideLantern-0.0.4-rc.8-arm64.dmg",
      size: "188 MB",
      url: "https://github.com/Xu-Perry/SideLantern/releases/download/v0.0.4-rc.8/SideLantern-0.0.4-rc.8-arm64.dmg",
      noteZh: "主控 + 被控双角色，含原生虚拟屏、双向剪贴板同步、SDL3 硬解播放器与内置 Tailscale / EasyTier",
      noteEn: "Dual-role host & client with native virtual display, bidirectional clipboard sync, SDL3 player & built-in Tailscale / EasyTier"
    },
    windows: {
      id: "windows",
      name: "Windows",
      badgeZh: "64 位安装包 · x64",
      badgeEn: "64-bit Installer · x64",
      requirementZh: "Windows 10 / 11 (x64)",
      requirementEn: "Windows 10 / 11 (x64)",
      filename: "SideLantern-0.0.4-rc.8-win-x64-setup.exe",
      size: "197 MB",
      url: "https://github.com/Xu-Perry/SideLantern/releases/download/v0.0.4-rc.8/SideLantern-0.0.4-rc.8-win-x64-setup.exe",
      noteZh: "主控 + 被控双角色，含 MttVDD 虚拟屏、ViGEmBus 驱动、双向剪贴板同步、文件传输与内置 Tailscale / EasyTier",
      noteEn: "Dual-role host & client with MttVDD virtual display, ViGEmBus, bidirectional clipboard sync, file transfer & built-in Tailscale / EasyTier"
    },
    ios: {
      id: "ios",
      name: "iOS / iPadOS",
      badgeZh: "TestFlight 公开测试",
      badgeEn: "TestFlight Public Beta",
      requirementZh: "iOS / iPadOS 15.0+",
      requirementEn: "iOS / iPadOS 15.0+",
      filename: "TestFlight · 0.0.4 (10)",
      size: "TestFlight",
      url: "https://testflight.apple.com/join/xTmRE2n1",
      secondaryUrl: "https://github.com/Xu-Perry/SideLantern/releases/download/v0.0.4-rc.8/SideLantern-0.0.4-rc.8-ios-unsigned.ipa",
      secondaryLabelZh: "未签名 IPA (15.9 MB)",
      secondaryLabelEn: "Unsigned IPA (15.9 MB)",
      noteZh: "客户端，内置 Tailscale / EasyTier、双向剪贴板同步、退后台保活恢复、草稿输入条与 Windows 文件传输",
      noteEn: "Client with built-in Tailscale / EasyTier, clipboard sync, background keep-alive resume, compose bar & Windows file transfer"
    },
    android: {
      id: "android",
      name: "Android",
      badgeZh: "官方签名 APK",
      badgeEn: "Signed APK",
      requirementZh: "Android 5.0+",
      requirementEn: "Android 5.0+",
      filename: "SideLantern-0.0.4-rc.8-android.apk",
      size: "50.4 MB",
      url: "https://github.com/Xu-Perry/SideLantern/releases/download/v0.0.4-rc.8/SideLantern-0.0.4-rc.8-android.apk",
      noteZh: "客户端，内置 Tailscale / EasyTier、双向剪贴板同步、退后台保活恢复、草稿输入条与 Windows 文件传输",
      noteEn: "Client with built-in Tailscale / EasyTier, clipboard sync, background keep-alive resume, compose bar & Windows file transfer"
    }
  }
};
