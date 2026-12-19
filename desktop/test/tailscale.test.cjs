const assert = require('node:assert/strict');
const { EventEmitter } = require('node:events');
const fs = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const { PassThrough } = require('node:stream');
const { test } = require('node:test');
const { createTailscaleController, formatTailscaleHostname, isAllowedAuthUrl } = require('../lib/tailscale.cjs');

class FakeHelperProcess extends EventEmitter {
  constructor() {
    super();
    this.stdin = new PassThrough();
    this.stdout = new PassThrough();
    this.stderr = new PassThrough();
    this.commands = [];
    this.signals = [];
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

  emitEvent(event) {
    this.stdout.write(`${JSON.stringify(event)}\n`);
  }

  kill(signal) {
    this.signals.push(signal);
    queueMicrotask(() => this.emit('exit', 0, signal));
  }
}

test('formatTailscaleHostname appends -sl-server and strips .local suffix', () => {
  assert.equal(formatTailscaleHostname('MacBook-Pro.local'), 'MacBook-Pro-sl-server');
  assert.equal(formatTailscaleHostname('StudioMac'), 'StudioMac-sl-server');
  assert.equal(formatTailscaleHostname('StudioMac-sl-server'), 'StudioMac-sl-server');
  assert.equal(formatTailscaleHostname(''), 'SideLantern-sl-server');
  assert.equal(formatTailscaleHostname(undefined), 'SideLantern-sl-server');
  const longHost = formatTailscaleHostname('a'.repeat(70));
  assert.equal(longHost.length, 63);
  assert.ok(longHost.endsWith('-sl-server'));
});

test('isAllowedAuthUrl accepts only HTTPS tailscale.com domains', () => {
  assert.equal(isAllowedAuthUrl('https://login.tailscale.com/a/123456'), true);
  assert.equal(isAllowedAuthUrl('https://tailscale.com/login'), true);
  assert.equal(isAllowedAuthUrl('http://login.tailscale.com/a/123456'), false);
  assert.equal(isAllowedAuthUrl('https://tailscale.com.evil.example/a/123'), false);
  assert.equal(isAllowedAuthUrl('not-a-url'), false);
});

test('createTailscaleController drives login, state updates, persistence, logout, and teardown', async (t) => {
  const dir = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'sl-tsnet-')));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));

  const openedUrls = [];
  const children = [];
  const controller = createTailscaleController({
    binaryPath: '/usr/local/bin/side-lantern-tsnet',
    stateDirectory: dir,
    port: 48989,
    hostname: 'Studio Mac',
    spawn() {
      const proc = new FakeHelperProcess();
      children.push(proc);
      return proc;
    },
    openExternal: (url) => {
      openedUrls.push(url);
    }
  });

  await controller.load();
  assert.equal(controller.getState().available, true);
  assert.equal(controller.getState().enabled, false);
  assert.equal(children.length, 0);

  await controller.setEnabled(true);
  assert.equal(children.length, 1);
  const proc = children[0];
  await new Promise((r) => setImmediate(r));
  assert.deepEqual(proc.commands[0], {
    type: 'start',
    stateDir: dir,
    hostname: 'Studio Mac',
    basePort: 48989
  });

  proc.emitEvent({ type: 'status', phase: 'needs_login' });
  proc.emitEvent({ type: 'auth_url', url: 'https://login.tailscale.com/a/abc123' });
  await new Promise((r) => setImmediate(r));
  assert.equal(controller.getState().phase, 'needs_login');
  assert.deepEqual(openedUrls, ['https://login.tailscale.com/a/abc123']);

  // Reject untrusted auth URLs without opening external browser.
  proc.emitEvent({ type: 'auth_url', url: 'https://evil.example/login' });
  await new Promise((r) => setImmediate(r));
  assert.deepEqual(openedUrls, ['https://login.tailscale.com/a/abc123']);
  assert.match(controller.getState().error, /不受信任/);

  proc.emitEvent({
    type: 'status',
    phase: 'running',
    ip: '100.64.0.22',
    dnsName: 'studio-mac.tailnet.ts.net',
    hostname: 'studio-mac',
    connectionMode: 'direct'
  });
  await new Promise((r) => setImmediate(r));
  assert.equal(controller.getState().phase, 'running');
  assert.equal(controller.getState().ip, '100.64.0.22');
  assert.equal(controller.getState().connectionMode, 'direct');
  assert.equal(controller.getState().error, null);

  // Persisted enabled state reloads cleanly.
  const persisted = JSON.parse(await fs.readFile(path.join(dir, 'config.json'), 'utf8'));
  assert.equal(persisted.enabled, true);

  await controller.logout();
  await new Promise((r) => setImmediate(r));
  assert.equal(proc.commands.at(-1).type, 'logout');

  const teardownPromise = controller.teardown();
  await new Promise((r) => setImmediate(r));
  assert.equal(proc.commands.at(-1).type, 'stop');
  proc.emit('exit', 0, null);
  await teardownPromise;
  assert.equal(controller.getState().phase, 'stopped');
});

