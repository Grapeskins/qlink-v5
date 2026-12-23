const {execFile} = require('node:child_process');
const {existsSync} = require('node:fs');
const fs = require('node:fs/promises');
const path = require('node:path');
const {promisify} = require('node:util');

const runProcess = promisify(execFile);
const displayName = /^\\\\\.\\display[1-9]\d*$/i;
const deviceId = /^\{[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\}$/i;

async function deleteProbeFile(directory) {
  await fs.unlink(path.join(directory, 'probe.exe')).catch(() => {});
  await fs.rmdir(directory).catch(() => {});
}

function createWindowsProbe(dataDirectory, probeExecutable) {
  let helper;
  let buildDirectory;

  async function build() {
    if (probeExecutable) {
      if (!existsSync(probeExecutable)) {
        throw new Error(`Windows display probe executable not found: ${probeExecutable}`);
      }
      return probeExecutable;
    }
    if (!dataDirectory) throw new Error('Windows display probe requires an application data directory.');
    await fs.mkdir(dataDirectory, {recursive: true});
    buildDirectory = await fs.mkdtemp(path.join(dataDirectory, 'vdd-probe-'));
    const exe = path.join(buildDirectory, 'probe.exe');
    const compiler = path.join(process.env.SystemRoot || 'C:\\Windows', 'Microsoft.NET', 'Framework64', 'v4.0.30319', 'csc.exe');
    try {
      await runProcess(compiler, ['/nologo', '/target:exe', '/platform:x64', `/out:${exe}`,
        path.join(__dirname, '..', 'native', 'ProbeVirtualDisplay.cs')], {windowsHide: true, timeout: 15000});
      return exe;
    } catch (error) {
      await deleteProbeFile(buildDirectory);
      buildDirectory = undefined;
      throw error;
    }
  }

  return {
    async run() {
      if (process.platform !== 'win32') return {detected: false, outputs: []};
      helper ??= build().catch(error => {helper = undefined; throw error;});
      const {stdout} = await runProcess(await helper, [], {windowsHide: true, timeout: 5000, maxBuffer: 131072});
      const [presence, ...lines] = stdout.trim().split(/\r?\n/);
      if (!/^present\t[01]$/.test(presence)) throw new Error('Windows display probe returned invalid data.');
      const outputs = new Map();
      for (const line of lines) {
        const [tag, name, width, height, refreshRate] = line.split('\t');
        if (!displayName.test(name)) continue;
        if (tag === 'display') outputs.set(name, {windowsName: name, modes: []});
        else {
          const output = outputs.get(name);
          if (!output) continue;
          const value = {width: Number(width), height: Number(height), refreshRate: Number(refreshRate)};
          if (tag === 'current') output.mode = value;
          if (tag === 'mode') output.modes.push(value);
        }
      }
      return {detected: presence.endsWith('1'), outputs: [...outputs.values()]};
    },
    async dispose() {
      await helper?.catch(() => {});
      if (buildDirectory) {
        await deleteProbeFile(buildDirectory);
        buildDirectory = undefined;
        helper = undefined;
      }
    }
  };
}

function validMode(mode) {
  return mode && [mode.width, mode.height, mode.refreshRate].every(Number.isSafeInteger) &&
    mode.width > 0 && mode.height > 0 && mode.refreshRate > 1;
}

function supportedModes(modes) {
  const unique = new Map();
  for (const mode of modes ?? []) {
    if (validMode(mode)) unique.set(`${mode.width}:${mode.height}:${mode.refreshRate}`, mode);
  }
  return [...unique.values()].sort((a, b) => a.width - b.width || a.height - b.height || a.refreshRate - b.refreshRate);
}

function createVirtualDisplay({
  dataDirectory, probeExecutable, probe, getEngineOutputs, getManagedDisplay, setManagedDisplay, platform = process.platform
} = {}) {
  const nativeProbe = probe ? null : createWindowsProbe(dataDirectory, probeExecutable);
  let pending;

  async function inspectMac() {
    const base = {available: false, controllable: false, detected: false, enabled: false, modes: [], outputs: []};
    let managed;
    try {
      managed = await getManagedDisplay?.();
    } catch {
      managed = null;
    }
    if (!managed) return {...base, reason: '启动服务后可管理 macOS 虚拟显示器。'};
    if (!managed.available) return {...base, reason: '当前系统环境不支持 macOS 虚拟显示器。'};
    const modes = supportedModes(managed.modes);
    const mode = validMode(managed.mode) ? managed.mode : undefined;
    const enabled = managed.enabled === true;
    return {
      available: true,
      controllable: managed.controllable === true,
      detected: true,
      enabled,
      modes,
      outputs: enabled ? [{
        displayName: managed.displayName ?? '',
        modes,
        ...(mode ? {mode} : {}),
        ...(managed.outputId ? {outputId: managed.outputId} : {})
      }] : [],
      ...(enabled && managed.outputId ? {outputId: managed.outputId} : {}),
      ...(typeof managed.syncResolution === 'boolean' ? {syncResolution: managed.syncResolution} : {}),
      reason: enabled
        ? 'QLink 虚拟副屏已启用，可在串流设置或支持无线副屏的客户端中选择。'
        : 'macOS 虚拟显示器已就绪，可在此手动启用，或由支持无线副屏的客户端按需自动启用。'
    };
  }

  function windowsManagedReason(managed, enabled, controllable) {
    if (enabled && controllable) {
      return 'QLink 虚拟副屏已启用，可在串流设置或支持无线副屏的客户端中选择。';
    }
    if (!enabled && controllable) {
      return 'Windows 虚拟显示器已就绪，可在此手动启用，或由支持无线副屏的客户端按需自动启用。';
    }
    if (managed.state === 'multiple_targets') {
      return '检测到多个 MttVDD 虚拟显示器，请在 Windows 显示设置或驱动控制面板中管理。';
    }
    if (managed.state === 'primary_or_sole') {
      return '虚拟显示器当前为主显示器或唯一活动屏幕，无法在此直接关闭。';
    }
    if (managed.state === 'mirrored') {
      return '虚拟显示器当前处于复制/镜像模式，请在 Windows 显示设置中切换为扩展模式后再管理。';
    }
    return '已检测到共享虚拟显示器。请在 Windows 或驱动控制面板中启停和修改模式。';
  }

  function formatManagedWindows(managed, base) {
    if (!managed.available) {
      if (managed.detected) {
        return {
          ...base,
          detected: true,
          reason: '驱动已安装。支持无线副屏的客户端连接时会尝试自动启用虚拟屏。如果驱动尚未提供虚拟屏，请在驱动控制面板中启用一个。'
        };
      }
      return {...base, reason: '未检测到 MttVDD 虚拟显示驱动。'};
    }
    const modes = supportedModes(managed.modes);
    const mode = validMode(managed.mode) ? managed.mode : undefined;
    const enabled = managed.enabled === true;
    const controllable = managed.controllable === true;
    const displayNameText = typeof managed.displayName === 'string' ? managed.displayName : '';
    const outputId = typeof managed.outputId === 'string' && deviceId.test(managed.outputId)
      ? managed.outputId.toLowerCase()
      : '';
    const hasIdentifiedOutput = enabled && managed.state !== 'multiple_targets' &&
      Boolean(displayNameText || outputId || mode);
    return {
      available: true,
      controllable,
      detected: true,
      enabled,
      modes,
      outputs: hasIdentifiedOutput ? [{
        windowsName: displayNameText,
        displayName: displayNameText,
        modes,
        ...(mode ? {mode} : {}),
        ...(outputId ? {outputId} : {})
      }] : [],
      ...(hasIdentifiedOutput && outputId ? {outputId} : {}),
      ...(typeof managed.syncResolution === 'boolean' ? {syncResolution: managed.syncResolution} : {}),
      reason: windowsManagedReason(managed, enabled, controllable)
    };
  }

  async function inspect() {
    const base = {available: false, controllable: false, detected: false, enabled: false, modes: [], outputs: []};
    if (!probe && platform === 'darwin') {
      return inspectMac();
    }

    let engineStopped = false;
    if (platform === 'win32' && typeof getManagedDisplay === 'function') {
      let managed;
      try {
        managed = await getManagedDisplay();
      } catch {
        managed = null;
      }
      if (managed && typeof managed === 'object') {
        return formatManagedWindows(managed, base);
      }
      engineStopped = managed === undefined;
    }

    let observed;
    try {
      observed = await (probe ? probe() : nativeProbe.run());
    } catch {
      return {...base, reason: '无法读取 Windows 虚拟显示器状态。'};
    }
    if (!observed.detected) return {...base, reason: '未检测到 MttVDD 虚拟显示驱动。'};

    let engineOutputs;
    if (getEngineOutputs && observed.outputs.length) {
      try { engineOutputs = await getEngineOutputs(); } catch { engineOutputs = null; }
    }
    const outputs = observed.outputs.map(output => {
      const matches = new Set((Array.isArray(engineOutputs) ? engineOutputs : [])
        .filter(item => typeof item?.display_name === 'string' && typeof item.device_id === 'string' &&
          displayName.test(output.windowsName) && item.display_name.toUpperCase() === output.windowsName.toUpperCase() &&
          deviceId.test(item.device_id))
        .map(item => item.device_id.toLowerCase()));
      return {
        windowsName: output.windowsName,
        modes: supportedModes(output.modes),
        ...(validMode(output.mode) ? {mode: output.mode} : {}),
        ...(matches.size === 1 ? {outputId: [...matches][0]} : {})
      };
    });
    const singleOutput = outputs.length === 1 ? outputs[0] : undefined;
    return {
      ...base, detected: true, enabled: outputs.length > 0, outputs,
      modes: singleOutput?.modes ?? [],
      ...(singleOutput?.outputId ? {outputId: singleOutput.outputId} : {}),
      reason: engineStopped
        ? '已检测到 MttVDD 虚拟显示驱动，启动服务后可在此启停和调整分辨率。'
        : outputs.length
          ? '已检测到共享虚拟显示器。请在 Windows 或驱动控制面板中启停和修改模式。'
          : '驱动已安装。支持无线副屏的客户端连接时会尝试自动启用虚拟屏。如果驱动尚未提供虚拟屏，请在驱动控制面板中启用一个。'
    };
  }

  return {
    getStatus() {
      pending ??= inspect().finally(() => {pending = undefined;});
      return pending;
    },
    async apply(payload) {
      if (typeof setManagedDisplay === 'function' && (platform === 'win32' || (!probe && platform === 'darwin'))) {
        return setManagedDisplay(payload);
      }
      const error = new Error('QLink 无法更改由系统或其他应用管理的虚拟显示器。');
      error.code = 'DISPLAY_NOT_OWNED';
      throw error;
    },
    async teardown() {
      await pending?.catch(() => {});
      await nativeProbe?.dispose();
    }
  };
}

module.exports = {createVirtualDisplay};
