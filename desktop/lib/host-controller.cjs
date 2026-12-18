const defaultSettings = {
  encoder: 'auto',
  encodingQualityPreset: 'auto',
  maxBitrateMbps: 0,
  hevc: 'auto',
  av1: 'auto',
  audio: true,
  adaptiveStreaming: true,
  clipboardSync: true
};

function createHostController({open, onChange = () => {}, resolvePermissions = permissions => permissions}) {
  let state = {
    phase: 'stopped', error: null, portConflict: null, devices: [], pairings: [], legacyPairing: false,
    sessions: null, permissions: null, settings: defaultSettings, outputId: ''
  };
  let current = null;
  let queue = Promise.resolve();
  let refreshInFlight = null;
  let pairingsRefreshInFlight = null;
  let enginePermissions = null;

  function update({permissions = enginePermissions, ...changes} = {}) {
    enginePermissions = permissions;
    const next = {...state, ...changes, permissions: resolvePermissions(enginePermissions)};
    if (JSON.stringify(next) === JSON.stringify(state)) return;
    state = next;
    onChange();
  }

  async function refresh() {
    if (state.phase !== 'running' || !current) {
      update();
      return state;
    }
    const session = current;
    if (refreshInFlight?.session === session) return refreshInFlight.promise;
    const promise = (async () => {
      try {
        const [devices, requests, sessions, permissions] = await Promise.all([
          session.client.getDevices(), session.client.getPairings(), session.client.getSessions?.(),
          session.client.getPermissions?.().catch(() => null)
        ]);
        if (current === session && state.phase === 'running') {
          update({
            devices, pairings: requests ?? [], sessions: sessions ?? null,
            permissions: permissions ?? null, legacyPairing: requests === null, error: null
          });
        }
      } catch (error) {
        if (current === session && state.phase === 'running') update({sessions: null, permissions: null, error: error.message});
      } finally {
        if (refreshInFlight?.session === session) refreshInFlight = null;
      }
      return state;
    })();
    refreshInFlight = {session, promise};
    return promise;
  }

  async function refreshPairings() {
    if (state.phase !== 'running' || !current) return state;
    const session = current;
    if (refreshInFlight?.session === session) return refreshInFlight.promise;
    if (pairingsRefreshInFlight?.session === session) return pairingsRefreshInFlight.promise;
    const promise = (async () => {
      try {
        const requests = await session.client.getPairings();
        let nextSessions;
        if (Array.isArray(requests) && requests.length > 0 && typeof session.client.getSessions === 'function') {
          nextSessions = await session.client.getSessions().catch(() => state.sessions);
        }
        if (current === session && state.phase === 'running') {
          update({
            pairings: requests ?? [],
            legacyPairing: requests === null,
            ...(nextSessions !== undefined ? {sessions: nextSessions ?? null} : {})
          });
        }
      } catch {
        // Keep background pairing polling non-intrusive; full refresh surfaces persistent host errors.
      } finally {
        if (pairingsRefreshInFlight?.session === session) pairingsRefreshInFlight = null;
      }
      return state;
    })();
    pairingsRefreshInFlight = {session, promise};
    return promise;
  }

  async function start() {
    if (state.phase === 'running') return state;
    if (current) throw new Error('上一个测试引擎仍在退出。');
    update({phase: 'starting', error: null, portConflict: null});
    try {
      const session = await open();
      current = session;
      session.engine.exited.then(() => {
        if (current !== session || state.phase === 'stopping') return;
        current = null;
        update({phase: 'error', portConflict: null, pairings: [], sessions: null, permissions: null, legacyPairing: false,
          error: `串流引擎意外停止（${session.engine.failure()}）。请查看日志。`});
      });
      update({phase: 'running', portConflict: null, settings: session.settings, outputId: session.outputId ?? ''});
      return await refresh();
    } catch (error) {
      const portConflict = error?.code === 'PORT_CONFLICT'
        ? {
            port: error.conflictPort,
            protocol: error.conflictProtocol,
            basePort: error.conflictBasePort,
            systemCode: error.systemCode || ''
          }
        : null;
      update({phase: 'error', error: error.message, portConflict});
      throw error;
    }
  }

  async function stop() {
    const session = current;
    if (session) {
      update({phase: 'stopping', error: null, portConflict: null, pairings: [], sessions: null, permissions: null, legacyPairing: false});
      try {
        await session.engine.stop();
      } catch (error) {
        update({phase: 'error', error: error.message, portConflict: null});
        throw error;
      }
    }
    current = null;
    update({phase: 'stopped', error: null, portConflict: null, pairings: [], sessions: null, permissions: null, legacyPairing: false});
    return state;
  }

  function schedule(operation) {
    const result = queue.then(operation);
    queue = result.catch(() => {});
    return result;
  }

  function withClient(callback) {
    if (state.phase !== 'running' || !current) throw new Error('请先启动串流主机。');
    return callback(current.client);
  }

  async function changeDevice(operation) {
    await withClient(operation);
    await refreshInFlight?.promise;
    return refresh();
  }

  return {
    getState: () => state, refresh, refreshPairings,
    start: () => schedule(start),
    stop: () => schedule(stop),
    getDisplays: () => current?.client.getDisplays?.(),
    getVirtualDisplay: () => current?.client.getVirtualDisplay?.(),
    setVirtualDisplay: payload => schedule(() => withClient(client => client.setVirtualDisplay(payload))),
    setRemoteAccess: payload => {
      if (state.phase !== 'running' || !current?.client.setRemoteAccess) return Promise.resolve(null);
      return current.client.setRemoteAccess(payload);
    },
    getApplications: () => schedule(() => withClient(client => client.getApplications())),
    saveApplication: input => schedule(() => withClient(client => client.saveApplication(input))),
    deleteApplication: input => schedule(() => withClient(client => client.deleteApplication(input))),
    saveSettings: (settings, outputId) => schedule(async () => {
      if (outputId !== undefined) {
        const sessions = await withClient(client => client.getSessions());
        if (!Array.isArray(sessions) || sessions.length) throw new Error('请先结束当前串流，再切换显示器。');
      }
      await withClient(client => client.saveSettings(settings, outputId));
      await stop();
      return start();
    }),
    approvePairing: payload => schedule(() => changeDevice(client => client.approvePairing(payload))),
    cancelPairing: id => schedule(() => changeDevice(client => client.cancelPairing(id))),
    unpair: id => schedule(() => changeDevice(client => client.unpair(id))),
    requestPermission: id => schedule(async () => {
      await withClient(client => client.requestPermission(id));
      return refresh();
    })
  };
}

module.exports = {createHostController};
