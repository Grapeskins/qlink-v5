'use strict';

const { translate: defaultTranslate } = require('../renderer/i18n.js');

const DEFAULT_SESSION_REFRESH_TIMEOUT_MS = 800;
const DEFAULT_FORCE_STEP_TIMEOUT_MS = 4000;

function getVisibleParentWindow(win) {
  if (!win || typeof win.isDestroyed !== 'function' || typeof win.isVisible !== 'function') {
    return null;
  }
  try {
    const minimized = typeof win.isMinimized === 'function' && win.isMinimized();
    return !win.isDestroyed() && win.isVisible() && !minimized ? win : null;
  } catch {
    return null;
  }
}

async function runTeardownSteps(steps, { log = () => {}, stepTimeoutMs = 0 } = {}) {
  const errors = [];
  const bounded = Number.isFinite(stepTimeoutMs) && stepTimeoutMs > 0;
  for (const step of Array.isArray(steps) ? steps : []) {
    if (!step || typeof step.run !== 'function') continue;
    const name = step.name || 'teardown';
    let timer = null;
    try {
      const work = Promise.resolve().then(() => step.run());
      if (bounded) {
        work.catch(() => {});
        const timeout = new Promise((_, reject) => {
          timer = setTimeout(() => reject(new Error(`timed out after ${stepTimeoutMs}ms`)), stepTimeoutMs);
          timer.unref?.();
        });
        await Promise.race([work, timeout]);
      } else {
        await work;
      }
    } catch (error) {
      log(`teardown step "${name}" failed: ${error?.message || error}`);
      errors.push({ name, error });
    } finally {
      if (timer) clearTimeout(timer);
    }
  }
  return errors;
}

async function executeQuitTeardown({
  source = 'unknown',
  force = false,
  isForceRequested = () => false,
  steps = [],
  finalizeSteps = [],
  onRecoverableError = () => {},
  quitApp = () => {},
  exitApp = () => {},
  log = () => {},
  forceStepTimeoutMs = DEFAULT_FORCE_STEP_TIMEOUT_MS
} = {}) {
  const checkForced = () => Boolean(force || (typeof isForceRequested === 'function' && isForceRequested()));
  const initialForced = checkForced();
  const useBoundedTimeout = initialForced && source !== 'smoke';
  log(`quit requested (source=${source}${initialForced ? ', force=true' : ''})`);

  const stepErrors = await runTeardownSteps(steps, {
    log,
    stepTimeoutMs: useBoundedTimeout ? forceStepTimeoutMs : 0
  });

  if (stepErrors.length > 0 && !checkForced()) {
    const primary = stepErrors[0].error;
    log(`quit failed (source=${source}): ${primary?.message || primary}`);
    onRecoverableError(primary);
    throw primary;
  }

  const exitForced = checkForced();
  await runTeardownSteps(finalizeSteps, {
    log,
    stepTimeoutMs: exitForced && source !== 'smoke' ? forceStepTimeoutMs : 0
  });

  if (exitForced && source !== 'smoke') {
    exitApp(0);
  } else {
    quitApp();
  }
}

async function getActiveHostSessionCount({
  host,
  refreshTimeoutMs = DEFAULT_SESSION_REFRESH_TIMEOUT_MS
} = {}) {
  const initialState = host?.getState?.();
  if (!initialState || initialState.phase !== 'running') {
    return 0;
  }

  const cachedSessions = Array.isArray(initialState.sessions) ? initialState.sessions : [];
  let refreshedState = null;

  if (typeof host.refresh === 'function') {
    let timer = null;
    try {
      const timeoutMs = Number.isFinite(refreshTimeoutMs) && refreshTimeoutMs > 0
        ? refreshTimeoutMs
        : DEFAULT_SESSION_REFRESH_TIMEOUT_MS;
      const timeoutPromise = new Promise((resolve) => {
        timer = setTimeout(() => resolve(null), timeoutMs);
        timer.unref?.();
      });
      refreshedState = await Promise.race([
        Promise.resolve().then(() => host.refresh()).catch(() => null),
        timeoutPromise
      ]);
    } finally {
      if (timer) clearTimeout(timer);
    }
  }

  const latestState = refreshedState || host.getState?.() || initialState;
  if (!latestState || latestState.phase !== 'running') {
    return 0;
  }

  const sessions = Array.isArray(refreshedState?.sessions)
    ? refreshedState.sessions
    : (Array.isArray(latestState.sessions) ? latestState.sessions : cachedSessions);
  return sessions.length;
}

