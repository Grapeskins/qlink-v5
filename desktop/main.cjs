const { app, BrowserWindow, clipboard, dialog, Menu, nativeImage, nativeTheme, Notification, powerMonitor, safeStorage, screen, shell, systemPreferences, Tray, ipcMain } = require('electron');
const { execFile } = require('node:child_process');
const { once } = require('node:events');
const { existsSync, mkdirSync } = require('node:fs');
const fs = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const { promisify } = require('node:util');
const { createHostController } = require('./lib/host-controller.cjs');
const { applyHostPortChange, createSerializedRunner } = require('./lib/host-port.cjs');
const { prepareProfile, syncProfilePort } = require('./lib/profile.cjs');
const { ensurePortsAvailable, launchEngine, waitForEngine } = require('./lib/engine.cjs');
const { createSunshineClient } = require('./lib/sunshine-api.cjs');
const { createVirtualDisplay } = require('./lib/virtual-display.cjs');
const { createVirtualMicManager } = require('./lib/virtual-mic.cjs');
const { createNetworkRouter } = require('./lib/network-router.cjs');
const { createTailscaleProvider, formatTailscaleHostname } = require('./lib/providers/tailscale-provider.cjs');
const { createEasyTierProvider, formatEasyTierHostname } = require('./lib/providers/easytier-provider.cjs');
const { encodeInviteToken } = require('./lib/easytier.cjs');
const { isOverlayRoute } = require('./lib/client-store.cjs');
const { createMacPngConverter, createWindowsPngConverter, ensurePngCover } = require('./lib/cover-image.cjs');
const { exportSunshineProfile, restoreSunshineProfile } = require('./lib/migration.cjs');
const { macosBackupStorage } = require('./lib/macos-backup-storage.cjs');
const { windowsBackupStorage } = require('./lib/windows-backup-storage.cjs');
const {
  DEFAULT_HOST_PORT,
  languageFromWindows,
  resolveActiveHostPort,
  resolvePairingPopupEnabled,
  validateHostPort,
  validatePreferences
} = require('./lib/preferences.cjs');
const { createPairingPromptController } = require('./lib/pairing-prompt-controller.cjs');
const { openPermissionSettings } = require('./lib/mac-permission-settings.cjs');
const { loadOrCreateClientIdentity } = require('./lib/client-identity.cjs');
const { createClientStore, parseResolution, resolveStreamBitrateKbps } = require('./lib/client-store.cjs');
const { createLanDiscovery } = require('./lib/lan-discovery.cjs');
const { createPlayerController, resolveLaunchNetworkPlan } = require('./lib/player-controller.cjs');
const { createClipboardSyncController, createClipboardSyncLifecycle } = require('./lib/clipboard-sync.cjs');
const {
  collectRemoteFiles,
  downloadRemoteFile,
  fetchFileCapabilities,
  listRemoteDirectory,
  sanitizeUploadName,
  uploadDroppedPaths
} = require('./lib/file-transfer-client.cjs');
const { createSessionDropHelper } = require('./lib/session-drop-helper.cjs');
const { confirmHotPatchBoot } = require('./lib/hot-patch.cjs');
const publicWan = require('./lib/public-wan.cjs');
const upnp = require('./lib/upnp.cjs');
const { probeBestEasyTierPeers } = require('./lib/easytier-nodes.cjs');
const { createRoomAutoPairServer, sendRoomAutoPairApproval } = require('./lib/room-autopair.cjs');
const { createPowerStore } = require('./lib/power-store.cjs');
const powerCard = require('./lib/power-card.cjs');
const wol = require('./lib/wol.cjs');
const { createDesktopUpdater } = require('./lib/updater.cjs');
const { migrateLegacyQLinkV4 } = require('./lib/legacy-migration.cjs');
const { createDiagnosticsLog } = require('./lib/diagnostics-log.cjs');
const { mergeRemoteDevices } = require('./lib/remote-devices.cjs');
const { createQuitGuard, executeQuitTeardown } = require('./lib/quit-guard.cjs');
const { formatRemoteError, toFriendlyRemoteError } = require('./lib/remote-error.cjs');
const gamestream = require('./lib/gamestream-client.cjs');
const { translate, formatPairingSource: resolvePairingSource } = require('./renderer/i18n.js');

const isMac = process.platform === 'darwin';
const isWin = process.platform === 'win32';
const installed = app.isPackaged;
let hostPort = resolveActiveHostPort({
  installed,
  preferences: null,
  envTestPort: process.env.SIDELANTERN_TEST_PORT
});
const rendererFile = path.join(__dirname, 'renderer', 'index.html');
const pairingPopupFile = path.join(__dirname, 'renderer', 'pairing-popup.html');
const defaultPreferences = {theme: 'system', launchAtLogin: true, pairingPopupEnabled: true};
const smoke = process.argv.includes('--smoke-test');
const execFileAsync = promisify(execFile);
const convertCoverImage = isMac
  ? createMacPngConverter({execFile: execFileAsync})
  : createWindowsPngConverter({execFile: execFileAsync});
let preferences = defaultPreferences;
let preferencesWrite = Promise.resolve();
let window;
let windowLoading;
let pairingPopupWindow;
let pairingPopupLoading;
let pairingPopupReady = false;
let pairingPopupStealFocus = true;
let pairingPopupFocusId = null;
let pairingPopupFocusNonce = 0;
let pairingPopupApproving = 0;
let pairingPopupHoldUntil = 0;
let pairingPopupCloseTimer = null;
const activePairingNotifications = new Set();
let tray;
let quitAllowed = false;
let forceQuitRequested = false;
let timer;
let display = {available: false, detected: false, enabled: false};
let nextDisplayRefresh = 0;
const WARMUP_COOLDOWN_MS = 2500;
let clientIdentity = null;
let activePairAbort = null;
let activeRemoteSession = null;
let previousTailscalePhase = 'stopped';
let pendingInitialPeerWarmup = false;
let previousEasyTierPhase = 'stopped';
let pendingInitialEasyTierWarmup = false;
const lastWarmupByIp = new Map();
let powerMonitorRegistered = false;

app.setName('QLink');
app.setAppUserModelId('com.qlink.desktop');
if (installed && process.platform === 'win32') {
  const localProfile = path.join(process.env.LOCALAPPDATA ?? app.getPath('appData'), 'SideLantern');
  mkdirSync(localProfile, {recursive: true});
  app.setPath('userData', localProfile);
} else if (process.env.SIDELANTERN_DATA_DIR) {
  app.setPath('userData', path.resolve(process.env.SIDELANTERN_DATA_DIR));
}

const dataDir = app.getPath('userData');
const privateHost = path.join(dataDir, 'host');
const preferencesFile = path.join(dataDir, 'preferences.json');
const diagnosticsLog = createDiagnosticsLog({dataDirectory: dataDir});
const virtualMic = createVirtualMicManager({
  resourcesPath: installed ? process.resourcesPath : '',
  repoRoot: path.join(__dirname, '..'),
  getManagedVirtualMic: () => host.getVirtualMic(),
  installManagedVirtualMic: () => host.installVirtualMic()
});

function logDesktop(message) {
  void diagnosticsLog.append('desktop', message);
}

let lastSyncedHostPhase = '';

const host = createHostController({
  open: openPrivateHost,
  onChange: () => {
    const hs = host.getState();
    if (hs.phase !== lastSyncedHostPhase) {
      lastSyncedHostPhase = hs.phase;
      const shouldHost = hs.phase === 'running';
      void networkRouter.setHosting(shouldHost, hostPort).catch(() => {});
    }
    publish();
    pairingPrompt.sync(hs);
    updateTrayMenu();
  },
  onRecovered: async ({reason, attempt}) => {
    logDesktop(`host auto-recovered (reason=${reason}, attempt=${attempt}); syncing remote access and display`);
    await syncRemoteAccessToEngine();
    await refreshDisplay(true).catch(() => {});
    await virtualMic.refreshStatus().catch(() => {});
    updateTrayMenu();
  },
  onLog: message => logDesktop(message),
  canRecover: () => !quitAllowed && !quitGuard.isQuitting(),
  resolvePermissions: enrichMacPermissions
});
const clientStore = createClientStore({dataDirectory: dataDir, onChange: publish});
const lanDiscovery = createLanDiscovery({onChange: publish});

const playerBinary = isMac
  ? (installed
      ? path.join(process.resourcesPath, 'player', 'sidelantern-player')
      : (process.env.SIDELANTERN_PLAYER_BIN || path.join(__dirname, '..', 'cmake-build-player', 'sidelantern-player')))
  : isWin
    ? (installed
        ? path.join(process.resourcesPath, 'player', 'sidelantern-player.exe')
        : (process.env.SIDELANTERN_PLAYER_BIN || path.join(__dirname, '..', 'cmake-build-player', 'sidelantern-player.exe')))
    : '';
function isPlayerActive() {
  const phase = player.getState().phase;
  return phase === 'connecting' || phase === 'streaming';
}

const clipboardSync = createClipboardSyncController({
  clipboard,
  nativeImage,
  fetchClipboard: gamestream.fetchClipboard,
  pushClipboard: gamestream.pushClipboard,
  onLog: message => logDesktop(message)
});

const powerStore = createPowerStore({ dataDir, safeStorage });
const activeAppVersion = process.env.QLINK_ACTIVE_APP_VERSION || app.getVersion();
const coreAppVersion = process.env.QLINK_CORE_VERSION || app.getVersion();
const desktopUpdater = createDesktopUpdater({
  currentVersion: activeAppVersion,
  coreVersion: coreAppVersion,
  relaunchAppFn: () => {
    app.relaunch();
    void requestQuit({ source: 'hot-patch', force: true });
  },
  launchInstallerFn: async (exePath) => {
    const openError = await shell.openPath(exePath);
    if (openError) throw new Error(openError);
  }
});
const clipboardSyncLifecycle = createClipboardSyncLifecycle({
  controller: clipboardSync,
  getPhase: () => player.getState().phase,
  isEnabled: () => clientStore.getState().streamSettings.clipboardSync !== false,
  getActiveSession: () => activeRemoteSession,
  ensureIdentity: () => ensureClientIdentity(),
  onLog: message => logDesktop(message)
});

function stopClipboardSync(reason = '') {
  clipboardSyncLifecycle.stop(reason);
}

function syncClipboardLifecycle(reason = '') {
  clipboardSyncLifecycle.sync(reason);
}

let dropToastClearTimer = null;
function scheduleDropToastClear(delayMs = 3500) {
  if (dropToastClearTimer) clearTimeout(dropToastClearTimer);
  dropToastClearTimer = setTimeout(() => {
    dropToastClearTimer = null;
    player.setTransferToast({ visible: false, text: '', percent: -1 });
  }, delayMs);
  if (typeof dropToastClearTimer.unref === 'function') dropToastClearTimer.unref();
}

async function handlePlayerDropFiles(droppedPaths, dropCoords = null) {
  const session = activeRemoteSession;
  if (!session?.endpoint) {
    player.setTransferToast({ visible: true, text: 'NO ACTIVE REMOTE SESSION', percent: -1 });
    scheduleDropToastClear(3000);
    return;
  }
  if (dropToastClearTimer) {
    clearTimeout(dropToastClearTimer);
    dropToastClearTimer = null;
  }
  try {
    const identity = await ensureClientIdentity();
    const res = await uploadDroppedPaths(session.endpoint, identity, droppedPaths, {
      dropX: dropCoords?.dropX,
      dropY: dropCoords?.dropY,
      onProgress: ({ fileIndex, totalFiles, fileName, percent }) => {
        const asciiName = String(fileName || 'FILE').replace(/[^\x20-\x7e]/g, '_').slice(0, 22);
        player.setTransferToast({
          visible: true,
          text: `SENDING ${fileIndex}/${totalFiles} ${asciiName} (${percent}%)`,
          percent
        });
      }
    });
    if (res.ok) {
      const count = res.uploaded.length;
      const asciiLabel = String(res.dropLabel || '').replace(/[^\x20-\x7e]/g, '').trim().slice(0, 20);
      let toastText;
      if (res.copiedToClipboard) {
        toastText = count === 1
          ? 'SAVED TO DESKTOP + COPIED (CTRL+V)'
          : `SAVED ${count} FILES + COPIED (CTRL+V)`;
      } else if (res.dropKind === 'explorer') {
        const destLabel = asciiLabel || 'FOLDER';
        toastText = count === 1
          ? `DROPPED 1 FILE -> ${destLabel}`
          : `DROPPED ${count} FILES -> ${destLabel}`;
      } else if (res.dropKind === 'desktop') {
        toastText = count === 1
          ? 'DROPPED 1 FILE -> DESKTOP'
          : `DROPPED ${count} FILES -> DESKTOP`;
      } else {
        toastText = count === 1 ? 'SENT 1 FILE TO REMOTE' : `SENT ${count} FILES TO REMOTE`;
      }
      logDesktop(`drag-drop uploaded ${count} file(s), ${res.totalBytes} bytes (kind=${res.dropKind || 'default'}, label=${res.dropLabel || ''}, clip=${Boolean(res.copiedToClipboard)})`);
      player.setTransferToast({
        visible: true,
        text: toastText,
        percent: 100
      });
    } else {
      logDesktop(`drag-drop upload skipped/failed: ${res.error || 'unknown'}`);
      player.setTransferToast({ visible: true, text: 'FILE TRANSFER UNAVAILABLE', percent: -1 });
    }
  } catch (err) {
    logDesktop(`drag-drop upload error: ${err?.message || err}`);
    player.setTransferToast({ visible: true, text: 'FILE TRANSFER FAILED', percent: -1 });
  }
  scheduleDropToastClear(3500);
}

const player = createPlayerController({
  binaryPath: playerBinary,
  getLanguage: () => preferences.language,
  onDropFiles: (paths, dropCoords) => {
    void handlePlayerDropFiles(paths, dropCoords);
  },
  onLog: (data, isChunk) => {
    if (isChunk) void diagnosticsLog.appendChunk('player', data);
    else void diagnosticsLog.append('player', data);
  },
  onChange: () => {
    if (!isPlayerActive() && activeRemoteSession) {
      const prevSession = activeRemoteSession;
      activeRemoteSession = null;
      if (prevSession.endpoint?.lease) {
        void prevSession.endpoint.lease.release().catch(() => {});
      } else if (prevSession.isOverlay) {
        void networkRouter.clearTarget(prevSession.providerId).catch(() => {});
      }
    }
    syncClipboardLifecycle('stream_phase_changed');
    publish();
  }
});

const tsnetBinary = isMac
  ? (installed
      ? path.join(process.resourcesPath, 'engine', 'MacOS', 'side-lantern-tsnet')
      : (process.env.SIDELANTERN_TSNET_BIN || path.join(__dirname, 'native', 'tsnet', 'bin', 'side-lantern-tsnet')))
  : isWin
    ? (installed
        ? path.join(process.resourcesPath, 'engine', 'side-lantern-tsnet.exe')
        : (process.env.SIDELANTERN_TSNET_BIN || path.join(__dirname, 'native', 'tsnet', 'bin', 'side-lantern-tsnet.exe')))
    : '';
