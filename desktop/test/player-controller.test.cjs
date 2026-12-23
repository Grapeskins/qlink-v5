const assert = require('node:assert/strict');
const { EventEmitter } = require('node:events');
const { PassThrough } = require('node:stream');
const { test } = require('node:test');
const {
  createPlayerController,
  resolveLaunchNetworkPlan,
  resolvePacketSize
} = require('../lib/player-controller.cjs');

class FakePlayerProcess extends EventEmitter {
  constructor(args) {
    super();
    this.args = args;
    this.stdin = new PassThrough();
    this.stdout = new PassThrough();
    this.stderr = new PassThrough();
    this.commands = [];
    this.stdin.setEncoding('utf8');
    let buf = '';
    this.stdin.on('data', (chunk) => {
      buf += chunk;
      while (true) {
        const idx = buf.indexOf('\n');
        if (idx === -1) break;
        const line = buf.slice(0, idx).trim();
        buf = buf.slice(idx + 1);
        if (line) this.commands.push(JSON.parse(line));
      }
    });
  }
  emitEvent(ev) {
    this.stdout.write(`${JSON.stringify(ev)}\n`);
  }
  kill(signal) {
    queueMicrotask(() => this.emit('exit', 0, signal));
  }
}

test('player controller sends secrets via stdin NDJSON only, never argv, and handles events', async () => {
  let spawnedProc = null;
  const controller = createPlayerController({
    binaryPath: '/opt/sidelantern/sidelantern-player',
    existsSync: () => true,
    spawn(_bin, args) {
      spawnedProc = new FakePlayerProcess(args);
      return spawnedProc;
    }
  });

  assert.equal(controller.getState().available, true);
  assert.equal(controller.getState().phase, 'idle');

  const secretKey = '0123456789ABCDEF0123456789ABCDEF';
  await controller.start({
    hostId: 'host-1',
    hostName: 'STUDIO-PC',
    appTitle: 'Desktop',
    hostAddress: '192.168.1.28',
    httpPort: 47989,
    httpsPort: 47984,
    rtspSessionUrl: 'rtspenc://192.168.1.28:48010',
    appVersion: '7.1.431.-1',
    gfeVersion: '3.23.0.74',
    serverCodecModeSupport: 65793,
    width: 2560,
    height: 1440,
    fps: 60,
    bitrateKbps: 25000,
    codec: 'hevc',
    hdr: true,
    riKeyHex: secretKey,
    riKeyId: 12345,
    captureSystemKeys: false,
    showStatsOverlay: true,
    mouseMode: 'absolute',
    fullscreen: false,
    title: 'STUDIO-PC · Desktop'
  });

  await new Promise(r => setImmediate(r));
  // Verify argv never contains the AES key!
  assert.deepEqual(spawnedProc.args, ['--ipc-stdio']);
  assert.equal(spawnedProc.args.join(' ').includes(secretKey), false);

  assert.equal(spawnedProc.commands[0].type, 'start');
  assert.equal(spawnedProc.commands[0].riKeyHex, secretKey);
  assert.equal(spawnedProc.commands[0].width, 2560);
  assert.equal(spawnedProc.commands[0].hdr, true);
  assert.equal(spawnedProc.commands[0].mouseMode, 'absolute');
  assert.equal(spawnedProc.commands[0].showStatsOverlay, true);
  assert.equal(controller.getState().hdr, true);
  assert.equal(controller.getState().phase, 'connecting');

  spawnedProc.emitEvent({ type: 'state', phase: 'streaming' });
  spawnedProc.emitEvent({ type: 'stats', fps: 60, decodedFps: 60, rttMs: 3, width: 2560, height: 1440 });
  await new Promise(r => setImmediate(r));
  assert.equal(controller.getState().phase, 'streaming');
  assert.equal(controller.getState().stats.rttMs, 3);

  await controller.setCaptureKeys(true);
  await new Promise(r => setImmediate(r));
  assert.deepEqual(spawnedProc.commands.at(-1), { type: 'set_capture_keys', enabled: true });

  await controller.setStatsOverlay(false);
  await new Promise(r => setImmediate(r));
  assert.deepEqual(spawnedProc.commands.at(-1), { type: 'set_stats_overlay', enabled: false });

  const stopPromise = controller.stop();
  await new Promise(r => setImmediate(r));
  assert.deepEqual(spawnedProc.commands.at(-1), { type: 'stop' });
  spawnedProc.emit('exit', 0, null);
  await stopPromise;
  assert.equal(controller.getState().phase, 'idle');
});