test('createTailscaleController surfaces unexpected helper crashes', async (t) => {
  const dir = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'sl-tsnet-crash-')));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));

  let proc;
  const controller = createTailscaleController({
    binaryPath: '/usr/local/bin/side-lantern-tsnet',
    stateDirectory: dir,
    port: 47989,
    spawn() {
      proc = new FakeHelperProcess();
      return proc;
    }
  });

  await controller.setEnabled(true);
  proc.emit('exit', 1, null);
  await new Promise((r) => setImmediate(r));
  assert.equal(controller.getState().phase, 'error');
  assert.match(controller.getState().error, /意外退出/);
});

test('createTailscaleController supports bidirectional setHosting, refreshPeers, probeHost, selectTarget, and clearTarget', async (t) => {
  const dir = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'sl-tsnet-bi-')));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));

  let proc;
  const controller = createTailscaleController({
    binaryPath: '/usr/local/bin/side-lantern-tsnet',
    stateDirectory: dir,
    port: 47989,
    hostname: 'macbook-sl-server',
    initialHostingEnabled: false,
    spawn() {
      proc = new FakeHelperProcess();
      return proc;
    }
  });

  await controller.setEnabled(true);
  await new Promise((r) => setImmediate(r));
  assert.deepEqual(proc.commands[0], {
    type: 'start',
    stateDir: dir,
    hostname: 'macbook-sl-server',
    basePort: 47989,
    hostingEnabled: false
  });
  assert.equal(controller.getState().hostingEnabled, false);

  proc.emitEvent({
    type: 'status',
    phase: 'running',
    ip: '100.64.0.10',
    dnsName: 'macbook.tailnet.ts.net',
    hostname: 'macbook-sl-server',
    hostingEnabled: false
  });
  await new Promise((r) => setImmediate(r));

  await controller.setHosting(true, 47989);
  await new Promise((r) => setImmediate(r));
  assert.deepEqual(proc.commands.at(-1), { type: 'set_hosting', enabled: true, basePort: 47989 });
  assert.equal(controller.getState().hostingEnabled, true);

  const peersPromise = controller.refreshPeers();
  await new Promise((r) => setImmediate(r));
  assert.equal(proc.commands.at(-1).type, 'refresh_peers');
  proc.emitEvent({
    type: 'peers',
    peers: [
      { id: 'n1', hostname: 'studio-sl-server', dnsName: 'studio.ts.net', ip: '100.64.0.27', os: 'windows', online: true, sideLanternHost: true, connectionMode: 'direct' }
    ]
  });
  const peers = await peersPromise;
  assert.equal(peers.length, 1);
  assert.equal(controller.getState().peers[0].sideLanternHost, true);

  const probePromise = controller.probeHost({ targetIp: '100.64.0.27', basePort: 47989, timeoutMs: 1500 });
  await new Promise((r) => setImmediate(r));
  const probeCmd = proc.commands.at(-1);
  assert.equal(probeCmd.type, 'probe_host');
  assert.equal(probeCmd.targetIp, '100.64.0.27');
  proc.emitEvent({ type: 'probe_result', requestId: probeCmd.requestId, ok: true });
  const probeResult = await probePromise;
  assert.equal(probeResult.ok, true);

  const selectPromise = controller.selectTarget({ targetIp: '100.64.0.27', basePort: 47989 });
  await new Promise((r) => setImmediate(r));
  assert.deepEqual(proc.commands.at(-1), { type: 'select_target', targetIp: '100.64.0.27', basePort: 47989 });
  proc.emitEvent({
    type: 'target_ready',
    targetIp: '100.64.0.27',
    basePort: 47989,
    localPorts: { https: 50001, http: 50002, rtsp: 50003, video: 50004, control: 50005, audio: 50006 }
  });
  const target = await selectPromise;
  assert.equal(target.localPorts.http, 50002);
  assert.equal(controller.getState().activeTarget.targetIp, '100.64.0.27');

  const keyHex = '0123456789ABCDEF0123456789ABCDEF';
  const keyPromise = controller.setTargetRtspKey(keyHex);
  await new Promise((r) => setImmediate(r));
  assert.deepEqual(proc.commands.at(-1), { type: 'set_target_rtsp_key', riKeyHex: keyHex });
  proc.emitEvent({ type: 'target_key_ready' });
  await keyPromise;

  const clearPromise = controller.clearTarget();
  await new Promise((r) => setImmediate(r));
  assert.equal(proc.commands.at(-1).type, 'clear_target');
  proc.emitEvent({ type: 'target_cleared' });
  await clearPromise;
  assert.equal(controller.getState().activeTarget, null);

  const teardownPromise = controller.teardown();
  await new Promise((r) => setImmediate(r));
  proc.emit('exit', 0, null);
  await teardownPromise;
});

