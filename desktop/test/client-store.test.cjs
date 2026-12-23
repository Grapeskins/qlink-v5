const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const { test } = require('node:test');
const {
  applyRemoveHost,
  applyUpsertHost,
  createClientStore,
  deduplicateHostsByUniqueId,
  DEFAULT_STREAM_SETTINGS,
  PRESET_RESOLUTIONS,
  parseAndValidateResolution,
  parseResolution,
  resolveStreamBitrateKbps
} = require('../lib/client-store.cjs');

test('fresh install defaults allowRemoteControl to false and persists stream settings & hosts', async (t) => {
  const dir = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'sl-cstore-fresh-')));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));

  const store = createClientStore({ dataDirectory: dir });
  const loaded = await store.load();
  assert.equal(loaded.allowRemoteControl, false);
  assert.equal(loaded.migratedFromLegacyHost, false);
  assert.deepEqual(loaded.streamSettings, DEFAULT_STREAM_SETTINGS);

  await store.setAllowRemoteControl(true);
  assert.equal(store.getState().allowRemoteControl, true);

  await store.updateStreamSettings({
    resolution: '3840x2160',
    fps: 120,
    bitrateKbps: 100000,
    remoteBitrateKbps: 35000,
    codec: 'hevc',
    hdr: true,
    displayMode: 'extend',
    captureSystemKeys: true,
    clipboardSync: false,
    mouseMode: 'absolute',
    windowMode: 'fullscreen'
  });

  const host = await store.upsertHost({
    name: 'Office PC',
    address: '192.168.1.42',
    port: 48989,
    route: 'manual',
    manual: true
  });
  assert.equal(host.port, 48989);
  assert.equal(host.httpsPort, 48984);

  await store.markHostPaired(host.id, {
    serverCertPem: '-----BEGIN CERTIFICATE-----\nTEST\n-----END CERTIFICATE-----',
    uniqueId: 'host-uuid-1',
    platform: 'windows'
  });
  await store.markRecentHost(host.id);

  // Reload in a brand-new store instance
  const reloaded = createClientStore({ dataDirectory: dir });
  const state = await reloaded.load();
  assert.equal(state.allowRemoteControl, true);
  assert.equal(state.recentHostId, host.id);
  assert.equal(state.streamSettings.resolution, '3840x2160');
  assert.equal(state.streamSettings.fps, 120);
  assert.equal(state.streamSettings.bitrateKbps, 100000);
  assert.equal(state.streamSettings.remoteBitrateKbps, 35000);
  assert.equal(resolveStreamBitrateKbps(state.streamSettings, 'lan'), 100000);
  assert.equal(resolveStreamBitrateKbps(state.streamSettings, 'manual'), 100000);
  assert.equal(resolveStreamBitrateKbps(state.streamSettings, 'tailscale'), 35000);
  assert.equal(state.streamSettings.hdr, true);
  assert.equal(state.streamSettings.captureSystemKeys, true);
  assert.equal(state.streamSettings.clipboardSync, false);
  assert.equal(DEFAULT_STREAM_SETTINGS.clipboardSync, true);
  assert.equal(state.hosts.length, 1);
  assert.equal(state.hosts[0].paired, true);
  assert.equal(state.hosts[0].platform, 'windows');

  // Unpair clears cert and paired flag
  await reloaded.markHostUnpaired(host.id);
  assert.equal(reloaded.getState().hosts[0].paired, false);
  assert.equal(reloaded.getState().hosts[0].serverCertPem, '');

  // Remove clears recentHostId too
  await reloaded.removeHost(host.id);
  assert.equal(reloaded.getState().hosts.length, 0);
  assert.equal(reloaded.getState().recentHostId, null);
});

test('upgrade auto-migrates allowRemoteControl to true when host/config/sunshine_state.json exists', async (t) => {
  const dir = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'sl-cstore-upgrade-')));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));

  const configDir = path.join(dir, 'host', 'config');
  await fs.mkdir(configDir, { recursive: true });
  await fs.writeFile(path.join(configDir, 'sunshine_state.json'), '{"root":{}}');

  const store = createClientStore({ dataDirectory: dir });
  const state = await store.load();
  assert.equal(state.allowRemoteControl, true);
  assert.equal(state.migratedFromLegacyHost, true);

  // User can subsequently disable it and the preference persists across restarts
  await store.setAllowRemoteControl(false);
  const store2 = createClientStore({ dataDirectory: dir });
  const state2 = await store2.load();
  assert.equal(state2.allowRemoteControl, false);
});

