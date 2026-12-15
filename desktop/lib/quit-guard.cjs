'use strict';

const { translate: defaultTranslate } = require('../renderer/i18n.js');

const DEFAULT_SESSION_REFRESH_TIMEOUT_MS = 800;

function getVisibleParentWindow(win) {
  if (!win || typeof win.isDestroyed !== 'function' || typeof win.isVisible !== 'function') {
    return null;
  }
  try {
    return !win.isDestroyed() && win.isVisible() ? win : null;
  } catch {
    return null;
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
    if (teardownJob) {
      return teardownJob;
    }
    if (force) {
      return runTeardown(source, true);
    }
    if (pendingPrompt) {
      return pendingPrompt;
    }

    const promptJob = (async () => {
      try {
        const sessionCount = await getActiveHostSessionCount({ host, refreshTimeoutMs });
        if (teardownJob) {
          return await teardownJob;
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
  DEFAULT_SESSION_REFRESH_TIMEOUT_MS,
  buildQuitDialogOptions,
  createQuitGuard,
  getActiveHostSessionCount,
  getVisibleParentWindow
};
