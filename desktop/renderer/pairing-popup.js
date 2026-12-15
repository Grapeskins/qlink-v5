'use strict';

(() => {
  const i18n = typeof window !== 'undefined' && window.sideLanternI18n
    ? window.sideLanternI18n
    : require('./i18n.js');

  function formatRemainingTime(ms) {
    if (!Number.isFinite(ms) || ms <= 0) return '0:00';
    const totalSeconds = Math.ceil(ms / 1000);
    const minutes = Math.floor(totalSeconds / 60);
    const seconds = totalSeconds % 60;
    return `${minutes}:${String(seconds).padStart(2, '0')}`;
  }

  function sanitizePinDigits(raw) {
    return String(raw ?? '').replace(/\D+/g, '').slice(0, 4);
  }

  function formatSource(pairing, language) {
    if (pairing?.viaTailscale) {
      return {
        kind: 'tailscale',
        label: i18n.translate(language, 'pairingSourceTailscale')
      };
    }
    if (pairing?.address) {
      return {
        kind: 'lan',
        label: i18n.translate(language, 'pairingSourceLan', { address: pairing.address })
      };
    }
    return {
      kind: 'lan',
      label: i18n.translate(language, 'pairingSourceLocal')
    };
  }

  function initPairingPopup(doc = document, api = window.sideLanternPairing) {
    if (!doc || !api) return null;

    const byId = id => doc.getElementById(id);
    const heading = byId('popup-heading');
    const queueNav = byId('queue-nav');
    const queuePrev = byId('queue-prev');
    const queueNext = byId('queue-next');
    const queueCount = byId('queue-count');
    const deviceNameEl = byId('device-name');
    const sourceBadgeEl = byId('source-badge');
    const countdownEl = byId('countdown');
    const pinLabelEl = byId('pin-label');
    const pinInput = byId('pin-input');
    const feedbackEl = byId('feedback');
    const laterBtn = byId('later-btn');
    const rejectBtn = byId('reject-btn');
    const pairBtn = byId('pair-btn');
    const form = byId('popup-form');

    let language = 'zh-CN';
    let pairings = [];
    let selectedId = null;
    let lastShownPairing = null;
    let lastFocusNonce = null;
    let hasInitialFocus = false;
    let expiredState = false;
    let busy = false;
    let feedback = { text: '', tone: '' };
    let syncedAt = Date.now();
    let closeTimer = null;

    const t = (key, values) => i18n.translate(language, key, values);

    function setFeedback(text, tone = '') {
      feedback = { text: text || '', tone: tone || '' };
      if (!feedbackEl) return;
      feedbackEl.textContent = feedback.text;
      feedbackEl.hidden = !feedback.text;
      if (feedback.tone) feedbackEl.dataset.tone = feedback.tone;
      else delete feedbackEl.dataset.tone;
    }

    function applyTheme(theme) {
      const root = doc.documentElement;
      if (!root) return;
      if (theme === 'light' || theme === 'dark') root.dataset.theme = theme;
      else delete root.dataset.theme;
    }

    function getActivePairing() {
      if (!pairings.length) return null;
      const found = pairings.find(p => p.id === selectedId);
      return found || pairings[0];
    }

    function remainingMsFor(pairing) {
      if (!pairing || !Number.isFinite(pairing.expiresInMs)) return null;
      return Math.max(0, pairing.expiresInMs - (Date.now() - syncedAt));
    }

    function updateCountdown() {
      if (!countdownEl) return;
      const active = getActivePairing();
      if (!active || expiredState) {
        countdownEl.hidden = true;
        return;
      }
      const remaining = remainingMsFor(active);
      if (remaining === null) {
        countdownEl.hidden = true;
        return;
      }
      countdownEl.hidden = false;
      countdownEl.textContent = t('pairingRemaining', { time: formatRemainingTime(remaining) });
    }

    function render() {
      if (doc.documentElement) doc.documentElement.lang = i18n.normalizeLanguage(language);
      doc.title = t('pairingPopupTitle');
      if (heading) heading.textContent = t('pairingPopupHeading');
      if (pinLabelEl) pinLabelEl.textContent = t('pairingCode');
      if (pinInput) pinInput.placeholder = t('pairingPopupPinPlaceholder');
      if (laterBtn) laterBtn.textContent = t('pairingPopupLater');
      if (rejectBtn) rejectBtn.textContent = t('pairingPopupReject');
      if (pairBtn) pairBtn.textContent = busy ? t('pairingPopupVerifying') : t('pairingPopupPair');
      if (queuePrev) queuePrev.setAttribute('aria-label', t('pairingPopupPrev'));
      if (queueNext) queueNext.setAttribute('aria-label', t('pairingPopupNext'));

      const active = getActivePairing();
      const displayPairing = active || lastShownPairing;
      const index = active ? pairings.findIndex(p => p.id === active.id) : -1;

      if (queueNav) {
        const showQueue = pairings.length > 1 && !expiredState;
        queueNav.hidden = !showQueue;
        if (showQueue && queueCount) {
          queueCount.textContent = t('pairingPopupQueue', { current: index + 1, total: pairings.length });
        }
        if (queuePrev) queuePrev.disabled = busy;
        if (queueNext) queueNext.disabled = busy;
      }

      if (displayPairing) {
        if (deviceNameEl) deviceNameEl.textContent = displayPairing.name || t('moonlightDevice');
        if (sourceBadgeEl) {
          const source = formatSource(displayPairing, language);
          sourceBadgeEl.textContent = source.label;
          sourceBadgeEl.dataset.source = source.kind;
        }
      }

      updateCountdown();

      const pinValid = /^[0-9]{4}$/.test(pinInput?.value || '');
      const unavailable = !active || expiredState;
      if (pinInput) pinInput.disabled = busy || unavailable;
      if (rejectBtn) rejectBtn.disabled = busy || unavailable;
      if (pairBtn) pairBtn.disabled = busy || unavailable || !pinValid;
      if (laterBtn) laterBtn.disabled = busy;
    }

    function receiveState(next) {
      if (!next) return;
      language = i18n.normalizeLanguage(next.language || language);
      applyTheme(next.theme);
      syncedAt = Date.now();
      const nextPairings = Array.isArray(next.pairings) ? next.pairings : [];
      const prevSelectedId = selectedId;
      const hadSelected = selectedId !== null;
      const wasExpired = expiredState;
      const selectedStillPresent = hadSelected && nextPairings.some(p => p.id === selectedId);
      const explicitFocus = Number.isFinite(next.focusNonce) && next.focusNonce !== lastFocusNonce;
      if (Number.isFinite(next.focusNonce)) lastFocusNonce = next.focusNonce;

      pairings = nextPairings;

      if (next.focusPairingId && nextPairings.some(p => p.id === next.focusPairingId) &&
          (explicitFocus || !hadSelected || !selectedStillPresent || wasExpired)) {
        selectedId = next.focusPairingId;
        expiredState = false;
        if (!busy && (wasExpired || (explicitFocus && prevSelectedId !== selectedId))) {
          if (pinInput && prevSelectedId !== selectedId) pinInput.value = '';
          setFeedback('', '');
        }
      } else if (selectedStillPresent) {
        expiredState = false;
        if (wasExpired && !busy) setFeedback('', '');
      } else if (nextPairings.length > 0) {
        selectedId = nextPairings[0].id;
        expiredState = false;
        if ((hadSelected || wasExpired) && !busy) {
          if (pinInput) pinInput.value = '';
          setFeedback('', '');
        }
      } else if (hadSelected && !busy) {
        expiredState = true;
        if (!feedback.text || (feedback.tone !== 'success' && feedback.tone !== 'error')) {
          setFeedback(t('pairingPopupExpired'), 'info');
        }
      }

      const active = getActivePairing();
      if (active) {
        lastShownPairing = active;
      }

      render();
      const selectionChanged = Boolean(active && active.id !== prevSelectedId);
      if (active && !busy && !expiredState && pinInput && (!hasInitialFocus || selectionChanged || explicitFocus)) {
        hasInitialFocus = true;
        pinInput.focus();
      }
    }

    function stepQueue(delta) {
      if (busy || pairings.length < 2) return;
      const currentIdx = Math.max(0, pairings.findIndex(p => p.id === selectedId));
      const nextIdx = (currentIdx + delta + pairings.length) % pairings.length;
      selectedId = pairings[nextIdx].id;
      lastShownPairing = pairings[nextIdx];
      expiredState = false;
      if (pinInput) {
        pinInput.value = '';
        pinInput.focus();
      }
      setFeedback('', '');
      render();
    }

    queuePrev?.addEventListener('click', () => stepQueue(-1));
    queueNext?.addEventListener('click', () => stepQueue(1));

    pinInput?.addEventListener('input', () => {
      const cleaned = sanitizePinDigits(pinInput.value);
      if (pinInput.value !== cleaned) pinInput.value = cleaned;
      if (feedback.tone === 'error') setFeedback('', '');
      render();
    });

    laterBtn?.addEventListener('click', () => {
      if (busy) return;
      void api.dismiss();
    });

    rejectBtn?.addEventListener('click', async () => {
      const active = getActivePairing();
      if (busy || !active) return;
      busy = true;
      setFeedback('', '');
      render();
      try {
        const nextState = await api.cancelPairing(active.id);
        busy = false;
        if (pinInput) pinInput.value = '';
        if (nextState?.pairings?.length) {
          selectedId = nextState.pairings[0].id;
          receiveState(nextState);
        } else {
          void api.dismiss();
        }
      } catch (error) {
        busy = false;
        setFeedback(error?.message || t('pairingPopupExpired'), 'error');
        render();
      }
    });

    form?.addEventListener('submit', async (event) => {
      event.preventDefault();
      const active = getActivePairing();
      const pin = sanitizePinDigits(pinInput?.value || '');
      if (busy || !active || expiredState || !/^[0-9]{4}$/.test(pin)) return;
      busy = true;
      setFeedback(t('pairingPopupVerifying'), 'info');
      render();
      try {
        const nextState = await api.approvePairing({
          id: active.id,
          pin,
          name: (active.name || 'Moonlight').trim().slice(0, 128)
        });
        busy = false;
        setFeedback(t('pairingPopupSuccess'), 'success');
        if (pinInput) pinInput.value = '';
        if (nextState?.pairings?.length) {
          selectedId = nextState.pairings[0].id;
          receiveState(nextState);
          setFeedback(t('pairingPopupSuccess'), 'success');
        } else {
          pairings = [];
          render();
          closeTimer = setTimeout(() => {
            void api.dismiss();
          }, 700);
        }
      } catch {
        busy = false;
        expiredState = true;
        setFeedback(t('pairingPopupWrongPin'), 'error');
        if (pinInput) pinInput.value = '';
        render();
      }
    });

    doc.addEventListener('keydown', (event) => {
      if (event.key === 'Escape' && !busy) {
        event.preventDefault();
        void api.dismiss();
      }
    });

    const tick = setInterval(updateCountdown, 1000);
    tick.unref?.();
    const unsubscribe = api.onState?.(receiveState);

    void Promise.resolve(api.getState()).then(receiveState).catch(() => {});

    return {
      receiveState,
      destroy() {
        clearInterval(tick);
        if (closeTimer) clearTimeout(closeTimer);
        if (typeof unsubscribe === 'function') unsubscribe();
      }
    };
  }

  if (typeof module === 'object' && module.exports) {
    module.exports = {
      formatRemainingTime,
      sanitizePinDigits,
      formatSource,
      initPairingPopup
    };
  } else if (typeof document !== 'undefined') {
    initPairingPopup(document, window.sideLanternPairing);
  }
})();