const tailscaleProvider = createTailscaleProvider({
  available: false,
  binaryPath: tsnetBinary,
  stateDirectory: path.join(dataDir, 'tailscale'),
  port: hostPort,
  hostname: formatTailscaleHostname(os.hostname()),
  initialHostingEnabled: false,
  openExternal: url => shell.openExternal(url),
  onLog: (data, isChunk) => {
    if (isChunk) void diagnosticsLog.appendChunk('tsnet', data);
    else void diagnosticsLog.append('tsnet', data);
  },
  onChange: () => {
    const ts = tailscaleProvider.getState();
    const becameRunning = previousTailscalePhase !== 'running' && ts.phase === 'running';
    previousTailscalePhase = ts.phase;
    void syncRemoteAccessToEngine();
    if (becameRunning) {
      const hasPeers = Array.isArray(ts.peers) && ts.peers.length > 0;
      pendingInitialPeerWarmup = !hasPeers;
      warmupKnownOverlayHosts('tailscale-running');
    } else if (ts.phase !== 'running') {
      pendingInitialPeerWarmup = false;
      for (const key of [...lastWarmupByIp.keys()]) {
        if (key.startsWith('tailscale:')) lastWarmupByIp.delete(key);
      }
    } else if (pendingInitialPeerWarmup && Array.isArray(ts.peers) && ts.peers.length > 0) {
      pendingInitialPeerWarmup = false;
      warmupKnownOverlayHosts('tailscale-peers-ready');
    }
    publish();
  }
});

const easytierBinary = isMac
  ? (installed
      ? path.join(process.resourcesPath, 'engine', 'MacOS', 'side-lantern-easytier')
      : (process.env.SIDELANTERN_EASYTIER_BIN || path.join(__dirname, 'native', 'easytier', 'bin', 'side-lantern-easytier')))
  : isWin
    ? (installed
        ? path.join(process.resourcesPath, 'engine', 'side-lantern-easytier.exe')
        : (process.env.SIDELANTERN_EASYTIER_BIN || path.join(__dirname, 'native', 'easytier', 'bin', 'side-lantern-easytier.exe')))
    : '';
const easytierProvider = createEasyTierProvider({
  available: (isMac || isWin) && existsSync(easytierBinary),
  binaryPath: easytierBinary,
  stateDirectory: path.join(dataDir, 'easytier'),
  bootConfigPath: isWin && installed
    ? path.join(process.env.PROGRAMDATA || 'C:\\ProgramData', 'QLink', 'easytier-boot.json')
    : '',
  port: hostPort,
  hostname: formatEasyTierHostname(os.hostname()),
  initialHostingEnabled: false,
  onLog: (data, isChunk) => {
    if (isChunk) void diagnosticsLog.appendChunk('easytier', data);
    else void diagnosticsLog.append('easytier', data);
  },
  onChange: () => {
    const et = easytierProvider.getState();
    const becameRunning = previousEasyTierPhase !== 'running' && et.phase === 'running';
    previousEasyTierPhase = et.phase;
    void syncRemoteAccessToEngine();
    if (becameRunning) {
      const hasPeers = Array.isArray(et.peers) && et.peers.length > 0;
      pendingInitialEasyTierWarmup = !hasPeers;
      warmupKnownOverlayHosts('easytier-running');
      if (hasPeers) {
        void probeRemotePublicHosts('easytier-running');
      }
    } else if (et.phase !== 'running') {
      pendingInitialEasyTierWarmup = false;
      for (const key of [...lastWarmupByIp.keys()]) {
        if (key.startsWith('easytier:')) lastWarmupByIp.delete(key);
      }
    } else if (pendingInitialEasyTierWarmup && Array.isArray(et.peers) && et.peers.length > 0) {
      pendingInitialEasyTierWarmup = false;
      warmupKnownOverlayHosts('easytier-peers-ready');
      void probeRemotePublicHosts('easytier-peers-ready');
    }
    publish();
  }
});

const networkRouter = createNetworkRouter({
  providers: [easytierProvider]
});

function getKnownOverlayHostIpsByProvider() {
  const byProvider = new Map();
  const peerGroups = networkRouter.getProviderPeerGroups();
  const selfIps = new Set();
  const peerOnlineByKey = new Map();

  for (const group of peerGroups) {
    if (group.selfIp) selfIps.add(group.selfIp.trim().toLowerCase());
    for (const peer of group.peers) {
      if (peer?.ip) {
        peerOnlineByKey.set(`${group.providerId}:${String(peer.ip).trim().toLowerCase()}`, Boolean(peer.online));
      }
    }
  }

  const addIp = (providerId, ip) => {
    const trimmed = String(ip || '').trim();
    const ipLower = trimmed.toLowerCase();
    if (!providerId || !trimmed || selfIps.has(ipLower)) return;
    if (!byProvider.has(providerId)) byProvider.set(providerId, new Set());
    byProvider.get(providerId).add(trimmed);
  };

  for (const device of getMergedRemoteDevices()) {
    if (isOverlayRoute(device.route) && device.online !== false && device.address) {
      addIp(device.providerId || 'tailscale', device.address);
    }
  }
  for (const saved of clientStore.getState().hosts) {
    if (!saved.address) continue;
    const matchedProvider = saved.providerId
      ? networkRouter.getProvider(saved.providerId)
      : (networkRouter.resolveProviderForAddress(saved.address) || (saved.route === 'tailscale' ? tailscaleProvider : null));
    if (!matchedProvider) continue;
    const ipLower = String(saved.address).trim().toLowerCase();
    if (peerOnlineByKey.get(`${matchedProvider.id}:${ipLower}`) === false) continue;
    addIp(matchedProvider.id, saved.address);
  }
  return byProvider;
}

function warmupKnownOverlayHosts(reason, { force = false } = {}) {
  const byProvider = getKnownOverlayHostIpsByProvider();
  const now = Date.now();
  let anySent = false;
  for (const [providerId, ipSet] of byProvider.entries()) {
    const ips = [...ipSet];
    const eligible = force
      ? ips
      : ips.filter((ip) => now - (lastWarmupByIp.get(`${providerId}:${ip.toLowerCase()}`) || 0) >= WARMUP_COOLDOWN_MS);
    if (!eligible.length) continue;
    const sent = networkRouter.warmupPeers(providerId, eligible);
    if (sent) {
      anySent = true;
      for (const ip of eligible) {
        lastWarmupByIp.set(`${providerId}:${ip.toLowerCase()}`, now);
      }
      logDesktop(`warming up ${eligible.length} ${providerId} peer(s) (${reason})`);
    }
  }
  return anySent;
}

function onPowerSuspend() {
  if (quitAllowed || quitGuard.isQuitting()) return;
  logDesktop('system suspending');
}

function onPowerResume() {
  if (quitAllowed || quitGuard.isQuitting()) return;
  logDesktop('system resumed from sleep; refreshing overlay peers and checking host recovery');
  void host.recover({reason: 'power-resume'}).catch(error => {
    logDesktop(`power-resume host recovery failed: ${error?.message || error}`);
  });
  void networkRouter.refreshPeers().catch(() => {}).finally(() => {
    if (!quitAllowed && !quitGuard.isQuitting()) {
      warmupKnownOverlayHosts('power-resume', { force: true });
    }
  });
}

function onPowerUnlockScreen() {
  if (quitAllowed || quitGuard.isQuitting()) return;
  if (!host.isDesiredRunning() || host.getState().phase === 'running') return;
  logDesktop('screen unlocked; triggering host recovery');
  void host.recover({reason: 'unlock-screen'}).catch(error => {
    logDesktop(`unlock-screen host recovery failed: ${error?.message || error}`);
  });
}

function onPowerShutdown() {
  logDesktop('system shutdown event received; forcing quit');
  void requestQuit({source: 'shutdown', force: true}).catch(error => {
    console.error(error);
    app.exit(1);
  });
}

function registerPowerMonitor() {
  if (powerMonitorRegistered) return;
  powerMonitor.on('suspend', onPowerSuspend);
  powerMonitor.on('resume', onPowerResume);
  powerMonitor.on('unlock-screen', onPowerUnlockScreen);
  powerMonitor.on('shutdown', onPowerShutdown);
  powerMonitorRegistered = true;
}

function unregisterPowerMonitor() {
  if (!powerMonitorRegistered) return;
  powerMonitorRegistered = false;
  powerMonitor.removeListener('suspend', onPowerSuspend);
  powerMonitor.removeListener('resume', onPowerResume);
  powerMonitor.removeListener('unlock-screen', onPowerUnlockScreen);
  powerMonitor.removeListener('shutdown', onPowerShutdown);
}

async function syncRemoteAccessToEngine() {
  if (host.getState().phase !== 'running') return;
  await host.setRemoteAccess(networkRouter.getRemoteAccessPayload()).catch(() => {});
}
const virtualDisplay = createVirtualDisplay({
  dataDirectory: dataDir,
  probeExecutable: installed ? path.join(process.resourcesPath, 'ProbeVirtualDisplay.exe') : undefined,
  getEngineOutputs: () => host.getDisplays(),
  getManagedDisplay: () => host.getVirtualDisplay(),
  setManagedDisplay: payload => host.setVirtualDisplay(payload)
});
const MAC_LOCAL_SECRET_PREFIX = 'sl-local-v1:';
const storage = isMac
  ? {
      encryptString: async value => Buffer.from(`${MAC_LOCAL_SECRET_PREFIX}${value}`, 'utf8'),
      async decryptString(encrypted) {
        const text = Buffer.from(encrypted).toString('utf8');
        if (!text.startsWith(MAC_LOCAL_SECRET_PREFIX)) {
          const error = new Error('需要更新本地管理凭据格式。');
          error.code = 'ROTATE_SECRET';
          throw error;
        }
        return text.slice(MAC_LOCAL_SECRET_PREFIX.length);
      }
    }
  : {
      encryptString: value => safeStorage.encryptStringAsync(value),
      async decryptString(encrypted) { return (await safeStorage.decryptStringAsync(encrypted)).result; }
    };

async function ensureEncryption() {
  if (isMac) return;
  if (!(await safeStorage.isAsyncEncryptionAvailable())) throw new Error('当前系统会话无法保护管理凭据。');
}

function getMacAppBundlePath() {
  if (!isMac) return '';
  const match = /^(.+?\.app)(?:\/|$)/.exec(process.execPath);
  if (match && existsSync(match[1])) return match[1];
  return installed ? path.resolve(process.resourcesPath, '../..') : __dirname;
}

let dragIconCache = null;
function getMacDragIcon() {
  if (!dragIconCache) {
    const iconFile = path.join(__dirname, 'assets', 'app-icon.png');
    const loaded = existsSync(iconFile)
      ? nativeImage.createFromPath(iconFile)
      : nativeImage.createFromPath(path.join(__dirname, 'assets', 'tray.png'));
    dragIconCache = loaded.resize({width: 64, height: 64});
  }
  return dragIconCache;
}

function enrichMacPermissions(enginePermissions) {
  if (!isMac) return enginePermissions;
  let appScreenGranted = false;
  let appInputGranted = false;
  try {
    appScreenGranted = systemPreferences.getMediaAccessStatus('screen') === 'granted';
  } catch {}
  try {
    appInputGranted = systemPreferences.isTrustedAccessibilityClient(false);
  } catch {}

  const list = Array.isArray(enginePermissions)
    ? enginePermissions.map(item => ({...item}))
    : [
        {id: 'screen_recording', status: appScreenGranted ? 'granted' : 'denied', required: true, verifiable: true, requestable: true},
        {id: 'input', status: appInputGranted ? 'granted' : 'denied', required: true, verifiable: true, requestable: true},
        {id: 'system_audio', status: 'on_use', required: true, verifiable: false, requestable: true},
        ...(Number(os.release().split('.')[0]) >= 24
          ? [{id: 'local_network', status: 'on_use', required: true, verifiable: false, requestable: true}]
          : [])
      ];

  const liveById = {screen_recording: appScreenGranted, input: appInputGranted};
  for (const item of list) {
    if (Object.hasOwn(liveById, item.id) && item.status !== 'granted' && liveById[item.id]) {
      item.status = Array.isArray(enginePermissions) ? 'restart_required' : 'granted';
    }
  }
  return list;
}

function getLocalIPv4Addresses() {
  return Object.values(os.networkInterfaces()).flat()
    .filter(network => network?.family === 'IPv4' && !network.internal)
    .map(network => network.address);
}

const publicWanProbes = new Map();
let publicWanSyncTimer = null;
let publicWanProbeInFlight = false;
let localPublicWanState = {
  status: 'checking',
  reachable: false,
  ip: '',
  detectedIp: '',
  routerIp: '',
  mode: '',
  reason: '',
  label: '正在检测公网环境…',
  checkedAt: 0
};

const sessionDropHelper = createSessionDropHelper({
  stateFile: path.join(privateHost, 'config', 'session-drop-helper.json'),
  onLog: msg => logDesktop(msg)
});

const roomAutoPairServer = createRoomAutoPairServer({
  getRoomSecret: () => easytierProvider.getNetworkSecret(),
  isHostingAllowed: () => Boolean(clientStore.getState().allowRemoteControl && host.getState().phase === 'running'),
  approvePendingPin: async ({ pin, deviceName }) => {
    await host.refreshPairings();
    const pairings = host.getState().pairings || [];
    if (pairings.length === 0) return { ok: false, error: 'no_pending_pairing' };
    const latest = pairings[pairings.length - 1];
    await host.approvePairing({ id: latest.id, pin, name: deviceName });
    publish();
    return { ok: true };
  },
  onLog: msg => logDesktop(msg)
});

async function syncLocalPublicWan(reason = 'startup') {
  try {
    const pub = await publicWan.detectPublicIPv4();
    const hostingAllowed = Boolean(clientStore.getState().allowRemoteControl);
    const wanCfg = clientStore.getState().publicWanConfig || { mode: 'auto', manualHost: '' };
    const manualMode = wanCfg.mode === 'manual';
    let upnpRes = null;
    if (hostingAllowed && !manualMode && pub.ok && pub.ip && !pub.isDirect && typeof upnp.autoMapPorts === 'function') {
      const ports = publicWan.buildSunshineUpnpPorts(hostPort);
      upnpRes = await upnp.autoMapPorts({ ports }).catch(() => null);
    }
    const verified = publicWan.verifyPublicWan({
      detected: pub,
      routerExternalIp: upnpRes?.externalIp || '',
      upnpMapped: Boolean(upnpRes?.ok && upnpRes.mappedCount > 0),
      upnpDiagnostics: upnpRes?.diagnostics || null,
      manualMode,
      manualHost: wanCfg.manualHost
    });
    localPublicWanState = { ...verified, checkedAt: Date.now(), config: wanCfg };
    const diagSummary = upnpRes?.diagnostics?.summary ? ` diag="${upnpRes.diagnostics.summary}"` : '';
    logDesktop(`[wan] local check (${reason}): status=${verified.status} reachable=${verified.reachable} ip=${verified.ip || '-'} detected=${verified.detectedIp || '-'} router=${verified.routerIp || '-'}${diagSummary}`);

    if (host.getState().phase === 'running') {
      const desiredExternalIp = verified.reachable && verified.ip ? verified.ip : '';
      const res = await host.setExternalIp(desiredExternalIp).catch(() => ({ changed: false }));
      if (res?.changed) {
        logDesktop(desiredExternalIp
          ? `[wan] synced verified public IPv4 ${desiredExternalIp} to host engine (${reason})`
          : `[wan] cleared unverified external_ip on host engine (${verified.status}, ${reason})`);
      }
    }
    publish();
  } catch (err) {
    logDesktop(`[wan] public IPv4 sync error: ${err?.message || err}`);
  }
}

