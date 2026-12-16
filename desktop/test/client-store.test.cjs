const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const { test } = require('node:test');
const {
  createClientStore,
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
    ['1280x720', '1920x1080', '2560x1440', '2560x1600', '3440x1440', '3840x2160']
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
