'use strict';

const ui = document;
const api = window.sideLantern;
const { normalizeLanguage, translate, formatPairingSource } = window.sideLanternI18n;
const byId = (id) => ui.getElementById(id);
const panels = [...ui.querySelectorAll('[data-panel]')];
const navButtons = [...ui.querySelectorAll('[data-page]')];
const hostTabButtons = [...ui.querySelectorAll('[data-host-tab]')];
const hostSubPanels = [...ui.querySelectorAll('[data-host-panel]')];
const filterButtons = [...ui.querySelectorAll('[data-filter]')];
const goButtons = [...ui.querySelectorAll('[data-go]')];
const logSourceButtons = [...ui.querySelectorAll('[data-log-source]')];
const PRESET_RESOLUTIONS = ['match-host', '1280x720', '1920x1080', '2560x1440', '2560x1600', '3440x1440', '3840x2160'];

const pageTitles = {
  devices: 'remoteDevices',
  host: 'thisHost',
  network: 'networkAndWan',
  'client-settings': 'clientSettings'
};
const hostTabTitles = {
  overview: 'hostTabOverview',
  apps: 'hostTabApps',
  display: 'hostTabDisplay',
  settings: 'hostTabSettings'
};
const phaseLabels = {
  stopped: 'serviceStopped',
  starting: 'serviceStarting',
  running: 'serviceRunning',
  stopping: 'serviceStopping',
  error: 'serviceError'
};
const REMOTE_ACCESS_PHASES = {
  stopped: 'remoteAccessStopped',
  starting: 'remoteAccessStarting',
  needs_login: 'remoteAccessNeedsLogin',
  needs_machine_auth: 'remoteAccessNeedsApproval',
  running: 'remoteAccessRunning',
  error: 'remoteAccessError'
};
const EASYTIER_PHASES = {
  stopped: 'easytierPhaseStopped',
  starting: 'easytierPhaseStarting',
  reconnecting: 'easytierPhaseStarting',
  running: 'easytierPhaseRunning',
  error: 'easytierPhaseError'
};
const displayReasons = new Map([
  'displayProbeError',
  'displayDriverMissing',
  'sharedDisplayExtended',
  'sharedDisplayDriverDetected',
  'macVirtualDisplayPending',
  'macVirtualDisplayStartService',
  'macVirtualDisplayUnsupported',
  'macVirtualDisplayEnabled',
  'macVirtualDisplayReady',
  'winVirtualDisplayReady',
  'winVirtualDisplayStartService',
  'winVirtualDisplayMultiple',
  'winVirtualDisplayPrimaryOrSole',
  'winVirtualDisplayMirrored'
].map((key) => [translate('zh-CN', key), key]));

const CORE_PERMISSION_IDS = ['screen_recording', 'input'];
const OPTIONAL_PERMISSION_IDS = ['local_network'];
const PERMISSION_GUIDE_DETAILS = {
  screen_recording: 'permissionGuideScreen',
  input: 'permissionGuideInput',
  local_network: 'permissionGuideNetwork'
};
const PERMISSION_LABELS = {
  screen_recording: 'permissionScreenRecording',
  input: 'permissionInput',
  system_audio: 'permissionSystemAudio',
  local_network: 'permissionLocalNetwork',
  microphone: 'permissionMicrophone',
  notifications: 'permissionNotifications'
};
const PERMISSION_STATUS_LABELS = {
  granted: 'permissionGranted',
  restart_required: 'permissionRestartRequired',
  denied: 'permissionDenied',
  not_determined: 'permissionNotDetermined',
  on_use: 'permissionNotVerified',
  unsupported: 'permissionNotRequired'
};
const DISPLAY_MODE_LABELS = {
  primary: 'displayModePrimary',
  secondary: 'displayModeSecondary',
  extend: 'displayModeExtend'
};
const QUALITY_PRESET_DESCS = {
  auto: 'encodingQualityPresetAutoDesc',
  low_latency: 'encodingQualityPresetLowLatencyDesc',
  balanced: 'encodingQualityPresetBalancedDesc',
  high_quality: 'encodingQualityPresetHighQualityDesc'
};

const listData = new WeakMap();
const pairDialog = byId('pair-dialog');
const preferencesDialog = byId('preferences-dialog');
const permissionGuideDialog = byId('permission-guide-dialog');
const confirmDialog = byId('confirm-dialog');
const applicationDialog = byId('stream-app-dialog');
const addDeviceDialog = byId('add-device-dialog');
const clientPairDialog = byId('client-pair-dialog');
const launchStreamDialog = byId('launch-stream-dialog');
const logsDialog = byId('logs-dialog');
const modalDialogs = [
  pairDialog, preferencesDialog, permissionGuideDialog, confirmDialog,
  applicationDialog, addDeviceDialog, clientPairDialog, launchStreamDialog, logsDialog
];

const applicationFields = {
  name: byId('stream-app-name'),
  command: byId('stream-app-command'),
  workingDirectory: byId('stream-app-directory'),
  imagePath: byId('stream-app-image')
};
const fields = byId('stream-form').elements;
const clientFields = byId('client-settings-form')?.elements;

let state;
let busy = false;
let streamDirty = false;
let streamApplied = false;
let hostPortDirty = false;
let hostPortSaving = false;
let hostPortFeedback = { key: '', values: undefined, text: '', isError: false };
let currentPairing;
let pairValidationFailed = false;
let pairExpired = false;
let pairSubmitting = false;
let pairSubmitFailed = false;
let pairingsSyncedAt = Date.now();
let pendingPairingPrompt = null;
const failedPairingIds = new Set();
let confirmation;
let currentPage = 'devices';
let currentHostTab = 'overview';
let deviceFilter = 'all';
let language;
let permissionGuideInitialized = false;
let previousPermissionsReady = false;
let permissionFeedback;
const requestedPermissions = new Set();
let pendingLanguage;
let applications = null;
let applicationsLoading = false;
let applicationsError = '';
let editingApplication;
let activeClientPair = null;
let activeLaunchDevice = null;
let lastShownPlayerError = '';
let lastShownRelayNoticeKey = '';
let activeNoticeKey = '';
let activeNoticeTone = 'error';
let customResolutionEditing = false;
let clientSettingsFeedback = { key: '', text: '', isError: false };
let currentLogSource = 'all';
let logsLoading = false;
let currentLogText = '';
let easytierPeersDirty = false;
let easytierFeedback = { key: '', text: '', isError: false };

function t(key, values) {
  return translate(language, key, values);
}

function updateLanguage() {
  const selected = normalizeLanguage(pendingLanguage ?? state?.preferences?.language);
  if (language === selected) return;
  language = selected;
  ui.documentElement.lang = language;
  for (const item of ui.querySelectorAll('[data-i18n]')) item.textContent = t(item.dataset.i18n);
  for (const item of ui.querySelectorAll('[data-i18n-label]')) item.setAttribute('aria-label', t(item.dataset.i18nLabel));
  for (const item of ui.querySelectorAll('[data-i18n-placeholder]')) item.setAttribute('placeholder', t(item.dataset.i18nPlaceholder));
  for (const item of ui.querySelectorAll('[data-i18n-tip]')) {
    const tipText = t(item.dataset.i18nTip);
    item.setAttribute('data-tooltip', tipText);
    item.setAttribute('aria-label', tipText);
  }
  if (clientSettingsFeedback.key) {
    setStatusMessage('client-settings-feedback', t(clientSettingsFeedback.key));
  }
  if (easytierFeedback.key) {
    setEasyTierFeedback('', { key: easytierFeedback.key, isError: easytierFeedback.isError });
  }
  const notice = byId('action-notice');
  if (activeNoticeKey && notice && !notice.hidden) {
    showNotice(t(activeNoticeKey), { tone: activeNoticeTone, key: activeNoticeKey });
  }
}

function setText(id, text) {
  const target = byId(id);
  if (target && target.textContent !== text) target.textContent = text;
}

function setStatusMessage(id, message, isError = false) {
  const target = byId(id);
  if (!target) return;
  if (target.textContent !== message) target.textContent = message;
  target.classList?.toggle('error-text', Boolean(isError && message));
  target.hidden = !message;
}

let toastTimer = null;
let activeNoticeRetry = null;

function showToast(message, tone = 'info', durationMs = 2600) {
  const el = byId('toast');
  if (!el) return;
  if (toastTimer) {
    clearTimeout(toastTimer);
    toastTimer = null;
  }
  if (!message) {
    el.hidden = true;
    el.textContent = '';
    return;
  }
  el.textContent = message;
  el.className = tone === 'error'
    ? 'toast toast-error'
    : (tone === 'ok' ? 'toast toast-ok' : 'toast');
  el.hidden = false;
  toastTimer = setTimeout(() => {
    toastTimer = null;
    el.hidden = true;
  }, durationMs);
  toastTimer.unref?.();
}

function showNotice(message, { tone = 'error', key = '', onRetry = null } = {}) {
  activeNoticeKey = message ? key : '';
  activeNoticeTone = message ? tone : 'error';
  activeNoticeRetry = message && typeof onRetry === 'function' ? onRetry : null;
  setText('action-message', message);
  const retryBtn = byId('retry-notice');
  if (retryBtn) retryBtn.hidden = !activeNoticeRetry;
  const notice = byId('action-notice');
  if (notice) {
    notice.className = tone === 'info' ? 'notice notice-info' : 'notice';
    notice.setAttribute('role', tone === 'info' ? 'status' : 'alert');
    notice.hidden = !message;
  }
}

function showError(message, options = {}) {
  showNotice(message, { tone: 'error', ...options });
}

function errorText(error) {
  const message = error instanceof Error ? error.message : String(error);
  return message.replace(/^Error invoking remote method '[^']+': (?:Error: )?/, '');
}

function setBreadcrumb() {
  if (currentPage === 'host') {
    setText('breadcrumb', `${t('thisHost')} / ${t(hostTabTitles[currentHostTab] ?? 'hostTabOverview')}`);
    return;
  }
  setText('breadcrumb', t(pageTitles[currentPage] ?? 'remoteDevices'));
}

function showPage(page) {
  if (!pageTitles[page] || page === currentPage) return;
  currentPage = page;
  for (const other of navButtons) {
    if (other.dataset.page === page) other.setAttribute('aria-current', 'page');
    else other.removeAttribute('aria-current');
  }
  for (const panel of panels) panel.hidden = panel.dataset.panel !== page;
  setBreadcrumb();
  if (activeNoticeKey && activeNoticeKey !== 'relayBitrateCappedNotice' && activeNoticeKey !== 'relayActiveNotice') {
    showNotice('');
  }
  if (currentPage === 'devices') void api?.warmupRemoteDevices?.()?.catch?.(() => {});
  if (currentPage === 'host' && currentHostTab === 'apps') void refreshApplications();
}

function showHostTab(tab) {
  if (!hostTabTitles[tab]) return;
  currentHostTab = tab;
  for (const button of hostTabButtons) {
    button.setAttribute('aria-selected', String(button.dataset.hostTab === tab));
  }
  for (const panel of hostSubPanels) {
    panel.hidden = panel.dataset.hostPanel !== tab;
  }
  setBreadcrumb();
  if (currentPage === 'host' && currentHostTab === 'apps') void refreshApplications();
}

function row(label, detail) {
  const item = ui.createElement('li');
  const text = ui.createElement('span');
  const name = ui.createElement('strong');
  item.className = 'item-row';
  text.className = 'item-name';
  name.textContent = label;
  text.append(name);
  if (detail) {
    const subtitle = ui.createElement('small');
    subtitle.textContent = detail;
    text.append(subtitle);
  }
  item.append(text);
  return item;
}

function itemButton(label, callback, { danger = false, primary = false, small = false, disabled = false } = {}) {
  const button = ui.createElement('button');
  button.type = 'button';
  button.className = `button${primary ? ' primary' : ''}${danger ? ' destructive' : ''}${small ? ' small' : ''}`;
  button.textContent = label;
  button.disabled = disabled;
  button.addEventListener('click', callback);
  return button;
}

function renderList(id, data, renderItem, variant) {
  const list = byId(id);
  if (!list) return;
  const key = JSON.stringify([language, data, variant]);
  if (listData.get(list) !== key) {
    list.replaceChildren(...data.map(renderItem));
    listData.set(list, key);
  }
  list.hidden = data.length === 0;
}

function platformLabel(platform) {
  if (platform === 'darwin' || platform === 'macos') return 'macOS';
  if (platform === 'win32' || platform === 'windows') return 'Windows';
  if (platform === 'linux') return 'Linux';
  return 'Desktop';
}

function directFamilyKey(family, baseKey) {
  const normalized = typeof family === 'string' ? family.trim().toLowerCase() : '';
  if (normalized === 'ipv6') return `${baseKey}Ipv6`;
  if (normalized === 'ipv4') return `${baseKey}Ipv4`;
  return baseKey;
}

function formatRemoteAccessDetail(ts) {
  const target = ts.dnsName ? `${ts.displayAddress || ts.ip} (${ts.dnsName})` : (ts.displayAddress || ts.ip);
  const modeKey = ts.connectionMode === 'direct'
    ? directFamilyKey(ts.directIpFamily, 'remoteAccessModeDirect')
    : ts.connectionMode === 'relay' ? 'remoteAccessModeRelay' : 'remoteAccessModeIdle';
  return t(modeKey, { target });
}

function routeLabel(device) {
  if (device.route === 'wan') {
    const rtt = Number.isFinite(device.rttMs) && device.rttMs > 0 ? Math.round(device.rttMs) : 0;
    return {
      text: rtt > 0 ? `公网直连 · ${rtt}ms` : '公网直连',
      style: ' direct'
    };
  }
  if (device.providerId === 'easytier' || (device.route === 'remote' && device.providerId === 'easytier')) {
    const rtt = Number.isFinite(device.rttMs) && device.rttMs > 0 ? Math.round(device.rttMs) : 0;
    if (device.online !== false && device.connectionMode === 'direct') {
      return {
        text: rtt > 0 ? t('routeEasyTierDirectRtt', { rtt }) : t('routeEasyTierDirect'),
        style: ' direct'
      };
    }
    if (device.online !== false && device.connectionMode === 'relay') {
      return {
        text: rtt > 0 ? t('routeEasyTierRelayRtt', { rtt }) : t('routeEasyTierRelay'),
        style: ' relay'
      };
    }
    return { text: t('routeEasyTier'), style: '' };
  }
  if (device.route === 'tailscale') {
    if (device.online !== false && device.connectionMode === 'direct') {
      return { text: t(directFamilyKey(device.directIpFamily, 'routeDirect')), style: ' direct' };
    }
    if (device.online !== false && device.connectionMode === 'relay') return { text: t('routeRelay'), style: ' relay' };
    return { text: t('routeTailscale'), style: '' };
  }
  if (device.route === 'lan') return { text: t('routeLan'), style: '' };
  return { text: t('routeManual'), style: '' };
}

function isDeviceAvailable(device, snapshot) {
  if (device.providerId === 'easytier') {
    const etReady = snapshot.easytier?.enabled === true && snapshot.easytier?.phase === 'running';
    return etReady && device.online !== false;
  }
  if (device.route === 'tailscale' || device.providerId === 'tailscale') {
    const tsReady = snapshot.remoteAccess?.enabled === true && snapshot.remoteAccess?.phase === 'running';
    return tsReady && device.online !== false;
  }
  return device.online !== false;
}