async function probeRemotePublicHosts(reason = 'refresh') {
  if (publicWanProbeInFlight) return;
  publicWanProbeInFlight = true;
  try {
    const cs = clientStore.getState();
    const hosts = Array.isArray(cs?.hosts) ? cs.hosts : [];
    const identity = await ensureClientIdentity().catch(() => null);
    let changed = false;

    for (const h of hosts) {
      let pubIp = String(h.publicHost || '').trim();
      let probeOk = false;

      if (pubIp && publicWan.isPublicIpv4(pubIp)) {
        const res = await publicWan.probeTcpPort(pubIp, h.port || 47989, 800);
        probeOk = res.reachable;
        const prev = publicWanProbes.get(h.id);
        const next = { address: pubIp, reachable: res.reachable, rttMs: res.rttMs, checkedAt: Date.now() };
        publicWanProbes.set(h.id, next);
        if (!prev || prev.reachable !== next.reachable || prev.address !== next.address) {
          changed = true;
          logDesktop(`[wan] probe ${h.name} (${pubIp}:${h.port || 47989}) reachable=${next.reachable} rtt=${next.rttMs}ms`);
        }
      }

      // If we don't know this paired peer's public IP yet, or its cached public IP became unreachable,
      // query its /serverinfo via a background lease (never preempts an active stream/interactive handshake!).
      if ((!pubIp || !probeOk) && h.paired && identity && !isPlayerActive() && !networkRouter.hasActiveLease()) {
        try {
          const info = await withRemoteFileEndpoint(
            h.id,
            (ep, id) => gamestream.fetchServerInfo(ep, id, { timeoutMs: 3500 }),
            { owner: 'wan-probe', priority: 'background' }
          );
          if (info?.externalIp && publicWan.isPublicIpv4(info.externalIp) && info.externalIp !== pubIp) {
            pubIp = info.externalIp;
            await clientStore.upsertHost({
              id: h.id,
              name: h.name,
              address: h.address,
              port: h.port,
              httpsPort: h.httpsPort,
              route: h.route,
              providerId: h.providerId,
              publicHost: pubIp,
              uniqueId: info.uniqueId || h.uniqueId,
              platform: info.hostPlatform || h.platform,
              paired: true,
              serverCertPem: h.serverCertPem,
              manual: h.manual
            });
            logDesktop(`[wan] discovered peer ${h.name} public IPv4=${pubIp} (${reason})`);
            const res = await publicWan.probeTcpPort(pubIp, h.port || 47989, 800);
            const next = { address: pubIp, reachable: res.reachable, rttMs: res.rttMs, checkedAt: Date.now() };
            publicWanProbes.set(h.id, next);
            changed = true;
            logDesktop(`[wan] probe ${h.name} (${pubIp}:${h.port || 47989}) reachable=${next.reachable} rtt=${next.rttMs}ms`);
          } else if (info && typeof info.uniqueId === 'string' && !info.externalIp && pubIp) {
            await clientStore.upsertHost({
              id: h.id,
              name: h.name,
              address: h.address,
              port: h.port,
              httpsPort: h.httpsPort,
              route: h.route,
              providerId: h.providerId,
              clearPublicHost: true,
              uniqueId: info.uniqueId || h.uniqueId,
              platform: info.hostPlatform || h.platform,
              paired: true,
              serverCertPem: h.serverCertPem,
              manual: h.manual
            });
            publicWanProbes.delete(h.id);
            changed = true;
            logDesktop(`[wan] cleared stale public IPv4=${pubIp} for ${h.name} (${reason})`);
          }
        } catch {
          // Best-effort discovery
        }
      }
    }
    if (changed) publish();
  } finally {
    publicWanProbeInFlight = false;
  }
}

function getMergedRemoteDevices() {
  const peerGroups = networkRouter.getProviderPeerGroups();
  const cs = clientStore.getState();
  const providerSelfIps = peerGroups.map(g => g.selfIp).filter(Boolean);
  const localAddresses = [...getLocalIPv4Addresses(), ...providerSelfIps];
  return mergeRemoteDevices({
    savedHosts: cs.hosts,
    lanHosts: lanDiscovery.getHosts(),
    providerPeers: peerGroups,
    publicProbes: Object.fromEntries(publicWanProbes),
    localAddresses,
    localPort: hostPort
  });
}

function state() {
  const localIps = getLocalIPv4Addresses();
  const address = localIps[0];
  const ts = tailscaleProvider.getState();
  const et = easytierProvider.getState();
  const cs = clientStore.getState();
  const showExplicitPort = hostPort !== DEFAULT_HOST_PORT || !installed;
  const displayAddress = ts.phase === 'running' && ts.ip ? (showExplicitPort ? `${ts.ip}:${hostPort}` : ts.ip) : '';
  const easytierDisplayAddress = et.phase === 'running' && et.ip ? (showExplicitPort ? `${et.ip}:${hostPort}` : et.ip) : '';
  const localDeviceName = os.hostname().replace(/\.local\.?$/i, '') || 'QLink';
  return {
    ...host.getState(),
    macAppPath: getMacAppBundlePath(),
    preferences: {...preferences, pairingPopupEnabled: resolvePairingPopupEnabled(preferences)},
    display,
    virtualMic: virtualMic.getStatus(),
    remoteAccess: {...ts, displayAddress, providers: networkRouter.getState().providers},
    easytier: {...et, displayAddress: easytierDisplayAddress},
    publicWan: {
      ...localPublicWanState,
      config: clientStore.getState().publicWanConfig || { mode: 'auto', manualHost: '' }
    },
    allowRemoteControl: cs.allowRemoteControl,
    migratedFromLegacyHost: cs.migratedFromLegacyHost,
    clientSettings: cs.streamSettings,
    recentHostId: cs.recentHostId,
    remoteDevices: getMergedRemoteDevices(),
    player: player.getState(),
    platform: process.platform,
    hostname: 'QLink',
    localDeviceName,
    address: address ? (showExplicitPort ? `${address}:${hostPort}` : address) : '',
    hostPort,
    defaultHostPort: DEFAULT_HOST_PORT,
    managementPort: hostPort + 1,
    version: activeAppVersion
  };
}

function publish() {
  const contents = window?.webContents;
  if (contents && !contents.isDestroyed()) contents.send('side-lantern:state', state());
}

async function openPrivateHost() {
  const source = installed ? path.join(process.resourcesPath, 'engine') : process.env.SIDELANTERN_ENGINE_DIR;
  if (!isMac && process.platform !== 'win32') throw new Error('当前版本仅支持 Windows 和 macOS。');
  if (!source) throw new Error('请将 SIDELANTERN_ENGINE_DIR 指向用于测试的 Sunshine 程序目录。');
  await ensureEncryption();
  const profile = await prepareProfile({source, target: privateHost, port: hostPort, storage, installed});
  await ensurePortsAvailable(hostPort);
  if (!isMac && !installed) {
    const helperSource = path.join(__dirname, 'native', 'ShutdownHost.cs');
    const compiler = path.join(process.env.SystemRoot || 'C:\\Windows', 'Microsoft.NET', 'Framework64', 'v4.0.30319', 'csc.exe');
    try {
      await execFileAsync(compiler, ['/nologo', '/target:winexe', `/out:${profile.terminationHelper}`, helperSource],
        {windowsHide: true, timeout: 15000});
    } catch (error) {
      throw new Error('无法构建测试引擎的 Windows 退出辅助程序。', {cause: error});
    }
  }
  const engine = !isMac && installed
    ? await require('./lib/windows-service.cjs').launchServiceEngine({port: hostPort})
    : launchEngine(profile, hostPort);
  try {
    const {client, settings} = await waitForEngine({
      engine, profile, port: hostPort, createClient: createSunshineClient, timeout: smoke ? 45000 : undefined
    });
    return {engine, client, settings, outputId: await client.getOutput()};
  } catch (error) {
    await engine.stop();
    throw error;
  }
}

async function ensureClientIdentity() {
  if (!clientIdentity) {
    clientIdentity = await loadOrCreateClientIdentity(dataDir);
  }
  return clientIdentity;
}

function findRemoteDevice(hostId) {
  const devices = getMergedRemoteDevices();
  const found = devices.find(d => d.id === hostId);
  if (!found) throw new Error('找不到指定的远程设备。');
  const hosts = clientStore.getState().hosts;
  const foundUid = typeof found.uniqueId === 'string' ? found.uniqueId.trim().toLowerCase() : '';
  const matchingSaved = hosts.filter(
    h => h.id === found.id ||
      (foundUid && h.uniqueId && h.uniqueId.trim().toLowerCase() === foundUid) ||
      (h.address.toLowerCase() === found.address.toLowerCase() && h.port === found.port)
  );
  const saved = matchingSaved.find(h => Boolean(h.serverCertPem)) ||
    matchingSaved.find(h => h.id === found.id) ||
    matchingSaved[0];
  return {
    ...found,
    serverCertPem: saved?.serverCertPem || ''
  };
}

async function resolveEndpointForDevice(device, { owner = 'interactive', priority = 'interactive', streaming = false } = {}) {
  const matchedProvider = networkRouter.resolveProviderForAddress(device.address);
  const isOverlay = isOverlayRoute(device.route) || Boolean(matchedProvider);
  if (isOverlay) {
    const providerId = device.providerId || matchedProvider?.id || 'easytier';
    const lease = await networkRouter.acquireTarget(providerId, {
      targetIp: device.address,
      basePort: device.port,
      owner,
      priority,
      streaming
    });
    if (lease?.skipped) {
      return { skipped: true, reason: lease.reason || 'busy', isOverlay: true, providerId, lease: null };
    }
    if (!lease?.localPorts) {
      await lease?.release?.().catch(() => {});
      throw new Error('无法建立远程网络本地代理端口。');
    }
    return {
      host: '127.0.0.1',
      httpPort: lease.localPorts.http,
      httpsPort: lease.localPorts.https,
      hostHeader: device.address,
      serverCertPem: device.serverCertPem || '',
      localPorts: lease.localPorts,
      isOverlay: true,
      isTailscale: providerId === 'tailscale',
      providerId,
      lease
    };
  }
  return {
    host: device.address,
    httpPort: device.port,
    httpsPort: device.httpsPort || device.port - 5,
    serverCertPem: device.serverCertPem || '',
    localPorts: null,
    isOverlay: false,
    isTailscale: false,
    providerId: '',
    lease: null
  };
}

function rewriteRtspForLoopback(sessionUrl, localRtspPort) {
  try {
    const parsed = new URL(sessionUrl);
    parsed.hostname = '127.0.0.1';
    parsed.port = String(localRtspPort);
    return parsed.toString().replace(/\/$/, '');
  } catch {
    return sessionUrl;
  }
}

async function setAllowRemoteControl(enabled) {
  const next = Boolean(enabled);
  logDesktop(`allowRemoteControl -> ${next}`);
  await clientStore.setAllowRemoteControl(next);
  if (next) {
    if (host.getState().phase !== 'running') {
      await host.start();
      await syncRemoteAccessToEngine();
      void syncLocalPublicWan('host-started');
      await refreshDisplay(true);
    }
  } else {
    await networkRouter.setHosting(false, hostPort).catch(() => {});
    if (host.getState().phase !== 'stopped' || host.isDesiredRunning()) {
      await host.stop();
      await refreshDisplay(true);
    }
  }
  updateTrayMenu();
  publish();
  return state();
}

async function loadPreferences() {
  const defaultLanguage = 'zh-CN';
  preferences = {...defaultPreferences, language: defaultLanguage};
  let isFirstRun = false;
  try {
    preferences = validatePreferences(JSON.parse(await fs.readFile(preferencesFile, 'utf8')), defaultLanguage);
  } catch (error) {
    if (error.code === 'ENOENT') {
      isFirstRun = true;
    } else {
      console.error('Could not read application preferences:', error.message);
    }
  }
  if (isFirstRun && installed && preferences.launchAtLogin && isWin) {
    try {
      const args = process.defaultApp ? [__dirname, '--tray'] : ['--tray'];
      app.setLoginItemSettings({openAtLogin: true, path: process.execPath, args});
    } catch (error) {
      console.error('Could not enable default login item:', error.message);
    }
  }
  nativeTheme.themeSource = preferences.theme;
  hostPort = resolveActiveHostPort({
    installed,
    preferences: {...preferences, pairingPopupEnabled: resolvePairingPopupEnabled(preferences)},
    envTestPort: process.env.SIDELANTERN_TEST_PORT
  });
}

const setHostPort = createSerializedRunner(async (rawPort) => {
  const previousPort = hostPort;
  const phase = host.getState().phase;
  await applyHostPortChange({
    rawPort,
    currentPort: previousPort,
    installed,
    allowRemoteControl: clientStore.getState().allowRemoteControl,
    host,
    ensurePortsAvailable,
    persistPort: nextPort => {
      logDesktop(`hostPort change requested: ${previousPort} -> ${nextPort} (phase=${phase})`);
      const saveJob = preferencesWrite.then(() => setPreferences({hostPort: nextPort}));
      preferencesWrite = saveJob.catch(() => {});
      return saveJob;
    },
    syncConfigPort: nextPort => syncProfilePort(path.join(privateHost, 'config', 'sunshine.conf'), nextPort),
    updateTailscaleHosting: (enabled, nextPort) => networkRouter.setHosting(enabled, nextPort),
    syncRemoteAccess: syncRemoteAccessToEngine,
    refreshDisplay,
    translateError: (key, values) => translate(preferences.language, key, values),
    onApplied: nextPort => { hostPort = nextPort; }
  });
  if (clientStore.getState().allowRemoteControl && hostPort !== previousPort) {
    void syncLocalPublicWan('port-changed');
  }
  updateTrayMenu();
  publish();
  logDesktop(`hostPort active=${hostPort}`);
  return state();
});

