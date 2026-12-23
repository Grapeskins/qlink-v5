const { spawn: defaultSpawn } = require('node:child_process');
const { once } = require('node:events');
const { existsSync: defaultExistsSync } = require('node:fs');
const { formatRemoteError } = require('./remote-error.cjs');

const STOP_GRACE_MS = 3000;
const KILL_GRACE_MS = 2000;
const RELAY_SAFE_BITRATE_KBPS = 6000;
const DIRECT_WAIT_TIMEOUT_MS = 1500;
const LAN_PACKET_SIZE = 1392;
const WAN_PACKET_SIZE = 1360;
const OVERLAY_PACKET_SIZE = 1200;
const REMOTE_PACKET_SIZE = 1024;

function parseIpv4Octets(address) {
  const match = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(String(address || '').trim());
  if (!match) return null;
  const octets = match.slice(1).map(Number);
  return octets.every((octet) => octet >= 0 && octet <= 255) ? octets : null;
}

function isLoopbackAddress(address) {
  const normalized = String(address || '').trim().toLowerCase();
  if (!normalized) return false;
  if (normalized === 'localhost' || normalized === '::1' || normalized === '[::1]') return true;
  const octets = parseIpv4Octets(normalized);
  return Boolean(octets && octets[0] === 127);
}

function isTailscaleAddress(address) {
  const normalized = String(address || '').trim().toLowerCase();
  if (!normalized) return false;
  if (normalized.startsWith('fd7a:115c:a1e0:') || normalized.startsWith('[fd7a:115c:a1e0:')) return true;
  const octets = parseIpv4Octets(normalized);
  return Boolean(octets && octets[0] === 100 && octets[1] >= 64 && octets[1] <= 127);
}

function isEasyTierAddress(address) {
  const octets = parseIpv4Octets(address);
  return Boolean(octets && octets[0] === 10 && octets[1] === 126 && octets[2] === 126);
}

function isRfc1918LanAddress(address) {
  const octets = parseIpv4Octets(address);
  if (!octets) return false;
  if (isEasyTierAddress(address)) return false;
  if (octets[0] === 10) return true;
  if (octets[0] === 172 && octets[1] >= 16 && octets[1] <= 31) return true;
  if (octets[0] === 192 && octets[1] === 168) return true;
  if (octets[0] === 169 && octets[1] === 254) return true;
  return false;
}

function isOverlayRoute(route) {
  const normalized = String(route || '').trim().toLowerCase();
  return normalized === 'tailscale' ||
    normalized === 'remote' ||
    normalized === 'overlay' ||
    normalized.startsWith('mesh:');
}

function resolvePacketSize({ route = '', hostAddress = '', packetSize = 0 } = {}) {
  const normalizedRoute = String(route || '').trim().toLowerCase();
  let defaultSize;
  if (normalizedRoute === 'tailscale') {
    defaultSize = REMOTE_PACKET_SIZE;
  } else if (normalizedRoute === 'remote' || normalizedRoute === 'overlay' || normalizedRoute.startsWith('mesh:')) {
    defaultSize = OVERLAY_PACKET_SIZE;
  } else if (normalizedRoute === 'wan') {
    defaultSize = WAN_PACKET_SIZE;
  } else if (normalizedRoute === 'lan' || normalizedRoute === 'local') {
    defaultSize = LAN_PACKET_SIZE;
  } else if (isTailscaleAddress(hostAddress) || isLoopbackAddress(hostAddress)) {
    defaultSize = REMOTE_PACKET_SIZE;
  } else if (isEasyTierAddress(hostAddress)) {
    defaultSize = OVERLAY_PACKET_SIZE;
  } else if (isRfc1918LanAddress(hostAddress)) {
    defaultSize = LAN_PACKET_SIZE;
  } else {
    defaultSize = WAN_PACKET_SIZE;
  }
  const explicit = Number(packetSize || 0);
  if (defaultSize !== LAN_PACKET_SIZE) {
    return Number.isFinite(explicit) && explicit > 0 && explicit <= defaultSize
      ? Math.round(explicit)
      : defaultSize;
  }
  return Number.isFinite(explicit) && explicit > 0
    ? Math.round(explicit)
    : LAN_PACKET_SIZE;
}

