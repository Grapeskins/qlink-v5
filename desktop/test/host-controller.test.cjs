const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const path = require('node:path');
const test = require('node:test');
const {setTimeout: delay} = require('node:timers/promises');
const {createHostController} = require('../lib/host-controller.cjs');

const settings = {encoder: 'auto', maxBitrateMbps: 0, hevc: 'auto', av1: 'auto', audio: true};

async function waitForCondition(predicate, {timeoutMs = 2000, intervalMs = 5} = {}) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (predicate()) return;
    await delay(intervalMs);
  }
  assert.fail('Timed out waiting for condition');
}

function createInactiveSessionError() {
  const err = new Error('SideLantern service rejected the desktop (5).');
  err.code = 'SIDE_LANTERN_SERVICE_REJECTED';
  err.serviceErrorCode = 5;
  return err;
}

function createPortConflictError() {
  const err = new Error('端口 47989/TCP 已被占用或无法使用（EADDRINUSE）。');
  err.code = 'PORT_CONFLICT';
  err.conflictPort = 47989;
  err.conflictProtocol = 'TCP';
  err.conflictBasePort = 47989;
  err.systemCode = 'EADDRINUSE';
  return err;
}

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
  await host.stop();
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

test('unexpected EXIT 0 auto-recovers with bounded backoff, re-syncs remote access, and resets retry budget after stability window', async () => {
  const logs = [];
  const recoveredEvents = [];
  const remoteSyncs = [];
  const exits = [];
  let openCalls = 0;

  const host = createHostController({
    recoveryDelaysMs: [15, 30, 60],
    stabilityWindowMs: 40,
    onLog: message => logs.push(message),
    onRecovered: async event => {
      recoveredEvents.push(event);
      await host.setRemoteAccess({enabled: true, ips: ['100.64.0.1']});
    },
    open: async () => {
      openCalls += 1;
      if (openCalls === 2) {
        throw new Error('transient startup timeout');
      }
      const exited = Promise.withResolvers();
      exits.push(exited);
      return {
        settings,
        outputId: '',
        client: {
          getDevices: async () => [],
          getPairings: async () => [],
          getSessions: async () => [],
          setRemoteAccess: async payload => {
            remoteSyncs.push({openCalls, payload});
          }
        },
        engine: {
          exited: exited.promise,
          failure: () => 0,
          stop: async () => {}
        }
      };
    }
  });

  await host.start();
  assert.equal(host.getState().phase, 'running');
  assert.equal(host.isDesiredRunning(), true);

  // Simulate SideLanternService ConsoleDisconnect -> graceful stop -> EXIT 0.
  exits[0].resolve();
  await exits[0].promise;
  assert.equal(host.getState().phase, 'error');
  assert.equal(host.getState().recovery?.status, 'scheduled');
  assert.equal(host.getState().recovery?.attempt, 1);

  // Attempt 1 fails transiently (openCalls === 2), attempt 2 succeeds (openCalls === 3).
  await waitForCondition(() => host.getState().phase === 'running' && recoveredEvents.length === 1);
  assert.equal(openCalls, 3);
  assert.equal(host.getState().recovery, null);
  assert.equal(recoveredEvents[0].attempt, 2);
  assert.equal(remoteSyncs.length, 1);
  assert.equal(remoteSyncs[0].openCalls, 3);
  assert.deepEqual(remoteSyncs[0].payload, {enabled: true, ips: ['100.64.0.1']});

  // Wait past stabilityWindowMs so recoveryAttempts resets back to 0.
  await waitForCondition(() => logs.some(line => line.includes('reset recovery attempt counter')));

  // A later unexpected exit should start fresh at attempt 1.
  exits[1].resolve();
  await exits[1].promise;
  assert.equal(host.getState().recovery?.status, 'scheduled');
  assert.equal(host.getState().recovery?.attempt, 1);

  await waitForCondition(() => host.getState().phase === 'running' && recoveredEvents.length === 2);
  assert.equal(recoveredEvents[1].attempt, 1);
  assert.equal(remoteSyncs.length, 2);
  await host.stop();
});

