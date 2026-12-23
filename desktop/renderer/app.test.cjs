const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const vm = require('node:vm');
const markup = fs.readFileSync(path.join(__dirname, 'index.html'), 'utf8');

function createElement() {
  return {
    children: [],
    handlers: new Map(),
    attributes: new Map(),
    dataset: {},
    value: '',
    addEventListener(name, callback) { this.handlers.set(name, callback); },
    removeAttribute(name) { this.attributes.delete(name); },
    setAttribute(name, value) { this.attributes.set(name, value); },
    append(...children) { this.children.push(...children); },
    replaceChildren(...children) { this.children = children; },
    showModal() { this.open = true; },
    close() { this.open = false; this.handlers.get('close')?.(); },
    focus() {},
    reset() {}
  };
}

function mount(initialState, approvePairing, setPreferences, applicationBridge, windowOverrides = {}) {
  const elements = new Map();
  const element = (id) => {
    if (!elements.has(id)) elements.set(id, createElement());
    return elements.get(id);
  };
  element('stream-form').elements = Object.fromEntries(
    ['encoder', 'encodingQualityPreset', 'maxBitrateMbps', 'hevc', 'av1', 'audio', 'adaptiveStreaming', 'clipboardSync', 'micForwarding']
      .map((name) => [name, createElement()])
  );
  element('client-settings-form').elements = {
    resolution: element('client-resolution'),
    customWidth: element('client-resolution-width'),
    customHeight: element('client-resolution-height'),
    fps: element('client-fps'),
    bitrateMbps: element('client-bitrate'),
    remoteBitrateMbps: element('client-remote-bitrate'),
    codec: element('client-codec'),
    hdr: element('client-hdr'),
    displayMode: element('client-display-mode'),
    captureSystemKeys: element('client-capture-keys'),
    clipboardSync: element('client-clipboard-sync'),
    micMode: element('client-mic-mode'),
    showStatsOverlay: element('client-stats-overlay'),
    mouseMode: element('client-mouse-mode'),
    windowMode: element('client-window-mode'),
    hostAudio: element('client-host-audio')
  };
  let update;
  const bridge = {
    async getState() { return initialState; },
    onState(callback) { update = callback; return () => {}; },
    approvePairing,
    setPreferences,
    ...applicationBridge
  };
  const pages = ['devices', 'host', 'client-settings'];
  const nav = pages.map((page) => ({ ...createElement(), dataset: { page } }));
  const sections = pages.map((panel) => ({ ...createElement(), dataset: { panel }, hidden: panel !== 'devices' }));
  const hostTabs = ['overview', 'apps', 'display', 'settings'];
  const hostTabButtons = hostTabs.map((hostTab) => ({ ...createElement(), dataset: { hostTab } }));
  const hostSubPanels = hostTabs.map((hostPanel) => ({ ...createElement(), dataset: { hostPanel }, hidden: hostPanel !== 'overview' }));
  const filterKeys = ['all', 'lan', 'easytier', 'tailscale', 'manual'];
  const filters = filterKeys.map((filter) => ({ ...createElement(), dataset: { filter } }));
  const logSourceKeys = ['all', 'desktop', 'player', 'tsnet', 'easytier', 'sunshine'];
  const logSourceButtons = logSourceKeys.map((logSource) => ({ ...createElement(), dataset: { logSource } }));
  const goButtons = ['host', 'devices'].map((go) => ({ ...createElement(), dataset: { go } }));
  const staticLabel = { ...createElement(), dataset: { i18n: 'appSettings' } };
  const tipBadge = { ...createElement(), dataset: { i18nTip: 'clientRemoteBitrateTip' } };
  const source = fs.readFileSync(path.join(__dirname, 'app.js'), 'utf8');
  const document = {
    documentElement: createElement(),
    getElementById: (id) => markup.includes(`id="${id}"`) ? element(id) : null,
    createElement,
    querySelectorAll(selector) {
      if (selector === '[data-page]') return nav;
      if (selector === '[data-panel]') return sections;
      if (selector === '[data-host-tab]') return hostTabButtons;
      if (selector === '[data-host-panel]') return hostSubPanels;
      if (selector === '[data-filter]') return filters;
      if (selector === '[data-log-source]') return logSourceButtons;
      if (selector === '[data-go]') return goButtons;
      if (selector === '[data-i18n]') return [staticLabel];
      if (selector === '[data-i18n-tip]') return [tipBadge];
      return [];
    }
  };
  const window = {
    sideLantern: bridge,
    addEventListener() {},
    screen: { width: 1512, height: 982 },
    devicePixelRatio: 2,
    ...windowOverrides
  };
  const translator = path.join(__dirname, 'i18n.js');
  const context = vm.createContext({ document, window });
  if (fs.existsSync(translator)) vm.runInContext(fs.readFileSync(translator, 'utf8'), context);
  vm.runInContext(source, context);
  return {
    element,
    document,
    nav,
    sections,
    hostTabButtons,
    hostSubPanels,
    filters,
    logSourceButtons,
    goButtons,
    staticLabel,
    tipBadge,
    publish: (state) => update(state)
  };
}

const getState = (overrides = {}) => ({
  phase: 'running',
  allowRemoteControl: true,
  migratedFromLegacyHost: false,
  error: null,
  hostname: 'Lantern',
  localDeviceName: 'MacBook Pro',
  address: '192.168.1.42:48989',
  devices: [],
  pairings: [],
  sessions: null,
  remoteDevices: [],
  recentHostId: null,
  player: { available: false, phase: 'idle', stats: null },
  clientSettings: {
    resolution: '2560x1440',
    fps: 60,
    bitrateKbps: 20000,
    codec: 'auto',
    hdr: false,
    displayMode: 'primary',
    captureSystemKeys: false,
    clipboardSync: true,
    micMode: 'auto',
    mouseMode: 'relative',
    windowMode: 'windowed',
    hostAudio: false
  },
  settings: {
    encoder: 'auto',
    encodingQualityPreset: 'auto',
    maxBitrateMbps: 0,
    hevc: 'auto',
    av1: 'auto',
    audio: true,
    adaptiveStreaming: true,
    clipboardSync: true,
    micForwarding: true
  },
  preferences: { theme: 'system', launchAtLogin: false, language: 'zh-CN' },
  display: { available: false },
  version: '0.1.0',
  legacyPairing: false,
  ...overrides
});

const nextTurn = () => new Promise((resolve) => setImmediate(resolve));
const submit = { preventDefault() {} };

test('the workspace header leaves window actions to the native chrome', () => {
  const header = markup.match(/<header class="workspace-bar">([\s\S]*?)<\/header>/)[1];
  assert.doesNotMatch(header, /最小化到托盘|退出/);
});

test('opens the streaming apps sub-tab under This Host and saves an edited application', async () => {
  const writes = [];
  let apps = [{ index: 0, revision: 'existing', name: 'Desktop', command: '', workingDirectory: '', imagePath: '' }];
  let reads = 0;
  const renderer = mount(getState(), undefined, undefined, {
    async getApplications() {
      reads++;
      return apps;
    },
    async saveApplication(changes) {
      writes.push(changes);
      apps = [{ ...changes }];
    }
  });
  await nextTurn();
  assert.equal(reads, 0);
  renderer.nav.find(button => button.dataset.page === 'host').handlers.get('click')();
  renderer.hostTabButtons.find(button => button.dataset.hostTab === 'apps').handlers.get('click')();
  await nextTurn();
  assert.equal(reads, 1);
  assert.equal(renderer.sections.find(panel => panel.dataset.panel === 'host').hidden, false);
  assert.equal(renderer.hostSubPanels.find(panel => panel.dataset.hostPanel === 'apps').hidden, false);
  const [row] = renderer.element('stream-app-list').children;
  row.children[1].children[0].handlers.get('click')();
  assert.equal(renderer.element('stream-app-dialog').open, true);
  renderer.element('stream-app-name').value = 'Living room';
  await renderer.element('stream-app-form').handlers.get('submit')(submit);
  assert.equal(renderer.element('stream-app-dialog').open, false);
  assert.equal(writes[0].name, 'Living room');
  assert.equal(writes[0].revision, 'existing');
  assert.equal(reads, 2);
});

test('legacy PIN flows stay manual and pass a null request ID', async () => {
  const state = getState({ legacyPairing: true });
  const approvals = [];
  const renderer = mount(state, async (value) => {
    approvals.push({ ...value });
    return state;
  });
  await nextTurn();
  assert.equal(renderer.element('legacy-pair').hidden, false);
  assert.equal(renderer.element('pairings').hidden, true);
  renderer.element('legacy-pair').handlers.get('click')();
  renderer.element('pair-name').value = 'Tablet';
  renderer.element('pair-pin').value = '0123';
  await renderer.element('pin-form').handlers.get('submit')(submit);
  assert.deepEqual(approvals, [{ id: null, pin: '0123', name: 'Tablet' }]);
  assert.match(renderer.element('session-empty').textContent, /无法读取当前连接/);
});

test('rendering a state push preserves host encoding settings edits', async () => {
  const state = getState();
  const renderer = mount(state);
  await nextTurn();
  const fields = renderer.element('stream-form').elements;
  assert.equal(fields.maxBitrateMbps.value, 0);
  fields.maxBitrateMbps.value = '25';
  renderer.element('stream-form').handlers.get('input')();
  renderer.publish(getState({ devices: [{ id: 'a', name: 'Tablet', enabled: true }] }));
  assert.equal(fields.maxBitrateMbps.value, '25');
  assert.equal(renderer.element('device-count').textContent, '1');
});

test('changing language immediately translates the existing page and preserves dirty values', async () => {
  const initial = getState();
  const calls = [];
  let persist;
  const saved = new Promise((resolve) => { persist = resolve; });
  const renderer = mount(initial, undefined, async (value) => {
    calls.push({ ...value });
    await saved;
    return getState({ preferences: { ...initial.preferences, language: value.language } });
  });
  await nextTurn();
  assert.equal(renderer.element('language').value, 'zh-CN');
  renderer.nav.find(button => button.dataset.page === 'host').handlers.get('click')();
  renderer.hostTabButtons.find(button => button.dataset.hostTab === 'settings').handlers.get('click')();
  const fields = renderer.element('stream-form').elements;
  fields.maxBitrateMbps.value = '35';
  renderer.element('stream-form').handlers.get('input')();
  renderer.element('open-preferences').handlers.get('click')();
  renderer.element('language').value = 'en';
  const change = renderer.element('language').handlers.get('change')();
  assert.equal(renderer.document.documentElement.lang, 'en');
  assert.equal(renderer.element('breadcrumb').textContent, 'Host settings / Engine settings');
  assert.equal(renderer.staticLabel.textContent, 'App settings');
  assert.equal(renderer.element('host-phase').textContent, 'Service running');
  assert.equal(renderer.hostSubPanels.find(panel => panel.dataset.hostPanel === 'settings').hidden, false);
  assert.equal(renderer.element('preferences-dialog').open, true);
  assert.equal(fields.maxBitrateMbps.value, '35');
  assert.deepEqual(JSON.parse(JSON.stringify(calls)), [{ theme: 'system', launchAtLogin: false, pairingPopupEnabled: true, language: 'en' }]);
  persist();
  await change;
  assert.equal(renderer.element('language').value, 'en');
});

test('an open pairing dialog translates on a locale push without changing the device or PIN', async () => {
  const renderer = mount(getState({ legacyPairing: true }));
  await nextTurn();
  renderer.element('legacy-pair').handlers.get('click')();
  renderer.element('pair-name').value = '客厅电视';
  renderer.element('pair-pin').value = '12';
  await renderer.element('pin-form').handlers.get('submit')(submit);
  renderer.publish(getState({ preferences: { language: 'en' } }));
  assert.match(renderer.element('pair-detail').textContent, /client/);
  assert.match(renderer.element('pair-feedback').textContent, /four-digit PIN/);
  assert.equal(renderer.element('pair-dialog').open, true);
  assert.equal(renderer.element('pair-name').value, '客厅电视');
  assert.equal(renderer.element('pair-pin').value, '12');
});

test('every translatable HTML key resolves in supported locales', () => {
  const { translate } = require('./i18n.js');
  for (const [, key] of markup.matchAll(/data-i18n(?:-(?:label|placeholder|tip))?="([^"]+)"/g)) {
    assert.notEqual(translate('en', key), key, `Missing en translation for ${key}`);
    assert.notEqual(translate('zh-CN', key), key, `Missing zh-CN translation for ${key}`);
  }
  assert.equal(translate('not-supported', 'appSettings'), 'App settings');
});