test('createTailscaleController forwards stderr chunks and lifecycle/target events to onLog without leaking riKeyHex', async (t) => {
  const dir = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'sl-tsnet-log-')));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));

  let proc;
  const logged = [];
  const controller = createTailscaleController({
    binaryPath: '/usr/local/bin/side-lantern-tsnet',
    stateDirectory: dir,
    port: 47989,
    hostname: 'macbook-sl-server',
    spawn() {
      proc = new FakeHelperProcess();
      return proc;
    },
    onLog(data, isChunk) {
      logged.push({ text: Buffer.isBuffer(data) ? data.toString('utf8') : String(data), isChunk });
    }
  });

  await controller.setEnabled(true);
  await new Promise((r) => setImmediate(r));

  proc.stderr.write('tsnet: magicsock listening on :0\n');
  proc.emitEvent({ type: 'status', phase: 'running', ip: '100.64.0.10', connectionMode: 'direct', hostingEnabled: false });
  await new Promise((r) => setImmediate(r));

  const secretKey = 'AABBCCDDEEFF00112233445566778899';
  const selectPromise = controller.selectTarget({ targetIp: '100.64.0.27', basePort: 47989, riKeyHex: secretKey });
  await new Promise((r) => setImmediate(r));
  proc.emitEvent({
    type: 'target_ready',
    targetIp: '100.64.0.27',
    basePort: 47989,
    localPorts: { https: 50001, http: 50002, rtsp: 50003, video: 50004, control: 50005, audio: 50006 }
  });
  await selectPromise;

  const keyPromise = controller.setTargetRtspKey(secretKey);
  await new Promise((r) => setImmediate(r));
  proc.emitEvent({ type: 'target_key_ready' });
  await keyPromise;

  const clearPromise = controller.clearTarget();
  await new Promise((r) => setImmediate(r));
  proc.emitEvent({ type: 'target_cleared' });
  await clearPromise;

  const teardownPromise = controller.teardown();
  await new Promise((r) => setImmediate(r));
  proc.emit('exit', 0, null);
  await teardownPromise;

  const combined = logged.map((entry) => entry.text).join('\n');
  assert.match(combined, /starting tsnet helper/);
  assert.match(combined, /magicsock listening/);
  assert.match(combined, /status phase=running ip=100\.64\.0\.10/);
  assert.match(combined, /target_ready targetIp=100\.64\.0\.27/);
  assert.match(combined, /target_cleared/);
  assert.match(combined, /exit code=0/);
  assert.equal(combined.includes(secretKey), false);
});