function renderDevicesDashboard(snapshot) {
  const devices = Array.isArray(snapshot.remoteDevices) ? snapshot.remoteDevices : [];
  const localName = snapshot.localDeviceName || snapshot.hostname || 'QLink';
  const localOs = platformLabel(snapshot.platform);
  setText('sidebar-local-name', localName);
  setText('sidebar-local-meta', t('localMachineMeta', { os: localOs }));
  setText('summary-local-name', localName);
  setText('summary-local-meta', snapshot.address ? `${localOs} · ${snapshot.address}` : localOs);

  const phase = snapshot.phase || 'stopped';
  const allowRemote = snapshot.allowRemoteControl === true || phase === 'running';
  const summarySwitch = byId('summary-host-switch');
  if (summarySwitch) {
    summarySwitch.setAttribute('aria-checked', String(allowRemote));
    summarySwitch.disabled = busy;
  }
  const summaryStatus = byId('summary-host-status');
  if (summaryStatus) {
    if (phase === 'running') {
      summaryStatus.textContent = t('hostStatusOn');
      summaryStatus.className = 'status-pill on';
    } else if (phase === 'starting') {
      summaryStatus.textContent = state?.preferences?.language === 'en' ? 'Starting…' : '启动中…';
      summaryStatus.className = 'status-pill caution';
    } else if (phase === 'error' && allowRemote) {
      summaryStatus.textContent = state?.preferences?.language === 'en' ? 'Service Error' : '服务异常';
      summaryStatus.className = 'status-pill error';
    } else {
      summaryStatus.textContent = t('hostStatusOff');
      summaryStatus.className = 'status-pill';
    }
  }
  if (phase === 'error' && allowRemote && snapshot.error) {
    setText('summary-host-note', snapshot.error);
  } else {
    setText('summary-host-note', t(phase === 'running' ? 'hostSummaryOn' : 'hostSummaryOff'));
  }
  const summaryWan = byId('summary-host-wan');
  if (summaryWan) {
    const wan = snapshot.publicWan;
    if (allowRemote && wan && wan.label) {
      summaryWan.hidden = false;
      summaryWan.textContent = wan.reachable
        ? `公网状态：${wan.label}`
        : `公网状态：${wan.label}（自动走局域网 / EasyTier）`;
      summaryWan.className = wan.reachable ? 'aside-note wan-ready' : 'aside-note';
    } else {
      summaryWan.hidden = true;
      summaryWan.className = 'aside-note';
    }
  }
  const summaryConflict = byId('summary-port-conflict');
  if (summaryConflict) {
    const conflict = snapshot.portConflict;
    summaryConflict.hidden = !conflict;
    if (conflict) {
      const suggested = suggestedConflictPort(conflict);
      setText('summary-port-conflict-text', t('hostPortConflictTitle', {
        port: conflict.port,
        protocol: conflict.protocol || 'TCP'
      }));
      const switchBtn = byId('summary-port-conflict-switch');
      if (switchBtn) {
        switchBtn.textContent = t('hostPortConflictSwitch', { port: suggested });
        switchBtn.disabled = busy || hostPortSaving;
      }
      const settingsBtn = byId('summary-port-conflict-settings');
      if (settingsBtn) settingsBtn.disabled = busy || hostPortSaving;
    }
  }
  const summaryTray = byId('summary-tray-note');
  if (summaryTray) summaryTray.hidden = !allowRemote;

  // Player session banner & async error surfacing
  const playerState = snapshot.player;
  if (playerState?.phase === 'error' && playerState.error) {
    if (playerState.error !== lastShownPlayerError) {
      lastShownPlayerError = playerState.error;
      showError(playerState.error);
    }
  } else if (lastShownPlayerError) {
    lastShownPlayerError = '';
  }
  const playerBanner = byId('player-banner');
  if (playerBanner) {
    const streaming = playerState && (playerState.phase === 'connecting' || playerState.phase === 'streaming');
    playerBanner.hidden = !streaming;
    if (streaming) {
      const target = playerState.appTitle ? `${playerState.hostName} · ${playerState.appTitle}` : (playerState.hostName || 'Remote');
      setText('player-status-text', t(playerState.phase === 'streaming' ? 'playerStreaming' : 'playerConnecting', { target }));
      const stats = playerState.stats;
      setText('player-stats', stats ? `${stats.width}×${stats.height} · ${Math.round(stats.decodedFps || stats.fps)} FPS · ${stats.rttMs} ms` : '');
      const relayKey = playerState.relayBitrateCapped
        ? 'relayBitrateCappedNotice'
        : (playerState.relayMode ? 'relayActiveNotice' : '');
      setStatusMessage('player-relay-note', relayKey ? t(relayKey) : '');
      if (relayKey) {
        if (relayKey !== lastShownRelayNoticeKey) {
          lastShownRelayNoticeKey = relayKey;
          showNotice(t(relayKey), { tone: 'info', key: relayKey });
        }
      } else {
        lastShownRelayNoticeKey = '';
      }
      const stopBtn = byId('stop-remote-stream');
      if (stopBtn) stopBtn.disabled = busy;
    } else {
      setStatusMessage('player-relay-note', '');
      lastShownRelayNoticeKey = '';
      if (activeNoticeKey === 'relayBitrateCappedNotice' || activeNoticeKey === 'relayActiveNotice') {
        showNotice('');
      }
    }
  }

  // Recent connected device hero: hide when devices.length <= 1 to eliminate duplication
  const recentCard = byId('recent-card');
  if (recentCard) {
    recentCard.hidden = devices.length <= 1;
  }
  const recent = devices.find((d) => d.id === snapshot.recentHostId)
    || devices.find((d) => d.paired && isDeviceAvailable(d, snapshot))
    || null;
  const recentConnect = byId('recent-connect');
  const recentApps = byId('recent-apps');
  if (recent) {
    const avail = isDeviceAvailable(recent, snapshot);
    const route = routeLabel(recent);
    setText('recent-name', recent.name);
    setText('recent-meta', `${platformLabel(recent.platform)} · ${recent.address}${recent.port !== 47989 ? `:${recent.port}` : ''} · ${route.text}`);
    if (recentConnect) {
      recentConnect.disabled = busy || !avail;
      recentConnect.dataset.hostId = recent.id;
    }
    if (recentApps) {
      recentApps.hidden = !recent.paired || !avail;
      recentApps.disabled = busy;
      recentApps.dataset.hostId = recent.id;
    }
  } else {
    setText('recent-name', t('noRecentDevice'));
    setText('recent-meta', t('noRecentDeviceHelp'));
    if (recentConnect) {
      recentConnect.disabled = true;
      delete recentConnect.dataset.hostId;
    }
    if (recentApps) recentApps.hidden = true;
  }

  // Compact top status strip + Network & WAN panel
  renderStatusStrip(snapshot);
  renderPublicWanCard(snapshot);
  // EasyTier & Tailscale summary cards on Network & WAN page
  renderEasyTierSummaryCard(snapshot);
  renderTailscaleSummaryCard(snapshot);

  // Hide search & filter bar when devices.length <= 2
  const searchWrap = byId('device-search-wrap');
  const filtersEl = byId('device-filters');
  const showFilterUi = devices.length > 2 || Boolean((byId('device-search')?.value || '').trim());
  if (searchWrap) searchWrap.hidden = !showFilterUi;
  if (filtersEl) filtersEl.hidden = !showFilterUi;

  // Filter & search remote devices
  const query = (byId('device-search')?.value || '').trim().toLowerCase();
  const filtered = devices.filter((device) => {
    const matchesFilter = deviceFilter === 'all' ||
      (deviceFilter === 'easytier'
        ? device.providerId === 'easytier'
        : device.route === deviceFilter);
    const matchesQuery = !query || [device.name, device.address, device.platform, device.dnsName, device.providerId]
      .some((field) => String(field || '').toLowerCase().includes(query));
    return matchesFilter && matchesQuery;
  });

  setText('remote-device-count', t('deviceCountUnit', { count: filtered.length }));
  for (const button of filterButtons) {
    button.setAttribute('aria-pressed', String(button.dataset.filter === deviceFilter));
  }

  const list = byId('remote-device-list');
  if (list) {
    const renderKey = JSON.stringify([language, busy, snapshot.remoteAccess?.phase, snapshot.easytier?.phase, filtered]);
    if (listData.get(list) !== renderKey) {
      list.replaceChildren();
      if (!filtered.length) {
        const empty = ui.createElement('li');
        empty.className = 'device-empty';
        empty.textContent = t('noMatchingDevices');
        list.append(empty);
      } else {
        for (const device of filtered) {
          const avail = isDeviceAvailable(device, snapshot);
          const item = ui.createElement('li');
          item.className = 'device-row';

          const badgeIcon = ui.createElement('span');
          badgeIcon.className = `device-icon${device.platform === 'macos' ? ' mac' : ''}${avail ? '' : ' offline'}`;
          badgeIcon.textContent = device.platform === 'macos' ? 'Mac' : (device.platform === 'windows' ? 'Win' : 'PC');

          const info = ui.createElement('div');
          const title = ui.createElement('strong');
          title.textContent = device.name;
          const statusStr = !avail
            ? t('deviceOffline')
            : (device.paired ? t('devicePairedTag') : t('deviceUnpaired'));
          const addrText = device.port && device.port !== 47989 ? `${device.address}:${device.port}` : device.address;
          const subtitle = ui.createElement('small');
          subtitle.textContent = `${platformLabel(device.platform)} · ${addrText} · ${statusStr}`;
          info.append(title, subtitle);

          const route = routeLabel(device);
          const routeBadge = ui.createElement('span');
          routeBadge.className = `route-badge${route.style}`;
          routeBadge.textContent = route.text;

          const actions = ui.createElement('div');
          actions.className = 'inline-controls';

          const menuItems = [];
          if (avail && device.paired) {
            actions.append(
              itemButton(t('actionConnect'), () => startQuickStream(device), { primary: true, small: true, disabled: busy })
            );
            if (typeof api.fileManagerListRemote === 'function') {
              actions.append(
                itemButton(t('actionFiles'), () => openFileManagerDialog(device), { small: true, disabled: busy })
              );
            }
            menuItems.push({ label: t('actionApps'), onClick: () => openLaunchDialog(device), disabled: busy });
            if (typeof api.powerSaveConfig === 'function') {
              menuItems.push({ label: t('actionPowerConfig'), onClick: () => openPowerWakeDialog(device), disabled: busy });
            }
          } else if (avail) {
            actions.append(
              itemButton(t('actionPair'), () => startClientPairing(device), { primary: true, small: true, disabled: busy })
            );
          } else {
            if (typeof api.powerExecuteAction === 'function') {
              actions.append(
                itemButton(t('actionWake'), () => triggerQuickRemoteWake(device), { primary: true, small: true, disabled: busy })
              );
              menuItems.push({ label: t('actionPowerConfig'), onClick: () => openPowerWakeDialog(device), disabled: busy });
            } else {
              actions.append(
                itemButton(t('actionUnavailable'), () => {}, { small: true, disabled: true })
              );
            }
          }

          const hasRouteSelector = avail && device.paired &&
            typeof api.setRemoteHostRoute === 'function' &&
            Array.isArray(device.availableRoutes) &&
            device.availableRoutes.length > 1;
          const dangerItems = [];
          if (device.paired) {
            dangerItems.push({
              label: t('unpair'),
              danger: true,
              disabled: busy,
              onClick: () => ask({
                title: 'unpairRemoteTitle',
                detail: 'unpairRemoteDetail',
                values: { device: device.name },
                label: 'unpair',
                command: () => run(() => api.unpairRemoteHost(device.id))
              })
            });
          }
          if (device.manual) {
            dangerItems.push({
              label: t('actionRemove'),
              danger: true,
              disabled: busy,
              onClick: () => ask({
                title: 'removeHostTitle',
                detail: 'removeHostDetail',
                values: { device: device.name },
                label: 'actionRemove',
                command: () => run(() => api.removeRemoteHost(device.id))
              })
            });
          }

          if (menuItems.length > 0 || hasRouteSelector || dangerItems.length > 0) {
            const moreWrap = ui.createElement('div');
            moreWrap.className = 'device-more-wrap';
            const moreBtn = ui.createElement('button');
            moreBtn.type = 'button';
            moreBtn.className = 'button small device-more-btn';
            moreBtn.textContent = '···';
            moreBtn.title = '更多操作';
            moreBtn.setAttribute('aria-haspopup', 'menu');
            moreBtn.setAttribute('aria-expanded', 'false');

            const menu = ui.createElement('div');
            menu.className = 'device-more-menu';
            menu.setAttribute('role', 'menu');
            menu.hidden = true;

            const closeMenu = () => {
              menu.hidden = true;
              moreBtn.setAttribute('aria-expanded', 'false');
            };

            moreBtn.addEventListener('click', (ev) => {
              ev.stopPropagation();
              const willOpen = menu.hidden;
              for (const other of ui.querySelectorAll('.device-more-menu')) other.hidden = true;
              for (const btn of ui.querySelectorAll('.device-more-btn')) btn.setAttribute('aria-expanded', 'false');
              menu.hidden = !willOpen;
              moreBtn.setAttribute('aria-expanded', String(willOpen));
            });

            for (const entry of menuItems) {
              const btn = ui.createElement('button');
              btn.type = 'button';
              btn.className = 'device-more-item';
              btn.setAttribute('role', 'menuitem');
              btn.textContent = entry.label;
              btn.disabled = Boolean(entry.disabled);
              btn.addEventListener('click', () => {
                closeMenu();
                entry.onClick();
              });
              menu.append(btn);
            }

            if (hasRouteSelector) {
              const routeWrap = ui.createElement('div');
              routeWrap.className = 'device-more-route';
              const routeLbl = ui.createElement('span');
              routeLbl.className = 'field-label';
              routeLbl.textContent = '连接路线';
              const routeSel = ui.createElement('select');
              routeSel.className = 'route-select';
              routeSel.title = '切换连接路线（智能选路或手动指定）';
              const opts = [{ value: 'auto', label: '智能选路' }];
              for (const r of device.availableRoutes) {
                if (r.key === 'lan') opts.push({ value: 'lan', label: '局域网直连' });
                else if (r.key === 'wan' && r.reachable !== false) {
                  const rtt = r.rttMs > 0 ? ` · ${r.rttMs}ms` : '';
                  opts.push({ value: 'wan', label: `公网直连${rtt}` });
                } else if (r.key === 'easytier') {
                  const rtt = r.rttMs > 0 ? ` · ${r.rttMs}ms` : '';
                  opts.push({ value: 'easytier', label: `EasyTier P2P${rtt}` });
                } else if (r.key === 'manual') {
                  opts.push({ value: 'manual', label: `手动地址 (${r.address})` });
                }
              }
              for (const o of opts) {
                const opt = ui.createElement('option');
                opt.value = o.value;
                opt.textContent = o.label;
                if ((device.preferredRoute || 'auto') === o.value) opt.selected = true;
                routeSel.append(opt);
              }
              routeSel.disabled = busy;
              routeSel.addEventListener('change', () => {
                closeMenu();
                void run(() => api.setRemoteHostRoute({ hostId: device.id, preferredRoute: routeSel.value }));
              });
              routeWrap.append(routeLbl, routeSel);
              menu.append(routeWrap);
            }

            if (dangerItems.length > 0 && (menuItems.length > 0 || hasRouteSelector)) {
              const div = ui.createElement('div');
              div.className = 'device-more-divider';
              menu.append(div);
            }

            for (const entry of dangerItems) {
              const btn = ui.createElement('button');
              btn.type = 'button';
              btn.className = 'device-more-item destructive';
              btn.setAttribute('role', 'menuitem');
              btn.textContent = entry.label;
              btn.disabled = Boolean(entry.disabled);
              btn.addEventListener('click', () => {
                closeMenu();
                entry.onClick();
              });
              menu.append(btn);
            }

            moreWrap.append(moreBtn, menu);
            actions.append(moreWrap);
          }

          item.append(badgeIcon, info, routeBadge, actions);
          list.append(item);
        }
      }
      listData.set(list, renderKey);
    }
  }
}

function renderStatusStrip(snapshot) {
  const et = snapshot.easytier || {};
  const etPill = byId('strip-easytier-status');
  if (etPill) {
    const etPhase = et.phase || 'stopped';
    etPill.dataset.phase = etPhase;
    if (etPhase === 'running') {
      const online = Array.isArray(et.peers) ? et.peers.length : 0;
      const ip = et.displayAddress || et.ip || '';
      etPill.textContent = ip ? `${ip}${online > 0 ? ` · ${online}台在线` : ''}` : '运行中';
    } else if (etPhase === 'error') {
      etPill.textContent = '异常';
    } else if (etPhase === 'starting' || etPhase === 'reconnecting') {
      etPill.textContent = '连接中';
    } else {
      etPill.textContent = '未开启';
    }
  }

  const wan = snapshot.publicWan || {};
  const wanPill = byId('strip-wan-status');
  if (wanPill) {
    wanPill.dataset.phase = wan.reachable ? 'running' : (wan.status === 'checking' ? 'starting' : 'stopped');
    if (wan.reachable && wan.ip) {
      wanPill.textContent = wan.mode === 'manual' ? `手动 · ${wan.ip}` : (wan.mode === 'upnp' ? `UPnP · ${wan.ip}` : `直连 · ${wan.ip}`);
    } else if (wan.status === 'cgnat') {
      wanPill.textContent = 'CGNAT（走EasyTier）';
    } else if (wan.status === 'upnp_failed') {
      wanPill.textContent = 'UPnP 失败';
    } else if (wan.status === 'checking') {
      wanPill.textContent = '检测中';
    } else {
      wanPill.textContent = '局域网/NAT';
    }
  }
}

let wanManualDirty = false;

function renderPublicWanCard(snapshot) {
  const wan = snapshot.publicWan || {};
  const cfg = wan.config || { mode: 'auto', manualHost: '' };
  const pill = byId('wan-status-pill');
  if (pill) {
    pill.dataset.phase = wan.reachable ? 'running' : (wan.status === 'checking' ? 'starting' : (wan.status === 'upnp_failed' ? 'error' : 'stopped'));
    pill.textContent = wan.reachable ? '公网可达' : (wan.status === 'checking' ? '检测中' : (wan.status === 'cgnat' ? 'CGNAT' : (wan.status === 'upnp_failed' ? 'UPnP 失败' : '未验证')));
  }
  setText('wan-status-detail', wan.label || '尚未完成公网 IPv4 / UPnP 检测。');
  const diagEl = byId('wan-diagnostics-text');
  if (diagEl) {
    const parts = [];
    if (wan.detectedIp) parts.push(`出口 IPv4: ${wan.detectedIp}`);
    if (wan.routerIp) parts.push(`路由器 WAN: ${wan.routerIp}`);
    if (wan.diagnostics?.summary) parts.push(`UPnP 诊断: ${wan.diagnostics.summary}`);
    const text = parts.join(' · ');
    diagEl.textContent = text;
    diagEl.hidden = !text;
  }
  const modeSel = byId('wan-mode-select');
  const manualGroup = byId('wan-manual-host-group');
  const manualInput = byId('wan-manual-host');
  if (!wanManualDirty) {
    if (modeSel) modeSel.value = cfg.mode === 'manual' ? 'manual' : 'auto';
    if (manualInput && manualInput.value !== (cfg.manualHost || '')) {
      manualInput.value = cfg.manualHost || '';
    }
  }
  if (manualGroup && modeSel) {
    manualGroup.hidden = modeSel.value !== 'manual';
  }
}

function setEasyTierFeedback(message, { isError = false, key = '' } = {}) {
  easytierFeedback = { key, text: message, isError };
  const text = key ? t(key) : message;
  const className = isError ? 'inline-message error easytier-feedback' : 'inline-message easytier-feedback';
  for (const id of ['easytier-feedback', 'easytier-host-feedback']) {
    const target = byId(id);
    if (!target) continue;
    target.className = className;
    setStatusMessage(id, text);
  }
}

function formatEasyTierDetail(et) {
  const target = et.displayAddress || et.ip;
  const modeKey = et.connectionMode === 'direct'
    ? 'easytierModeDirect'
    : et.connectionMode === 'relay'
      ? 'easytierModeRelay'
      : 'easytierModeIdle';
  return t(modeKey, { target });
}

function getEasyTierStatusPresentation(et) {
  const phase = et?.phase || 'stopped';
  const signalingConnected = et?.signalingConnected === true;
  const hasError = typeof et?.error === 'string' && et.error.trim().length > 0;

  if (phase === 'running') {
    return {
      key: 'easytierPhaseRunning',
      pillClass: ' on',
      hostDataPhase: 'running'
    };
  }
  if (phase === 'error') {
    return {
      key: 'easytierPhaseError',
      pillClass: ' error',
      hostDataPhase: 'error'
    };
  }
  if (phase === 'starting' || phase === 'reconnecting') {
    if (!signalingConnected && hasError) {
      return {
        key: 'easytierPhaseUnreachable',
        pillClass: ' error',
        hostDataPhase: 'unreachable'
      };
    }
    return {
      key: 'easytierPhaseStarting',
      pillClass: ' warn',
      hostDataPhase: phase
    };
  }
  return {
    key: EASYTIER_PHASES[phase] ?? 'easytierPhaseStopped',
    pillClass: '',
    hostDataPhase: 'stopped'
  };
}

function renderEasyTierSummaryCard(snapshot) {
  const card = byId('easytier-summary-card');
  if (!card) return;
  const et = snapshot.easytier || {};
  const available = et.available === true;
  const enabled = et.enabled === true;
  const phase = et.phase || 'stopped';
  const onlinePeers = Array.isArray(et.peers) ? et.peers.filter((p) => p && p.online).length : 0;
  const hasNodes = Array.isArray(et.customPeers) && et.customPeers.length > 0;
  const presentation = getEasyTierStatusPresentation(et);

  const statusPill = byId('easytier-summary-status');
  if (statusPill) {
    statusPill.textContent = t(presentation.key);
    statusPill.className = `status-pill${presentation.pillClass}`;
  }

  let detail = available ? t('easytierCardHelp') : t('easytierNotAvailable');
  if (available && phase === 'running' && (et.displayAddress || et.ip)) {
    detail = formatEasyTierDetail(et);
  }
  setText('easytier-summary-detail', detail);
  setStatusMessage('easytier-summary-error', et.error || '');
  setText('easytier-summary-ip', phase === 'running' ? (et.displayAddress || et.ip || '') : '');

  const peerBadge = byId('easytier-summary-peers');
  if (peerBadge) {
    peerBadge.hidden = phase !== 'running';
    if (phase === 'running') {
      peerBadge.textContent = t('easytierPeerCount', { count: onlinePeers });
    }
  }

  const etSwitch = byId('easytier-summary-switch');
  if (etSwitch) {
    etSwitch.setAttribute('aria-checked', String(enabled));
    etSwitch.disabled = busy || !available;
  }

  const details = byId('easytier-details');
  if (details) {
    details.hidden = !available;
  }
  const controls = byId('easytier-controls');
  if (controls) {
    controls.hidden = !available;
  }
  const copyBtn = byId('easytier-copy-invite');
  if (copyBtn) {
    copyBtn.disabled = busy || !available;
    copyBtn.className = 'button small';
  }
  const regenBtn = byId('easytier-regenerate');
  if (regenBtn) regenBtn.disabled = busy || !available;
  const inviteInput = byId('easytier-invite-input');
  if (inviteInput) inviteInput.disabled = busy || !available;
  const importBtn = byId('easytier-import-invite');
  if (importBtn) importBtn.disabled = busy || !available;
  const peersInput = byId('easytier-peers-input');
  if (peersInput) {
    peersInput.disabled = busy || !available;
    if (!easytierPeersDirty) {
      const nextText = Array.isArray(et.customPeers) ? et.customPeers.join('\n') : '';
      if (peersInput.value !== nextText) peersInput.value = nextText;
    }
  }
  const savePeersBtn = byId('easytier-save-peers');
  if (savePeersBtn) {
    savePeersBtn.disabled = busy || !available;
    savePeersBtn.textContent = t(enabled ? 'easytierSavePeers' : 'easytierSaveAndConnect');
    savePeersBtn.className = 'button small';
  }
}