test('renders macOS permission card, collapses when ready, and supports guide dialog actions', async () => {
  const requested = [];
  const openedSettings = [];
  const actions = [];
  const state = getState({
    platform: 'darwin',
    preferences: { language: 'zh-CN', permissionGuide: { step: 4, complete: true } },
    macAppPath: '/Users/example/Downloads/macos-e2e/SideLantern.app',
    permissions: [
      { id: 'screen_recording', status: 'denied', required: true, verifiable: true, requestable: true },
      { id: 'input', status: 'restart_required', required: true, verifiable: true, requestable: true },
      { id: 'system_audio', status: 'on_use', required: true, verifiable: false, requestable: true },
      { id: 'local_network', status: 'on_use', required: true, verifiable: false, requestable: true },
    ],
  });
  const renderer = mount(state, undefined, undefined, {
    async requestPermission(id) {
      requested.push(id);
      return state;
    },
    async openPermissionSettings(id) {
      openedSettings.push(id);
      return state;
    },
    startAppDrag() {
      actions.push('drag');
    },
    async revealAppInFinder() {
      actions.push('reveal');
      return true;
    },
    async restartHost() {
      actions.push('restart');
      return state;
    }
  });
  await nextTurn();
  assert.equal(renderer.element('permissions-card').hidden, false);
  assert.equal(renderer.element('permissions-card').dataset.ready, undefined);
  assert.equal(renderer.element('permission-missing-count').hidden, false);
  assert.equal(renderer.element('permission-missing-count').textContent, '2');
  assert.equal(renderer.element('permission-card-restart').hidden, false);
  assert.equal(renderer.element('permission-guide-dialog').open, undefined);
  assert.equal(renderer.element('permission-app-path').hidden, false);
  assert.equal(renderer.element('permission-app-path').textContent, state.macAppPath);
  assert.equal(renderer.element('restart-engine-permissions').hidden, false);

  renderer.element('permission-guide-open').handlers.get('click')();
  assert.equal(renderer.element('permission-guide-dialog').open, true);
  assert.equal(renderer.element('permission-guide-list').children.length, 2);
  assert.equal(renderer.element('permission-guide-optional').hidden, false);

  renderer.element('permission-drag-tile').handlers.get('dragstart')({ preventDefault() {} });
  renderer.element('reveal-app-finder').handlers.get('click')();
  renderer.element('restart-engine-permissions').handlers.get('click')();
  await nextTurn();
  assert.deepEqual(actions, ['drag', 'reveal', 'restart']);

  const items = renderer.element('permissions-list').children;
  assert.equal(items.length, 3);
  await items[0].children[1].handlers.get('click')();
  await nextTurn();
  assert.deepEqual(requested, ['screen_recording']);
  const updatedItems = renderer.element('permissions-list').children;
  await updatedItems[0].children[1].handlers.get('click')();
  await nextTurn();
  assert.deepEqual(openedSettings, ['screen_recording']);

  await updatedItems[1].children[1].handlers.get('click')();
  await nextTurn();
  assert.equal(actions.filter(a => a === 'restart').length, 2);

  renderer.publish(getState({
    platform: 'darwin',
    permissions: [
      { id: 'screen_recording', status: 'granted', required: true, verifiable: true, requestable: true },
      { id: 'input', status: 'granted', required: true, verifiable: true, requestable: true },
      { id: 'system_audio', status: 'on_use', required: true, verifiable: false, requestable: true },
    ]
  }));
  assert.equal(renderer.element('permission-guide-dialog').open, false);
  assert.equal(renderer.element('permissions-card').dataset.ready, 'true');
  assert.equal(renderer.element('permission-missing-count').hidden, true);
  assert.equal(renderer.element('permission-ready-summary').hidden, false);
  assert.equal(renderer.element('permissions-list').hidden, true);
});

test('auto-opens permission guide dialog once on first run when core permissions are missing and skips when already granted', async () => {
  const permissions = [
    { id: 'screen_recording', status: 'denied', required: true, verifiable: true, requestable: true },
    { id: 'input', status: 'granted', required: true, verifiable: true, requestable: true },
    { id: 'local_network', status: 'on_use', required: true, verifiable: false, requestable: true }
  ];
  let state = getState({ platform: 'darwin', permissions, preferences: { language: 'zh-CN' } });
  const requested = [];
  const opened = [];
  const launch = () => mount(state, undefined, undefined, {
    async requestPermission(id) { requested.push(id); return state; },
    async openPermissionSettings(id) { opened.push(id); return state; },
    async setPreferences(patch) {
      state = { ...state, preferences: { ...state.preferences, ...patch } };
      return state;
    }
  });

  let renderer = launch();
  await nextTurn();
  assert.equal(renderer.element('permission-guide-dialog').open, true);
  const coreCards = renderer.element('permission-guide-list').children;
  assert.equal(coreCards.length, 2);
  assert.equal(coreCards[0].children.length, 2);
  assert.equal(coreCards[1].children.length, 1);
  await coreCards[0].children[1].handlers.get('click')();
  await nextTurn();
  assert.deepEqual(requested, ['screen_recording']);

  const optionalCards = renderer.element('permission-guide-optional-list').children;
  assert.equal(optionalCards.length, 1);
  await optionalCards[0].children[1].handlers.get('click')();
  await nextTurn();
  assert.deepEqual(opened, ['local_network']);

  renderer.element('permission-guide-close').handlers.get('click')();
  await nextTurn();
  assert.equal(renderer.element('permission-guide-dialog').open, false);
  assert.deepEqual({ ...state.preferences.permissionGuide }, { step: 4, complete: true });

  renderer = launch();
  await nextTurn();
  assert.equal(renderer.element('permission-guide-dialog').open, undefined);

  let readyState = getState({
    platform: 'darwin',
    permissions: [
      { id: 'screen_recording', status: 'granted', required: true, verifiable: true, requestable: true },
      { id: 'input', status: 'granted', required: true, verifiable: true, requestable: true }
    ],
    preferences: { language: 'zh-CN' }
  });
  const readyRenderer = mount(readyState, undefined, undefined, {
    async setPreferences(patch) {
      readyState = { ...readyState, preferences: { ...readyState.preferences, ...patch } };
      return readyState;
    }
  });
  await nextTurn();
  assert.equal(readyRenderer.element('permission-guide-dialog').open, undefined);
  assert.equal(readyRenderer.element('permissions-card').dataset.ready, 'true');
  assert.deepEqual({ ...readyState.preferences.permissionGuide }, { step: 4, complete: true });
});

test('toggles encoder options and login label for macOS vs Windows', async () => {
  const options = ['auto', 'videotoolbox', 'nvenc', 'quicksync', 'amdvce', 'software'].map(value => ({ value, hidden: false }));
  const renderer = mount(getState({ platform: 'darwin' }));
  renderer.element('stream-form').elements.encoder.options = options;
  await nextTurn();
  assert.equal(options.find(o => o.value === 'videotoolbox').hidden, false);
  assert.equal(options.find(o => o.value === 'nvenc').hidden, true);
  assert.equal(renderer.element('launch-login-label').dataset.i18n, 'launchAtLoginMac');
  assert.match(renderer.element('launch-login-label').textContent, /macOS/);

  renderer.publish(getState({ platform: 'win32' }));
  assert.equal(options.find(o => o.value === 'videotoolbox').hidden, true);
  assert.equal(options.find(o => o.value === 'nvenc').hidden, false);
  assert.equal(renderer.element('launch-login-label').dataset.i18n, 'launchAtLogin');
  assert.match(renderer.element('launch-login-label').textContent, /Windows/);
});

test('controls a controllable macOS virtual display and applies mode changes', async () => {
  const calls = [];
  const modes = [
    { width: 1920, height: 1080, refreshRate: 60 },
    { width: 2560, height: 1440, refreshRate: 120 },
  ];
  const state = getState({
    platform: 'darwin',
    display: {
      available: true,
      controllable: true,
      detected: true,
      enabled: true,
      outputId: 'macos-virtual-sidelantern',
      modes,
      outputs: [{ mode: modes[0], modes }],
      reason: 'SideLantern 虚拟副屏已启用，可在串流设置或支持无线副屏的客户端中选择。',
    },
  });
  const renderer = mount(state, undefined, undefined, {
    async applyVirtualDisplay(payload) {
      calls.push(payload);
      return state;
    }
  });
  await nextTurn();
  assert.equal(renderer.element('display-controls').hidden, false);
  assert.equal(renderer.element('display-mode-row').hidden, false);
  assert.equal(renderer.element('display-mode-select').children.length, 2);
  assert.equal(renderer.element('display-mode-select').value, '1920x1080@60');
  assert.equal(renderer.element('display-sync-row').hidden, true);

  renderer.element('display-mode-select').value = '2560x1440@120';
  renderer.element('display-mode-apply').handlers.get('click')();
  await nextTurn();
  renderer.element('display-toggle').handlers.get('click')();
  await nextTurn();
  assert.deepEqual(JSON.parse(JSON.stringify(calls)), [
    { enabled: true, width: 2560, height: 1440, refreshRate: 120 },
    { enabled: false },
  ]);
});

test('controls a controllable Windows virtual display, handles empty modes when disabled, and translates Windows reasons', async () => {
  const calls = [];
  const winId = '{5eb52002-659f-5729-bdd8-9cdc4efd1bf5}';
  const modes = [
    { width: 1920, height: 1080, refreshRate: 60 },
    { width: 2560, height: 1600, refreshRate: 120 },
  ];
  const readyState = getState({
    platform: 'win32',
    preferences: { theme: 'system', launchAtLogin: false, language: 'en' },
    display: {
      available: true,
      controllable: true,
      detected: true,
      enabled: false,
      modes: [],
      outputs: [],
      reason: 'Windows 虚拟显示器已就绪，可在此手动启用，或由支持无线副屏的客户端按需自动启用。',
    },
  });
  let currentState = readyState;
  const renderer = mount(readyState, undefined, undefined, {
    async applyVirtualDisplay(payload) {
      calls.push(payload);
      return currentState;
    }
  });
  await nextTurn();
  assert.equal(renderer.element('display-controls').hidden, false);
  assert.equal(renderer.element('display-mode-row').hidden, true);
  assert.equal(renderer.element('display-toggle').textContent, 'Enable virtual display');
  assert.match(renderer.element('display-reason').textContent, /Windows virtual display is ready/);

  renderer.element('display-toggle').handlers.get('click')();
  await nextTurn();

  currentState = getState({
    platform: 'win32',
    preferences: { theme: 'system', launchAtLogin: false, language: 'en' },
    display: {
      available: true,
      controllable: true,
      detected: true,
      enabled: true,
      outputId: winId,
      modes,
      outputs: [{ windowsName: String.raw`\\.\DISPLAY2`, mode: modes[0], modes, outputId: winId }],
      reason: 'SideLantern 虚拟副屏已启用，可在串流设置或支持无线副屏的客户端中选择。',
    },
  });
  renderer.publish(currentState);
  assert.equal(renderer.element('display-controls').hidden, false);
  assert.equal(renderer.element('display-mode-row').hidden, false);
  assert.equal(renderer.element('display-toggle').textContent, 'Disable virtual display');
  assert.equal(renderer.element('display-mode-select').value, '1920x1080@60');

  renderer.element('display-mode-select').value = '2560x1600@120';
  renderer.element('display-mode-apply').handlers.get('click')();
  await nextTurn();
  renderer.element('display-toggle').handlers.get('click')();
  await nextTurn();

  assert.deepEqual(JSON.parse(JSON.stringify(calls)), [
    { enabled: true },
    { enabled: true, width: 2560, height: 1600, refreshRate: 120 },
    { enabled: false },
  ]);

  for (const [zhReason, enPattern] of [
    ['已检测到 MttVDD 虚拟显示驱动，启动服务后可在此启停和调整分辨率。', /Start the service/],
    ['检测到多个 MttVDD 虚拟显示器，请在 Windows 显示设置或驱动控制面板中管理。', /Multiple MttVDD/],
    ['虚拟显示器当前为主显示器或唯一活动屏幕，无法在此直接关闭。', /primary or only active display/],
    ['虚拟显示器当前处于复制/镜像模式，请在 Windows 显示设置中切换为扩展模式后再管理。', /mirrored with another display/],
  ]) {
    renderer.publish(getState({
      platform: 'win32',
      preferences: { theme: 'system', launchAtLogin: false, language: 'en' },
      display: {
        available: true,
        controllable: false,
        detected: true,
        enabled: false,
        modes: [],
        outputs: [],
        reason: zhReason,
      },
    }));
    assert.equal(renderer.element('display-controls').hidden, true);
    assert.match(renderer.element('display-reason').textContent, enPattern);
  }
});

