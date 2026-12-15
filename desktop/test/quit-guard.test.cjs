const assert = require('node:assert/strict');
const { test } = require('node:test');
const {
  buildQuitDialogOptions,
  createQuitGuard,
  executeQuitTeardown,
  getActiveHostSessionCount,
  getVisibleParentWindow,
  runTeardownSteps
} = require('../lib/quit-guard.cjs');

test('quit guard proceeds without confirmation when host is stopped or has no active sessions', async () => {
  const dialogs = [];
  const quits = [];
  let refreshCalls = 0;

  const stoppedGuard = createQuitGuard({
    host: {
      getState: () => ({ phase: 'stopped', sessions: [{ id: 'stale' }] }),
      refresh: async () => {
        refreshCalls += 1;
        return { phase: 'stopped', sessions: [{ id: 'stale' }] };
      }
    },
    showMessageBox: async (...args) => {
      dialogs.push(args);
      return { response: 0 };
    },
    performQuit: async (info) => { quits.push(info); }
  });

  const stoppedRes = await stoppedGuard.requestQuit({ source: 'tray' });
  assert.equal(stoppedRes.canceled, false);
  assert.equal(refreshCalls, 0);
  assert.equal(dialogs.length, 0);
  assert.deepEqual(quits, [{ source: 'tray', force: false }]);

  const idleGuard = createQuitGuard({
    host: {
      getState: () => ({ phase: 'running', sessions: [{ id: 'old-ended' }] }),
      refresh: async () => {
        refreshCalls += 1;
        return { phase: 'running', sessions: [] };
      }
    },
    showMessageBox: async (...args) => {
      dialogs.push(args);
      return { response: 0 };
    },
    performQuit: async (info) => { quits.push(info); }
  });

  const idleRes = await idleGuard.requestQuit({ source: 'menu' });
  assert.equal(idleRes.canceled, false);
  assert.equal(refreshCalls, 1);
  assert.equal(dialogs.length, 0);
  assert.deepEqual(quits.at(-1), { source: 'menu', force: false });
});

test('quit guard prompts on active sessions, logs cancellation, keeps services running, and allows subsequent quit', async () => {
  const dialogs = [];
  const logs = [];
  const quits = [];
  let responseToReturn = 0;

  const visibleWindow = {
    isDestroyed: () => false,
    isVisible: () => true
  };

  const guard = createQuitGuard({
    host: {
      getState: () => ({ phase: 'running', sessions: [{ id: 's1' }] }),
      refresh: async () => ({ phase: 'running', sessions: [{ id: 's1' }] })
    },
    showMessageBox: async (...args) => {
      dialogs.push(args);
      return { response: responseToReturn };
    },
    getWindow: () => visibleWindow,
    getLanguage: () => 'zh-CN',
    log: (msg) => logs.push(msg),
    performQuit: async (info) => { quits.push(info); }
  });

  // First attempt: user cancels (Keep Running / defaultId === 0)
  const cancelRes = await guard.requestQuit({ source: 'menu' });
  assert.deepEqual(cancelRes, { canceled: true, sessionCount: 1, source: 'menu' });
  assert.equal(quits.length, 0);
  assert.equal(guard.isPrompting(), false);
  assert.equal(guard.isQuitting(), false);
  assert.deepEqual(logs, ['quit canceled (active host sessions=1, source=menu)']);

  assert.equal(dialogs.length, 1);
  assert.equal(dialogs[0].length, 2);
  assert.equal(dialogs[0][0], visibleWindow);
  const opts = dialogs[0][1];
  assert.equal(opts.type, 'warning');
  assert.equal(opts.defaultId, 0);
  assert.equal(opts.cancelId, 0);
  assert.deepEqual(opts.buttons, ['保持运行', '仍然退出']);
  assert.match(opts.message, /1/);
  assert.match(opts.detail, /断开/);

  // Second attempt: user confirms (Quit Anyway / response === 1)
  responseToReturn = 1;
  const confirmRes = await guard.requestQuit({ source: 'tray' });
  assert.equal(confirmRes.canceled, false);
  assert.equal(dialogs.length, 2);
  assert.deepEqual(quits, [{ source: 'tray', force: false }]);
});

