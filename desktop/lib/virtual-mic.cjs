const { execFile: defaultExecFile } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');
const { promisify } = require('node:util');

const execFileAsync = promisify(defaultExecFile);

const HAL_PLUGIN_DIR = '/Library/Audio/Plug-Ins/HAL';
const DRIVER_NAME = 'SideLanternMic.driver';
const DEVICE_NAME = 'SideLantern Virtual Mic';
const DEFAULT_INSTALL_PATH = path.posix.join(HAL_PLUGIN_DIR, DRIVER_NAME);
const COREAUDIOD_RESTARTED_MARKER = 'SIDELANTERN_COREAUDIOD_RESTARTED';
const COREAUDIOD_RESTART_FAILED_MARKER = 'SIDELANTERN_COREAUDIOD_RESTART_FAILED';
const WIN_STEAM_MIC_DEVICE_TOKEN = 'Steam Streaming Microphone';
const WIN_STEAM_MIC_INF_NAME = 'SteamStreamingMicrophone.inf';
const DEFAULT_WAIT_TIMEOUT_MS = 10000;
const DEFAULT_POLL_INTERVAL_MS = 400;

function defaultSleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function buildRestartCoreAudioSnippet() {
  return (
    'if /usr/bin/killall coreaudiod >/dev/null 2>&1 || /bin/launchctl kill SIGTERM system/com.apple.audio.coreaudiod >/dev/null 2>&1; ' +
    `then echo ${COREAUDIOD_RESTARTED_MARKER}; ` +
    `else echo ${COREAUDIOD_RESTART_FAILED_MARKER}; fi`
  );
}

function extractAudioDeviceNames(node, names = []) {
  if (!node) return names;
  if (Array.isArray(node)) {
    for (const entry of node) {
      extractAudioDeviceNames(entry, names);
    }
    return names;
  }
  if (typeof node === 'object') {
    if (
      typeof node._name === 'string' &&
      ('coreaudio_device_input' in node || 'coreaudio_device_output' in node || 'coreaudio_device_manufacturer' in node)
    ) {
      names.push(node._name);
    }
    if (Array.isArray(node._items)) {
      extractAudioDeviceNames(node._items, names);
    }
  }
  return names;
}

function pathImplFor(targetPath) {
  return String(targetPath || '').startsWith('/') ? path.posix : path;
}