function renderTailscaleSummaryCard(snapshot) {
  const card = byId('tailscale-summary-card');
  if (!card) return;
  const ts = snapshot.remoteAccess || {};
  const available = ts.available === true;
  const enabled = ts.enabled === true;
  const phase = ts.phase || 'stopped';
  card.hidden = !available;
  const tsFilterBtn = filterButtons.find((btn) => btn.dataset.filter === 'tailscale');
  if (tsFilterBtn) tsFilterBtn.hidden = !available;
  const tsLogBtn = logSourceButtons.find((btn) => btn.dataset.logSource === 'tsnet');
  if (tsLogBtn) tsLogBtn.hidden = !available;

  const statusPill = byId('tailscale-summary-status');
  if (statusPill) {
    statusPill.textContent = t(REMOTE_ACCESS_PHASES[phase] ?? 'remoteAccessStopped');
    const cls = phase === 'running' ? ' on' : phase === 'error' ? ' error' : (phase === 'needs_login' || phase === 'needs_machine_auth' || phase === 'starting') ? ' warn' : '';
    statusPill.className = `status-pill${cls}`;
  }

  let detail = available ? t('tailscaleCardHelp') : t('tailscaleNotAvailable');
  if (available) {
    if (phase === 'needs_login') detail = t('remoteAccessNeedsLoginHelp');
    else if (phase === 'needs_machine_auth') detail = t('remoteAccessNeedsApprovalHelp');
    else if (phase === 'running' && (ts.displayAddress || ts.ip)) {
      detail = formatRemoteAccessDetail(ts);
    }
  }
  setText('tailscale-summary-detail', detail);
  setStatusMessage('tailscale-summary-error', ts.error || '');
  setText('tailscale-summary-ip', phase === 'running' ? (ts.displayAddress || ts.ip || '') : '');
  const portBadge = byId('tailscale-summary-port');
  if (portBadge) {
    const wgPort = Number.isInteger(ts.wgPort) && ts.wgPort > 0 && ts.wgPort <= 65535 ? ts.wgPort : 0;
    const showPort = available && (phase === 'running' || phase === 'starting') && wgPort > 0;
    portBadge.hidden = !showPort;
    portBadge.textContent = showPort ? t('tailscaleWgPortLabel', { port: wgPort }) : '';
  }

  const tsSwitch = byId('tailscale-summary-switch');
  if (tsSwitch) {
    tsSwitch.setAttribute('aria-checked', String(enabled));
    tsSwitch.disabled = busy || !available;
  }
  const loginBtn = byId('tailscale-summary-login');
  if (loginBtn) {
    loginBtn.hidden = !available || !enabled || (phase !== 'needs_login' && phase !== 'needs_machine_auth');
    loginBtn.disabled = busy;
  }
  const copyBtn = byId('tailscale-summary-copy');
  if (copyBtn) {
    copyBtn.hidden = !available || !(phase === 'running' && (ts.displayAddress || ts.ip));
    copyBtn.disabled = busy;
  }
  const logoutBtn = byId('tailscale-summary-logout');
  if (logoutBtn) {
    logoutBtn.hidden = !available || !(enabled && (phase === 'running' || phase === 'needs_machine_auth'));
    logoutBtn.disabled = busy;
  }
}

function renderHost(snapshot) {
  const running = snapshot.phase === 'running';
  const allowRemote = snapshot.allowRemoteControl === true || running;
  const activeSessions = Array.isArray(snapshot.sessions) ? snapshot.sessions : [];
  const devices = snapshot.devices ?? [];
  const liveDevices = new Set(activeSessions.map(({ deviceId }) => deviceId).filter(Boolean));
  const pairings = running ? (snapshot.pairings ?? []) : [];

  byId('host-phase').dataset.phase = snapshot.phase;
  setText('host-phase', t(activeSessions.length ? 'streaming' : phaseLabels[snapshot.phase] ?? 'statusUnknown'));
  const portBadge = byId('host-port-badge');
  if (portBadge) {
    const activePort = Number(snapshot.hostPort || 47989);
    const nonDefault = Number.isInteger(activePort) && activePort !== 47989;
    portBadge.hidden = !nonDefault;
    if (nonDefault) portBadge.textContent = t('hostCustomPortBadge', { port: activePort });
  }
  setText('hostname', snapshot.localDeviceName || snapshot.hostname || 'QLink');
  setText('address-value', snapshot.address || '');
  byId('host-address').hidden = !snapshot.address;
  const remoteAddress = [
    snapshot.remoteAccess?.displayAddress,
    snapshot.easytier?.displayAddress
  ].filter(Boolean).join(' · ');
  setText('remote-address-value', remoteAddress);
  byId('host-remote-address').hidden = !remoteAddress;
  const conflict = snapshot.portConflict;
  const conflictBanner = byId('host-port-conflict');
  if (conflictBanner) {
    conflictBanner.hidden = !conflict;
    if (conflict) {
      const suggested = suggestedConflictPort(conflict);
      setText('host-port-conflict-title', t('hostPortConflictTitle', {
        port: conflict.port,
        protocol: conflict.protocol || 'TCP'
      }));
      setText('host-port-conflict-detail', t('hostPortConflictDetail', {
        basePort: conflict.basePort || snapshot.hostPort || 47989,
        suggested
      }));
      const switchBtn = byId('host-port-conflict-switch');
      if (switchBtn) {
        switchBtn.textContent = t('hostPortConflictSwitch', { port: suggested });
        switchBtn.disabled = busy || hostPortSaving;
      }
      const settingsBtn = byId('host-port-conflict-settings');
      if (settingsBtn) settingsBtn.disabled = busy || hostPortSaving;
    }
  }
  setStatusMessage('host-error', conflict ? '' : (snapshot.error || ''), Boolean(!conflict && snapshot.error));

  const trayNote = byId('host-tray-note');
  if (trayNote) trayNote.hidden = !allowRemote;
  const migratedNote = byId('host-migrated-note');
  if (migratedNote) migratedNote.hidden = !(snapshot.migratedFromLegacyHost === true && allowRemote);

  const hostAllowSwitch = byId('host-allow-switch');
  if (hostAllowSwitch) {
    hostAllowSwitch.setAttribute('aria-checked', String(allowRemote));
    hostAllowSwitch.disabled = busy || snapshot.phase === 'starting' || snapshot.phase === 'stopping';
  }

  const serviceButton = byId('service-toggle');
  if (serviceButton) {
    serviceButton.hidden = !allowRemote && !running;
    serviceButton.disabled = busy || snapshot.phase === 'starting' || snapshot.phase === 'stopping';
    serviceButton.className = running ? 'button' : 'button primary';
    serviceButton.textContent = running ? '重启服务' : t('startService');
  }

  const navBadge = byId('host-pairing-badge');
  if (navBadge) {
    navBadge.hidden = pairings.length === 0;
    if (pairings.length > 0) navBadge.textContent = String(pairings.length);
  }

  const showLegacy = running && snapshot.legacyPairing === true;
  byId('legacy-pair').hidden = !showLegacy;
  byId('legacy-pair').disabled = busy;
  byId('pair-empty').hidden = pairings.length > 0;
  setText('pair-empty', t(!running ? 'startServiceToPair' : showLegacy ? 'legacyPairHelp' : 'startPairing'));

  renderList('pairings', pairings, (pairing) => {
    const displayName = pairing.name || t('moonlightDevice');
    const sourceText = formatPairingSourceText(pairing);
    const remainingText = formatPairingRemainingText(pairing);
    const detail = remainingText ? `${sourceText} · ${remainingText}` : sourceText;
    const item = row(displayName, detail);
    const actions = ui.createElement('div');
    actions.className = 'inline-controls';
    actions.append(
      itemButton(t('enterPin'), () => openPairing(pairing)),
      itemButton(t('pairingPopupReject'), () => run(() => api.cancelPairing(pairing.id)), { danger: true })
    );
    item.append(actions);
    return item;
  });

  byId('session-empty').hidden = activeSessions.length > 0;
  byId('session-count').hidden = activeSessions.length === 0;
  setText('session-count', String(liveDevices.size || activeSessions.length));
  setText('session-empty', t(!running ? 'serviceStopped'
    : snapshot.sessions === null ? 'noLiveSessionSupport' : 'waitingForMoonlight'));
  renderList('sessions', activeSessions, (session) => row(session.name || t('moonlightDevice'), session.source));

  byId('device-count').hidden = devices.length === 0;
  setText('device-count', String(devices.length));
  byId('device-empty').hidden = devices.length > 0;
  setText('device-empty', t(running ? 'noDevices' : 'startServiceToReadDevices'));
  byId('device-cache').hidden = running || devices.length === 0;
  renderList('devices', devices.map((device) => ({ ...device, live: liveDevices.has(device.id), running })), (device) => {
    const displayName = device.name || t('moonlightDevice');
    const status = t(device.live ? 'deviceStreaming' : device.enabled === false ? 'deviceDisabled' : 'devicePaired');
    const item = row(displayName, status);
    item.append(itemButton(t('unpair'), () => ask({
      title: 'unpairTitle',
      detail: 'unpairDetail',
      values: { device: device.name },
      label: 'unpair',
      command: () => run(() => api.unpair(device.id))
    }), { danger: true, disabled: !device.running }));
    return item;
  });
  byId('approve-pin').disabled = busy || !running;
  renderPermissions(snapshot);
  renderEasyTierHostCard(snapshot);
  renderRemoteAccess(snapshot);
}

function renderEasyTierHostCard(snapshot) {
  const card = byId('easytier-host-card');
  if (!card) return;
  const et = snapshot.easytier;
  const visible = (snapshot.platform === 'darwin' || snapshot.platform === 'win32') && et?.available === true;
  card.hidden = !visible;
  if (!visible) return;

  const phase = et.phase || 'stopped';
  const presentation = getEasyTierStatusPresentation(et);
  const badge = byId('easytier-host-status');
  if (badge) {
    badge.dataset.phase = presentation.hostDataPhase;
    badge.textContent = t(presentation.key);
  }

  let detailText = t('easytierCardHelp');
  if (phase === 'running' && (et.displayAddress || et.ip)) {
    const onlinePeers = Array.isArray(et.peers) ? et.peers.filter((p) => p && p.online).length : 0;
    detailText = `${formatEasyTierDetail(et)} · ${t('easytierPeerCount', { count: onlinePeers })}`;
  }
  setText('easytier-host-detail', detailText);
  setStatusMessage('easytier-host-error', et.error || '');

  const enabled = et.enabled === true;
  const toggleBtn = byId('easytier-host-toggle');
  if (toggleBtn) {
    toggleBtn.disabled = busy;
    toggleBtn.textContent = t(enabled ? 'easytierDisable' : 'easytierEnable');
    toggleBtn.className = enabled ? 'button' : 'button primary';
  }
  const copyBtn = byId('easytier-host-copy-invite');
  if (copyBtn) {
    copyBtn.hidden = !enabled;
    copyBtn.disabled = busy;
  }
  const regenBtn = byId('easytier-host-regenerate');
  if (regenBtn) {
    regenBtn.hidden = !enabled;
    regenBtn.disabled = busy;
  }
}

function renderRemoteAccess(snapshot) {
  const card = byId('remote-access-card');
  if (!card) return;
  const ts = snapshot.remoteAccess;
  const visible = (snapshot.platform === 'darwin' || snapshot.platform === 'win32') && ts?.available === true;
  card.hidden = !visible;
  if (!visible) return;

  const phase = ts.phase || 'stopped';
  const badge = byId('remote-access-status');
  badge.dataset.phase = phase === 'needs_login' || phase === 'needs_machine_auth' ? 'starting' : phase;
  setText('remote-access-status', t(REMOTE_ACCESS_PHASES[phase] ?? 'remoteAccessStopped'));

  let detailText = t('remoteAccessHelp');
  if (phase === 'needs_login') {
    detailText = t('remoteAccessNeedsLoginHelp');
  } else if (phase === 'needs_machine_auth') {
    detailText = t('remoteAccessNeedsApprovalHelp');
  } else if (phase === 'running' && (ts.displayAddress || ts.ip)) {
    detailText = formatRemoteAccessDetail(ts);
    const wgPort = Number.isInteger(ts.wgPort) && ts.wgPort > 0 && ts.wgPort <= 65535 ? ts.wgPort : 0;
    if (wgPort > 0) {
      detailText = `${detailText} · UDP ${wgPort}`;
    }
  }
  setText('remote-access-detail', detailText);
  setStatusMessage('remote-access-error', ts.error || '');

  const enabled = ts.enabled === true;
  const toggleButton = byId('remote-access-toggle');
  toggleButton.disabled = busy;
  toggleButton.textContent = t(enabled ? 'remoteAccessDisable' : 'remoteAccessEnable');
  toggleButton.className = enabled ? 'button' : 'button primary';

  const loginButton = byId('remote-access-login');
  loginButton.hidden = !enabled || (phase !== 'needs_login' && phase !== 'needs_machine_auth');
  loginButton.disabled = busy;

  const copyButton = byId('remote-access-copy');
  copyButton.hidden = !(phase === 'running' && (ts.displayAddress || ts.ip));
  copyButton.disabled = busy;

  const logoutButton = byId('remote-access-logout');
  logoutButton.hidden = !(enabled && (phase === 'running' || phase === 'needs_machine_auth'));
  logoutButton.disabled = busy;
}

function permissionBadgeTone(status) {
  if (status === 'granted' || status === 'restart_required' || status === 'ready') return 'ok';
  if (status === 'denied' || status === 'not_determined') return 'warn';
  return 'muted';
}

function buildPermissionStepItem(permission, snapshot, { optional = false } = {}) {
  const item = ui.createElement('li');
  item.className = 'permission-step-card';
  item.dataset.status = permission.status || 'unknown';

  const body = ui.createElement('div');
  body.className = 'permission-step-body';

  const header = ui.createElement('div');
  header.className = 'permission-step-header';

  const name = ui.createElement('strong');
  name.textContent = t(PERMISSION_LABELS[permission.id] ?? permission.id);
  header.append(name);

  const badge = ui.createElement('span');
  badge.className = 'permission-badge';
  badge.dataset.tone = permissionBadgeTone(permission.status);
  badge.textContent = t(PERMISSION_STATUS_LABELS[permission.status] ?? 'permissionNotVerified');
  header.append(badge);

  body.append(header);

  const detailKey = PERMISSION_GUIDE_DETAILS[permission.id];
  if (detailKey) {
    const detail = ui.createElement('small');
    detail.textContent = t(detailKey);
    body.append(detail);
  }

  item.append(body);

  const resolved = permission.status === 'granted' || permission.status === 'restart_required' || permission.status === 'unsupported';
  if (!resolved && permission.requestable !== false) {
    const useSettingsDirectly = optional || requestedPermissions.has(permission.id) || snapshot.phase !== 'running';
    const button = itemButton(
      t(useSettingsDirectly ? 'openSettings' : 'permissionGrantNow'),
      () => triggerPermissionAction(permission.id, { openSettingsOnly: useSettingsDirectly }),
      { primary: !optional, disabled: busy }
    );
    item.append(button);
  }
  return item;
}

function renderPermissionGuideDialog(snapshot, corePermissions, optionalPermissions) {
  if (!permissionGuideDialog) return;
  const needsRestart = corePermissions.some((item) => item.status === 'restart_required');
  const allGranted = corePermissions.every((item) => item.status === 'granted');
  const allCoreAuthorized = corePermissions.every((item) => item.status === 'granted' || item.status === 'restart_required');

  renderList('permission-guide-list', corePermissions, (permission) =>
    buildPermissionStepItem(permission, snapshot),
    [busy, snapshot.phase, [...requestedPermissions]]
  );

  const optionalBox = byId('permission-guide-optional');
  if (optionalBox) optionalBox.hidden = optionalPermissions.length === 0;
  renderList('permission-guide-optional-list', optionalPermissions, (permission) =>
    buildPermissionStepItem(permission, snapshot, { optional: true }),
    [busy, snapshot.phase]
  );

  setStatusMessage('permission-feedback', permissionFeedback
    ? (typeof permissionFeedback === 'string' ? permissionFeedback : t(permissionFeedback.key, permissionFeedback.values?.()))
    : '');
  setStatusMessage('permission-app-path', snapshot.macAppPath ?? '');

  const restartNote = byId('permission-guide-restart-note');
  if (restartNote) {
    restartNote.hidden = !(needsRestart && snapshot.phase === 'running');
    setText('permission-guide-restart-note', t(allCoreAuthorized ? 'permissionGuideRestartNote' : 'permissionRestartRequired'));
  }

  const restartBtn = byId('restart-engine-permissions');
  if (restartBtn) {
    restartBtn.hidden = !(needsRestart && snapshot.phase === 'running');
    restartBtn.disabled = busy;
  }

  const revealBtn = byId('reveal-app-finder');
  if (revealBtn) revealBtn.disabled = busy;

  const closeBtn = byId('permission-guide-close');
  if (closeBtn) {
    closeBtn.disabled = busy;
    closeBtn.textContent = t(allGranted ? 'permissionGuideFinish' : 'permissionGuideLater');
    closeBtn.className = allGranted ? 'button primary' : 'button';
  }
}

function renderPermissions(snapshot) {
  const card = byId('permissions-card');
  if (!card) return;
  const raw = snapshot.platform === 'darwin' && Array.isArray(snapshot.permissions) ? snapshot.permissions : [];
  const byIdMap = new Map(raw.map((item) => [item.id, item]));
  const corePermissions = CORE_PERMISSION_IDS
    .map((id) => byIdMap.get(id))
    .filter(Boolean);
  const optionalPermissions = OPTIONAL_PERMISSION_IDS
    .map((id) => byIdMap.get(id))
    .filter((item) => item && item.status !== 'unsupported');

  card.hidden = corePermissions.length === 0;
  if (corePermissions.length === 0) return;

  const missingCount = corePermissions.filter((item) => item.status !== 'granted').length;
  const needsRestart = corePermissions.some((item) => item.status === 'restart_required');
  const allReady = missingCount === 0 && !needsRestart;
  const hostActiveOrEnabled = snapshot.allowRemoteControl === true || snapshot.phase === 'running';

  if (!permissionGuideInitialized && snapshot.preferences && hostActiveOrEnabled) {
    permissionGuideInitialized = true;
    const saved = snapshot.preferences.permissionGuide;
    if (!saved?.complete) {
      if (!allReady) {
        permissionFeedback = undefined;
        permissionGuideDialog?.showModal();
      } else {
        void markPermissionGuideComplete();
      }
    }
  } else if (permissionGuideDialog?.open && !previousPermissionsReady && allReady) {
    permissionGuideDialog.close();
  }
  previousPermissionsReady = allReady;

  renderPermissionGuideDialog(snapshot, corePermissions, optionalPermissions);

  if (allReady) card.dataset.ready = 'true';
  else delete card.dataset.ready;

  byId('permission-missing-count').hidden = missingCount === 0;
  setText('permission-missing-count', String(missingCount));

  const readySummary = byId('permission-ready-summary');
  if (readySummary) readySummary.hidden = !allReady;

  const note = byId('permissions-note');
  if (note) note.hidden = allReady;

  const cardRestart = byId('permission-card-restart');
  if (cardRestart) {
    cardRestart.hidden = !(needsRestart && snapshot.phase === 'running');
    cardRestart.disabled = busy;
  }

  const openGuideBtn = byId('permission-guide-open');
  if (openGuideBtn) {
    openGuideBtn.disabled = busy;
    openGuideBtn.textContent = t(allReady ? 'permissionManage' : 'permissionGuideOpen');
    openGuideBtn.className = !allReady && !(needsRestart && snapshot.phase === 'running') ? 'button primary' : 'button';
  }

  const visibleListItems = allReady ? [] : [...corePermissions, ...optionalPermissions];
  renderList('permissions-list', visibleListItems, (permission) => {
    const label = t(PERMISSION_LABELS[permission.id] ?? permission.id);
    const statusLabel = t(PERMISSION_STATUS_LABELS[permission.status] ?? 'statusUnknown');
    const item = row(label, statusLabel);
    if (permission.status === 'restart_required') {
      if (snapshot.phase === 'running') item.append(itemButton(t('restartEngineToApply'), restartPermissionEngine, { disabled: busy }));
    } else if (permission.status !== 'granted' && permission.requestable !== false) {
      const isOptional = OPTIONAL_PERMISSION_IDS.includes(permission.id);
      const useSettingsDirectly = isOptional || requestedPermissions.has(permission.id) || snapshot.phase !== 'running';
      item.append(itemButton(
        t(useSettingsDirectly ? 'openSettings' : 'permissionGrantNow'),
        () => triggerPermissionAction(permission.id, { openSettingsOnly: useSettingsDirectly }),
        { disabled: busy }
      ));
    }
    return item;
  }, [busy, snapshot.phase, [...requestedPermissions]]);
}