test('quit guard deduplicates concurrent quit attempts while confirmation dialog is open', async () => {
  let dialogCalls = 0;
  let resolveDialog;
  const quits = [];
  const logs = [];

  const guard = createQuitGuard({
    host: {
      getState: () => ({ phase: 'running', sessions: [{ id: 's1' }, { id: 's2' }] }),
      refresh: async () => ({ phase: 'running', sessions: [{ id: 's1' }, { id: 's2' }] })
    },
    showMessageBox: () => {
      dialogCalls += 1;
      return new Promise((resolve) => { resolveDialog = resolve; });
    },
    getLanguage: () => 'en',
    log: (msg) => logs.push(msg),
    performQuit: async (info) => { quits.push(info); }
  });

  const first = guard.requestQuit({ source: 'menu' });
  const second = guard.requestQuit({ source: 'before-quit' });
  const third = guard.requestQuit({ source: 'tray' });

  assert.equal(first, second);
  assert.equal(second, third);
  assert.equal(guard.isPrompting(), true);

  await new Promise((r) => setImmediate(r));
  assert.equal(dialogCalls, 1);

  resolveDialog({ response: 0 });
  const [r1, r2, r3] = await Promise.all([first, second, third]);
  assert.equal(r1.canceled, true);
  assert.equal(r2.canceled, true);
  assert.equal(r3.canceled, true);
  assert.equal(quits.length, 0);
  assert.deepEqual(logs, ['quit canceled (active host sessions=2, source=menu)']);
});

