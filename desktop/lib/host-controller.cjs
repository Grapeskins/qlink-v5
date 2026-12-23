const defaultSettings = {
  encoder: 'auto',
  encodingQualityPreset: 'auto',
  maxBitrateMbps: 0,
  hevc: 'auto',
  av1: 'auto',
  audio: true,
  adaptiveStreaming: true,
  clipboardSync: true,
  micForwarding: true
};

const DEFAULT_RECOVERY_DELAYS_MS = [3000, 10000, 30000, 30000, 30000];
const DEFAULT_STABILITY_WINDOW_MS = 30000;
const DEFAULT_SESSION_POLL_MS = 60000;
const INACTIVE_SESSION_ERROR_MESSAGE = '当前 Windows 会话暂未激活，将在会话恢复或解锁后自动重启串流主机。';

function isNonRecoverableHostError(error) {
  if (!error) return false;
  return error.code === 'PORT_CONFLICT' || error.nonRecoverable === true;
}

function isInactiveSessionError(error) {
  if (!error) return false;
  if (error.code === 'SIDE_LANTERN_SERVICE_REJECTED' && error.serviceErrorCode === 5) return true;
  if (error.serviceErrorCode === 5) return true;
  return typeof error.message === 'string' && /(?:QLink|SideLantern) service rejected the desktop \(5\)/.test(error.message);
}

function extractPortConflict(error) {
  if (error?.code !== 'PORT_CONFLICT') return null;
  return {
    port: error.conflictPort,
    protocol: error.conflictProtocol,
    basePort: error.conflictBasePort,
    systemCode: error.systemCode || ''
  };
}