test('crash-looping engine stops at maxRecoveryAttempts and allows resume/unlock recovery later', async () => {
  const logs = [];
  const recoveredEvents = [];
  let openCalls = 0;
  let shouldCrash = true;
  let activeExit = null;

  const host = createHostController({
    recoveryDelaysMs: [10, 15, 20],
    maxRecoveryAttempts: 3,
    stabilityWindowMs: 200,
    onLog: message => logs.push(message),
    onRecovered: event => { recoveredEvents.push(event); },
    open: async () => {
      openCalls += 1;
      if (openCalls > 1 && shouldCrash) {
        throw new Error(`engine crash #${openCalls}`);
      }
      activeExit = Promise.withResolvers();
      return {
        settings,
        outputId: '',
        client: {getDevices: async () => [], getPairings: async () => [], getSessions: async () => []},
        engine: {exited: activeExit.promise, failure: () => 1067, stop: async () => {}}
      };
    }
  });

  await host.start();
  activeExit.resolve();
  await activeExit.promise;

  // Should perform 3 automatic attempts (openCalls 2, 3, 4) then stop in exhausted state.
  await waitForCondition(() => host.getState().recovery?.status === 'exhausted');
  assert.equal(openCalls, 4);
  assert.equal(host.getState().phase, 'error');
  assert.equal(host.isDesiredRunning(), true);
  assert.ok(logs.some(line => line.includes('max automatic recovery attempts (3) reached')));

  // Wait longer than max backoff to prove it does NOT spin after exhaustion.
  await delay(60);
  assert.equal(openCalls, 4);

  // OS power-resume revives the host immediately.
  shouldCrash = false;
  const revived = await host.recover({reason: 'power-resume'});
  assert.equal(revived, true);
  assert.equal(host.getState().phase, 'running');
  assert.equal(host.getState().recovery, null);
  assert.equal(recoveredEvents.length, 1);
  assert.equal(recoveredEvents[0].reason, 'power-resume');
  await host.stop();
});

test('engine that starts and crashes before stabilityWindowMs exhausts bounded retries without resetting counter', async () => {
  let openCalls = 0;
  const exits = [];

  const host = createHostController({
    recoveryDelaysMs: [10, 15],
    maxRecoveryAttempts: 2,
    stabilityWindowMs: 500,
    open: async () => {
      openCalls += 1;
      const exited = Promise.withResolvers();
      exits.push(exited);
      if (openCalls > 1) {
        // Crash shortly after startup, well before stabilityWindowMs.
        setTimeout(() => exited.resolve(), 5).unref?.();
      }
      return {
        settings,
        outputId: '',
        client: {getDevices: async () => [], getPairings: async () => [], getSessions: async () => []},
        engine: {exited: exited.promise, failure: () => 1, stop: async () => {}}
      };
    }
  });

  await host.start();
  assert.equal(openCalls, 1);
  exits[0].resolve();
  await exits[0].promise;

  // Should run 2 recovery starts (openCalls 2 and 3), then stop in exhausted state.
  await waitForCondition(() => host.getState().recovery?.status === 'exhausted');
  assert.equal(openCalls, 3);
  await delay(50);
  assert.equal(openCalls, 3);
  await host.stop();
});

test('explicit stop and shutdown cancel pending recovery and do not auto-restart', async () => {
  let openCalls = 0;
  let quitting = false;
  const exits = [];

  const host = createHostController({
    recoveryDelaysMs: [35, 35],
    canRecover: () => !quitting,
    open: async () => {
      openCalls += 1;
      const exited = Promise.withResolvers();
      exits.push(exited);
      return {
        settings,
        outputId: '',
        client: {getDevices: async () => [], getPairings: async () => [], getSessions: async () => []},
        engine: {exited: exited.promise, failure: () => 0, stop: async () => {}}
      };
    }
  });

  // Case 1: explicit stop() during scheduled recovery cancels timer and clears desiredRunning.
  await host.start();
  exits[0].resolve();
  await exits[0].promise;
  assert.equal(host.getState().recovery?.status, 'scheduled');

  await host.stop();
  assert.equal(host.getState().phase, 'stopped');
  assert.equal(host.getState().recovery, null);
  assert.equal(host.isDesiredRunning(), false);

  await delay(70);
  assert.equal(openCalls, 1);
  assert.equal(await host.recover({reason: 'power-resume'}), false);
  assert.equal(openCalls, 1);

  // Case 2: app shutdown (canRecover -> false + cancelRecovery) prevents auto-restart.
  await host.start();
  assert.equal(openCalls, 2);
  exits[1].resolve();
  await exits[1].promise;
  assert.equal(host.getState().recovery?.status, 'scheduled');

  quitting = true;
  host.cancelRecovery('app_quit');
  assert.equal(host.getState().recovery, null);
  await delay(70);
  assert.equal(openCalls, 2);
  assert.equal(await host.recover({reason: 'unlock-screen'}), false);
  assert.equal(openCalls, 2);
});