test('quit guard force=true bypasses confirmation even with active sessions or an open dialog', async () => {
  const dialogs = [];
  const quits = [];
  let resolveDialog;

  const guard = createQuitGuard({
    host: {
      getState: () => ({ phase: 'running', sessions: [{ id: 's1' }] }),
      refresh: async () => ({ phase: 'running', sessions: [{ id: 's1' }] })
    },
    showMessageBox: () => {
      dialogs.push('shown');
      return new Promise((resolve) => { resolveDialog = resolve; });
    },
    performQuit: async (info) => { quits.push(info); }
  });

  // Start interactive quit that opens dialog
  const interactive = guard.requestQuit({ source: 'menu' });
  await new Promise((r) => setImmediate(r));
  assert.equal(dialogs.length, 1);

  // Forced shutdown arrives while dialog is still open -> must proceed immediately without waiting
  const forced = await guard.requestQuit({ source: 'shutdown', force: true });
  assert.equal(forced.canceled, false);
  assert.deepEqual(quits, [{ source: 'shutdown', force: true }]);

  // Resolving the old dialog afterward (Confirm) must NOT trigger a second teardown or cancel log
  resolveDialog({ response: 1 });
  await interactive;
  assert.equal(quits.length, 1);

  // Separate guard: forced quit while dialog is open followed by Cancel on stale dialog is also a no-op
  const cancelLogs = [];
  const cancelQuits = [];
  let resolveCancelDialog;
  const cancelGuard = createQuitGuard({
    host: {
      getState: () => ({ phase: 'running', sessions: [{ id: 's1' }] }),
      refresh: async () => ({ phase: 'running', sessions: [{ id: 's1' }] })
    },
    showMessageBox: () => new Promise((resolve) => { resolveCancelDialog = resolve; }),
    log: (msg) => cancelLogs.push(msg),
    performQuit: async (info) => { cancelQuits.push(info); }
  });

  const interactiveCancel = cancelGuard.requestQuit({ source: 'tray' });
  await new Promise((r) => setImmediate(r));
  assert.equal(cancelGuard.isPrompting(), true);

  const forcedSessionEnd = await cancelGuard.requestQuit({ source: 'session-end', force: true });
  assert.equal(forcedSessionEnd.canceled, false);
  assert.equal(cancelGuard.isPrompting(), false);
  assert.deepEqual(cancelQuits, [{ source: 'session-end', force: true }]);

  resolveCancelDialog({ response: 0 });
  await interactiveCancel;
  assert.equal(cancelQuits.length, 1);
  assert.equal(cancelLogs.length, 0);

  // Separate guard: even if forced performQuit rejects, resolving the stale dialog afterward is a no-op
  let throwingQuits = 0;
  let resolveStaleDialog;
  const staleLogs = [];
  const throwingForceGuard = createQuitGuard({
    host: {
      getState: () => ({ phase: 'running', sessions: [{ id: 's1' }] }),
      refresh: async () => ({ phase: 'running', sessions: [{ id: 's1' }] })
    },
    showMessageBox: () => new Promise((resolve) => { resolveStaleDialog = resolve; }),
    log: (msg) => staleLogs.push(msg),
    performQuit: async () => {
      throwingQuits += 1;
      throw new Error('unexpected forced error');
    }
  });

  const staleInteractive = throwingForceGuard.requestQuit({ source: 'menu' });
  await new Promise((r) => setImmediate(r));
  await assert.rejects(() => throwingForceGuard.requestQuit({ source: 'SIGTERM', force: true }), /unexpected forced error/);
  assert.equal(throwingQuits, 1);

  resolveStaleDialog({ response: 1 });
  const staleRes = await staleInteractive;
  assert.equal(staleRes.superseded, true);
  assert.equal(throwingQuits, 1);
  assert.equal(staleLogs.length, 0);

  // Separate guard: direct SIGTERM / smoke force quit never calls refresh or showMessageBox
  let refreshed = false;
  const directForceQuits = [];
  const signalGuard = createQuitGuard({
    host: {
      getState: () => ({ phase: 'running', sessions: [{ id: 's1' }] }),
      refresh: async () => { refreshed = true; return { phase: 'running', sessions: [{ id: 's1' }] }; }
    },
    showMessageBox: async () => { throw new Error('dialog should not be shown on force quit'); },
    performQuit: async (info) => { directForceQuits.push(info); }
  });

  await signalGuard.requestQuit({ source: 'SIGTERM', force: true });
  assert.equal(refreshed, false);
  assert.deepEqual(directForceQuits, [{ source: 'SIGTERM', force: true }]);
});

test('quit guard falls back to cached sessions on refresh timeout or error without hanging', async () => {
  // Timeout fallback
  const slowCount = await getActiveHostSessionCount({
    host: {
      getState: () => ({ phase: 'running', sessions: [{ id: 'cached-1' }] }),
      refresh: () => new Promise(() => {}) // never resolves
    },
    refreshTimeoutMs: 30
  });
  assert.equal(slowCount, 1);

  // Rejection fallback
  const errorCount = await getActiveHostSessionCount({
    host: {
      getState: () => ({ phase: 'running', sessions: [{ id: 'cached-1' }, { id: 'cached-2' }] }),
      refresh: async () => { throw new Error('API unreachable'); }
    },
    refreshTimeoutMs: 50
  });
  assert.equal(errorCount, 2);

  // HostController-style soft error fallback (refresh catches error and sets sessions: null)
  let hostState = { phase: 'running', sessions: [{ id: 'cached-1' }] };
  const softErrorCount = await getActiveHostSessionCount({
    host: {
      getState: () => hostState,
      refresh: async () => {
        hostState = { phase: 'running', sessions: null, error: 'timeout' };
        return hostState;
      }
    },
    refreshTimeoutMs: 50
  });
  assert.equal(softErrorCount, 1);
});

