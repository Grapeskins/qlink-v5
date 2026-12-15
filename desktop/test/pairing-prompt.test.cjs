'use strict';

const assert = require('node:assert/strict');
const test = require('node:test');
const { createPairingPromptController, pairingSignature } = require('../lib/pairing-prompt-controller.cjs');
const {
  formatRemainingTime,
  sanitizePinDigits,
  formatSource,
  initPairingPopup
} = require('../renderer/pairing-popup.js');

const P1 = {
  id: '0123456789abcdef0123456789abcdef',
  name: 'iPad Pro',
  address: '192.168.1.20',
  expiresInMs: 240000,
  viaOverlay: false,
  overlayProvider: ''
};

const P2 = {
  id: 'fedcba9876543210fedcba9876543210',
  name: 'MacBook Air',
  address: '127.0.0.1',
  expiresInMs: 295000,
  viaOverlay: true,
  overlayProvider: 'tailscale'
};

const P_EASYTIER = {
  ...P2,
  id: '11111111111111111111111111111111',
  name: 'Office PC',
  overlayProvider: 'easytier'
};

const P_GENERIC_OVERLAY = {
  ...P2,
  id: '22222222222222222222222222222222',
  name: 'Unknown Mesh',
  overlayProvider: ''
};

test('deduplicates seenPairingIds, avoids redundant tray rebuilds, and prunes disappeared IDs', () => {
  const events = [];
  let popupOpen = false;
  let clock = 10000;

  const ctrl = createPairingPromptController({
    isMainWindowFocused: () => false,
    isPopupEnabled: () => true,
    isPopupOpen: () => popupOpen,
    openPopup: payload => { popupOpen = true; events.push(['openPopup', payload.focusPairingId, payload.stealFocus]); },
    pushPopupState: pairings => events.push(['pushPopupState', pairings.length]),
    closePopup: () => { popupOpen = false; events.push(['closePopup']); },
    showNotification: info => events.push(['notify', info.pairing.id, info.totalCount]),
    requestAttention: info => events.push(['attention', info.popupOpen]),
    onTrayUpdate: pairings => events.push(['tray', pairings.map(p => p.id)]),
    now: () => clock
  });

  // First arrival opens popup, sends notification, updates tray
  ctrl.sync({ phase: 'running', pairings: [P1], sessions: [] });
  assert.deepEqual(events, [
    ['tray', [P1.id]],
    ['openPopup', P1.id, true],
    ['attention', true],
    ['notify', P1.id, 1]
  ]);
  assert.equal(ctrl.getSeenCount(), 1);

  // Subsequent poll with only expiresInMs changed: updates popup state, no tray rebuild, no re-notify
  events.length = 0;
  clock += 2000;
  ctrl.sync({ phase: 'running', pairings: [{ ...P1, expiresInMs: 238000 }], sessions: [] });
  assert.deepEqual(events, [['pushPopupState', 1]]);

  // Second request arrives while popup is already open: updates popup WITHOUT calling openPopup (no focus steal)
  events.length = 0;
  clock += 4000;
  ctrl.sync({ phase: 'running', pairings: [P1, P2], sessions: [] });
  assert.deepEqual(events, [
    ['tray', [P1.id, P2.id]],
    ['pushPopupState', 2],
    ['attention', true],
    ['notify', P2.id, 2]
  ]);
  assert.equal(ctrl.getSeenCount(), 2);

  // P1 expires/handled: seenPairingIds prunes P1
  events.length = 0;
  ctrl.sync({ phase: 'running', pairings: [P2], sessions: [] });
  assert.equal(ctrl.getSeenCount(), 1);
  assert.deepEqual(events, [
    ['tray', [P2.id]],
    ['pushPopupState', 1]
  ]);

  // All pairings cleared: closes popup, resets tray, clears seen set
  events.length = 0;
  ctrl.sync({ phase: 'running', pairings: [], sessions: [] });
  assert.equal(ctrl.getSeenCount(), 0);
  assert.deepEqual(events, [
    ['closePopup'],
    ['tray', []]
  ]);
});

