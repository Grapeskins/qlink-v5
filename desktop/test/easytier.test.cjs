const assert = require('node:assert/strict');
const { EventEmitter } = require('node:events');
const fs = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const { PassThrough } = require('node:stream');
const test = require('node:test');

const {
  DEFAULT_PUBLIC_PEERS,
  INVITE_TOKEN_PREFIX,
  createEasyTierController,
  decodeInviteToken,
  encodeInviteToken,
  formatEasyTierHostname,
  generateCredentials,
  normalizeCustomPeers
} = require('../lib/easytier.cjs');
const {
  DEFAULT_OVERLAY_CIDR,
  EASYTIER_CAPABILITIES,
  createEasyTierProvider,
  isIpv4InCidr
} = require('../lib/providers/easytier-provider.cjs');
const { createTailscaleProvider } = require('../lib/providers/tailscale-provider.cjs');
const { createNetworkRouter } = require('../lib/network-router.cjs');
const { mergeRemoteDevices } = require('../lib/remote-devices.cjs');

function createFakeProcess() {
  const proc = new EventEmitter();
  proc.stdout = new PassThrough();
  proc.stderr = new PassThrough();
  proc.stdin = new PassThrough();
  const commands = [];
  let buf = '';
  proc.stdin.on('data', (chunk) => {
    buf += chunk.toString('utf8');
    while (true) {
      const idx = buf.indexOf('\n');
      if (idx === -1) break;
      const line = buf.slice(0, idx).trim();
      buf = buf.slice(idx + 1);
      if (!line) continue;
      const cmd = JSON.parse(line);
      commands.push(cmd);
      if (cmd.type === 'stop') {
        setImmediate(() => proc.emit('exit', 0, null));
      }
    }
  });
  proc.kill = (sig) => {
    setImmediate(() => proc.emit('exit', null, sig || 'SIGTERM'));
  };
  proc.emitEvent = (ev) => {
    proc.stdout.write(`${JSON.stringify(ev)}\n`);
  };
  proc.commands = commands;
  return proc;
}

const nextTurn = () => new Promise((resolve) => setImmediate(resolve));

test('formatEasyTierHostname appends -sl-server, strips .local, and preserves -sl-desktop', () => {
  assert.equal(formatEasyTierHostname('MacBook-Pro.local'), 'MacBook-Pro-sl-server');
  assert.equal(formatEasyTierHostname('HomePC-sl-server'), 'HomePC-sl-server');
  assert.equal(formatEasyTierHostname('OfficeMac-sl-desktop'), 'OfficeMac-sl-desktop');
  assert.equal(formatEasyTierHostname(''), 'SideLantern-sl-server');
  const longName = formatEasyTierHostname('a'.repeat(80));
  assert.equal(longName.length, 63);
  assert.ok(longName.endsWith('-sl-server'));
});