test('quit guard omits parent window when window is null, destroyed, hidden, or minimized', async () => {
  assert.equal(getVisibleParentWindow(null), null);
  assert.equal(getVisibleParentWindow({ isDestroyed: () => true, isVisible: () => true }), null);
  assert.equal(getVisibleParentWindow({ isDestroyed: () => false, isVisible: () => false }), null);
  assert.equal(
    getVisibleParentWindow({ isDestroyed: () => false, isVisible: () => true, isMinimized: () => true }),
    null
  );

  const visible = { isDestroyed: () => false, isVisible: () => true, isMinimized: () => false };
  assert.equal(getVisibleParentWindow(visible), visible);

  const calls = [];
  let currentWin = { isDestroyed: () => false, isVisible: () => false };

  const guard = createQuitGuard({
    host: {
      getState: () => ({ phase: 'running', sessions: [{ id: 's1' }] }),
      refresh: async () => ({ phase: 'running', sessions: [{ id: 's1' }] })
    },
    showMessageBox: async (...args) => {
      calls.push(args);
      return { response: 0 };
    },
    getWindow: () => currentWin,
    performQuit: async () => {}
  });

  await guard.requestQuit({ source: 'tray' });
  assert.equal(calls.length, 1);
  assert.equal(calls[0].length, 1, 'hidden window must not be passed as parent');

  currentWin = { isDestroyed: () => false, isVisible: () => true, isMinimized: () => true };
  await guard.requestQuit({ source: 'tray' });
  assert.equal(calls.length, 2);
  assert.equal(calls[1].length, 1, 'minimized window must not be passed as parent');

  currentWin = { isDestroyed: () => true, isVisible: () => true };
  await guard.requestQuit({ source: 'tray' });
  assert.equal(calls.length, 3);
  assert.equal(calls[2].length, 1, 'destroyed window must not be passed as parent');

  currentWin = null;
  await guard.requestQuit({ source: 'tray' });
  assert.equal(calls.length, 4);
  assert.equal(calls[3].length, 1, 'null window must not be passed as parent');
});

test('buildQuitDialogOptions formats singular and plural English and Chinese dialog copy', () => {
  const enOne = buildQuitDialogOptions({ language: 'en', sessionCount: 1 });
  assert.equal(enOne.type, 'warning');
  assert.equal(enOne.defaultId, 0);
  assert.equal(enOne.cancelId, 0);
  assert.deepEqual(enOne.buttons, ['Keep Running', 'Quit Anyway']);
  assert.match(enOne.message, /1 remote viewer/);
  assert.match(enOne.detail, /disconnect/i);
  assert.match(enOne.detail, /discovery/i);

  const enMany = buildQuitDialogOptions({ language: 'en', sessionCount: 3 });
  assert.match(enMany.message, /3 remote viewers/);

  const zhMany = buildQuitDialogOptions({ language: 'zh-CN', sessionCount: 2 });
  assert.deepEqual(zhMany.buttons, ['保持运行', '仍然退出']);
  assert.match(zhMany.message, /2 台远程设备/);
  assert.match(zhMany.detail, /主机发现/);
});

test('quit guard allows retry when performQuit throws', async () => {
  let attempts = 0;
  const guard = createQuitGuard({
    host: { getState: () => ({ phase: 'stopped', sessions: [] }) },
    showMessageBox: async () => ({ response: 1 }),
    performQuit: async () => {
      attempts += 1;
      if (attempts === 1) throw new Error('teardown failed');
    }
  });

  await assert.rejects(() => guard.requestQuit({ source: 'tray' }), /teardown failed/);
  assert.equal(guard.isQuitting(), false);

  const retryRes = await guard.requestQuit({ source: 'tray' });
  assert.equal(retryRes.canceled, false);
  assert.equal(attempts, 2);
});