test('toggles virtual display resolution sync independently when disabled or non-controllable', async () => {
  const calls = [];
  let syncResolution = true;
  const makeState = (language = 'en', controllable = false) => getState({
    platform: 'win32',
    preferences: { theme: 'system', launchAtLogin: false, language },
    display: {
      available: true,
      controllable,
      detected: true,
      enabled: false,
      syncResolution,
      modes: [],
      outputs: [],
      reason: 'Windows 虚拟显示器已就绪，可在此手动启用，或由支持无线副屏的客户端按需自动启用。',
    },
  });
  const renderer = mount(makeState('en', false), undefined, undefined, {
    async applyVirtualDisplay(payload) {
      calls.push(payload);
      if (typeof payload.syncResolution === 'boolean') syncResolution = payload.syncResolution;
      return makeState('en', false);
    },
  });
  await nextTurn();
  assert.equal(renderer.element('display-controls').hidden, false);
  assert.equal(renderer.element('display-power-row').hidden, true);
  assert.equal(renderer.element('display-sync-row').hidden, false);
  assert.equal(renderer.element('display-sync-switch').attributes.get('aria-checked'), 'true');

  renderer.element('display-sync-switch').handlers.get('click')();
  await nextTurn();
  assert.equal(renderer.element('display-sync-switch').attributes.get('aria-checked'), 'false');

  renderer.publish(makeState('zh-CN', true));
  assert.equal(renderer.element('display-power-row').hidden, false);
  renderer.element('display-sync-switch').handlers.get('click')();
  await nextTurn();
  assert.equal(renderer.element('display-sync-switch').attributes.get('aria-checked'), 'true');

  assert.deepEqual(JSON.parse(JSON.stringify(calls)), [
    { syncResolution: false },
    { syncResolution: true },
  ]);
});

test('renders macOS and Windows remote access cards and Tailscale summary controls', async () => {
  const calls = [];
  const base = getState({
    platform: 'darwin',
    remoteAccess: {
      available: true,
      enabled: true,
      phase: 'needs_login',
      ip: '',
      dnsName: '',
      displayAddress: '',
      connectionMode: '',
      error: null
    }
  });
  const renderer = mount(base, undefined, undefined, {
    async setRemoteAccessEnabled(enabled) {
      calls.push(['enable', enabled]);
      return base;
    },
    async loginRemoteAccess() {
      calls.push(['login']);
      return base;
    },
    async copyText(text) {
      calls.push(['copy', text]);
      return true;
    },
    async logoutRemoteAccess() {
      calls.push(['logout']);
      return base;
    }
  });
  await nextTurn();
  assert.equal(renderer.element('remote-access-card').hidden, false);
  assert.equal(renderer.element('remote-access-login').hidden, false);
  assert.equal(renderer.element('tailscale-summary-login').hidden, false);
  assert.equal(renderer.element('remote-access-copy').hidden, true);
  assert.equal(renderer.element('host-remote-address').hidden, true);

  renderer.element('remote-access-login').handlers.get('click')();
  await nextTurn();
  renderer.element('remote-access-toggle').handlers.get('click')();
  await nextTurn();

  const connected = getState({
    platform: 'win32',
    remoteAccess: {
      available: true,
      enabled: true,
      phase: 'running',
      ip: '100.64.0.12',
      dnsName: 'win-host.tailnet.ts.net',
      displayAddress: '100.64.0.12',
      connectionMode: 'direct',
      error: null
    }
  });
  renderer.publish(connected);
  assert.equal(renderer.element('host-remote-address').hidden, false);
  assert.equal(renderer.element('remote-address-value').textContent, '100.64.0.12');
  assert.equal(renderer.element('remote-access-copy').hidden, false);
  assert.equal(renderer.element('tailscale-summary-copy').hidden, false);
  assert.equal(renderer.element('tailscale-summary-logout').hidden, false);

  renderer.element('remote-access-copy').handlers.get('click')();
  await nextTurn();
  assert.deepEqual(calls, [['login'], ['enable', false], ['copy', '100.64.0.12']]);
});

test('dual-role remote devices dashboard supports filtering, adding custom-port host, pairing, launching, and toggling allowRemoteControl', async () => {
  const calls = [];
  const base = getState({
    phase: 'stopped',
    allowRemoteControl: false,
    remoteAccess: { available: true, enabled: true, phase: 'running', ip: '100.64.0.10', dnsName: 'mac.ts.net' },
    recentHostId: 'host:1',
    remoteDevices: [
      { id: 'host:1', name: 'STUDIO-PC', address: '192.168.1.28', port: 47989, route: 'lan', platform: 'windows', paired: true, online: true },
      { id: 'ts:100.64.0.27:47989', name: 'Mac mini', address: '100.64.0.27', port: 47989, route: 'tailscale', platform: 'macos', paired: false, online: true, connectionMode: 'direct' }
    ]
  });

  const renderer = mount(base, undefined, undefined, {
    async setAllowRemoteControl(enabled) {
      calls.push(['allowRemoteControl', enabled]);
      return { ...base, allowRemoteControl: enabled, phase: enabled ? 'running' : 'stopped' };
    },
    async addRemoteHost(payload) {
      calls.push(['addRemoteHost', payload]);
      return base;
    },
    async pairRemoteHost(payload) {
      calls.push(['pairRemoteHost', payload]);
      return base;
    },
    async getRemoteHostDetails(hostId) {
      calls.push(['getRemoteHostDetails', hostId]);
      return {
        apps: [{ id: 100, title: 'Desktop' }],
        streamModes: { supported: false, modes: [{ id: 'primary', available: true }] }
      };
    },
    async startRemoteStream(payload) {
      calls.push(['startRemoteStream', payload]);
      return { ...base, player: { available: true, phase: 'streaming', hostName: 'STUDIO-PC', appTitle: 'Desktop', stats: { width: 2560, height: 1440, decodedFps: 60, rttMs: 4 } } };
    },
    async setClientStreamSettings(patch) {
      calls.push(['setClientStreamSettings', patch]);
      return { ...base, clientSettings: { ...base.clientSettings, ...patch } };
    }
  });
  await nextTurn();

  // Default page is Remote Devices
  assert.equal(renderer.sections.find(p => p.dataset.panel === 'devices').hidden, false);
  assert.equal(renderer.element('recent-name').textContent, 'STUDIO-PC');
  assert.equal(renderer.element('remote-device-list').children.length, 2);
  assert.equal(renderer.element('summary-host-switch').attributes.get('aria-checked'), 'false');
  assert.equal(renderer.element('summary-tray-note').hidden, true);

  // Filter by Tailscale
  renderer.filters.find(f => f.dataset.filter === 'tailscale').handlers.get('click')();
  assert.equal(renderer.element('remote-device-list').children.length, 1);

  // Toggle allowRemoteControl ON
  renderer.element('summary-host-switch').handlers.get('click')();
  await nextTurn();
  assert.deepEqual(calls[0], ['allowRemoteControl', true]);
  assert.equal(renderer.element('summary-tray-note').hidden, false);

  // Add manual device with custom port
  renderer.element('add-device').handlers.get('click')();
  assert.equal(renderer.element('add-device-dialog').open, true);
  renderer.element('add-device-name').value = 'Office PC';
  renderer.element('add-device-address').value = '10.0.0.88';
  renderer.element('add-device-port').value = '48989';
  await renderer.element('add-device-form').handlers.get('submit')(submit);
  assert.equal(renderer.element('add-device-dialog').open, false);
  assert.deepEqual(JSON.parse(JSON.stringify(calls[1])), ['addRemoteHost', { name: 'Office PC', address: '10.0.0.88', port: 48989 }]);

  // Open Apps & Display dialog on recent host -> upstream Sunshine fallback note shown
  renderer.element('recent-apps').handlers.get('click')();
  await nextTurn();
  assert.equal(renderer.element('launch-stream-dialog').open, true);
  assert.equal(renderer.element('launch-stream-mode-note').hidden, false);

  // Launch stream from recent hero button -> player banner visible
  renderer.element('recent-connect').handlers.get('click')();
  await nextTurn();
  assert.equal(renderer.element('player-banner').hidden, false);
  assert.match(renderer.element('player-stats').textContent, /2560×1440/);

  // Update client settings independently from host settings
  const cf = renderer.element('client-settings-form').elements;
  cf.resolution.value = '3840x2160';
  cf.fps.value = '120';
  cf.bitrateMbps.value = '40';
  cf.codec.value = 'hevc';
  cf.hdr.checked = true;
  cf.displayMode.value = 'extend';
  cf.captureSystemKeys.checked = true;
  cf.clipboardSync.checked = false;
  cf.micMode.value = 'manual';
  cf.showStatsOverlay.checked = true;
  cf.mouseMode.value = 'absolute';
  cf.windowMode.value = 'fullscreen';
  cf.hostAudio.checked = false;
  await renderer.element('client-settings-form').handlers.get('change')();
  const lastCall = calls.at(-1);
  assert.equal(lastCall[0], 'setClientStreamSettings');
  assert.equal(lastCall[1].resolution, '3840x2160');
  assert.equal(lastCall[1].bitrateKbps, 40000);
  assert.equal(lastCall[1].hdr, true);
  assert.equal(lastCall[1].captureSystemKeys, true);
  assert.equal(lastCall[1].clipboardSync, false);
  assert.equal(lastCall[1].micMode, 'manual');
  assert.equal(lastCall[1].showStatsOverlay, true);
});

test('remote device unpair, async player.error surfacing, and host unpair error handling', async () => {
  const calls = [];
  const base = getState({
    phase: 'running',
    allowRemoteControl: true,
    devices: [{ id: 'client-1', name: 'Moonlight Pad', enabled: true }],
    remoteDevices: [
      { id: 'host:1', name: 'STUDIO-PC', address: '192.168.1.28', port: 47989, route: 'lan', platform: 'windows', paired: true, online: true }
    ]
  });

  const renderer = mount(base, undefined, undefined, {
    async unpairRemoteHost(id) {
      calls.push(['unpairRemoteHost', id]);
      return {
        ...base,
        remoteDevices: base.remoteDevices.map(d => d.id === id ? { ...d, paired: false } : d)
      };
    },
    async unpair(id) {
      calls.push(['unpair', id]);
      throw new Error('Failed to unpair client');
    }
  });
  await nextTurn();

  // Paired remote device moves Unpair into the ··· overflow menu that confirms and invokes api.unpairRemoteHost
  const remoteRow = renderer.element('remote-device-list').children[0];
  const remoteActions = remoteRow.children[3];
  const collectButtons = (node) => [
    ...(node?.handlers?.has('click') ? [node] : []),
    ...((node?.children || []).flatMap(collectButtons))
  ];
  const unpairRemoteBtn = collectButtons(remoteActions).find(b => /unpair|解除配对/i.test(b.textContent));
  assert.ok(unpairRemoteBtn, 'expected Unpair button inside remote host row actions/overflow menu');
  unpairRemoteBtn.handlers.get('click')();
  assert.equal(renderer.element('confirm-dialog').open, true);
  renderer.element('confirm-action').handlers.get('click')();
  await nextTurn();
  assert.deepEqual(calls[0], ['unpairRemoteHost', 'host:1']);

  // Asynchronous player.phase === 'error' surfaces player.error in the action notice
  renderer.publish({
    ...base,
    player: { available: true, phase: 'error', error: 'RTSP handshake failed (error -1)' }
  });
  assert.equal(renderer.element('action-notice').hidden, false);
  assert.equal(renderer.element('action-message').textContent, 'RTSP handshake failed (error -1)');

  // Host paired client unpair is wrapped in run(...) so errors surface via showError
  const hostDeviceRow = renderer.element('devices').children[0];
  const hostUnpairBtn = hostDeviceRow.children.find(c => /unpair|解除配对/i.test(c.textContent));
  assert.ok(hostUnpairBtn);
  hostUnpairBtn.handlers.get('click')();
  assert.equal(renderer.element('confirm-dialog').open, true);
  renderer.element('confirm-action').handlers.get('click')();
  await nextTurn();
  assert.deepEqual(calls[1], ['unpair', 'client-1']);
  assert.equal(renderer.element('action-notice').hidden, false);
  assert.match(renderer.element('action-message').textContent, /Failed to unpair client/);
});

test('custom client resolution supports loading saved custom value, switching to custom, applying WxH, rejecting odd, and matching screen', async () => {
  const savedPatches = [];
  let current = getState({
    clientSettings: {
      resolution: '3024x1964',
      fps: 60,
      bitrateKbps: 20000,
      codec: 'auto',
      displayMode: 'primary',
      captureSystemKeys: false,
      showStatsOverlay: false,
      mouseMode: 'relative',
      windowMode: 'windowed',
      hostAudio: false
    }
  });

  const renderer = mount(current, undefined, undefined, {
    async setClientStreamSettings(patch) {
      savedPatches.push({ ...patch });
      current = { ...current, clientSettings: { ...current.clientSettings, ...patch } };
      return current;
    }
  }, {
    screen: { width: 1728, height: 1117 },
    devicePixelRatio: 2
  });
  await nextTurn();

  // Loaded saved custom resolution selects "custom" and populates W x H
  assert.equal(renderer.element('client-resolution').value, 'custom');
  assert.equal(renderer.element('client-resolution-custom').hidden, false);
  assert.equal(renderer.element('client-resolution-width').value, '3024');
  assert.equal(renderer.element('client-resolution-height').value, '1964');

  // Switch back to a preset resolution
  renderer.element('client-resolution').value = '2560x1440';
  await renderer.element('client-settings-form').handlers.get('change')({ target: renderer.element('client-resolution') });
  assert.equal(renderer.element('client-resolution-custom').hidden, true);
  assert.equal(savedPatches.at(-1).resolution, '2560x1440');

  // Switch to custom mode without triggering an invalid IPC save
  const countBeforeCustom = savedPatches.length;
  renderer.element('client-resolution').value = 'custom';
  await renderer.element('client-settings-form').handlers.get('change')({ target: renderer.element('client-resolution') });
  assert.equal(renderer.element('client-resolution-custom').hidden, false);
  assert.equal(savedPatches.length, countBeforeCustom);

  // Odd dimension shows error and does not call API
  renderer.element('client-resolution-width').value = '1921';
  renderer.element('client-resolution-height').value = '1080';
  renderer.element('client-resolution-apply').handlers.get('click')();
  await nextTurn();
  assert.equal(savedPatches.length, countBeforeCustom);
  assert.match(renderer.element('client-settings-feedback').textContent, /偶数/);

  // Valid custom resolution saves via Apply button
  renderer.element('client-resolution-width').value = '2880';
  renderer.element('client-resolution-height').value = '1800';
  renderer.element('client-resolution-apply').handlers.get('click')();
  await nextTurn();
  assert.equal(savedPatches.at(-1).resolution, '2880x1800');

  // "Match this screen" computes even physical screen dimensions (1728*2 x 1117*2 = 3456x2234) and saves
  renderer.element('client-resolution-match-screen').handlers.get('click')();
  await nextTurn();
  assert.equal(renderer.element('client-resolution-width').value, '3456');
  assert.equal(renderer.element('client-resolution-height').value, '2234');
  assert.equal(savedPatches.at(-1).resolution, '3456x2234');
});