test('invite token codec encodes/decodes round-trip and validates malformed tokens in Chinese', () => {
  const creds = generateCredentials();
  assert.match(creds.networkName, /^sl-[0-9a-f]{16}$/);
  assert.match(creds.networkSecret, /^[0-9a-f]{32}$/);

  const tokenNoPeers = encodeInviteToken({
    networkName: creds.networkName,
    networkSecret: creds.networkSecret,
    peers: []
  });
  assert.ok(tokenNoPeers.startsWith(INVITE_TOKEN_PREFIX));
  const rawPayloadNoPeers = JSON.parse(Buffer.from(tokenNoPeers.slice(INVITE_TOKEN_PREFIX.length), 'base64url').toString('utf8'));
  assert.equal(Object.hasOwn(rawPayloadNoPeers, 'p'), false);

  const decodedNoPeers = decodeInviteToken(tokenNoPeers);
  assert.deepEqual(decodedNoPeers, {
    networkName: creds.networkName,
    networkSecret: creds.networkSecret,
    peers: []
  });

  const tokenWithPeers = encodeInviteToken({
    networkName: 'sl-custom12345678',
    networkSecret: 'secret-value-0123456789abcdef',
    peers: ['tcp://relay.example.com:11010', 'udp://relay2.example.com:11010']
  });
  const decodedWithPeers = decodeInviteToken(tokenWithPeers);
  assert.deepEqual(decodedWithPeers, {
    networkName: 'sl-custom12345678',
    networkSecret: 'secret-value-0123456789abcdef',
    peers: ['tcp://relay.example.com:11010', 'udp://relay2.example.com:11010']
  });

  assert.throws(() => decodeInviteToken(''), /组网口令/);
  assert.throws(() => decodeInviteToken('https://example.com'), /sl-et:\/\/v1\//);
  assert.throws(() => decodeInviteToken('sl-et://v1/not!valid!base64'), /非法字符|损坏/);
  assert.throws(() => decodeInviteToken('sl-et://v1/e30'), /网络名称/);
  for (const unsupportedUrl of [
    'quic://q.example.com:11012',
    'ws://w.example.com:11011',
    'wss://w.example.com:11011',
    'http://h.example.com:11010',
    'https://h.example.com:11010',
    'ftp://bad.example:21'
  ]) {
    const badPeerToken = `sl-et://v1/${Buffer.from(JSON.stringify({ n: 'net', s: 'sec', p: [unsupportedUrl] })).toString('base64url')}`;
    assert.throws(() => decodeInviteToken(badPeerToken), /不支持的节点协议/);
    assert.throws(() => normalizeCustomPeers([unsupportedUrl]), /不支持的节点协议/);
  }

  assert.deepEqual(
    normalizeCustomPeers('tcp://a.example:11010\nudp://b.example:11010, udp://c.example:11011, tcp://a.example:11010'),
    ['tcp://a.example:11010', 'udp://b.example:11010', 'udp://c.example:11011']
  );
});

test('importInviteToken starting from enabled: false enables EasyTier, persists config, and spawns helper immediately', async (t) => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'sl-et-import-enable-'));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));

  const spawned = [];
  const controller = createEasyTierController({
    binaryPath: '/fake/side-lantern-easytier',
    stateDirectory: dir,
    port: 47989,
    hostname: 'OfficeMac',
    initialHostingEnabled: false,
    spawn: () => {
      const proc = createFakeProcess();
      spawned.push(proc);
      return proc;
    }
  });

  await controller.load();
  assert.equal(controller.getState().enabled, false);
  assert.equal(controller.getState().phase, 'stopped');
  assert.equal(spawned.length, 0);

  const token = encodeInviteToken({
    networkName: 'sl-home-net-01',
    networkSecret: '0123456789abcdef0123456789abcdef',
    peers: ['udp://relay.example.com:11010']
  });
  await controller.importInviteToken(token);

  assert.equal(controller.getState().enabled, true);
  assert.equal(controller.getState().networkName, 'sl-home-net-01');
  assert.deepEqual(controller.getState().customPeers, ['udp://relay.example.com:11010']);
  assert.equal(spawned.length, 1);

  await nextTurn();
  assert.equal(spawned[0].commands[0].type, 'start');
  assert.equal(spawned[0].commands[0].networkName, 'sl-home-net-01');
  assert.equal(spawned[0].commands[0].networkSecret, '0123456789abcdef0123456789abcdef');
  assert.deepEqual(spawned[0].commands[0].peers, ['udp://relay.example.com:11010']);

  const persisted = JSON.parse(await fs.readFile(path.join(dir, 'config.json'), 'utf8'));
  assert.equal(persisted.enabled, true);
  assert.equal(persisted.networkName, 'sl-home-net-01');
  assert.equal(persisted.networkSecret, '0123456789abcdef0123456789abcdef');
  assert.deepEqual(persisted.customPeers, ['udp://relay.example.com:11010']);

  await controller.teardown();
  assert.equal(controller.getState().phase, 'stopped');
});