function suggestedConflictPort(conflict) {
  return Number(conflict?.basePort) === 48989 ? 49989 : 48989;
}

const RESERVED_HOST_PORTS = new Set([47959, 47980, 47985]);

function parseHostPortInput(raw) {
  const trimmed = String(raw ?? '').trim();
  if (!/^\d+$/.test(trimmed)) return { ok: false, port: null, errorKey: 'hostPortRangeInvalid' };
  const num = Number(trimmed);
  if (!Number.isInteger(num) || num < 1029 || num > 65514) {
    return { ok: false, port: null, errorKey: 'hostPortRangeInvalid' };
  }
  if (RESERVED_HOST_PORTS.has(num)) {
    return { ok: false, port: null, errorKey: 'hostPortReservedDiscovery', errorValues: { port: 47980 } };
  }
  return { ok: true, port: num, errorKey: '' };
}

function setHostPortFeedback(message, { isError = false, key = '', values } = {}) {
  hostPortFeedback = { key, values, text: message, isError };
  const target = byId('host-port-feedback');
  if (!target) return;
  target.className = isError ? 'inline-message error' : 'inline-message';
  setStatusMessage('host-port-feedback', key ? t(key, values) : message);
}

function openHostPortSettings() {
  showPage('host');
  showHostTab('settings');
  byId('host-port')?.focus();
}

async function applyHostPort(nextPort) {
  if (!api?.setHostPort || hostPortSaving) return false;
  hostPortSaving = true;
  setHostPortFeedback('', { key: 'hostPortSaving', isError: false });
  render();
  try {
    const ok = await run(() => api.setHostPort(nextPort), (message) => {
      setHostPortFeedback(message, { isError: true });
    });
    if (ok) {
      hostPortDirty = false;
      setHostPortFeedback('', { key: 'hostPortSaved', values: { port: nextPort }, isError: false });
    }
    return ok;
  } finally {
    hostPortSaving = false;
    render();
  }
}

function renderHostPort(snapshot) {
  const input = byId('host-port');
  const rangeNote = byId('host-port-range');
  const presetBtn = byId('host-port-preset');
  const resetBtn = byId('host-port-reset');
  const saveBtn = byId('host-port-save');
  if (!input) return;

  const activePort = Number(snapshot.hostPort || 47989);
  const phase = snapshot.phase || 'stopped';
  const activeSessions = Array.isArray(snapshot.sessions) ? snapshot.sessions : [];
  const hasActiveStreams = phase === 'running' && activeSessions.length > 0;
  const transitioning = phase === 'starting' || phase === 'stopping';

  if (!hostPortDirty) {
    input.value = String(activePort);
  }
  const parsed = parseHostPortInput(input.value);
  const candidate = parsed.ok ? parsed.port : null;
  if (rangeNote) {
    rangeNote.textContent = parsed.ok
      ? t('hostPortRange', { start: candidate - 5, end: candidate + 21, mgmt: candidate + 1 })
      : t(parsed.errorKey, parsed.errorValues);
    rangeNote.className = parsed.ok ? 'port-range-note' : 'port-range-note error-text';
  }

  const controlsDisabled = busy || hostPortSaving || transitioning || hasActiveStreams;
  input.disabled = controlsDisabled;
  if (presetBtn) {
    presetBtn.hidden = candidate === 48989;
    presetBtn.disabled = controlsDisabled;
  }
  if (resetBtn) {
    resetBtn.hidden = activePort === 47989 && candidate === 47989;
    resetBtn.disabled = controlsDisabled;
  }
  if (saveBtn) {
    const unchanged = candidate === activePort && phase !== 'error';
    saveBtn.disabled = controlsDisabled || candidate === null || unchanged;
    const labelKey = hostPortSaving
      ? 'hostPortSaving'
      : phase === 'error'
        ? 'hostPortApplyStart'
        : phase === 'running'
          ? 'hostPortApplyRestart'
          : 'hostPortSave';
    saveBtn.textContent = t(labelKey);
  }

  const feedbackEl = byId('host-port-feedback');
  if (feedbackEl) {
    if (hasActiveStreams) {
      feedbackEl.className = 'inline-message';
      setStatusMessage('host-port-feedback', t('hostPortActiveStreamGuard'));
    } else if (hostPortFeedback.key || hostPortFeedback.text) {
      feedbackEl.className = hostPortFeedback.isError ? 'inline-message error' : 'inline-message';
      setStatusMessage('host-port-feedback', hostPortFeedback.key
        ? t(hostPortFeedback.key, hostPortFeedback.values)
        : hostPortFeedback.text);
    } else {
      setStatusMessage('host-port-feedback', '');
    }
  }
}

function renderStream(snapshot) {
  renderHostPort(snapshot);
  const active = snapshot.phase === 'running';
  const isMac = snapshot.platform === 'darwin';
  const isWin = snapshot.platform === 'win32';
  for (const option of Array.from(fields.encoder?.options ?? [])) {
    if (option.value === 'videotoolbox') option.hidden = !isMac;
    if (['nvenc', 'quicksync', 'amdvce'].includes(option.value)) option.hidden = isMac;
  }
  const source = byId('source');
  const virtual = snapshot.display?.outputId;
  const configured = snapshot.outputId && snapshot.outputId.toLowerCase() !== virtual?.toLowerCase();
  const idle = Array.isArray(snapshot.sessions) && snapshot.sessions.length === 0;
  byId('source-virtual').hidden = !virtual;
  byId('source-configured').hidden = !configured;
  source.disabled = !idle || busy || !active || (!virtual && !configured);
  setText('source-note', t(idle ? 'sourceNextConnection' : 'sourceAfterStream'));
  byId('stream-fields').disabled = !active || busy || !snapshot.settings;
  byId('save-settings').disabled = !active || busy || !streamDirty;
  if (!streamDirty && snapshot.settings) {
    for (const name of ['encoder', 'maxBitrateMbps', 'hevc', 'av1']) {
      fields[name].value = snapshot.settings[name];
    }
    if (fields.encodingQualityPreset) {
      fields.encodingQualityPreset.value = snapshot.settings.encodingQualityPreset || 'auto';
    }
    fields.audio.checked = snapshot.settings.audio;
    if (fields.adaptiveStreaming) {
      fields.adaptiveStreaming.checked = snapshot.settings.adaptiveStreaming !== false;
    }
    if (fields.clipboardSync) {
      fields.clipboardSync.checked = snapshot.settings.clipboardSync !== false;
    }
    if (fields.micForwarding) {
      fields.micForwarding.checked = snapshot.settings.micForwarding !== false;
    }
    source.value = configured ? 'configured' : snapshot.outputId ? 'virtual' : 'primary';
  }
  const virtualMicCard = byId('host-virtual-mic-card');
  const virtualMicRow = byId('virtual-mic-row');
  if (virtualMicCard || virtualMicRow) {
    const vmic = snapshot.virtualMic;
    const showMacVmic = isMac && Boolean(vmic?.supported !== false);
    const showWinVmic = isWin && Boolean(vmic && vmic.supported !== false);
    const showVmic = showMacVmic || showWinVmic;
    if (virtualMicCard) {
      virtualMicCard.hidden = !showVmic;
    }
    if (virtualMicRow) {
      virtualMicRow.hidden = !showVmic;
    }
    if (showVmic) {
      const badge = byId('virtual-mic-badge');
      const actionBtn = byId('virtual-mic-action');
      if (showWinVmic) {
        const steamInstalled = Boolean(vmic?.steamInstalled);
        const driverInfFound = Boolean(vmic?.driverInfFound);
        const ready = Boolean(vmic?.endpointsReady || vmic?.installed);
        setText('virtual-mic-title', t('winVirtualMicTitle'));
        if (ready) {
          setText('virtual-mic-help', t('winVirtualMicReadyHelp'));
          if (badge) {
            badge.textContent = t('winVirtualMicReady');
            badge.className = 'badge ok';
          }
          if (actionBtn) {
            actionBtn.hidden = true;
            actionBtn.disabled = true;
          }
        } else if (steamInstalled && driverInfFound) {
          setText('virtual-mic-help', t('winVirtualMicNeedsDriverHelp'));
          if (badge) {
            badge.textContent = t('winVirtualMicNeedsDriver');
            badge.className = 'badge';
          }
          if (actionBtn) {
            actionBtn.hidden = false;
            actionBtn.textContent = t('winVirtualMicInstall');
            actionBtn.disabled = busy;
          }
        } else {
          setText('virtual-mic-help', t('winVirtualMicNoSteamHelp'));
          if (badge) {
            badge.textContent = t('winVirtualMicUnsupportedBadge');
            badge.className = 'badge';
          }
          if (actionBtn) {
            actionBtn.hidden = true;
            actionBtn.disabled = true;
          }
        }
      } else {
        const installed = Boolean(vmic?.installed);
        const bundled = vmic?.bundled !== false;
        setText('virtual-mic-title', t('virtualMicTitle'));
        setText('virtual-mic-help', t('virtualMicHelp'));
        if (badge) {
          badge.textContent = t(installed ? 'virtualMicInstalled' : 'virtualMicNotInstalled');
          badge.className = `badge ${installed ? 'ok' : ''}`;
        }
        if (actionBtn) {
          actionBtn.hidden = false;
          actionBtn.textContent = t(installed ? 'virtualMicUninstall' : (bundled ? 'virtualMicInstall' : 'virtualMicBundleMissing'));
          actionBtn.disabled = busy || (!installed && !bundled);
        }
      }
    }
  }
  const activePreset = fields.encodingQualityPreset?.value || snapshot.settings?.encodingQualityPreset || 'auto';
  setText('encoding-quality-preset-note', t(QUALITY_PRESET_DESCS[activePreset] ?? 'encodingQualityPresetAutoDesc'));
  setText('stream-feedback', t(!active ? 'startServiceForSettings' : streamDirty ? 'settingsDirty'
    : streamApplied ? 'settingsApplied' : 'settingsApplyOnSave'));
}

function parseResolutionDims(resolution) {
  const match = /^(\d+)\s*[xX×]\s*(\d+)$/.exec(String(resolution || '').trim());
  if (match) {
    const width = Number(match[1]);
    const height = Number(match[2]);
    if (Number.isInteger(width) && Number.isInteger(height) && width > 0 && height > 0) {
      return { width, height };
    }
  }
  return { width: 2560, height: 1440 };
}

function validateCustomResolutionInputs() {
  const widthInput = byId('client-resolution-width');
  const heightInput = byId('client-resolution-height');
  const width = Number(widthInput?.value);
  const height = Number(heightInput?.value);
  if (
    !Number.isInteger(width) ||
    !Number.isInteger(height) ||
    width < 640 ||
    width > 7680 ||
    height < 360 ||
    height > 4320
  ) {
    return { ok: false, errorKey: 'clientResolutionRangeError' };
  }
  if (width % 2 !== 0 || height % 2 !== 0) {
    return { ok: false, errorKey: 'clientResolutionOddError' };
  }
  return { ok: true, width, height, resolution: `${width}x${height}` };
}

function getCurrentScreenResolution() {
  const dpr = Number(window.devicePixelRatio) || 1;
  const rawW = Math.round((Number(window.screen?.width) || 1920) * dpr);
  const rawH = Math.round((Number(window.screen?.height) || 1080) * dpr);
  const clampEven = (value, min, max) => {
    const clamped = Math.min(max, Math.max(min, value));
    return clamped - (clamped % 2);
  };
  return {
    width: clampEven(rawW, 640, 7680),
    height: clampEven(rawH, 360, 4320)
  };
}

function setClientSettingsFeedback(message, isError = false, key = '') {
  clientSettingsFeedback = { key, text: message, isError };
  const target = byId('client-settings-feedback');
  if (!target) return;
  target.className = isError ? 'inline-message error' : 'inline-message';
  setStatusMessage('client-settings-feedback', key ? t(key) : message);
}

function renderClientSettings(snapshot) {
  const cs = snapshot.clientSettings;
  if (!cs || !clientFields) return;
  const isPreset = PRESET_RESOLUTIONS.includes(cs.resolution);
  const customBox = byId('client-resolution-custom');
  const widthInput = byId('client-resolution-width');
  const heightInput = byId('client-resolution-height');

  if (customResolutionEditing) {
    if (clientFields.resolution) clientFields.resolution.value = 'custom';
    if (customBox) customBox.hidden = false;
  } else if (isPreset) {
    if (clientFields.resolution) clientFields.resolution.value = cs.resolution;
    if (customBox) customBox.hidden = true;
  } else {
    if (clientFields.resolution) clientFields.resolution.value = 'custom';
    if (customBox) customBox.hidden = false;
    const dims = parseResolutionDims(cs.resolution);
    if (widthInput) widthInput.value = String(dims.width);
    if (heightInput) heightInput.value = String(dims.height);
  }

  if (clientFields.fps) clientFields.fps.value = String(cs.fps);
  if (clientFields.bitrateMbps) clientFields.bitrateMbps.value = String(Math.round((cs.bitrateKbps || 20000) / 1000));
  if (clientFields.remoteBitrateMbps) clientFields.remoteBitrateMbps.value = String(Math.round((cs.remoteBitrateKbps || 30000) / 1000));
  if (clientFields.codec) clientFields.codec.value = cs.codec;
  if (clientFields.hdr) clientFields.hdr.checked = cs.hdr === true;
  if (clientFields.displayMode) clientFields.displayMode.value = cs.displayMode;
  if (clientFields.captureSystemKeys) clientFields.captureSystemKeys.checked = cs.captureSystemKeys === true;
  if (clientFields.clipboardSync) clientFields.clipboardSync.checked = cs.clipboardSync !== false;
  if (clientFields.micMode) clientFields.micMode.value = cs.micMode || 'auto';
  if (clientFields.showStatsOverlay) clientFields.showStatsOverlay.checked = cs.showStatsOverlay === true;
  if (clientFields.mouseMode) clientFields.mouseMode.value = cs.mouseMode;
  if (clientFields.windowMode) clientFields.windowMode.value = cs.windowMode;
  if (clientFields.hostAudio) clientFields.hostAudio.checked = cs.hostAudio === true;
}

function renderApplications() {
  const running = state?.phase === 'running';
  const items = running ? applications ?? [] : [];
  const canEdit = running && !busy && !applicationsLoading && !applicationsError && applications !== null;
  byId('refresh-apps').disabled = !running || busy || applicationsLoading;
  byId('add-stream-app').disabled = !canEdit;
  byId('save-stream-app').disabled = !running || busy;
  if (editingApplication) setText('stream-app-heading', t(editingApplication.index === -1 ? 'addStreamApp' : 'editStreamApp'));
  const status = !running ? t('startServiceToReadApps') : applicationsLoading ? t('loadingApps')
    : applicationsError || (applications === null ? t('loadingApps') : items.length ? '' : t('noStreamApps'));
  setStatusMessage('app-list-status', status);
  renderList('stream-app-list', items.map(app => ({ ...app, canEdit })), (app) => {
    const item = row(app.name, app.command || t('noLaunchCommand'));
    const actions = ui.createElement('div');
    actions.className = 'inline-controls';
    actions.append(
      itemButton(t('editApp'), () => openApplication(app), { disabled: !app.canEdit }),
      itemButton(t('deleteApp'), () => ask({
        title: 'deleteStreamAppTitle',
        detail: 'deleteStreamAppDetail',
        values: { app: app.name },
        label: 'deleteApp',
        command: async () => {
          if (await run(() => api.deleteApplication({ index: app.index, revision: app.revision }))) {
            await refreshApplications();
          }
        }
      }), { danger: true, disabled: !app.canEdit })
    );
    item.append(actions);
    return item;
  });
}

async function refreshApplications() {
  if (state?.phase !== 'running' || applicationsLoading) return;
  applicationsLoading = true;
  applicationsError = '';
  renderApplications();
  try {
    applications = await api.getApplications();
  } catch (error) {
    applicationsError = errorText(error);
  } finally {
    applicationsLoading = false;
    renderApplications();
  }
}

function openApplication(app = { index: -1 }) {
  if (state?.phase !== 'running' || busy) return;
  editingApplication = { index: app.index, revision: app.revision };
  for (const [name, field] of Object.entries(applicationFields)) field.value = app[name] ?? '';
  setStatusMessage('stream-app-feedback', '');
  renderApplications();
  applicationDialog.showModal();
  applicationFields.name.focus();
}

function modeKey(mode) {
  return `${mode.width}x${mode.height}@${mode.refreshRate}`;
}

function parseModeKey(value) {
  const match = /^(\d+)x(\d+)@(\d+)$/.exec(String(value ?? ''));
  if (!match) return null;
  return { width: Number(match[1]), height: Number(match[2]), refreshRate: Number(match[3]) };
}

function renderDisplay(snapshot) {
  const display = snapshot.display;
  setText('display-title', t(display?.enabled ? 'displayExtended'
    : display?.detected ? 'displayDriverDetected' : 'displayUnavailable'));
  const reason = display?.reason;
  const translatedReason = displayReasons.get(reason);
  setText('display-reason', translatedReason ? t(translatedReason) : reason || t('displayWaiting'));
  const mode = display?.outputs?.[0]?.mode;
  setStatusMessage('display-mode', mode ? `${mode.width} × ${mode.height} · ${mode.refreshRate} Hz` : '');

  const controls = byId('display-controls');
  if (!controls) return;
  const controllable = display?.controllable === true && snapshot.phase === 'running';
  const showSync = snapshot.phase === 'running' && display?.available === true && typeof display?.syncResolution === 'boolean';
  controls.hidden = !controllable && !showSync;
  const powerRow = byId('display-power-row');
  if (powerRow) powerRow.hidden = !controllable;
  const toggleButton = byId('display-toggle');
  if (toggleButton) {
    toggleButton.textContent = t(display?.enabled ? 'disableVirtualDisplay' : 'enableVirtualDisplay');
    toggleButton.disabled = busy || !controllable;
  }

  const syncRow = byId('display-sync-row');
  if (syncRow) syncRow.hidden = !showSync;
  const syncSwitch = byId('display-sync-switch');
  if (syncSwitch) {
    syncSwitch.setAttribute('aria-checked', String(display?.syncResolution === true));
    syncSwitch.disabled = busy || !showSync;
  }

  const modes = Array.isArray(display?.modes) ? display.modes : [];
  const modeRow = byId('display-mode-row');
  const select = byId('display-mode-select');
  const applyButton = byId('display-mode-apply');
  const showModes = controllable && display?.enabled === true && modes.length > 0;
  if (modeRow) modeRow.hidden = !showModes;
  if (applyButton) applyButton.disabled = busy || !showModes;
  if (select) {
    select.disabled = busy || !showModes;
    if (showModes) {
      const optionsKey = JSON.stringify(modes);
      if (listData.get(select) !== optionsKey) {
        select.replaceChildren(...modes.map((item) => {
          const option = ui.createElement('option');
          option.value = modeKey(item);
          option.textContent = `${item.width} × ${item.height} · ${item.refreshRate} Hz`;
          return option;
        }));
        listData.set(select, optionsKey);
      }
      if (mode) {
        const currentKey = modeKey(mode);
        if (modes.some((item) => modeKey(item) === currentKey)) {
          select.value = currentKey;
        }
      }
    }
  }
}

