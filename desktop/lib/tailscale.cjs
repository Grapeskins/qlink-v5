const { spawn: defaultSpawn } = require('node:child_process');
const crypto = require('node:crypto');
const { once } = require('node:events');
const fs = require('node:fs/promises');
const path = require('node:path');

const AUTH_TIMEOUT_MS = 10000;
const RPC_TIMEOUT_MS = 10000;
const WAIT_DIRECT_DEFAULT_MS = 1500;
const WAIT_DIRECT_FALLBACK_GRACE_MS = 300;
const STOP_GRACE_MS = 3000;
const KILL_GRACE_MS = 2000;

const TAILSCALE_HOSTNAME_SUFFIX = '-sl-server';
const MAX_DNS_LABEL_LENGTH = 63;

function formatTailscaleHostname(rawHostname) {
  const trimmed = typeof rawHostname === 'string'
    ? rawHostname.trim().replace(/\.local\.?$/i, '').replace(/\.+$/, '')
    : '';
  const base = trimmed || 'SideLantern';
  if (base.toLowerCase().endsWith(TAILSCALE_HOSTNAME_SUFFIX)) {
    return base.slice(0, MAX_DNS_LABEL_LENGTH);
  }
  const maxPrefixLength = MAX_DNS_LABEL_LENGTH - TAILSCALE_HOSTNAME_SUFFIX.length;
  const prefix = base.slice(0, maxPrefixLength).replace(/-+$/, '') || 'SideLantern';
  return `${prefix}${TAILSCALE_HOSTNAME_SUFFIX}`;
}

function isAllowedAuthUrl(rawUrl) {
  if (typeof rawUrl !== 'string' || !rawUrl) return false;
  try {
    const parsed = new URL(rawUrl);
    if (parsed.protocol !== 'https:') return false;
    const host = parsed.hostname.toLowerCase();
    return host === 'tailscale.com' || host.endsWith('.tailscale.com');
  } catch {
    return false;
  }
}

function normalizeDirectIpFamily(rawFamily) {
  if (typeof rawFamily !== 'string') return '';
  const lower = rawFamily.trim().toLowerCase();
  return lower === 'ipv4' || lower === 'ipv6' ? lower : '';
}

function normalizeWgPort(rawPort) {
  if (typeof rawPort !== 'number' && typeof rawPort !== 'string') return 0;
  if (typeof rawPort === 'string' && !rawPort.trim()) return 0;
  const port = Number(rawPort);
  return Number.isInteger(port) && port >= 1 && port <= 65535 ? port : 0;
}