async function resolveLaunchNetworkPlan({
  route = '',
  targetIp = '',
  initialConnectionMode = '',
  configuredBitrateKbps = 20000,
  waitForDirect,
  directWaitTimeoutMs = DIRECT_WAIT_TIMEOUT_MS
} = {}) {
  const normalizedRoute = typeof route === 'string' ? route.trim().toLowerCase() : '';
  const isOverlay = isOverlayRoute(normalizedRoute);
  let connectionMode = typeof initialConnectionMode === 'string' ? initialConnectionMode.trim().toLowerCase() : '';

  if (isOverlay && connectionMode !== 'direct' && typeof waitForDirect === 'function' && targetIp) {
    try {
      const result = await waitForDirect(targetIp, directWaitTimeoutMs);
      if (typeof result === 'string' && result.trim()) {
        connectionMode = result.trim().toLowerCase();
      } else if (result && typeof result.connectionMode === 'string' && result.connectionMode.trim()) {
        connectionMode = result.connectionMode.trim().toLowerCase();
      }
    } catch {
      // Never block stream launch if direct wait fails.
    }
  }

  const relayMode = isOverlay && connectionMode === 'relay';
  const effectiveBitrateKbps = relayMode
    ? Math.min(configuredBitrateKbps, RELAY_SAFE_BITRATE_KBPS)
    : configuredBitrateKbps;
  const relayBitrateCapped = relayMode && effectiveBitrateKbps < configuredBitrateKbps;
  const resolvedRoute = normalizedRoute || 'auto';

  return {
    route: resolvedRoute,
    connectionMode,
    effectiveBitrateKbps,
    relayMode,
    relayBitrateCapped,
    packetSize: resolvePacketSize({ route: resolvedRoute, hostAddress: targetIp })
  };
}