test('createTailscaleController propagates directIpFamily on state and peers and logs family on direct status', async (t) => {
  const dir = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'sl-tsnet-fam-')));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));

  let proc;
  const logged = [];
  const controller = createTailscaleController({
    binaryPath: '/usr/local/bin/side-lantern-tsnet',
    stateDirectory: dir,
    port: 47989,
    hostname: 'macbook-sl-server',
    spawn() {
      proc = new FakeHelperProcess();
      return proc;
    },
    onLog(data) {
      logged.push(Buffer.isBuffer(data) ? data.toString('utf8') : String(data));
    }
  });

  await controller.setEnabled(true);
  await new Promise((r) => setImmediate(r));

  // Direct IPv4 status
  proc.emitEvent({
    type: 'status',
    phase: 'running',
    ip: '100.64.0.10',
    connectionMode: 'direct',
    directIpFamily: 'ipv4',
    hostingEnabled: true
  });
  await new Promise((r) => setImmediate(r));
  assert.equal(controller.getState().connectionMode, 'direct');
  assert.equal(controller.getState().directIpFamily, 'ipv4');

  // Direct IPv6 transition logs family=ipv6
  proc.emitEvent({
    type: 'status',
    phase: 'running',
    ip: '100.64.0.10',
    connectionMode: 'direct',
    directIpFamily: 'ipv6',
    hostingEnabled: true
  });
  await new Promise((r) => setImmediate(r));
  assert.equal(controller.getState().directIpFamily, 'ipv6');

  // Legacy/absent directIpFamily falls back cleanly to ''
  proc.emitEvent({
    type: 'status',
    phase: 'running',
    ip: '100.64.0.10',
    connectionMode: 'direct',
    hostingEnabled: true
  });
  await new Promise((r) => setImmediate(r));
  assert.equal(controller.getState().connectionMode, 'direct');
  assert.equal(controller.getState().directIpFamily, '');

  // Relay clears directIpFamily even if stale/spurious field is present
  proc.emitEvent({
    type: 'status',
    phase: 'running',
    ip: '100.64.0.10',
    connectionMode: 'relay',
    directIpFamily: 'ipv6',
    hostingEnabled: true
  });
  await new Promise((r) => setImmediate(r));
  assert.equal(controller.getState().connectionMode, 'relay');
  assert.equal(controller.getState().directIpFamily, '');

  // Non-running phase clears connectionMode and directIpFamily even if present on the event
  proc.emitEvent({
    type: 'status',
    phase: 'error',
    ip: '100.64.0.10',
    connectionMode: 'direct',
    directIpFamily: 'ipv6',
    hostingEnabled: true,
    message: 'bind failed'
  });
  await new Promise((r) => setImmediate(r));
  assert.equal(controller.getState().phase, 'error');
  assert.equal(controller.getState().connectionMode, '');
  assert.equal(controller.getState().directIpFamily, '');

  // Peers preserve directIpFamily only for direct peers and ignore invalid values
  proc.emitEvent({
    type: 'peers',
    peers: [
      { id: 'p-v6', hostname: 'studio-v6-sl-server', ip: '100.64.0.21', os: 'windows', online: true, sideLanternHost: true, connectionMode: 'direct', directIpFamily: 'ipv6' },
      { id: 'p-v4', hostname: 'studio-v4-sl-server', ip: '100.64.0.22', os: 'macos', online: true, sideLanternHost: true, connectionMode: 'direct', directIpFamily: 'ipv4' },
      { id: 'p-legacy', hostname: 'studio-old-sl-server', ip: '100.64.0.23', os: 'windows', online: true, sideLanternHost: true, connectionMode: 'direct' },
      { id: 'p-relay', hostname: 'studio-r-sl-server', ip: '100.64.0.24', os: 'windows', online: true, sideLanternHost: true, connectionMode: 'relay', directIpFamily: 'ipv4' }
    ]
  });
  await new Promise((r) => setImmediate(r));
  const byId = Object.fromEntries(controller.getState().peers.map((p) => [p.id, p]));
  assert.equal(byId['p-v6'].directIpFamily, 'ipv6');
  assert.equal(byId['p-v4'].directIpFamily, 'ipv4');
  assert.equal(byId['p-legacy'].directIpFamily, '');
  assert.equal(byId['p-relay'].directIpFamily, '');

  const teardownPromise = controller.teardown();
  await new Promise((r) => setImmediate(r));
  proc.emit('exit', 0, null);
  await teardownPromise;
  assert.equal(controller.getState().directIpFamily, '');

  const combined = logged.join('\n');
  assert.match(combined, /status phase=running ip=100\.64\.0\.10 mode=direct family=ipv4 hosting=true/);
  assert.match(combined, /status phase=running ip=100\.64\.0\.10 mode=direct family=ipv6 hosting=true/);
  assert.match(combined, /status phase=running ip=100\.64\.0\.10 mode=direct hosting=true/);
  assert.match(combined, /status phase=running ip=100\.64\.0\.10 mode=relay hosting=true/);
});