async function setPreferences(patch) {
  const updated = validatePreferences({...preferences, ...patch}, preferences.language);
  if (updated.launchAtLogin !== preferences.launchAtLogin && !installed) {
    throw new Error('测试版本的登录启动需要通过正式安装包配置。');
  }
  const temporaryFile = `${preferencesFile}.tmp`;
  await fs.writeFile(temporaryFile, JSON.stringify(updated, null, 2));
  if (updated.launchAtLogin !== preferences.launchAtLogin) {
    if (isMac) {
      app.setLoginItemSettings({openAtLogin: updated.launchAtLogin, openAsHidden: true});
    } else {
      const args = process.defaultApp ? [__dirname, '--tray'] : ['--tray'];
      app.setLoginItemSettings({openAtLogin: updated.launchAtLogin, path: process.execPath, args});
    }
  }
  await fs.rename(temporaryFile, preferencesFile);
  preferences = updated;
  nativeTheme.themeSource = preferences.theme;
  syncWindowTitleBarOverlay();
  updateTrayMenu();
  publish();
  publishPairingPopup();
  return state();
}

async function showWindow() {
  if (quitAllowed) return;
  if (isMac && !smoke) await app.dock?.show();
  if (!window) windowLoading = createWindow();
  const view = window;
  await windowLoading;
  if (!smoke && window === view && !view.isDestroyed() && !quitAllowed) {
    view.show();
    view.focus();
  }
}

function openDesktop() {
  void showWindow().catch(console.error);
}

async function openLogs() {
  const logDirectory = diagnosticsLog.logsDirectory;
  await fs.mkdir(logDirectory, {recursive: true});
  const failure = await shell.openPath(logDirectory);
  if (failure) throw new Error(failure);
}

async function exportLogs() {
  const stamp = new Date().toISOString().replace(/[:.]/g, '-').replace('T', '_').slice(0, 19);
  const defaultFileName = `QLink-diagnostics-${stamp}.txt`;
  let defaultDir = dataDir;
  try {
    defaultDir = app.getPath('downloads') || app.getPath('documents') || dataDir;
  } catch {
    defaultDir = dataDir;
  }
  const options = {
    title: translate(preferences.language, 'logsExportTitle'),
    defaultPath: path.join(defaultDir, defaultFileName),
    filters: [{name: 'Diagnostic Report', extensions: ['txt']}]
  };
  const parent = window && !window.isDestroyed() ? window : undefined;
  const {canceled, filePath} = parent
    ? await dialog.showSaveDialog(parent, options)
    : await dialog.showSaveDialog(options);
  if (canceled || !filePath) {
    return {canceled: true};
  }
  const snapshot = state();
  const summary = {
    appVersion: snapshot.version,
    platform: process.platform,
    arch: process.arch,
    osRelease: os.release(),
    electronVersion: process.versions.electron,
    nodeVersion: process.versions.node,
    packaged: installed,
    hostPhase: snapshot.phase,
    hostRecoveryStatus: snapshot.recovery?.status || '',
    hostPort: snapshot.hostPort,
    allowRemoteControl: snapshot.allowRemoteControl,
    tailscalePhase: snapshot.remoteAccess?.phase || 'stopped',
    tailscaleMode: snapshot.remoteAccess?.connectionMode || '',
    tailscaleDirectIpFamily: snapshot.remoteAccess?.directIpFamily || '',
    tailscaleWgPort: snapshot.remoteAccess?.wgPort || 0,
    easytierPhase: snapshot.easytier?.phase || 'stopped',
    easytierMode: snapshot.easytier?.connectionMode || '',
    easytierIp: snapshot.easytier?.ip || '',
    easytierPeerCount: Array.isArray(snapshot.easytier?.peers) ? snapshot.easytier.peers.length : 0,
    playerPhase: snapshot.player?.phase || 'idle',
    clientResolution: snapshot.clientSettings?.resolution,
    clientFps: snapshot.clientSettings?.fps,
    clientBitrateKbps: snapshot.clientSettings?.bitrateKbps,
    clientCodec: snapshot.clientSettings?.codec,
    clientHdr: snapshot.clientSettings?.hdr,
    clientDisplayMode: snapshot.clientSettings?.displayMode
  };
  const written = await diagnosticsLog.exportDiagnosticBundle({targetFile: filePath, summary});
  logDesktop(`exported diagnostic bundle (${written.bytes} bytes)`);
  return {canceled: false, filePath: written.filePath, bytes: written.bytes};
}

async function pickCoverImage(current) {
  if (!isMac && process.platform !== 'win32') throw new Error('当前平台暂不支持选择封面图片。');
  const previous = typeof current === 'string' && path.isAbsolute(current) ? current : '';
  const options = {
    title: '选择封面图片',
    defaultPath: previous && existsSync(previous) ? previous : app.getPath('pictures'),
    properties: ['openFile'],
    filters: [
      {name: 'PNG 图片', extensions: ['png']},
      {name: '其他图片（自动转换为 PNG）', extensions: ['jpg', 'jpeg', 'bmp', 'gif']}
    ]
  };
  const parent = window && !window.isDestroyed() ? window : undefined;
  const {canceled, filePaths} = parent ? await dialog.showOpenDialog(parent, options) : await dialog.showOpenDialog(options);
  if (canceled || !filePaths.length) return null;
  return ensurePngCover({file: filePaths[0], coversDirectory: path.join(dataDir, 'covers'), convert: convertCoverImage});
}

async function refreshDisplay(force = false) {
  if (!force && (Date.now() < nextDisplayRefresh || !window?.isVisible())) return;
  nextDisplayRefresh = Date.now() + 8000;
  const result = await virtualDisplay.getStatus();
  if (JSON.stringify(result) === JSON.stringify(display)) return;
  display = result;
  publish();
}

const quitGuard = createQuitGuard({
  host,
  showMessageBox: (...args) => dialog.showMessageBox(...args),
  getWindow: () => window,
  getLanguage: () => preferences.language,
  translate,
  log: logDesktop,
  performQuit: async ({source = 'unknown', force = false} = {}) => executeQuitTeardown({
    source,
    force,
    isForceRequested: () => forceQuitRequested,
    log: logDesktop,
    steps: [
      {name: 'powerMonitor', run: () => unregisterPowerMonitor()},
      {name: 'hostRecovery', run: () => host.cancelRecovery('app_quit')},
      {name: 'activePairAbort', run: () => activePairAbort?.abort()},
      {name: 'lanDiscovery', run: () => lanDiscovery.stop()},
      {name: 'clipboardSync', run: () => stopClipboardSync('app_quit')},
      {name: 'sessionDropHelper', run: () => sessionDropHelper.stop().catch(() => {})},
      {name: 'roomAutoPair', run: () => roomAutoPairServer.stop().catch(() => {})},
      {name: 'player', run: () => player.teardown()},
      {name: 'host', run: () => host.stop()},
      {name: 'networkRouter', run: () => networkRouter.teardown()},
      {name: 'virtualDisplay', run: () => virtualDisplay.teardown()},
      {name: 'diagnosticsLog', run: () => diagnosticsLog.flush().catch(() => {})}
    ],
    finalizeSteps: [
      {name: 'quitAllowed', run: () => { quitAllowed = true; }},
      {name: 'pairingPrompt', run: () => pairingPrompt.dispose()},
      {name: 'activePairingNotifications', run: () => activePairingNotifications.clear()},
      {name: 'timer', run: () => { clearInterval(timer); if (publicWanSyncTimer) { clearInterval(publicWanSyncTimer); publicWanSyncTimer = null; } }},
      {name: 'tray', run: () => tray?.destroy()}
    ],
    onRecoverableError: () => openDesktop(),
    quitApp: () => app.quit(),
    exitApp: code => app.exit(code)
  })
});

function requestQuit(options = {}) {
  if (options?.force && options?.source !== 'smoke') {
    forceQuitRequested = true;
  }
  return quitGuard.requestQuit(options);
}

function formatRemoteActionError(error, {device = null, endpoint = null, hostName = '', hostAddress = '', isOverlay} = {}) {
  const resolvedIsOverlay = isOverlay !== undefined
    ? Boolean(isOverlay)
    : Boolean(endpoint?.isOverlay ?? (device ? isOverlayRoute(device.route) : false));
  const overlayOnline = Boolean(resolvedIsOverlay && device?.online);
  return toFriendlyRemoteError(error, {
    hostName: hostName || device?.name || '',
    hostAddress: hostAddress || device?.address || '',
    isOverlay: resolvedIsOverlay,
    overlayOnline,
    overlayMode: device?.connectionMode || '',
    overlayRttMs: Number(device?.rttMs || 0),
    hostReady: typeof device?.hostReady === 'boolean' ? device.hostReady : undefined,
    language: preferences.language,
    translate
  });
}

let activeFileManagerAbort = null;
const WIN_RESERVED_NAME_RE = /^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)/i;

function sanitizeLocalDownloadName(rawName) {
  let clean = sanitizeUploadName(path.basename(String(rawName || 'download.bin')));
  if (WIN_RESERVED_NAME_RE.test(clean)) {
    clean = `_${clean}`;
  }
  return clean;
}

function sendFileManagerProgress(payload) {
  if (window && !window.isDestroyed()) {
    window.webContents.send('side-lantern:file-manager-progress', payload);
  }
}

async function listLocalDrives() {
  if (!isWin) {
    return [{ name: '/', path: '/', kind: 'directory', size: 0, modifiedMs: 0 }];
  }
  const letters = [];
  for (let code = 67; code <= 90; code += 1) {
    letters.push(String.fromCharCode(code));
  }
  const checks = await Promise.allSettled(
    letters.map(async (letter) => {
      const rootPath = `${letter}:\\`;
      await fs.access(rootPath);
      return { name: `${letter}:`, path: rootPath, kind: 'directory', size: 0, modifiedMs: 0 };
    })
  );
  return checks.filter(r => r.status === 'fulfilled').map(r => r.value);
}

async function listLocalDirectory(rawDirPath) {
  const home = os.homedir();
  const quickPaths = [
    { label: '桌面', path: path.join(home, 'Desktop') },
    { label: '下载', path: path.join(home, 'Downloads') },
    { label: '文档', path: path.join(home, 'Documents') },
    { label: '所有磁盘', path: '' }
  ].filter(item => !item.path || existsSync(item.path));

  const trimmed = typeof rawDirPath === 'string' ? rawDirPath.trim() : '';
  if (!trimmed) {
    const drives = await listLocalDrives();
    return { currentDir: '', parentDir: '', quickPaths, entries: drives };
  }

  const normalizedInput = isWin && /^[a-zA-Z]:$/.test(trimmed) ? `${trimmed}\\` : trimmed;
  const resolved = path.resolve(normalizedInput);
  const dirents = await fs.readdir(resolved, { withFileTypes: true });
  const entries = [];
  for (const d of dirents) {
    if (d.name.startsWith('$') || d.name === 'System Volume Information') continue;
    const full = path.join(resolved, d.name);
    let st;
    let size = 0;
    let modifiedMs = 0;
    try {
      st = await fs.stat(full);
      size = st.isFile() ? st.size : 0;
      modifiedMs = st.mtimeMs || 0;
    } catch {
      continue;
    }
    entries.push({
      name: d.name,
      path: full,
      kind: st.isDirectory() ? 'directory' : 'file',
      size,
      modifiedMs
    });
  }
  entries.sort((a, b) => {
    if (a.kind !== b.kind) return a.kind === 'directory' ? -1 : 1;
    return a.name.localeCompare(b.name, 'zh-CN');
  });
  const parent = path.dirname(resolved);
  const parentDir = parent === resolved ? '' : parent;
  return { currentDir: resolved, parentDir, quickPaths, entries };
}

async function withRemoteFileEndpoint(hostId, fn, { owner = 'file-manager', priority = 'interactive' } = {}) {
  const device = findRemoteDevice(hostId);
  const identity = await ensureClientIdentity();
  let endpoint = null;
  try {
    endpoint = await resolveEndpointForDevice(device, { owner, priority });
    if (endpoint?.skipped) {
      return null;
    }
    let activeEndpoint = endpoint;
    if (!endpoint.isOverlay && !endpoint.httpsPort) {
      const info = await gamestream.fetchServerInfo(endpoint, identity, { timeoutMs: 6000 });
      if (info.httpsPort) activeEndpoint = { ...endpoint, httpsPort: info.httpsPort };
    }
    return await fn(activeEndpoint, identity, device);
  } finally {
    if (endpoint?.lease) {
      await endpoint.lease.release().catch(() => {});
    }
  }
}

async function handleFileManagerListRemote({ hostId, root = '', remotePath = '' } = {}) {
  return withRemoteFileEndpoint(hostId, async (endpoint, identity) => {
    const cap = await fetchFileCapabilities(endpoint, identity);
    if (cap.httpStatus !== 200 || !cap.data?.enabled) {
      throw new Error('远端主机未开启文件传输服务，请确认对方已更新到 QLink v5。');
    }
    const roots = Array.isArray(cap.data.roots) ? cap.data.roots : [];
    const quickPaths = [];
    const capQuick = Array.isArray(cap.data.quick_paths) ? cap.data.quick_paths : [];
    for (const q of capQuick) {
      if (q && typeof q.root === 'string' && roots.some(r => r.id === q.root)) {
        quickPaths.push({
          id: String(q.id || ''),
          label: String(q.label || q.id || ''),
          root: q.root,
          remotePath: String(q.path || '')
        });
      }
    }
    quickPaths.push({ id: 'drives', label: '所有磁盘', root: '__drives__', remotePath: '' });

    if (root === '__drives__') {
      const driveEntries = roots.map(r => ({
        name: r.label || r.id,
        kind: 'directory',
        size: 0,
        modified_ms: 0,
        rootId: r.id
      }));
      return {
        roots,
        quickPaths,
        currentRoot: '__drives__',
        currentPath: '',
        uploadEnabled: Boolean(cap.data.upload),
        entries: driveEntries,
        truncated: false
      };
    }

    const activeRoot = root && roots.some(r => r.id === root) ? root : (roots[0]?.id || '');
    if (!activeRoot) {
      return { roots, quickPaths, currentRoot: '', currentPath: '', uploadEnabled: Boolean(cap.data.upload), entries: [] };
    }
    const listing = await listRemoteDirectory(endpoint, identity, {
      root: activeRoot,
      remotePath: String(remotePath || '')
    });
    const sorted = [...listing.entries].sort((a, b) => {
      if (a.kind !== b.kind) return a.kind === 'directory' ? -1 : 1;
      return String(a.name || '').localeCompare(String(b.name || ''), 'zh-CN');
    });
    return {
      roots,
      quickPaths,
      currentRoot: activeRoot,
      currentPath: String(remotePath || ''),
      uploadEnabled: Boolean(cap.data.upload),
      entries: sorted,
      truncated: listing.truncated
    };
  });
}