function renderPreferences(snapshot) {
  const preferences = snapshot.preferences;
  if (preferences) {
    const theme = preferences.theme || 'system';
    ui.documentElement.dataset.theme = theme;
    byId('theme').value = theme;
    byId('language').value = language;
    byId('launch-login').checked = preferences.launchAtLogin === true;
    byId('pairing-popup-enabled').checked = preferences.pairingPopupEnabled !== false;
  }
  byId('theme').disabled = busy || !preferences;
  byId('language').disabled = busy || !preferences;
  byId('launch-login').disabled = busy || !preferences;
  byId('pairing-popup-enabled').disabled = busy || !preferences;
  const launchLabel = byId('launch-login-label');
  const launchKey = snapshot.platform === 'darwin' ? 'launchAtLoginMac' : 'launchAtLogin';
  if (launchLabel) {
    launchLabel.dataset.i18n = launchKey;
    launchLabel.textContent = t(launchKey);
  }
  setText('version', snapshot.version || t('versionUnknown'));
}

function render() {
  updateLanguage();
  setBreadcrumb();
  if (byId('refresh')) byId('refresh').disabled = busy;
  if (byId('refresh-devices')) byId('refresh-devices').disabled = busy;
  if (!state) return;
  renderDevicesDashboard(state);
  renderHost(state);
  renderApplications();
  renderStream(state);
  renderClientSettings(state);
  renderDisplay(state);
  renderPreferences(state);
  renderPairing();
  renderConfirmation();
}

function receiveState(next) {
  if (!next) return;
  const phaseChanged = state?.phase !== next.phase;
  state = next;
  pairingsSyncedAt = Date.now();
  const activeIds = new Set((next.phase === 'running' && Array.isArray(next.pairings) ? next.pairings : []).map(p => p.id));
  for (const id of [...failedPairingIds]) {
    if (!activeIds.has(id)) failedPairingIds.delete(id);
  }
  if (phaseChanged) {
    applications = null;
    applicationsError = '';
  }
  render();
  if (phaseChanged && currentPage === 'host' && currentHostTab === 'apps') void refreshApplications();
  if (!busy) flushPendingPairingPrompt();
}

async function run(command, report = showError) {
  if (busy || !api) return false;
  busy = true;
  showError('');
  report('');
  render();
  try {
    receiveState(await command());
    return true;
  } catch (error) {
    report(errorText(error));
    return false;
  } finally {
    busy = false;
    render();
    flushPendingPairingPrompt();
  }
}

function generateFourDigitPin() {
  if (window.crypto?.getRandomValues) {
    const arr = new Uint32Array(1);
    window.crypto.getRandomValues(arr);
    return String(1000 + (arr[0] % 9000));
  }
  return String(Math.floor(1000 + Math.random() * 9000));
}

async function startClientPairing(device) {
  if (busy || !api?.pairRemoteHost || !clientPairDialog) return;
  const pin = generateFourDigitPin();
  const attempt = { device, pin };
  activeClientPair = attempt;
  const pinEl = byId('client-pair-pin');
  setText('client-pair-heading', t('clientPairTitle', { device: device.name }));
  setText('client-pair-pin', pin);
  if (pinEl) pinEl.hidden = false;
  setText('client-pair-status', t('clientPairWaiting'));
  setStatusMessage('client-pair-error', '');
  clientPairDialog.showModal();

  try {
    const nextState = await api.pairRemoteHost({ hostId: device.id, pin });
    if (activeClientPair !== attempt) return;
    receiveState(nextState);
    if (clientPairDialog.open) clientPairDialog.close();
  } catch (error) {
    if (activeClientPair !== attempt) return;
    setText('client-pair-pin', '----');
    if (pinEl) pinEl.hidden = true;
    if (clientPairDialog.open) {
      setStatusMessage('client-pair-error', errorText(error));
      setText('client-pair-status', '');
    }
  } finally {
    if (activeClientPair === attempt) {
      activeClientPair = null;
    }
  }
}

async function startQuickStream(device) {
  if (busy || !api?.startRemoteStream) return;
  await run(() => api.startRemoteStream({
    hostId: device.id,
    displayMode: state?.clientSettings?.displayMode || 'primary'
  }));
}

async function openLaunchDialog(device) {
  if (busy || !api?.getRemoteHostDetails || !launchStreamDialog) return;
  activeLaunchDevice = device;
  setText('launch-stream-heading', t('launchStreamTitle', { device: device.name }));
  setText('launch-stream-status', t('launchStreamLoading'));
  setStatusMessage('launch-stream-mode-note', '');
  setStatusMessage('launch-stream-error', '');
  const appSelect = byId('launch-stream-app');
  const modeSelect = byId('launch-stream-mode');
  const submitBtn = byId('launch-stream-submit');
  appSelect.replaceChildren();
  modeSelect.replaceChildren();
  appSelect.disabled = true;
  modeSelect.disabled = true;
  submitBtn.disabled = true;
  launchStreamDialog.showModal();

  try {
    const details = await api.getRemoteHostDetails(device.id);
    if (!launchStreamDialog.open || activeLaunchDevice?.id !== device.id) return;
    setText('launch-stream-status', '');
    const apps = details.apps || [];
    for (const app of apps) {
      const opt = ui.createElement('option');
      opt.value = String(app.id);
      opt.textContent = app.title;
      appSelect.append(opt);
    }
    const unsupportedStreamModes = details.streamModes?.supported === false;
    const rawModes = unsupportedStreamModes
      ? [{ id: 'primary', available: true }]
      : (details.streamModes?.modes || [{ id: 'primary', available: true }]);
    const availableModes = rawModes.filter(m => m.available);
    for (const mode of availableModes) {
      const opt = ui.createElement('option');
      opt.value = mode.id;
      opt.textContent = t(DISPLAY_MODE_LABELS[mode.id] ?? mode.id);
      modeSelect.append(opt);
    }
    const preferredMode = state?.clientSettings?.displayMode || 'primary';
    if (availableModes.some(m => m.id === preferredMode)) {
      modeSelect.value = preferredMode;
    } else if (availableModes.length > 0) {
      modeSelect.value = availableModes[0].id;
    } else {
      modeSelect.value = '';
    }
    if (unsupportedStreamModes) {
      setStatusMessage('launch-stream-mode-note', t('displayModeFallbackNote'));
    } else if (availableModes.length === 0) {
      setStatusMessage('launch-stream-mode-note', t('displayModeNoneAvailable'));
    }
    appSelect.disabled = apps.length === 0;
    modeSelect.disabled = availableModes.length === 0;
    submitBtn.disabled = apps.length === 0 || availableModes.length === 0;
  } catch (error) {
    setText('launch-stream-status', '');
    setStatusMessage('launch-stream-error', errorText(error));
  }
}

function toggleAllowRemoteControl() {
  if (!state || busy || !api?.setAllowRemoteControl) return;
  const currentlyOn = state.allowRemoteControl === true || state.phase === 'running';
  const next = !currentlyOn;
  const execute = () => run(() => api.setAllowRemoteControl(next));
  if (!next && state.phase === 'running' && state.sessions?.length) {
    ask({
      title: 'stopServiceTitle',
      detail: 'stopServiceDetail',
      label: 'stopService',
      command: execute
    });
    return;
  }
  void execute();
}

function renderConfirmation() {
  if (!confirmation) return;
  const { title, detail, values, label } = confirmation;
  setText('confirm-heading', t(title));
  setText('confirm-detail', t(detail, values?.device === '' ? { device: t('moonlightDevice') } : values));
  setText('confirm-action', t(label));
}

function ask(action) {
  if (busy) return;
  confirmation = action;
  renderConfirmation();
  confirmDialog.showModal();
}

function formatPairingSourceText(pairing) {
  return formatPairingSource(pairing, language).label;
}

function formatPairingRemainingText(pairing) {
  if (!pairing || !Number.isFinite(pairing.expiresInMs)) return '';
  const remainingMs = Math.max(0, pairing.expiresInMs - (Date.now() - pairingsSyncedAt));
  const totalSeconds = Math.ceil(remainingMs / 1000);
  const minutes = Math.floor(totalSeconds / 60);
  const seconds = totalSeconds % 60;
  return t('pairingRemaining', { time: `${minutes}:${String(seconds).padStart(2, '0')}` });
}

function renderPairing() {
  if (!currentPairing) return;
  const activePairings = state?.phase === 'running' ? (state.pairings ?? []) : [];
  const isLegacy = currentPairing.id === null;
  const live = isLegacy ? currentPairing : activePairings.find(p => p.id === currentPairing.id);
  const failedPreviously = !isLegacy && (pairSubmitFailed || failedPairingIds.has(currentPairing.id));
  if (!isLegacy && !live && !pairSubmitting) {
    if (activePairings.length > 0 && !busy) {
      openPairing(activePairings[0]);
      return;
    }
    if (!failedPreviously) {
      if (activePairings.length === 0) {
        if (pairDialog.open) pairDialog.close();
        else currentPairing = undefined;
      }
      return;
    }
    pairExpired = true;
  } else if (failedPreviously) {
    pairExpired = true;
  } else if (live) {
    currentPairing = live;
    pairExpired = false;
  }

  const queueNav = byId('pair-queue-nav');
  const queueCount = byId('pair-queue-count');
  const queuePrev = byId('pair-queue-prev');
  const queueNext = byId('pair-queue-next');
  const activeIndex = !isLegacy && live ? activePairings.findIndex(p => p.id === live.id) : -1;
  if (queueNav) {
    const showQueue = !isLegacy && activePairings.length > 1 && !pairExpired;
    queueNav.hidden = !showQueue;
    if (showQueue && queueCount) {
      queueCount.textContent = t('pairingPopupQueue', { current: activeIndex + 1, total: activePairings.length });
    }
    if (queuePrev) {
      queuePrev.disabled = busy;
      queuePrev.setAttribute('aria-label', t('pairingPopupPrev'));
    }
    if (queueNext) {
      queueNext.disabled = busy;
      queueNext.setAttribute('aria-label', t('pairingPopupNext'));
    }
  }

  const meta = byId('pair-dialog-meta');
  const sourceBadge = byId('pair-source-badge');
  const countdown = byId('pair-countdown');
  const pairingSource = formatPairingSource(currentPairing, language);
  if (meta) {
    meta.hidden = isLegacy;
    if (!isLegacy && sourceBadge) {
      sourceBadge.textContent = pairingSource.label;
      sourceBadge.dataset.source = pairingSource.kind;
    }
    if (!isLegacy && countdown) {
      const remaining = pairExpired ? '' : formatPairingRemainingText(currentPairing);
      countdown.hidden = !remaining;
      if (remaining) countdown.textContent = remaining;
    }
  }

  const { address } = currentPairing;
  setText('pair-detail', t(pairingSource.showAddress ? 'remotePairDetail' : 'localPairDetail', { address }));

  const rejectBtn = byId('reject-pin');
  if (rejectBtn) {
    rejectBtn.hidden = isLegacy;
    rejectBtn.disabled = busy || pairExpired;
  }
  const approveBtn = byId('approve-pin');
  if (approveBtn) {
    approveBtn.disabled = busy || pairExpired || state?.phase !== 'running';
    approveBtn.textContent = pairSubmitting ? t('pairingPopupVerifying') : t('confirmPairing');
  }
  const pinField = byId('pair-pin');
  if (pinField) pinField.disabled = busy || pairExpired;
  const nameField = byId('pair-name');
  if (nameField) nameField.disabled = busy || pairExpired;

  if (pairExpired && !byId('pair-feedback')?.textContent) {
    setStatusMessage('pair-feedback', t('pairingPopupExpired'));
  } else if (pairValidationFailed) {
    setStatusMessage('pair-feedback', t('invalidPairing'));
  }
}

function openPairing(pairing) {
  if (busy || state?.phase !== 'running') return;
  currentPairing = pairing;
  pairExpired = false;
  pairSubmitting = false;
  pairSubmitFailed = false;
  byId('pair-name').value = pairing.name || 'Moonlight';
  byId('pair-pin').value = '';
  pairValidationFailed = false;
  setStatusMessage('pair-feedback', '');
  renderPairing();
  if (!pairDialog.open) pairDialog.showModal();
  byId('pair-pin').focus();
}

function hasOtherOpenModalDialog(excludeDialog = null) {
  const openInDom = ui.querySelectorAll?.('dialog[open]');
  if (openInDom && [...openInDom].some(dialog => dialog !== excludeDialog)) return true;
  return modalDialogs.some(dialog => dialog !== excludeDialog && Boolean(dialog?.open));
}

function flushPendingPairingPrompt() {
  if (!pendingPairingPrompt || !state || busy) return;
  const { pairingId, forceFocus } = pendingPairingPrompt;
  pendingPairingPrompt = null;
  if (state.phase !== 'running') return;
  const pairings = state.pairings ?? [];
  if (!pairings.length) return;
  if (!forceFocus && hasOtherOpenModalDialog(pairDialog)) return;
  if (pairDialog.open && !forceFocus && currentPairing && !pairExpired) return;
  const target = (pairingId && pairings.find(p => p.id === pairingId)) || pairings[0];
  if (target) openPairing(target);
}

function stepPairDialogQueue(delta) {
  const activePairings = state?.phase === 'running' ? (state.pairings ?? []) : [];
  if (busy || !currentPairing || currentPairing.id === null || activePairings.length < 2) return;
  const idx = Math.max(0, activePairings.findIndex(p => p.id === currentPairing.id));
  const next = activePairings[(idx + delta + activePairings.length) % activePairings.length];
  if (next) openPairing(next);
}

// Navigation listeners
for (const button of navButtons) {
  button.addEventListener('click', () => showPage(button.dataset.page));
}
for (const button of goButtons) {
  button.addEventListener('click', () => showPage(button.dataset.go));
}
for (const button of hostTabButtons) {
  button.addEventListener('click', () => showHostTab(button.dataset.hostTab));
}
for (const button of filterButtons) {
  button.addEventListener('click', () => {
    deviceFilter = button.dataset.filter;
    if (state) renderDevicesDashboard(state);
  });
}
for (const button of ui.querySelectorAll('[data-close]')) {
  button.addEventListener('click', () => button.closest('dialog').close());
}

byId('device-search')?.addEventListener('input', () => {
  if (state) renderDevicesDashboard(state);
});
byId('refresh-devices')?.addEventListener('click', () => run(() => api.refreshRemoteDevices()));
byId('add-device')?.addEventListener('click', () => {
  if (!addDeviceDialog) return;
  byId('add-device-form')?.reset?.();
  if (byId('add-device-port')) byId('add-device-port').value = '47989';
  setStatusMessage('add-device-feedback', '');
  addDeviceDialog.showModal();
  byId('add-device-address')?.focus();
});
byId('add-device-form')?.addEventListener('submit', async (event) => {
  event.preventDefault();
  const payload = {
    name: byId('add-device-name').value.trim(),
    address: byId('add-device-address').value.trim(),
    port: Number(byId('add-device-port').value || 47989)
  };
  if (await run(() => api.addRemoteHost(payload), (msg) => setStatusMessage('add-device-feedback', msg))) {
    if (addDeviceDialog.open) addDeviceDialog.close();
  }
});

byId('client-pair-cancel')?.addEventListener('click', () => {
  clientPairDialog?.close();
});
clientPairDialog?.addEventListener('close', () => {
  const pinEl = byId('client-pair-pin');
  setText('client-pair-pin', '----');
  if (pinEl) pinEl.hidden = false;
  if (activeClientPair) {
    activeClientPair = null;
    void api?.cancelRemotePairing?.();
  }
});

byId('launch-stream-form')?.addEventListener('submit', async (event) => {
  event.preventDefault();
  if (!activeLaunchDevice) return;
  const appSelect = byId('launch-stream-app');
  const modeSelect = byId('launch-stream-mode');
  const appId = Number(appSelect.value);
  const selectedOpt = appSelect.options?.[appSelect.selectedIndex];
  const payload = {
    hostId: activeLaunchDevice.id,
    appId,
    appTitle: selectedOpt?.textContent || '',
    displayMode: modeSelect.value || 'primary'
  };
  if (await run(() => api.startRemoteStream(payload), (msg) => setStatusMessage('launch-stream-error', msg))) {
    if (launchStreamDialog.open) launchStreamDialog.close();
  }
});
launchStreamDialog?.addEventListener('close', () => { activeLaunchDevice = null; });

byId('recent-connect')?.addEventListener('click', () => {
  const hostId = byId('recent-connect')?.dataset.hostId;
  const device = state?.remoteDevices?.find(d => d.id === hostId);
  if (!device) return;
  if (device.paired) void startQuickStream(device);
  else void startClientPairing(device);
});
byId('recent-apps')?.addEventListener('click', () => {
  const hostId = byId('recent-apps')?.dataset.hostId;
  const device = state?.remoteDevices?.find(d => d.id === hostId);
  if (device) void openLaunchDialog(device);
});
byId('stop-remote-stream')?.addEventListener('click', () => {
  void run(() => api.stopRemoteStream({ cancelRemote: false }));
});

byId('summary-host-switch')?.addEventListener('click', toggleAllowRemoteControl);
byId('host-allow-switch')?.addEventListener('click', toggleAllowRemoteControl);

// EasyTier summary & host card controls
async function copyEasyTierInviteToken(report = (msg, isError) => setEasyTierFeedback(msg, { isError })) {
  if (!state || busy || !api?.getEasyTierInvite || !api?.copyText) return;
  await run(async () => {
    const token = await api.getEasyTierInvite();
    await api.copyText(token);
    setEasyTierFeedback('', { key: 'easytierInviteCopied', isError: false });
    showNotice(t('easytierInviteCopied'), { tone: 'info', key: 'easytierInviteCopied' });
    return state;
  }, (msg) => report(msg, true));
}

function promptRegenerateEasyTier({ useNotice = false } = {}) {
  if (!state || busy || !api?.regenerateEasyTier) return;
  ask({
    title: 'easytierRegenerateTitle',
    detail: 'easytierRegenerateDetail',
    label: 'easytierRegenerate',
    command: async () => {
      const ok = await run(() => api.regenerateEasyTier(), (msg) => {
        setEasyTierFeedback(msg, { isError: true });
        if (useNotice) showError(msg);
      });
      if (ok) {
        setEasyTierFeedback('', { key: 'easytierRegenerated', isError: false });
        if (useNotice) {
          showNotice(t('easytierRegenerated'), { tone: 'info', key: 'easytierRegenerated' });
        }
      }
    }
  });
}

