const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');

const {
  COREAUDIOD_RESTARTED_MARKER,
  COREAUDIOD_RESTART_FAILED_MARKER,
  DEVICE_NAME,
  WIN_STEAM_MIC_INF_NAME,
  buildWinSteamInfCandidates,
  createVirtualMicManager,
  extractAudioDeviceNames,
  parseRegQueryValue
} = require('../lib/virtual-mic.cjs');

function audioProfileJson(deviceNames) {
  return JSON.stringify({
    SPAudioDataType: [
      {
        _name: 'coreaudio_device',
        _items: deviceNames.map((name) => ({
          _name: name,
          coreaudio_device_input: 1,
          coreaudio_device_manufacturer: name === DEVICE_NAME ? 'SideLantern' : 'Apple Inc.'
        }))
      }
    ]
  });
}

function bundledDriverPaths() {
  return new Set([
    '/Applications/SideLantern.app/Contents/Resources/drivers/SideLanternMic.driver',
    '/Applications/SideLantern.app/Contents/Resources/drivers/SideLanternMic.driver/Contents/MacOS/SideLanternMic',
    '/Applications/SideLantern.app/Contents/Resources/drivers/SideLanternMic.driver/Contents/Info.plist'
  ]);
}

test('createVirtualMicManager reports unsupported OS platforms cleanly', async () => {
  const manager = createVirtualMicManager({ platform: 'linux' });
  assert.deepEqual(manager.getStatus(), {
    platform: 'linux',
    supported: false,
    installed: false,
    bundled: false,
    bundledPath: '',
    installPath: ''
  });
  await assert.rejects(manager.install(), /无需手动安装/);
  await assert.rejects(manager.uninstall(), /无需手动卸载/);
});

test('buildWinSteamInfCandidates and parseRegQueryValue normalize and deduplicate Steam INF paths', () => {
  const regOut = [
    'HKEY_CURRENT_USER\\Software\\Valve\\Steam',
    '    SteamPath    REG_SZ    D:/Games/Steam/'
  ].join('\r\n');
  const parsedRoot = parseRegQueryValue(regOut, 'SteamPath');
  assert.equal(parsedRoot, 'D:\\Games\\Steam');

  const candidates = buildWinSteamInfCandidates({
    env: {
      'CommonProgramFiles(x86)': 'C:\\Program Files (x86)\\Common Files',
      CommonProgramFiles: 'C:\\Program Files\\Common Files'
    },
    steamRoots: [parsedRoot, 'c:/program files (x86)/common files/Steam'],
    arch: 'x64'
  });
  assert.deepEqual(candidates, [
    `C:\\Program Files (x86)\\Common Files\\Steam\\drivers\\Windows10\\x64\\${WIN_STEAM_MIC_INF_NAME}`,
    `C:\\Program Files\\Common Files\\Steam\\drivers\\Windows10\\x64\\${WIN_STEAM_MIC_INF_NAME}`,
    `D:\\Games\\Steam\\drivers\\Windows10\\x64\\${WIN_STEAM_MIC_INF_NAME}`
  ]);
});

test('win32 virtual mic reports ready state from managed host API', async () => {
  const manager = createVirtualMicManager({
    platform: 'win32',
    arch: 'x64',
    env: { 'CommonProgramFiles(x86)': 'C:\\Program Files (x86)\\Common Files' },
    existsSync: () => false,
    getManagedVirtualMic: async () => ({
      platform: 'win32',
      supported: true,
      steamInstalled: true,
      driverInfFound: true,
      endpointsReady: true,
      installed: true,
      driverInfPath: 'C:\\Program Files (x86)\\Common Files\\Steam\\drivers\\Windows10\\x64\\SteamStreamingMicrophone.inf'
    })
  });

  const status = await manager.refreshStatus();
  assert.equal(status.platform, 'win32');
  assert.equal(status.supported, true);
  assert.equal(status.steamInstalled, true);
  assert.equal(status.driverInfFound, true);
  assert.equal(status.endpointsReady, true);
  assert.equal(status.installed, true);
  assert.equal(manager.getStatus().installed, true);

  const installResult = await manager.install();
  assert.equal(installResult.deviceReady, true);
  assert.equal(installResult.needsReboot, false);
  await assert.rejects(manager.uninstall(), /复用 Steam 自带驱动/);
});