async function handleFileManagerUpload({ hostId, localPaths = [], targetRoot = '', targetPath = '' } = {}) {
  if (!Array.isArray(localPaths) || localPaths.length === 0) {
    return { ok: false, error: '请先在左侧选择要上传的文件或文件夹' };
  }
  if (targetRoot === '__drives__') {
    return { ok: false, error: '请先在右侧进入具体磁盘或文件夹后再上传' };
  }
  if (activeFileManagerAbort) activeFileManagerAbort.abort();
  const controller = new AbortController();
  activeFileManagerAbort = controller;
  try {
    return await withRemoteFileEndpoint(hostId, async (endpoint, identity) => {
      return uploadDroppedPaths(endpoint, identity, localPaths, {
        targetRoot,
        targetPath,
        signal: controller.signal,
        onProgress: (prog) => {
          sendFileManagerProgress({ direction: 'upload', ...prog });
        }
      });
    });
  } finally {
    if (activeFileManagerAbort === controller) activeFileManagerAbort = null;
  }
}

async function handleFileManagerDownload({ hostId, root, remoteItems = [], localDir = '' } = {}) {
  if (!root || root === '__drives__' || !Array.isArray(remoteItems) || remoteItems.length === 0) {
    return { ok: false, error: '请先在右侧选择要下载的文件或文件夹' };
  }
  let destDir = path.join(os.homedir(), 'Downloads');
  if (localDir) {
    try {
      const st = await fs.stat(localDir);
      if (st.isDirectory()) destDir = path.resolve(localDir);
    } catch {}
  }
  if (activeFileManagerAbort) activeFileManagerAbort.abort();
  const controller = new AbortController();
  activeFileManagerAbort = controller;
  try {
    return await withRemoteFileEndpoint(hostId, async (endpoint, identity) => {
      const sharedAgent = gamestream.createPinnedHttpsAgent({
        identity,
        serverCertPem: endpoint.serverCertPem,
        maxSockets: 2
      });
      try {
        const expanded = await collectRemoteFiles(endpoint, identity, {
          root,
          items: remoteItems,
          agent: sharedAgent,
          signal: controller.signal
        });
        const resolvedBase = path.resolve(destDir);
        for (const relDir of expanded.directories) {
          const segments = String(relDir || '').split('/').filter(Boolean).map(sanitizeLocalDownloadName);
          if (segments.length === 0) continue;
          const localDirPath = path.resolve(resolvedBase, ...segments);
          const relCheck = path.relative(resolvedBase, localDirPath);
          if (!relCheck || relCheck.startsWith('..') || path.isAbsolute(relCheck)) {
            throw new Error(`非法下载目录名：${relDir}`);
          }
          await fs.mkdir(localDirPath, { recursive: true });
        }
        const filesToDownload = expanded.files;
        const downloaded = [];
        for (let i = 0; i < filesToDownload.length; i += 1) {
          const item = filesToDownload[i];
          const segments = String(item.relativeDestPath || item.name || 'download.bin')
            .split('/')
            .filter(Boolean)
            .map(sanitizeLocalDownloadName);
          const localDestPath = path.resolve(resolvedBase, ...segments);
          const rel = path.relative(resolvedBase, localDestPath);
          if (!rel || rel.startsWith('..') || path.isAbsolute(rel)) {
            throw new Error(`非法下载文件名：${item.relativeDestPath || item.name}`);
          }
          const displayName = segments[segments.length - 1] || 'download.bin';
          await downloadRemoteFile(endpoint, identity, {
            root,
            remotePath: item.remotePath,
            localDestPath,
            agent: sharedAgent,
            signal: controller.signal,
            onProgress: (prog) => {
              sendFileManagerProgress({
                direction: 'download',
                fileIndex: i + 1,
                totalFiles: filesToDownload.length,
                fileName: displayName,
                percent: prog.percent,
                sentBytes: prog.receivedBytes,
                totalBytes: prog.totalBytes,
                bytesPerSec: prog.bytesPerSec
              });
            }
          });
          downloaded.push({ name: displayName, localPath: localDestPath });
        }
        return { ok: true, downloaded, directories: expanded.directories.length, destDir: resolvedBase };
      } finally {
        sharedAgent.destroy();
      }
    });
  } finally {
    if (activeFileManagerAbort === controller) activeFileManagerAbort = null;
  }
}