test('validates invalid ports and stream settings cleanly', async (t) => {
  const dir = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'sl-cstore-val-')));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));

  const store = createClientStore({ dataDirectory: dir });
  await store.load();

  await assert.rejects(() => store.upsertHost({ name: 'Bad', address: '192.168.1.5', port: 80 }), /1029/);
  await assert.rejects(() => store.upsertHost({ name: 'Bad', address: '192.168.1.5', port: 1028 }), /1029/);
  await assert.rejects(() => store.upsertHost({ name: 'Bad', address: '192.168.1.5', port: 65515 }), /65514/);
  const minValid = await store.upsertHost({ name: 'Min', address: '192.168.1.6', port: 1029 });
  assert.equal(minValid.port, 1029);
  const maxValid = await store.upsertHost({ name: 'Max', address: '192.168.1.7', port: 65514 });
  assert.equal(maxValid.port, 65514);
  await assert.rejects(() => store.upsertHost({ name: 'Bad', address: 'bad host/name', port: 47989 }), /有效的 IP/);
  await assert.rejects(() => store.updateStreamSettings({ fps: 999 }), /帧率/);
  await assert.rejects(() => store.updateStreamSettings({ bitrateKbps: 100 }), /码率/);
  assert.deepEqual(parseResolution('2560x1440'), { width: 2560, height: 1440 });
});

test('supports valid custom resolutions, rejects odd/out-of-range/malformed values, and persists reload', async (t) => {
  const dir = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'sl-cstore-res-')));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));

  assert.deepEqual(
    [...PRESET_RESOLUTIONS],
    ['match-host', '1280x720', '1920x1080', '2560x1440', '2560x1600', '3440x1440', '3840x2160']
  );

  assert.deepEqual(parseAndValidateResolution('3024x1964'), { width: 3024, height: 1964, normalized: '3024x1964' });
  assert.deepEqual(parseAndValidateResolution(' 3440X1440 '), { width: 3440, height: 1440, normalized: '3440x1440' });
  assert.deepEqual(parseAndValidateResolution('640x360'), { width: 640, height: 360, normalized: '640x360' });
  assert.deepEqual(parseAndValidateResolution('7680x4320'), { width: 7680, height: 4320, normalized: '7680x4320' });

  // Odd dimensions rejected with clear Chinese explanation about video encoders requiring even dimensions
  assert.throws(() => parseAndValidateResolution('1921x1080'), /偶数/);
  assert.throws(() => parseAndValidateResolution('1920x1081'), /偶数/);

  // Out-of-range and malformed values rejected
  assert.throws(() => parseAndValidateResolution('638x360'), /范围/);
  assert.throws(() => parseAndValidateResolution('7682x4320'), /范围/);
  assert.throws(() => parseAndValidateResolution('1920x358'), /范围/);
  assert.throws(() => parseAndValidateResolution('1920x4322'), /范围/);
  assert.throws(() => parseAndValidateResolution('invalid'), /格式/);
  assert.throws(() => parseAndValidateResolution('1920'), /格式/);
  assert.throws(() => parseAndValidateResolution(''), /格式/);
  assert.throws(() => parseAndValidateResolution(null), /分辨率/);

  const store = createClientStore({ dataDirectory: dir });
  await store.load();

  await store.updateStreamSettings({ resolution: '3024x1964' });
  assert.equal(store.getState().streamSettings.resolution, '3024x1964');
  assert.deepEqual(parseResolution(store.getState().streamSettings.resolution), { width: 3024, height: 1964 });

  await store.updateStreamSettings({ resolution: '3440x1440' });
  assert.equal(store.getState().streamSettings.resolution, '3440x1440');

  await store.updateStreamSettings({ resolution: '3024x1964' });
  await assert.rejects(() => store.updateStreamSettings({ resolution: '1921x1080' }), /偶数/);
  await assert.rejects(() => store.updateStreamSettings({ resolution: '320x240' }), /范围/);

  // Verify persistence across reload
  const reloaded = createClientStore({ dataDirectory: dir });
  const state = await reloaded.load();
  assert.equal(state.streamSettings.resolution, '3024x1964');
});