function buildQuitDialogOptions({
  language = 'en',
  sessionCount = 1,
  translate = defaultTranslate
} = {}) {
  const count = Math.max(1, Number(sessionCount) || 1);
  const messageKey = count === 1 ? 'quitActiveStreamMessageOne' : 'quitActiveStreamMessageMany';
  return {
    type: 'warning',
    title: translate(language, 'quitActiveStreamTitle'),
    message: translate(language, messageKey, { count }),
    detail: translate(language, 'quitActiveStreamDetail', { count }),
    buttons: [
      translate(language, 'quitKeepRunning'),
      translate(language, 'quitAnyway')
    ],
    defaultId: 0,
    cancelId: 0,
    noLink: true
  };
}

function createQuitGuard({
  host,
  showMessageBox,
  getWindow = () => null,
  getLanguage = () => 'en',
  translate = defaultTranslate,
  log = () => {},
  performQuit,
  refreshTimeoutMs = DEFAULT_SESSION_REFRESH_TIMEOUT_MS
} = {}) {
  if (typeof performQuit !== 'function') {
    throw new Error('createQuitGuard requires a performQuit function.');
  }

  let pendingPrompt = null;
  let teardownJob = null;
  let promptGeneration = 0;
  let forcedQuitRequested = false;

  function runTeardown(source, force) {
    if (!teardownJob) {
      teardownJob = (async () => {
        try {
          await performQuit({ source, force });
          return { canceled: false, source, force };
        } catch (error) {
          teardownJob = null;
          throw error;
        }
      })();
    }
    return teardownJob;
  }

  function requestQuit({ source = 'unknown', force = false } = {}) {
    if (force) {
      forcedQuitRequested = true;
      promptGeneration += 1;
      pendingPrompt = null;
      return runTeardown(source, true);
    }
    if (teardownJob) {
      return teardownJob;
    }
    if (pendingPrompt) {
      return pendingPrompt;
    }

    const myGeneration = promptGeneration;
    const promptJob = (async () => {
      try {
        const sessionCount = await getActiveHostSessionCount({ host, refreshTimeoutMs });
        if (teardownJob) {
          return await teardownJob;
        }
        if (forcedQuitRequested || myGeneration !== promptGeneration) {
          return { canceled: false, superseded: true, source };
        }
        if (sessionCount > 0 && typeof showMessageBox === 'function') {
          const dialogOptions = buildQuitDialogOptions({
            language: getLanguage(),
            sessionCount,
            translate
          });
          const parent = getVisibleParentWindow(getWindow());
          const result = parent
            ? await showMessageBox(parent, dialogOptions)
            : await showMessageBox(dialogOptions);

          if (teardownJob) {
            return await teardownJob;
          }
          if (forcedQuitRequested || myGeneration !== promptGeneration) {
            return { canceled: false, superseded: true, source };
          }
          if (result?.response !== 1) {
            log(`quit canceled (active host sessions=${sessionCount}, source=${source})`);
            return { canceled: true, sessionCount, source };
          }
        }
      } finally {
        if (pendingPrompt === promptJob) {
          pendingPrompt = null;
        }
      }

      if (forcedQuitRequested || myGeneration !== promptGeneration) {
        return teardownJob ? await teardownJob : { canceled: false, superseded: true, source };
      }
      return await runTeardown(source, false);
    })();

    pendingPrompt = promptJob;
    return promptJob;
  }

  return {
    requestQuit,
    isQuitting: () => Boolean(teardownJob),
    isPrompting: () => Boolean(pendingPrompt)
  };
}

module.exports = {
  DEFAULT_FORCE_STEP_TIMEOUT_MS,
  DEFAULT_SESSION_REFRESH_TIMEOUT_MS,
  buildQuitDialogOptions,
  createQuitGuard,
  executeQuitTeardown,
  getActiveHostSessionCount,
  getVisibleParentWindow,
  runTeardownSteps
};
