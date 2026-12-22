# QLink v5.1 第一阶段实施计划（应用热更新 + 上传连接复用 + 主页双栏文件管理器）

> **For agentic workers:** Implementing Phase 1 task-by-task with TDD and local verification before release.

**Goal:** 为 QLink 桌面端增加免 UAC 3 秒应用热更新（含 1 分钟云端热更打包工作流）、HTTPS Keep-Alive 上传/下载连接复用提速，以及主页远控设备卡片上的「传文件」左右双栏文件管理器。

**Architecture:**
1. **热更新槽位（`desktop/lib/hot-patch.cjs` + `desktop/bootstrap.cjs`）**：Electron 启动入口改为极简 `bootstrap.cjs`，启动前检查 `%LOCALAPPDATA%\SideLantern\app-hotfix\active.json` 中指向的热更版本（校验 `minCoreVersion <= app.getVersion()` 且主文件存在）；若热更加载抛错则自动标记失败并回退到内置 `main.cjs`，确保永不变砖。`updater.cjs` 优先检查 `version-app-patch.json`，满足 `minCoreVersion` 时直接下载解压几百 KB 热更包并调用 `app.relaunch()` 3 秒生效，否则回退到整包安装包更新。
2. **连接复用与二进制下载（`desktop/lib/gamestream-client.cjs` + `desktop/lib/file-transfer-client.cjs`）**：`requestGameStream` 新增 `agent`（Keep-Alive 复用）与 `binary: true`（返回 `Buffer`）；`file-transfer-client.cjs` 新增 `listRemoteRoots`、`listRemoteDirectory`、`downloadRemoteFile` 并为每次传输创建可复用的 mTLS `https.Agent({ keepAlive: true })`，同时计算实时传输速率（MB/s）。
3. **主页双栏文件管理器（`desktop/main.cjs` + `desktop/preload.cjs` + `desktop/renderer/{index.html,app.js,styles.css,i18n.js}`）**：远程设备卡片新增「传文件」按钮，打开左右双栏管理器弹窗（左栏本机快捷目录/盘符与文件列表，右栏远端盘符与文件列表），支持双击进入文件夹、返回上级、多选上传/下载、实时进度条与速率显示及取消传输。

**Tech Stack:** Electron 45 (Node.js 24), built-in `node:https` Keep-Alive Agent, PowerShell `Expand-Archive` / pure Node zip extraction, `node:test`.

**Spec:** `docs/superpowers/specs/2026-12-22-file-transfer-and-hot-update-design.md`

## Global Constraints
- 零外部新增 npm 依赖（`desktop/package.json` 保持零 runtime dependencies）。
- 不泄露任何 `SideLantern` 用户可见文案（必须通过 `branding-regression.test.cjs`）。
- 所有已有 263 项测试全部保持通过，并为新模块补齐单元测试。
- 热更新必须支持 SHA-256 校验、版本门禁（`minCoreVersion`）与启动失败自动回滚。

## Review Focus
- 热更包损坏或解压失败时，绝不覆盖当前可用版本，且启动抛错自动回退内置 `main.cjs`。
- 跨国/国内网络下热更清单 `version-app-patch.json` 与 `version-windows.json` 均走镜像回退链，且不影响整包升级。
- 双栏文件管理器处理中文路径、大文件（>100 MB）、远端离线/取消传输、以及 `host.isOverlay`（EasyTier 隧道端口映射）均正确清理隧道目标与 Keep-Alive Agent。
- 上传/下载结束后必须 `agent.destroy()`，避免残留空闲 socket 泄漏。

---

### Task 1: 免 UAC 应用热更新模块与 1 分钟云端热更打包工作流
**Files:**
- Create: `desktop/lib/hot-patch.cjs`
- Create: `desktop/bootstrap.cjs`
- Modify: `desktop/package.json` (`main: "bootstrap.cjs"`)
- Modify: `desktop/lib/updater.cjs` (支持 `version-app-patch.json` 热更检测、下载、SHA-256 校验与解压激活)
- Create: `.github/workflows/build-app-patch.yml` (推送 `app-v*` 标签时 1 分钟打包 `QLink-app-patch-<ver>.zip` 与 `version-app-patch.json`)
- Test: `desktop/test/hot-patch.test.cjs`

### Task 2: Keep-Alive 连接复用与远端文件浏览/下载客户端
**Files:**
- Modify: `desktop/lib/gamestream-client.cjs` (支持 `agent` 复用与 `binary: true`)
- Modify: `desktop/lib/file-transfer-client.cjs` (Keep-Alive `createTransferAgent`、`listRemoteDirectory`、`downloadRemoteFile`、实时速率 `bytesPerSec`)
- Test: `desktop/test/file-manager.test.cjs`

### Task 3: 主页「传文件」入口与左右双栏文件管理器 UI
**Files:**
- Modify: `desktop/main.cjs` (注册 `fileManagerListLocal` / `fileManagerListRemote` / `fileManagerUpload` / `fileManagerDownload` / `fileManagerCancel` 及进度推送)
- Modify: `desktop/preload.cjs` (暴露 `fileManager*` 与 `onFileManagerProgress`)
- Modify: `desktop/renderer/index.html` (双栏文件管理器 `<dialog id="file-manager-dialog">`)
- Modify: `desktop/renderer/styles.css` (双栏网格布局与进度条样式)
- Modify: `desktop/renderer/i18n.js` (中英文双语词条)
- Modify: `desktop/renderer/app.js` (设备卡片「传文件」按钮 + 双栏交互逻辑)

### Task 4: 本地实测验收 + CodeRabbit 审查 + 单元测试验证
- 运行 `npm test` 验证全部测试通过。
- 在本地直接启动 Electron 桌面端实测验收 UI 与热更逻辑。
- 调用 CodeRabbit 进行代码审查并修复所有有效问题。