test('in-app diagnostic log viewer loads, filters by source, copies, exports, and opens folder', async () => {
  const calls = [];
  const logBySource = {
    all: [
      { source: 'desktop', text: '[2026-04-20T12:00:00.000Z] startup' },
      { source: 'player', text: '[2026-04-20T12:00:01.000Z] [decoder] setup ok codec=hevc' }
    ],
    player: [
      { source: 'player', text: '[2026-04-20T12:00:01.000Z] [decoder] setup ok codec=hevc' }
    ],
    sunshine: []
  };

  const renderer = mount(getState(), undefined, undefined, {
    async getLogs(opts) {
      calls.push(['getLogs', opts]);
      return { entries: logBySource[opts.source] || [], sources: ['desktop', 'player', 'tsnet', 'sunshine'] };
    },
    async copyText(text) {
      calls.push(['copyText', text]);
      return true;
    },
    async exportLogs() {
      calls.push(['exportLogs']);
      return { canceled: false, filePath: '/tmp/SideLantern-diagnostics.txt' };
    },
    async openLogs() {
      calls.push(['openLogs']);
    }
  });
  await nextTurn();

  // Open logs dialog from View logs button
  renderer.element('view-logs').handlers.get('click')();
  await nextTurn();
  assert.equal(renderer.element('logs-dialog').open, true);
  assert.deepEqual(JSON.parse(JSON.stringify(calls[0])), ['getLogs', { source: 'all', maxLines: 200 }]);
  assert.match(renderer.element('logs-output').textContent, /\[desktop\].*startup/);
  assert.match(renderer.element('logs-output').textContent, /\[player\].*setup ok codec=hevc/);

  // Filter to player source
  renderer.logSourceButtons.find((b) => b.dataset.logSource === 'player').handlers.get('click')();
  await nextTurn();
  assert.deepEqual(JSON.parse(JSON.stringify(calls[1])), ['getLogs', { source: 'player', maxLines: 200 }]);
  assert.equal(renderer.element('logs-output').textContent, '[2026-04-20T12:00:01.000Z] [decoder] setup ok codec=hevc');

  // Copy logs
  await renderer.element('logs-copy').handlers.get('click')();
  assert.equal(calls[2][0], 'copyText');
  assert.match(calls[2][1], /setup ok codec=hevc/);
  assert.match(renderer.element('logs-feedback').textContent, /剪贴板/);

  // Export diagnostic report
  await renderer.element('logs-export').handlers.get('click')();
  assert.deepEqual(calls[3], ['exportLogs']);
  assert.match(renderer.element('logs-feedback').textContent, /已导出/);

  // Open folder
  await renderer.element('logs-open-folder').handlers.get('click')();
  assert.deepEqual(calls[4], ['openLogs']);

  // Empty source renders clean empty state
  renderer.logSourceButtons.find((b) => b.dataset.logSource === 'sunshine').handlers.get('click')();
  await nextTurn();
  assert.match(renderer.element('logs-output').textContent, /暂无日志/);
  assert.equal(renderer.element('logs-copy').disabled, true);
});

test('client settings supports separate LAN and remote Tailscale bitrates and hydrates tooltips', async () => {
  const saved = [];
  const state = getState({
    preferences: { language: 'zh-CN' },
    clientSettings: {
      resolution: '3840x2160',
      fps: 60,
      bitrateKbps: 100000,
      remoteBitrateKbps: 35000,
      codec: 'auto',
      hdr: true,
      displayMode: 'primary',
      captureSystemKeys: false,
      showStatsOverlay: true,
      mouseMode: 'absolute',
      windowMode: 'windowed',
      hostAudio: false
    }
  });
  const renderer = mount(state, undefined, undefined, {
    setClientStreamSettings: async (patch) => {
      saved.push(patch);
      state.clientSettings = { ...state.clientSettings, ...patch };
      return state;
    }
  });
  await nextTurn();

  assert.equal(renderer.element('client-bitrate').value, '100');
  assert.equal(renderer.element('client-remote-bitrate').value, '35');
  assert.match(renderer.tipBadge.attributes.get('data-tooltip'), /EasyTier/);
  assert.match(renderer.tipBadge.attributes.get('aria-label'), /EasyTier/);

  // Update remote bitrate and verify separate persistence
  renderer.element('client-remote-bitrate').value = '30';
  await renderer.element('client-settings-form').handlers.get('change')({
    target: renderer.element('client-remote-bitrate')
  });
  assert.equal(saved.length, 1);
  assert.equal(saved[0].bitrateKbps, 100000);
  assert.equal(saved[0].remoteBitrateKbps, 30000);
  assert.equal(renderer.element('client-settings-feedback').textContent, '客户端设置已保存。');

  // Switch locale to English and confirm both tooltip and saved feedback re-translate immediately
  renderer.publish(getState({ ...state, preferences: { language: 'en' } }));
  assert.match(renderer.tipBadge.attributes.get('data-tooltip'), /broadband upload/);
  assert.equal(renderer.element('client-settings-feedback').textContent, 'Client settings saved.');
});

test('renders Direct (IPv6), Direct (IPv4), and legacy Direct badges/summaries in zh-CN and en', async () => {
  const makeState = (language, directIpFamily) => getState({
    platform: 'darwin',
    preferences: { theme: 'system', launchAtLogin: false, language },
    recentHostId: 'ts:v6',
    remoteAccess: {
      available: true,
      enabled: true,
      phase: 'running',
      ip: '100.64.0.10',
      dnsName: 'mac-host.tailnet.ts.net',
      displayAddress: '100.64.0.10',
      connectionMode: 'direct',
      directIpFamily,
      error: null
    },
    remoteDevices: [
      { id: 'ts:v6', name: 'Home PC', address: '100.64.0.21', port: 47989, route: 'tailscale', platform: 'windows', paired: true, online: true, connectionMode: 'direct', directIpFamily: 'ipv6' },
      { id: 'ts:v4', name: 'Studio Mac', address: '100.64.0.22', port: 47989, route: 'tailscale', platform: 'macos', paired: false, online: true, connectionMode: 'direct', directIpFamily: 'ipv4' },
      { id: 'ts:legacy', name: 'Legacy Host', address: '100.64.0.23', port: 47989, route: 'tailscale', platform: 'windows', paired: false, online: true, connectionMode: 'direct' },
      { id: 'ts:offline', name: 'Offline Host', address: '100.64.0.24', port: 47989, route: 'tailscale', platform: 'windows', paired: false, online: false, connectionMode: 'direct', directIpFamily: 'ipv6' }
    ]
  });

  const renderer = mount(makeState('zh-CN', 'ipv6'));
  await nextTurn();

  const badgeTexts = () => renderer.element('remote-device-list').children.map((row) => row.children[2].textContent);

  // zh-CN: IPv6 summary + all remote device badges
  assert.equal(renderer.element('tailscale-summary-detail').textContent, '直连 (IPv6) · 100.64.0.10 (mac-host.tailnet.ts.net)');
  assert.equal(renderer.element('remote-access-detail').textContent, '直连 (IPv6) · 100.64.0.10 (mac-host.tailnet.ts.net)');
  assert.match(renderer.element('recent-meta').textContent, /直连 \(IPv6\)$/);
  assert.deepEqual(badgeTexts(), ['直连 (IPv6)', '直连 (IPv4)', '直连', 'Tailscale']);

  // zh-CN: IPv4 summary
  renderer.publish(makeState('zh-CN', 'ipv4'));
  assert.equal(renderer.element('tailscale-summary-detail').textContent, '直连 (IPv4) · 100.64.0.10 (mac-host.tailnet.ts.net)');
  assert.equal(renderer.element('remote-access-detail').textContent, '直连 (IPv4) · 100.64.0.10 (mac-host.tailnet.ts.net)');

  // zh-CN: absent/legacy fallback
  renderer.publish(makeState('zh-CN', ''));
  assert.equal(renderer.element('tailscale-summary-detail').textContent, '直连 · 100.64.0.10 (mac-host.tailnet.ts.net)');
  assert.equal(renderer.element('remote-access-detail').textContent, '直连 · 100.64.0.10 (mac-host.tailnet.ts.net)');

  // en: IPv6 summary + all remote device badges
  renderer.publish(makeState('en', 'ipv6'));
  assert.equal(renderer.element('tailscale-summary-detail').textContent, 'Direct (IPv6) · 100.64.0.10 (mac-host.tailnet.ts.net)');
  assert.equal(renderer.element('remote-access-detail').textContent, 'Direct (IPv6) · 100.64.0.10 (mac-host.tailnet.ts.net)');
  assert.match(renderer.element('recent-meta').textContent, /Direct \(IPv6\)$/);
  assert.deepEqual(badgeTexts(), ['Direct (IPv6)', 'Direct (IPv4)', 'Direct', 'Tailscale']);

  // en: IPv4 summary
  renderer.publish(makeState('en', 'ipv4'));
  assert.equal(renderer.element('tailscale-summary-detail').textContent, 'Direct (IPv4) · 100.64.0.10 (mac-host.tailnet.ts.net)');
  assert.equal(renderer.element('remote-access-detail').textContent, 'Direct (IPv4) · 100.64.0.10 (mac-host.tailnet.ts.net)');

  // en: absent/legacy fallback
  renderer.publish(makeState('en', undefined));
  assert.equal(renderer.element('tailscale-summary-detail').textContent, 'Direct · 100.64.0.10 (mac-host.tailnet.ts.net)');
  assert.equal(renderer.element('remote-access-detail').textContent, 'Direct · 100.64.0.10 (mac-host.tailnet.ts.net)');
});