test('win32 virtual mic installs via host API when Steam is present and endpoints are missing', async () => {
  let endpointsReady = false;
  let installCalls = 0;

  const manager = createVirtualMicManager({
    platform: 'win32',
    arch: 'x64',
    env: { 'CommonProgramFiles(x86)': 'C:\\Program Files (x86)\\Common Files' },
    existsSync: () => false,
    getManagedVirtualMic: async () => ({
      platform: 'win32',
      supported: true,
      steamInstalled: true,
      driverInfFound: true,
      endpointsReady,
      installed: endpointsReady,
      driverInfPath: 'C:\\Program Files (x86)\\Common Files\\Steam\\drivers\\Windows10\\x64\\SteamStreamingMicrophone.inf'
    }),
    installManagedVirtualMic: async () => {
      installCalls += 1;
      endpointsReady = true;
      return { ok: true, endpointsReady: true, installed: true };
    }
  });

  const before = await manager.refreshStatus();
  assert.equal(before.steamInstalled, true);
  assert.equal(before.driverInfFound, true);
  assert.equal(before.endpointsReady, false);

  const after = await manager.install();
  assert.equal(installCalls, 1);
  assert.equal(after.endpointsReady, true);
  assert.equal(after.installed, true);
  assert.equal(after.deviceReady, true);
  assert.equal(after.needsReboot, false);
});

test('win32 virtual mic falls back to elevated pnputil when host API requires elevation or engine is stopped', async () => {
  const infPath = 'C:\\Program Files (x86)\\Common Files\\Steam\\drivers\\Windows10\\x64\\SteamStreamingMicrophone.inf';
  let endpointCount = 0;
  let clock = 0;
  const execCalls = [];

  const manager = createVirtualMicManager({
    platform: 'win32',
    arch: 'x64',
    env: { SystemRoot: 'C:\\Windows', 'CommonProgramFiles(x86)': 'C:\\Program Files (x86)\\Common Files' },
    existsSync: (target) => target === 'C:\\Program Files (x86)\\Common Files\\Steam' || target === infPath,
    now: () => clock,
    sleep: async (ms) => {
      clock += ms;
    },
    waitTimeoutMs: 2000,
    pollIntervalMs: 200,
    getManagedVirtualMic: async () => ({
      platform: 'win32',
      supported: true,
      steamInstalled: true,
      driverInfFound: true,
      endpointsReady: endpointCount >= 2,
      installed: endpointCount >= 2,
      driverInfPath: infPath
    }),
    installManagedVirtualMic: async () => ({
      ok: false,
      requiresElevation: true,
      error: 'Administrator privileges are required.'
    }),
    runExec: async (cmd, args) => {
      execCalls.push({ cmd, args });
      if (/powershell\.exe$/i.test(cmd)) {
        endpointCount = 2;
        return { stdout: 'PNPUTIL_EXIT=0\r\n', stderr: '' };
      }
      return { stdout: '', stderr: '' };
    }
  });

  const result = await manager.install();
  assert.equal(result.endpointsReady, true);
  assert.equal(result.deviceReady, true);
  assert.equal(result.needsReboot, false);
  assert.equal(execCalls.length, 1);
  assert.match(execCalls[0].args.join(' '), /\/add-driver "\' \+ \'C:\\Program Files \(x86\)\\Common Files\\Steam\\drivers\\Windows10\\x64\\SteamStreamingMicrophone\.inf\' \+ \'" \/install/);
});