function createTailscaleController({
  binaryPath,
  stateDirectory,
  port,
  hostname = 'SideLantern',
  initialHostingEnabled,
  spawn = defaultSpawn,
  openExternal = () => {},
  onChange = () => {},
  onLog = () => {}
}) {
  const configFile = path.join(stateDirectory, 'config.json');
  const available = typeof binaryPath === 'string' && binaryPath.length > 0;
  let currentPort = Number.isInteger(port) && port >= 1029 && port <= 65514 ? port : 47989;
  let explicitHostingConfigured = typeof initialHostingEnabled === 'boolean';
  let desiredHostingEnabled = explicitHostingConfigured ? initialHostingEnabled : true;

  function emitLog(data, isChunk = false) {
    try {
      onLog(data, isChunk);
    } catch {
      // Never let log callbacks interrupt Tailscale control flow.
    }
  }

  let state = {
    available,
    enabled: false,
    hostingEnabled: desiredHostingEnabled,
    phase: 'stopped',
    ip: '',
    dnsName: '',
    hostname,
    connectionMode: '',
    directIpFamily: '',
    wgPort: 0,
    authUrl: '',
    peers: [],
    activeTarget: null,
    error: null
  };

  let child = null;
  let stoppingChild = false;
  let supportsWarmup = true;
  let supportsWaitDirect = true;
  let stdoutBuffer = '';
  let lastOpenedAuthUrl = '';
  let authWaiters = [];
  let peerWaiters = [];
  let targetReadyWaiters = [];
  let targetKeyWaiters = [];
  let targetClearedWaiters = [];
  const probeWaiters = new Map();
  const waitDirectWaiters = new Map();
  let queue = Promise.resolve();

  function currentPeerResult(targetIp) {
    const peer = state.peers.find((item) => item.ip === targetIp);
    const connectionMode = typeof peer?.connectionMode === 'string' ? peer.connectionMode : '';
    return {
      targetIp,
      connectionMode,
      relay: typeof peer?.relay === 'string' ? peer.relay : '',
      directIpFamily: connectionMode === 'direct' ? normalizeDirectIpFamily(peer?.directIpFamily) : ''
    };
  }

  function update(changes) {
    const next = { ...state, ...changes };
    if (JSON.stringify(next) === JSON.stringify(state)) return;
    state = next;
    onChange(state);
  }

  function resolveWaiters(list, value) {
    const waiters = list.splice(0, list.length);
    for (const waiter of waiters) waiter(value);
  }

  function rejectAllPendingRpc(reason) {
    resolveWaiters(authWaiters, '');
    resolveWaiters(peerWaiters, state.peers);
    for (const waiter of targetReadyWaiters.splice(0, targetReadyWaiters.length)) {
      waiter.reject(new Error(reason));
    }
    for (const waiter of targetKeyWaiters.splice(0, targetKeyWaiters.length)) {
      waiter.reject(new Error(reason));
    }
    resolveWaiters(targetClearedWaiters, true);
    for (const [id, waiter] of probeWaiters.entries()) {
      probeWaiters.delete(id);
      waiter({ ok: false, error: reason });
    }
    for (const [id, waiter] of waitDirectWaiters.entries()) {
      waitDirectWaiters.delete(id);
      waiter.resolve(currentPeerResult(waiter.targetIp));
    }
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

  function normalizePeer(peer) {
    const connectionMode = typeof peer?.connectionMode === 'string' ? peer.connectionMode : '';
    const rawBasePort = Number(peer?.basePort);
    const basePort = Number.isInteger(rawBasePort) && rawBasePort >= 1029 && rawBasePort <= 65514 ? rawBasePort : 0;
    return {
      id: typeof peer?.id === 'string' ? peer.id : '',
      hostname: typeof peer?.hostname === 'string' ? peer.hostname : '',
      dnsName: typeof peer?.dnsName === 'string' ? peer.dnsName : '',
      ip: typeof peer?.ip === 'string' ? peer.ip : '',
      os: typeof peer?.os === 'string' ? peer.os : '',
      online: Boolean(peer?.online),
      sideLanternHost: Boolean(peer?.sideLanternHost),
      basePort,
      uniqueId: typeof peer?.uniqueId === 'string' ? peer.uniqueId.trim() : '',
      connectionMode,
      directIpFamily: connectionMode === 'direct' ? normalizeDirectIpFamily(peer?.directIpFamily) : '',
      relay: typeof peer?.relay === 'string' ? peer.relay : ''
    };
  }

  function handleEvent(event) {
    if (!event || typeof event !== 'object') return;
    const eventType = typeof event.type === 'string' && event.type
      ? event.type
      : (typeof event.event === 'string' ? event.event : '');
    if (eventType === 'auth_url') {
      const url = typeof event.url === 'string' ? event.url : '';
      if (!isAllowedAuthUrl(url)) {
        update({ error: '收到了不受信任的 Tailscale 登录链接。' });
        resolveWaiters(authWaiters, '');
        return;
      }
      update({ authUrl: url, error: null });
      resolveWaiters(authWaiters, url);
      if (url !== lastOpenedAuthUrl) {
        lastOpenedAuthUrl = url;
        void Promise.resolve(openExternal(url)).catch((error) => {
          update({ error: error?.message || '无法打开 Tailscale 登录页面。' });
        });
      }
      return;
    }
    if (eventType === 'error') {
      const message = typeof event.message === 'string' ? event.message : 'Tailscale 发生未知错误。';
      if (/^unknown command\s+"?(?:warmup|wait_direct)"?/i.test(message)) {
        emitLog(`[lifecycle] helper does not support optional command: ${message}`);
        if (/warmup/i.test(message)) {
          supportsWarmup = false;
        }
        if (/wait_direct/i.test(message)) {
          supportsWaitDirect = false;
          for (const [id, waiter] of waitDirectWaiters.entries()) {
            waitDirectWaiters.delete(id);
            waiter.resolve(currentPeerResult(waiter.targetIp));
          }
        }
        return;
      }
      emitLog(`[lifecycle] error: ${message}`);
      update({ error: message });
      resolveWaiters(authWaiters, '');
      for (const waiter of targetReadyWaiters.splice(0, targetReadyWaiters.length)) {
        waiter.reject(new Error(message));
      }
      for (const waiter of targetKeyWaiters.splice(0, targetKeyWaiters.length)) {
        waiter.reject(new Error(message));
      }
      return;
    }
    if (eventType === 'peers') {
      const peers = Array.isArray(event.peers) ? event.peers.map(normalizePeer) : [];
      update({ peers });
      resolveWaiters(peerWaiters, peers);
      return;
    }
    if (eventType === 'probe_result') {
      const reqId = typeof event.requestId === 'string' ? event.requestId : '';
      const waiter = probeWaiters.get(reqId);
      if (waiter) {
        probeWaiters.delete(reqId);
        waiter({
          ok: event.ok === true,
          error: typeof event.error === 'string' ? event.error : ''
        });
      }
      return;
    }
    if (eventType === 'wait_direct_result') {
      const reqId = typeof event.requestId === 'string' ? event.requestId : '';
      const waiter = waitDirectWaiters.get(reqId);
      const targetIp = typeof event.targetIp === 'string' ? event.targetIp : (waiter?.targetIp || '');
      const connectionMode = typeof event.connectionMode === 'string' ? event.connectionMode : '';
      const relay = typeof event.relay === 'string' ? event.relay : '';
      const directIpFamily = connectionMode === 'direct' ? normalizeDirectIpFamily(event.directIpFamily) : '';
      if (targetIp && connectionMode && state.peers.some((peer) => peer.ip === targetIp)) {
        const nextPeers = state.peers.map((peer) => (
          peer.ip === targetIp
            ? { ...peer, connectionMode, relay, directIpFamily }
            : peer
        ));
        update({ peers: nextPeers });
      }
      if (waiter) {
        waitDirectWaiters.delete(reqId);
        waiter.resolve({ targetIp, connectionMode, relay, directIpFamily });
      }
      return;
    }
    if (eventType === 'target_ready') {
      const activeTarget = {
        targetIp: typeof event.targetIp === 'string' ? event.targetIp : '',
        basePort: Number(event.basePort || 47989),
        localPorts: event.localPorts && typeof event.localPorts === 'object' ? { ...event.localPorts } : null
      };
      emitLog(`[lifecycle] target_ready targetIp=${activeTarget.targetIp} basePort=${activeTarget.basePort}`);
      update({ activeTarget, error: null });
      for (const waiter of targetReadyWaiters.splice(0, targetReadyWaiters.length)) {
        waiter.resolve(activeTarget);
      }
      return;
    }
    if (eventType === 'target_key_ready') {
      emitLog('[lifecycle] target_key_ready');
      for (const waiter of targetKeyWaiters.splice(0, targetKeyWaiters.length)) {
        waiter.resolve(true);
      }
      return;
    }
    if (eventType === 'target_cleared') {
      emitLog('[lifecycle] target_cleared');
      update({ activeTarget: null });
      resolveWaiters(targetClearedWaiters, true);
      return;
    }
    if (eventType === 'status') {
      const phase = typeof event.phase === 'string' && event.phase ? event.phase : 'stopped';
      const clearAuth = phase === 'running' || phase === 'stopped';
      if (clearAuth) lastOpenedAuthUrl = '';
      const nextIp = typeof event.ip === 'string' ? event.ip : '';
      const nextMode = phase === 'running' && typeof event.connectionMode === 'string' ? event.connectionMode : '';
      const nextDirectIpFamily = phase === 'running' && nextMode === 'direct' ? normalizeDirectIpFamily(event.directIpFamily) : '';
      const nextWgPort = phase === 'running' || phase === 'starting' ? normalizeWgPort(event.wgPort) : 0;
      const nextHosting = typeof event.hostingEnabled === 'boolean' ? event.hostingEnabled : state.hostingEnabled;
      if (
        phase !== state.phase ||
        nextIp !== state.ip ||
        nextMode !== state.connectionMode ||
        nextDirectIpFamily !== state.directIpFamily ||
        nextWgPort !== state.wgPort ||
        nextHosting !== state.hostingEnabled
      ) {
        const familySuffix = nextMode === 'direct' && nextDirectIpFamily ? ` family=${nextDirectIpFamily}` : '';
        const wgPortSuffix = nextWgPort > 0 ? ` wgPort=${nextWgPort}` : '';
        emitLog(`[lifecycle] status phase=${phase} ip=${nextIp || '-'} mode=${nextMode || '-'}${familySuffix} hosting=${nextHosting}${wgPortSuffix}`);
      }
      update({
        phase,
        ip: nextIp,
        dnsName: typeof event.dnsName === 'string' ? event.dnsName : '',
        hostname: typeof event.hostname === 'string' && event.hostname ? event.hostname : state.hostname,
        connectionMode: nextMode,
        directIpFamily: nextDirectIpFamily,
        wgPort: nextWgPort,
        hostingEnabled: nextHosting,
        authUrl: clearAuth ? '' : state.authUrl,
        ...(phase !== 'running' ? { peers: phase === 'stopped' ? [] : state.peers, activeTarget: phase === 'stopped' ? null : state.activeTarget } : {}),
        error: typeof event.message === 'string' && event.message ? event.message : (phase === 'running' ? null : state.error)
      });
    }
  }

  function onStdoutChunk(chunk) {
    stdoutBuffer += chunk.toString('utf8');
    while (true) {
      const newline = stdoutBuffer.indexOf('\n');
      if (newline === -1) break;
      const line = stdoutBuffer.slice(0, newline).trim();
      stdoutBuffer = stdoutBuffer.slice(newline + 1);
      if (!line) continue;
      try {
        handleEvent(JSON.parse(line));
      } catch {
        // Ignore malformed log fragments on stdout.
      }
    }
  }

  async function saveConfig(enabled) {
    await fs.mkdir(stateDirectory, { recursive: true });
    const temporaryFile = `${configFile}.tmp`;
    await fs.writeFile(temporaryFile, JSON.stringify({ enabled }, null, 2));
    await fs.rename(temporaryFile, configFile);
  }

  async function loadConfig() {
    try {
      const parsed = JSON.parse(await fs.readFile(configFile, 'utf8'));
      return parsed?.enabled === true;
    } catch (error) {
      if (error.code !== 'ENOENT') console.error('Could not read Tailscale config:', error.message);
      return false;
    }
  }

  async function startHelper() {
    if (!available) throw new Error('当前环境缺少内置 Tailscale 组件。');
    if (child) return;

    await fs.mkdir(stateDirectory, { recursive: true });
    stoppingChild = false;
    supportsWarmup = true;
    supportsWaitDirect = true;
    stdoutBuffer = '';
    lastOpenedAuthUrl = '';

    emitLog(`[lifecycle] starting tsnet helper hostname=${hostname} basePort=${currentPort} hosting=${desiredHostingEnabled}`);
    const proc = spawn(binaryPath, [], {
      stdio: ['pipe', 'pipe', 'pipe'],
      windowsHide: true
    });
    child = proc;

    proc.stdout?.on('data', onStdoutChunk);
    proc.stderr?.on('data', (chunk) => emitLog(chunk, true));
    proc.once('error', (error) => {
      emitLog(`[lifecycle] process error: ${error.message}`);
      if (child === proc) {
        child = null;
        update({
          phase: 'error',
          ip: '',
          dnsName: '',
          connectionMode: '',
          directIpFamily: '',
          wgPort: 0,
          authUrl: '',
          peers: [],
          activeTarget: null,
          error: error.message
        });
      }
      rejectAllPendingRpc(error.message);
    });
    proc.once('exit', (code, signal) => {
      emitLog(`[lifecycle] exit code=${code ?? 'null'} signal=${signal ?? 'null'} stopping=${stoppingChild}`);
      if (child === proc) {
        child = null;
        if (stoppingChild) {
          update({
            phase: 'stopped',
            ip: '',
            dnsName: '',
            connectionMode: '',
            directIpFamily: '',
            wgPort: 0,
            authUrl: '',
            peers: [],
            activeTarget: null
          });
        } else {
          update({
            phase: 'error',
            ip: '',
            dnsName: '',
            connectionMode: '',
            directIpFamily: '',
            wgPort: 0,
            authUrl: '',
            peers: [],
            activeTarget: null,
            error: `Tailscale 服务意外退出（${signal ?? code ?? 'unknown'}）。`
          });
        }
      }
      rejectAllPendingRpc('Tailscale 服务已停止。');
    });

    update({ phase: 'starting', wgPort: 0, error: null });
    const startCmd = { type: 'start', stateDir: stateDirectory, hostname, basePort: currentPort };
    if (explicitHostingConfigured) {
      startCmd.hostingEnabled = desiredHostingEnabled;
    }
    sendCommand(startCmd);
  }

  async function stopHelper() {
    const proc = child;
    if (!proc) {
      update({
        phase: 'stopped',
        ip: '',
        dnsName: '',
        connectionMode: '',
        directIpFamily: '',
        wgPort: 0,
        authUrl: '',
        peers: [],
        activeTarget: null,
        error: null
      });
      return;
    }

    stoppingChild = true;
    sendCommand({ type: 'stop' });

    const exitPromise = once(proc, 'exit').catch(() => {});
    const waitWithTimeout = (ms) => Promise.race([
      exitPromise.then(() => true),
      new Promise((resolve) => setTimeout(() => resolve(false), ms))
    ]);

    if (!(await waitWithTimeout(STOP_GRACE_MS))) {
      try { proc.kill('SIGTERM'); } catch {}
      if (!(await waitWithTimeout(KILL_GRACE_MS))) {
        try { proc.kill('SIGKILL'); } catch {}
        await exitPromise;
      }
    }

    if (child === proc) child = null;
    stoppingChild = false;
    rejectAllPendingRpc('Tailscale 服务已停止。');
    update({
      phase: 'stopped',
      ip: '',
      dnsName: '',
      connectionMode: '',
      directIpFamily: '',
      wgPort: 0,
      authUrl: '',
      peers: [],
      activeTarget: null,
      error: null
    });
  }

  function schedule(operation) {
    const result = queue.then(operation);
    queue = result.catch(() => {});
    return result;
  }

  return {
    getState: () => state,

    load: () => schedule(async () => {
      const enabled = await loadConfig();
      update({ enabled });
      if (enabled && available) {
        await startHelper();
      }
      return state;
    }),

    setEnabled: (enabled) => schedule(async () => {
      const next = Boolean(enabled);
      await saveConfig(next);
      update({ enabled: next, error: null });
      if (next) {
        await startHelper();
      } else {
        await stopHelper();
      }
      return state;
    }),

    setHosting: (enabled, overrideBasePort) => schedule(async () => {
      explicitHostingConfigured = true;
      desiredHostingEnabled = Boolean(enabled);
      if (Number.isInteger(overrideBasePort) && overrideBasePort >= 1029 && overrideBasePort <= 65514) {
        currentPort = overrideBasePort;
      }
      update({ hostingEnabled: desiredHostingEnabled });
      if (child) {
        const payload = { type: 'set_hosting', enabled: desiredHostingEnabled };
        if (Number.isInteger(overrideBasePort) && overrideBasePort >= 1029 && overrideBasePort <= 65514) {
          payload.basePort = overrideBasePort;
        }
        sendCommand(payload);
      }
      return state;
    }),

    refreshPeers: () => schedule(async () => {
      if (!child || state.phase !== 'running') {
        return state.peers;
      }
      const peersPromise = new Promise((resolve) => {
        const timer = setTimeout(() => resolve(state.peers), RPC_TIMEOUT_MS);
        peerWaiters.push((peers) => {
          clearTimeout(timer);
          resolve(peers);
        });
      });
      sendCommand({ type: 'refresh_peers' });
      return peersPromise;
    }),

    probeHost: async ({ targetIp, basePort = 47989, timeoutMs = 3000 }) => {
      if (!child || state.phase !== 'running') {
        return { ok: false, error: 'Tailscale 未连接。' };
      }
      const requestId = crypto.randomBytes(6).toString('hex');
      const resultPromise = new Promise((resolve) => {
        const timer = setTimeout(() => {
          probeWaiters.delete(requestId);
          resolve({ ok: false, error: 'Tailscale 探测超时。' });
        }, Math.max(timeoutMs + 1500, 3000));
        probeWaiters.set(requestId, (result) => {
          clearTimeout(timer);
          resolve(result);
        });
      });
      if (!sendCommand({ type: 'probe_host', requestId, targetIp, basePort, timeoutMs })) {
        probeWaiters.delete(requestId);
        return { ok: false, error: 'Tailscale 服务不可用。' };
      }
      return resultPromise;
    },

    warmupPeers: (targetIps) => {
      if (!child || stoppingChild || !supportsWarmup || state.phase !== 'running' || !Array.isArray(targetIps)) {
        return false;
      }
      const normalized = [...new Set(
        targetIps
          .map((ip) => (typeof ip === 'string' ? ip.trim() : ''))
          .filter(Boolean)
      )];
      if (!normalized.length) return false;
      emitLog(`[lifecycle] warmup peers=${normalized.length}`);
      return sendCommand({ type: 'warmup', cmd: 'warmup', targetIps: normalized });
    },

    waitForDirect: async (targetIp, timeoutMs = WAIT_DIRECT_DEFAULT_MS) => {
      const ip = typeof targetIp === 'string' ? targetIp.trim() : '';
      if (!ip || !child || stoppingChild || !supportsWaitDirect || state.phase !== 'running') {
        return currentPeerResult(ip);
      }
      const existing = currentPeerResult(ip);
      if (existing.connectionMode === 'direct') {
        return existing;
      }
      const rawTimeout = Number(timeoutMs);
      const boundedTimeout = Number.isFinite(rawTimeout)
        ? Math.max(0, Math.min(5000, Math.round(rawTimeout)))
        : WAIT_DIRECT_DEFAULT_MS;
      const requestId = crypto.randomBytes(6).toString('hex');
      const resultPromise = new Promise((resolve) => {
        const timer = setTimeout(() => {
          waitDirectWaiters.delete(requestId);
          resolve(currentPeerResult(ip));
        }, boundedTimeout + WAIT_DIRECT_FALLBACK_GRACE_MS);
        waitDirectWaiters.set(requestId, {
          targetIp: ip,
          resolve: (result) => {
            clearTimeout(timer);
            resolve(result);
          }
        });
      });
      if (!sendCommand({ type: 'wait_direct', cmd: 'wait_direct', requestId, targetIp: ip, timeoutMs: boundedTimeout })) {
        const waiter = waitDirectWaiters.get(requestId);
        if (waiter) {
          waitDirectWaiters.delete(requestId);
          waiter.resolve(currentPeerResult(ip));
        }
      }
      return resultPromise;
    },

    selectTarget: ({ targetIp, basePort = 47989, riKeyHex }) => schedule(async () => {
      if (!child || state.phase !== 'running') {
        throw new Error('Tailscale 未连接，无法建立跨网代理通道。');
      }
      const targetPromise = new Promise((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error('建立 Tailscale 代理通道超时。')), RPC_TIMEOUT_MS);
        targetReadyWaiters.push({
          resolve: (value) => { clearTimeout(timer); resolve(value); },
          reject: (err) => { clearTimeout(timer); reject(err); }
        });
      });
      const payload = { type: 'select_target', targetIp, basePort };
      if (typeof riKeyHex === 'string' && riKeyHex) {
        payload.riKeyHex = riKeyHex;
      }
      sendCommand(payload);
      return targetPromise;
    }),

    setTargetRtspKey: (riKeyHex) => schedule(async () => {
      if (!child || state.phase !== 'running') {
        throw new Error('Tailscale 未连接，无法设置 RTSP 加密密钥。');
      }
      const keyPromise = new Promise((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error('设置 Tailscale RTSP 加密密钥超时。')), RPC_TIMEOUT_MS);
        targetKeyWaiters.push({
          resolve: (value) => { clearTimeout(timer); resolve(value); },
          reject: (err) => { clearTimeout(timer); reject(err); }
        });
      });
      sendCommand({ type: 'set_target_rtsp_key', riKeyHex: typeof riKeyHex === 'string' ? riKeyHex : '' });
      return keyPromise;
    }),

    clearTarget: () => schedule(async () => {
      if (!child) {
        update({ activeTarget: null });
        return state;
      }
      const clearedPromise = new Promise((resolve) => {
        const timer = setTimeout(() => resolve(false), 3000);
        targetClearedWaiters.push((v) => { clearTimeout(timer); resolve(v); });
      });
      sendCommand({ type: 'clear_target' });
      await clearedPromise;
      update({ activeTarget: null });
      return state;
    }),

    login: () => schedule(async () => {
      if (!state.enabled) {
        await saveConfig(true);
        update({ enabled: true, error: null });
      }
      if (!child) {
        await startHelper();
      }
      lastOpenedAuthUrl = '';
      if (state.authUrl && isAllowedAuthUrl(state.authUrl)) {
        lastOpenedAuthUrl = state.authUrl;
        await openExternal(state.authUrl);
        return state;
      }
      const authPromise = new Promise((resolve) => {
        const timer = setTimeout(() => resolve(''), AUTH_TIMEOUT_MS);
        authWaiters.push((url) => {
          clearTimeout(timer);
          resolve(url);
        });
      });
      sendCommand({ type: 'login' });
      await authPromise;
      return state;
    }),

    logout: () => schedule(async () => {
      lastOpenedAuthUrl = '';
      update({ wgPort: 0 });
      if (child) {
        sendCommand({ type: 'logout' });
      }
      return state;
    }),

    teardown: () => schedule(() => stopHelper())
  };
}

module.exports = {
  createTailscaleController,
  formatTailscaleHostname,
  isAllowedAuthUrl
};