test('markHostPaired deduplicates existing saved host with same uniqueId (case-insensitive) and remaps recentHostId', async (t) => {
  const dir = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'sl-cstore-dedup-')));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));

  const store = createClientStore({ dataDirectory: dir });
  await store.load();

  // Original host paired over Tailscale and marked as recent + manual
  const tsHost = await store.upsertHost({
    id: 'ts:100.64.0.21:47989',
    name: 'StudioPC',
    address: '100.64.0.21',
    port: 47989,
    route: 'tailscale',
    providerId: 'tailscale',
    uniqueId: 'HOST-UUID-ABC',
    platform: 'windows',
    manual: true
  });
  await store.markHostPaired(tsHost.id, {
    serverCertPem: '-----BEGIN CERTIFICATE-----\nORIG\n-----END CERTIFICATE-----',
    uniqueId: 'HOST-UUID-ABC'
  });
  await store.markRecentHost(tsHost.id);
  const originalLastConnectedAt = store.getState().hosts[0].lastConnectedAt;

  // A separate entry added without uniqueId (e.g. before discovery advertised uniqueId)
  const etHost = await store.upsertHost({
    id: 'mesh:easytier:10.126.126.1:47989',
    name: '10.126.126.1',
    address: '10.126.126.1',
    port: 47989,
    route: 'remote',
    providerId: 'easytier',
    uniqueId: ''
  });
  assert.equal(store.getState().hosts.length, 2);

  // Pairing the EasyTier entry discovers the same uniqueId (different case) -> deduplicates cleanly
  const paired = await store.markHostPaired(etHost.id, {
    serverCertPem: '-----BEGIN CERTIFICATE-----\nNEW\n-----END CERTIFICATE-----',
    uniqueId: 'host-uuid-abc',
    hostname: 'StudioPC'
  });

  const state = store.getState();
  assert.equal(state.hosts.length, 1);
  assert.equal(paired.id, etHost.id);
  assert.equal(paired.paired, true);
  assert.equal(paired.serverCertPem, '-----BEGIN CERTIFICATE-----\nNEW\n-----END CERTIFICATE-----');
  assert.equal(paired.manual, true);
  assert.equal(paired.platform, 'windows');
  assert.equal(paired.name, 'StudioPC');
  assert.equal(paired.lastConnectedAt, originalLastConnectedAt);
  assert.equal(state.recentHostId, etHost.id);

  // Subsequent upsertHost with same uniqueId in different case matches the single host
  const upserted = await store.upsertHost({
    id: 'lan:192.168.1.50:47989',
    name: 'StudioPC',
    address: '192.168.1.50',
    port: 47989,
    route: 'lan',
    uniqueId: 'HOST-UUID-ABC'
  });
  assert.equal(store.getState().hosts.length, 1);
  assert.equal(upserted.id, etHost.id);
  assert.equal(upserted.paired, true);
  assert.equal(upserted.serverCertPem, '-----BEGIN CERTIFICATE-----\nNEW\n-----END CERTIFICATE-----');
});

