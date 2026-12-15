const assert = require('node:assert/strict');
const { test } = require('node:test');
const {
  buildQuitDialogOptions,
  createQuitGuard,
  getActiveHostSessionCount,
  getVisibleParentWindow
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

  // Resolving the old dialog afterward must NOT trigger a second teardown or cancel log
  resolveDialog({ response: 1 });
  await interactive;
  assert.equal(quits.length, 1);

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

test('quit guard omits parent window when window is null, destroyed, or hidden', async () => {
  assert.equal(getVisibleParentWindow(null), null);
  assert.equal(getVisibleParentWindow({ isDestroyed: () => true, isVisible: () => true }), null);
  assert.equal(getVisibleParentWindow({ isDestroyed: () => false, isVisible: () => false }), null);

  const visible = { isDestroyed: () => false, isVisible: () => true };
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

  currentWin = { isDestroyed: () => true, isVisible: () => true };
  await guard.requestQuit({ source: 'tray' });
  assert.equal(calls.length, 2);
  assert.equal(calls[1].length, 1, 'destroyed window must not be passed as parent');

  currentWin = null;
  await guard.requestQuit({ source: 'tray' });
  assert.equal(calls.length, 3);
  assert.equal(calls[2].length, 1, 'null window must not be passed as parent');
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
