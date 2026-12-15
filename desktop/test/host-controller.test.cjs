const assert = require('node:assert/strict');
const test = require('node:test');
const {createHostController} = require('../lib/host-controller.cjs');

const settings = {encoder: 'auto', maxBitrateMbps: 0, hevc: 'auto', av1: 'auto', audio: true};

test('serializes start and stop, and applies settings by restarting only the owned host', async () => {
  const actions = [];
  const client = {
    getDevices: async () => [{id: 'one', name: 'Moonlight', enabled: true}],
    getPairings: async () => null,
    saveSettings: async value => {actions.push(['save', value]); return value;}
  };
  const host = createHostController({open: async () => {
    actions.push('start');
    return {client, settings, engine: {exited: new Promise(() => {}),
      stop: async () => {actions.push('stop');}}};
  }});
  await Promise.all([host.start(), host.start()]);
  assert.deepEqual(actions, ['start']);
  assert.equal(host.getState().legacyPairing, true);
  assert.equal(host.getState().devices.length, 1);
  await host.saveSettings(settings);
  assert.deepEqual(actions, ['start', ['save', settings], 'stop', 'start']);
  await host.stop();
  assert.equal(host.getState().phase, 'stopped');
  assert.equal(host.getState().devices.length, 1);
  await assert.rejects(host.approvePairing({id: null, pin: '1234'}), /启动/);
});

test('failed or unexpected engine exit is visible and supports a retry', async () => {
  let attempts = 0;
  const {promise, resolve} = Promise.withResolvers();
  const host = createHostController({open: async () => {
    if (++attempts === 1) throw new Error('端口冲突');
    return {settings, client: {getDevices: async () => [], getPairings: async () => []},
      engine: {exited: promise, failure: () => 1}};
  }});
  await assert.rejects(host.start(), /端口冲突/);
  assert.equal(host.getState().phase, 'error');
  await host.start();
  assert.equal(host.getState().phase, 'running');
  resolve();
  await promise;
  assert.equal(host.getState().phase, 'error');
  assert.match(host.getState().error, /意外停止/);
});

test('source selection preserves active streams and applies after the host is idle', async () => {
  const outputId = '{7419eb27-6ee2-47e1-8644-d0f8418fe92d}';
  let sessions = [{deviceId: 'one', name: 'Moonlight', source: 'display'}];
  let selected = '';
  let stops = 0;
  const client = {
    getDevices: async () => [], getPairings: async () => [], getSessions: async () => sessions,
    saveSettings: async (_settings, output) => {selected = output;}
  };
  const host = createHostController({open: async () => ({
    client, settings, outputId: selected, engine: {exited: new Promise(() => {}),
      stop: async () => {stops++;}}
  })});
  await host.start();
  assert.equal(host.getState().sessions.length, 1);
  await assert.rejects(host.saveSettings(settings, outputId), /结束当前串流/);
  assert.equal(stops, 0);
  sessions = [];
  assert.equal((await host.saveSettings(settings, outputId)).outputId, outputId);
  assert.equal(stops, 1);
});

test('refreshes permissions and triggers permission requests via host controller', async () => {
  let granted = false;
  const requested = [];
  const client = {
    getDevices: async () => [],
    getPairings: async () => [],
    getPermissions: async () => [{id: 'screen_recording', status: granted ? 'granted' : 'denied', required: true, verifiable: true, requestable: true}],
    requestPermission: async id => { requested.push(id); granted = true; }
  };
  const host = createHostController({open: async () => ({
    client, settings, engine: {exited: new Promise(() => {}), stop: async () => {}}
  })});
  await host.start();
  assert.equal(host.getState().permissions[0].status, 'denied');
  await host.requestPermission('screen_recording');
  assert.deepEqual(requested, ['screen_recording']);
  assert.equal(host.getState().permissions[0].status, 'granted');
});

test('publishes desktop permission changes even when the engine snapshot is unchanged', async () => {
  let desktopGranted = false;
  let engineStatus = 'denied';
  const published = [];
  const host = createHostController({
    open: async () => ({
      client: {
        getDevices: async () => [], getPairings: async () => [],
        getPermissions: async () => [{id: 'screen_recording', status: engineStatus}]
      },
      settings, engine: {exited: new Promise(() => {}), stop: async () => {}}
    }),
    resolvePermissions: permissions => permissions?.map(item => ({...item,
      status: desktopGranted && item.status === 'denied' ? 'restart_required' : item.status
    })) ?? null,
    onChange: () => published.push(host.getState().permissions?.[0].status)
  });
  await host.start();
  assert.equal(host.getState().permissions[0].status, 'denied');
  published.length = 0;

  desktopGranted = true;
  await host.refresh();
  await host.refresh();
  assert.deepEqual(published, ['restart_required']);

  desktopGranted = false;
  await host.refresh();
  engineStatus = 'granted';
  await host.refresh();
  assert.deepEqual(published, ['restart_required', 'denied', 'granted']);
});