test('win32 virtual mic rejects missing PNPUTIL_EXIT marker and unsafe INF paths', async () => {
  const infPath = 'C:\\Program Files (x86)\\Common Files\\Steam\\drivers\\Windows10\\x64\\SteamStreamingMicrophone.inf';

  const missingMarker = createVirtualMicManager({
    platform: 'win32',
    arch: 'x64',
    env: { SystemRoot: 'C:\\Windows', 'CommonProgramFiles(x86)': 'C:\\Program Files (x86)\\Common Files' },
    existsSync: (target) => target === infPath,
    getManagedVirtualMic: async () => ({
      platform: 'win32',
      supported: true,
      steamInstalled: true,
      driverInfFound: true,
      endpointsReady: false,
      installed: false,
      driverInfPath: infPath
    }),
    runExec: async () => ({ stdout: '', stderr: '' })
  });
  await assert.rejects(missingMarker.install(), /未能获取驱动安装退出状态/);

  const badQuotePath = createVirtualMicManager({
    platform: 'win32',
    arch: 'x64',
    env: { SystemRoot: 'C:\\Windows', 'CommonProgramFiles(x86)': 'C:\\Program Files (x86)\\Common Files' },
    existsSync: () => false,
    getManagedVirtualMic: async () => ({
      platform: 'win32',
      supported: true,
      steamInstalled: true,
      driverInfFound: true,
      endpointsReady: false,
      installed: false,
      driverInfPath: 'C:\\Bad"Path\\SteamStreamingMicrophone.inf'
    }),
    runExec: async () => ({ stdout: 'PNPUTIL_EXIT=0\r\n', stderr: '' })
  });
  await assert.rejects(badQuotePath.install(), /无效的 Steam 虚拟麦克风驱动路径/);
});

test('win32 virtual mic handles no-Steam state locally and rejects driver installation cleanly', async () => {
  const manager = createVirtualMicManager({
    platform: 'win32',
    arch: 'x64',
    env: { SystemRoot: 'C:\\Windows', 'CommonProgramFiles(x86)': 'C:\\Program Files (x86)\\Common Files' },
    existsSync: () => false,
    runExec: async () => {
      throw new Error('reg key not found');
    }
  });

  const status = await manager.refreshStatus();
  assert.equal(status.platform, 'win32');
  assert.equal(status.supported, true);
  assert.equal(status.steamInstalled, false);
  assert.equal(status.driverInfFound, false);
  assert.equal(status.endpointsReady, false);
  assert.equal(status.installed, false);
  assert.equal(status.driverInfPath, '');
  await assert.rejects(manager.install(), /仅支持已安装 Steam/);
});

test('extractAudioDeviceNames extracts only real CoreAudio device entries', () => {
  const parsed = JSON.parse(audioProfileJson(['Built-in Microphone', DEVICE_NAME]));
  assert.deepEqual(extractAudioDeviceNames(parsed.SPAudioDataType), ['Built-in Microphone', DEVICE_NAME]);
});