test('upsertHost prioritizes exact ID over earlier unpaired same-uniqueId duplicate and collapses duplicates', async (t) => {
  const dir = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'sl-cstore-prio-')));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));

  const store = createClientStore({ dataDirectory: dir });
  await store.load();

  // Add paired Tailscale host before its uniqueId is known
  const tsHost = await store.upsertHost({
    id: 'ts:100.64.0.21:47989',
    name: 'StudioPC',
    address: '100.64.0.21',
    port: 47989,
    route: 'tailscale',
    providerId: 'tailscale',
    uniqueId: '',
    paired: true,
    serverCertPem: '-----BEGIN CERTIFICATE-----\nPAIRED\n-----END CERTIFICATE-----'
  });

  // Add an unpaired manual host with the same uniqueId (prepended earlier in state.hosts)
  const manualDup = await store.upsertHost({
    id: 'host:manual-dup',
    name: '192.168.1.99',
    address: '192.168.1.99',
    port: 47989,
    route: 'manual',
    uniqueId: 'HOST-UID-PRIO',
    platform: 'windows',
    paired: false,
    manual: true
  });
  await store.markRecentHost(manualDup.id);
  assert.equal(store.getState().hosts.length, 2);
  assert.equal(store.getState().hosts[0].id, manualDup.id);
  assert.equal(store.getState().hosts[1].id, tsHost.id);

  // Upserting with tsHost.id + uniqueId MUST select exact-ID tsHost (not earlier manualDup)
  // and collapse manualDup while remapping recentHostId -> tsHost.id
  const saved = await store.upsertHost({
    id: tsHost.id,
    name: 'StudioPC',
    address: '100.64.0.21',
    port: 47989,
    route: 'tailscale',
    providerId: 'tailscale',
    uniqueId: 'host-uid-prio',
    paired: true
  });

  const state = store.getState();
  assert.equal(state.hosts.length, 1);
  assert.equal(saved.id, tsHost.id);
  assert.equal(state.hosts[0].id, tsHost.id);
  assert.equal(state.hosts[0].paired, true);
  assert.equal(state.hosts[0].manual, true);
  assert.equal(state.hosts[0].platform, 'windows');
  assert.equal(state.hosts[0].serverCertPem, '-----BEGIN CERTIFICATE-----\nPAIRED\n-----END CERTIFICATE-----');
  assert.equal(state.recentHostId, tsHost.id);

  // Also verify priority 2: paired same-uniqueId beats earlier unpaired same-uniqueId for a new incoming ID
  const legacyState = {
    allowRemoteControl: false,
    migratedFromLegacyHost: false,
    recentHostId: 'unpaired-earlier',
    streamSettings: { ...DEFAULT_STREAM_SETTINGS },
    hosts: [
      {
        id: 'unpaired-earlier',
        name: '192.168.1.99',
        address: '192.168.1.99',
        port: 47989,
        httpsPort: 47984,
        route: 'manual',
        providerId: '',
        uniqueId: 'UID-SHARED',
        platform: 'windows',
        paired: false,
        serverCertPem: '',
        manual: true,
        lastConnectedAt: 100
      },
      {
        id: 'paired-later',
        name: 'StudioPC',
        address: '100.64.0.21',
        port: 47989,
        httpsPort: 47984,
        route: 'tailscale',
        providerId: 'tailscale',
        uniqueId: 'uid-shared',
        platform: '',
        paired: true,
        serverCertPem: 'CERT-PAIRED',
        manual: false,
        lastConnectedAt: 200
      }
    ]
  };
  const { nextState, saved: merged } = applyUpsertHost(legacyState, {
    id: 'mesh:easytier:10.126.126.1:47989',
    name: 'StudioPC',
    address: '10.126.126.1',
    port: 47989,
    route: 'remote',
    providerId: 'easytier',
    uniqueId: 'UID-SHARED',
    paired: true
  });
  assert.equal(nextState.hosts.length, 1);
  assert.equal(merged.id, 'paired-later');
  assert.equal(merged.serverCertPem, 'CERT-PAIRED');
  assert.equal(merged.manual, true);
  assert.equal(merged.platform, 'windows');
  assert.equal(nextState.recentHostId, 'paired-later');
});