test('createTailscaleController supports warmupPeers and waitForDirect with old-helper fallback', async (t) => {
  const dir = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'sl-tsnet-warmup-')));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));

  let proc;
  const controller = createTailscaleController({
    binaryPath: '/usr/local/bin/side-lantern-tsnet',
    stateDirectory: dir,
    port: 47989,
    hostname: 'macbook-sl-server',
    spawn() {
      proc = new FakeHelperProcess();
      return proc;
    }
  });

  // Safe no-op before Tailscale is running
  assert.equal(controller.warmupPeers(['100.64.0.21']), false);
  assert.deepEqual(await controller.waitForDirect('100.64.0.21', 50), {
    targetIp: '100.64.0.21',
    connectionMode: '',
    relay: '',
    directIpFamily: ''
  });

  await controller.setEnabled(true);
  await new Promise((r) => setImmediate(r));
  proc.emitEvent({ type: 'status', phase: 'running', ip: '100.64.0.10', connectionMode: 'idle', hostingEnabled: false });
  proc.emitEvent({
    type: 'peers',
    peers: [
      { id: 'p1', hostname: 'studio-sl-server', ip: '100.64.0.21', os: 'windows', online: true, sideLanternHost: true, connectionMode: 'relay', relay: 'hkg' },
      { id: 'p2', hostname: 'direct-sl-server', ip: '100.64.0.22', os: 'macos', online: true, sideLanternHost: true, connectionMode: 'direct', directIpFamily: 'ipv4' }
    ]
  });
  await new Promise((r) => setImmediate(r));

  // warmupPeers deduplicates IPs and sends command
  assert.equal(controller.warmupPeers([' 100.64.0.21 ', '', '100.64.0.21', '100.64.0.22']), true);
  await new Promise((r) => setImmediate(r));
  assert.deepEqual(proc.commands.at(-1), {
    type: 'warmup',
    cmd: 'warmup',
    targetIps: ['100.64.0.21', '100.64.0.22']
  });

  // waitForDirect returns immediately when peer is already direct without issuing wait_direct
  const cmdCountBeforeDirect = proc.commands.length;
  const alreadyDirect = await controller.waitForDirect('100.64.0.22', 1500);
  assert.deepEqual(alreadyDirect, {
    targetIp: '100.64.0.22',
    connectionMode: 'direct',
    relay: '',
    directIpFamily: 'ipv4'
  });
  assert.equal(proc.commands.length, cmdCountBeforeDirect);

  // waitForDirect resolves on wait_direct_result event (supports both `event` and `type` keys) and updates peer state
  const waitDirectPromise = controller.waitForDirect('100.64.0.21', 1500);
  await new Promise((r) => setImmediate(r));
  const waitCmd = proc.commands.at(-1);
  assert.equal(waitCmd.cmd, 'wait_direct');
  assert.equal(waitCmd.type, 'wait_direct');
  assert.equal(waitCmd.targetIp, '100.64.0.21');
  assert.equal(waitCmd.timeoutMs, 1500);
  proc.emitEvent({
    event: 'wait_direct_result',
    requestId: waitCmd.requestId,
    targetIp: '100.64.0.21',
    connectionMode: 'direct',
    relay: '',
    directIpFamily: 'ipv6'
  });
  const waitResult = await waitDirectPromise;
  assert.deepEqual(waitResult, {
    targetIp: '100.64.0.21',
    connectionMode: 'direct',
    relay: '',
    directIpFamily: 'ipv6'
  });
  assert.equal(controller.getState().peers.find((p) => p.ip === '100.64.0.21').connectionMode, 'direct');

  // Reset peer to relay and verify fallback timeout when an old helper ignores wait_direct
  proc.emitEvent({
    type: 'peers',
    peers: [
      { id: 'p1', hostname: 'studio-sl-server', ip: '100.64.0.21', os: 'windows', online: true, sideLanternHost: true, connectionMode: 'relay', relay: 'hkg' }
    ]
  });
  await new Promise((r) => setImmediate(r));
  const fallbackResult = await controller.waitForDirect('100.64.0.21', 40);
  assert.deepEqual(fallbackResult, {
    targetIp: '100.64.0.21',
    connectionMode: 'relay',
    relay: 'hkg',
    directIpFamily: ''
  });

  // Verify old helper error `unknown command "warmup"` / `unknown command "wait_direct"` never poisons state.error
  // and caches unsupported flags so subsequent calls do not resend unsupported commands
  proc.emitEvent({ type: 'error', message: 'unknown command "warmup"' });
  await new Promise((r) => setImmediate(r));
  assert.equal(controller.getState().error, null);
  const cmdCountAfterWarmupUnsupported = proc.commands.length;
  assert.equal(controller.warmupPeers(['100.64.0.21']), false);
  await new Promise((r) => setImmediate(r));
  assert.equal(proc.commands.length, cmdCountAfterWarmupUnsupported);

  const oldHelperWait = controller.waitForDirect('100.64.0.21', 1500);
  await new Promise((r) => setImmediate(r));
  proc.emitEvent({ type: 'error', message: 'unknown command "wait_direct"' });
  const oldHelperResult = await oldHelperWait;
  assert.equal(oldHelperResult.connectionMode, 'relay');
  assert.equal(controller.getState().error, null);

  const cmdCountAfterWaitUnsupported = proc.commands.length;
  const cachedFallback = await controller.waitForDirect('100.64.0.21', 1500);
  assert.equal(cachedFallback.connectionMode, 'relay');
  await new Promise((r) => setImmediate(r));
  assert.equal(proc.commands.length, cmdCountAfterWaitUnsupported);

  // Restarting the helper resets capability flags and stoppingChild guards warmup/waitForDirect during shutdown
  const disablePromise = controller.setEnabled(false);
  await new Promise((r) => setImmediate(r));
  assert.equal(controller.warmupPeers(['100.64.0.21']), false);
  proc.emit('exit', 0, null);
  await disablePromise;

  await controller.setEnabled(true);
  await new Promise((r) => setImmediate(r));
  proc.emitEvent({ type: 'status', phase: 'running', ip: '100.64.0.10', connectionMode: 'idle', hostingEnabled: false });
  await new Promise((r) => setImmediate(r));
  assert.equal(controller.warmupPeers(['100.64.0.21']), true);
  await new Promise((r) => setImmediate(r));
  assert.equal(proc.commands.at(-1).type, 'warmup');

  const teardownPromise = controller.teardown();
  await new Promise((r) => setImmediate(r));
  // While stoppingChild is true, warmupPeers and waitForDirect short-circuit without writing to stdin
  const cmdCountDuringStop = proc.commands.length;
  assert.equal(controller.warmupPeers(['100.64.0.21']), false);
  const stopWaitResult = await controller.waitForDirect('100.64.0.21', 1500);
  assert.equal(stopWaitResult.connectionMode, '');
  await new Promise((r) => setImmediate(r));
  assert.equal(proc.commands.length, cmdCountDuringStop);
  proc.emit('exit', 0, null);
  await teardownPromise;
});