test('player controller reports PLAYER_BINARY_MISSING cleanly when binary is not yet installed', async () => {
  const controller = createPlayerController({
    binaryPath: '/nonexistent/sidelantern-player',
    existsSync: () => false
  });
  assert.equal(controller.getState().available, false);
  await assert.rejects(
    () => controller.start({
      hostAddress: '127.0.0.1',
      rtspSessionUrl: 'rtsp://127.0.0.1:48010',
      riKeyHex: '00112233445566778899AABBCCDDEEFF'
    }),
    (err) => err.code === 'PLAYER_BINARY_MISSING'
  );
  assert.equal(controller.getState().phase, 'error');
});

test('player controller forwards stderr chunks and lifecycle events to onLog without leaking riKeyHex', async () => {
  let spawnedProc = null;
  const logged = [];
  const controller = createPlayerController({
    binaryPath: '/opt/sidelantern/sidelantern-player',
    existsSync: () => true,
    spawn(_bin, args) {
      spawnedProc = new FakePlayerProcess(args);
      return spawnedProc;
    },
    onLog(data, isChunk) {
      logged.push({ text: Buffer.isBuffer(data) ? data.toString('utf8') : String(data), isChunk });
    }
  });

  const secretKey = 'FEDCBA9876543210FEDCBA9876543210';
  await controller.start({
    hostId: 'host-1',
    hostName: 'STUDIO-PC',
    hostAddress: '192.168.1.28',
    rtspSessionUrl: 'rtspenc://192.168.1.28:48010',
    riKeyHex: secretKey,
    width: 3024,
    height: 1964,
    fps: 60,
    bitrateKbps: 25000,
    codec: 'hevc'
  });

  spawnedProc.stderr.write('[decoder] setup ok codec=hevc 3024x1964@60fps mode=videotoolbox\n');
  spawnedProc.emitEvent({ type: 'state', phase: 'streaming', message: 'Streaming' });
  spawnedProc.emitEvent({ type: 'error', code: 'STAGE_FAILED', message: 'RTSP failed' });
  await new Promise(r => setImmediate(r));

  const stopPromise = controller.stop();
  await new Promise(r => setImmediate(r));
  spawnedProc.emit('exit', 0, null);
  await stopPromise;

  const combined = logged.map(entry => entry.text).join('\n');
  assert.match(combined, /3024x1964@60fps/);
  assert.match(combined, /setup ok codec=hevc/);
  assert.match(combined, /state phase=streaming/);
  assert.match(combined, /error code=STAGE_FAILED/);
  assert.match(combined, /exit code=0/);
  assert.equal(combined.includes(secretKey), false);
});