test('active streaming session guard opens floating popup without stealing focus', () => {
  const openCalls = [];
  const ctrl = createPairingPromptController({
    isMainWindowFocused: () => false,
    isPopupEnabled: () => true,
    isPopupOpen: () => false,
    openPopup: payload => openCalls.push(payload)
  });

  ctrl.sync({
    phase: 'running',
    pairings: [P2],
    sessions: [{ deviceId: 'abc', name: 'Gaming TV', source: 'primary' }]
  });
  assert.equal(openCalls.length, 1);
  assert.equal(openCalls[0].focusPairingId, P2.id);
  assert.equal(openCalls[0].stealFocus, false);
});

test('focused main window routes new pairing to in-app modal without OS notification or floating popup', () => {
  const mainNotified = [];
  const notifications = [];
  const popupOpens = [];

  const ctrl = createPairingPromptController({
    isMainWindowFocused: () => true,
    isPopupEnabled: () => true,
    isPopupOpen: () => false,
    openPopup: p => popupOpens.push(p),
    notifyMainWindowPairing: p => mainNotified.push(p.id),
    showNotification: n => notifications.push(n)
  });

  ctrl.sync({ phase: 'running', pairings: [P1], sessions: [] });
  assert.deepEqual(mainNotified, [P1.id]);
  assert.equal(notifications.length, 0);
  assert.equal(popupOpens.length, 0);
});

test('when pairingPopupEnabled is false, skips floating popup, fires notification, and openPrompt opens main window', () => {
  const popupOpens = [];
  const mainOpens = [];
  const notifications = [];

  const ctrl = createPairingPromptController({
    isMainWindowFocused: () => false,
    isPopupEnabled: () => false,
    isPopupOpen: () => false,
    openPopup: p => popupOpens.push(p),
    openMainWindowPairing: id => mainOpens.push(id),
    showNotification: n => notifications.push(n)
  });

  ctrl.sync({ phase: 'running', pairings: [P1], sessions: [] });
  assert.equal(popupOpens.length, 0);
  assert.equal(notifications.length, 1);

  ctrl.openPrompt(P1.id);
  assert.deepEqual(mainOpens, [P1.id]);
});

test('coalesces OS notifications within cooldown window', () => {
  let clock = 5000;
  const notifications = [];
  const ctrl = createPairingPromptController({
    isMainWindowFocused: () => false,
    isPopupEnabled: () => false,
    showNotification: n => notifications.push(n),
    now: () => clock,
    notificationCooldownMs: 3000
  });

  ctrl.sync({ phase: 'running', pairings: [P1], sessions: [] });
  clock += 1000;
  ctrl.sync({ phase: 'running', pairings: [P1, P2], sessions: [] });
  assert.equal(notifications.length, 1);

  clock += 3500;
  const P3 = { ...P1, id: '11111111111111111111111111111111' };
  ctrl.sync({ phase: 'running', pairings: [P1, P2, P3], sessions: [] });
  assert.equal(notifications.length, 2);
});

test('host stop closes popup and resets tray state', () => {
  let popupOpen = false;
  let closed = 0;
  let lastTray = null;
  const ctrl = createPairingPromptController({
    isMainWindowFocused: () => false,
    isPopupEnabled: () => true,
    isPopupOpen: () => popupOpen,
    openPopup: () => { popupOpen = true; },
    closePopup: () => { popupOpen = false; closed += 1; },
    onTrayUpdate: p => { lastTray = p; }
  });

  ctrl.sync({ phase: 'running', pairings: [P1], sessions: [] });
  assert.equal(popupOpen, true);
  ctrl.sync({ phase: 'stopped', pairings: [], sessions: null });
  assert.equal(popupOpen, false);
  assert.equal(closed, 1);
  assert.deepEqual(lastTray, []);
});