function registerIpc() {
  const actions = {
    getState: async () => {await host.refresh(); await refreshDisplay(true); await virtualMic.refreshStatus().catch(() => {}); return state();},
    start: async () => {
      logDesktop('host start requested');
      await clientStore.setAllowRemoteControl(true);
      await networkRouter.setHosting(true, hostPort).catch(() => {});
      await host.start();
      await syncRemoteAccessToEngine();
      void syncLocalPublicWan('host-started');
      await refreshDisplay(true);
      await virtualMic.refreshStatus().catch(() => {});
      updateTrayMenu();
      logDesktop('host started');
      return state();
    },
    stop: async () => {
      logDesktop('host stop requested');
      await clientStore.setAllowRemoteControl(false);
      await host.stop();
      await networkRouter.setHosting(false, hostPort).catch(() => {});
      await refreshDisplay(true);
      await virtualMic.refreshStatus().catch(() => {});
      updateTrayMenu();
      logDesktop('host stopped');
      return state();
    },
    setAllowRemoteControl,
    restartHost: async () => {
      logDesktop('host restart requested');
      const {sessions} = await host.refresh();
      if (!Array.isArray(sessions) || sessions.length) {
        const key = Array.isArray(sessions) ? 'permissionRestartBusy' : 'permissionRestartCheck';
        throw new Error(translate(preferences.language, key));
      }
      await host.stop();
      await host.start();
      await syncRemoteAccessToEngine();
      void syncLocalPublicWan('host-started');
      await refreshDisplay(true);
      await virtualMic.refreshStatus().catch(() => {});
      logDesktop('host restarted');
      return state();
    },
    revealAppInFinder: async () => {
      const target = getMacAppBundlePath();
      if (target) shell.showItemInFolder(target);
      return true;
    },
    applyVirtualDisplay: async value => {await virtualDisplay.apply(value); await refreshDisplay(true); return state();},
    setRemoteAccessEnabled: async value => {await tailscaleProvider.setEnabled(Boolean(value)); await syncRemoteAccessToEngine(); return state();},
    loginRemoteAccess: async () => {await tailscaleProvider.login(); await syncRemoteAccessToEngine(); return state();},
    logoutRemoteAccess: async () => {await tailscaleProvider.logout(); await syncRemoteAccessToEngine(); return state();},
    'easytier:set-enabled': async value => {await easytierProvider.setEnabled(Boolean(value)); await syncRemoteAccessToEngine(); return state();},
    'easytier:get-invite': async () => easytierProvider.getInviteToken(),
    'easytier:import-invite': async value => {await easytierProvider.importInviteToken(String(value ?? '')); await syncRemoteAccessToEngine(); return state();},
    'easytier:regenerate': async () => {await easytierProvider.regenerateCredentials(); await syncRemoteAccessToEngine(); return state();},
    'easytier:set-peers': async value => {await easytierProvider.setCustomPeers(value); await syncRemoteAccessToEngine(); return state();},
    'easytier:auto-select-peers': async () => {
      const currentPeers = easytierProvider.getState().customPeers || [];
      const probed = await probeBestEasyTierPeers({ extraPeers: currentPeers, maxCount: 2, timeoutMs: 2200 });
      if (!probed.bestPeers.length) {
        throw new Error('暂未探测到可用的公共 EasyTier 节点，请检查网络后重试。');
      }
      await easytierProvider.setCustomPeers(probed.bestPeers);
      await syncRemoteAccessToEngine();
      const summary = probed.allResults
        .filter(r => probed.bestPeers.includes(r.url))
        .map(r => `${r.host} (${r.rttMs}ms)`)
        .join('、');
      logDesktop(`[easytier] auto-selected fastest peers: ${summary}`);
      return { state: state(), bestPeers: probed.bestPeers, summary };
    },
    probeTailscaleHost: async value => {
      const providerId = value?.providerId ||
        networkRouter.resolveProviderForAddress(value?.targetIp)?.id ||
        'tailscale';
      try {
        const result = await networkRouter.probeHost(providerId, value || {});
        if (result && result.ok === false && result.error) {
          const rawError = result.error;
          const formatted = formatRemoteError(rawError, {
            hostName: value?.hostName || '',
            hostAddress: value?.targetIp || '',
            isOverlay: true,
            language: preferences.language,
            translate
          });
          if (formatted && formatted !== rawError) {
            logDesktop(`probeHost[${providerId}] failed (${value?.targetIp || 'unknown'}): ${formatted} (raw: ${rawError})`);
            return {...result, error: formatted};
          }
          logDesktop(`probeHost[${providerId}] failed (${value?.targetIp || 'unknown'}): ${rawError}`);
        }
        return result;
      } catch (error) {
        throw formatRemoteActionError(error, {
          hostName: value?.hostName || '',
          hostAddress: value?.targetIp || '',
          isOverlay: true
        });
      }
    },
    warmupRemoteDevices: async () => {
      warmupKnownOverlayHosts('open-devices-view');
      return true;
    },
    refreshRemoteDevices: async () => {
      logDesktop('refreshing remote devices (LAN + Mesh)');
      lanDiscovery.refresh();
      await networkRouter.refreshPeers().catch(() => {});
      warmupKnownOverlayHosts('refresh-devices', { force: true });
      void probeRemotePublicHosts('refresh-devices');
      return state();
    },
    addRemoteHost: async value => {
      const address = String(value?.address || '').trim();
      const customPort = value?.port ? Number(value.port) : 47989;
      const matchedProvider = networkRouter.resolveProviderForAddress(address);
      const providerRunning = Boolean(matchedProvider && matchedProvider.getState().phase === 'running');
      const route = providerRunning
        ? (matchedProvider.id === 'tailscale' ? 'tailscale' : 'remote')
        : 'manual';
      const providerId = providerRunning ? matchedProvider.id : '';
      let info = null;
      let addEndpoint = null;
      try {
        const identity = await ensureClientIdentity();
        if (providerRunning) {
          if (!isPlayerActive()) {
            addEndpoint = await resolveEndpointForDevice({
              address,
              port: customPort,
              httpsPort: customPort - 5,
              route,
              providerId,
              serverCertPem: ''
            }, { owner: 'add-host', priority: 'interactive' });
            if (!addEndpoint?.skipped) {
              info = await gamestream.fetchServerInfo(addEndpoint, identity, {timeoutMs: 3000});
            }
          }
        } else {
          info = await gamestream.fetchServerInfo({host: address, httpPort: customPort}, identity, {timeoutMs: 3000});
        }
      } catch {
        // Offline or unreachable host can still be added manually.
      } finally {
        if (addEndpoint?.lease) {
          await addEndpoint.lease.release().catch(() => {});
        }
      }
      try {
        await clientStore.upsertHost({
          name: String(value?.name || '').trim() || info?.hostname || address,
          address,
          port: customPort,
          httpsPort: info?.httpsPort || customPort - 5,
          route,
          providerId,
          uniqueId: info?.uniqueId || '',
          platform: info?.hostPlatform || '',
          paired: Boolean(info?.pairStatus),
          manual: true
        });
        return state();
      } catch (error) {
        throw formatRemoteActionError(error, {
          hostName: String(value?.name || '').trim(),
          hostAddress: address,
          isOverlay: providerRunning
        });
      }
    },
    setRemoteHostRoute: async value => {
      const hostId = String(value?.hostId || '').trim();
      const preferredRoute = String(value?.preferredRoute || 'auto').trim().toLowerCase();
      if (!hostId) throw new Error('缺少设备 ID。');
      await clientStore.setHostPreferredRoute(hostId, preferredRoute);
      publish();
      return state();
    },
    removeRemoteHost: async id => {
      await clientStore.removeHost(String(id || ''));
      return state();
    },
    pairRemoteHost: async value => {
      const device = findRemoteDevice(value?.hostId);
      const pin = String(value?.pin || '').trim();
      logDesktop(`pairing remote host name=${device.name} address=${device.address}:${device.port} route=${device.route}`);
      const identity = await ensureClientIdentity();
      const saved = await clientStore.upsertHost({
        id: device.id,
        name: device.name,
        address: device.address,
        port: device.port,
        httpsPort: device.httpsPort,
        route: device.route,
        providerId: device.providerId || '',
        uniqueId: device.uniqueId || '',
        platform: device.platform,
        manual: device.manual
      });

      activePairAbort?.abort();
      const controller = new AbortController();
      activePairAbort = controller;
      let endpoint = null;
      try {
        endpoint = await resolveEndpointForDevice(device);
        const info = await gamestream.fetchServerInfo(endpoint, identity, {timeoutMs: 5000, signal: controller.signal}).catch(() => null);
        const pairEndpoint = info?.httpsPort && !endpoint.isOverlay ? {...endpoint, httpsPort: info.httpsPort} : endpoint;
        if (info?.pairStatus === true && info.uniqueId) {
          const infoUidLower = info.uniqueId.trim().toLowerCase();
          const existingPaired = clientStore.getState().hosts.find(
            h => h.paired && h.serverCertPem && h.uniqueId && h.uniqueId.trim().toLowerCase() === infoUidLower
          );
          if (existingPaired) {
            const existingUidLower = existingPaired.uniqueId.trim().toLowerCase();
            const verifiedInfo = await gamestream.fetchServerInfo(
              {...pairEndpoint, serverCertPem: existingPaired.serverCertPem},
              identity,
              {timeoutMs: 5000, signal: controller.signal, requireHttps: true}
            ).catch(() => null);
            if (
              verifiedInfo?.pairStatus === true &&
              verifiedInfo.uniqueId &&
              verifiedInfo.uniqueId.trim().toLowerCase() === existingUidLower
            ) {
              await clientStore.markHostPaired(saved.id, {
                serverCertPem: existingPaired.serverCertPem,
                uniqueId: verifiedInfo.uniqueId,
                hostname: verifiedInfo.hostname || '',
                platform: verifiedInfo.hostPlatform || '',
                httpsPort: verifiedInfo.httpsPort || saved.httpsPort,
                publicHost: publicWan.isPublicIpv4(verifiedInfo.externalIp) ? verifiedInfo.externalIp : ''
              });
              if (publicWan.isPublicIpv4(verifiedInfo.externalIp)) {
                void probeRemotePublicHosts('paired');
              }
              logDesktop(`reused existing verified pairing for remote host name=${device.name} address=${device.address} uniqueId=${verifiedInfo.uniqueId}`);
              return state();
            }
          }
        }
        const localDeviceName = os.hostname().replace(/\.local\.?$/i, '') || 'QLink';
        const roomSecret = easytierProvider.getNetworkSecret();
        const autoPairHosts = [...new Set([device.publicHost, !isOverlayRoute(device.route) ? device.address : ''].filter(Boolean))];
        if (roomSecret && roomSecret.length >= 8 && autoPairHosts.length > 0 && /^\d{4}$/.test(pin)) {
          void (async () => {
            for (let attempt = 0; attempt < 4; attempt += 1) {
              if (controller.signal.aborted) return;
              await new Promise(r => setTimeout(r, attempt === 0 ? 550 : 750));
              if (controller.signal.aborted) return;
              for (const targetHost of autoPairHosts) {
                const res = await sendRoomAutoPairApproval({
                  host: targetHost,
                  roomSecret,
                  pin,
                  deviceName: localDeviceName
                });
                if (res.ok) {
                  logDesktop(`[autopair] peer ${device.name} (${targetHost}) auto-approved silently`);
                  return;
                }
              }
            }
          })();
        }
        const result = await gamestream.pairHost(pairEndpoint, identity, pin, {
          deviceName: localDeviceName,
          signal: controller.signal
        });
        const discoveredPublicIp = publicWan.isPublicIpv4(info?.externalIp) ? info.externalIp : '';
        await clientStore.markHostPaired(saved.id, {
          serverCertPem: result.serverCertPem,
          uniqueId: info?.uniqueId || device.uniqueId || '',
          hostname: info?.hostname || '',
          platform: info?.hostPlatform || '',
          httpsPort: info?.httpsPort || saved.httpsPort,
          publicHost: discoveredPublicIp
        });
        if (discoveredPublicIp) {
          void probeRemotePublicHosts('paired');
        }
        logDesktop(`paired remote host name=${device.name} address=${device.address}`);
        return state();
      } catch (error) {
        throw formatRemoteActionError(error, {device, endpoint});
      } finally {
        if (activePairAbort === controller) activePairAbort = null;
        if (endpoint?.lease) {
          await endpoint.lease.release().catch(() => {});
        }
      }
    },
    cancelRemotePairing: async () => {
      activePairAbort?.abort();
      activePairAbort = null;
      return state();
    },
    unpairRemoteHost: async id => {
      const device = findRemoteDevice(id);
      const identity = await ensureClientIdentity();
      try {
        const endpoint = await resolveEndpointForDevice(device, { owner: 'unpair', priority: 'interactive' });
        try {
          if (!endpoint?.skipped) {
            await gamestream.unpairHost(endpoint, identity).catch(() => {});
          }
        } finally {
          if (endpoint?.lease) {
            await endpoint.lease.release().catch(() => {});
          }
        }
      } catch {
        // Local unpair succeeds even if remote host is offline.
      }
      await clientStore.markHostUnpaired(device.id);
      return state();
    },
    getRemoteHostDetails: async id => {
      const device = findRemoteDevice(id);
      const identity = await ensureClientIdentity();
      let endpoint = null;
      try {
        endpoint = await resolveEndpointForDevice(device);
        const serverInfo = await gamestream.fetchServerInfo(endpoint, identity, {timeoutMs: 6000});
        const activeEndpoint = serverInfo.httpsPort && !endpoint.isOverlay
          ? {...endpoint, httpsPort: serverInfo.httpsPort}
          : endpoint;
        const [apps, streamModes] = await Promise.all([
          gamestream.fetchAppList(activeEndpoint, identity, {timeoutMs: 8000}),
          gamestream.fetchStreamModes(activeEndpoint, identity, {timeoutMs: 5000})
        ]);
        if (device.paired && publicWan.isPublicIpv4(serverInfo.externalIp) && serverInfo.externalIp !== device.publicHost) {
          await clientStore.upsertHost({
            id: device.id,
            name: device.name,
            address: device.address,
            port: device.port,
            httpsPort: serverInfo.httpsPort || device.httpsPort,
            route: device.route,
            providerId: endpoint.providerId || device.providerId || '',
            publicHost: serverInfo.externalIp,
            uniqueId: serverInfo.uniqueId || device.uniqueId,
            platform: serverInfo.hostPlatform || device.platform,
            paired: true,
            serverCertPem: device.serverCertPem,
            manual: device.manual
          }).catch(() => {});
          void probeRemotePublicHosts('host-details');
        }
        return {device, serverInfo, apps, streamModes};
      } catch (error) {
        throw formatRemoteActionError(error, {device, endpoint});
      } finally {
        if (endpoint?.lease) {
          await endpoint.lease.release().catch(() => {});
        }
      }
    },
    startRemoteStream: async value => {
      const device = findRemoteDevice(value?.hostId);
      const identity = await ensureClientIdentity();
      const clientSettings = clientStore.getState().streamSettings;
      const {width, height} = parseResolution(clientSettings.resolution);
      const isOverlay = isOverlayRoute(device.route);
      const providerId = isOverlay
        ? (device.providerId || networkRouter.resolveProviderForAddress(device.address)?.id || 'tailscale')
        : '';
      const configuredBitrateKbps = resolveStreamBitrateKbps(
        clientSettings,
        device.route
      );
      const launchPlan = await resolveLaunchNetworkPlan({
        route: device.route,
        targetIp: device.address,
        initialConnectionMode: device.connectionMode,
        configuredBitrateKbps,
        waitForDirect: (targetIp, timeoutMs) => networkRouter.waitForDirect(providerId || 'tailscale', targetIp, timeoutMs)
      });
      const effectiveBitrateKbps = launchPlan.effectiveBitrateKbps;
      if (launchPlan.relayBitrateCapped) {
        logDesktop(
          `overlay peer (${providerId || 'mesh'}) ${device.address} stayed on relay after direct wait; ` +
          `capping session bitrate to ${effectiveBitrateKbps}kbps (configured=${configuredBitrateKbps}kbps)`
        );
      } else if (launchPlan.relayMode) {
        logDesktop(`overlay peer (${providerId || 'mesh'}) ${device.address} stayed on relay after direct wait (bitrate=${effectiveBitrateKbps}kbps)`);
      }

      let endpoint = null;
      let savedHost = null;
      try {
        endpoint = await resolveEndpointForDevice(device, { owner: 'stream', priority: 'stream', streaming: true });
        if (endpoint?.skipped) {
          throw new Error('网络通道正忙，请稍后重试。');
        }
        logDesktop(
          `starting remote stream host=${device.name} (${device.address}:${device.port}) route=${device.route}${endpoint.providerId ? ` provider=${endpoint.providerId}` : ''} ` +
          `${width}x${height}@${clientSettings.fps}fps bitrate=${effectiveBitrateKbps}kbps packetSize=${launchPlan.packetSize} ` +
          `(${device.route === 'lan' ? 'lan' : (device.route === 'wan' ? 'wan-direct' : 'overlay')}) codec=${clientSettings.codec} hdr=${Boolean(clientSettings.hdr)}`
        );

        const serverInfo = await gamestream.fetchServerInfo(endpoint, identity, {timeoutMs: 6000});
        const activeEndpoint = serverInfo.httpsPort && !endpoint.isOverlay
          ? {...endpoint, httpsPort: serverInfo.httpsPort}
          : endpoint;

        let effectiveWidth = width;
        let effectiveHeight = height;
        let effectiveFps = clientSettings.fps;
        if (effectiveFps === 0 && (isOverlay || device.route === 'wan')) {
          effectiveFps = launchPlan.relayMode ? 60 : 120;
        }
        if (clientSettings.resolution === 'match-host') {
          const nativeMode = serverInfo.nativeDisplayMode;
          if (nativeMode?.width && nativeMode?.height) {
            effectiveWidth = Math.max(640, Math.min(7680, nativeMode.width - (nativeMode.width % 2)));
            effectiveHeight = Math.max(360, Math.min(4320, nativeMode.height - (nativeMode.height % 2)));
          }
        }
        if (effectiveFps === 0) {
          const nativeHz = Number(serverInfo.nativeDisplayMode?.refreshRate || 0);
          effectiveFps = nativeHz >= 30 && nativeHz <= 240 ? nativeHz : 60;
        }

        let appId = Number(value?.appId || 0);
        let appTitle = String(value?.appTitle || '').trim();
        if (!appId) {
          const apps = await gamestream.fetchAppList(activeEndpoint, identity, {timeoutMs: 8000});
          const desktopApp = apps.find(a => /desktop/i.test(a.title)) || apps[0];
          if (!desktopApp) throw new Error('远端主机没有可用的串流应用。');
          appId = desktopApp.id;
          appTitle = desktopApp.title;
        }

        const modes = await gamestream.fetchStreamModes(activeEndpoint, identity, {timeoutMs: 4000});
        const displayMode = value?.displayMode || clientSettings.displayMode || 'primary';
        const launchFn = serverInfo.currentGame === appId ? gamestream.resumeApp : gamestream.launchApp;
        const session = await launchFn(activeEndpoint, identity, {
          appId,
          width: effectiveWidth,
          height: effectiveHeight,
          fps: effectiveFps,
          bitrateKbps: effectiveBitrateKbps,
          hostAudio: clientSettings.hostAudio,
          hdr: clientSettings.hdr,
          displayMode,
          useSideLanternMode: modes.supported,
          manualVideo: modes.manualVideoVersion > 0
        });

        const rtspSessionUrl = endpoint.isOverlay && endpoint.localPorts
          ? rewriteRtspForLoopback(session.sessionUrl, endpoint.localPorts.rtsp)
          : session.sessionUrl;

        if (endpoint.isOverlay && session.riKeyHex) {
          await networkRouter.setTargetRtspKey(session.riKeyHex, endpoint.providerId);
        }

        savedHost = await clientStore.upsertHost({
          id: device.id,
          name: device.name,
          address: device.address,
          port: device.port,
          httpsPort: serverInfo.httpsPort || device.httpsPort,
          route: device.route,
          providerId: endpoint.providerId || device.providerId || '',
          publicHost: publicWan.isPublicIpv4(serverInfo.externalIp) ? serverInfo.externalIp : (device.publicHost || ''),
          uniqueId: serverInfo.uniqueId || device.uniqueId,
          platform: serverInfo.hostPlatform || device.platform,
          paired: true,
          serverCertPem: device.serverCertPem,
          manual: device.manual
        });
        await clientStore.markRecentHost(savedHost.id);

        activeRemoteSession = {
          hostId: savedHost.id,
          hostName: device.name,
          targetIp: device.address,
          basePort: device.port,
          endpoint: activeEndpoint,
          isOverlay: endpoint.isOverlay,
          isTailscale: endpoint.isTailscale,
          providerId: endpoint.providerId || ''
        };

        await player.start({
          hostId: savedHost.id,
          hostName: device.name,
          appTitle,
          hostAddress: activeEndpoint.host,
          targetHostAddress: device.address,
          httpPort: activeEndpoint.httpPort,
          httpsPort: activeEndpoint.httpsPort,
          rtspSessionUrl,
          appVersion: serverInfo.appVersion,
          gfeVersion: serverInfo.gfeVersion,
          serverCodecModeSupport: serverInfo.serverCodecModeSupport,
          width: effectiveWidth,
          height: effectiveHeight,
          fps: effectiveFps,
          bitrateKbps: effectiveBitrateKbps,
          route: endpoint.isOverlay ? (device.route || 'remote') : launchPlan.route,
          packetSize: launchPlan.packetSize,
          relayMode: launchPlan.relayMode,
          relayBitrateCapped: launchPlan.relayBitrateCapped,
          codec: clientSettings.codec,
          hdr: clientSettings.hdr,
          riKeyHex: session.riKeyHex,
          riKeyId: session.riKeyId,
          captureSystemKeys: clientSettings.captureSystemKeys,
          showStatsOverlay: clientSettings.showStatsOverlay,
          mouseMode: clientSettings.mouseMode,
          fullscreen: clientSettings.windowMode === 'fullscreen',
          title: appTitle ? `${device.name} · ${appTitle}` : device.name,
          hostHeader: activeEndpoint.hostHeader || '',
          clientCertPem: identity.certPem,
          clientKeyPem: identity.keyPem,
          serverCertPem: activeEndpoint.serverCertPem || '',
          micMode: clientSettings.micMode || 'auto'
        });

        return state();
      } catch (error) {
        if (activeRemoteSession?.hostId === (savedHost?.id || device.id)) {
          activeRemoteSession = null;
        }
        if (endpoint?.lease) {
          await endpoint.lease.release().catch(() => {});
        }
        throw formatRemoteActionError(error, {device, endpoint, isOverlay});
      }
    },
    stopRemoteStream: async value => {
      logDesktop(`stopping remote stream cancelRemote=${Boolean(value?.cancelRemote)}`);
      const current = activeRemoteSession;
      activeRemoteSession = null;
      syncClipboardLifecycle('stream_stopped');
      try {
        await player.stop();
        if (value?.cancelRemote && current?.endpoint) {
          const identity = await ensureClientIdentity();
          await gamestream.cancelApp(current.endpoint, identity).catch(() => {});
        }
        if (current?.endpoint?.lease) {
          await current.endpoint.lease.release().catch(() => {});
        } else if (current?.isOverlay) {
          await networkRouter.clearTarget(current.providerId).catch(() => {});
        }
        return state();
      } catch (error) {
        throw formatRemoteActionError(error, {
          hostName: current?.hostName || '',
          hostAddress: current?.targetIp || '',
          isOverlay: Boolean(current?.isOverlay)
        });
      }
    },
    setClientStreamSettings: async patch => {
      await clientStore.updateStreamSettings(patch);
      if (typeof patch?.captureSystemKeys === 'boolean' && player.getState().phase !== 'idle') {
        await player.setCaptureKeys(patch.captureSystemKeys).catch(() => {});
      }
      if (typeof patch?.showStatsOverlay === 'boolean' && player.getState().phase !== 'idle') {
        await player.setStatsOverlay(patch.showStatsOverlay).catch(() => {});
      }
      if (typeof patch?.clipboardSync === 'boolean') {
        syncClipboardLifecycle(patch.clipboardSync ? '' : 'client_toggle_off');
      }
      if (typeof patch?.micMode === 'string' && player.getState().phase !== 'idle') {
        await player.setMicMode(patch.micMode).catch(() => {});
      }
      return state();
    },
    copyText: async value => {
      if (typeof value !== 'string' || !value || value.length > 512 * 1024) throw new Error('复制内容无效。');
      await clipboard.writeText(value);
      return true;
    },
    saveSettings: async value => {
      if (!value || !['primary', 'virtual', undefined].includes(value.source)) throw new Error('串流来源无效。');
      const outputId = value.source === 'virtual'
        ? (await virtualDisplay.getStatus()).outputId
        : value.source === 'primary' ? '' : undefined;
      if (value.source === 'virtual' && !outputId) throw new Error('虚拟显示器当前不可用于串流。');
      await host.saveSettings(value, outputId);
      await syncRemoteAccessToEngine();
      await refreshDisplay(true);
      return state();
    },
    setHostPort: value => setHostPort(typeof value === 'object' && value !== null ? value.port : value),
    setPreferences: patch => {
      const job = preferencesWrite.then(() => setPreferences(patch));
      preferencesWrite = job.catch(() => {});
      return job;
    },
    approvePairing: async value => {await host.approvePairing(value); return state();},
    cancelPairing: async id => {await host.cancelPairing(id); return state();},
    unpair: async id => {await host.unpair(id); return state();},
    openPermissionSettings: async id => {
      if (isMac) await openPermissionSettings(id, url => shell.openExternal(url));
      return state();
    },
    requestPermission: async id => {
      if (!isMac) return state();
      if (host.getState().phase === 'running') {
        await host.requestPermission(id);
      } else {
        if (id === 'input') {
          try {
            systemPreferences.isTrustedAccessibilityClient(true);
          } catch {}
        }
        await openPermissionSettings(id, url => shell.openExternal(url));
        await host.refresh();
      }
      return state();
    },
    getApplications: host.getApplications,
    saveApplication: host.saveApplication,
    deleteApplication: host.deleteApplication,
    installVirtualMic: async () => {
      const result = await virtualMic.install();
      if (result.needsReboot) {
        logDesktop(`virtual mic install completed with needsReboot=true (coreAudioRestarted=${result.coreAudioRestarted}, deviceReady=${result.deviceReady})`);
      }
      publish();
      return state();
    },
    uninstallVirtualMic: async () => {
      const result = await virtualMic.uninstall();
      if (result.needsReboot) {
        logDesktop(`virtual mic uninstall completed with needsReboot=true (coreAudioRestarted=${result.coreAudioRestarted}, deviceReady=${result.deviceReady})`);
      }
      publish();
      return state();
    },
    openLogs,
    getLogs: async value => diagnosticsLog.readLogs({source: value?.source, maxLines: value?.maxLines}),
    exportLogs,
    pickCoverImage: async value => pickCoverImage(value),
    powerGetConfigs: async () => powerStore.getAllMasked(),
    powerSaveConfig: async value => powerStore.saveConfig(value?.hostId, value?.config),
    powerDiscoverBemfa: async value => powerCard.discoverBemfaDevices(
      value?.uid || powerStore.getDecrypted(value?.hostId)?.bemfa?.uid || ''
    ),
    powerVerifyBemfa: async value => powerCard.verifyBemfaDevice({
      uid: value?.uid || powerStore.getDecrypted(value?.hostId)?.bemfa?.uid || '',
      topic: value?.topic,
      protocolType: value?.protocolType
    }),
    powerCheckOnline: async value => {
      const cfg = powerStore.getDecrypted(value?.hostId);
      const dev = getMergedRemoteDevices().find(d => d.id === value?.hostId);
      const authOnline = dev ? Boolean(dev.online) : Boolean(value?.hostOnline);
      return powerCard.checkPowerCardOnline(cfg, { hostOnline: authOnline });
    },
    powerExecuteAction: async value => {
      const hostId = String(value?.hostId || 'local').trim();
      const cfg = powerStore.getDecrypted(hostId);
      const dev = hostId !== 'local' ? getMergedRemoteDevices().find(d => d.id === hostId) : null;
      const authHostOnline = hostId === 'local' ? true : Boolean(dev?.online);
      const actionName = String(value?.action || '');
      if (hostId !== 'local' && (actionName === 'shutdown' || actionName === 'reboot') && !cfg?.bemfa?.uid) {
        throw new Error('远程设备未配置巴法云开机卡，为安全起见拒绝执行本机关机/重启命令。');
      }
      return powerCard.executePowerAction({
        deviceId: hostId,
        action: actionName,
        isHostOnline: authHostOnline,
        powerControl: cfg,
        allowForce: Boolean(value?.allowForce),
        forceRebootWaitSec: value?.forceRebootWaitSec
      });
    },
    powerCheckWolReadiness: async () => wol.checkLocalWolReadiness(),
    refreshPublicWan: async () => {
      await syncLocalPublicWan('manual-refresh');
      return state();
    },
    setPublicWanConfig: async value => {
      const mode = value?.mode === 'manual' ? 'manual' : 'auto';
      const manualHost = typeof value?.manualHost === 'string' ? value.manualHost.trim() : '';
      await clientStore.setPublicWanConfig({ mode, manualHost });
      await syncLocalPublicWan('config-change');
      return state();
    },
    fileManagerListLocal: async value => listLocalDirectory(value?.dirPath),
    fileManagerListRemote: async value => handleFileManagerListRemote(value),
    fileManagerUpload: async value => handleFileManagerUpload(value),
    fileManagerDownload: async value => handleFileManagerDownload(value),
    fileManagerCancel: async () => {
      if (activeFileManagerAbort) {
        activeFileManagerAbort.abort();
        activeFileManagerAbort = null;
      }
      return { ok: true };
    },
    updaterCheck: async () => desktopUpdater.checkForUpdate(),
    updaterDownloadAndInstall: async () => desktopUpdater.downloadAndInstall({
      onProgress: (progress) => {
        if (window && !window.isDestroyed()) {
          window.webContents.send('side-lantern:updater-progress', progress);
        }
      }
    })
  };
  for (const [name, action] of Object.entries(actions)) {
    ipcMain.handle(`side-lantern:${name}`, async (event, input) => {
      if (event.sender !== window?.webContents || event.senderFrame?.parent ||
          event.senderFrame?.url !== pathToFileURL(rendererFile).href) {
        throw new Error('未授权的桌面请求。');
      }
      try {
        return await action(input);
      } catch (error) {
        const primary = error?.message || String(error);
        const raw = error?.technicalMessage && error.technicalMessage !== primary
          ? `${primary} (raw: ${error.technicalMessage})`
          : (error?.cause instanceof Error && error.cause.message && error.cause.message !== primary
              ? `${primary} (cause: ${error.cause.message})`
              : primary);
        logDesktop(`IPC ${name} failed: ${raw}`);
        throw error;
      }
    });
  }
  ipcMain.on('side-lantern:startAppDrag', (event) => {
    if (event.sender !== window?.webContents || event.senderFrame?.parent ||
        event.senderFrame?.url !== pathToFileURL(rendererFile).href) {
      return;
    }
    const target = getMacAppBundlePath();
    if (target) {
      event.sender.startDrag({file: target, icon: getMacDragIcon()});
    }
  });

  const pairingPopupActions = {
    getState: async () => pairingPopupState(),
    approvePairing: async value => {
      pairingPopupApproving += 1;
      try {
        await host.approvePairing(value);
        if (!host.getState().pairings?.length) {
          pairingPopupHoldUntil = Math.max(pairingPopupHoldUntil, Date.now() + 900);
        }
        return pairingPopupState();
      } catch (error) {
        pairingPopupHoldUntil = Math.max(pairingPopupHoldUntil, Date.now() + 4000);
        throw error;
      } finally {
        pairingPopupApproving = Math.max(0, pairingPopupApproving - 1);
        if (pairingPopupApproving === 0 && !host.getState().pairings?.length &&
            pairingPopupWindow && !pairingPopupWindow.isDestroyed()) {
          closePairingPopup(false);
        }
      }
    },
    cancelPairing: async id => {
      await host.cancelPairing(id);
      return pairingPopupState();
    },
    dismiss: async () => {
      pairingPopupHoldUntil = 0;
      closePairingPopup(true);
      return { dismissed: true };
    }
  };
  for (const [name, action] of Object.entries(pairingPopupActions)) {
    ipcMain.handle(`side-lantern-pairing:${name}`, async (event, input) => {
      if (event.sender !== pairingPopupWindow?.webContents || event.senderFrame?.parent ||
          event.senderFrame?.url !== pathToFileURL(pairingPopupFile).href) {
        throw new Error('未授权的桌面请求。');
      }
      try {
        return await action(input);
      } catch (error) {
        logDesktop(`IPC pairing-popup:${name} failed: ${error?.message || error}`);
        throw error;
      }
    });
  }
}