byId('easytier-summary-switch')?.addEventListener('click', () => {
  if (!state || busy || state.easytier?.available !== true || !api?.setEasyTierEnabled) return;
  const nextEnabled = state.easytier.enabled !== true;
  const configuredPeers = Array.isArray(state.easytier.customPeers) ? state.easytier.customPeers : [];
  if (nextEnabled && configuredPeers.length === 0) {
    const details = byId('easytier-details');
    if (details) details.open = true;
    byId('easytier-peers-input')?.focus?.();
    setEasyTierFeedback('', { key: 'easytierNodeRequiredPrompt', isError: true });
    return;
  }
  setEasyTierFeedback('', { isError: false });
  void run(() => api.setEasyTierEnabled(nextEnabled), (msg) => setEasyTierFeedback(msg, { isError: true }));
});
byId('easytier-copy-invite')?.addEventListener('click', () => {
  void copyEasyTierInviteToken();
});
byId('easytier-regenerate')?.addEventListener('click', () => {
  promptRegenerateEasyTier();
});
byId('easytier-import-form')?.addEventListener('submit', async (event) => {
  event.preventDefault();
  if (!state || busy || !api?.importEasyTierInvite) return;
  const input = byId('easytier-invite-input');
  const rawToken = String(input?.value || '').trim();
  const ok = await run(
    () => api.importEasyTierInvite(rawToken),
    (msg) => setEasyTierFeedback(msg, { isError: true })
  );
  if (ok) {
    if (input) input.value = '';
    easytierPeersDirty = false;
    setEasyTierFeedback('', { key: 'easytierImportSuccess', isError: false });
  }
});
byId('easytier-peers-input')?.addEventListener('input', () => {
  easytierPeersDirty = true;
});
byId('easytier-peers-form')?.addEventListener('submit', async (event) => {
  event.preventDefault();
  if (!state || busy || !api?.setEasyTierPeers) return;
  const rawPeers = String(byId('easytier-peers-input')?.value || '');
  const isEmpty = !rawPeers.trim();
  const shouldConnect = !isEmpty && state.easytier?.enabled !== true && Boolean(api?.setEasyTierEnabled);
  const ok = await run(
    async () => {
      const saved = await api.setEasyTierPeers(rawPeers);
      if (shouldConnect) {
        return api.setEasyTierEnabled(true);
      }
      return saved;
    },
    (msg) => setEasyTierFeedback(msg, { isError: true })
  );
  if (ok) {
    easytierPeersDirty = false;
    const key = isEmpty
      ? 'easytierPeersCleared'
      : shouldConnect
        ? 'easytierPeersSavedConnecting'
        : 'easytierPeersSaved';
    setEasyTierFeedback('', { key, isError: false });
  }
});
byId('easytier-host-toggle')?.addEventListener('click', () => {
  if (!state || busy || state.easytier?.available !== true || !api?.setEasyTierEnabled) return;
  const nextEnabled = state.easytier.enabled !== true;
  const configuredPeers = Array.isArray(state.easytier.customPeers) ? state.easytier.customPeers : [];
  if (nextEnabled && configuredPeers.length === 0) {
    setEasyTierFeedback('', { key: 'easytierHostNodeRequiredPrompt', isError: true });
    return;
  }
  setEasyTierFeedback('', { isError: false });
  void run(() => api.setEasyTierEnabled(nextEnabled), (msg) => setEasyTierFeedback(msg, { isError: true }));
});
byId('easytier-host-copy-invite')?.addEventListener('click', () => {
  void copyEasyTierInviteToken((msg) => {
    setEasyTierFeedback(msg, { isError: true });
    showError(msg);
  });
});
byId('easytier-host-regenerate')?.addEventListener('click', () => {
  promptRegenerateEasyTier({ useNotice: true });
});

// Tailscale summary card controls
byId('tailscale-summary-switch')?.addEventListener('click', () => {
  if (!state || busy || state.remoteAccess?.available !== true) return;
  void run(() => api.setRemoteAccessEnabled(state.remoteAccess.enabled !== true));
});
byId('tailscale-summary-login')?.addEventListener('click', () => {
  if (!state || busy) return;
  void run(() => api.loginRemoteAccess());
});
byId('tailscale-summary-copy')?.addEventListener('click', () => {
  const target = state?.remoteAccess?.displayAddress || state?.remoteAccess?.ip;
  if (!target || busy || !api?.copyText) return;
  void run(async () => {
    await api.copyText(target);
    showToast(t('remoteAccessCopied'), 'ok');
    return state;
  });
});
byId('tailscale-summary-logout')?.addEventListener('click', () => {
  if (!state || busy) return;
  ask({
    title: 'remoteAccessLogoutTitle',
    detail: 'remoteAccessLogoutDetail',
    label: 'remoteAccessSignOut',
    command: () => run(() => api.logoutRemoteAccess())
  });
});

// Client streaming settings form
async function saveClientStreamSettings({ resolutionOverride, requireValidCustom = false } = {}) {
  if (busy || !api?.setClientStreamSettings || !clientFields) return false;
  let resolution = resolutionOverride;
  if (!resolution) {
    if (clientFields.resolution?.value === 'custom') {
      const check = validateCustomResolutionInputs();
      if (!check.ok) {
        if (requireValidCustom) {
          setClientSettingsFeedback(t(check.errorKey), true, check.errorKey);
        }
        return false;
      }
      resolution = check.resolution;
    } else {
      resolution = clientFields.resolution?.value;
    }
  }
  const bitrateMbps = Number(clientFields.bitrateMbps?.value || 20);
  const remoteBitrateMbps = Number(clientFields.remoteBitrateMbps?.value || 30);
  const patch = {
    resolution,
    fps: Number(clientFields.fps?.value || 60),
    bitrateKbps: Math.round(bitrateMbps * 1000),
    remoteBitrateKbps: Math.round(remoteBitrateMbps * 1000),
    codec: clientFields.codec?.value,
    hdr: Boolean(clientFields.hdr?.checked),
    displayMode: clientFields.displayMode?.value,
    captureSystemKeys: Boolean(clientFields.captureSystemKeys?.checked),
    clipboardSync: clientFields.clipboardSync ? Boolean(clientFields.clipboardSync.checked) : true,
    micMode: clientFields.micMode?.value || 'auto',
    showStatsOverlay: Boolean(clientFields.showStatsOverlay?.checked),
    mouseMode: clientFields.mouseMode?.value,
    windowMode: clientFields.windowMode?.value,
    hostAudio: Boolean(clientFields.hostAudio?.checked)
  };
  const ok = await run(() => api.setClientStreamSettings(patch), (msg) => setClientSettingsFeedback(msg, true));
  if (ok) {
    customResolutionEditing = !PRESET_RESOLUTIONS.includes(resolution);
    setClientSettingsFeedback(t('clientSettingsSaved'), false, 'clientSettingsSaved');
  }
  return ok;
}

byId('client-settings-form')?.addEventListener('change', async (event) => {
  if (busy || !clientFields) return;
  const target = event?.target;
  const widthInput = byId('client-resolution-width');
  const heightInput = byId('client-resolution-height');
  const customBox = byId('client-resolution-custom');

  if (target === clientFields.resolution) {
    if (clientFields.resolution.value === 'custom') {
      customResolutionEditing = true;
      if (customBox) customBox.hidden = false;
      const dims = parseResolutionDims(state?.clientSettings?.resolution);
      if (widthInput && !widthInput.value) widthInput.value = String(dims.width);
      if (heightInput && !heightInput.value) heightInput.value = String(dims.height);
      setClientSettingsFeedback('', false);
      return;
    }
    customResolutionEditing = false;
    if (customBox) customBox.hidden = true;
    await saveClientStreamSettings({ resolutionOverride: clientFields.resolution.value });
    return;
  }

  if (target && (target === widthInput || target === heightInput)) {
    customResolutionEditing = true;
    const check = validateCustomResolutionInputs();
    if (check.ok) {
      await saveClientStreamSettings({ resolutionOverride: check.resolution });
    } else {
      setClientSettingsFeedback(t(check.errorKey), true, check.errorKey);
    }
    return;
  }

  if (clientFields.resolution?.value === 'custom') {
    const check = validateCustomResolutionInputs();
    if (check.ok) {
      await saveClientStreamSettings({ resolutionOverride: check.resolution });
    } else if (!target) {
      setClientSettingsFeedback(t(check.errorKey), true, check.errorKey);
    } else {
      await saveClientStreamSettings({ resolutionOverride: state?.clientSettings?.resolution || '2560x1440' });
    }
    return;
  }

  customResolutionEditing = false;
  await saveClientStreamSettings({ resolutionOverride: clientFields.resolution?.value });
});

byId('client-settings-form')?.addEventListener('submit', (event) => {
  event.preventDefault();
  void saveClientStreamSettings({ requireValidCustom: clientFields?.resolution?.value === 'custom' });
});

byId('client-resolution-apply')?.addEventListener('click', () => {
  void saveClientStreamSettings({ requireValidCustom: true });
});

byId('client-resolution-match-screen')?.addEventListener('click', () => {
  const { width, height } = getCurrentScreenResolution();
  customResolutionEditing = true;
  if (clientFields?.resolution) clientFields.resolution.value = 'custom';
  const customBox = byId('client-resolution-custom');
  if (customBox) customBox.hidden = false;
  const widthInput = byId('client-resolution-width');
  const heightInput = byId('client-resolution-height');
  if (widthInput) widthInput.value = String(width);
  if (heightInput) heightInput.value = String(height);
  void saveClientStreamSettings({ resolutionOverride: `${width}x${height}` });
});

// Existing Host handlers (fully preserved)
byId('confirm-action').addEventListener('click', () => {
  const command = confirmation?.command;
  confirmDialog.close();
  if (command) void command();
});
confirmDialog.addEventListener('close', () => { confirmation = undefined; });

byId('refresh').addEventListener('click', () => run(() => api.getState()));
byId('dismiss-notice').addEventListener('click', () => showError(''));
byId('retry-notice')?.addEventListener('click', () => {
  const retry = activeNoticeRetry;
  showNotice('');
  if (typeof retry === 'function') void retry();
});
byId('wan-mode-select')?.addEventListener('change', (ev) => {
  wanManualDirty = true;
  const manualGroup = byId('wan-manual-host-group');
  if (manualGroup) manualGroup.hidden = ev.target.value !== 'manual';
});
byId('wan-manual-host')?.addEventListener('input', () => {
  wanManualDirty = true;
});
const handleWanRefresh = async () => {
  if (typeof api.refreshPublicWan !== 'function') return;
  setStatusMessage('wan-feedback', '正在检测公网 IPv4 与 UPnP…');
  try {
    const next = await api.refreshPublicWan();
    if (next) render(next);
    setStatusMessage('wan-feedback', next?.publicWan?.label || '检测完成', !next?.publicWan?.reachable && next?.publicWan?.status !== 'cgnat');
  } catch (err) {
    setStatusMessage('wan-feedback', `检测失败：${errorText(err)}`, true);
  }
};
byId('wan-refresh-btn')?.addEventListener('click', () => { void handleWanRefresh(); });
byId('wan-config-form')?.addEventListener('submit', async (ev) => {
  ev.preventDefault();
  if (typeof api.setPublicWanConfig !== 'function') return;
  const mode = byId('wan-mode-select')?.value === 'manual' ? 'manual' : 'auto';
  const manualHost = (byId('wan-manual-host')?.value || '').trim();
  setStatusMessage('wan-feedback', '正在保存公网设置并重新验证…');
  try {
    const next = await api.setPublicWanConfig({ mode, manualHost });
    wanManualDirty = false;
    if (next) render(next);
    showToast('公网设置已保存', 'ok');
    setStatusMessage('wan-feedback', next?.publicWan?.label || '已保存');
  } catch (err) {
    setStatusMessage('wan-feedback', `保存失败：${errorText(err)}`, true);
  }
});
ui.addEventListener?.('click', () => {
  for (const menu of ui.querySelectorAll?.('.device-more-menu') || []) menu.hidden = true;
  for (const btn of ui.querySelectorAll?.('.device-more-btn') || []) btn.setAttribute('aria-expanded', 'false');
});
byId('refresh-apps').addEventListener('click', refreshApplications);
byId('add-stream-app').addEventListener('click', () => openApplication());
byId('stream-app-image-browse').addEventListener('click', async () => {
  if (!api || busy) return;
  const button = byId('stream-app-image-browse');
  button.disabled = true;
  try {
    const chosen = await api.pickCoverImage(applicationFields.imagePath.value);
    if (chosen) {
      applicationFields.imagePath.value = chosen;
      setStatusMessage('stream-app-feedback', '');
    }
  } catch (error) {
    setStatusMessage('stream-app-feedback', errorText(error));
  } finally {
    button.disabled = false;
  }
});
applicationDialog.addEventListener('close', () => { editingApplication = undefined; });
byId('stream-app-form').addEventListener('submit', async (event) => {
  event.preventDefault();
  if (!editingApplication || state?.phase !== 'running') return;
  const changes = { ...editingApplication };
  for (const [name, field] of Object.entries(applicationFields)) changes[name] = field.value;
  if (await run(() => api.saveApplication(changes), message => setStatusMessage('stream-app-feedback', message))) {
    if (applicationDialog.open) applicationDialog.close();
    await refreshApplications();
  }
});

byId('service-toggle').addEventListener('click', () => {
  if (!state || busy) return;
  if (state.phase !== 'running') {
    void run(() => api.start());
    return;
  }
  ask({
    title: 'restartServiceTitle',
    detail: 'restartServiceDetail',
    label: 'restartService',
    command: () => run(async () => {
      await api.stop();
      return api.start();
    })
  });
});

byId('legacy-pair').addEventListener('click', () => openPairing({ id: null }));
byId('pair-queue-prev')?.addEventListener('click', () => stepPairDialogQueue(-1));
byId('pair-queue-next')?.addEventListener('click', () => stepPairDialogQueue(1));
byId('pair-pin')?.addEventListener('input', (event) => {
  const cleaned = String(event.target.value || '').replace(/\D+/g, '').slice(0, 4);
  if (event.target.value !== cleaned) event.target.value = cleaned;
});
byId('reject-pin')?.addEventListener('click', async () => {
  if (busy || !currentPairing || currentPairing.id === null) return;
  const targetId = currentPairing.id;
  const ok = await run(() => api.cancelPairing(targetId), (message) => setStatusMessage('pair-feedback', message));
  if (!ok) return;
  const remaining = state?.phase === 'running' ? (state.pairings ?? []) : [];
  if (remaining.length > 0) {
    openPairing(remaining[0]);
  } else if (pairDialog.open) {
    pairDialog.close();
  }
});
pairDialog.addEventListener('close', () => {
  currentPairing = undefined;
  pairValidationFailed = false;
  pairExpired = false;
  pairSubmitting = false;
  pairSubmitFailed = false;
  byId('pair-pin').value = '';
});
byId('pin-form').addEventListener('submit', async (event) => {
  event.preventDefault();
  if (!currentPairing || pairExpired) return;
  const name = byId('pair-name').value.trim();
  const pin = String(byId('pair-pin').value || '').replace(/\D+/g, '').slice(0, 4);
  if (!name || !/^[0-9]{4}$/.test(pin)) {
    pairValidationFailed = true;
    renderPairing();
    return;
  }
  pairValidationFailed = false;
  pairSubmitting = true;
  setStatusMessage('pair-feedback', t('pairingPopupVerifying'));
  const submittedId = currentPairing.id;
  const success = await run(() => api.approvePairing({
    id: submittedId,
    pin,
    name
  }), () => {
    if (submittedId !== null) failedPairingIds.add(submittedId);
    pairSubmitFailed = submittedId !== null;
    pairExpired = submittedId !== null;
    setStatusMessage('pair-feedback', t('pairingPopupWrongPin'));
  });
  pairSubmitting = false;
  if (success) {
    const remaining = state?.phase === 'running' ? (state.pairings ?? []) : [];
    if (remaining.length > 0) {
      openPairing(remaining[0]);
    } else if (pairDialog.open) {
      pairDialog.close();
    }
  } else {
    renderPairing();
  }
});

byId('host-port')?.addEventListener('input', () => {
  hostPortDirty = true;
  if (hostPortFeedback.isError || hostPortFeedback.key === 'hostPortSaved') {
    setHostPortFeedback('');
  }
  if (state) renderHostPort(state);
});
byId('host-port-preset')?.addEventListener('click', () => {
  const input = byId('host-port');
  if (!input) return;
  input.value = '48989';
  hostPortDirty = true;
  if (state) renderHostPort(state);
});
byId('host-port-reset')?.addEventListener('click', () => {
  const input = byId('host-port');
  if (!input) return;
  input.value = '47989';
  hostPortDirty = true;
  if (state) renderHostPort(state);
});
byId('host-port-form')?.addEventListener('submit', async (event) => {
  event.preventDefault();
  const parsed = parseHostPortInput(byId('host-port')?.value);
  if (!parsed.ok) {
    setHostPortFeedback('', { key: parsed.errorKey, values: parsed.errorValues, isError: true });
    return;
  }
  await applyHostPort(parsed.port);
});
byId('host-port-conflict-switch')?.addEventListener('click', () => {
  if (!state?.portConflict) return;
  void applyHostPort(suggestedConflictPort(state.portConflict));
});
byId('host-port-conflict-settings')?.addEventListener('click', openHostPortSettings);
byId('summary-port-conflict-switch')?.addEventListener('click', () => {
  if (!state?.portConflict) return;
  void applyHostPort(suggestedConflictPort(state.portConflict));
});
byId('summary-port-conflict-settings')?.addEventListener('click', openHostPortSettings);

function markStreamFormDirty() {
  streamDirty = true;
  streamApplied = false;
  if (state) renderStream(state);
}
byId('stream-form').addEventListener('input', markStreamFormDirty);
byId('stream-form').addEventListener('change', markStreamFormDirty);
byId('stream-form').addEventListener('submit', (event) => {
  event.preventDefault();
  const changes = {
    encoder: fields.encoder.value,
    encodingQualityPreset: fields.encodingQualityPreset?.value || 'auto',
    maxBitrateMbps: Number(fields.maxBitrateMbps.value),
    hevc: fields.hevc.value,
    av1: fields.av1.value,
    audio: fields.audio.checked,
    adaptiveStreaming: fields.adaptiveStreaming ? fields.adaptiveStreaming.checked : true,
    clipboardSync: fields.clipboardSync ? fields.clipboardSync.checked : true,
    micForwarding: fields.micForwarding ? fields.micForwarding.checked : true
  };
  const selected = byId('source');
  if (!selected.disabled && selected.value === 'primary' && state.outputId) changes.source = 'primary';
  if (!selected.disabled && selected.value === 'virtual' &&
      state.display?.outputId?.toLowerCase() !== state.outputId?.toLowerCase()) changes.source = 'virtual';
  const apply = async () => {
    if (await run(() => api.saveSettings(changes))) {
      streamDirty = false;
      streamApplied = true;
      render();
    }
  };
  if (state?.sessions === null || state?.sessions?.length) {
    ask({
      title: 'applySettingsTitle',
      detail: 'applySettingsDetail',
      label: 'saveAndApply',
      command: apply
    });
  } else {
    void apply();
  }
});

byId('open-preferences').addEventListener('click', () => {
  setStatusMessage('preferences-feedback', '');
  preferencesDialog.showModal();
});
byId('virtual-mic-action')?.addEventListener('click', async () => {
  if (busy) return;
  const isWinPlatform = state?.platform === 'win32';
  const installed = Boolean(state?.virtualMic?.installed);
  if (isWinPlatform) {
    setStatusMessage('virtual-mic-feedback', t('winVirtualMicInstalling'));
    const ok = await run(
      () => api.installVirtualMic(),
      (msg) => setStatusMessage('virtual-mic-feedback', msg, true)
    );
    if (ok) {
      const ready = Boolean(state?.virtualMic?.endpointsReady || state?.virtualMic?.installed);
      const needsReboot = Boolean(state?.virtualMic?.needsReboot);
      const feedbackKey = ready
        ? 'winVirtualMicInstalledFeedback'
        : (needsReboot ? 'winVirtualMicInstalledNeedsRebootFeedback' : 'winVirtualMicInstalledFeedback');
      setStatusMessage('virtual-mic-feedback', t(feedbackKey));
    }
    return;
  }
  setStatusMessage('virtual-mic-feedback', t(installed ? 'virtualMicUninstalling' : 'virtualMicInstalling'));
  const ok = await run(
    () => installed ? api.uninstallVirtualMic() : api.installVirtualMic(),
    (msg) => setStatusMessage('virtual-mic-feedback', msg, true)
  );
  if (ok) {
    const needsReboot = Boolean(state?.virtualMic?.needsReboot);
    const feedbackKey = installed
      ? (needsReboot ? 'virtualMicUninstalledNeedsRebootFeedback' : 'virtualMicUninstalledFeedback')
      : (needsReboot ? 'virtualMicInstalledNeedsRebootFeedback' : 'virtualMicInstalledFeedback');
    setStatusMessage('virtual-mic-feedback', t(feedbackKey));
  }
});
async function updatePreferences() {
  if (busy || !state?.preferences) return;
  const changes = {
    theme: byId('theme').value,
    launchAtLogin: byId('launch-login').checked,
    pairingPopupEnabled: byId('pairing-popup-enabled').checked,
    language: byId('language').value
  };
  pendingLanguage = changes.language;
  try {
    return await run(() => api.setPreferences(changes), (message) => setStatusMessage('preferences-feedback', message));
  } finally {
    pendingLanguage = undefined;
    render();
  }
}
byId('theme').addEventListener('change', updatePreferences);
byId('language').addEventListener('change', updatePreferences);
byId('launch-login').addEventListener('change', updatePreferences);
byId('pairing-popup-enabled').addEventListener('change', updatePreferences);
byId('open-logs').addEventListener('click', () => {
  run(() => api.openLogs(), (message) => setStatusMessage('preferences-feedback', message));
});