test('refreshes desktop permissions when the engine is stopped', async () => {
  let desktopStatus = 'denied';
  const published = [];
  const host = createHostController({
    open: () => assert.fail('Permission refresh must not start the engine'),
    resolvePermissions: permissions => permissions ?? [{id: 'screen_recording', status: desktopStatus}],
    onChange: () => published.push(host.getState().permissions[0].status)
  });
  await host.refresh();
  desktopStatus = 'granted';
  await host.refresh();
  assert.deepEqual(published, ['denied', 'granted']);
  assert.equal(host.getState().phase, 'stopped');
});

test('preserves structured portConflict on startup failure and clears it on retry or stop', async () => {
  let attempt = 0;
  const host = createHostController({
    async open() {
      attempt += 1;
      if (attempt === 1) {
        const err = new Error('端口 47989/TCP 已被占用或无法使用（EADDRINUSE）。');
        err.code = 'PORT_CONFLICT';
        err.conflictPort = 47989;
        err.conflictProtocol = 'TCP';
        err.conflictBasePort = 47989;
        err.systemCode = 'EADDRINUSE';
        throw err;
      }
      return {
        engine: { exited: new Promise(() => {}), failure: () => 0, stop: async () => {} },
        client: { getDevices: async () => [], getPairings: async () => [], getSessions: async () => [] },
        settings: {},
        outputId: ''
      };
    }
  });

  await assert.rejects(() => host.start(), /47989\/TCP/);
  assert.equal(host.getState().phase, 'error');
  assert.deepEqual(host.getState().portConflict, {
    port: 47989,
    protocol: 'TCP',
    basePort: 47989,
    systemCode: 'EADDRINUSE'
  });

  await host.start();
  assert.equal(host.getState().phase, 'running');
  assert.equal(host.getState().portConflict, null);
  await host.stop();
  assert.equal(host.getState().portConflict, null);
});

test('refreshPairings polls only getPairings when idle, fetches getSessions when pairings arrive, deduplicates in-flight calls, and skips when stopped', async () => {
  let getPairingsCalls = 0;
  let getDevicesCalls = 0;
  let getSessionsCalls = 0;
  let resolveSlow;
  let pending = [];
  let liveSessions = [];
  const host = createHostController({
    open: async () => ({
      engine: { exited: new Promise(() => {}), failure: () => 0, stop: async () => {} },
      client: {
        getDevices: async () => { getDevicesCalls += 1; return []; },
        getPairings: () => {
          getPairingsCalls += 1;
          if (getPairingsCalls === 3) {
            return new Promise(resolve => { resolveSlow = () => resolve(pending); });
          }
          return Promise.resolve(pending);
        },
        getSessions: async () => { getSessionsCalls += 1; return liveSessions; }
      },
      settings,
      outputId: ''
    })
  });

  // Stopped: should not poll
  await host.refreshPairings();
  assert.equal(getPairingsCalls, 0);

  await host.start();
  assert.equal(getDevicesCalls, 1);
  assert.equal(getPairingsCalls, 1);
  assert.equal(getSessionsCalls, 1);

  // Idle background poll: only getPairings, NO getSessions
  await host.refreshPairings();
  assert.equal(getPairingsCalls, 2);
  assert.equal(getSessionsCalls, 1);

  // Non-empty pairings: deduplicates in-flight calls AND refreshes live sessions for active-stream guard
  pending = [{ id: '0123456789abcdef0123456789abcdef', name: 'iPad', address: '192.168.1.20', expiresInMs: 280000, viaOverlay: false, overlayProvider: '' }];
  liveSessions = [{ deviceId: 'tv-1', name: 'Living Room TV', source: 'primary' }];
  const first = host.refreshPairings();
  const second = host.refreshPairings();
  assert.equal(getPairingsCalls, 3);
  assert.equal(getDevicesCalls, 1);
  resolveSlow();
  await Promise.all([first, second]);
  assert.equal(getSessionsCalls, 2);
  assert.equal(host.getState().pairings.length, 1);
  assert.equal(host.getState().pairings[0].name, 'iPad');
  assert.equal(host.getState().sessions.length, 1);
});