test('createEasyTierController auto-generates credentials, persists config, handles NDJSON RPCs, and restarts on config changes', async (t) => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'sl-et-ctrl-'));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));

  const spawned = [];
  const logs = [];
  const controller = createEasyTierController({
    binaryPath: '/fake/side-lantern-easytier',
    stateDirectory: dir,
    port: 48989,
    hostname: 'MacBook-Pro.local',
    initialHostingEnabled: false,
    spawn: () => {
      const proc = createFakeProcess();
      spawned.push(proc);
      return proc;
    },
    onLog: (data) => logs.push(String(data))
  });

  await controller.load();
  assert.equal(controller.getState().enabled, false);
  assert.equal(controller.getState().phase, 'stopped');

  await controller.setEnabled(true);
  assert.equal(spawned.length, 1);
  const proc1 = spawned[0];
  await nextTurn();
  assert.equal(proc1.commands[0].type, 'start');
  assert.match(proc1.commands[0].networkName, /^sl-[0-9a-f]{16}$/);
  assert.match(proc1.commands[0].networkSecret, /^[0-9a-f]{32}$/);
  assert.deepEqual(proc1.commands[0].peers, [...DEFAULT_PUBLIC_PEERS]);
  assert.equal(proc1.commands[0].hostname, 'MacBook-Pro-sl-server');
  assert.equal(proc1.commands[0].basePort, 48989);
  assert.equal(proc1.commands[0].hostingEnabled, false);

  // Verify config persisted on disk
  const persisted = JSON.parse(await fs.readFile(path.join(dir, 'config.json'), 'utf8'));
  assert.equal(persisted.enabled, true);
  assert.equal(persisted.networkName, proc1.commands[0].networkName);
  assert.equal(persisted.networkSecret, proc1.commands[0].networkSecret);

  // Transition to running and emit peers
  proc1.emitEvent({
    type: 'state',
    phase: 'running',
    ip: '10.126.126.1',
    cidr: '10.126.126.0/24',
    hostname: 'macbook-pro-sl-server',
    connectionMode: 'direct',
    directIpFamily: 'ipv4',
    hostingEnabled: false
  });
  proc1.emitEvent({
    type: 'peers',
    peers: [{
      id: '101',
      hostname: 'HomePC-sl-server',
      dnsName: '',
      ip: '10.126.126.2',
      os: 'windows',
      online: true,
      sideLanternHost: true,
      basePort: 48989,
      connectionMode: 'relay',
      relay: 'public-relay',
      rttMs: 42
    }]
  });
  await nextTurn();
  assert.equal(controller.getState().phase, 'running');
  assert.equal(controller.getState().ip, '10.126.126.1');
  assert.equal(controller.getState().cidr, '10.126.126.0/24');
  assert.equal(controller.getState().peers.length, 1);
  assert.equal(controller.getState().peers[0].rttMs, 42);

  // setHosting
  await controller.setHosting(true, 49989);
  await nextTurn();
  assert.deepEqual(proc1.commands.at(-1), { type: 'set_hosting', enabled: true, basePort: 49989 });

  // probeHost
  const probePromise = controller.probeHost({ targetIp: '10.126.126.2', basePort: 48989, timeoutMs: 2000 });
  await nextTurn();
  const probeCmd = proc1.commands.at(-1);
  assert.equal(probeCmd.type, 'probe_host');
  assert.equal(probeCmd.targetIp, '10.126.126.2');
  proc1.emitEvent({ type: 'probe_result', requestId: probeCmd.requestId, ok: true, targetIp: '10.126.126.2', basePort: 48989 });
  assert.deepEqual(await probePromise, { ok: true, error: '' });

  // warmupPeers & waitForDirect
  assert.equal(controller.warmupPeers(['10.126.126.2', '10.126.126.2']), true);
  await nextTurn();
  assert.deepEqual(proc1.commands.at(-1), { type: 'warmup_peers', targetIps: ['10.126.126.2'] });

  const waitPromise = controller.waitForDirect('10.126.126.2', 1500);
  await nextTurn();
  const waitCmd = proc1.commands.at(-1);
  assert.equal(waitCmd.type, 'wait_for_direct');
  proc1.emitEvent({
    type: 'wait_direct_result',
    requestId: waitCmd.requestId,
    targetIp: '10.126.126.2',
    connectionMode: 'direct',
    directIpFamily: 'ipv4',
    relay: '',
    rttMs: 12
  });
  const waitRes = await waitPromise;
  assert.equal(waitRes.connectionMode, 'direct');
  assert.equal(waitRes.rttMs, 12);
  assert.equal(controller.getState().peers[0].connectionMode, 'direct');
  assert.equal(controller.getState().peers[0].rttMs, 12);

  // selectTarget + setTargetRtspKey + clearTarget
  const selectPromise = controller.selectTarget({ targetIp: '10.126.126.2', basePort: 48989, riKeyHex: '00112233445566778899aabbccddeeff' });
  await nextTurn();
  const selectCmd = proc1.commands.at(-1);
  assert.equal(selectCmd.type, 'select_target');
  assert.equal(selectCmd.riKeyHex, '00112233445566778899aabbccddeeff');
  proc1.emitEvent({
    type: 'target_selected',
    requestId: selectCmd.requestId,
    targetIp: '10.126.126.2',
    basePort: 48989,
    localPorts: { https: 51001, http: 51002, rtsp: 51003, video: 51004, control: 51005, audio: 51006 }
  });
  const target = await selectPromise;
  assert.equal(target.localPorts.http, 51002);
  assert.equal(controller.getState().activeTarget.targetIp, '10.126.126.2');

  const keyPromise = controller.setTargetRtspKey('ffeeddccbbaa99887766554433221100');
  await nextTurn();
  const keyCmd = proc1.commands.at(-1);
  assert.equal(keyCmd.type, 'set_target_rtsp_key');
  proc1.emitEvent({ type: 'target_key_ready', requestId: keyCmd.requestId, ok: true });
  assert.equal(await keyPromise, true);

  const clearPromise = controller.clearTarget();
  await nextTurn();
  proc1.emitEvent({ type: 'target_cleared' });
  await clearPromise;
  assert.equal(controller.getState().activeTarget, null);

  // getInviteToken reflects active credentials
  const invite = await controller.getInviteToken();
  assert.equal(decodeInviteToken(invite).networkName, persisted.networkName);

  // importInviteToken restarts running helper with imported credentials & peers
  const externalToken = encodeInviteToken({
    networkName: 'sl-imported123456',
    networkSecret: 'fedcba9876543210fedcba9876543210',
    peers: ['tcp://my-node.example.com:11010']
  });
  await controller.importInviteToken(externalToken);
  assert.equal(spawned.length, 2);
  const proc2 = spawned[1];
  await nextTurn();
  assert.equal(proc2.commands[0].type, 'start');
  assert.equal(proc2.commands[0].networkName, 'sl-imported123456');
  assert.deepEqual(proc2.commands[0].peers, ['tcp://my-node.example.com:11010']);

  // setCustomPeers([]) resets to default public peer and restarts
  await controller.setCustomPeers([]);
  assert.equal(spawned.length, 3);
  const proc3 = spawned[2];
  await nextTurn();
  assert.deepEqual(proc3.commands[0].peers, [...DEFAULT_PUBLIC_PEERS]);

  // regenerateCredentials rotates networkName/networkSecret and restarts
  const prevName = controller.getState().networkName;
  await controller.regenerateCredentials();
  assert.equal(spawned.length, 4);
  const proc4 = spawned[3];
  await nextTurn();
  assert.notEqual(proc4.commands[0].networkName, prevName);

  // Verify logs never leaked secrets
  const combinedLogs = logs.join('\n');
  assert.equal(combinedLogs.includes('fedcba9876543210fedcba9876543210'), false);
  assert.equal(combinedLogs.includes('00112233445566778899aabbccddeeff'), false);

  await controller.teardown();
  assert.equal(controller.getState().phase, 'stopped');
});