function createPlayerController({
  binaryPath = '',
  existsSync = defaultExistsSync,
  spawn = defaultSpawn,
  getLanguage = () => 'zh-CN',
  onChange = () => {},
  onDropFiles = () => {},
  onLog = () => {}
} = {}) {
  const isAvailable = () => typeof binaryPath === 'string' && binaryPath.length > 0 && existsSync(binaryPath);

  function emitLog(data, isChunk = false) {
    try {
      onLog(data, isChunk);
    } catch {
      // Never let log callbacks interrupt player control flow.
    }
  }

  let state = {
    available: isAvailable(),
    phase: 'idle',
    hostId: null,
    hostName: '',
    appTitle: '',
    message: '',
    error: null,
    stats: null,
    hdr: false,
    captureSystemKeys: false,
    showStatsOverlay: false,
    relayMode: false,
    relayBitrateCapped: false
  };

  let activeSessionMeta = { hostName: '', hostAddress: '', isOverlay: false };
  let child = null;
  let activeProcId = 0;
  let stopping = false;
  let queue = Promise.resolve();

  function formatPlayerError(error, sessionMeta = activeSessionMeta) {
    return formatRemoteError(error, {
      hostName: sessionMeta.hostName || state.hostName,
      hostAddress: sessionMeta.hostAddress,
      isOverlay: sessionMeta.isOverlay,
      language: typeof getLanguage === 'function' ? getLanguage() : 'zh-CN'
    });
  }

  function update(patch) {
    const next = { ...state, available: isAvailable(), ...patch };
    if (JSON.stringify(next) === JSON.stringify(state)) return;
    state = next;
    onChange({ ...state });
  }

  function sendCommand(payload) {
    if (!child || !child.stdin || child.stdin.destroyed) return false;
    try {
      child.stdin.write(`${JSON.stringify(payload)}\n`);
      return true;
    } catch {
      return false;
    }
  }

  function handleEvent(event, sessionMeta = activeSessionMeta, hooks = {}) {
    if (!event || typeof event !== 'object') return;
    if (event.type === 'state') {
      const phase = ['connecting', 'streaming', 'stopped'].includes(event.phase)
        ? event.phase
        : state.phase;
      const msg = typeof event.message === 'string' ? event.message : '';
      emitLog(`[lifecycle] state phase=${phase}${msg ? ` message=${msg}` : ''}`);
      if (phase === 'streaming') {
        hooks.onStreaming?.();
      }
      if (phase === 'stopped') {
        activeSessionMeta = { hostName: '', hostAddress: '', isOverlay: false };
      }
      update({
        phase: phase === 'stopped' ? 'idle' : phase,
        message: msg,
        ...(phase === 'streaming' ? { error: null } : {}),
        ...(phase === 'stopped' ? { hostId: null, hostName: '', appTitle: '', stats: null, relayMode: false, relayBitrateCapped: false } : {})
      });
      return;
    }
    if (event.type === 'error') {
      const errMsg = typeof event.message === 'string' && event.message
        ? event.message
        : (typeof event.code === 'string' ? event.code : '播放器发生未知错误。');
      emitLog(`[lifecycle] error code=${event.code || 'UNKNOWN'} message=${errMsg}`);
      hooks.onErrorEvent?.();
      const userError = formatPlayerError({
        message: errMsg,
        code: typeof event.code === 'string' ? event.code : ''
      }, sessionMeta) || errMsg;
      update({
        phase: 'error',
        error: userError
      });
      return;
    }
    if (event.type === 'drop_files') {
      const paths = Array.isArray(event.paths)
        ? event.paths.filter(p => typeof p === 'string' && p.trim().length > 0)
        : [];
      if (paths.length > 0) {
        const dropCoords = (Number.isFinite(Number(event.dropX)) && Number.isFinite(Number(event.dropY)))
          ? { dropX: Number(event.dropX), dropY: Number(event.dropY) }
          : null;
        emitLog(`[drop] received ${paths.length} dropped path(s)`);
        try {
          onDropFiles(paths, dropCoords);
        } catch (err) {
          emitLog(`[drop] handler error: ${err?.message || err}`);
        }
      }
      return;
    }
    if (event.type === 'stats') {
      update({
        stats: {
          fps: Number(event.fps || 0),
          decodedFps: Number(event.decodedFps || 0),
          rttMs: Number(event.rttMs || 0),
          width: Number(event.width || 0),
          height: Number(event.height || 0),
          zeroCopy: Boolean(event.zeroCopy)
        }
      });
    }
  }

  async function stopChild() {
    const proc = child;
    if (!proc) {
      update({ phase: 'idle', hostId: null, hostName: '', appTitle: '', message: '', stats: null, relayMode: false, relayBitrateCapped: false });
      return;
    }

    stopping = true;
    emitLog('[lifecycle] stopping player process');
    sendCommand({ type: 'stop' });

    const exitPromise = once(proc, 'exit').catch(() => {});
    const wait = (ms) => Promise.race([
      exitPromise.then(() => true),
      new Promise(resolve => setTimeout(() => resolve(false), ms))
    ]);

    if (!(await wait(STOP_GRACE_MS))) {
      try { proc.kill('SIGTERM'); } catch {}
      if (!(await wait(KILL_GRACE_MS))) {
        try { proc.kill('SIGKILL'); } catch {}
        await exitPromise;
      }
    }

    if (child === proc) child = null;
    activeProcId += 1;
    stopping = false;
    activeSessionMeta = { hostName: '', hostAddress: '', isOverlay: false };
    update({ phase: 'idle', hostId: null, hostName: '', appTitle: '', message: '', stats: null, relayMode: false, relayBitrateCapped: false });
  }

  function schedule(fn) {
    const job = queue.then(fn);
    queue = job.catch(() => {});
    return job;
  }

  return {
    getState: () => ({ ...state, available: isAvailable() }),

    start: (options) => schedule(async () => {
      if (!isAvailable()) {
        const error = new Error('原生播放器尚未安装或构建。');
        error.code = 'PLAYER_BINARY_MISSING';
        update({ phase: 'error', error: error.message });
        throw error;
      }
      if (!options || !options.hostAddress || !options.rtspSessionUrl || !options.riKeyHex) {
        throw new Error('缺少播放器启动参数（hostAddress / rtspSessionUrl / riKeyHex）。');
      }

      if (child) {
        await stopChild();
      }

      stopping = false;

      const route = typeof options.route === 'string' && options.route.trim()
        ? options.route.trim().toLowerCase()
        : 'auto';
      const packetSize = resolvePacketSize({
        route,
        hostAddress: options.hostAddress,
        packetSize: options.packetSize
      });
      activeSessionMeta = {
        hostName: options.hostName || options.title || '',
        hostAddress: options.targetHostAddress || (isLoopbackAddress(options.hostAddress) ? '' : String(options.hostAddress || '')),
        isOverlay: isOverlayRoute(route) || isLoopbackAddress(options.hostAddress)
      };

      // Security contract: NEVER pass riKeyHex or session secrets via argv!
      emitLog(
        `[lifecycle] start host=${options.hostAddress}:${Number(options.httpPort || 47989)} ` +
        `route=${route} packetSize=${packetSize} ` +
        `${Number(options.width || 1920)}x${Number(options.height || 1080)}@${Number(options.fps || 60)}fps ` +
        `bitrate=${Number(options.bitrateKbps || 20000)}kbps codec=${options.codec || 'auto'} ` +
        `hdr=${Boolean(options.hdr)} ` +
        `mouse=${options.mouseMode === 'absolute' ? 'absolute' : 'relative'} ` +
        `fullscreen=${Boolean(options.fullscreen)} captureKeys=${Boolean(options.captureSystemKeys)} ` +
        `statsOverlay=${Boolean(options.showStatsOverlay)}`
      );
      const proc = spawn(binaryPath, ['--ipc-stdio'], {
        stdio: ['pipe', 'pipe', 'pipe'],
        windowsHide: true
      });
      child = proc;
      const procId = ++activeProcId;
      const procSessionMeta = { ...activeSessionMeta };
      let procStdoutBuffer = '';
      let procReceivedErrorEvent = false;

      proc.stdout?.on('data', (chunk) => {
        if (procId !== activeProcId || stopping) return;
        procStdoutBuffer += chunk.toString('utf8');
        while (true) {
          const idx = procStdoutBuffer.indexOf('\n');
          if (idx === -1) break;
          const line = procStdoutBuffer.slice(0, idx).trim();
          procStdoutBuffer = procStdoutBuffer.slice(idx + 1);
          if (!line) continue;
          try {
            handleEvent(JSON.parse(line), procSessionMeta, {
              onErrorEvent: () => { procReceivedErrorEvent = true; },
              onStreaming: () => { procReceivedErrorEvent = false; }
            });
          } catch {
            // Ignore non-JSON diagnostic fragments on stdout.
          }
        }
      });
      proc.stderr?.on('data', (chunk) => emitLog(chunk, true));
      proc.once('error', (error) => {
        emitLog(`[lifecycle] process error: ${error.message}`);
        if (child === proc) {
          child = null;
          const formatted = formatPlayerError(error, procSessionMeta) || error.message;
          activeSessionMeta = { hostName: '', hostAddress: '', isOverlay: false };
          update({
            phase: 'error',
            hostId: null,
            hostName: '',
            appTitle: '',
            message: '',
            stats: null,
            relayMode: false,
            relayBitrateCapped: false,
            error: formatted
          });
        }
      });
      proc.once('exit', (code, signal) => {
        emitLog(`[lifecycle] exit code=${code ?? 'null'} signal=${signal ?? 'null'} stopping=${stopping}`);
        if (child === proc) {
          child = null;
          activeSessionMeta = { hostName: '', hostAddress: '', isOverlay: false };
          if (stopping || code === 0) {
            update({
              phase: 'idle',
              hostId: null,
              hostName: '',
              appTitle: '',
              message: '',
              stats: null,
              relayMode: false,
              relayBitrateCapped: false
            });
          } else {
            const preserveError = !signal && procReceivedErrorEvent && state.phase === 'error' && Boolean(state.error);
            update({
              phase: 'error',
              hostId: null,
              hostName: '',
              appTitle: '',
              message: '',
              stats: null,
              relayMode: false,
              relayBitrateCapped: false,
              error: preserveError
                ? state.error
                : `播放器异常退出（${signal ?? code ?? 'unknown'}）。`
            });
          }
        }
      });

      const hdr = Boolean(options.hdr);
      const captureSystemKeys = Boolean(options.captureSystemKeys);
      const showStatsOverlay = Boolean(options.showStatsOverlay);
      const relayMode = Boolean(options.relayMode);
      const relayBitrateCapped = Boolean(options.relayBitrateCapped);
      update({
        phase: 'connecting',
        hostId: options.hostId ?? null,
        hostName: options.hostName || options.title || '',
        appTitle: options.appTitle || '',
        message: '',
        error: null,
        stats: null,
        hdr,
        captureSystemKeys,
        showStatsOverlay,
        relayMode,
        relayBitrateCapped
      });

      const startCommand = {
        type: 'start',
        hostAddress: options.hostAddress,
        httpPort: Number(options.httpPort || 47989),
        httpsPort: Number(options.httpsPort || 47984),
        rtspSessionUrl: options.rtspSessionUrl,
        appVersion: options.appVersion || '7.1.431.-1',
        gfeVersion: options.gfeVersion || '3.23.0.74',
        serverCodecModeSupport: Number(options.serverCodecModeSupport || 0),
        width: Number(options.width || 1920),
        height: Number(options.height || 1080),
        fps: Number(options.fps || 60),
        bitrateKbps: Number(options.bitrateKbps || 20000),
        codec: options.codec || 'auto',
        hdr,
        riKeyHex: options.riKeyHex,
        riKeyId: Number(options.riKeyId || 0),
        route,
        packetSize,
        captureSystemKeys,
        showStatsOverlay,
        mouseMode: options.mouseMode === 'absolute' ? 'absolute' : 'relative',
        fullscreen: Boolean(options.fullscreen),
        title: options.title || options.hostName || 'QLink',
        ...(options.hostHeader ? { hostHeader: options.hostHeader } : {}),
        ...(options.clientCertPem ? { clientCertPem: options.clientCertPem } : {}),
        ...(options.clientKeyPem ? { clientKeyPem: options.clientKeyPem } : {}),
        ...(options.serverCertPem ? { serverCertPem: options.serverCertPem } : {}),
        micMode: ['auto', 'manual', 'off'].includes(options.micMode) ? options.micMode : 'auto'
      };
      sendCommand(startCommand);
      return { ...state };
    }),

    setCaptureKeys: (enabled) => schedule(async () => {
      const next = Boolean(enabled);
      update({ captureSystemKeys: next });
      if (child) {
        sendCommand({ type: 'set_capture_keys', enabled: next });
      }
      return { ...state };
    }),

    setStatsOverlay: (enabled) => schedule(async () => {
      const next = Boolean(enabled);
      update({ showStatsOverlay: next });
      if (child) {
        sendCommand({ type: 'set_stats_overlay', enabled: next });
      }
      return { ...state };
    }),

    setMicMode: (mode) => schedule(async () => {
      const next = ['auto', 'manual', 'off'].includes(mode) ? mode : 'auto';
      if (child) {
        sendCommand({ type: 'set_mic_mode', mode: next });
      }
      return { ...state };
    }),

    setTransferToast: ({ visible = false, text = '', percent = -1 } = {}) => {
      if (!child) return false;
      return sendCommand({
        type: 'set_transfer_toast',
        visible: Boolean(visible),
        text: String(text || ''),
        percent: Number.isFinite(Number(percent)) ? Math.round(Number(percent)) : -1
      });
    },

    stop: () => schedule(() => stopChild()),
    teardown: () => schedule(() => stopChild())
  };
}

module.exports = {
  DIRECT_WAIT_TIMEOUT_MS,
  LAN_PACKET_SIZE,
  OVERLAY_PACKET_SIZE,
  RELAY_SAFE_BITRATE_KBPS,
  REMOTE_PACKET_SIZE,
  WAN_PACKET_SIZE,
  createPlayerController,
  isOverlayRoute,
  resolveLaunchNetworkPlan,
  resolvePacketSize
};