test('host settings renders and saves encodingQualityPreset and adaptiveStreaming with localized descriptions', async () => {
  const saved = [];
  const base = getState({
    sessions: [],
    settings: {
      encoder: 'nvenc',
      encodingQualityPreset: 'balanced',
      maxBitrateMbps: 0,
      hevc: 'auto',
      av1: 'auto',
      audio: true,
      adaptiveStreaming: false,
      clipboardSync: false,
      micForwarding: false
    },
    platform: 'darwin',
    virtualMic: { supported: true, installed: false, bundled: true }
  });
  let installCalls = 0;
  let uninstallCalls = 0;
  const renderer = mount(base, undefined, undefined, {
    async saveSettings(payload) {
      saved.push({ ...payload });
      return { ...base, settings: { ...base.settings, ...payload } };
    },
    async installVirtualMic() {
      installCalls += 1;
      return {
        ...base,
        virtualMic: { supported: true, installed: true, bundled: true, needsReboot: installCalls === 2 }
      };
    },
    async uninstallVirtualMic() {
      uninstallCalls += 1;
      return {
        ...base,
        virtualMic: { supported: true, installed: false, bundled: true, needsReboot: uninstallCalls === 2 }
      };
    }
  });
  await nextTurn();

  const fields = renderer.element('stream-form').elements;
  assert.equal(fields.encodingQualityPreset.value, 'balanced');
  assert.equal(fields.adaptiveStreaming.checked, false);
  assert.equal(fields.clipboardSync.checked, false);
  assert.equal(fields.micForwarding.checked, false);
  assert.equal(renderer.element('host-virtual-mic-card').hidden, false);
  assert.equal(renderer.element('virtual-mic-row').hidden, false);
  assert.match(renderer.element('virtual-mic-badge').textContent, /未安装/);
  assert.match(renderer.element('virtual-mic-action').textContent, /安装虚拟麦克风/);

  await renderer.element('virtual-mic-action').handlers.get('click')();
  assert.equal(installCalls, 1);
  assert.match(renderer.element('virtual-mic-badge').textContent, /已安装/);
  assert.match(renderer.element('virtual-mic-action').textContent, /卸载虚拟麦克风/);
  assert.match(renderer.element('virtual-mic-feedback').textContent, /已安装.*CoreAudio/);

  await renderer.element('virtual-mic-action').handlers.get('click')();
  assert.equal(uninstallCalls, 1);
  assert.match(renderer.element('virtual-mic-badge').textContent, /未安装/);
  assert.match(renderer.element('virtual-mic-feedback').textContent, /已卸载 QLink 虚拟麦克风/);

  // Second install/uninstall simulates coreaudiod restart fallback requiring logout/reboot
  await renderer.element('virtual-mic-action').handlers.get('click')();
  assert.equal(installCalls, 2);
  assert.match(renderer.element('virtual-mic-feedback').textContent, /注销或重启 Mac/);

  await renderer.element('virtual-mic-action').handlers.get('click')();
  assert.equal(uninstallCalls, 2);
  assert.match(renderer.element('virtual-mic-feedback').textContent, /注销或重启 Mac/);
  assert.match(renderer.element('encoding-quality-preset-note').textContent, /兼顾低延迟/);
  assert.match(renderer.element('source-note').textContent, /串流结束后|下次连接/);

  // Changing preset updates description immediately and submits both new fields
  fields.encodingQualityPreset.value = 'high_quality';
  fields.adaptiveStreaming.checked = true;
  fields.clipboardSync.checked = true;
  fields.micForwarding.checked = true;
  renderer.element('stream-form').handlers.get('change')();
  assert.match(renderer.element('encoding-quality-preset-note').textContent, /低码率公网/);

  await renderer.element('stream-form').handlers.get('submit')(submit);
  await nextTurn();
  assert.equal(saved.length, 1);
  assert.equal(saved[0].encodingQualityPreset, 'high_quality');
  assert.equal(saved[0].adaptiveStreaming, true);
  assert.equal(saved[0].clipboardSync, true);
  assert.equal(saved[0].micForwarding, true);

  // Switching locale translates preset description to English
  renderer.publish(getState({
    preferences: { theme: 'system', launchAtLogin: false, language: 'en' },
    settings: { ...base.settings, encodingQualityPreset: 'low_latency', adaptiveStreaming: true }
  }));
  assert.equal(fields.encodingQualityPreset.value, 'low_latency');
  assert.match(renderer.element('encoding-quality-preset-note').textContent, /Lowest encoding overhead/);

  // Unsupported virtualMic hides the standalone card cleanly
  renderer.publish(getState({
    platform: 'linux',
    virtualMic: { platform: 'linux', supported: false }
  }));
  assert.equal(renderer.element('host-virtual-mic-card').hidden, true);
  assert.equal(renderer.element('virtual-mic-row').hidden, true);
});

test('renders Windows Steam-only virtual mic states (no Steam, needs driver + install, ready) in zh-CN and en', async () => {
  const base = getState({
    preferences: { theme: 'system', launchAtLogin: false, language: 'zh-CN' },
    platform: 'win32',
    virtualMic: {
      platform: 'win32',
      supported: true,
      steamInstalled: false,
      driverInfFound: false,
      endpointsReady: false,
      installed: false
    }
  });
  let installCalls = 0;
  const renderer = mount(base, undefined, undefined, {
    async installVirtualMic() {
      installCalls += 1;
      return {
        ...base,
        virtualMic: {
          platform: 'win32',
          supported: true,
          steamInstalled: true,
          driverInfFound: true,
          endpointsReady: true,
          installed: true,
          needsReboot: false
        }
      };
    }
  });
  await nextTurn();

  // State 1: Steam NOT installed -> clean non-error info prompt, no action button, no VB-Cable text
  assert.equal(renderer.element('host-virtual-mic-card').hidden, false);
  assert.equal(renderer.element('virtual-mic-row').hidden, false);
  assert.match(renderer.element('virtual-mic-badge').textContent, /暂不支持/);
  assert.equal(renderer.element('virtual-mic-badge').className, 'badge');
  assert.match(renderer.element('virtual-mic-help').textContent, /暂不支持.*仅支持已安装 Steam/);
  assert.doesNotMatch(renderer.element('virtual-mic-help').textContent, /VB-Cable/i);
  assert.equal(renderer.element('virtual-mic-action').hidden, true);
  assert.ok(!renderer.element('virtual-mic-feedback').textContent);

  // Switch to English in no-Steam state
  renderer.publish({
    ...base,
    preferences: { theme: 'system', launchAtLogin: false, language: 'en' }
  });
  assert.match(renderer.element('virtual-mic-badge').textContent, /Unsupported/);
  assert.match(renderer.element('virtual-mic-help').textContent, /requires Steam to be installed/);
  assert.doesNotMatch(renderer.element('virtual-mic-help').textContent, /VB-Cable/i);

  // State 2: Steam installed, driver not yet registered -> shows install action
  const needsDriverState = {
    ...base,
    virtualMic: {
      platform: 'win32',
      supported: true,
      steamInstalled: true,
      driverInfFound: true,
      endpointsReady: false,
      installed: false
    }
  };
  renderer.publish(needsDriverState);
  assert.match(renderer.element('virtual-mic-badge').textContent, /驱动未注册/);
  assert.equal(renderer.element('virtual-mic-action').hidden, false);
  assert.match(renderer.element('virtual-mic-action').textContent, /安装 Steam 虚拟麦克风/);

  // Click install -> transitions to State 3: Steam virtual mic ready (green badge ok)
  await renderer.element('virtual-mic-action').handlers.get('click')();
  assert.equal(installCalls, 1);
  assert.match(renderer.element('virtual-mic-badge').textContent, /Steam 虚拟麦克风已就绪/);
  assert.equal(renderer.element('virtual-mic-badge').className, 'badge ok');
  assert.equal(renderer.element('virtual-mic-action').hidden, true);
  assert.match(renderer.element('virtual-mic-feedback').textContent, /Steam 虚拟麦克风驱动已注册并就绪/);

  // English ready state
  renderer.publish({
    ...base,
    preferences: { theme: 'system', launchAtLogin: false, language: 'en' },
    virtualMic: {
      platform: 'win32',
      supported: true,
      steamInstalled: true,
      driverInfFound: true,
      endpointsReady: true,
      installed: true
    }
  });
  assert.match(renderer.element('virtual-mic-badge').textContent, /Steam Virtual Microphone ready/);
  assert.equal(renderer.element('virtual-mic-badge').className, 'badge ok');
});

test('triggers warmupRemoteDevices on Remote Devices view and surfaces non-blocking relay bitrate notice in zh-CN and en', async () => {
  let warmupCount = 0;
  const base = getState({
    preferences: { theme: 'system', launchAtLogin: false, language: 'zh-CN' },
    player: { available: true, phase: 'idle', stats: null, relayMode: false, relayBitrateCapped: false }
  });
  const renderer = mount(base, undefined, undefined, {
    async warmupRemoteDevices() {
      warmupCount++;
      return true;
    }
  });
  await nextTurn();
  assert.equal(warmupCount, 1);

  // Re-clicking already-active Remote Devices tab does not re-trigger warmup
  renderer.nav.find((button) => button.dataset.page === 'devices').handlers.get('click')();
  assert.equal(warmupCount, 1);

  // Navigating away and back to Remote Devices triggers warmup again
  renderer.nav.find((button) => button.dataset.page === 'host').handlers.get('click')();
  renderer.nav.find((button) => button.dataset.page === 'devices').handlers.get('click')();
  assert.equal(warmupCount, 2);

  // Publishing a streaming session with relayBitrateCapped surfaces non-blocking info notice and banner note
  renderer.publish({
    ...base,
    player: {
      available: true,
      phase: 'streaming',
      hostName: 'STUDIO-PC',
      appTitle: 'Desktop',
      stats: { width: 1920, height: 1080, decodedFps: 60, rttMs: 42 },
      relayMode: true,
      relayBitrateCapped: true
    }
  });
  assert.equal(renderer.element('action-notice').hidden, false);
  assert.equal(renderer.element('action-notice').className, 'notice notice-info');
  assert.match(renderer.element('action-message').textContent, /中继.*码率/);
  assert.equal(renderer.element('player-relay-note').hidden, false);
  assert.match(renderer.element('player-relay-note').textContent, /中继.*码率/);

  // Switching locale to en re-translates both notice and banner note
  renderer.publish({
    ...base,
    preferences: { theme: 'system', launchAtLogin: false, language: 'en' },
    player: {
      available: true,
      phase: 'streaming',
      hostName: 'STUDIO-PC',
      appTitle: 'Desktop',
      stats: { width: 1920, height: 1080, decodedFps: 60, rttMs: 42 },
      relayMode: true,
      relayBitrateCapped: true
    }
  });
  assert.match(renderer.element('action-message').textContent, /relay.*bitrate/i);
  assert.match(renderer.element('player-relay-note').textContent, /relay.*bitrate/i);

  // Stopping stream hides both relay banner note and stale top-level relay action notice
  renderer.publish({
    ...base,
    player: { available: true, phase: 'idle', stats: null, relayMode: false, relayBitrateCapped: false }
  });
  assert.equal(renderer.element('player-relay-note').hidden, true);
  assert.equal(renderer.element('action-notice').hidden, true);
  assert.equal(renderer.element('action-message').textContent, '');
});

test('host port settings supports coexistence presets, live range preview, active-stream guard, and startup port-conflict recovery', async () => {
  const portCalls = [];
  const conflictState = getState({
    phase: 'error',
    allowRemoteControl: true,
    hostPort: 47989,
    address: '192.168.1.42',
    error: '端口 47989/TCP 已被占用或无法使用（EADDRINUSE）。',
    portConflict: { port: 47989, protocol: 'TCP', basePort: 47989, systemCode: 'EADDRINUSE' },
    preferences: { theme: 'system', launchAtLogin: false, language: 'zh-CN' }
  });

  const renderer = mount(conflictState, undefined, undefined, {
    async setHostPort(nextPort) {
      portCalls.push(nextPort);
      return getState({
        phase: 'running',
        allowRemoteControl: true,
        hostPort: nextPort,
        address: nextPort === 47989 ? '192.168.1.42' : `192.168.1.42:${nextPort}`,
        portConflict: null,
        error: null,
        sessions: [],
        preferences: { theme: 'system', launchAtLogin: false, language: 'zh-CN', hostPort: nextPort }
      });
    }
  });
  await nextTurn();

  // Conflict banners are visible on both Devices host summary and This Host page
  assert.equal(renderer.element('summary-port-conflict').hidden, false);
  assert.equal(renderer.element('host-port-conflict').hidden, false);
  assert.match(renderer.element('host-port-conflict-title').textContent, /47989\/TCP/);
  assert.match(renderer.element('host-port-conflict-switch').textContent, /48989/);
  // Plain host-error is suppressed while structured conflict banner is visible
  assert.equal(renderer.element('host-error').hidden, true);

  // Host port input remains enabled even while host is in error state (outside disabled #stream-fields)
  assert.equal(renderer.element('stream-fields').disabled, true);
  assert.equal(renderer.element('host-port').disabled, false);
  assert.match(renderer.element('host-port-range').textContent, /47984–48010/);

  // Clicking "Change port in Settings" navigates to Host -> Settings and focuses #host-port
  let hostPortFocusCount = 0;
  renderer.element('host-port').focus = () => { hostPortFocusCount++; };
  renderer.element('host-port-conflict-settings').handlers.get('click')();
  assert.equal(renderer.sections.find((s) => s.dataset.panel === 'host').hidden, false);
  assert.equal(renderer.hostSubPanels.find((p) => p.dataset.hostPanel === 'settings').hidden, false);
  assert.equal(hostPortFocusCount, 1);

  // Clicking summary conflict shortcut from Devices page also navigates to Host -> Settings and focuses #host-port
  renderer.nav.find((b) => b.dataset.page === 'devices').handlers.get('click')();
  assert.equal(renderer.sections.find((s) => s.dataset.panel === 'devices').hidden, false);
  renderer.element('summary-port-conflict-settings').handlers.get('click')();
  assert.equal(renderer.sections.find((s) => s.dataset.panel === 'host').hidden, false);
  assert.equal(renderer.hostSubPanels.find((p) => p.dataset.hostPanel === 'settings').hidden, false);
  assert.equal(hostPortFocusCount, 2);

  // One-click coexistence preset updates input & live range preview
  renderer.element('host-port-preset').handlers.get('click')();
  assert.equal(renderer.element('host-port').value, '48989');
  assert.match(renderer.element('host-port-range').textContent, /48984–49010/);

  // Out-of-range input shows validation error and disables save
  renderer.element('host-port').value = '80';
  renderer.element('host-port').handlers.get('input')();
  assert.equal(renderer.element('host-port-save').disabled, true);
  assert.match(renderer.element('host-port-range').textContent, /1029.*65514/);

  // Reserved discovery-colliding ports (47959, 47980, 47985) are rejected with clear notice
  for (const reserved of ['47959', '47980', '47985']) {
    renderer.element('host-port').value = reserved;
    renderer.element('host-port').handlers.get('input')();
    assert.equal(renderer.element('host-port-save').disabled, true);
    assert.match(renderer.element('host-port-range').textContent, /47980/);
  }

  // One-click "Switch to 48989 & retry" recovers immediately
  renderer.element('host-port-conflict-switch').handlers.get('click')();
  await nextTurn();
  await nextTurn();
  assert.deepEqual(portCalls, [48989]);
  assert.equal(renderer.element('host-port-conflict').hidden, true);
  assert.equal(renderer.element('summary-port-conflict').hidden, true);
  assert.equal(renderer.element('host-port-badge').hidden, false);
  assert.match(renderer.element('host-port-badge').textContent, /48989/);
  assert.equal(renderer.element('address-value').textContent, '192.168.1.42:48989');

  // Active stream session disables host port editing and shows guard message
  renderer.publish(getState({
    phase: 'running',
    hostPort: 48989,
    address: '192.168.1.42:48989',
    sessions: [{ deviceId: 'dev-1', name: 'iPad' }],
    preferences: { theme: 'system', launchAtLogin: false, language: 'en', hostPort: 48989 }
  }));
  assert.equal(renderer.element('host-port').disabled, true);
  assert.equal(renderer.element('host-port-save').disabled, true);
  assert.match(renderer.element('host-port-feedback').textContent, /End active streams/i);
});