test('createTailscaleController persists updated host basePort across restarts and normalizes peer basePort', async (t) => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'sl-ts-port-'));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));

  const spawned = [];
  const controller = createTailscaleController({
    binaryPath: '/fake/tsnet',
    stateDirectory: dir,
    port: 47989,
    hostname: 'mac-sl-server',
    spawn: () => {
      const p = new FakeHelperProcess();
      spawned.push(p);
      return p;
    }
  });

  await controller.setEnabled(true);
  assert.equal(spawned[0].commands[0].basePort, 47989);

  // Update hosting port to 48989
  await controller.setHosting(true, 48989);
  const hostCmd = spawned[0].commands.at(-1);
  assert.equal(hostCmd.type, 'set_hosting');
  assert.equal(hostCmd.basePort, 48989);

  // Peer event carries custom basePort + uniqueId and clamps invalid values
  spawned[0].emitEvent({
    type: 'peers',
    peers: [
      { id: 'p1', hostname: 'studio-sl-server', ip: '100.64.0.21', os: 'windows', online: true, sideLanternHost: true, basePort: 48989, uniqueId: '  TS-HOST-UID-1  ' },
      { id: 'p2', hostname: 'legacy-sl-server', ip: '100.64.0.22', os: 'macos', online: true, sideLanternHost: true, basePort: 80 }
    ]
  });
  assert.equal(controller.getState().peers[0].basePort, 48989);
  assert.equal(controller.getState().peers[0].uniqueId, 'TS-HOST-UID-1');
  assert.equal(controller.getState().peers[1].basePort, 0);
  assert.equal(controller.getState().peers[1].uniqueId, '');

  // Disabling and re-enabling Tailscale starts the new helper with the updated port 48989
  const stopPromise = controller.setEnabled(false);
  await new Promise((r) => setImmediate(r));
  spawned[0].emit('exit', 0, null);
  await stopPromise;

  await controller.setEnabled(true);
  assert.equal(spawned[1].commands[0].basePort, 48989);

  const teardownPromise = controller.teardown();
  await new Promise((r) => setImmediate(r));
  spawned[1].emit('exit', 0, null);
  await teardownPromise;
});