test('forced quit with a throwing or hanging teardown step runs all remaining steps and exits cleanly without reopening UI', async () => {
  const executed = [];
  const logs = [];
  let reopened = 0;
  let quitCalls = 0;
  const exitCodes = [];
  let resolveDialog;

  const guard = createQuitGuard({
    host: {
      getState: () => ({ phase: 'running', sessions: [{ id: 's1' }] }),
      refresh: async () => ({ phase: 'running', sessions: [{ id: 's1' }] })
    },
    showMessageBox: () => new Promise((resolve) => { resolveDialog = resolve; }),
    log: (msg) => logs.push(msg),
    performQuit: async ({ source, force }) => executeQuitTeardown({
      source,
      force,
      log: (msg) => logs.push(msg),
      forceStepTimeoutMs: 30,
      steps: [
        { name: 'player', run: async () => { executed.push('player'); throw new Error('player teardown failed'); } },
        { name: 'host', run: () => { executed.push('host'); return new Promise(() => {}); } },
        { name: 'networkRouter', run: async () => { executed.push('networkRouter'); } },
        { name: 'virtualDisplay', run: async () => { executed.push('virtualDisplay'); } }
      ],
      finalizeSteps: [
        { name: 'tray', run: () => { executed.push('tray'); } }
      ],
      onRecoverableError: () => { reopened += 1; },
      quitApp: () => { quitCalls += 1; },
      exitApp: (code) => { exitCodes.push(code); }
    })
  });

  // Open interactive dialog first, then deliver SIGTERM forced quit
  const interactive = guard.requestQuit({ source: 'menu' });
  await new Promise((r) => setImmediate(r));

  const forcedRes = await guard.requestQuit({ source: 'SIGTERM', force: true });
  assert.equal(forcedRes.canceled, false);
  assert.deepEqual(executed, ['player', 'host', 'networkRouter', 'virtualDisplay', 'tray']);
  assert.equal(reopened, 0, 'forced quit must never reopen desktop UI');
  assert.equal(quitCalls, 0, 'forced quit must call app.exit(0) instead of app.quit()');
  assert.deepEqual(exitCodes, [0]);
  assert.ok(logs.some((line) => line.includes('teardown step "player" failed')));
  assert.ok(logs.some((line) => line.includes('teardown step "host" failed') && line.includes('timed out')));

  // Resolving stale modal dialog afterward must not re-run teardown
  resolveDialog({ response: 1 });
  await interactive;
  assert.deepEqual(exitCodes, [0]);
});

test('executeQuitTeardown runs all steps on non-force failure, reopens UI, and uses app.quit() for interactive and smoke quits', async () => {
  const ran = [];
  let reopened = 0;
  let quitCalls = 0;
  let exitCalls = 0;

  await assert.rejects(
    () => executeQuitTeardown({
      source: 'tray',
      force: false,
      steps: [
        { name: 'player', run: async () => { ran.push('player'); throw new Error('boom'); } },
        { name: 'host', run: async () => { ran.push('host'); } },
        { name: 'networkRouter', run: async () => { ran.push('networkRouter'); } }
      ],
      finalizeSteps: [
        { name: 'tray', run: () => { ran.push('tray'); } }
      ],
      onRecoverableError: () => { reopened += 1; },
      quitApp: () => { quitCalls += 1; },
      exitApp: () => { exitCalls += 1; }
    }),
    /boom/
  );
  assert.deepEqual(ran, ['player', 'host', 'networkRouter']);
  assert.equal(reopened, 1);
  assert.equal(quitCalls, 0);
  assert.equal(exitCalls, 0);

  // Smoke quit uses app.quit() even with force=true
  await executeQuitTeardown({
    source: 'smoke',
    force: true,
    steps: [{ name: 'host', run: async () => {} }],
    finalizeSteps: [{ name: 'tray', run: () => {} }],
    quitApp: () => { quitCalls += 1; },
    exitApp: () => { exitCalls += 1; }
  });
  assert.equal(quitCalls, 1);
  assert.equal(exitCalls, 0);

  // Direct runTeardownSteps collects errors without throwing
  const stepErrors = await runTeardownSteps([
    { name: 'first', run: () => { throw new Error('err1'); } },
    { name: 'second', run: () => {} }
  ]);
  assert.equal(stepErrors.length, 1);
  assert.equal(stepErrors[0].name, 'first');
});