test('launch stream modal omits unavailable display modes, falls back preferred mode, and handles zero available modes', async () => {
  const host = { id: 'host-mac', name: 'MacBook-Pro', address: '192.168.1.50', paired: true, online: true, source: 'lan', lastConnectedAt: 100 };
  const base = getState({
    remoteDevices: [host],
    clientSettings: {
      width: 2560,
      height: 1440,
      fps: 60,
      bitrateKbps: 20000,
      codec: 'auto',
      hdr: false,
      audioMode: 'stereo',
      windowMode: 'windowed',
      displayMode: 'secondary',
      mouseMode: 'relative'
    }
  });

  let nextDetails = {
    apps: [{ id: 100, title: 'Desktop' }],
    streamModes: {
      supported: true,
      modes: [
        { id: 'primary', available: true, reason: '' },
        { id: 'secondary', available: false, reason: 'unsupported_platform' },
        { id: 'extend', available: true, reason: '' }
      ]
    }
  };

  const renderer = mount(base, undefined, undefined, {
    async getRemoteHostDetails() {
      return nextDetails;
    }
  });
  await nextTurn();

  // Case 1: macOS host where secondary is unavailable -> only primary and extend are rendered,
  // and preferredMode ('secondary') falls back to first available ('primary').
  renderer.element('recent-apps').handlers.get('click')();
  await nextTurn();
  const modeSelect = renderer.element('launch-stream-mode');
  const submitBtn = renderer.element('launch-stream-submit');
  assert.deepEqual(modeSelect.children.map(o => o.value), ['primary', 'extend']);
  assert.equal(modeSelect.value, 'primary');
  assert.equal(modeSelect.disabled, false);
  assert.equal(submitBtn.disabled, false);
  assert.equal(renderer.element('launch-stream-mode-note').hidden, true);

  // Case 2: preferredMode ('extend') is available -> selects 'extend'.
  renderer.publish({
    ...base,
    clientSettings: { ...base.clientSettings, displayMode: 'extend' }
  });
  renderer.element('recent-apps').handlers.get('click')();
  await nextTurn();
  assert.deepEqual(modeSelect.children.map(o => o.value), ['primary', 'extend']);
  assert.equal(modeSelect.value, 'extend');

  // Case 3: all modes unavailable -> empty disabled select, disabled submit, and clear status note.
  nextDetails = {
    apps: [{ id: 100, title: 'Desktop' }],
    streamModes: {
      supported: true,
      modes: [
        { id: 'primary', available: false, reason: 'primary_display_unavailable' },
        { id: 'secondary', available: false, reason: 'unsupported_platform' },
        { id: 'extend', available: false, reason: 'secondary_display_unavailable' }
      ]
    }
  };
  renderer.element('recent-apps').handlers.get('click')();
  await nextTurn();
  assert.deepEqual(modeSelect.children.map(o => o.value), []);
  assert.equal(modeSelect.value, '');
  assert.equal(modeSelect.disabled, true);
  assert.equal(submitBtn.disabled, true);
  assert.equal(renderer.element('launch-stream-mode-note').hidden, false);
  assert.match(renderer.element('launch-stream-mode-note').textContent, /没有可用的显示模式/);
});

test('host pairing UX shows nav badge, Tailscale source, reject action, prompt auto-open, and popup toggle', async () => {
  let promptListener = null;
  const savedPrefs = [];
  const cancelledIds = [];
  const pTs = {
    id: '0123456789abcdef0123456789abcdef',
    name: 'Remote iPad',
    address: '127.0.0.1',
    expiresInMs: 240000,
    viaOverlay: true,
    overlayProvider: 'tailscale'
  };
  let current = getState({
    phase: 'running',
    pairings: [pTs],
    preferences: { theme: 'system', launchAtLogin: false, language: 'zh-CN', pairingPopupEnabled: true }
  });

  const renderer = mount(
    current,
    undefined,
    async (patch) => {
      savedPrefs.push(patch);
      current = { ...current, preferences: { ...current.preferences, ...patch } };
      return current;
    },
    {
      cancelPairing: async (id) => {
        cancelledIds.push(id);
        current = { ...current, pairings: current.pairings.filter((p) => p.id !== id) };
        return current;
      },
      onOpenPairingPrompt: (cb) => {
        promptListener = cb;
        return () => { promptListener = null; };
      }
    }
  );
  await nextTurn();
  await nextTurn();

  // Nav badge displays pending count
  assert.equal(renderer.element('host-pairing-badge').hidden, false);
  assert.equal(renderer.element('host-pairing-badge').textContent, '1');

  // Auto-open IPC opens #pair-dialog with Tailscale badge and countdown
  assert.ok(promptListener);
  promptListener({ pairingId: pTs.id, forceFocus: false });
  assert.equal(renderer.element('pair-dialog').open, true);
  assert.equal(renderer.element('pair-source-badge').textContent, 'Tailscale 远程');
  assert.equal(renderer.element('pair-source-badge').dataset.source, 'tailscale');
  assert.equal(renderer.element('pair-countdown').hidden, false);
  assert.equal(renderer.element('reject-pin').hidden, false);

  // Reject inside modal cancels pairing and closes dialog
  await renderer.element('reject-pin').handlers.get('click')();
  await nextTurn();
  assert.deepEqual(cancelledIds, [pTs.id]);
  assert.equal(renderer.element('pair-dialog').open, false);
  assert.equal(renderer.element('host-pairing-badge').hidden, true);

  // App Settings toggle updates pairingPopupEnabled preference and surfaces failures via #preferences-feedback
  const prefsMarkup = markup.match(/<dialog id="preferences-dialog"[\s\S]*?<\/dialog>/)[0];
  const hostSettingsMarkup = markup.match(/<div data-host-panel="settings"[\s\S]*?<\/div>\s*<\/section>/)[0];
  assert.ok(prefsMarkup.indexOf('id="launch-login"') < prefsMarkup.indexOf('id="pairing-popup-enabled"'));
  assert.ok(prefsMarkup.indexOf('id="pairing-popup-enabled"') < prefsMarkup.indexOf('id="view-logs"'));
  assert.match(prefsMarkup, /data-i18n-tip="pairingPopupSettingTip"/);
  assert.match(prefsMarkup, /<p[^>]*data-i18n="pairingPopupSettingHelp"/);
  assert.doesNotMatch(hostSettingsMarkup, /pairing-popup/);
  assert.match(hostSettingsMarkup, /id="host-port-card"[\s\S]*?data-i18n="hostPortTitle"/);
  assert.match(hostSettingsMarkup, /id="host-encoding-card"[\s\S]*?id="stream-form"/);
  assert.doesNotMatch(hostSettingsMarkup, /settings-section-header|hostPortSectionTitle|hostPortSectionIntro|streamingSettingsIntro/);
  for (const tipKey of ['hostPortTip', 'hostSourceTip', 'encoderTip', 'encodingQualityPresetTip', 'bitrateTip', 'videoFormatTip', 'adaptiveStreamingTip', 'clipboardSyncTip', 'micForwardingTip']) {
    assert.match(hostSettingsMarkup, new RegExp(`data-i18n-tip="${tipKey}"`));
  }

  renderer.element('open-preferences').handlers.get('click')();
  const toggle = renderer.element('pairing-popup-enabled');
  assert.equal(toggle.checked, true);
  assert.equal(toggle.disabled, false);
  toggle.checked = false;
  await toggle.handlers.get('change')();
  assert.equal(savedPrefs.length, 1);
  assert.equal(savedPrefs[0].pairingPopupEnabled, false);
  assert.equal(toggle.checked, false);
});

test('app settings pairing popup toggle reports save failures in #preferences-feedback and reverts state', async () => {
  const initial = getState({
    preferences: { theme: 'system', launchAtLogin: false, language: 'zh-CN', pairingPopupEnabled: true }
  });
  const renderer = mount(
    initial,
    undefined,
    async () => { throw new Error('Disk full'); }
  );
  await nextTurn();

  renderer.element('open-preferences').handlers.get('click')();
  const toggle = renderer.element('pairing-popup-enabled');
  assert.equal(toggle.checked, true);
  toggle.checked = false;
  await toggle.handlers.get('change')();
  assert.equal(renderer.element('preferences-feedback').hidden, false);
  assert.match(renderer.element('preferences-feedback').textContent, /Disk full/);
  assert.equal(toggle.checked, true);
});

test('pairing dialog renders provider-aware badges and never shows loopback addresses', async () => {
  let promptListener = null;
  const preferences = { theme: 'system', launchAtLogin: false, language: 'zh-CN', pairingPopupEnabled: false };
  const easytier = {
    id: '0123456789abcdef0123456789abcdef',
    name: 'Office PC',
    address: '127.0.0.1',
    expiresInMs: 240000,
    viaOverlay: true,
    overlayProvider: 'easytier'
  };
  const stateFor = (pairings) => getState({ phase: 'running', pairings, preferences });
  const renderer = mount(stateFor([easytier]), undefined, undefined, {
    onOpenPairingPrompt: (cb) => {
      promptListener = cb;
      return () => { promptListener = null; };
    }
  });
  await nextTurn();
  await nextTurn();

  promptListener({ pairingId: easytier.id, forceFocus: true });
  assert.equal(renderer.element('pair-dialog').open, true);
  assert.equal(renderer.element('pair-source-badge').textContent, 'EasyTier 远程');
  assert.equal(renderer.element('pair-source-badge').dataset.source, 'easytier');
  assert.doesNotMatch(renderer.element('pair-detail').textContent, /127\.0\.0\.1/);

  renderer.publish(stateFor([{ ...easytier, overlayProvider: 'unknown-provider' }]));
  await nextTurn();
  assert.equal(renderer.element('pair-source-badge').textContent, '组网远程');
  assert.equal(renderer.element('pair-source-badge').dataset.source, 'overlay');
  assert.doesNotMatch(renderer.element('pair-detail').textContent, /127\.0\.0\.1/);

  renderer.publish(stateFor([{ ...easytier, viaOverlay: false, overlayProvider: '' }]));
  await nextTurn();
  assert.equal(renderer.element('pair-source-badge').textContent, '本地网络');
  assert.equal(renderer.element('pair-source-badge').dataset.source, 'lan');
  assert.doesNotMatch(renderer.element('pair-detail').textContent, /127\.0\.0\.1/);
});

test('main pairing prompt buffers before initial getState, avoids stacking over open dialogs, keeps wrong-PIN disabled, and localizes queue labels', async () => {
  let promptListener = null;
  let resolveInitial;
  const p1 = {
    id: '0123456789abcdef0123456789abcdef',
    name: 'iPad',
    address: '192.168.1.20',
    expiresInMs: 240000,
    viaOverlay: false,
    overlayProvider: ''
  };
  const p2 = {
    id: 'fedcba9876543210fedcba9876543210',
    name: 'MacBook',
    address: '127.0.0.1',
    expiresInMs: 290000,
    viaOverlay: true,
    overlayProvider: 'tailscale'
  };
  const initial = getState({
    phase: 'running',
    pairings: [p1, p2],
    preferences: { theme: 'system', launchAtLogin: false, language: 'en', pairingPopupEnabled: false }
  });

  const renderer = mount(
    initial,
    async () => { throw new Error('PIN mismatch'); },
    undefined,
    {
      getState: () => new Promise((resolve) => { resolveInitial = () => resolve(initial); }),
      onOpenPairingPrompt: (cb) => {
        promptListener = cb;
        return () => { promptListener = null; };
      }
    }
  );

  // Prompt arrives BEFORE initial getState resolves -> buffered until getState settles
  assert.ok(promptListener);
  promptListener({ pairingId: p2.id, forceFocus: true });
  assert.equal(Boolean(renderer.element('pair-dialog').open), false);

  resolveInitial();
  await nextTurn();
  await nextTurn();
  assert.equal(renderer.element('pair-dialog').open, true);
  assert.equal(renderer.element('pair-name').value, 'MacBook');
  assert.equal(renderer.element('pair-queue-prev').attributes.get('aria-label'), 'Previous request');
  assert.equal(renderer.element('pair-queue-next').attributes.get('aria-label'), 'Next request');

  // Wrong PIN keeps form disabled even before next poll removes p2 from state.pairings
  renderer.element('pair-pin').value = '9999';
  await renderer.element('pin-form').handlers.get('submit')({ preventDefault() {} });
  await nextTurn();
  assert.equal(renderer.element('pair-pin').disabled, true);
  assert.equal(renderer.element('approve-pin').disabled, true);
  assert.match(renderer.element('pair-feedback').textContent, /PIN did not match/i);

  // Close pair-dialog and open preferences-dialog: non-forced prompt must NOT stack over open modal
  renderer.element('pair-dialog').close();
  renderer.element('preferences-dialog').showModal();
  promptListener({ pairingId: p1.id, forceFocus: false });
  assert.equal(Boolean(renderer.element('pair-dialog').open), false);
});