test('resolveLaunchNetworkPlan waits for direct P2P on Tailscale and caps session bitrate on relay without mutating settings', async () => {
  const waitCalls = [];

  // LAN skips waitForDirect and uses 1392B packets
  const lanPlan = await resolveLaunchNetworkPlan({
    route: 'lan',
    targetIp: '192.168.1.28',
    configuredBitrateKbps: 80000,
    waitForDirect: async () => { waitCalls.push('unexpected'); }
  });
  assert.equal(waitCalls.length, 0);
  assert.equal(lanPlan.effectiveBitrateKbps, 80000);
  assert.equal(lanPlan.packetSize, 1392);
  assert.equal(lanPlan.relayMode, false);
  assert.equal(lanPlan.relayBitrateCapped, false);

  // Tailscale already direct skips waitForDirect and uses 1024B packets
  const directPlan = await resolveLaunchNetworkPlan({
    route: 'tailscale',
    targetIp: '100.64.0.21',
    initialConnectionMode: 'direct',
    configuredBitrateKbps: 30000,
    waitForDirect: async () => { waitCalls.push('unexpected'); }
  });
  assert.equal(waitCalls.length, 0);
  assert.equal(directPlan.effectiveBitrateKbps, 30000);
  assert.equal(directPlan.packetSize, 1024);
  assert.equal(directPlan.relayBitrateCapped, false);

  // Tailscale upgrades from relay to direct inside 1500ms wait -> full bitrate preserved
  const upgradedPlan = await resolveLaunchNetworkPlan({
    route: 'tailscale',
    targetIp: '100.64.0.21',
    initialConnectionMode: 'relay',
    configuredBitrateKbps: 30000,
    waitForDirect: async (ip, timeoutMs) => {
      waitCalls.push([ip, timeoutMs]);
      return { targetIp: ip, connectionMode: 'direct', relay: '', directIpFamily: 'ipv4' };
    }
  });
  assert.deepEqual(waitCalls, [['100.64.0.21', 1500]]);
  assert.equal(upgradedPlan.effectiveBitrateKbps, 30000);
  assert.equal(upgradedPlan.packetSize, 1024);
  assert.equal(upgradedPlan.relayMode, false);
  assert.equal(upgradedPlan.relayBitrateCapped, false);

  // Tailscale still relay after wait -> caps session bitrate to 6000 kbps
  const relayCappedPlan = await resolveLaunchNetworkPlan({
    route: 'tailscale',
    targetIp: '100.64.0.21',
    initialConnectionMode: 'idle',
    configuredBitrateKbps: 30000,
    waitForDirect: async (ip) => ({ targetIp: ip, connectionMode: 'relay', relay: 'hkg', directIpFamily: '' })
  });
  assert.equal(relayCappedPlan.effectiveBitrateKbps, 6000);
  assert.equal(relayCappedPlan.packetSize, 1024);
  assert.equal(relayCappedPlan.relayMode, true);
  assert.equal(relayCappedPlan.relayBitrateCapped, true);

  // Tailscale still relay when user bitrate is already <= 6000 kbps -> keeps 4000 kbps, relayMode true
  const relayLowBitratePlan = await resolveLaunchNetworkPlan({
    route: 'tailscale',
    targetIp: '100.64.0.21',
    initialConnectionMode: 'relay',
    configuredBitrateKbps: 4000,
    waitForDirect: async (ip) => ({ targetIp: ip, connectionMode: 'relay', relay: 'hkg', directIpFamily: '' })
  });
  assert.equal(relayLowBitratePlan.effectiveBitrateKbps, 4000);
  assert.equal(relayLowBitratePlan.relayMode, true);
  assert.equal(relayLowBitratePlan.relayBitrateCapped, false);
});

test('player controller enforces route-aware packetSize (1392B LAN vs 1024B Tailscale/loopback) and tracks relay state', async () => {
  assert.equal(resolvePacketSize({ route: 'lan', hostAddress: '192.168.1.28' }), 1392);
  assert.equal(resolvePacketSize({ route: 'wan', hostAddress: '101.67.158.80' }), 1360);
  assert.equal(resolvePacketSize({ route: 'auto', hostAddress: '101.67.158.80' }), 1360);
  assert.equal(resolvePacketSize({ route: 'remote', hostAddress: '127.0.0.1', packetSize: 1392 }), 1200);
  assert.equal(resolvePacketSize({ route: 'mesh:easytier', hostAddress: '10.126.126.1' }), 1200);
  assert.equal(resolvePacketSize({ route: 'tailscale', hostAddress: '127.0.0.1', packetSize: 1392 }), 1024);
  assert.equal(resolvePacketSize({ route: 'auto', hostAddress: '127.0.0.1' }), 1024);
  assert.equal(resolvePacketSize({ route: 'auto', hostAddress: '100.64.0.42' }), 1024);
  assert.equal(resolvePacketSize({ route: 'auto', hostAddress: '192.168.1.28' }), 1392);

  let spawnedProc = null;
  const controller = createPlayerController({
    binaryPath: '/opt/sidelantern/sidelantern-player',
    existsSync: () => true,
    spawn(_bin, args) {
      spawnedProc = new FakePlayerProcess(args);
      return spawnedProc;
    }
  });

  await controller.start({
    hostId: 'ts:100.64.0.21:47989',
    hostName: 'STUDIO-PC',
    hostAddress: '127.0.0.1',
    rtspSessionUrl: 'rtsp://127.0.0.1:50003',
    riKeyHex: '0123456789ABCDEF0123456789ABCDEF',
    route: 'tailscale',
    packetSize: 1392,
    bitrateKbps: 6000,
    relayMode: true,
    relayBitrateCapped: true
  });
  await new Promise(r => setImmediate(r));
  assert.equal(spawnedProc.commands[0].route, 'tailscale');
  assert.equal(spawnedProc.commands[0].packetSize, 1024);
  assert.equal(controller.getState().relayMode, true);
  assert.equal(controller.getState().relayBitrateCapped, true);

  const stopPromise = controller.stop();
  await new Promise(r => setImmediate(r));
  spawnedProc.emit('exit', 0, null);
  await stopPromise;
  assert.equal(controller.getState().relayMode, false);
  assert.equal(controller.getState().relayBitrateCapped, false);
});