test('load deduplicates legacy same-uniqueId entries (paired > most recent > first) and remaps recentHostId', async (t) => {
  const dir = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'sl-cstore-load-dedup-')));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));

  const legacyJson = {
    allowRemoteControl: false,
    migratedFromLegacyHost: false,
    recentHostId: 'legacy-unpaired',
    streamSettings: { ...DEFAULT_STREAM_SETTINGS },
    hosts: [
      {
        id: 'legacy-unpaired',
        name: '192.168.1.99',
        address: '192.168.1.99',
        port: 47989,
        httpsPort: 47984,
        route: 'manual',
        providerId: '',
        uniqueId: 'UID-DUP-1',
        platform: 'windows',
        paired: false,
        serverCertPem: '',
        manual: true,
        lastConnectedAt: 900
      },
      {
        id: 'ts:100.64.0.21:47989',
        name: 'StudioPC',
        address: '100.64.0.21',
        port: 47989,
        httpsPort: 47984,
        route: 'tailscale',
        providerId: 'tailscale',
        uniqueId: 'uid-dup-1',
        platform: '',
        paired: true,
        serverCertPem: '-----BEGIN CERTIFICATE-----\nSAVED\n-----END CERTIFICATE-----',
        manual: false,
        lastConnectedAt: 400
      },
      {
        id: 'unpaired-older',
        name: 'OldBox',
        address: '192.168.1.70',
        port: 47989,
        route: 'lan',
        uniqueId: 'UID-DUP-2',
        paired: false,
        lastConnectedAt: 100
      },
      {
        id: 'unpaired-newer',
        name: 'NewBox',
        address: '192.168.1.71',
        port: 47989,
        route: 'lan',
        uniqueId: 'uid-dup-2',
        paired: false,
        lastConnectedAt: 500
      },
      {
        id: 'no-uid-host',
        name: 'Standalone',
        address: '10.0.0.8',
        port: 47989,
        route: 'manual',
        uniqueId: '',
        manual: true
      }
    ]
  };
  await fs.writeFile(path.join(dir, 'client-state.json'), JSON.stringify(legacyJson, null, 2));

  const store = createClientStore({ dataDirectory: dir });
  const loaded = await store.load();

  assert.equal(loaded.hosts.length, 3);
  // Group 1: paired entry wins over earlier unpaired entry with higher lastConnectedAt
  const g1 = loaded.hosts.find(h => h.uniqueId.toLowerCase() === 'uid-dup-1');
  assert.equal(g1.id, 'ts:100.64.0.21:47989');
  assert.equal(g1.paired, true);
  assert.equal(g1.manual, true);
  assert.equal(g1.platform, 'windows');
  assert.equal(g1.serverCertPem, '-----BEGIN CERTIFICATE-----\nSAVED\n-----END CERTIFICATE-----');
  assert.equal(g1.lastConnectedAt, 900);
  assert.equal(loaded.recentHostId, 'ts:100.64.0.21:47989');

  // Group 2: both unpaired -> higher lastConnectedAt wins
  const g2 = loaded.hosts.find(h => h.uniqueId.toLowerCase() === 'uid-dup-2');
  assert.equal(g2.id, 'unpaired-newer');
  assert.equal(g2.lastConnectedAt, 500);

  // Entry without uniqueId stays intact
  assert.ok(loaded.hosts.some(h => h.id === 'no-uid-host'));

  // Persisted file on disk should also be cleaned up
  const persisted = JSON.parse(await fs.readFile(path.join(dir, 'client-state.json'), 'utf8'));
  assert.equal(persisted.hosts.length, 3);
  assert.equal(persisted.recentHostId, 'ts:100.64.0.21:47989');
});

test('removeHost removes target and all legacy same-uniqueId duplicates and clears recentHostId', () => {
  const legacyState = {
    allowRemoteControl: false,
    migratedFromLegacyHost: false,
    recentHostId: 'dup-easytier',
    streamSettings: { ...DEFAULT_STREAM_SETTINGS },
    hosts: [
      {
        id: 'ts:100.64.0.21:47989',
        name: 'StudioPC',
        address: '100.64.0.21',
        port: 47989,
        httpsPort: 47984,
        route: 'tailscale',
        providerId: 'tailscale',
        uniqueId: 'HOST-REMOVE-UID',
        platform: 'windows',
        paired: true,
        serverCertPem: 'CERT',
        manual: false,
        lastConnectedAt: 300
      },
      {
        id: 'dup-easytier',
        name: 'StudioPC',
        address: '10.126.126.1',
        port: 47989,
        httpsPort: 47984,
        route: 'remote',
        providerId: 'easytier',
        uniqueId: 'host-remove-uid',
        platform: 'windows',
        paired: false,
        serverCertPem: '',
        manual: false,
        lastConnectedAt: 100
      },
      {
        id: 'other-host',
        name: 'OtherPC',
        address: '192.168.1.50',
        port: 47989,
        httpsPort: 47984,
        route: 'lan',
        providerId: '',
        uniqueId: 'DIFFERENT-UID',
        platform: 'macos',
        paired: true,
        serverCertPem: 'OTHER-CERT',
        manual: false,
        lastConnectedAt: 200
      }
    ]
  };

  const afterRemove = applyRemoveHost(legacyState, 'ts:100.64.0.21:47989');
  assert.equal(afterRemove.hosts.length, 1);
  assert.equal(afterRemove.hosts[0].id, 'other-host');
  assert.equal(afterRemove.recentHostId, null);
});