function formatPairingSource(pairing, language = preferences.language) {
  return resolvePairingSource(pairing, language).label;
}

function pairingPopupState() {
  const hostState = host.getState();
  return {
    phase: hostState.phase,
    pairings: hostState.phase === 'running' ? (hostState.pairings ?? []) : [],
    focusPairingId: pairingPopupFocusId,
    focusNonce: pairingPopupFocusNonce,
    language: preferences.language || 'zh-CN',
    theme: preferences.theme || 'system',
    platform: process.platform
  };
}

function publishPairingPopup() {
  const contents = pairingPopupWindow?.webContents;
  if (contents && !contents.isDestroyed()) {
    contents.send('side-lantern-pairing:state', pairingPopupState());
  }
}

function closePairingPopup(force = false) {
  if (pairingPopupCloseTimer) {
    clearTimeout(pairingPopupCloseTimer);
    pairingPopupCloseTimer = null;
  }
  if (!pairingPopupWindow || pairingPopupWindow.isDestroyed()) return;
  if (!force && !quitAllowed && pairingPopupApproving > 0) return;
  const remainingHold = force ? 0 : pairingPopupHoldUntil - Date.now();
  if (remainingHold > 0 && !quitAllowed) {
    pairingPopupCloseTimer = setTimeout(() => {
      pairingPopupCloseTimer = null;
      if (pairingPopupApproving === 0 && !host.getState().pairings?.length) closePairingPopup(true);
    }, remainingHold);
    pairingPopupCloseTimer.unref?.();
    return;
  }
  pairingPopupHoldUntil = 0;
  pairingPopupWindow.close();
}

async function openPairingPopup({ focusPairingId = null, stealFocus = true } = {}) {
  if (quitAllowed || smoke) return;
  pairingPopupFocusId = focusPairingId;
  pairingPopupFocusNonce += 1;
  pairingPopupStealFocus = stealFocus;
  if (pairingPopupWindow && !pairingPopupWindow.isDestroyed()) {
    if (pairingPopupReady) {
      publishPairingPopup();
      if (stealFocus) {
        pairingPopupWindow.show();
        pairingPopupWindow.focus();
      }
    }
    return;
  }

  const popupWidth = 400;
  const popupHeight = 368;
  let x;
  let y;
  try {
    const workArea = screen.getPrimaryDisplay().workArea;
    x = Math.round(workArea.x + workArea.width - popupWidth - 16);
    y = isMac
      ? Math.round(workArea.y + 16)
      : Math.round(workArea.y + workArea.height - popupHeight - 16);
  } catch {}

  pairingPopupReady = false;
  const popup = new BrowserWindow({
    width: popupWidth,
    height: popupHeight,
    useContentSize: true,
    ...(Number.isFinite(x) && Number.isFinite(y) ? { x, y } : {}),
    show: false,
    resizable: false,
    minimizable: false,
    maximizable: false,
    fullscreenable: false,
    alwaysOnTop: true,
    ...(isMac ? {} : { icon: path.join(__dirname, 'assets', 'app.ico') }),
    title: translate(preferences.language, 'pairingPopupTitle'),
    autoHideMenuBar: true,
    backgroundColor: nativeTheme.shouldUseDarkColors ? '#1b211e' : '#f5f7f4',
    webPreferences: {
      preload: path.join(__dirname, 'pairing-popup-preload.cjs'),
      sandbox: true,
      contextIsolation: true,
      nodeIntegration: false
    }
  });
  pairingPopupWindow = popup;
  popup.setAlwaysOnTop(true, 'floating');
  if (isMac) {
    popup.setVisibleOnAllWorkspaces(true, { visibleOnFullScreen: true });
  }
  popup.webContents.setWindowOpenHandler(() => ({ action: 'deny' }));
  popup.webContents.on('will-navigate', event => event.preventDefault());
  popup.webContents.session.setPermissionRequestHandler((_contents, _permission, callback) => callback(false));
  popup.webContents.session.setPermissionCheckHandler(() => false);
  popup.on('focus', () => {
    if (isWin) popup.flashFrame(false);
  });
  popup.once('ready-to-show', () => {
    if (quitAllowed || popup.isDestroyed() || pairingPopupWindow !== popup) return;
    pairingPopupReady = true;
    publishPairingPopup();
    if (pairingPopupStealFocus) {
      popup.show();
      popup.focus();
    } else {
      popup.showInactive();
    }
    if (isWin && !popup.isFocused()) {
      popup.flashFrame(true);
    }
  });
  popup.once('closed', () => {
    if (pairingPopupWindow === popup) {
      pairingPopupWindow = undefined;
      pairingPopupLoading = undefined;
      pairingPopupReady = false;
      pairingPopupFocusId = null;
      pairingPopupApproving = 0;
    }
  });

  pairingPopupLoading = popup.loadFile(pairingPopupFile).catch(error => {
    if (!popup.isDestroyed()) popup.destroy();
    throw error;
  });
  await pairingPopupLoading;
}

function showPairingNotification({ pairing, totalCount }) {
  if (smoke || !Notification.isSupported()) return;
  const lang = preferences.language;
  const device = pairing?.name || translate(lang, 'moonlightDevice');
  const source = formatPairingSource(pairing, lang);
  const body = totalCount > 1
    ? translate(lang, 'pairingNotificationBodyMultiple', { device, count: totalCount })
    : translate(lang, 'pairingNotificationBody', { device, source });
  try {
    const notification = new Notification({
      title: translate(lang, 'pairingNotificationTitle'),
      body,
      silent: false
    });
    notification.on('click', () => {
      pairingPrompt.openPrompt(pairing?.id || null);
    });
    notification.on('close', () => {
      activePairingNotifications.delete(notification);
    });
    activePairingNotifications.add(notification);
    notification.show();
  } catch (error) {
    logDesktop(`pairing notification failed: ${error?.message || error}`);
  }
}

async function openMainWindowForPairing(pairingId) {
  await showWindow();
  const contents = window?.webContents;
  if (contents && !contents.isDestroyed()) {
    contents.send('side-lantern:open-pairing-prompt', { pairingId, forceFocus: true });
  }
}

const pairingPrompt = createPairingPromptController({
  isMainWindowFocused: () => Boolean(window && !window.isDestroyed() && window.isVisible() && window.isFocused()),
  isPopupEnabled: () => resolvePairingPopupEnabled(preferences),
  isPopupOpen: () => Boolean(pairingPopupWindow && !pairingPopupWindow.isDestroyed()),
  openPopup: ({ focusPairingId, stealFocus }) => {
    void openPairingPopup({ focusPairingId, stealFocus }).catch(error => {
      logDesktop(`openPairingPopup failed: ${error?.message || error}`);
    });
  },
  pushPopupState: () => publishPairingPopup(),
  closePopup: () => closePairingPopup(),
  notifyMainWindowPairing: pairing => {
    const contents = window?.webContents;
    if (contents && !contents.isDestroyed()) {
      contents.send('side-lantern:open-pairing-prompt', { pairingId: pairing?.id || null, forceFocus: false });
    }
  },
  openMainWindowPairing: pairingId => {
    void openMainWindowForPairing(pairingId).catch(error => {
      logDesktop(`openMainWindowForPairing failed: ${error?.message || error}`);
    });
  },
  showNotification: showPairingNotification,
  requestAttention: ({ popupOpen }) => {
    if (smoke) return;
    if (isMac) {
      // Only bounce Dock if Dock is already visible (main window open); preserve tray-only dock-hide behavior.
      if (window && !window.isDestroyed()) {
        app.dock?.bounce?.('informational');
      }
    } else if (isWin) {
      if (popupOpen && pairingPopupWindow && !pairingPopupWindow.isDestroyed() && !pairingPopupWindow.isFocused()) {
        pairingPopupWindow.flashFrame(true);
      } else if (window && !window.isDestroyed() && !window.isFocused()) {
        window.flashFrame(true);
      }
    }
  },
  onTrayUpdate: () => updateTrayMenu()
});