test('player controller formats overlay loopback connection errors without leaking 127.0.0.1:<port> while keeping raw logs', async () => {
  let spawnedProc = null;
  const logged = [];
  const controller = createPlayerController({
    binaryPath: '/opt/sidelantern/sidelantern-player',
    existsSync: () => true,
    getLanguage: () => 'en',
    spawn(_bin, args) {
      spawnedProc = new FakePlayerProcess(args);
      return spawnedProc;
    },
    onLog(data) {
      logged.push(Buffer.isBuffer(data) ? data.toString('utf8') : String(data));
    }
  });

  await controller.start({
    hostId: 'ts:100.64.0.21:47989',
    hostName: 'Mac-Studio',
    hostAddress: '127.0.0.1',
    targetHostAddress: '100.64.0.21',
    rtspSessionUrl: 'rtsp://127.0.0.1:50003',
    riKeyHex: '0123456789ABCDEF0123456789ABCDEF',
    route: 'tailscale'
  });

  spawnedProc.emitEvent({
    type: 'error',
    code: 'STAGE_FAILED',
    message: 'RTSP connect failed to 127.0.0.1:50003: ECONNREFUSED'
  });
  await new Promise(r => setImmediate(r));

  const state = controller.getState();
  assert.equal(state.phase, 'error');
  assert.match(state.error, /Mac-Studio/);
  assert.match(state.error, /offline|exited/i);
  assert.equal(state.error.includes('127.0.0.1'), false);
  assert.equal(state.error.includes('50003'), false);

  const combinedLogs = logged.join('\n');
  assert.match(combinedLogs, /127\.0\.0\.1:50003/);
  assert.match(combinedLogs, /ECONNREFUSED/);

  const stopPromise = controller.stop();
  await new Promise(r => setImmediate(r));
  spawnedProc.emit('exit', 0, null);
  await stopPromise;
});