test('validateStreamSettings handles micMode defaults, valid modes, and rejects invalid values', async (t) => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'sidelantern-mic-mode-'));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));
  const store = createClientStore({ dataDirectory: dir });
  const initial = await store.load();
  assert.equal(initial.streamSettings.micMode, 'auto');

  const updated = await store.updateStreamSettings({ micMode: 'manual' });
  assert.equal(updated.streamSettings.micMode, 'manual');

  const disabled = await store.updateStreamSettings({ micMode: 'off' });
  assert.equal(disabled.streamSettings.micMode, 'off');

  await assert.rejects(store.updateStreamSettings({ micMode: 'always_on' }), /无效的麦克风模式/);
});

test('deduplicateHostsByUniqueId, applyUpsertHost, and markHostPaired preserve publicHost and preferredRoute across duplicates', async (t) => {
  const deduped = deduplicateHostsByUniqueId([
    {
      id: 'dup-unpaired',
      name: 'jarvis',
      address: '10.126.126.1',
      port: 47989,
      route: 'remote',
      providerId: 'easytier',
      uniqueId: 'UID-WAN-KEEP',
      publicHost: '101.67.158.80',
      preferredRoute: 'wan',
      manualAddress: '203.0.113.5',
      manualPort: 48989,
      paired: false,
      lastConnectedAt: 100
    },
    {
      id: 'winner-paired',
      name: 'jarvis',
      address: '10.126.126.1',
      port: 47989,
      route: 'remote',
      providerId: 'easytier',
      uniqueId: 'uid-wan-keep',
      publicHost: '',
      preferredRoute: 'auto',
      paired: true,
      serverCertPem: 'CERT-1',
      lastConnectedAt: 200
    }
  ], 'dup-unpaired');
  assert.equal(deduped.changed, true);
  assert.equal(deduped.hosts.length, 1);
  assert.equal(deduped.hosts[0].publicHost, '101.67.158.80');
  assert.equal(deduped.hosts[0].preferredRoute, 'wan');
  assert.equal(deduped.hosts[0].manualAddress, '203.0.113.5');
  assert.equal(deduped.hosts[0].manualPort, 48989);
  assert.equal(deduped.recentHostId, 'winner-paired');

  const cleared = applyUpsertHost({ hosts: deduped.hosts, recentHostId: deduped.recentHostId }, {
    id: 'winner-paired',
    name: 'jarvis',
    address: '10.126.126.1',
    port: 47989,
    route: 'remote',
    providerId: 'easytier',
    uniqueId: 'UID-WAN-KEEP',
    paired: true,
    clearPublicHost: true
  });
  assert.equal(cleared.saved.publicHost, '');
  assert.equal(cleared.saved.preferredRoute, 'wan');

  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'sl-cstore-pair-wan-'));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));
  const store = createClientStore({ dataDirectory: dir });
  await store.load();
  const h = await store.upsertHost({
    id: 'mesh:easytier:10.126.126.1:47989',
    name: 'jarvis',
    address: '10.126.126.1',
    port: 47989,
    route: 'remote',
    providerId: 'easytier',
    uniqueId: 'UID-PAIR-WAN'
  });
  const paired = await store.markHostPaired(h.id, {
    serverCertPem: 'CERT-2',
    uniqueId: 'UID-PAIR-WAN',
    publicHost: '101.67.158.80'
  });
  assert.equal(paired.publicHost, '101.67.158.80');
});