function createHostController({
  open,
  onChange = () => {},
  onRecovered = () => {},
  onLog = () => {},
  canRecover = () => true,
  resolvePermissions = permissions => permissions,
  recoveryDelaysMs = DEFAULT_RECOVERY_DELAYS_MS,
  maxRecoveryAttempts,
  stabilityWindowMs = DEFAULT_STABILITY_WINDOW_MS,
  sessionPollMs = DEFAULT_SESSION_POLL_MS,
  now = () => Date.now()
}) {
  const backoffSchedule = Array.isArray(recoveryDelaysMs) && recoveryDelaysMs.length > 0
    ? recoveryDelaysMs.map(ms => Math.max(0, Number(ms) || 0))
    : DEFAULT_RECOVERY_DELAYS_MS;
  const maxAttempts = Number.isInteger(maxRecoveryAttempts) && maxRecoveryAttempts >= 0
    ? maxRecoveryAttempts
    : backoffSchedule.length;
  const stabilityMs = Math.max(0, Number(stabilityWindowMs) || 0);
  const pollMs = Math.max(0, Number(sessionPollMs) || 0);

  let state = {
    phase: 'stopped', error: null, portConflict: null, recovery: null, devices: [], pairings: [], legacyPairing: false,
    sessions: null, permissions: null, settings: defaultSettings, outputId: ''
  };
  let current = null;
  let queue = Promise.resolve();
  let refreshInFlight = null;
  let pairingsRefreshInFlight = null;
  let enginePermissions = null;

  let desiredRunning = false;
  let recoveryAttempts = 0;
  let recoveryTimer = null;
  let stabilityTimer = null;
  let recoveryEpoch = 0;
  let stopGeneration = 0;
  let recoveryInFlight = null;
  let pendingExternalRecovery = null;
  let waitingSessionLogged = false;

  function update({permissions = enginePermissions, ...changes} = {}) {
    enginePermissions = permissions;
    const next = {...state, ...changes, permissions: resolvePermissions(enginePermissions)};
    if (JSON.stringify(next) === JSON.stringify(state)) return;
    state = next;
    onChange();
  }

  function clearRecoveryTimer() {
    if (recoveryTimer) {
      clearTimeout(recoveryTimer);
      recoveryTimer = null;
    }
  }

  function clearStabilityTimer() {
    if (stabilityTimer) {
      clearTimeout(stabilityTimer);
      stabilityTimer = null;
    }
  }

  function cancelPendingRecovery(reason = '') {
    const hadTimer = Boolean(recoveryTimer);
    clearRecoveryTimer();
    clearStabilityTimer();
    recoveryEpoch += 1;
    waitingSessionLogged = false;
    if (hadTimer && reason) {
      onLog(`[host-recovery] cancelled pending recovery (${reason})`);
    }
  }

  function armStabilityReset(session) {
    clearStabilityTimer();
    if (recoveryAttempts <= 0) return;
    if (stabilityMs <= 0) {
      recoveryAttempts = 0;
      return;
    }
    stabilityTimer = setTimeout(() => {
      stabilityTimer = null;
      if (current === session && state.phase === 'running' && recoveryAttempts > 0) {
        recoveryAttempts = 0;
        onLog(`[host-recovery] engine remained healthy for ${stabilityMs}ms; reset recovery attempt counter`);
      }
    }, stabilityMs);
    stabilityTimer.unref?.();
  }

  function scheduleBackoffRecovery({reason, baseUpdate = {}, logPrefix = ''}) {
    clearRecoveryTimer();
    waitingSessionLogged = false;
    if (!desiredRunning || !canRecover()) {
      update({...baseUpdate, phase: 'error', recovery: null});
      return;
    }
    if (recoveryAttempts >= maxAttempts) {
      update({
        ...baseUpdate,
        phase: 'error',
        recovery: {
          status: 'exhausted',
          attempts: recoveryAttempts,
          maxAttempts,
          nextAttemptAt: null,
          reason
        }
      });
      const prefix = logPrefix ? `${logPrefix}; ` : '';
      onLog(`[host-recovery] ${prefix}max automatic recovery attempts (${maxAttempts}) reached; waiting for resume/unlock or manual start`);
      return;
    }
    const nextAttempt = recoveryAttempts + 1;
    const delayMs = backoffSchedule[Math.min(nextAttempt - 1, backoffSchedule.length - 1)];
    const nextAttemptAt = now() + delayMs;
    const epoch = ++recoveryEpoch;
    update({
      ...baseUpdate,
      phase: 'error',
      recovery: {
        status: 'scheduled',
        attempt: nextAttempt,
        maxAttempts,
        nextAttemptAt,
        reason
      }
    });
    const prefix = logPrefix ? `${logPrefix}; ` : '';
    onLog(`[host-recovery] ${prefix}scheduling recovery attempt ${nextAttempt}/${maxAttempts} in ${delayMs}ms`);
    recoveryTimer = setTimeout(() => {
      recoveryTimer = null;
      if (epoch !== recoveryEpoch || !desiredRunning || !canRecover()) return;
      void executeRecoveryAttempt({reason, fromSessionPoll: false});
    }, delayMs);
    recoveryTimer.unref?.();
  }

  function parkForInactiveSession({error, reason, quiet = false}) {
    clearRecoveryTimer();
    if (!desiredRunning || !canRecover()) {
      update({phase: 'error', error: error.message, portConflict: null, recovery: null});
      return;
    }
    const epoch = ++recoveryEpoch;
    const nextAttemptAt = pollMs > 0 ? now() + pollMs : null;
    update({
      phase: 'error',
      portConflict: null,
      error: INACTIVE_SESSION_ERROR_MESSAGE,
      recovery: {
        status: 'waiting_for_session',
        attempts: recoveryAttempts,
        maxAttempts,
        nextAttemptAt: pollMs > 0 && !quiet
          ? nextAttemptAt
          : (state.recovery?.status === 'waiting_for_session' ? state.recovery.nextAttemptAt : nextAttemptAt),
        reason: 'inactive_session'
      }
    });
    if (!waitingSessionLogged) {
      waitingSessionLogged = true;
      const suffix = pollMs > 0
        ? ` (calm check every ${pollMs}ms, or immediately on resume/unlock-screen)`
        : ' (waiting for resume/unlock-screen)';
      onLog(`[host-recovery] session is inactive (${error.message}); parking in waiting_for_session${suffix}`);
    }
    if (pollMs > 0) {
      recoveryTimer = setTimeout(() => {
        recoveryTimer = null;
        if (epoch !== recoveryEpoch || !desiredRunning || !canRecover()) return;
        void executeRecoveryAttempt({reason: 'session_poll', fromSessionPoll: true});
      }, pollMs);
      recoveryTimer.unref?.();
    }
  }

  function executeRecoveryAttempt({reason, fromSessionPoll = false, externalTrigger = false}) {
    if (recoveryInFlight) return recoveryInFlight;
    const myStopGen = stopGeneration;
    const job = (async () => {
      let recovered = false;
      let attemptNumber = recoveryAttempts;
      try {
        await schedule(async () => {
          if (myStopGen !== stopGeneration || !desiredRunning || !canRecover()) return;
          if (state.phase === 'running' || state.phase === 'starting' || state.phase === 'stopping') return;
          if (state.portConflict) return;

          if (!fromSessionPoll) {
            recoveryAttempts += 1;
          }
          attemptNumber = recoveryAttempts;

          if (externalTrigger) {
            onLog(`[host-recovery] starting immediate recovery (reason=${reason}, attempt=${attemptNumber}/${maxAttempts})`);
          } else if (!fromSessionPoll) {
            onLog(`[host-recovery] starting recovery attempt ${attemptNumber}/${maxAttempts} (reason=${reason})`);
          }

          await startInternal({
            isRecovery: true,
            expectedStopGen: myStopGen,
            recoveryMeta: {
              status: 'recovering',
              attempt: attemptNumber,
              maxAttempts,
              nextAttemptAt: null,
              reason
            }
          });
          recovered = state.phase === 'running';
        });
      } catch (error) {
        if (isNonRecoverableHostError(error)) {
          onLog(`[host-recovery] recovery aborted due to non-recoverable error (${error.code || 'NON_RECOVERABLE'}): ${error.message}`);
          return false;
        }
        if (myStopGen !== stopGeneration || !desiredRunning || !canRecover()) {
          if (state.phase === 'starting') {
            update({phase: 'error', error: error.message, portConflict: extractPortConflict(error), recovery: null});
          }
          return false;
        }
        if (isInactiveSessionError(error)) {
          if (!fromSessionPoll && recoveryAttempts > 0) {
            recoveryAttempts -= 1;
          }
          parkForInactiveSession({error, reason, quiet: fromSessionPoll});
          return false;
        }
        if (fromSessionPoll) {
          recoveryAttempts += 1;
          attemptNumber = recoveryAttempts;
        }
        waitingSessionLogged = false;
        scheduleBackoffRecovery({
          reason,
          baseUpdate: {error: error.message, portConflict: null},
          logPrefix: `recovery attempt ${attemptNumber}/${maxAttempts} failed (${error.message})`
        });
        return false;
      } finally {
        if (recoveryInFlight === job) recoveryInFlight = null;
      }

      if (recovered && myStopGen === stopGeneration && state.phase === 'running') {
        waitingSessionLogged = false;
        onLog(`[host-recovery] recovery succeeded (reason=${reason}, attempt=${attemptNumber})`);
        try {
          await onRecovered({reason, attempt: attemptNumber, state});
        } catch (error) {
          onLog(`[host-recovery] post-recovery hook failed: ${error?.message || error}`);
        }
      }
      return recovered;
    })();
    recoveryInFlight = job;
    return job;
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

  async function startInternal({isRecovery = false, recoveryMeta = null, expectedStopGen = null} = {}) {
    if (state.phase === 'running') return state;
    if (current) throw new Error('上一个串流引擎仍在退出。');
    const startStopGen = stopGeneration;
    if (!isRecovery) {
      desiredRunning = true;
      clearRecoveryTimer();
    }
    update({
      phase: 'starting',
      error: null,
      portConflict: null,
      recovery: isRecovery ? recoveryMeta : null
    });
    try {
      const session = await open();
      current = session;
      const stopSuperseded = isRecovery && expectedStopGen !== null && expectedStopGen !== stopGeneration;
      if (!stopSuperseded) {
        desiredRunning = true;
      }
      clearRecoveryTimer();
      if (!isRecovery) {
        recoveryAttempts = 0;
        waitingSessionLogged = false;
      }
      session.engine.exited.then(() => {
        if (current !== session || state.phase === 'stopping') return;
        current = null;
        clearStabilityTimer();
        const failureCode = session.engine.failure?.() ?? '未知原因';
        const errorMessage = `串流引擎意外停止（${failureCode}）。请查看日志。`;
        const baseErrorUpdate = {
          phase: 'error',
          portConflict: null,
          pairings: [],
          sessions: null,
          permissions: null,
          legacyPairing: false,
          error: errorMessage
        };
        if (!desiredRunning || !canRecover()) {
          update({...baseErrorUpdate, recovery: null});
          onLog(`[host-recovery] engine exited unexpectedly (code=${failureCode}); auto-recovery skipped (desiredRunning=${desiredRunning})`);
          return;
        }
        scheduleBackoffRecovery({
          reason: `engine_exit:${failureCode}`,
          baseUpdate: baseErrorUpdate,
          logPrefix: `engine exited unexpectedly (code=${failureCode})`
        });
      });
      update({
        phase: 'running',
        portConflict: null,
        recovery: null,
        settings: session.settings,
        outputId: session.outputId ?? ''
      });
      if (isRecovery && !stopSuperseded) {
        armStabilityReset(session);
      }
      return await refresh();
    } catch (error) {
      const portConflict = extractPortConflict(error);
      const nonRecoverable = Boolean(portConflict) || isNonRecoverableHostError(error);
      if (nonRecoverable) {
        desiredRunning = false;
        recoveryAttempts = 0;
        waitingSessionLogged = false;
        clearRecoveryTimer();
        clearStabilityTimer();
      }
      if (!isRecovery || nonRecoverable) {
        const baseUpdate = {phase: 'error', error: error.message, portConflict, recovery: null};
        if (!nonRecoverable && !isRecovery && desiredRunning && canRecover() && startStopGen === stopGeneration) {
          scheduleBackoffRecovery({
            reason: `start_failed:${error.code || 'error'}`,
            baseUpdate,
            logPrefix: `initial start failed (${error.message})`
          });
        } else {
          update(baseUpdate);
        }
      }
      throw error;
    }
  }

  async function stopInternal() {
    desiredRunning = false;
    recoveryAttempts = 0;
    cancelPendingRecovery('stop');
    const session = current;
    if (session) {
      update({phase: 'stopping', error: null, portConflict: null, recovery: null, pairings: [], sessions: null, permissions: null, legacyPairing: false});
      try {
        await session.engine.stop();
      } catch (error) {
        update({phase: 'error', error: error.message, portConflict: null, recovery: null});
        throw error;
      }
    }
    current = null;
    update({phase: 'stopped', error: null, portConflict: null, recovery: null, pairings: [], sessions: null, permissions: null, legacyPairing: false});
    return state;
  }

  async function recover({reason = 'external', resetAttempts = true} = {}) {
    if (!desiredRunning || !canRecover()) return false;
    if (state.portConflict) return false;
    if (state.phase === 'running' || state.phase === 'stopping') return false;

    if (recoveryInFlight) {
      if (state.phase !== 'running') {
        pendingExternalRecovery = {reason, resetAttempts};
      }
      await recoveryInFlight;
      if (state.phase === 'running') {
        pendingExternalRecovery = null;
        return true;
      }
      if (!pendingExternalRecovery) {
        return false;
      }
      const next = pendingExternalRecovery;
      pendingExternalRecovery = null;
      return recover(next);
    }

    if (state.phase === 'starting') return false;

    clearRecoveryTimer();
    recoveryEpoch += 1;
    waitingSessionLogged = false;
    if (resetAttempts) {
      recoveryAttempts = 0;
    }
    return executeRecoveryAttempt({reason, fromSessionPoll: false, externalTrigger: true});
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
    getState: () => state,
    isDesiredRunning: () => desiredRunning,
    refresh,
    refreshPairings,
    recover,
    cancelRecovery: (reason = 'cancelled') => {
      stopGeneration += 1;
      pendingExternalRecovery = null;
      cancelPendingRecovery(reason);
      if (state.recovery) {
        update({recovery: null});
      }
    },
    start: () => {
      cancelPendingRecovery('manual_start');
      pendingExternalRecovery = null;
      return schedule(() => startInternal({isRecovery: false}));
    },
    stop: () => {
      stopGeneration += 1;
      desiredRunning = false;
      pendingExternalRecovery = null;
      cancelPendingRecovery('stop');
      return schedule(stopInternal);
    },
    getDisplays: () => current?.client.getDisplays?.(),
    getVirtualDisplay: () => current?.client.getVirtualDisplay?.(),
    setVirtualDisplay: payload => schedule(() => withClient(client => client.setVirtualDisplay(payload))),
    getVirtualMic: () => current?.client.getVirtualMic?.(),
    installVirtualMic: () => schedule(() => withClient(client => client.installVirtualMic())),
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
      await stopInternal();
      return startInternal({isRecovery: false});
    }),
    setExternalIp: ip => schedule(async () => {
      if (!current || state.phase !== 'running') return { changed: false };
      return withClient(client => client.setExternalIp(ip));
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

module.exports = {
  createHostController,
  DEFAULT_RECOVERY_DELAYS_MS,
  DEFAULT_SESSION_POLL_MS,
  DEFAULT_STABILITY_WINDOW_MS,
  INACTIVE_SESSION_ERROR_MESSAGE,
  isInactiveSessionError,
  isNonRecoverableHostError
};