test('PORT_CONFLICT on initial start or during recovery never spins or recovers on resume', async () => {
  let openCalls = 0;
  let mode = 'port_conflict';
  let activeExit = null;
  const logs = [];

  const host = createHostController({
    recoveryDelaysMs: [15, 15],
    onLog: message => logs.push(message),
    open: async () => {
      openCalls += 1;
      if (mode === 'port_conflict') {
        throw createPortConflictError();
      }
      activeExit = Promise.withResolvers();
      return {
        settings,
        outputId: '',
        client: {getDevices: async () => [], getPairings: async () => [], getSessions: async () => []},
        engine: {exited: activeExit.promise, failure: () => 0, stop: async () => {}}
      };
    }
  });

  // Initial startup PORT_CONFLICT: no auto-recovery.
  await assert.rejects(() => host.start(), /47989\/TCP/);
  assert.equal(host.getState().phase, 'error');
  assert.equal(host.getState().portConflict?.port, 47989);
  assert.equal(host.isDesiredRunning(), false);
  await delay(50);
  assert.equal(openCalls, 1);
  assert.equal(await host.recover({reason: 'power-resume'}), false);

  // Running host exits unexpectedly, then recovery hits PORT_CONFLICT: abort immediately.
  mode = 'ok';
  await host.start();
  assert.equal(openCalls, 2);
  assert.equal(host.isDesiredRunning(), true);

  mode = 'port_conflict';
  activeExit.resolve();
  await activeExit.promise;

  await waitForCondition(() => openCalls === 3 && host.getState().portConflict?.port === 47989);
  assert.equal(host.getState().phase, 'error');
  assert.equal(host.getState().recovery, null);
  assert.equal(host.isDesiredRunning(), false);
  assert.ok(logs.some(line => line.includes('non-recoverable error (PORT_CONFLICT)')));

  await delay(50);
  assert.equal(openCalls, 3);
  assert.equal(await host.recover({reason: 'unlock-screen'}), false);
  assert.equal(openCalls, 3);
});

test('inactive session ERROR 5 parks in waiting_for_session without log spam and recovers on unlock-screen or calm poll', async () => {
  const logs = [];
  const recovered = [];
  let openCalls = 0;
  let sessionActive = true;
  const exits = [];

  const host = createHostController({
    recoveryDelaysMs: [10, 15],
    maxRecoveryAttempts: 2,
    sessionPollMs: 30,
    onLog: message => logs.push(message),
    onRecovered: event => { recovered.push(event); },
    open: async () => {
      openCalls += 1;
      if (!sessionActive) {
        throw createInactiveSessionError();
      }
      const exited = Promise.withResolvers();
      exits.push(exited);
      return {
        settings,
        outputId: '',
        client: {getDevices: async () => [], getPairings: async () => [], getSessions: async () => []},
        engine: {exited: exited.promise, failure: () => 0, stop: async () => {}}
      };
    }
  });

  await host.start();
  sessionActive = false;

  // Engine exits on ConsoleDisconnect; attempt 1 hits ERROR 5 while session is inactive.
  exits[0].resolve();
  await exits[0].promise;

  await waitForCondition(() => host.getState().recovery?.status === 'waiting_for_session');
  // Let multiple calm polls run while session is still inactive -> must NOT exhaust budget or spam logs.
  await waitForCondition(() => openCalls >= 4);
  assert.equal(host.getState().recovery?.status, 'waiting_for_session');
  assert.equal(host.getState().recovery?.attempts, 0);
  const parkLogs = logs.filter(line => line.includes('parking in waiting_for_session'));
  assert.equal(parkLogs.length, 1);

  // User unlocks screen -> immediate recovery succeeds.
  sessionActive = true;
  const ok = await host.recover({reason: 'unlock-screen'});
  assert.equal(ok, true);
  assert.equal(host.getState().phase, 'running');
  assert.equal(host.getState().recovery, null);
  assert.equal(recovered.length, 1);
  assert.equal(recovered[0].reason, 'unlock-screen');

  // Second disconnect: recover automatically via calm session poll without needing an OS event.
  sessionActive = false;
  exits[1].resolve();
  await exits[1].promise;
  await waitForCondition(() => host.getState().recovery?.status === 'waiting_for_session');

  sessionActive = true;
  await waitForCondition(() => host.getState().phase === 'running' && recovered.length === 2);
  assert.equal(recovered[1].reason, 'session_poll');
  await host.stop();
});