// ---- QLink v5.0 In-App 1-Tap Updater UI ----
let latestDesktopUpdate = null;
const checkUpdateBtn = byId('check-update-btn');
const installUpdateBtn = byId('install-update-btn');
const updateProgressEl = byId('update-progress');

if (typeof api.onUpdaterProgress === 'function') {
  api.onUpdaterProgress((prog) => {
    if (updateProgressEl && Number.isFinite(Number(prog?.percent))) {
      updateProgressEl.hidden = false;
      updateProgressEl.value = Math.max(0, Math.min(100, Number(prog.percent)));
    }
    if (prog?.message) {
      setStatusMessage('preferences-feedback', prog.message);
    }
  });
}

checkUpdateBtn?.addEventListener('click', async () => {
  if (typeof api.updaterCheck !== 'function') return;
  checkUpdateBtn.disabled = true;
  if (installUpdateBtn) installUpdateBtn.hidden = true;
  if (updateProgressEl) updateProgressEl.hidden = true;
  setStatusMessage('preferences-feedback', t('updateChecking'));
  try {
    const res = await api.updaterCheck();
    if (!res?.ok) {
      setStatusMessage('preferences-feedback', t('updateFailed', { error: res?.error || 'unknown' }), true);
    } else if (res.hasUpdate) {
      latestDesktopUpdate = res;
      if (installUpdateBtn) installUpdateBtn.hidden = false;
      setStatusMessage('preferences-feedback', t('updateAvailable', { version: res.version || '' }));
    } else {
      latestDesktopUpdate = null;
      setStatusMessage('preferences-feedback', t('updateUpToDate', { version: res.currentVersion || state?.version || '5.0.0' }));
    }
  } catch (err) {
    setStatusMessage('preferences-feedback', t('updateFailed', { error: err?.message || String(err) }), true);
  } finally {
    checkUpdateBtn.disabled = false;
  }
});

installUpdateBtn?.addEventListener('click', async () => {
  if (typeof api.updaterDownloadAndInstall !== 'function') return;
  installUpdateBtn.disabled = true;
  if (checkUpdateBtn) checkUpdateBtn.disabled = true;
  if (updateProgressEl) {
    updateProgressEl.hidden = false;
    updateProgressEl.value = 0;
  }
  try {
    const res = await api.updaterDownloadAndInstall();
    if (!res?.ok) {
      setStatusMessage('preferences-feedback', res?.error || '更新失败', true);
    } else {
      setStatusMessage('preferences-feedback', res.message || '更新安装包已启动');
    }
  } catch (err) {
    setStatusMessage('preferences-feedback', err?.message || String(err), true);
  } finally {
    installUpdateBtn.disabled = false;
    if (checkUpdateBtn) checkUpdateBtn.disabled = false;
  }
});

// ---- QLink v5.0 Remote Wake (WoL + Bemfa ESP8266 4-Step Wizard) UI ----
const powerWakeDialog = byId('power-wake-dialog');
let activePowerDevice = null;

function setPowerFeedback(message, isError = false) {
  const el = byId('power-wake-feedback');
  if (!el) return;
  el.className = isError ? 'inline-message error' : 'inline-message';
  setStatusMessage('power-wake-feedback', message);
}

async function openPowerWakeDialog(device) {
  if (!powerWakeDialog || !device) return;
  activePowerDevice = device;
  const labelEl = byId('power-wake-device-label');
  if (labelEl) labelEl.textContent = `${device.name} (${device.address || device.id})`;
  setPowerFeedback('');
  const topicsSel = byId('power-discovered-topics');
  if (topicsSel) {
    topicsSel.hidden = true;
    topicsSel.replaceChildren();
  }
  const uidInput = byId('power-bemfa-uid');
  const topicInput = byId('power-bemfa-topic');
  const protoSel = byId('power-bemfa-proto');
  const macInput = byId('power-wol-mac');
  if (uidInput) {
    uidInput.value = '';
    uidInput.placeholder = '输入 32 位巴法云私钥 (UID)';
  }
  if (topicInput) topicInput.value = '';
  if (protoSel) protoSel.value = '1';
  if (macInput) macInput.value = device.mac || '';

  if (typeof api.powerGetConfigs === 'function') {
    try {
      const all = await api.powerGetConfigs();
      const cfg = all?.[device.id] || all?.default || null;
      if (cfg) {
        if (uidInput && cfg.bemfa?.uidConfigured) {
          uidInput.placeholder = '已加密保存（DPAPI），留空保持不变';
        }
        if (topicInput && cfg.bemfa?.topic) topicInput.value = cfg.bemfa.topic;
        if (protoSel && cfg.bemfa?.protocolType) protoSel.value = String(cfg.bemfa.protocolType);
        if (macInput && cfg.wol?.mac) macInput.value = cfg.wol.mac;
      }
    } catch {
      // Ignore load errors.
    }
  }
  powerWakeDialog.showModal();
}

async function triggerQuickRemoteWake(device) {
  if (!device || typeof api.powerExecuteAction !== 'function') return;
  const isOnline = isDeviceAvailable(device, state);
  if (isOnline) {
    showToast(`「${device.name}」当前已在线，无需发送开机指令`, 'info');
    return;
  }
  try {
    const res = await api.powerExecuteAction({
      hostId: device.id,
      action: 'boot',
      isHostOnline: isOnline
    });
    if (!res?.ok) {
      await openPowerWakeDialog(device);
      setPowerFeedback(res?.message || res?.error || '请先配置巴法云开机卡或 WoL MAC', true);
    } else {
      showToast(res.message || `已向 ${device.name} 发送远程开机指令`, 'ok');
    }
  } catch (err) {
    await openPowerWakeDialog(device);
    setPowerFeedback(err?.message || String(err), true);
  }
}

byId('power-discover-btn')?.addEventListener('click', async () => {
  if (typeof api.powerDiscoverBemfa !== 'function') return;
  const btn = byId('power-discover-btn');
  const uid = (byId('power-bemfa-uid')?.value || '').trim();
  if (!uid) {
    setPowerFeedback('请先粘贴 32 位巴法云私钥 (UID)', true);
    return;
  }
  if (btn) btn.disabled = true;
  setPowerFeedback('正在向巴法云拉取已绑定的开机卡主题…');
  try {
    const res = await api.powerDiscoverBemfa({ uid });
    if (!res?.ok || !Array.isArray(res.devices) || res.devices.length === 0) {
      setPowerFeedback(res?.message || res?.error || '未找到开机卡主题，请确认私钥正确', true);
      return;
    }
    const topicsSel = byId('power-discovered-topics');
    if (topicsSel) {
      topicsSel.replaceChildren();
      for (const dev of res.devices) {
        const opt = ui.createElement('option');
        opt.value = `${dev.topic}|${dev.protocolType || 1}`;
        opt.textContent = `${dev.name || dev.topic} (${dev.topic} · ${dev.online ? '在线' : '离线'})`;
        topicsSel.append(opt);
      }
      topicsSel.hidden = false;
      const first = res.devices[0];
      if (byId('power-bemfa-topic')) byId('power-bemfa-topic').value = first.topic || '';
      if (byId('power-bemfa-proto')) byId('power-bemfa-proto').value = String(first.protocolType || 1);
    }
    setPowerFeedback(`已自动发现 ${res.devices.length} 个巴法云设备`);
  } catch (err) {
    setPowerFeedback(err?.message || '拉取巴法云设备失败', true);
  } finally {
    if (btn) btn.disabled = false;
  }
});

byId('power-discovered-topics')?.addEventListener('change', (ev) => {
  const [topic, proto] = String(ev.target.value || '').split('|');
  if (topic && byId('power-bemfa-topic')) byId('power-bemfa-topic').value = topic;
  if (proto && byId('power-bemfa-proto')) byId('power-bemfa-proto').value = proto;
});

byId('power-verify-btn')?.addEventListener('click', async () => {
  if (typeof api.powerVerifyBemfa !== 'function' || !activePowerDevice) return;
  const btn = byId('power-verify-btn');
  const uid = (byId('power-bemfa-uid')?.value || '').trim();
  const topic = (byId('power-bemfa-topic')?.value || '').trim();
  const protocolType = Number(byId('power-bemfa-proto')?.value || 1);
  if (!topic) {
    setPowerFeedback('请填写巴法云主题名称', true);
    return;
  }
  if (btn) btn.disabled = true;
  setPowerFeedback('正在检测开机卡在线状态…');
  try {
    const res = await api.powerVerifyBemfa({ hostId: activePowerDevice.id, uid, topic, protocolType });
    setPowerFeedback(res?.message || (res?.online ? '开机卡在线，可远程唤醒' : '开机卡当前离线'), !res?.ok);
  } catch (err) {
    setPowerFeedback(err?.message || '检测开机卡失败', true);
  } finally {
    if (btn) btn.disabled = false;
  }
});

byId('power-wake-form')?.addEventListener('submit', async (ev) => {
  ev.preventDefault();
  if (typeof api.powerSaveConfig !== 'function' || !activePowerDevice) return;
  const saveBtn = ev.submitter || null;
  const uid = (byId('power-bemfa-uid')?.value || '').trim();
  const topic = (byId('power-bemfa-topic')?.value || '').trim();
  const protocolType = Number(byId('power-bemfa-proto')?.value || 1);
  const mac = (byId('power-wol-mac')?.value || '').trim();
  const cfg = {
    bemfa: {
      enabled: Boolean(topic),
      ...(uid ? { uid } : {}),
      topic,
      protocolType
    },
    wol: {
      enabled: Boolean(mac),
      mac
    }
  };
  if (saveBtn) saveBtn.disabled = true;
  try {
    await api.powerSaveConfig({ hostId: activePowerDevice.id, config: cfg });
    setPowerFeedback('远程开机配置已加密保存（DPAPI）');
  } catch (err) {
    setPowerFeedback(err?.message || '保存配置失败', true);
  } finally {
    if (saveBtn) saveBtn.disabled = false;
  }
});

byId('power-wake-now-btn')?.addEventListener('click', async () => {
  if (typeof api.powerExecuteAction !== 'function' || !activePowerDevice) return;
  const btn = byId('power-wake-now-btn');
  const isOnline = isDeviceAvailable(activePowerDevice, state);
  if (isOnline) {
    setPowerFeedback('该设备当前已在线，无需发送开机指令（为防止误按关机已拦截）。', true);
    return;
  }
  if (btn) btn.disabled = true;
  setPowerFeedback('正在发送远程开机指令…');
  try {
    const res = await api.powerExecuteAction({
      hostId: activePowerDevice.id,
      action: 'boot',
      isHostOnline: isOnline
    });
    setPowerFeedback(res?.message || (res?.ok ? '远程开机指令已发送' : '发送失败'), !res?.ok);
  } catch (err) {
    setPowerFeedback(err?.message || '发送开机指令失败', true);
  } finally {
    if (btn) btn.disabled = false;
  }
});

byId('power-force-reboot-btn')?.addEventListener('click', () => {
  if (typeof api.powerExecuteAction !== 'function' || !activePowerDevice) return;
  const targetDevice = activePowerDevice;
  const btn = byId('power-force-reboot-btn');
  const deviceLabel = targetDevice.name || targetDevice.address || '目标设备';
  ask({
    title: 'forceRebootConfirmTitle',
    detail: 'forceRebootConfirmDetail',
    values: { device: deviceLabel },
    label: 'forceRebootConfirmAction',
    command: async () => {
      const isOnline = isDeviceAvailable(targetDevice, state);
      if (btn) btn.disabled = true;
      setPowerFeedback('正在执行两段式强制重启（断电 -> 延迟重通电）…');
      try {
        const res = await api.powerExecuteAction({
          hostId: targetDevice.id,
          action: 'force-reboot',
          allowForce: true,
          isHostOnline: isOnline
        });
        setPowerFeedback(res?.message || (res?.ok ? '强制重启指令已发送' : '发送失败'), !res?.ok);
      } catch (err) {
        setPowerFeedback(err?.message || '强制重启失败', true);
      } finally {
        if (btn) btn.disabled = false;
      }
    }
  });
});

function setLogsFeedback(message, isError = false) {
  const target = byId('logs-feedback');
  if (!target) return;
  target.className = isError ? 'inline-message error' : 'inline-message';
  setStatusMessage('logs-feedback', message);
}

function renderLogFilterButtons() {
  for (const button of logSourceButtons) {
    button.setAttribute('aria-pressed', String(button.dataset.logSource === currentLogSource));
  }
}

function updateLogButtons() {
  const refreshBtn = byId('logs-refresh');
  const copyBtn = byId('logs-copy');
  const exportBtn = byId('logs-export');
  if (refreshBtn) refreshBtn.disabled = logsLoading;
  if (copyBtn) copyBtn.disabled = logsLoading || !currentLogText;
  if (exportBtn) exportBtn.disabled = logsLoading;
}

async function loadLogs() {
  if (!api?.getLogs || logsLoading) return;
  logsLoading = true;
  const output = byId('logs-output');
  if (output && !currentLogText) {
    output.textContent = t('logsLoading');
  }
  updateLogButtons();
  try {
    const result = await api.getLogs({ source: currentLogSource, maxLines: 200 });
    const entries = Array.isArray(result?.entries) ? result.entries : [];
    const formatted = entries
      .map((entry) => (currentLogSource === 'all' ? `[${entry.source}] ${entry.text}` : entry.text))
      .join('\n');
    currentLogText = formatted;
    if (output) {
      output.textContent = formatted || t('logsEmpty');
      output.scrollTop = output.scrollHeight || 0;
    }
  } catch (error) {
    setLogsFeedback(errorText(error), true);
  } finally {
    logsLoading = false;
    updateLogButtons();
  }
}

byId('view-logs')?.addEventListener('click', () => {
  if (!logsDialog) return;
  setLogsFeedback('', false);
  renderLogFilterButtons();
  logsDialog.showModal();
  void loadLogs();
});

for (const button of logSourceButtons) {
  button.addEventListener('click', () => {
    currentLogSource = button.dataset.logSource || 'all';
    setLogsFeedback('', false);
    renderLogFilterButtons();
    void loadLogs();
  });
}

byId('logs-refresh')?.addEventListener('click', () => {
  setLogsFeedback('', false);
  void loadLogs();
});

byId('logs-copy')?.addEventListener('click', async () => {
  if (!currentLogText || !api?.copyText) return;
  try {
    await api.copyText(currentLogText);
    setLogsFeedback(t('logsCopied'), false);
  } catch (error) {
    setLogsFeedback(errorText(error), true);
  }
});

byId('logs-export')?.addEventListener('click', async () => {
  if (!api?.exportLogs) return;
  try {
    const res = await api.exportLogs();
    if (res && !res.canceled) {
      setLogsFeedback(t('logsExported'), false);
    }
  } catch (error) {
    setLogsFeedback(errorText(error), true);
  }
});

byId('logs-open-folder')?.addEventListener('click', async () => {
  if (!api?.openLogs) return;
  try {
    await api.openLogs();
  } catch (error) {
    setLogsFeedback(errorText(error), true);
  }
});

byId('display-toggle')?.addEventListener('click', () => {
  if (!state || busy || state.display?.controllable !== true) return;
  const nextEnabled = state.display?.enabled !== true;
  const apply = () => run(() => api.applyVirtualDisplay({ enabled: nextEnabled }));
  if (!nextEnabled && state.sessions?.length) {
    ask({
      title: 'disableDisplayTitle',
      detail: 'disableDisplayDetail',
      label: 'disableVirtualDisplay',
      command: apply
    });
  } else {
    void apply();
  }
});

byId('display-mode-apply')?.addEventListener('click', () => {
  if (!state || busy || state.display?.controllable !== true) return;
  const parsed = parseModeKey(byId('display-mode-select')?.value);
  if (!parsed) return;
  void run(() => api.applyVirtualDisplay({ enabled: true, ...parsed }));
});

byId('display-sync-switch')?.addEventListener('click', () => {
  if (!state || busy || state.phase !== 'running' || state.display?.available !== true || typeof state.display?.syncResolution !== 'boolean') return;
  const nextSync = state.display.syncResolution !== true;
  void run(() => api.applyVirtualDisplay({ syncResolution: nextSync }));
});

byId('remote-access-toggle')?.addEventListener('click', () => {
  if (!state || busy || state.remoteAccess?.available !== true) return;
  const nextEnabled = state.remoteAccess.enabled !== true;
  void run(() => api.setRemoteAccessEnabled(nextEnabled));
});

byId('remote-access-login')?.addEventListener('click', () => {
  if (!state || busy) return;
  void run(() => api.loginRemoteAccess());
});

byId('remote-access-copy')?.addEventListener('click', () => {
  const target = state?.remoteAccess?.displayAddress || state?.remoteAccess?.ip;
  if (!target || busy || !api?.copyText) return;
  void run(async () => {
    await api.copyText(target);
    showToast(t('remoteAccessCopied'), 'ok');
    return state;
  });
});

byId('remote-access-logout')?.addEventListener('click', () => {
  if (!state || busy) return;
  ask({
    title: 'remoteAccessLogoutTitle',
    detail: 'remoteAccessLogoutDetail',
    label: 'remoteAccessSignOut',
    command: () => run(() => api.logoutRemoteAccess())
  });
});

function reportPermissionFeedback(key, values) {
  return message => { permissionFeedback = message ? { key, values } : undefined; };
}

function openMacSettings(id) {
  const pane = id === 'system_audio' ? 'screen_recording' : id;
  return run(() => api.openPermissionSettings(id), reportPermissionFeedback('permissionManualPath',
    () => ({ permission: t(PERMISSION_LABELS[pane]) })));
}

function triggerPermissionAction(id, { openSettingsOnly = false } = {}) {
  if (openSettingsOnly || state?.phase !== 'running') {
    return openMacSettings(id);
  }
  requestedPermissions.add(id);
  return run(() => api.requestPermission(id), reportPermissionFeedback('permissionRequestFailed'));
}

function restartPermissionEngine() {
  if (!busy && api?.restartHost) {
    const report = permissionGuideDialog?.open
      ? (message) => { permissionFeedback = message || undefined; }
      : showError;
    void run(() => api.restartHost(), report);
  }
}

async function markPermissionGuideComplete() {
  if (!api?.setPreferences || state?.preferences?.permissionGuide?.complete) return;
  try {
    receiveState(await api.setPreferences({ permissionGuide: { step: 4, complete: true } }));
  } catch {
    // Non-blocking persistence; closing the guide should never freeze the UI.
  }
}

byId('permission-guide-open')?.addEventListener('click', () => {
  if (busy || !permissionGuideDialog) return;
  permissionFeedback = undefined;
  render();
  permissionGuideDialog.showModal();
});

byId('permission-guide-close')?.addEventListener('click', () => {
  permissionGuideDialog?.close();
});

permissionGuideDialog?.addEventListener('close', () => {
  void markPermissionGuideComplete();
});

byId('permission-card-restart')?.addEventListener('click', restartPermissionEngine);

byId('permission-drag-tile')?.addEventListener('dragstart', (event) => {
  event.preventDefault();
  api?.startAppDrag?.();
});

byId('reveal-app-finder')?.addEventListener('click', () => {
  if (busy || !api?.revealAppInFinder) return;
  void api.revealAppInFinder();
});

byId('restart-engine-permissions')?.addEventListener('click', restartPermissionEngine);

// --- Dual-Pane File Manager ---
const fileManagerDialog = byId('file-manager-dialog');
const fmState = {
  device: null,
  localDir: '',
  localParent: '',
  localEntries: [],
  localSelected: new Set(),
  remoteRoots: [],
  remoteQuickPaths: [],
  remoteRoot: '',
  remotePath: '',
  remoteEntries: [],
  remoteSelected: new Map(),
  transferring: false
};