test('createVirtualMicManager installs with killall fallback chain, waits for device enumeration, and uninstalls cleanly', async () => {
  const existing = bundledDriverPaths();
  const osascriptCalls = [];
  const sleepCalls = [];
  let clock = 1000;
  let pgrepCalls = 0;
  let profilerCalls = 0;
  let phase = 'before-install';

  const manager = createVirtualMicManager({
    platform: 'darwin',
    installPath: '/Library/Audio/Plug-Ins/HAL/SideLanternMic.driver',
    resourcesPath: '/Applications/SideLantern.app/Contents/Resources',
    repoRoot: '/tmp/sidelantern-repo',
    existsSync: (target) => existing.has(target),
    now: () => clock,
    sleep: async (ms) => {
      sleepCalls.push(ms);
      clock += ms;
    },
    waitTimeoutMs: 5000,
    pollIntervalMs: 400,
    runExec: async (cmd, args) => {
      if (cmd === '/usr/bin/osascript') {
        osascriptCalls.push({ cmd, args });
        if (args[1].includes('ditto ')) {
          existing.add('/Library/Audio/Plug-Ins/HAL/SideLanternMic.driver/Contents/MacOS/SideLanternMic');
          phase = 'after-install';
          pgrepCalls = 0;
          profilerCalls = 0;
        } else if (args[1].includes('rm -rf ')) {
          existing.delete('/Library/Audio/Plug-Ins/HAL/SideLanternMic.driver/Contents/MacOS/SideLanternMic');
          phase = 'after-uninstall';
          pgrepCalls = 0;
          profilerCalls = 0;
        }
        return { stdout: `${COREAUDIOD_RESTARTED_MARKER}\n`, stderr: '' };
      }
      if (cmd === '/usr/bin/pgrep') {
        if (phase === 'before-install') {
          return { stdout: '735\n', stderr: '' };
        }
        if (phase === 'after-install') {
          pgrepCalls += 1;
          if (pgrepCalls === 1) return { stdout: '735\n', stderr: '' }; // old PID still exiting
          if (pgrepCalls === 2) throw new Error('not running'); // respawning
          return { stdout: '1842\n', stderr: '' }; // new coreaudiod PID
        }
        if (phase === 'before-uninstall') {
          return { stdout: '1842\n', stderr: '' };
        }
        pgrepCalls += 1;
        if (pgrepCalls === 1) return { stdout: '1842\n', stderr: '' };
        return { stdout: '2099\n', stderr: '' };
      }
      if (cmd === '/usr/sbin/system_profiler') {
        profilerCalls += 1;
        if (phase === 'after-install') {
          // First probe after restart does not list the HAL plugin yet; second probe enumerates it.
          if (profilerCalls === 1) {
            return { stdout: audioProfileJson(['MacBook Pro Microphone']), stderr: '' };
          }
          return { stdout: audioProfileJson(['MacBook Pro Microphone', DEVICE_NAME]), stderr: '' };
        }
        return { stdout: audioProfileJson(['MacBook Pro Microphone']), stderr: '' };
      }
      throw new Error(`unexpected command: ${cmd}`);
    }
  });

  const before = manager.getStatus();
  assert.equal(before.supported, true);
  assert.equal(before.bundled, true);
  assert.equal(before.installed, false);
  assert.equal(before.needsReboot, false);

  const afterInstall = await manager.install();
  assert.equal(afterInstall.installed, true);
  assert.equal(afterInstall.coreAudioRestarted, true);
  assert.equal(afterInstall.deviceReady, true);
  assert.equal(afterInstall.needsReboot, false);
  assert.equal(osascriptCalls.length, 1);
  assert.equal(osascriptCalls[0].cmd, '/usr/bin/osascript');
  assert.match(osascriptCalls[0].args[1], /ditto .*SideLanternMic\.driver/);
  assert.match(osascriptCalls[0].args[1], /chmod -R a\+rX,go-w /);
  assert.match(osascriptCalls[0].args[1], /\/usr\/bin\/killall coreaudiod/);
  assert.match(osascriptCalls[0].args[1], /\/bin\/launchctl kill SIGTERM system\/com\.apple\.audio\.coreaudiod/);
  assert.doesNotMatch(osascriptCalls[0].args[1], /kickstart/i);
  assert.match(osascriptCalls[0].args[1], /with administrator privileges/);
  assert.equal(sleepCalls.length, 3);

  phase = 'before-uninstall';
  const afterUninstall = await manager.uninstall();
  assert.equal(afterUninstall.installed, false);
  assert.equal(afterUninstall.coreAudioRestarted, true);
  assert.equal(afterUninstall.deviceReady, false);
  assert.equal(afterUninstall.needsReboot, false);
  assert.equal(osascriptCalls.length, 2);
  assert.match(osascriptCalls[1].args[1], /rm -rf .*SideLanternMic\.driver/);
  assert.match(osascriptCalls[1].args[1], /\/usr\/bin\/killall coreaudiod/);
  assert.doesNotMatch(osascriptCalls[1].args[1], /kickstart/i);

  if (process.platform !== 'win32') {
    for (const call of osascriptCalls) {
      const match = /^do shell script "(.+)" with administrator privileges$/.exec(call.args[1]);
      assert.ok(match, 'expected do shell script wrapper');
      const unescapedShell = match[1].replace(/\\"/g, '"').replace(/\\\\/g, '\\');
      execFileSync('/bin/sh', ['-n', '-c', unescapedShell]);
    }
  }
});

test('createVirtualMicManager returns friendly reboot guidance instead of failing when coreaudiod restart fails', async () => {
  const existing = bundledDriverPaths();
  let profilerCalled = false;

  const manager = createVirtualMicManager({
    platform: 'darwin',
    installPath: '/Library/Audio/Plug-Ins/HAL/SideLanternMic.driver',
    resourcesPath: '/Applications/SideLantern.app/Contents/Resources',
    repoRoot: '/tmp/sidelantern-repo',
    existsSync: (target) => existing.has(target),
    runExec: async (cmd, args) => {
      if (cmd === '/usr/bin/pgrep') {
        return { stdout: '735\n', stderr: '' };
      }
      if (cmd === '/usr/bin/osascript') {
        if (args[1].includes('ditto ')) {
          existing.add('/Library/Audio/Plug-Ins/HAL/SideLanternMic.driver/Contents/MacOS/SideLanternMic');
        } else if (args[1].includes('rm -rf ')) {
          existing.delete('/Library/Audio/Plug-Ins/HAL/SideLanternMic.driver/Contents/MacOS/SideLanternMic');
        }
        return { stdout: `${COREAUDIOD_RESTART_FAILED_MARKER}\n`, stderr: '' };
      }
      if (cmd === '/usr/sbin/system_profiler') {
        profilerCalled = true;
      }
      return { stdout: '', stderr: '' };
    }
  });

  const installedResult = await manager.install();
  assert.equal(installedResult.installed, true);
  assert.equal(installedResult.coreAudioRestarted, false);
  assert.equal(installedResult.deviceReady, false);
  assert.equal(installedResult.needsReboot, true);
  assert.match(installedResult.message, /注销或重启 Mac/);
  assert.equal(manager.getStatus().needsReboot, true);
  assert.equal(profilerCalled, false);

  const uninstalledResult = await manager.uninstall();
  assert.equal(uninstalledResult.installed, false);
  assert.equal(uninstalledResult.coreAudioRestarted, false);
  assert.equal(uninstalledResult.needsReboot, true);
  assert.match(uninstalledResult.message, /注销或重启 Mac/);
  assert.equal(manager.getStatus().needsReboot, true);
});

test('createVirtualMicManager stops polling at bounded timeout and reports needsReboot when device does not appear', async () => {
  const existing = bundledDriverPaths();
  let clock = 0;
  let sleepTotal = 0;

  const manager = createVirtualMicManager({
    platform: 'darwin',
    installPath: '/Library/Audio/Plug-Ins/HAL/SideLanternMic.driver',
    resourcesPath: '/Applications/SideLantern.app/Contents/Resources',
    repoRoot: '/tmp/sidelantern-repo',
    existsSync: (target) => existing.has(target),
    now: () => clock,
    sleep: async (ms) => {
      sleepTotal += ms;
      clock += ms;
    },
    waitTimeoutMs: 1000,
    pollIntervalMs: 300,
    runExec: async (cmd, args) => {
      if (cmd === '/usr/bin/pgrep') {
        return { stdout: existing.has('/Library/Audio/Plug-Ins/HAL/SideLanternMic.driver/Contents/MacOS/SideLanternMic') ? '900\n' : '800\n', stderr: '' };
      }
      if (cmd === '/usr/bin/osascript') {
        if (args[1].includes('ditto ')) {
          existing.add('/Library/Audio/Plug-Ins/HAL/SideLanternMic.driver/Contents/MacOS/SideLanternMic');
        } else if (args[1].includes('rm -rf ')) {
          existing.delete('/Library/Audio/Plug-Ins/HAL/SideLanternMic.driver/Contents/MacOS/SideLanternMic');
        }
        return { stdout: `${COREAUDIOD_RESTARTED_MARKER}\n`, stderr: '' };
      }
      if (cmd === '/usr/sbin/system_profiler') {
        // Install never enumerates SideLantern Virtual Mic; uninstall keeps enumerating it.
        const names = existing.has('/Library/Audio/Plug-Ins/HAL/SideLanternMic.driver/Contents/MacOS/SideLanternMic')
          ? ['MacBook Pro Microphone']
          : ['MacBook Pro Microphone', DEVICE_NAME];
        return { stdout: audioProfileJson(names), stderr: '' };
      }
      throw new Error(`unexpected command: ${cmd}`);
    }
  });

  const installResult = await manager.install();
  assert.equal(installResult.installed, true);
  assert.equal(installResult.coreAudioRestarted, true);
  assert.equal(installResult.deviceReady, false);
  assert.equal(installResult.needsReboot, true);
  assert.match(installResult.message, /注销或重启 Mac/);
  assert.equal(sleepTotal, 1000);

  sleepTotal = 0;
  const uninstallResult = await manager.uninstall();
  assert.equal(uninstallResult.installed, false);
  assert.equal(uninstallResult.coreAudioRestarted, true);
  assert.equal(uninstallResult.deviceReady, true);
  assert.equal(uninstallResult.needsReboot, true);
  assert.match(uninstallResult.message, /注销或重启 Mac/);
  assert.equal(sleepTotal, 1000);
});

test('createVirtualMicManager rejects incomplete driver bundle', async () => {
  const manager = createVirtualMicManager({
    platform: 'darwin',
    resourcesPath: '/Applications/SideLantern.app/Contents/Resources',
    repoRoot: '/tmp/sidelantern-repo',
    existsSync: (target) =>
      target.endsWith('SideLanternMic.driver') ||
      target.endsWith(path.posix.join('Contents', 'MacOS', 'SideLanternMic'))
  });
  const status = manager.getStatus();
  assert.equal(status.bundled, false);
  await assert.rejects(manager.install(), /未找到内置的 SideLanternMic\.driver/);
});

test('createVirtualMicManager surfaces user cancel clearly', async () => {
  const manager = createVirtualMicManager({
    platform: 'darwin',
    resourcesPath: '/Applications/SideLantern.app/Contents/Resources',
    repoRoot: '/tmp/sidelantern-repo',
    existsSync: (target) =>
      target.endsWith('SideLanternMic.driver') ||
      target.endsWith(path.posix.join('Contents', 'MacOS', 'SideLanternMic')) ||
      target.endsWith(path.posix.join('Contents', 'Info.plist')),
    runExec: async (cmd) => {
      if (cmd === '/usr/bin/pgrep') {
        return { stdout: '735\n', stderr: '' };
      }
      const err = new Error('User canceled.');
      err.stderr = 'execution error: User canceled. (-128)';
      throw err;
    }
  });

  await assert.rejects(manager.install(), /已取消管理员授权/);
});

test('macOS virtual mic installer scripts avoid launchctl kickstart and pass bash syntax check', () => {
  const scripts = [
    path.join(__dirname, '..', 'installer', 'macos', 'install-virtual-mic.sh'),
    path.join(__dirname, '..', 'installer', 'macos', 'uninstall-virtual-mic.sh')
  ];
  for (const scriptPath of scripts) {
    const content = fs.readFileSync(scriptPath, 'utf8');
    assert.doesNotMatch(content, /kickstart/i);
    assert.match(content, /\/usr\/bin\/killall coreaudiod/);
    assert.match(content, /\/bin\/launchctl kill SIGTERM system\/com\.apple\.audio\.coreaudiod/);
    if (process.platform !== 'win32') {
      execFileSync('bash', ['-n', scriptPath]);
    }
  }
});