test('createEasyTierController auto-restarts with backoff after unexpected exit and stops on teardown', async (t) => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'sl-et-backoff-'));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));

  const spawned = [];
  const controller = createEasyTierController({
    binaryPath: '/fake/side-lantern-easytier',
    stateDirectory: dir,
    spawn: () => {
      const proc = createFakeProcess();
      spawned.push(proc);
      return proc;
    },
    restartBackoffInitialMs: 25,
    restartBackoffMaxMs: 100,
    maxConsecutiveRestarts: 2
  });

  await controller.setEnabled(true);
  assert.equal(spawned.length, 1);
  spawned[0].emit('exit', 1, null);
  assert.equal(controller.getState().phase, 'error');

  await new Promise((resolve) => setTimeout(resolve, 60));
  assert.equal(spawned.length, 2);

  await controller.teardown();
  assert.equal(controller.getState().phase, 'stopped');
});

test('createEasyTierProvider exposes MeshProvider contract, CIDR matching, overlay endpoint, and dual-provider arbitration', async () => {
  assert.equal(isIpv4InCidr('10.126.126.2', DEFAULT_OVERLAY_CIDR), true);
  assert.equal(isIpv4InCidr('10.126.127.2', DEFAULT_OVERLAY_CIDR), false);
  assert.equal(isIpv4InCidr('100.64.0.10', DEFAULT_OVERLAY_CIDR), false);

  const unavailable = createEasyTierProvider({ available: false });
  assert.equal(unavailable.id, 'easytier');
  assert.equal(unavailable.displayName, 'EasyTier');
  assert.equal(unavailable.authType, 'shared_secret');
  assert.equal(unavailable.mtuPacketCap, 1024);
  assert.equal(unavailable.relayPreferenceRank, 50);
  assert.deepEqual(unavailable.getCapabilities(), EASYTIER_CAPABILITIES);
  assert.equal(unavailable.getOverlayEndpoint(), null);
  assert.equal(unavailable.matchesAddress('10.126.126.9'), true);
  assert.equal(unavailable.matchesAddress('192.168.1.9'), false);

  const mockEtController = {
    getState: () => ({
      available: true,
      enabled: true,
      hostingEnabled: true,
      phase: 'running',
      ip: '10.144.144.1',
      cidr: '10.144.144.0/24',
      hostname: 'Mac-sl-server',
      connectionMode: 'direct',
      directIpFamily: 'ipv4',
      relay: '',
      networkName: 'sl-0011223344556677',
      hasCredentials: true,
      customPeers: [],
      effectivePeers: [...DEFAULT_PUBLIC_PEERS],
      peers: [
        {
          id: 'p1',
          hostname: 'HomePC-sl-server',
          dnsName: '',
          ip: '10.144.144.2',
          os: 'windows',
          uniqueId: 'HOME-PC-UUID',
          online: true,
          sideLanternHost: true,
          basePort: 47989,
          connectionMode: 'direct',
          directIpFamily: 'ipv4',
          relay: '',
          rttMs: 12
        }
      ],
      activeTarget: null,
      error: null
    }),
    getInviteToken: async () => 'sl-et://v1/test',
    importInviteToken: async () => {},
    regenerateCredentials: async () => {},
    setCustomPeers: async () => {},
    teardown: async () => {}
  };

  const mockTsController = {
    getState: () => ({
      available: true,
      enabled: true,
      hostingEnabled: true,
      phase: 'running',
      ip: '100.64.0.10',
      dnsName: 'mac.tailnet.ts.net',
      hostname: 'Mac-sl-server',
      connectionMode: 'relay',
      directIpFamily: '',
      authUrl: '',
      peers: [
        {
          id: 'ts-p1',
          hostname: 'HomePC-sl-server',
          dnsName: 'homepc.tailnet.ts.net',
          ip: '100.64.0.20',
          os: 'windows',
          uniqueId: 'HOME-PC-UUID',
          online: true,
          sideLanternHost: true,
          basePort: 47989,
          connectionMode: 'relay',
          directIpFamily: '',
          relay: 'tok',
          rttMs: 85
        }
      ],
      activeTarget: null,
      error: null
    }),
    teardown: async () => {}
  };

  const etProvider = createEasyTierProvider({ controller: mockEtController });
  const tsProvider = createTailscaleProvider({ controller: mockTsController });

  assert.deepEqual(etProvider.getOverlayEndpoint(), {
    provider: 'easytier',
    ip: '10.144.144.1',
    dnsName: '',
    cidr: '10.144.144.0/24',
    maxPacketSize: 1168
  });
  assert.equal(etProvider.matchesAddress('10.144.144.2'), true);
  assert.equal(etProvider.matchesAddress('10.126.126.5'), true);
  assert.equal(etProvider.matchesAddress('100.64.0.20'), false);
  assert.equal(await etProvider.getInviteToken(), 'sl-et://v1/test');

  const router = createNetworkRouter({ providers: [tsProvider, etProvider] });
  assert.equal(router.resolveProviderForAddress('10.144.144.2')?.id, 'easytier');
  assert.equal(router.resolveProviderForAddress('100.64.0.20')?.id, 'tailscale');

  const remotePayload = router.getRemoteAccessPayload();
  assert.equal(remotePayload.tailscaleIp, '100.64.0.10');
  assert.equal(remotePayload.overlays.length, 2);
  assert.equal(remotePayload.overlays[1].provider, 'easytier');
  assert.equal(remotePayload.overlays[1].cidr, '10.144.144.0/24');

  // EasyTier direct beats Tailscale relay for same uniqueId and propagates rttMs
  const mergedDirectVsRelay = mergeRemoteDevices({
    providerPeers: router.getProviderPeerGroups(),
    localAddresses: ['100.64.0.10', '10.144.144.1']
  });
  assert.equal(mergedDirectVsRelay.length, 1);
  assert.equal(mergedDirectVsRelay[0].providerId, 'easytier');
  assert.equal(mergedDirectVsRelay[0].connectionMode, 'direct');
  assert.equal(mergedDirectVsRelay[0].rttMs, 12);

  // When both are direct, lower rttMs wins
  const mergedBothDirect = mergeRemoteDevices({
    providerPeers: [
      {
        providerId: 'tailscale',
        enabled: true,
        relayPreferenceRank: 100,
        peers: [{
          ip: '100.64.0.20',
          hostname: 'HomePC-sl-server',
          uniqueId: 'HOME-PC-UUID',
          online: true,
          sideLanternHost: true,
          connectionMode: 'direct',
          rttMs: 28
        }]
      },
      {
        providerId: 'easytier',
        enabled: true,
        relayPreferenceRank: 50,
        peers: [{
          ip: '10.126.126.2',
          hostname: 'HomePC-sl-server',
          uniqueId: 'HOME-PC-UUID',
          online: true,
          sideLanternHost: true,
          connectionMode: 'direct',
          rttMs: 11
        }]
      }
    ]
  });
  assert.equal(mergedBothDirect.length, 1);
  assert.equal(mergedBothDirect[0].providerId, 'easytier');
  assert.equal(mergedBothDirect[0].rttMs, 11);

  // When both are relay, Tailscale (rank 100) beats EasyTier (rank 50)
  const mergedBothRelay = mergeRemoteDevices({
    providerPeers: [
      {
        providerId: 'easytier',
        enabled: true,
        relayPreferenceRank: 50,
        peers: [{
          ip: '10.126.126.2',
          hostname: 'HomePC-sl-server',
          uniqueId: 'HOME-PC-UUID',
          online: true,
          sideLanternHost: true,
          connectionMode: 'relay',
          rttMs: 60
        }]
      },
      {
        providerId: 'tailscale',
        enabled: true,
        relayPreferenceRank: 100,
        peers: [{
          ip: '100.64.0.20',
          hostname: 'HomePC-sl-server',
          uniqueId: 'HOME-PC-UUID',
          online: true,
          sideLanternHost: true,
          connectionMode: 'relay',
          rttMs: 70
        }]
      }
    ]
  });
  assert.equal(mergedBothRelay.length, 1);
  assert.equal(mergedBothRelay[0].providerId, 'tailscale');
});