function escapeAppleScriptString(value) {
  return String(value).replace(/\\/g, '\\\\').replace(/"/g, '\\"');
}

function shellQuote(value) {
  return `'${String(value).replace(/'/g, "'\\''")}'`;
}

function normalizeWinPath(value) {
  return String(value || '')
    .trim()
    .replace(/\//g, '\\')
    .replace(/\\+$/, '');
}

function escapePowerShellSingleQuoted(value) {
  return String(value || '').replace(/'/g, "''");
}

function buildWinSteamInfCandidates({
  env = process.env,
  steamRoots = [],
  arch = process.arch === 'arm64' ? 'arm64' : 'x64'
} = {}) {
  const candidates = [];
  const seen = new Set();

  function pushInf(baseDir) {
    const normalized = normalizeWinPath(baseDir);
    if (!normalized) return;
    const infPath = `${normalized}\\drivers\\Windows10\\${arch}\\${WIN_STEAM_MIC_INF_NAME}`;
    const key = infPath.toLowerCase();
    if (!seen.has(key)) {
      seen.add(key);
      candidates.push(infPath);
    }
  }

  const commonX86 = normalizeWinPath(env?.['CommonProgramFiles(x86)'] || env?.COMMONPROGRAMFILES_X86 || '');
  const common = normalizeWinPath(env?.CommonProgramFiles || '');
  if (commonX86) pushInf(`${commonX86}\\Steam`);
  if (common) pushInf(`${common}\\Steam`);
  for (const root of steamRoots) {
    pushInf(root);
  }
  return candidates;
}

function parseRegQueryValue(stdout, valueName) {
  const lines = String(stdout || '').split(/\r?\n/);
  const pattern = new RegExp(`^\\s*${valueName}\\s+REG_(?:EXPAND_)?SZ\\s+(.+?)\\s*$`, 'i');
  for (const line of lines) {
    const match = pattern.exec(line);
    if (match && match[1]) {
      return normalizeWinPath(match[1]);
    }
  }
  return '';
}

function resolveBundledDriverPath({
  resourcesPath = process.resourcesPath || '',
  repoRoot = path.join(__dirname, '..', '..'),
  existsSync = fs.existsSync
} = {}) {
  const candidates = [];
  if (resourcesPath) {
    candidates.push(pathImplFor(resourcesPath).join(resourcesPath, 'drivers', DRIVER_NAME));
  }
  const repoPathImpl = pathImplFor(repoRoot);
  candidates.push(
    repoPathImpl.join(repoRoot, 'cmake-build-sidelantern', 'Sunshine.app', 'Contents', 'Resources', 'drivers', DRIVER_NAME),
    repoPathImpl.join(repoRoot, 'cmake-build-sidelantern', DRIVER_NAME)
  );
  for (const candidate of candidates) {
    const candidatePathImpl = pathImplFor(candidate);
    if (
      existsSync(candidate) &&
      existsSync(candidatePathImpl.join(candidate, 'Contents', 'MacOS', 'SideLanternMic')) &&
      existsSync(candidatePathImpl.join(candidate, 'Contents', 'Info.plist'))
    ) {
      return candidate;
    }
  }
  return '';
}

function createVirtualMicManager({
  platform = process.platform,
  arch = process.arch,
  env = process.env,
  installPath = DEFAULT_INSTALL_PATH,
  resourcesPath = process.resourcesPath || '',
  repoRoot = path.join(__dirname, '..', '..'),
  existsSync = fs.existsSync,
  runExec = execFileAsync,
  getManagedVirtualMic,
  installManagedVirtualMic,
  sleep = defaultSleep,
  now = Date.now,
  waitTimeoutMs = DEFAULT_WAIT_TIMEOUT_MS,
  pollIntervalMs = DEFAULT_POLL_INTERVAL_MS
} = {}) {
  let needsReboot = false;
  const winArch = arch === 'arm64' ? 'arm64' : 'x64';
  let cachedWinStatus = null;

  function buildSyncWinBaseline() {
    const candidates = buildWinSteamInfCandidates({ env, arch: winArch });
    const driverInfPath = candidates.find((candidate) => existsSync(candidate)) || '';
    const commonX86 = normalizeWinPath(env?.['CommonProgramFiles(x86)'] || '');
    const steamDirExists = Boolean(commonX86 && existsSync(`${commonX86}\\Steam`));
    const steamInstalled = Boolean(driverInfPath || steamDirExists);
    return {
      platform: 'win32',
      supported: true,
      steamInstalled,
      driverInfFound: Boolean(driverInfPath),
      endpointsReady: false,
      installed: false,
      driverInfPath,
      needsReboot
    };
  }

  function getStatus() {
    if (platform === 'win32') {
      if (cachedWinStatus) {
        return { ...cachedWinStatus, needsReboot };
      }
      return buildSyncWinBaseline();
    }
    if (platform !== 'darwin') {
      return {
        platform,
        supported: false,
        installed: false,
        bundled: false,
        bundledPath: '',
        installPath: ''
      };
    }
    const bundledPath = resolveBundledDriverPath({ resourcesPath, repoRoot, existsSync });
    const installed = existsSync(pathImplFor(installPath).join(installPath, 'Contents', 'MacOS', 'SideLanternMic'));
    return {
      platform,
      supported: true,
      installed,
      bundled: Boolean(bundledPath),
      bundledPath,
      installPath,
      needsReboot
    };
  }

  async function probeWinSteamRoots() {
    const queries = [
      ['HKCU\\Software\\Valve\\Steam', 'SteamPath'],
      ['HKLM\\SOFTWARE\\WOW6432Node\\Valve\\Steam', 'InstallPath'],
      ['HKLM\\SOFTWARE\\Valve\\Steam', 'InstallPath']
    ];
    const roots = [];
    const regExe = path.win32.join(env?.SystemRoot || 'C:\\Windows', 'System32', 'reg.exe');
    for (const [keyPath, valueName] of queries) {
      try {
        const res = await runExec(regExe, ['query', keyPath, '/v', valueName], { windowsHide: true, timeout: 3000 });
        const parsed = parseRegQueryValue(res?.stdout, valueName);
        if (parsed) roots.push(parsed);
      } catch {
        // Ignore absent registry keys.
      }
    }
    return roots;
  }

  async function probeWinEndpointsLocal() {
    const psExe = path.win32.join(env?.SystemRoot || 'C:\\Windows', 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe');
    const script =
      `@(Get-PnpDevice -Class AudioEndpoint -Status OK -ErrorAction SilentlyContinue | ` +
      `Where-Object { $_.FriendlyName -like '*${WIN_STEAM_MIC_DEVICE_TOKEN}*' }).Count`;
    try {
      const res = await runExec(psExe, ['-NoProfile', '-NonInteractive', '-Command', script], {
        windowsHide: true,
        timeout: 5000
      });
      const count = Number.parseInt(String(res?.stdout || '').trim(), 10);
      return Number.isFinite(count) && count >= 2;
    } catch {
      return false;
    }
  }

  async function refreshStatus() {
    if (platform !== 'win32') {
      return getStatus();
    }

    if (typeof getManagedVirtualMic === 'function') {
      try {
        const managed = await getManagedVirtualMic();
        if (managed && (managed.platform === 'win32' || typeof managed.steamInstalled === 'boolean')) {
          const endpointsReady = Boolean(managed.endpointsReady || managed.installed);
          if (endpointsReady) needsReboot = false;
          cachedWinStatus = {
            platform: 'win32',
            supported: true,
            steamInstalled: Boolean(managed.steamInstalled),
            driverInfFound: Boolean(managed.driverInfFound),
            endpointsReady,
            installed: endpointsReady,
            driverInfPath: typeof managed.driverInfPath === 'string' ? managed.driverInfPath : '',
            needsReboot
          };
          return { ...cachedWinStatus };
        }
      } catch {
        // Fall back to local Steam/PnP probing when engine is stopped or unreachable.
      }
    }

    const steamRoots = await probeWinSteamRoots();
    const candidates = buildWinSteamInfCandidates({ env, steamRoots, arch: winArch });
    const driverInfPath = candidates.find((candidate) => existsSync(candidate)) || '';
    const commonX86 = normalizeWinPath(env?.['CommonProgramFiles(x86)'] || '');
    const steamDirExists =
      steamRoots.some((root) => existsSync(root)) ||
      Boolean(commonX86 && existsSync(`${commonX86}\\Steam`));
    const steamInstalled = Boolean(driverInfPath || steamDirExists);
    const endpointsReady = steamInstalled ? await probeWinEndpointsLocal() : false;
    if (endpointsReady) needsReboot = false;
    cachedWinStatus = {
      platform: 'win32',
      supported: true,
      steamInstalled,
      driverInfFound: Boolean(driverInfPath),
      endpointsReady,
      installed: endpointsReady,
      driverInfPath,
      needsReboot
    };
    return { ...cachedWinStatus };
  }

  async function runWindowsElevatedInfInstall(infPath) {
    const normalizedInf = normalizeWinPath(infPath);
    if (
      !normalizedInf ||
      /["\r\n]/.test(normalizedInf) ||
      !normalizedInf.toLowerCase().endsWith(`\\${WIN_STEAM_MIC_INF_NAME.toLowerCase()}`)
    ) {
      throw new Error('无效的 Steam 虚拟麦克风驱动路径。');
    }
    const psExe = path.win32.join(env?.SystemRoot || 'C:\\Windows', 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe');
    const escapedInf = escapePowerShellSingleQuoted(normalizedInf);
    const script =
      `$p = Start-Process -FilePath 'pnputil.exe' -ArgumentList ('/add-driver "' + '${escapedInf}' + '" /install') -Verb RunAs -Wait -WindowStyle Hidden -PassThru; ` +
      `if (-not $p) { throw 'Failed to start pnputil.exe'; } ` +
      `Write-Output ("PNPUTIL_EXIT=" + $p.ExitCode)`;
    let stdout = '';
    try {
      const res = await runExec(psExe, ['-NoProfile', '-NonInteractive', '-Command', script], {
        windowsHide: true,
        timeout: 60000
      });
      stdout = String(res?.stdout || '');
    } catch (error) {
      const msg = String(error?.stderr || error?.message || '');
      if (/canceled|cancelled|1223/i.test(msg)) {
        throw new Error('已取消管理员授权，未安装虚拟麦克风驱动。');
      }
      throw new Error(`安装 Steam 虚拟麦克风驱动失败：${msg.trim() || '管理员授权执行失败。'}`);
    }
    const match = /PNPUTIL_EXIT=(-?\d+)/.exec(stdout);
    if (!match) {
      throw new Error('未能获取驱动安装退出状态，请确认管理员授权后重试。');
    }
    const exitCode = Number.parseInt(match[1], 10);
    if (exitCode === 0) {
      return { exitCode, rebootRequired: false };
    }
    if (exitCode === 3010) {
      return { exitCode, rebootRequired: true };
    }
    throw new Error(`安装 Steam 虚拟麦克风驱动失败（pnputil 退出码 ${exitCode}）。`);
  }

  async function waitForWinEndpointsReady() {
    const deadline = now() + Math.max(0, waitTimeoutMs);
    while (true) {
      const current = await refreshStatus();
      if (current.endpointsReady) {
        return current;
      }
      const remaining = deadline - now();
      if (remaining <= 0) {
        return current;
      }
      await sleep(Math.min(Math.max(1, pollIntervalMs), remaining));
    }
  }

  async function runPrivilegedShell(shellScript) {
    const script = `do shell script "${escapeAppleScriptString(shellScript)}" with administrator privileges`;
    try {
      const result = await runExec('/usr/bin/osascript', ['-e', script], { timeout: 60000 });
      return String(result?.stdout || '');
    } catch (error) {
      const msg = String(error?.stderr || error?.message || '');
      if (/User canceled|-128/i.test(msg)) {
        throw new Error('已取消管理员授权，未更改虚拟麦克风驱动。');
      }
      throw new Error(`虚拟麦克风驱动操作失败：${msg.trim() || '系统授权执行失败。'}`);
    }
  }

  async function getCoreAudioPid() {
    try {
      const result = await runExec('/usr/bin/pgrep', ['-x', 'coreaudiod'], { timeout: 3000 });
      return String(result?.stdout || '').trim().split(/\s+/)[0] || '';
    } catch {
      return '';
    }
  }

  async function queryCoreAudioDeviceEnumerated() {
    try {
      const result = await runExec('/usr/sbin/system_profiler', ['SPAudioDataType', '-json'], { timeout: 5000 });
      const parsed = JSON.parse(String(result?.stdout || '{}'));
      const names = extractAudioDeviceNames(parsed?.SPAudioDataType);
      return { ok: true, present: names.includes(DEVICE_NAME) };
    } catch {
      return { ok: false, present: false };
    }
  }

  async function waitForCoreAudioState({ expectedPresent, previousPid }) {
    const deadline = now() + Math.max(0, waitTimeoutMs);
    let lastCoreAudioRunning = false;
    let lastDeviceEnumerated = false;

    while (true) {
      const currentPid = await getCoreAudioPid();
      const restarted = Boolean(currentPid) && (!previousPid || currentPid !== previousPid);
      lastCoreAudioRunning = Boolean(currentPid);
      if (restarted) {
        const probe = await queryCoreAudioDeviceEnumerated();
        if (probe.ok) {
          lastDeviceEnumerated = probe.present;
          if (probe.present === expectedPresent) {
            return {
              ready: true,
              coreAudioRunning: true,
              deviceEnumerated: probe.present
            };
          }
        }
      }

      const remaining = deadline - now();
      if (remaining <= 0) {
        return {
          ready: false,
          coreAudioRunning: lastCoreAudioRunning,
          deviceEnumerated: lastDeviceEnumerated
        };
      }
      await sleep(Math.min(Math.max(1, pollIntervalMs), remaining));
    }
  }

  async function installWindows() {
    const current = await refreshStatus();
    if (!current.steamInstalled || !current.driverInfFound || !current.driverInfPath) {
      throw new Error('Windows 主机麦克风转发目前仅支持已安装 Steam 的电脑。');
    }
    if (current.endpointsReady) {
      needsReboot = false;
      return {
        ...current,
        deviceReady: true,
        needsReboot: false,
        message: ''
      };
    }

    let needElevatedFallback = true;
    if (typeof installManagedVirtualMic === 'function') {
      try {
        const managed = await installManagedVirtualMic();
        if (managed && (managed.ok || managed.endpointsReady || managed.installed)) {
          needsReboot = false;
          const refreshed = await refreshStatus();
          return {
            ...refreshed,
            deviceReady: refreshed.endpointsReady,
            needsReboot: false,
            message: ''
          };
        }
        if (managed && !managed.requiresElevation && managed.error) {
          throw new Error(managed.error);
        }
        needElevatedFallback = !managed || Boolean(managed.requiresElevation);
      } catch (error) {
        // When the host API is unavailable/stopped, fall back to elevated pnputil.
        if (error && !/请先启动串流主机|404/.test(String(error.message || ''))) {
          throw error;
        }
      }
    }

    let rebootRequired = false;
    if (needElevatedFallback) {
      const elevated = await runWindowsElevatedInfInstall(current.driverInfPath);
      rebootRequired = elevated.rebootRequired;
    }

    const settled = await waitForWinEndpointsReady();
    if (settled.endpointsReady) {
      needsReboot = false;
      return {
        ...settled,
        deviceReady: true,
        needsReboot: false,
        message: ''
      };
    }

    needsReboot = rebootRequired || true;
    return {
      ...settled,
      deviceReady: false,
      needsReboot: true,
      message: '已安装 Steam 虚拟麦克风驱动，请重启电脑后生效。'
    };
  }

  async function install() {
    if (platform === 'win32') {
      return installWindows();
    }
    if (platform !== 'darwin') {
      throw new Error('当前平台无需手动安装 macOS 虚拟麦克风驱动。');
    }
    const bundledPath = resolveBundledDriverPath({ resourcesPath, repoRoot, existsSync });
    if (!bundledPath) {
      throw new Error('未找到内置的 SideLanternMic.driver 驱动包，请重新安装或构建 SideLantern。');
    }
    const previousPid = await getCoreAudioPid();
    const fileOps = [
      `mkdir -p ${shellQuote(pathImplFor(installPath).dirname(installPath))}`,
      `rm -rf ${shellQuote(installPath)}`,
      `ditto ${shellQuote(bundledPath)} ${shellQuote(installPath)}`,
      `chown -R root:wheel ${shellQuote(installPath)}`,
      `chmod -R a+rX,go-w ${shellQuote(installPath)}`
    ].join(' && ');
    const cmd = `${fileOps} && { ${buildRestartCoreAudioSnippet()}; }`;
    const stdout = await runPrivilegedShell(cmd);
    const coreAudioRestarted =
      stdout.includes(COREAUDIOD_RESTARTED_MARKER) && !stdout.includes(COREAUDIOD_RESTART_FAILED_MARKER);

    if (!coreAudioRestarted) {
      needsReboot = true;
      return {
        ...getStatus(),
        coreAudioRestarted: false,
        deviceReady: false,
        needsReboot: true,
        message: '已安装 SideLantern 虚拟麦克风，但未能自动重启音频服务，请注销或重启 Mac 后生效。'
      };
    }

    const wait = await waitForCoreAudioState({ expectedPresent: true, previousPid });
    if (wait.ready) {
      needsReboot = false;
      return {
        ...getStatus(),
        coreAudioRestarted: true,
        deviceReady: true,
        needsReboot: false,
        message: ''
      };
    }

    needsReboot = true;
    return {
      ...getStatus(),
      coreAudioRestarted: true,
      deviceReady: false,
      needsReboot: true,
      message: '已安装 SideLantern 虚拟麦克风，但系统尚未识别到设备，请注销或重启 Mac 后生效。'
    };
  }

  async function uninstall() {
    if (platform === 'win32') {
      throw new Error('Windows 端复用 Steam 自带驱动，无需手动卸载。');
    }
    if (platform !== 'darwin') {
      throw new Error('当前平台无需手动卸载 macOS 虚拟麦克风驱动。');
    }
    const previousPid = await getCoreAudioPid();
    const cmd = `rm -rf ${shellQuote(installPath)} && { ${buildRestartCoreAudioSnippet()}; }`;
    const stdout = await runPrivilegedShell(cmd);
    const coreAudioRestarted =
      stdout.includes(COREAUDIOD_RESTARTED_MARKER) && !stdout.includes(COREAUDIOD_RESTART_FAILED_MARKER);

    if (!coreAudioRestarted) {
      needsReboot = true;
      return {
        ...getStatus(),
        coreAudioRestarted: false,
        deviceReady: false,
        needsReboot: true,
        message: '已卸载 SideLantern 虚拟麦克风，但未能自动重启音频服务，请注销或重启 Mac 后完全生效。'
      };
    }

    const wait = await waitForCoreAudioState({ expectedPresent: false, previousPid });
    if (wait.ready) {
      needsReboot = false;
      return {
        ...getStatus(),
        coreAudioRestarted: true,
        deviceReady: false,
        needsReboot: false,
        message: ''
      };
    }

    needsReboot = true;
    return {
      ...getStatus(),
      coreAudioRestarted: true,
      deviceReady: wait.deviceEnumerated,
      needsReboot: true,
      message: '已卸载 SideLantern 虚拟麦克风，请注销或重启 Mac 后完全生效。'
    };
  }

  return {
    getStatus,
    refreshStatus,
    install,
    uninstall
  };
}

module.exports = {
  COREAUDIOD_RESTARTED_MARKER,
  COREAUDIOD_RESTART_FAILED_MARKER,
  DEFAULT_INSTALL_PATH,
  DEVICE_NAME,
  DRIVER_NAME,
  HAL_PLUGIN_DIR,
  WIN_STEAM_MIC_DEVICE_TOKEN,
  WIN_STEAM_MIC_INF_NAME,
  buildWinSteamInfCandidates,
  createVirtualMicManager,
  extractAudioDeviceNames,
  parseRegQueryValue,
  resolveBundledDriverPath
};