test('unlock-screen arriving mid-flight during a stale ERROR 5 probe retries immediately after the probe finishes', async () => {
  let openCalls = 0;
  let staleProbeGate = null;
  let activeExit = null;
  const recovered = [];

  const host = createHostController({
    recoveryDelaysMs: [10],
    sessionPollMs: 5000,
    onRecovered: event => { recovered.push(event); },
    open: async () => {
      openCalls += 1;
      if (openCalls === 2) {
        staleProbeGate = Promise.withResolvers();
        await staleProbeGate.promise;
        throw createInactiveSessionError();
      }
      activeExit = Promise.withResolvers();
      return {
        settings,
        outputId: '',
        client: {getDevices: async () => [], getPairings: async () => [], getSessions: async () => []},
        engine: {exited: activeExit.promise, failure: () => 0, stop: async () => {}}
      };
    }
  });

  await host.start();
  activeExit.resolve();
  await activeExit.promise;

  // Wait until attempt 1 is in flight inside open().
  await waitForCondition(() => staleProbeGate !== null);

  // unlock-screen fires while the stale ERROR 5 probe is still in flight.
  const unlockRecovery = host.recover({reason: 'unlock-screen'});
  staleProbeGate.resolve();

  const ok = await unlockRecovery;
  assert.equal(ok, true);
  assert.equal(openCalls, 3);
  assert.equal(host.getState().phase, 'running');
  assert.equal(recovered.length, 1);
  assert.equal(recovered[0].reason, 'unlock-screen');

  // Calling recover while already running is a no-op.
  assert.equal(await host.recover({reason: 'power-resume'}), false);
  assert.equal(openCalls, 3);
  await host.stop();
});

test('desktop main.cjs wires host recovery hooks, powerMonitor resume/unlock-screen, and quit cancellation', async () => {
  const mainSource = await fs.readFile(path.join(__dirname, '..', 'main.cjs'), 'utf8');

  assert.match(mainSource, /onRecovered:\s*async\s*\(\{reason,\s*attempt\}\)\s*=>\s*\{[\s\S]*?syncRemoteAccessToEngine\(\)/);
  assert.match(mainSource, /canRecover:\s*\(\)\s*=>\s*!quitAllowed\s*&&\s*!quitGuard\.isQuitting\(\)/);
  assert.match(mainSource, /powerMonitor\.on\('resume',\s*onPowerResume\)/);
  assert.match(mainSource, /powerMonitor\.on\('unlock-screen',\s*onPowerUnlockScreen\)/);
  assert.match(mainSource, /powerMonitor\.removeListener\('unlock-screen',\s*onPowerUnlockScreen\)/);
  assert.match(mainSource, /host\.recover\(\{reason:\s*'power-resume'\}\)/);
  assert.match(mainSource, /host\.recover\(\{reason:\s*'unlock-screen'\}\)/);
  assert.match(mainSource, /host\.cancelRecovery\('app_quit'\)/);
  assert.match(mainSource, /host\.getState\(\)\.phase !== 'stopped' \|\| host\.isDesiredRunning\(\)/);
});