test('EasyTier panel controls and remote device cards display status, invite workflow, custom peers, and RTT badges', async () => {
  const calls = [];
  let copied = '';
  let current = getState({
    platform: 'darwin',
    easytier: {
      available: true,
      enabled: true,
      phase: 'running',
      ip: '10.126.126.1',
      displayAddress: '10.126.126.1',
      cidr: '10.126.126.0/24',
      connectionMode: 'direct',
      directIpFamily: 'ipv4',
      networkName: 'sl-a1b2c3d4e5f60708',
      hasCredentials: true,
      customPeers: ['tcp://custom.example:11010'],
      peers: [
        { id: '1', hostname: 'HomePC-sl-server', ip: '10.126.126.2', online: true, sideLanternHost: true, connectionMode: 'direct', rttMs: 12 },
        { id: '2', hostname: 'LabPC-sl-server', ip: '10.126.126.3', online: true, sideLanternHost: true, connectionMode: 'relay', rttMs: 48 }
      ],
      error: null
    },
    remoteAccess: {
      available: true,
      enabled: true,
      phase: 'running',
      ip: '100.64.0.10',
      displayAddress: '100.64.0.10',
      connectionMode: 'relay',
      error: null
    },
    remoteDevices: [
      { id: 'mesh:easytier:10.126.126.2:47989', name: 'Home PC', address: '10.126.126.2', port: 47989, route: 'remote', providerId: 'easytier', platform: 'windows', paired: true, online: true, connectionMode: 'direct', rttMs: 12 },
      { id: 'mesh:easytier:10.126.126.3:47989', name: 'Lab PC', address: '10.126.126.3', port: 47989, route: 'remote', providerId: 'easytier', platform: 'windows', paired: false, online: true, connectionMode: 'relay', rttMs: 48 },
      { id: 'ts:100.64.0.21:47989', name: 'Office Mac', address: '100.64.0.21', port: 47989, route: 'tailscale', providerId: 'tailscale', platform: 'macos', paired: true, online: true, connectionMode: 'relay' }
    ]
  });

  const renderer = mount(current, undefined, undefined, {
    async setEasyTierEnabled(enabled) {
      calls.push(['setEasyTierEnabled', enabled]);
      current = { ...current, easytier: { ...current.easytier, enabled, phase: enabled ? 'running' : 'stopped' } };
      return current;
    },
    async getEasyTierInvite() {
      calls.push(['getEasyTierInvite']);
      return 'sl-et://v1/eyJuIjoic2wtMTIzNCIsInMiOiJzZWNyZXQifQ';
    },
    async copyText(text) {
      copied = text;
      return true;
    },
    async importEasyTierInvite(token) {
      calls.push(['importEasyTierInvite', token]);
      if (!token.startsWith('sl-et://v1/')) throw new Error('组网口令格式无效：必须以 sl-et://v1/ 开头。');
      return current;
    },
    async regenerateEasyTier() {
      calls.push(['regenerateEasyTier']);
      return current;
    },
    async setEasyTierPeers(peers) {
      calls.push(['setEasyTierPeers', peers]);
      current = { ...current, easytier: { ...current.easytier, customPeers: peers.trim() ? [peers.trim()] : [] } };
      return current;
    }
  });
  await nextTurn();

  // Status summary & peer count
  assert.equal(renderer.element('easytier-summary-status').textContent, '已连接');
  assert.equal(renderer.element('easytier-summary-ip').textContent, '10.126.126.1');
  assert.equal(renderer.element('easytier-summary-peers').textContent, '2 台在线');
  assert.equal(renderer.element('easytier-summary-switch').attributes.get('aria-checked'), 'true');
  assert.equal(renderer.element('easytier-peers-input').value, 'tcp://custom.example:11010');

  // Remote device badges compare EasyTier Direct RTT / Relay vs Tailscale Relay
  const badges = renderer.element('remote-device-list').children.map((row) => row.children[2].textContent);
  assert.deepEqual(badges, ['EasyTier 直连 · 12ms', 'EasyTier 中转 · 48ms', 'DERP 中继']);

  // Filtering by EasyTier shows only EasyTier devices
  renderer.filters.find((b) => b.dataset.filter === 'easytier').handlers.get('click')();
  assert.equal(renderer.element('remote-device-list').children.length, 2);

  // Copy invite token
  await renderer.element('easytier-copy-invite').handlers.get('click')();
  await nextTurn();
  assert.equal(copied, 'sl-et://v1/eyJuIjoic2wtMTIzNCIsInMiOiJzZWNyZXQifQ');
  assert.match(renderer.element('easytier-feedback').textContent, /已复制组网口令/);

  // Invalid invite token surfaces error feedback
  renderer.element('easytier-invite-input').value = 'bad-token';
  await renderer.element('easytier-import-form').handlers.get('submit')(submit);
  await nextTurn();
  assert.match(renderer.element('easytier-feedback').textContent, /sl-et:\/\/v1\//);

  // Valid invite token imports cleanly and clears input
  renderer.element('easytier-invite-input').value = 'sl-et://v1/eyJuIjoic2wtYWJjZCIsInMiOiIxMjM0In0';
  await renderer.element('easytier-import-form').handlers.get('submit')(submit);
  await nextTurn();
  assert.equal(renderer.element('easytier-invite-input').value, '');
  assert.match(renderer.element('easytier-feedback').textContent, /已加入该网络/);

  // Save custom peers while enabled
  renderer.element('easytier-peers-input').value = 'tcp://node2.example:11010';
  await renderer.element('easytier-peers-form').handlers.get('submit')(submit);
  await nextTurn();
  assert.deepEqual(calls.at(-1), ['setEasyTierPeers', 'tcp://node2.example:11010']);
  assert.match(renderer.element('easytier-feedback').textContent, /节点地址已保存/);

  // Regenerate goes through confirm dialog
  renderer.element('easytier-regenerate').handlers.get('click')();
  assert.equal(renderer.element('confirm-dialog').open, true);
  renderer.element('confirm-action').handlers.get('click')();
  await nextTurn();
  assert.deepEqual(calls.at(-1), ['regenerateEasyTier']);

  // Host Settings page EasyTier actions surface visible feedback on the Host page & global notice
  await renderer.element('easytier-host-copy-invite').handlers.get('click')();
  await nextTurn();
  assert.match(renderer.element('easytier-host-feedback').textContent, /已复制组网口令/);
  assert.equal(renderer.element('easytier-host-feedback').hidden, false);
  assert.match(renderer.element('action-message').textContent, /已复制组网口令/);
  assert.equal(renderer.element('action-notice').hidden, false);

  renderer.element('easytier-host-regenerate').handlers.get('click')();
  assert.equal(renderer.element('confirm-dialog').open, true);
  renderer.element('confirm-action').handlers.get('click')();
  await nextTurn();
  assert.match(renderer.element('easytier-host-feedback').textContent, /已重新生成组网口令/);
  assert.equal(renderer.element('easytier-host-feedback').hidden, false);
  assert.match(renderer.element('action-message').textContent, /已重新生成组网口令/);
  assert.equal(renderer.element('action-notice').hidden, false);

  // Toggle EasyTier off
  renderer.element('easytier-summary-switch').handlers.get('click')();
  await nextTurn();
  assert.deepEqual(calls.at(-1), ['setEasyTierEnabled', false]);
  assert.equal(renderer.element('easytier-summary-status').textContent, '未开启');
});

test('EasyTier BYO node UX prompts when enabling without nodes, supports Save & Connect, and never shows false green when unreachable', async () => {
  const calls = [];
  let current = getState({
    platform: 'darwin',
    easytier: {
      available: true,
      enabled: false,
      phase: 'stopped',
      signalingConnected: false,
      ip: '',
      displayAddress: '',
      customPeers: [],
      peers: [],
      error: null
    }
  });

  const renderer = mount(current, undefined, undefined, {
    async setEasyTierEnabled(enabled) {
      calls.push(['setEasyTierEnabled', enabled]);
      current = {
        ...current,
        easytier: {
          ...current.easytier,
          enabled,
          phase: enabled ? 'starting' : 'stopped',
          signalingConnected: false
        }
      };
      return current;
    },
    async setEasyTierPeers(peers) {
      calls.push(['setEasyTierPeers', peers]);
      const list = peers.trim() ? [peers.trim()] : [];
      current = { ...current, easytier: { ...current.easytier, customPeers: list } };
      return current;
    }
  });
  await nextTurn();

  // Initial stopped state: EasyTier details start collapsed below Tailscale to keep Tailscale primary
  const rawHtml = fs.readFileSync(path.join(__dirname, 'index.html'), 'utf8');
  assert.ok(
    rawHtml.indexOf('data-filter="tailscale"') < rawHtml.indexOf('data-filter="easytier"'),
    'Tailscale filter tab should appear before EasyTier'
  );
  assert.ok(
    rawHtml.indexOf('id="tailscale-summary-card"') < rawHtml.indexOf('id="easytier-summary-card"'),
    'Tailscale summary card should appear above EasyTier'
  );
  assert.ok(
    rawHtml.indexOf('id="remote-access-card"') < rawHtml.indexOf('id="easytier-host-card"'),
    'Host Tailscale card should appear above Host EasyTier card'
  );
  assert.equal(Boolean(renderer.element('easytier-details').open), false);
  assert.equal(renderer.element('easytier-summary-status').textContent, '未开启');
  assert.equal(renderer.element('easytier-summary-status').className, 'status-pill');
  assert.equal(renderer.element('easytier-save-peers').textContent, '保存并连接');

  // Toggling switch ON with no node configured opens details, focuses input, and shows clear inline prompt (no API call)
  let focused = false;
  renderer.element('easytier-peers-input').focus = () => { focused = true; };
  renderer.element('easytier-summary-switch').handlers.get('click')();
  await nextTurn();
  assert.equal(renderer.element('easytier-details').open, true);
  assert.equal(focused, true);
  assert.equal(calls.length, 0);
  assert.match(renderer.element('easytier-feedback').textContent, /请先在上方填写至少一个节点地址/);

  // Entering an IPv6 node and clicking Save & Connect saves peers then enables EasyTier
  renderer.element('easytier-peers-input').value = 'tcp://[240e:1234::1]:11010';
  await renderer.element('easytier-peers-form').handlers.get('submit')(submit);
  await nextTurn();
  assert.deepEqual(calls, [
    ['setEasyTierPeers', 'tcp://[240e:1234::1]:11010'],
    ['setEasyTierEnabled', true]
  ]);
  assert.match(renderer.element('easytier-feedback').textContent, /节点已保存，正在连接/);
  assert.equal(renderer.element('easytier-summary-status').textContent, '连接节点中…');
  assert.equal(renderer.element('easytier-summary-status').className, 'status-pill warn');

  // When node is unreachable even after DHCP assigned an IP, NEVER show green Connected!
  renderer.publish({
    ...current,
    easytier: {
      ...current.easytier,
      enabled: true,
      phase: 'starting',
      signalingConnected: false,
      ip: '10.126.126.1',
      displayAddress: '',
      error: 'Unable to reach configured EasyTier node(s); check node address, port, DNS, or firewall'
    }
  });
  assert.equal(renderer.element('easytier-summary-status').textContent, '未连上节点');
  assert.equal(renderer.element('easytier-summary-status').className, 'status-pill error');
  assert.equal(renderer.element('easytier-summary-ip').textContent, '');
  assert.match(renderer.element('easytier-summary-error').textContent, /Unable to reach configured EasyTier node/);

  // Once real signaling connects (running + signalingConnected: true), show green Connected & detail
  renderer.publish({
    ...current,
    easytier: {
      ...current.easytier,
      enabled: true,
      phase: 'running',
      signalingConnected: true,
      ip: '10.126.126.1',
      displayAddress: '10.126.126.1',
      connectionMode: 'idle',
      error: null
    }
  });
  assert.equal(renderer.element('easytier-summary-status').textContent, '已连接');
  assert.equal(renderer.element('easytier-summary-status').className, 'status-pill on');
  assert.equal(renderer.element('easytier-summary-detail').textContent, '已连上节点 · 10.126.126.1');
  assert.equal(renderer.element('easytier-summary-ip').textContent, '10.126.126.1');
});

test('startClientPairing clears and hides #client-pair-pin when pairRemoteHost fails and restores it on retry', async () => {
  let attemptCount = 0;
  let resolveRetry;
  const host = {
    id: 'host:1',
    name: 'STUDIO-PC',
    address: '192.168.1.28',
    port: 47989,
    route: 'lan',
    platform: 'windows',
    paired: false,
    online: true
  };
  const base = getState({ recentHostId: 'host:1', remoteDevices: [host] });

  const renderer = mount(base, undefined, undefined, {
    async pairRemoteHost() {
      attemptCount++;
      if (attemptCount === 1) {
        throw new Error('A pairing session with this uniqueid already exists');
      }
      return new Promise((resolve) => { resolveRetry = () => resolve({ ...base, remoteDevices: [{ ...host, paired: true }] }); });
    }
  });
  await nextTurn();

  // First attempt fails with 409 -> error is shown and invalid PIN is cleared & hidden
  renderer.element('recent-connect').handlers.get('click')();
  await nextTurn();
  await nextTurn();
  assert.equal(renderer.element('client-pair-dialog').open, true);
  assert.equal(renderer.element('client-pair-pin').textContent, '----');
  assert.equal(renderer.element('client-pair-pin').hidden, true);
  assert.equal(renderer.element('client-pair-error').hidden, false);
  assert.match(renderer.element('client-pair-error').textContent, /already exists/);
  assert.equal(renderer.element('client-pair-status').textContent, '');

  // Closing and starting a fresh attempt shows a valid 4-digit PIN again
  renderer.element('client-pair-dialog').close();
  renderer.element('recent-connect').handlers.get('click')();
  await nextTurn();
  assert.equal(renderer.element('client-pair-dialog').open, true);
  assert.equal(renderer.element('client-pair-pin').hidden, false);
  assert.match(renderer.element('client-pair-pin').textContent, /^[0-9]{4}$/);
  assert.equal(renderer.element('client-pair-error').hidden, true);

  resolveRetry();
  await nextTurn();
  await nextTurn();
  assert.equal(renderer.element('client-pair-dialog').open, false);
});

test('host pairing modal auto-closes when pending pairing disappears on disconnect/expiry and auto-advances when another remains', async () => {
  let promptListener = null;
  const p1 = {
    id: '0123456789abcdef0123456789abcdef',
    name: 'iPad',
    address: '192.168.1.20',
    expiresInMs: 240000,
    viaOverlay: false,
    overlayProvider: ''
  };
  const p2 = {
    id: 'fedcba9876543210fedcba9876543210',
    name: 'MacBook',
    address: '192.168.1.21',
    expiresInMs: 290000,
    viaOverlay: false,
    overlayProvider: ''
  };
  const stateFor = (pairings) => getState({
    phase: 'running',
    pairings,
    preferences: { theme: 'system', launchAtLogin: false, language: 'zh-CN', pairingPopupEnabled: false }
  });

  const renderer = mount(stateFor([p1, p2]), async () => { throw new Error('PIN mismatch'); }, undefined, {
    onOpenPairingPrompt: (cb) => {
      promptListener = cb;
      return () => { promptListener = null; };
    }
  });
  await nextTurn();
  await nextTurn();

  // Open modal for p1
  promptListener({ pairingId: p1.id, forceFocus: false });
  assert.equal(renderer.element('pair-dialog').open, true);
  assert.equal(renderer.element('pair-name').value, 'iPad');

  // p1 disconnects/expires while p2 is still pending -> modal auto-advances cleanly to p2
  renderer.publish(stateFor([p2]));
  assert.equal(renderer.element('pair-dialog').open, true);
  assert.equal(renderer.element('pair-name').value, 'MacBook');
  assert.equal(renderer.element('pair-pin').disabled, false);

  // p2 disconnects/expires leaving no pending pairings -> modal auto-closes cleanly
  renderer.publish(stateFor([]));
  assert.equal(renderer.element('pair-dialog').open, false);

  // If user submits a wrong PIN and the host removes the session on next poll, modal stays open showing the error
  renderer.publish(stateFor([p1]));
  promptListener({ pairingId: p1.id, forceFocus: false });
  assert.equal(renderer.element('pair-dialog').open, true);
  renderer.element('pair-pin').value = '9999';
  await renderer.element('pin-form').handlers.get('submit')(submit);
  await nextTurn();
  assert.equal(renderer.element('pair-dialog').open, true);
  assert.match(renderer.element('pair-feedback').textContent, /PIN 不匹配或配对超时/);

  renderer.publish(stateFor([]));
  assert.equal(renderer.element('pair-dialog').open, true);
  assert.equal(renderer.element('pair-pin').disabled, true);
  assert.match(renderer.element('pair-feedback').textContent, /PIN 不匹配或配对超时/);

  // Client retries with p2 while #pair-dialog is showing the dead p1 wrong-PIN error -> advances cleanly to p2
  renderer.publish(stateFor([p2]));
  assert.equal(renderer.element('pair-dialog').open, true);
  assert.equal(renderer.element('pair-name').value, 'MacBook');
  assert.equal(renderer.element('pair-pin').disabled, false);
  assert.equal(renderer.element('pair-name').disabled, false);
  assert.equal(renderer.element('approve-pin').disabled, false);
  assert.equal(renderer.element('pair-feedback').textContent, '');
});

test('non-forced open-pairing-prompt replaces failed/expired #pair-dialog without clobbering an active one', async () => {
  let promptListener = null;
  const p1 = {
    id: '0123456789abcdef0123456789abcdef',
    name: 'iPad',
    address: '192.168.1.20',
    expiresInMs: 240000,
    viaOverlay: false,
    overlayProvider: ''
  };
  const p2 = {
    id: 'fedcba9876543210fedcba9876543210',
    name: 'MacBook',
    address: '192.168.1.21',
    expiresInMs: 290000,
    viaOverlay: false,
    overlayProvider: ''
  };
  const stateFor = (pairings) => getState({
    phase: 'running',
    pairings,
    preferences: { theme: 'system', launchAtLogin: false, language: 'en', pairingPopupEnabled: true }
  });

  const renderer = mount(stateFor([p1, p2]), async () => { throw new Error('PIN mismatch'); }, undefined, {
    onOpenPairingPrompt: (cb) => {
      promptListener = cb;
      return () => { promptListener = null; };
    }
  });
  await nextTurn();
  await nextTurn();

  // Active non-expired #pair-dialog for p1 must NOT be clobbered by a non-forced prompt for p2
  promptListener({ pairingId: p1.id, forceFocus: false });
  assert.equal(renderer.element('pair-dialog').open, true);
  assert.equal(renderer.element('pair-name').value, 'iPad');
  promptListener({ pairingId: p2.id, forceFocus: false });
  assert.equal(renderer.element('pair-name').value, 'iPad');

  // After p1 fails with a wrong PIN (marked pairExpired), a non-forced prompt for p2 DOES replace #pair-dialog
  renderer.element('pair-pin').value = '9999';
  await renderer.element('pin-form').handlers.get('submit')(submit);
  await nextTurn();
  assert.equal(renderer.element('pair-dialog').open, true);
  assert.equal(renderer.element('pair-pin').disabled, true);
  assert.match(renderer.element('pair-feedback').textContent, /PIN did not match/i);

  promptListener({ pairingId: p2.id, forceFocus: false });
  assert.equal(renderer.element('pair-dialog').open, true);
  assert.equal(renderer.element('pair-name').value, 'MacBook');
  assert.equal(renderer.element('pair-pin').disabled, false);
  assert.equal(renderer.element('pair-feedback').textContent, '');
});

test('clicking #client-pair-cancel invokes api.cancelRemotePairing() exactly once while active', async () => {
  let cancelCalls = 0;
  let rejectPairing;
  const host = {
    id: 'host:1',
    name: 'STUDIO-PC',
    address: '192.168.1.28',
    port: 47989,
    route: 'lan',
    platform: 'windows',
    paired: false,
    online: true
  };
  const base = getState({ recentHostId: 'host:1', remoteDevices: [host] });

  const renderer = mount(base, undefined, undefined, {
    pairRemoteHost() {
      return new Promise((_, reject) => { rejectPairing = reject; });
    },
    async cancelRemotePairing() {
      cancelCalls++;
    }
  });
  await nextTurn();

  // Start client pairing and cancel via #client-pair-cancel button -> exactly one cancelRemotePairing() call
  renderer.element('recent-connect').handlers.get('click')();
  await nextTurn();
  assert.equal(renderer.element('client-pair-dialog').open, true);
  renderer.element('client-pair-cancel').handlers.get('click')();
  assert.equal(renderer.element('client-pair-dialog').open, false);
  assert.equal(cancelCalls, 1);

  // Start another attempt that fails first, leaving modal open on error; clicking cancel closes without extra IPC
  renderer.element('recent-connect').handlers.get('click')();
  await nextTurn();
  rejectPairing(new Error('Pairing timed out'));
  await nextTurn();
  await nextTurn();
  assert.equal(renderer.element('client-pair-dialog').open, true);
  renderer.element('client-pair-cancel').handlers.get('click')();
  assert.equal(renderer.element('client-pair-dialog').open, false);
  assert.equal(cancelCalls, 1);
});

test('tailscale summary card shows localized P2P UDP port when active and hides it when stopped or 0', async () => {
  const makeState = (language, remoteOverrides = {}) => getState({
    platform: 'darwin',
    preferences: { theme: 'system', launchAtLogin: false, language },
    remoteAccess: {
      available: true,
      enabled: true,
      phase: 'running',
      ip: '100.64.0.10',
      dnsName: 'fuxi-sl-server.tailnet.ts.net',
      displayAddress: '100.64.0.10',
      connectionMode: 'direct',
      directIpFamily: 'ipv4',
      wgPort: 41649,
      error: null,
      ...remoteOverrides
    }
  });

  // Running with wgPort in EN
  const renderer = mount(makeState('en'));
  await nextTurn();
  assert.equal(renderer.element('tailscale-summary-port').hidden, false);
  assert.equal(renderer.element('tailscale-summary-port').textContent, 'P2P port: UDP 41649');
  assert.equal(renderer.element('tailscale-summary-detail').textContent, 'Direct (IPv4) · 100.64.0.10 (fuxi-sl-server.tailnet.ts.net)');
  assert.equal(renderer.element('remote-access-detail').textContent, 'Direct (IPv4) · 100.64.0.10 (fuxi-sl-server.tailnet.ts.net) · UDP 41649');

  // Running with wgPort in zh-CN
  renderer.publish(makeState('zh-CN'));
  assert.equal(renderer.element('tailscale-summary-port').hidden, false);
  assert.equal(renderer.element('tailscale-summary-port').textContent, 'P2P 端口：UDP 41649');
  assert.equal(renderer.element('tailscale-summary-detail').textContent, '直连 (IPv4) · 100.64.0.10 (fuxi-sl-server.tailnet.ts.net)');
  assert.equal(renderer.element('remote-access-detail').textContent, '直连 (IPv4) · 100.64.0.10 (fuxi-sl-server.tailnet.ts.net) · UDP 41649');

  // Starting with wgPort already chosen shows the port badge
  renderer.publish(makeState('en', { phase: 'starting', ip: '', displayAddress: '', connectionMode: '', wgPort: 41649 }));
  assert.equal(renderer.element('tailscale-summary-port').hidden, false);
  assert.equal(renderer.element('tailscale-summary-port').textContent, 'P2P port: UDP 41649');

  // Running with wgPort = 0 hides the port badge and omits UDP suffix on host detail
  renderer.publish(makeState('en', { wgPort: 0 }));
  assert.equal(renderer.element('tailscale-summary-port').hidden, true);
  assert.equal(renderer.element('tailscale-summary-port').textContent, '');
  assert.equal(renderer.element('remote-access-detail').textContent, 'Direct (IPv4) · 100.64.0.10 (fuxi-sl-server.tailnet.ts.net)');

  // Stopped hides the port badge even if stale wgPort were present
  renderer.publish(makeState('zh-CN', { enabled: false, phase: 'stopped', ip: '', displayAddress: '', wgPort: 41649 }));
  assert.equal(renderer.element('tailscale-summary-port').hidden, true);
  assert.equal(renderer.element('tailscale-summary-port').textContent, '');

  // Needs login hides the port badge
  renderer.publish(makeState('en', { phase: 'needs_login', ip: '', displayAddress: '', wgPort: 41649 }));
  assert.equal(renderer.element('tailscale-summary-port').hidden, true);
  assert.equal(renderer.element('tailscale-summary-port').textContent, '');
});
