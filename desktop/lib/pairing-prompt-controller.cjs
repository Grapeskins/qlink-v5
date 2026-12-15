'use strict';

function pairingSignature(pairings) {
  if (!Array.isArray(pairings) || pairings.length === 0) return '';
  return pairings
    .map(p => `${p.id}:${p.name || ''}:${p.address || ''}:${p.viaOverlay ? '1' : '0'}:${p.overlayProvider || ''}`)
    .join('|');
}

function hasActiveSessions(hostState) {
  return Array.isArray(hostState?.sessions) && hostState.sessions.length > 0;
}

function createPairingPromptController({
  isMainWindowFocused = () => false,
  isPopupEnabled = () => true,
  isPopupOpen = () => false,
  openPopup = () => {},
  pushPopupState = () => {},
  closePopup = () => {},
  notifyMainWindowPairing = () => {},
  openMainWindowPairing = () => {},
  showNotification = () => {},
  requestAttention = () => {},
  onTrayUpdate = () => {},
  now = () => Date.now(),
  notificationCooldownMs = 3000
} = {}) {
  const seenPairingIds = new Set();
  let lastTraySig = '';
  let lastPairings = [];
  let lastNotificationAt = -Infinity;
  let disposed = false;

  function updateTrayIfChanged(pairings) {
    const nextSig = pairingSignature(pairings);
    if (nextSig !== lastTraySig) {
      lastTraySig = nextSig;
      onTrayUpdate(pairings);
    }
  }

  function sync(hostState) {
    if (disposed) return;
    const running = hostState?.phase === 'running';
    const pairings = running && Array.isArray(hostState?.pairings) ? hostState.pairings : [];
    lastPairings = pairings;

    if (pairings.length === 0) {
      seenPairingIds.clear();
      if (isPopupOpen()) closePopup();
      updateTrayIfChanged([]);
      return;
    }

    const activeIds = new Set(pairings.map(p => p.id));
    for (const id of [...seenPairingIds]) {
      if (!activeIds.has(id)) seenPairingIds.delete(id);
    }

    const newPairings = pairings.filter(p => !seenPairingIds.has(p.id));
    for (const p of newPairings) seenPairingIds.add(p.id);

    updateTrayIfChanged(pairings);

    const popupAlreadyOpen = isPopupOpen();
    if (popupAlreadyOpen) {
      pushPopupState(pairings);
    }

    if (newPairings.length === 0) return;

    if (isMainWindowFocused()) {
      notifyMainWindowPairing(newPairings[0]);
      return;
    }

    const popupEnabled = isPopupEnabled();
    if (popupEnabled && !popupAlreadyOpen) {
      const stealFocus = !hasActiveSessions(hostState);
      openPopup({
        pairings,
        focusPairingId: newPairings[0].id,
        stealFocus
      });
    }

    requestAttention({ popupOpen: popupEnabled });

    const currentTime = now();
    if (currentTime - lastNotificationAt >= notificationCooldownMs) {
      lastNotificationAt = currentTime;
      showNotification({
        pairing: newPairings[0],
        newCount: newPairings.length,
        totalCount: pairings.length
      });
    }
  }

  function openPrompt(pairingId = null) {
    if (disposed) return;
    const targetId = pairingId || lastPairings[0]?.id || null;
    if (isPopupEnabled() && lastPairings.length > 0) {
      openPopup({
        pairings: lastPairings,
        focusPairingId: targetId,
        stealFocus: true
      });
      return;
    }
    openMainWindowPairing(targetId);
  }

  function dispose() {
    disposed = true;
    seenPairingIds.clear();
    lastPairings = [];
    if (isPopupOpen()) closePopup();
    updateTrayIfChanged([]);
  }

  return {
    sync,
    openPrompt,
    dispose,
    getSeenCount: () => seenPairingIds.size,
    getPendingPairings: () => lastPairings
  };
}

module.exports = {
  createPairingPromptController,
  pairingSignature
};
