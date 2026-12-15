const { DEFAULT_HOST_PORT, validateHostPort } = require('./preferences.cjs');

/**
 * Orchestrates validating, persisting, syncing, and applying a custom host base port.
 * On overlapping-range restart failure, rolls back persisted/config/Tailscale state
 * and attempts to restore the previously running engine on currentPort.
 */
async function applyHostPortChange({
  rawPort,
  currentPort,
  installed = true,
  allowRemoteControl = false,
  host,
  ensurePortsAvailable,
  persistPort,
  syncConfigPort,
  updateTailscaleHosting,
  syncRemoteAccess = async () => {},
  refreshDisplay = async () => {},
  translateError = key => key,
  onApplied = () => {}
}) {
  const nextPort = validateHostPort(rawPort, { installed, translateError });
  const phase = host.getState().phase;
  if (phase === 'starting' || phase === 'stopping') {
    throw new Error(translateError('hostPortChangeTransition'));
  }

  const wasRunning = phase === 'running';
  const wasError = phase === 'error';
  const overlapping = Math.abs(nextPort - currentPort) < 32;
  if (wasRunning) {
    const { sessions } = await host.refresh();
    if (!Array.isArray(sessions) || sessions.length > 0) {
      const key = Array.isArray(sessions) ? 'hostPortChangeBusy' : 'hostPortChangeCheck';
      throw new Error(translateError(key));
    }
    if (nextPort === currentPort) {
      return { port: currentPort, restarted: false, started: false };
    }
    if (!overlapping) {
      await ensurePortsAvailable(nextPort);
    }
  }

  await persistPort(nextPort);
  onApplied(nextPort);
  await syncConfigPort(nextPort).catch(() => {});
  await updateTailscaleHosting(allowRemoteControl, nextPort).catch(() => {});

  let restarted = false;
  let started = false;
  if (wasRunning) {
    await host.stop();
    try {
      await host.start();
      await syncRemoteAccess();
      await refreshDisplay(true);
      restarted = true;
    } catch (startError) {
      if (overlapping) {
        await persistPort(currentPort).catch(() => {});
        onApplied(currentPort);
        await syncConfigPort(currentPort).catch(() => {});
        await updateTailscaleHosting(allowRemoteControl, currentPort).catch(() => {});
        try {
          await host.start();
          await syncRemoteAccess();
          await refreshDisplay(true);
        } catch {
          // Best-effort restore; still surface the original port-change failure.
        }
      }
      throw startError;
    }
  } else if (wasError && allowRemoteControl) {
    await host.start();
    await syncRemoteAccess();
    await refreshDisplay(true);
    started = true;
  }

  return { port: nextPort, restarted, started };
}

function createSerializedRunner(operation) {
  let queue = Promise.resolve();
  return (...args) => {
    const job = queue.then(() => operation(...args));
    queue = job.catch(() => {});
    return job;
  };
}

function suggestCoexistencePort(conflictBasePort) {
  if (conflictBasePort === 48989) return 49989;
  return 48989;
}

module.exports = {
  DEFAULT_HOST_PORT,
  applyHostPortChange,
  createSerializedRunner,
  suggestCoexistencePort
};