test('createTailscaleController parses wgPort from status events, logs it, and resets on logout/stop/exit', async (t) => {
  const dir = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'sl-tsnet-wgport-')));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));

  const spawned = [];
  const logged = [];
  const snapshots = [];
  const controller = createTailscaleController({
    binaryPath: '/usr/local/bin/side-lantern-tsnet',
    stateDirectory: dir,
    port: 47989,
    hostname: 'fuxi-sl-server',
    spawn() {
      const p = new FakeHelperProcess();
      spawned.push(p);
      return p;
    },
    onChange(next) {
      snapshots.push(next);
    },
    onLog(line) {
      logged.push(String(line));
    }
  });

  // Initial state exposes wgPort: 0
  assert.equal(controller.getState().wgPort, 0);

  await controller.setEnabled(true);
  await new Promise((r) => setImmediate(r));
  const proc1 = spawned[0];
  assert.equal(controller.getState().wgPort, 0);

  // Starting status event populates wgPort and logs it
  proc1.emitEvent({ type: 'status', phase: 'starting', wgPort: 41649, hostingEnabled: true });
  await new Promise((r) => setImmediate(r));
  assert.equal(controller.getState().wgPort, 41649);
  assert.equal(snapshots.at(-1).wgPort, 41649);

  // Running status event updates wgPort and logs it
  proc1.emitEvent({
    type: 'status',
    phase: 'running',
    ip: '100.64.0.10',
    connectionMode: 'direct',
    directIpFamily: 'ipv4',
    wgPort: 41644,
    hostingEnabled: true
  });
  await new Promise((r) => setImmediate(r));
  assert.equal(controller.getState().wgPort, 41644);

  // Absent or invalid wgPort values fall back cleanly to 0
  for (const invalid of [undefined, null, 0, -1, 65536, 41649.5, 'not-a-port', '', true]) {
    proc1.emitEvent({
      type: 'status',
      phase: 'running',
      ip: '100.64.0.10',
      connectionMode: 'idle',
      wgPort: invalid,
      hostingEnabled: true
    });
    await new Promise((r) => setImmediate(r));
    assert.equal(controller.getState().wgPort, 0, `expected invalid wgPort ${String(invalid)} to normalize to 0`);
  }

  // Restore valid wgPort then verify logout resets wgPort to 0
  proc1.emitEvent({ type: 'status', phase: 'running', ip: '100.64.0.10', connectionMode: 'idle', wgPort: 41649, hostingEnabled: true });
  await new Promise((r) => setImmediate(r));
  assert.equal(controller.getState().wgPort, 41649);

  await controller.logout();
  assert.equal(controller.getState().wgPort, 0);

  // Non-running/non-starting phase (needs_login) keeps wgPort at 0 even if event carries one
  proc1.emitEvent({ type: 'status', phase: 'needs_login', wgPort: 41649, hostingEnabled: true });
  await new Promise((r) => setImmediate(r));
  assert.equal(controller.getState().wgPort, 0);

  // Unexpected helper exit resets wgPort to 0
  proc1.emitEvent({ type: 'status', phase: 'running', ip: '100.64.0.10', connectionMode: 'idle', wgPort: 41649, hostingEnabled: true });
  await new Promise((r) => setImmediate(r));
  assert.equal(controller.getState().wgPort, 41649);
  proc1.emit('exit', 1, null);
  await new Promise((r) => setImmediate(r));
  assert.equal(controller.getState().phase, 'error');
  assert.equal(controller.getState().wgPort, 0);

  // Clean stop/teardown resets wgPort to 0
  await controller.setEnabled(true);
  await new Promise((r) => setImmediate(r));
  const proc2 = spawned[1];
  proc2.emitEvent({ type: 'status', phase: 'running', ip: '100.64.0.10', connectionMode: 'idle', wgPort: 41649, hostingEnabled: true });
  await new Promise((r) => setImmediate(r));
  assert.equal(controller.getState().wgPort, 41649);

  const stopPromise = controller.setEnabled(false);
  await new Promise((r) => setImmediate(r));
  proc2.emit('exit', 0, null);
  await stopPromise;
  assert.equal(controller.getState().phase, 'stopped');
  assert.equal(controller.getState().wgPort, 0);

  const combined = logged.join('\n');
  assert.match(combined, /status phase=starting ip=- mode=- hosting=true wgPort=41649/);
  assert.match(combined, /status phase=running ip=100\.64\.0\.10 mode=direct family=ipv4 hosting=true wgPort=41644/);
});