function formatBytesShort(bytes) {
  const n = Number(bytes || 0);
  if (!Number.isFinite(n) || n <= 0) return '0 B';
  if (n < 1024) return `${n} B`;
  if (n < 1024 * 1024) return `${(n / 1024).toFixed(1)} KB`;
  if (n < 1024 * 1024 * 1024) return `${(n / (1024 * 1024)).toFixed(1)} MB`;
  return `${(n / (1024 * 1024 * 1024)).toFixed(2)} GB`;
}

function setFmFeedback(message, isError = false) {
  const el = byId('fm-feedback');
  if (!el) return;
  el.textContent = message || '';
  el.hidden = !message;
  el.classList.toggle('error-text', Boolean(isError));
}

function updateFmSelectionButtons() {
  const localSelEl = byId('fm-local-selected');
  const remoteSelEl = byId('fm-remote-selected');
  const uploadBtn = byId('fm-upload-btn');
  const downloadBtn = byId('fm-download-btn');
  if (localSelEl) localSelEl.textContent = fmState.localSelected.size > 0 ? `已选 ${fmState.localSelected.size} 项` : '双击进入文件夹';
  if (remoteSelEl) remoteSelEl.textContent = fmState.remoteSelected.size > 0 ? `已选 ${fmState.remoteSelected.size} 项` : '双击进入文件夹';
  if (uploadBtn) uploadBtn.disabled = fmState.transferring || fmState.localSelected.size === 0 || !fmState.remoteRoot || fmState.remoteRoot === '__drives__';
  if (downloadBtn) downloadBtn.disabled = fmState.transferring || fmState.remoteSelected.size === 0 || !fmState.remoteRoot || fmState.remoteRoot === '__drives__';
}

function renderFmLocalList(quickPaths = []) {
  const quickEl = byId('fm-local-quick');
  if (quickEl && quickPaths.length > 0) {
    quickEl.replaceChildren();
    for (const q of quickPaths) {
      const btn = ui.createElement('button');
      btn.type = 'button';
      btn.className = 'button small';
      btn.textContent = q.label;
      btn.addEventListener('click', () => { void loadFmLocal(q.path); });
      quickEl.append(btn);
    }
  }
  const pathEl = byId('fm-local-path');
  if (pathEl) pathEl.value = fmState.localDir || '';
  const upBtn = byId('fm-local-up');
  if (upBtn) upBtn.disabled = !fmState.localDir;

  const list = byId('fm-local-list');
  if (!list) return;
  list.replaceChildren();
  if (fmState.localEntries.length === 0) {
    const empty = ui.createElement('li');
    empty.className = 'muted small-text fm-empty-row';
    empty.textContent = '空文件夹';
    list.append(empty);
  } else {
    const isDrivesView = !fmState.localDir;
    for (const entry of fmState.localEntries) {
      const li = ui.createElement('li');
      li.className = 'fm-item';
      const cb = ui.createElement('input');
      cb.type = 'checkbox';
      cb.disabled = isDrivesView;
      cb.checked = !isDrivesView && fmState.localSelected.has(entry.path);
      cb.addEventListener('click', (e) => e.stopPropagation());
      cb.addEventListener('change', () => {
        if (cb.checked) fmState.localSelected.add(entry.path);
        else fmState.localSelected.delete(entry.path);
        updateFmSelectionButtons();
      });
      const icon = ui.createElement('span');
      icon.textContent = isDrivesView ? '💽' : (entry.kind === 'directory' ? '📁' : '📄');
      const name = ui.createElement('span');
      name.className = 'fm-item-name';
      name.textContent = entry.name;
      name.title = entry.name;
      const size = ui.createElement('span');
      size.className = 'fm-item-size';
      size.textContent = entry.kind === 'directory' ? '' : formatBytesShort(entry.size);
      li.addEventListener('dblclick', () => {
        if (entry.kind === 'directory') void loadFmLocal(entry.path);
      });
      li.addEventListener('click', () => {
        if (isDrivesView) return;
        cb.checked = !cb.checked;
        cb.dispatchEvent(new Event('change'));
      });
      li.append(cb, icon, name, size);
      list.append(li);
    }
  }
  updateFmSelectionButtons();
}

function formatRemoteDisplayPath() {
  if (fmState.remoteRoot === '__drives__') return '';
  const rootLabel = fmState.remoteRoots.find(r => r.id === fmState.remoteRoot)?.label || fmState.remoteRoot || '';
  if (!rootLabel) return '';
  if (rootLabel === '/') {
    return fmState.remotePath ? `/${String(fmState.remotePath).replace(/^\/+/, '')}` : '/';
  }
  const cleanRoot = rootLabel.replace(/[\\/]+$/, '');
  const isWinRoot = /^[a-zA-Z]:$/.test(cleanRoot);
  if (!fmState.remotePath) return isWinRoot ? `${cleanRoot}\\` : cleanRoot;
  const sep = isWinRoot ? '\\' : '/';
  const rel = String(fmState.remotePath).replace(/[\\/]+/g, sep);
  return `${cleanRoot}${sep}${rel}`;
}

function parseRemotePathInput(rawInput) {
  const text = String(rawInput || '').trim();
  if (!text) return { root: '__drives__', remotePath: '' };
  const normalized = text.replace(/\\/g, '/');
  const driveMatch = normalized.match(/^([a-zA-Z]):(?:\/(.*))?$/);
  if (driveMatch) {
    const letter = driveMatch[1].toUpperCase();
    const drivePrefix = `${letter}:`;
    const matched = fmState.remoteRoots.find((r) => {
      const lbl = String(r.label || '').toUpperCase();
      const id = String(r.id || '').toUpperCase();
      return lbl.startsWith(drivePrefix) || id === `DRIVE-${letter}`;
    });
    if (matched) {
      const rel = String(driveMatch[2] || '').replace(/^\/+|\/+$/g, '');
      return { root: matched.id, remotePath: rel };
    }
    return { error: `远端电脑未找到磁盘 ${drivePrefix}` };
  }
  const activeRoot = fmState.remoteRoot && fmState.remoteRoot !== '__drives__'
    ? fmState.remoteRoot
    : (fmState.remoteRoots[0]?.id || '');
  return { root: activeRoot, remotePath: normalized.replace(/^\/+|\/+$/g, '') };
}

function renderFmRemoteList(quickPaths = fmState.remoteQuickPaths) {
  const quickEl = byId('fm-remote-quick');
  if (quickEl && Array.isArray(quickPaths)) {
    quickEl.replaceChildren();
    for (const q of quickPaths) {
      const btn = ui.createElement('button');
      btn.type = 'button';
      btn.className = 'button small';
      btn.textContent = q.label;
      btn.addEventListener('click', () => { void loadFmRemote(q.root, q.remotePath || ''); });
      quickEl.append(btn);
    }
  }
  const rootSel = byId('fm-remote-root');
  if (rootSel) {
    rootSel.replaceChildren();
    const allOpt = ui.createElement('option');
    allOpt.value = '__drives__';
    allOpt.textContent = '所有磁盘';
    if (fmState.remoteRoot === '__drives__') allOpt.selected = true;
    rootSel.append(allOpt);
    for (const r of fmState.remoteRoots) {
      const opt = ui.createElement('option');
      opt.value = r.id;
      opt.textContent = r.label || r.id;
      if (r.id === fmState.remoteRoot) opt.selected = true;
      rootSel.append(opt);
    }
  }
  const pathEl = byId('fm-remote-path');
  if (pathEl) {
    pathEl.value = formatRemoteDisplayPath();
  }
  const upBtn = byId('fm-remote-up');
  if (upBtn) upBtn.disabled = fmState.remoteRoot === '__drives__' || (!fmState.remotePath && !fmState.remoteRoot);

  const list = byId('fm-remote-list');
  if (!list) return;
  list.replaceChildren();
  if (fmState.remoteEntries.length === 0) {
    const empty = ui.createElement('li');
    empty.className = 'muted small-text fm-empty-row';
    empty.textContent = '空文件夹';
    list.append(empty);
  } else {
    const isDrivesView = fmState.remoteRoot === '__drives__';
    for (const entry of fmState.remoteEntries) {
      const relPath = fmState.remotePath ? `${fmState.remotePath}/${entry.name}` : entry.name;
      const li = ui.createElement('li');
      li.className = 'fm-item';
      const cb = ui.createElement('input');
      cb.type = 'checkbox';
      cb.disabled = isDrivesView;
      cb.checked = !isDrivesView && fmState.remoteSelected.has(relPath);
      cb.addEventListener('click', (e) => e.stopPropagation());
      cb.addEventListener('change', () => {
        if (cb.checked) {
          fmState.remoteSelected.set(relPath, {
            remotePath: relPath,
            name: entry.name,
            kind: entry.kind,
            size: Number(entry.size || 0)
          });
        } else {
          fmState.remoteSelected.delete(relPath);
        }
        updateFmSelectionButtons();
      });
      const icon = ui.createElement('span');
      icon.textContent = isDrivesView ? '💽' : (entry.kind === 'directory' ? '📁' : '📄');
      const name = ui.createElement('span');
      name.className = 'fm-item-name';
      name.textContent = entry.name;
      name.title = entry.name;
      const size = ui.createElement('span');
      size.className = 'fm-item-size';
      size.textContent = entry.kind === 'directory' ? '' : formatBytesShort(entry.size);
      li.addEventListener('dblclick', () => {
        if (isDrivesView && entry.rootId) {
          void loadFmRemote(entry.rootId, '');
        } else if (entry.kind === 'directory') {
          void loadFmRemote(fmState.remoteRoot, relPath);
        }
      });
      li.addEventListener('click', () => {
        if (isDrivesView) return;
        cb.checked = !cb.checked;
        cb.dispatchEvent(new Event('change'));
      });
      li.append(cb, icon, name, size);
      list.append(li);
    }
  }
  updateFmSelectionButtons();
}

let fmLocalReqId = 0;
let fmRemoteReqId = 0;

async function loadFmLocal(dirPath) {
  if (!api?.fileManagerListLocal) return;
  const reqId = ++fmLocalReqId;
  try {
    const res = await api.fileManagerListLocal({ dirPath });
    if (reqId !== fmLocalReqId) return;
    fmState.localDir = res.currentDir || '';
    fmState.localParent = res.parentDir || '';
    fmState.localEntries = Array.isArray(res.entries) ? res.entries : [];
    fmState.localSelected.clear();
    renderFmLocalList(res.quickPaths || []);
  } catch (err) {
    if (reqId !== fmLocalReqId) return;
    setFmFeedback(`读取本机目录失败：${errorText(err)}`, true);
  }
}

async function loadFmRemote(root = fmState.remoteRoot, remotePath = fmState.remotePath) {
  if (!api?.fileManagerListRemote || !fmState.device) return;
  const reqId = ++fmRemoteReqId;
  const targetHostId = fmState.device.id;
  try {
    const res = await api.fileManagerListRemote({
      hostId: targetHostId,
      root,
      remotePath
    });
    if (reqId !== fmRemoteReqId || fmState.device?.id !== targetHostId) return;
    fmState.remoteRoots = Array.isArray(res.roots) ? res.roots : [];
    fmState.remoteQuickPaths = Array.isArray(res.quickPaths) ? res.quickPaths : [];
    fmState.remoteRoot = res.currentRoot || '';
    fmState.remotePath = res.currentPath || '';
    fmState.remoteEntries = Array.isArray(res.entries) ? res.entries : [];
    fmState.remoteSelected.clear();
    renderFmRemoteList(fmState.remoteQuickPaths);
  } catch (err) {
    if (reqId !== fmRemoteReqId || fmState.device?.id !== targetHostId) return;
    setFmFeedback(`读取远端目录失败：${errorText(err)}`, true);
  }
}

async function openFileManagerDialog(device) {
  if (!fileManagerDialog || !device) return;
  fmLocalReqId += 1;
  fmRemoteReqId += 1;
  fmState.device = device;
  fmState.remoteRoot = '';
  fmState.remotePath = '';
  fmState.remoteRoots = [];
  fmState.remoteQuickPaths = [];
  fmState.remoteEntries = [];
  fmState.remoteSelected.clear();
  fmState.localSelected.clear();
  renderFmRemoteList([]);
  updateFmSelectionButtons();
  setFmFeedback('', false);
  const sub = byId('fm-subtitle');
  if (sub) sub.textContent = `远端主机：${device.name} (${device.address})`;
  const rTitle = byId('fm-remote-title');
  if (rTitle) rTitle.textContent = `${device.name}`;
  const bar = byId('fm-transfer-bar');
  if (bar) bar.hidden = true;
  fileManagerDialog.showModal();
  await Promise.all([
    loadFmLocal(fmState.localDir || ''),
    loadFmRemote('', '')
  ]);
}

byId('fm-local-path')?.addEventListener('keydown', (e) => {
  if (e.key === 'Enter') {
    e.preventDefault();
    void loadFmLocal(e.target.value.trim());
  }
});
byId('fm-local-up')?.addEventListener('click', () => {
  void loadFmLocal(fmState.localParent || '');
});
byId('fm-local-refresh')?.addEventListener('click', () => {
  void loadFmLocal(fmState.localDir);
});
byId('fm-remote-path')?.addEventListener('keydown', (e) => {
  if (e.key === 'Enter') {
    e.preventDefault();
    const parsed = parseRemotePathInput(e.target.value);
    if (parsed.error) {
      setFmFeedback(parsed.error, true);
      return;
    }
    void loadFmRemote(parsed.root, parsed.remotePath);
  }
});
byId('fm-remote-root')?.addEventListener('change', (e) => {
  void loadFmRemote(e.target.value, '');
});
byId('fm-remote-up')?.addEventListener('click', () => {
  if (!fmState.remotePath) {
    void loadFmRemote('__drives__', '');
    return;
  }
  const parts = String(fmState.remotePath || '').split('/').filter(Boolean);
  parts.pop();
  void loadFmRemote(fmState.remoteRoot, parts.join('/'));
});
byId('fm-remote-refresh')?.addEventListener('click', () => {
  void loadFmRemote(fmState.remoteRoot, fmState.remotePath);
});
byId('fm-cancel-btn')?.addEventListener('click', () => {
  void api?.fileManagerCancel?.();
});

byId('fm-upload-btn')?.addEventListener('click', async () => {
  if (!fmState.device || fmState.transferring || fmState.localSelected.size === 0) return;
  fmState.transferring = true;
  setFmFeedback('', false);
  const bar = byId('fm-transfer-bar');
  if (bar) bar.hidden = false;
  updateFmSelectionButtons();
  try {
    const res = await api.fileManagerUpload({
      hostId: fmState.device.id,
      localPaths: [...fmState.localSelected],
      targetRoot: fmState.remoteRoot,
      targetPath: fmState.remotePath
    });
    if (res?.ok) {
      setFmFeedback(`已上传 ${res.uploaded?.length || 0} 个文件到远端当前目录`, false);
      await loadFmRemote(fmState.remoteRoot, fmState.remotePath);
    } else {
      setFmFeedback(res?.error || '上传失败', true);
    }
  } catch (err) {
    setFmFeedback(`上传失败：${errorText(err)}`, true);
  } finally {
    fmState.transferring = false;
    if (bar) bar.hidden = true;
    updateFmSelectionButtons();
  }
});

byId('fm-download-btn')?.addEventListener('click', async () => {
  if (!fmState.device || fmState.transferring || fmState.remoteSelected.size === 0) return;
  fmState.transferring = true;
  setFmFeedback('', false);
  const bar = byId('fm-transfer-bar');
  if (bar) bar.hidden = false;
  updateFmSelectionButtons();
  try {
    const remoteItems = [...fmState.remoteSelected.values()].map(item => ({
      remotePath: item.remotePath,
      name: item.name || item.remotePath.split('/').pop() || 'file.bin',
      kind: item.kind || 'file',
      size: item.size || 0
    }));
    const res = await api.fileManagerDownload({
      hostId: fmState.device.id,
      root: fmState.remoteRoot,
      remoteItems,
      localDir: fmState.localDir
    });
    if (res?.ok) {
      const fileCount = res.downloaded?.length || 0;
      const dirCount = Number(res.directories || 0);
      const summary = fileCount === 0 && dirCount > 0
        ? `已创建 ${dirCount} 个空文件夹到 ${res.destDir}`
        : `已下载 ${fileCount} 个文件到 ${res.destDir}`;
      setFmFeedback(summary, false);
      if (fmState.localDir) await loadFmLocal(fmState.localDir);
    } else {
      setFmFeedback(res?.error || '下载失败', true);
    }
  } catch (err) {
    setFmFeedback(`下载失败：${errorText(err)}`, true);
  } finally {
    fmState.transferring = false;
    if (bar) bar.hidden = true;
    updateFmSelectionButtons();
  }
});

fileManagerDialog?.addEventListener('close', () => {
  if (fmState.transferring) {
    void api?.fileManagerCancel?.();
  }
});

const unsubscribeFileManagerProgress = api?.onFileManagerProgress
  ? api.onFileManagerProgress((prog) => {
      if (!fmState.transferring) return;
      const bar = byId('fm-transfer-bar');
      const txt = byId('fm-transfer-text');
      const pr = byId('fm-progress');
      if (bar) bar.hidden = false;
      const speed = prog?.bytesPerSec ? ` · ${formatBytesShort(prog.bytesPerSec)}/s` : '';
      const verb = prog?.direction === 'download' ? '下载中' : '上传中';
      if (txt) {
        txt.textContent = `${verb} (${prog.fileIndex || 1}/${prog.totalFiles || 1}) ${prog.fileName || ''} · ${prog.percent || 0}%${speed}`;
      }
      if (pr) pr.value = Math.max(0, Math.min(100, Number(prog?.percent || 0)));
    })
  : null;

byId('easytier-auto-peers')?.addEventListener('click', async () => {
  if (busy || !api?.autoSelectEasyTierPeers) return;
  const btn = byId('easytier-auto-peers');
  const feedback = byId('easytier-feedback');
  if (btn) btn.disabled = true;
  if (feedback) {
    feedback.textContent = '正在并发测速优选最快公共节点...';
    feedback.hidden = false;
    feedback.classList.remove('error-text');
  }
  try {
    const res = await api.autoSelectEasyTierPeers();
    easytierPeersDirty = false;
    if (res?.state) receiveState(res.state);
    if (feedback) {
      feedback.textContent = res?.summary ? `已自动切换最快节点：${res.summary}` : '已自动优选最快节点';
      feedback.hidden = false;
    }
  } catch (err) {
    if (feedback) {
      feedback.textContent = errorText(err);
      feedback.hidden = false;
      feedback.classList.add('error-text');
    }
  } finally {
    if (btn) btn.disabled = false;
  }
});

if (api) {
  const unsubscribe = api.onState(receiveState);
  const unsubscribePrompt = api.onOpenPairingPrompt?.(({ pairingId, forceFocus } = {}) => {
    pendingPairingPrompt = { pairingId: pairingId || null, forceFocus: Boolean(forceFocus) };
    flushPendingPairingPrompt();
  });
  const pairingCountdownTimer = typeof setInterval === 'function'
    ? setInterval(() => {
        if (pairDialog.open && currentPairing && !pairExpired) renderPairing();
      }, 1000)
    : null;
  window.addEventListener('pagehide', () => {
    if (pairingCountdownTimer && typeof clearInterval === 'function') clearInterval(pairingCountdownTimer);
    unsubscribe();
    unsubscribePrompt?.();
    unsubscribeFileManagerProgress?.();
  }, { once: true });
  void run(() => api.getState()).then((ok) => {
    if (ok && currentPage === 'devices') {
      void api?.warmupRemoteDevices?.()?.catch?.(() => {});
    }
  });
} else {
  render();
  setText('host-phase', t('connectionFailed'));
  showError(t('desktopProcessError'));
}