test('player controller preserves structured formatted error when process immediately exits with code 1', async () => {
  let spawnedProc = null;
  const controller = createPlayerController({
    binaryPath: '/opt/sidelantern/sidelantern-player',
    existsSync: () => true,
    getLanguage: () => 'zh-CN',
    spawn(_bin, args) {
      spawnedProc = new FakePlayerProcess(args);
      return spawnedProc;
    }
  });

  await controller.start({
    hostId: 'ts:100.64.0.21:47989',
    hostName: 'Mac-Studio',
    appTitle: 'Desktop',
    hostAddress: '127.0.0.1',
    targetHostAddress: '100.64.0.21',
    rtspSessionUrl: 'rtsp://127.0.0.1:54321',
    riKeyHex: '0123456789ABCDEF0123456789ABCDEF',
    route: 'tailscale',
    relayMode: true,
    relayBitrateCapped: true
  });

  spawnedProc.emitEvent({
    type: 'error',
    code: 'STAGE_FAILED',
    message: 'connect ECONNREFUSED 127.0.0.1:54321'
  });
  await new Promise(r => setImmediate(r));
  spawnedProc.emit('exit', 1, null);
  await new Promise(r => setImmediate(r));

  const afterErrorExit = controller.getState();
  assert.equal(afterErrorExit.phase, 'error');
  assert.match(afterErrorExit.error, /Mac-Studio/);
  assert.match(afterErrorExit.error, /离线|退出/);
  assert.equal(afterErrorExit.error.includes('播放器异常退出'), false);
  assert.equal(afterErrorExit.error.includes('127.0.0.1'), false);
  assert.equal(afterErrorExit.error.includes('54321'), false);
  assert.equal(afterErrorExit.hostId, null);
  assert.equal(afterErrorExit.hostName, '');
  assert.equal(afterErrorExit.appTitle, '');
  assert.equal(afterErrorExit.stats, null);
  assert.equal(afterErrorExit.relayMode, false);
  assert.equal(afterErrorExit.relayBitrateCapped, false);

  // Non-zero exit without a prior structured error still falls back to generic abnormal-exit text
  await controller.start({
    hostId: 'host-2',
    hostName: 'Office-PC',
    hostAddress: '192.168.1.28',
    rtspSessionUrl: 'rtsp://192.168.1.28:48010',
    riKeyHex: '0123456789ABCDEF0123456789ABCDEF',
    route: 'lan'
  });
  spawnedProc.emit('exit', 1, null);
  await new Promise(r => setImmediate(r));

  const afterCrashExit = controller.getState();
  assert.equal(afterCrashExit.phase, 'error');
  assert.equal(afterCrashExit.error, '播放器异常退出（1）。');

  // Signal termination reports the signal even if an error event occurred earlier
  await controller.start({
    hostId: 'host-3',
    hostName: 'Office-PC',
    hostAddress: '192.168.1.28',
    rtspSessionUrl: 'rtsp://192.168.1.28:48010',
    riKeyHex: '0123456789ABCDEF0123456789ABCDEF',
    route: 'lan'
  });
  spawnedProc.emitEvent({
    type: 'error',
    code: 'STAGE_FAILED',
    message: 'connect ECONNREFUSED 127.0.0.1:54321'
  });
  await new Promise(r => setImmediate(r));
  spawnedProc.emit('exit', null, 'SIGSEGV');
  await new Promise(r => setImmediate(r));
  assert.equal(controller.getState().error, '播放器异常退出（SIGSEGV）。');
});

test('player controller forwards mic mTLS fields and live setMicMode IPC command', async () => {
  let spawnedProc = null;
  const controller = createPlayerController({
    binaryPath: '/opt/sidelantern/sidelantern-player',
    existsSync: () => true,
    spawn(_bin, args) {
      spawnedProc = new FakePlayerProcess(args);
      return spawnedProc;
    }
  });

  await controller.start({
    hostId: 'host-mic',
    hostName: 'MacHost',
    hostAddress: '127.0.0.1',
    httpsPort: 47984,
    rtspSessionUrl: 'rtsp://127.0.0.1:48010',
    riKeyHex: '0123456789ABCDEF0123456789ABCDEF',
    hostHeader: '100.64.0.5:47984',
    clientCertPem: 'CLIENT_CERT',
    clientKeyPem: 'CLIENT_KEY',
    serverCertPem: 'SERVER_CERT',
    micMode: 'manual'
  });

  const startCmd = spawnedProc.commands[0];
  assert.equal(startCmd.hostHeader, '100.64.0.5:47984');
  assert.equal(startCmd.clientCertPem, 'CLIENT_CERT');
  assert.equal(startCmd.clientKeyPem, 'CLIENT_KEY');
  assert.equal(startCmd.serverCertPem, 'SERVER_CERT');
  assert.equal(startCmd.micMode, 'manual');

  await controller.setMicMode('off');
  const modeCmd = spawnedProc.commands[1];
  assert.deepEqual(modeCmd, { type: 'set_mic_mode', mode: 'off' });

  const stopPromise = controller.stop();
  await new Promise(r => setImmediate(r));
  spawnedProc.emit('exit', 0, null);
  await stopPromise;
});