test('pairing-popup helpers format countdown, digits, and provider-aware sources safely', () => {
  assert.equal(formatRemainingTime(295000), '4:55');
  assert.equal(formatRemainingTime(0), '0:00');
  assert.equal(formatRemainingTime(-500), '0:00');
  assert.equal(sanitizePinDigits('12a3-456'), '1234');
  assert.deepEqual(formatSource(P2, 'zh-CN'), { kind: 'tailscale', label: 'Tailscale 远程' });
  assert.deepEqual(formatSource(P2, 'en'), { kind: 'tailscale', label: 'Tailscale Remote' });
  assert.deepEqual(formatSource(P_EASYTIER, 'zh-CN'), { kind: 'easytier', label: 'EasyTier 远程' });
  assert.deepEqual(formatSource(P_EASYTIER, 'en'), { kind: 'easytier', label: 'EasyTier Remote' });
  assert.deepEqual(formatSource(P_GENERIC_OVERLAY, 'zh-CN'), { kind: 'overlay', label: '组网远程' });
  assert.deepEqual(formatSource(P_GENERIC_OVERLAY, 'en'), { kind: 'overlay', label: 'Mesh Remote' });
  assert.deepEqual(formatSource({ ...P_GENERIC_OVERLAY, overlayProvider: 'unknown-provider' }, 'en'), { kind: 'overlay', label: 'Mesh Remote' });
  assert.deepEqual(formatSource(P1, 'en'), { kind: 'lan', label: 'LAN · 192.168.1.20' });
  assert.deepEqual(formatSource({ ...P1, address: '127.0.0.1' }, 'en'), { kind: 'lan', label: 'Local network' });
});

test('pairing signature includes overlay provider so provider changes refresh the tray', () => {
  const tailscale = pairingSignature([P2]);
  const easytier = pairingSignature([{ ...P2, overlayProvider: 'easytier' }]);
  assert.notEqual(tailscale, easytier);
  assert.match(tailscale, /:tailscale$/);
  assert.match(easytier, /:easytier$/);
});

function createStubPopupDom() {
  const elements = new Map();
  const makeEl = (id) => {
    const listeners = new Map();
    const el = {
      id,
      textContent: '',
      value: '',
      placeholder: '',
      hidden: false,
      disabled: false,
      dataset: {},
      attributes: {},
      focused: false,
      focus() { this.focused = true; doc.activeElement = this; },
      setAttribute(k, v) { this.attributes[k] = v; },
      addEventListener(type, fn) {
        if (!listeners.has(type)) listeners.set(type, []);
        listeners.get(type).push(fn);
      },
      async trigger(type, event = {}) {
        const list = listeners.get(type) || [];
        for (const fn of list) await fn({ preventDefault() {}, ...event });
      }
    };
    elements.set(id, el);
    return el;
  };

  for (const id of [
    'popup-heading', 'queue-nav', 'queue-prev', 'queue-next', 'queue-count',
    'device-name', 'source-badge', 'countdown', 'pin-label', 'pin-input',
    'feedback', 'later-btn', 'reject-btn', 'pair-btn', 'popup-form'
  ]) {
    makeEl(id);
  }

  const docListeners = new Map();
  const doc = {
    title: '',
    activeElement: null,
    documentElement: { lang: '', dataset: {} },
    getElementById: id => elements.get(id) || null,
    addEventListener(type, fn) {
      if (!docListeners.has(type)) docListeners.set(type, []);
      docListeners.get(type).push(fn);
    },
    async trigger(type, event = {}) {
      for (const fn of docListeners.get(type) || []) await fn({ preventDefault() {}, ...event });
    }
  };
  return { doc, elements };
}