function getWindowThemeColors() {
  const dark = nativeTheme.shouldUseDarkColors;
  return {
    backgroundColor: dark ? '#0b0f17' : '#f4f7fb',
    symbolColor: dark ? '#cbd5e1' : '#334155'
  };
}

function syncWindowTitleBarOverlay() {
  if (!isWin || !window || window.isDestroyed() || typeof window.setTitleBarOverlay !== 'function') return;
  const { symbolColor } = getWindowThemeColors();
  try {
    window.setTitleBarOverlay({
      color: '#00000000',
      symbolColor,
      height: 40
    });
  } catch {
    // Ignore on platforms/modes without overlay support.
  }
}

nativeTheme.on('updated', () => {
  syncWindowTitleBarOverlay();
});

async function createWindow() {
  const { backgroundColor, symbolColor } = getWindowThemeColors();
  const view = new BrowserWindow({
    width: 1120, height: 800, minWidth: 680, minHeight: 560, show: false,
    ...(isMac ? {} : {icon: path.join(__dirname, 'assets', 'app.ico')}),
    ...(isWin ? {
      titleBarStyle: 'hidden',
      titleBarOverlay: {
        color: '#00000000',
        symbolColor,
        height: 40
      }
    } : {}),
    title: 'QLink', autoHideMenuBar: true, backgroundColor,
    webPreferences: {preload: path.join(__dirname, 'preload.cjs'), sandbox: true, contextIsolation: true, nodeIntegration: false}
  });
  window = view;
  view.webContents.setWindowOpenHandler(() => ({action: 'deny'}));
  view.webContents.on('will-navigate', event => event.preventDefault());
  view.webContents.session.setPermissionRequestHandler((_contents, _permission, callback) => callback(false));
  view.webContents.session.setPermissionCheckHandler(() => false);
  view.on('focus', () => {
    if (isWin) view.flashFrame(false);
    if (isMac) {
      void host.refresh().finally(publish);
    }
  });
  view.on('minimize', () => {
    if (smoke) view.close();
    else view.hide();
  });
  view.once('closed', () => {
    window = undefined;
    windowLoading = undefined;
    if (isMac && !quitAllowed && !smoke) app.dock?.hide();
  });
  try {
    await view.loadFile(rendererFile);
  } catch (error) {
    if (!view.isDestroyed()) view.destroy();
    throw error;
  }
}

function updateApplicationMenu() {
  if (!isMac) {
    Menu.setApplicationMenu(null);
    return;
  }
  Menu.setApplicationMenu(Menu.buildFromTemplate([
    {
      label: 'QLink',
      submenu: [
        {label: translate(preferences.language, 'trayOpen'), click: openDesktop},
        {type: 'separator'},
        {role: 'hide'},
        {role: 'hideOthers'},
        {role: 'unhide'},
        {type: 'separator'},
        {label: translate(preferences.language, 'trayExit'), accelerator: 'Command+Q', click: () => {void requestQuit({source: 'menu'}).catch(console.error);}}
      ]
    },
    {role: 'editMenu'},
    {role: 'windowMenu'}
  ]));
}

function createTray() {
  const icon = nativeImage.createFromPath(path.join(__dirname, 'assets', isMac ? 'trayTemplate.png' : 'tray.png'));
  if (isMac) icon.setTemplateImage(true);
  tray = new Tray(icon);
  tray.setToolTip('QLink');
  tray.on('click', openDesktop);
  updateTrayMenu();
}

function updateTrayMenu() {
  updateApplicationMenu();
  if (!tray) return;
  const hostState = host.getState();
  const pendingPairings = hostState.phase === 'running' && Array.isArray(hostState.pairings) ? hostState.pairings : [];
  const lang = preferences.language;
  if (pendingPairings.length > 0) {
    tray.setToolTip(translate(lang, 'trayPairingTooltip', { count: pendingPairings.length }));
  } else if (hostState.phase === 'running') {
    tray.setToolTip(lang === 'zh-CN' ? 'QLink · 主机就绪' : 'QLink · Host Ready');
  } else if (hostState.phase === 'starting') {
    tray.setToolTip(lang === 'zh-CN' ? 'QLink · 主机启动中' : 'QLink · Host Starting');
  } else if (hostState.phase === 'error') {
    tray.setToolTip(lang === 'zh-CN' ? 'QLink · 主机服务异常' : 'QLink · Host Error');
  } else {
    tray.setToolTip(lang === 'zh-CN' ? 'QLink · 仅客户端模式' : 'QLink · Client Mode');
  }
  const pairingItems = pendingPairings.slice(0, 5).map(pairing => ({
    label: translate(lang, 'trayPairingItem', {
      device: pairing.name || translate(lang, 'moonlightDevice'),
      source: formatPairingSource(pairing, lang)
    }),
    click: () => pairingPrompt.openPrompt(pairing.id)
  }));
  const template = [
    ...(pairingItems.length ? [...pairingItems, { type: 'separator' }] : []),
    {label: translate(lang, 'trayOpen'), click: openDesktop},
    {type: 'separator'},
    {label: translate(lang, 'trayExit'), click: () => {void requestQuit({source: 'tray'}).catch(console.error);}}
  ];
  tray.setContextMenu(Menu.buildFromTemplate(template));
}

async function migrateProfile() {
  const exportAt = process.argv.indexOf('--export-profile');
  const importAt = process.argv.indexOf('--import-profile');
  if (exportAt < 0 && importAt < 0) return false;
  if ((!isMac && process.platform !== 'win32') || (exportAt >= 0 && importAt >= 0)) {
    throw new Error('请选择一种有效的迁移操作。');
  }
  const backupStorage = isMac ? macosBackupStorage : windowsBackupStorage;
  if (exportAt >= 0) {
    const [source, backup] = process.argv.slice(exportAt + 1);
    if (!source || !backup) throw new Error('导出需要原 Sunshine 配置目录和备份文件路径。');
    console.log(JSON.stringify(await exportSunshineProfile({source, backup, storage: backupStorage})));
  } else {
    const backup = process.argv[importAt + 1];
    if (!backup) throw new Error('导入需要备份文件路径。');
    await fs.mkdir(privateHost, {recursive: true});
    await restoreSunshineProfile({backup, target: path.join(privateHost, 'config'), storage: backupStorage});
    console.log('迁移已完成。下次启动时将使用导入的主机身份和应用列表。');
  }
  return true;
}

function requestsMigration(args) {
  return args.includes('--export-profile') || args.includes('--import-profile');
}

async function boot() {
  await fs.mkdir(dataDir, {recursive: true});
  if (await migrateProfile()) {
    app.exit(0);
    return;
  }
  await loadPreferences();
  logDesktop(`startup version=${app.getVersion()} platform=${process.platform} arch=${process.arch} packaged=${installed} port=${hostPort}`);
  const clientState = await clientStore.load();
  await ensureClientIdentity().catch(err => {
    console.error('Client identity init failed:', err.message);
    logDesktop(`client identity init failed: ${err.message}`);
  });
  if (!smoke) {
    await networkRouter.setHosting(false, hostPort).catch(() => {});
    await networkRouter.load();
    lanDiscovery.start();
    registerPowerMonitor();
  }
  updateApplicationMenu();
  registerIpc();
  if (!smoke) createTray();
  if (isMac && !smoke && process.argv.includes('--tray')) app.dock?.hide();
  if (smoke || !process.argv.includes('--tray')) await showWindow();
  if (smoke) {
    const ready = await window.webContents.executeJavaScript('Boolean(window.sideLantern && document.querySelector("[data-panel=host]"))');
    if (!ready) throw new Error('Electron renderer did not initialize.');
    await host.start();
    await syncRemoteAccessToEngine();
    const snapshot = await window.webContents.executeJavaScript('window.sideLantern.getState()');
    if (snapshot.phase !== 'running' || snapshot.error) throw new Error(snapshot.error ?? 'Private host did not enter running state.');
    const themed = await window.webContents.executeJavaScript('window.sideLantern.setPreferences({theme:"dark", language:"en"})');
    const saved = JSON.parse(await fs.readFile(preferencesFile, 'utf8'));
    if (themed.preferences.theme !== 'dark' || saved.theme !== 'dark' || nativeTheme.themeSource !== 'dark' ||
        themed.preferences.language !== 'en' || saved.language !== 'en') {
      throw new Error('Renderer theme or language preference did not persist.');
    }
    const localized = await window.webContents.executeJavaScript('document.documentElement.lang');
    if (localized !== 'en' || themed.phase !== 'running') {
      throw new Error('The running renderer did not apply the language change.');
    }
    const first = window;
    const contents = first.webContents;
    const closed = once(first, 'closed', {signal: AbortSignal.timeout(3000)});
    first.emit('minimize');
    await closed;
    if (!contents.isDestroyed() || BrowserWindow.getAllWindows().length || host.getState().phase !== 'running') {
      throw new Error('Minimizing did not release the renderer while keeping the host running.');
    }
    await showWindow();
    const restored = await window.webContents.executeJavaScript('window.sideLantern.getState()');
    if (restored.phase !== 'running' || restored.preferences.language !== 'en') {
      throw new Error('The reopened window did not recover the host state.');
    }
    if (!installed) {
      const success = await window.webContents.executeJavaScript(`(async () => {
        document.querySelector('[data-page="host"]').click();
        document.querySelector('[data-host-tab="apps"]').click();
        if (document.querySelector('[data-host-panel="apps"]').hidden) return false;
        const api = window.sideLantern;
        const app = {index: -1, name: 'SideLantern smoke ${process.pid}', command: '', workingDirectory: '', imagePath: ''};
        await api.saveApplication(app);
        const created = (await api.getApplications()).find(item => item.name === app.name);
        await api.saveApplication({...created, name: app.name + ' edited'});
        const edited = (await api.getApplications()).find(item => item.name === app.name + ' edited');
        await api.deleteApplication(edited);
        return (await api.getApplications()).every(item => !item.name.startsWith(app.name));
      })()`);
      if (!success) throw new Error('Streaming app changes did not round-trip through the management API.');
    }
    console.log(`SideLantern smoke passed: renderer release and restore, theme, language, authenticated API, private host on port ${hostPort}.`);
    if (!process.argv.includes('--smoke-hold')) await requestQuit({source: 'smoke', force: true});
    return;
  }
  if (clientState.allowRemoteControl) {
    void host.start().then(async () => {
      await syncRemoteAccessToEngine();
      void syncLocalPublicWan('host-started');
      await refreshDisplay(true);
    }).catch(error => {
      console.error(error.message);
      logDesktop(`auto-start host failed: ${error.message}`);
    });
  }
  timer = setInterval(() => {
    if (window?.isVisible()) {
      void host.refresh();
      void refreshDisplay();
    } else if (host.getState().phase === 'running') {
      void host.refreshPairings();
    }
  }, 1500);
  timer.unref();
}

process.on('unhandledRejection', reason => {
  const message = reason instanceof Error ? (reason.stack || reason.message) : String(reason);
  logDesktop(`unhandledRejection: ${message}`);
});

if (!app.requestSingleInstanceLock()) {
  if (requestsMigration(process.argv)) {
    console.error('请先从托盘完全退出 QLink，再运行迁移。');
    app.exit(1);
  } else app.quit();
} else {
  app.on('second-instance', (_event, args) => {
    if (tray && !requestsMigration(args)) openDesktop();
  });
  app.on('activate', () => {
    if (!quitAllowed && !smoke) openDesktop();
  });
  app.on('window-all-closed', () => {}); // The tray owns the desktop lifetime.
  app.on('before-quit', event => {
    if (quitAllowed) return;
    event.preventDefault();
    void requestQuit({source: 'before-quit', force: smoke}).catch(console.error);
  });
  app.on('session-end', () => {
    logDesktop('system session-end event received; forcing quit');
    void requestQuit({source: 'session-end', force: true}).catch(error => {
      console.error(error);
      app.exit(1);
    });
  });
  for (const signal of ['SIGTERM', 'SIGINT']) {
    process.on(signal, () => {
      logDesktop(`received ${signal}; forcing quit`);
      void requestQuit({source: signal, force: true}).catch(error => {
        console.error(error);
        app.exit(1);
      });
    });
  }
  app.whenReady().then(async () => {
    logDesktop(`starting QLink core=v${coreAppVersion} active=v${activeAppVersion}`);
    return boot().then(async () => {
      await migrateLegacyQLinkV4({
        dataDir,
        powerStore,
        onEasyTierRoom: async ({ networkName, networkSecret, peers }) => {
          const cleanPeers = Array.isArray(peers) ? peers.map(p => String(p || '').trim()).filter(Boolean) : [];
          if (networkName && networkSecret && typeof easytierProvider?.importInviteToken === 'function') {
            const effectivePeers = cleanPeers.length > 0 ? cleanPeers : ['tcp://easytier.weiai.org.cn:11010'];
            const token = encodeInviteToken({ networkName, networkSecret, peers: effectivePeers });
            await easytierProvider.importInviteToken(token);
          } else if (cleanPeers.length > 0 && typeof easytierProvider?.setCustomPeers === 'function') {
            await easytierProvider.setCustomPeers(cleanPeers);
          }
        },
        onDevice: async (dev) => {
          if (dev?.address) {
            await clientStore.upsertHost({
              id: dev.id,
              name: dev.name,
              address: dev.address,
              port: Number(dev.port || dev.httpPort || 47989)
            });
          }
        },
        onLog: msg => logDesktop(msg)
      }).catch(err => logDesktop(`legacy v4 migration error: ${err?.message || err}`));
      confirmHotPatchBoot(activeAppVersion);
      if (isWin) {
        void sessionDropHelper.start().catch(err => logDesktop(`[drop-helper] start failed: ${err?.message || err}`));
      }
      void roomAutoPairServer.start();
      void syncLocalPublicWan('startup');
      void probeRemotePublicHosts('startup');
      if (!publicWanSyncTimer) {
        publicWanSyncTimer = setInterval(() => {
          void syncLocalPublicWan('periodic');
          void probeRemotePublicHosts('periodic');
        }, 10 * 60 * 1000);
        publicWanSyncTimer.unref?.();
      }
    });
  }).catch(async error => {
    console.error(error.stack);
    if (error.cause) console.error(error.cause.message);
    logDesktop(`fatal startup error: ${error.stack || error.message}`);
    unregisterPowerMonitor();
    await diagnosticsLog.flush().catch(() => {});
    lanDiscovery.stop();
    await player.teardown().catch(console.error);
    await networkRouter.teardown().catch(console.error);
    await host.stop().catch(console.error);
    app.exit(1);
  });
}
