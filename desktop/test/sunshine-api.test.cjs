const assert = require('node:assert/strict');
const https = require('node:https');
const { once } = require('node:events');
const { test } = require('node:test');
const { createSunshineClient } = require('../lib/sunshine-api.cjs');

const {issued, other} = require('./fixtures/identities.cjs');

const requestId = '0123456789abcdef0123456789abcdef';
const deviceId = '7419eb27-6ee2-47e1-8644-d0f8418fe92d';
const defaults = {
  encoder: 'auto',
  encodingQualityPreset: 'auto',
  maxBitrateMbps: 0,
  hevc: 'auto',
  av1: 'auto',
  audio: true,
  adaptiveStreaming: true,
  clipboardSync: true,
  micForwarding: true,
};

async function fixture(t, respond, identity = issued) {
  const requests = [];
  const server = https.createServer(identity, async (request, response) => {
    try {
      const chunks = [];
      for await (const chunk of request) chunks.push(chunk);
      const payload = Buffer.concat(chunks).toString();
      const recorded = { method: request.method, url: request.url, headers: request.headers,
        body: payload ? JSON.parse(payload) : undefined };
      requests.push(recorded);
      const [statusCode, result, headers = {}] = respond(recorded);
      response.writeHead(statusCode, { 'content-type': 'application/json', ...headers });
      response.end(JSON.stringify(result));
    } catch {
      response.writeHead(500);
      response.end();
    }
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => new Promise(resolve => server.close(resolve)));
  const client = createSunshineClient({
    port: server.address().port, username: 'side-lantern', password: 'synthetic-test-password', certificate: issued.cert,
  });
  return { client, requests };
}

test('authenticates only the pinned endpoint and sends no credentials for ping', async (t) => {
  const { client, requests } = await fixture(t, () => [200, { status: true, locale: 'en' }]);
  assert.equal(await client.ping(), true);
  assert.deepEqual((await client.getSettings()), defaults);
  assert.equal(requests[0].url, '/api/configLocale');
  assert.equal(requests[0].headers.authorization, undefined);
  assert.equal(requests[1].headers.authorization, `Basic ${Buffer.from('side-lantern:synthetic-test-password').toString('base64')}`);
});

test('rejects a different certificate even with the same common name without sending credentials', async (t) => {
  const { client, requests } = await fixture(t, () => [200, {}], other);
  await assert.rejects(client.getSettings(), /证书/);
  assert.deepEqual(requests, []);
});

test('does not follow redirects', async (t) => {
  const { client, requests } = await fixture(t, () => [302, {}, { location: '/another-route' }]);
  await assert.rejects(client.getSettings(), /302/);
  assert.deepEqual(requests.map(request => request.url), ['/api/config']);
});

test('writes owned settings without metadata or losing advanced configuration', async (t) => {
  const existing = {
    status: true, platform: 'windows', version: 'test', encoder: 'nvenc',
    max_bitrate: '22500', hevc_mode: '1', av1_mode: '3', stream_audio: 'disabled',
    port: '48989', output_name: '{other-screen}', nvenc_preset: 'p3',
  };
  const { client, requests } = await fixture(t, ({ method }) => [200, method === 'GET' ? existing : { status: true }]);
  assert.deepEqual(await client.getSettings(), {
    encoder: 'nvenc',
    encodingQualityPreset: 'auto',
    maxBitrateMbps: 22.5,
    hevc: 'disabled',
    av1: 'auto',
    audio: false,
    adaptiveStreaming: true,
    clipboardSync: true,
    micForwarding: true,
  });
  const selected = { ...defaults, encoder: 'software', maxBitrateMbps: 42.125, av1: 'disabled' };
  assert.deepEqual(await client.saveSettings(selected), selected);
  assert.deepEqual(requests.at(-1).body, {
    port: '48989', output_name: '{other-screen}', nvenc_preset: 'p3',
    encoder: 'software', max_bitrate: 42125, av1_mode: 1,
  });
});

test('reads and writes encoding_quality_preset and adaptive_streaming with backward compatibility', async (t) => {
  let configOnHost = {
    status: true,
    port: '48989',
    encoding_quality_preset: 'high_quality',
    adaptive_streaming: 'disabled',
    nvenc_preset: '1',
    nvenc_twopass: 'quarter_res',
    nvenc_spatial_aq: 'disabled',
    nvenc_vbv_increase: '0',
  };
  const { client, requests } = await fixture(t, ({ method, body }) => {
    if (method === 'POST') {
      configOnHost = { status: true, ...body };
      return [200, { status: true }];
    }
    return [200, configOnHost];
  });

  assert.deepEqual(await client.getSettings(), {
    ...defaults,
    encodingQualityPreset: 'high_quality',
    adaptiveStreaming: false,
  });

  // Saving unrelated fields without changing encodingQualityPreset preserves explicit nvenc_* overrides
  const samePreset = { ...defaults, encodingQualityPreset: 'high_quality', adaptiveStreaming: true };
  assert.deepEqual(await client.saveSettings(samePreset), samePreset);
  assert.deepEqual(requests.at(-1).body, {
    port: '48989',
    encoding_quality_preset: 'high_quality',
    adaptive_streaming: 'enabled',
    nvenc_preset: '1',
    nvenc_twopass: 'quarter_res',
    nvenc_spatial_aq: 'disabled',
    nvenc_vbv_increase: '0',
  });

  // Changing encodingQualityPreset clears stale nvenc_* override keys so they cannot shadow the chosen preset
  const updated = { ...defaults, encodingQualityPreset: 'balanced', adaptiveStreaming: true };
  assert.deepEqual(await client.saveSettings(updated), updated);
  assert.deepEqual(requests.at(-1).body, {
    port: '48989',
    encoding_quality_preset: 'balanced',
    adaptive_streaming: 'enabled',
  });

  // Changing preset to low_latency + disabling adaptive writes 'disabled'
  const lowLatencyOff = { ...defaults, encodingQualityPreset: 'low_latency', adaptiveStreaming: false };
  assert.deepEqual(await client.saveSettings(lowLatencyOff), lowLatencyOff);
  assert.deepEqual(requests.at(-1).body, {
    port: '48989',
    encoding_quality_preset: 'low_latency',
    adaptive_streaming: 'disabled',
  });

  // Resetting preset back to auto removes encoding_quality_preset and clears any nvenc_* keys
  configOnHost = {
    ...configOnHost,
    nvenc_preset: '5',
    nvenc_twopass: 'full_res',
    nvenc_spatial_aq: 'enabled',
    nvenc_vbv_increase: '30',
  };
  const backToAuto = { ...defaults, encodingQualityPreset: 'auto', adaptiveStreaming: true };
  assert.deepEqual(await client.saveSettings(backToAuto), backToAuto);
  assert.equal(Object.hasOwn(requests.at(-1).body, 'encoding_quality_preset'), false);
  assert.equal(Object.hasOwn(requests.at(-1).body, 'nvenc_preset'), false);
  assert.equal(Object.hasOwn(requests.at(-1).body, 'nvenc_twopass'), false);
  assert.equal(Object.hasOwn(requests.at(-1).body, 'nvenc_spatial_aq'), false);
  assert.equal(Object.hasOwn(requests.at(-1).body, 'nvenc_vbv_increase'), false);
  assert.equal(requests.at(-1).body.adaptive_streaming, 'enabled');

  // Unknown preset values from a newer/custom host fall back safely to auto
  configOnHost = { status: true, encoding_quality_preset: 'ultra_future', adaptive_streaming: 'false' };
  const fallback = await client.getSettings();
  assert.equal(fallback.encodingQualityPreset, 'auto');
  assert.equal(fallback.adaptiveStreaming, false);

  // Validation rejects invalid preset values or non-boolean adaptiveStreaming / clipboardSync / micForwarding
  await assert.rejects(client.saveSettings({ ...defaults, encodingQualityPreset: 'invalid' }), /串流设置无效/);
  await assert.rejects(client.saveSettings({ ...defaults, adaptiveStreaming: 'yes' }), /串流设置无效/);
  await assert.rejects(client.saveSettings({ ...defaults, clipboardSync: 'yes' }), /串流设置无效/);
  await assert.rejects(client.saveSettings({ ...defaults, micForwarding: 'yes' }), /串流设置无效/);

  // clipboard_sync and mic_forwarding round-trip cleanly with default true when omitted
  configOnHost = { status: true, port: '48989' };
  assert.equal((await client.getSettings()).clipboardSync, true);
  assert.equal((await client.getSettings()).micForwarding, true);
  await client.saveSettings({ ...defaults, clipboardSync: false, micForwarding: false });
  assert.equal(requests.at(-1).body.clipboard_sync, 'disabled');
  assert.equal(requests.at(-1).body.mic_forwarding, 'disabled');
  assert.equal((await client.getSettings()).clipboardSync, false);
  assert.equal((await client.getSettings()).micForwarding, false);
  await client.saveSettings({ ...defaults, clipboardSync: true, micForwarding: true });
  assert.equal(requests.at(-1).body.clipboard_sync, 'enabled');
  assert.equal(requests.at(-1).body.mic_forwarding, 'enabled');
  assert.equal((await client.getSettings()).clipboardSync, true);
  assert.equal((await client.getSettings()).micForwarding, true);
});

test('manages stream applications by index and preserves advanced settings on edit', async (t) => {
  const imported = {
    name: 'Steam', cmd: 'steam://open/bigpicture', 'prep-cmd': [{ undo: 'steam://close/bigpicture' }],
    'auto-detach': true, 'working-dir': 'C:\\Games', 'image-path': 'steam.png',
  };
  const { client, requests } = await fixture(t, ({ method }) =>
    [200, method === 'GET' ? { apps: [{ name: 'Desktop' }, imported] } : { status: true }]);
  const [desktop, steam] = await client.getApplications();
  assert.equal(desktop.name, 'Desktop');
  assert.equal(steam.command, imported.cmd);

  await client.saveApplication({ ...steam, name: 'Steam TV', workingDirectory: '' });
  assert.deepEqual(requests.at(-1).body, {
    ...imported, index: 1, name: 'Steam TV', 'working-dir': null,
  });
  await client.saveApplication({ index: -1, name: 'New desktop', command: '', workingDirectory: '', imagePath: '' });
  assert.deepEqual(requests.at(-1).body, {
    index: -1, name: 'New desktop', cmd: null, 'working-dir': null, 'image-path': null,
  });
  await client.deleteApplication(desktop);
  assert.equal(requests.at(-1).method, 'DELETE');
  assert.equal(requests.at(-1).url, '/api/apps/0');
});

test('rejects edits and deletions if an application changed before saving', async (t) => {
  let apps = [{ name: 'Desktop' }];
  const { client, requests } = await fixture(t, () => [200, { apps }]);
  const [app] = await client.getApplications();
  apps = [{ name: 'Different application' }];
  await assert.rejects(client.saveApplication({ ...app, name: 'New name' }), /已变更/);
  await assert.rejects(client.deleteApplication(app), /已变更/);
  assert.ok(requests.every(request => request.method === 'GET'));
});

test('handles scoped pairing, device UUIDs and unsuccessful actions', async (t) => {
  const { client, requests } = await fixture(t, ({ method, url }) => {
    if (url === '/api/clients/list') return [200, {status: true, named_certs: [
      { uuid: deviceId, name: 'Moonlight', enabled: false },
    ]}];
    if (method === 'GET') return [200, { pairings: [
      { id: requestId, name: 'iPad', address: '192.168.1.12' },
      { id: 'fedcba9876543210fedcba9876543210', name: 'Remote Mac', address: '127.0.0.1', expires_in_ms: 295123.4, via_overlay: true, overlay_provider: 'tailscale' },
      { id: '0123456789abcdef0123456789abcdef', name: 'EasyTier iPad', address: '127.0.0.1', expires_in_ms: 180000, via_overlay: true, overlay_provider: 'easytier' }
    ] }];
    return [200, { status: method !== 'DELETE' }];
  });
  assert.deepEqual(await client.getDevices(), [{ id: deviceId, name: 'Moonlight', enabled: false }]);
  assert.deepEqual(await client.getPairings(), [
    { id: requestId, name: 'iPad', address: '192.168.1.12', expiresInMs: null, viaOverlay: false, overlayProvider: '' },
    { id: 'fedcba9876543210fedcba9876543210', name: 'Remote Mac', address: '127.0.0.1', expiresInMs: 295123, viaOverlay: true, overlayProvider: 'tailscale' },
    { id: '0123456789abcdef0123456789abcdef', name: 'EasyTier iPad', address: '127.0.0.1', expiresInMs: 180000, viaOverlay: true, overlayProvider: 'easytier' }
  ]);
  await assert.rejects(client.approvePairing({ id: 'invalid', pin: '0123', name: 'iPad' }), /配对请求/);
  await assert.rejects(client.approvePairing({ id: requestId, pin: '12345', name: 'iPad' }), /PIN/);
  assert.equal(requests.length, 2);
  await client.approvePairing({ id: requestId, pin: '0123', name: 'iPad' });
  assert.deepEqual(requests.at(-1).body, { pairing_id: requestId, pin: '0123', name: 'iPad' });
  await assert.rejects(client.cancelPairing(requestId), /取消配对/);
  assert.deepEqual(requests.at(-1).body, { pairing_id: requestId });
  await client.unpair(deviceId);
  assert.deepEqual(requests.at(-1).body, { uuid: deviceId });
});

test('allows manual PIN approval only after the legacy endpoint is detected', async (t) => {
  const { client, requests } = await fixture(t, ({ method }) => method === 'GET' ? [404, {}] : [200, { status: true }]);
  await assert.rejects(client.approvePairing({ id: null, pin: '0123', name: 'iPad' }), /配对请求/);
  assert.equal(requests.length, 0);
  assert.equal(await client.getPairings(), null);
  await client.approvePairing({ id: null, pin: '0123', name: 'iPad' });
  assert.deepEqual(requests.at(-1).body, { pin: '0123', name: 'iPad' });
});

test('reads authenticated live sessions and distinguishes an older host from idle', async (t) => {
  const active = await fixture(t, () => [200, {status: true, sessions: [
    {device_id: deviceId, name: 'Tablet', source: null},
    {device_id: 'untrusted-id', name: 'Invalid'},
  ]}]);
  assert.deepEqual(await active.client.getSessions(), [{deviceId, name: 'Tablet', source: null}]);
  assert.equal(active.requests[0].url, '/api/sessions');
  assert.match(active.requests[0].headers.authorization, /^Basic /);
  const legacy = await fixture(t, () => [404, {}]);
  assert.equal(await legacy.client.getSessions(), null);
  const idle = await fixture(t, () => [200, {status: true, sessions: []}]);
  assert.deepEqual(await idle.client.getSessions(), []);
});

test('updates an engine-resolved display ID while preserving unrelated configuration', async (t) => {
  const outputId = `{${deviceId}}`;
  const displays = [{device_id: outputId, display_name: '\\\\.\\DISPLAY3'}];
  const {client, requests} = await fixture(t, ({url, method}) => {
    if (url === '/api/displays') return [200, {status: true, displays}];
    if (method === 'POST') return [200, {status: true}];
    return [200, {status: true, output_name: outputId, nvenc_preset: 'p3'}];
  });
  assert.deepEqual(await client.getDisplays(), displays);
  assert.equal(await client.getOutput(), outputId);
  await assert.rejects(client.saveSettings(defaults, '\\\\.\\DISPLAY3'), /标识无效/);
  await client.saveSettings(defaults, '');
  assert.deepEqual(requests.at(-1).body, {nvenc_preset: 'p3'});
  await client.saveSettings(defaults, outputId);
  assert.deepEqual(requests.at(-1).body, {nvenc_preset: 'p3', output_name: outputId});
});

test('accepts videotoolbox encoder and macOS libdisplaydevice display IDs', async (t) => {
  const macOutputId = 'macos-edid-0123456789abcdef';
  const {client, requests} = await fixture(t, ({method}) =>
    [200, method === 'GET' ? {status: true, encoder: 'videotoolbox', output_name: macOutputId} : {status: true}]);
  assert.equal((await client.getSettings()).encoder, 'videotoolbox');
  assert.equal(await client.getOutput(), macOutputId);
  const saved = {...defaults, encoder: 'videotoolbox'};
  assert.deepEqual(await client.saveSettings(saved, macOutputId), saved);
  assert.deepEqual(requests.at(-1).body, {encoder: 'videotoolbox', output_name: macOutputId});
});

test('reads macOS permission statuses and sends permission requests', async (t) => {
  const permissions = [
    {id: 'screen_recording', status: 'denied', required: true, verifiable: true, requestable: true},
    {id: 'input', status: 'granted', required: true, verifiable: true, requestable: true},
    {id: 'unknown_perm', status: 'denied', required: true, verifiable: true, requestable: true},
  ];
  const {client, requests} = await fixture(t, ({method, url}) => {
    if (url === '/api/permissions' && method === 'GET') return [200, {permissions}];
    if (url === '/api/permissions/request' && method === 'POST') return [200, {status: true}];
    return [404, {}];
  });
  assert.deepEqual(await client.getPermissions(), [
    {id: 'screen_recording', status: 'denied', required: true, verifiable: true, requestable: true},
    {id: 'input', status: 'granted', required: true, verifiable: true, requestable: true},
  ]);
  await assert.rejects(client.requestPermission('invalid'), /权限标识/);
  await client.requestPermission('screen_recording');
  assert.deepEqual(requests.at(-1).body, {id: 'screen_recording'});

  const legacy = await fixture(t, () => [404, {}]);
  assert.equal(await legacy.client.getPermissions(), null);
});

test('accepts macOS virtual display ID and manages virtual display endpoint', async (t) => {
  const virtualId = 'macos-virtual-sidelantern';
  const mode = {width: 1920, height: 1080, refreshRate: 60};
  let conflict = false;
  const {client, requests} = await fixture(t, ({method, url, body}) => {
    if (url === '/api/virtual-display' && method === 'GET') {
      return [200, {status: true, available: true, controllable: true, detected: true, enabled: false, output_id: virtualId, display_name: '', mode: null, modes: [mode]}];
    }
    if (url === '/api/virtual-display' && method === 'POST') {
      if (conflict) return [409, {status: false, error: 'stream_active'}];
      return [200, {status: true, available: true, controllable: true, detected: true, enabled: body.enabled, output_id: virtualId, display_name: body.enabled ? '2' : '', mode: body.enabled ? mode : null, modes: [mode]}];
    }
    return [200, method === 'GET' ? {status: true, output_name: virtualId} : {status: true}];
  });

  await client.saveSettings(defaults, virtualId);
  assert.deepEqual(requests.at(-1).body, {output_name: virtualId});

  const initial = await client.getVirtualDisplay();
  assert.equal(initial.available, true);
  assert.equal(initial.enabled, false);
  assert.equal(initial.outputId, virtualId);

  const enabled = await client.setVirtualDisplay({enabled: true, ...mode});
  assert.equal(enabled.enabled, true);
  assert.equal(enabled.displayName, '2');

  conflict = true;
  await assert.rejects(client.setVirtualDisplay({enabled: false}), /请先结束使用虚拟副屏的串流，再关闭虚拟显示器/);
  await assert.rejects(client.setVirtualDisplay({enabled: true, ...mode}), /请先结束使用虚拟副屏的串流，再更改虚拟显示器设置/);
  await assert.rejects(client.setVirtualDisplay({enabled: true, width: -1, height: 1080}), /模式参数无效/);

  const legacy = await fixture(t, () => [404, {}]);
  assert.equal(await legacy.client.getVirtualDisplay(), null);

  const winId = '{5eb52002-659f-5729-bdd8-9cdc4efd1bf5}';
  const winFixture = await fixture(t, ({method, url, body}) => {
    if (url === '/api/virtual-display' && method === 'GET') {
      return [200, {status: true, available: true, controllable: true, detected: true, enabled: false, state: 'ready', output_id: winId, display_name: '', mode: null, modes: []}];
    }
    if (url === '/api/virtual-display' && method === 'POST') {
      return [200, {status: true, available: true, controllable: true, detected: true, enabled: body.enabled, state: body.enabled ? 'active' : 'ready', output_id: winId, display_name: body.enabled ? String.raw`\\.\DISPLAY2` : '', mode: body.enabled ? mode : null, modes: body.enabled ? [mode] : []}];
    }
    return [200, {status: true}];
  });
  const winInitial = await winFixture.client.getVirtualDisplay();
  assert.equal(winInitial.state, 'ready');
  assert.equal(winInitial.outputId, winId);
  const winEnabled = await winFixture.client.setVirtualDisplay({enabled: true});
  assert.equal(winEnabled.state, 'active');
  assert.equal(winEnabled.displayName, String.raw`\\.\DISPLAY2`);
  assert.equal(winInitial.syncResolution, undefined);

  let syncState = true;
  const syncFixture = await fixture(t, ({method, url, body}) => {
    if (url === '/api/virtual-display' && method === 'GET') {
      return [200, {status: true, available: true, controllable: false, detected: true, enabled: false, sync_resolution: syncState, state: 'ready', output_id: winId, display_name: '', mode: null, modes: []}];
    }
    if (url === '/api/virtual-display' && method === 'POST') {
      if (typeof body.sync_resolution === 'boolean') syncState = body.sync_resolution;
      return [200, {status: true, available: true, controllable: false, detected: true, enabled: false, sync_resolution: syncState, state: 'ready', output_id: winId, display_name: '', mode: null, modes: []}];
    }
    return [200, {status: true}];
  });
  assert.equal((await syncFixture.client.getVirtualDisplay()).syncResolution, true);
  assert.equal((await syncFixture.client.setVirtualDisplay({syncResolution: false})).syncResolution, false);
  assert.deepEqual(syncFixture.requests.at(-1).body, {sync_resolution: false});
  await assert.rejects(syncFixture.client.setVirtualDisplay({syncResolution: 'false'}), /分辨率同步参数无效/);
});

test('updates and tolerates missing remote access endpoint', async (t) => {
  const {client, requests} = await fixture(t, ({method, url, body}) => {
    if (url === '/api/remote-access' && method === 'POST') {
      return [200, {status: true, tailscaleIp: body.tailscaleIp, magicDns: body.magicDns}];
    }
    return [404, {}];
  });

  await assert.rejects(client.setRemoteAccess({tailscaleIp: 123}), /参数无效/);
  const updated = await client.setRemoteAccess({tailscaleIp: '100.64.0.5', magicDns: 'mac.tailnet.ts.net'});
  assert.deepEqual(updated, {tailscaleIp: '100.64.0.5', magicDns: 'mac.tailnet.ts.net'});
  assert.deepEqual(requests.at(-1).body, {tailscaleIp: '100.64.0.5', magicDns: 'mac.tailnet.ts.net'});

  const legacy = await fixture(t, () => [404, {}]);
  assert.equal(await legacy.client.setRemoteAccess({tailscaleIp: '100.64.0.5'}), null);
});

test('reads and installs virtual mic via host API and tolerates 404 on legacy engines', async (t) => {
  const {client, requests} = await fixture(t, ({method, url}) => {
    if (url === '/api/virtual-mic' && method === 'GET') {
      return [200, {
        status: true,
        platform: 'win32',
        supported: true,
        steam_installed: true,
        driver_inf_found: true,
        endpoints_ready: false,
        render_endpoint_ready: false,
        capture_endpoint_ready: false,
        driver_inf_path: 'C:\\Program Files (x86)\\Common Files\\Steam\\drivers\\Windows10\\x64\\SteamStreamingMicrophone.inf',
        installed: false,
        auto_trigger: false
      }];
    }
    if (url === '/api/virtual-mic' && method === 'POST') {
      return [200, {
        status: false,
        ok: false,
        platform: 'win32',
        supported: true,
        requires_elevation: true,
        win32_error: 5,
        error: 'Administrator privileges are required.',
        steam_installed: true,
        driver_inf_found: true,
        endpoints_ready: false,
        installed: false,
        auto_trigger: false
      }];
    }
    return [404, {}];
  });

  const status = await client.getVirtualMic();
  assert.equal(status.platform, 'win32');
  assert.equal(status.steamInstalled, true);
  assert.equal(status.driverInfFound, true);
  assert.equal(status.endpointsReady, false);

  const installResult = await client.installVirtualMic();
  assert.equal(installResult.ok, false);
  assert.equal(installResult.requiresElevation, true);
  assert.equal(installResult.win32Error, 5);
  assert.deepEqual(requests.at(-1).body, {action: 'install'});

  const legacy = await fixture(t, () => [404, {}]);
  assert.equal(await legacy.client.getVirtualMic(), null);
  assert.equal(await legacy.client.installVirtualMic(), null);
});