test('pairing-popup UI handles Tailscale badge, queue switching, Escape dismiss, Reject, wrong PIN, and expiry', async (t) => {
  const { doc, elements } = createStubPopupDom();
  let dismissed = 0;
  const cancelled = [];
  let approveShouldFail = true;
  let stateListener = null;

  const api = {
    getState: async () => ({
      phase: 'running',
      pairings: [P2, P1],
      focusPairingId: P2.id,
      language: 'zh-CN',
      theme: 'dark'
    }),
    approvePairing: async () => {
      if (approveShouldFail) throw new Error('PIN failed');
      return { phase: 'running', pairings: [], language: 'zh-CN', theme: 'dark' };
    },
    cancelPairing: async id => {
      cancelled.push(id);
      return { phase: 'running', pairings: [P1], language: 'zh-CN', theme: 'dark' };
    },
    dismiss: async () => { dismissed += 1; },
    onState: cb => { stateListener = cb; return () => {}; }
  };

  const popup = initPairingPopup(doc, api);
  t.after(() => popup.destroy());
  await new Promise(r => setImmediate(r));

  // Renders Tailscale badge (never 127.0.0.1) and queue 1 / 2
  assert.equal(elements.get('device-name').textContent, 'MacBook Air');
  assert.equal(elements.get('source-badge').textContent, 'Tailscale 远程');
  assert.equal(elements.get('source-badge').dataset.source, 'tailscale');
  assert.equal(elements.get('queue-nav').hidden, false);
  assert.equal(elements.get('queue-count').textContent, '1 / 2');
  assert.equal(elements.get('pin-input').focused, true);

  // Queue switcher moves to P1 (LAN)
  await elements.get('queue-next').trigger('click');
  assert.equal(elements.get('device-name').textContent, 'iPad Pro');
  assert.equal(elements.get('source-badge').textContent, '局域网 · 192.168.1.20');
  assert.equal(elements.get('queue-count').textContent, '2 / 2');

  // Escape dismisses without cancelling
  await doc.trigger('keydown', { key: 'Escape' });
  assert.equal(dismissed, 1);
  assert.equal(cancelled.length, 0);

  // Switch back to P2 and click Reject -> cancels P2 and advances to P1
  await elements.get('queue-prev').trigger('click');
  await elements.get('reject-btn').trigger('click');
  assert.deepEqual(cancelled, [P2.id]);
  assert.equal(elements.get('device-name').textContent, 'iPad Pro');
  assert.equal(elements.get('queue-nav').hidden, true);

  // Wrong PIN shows clear session-consumed error and disables submission
  elements.get('pin-input').value = '9999';
  await elements.get('pin-input').trigger('input');
  assert.equal(elements.get('pair-btn').disabled, false);
  await elements.get('popup-form').trigger('submit');
  assert.match(elements.get('feedback').textContent, /PIN 不匹配或配对超时/);
  assert.equal(elements.get('feedback').dataset.tone, 'error');
  assert.equal(elements.get('pair-btn').disabled, true);

  // New request arrives, then expires while open
  stateListener({ phase: 'running', pairings: [P1], focusPairingId: P1.id, language: 'zh-CN', theme: 'dark' });
  assert.equal(elements.get('pin-input').disabled, false);
  stateListener({ phase: 'running', pairings: [], language: 'zh-CN', theme: 'dark' });
  assert.equal(elements.get('pin-input').disabled, true);
  assert.match(elements.get('feedback').textContent, /已过期/);

  popup.destroy();
});

test('pairing-popup does not yank focus on routine polls and switches selection on explicit focusNonce', async (t) => {
  const { doc, elements } = createStubPopupDom();
  let stateListener = null;

  const api = {
    getState: async () => ({
      phase: 'running',
      pairings: [P1, P2],
      focusPairingId: P1.id,
      focusNonce: 1,
      language: 'en',
      theme: 'light'
    }),
    approvePairing: async () => ({ phase: 'running', pairings: [] }),
    cancelPairing: async () => ({ phase: 'running', pairings: [] }),
    dismiss: async () => {},
    onState: cb => { stateListener = cb; return () => {}; }
  };

  const popup = initPairingPopup(doc, api);
  t.after(() => popup.destroy());
  await new Promise(r => setImmediate(r));

  // Initial load focuses #pin-input on P1
  assert.equal(elements.get('device-name').textContent, 'iPad Pro');
  assert.equal(doc.activeElement, elements.get('pin-input'));

  // User tabs to Reject button; routine 1.5s state push (same focusNonce) must NOT yank focus back
  elements.get('reject-btn').focus();
  assert.equal(doc.activeElement, elements.get('reject-btn'));
  stateListener({
    phase: 'running',
    pairings: [{ ...P1, expiresInMs: 238000 }, { ...P2, expiresInMs: 293000 }],
    focusPairingId: P1.id,
    focusNonce: 1,
    language: 'en',
    theme: 'light'
  });
  assert.equal(doc.activeElement, elements.get('reject-btn'));

  // Explicit click on P2 in tray menu increments focusNonce -> switches selection to P2 and focuses PIN input
  stateListener({
    phase: 'running',
    pairings: [P1, P2],
    focusPairingId: P2.id,
    focusNonce: 2,
    language: 'en',
    theme: 'light'
  });
  assert.equal(elements.get('device-name').textContent, 'MacBook Air');
  assert.equal(doc.activeElement, elements.get('pin-input'));
});
