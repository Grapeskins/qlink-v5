const { spawn: defaultSpawn } = require('node:child_process');
const crypto = require('node:crypto');
const { once } = require('node:events');
const fs = require('node:fs/promises');
const net = require('node:net');
const path = require('node:path');

const RPC_TIMEOUT_MS = 10000;
const WAIT_DIRECT_DEFAULT_MS = 1500;
const WAIT_DIRECT_FALLBACK_GRACE_MS = 300;
const STOP_GRACE_MS = 3000;
const KILL_GRACE_MS = 2000;
const RESTART_BACKOFF_INITIAL_MS = 1500;
const RESTART_BACKOFF_MAX_MS = 30000;
const MAX_CONSECUTIVE_RESTARTS = 5;

const EASYTIER_HOSTNAME_SUFFIX = '-sl-server';
const MAX_DNS_LABEL_LENGTH = 63;
const INVITE_TOKEN_PREFIX = 'sl-et://v1/';
const ALLOWED_PEER_PROTOCOLS = new Set(['tcp:', 'udp:']);
const MISSING_PEERS_ERROR = '请先填写至少一个 EasyTier 节点地址（如自有轻量云、公网 IP 或 IPv6 节点）';
const MISSING_PEERS_FOR_INVITE_ERROR = '请先配置至少一个 EasyTier 节点地址，再生成组网口令。';
const INVITE_MISSING_PEERS_ERROR = '该组网口令未包含节点地址，请先填写至少一个 EasyTier 节点地址，或让对方配置节点后重新复制口令。';

function formatEasyTierHostname(rawHostname) {
  const trimmed = typeof rawHostname === 'string'
    ? rawHostname.trim().replace(/\.local\.?$/i, '').replace(/\.+$/, '')
    : '';
  const base = trimmed || 'QLink';
  if (base.toLowerCase().endsWith(EASYTIER_HOSTNAME_SUFFIX) || base.toLowerCase().endsWith('-sl-desktop')) {
    return base.slice(0, MAX_DNS_LABEL_LENGTH);
  }
  const maxPrefixLength = MAX_DNS_LABEL_LENGTH - EASYTIER_HOSTNAME_SUFFIX.length;
  const prefix = base.slice(0, maxPrefixLength).replace(/-+$/, '') || 'QLink';
  return `${prefix}${EASYTIER_HOSTNAME_SUFFIX}`;
}

function normalizeDirectIpFamily(rawFamily) {
  if (typeof rawFamily !== 'string') return '';
  const lower = rawFamily.trim().toLowerCase();
  return lower === 'ipv4' || lower === 'ipv6' ? lower : '';
}

function generateCredentials() {
  return {
    networkName: `sl-${crypto.randomBytes(8).toString('hex')}`,
    networkSecret: crypto.randomBytes(16).toString('hex')
  };
}

function validatePeerUrl(rawUrl) {
  if (typeof rawUrl !== 'string') {
    throw new Error('节点地址格式无效：请填写 tcp:// 或 udp:// 开头的节点地址。');
  }
  const trimmed = rawUrl.trim();
  if (!trimmed) return '';
  let parsed;
  try {
    parsed = new URL(trimmed);
  } catch {
    throw new Error(`节点地址格式无效：「${trimmed}」，请使用例如 tcp://host:11010 或 tcp://[240e:...]:11010 的格式。`);
  }
  if (!ALLOWED_PEER_PROTOCOLS.has(parsed.protocol.toLowerCase())) {
    throw new Error(`不支持的节点协议「${parsed.protocol}」，仅支持 tcp:// 或 udp://。`);
  }
  if (!parsed.hostname) {
    throw new Error(`节点地址缺少主机名：「${trimmed}」。`);
  }
  if (parsed.hostname.startsWith('[') && parsed.hostname.endsWith(']')) {
    const innerIpv6 = parsed.hostname.slice(1, -1);
    if (!net.isIPv6(innerIpv6)) {
      throw new Error(`IPv6 节点地址无效：「${trimmed}」。`);
    }
  }
  const portNum = Number(parsed.port);
  if (!parsed.port || !Number.isInteger(portNum) || portNum < 1 || portNum > 65535) {
    throw new Error(`节点地址缺少有效端口：「${trimmed}」，请使用例如 tcp://host:11010 或 tcp://[240e:...]:11010 的格式。`);
  }
  return trimmed;
}

function normalizeCustomPeers(rawPeers) {
  if (rawPeers === undefined || rawPeers === null) return [];
  const items = Array.isArray(rawPeers)
    ? rawPeers
    : (typeof rawPeers === 'string' ? rawPeers.split(/[\r\n,]+/) : null);
  if (!items) {
    throw new Error('自定义节点列表格式无效。');
  }
  const seen = new Set();
  const normalized = [];
  for (const item of items) {
    const validated = validatePeerUrl(String(item ?? ''));
    if (!validated) continue;
    if (!seen.has(validated)) {
      seen.add(validated);
      normalized.push(validated);
    }
  }
  return normalized;
}

function validateNetworkField(value, { label, maxLen }) {
  if (typeof value !== 'string') {
    throw new Error(`组网口令缺少有效的${label}。`);
  }
  const trimmed = value.trim();
  if (!trimmed || trimmed.length > maxLen) {
    throw new Error(`组网口令中的${label}长度无效（需为 1–${maxLen} 个字符）。`);
  }
  if (/[\x00-\x1f\x7f]/.test(trimmed)) {
    throw new Error(`组网口令中的${label}包含非法控制字符。`);
  }
  return trimmed;
}

function encodeInviteToken({ networkName, networkSecret, peers } = {}) {
  const n = validateNetworkField(networkName, { label: '网络名称', maxLen: 64 });
  const s = validateNetworkField(networkSecret, { label: '网络密钥', maxLen: 128 });
  const normalizedPeers = normalizeCustomPeers(peers);
  if (normalizedPeers.length === 0) {
    throw new Error(MISSING_PEERS_FOR_INVITE_ERROR);
  }
  const payload = { n, s, p: normalizedPeers };
  const encoded = Buffer.from(JSON.stringify(payload), 'utf8').toString('base64url');
  return `${INVITE_TOKEN_PREFIX}${encoded}`;
}

function decodeInviteToken(raw) {
  if (typeof raw !== 'string' || !raw.trim()) {
    throw new Error('请输入有效的组网口令（sl-et://v1/...）。');
  }
  const trimmed = raw.trim();
  if (!trimmed.startsWith(INVITE_TOKEN_PREFIX)) {
    throw new Error('组网口令格式无效：必须以 sl-et://v1/ 开头。');
  }
  const body = trimmed.slice(INVITE_TOKEN_PREFIX.length);
  if (!body || !/^[A-Za-z0-9_-]+$/.test(body)) {
    throw new Error('组网口令内容已损坏或包含非法字符。');
  }
  let parsed;
  try {
    const jsonText = Buffer.from(body, 'base64url').toString('utf8');
    parsed = JSON.parse(jsonText);
  } catch {
    throw new Error('无法解析组网口令，请确认已完整复制。');
  }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
    throw new Error('组网口令数据格式不正确。');
  }
  const networkName = validateNetworkField(parsed.n, { label: '网络名称', maxLen: 64 });
  const networkSecret = validateNetworkField(parsed.s, { label: '网络密钥', maxLen: 128 });
  let peers = [];
  if (parsed.p !== undefined) {
    if (!Array.isArray(parsed.p)) {
      throw new Error('组网口令中的节点列表格式无效。');
    }
    peers = normalizeCustomPeers(parsed.p);
  }
  return { networkName, networkSecret, peers };
}

function createEasyTierController({
  binaryPath,
  stateDirectory,
  bootConfigPath = '',
  port,
  hostname = 'QLink',
  initialHostingEnabled,
  spawn = defaultSpawn,
  onChange = () => {},
  onLog = () => {},
  restartBackoffInitialMs = RESTART_BACKOFF_INITIAL_MS,
  restartBackoffMaxMs = RESTART_BACKOFF_MAX_MS,
  maxConsecutiveRestarts = MAX_CONSECUTIVE_RESTARTS
}) {
  const configFile = path.join(stateDirectory, 'config.json');
  const available = typeof binaryPath === 'string' && binaryPath.length > 0;
  let currentPort = Number.isInteger(port) && port >= 1029 && port <= 65514 ? port : 47989;
  let explicitHostingConfigured = typeof initialHostingEnabled === 'boolean';
  let desiredHostingEnabled = explicitHostingConfigured ? initialHostingEnabled : true;
  const formattedHostname = formatEasyTierHostname(hostname);

  let config = {
    enabled: false,
    networkName: '',
    networkSecret: '',
    customPeers: []
  };

  function emitLog(data, isChunk = false) {
    try {
      onLog(data, isChunk);
    } catch {
      // Never let log callbacks interrupt EasyTier control flow.
    }
  }

  let state = {
    available,
    enabled: false,
    hostingEnabled: desiredHostingEnabled,
    phase: 'stopped',
    signalingConnected: false,
    ip: '',
    cidr: '',
    hostname: formattedHostname,
    connectionMode: '',
    directIpFamily: '',
    relay: '',
    networkName: '',
    hasCredentials: false,
    customPeers: [],
    effectivePeers: [],
    peers: [],
    activeTarget: null,
    error: null
  };

  let child = null;
  let stoppingChild = false;
  let stdoutBuffer = '';
  let restartTimer = null;
  let consecutiveRestarts = 0;
  let peerWaiters = [];
  const targetReadyWaiters = new Map();
  let unnamedTargetReadyWaiters = [];
  const targetKeyWaiters = new Map();
  let unnamedTargetKeyWaiters = [];
  let targetClearedWaiters = [];
  const probeWaiters = new Map();
  const waitDirectWaiters = new Map();
  let queue = Promise.resolve();
  let bootConfigWriteQueue = Promise.resolve();

  function effectivePeersFor(customPeers) {
    return Array.isArray(customPeers) ? [...customPeers] : [];
  }

  function currentPeerResult(targetIp) {
    const peer = state.peers.find((item) => item.ip === targetIp);
    const connectionMode = typeof peer?.connectionMode === 'string' ? peer.connectionMode : '';
    return {
      targetIp,
      connectionMode,
      relay: typeof peer?.relay === 'string' ? peer.relay : '',
      directIpFamily: connectionMode === 'direct' ? normalizeDirectIpFamily(peer?.directIpFamily) : '',
      rttMs: Number.isFinite(peer?.rttMs) ? peer.rttMs : 0
    };
  }

  function update(changes) {
    const next = { ...state, ...changes };
    if (JSON.stringify(next) === JSON.stringify(state)) return;
    state = next;
    onChange(state);
  }

  function cancelPendingRestart() {
    if (restartTimer) {
      clearTimeout(restartTimer);
      restartTimer = null;
    }
  }

  function resolveWaiters(list, value) {
    const waiters = list.splice(0, list.length);
    for (const waiter of waiters) waiter(value);
  }

  function rejectAllPendingRpc(reason) {
    resolveWaiters(peerWaiters, state.peers);
    for (const [id, waiter] of targetReadyWaiters.entries()) {
      targetReadyWaiters.delete(id);
      waiter.reject(new Error(reason));
    }
    for (const waiter of unnamedTargetReadyWaiters.splice(0, unnamedTargetReadyWaiters.length)) {
      waiter.reject(new Error(reason));
    }
    for (const [id, waiter] of targetKeyWaiters.entries()) {
      targetKeyWaiters.delete(id);
      waiter.reject(new Error(reason));
    }
    for (const waiter of unnamedTargetKeyWaiters.splice(0, unnamedTargetKeyWaiters.length)) {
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
    const rawRtt = Number(peer?.rttMs);
    const rttMs = Number.isFinite(rawRtt) && rawRtt > 0 ? Math.round(rawRtt) : 0;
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
      relay: typeof peer?.relay === 'string' ? peer.relay : '',
      rttMs
    };
  }

  function handleEvent(event) {
    if (!event || typeof event !== 'object') return;
    const eventType = typeof event.type === 'string' && event.type
      ? event.type
      : (typeof event.event === 'string' ? event.event : '');

    if (eventType === 'error') {
      const message = typeof event.message === 'string' && event.message
        ? event.message
        : 'EasyTier 发生未知错误。';
      const reqId = typeof event.requestId === 'string' ? event.requestId : '';
      emitLog(`[lifecycle] error: ${message}`);

      if (reqId && targetReadyWaiters.has(reqId)) {
        const waiter = targetReadyWaiters.get(reqId);
        targetReadyWaiters.delete(reqId);
        waiter.reject(new Error(message));
        return;
      }
      if (reqId && targetKeyWaiters.has(reqId)) {
        const waiter = targetKeyWaiters.get(reqId);
        targetKeyWaiters.delete(reqId);
        waiter.reject(new Error(message));
        return;
      }
      if (reqId && probeWaiters.has(reqId)) {
        const waiter = probeWaiters.get(reqId);
        probeWaiters.delete(reqId);
        waiter({ ok: false, error: message });
        return;
      }

      update({ error: message });
      emitLog(`unsolicited error (fatal=${Boolean(event.fatal)}): ${message}`);
      if (event.fatal === true) {
        for (const [id, waiter] of targetReadyWaiters.entries()) {
          targetReadyWaiters.delete(id);
          waiter.reject(new Error(message));
        }
        for (const waiter of unnamedTargetReadyWaiters.splice(0, unnamedTargetReadyWaiters.length)) {
          waiter.reject(new Error(message));
        }
        for (const [id, waiter] of targetKeyWaiters.entries()) {
          targetKeyWaiters.delete(id);
          waiter.reject(new Error(message));
        }
        for (const waiter of unnamedTargetKeyWaiters.splice(0, unnamedTargetKeyWaiters.length)) {
          waiter.reject(new Error(message));
        }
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
      const rawRtt = Number(event.rttMs);
      const rttMs = Number.isFinite(rawRtt) && rawRtt > 0 ? Math.round(rawRtt) : 0;
      if (targetIp && connectionMode && state.peers.some((peer) => peer.ip === targetIp)) {
        const nextPeers = state.peers.map((peer) => (
          peer.ip === targetIp
            ? { ...peer, connectionMode, relay, directIpFamily, ...(rttMs > 0 ? { rttMs } : {}) }
            : peer
        ));
        update({ peers: nextPeers });
      }
      if (waiter) {
        waitDirectWaiters.delete(reqId);
        waiter.resolve({ targetIp, connectionMode, relay, directIpFamily, rttMs });
      }
      return;
    }

    if (eventType === 'target_selected' || eventType === 'target_ready') {
      const reqId = typeof event.requestId === 'string' ? event.requestId : '';
      const activeTarget = {
        targetIp: typeof event.targetIp === 'string' ? event.targetIp : '',
        basePort: Number(event.basePort || 47989),
        localPorts: event.localPorts && typeof event.localPorts === 'object' ? { ...event.localPorts } : null
      };
      emitLog(`[lifecycle] target_selected targetIp=${activeTarget.targetIp} basePort=${activeTarget.basePort}`);
      update({ activeTarget, error: null });
      if (reqId && targetReadyWaiters.has(reqId)) {
        const waiter = targetReadyWaiters.get(reqId);
        targetReadyWaiters.delete(reqId);
        waiter.resolve(activeTarget);
      } else {
        for (const [id, waiter] of targetReadyWaiters.entries()) {
          targetReadyWaiters.delete(id);
          waiter.resolve(activeTarget);
        }
        for (const waiter of unnamedTargetReadyWaiters.splice(0, unnamedTargetReadyWaiters.length)) {
          waiter.resolve(activeTarget);
        }
      }
      return;
    }

    if (eventType === 'target_key_ready') {
      const reqId = typeof event.requestId === 'string' ? event.requestId : '';
      emitLog('[lifecycle] target_key_ready');
      if (reqId && targetKeyWaiters.has(reqId)) {
        const waiter = targetKeyWaiters.get(reqId);
        targetKeyWaiters.delete(reqId);
        waiter.resolve(true);
      } else {
        for (const [id, waiter] of targetKeyWaiters.entries()) {
          targetKeyWaiters.delete(id);
          waiter.resolve(true);
        }
        for (const waiter of unnamedTargetKeyWaiters.splice(0, unnamedTargetKeyWaiters.length)) {
          waiter.resolve(true);
        }
      }
      return;
    }

    if (eventType === 'target_cleared') {
      emitLog('[lifecycle] target_cleared');
      update({ activeTarget: null });
      resolveWaiters(targetClearedWaiters, true);
      return;
    }

    if (eventType === 'state' || eventType === 'status') {
      const phase = typeof event.phase === 'string' && event.phase ? event.phase : 'stopped';
      const nextSignalingConnected = typeof event.signalingConnected === 'boolean'
        ? event.signalingConnected
        : phase === 'running';
      const nextIp = typeof event.ip === 'string' ? event.ip : '';
      const nextCidr = typeof event.cidr === 'string' ? event.cidr : '';
      const nextMode = phase === 'running' && typeof event.connectionMode === 'string' ? event.connectionMode : '';
      const nextDirectIpFamily = phase === 'running' && nextMode === 'direct'
        ? normalizeDirectIpFamily(event.directIpFamily)
        : '';
      const nextRelay = phase === 'running' && typeof event.relay === 'string' ? event.relay : '';
      const nextHosting = typeof event.hostingEnabled === 'boolean' ? event.hostingEnabled : state.hostingEnabled;
      if (phase === 'running') {
        consecutiveRestarts = 0;
      }
      if (
        phase !== state.phase ||
        nextSignalingConnected !== state.signalingConnected ||
        nextIp !== state.ip ||
        nextCidr !== state.cidr ||
        nextMode !== state.connectionMode ||
        nextDirectIpFamily !== state.directIpFamily ||
        nextHosting !== state.hostingEnabled
      ) {
        const familySuffix = nextMode === 'direct' && nextDirectIpFamily ? ` family=${nextDirectIpFamily}` : '';
        emitLog(`[lifecycle] state phase=${phase} signaling=${nextSignalingConnected} ip=${nextIp || '-'} cidr=${nextCidr || '-'} mode=${nextMode || '-'}${familySuffix} hosting=${nextHosting}`);
      }
      update({
        phase,
        signalingConnected: nextSignalingConnected,
        ip: nextIp,
        cidr: nextCidr,
        hostname: typeof event.hostname === 'string' && event.hostname ? event.hostname : state.hostname,
        connectionMode: nextMode,
        directIpFamily: nextDirectIpFamily,
        relay: nextRelay,
        hostingEnabled: nextHosting,
        ...(phase !== 'running'
          ? {
              peers: phase === 'stopped' ? [] : state.peers,
              activeTarget: phase === 'stopped' ? null : state.activeTarget
            }
          : {}),
        error: typeof event.message === 'string' && event.message
          ? event.message
          : (phase === 'error' ? state.error : null)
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
        // Ignore malformed non-JSON fragments on stdout.
      }
    }
  }

  function syncConfigToState() {
    update({
      enabled: config.enabled,
      networkName: config.networkName,
      hasCredentials: Boolean(config.networkName && config.networkSecret),
      customPeers: [...config.customPeers],
      effectivePeers: effectivePeersFor(config.customPeers)
    });
  }

  function syncBootConfig() {
    if (typeof bootConfigPath !== 'string' || !bootConfigPath.trim()) return Promise.resolve();
    const bootDir = path.dirname(bootConfigPath);
    const bootPayload = {
      enabled: Boolean(config.enabled && config.networkName && config.networkSecret && config.customPeers.length > 0),
      type: 'start',
      networkName: config.networkName,
      networkSecret: config.networkSecret,
      peers: [...config.customPeers],
      hostname: formattedHostname,
      basePort: currentPort,
      hostingEnabled: Boolean(desiredHostingEnabled),
      stateDir: path.join(bootDir, 'easytier-state')
    };
    const serialized = JSON.stringify(bootPayload);
    const job = bootConfigWriteQueue.then(async () => {
      const bootTmp = `${bootConfigPath}.${crypto.randomBytes(4).toString('hex')}.tmp`;
      try {
        await fs.mkdir(bootDir, { recursive: true });
        await fs.writeFile(bootTmp, serialized, { mode: 0o600 });
        for (let attempt = 0; attempt < 3; attempt += 1) {
          try {
            await fs.rename(bootTmp, bootConfigPath);
            return;
          } catch (err) {
            const retryable = err?.code === 'EPERM' || err?.code === 'EBUSY' || err?.code === 'EACCES';
            if (!retryable || attempt === 2) throw err;
            await new Promise((resolve) => setTimeout(resolve, 40 * (attempt + 1)));
          }
        }
      } catch (err) {
        emitLog(`failed to sync lockscreen boot config: ${err?.message || err}`);
      } finally {
        await fs.rm(bootTmp, { force: true }).catch(() => {});
      }
    });
    bootConfigWriteQueue = job.catch(() => {});
    return job;
  }

  async function saveConfig() {
    await fs.mkdir(stateDirectory, { recursive: true });
    const temporaryFile = `${configFile}.${crypto.randomBytes(4).toString('hex')}.tmp`;
    const payload = {
      enabled: Boolean(config.enabled),
      networkName: config.networkName,
      networkSecret: config.networkSecret,
      customPeers: [...config.customPeers]
    };
    await fs.writeFile(temporaryFile, JSON.stringify(payload, null, 2), { mode: 0o600 });
    await fs.rename(temporaryFile, configFile);
    await syncBootConfig();
  }

  async function loadConfig() {
    try {
      const parsed = JSON.parse(await fs.readFile(configFile, 'utf8'));
      let customPeers = [];
      try {
        customPeers = normalizeCustomPeers(parsed?.customPeers);
      } catch {
        customPeers = [];
      }
      // Auto-heal known dead default peer written by v5.0.0/v5.0.1 migration
      let healedDeadPeer = false;
      if (customPeers.length > 0) {
        const replaced = [];
        for (const peer of customPeers) {
          if (/^tcp:\/\/public\.easytier\.cn:11010$/i.test(peer)) {
            healedDeadPeer = true;
            if (!replaced.includes('tcp://easytier.weiai.org.cn:11010')) {
              replaced.push('tcp://easytier.weiai.org.cn:11010');
            }
          } else if (!replaced.includes(peer)) {
            replaced.push(peer);
          }
        }
        customPeers = replaced;
      }
      config = {
        enabled: parsed?.enabled === true,
        networkName: typeof parsed?.networkName === 'string' ? parsed.networkName.trim() : '',
        networkSecret: typeof parsed?.networkSecret === 'string' ? parsed.networkSecret.trim() : '',
        customPeers
      };
      if (healedDeadPeer) {
        emitLog('[lifecycle] auto-healed unreachable default peer public.easytier.cn -> easytier.weiai.org.cn');
        await saveConfig().catch(() => {});
      }
    } catch (error) {
      if (error.code !== 'ENOENT') {
        console.error('Could not read EasyTier config:', error.message);
      }
      config = { enabled: false, networkName: '', networkSecret: '', customPeers: [] };
    }
    syncConfigToState();
    return config;
  }

  function ensureCredentialsPresent() {
    if (!config.networkName || !config.networkSecret) {
      const generated = generateCredentials();
      config.networkName = config.networkName || generated.networkName;
      config.networkSecret = config.networkSecret || generated.networkSecret;
      syncConfigToState();
      return true;
    }
    return false;
  }

  function scheduleRestartIfNeeded() {
    if (!config.enabled || !available || config.customPeers.length === 0) return;
    if (consecutiveRestarts >= maxConsecutiveRestarts) {
      emitLog(`[lifecycle] max consecutive restarts (${maxConsecutiveRestarts}) reached; not restarting automatically`);
      return;
    }
    const delayMs = Math.min(
      restartBackoffMaxMs,
      restartBackoffInitialMs * (2 ** consecutiveRestarts)
    );
    consecutiveRestarts += 1;
    emitLog(`[lifecycle] scheduling helper restart #${consecutiveRestarts} in ${delayMs}ms`);
    cancelPendingRestart();
    restartTimer = setTimeout(() => {
      restartTimer = null;
      void schedule(async () => {
        if (config.enabled && available && config.customPeers.length > 0 && !child) {
          await startHelper();
        }
      }).catch(() => {});
    }, delayMs);
    restartTimer.unref?.();
  }

  async function startHelper() {
    if (!available) throw new Error('当前环境缺少内置 EasyTier 组件。');
    if (config.customPeers.length === 0) {
      throw new Error(MISSING_PEERS_ERROR);
    }
    cancelPendingRestart();
    if (child) return;

    const created = ensureCredentialsPresent();
    if (created) {
      await saveConfig();
    }

    await fs.mkdir(stateDirectory, { recursive: true });
    stoppingChild = false;
    stdoutBuffer = '';

    const peers = effectivePeersFor(config.customPeers);
    emitLog(
      `[lifecycle] starting easytier helper hostname=${formattedHostname} basePort=${currentPort} ` +
      `hosting=${desiredHostingEnabled} peers=${peers.length}`
    );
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
          signalingConnected: false,
          ip: '',
          cidr: '',
          connectionMode: '',
          directIpFamily: '',
          relay: '',
          peers: [],
          activeTarget: null,
          error: error.message
        });
      }
      rejectAllPendingRpc(error.message);
    });
    proc.once('exit', (code, signal) => {
      emitLog(`[lifecycle] exit code=${code ?? 'null'} signal=${signal ?? 'null'} stopping=${stoppingChild}`);
      const wasStopping = stoppingChild;
      if (child === proc) {
        child = null;
        if (wasStopping) {
          update({
            phase: 'stopped',
            signalingConnected: false,
            ip: '',
            cidr: '',
            connectionMode: '',
            directIpFamily: '',
            relay: '',
            peers: [],
            activeTarget: null
          });
        } else {
          update({
            phase: 'error',
            signalingConnected: false,
            ip: '',
            cidr: '',
            connectionMode: '',
            directIpFamily: '',
            relay: '',
            peers: [],
            activeTarget: null,
            error: `EasyTier 服务意外退出（${signal ?? code ?? 'unknown'}）。`
          });
          scheduleRestartIfNeeded();
        }
      }
      rejectAllPendingRpc('EasyTier 服务已停止。');
    });

    update({ phase: 'starting', signalingConnected: false, error: null });
    const startCmd = {
      type: 'start',
      networkName: config.networkName,
      networkSecret: config.networkSecret,
      peers,
      hostname: formattedHostname,
      basePort: currentPort,
      hostingEnabled: desiredHostingEnabled,
      stateDir: stateDirectory
    };
    sendCommand(startCmd);
  }

  async function stopHelper() {
    cancelPendingRestart();
    consecutiveRestarts = 0;
    const proc = child;
    if (!proc) {
      update({
        phase: 'stopped',
        signalingConnected: false,
        ip: '',
        cidr: '',
        connectionMode: '',
        directIpFamily: '',
        relay: '',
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
    rejectAllPendingRpc('EasyTier 服务已停止。');
    update({
      phase: 'stopped',
      signalingConnected: false,
      ip: '',
      cidr: '',
      connectionMode: '',
      directIpFamily: '',
      relay: '',
      peers: [],
      activeTarget: null,
      error: null
    });
  }

  async function restartHelperIfEnabled() {
    if (!config.enabled) return;
    await stopHelper();
    if (available && config.customPeers.length > 0) {
      await startHelper();
    }
  }

  function schedule(operation) {
    const result = queue.then(operation);
    queue = result.catch(() => {});
    return result;
  }

  return {
    getState: () => state,
    getNetworkSecret: () => config.networkSecret || '',

    load: () => schedule(async () => {
      await loadConfig();
      if (config.enabled && config.customPeers.length === 0) {
        config.enabled = false;
        await saveConfig();
        syncConfigToState();
      } else if (config.enabled && available) {
        await syncBootConfig();
        await startHelper();
      }
      return state;
    }),

    setEnabled: (enabled) => schedule(async () => {
      const next = Boolean(enabled);
      if (next && config.customPeers.length === 0) {
        throw new Error(MISSING_PEERS_ERROR);
      }
      config.enabled = next;
      if (next) {
        ensureCredentialsPresent();
      }
      await saveConfig();
      syncConfigToState();
      update({ error: null });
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
      await syncBootConfig();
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
        return { ok: false, error: 'EasyTier 未连接。' };
      }
      const requestId = crypto.randomBytes(6).toString('hex');
      const resultPromise = new Promise((resolve) => {
        const timer = setTimeout(() => {
          probeWaiters.delete(requestId);
          resolve({ ok: false, error: 'EasyTier 探测超时。' });
        }, Math.max(timeoutMs + 1500, 3000));
        probeWaiters.set(requestId, (result) => {
          clearTimeout(timer);
          resolve(result);
        });
      });
      if (!sendCommand({ type: 'probe_host', requestId, targetIp, basePort, timeoutMs })) {
        probeWaiters.delete(requestId);
        return { ok: false, error: 'EasyTier 服务不可用。' };
      }
      return resultPromise;
    },

    warmupPeers: (targetIps) => {
      if (!child || stoppingChild || state.phase !== 'running' || !Array.isArray(targetIps)) {
        return false;
      }
      const normalized = [...new Set(
        targetIps
          .map((ip) => (typeof ip === 'string' ? ip.trim() : ''))
          .filter(Boolean)
      )];
      if (!normalized.length) return false;
      emitLog(`[lifecycle] warmup peers=${normalized.length}`);
      return sendCommand({ type: 'warmup_peers', targetIps: normalized });
    },

    waitForDirect: async (targetIp, timeoutMs = WAIT_DIRECT_DEFAULT_MS) => {
      const ip = typeof targetIp === 'string' ? targetIp.trim() : '';
      if (!ip || !child || stoppingChild || state.phase !== 'running') {
        return currentPeerResult(ip);
      }
      const existing = currentPeerResult(ip);
      if (existing.connectionMode === 'direct') {
        return existing;
      }
      const rawTimeout = Number(timeoutMs);
      const boundedTimeout = Number.isFinite(rawTimeout)
        ? Math.max(0, Math.min(3000, Math.round(rawTimeout)))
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
      if (!sendCommand({ type: 'wait_for_direct', requestId, targetIp: ip, timeoutMs: boundedTimeout })) {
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
        throw new Error('EasyTier 未连接，无法建立跨网代理通道。');
      }
      const requestId = crypto.randomBytes(6).toString('hex');
      const targetPromise = new Promise((resolve, reject) => {
        const timer = setTimeout(() => {
          targetReadyWaiters.delete(requestId);
          reject(new Error('建立 EasyTier 代理通道超时。'));
        }, RPC_TIMEOUT_MS);
        targetReadyWaiters.set(requestId, {
          resolve: (value) => { clearTimeout(timer); resolve(value); },
          reject: (err) => { clearTimeout(timer); reject(err); }
        });
      });
      const payload = { type: 'select_target', requestId, targetIp, basePort };
      if (typeof riKeyHex === 'string' && riKeyHex) {
        payload.riKeyHex = riKeyHex;
      }
      if (!sendCommand(payload)) {
        const waiter = targetReadyWaiters.get(requestId);
        if (waiter) {
          targetReadyWaiters.delete(requestId);
          waiter.reject(new Error('EasyTier 服务不可用。'));
        }
      }
      return targetPromise;
    }),

    setTargetRtspKey: (riKeyHex) => schedule(async () => {
      if (!child || state.phase !== 'running') {
        throw new Error('EasyTier 未连接，无法设置 RTSP 加密密钥。');
      }
      const requestId = crypto.randomBytes(6).toString('hex');
      const keyPromise = new Promise((resolve, reject) => {
        const timer = setTimeout(() => {
          targetKeyWaiters.delete(requestId);
          reject(new Error('设置 EasyTier RTSP 加密密钥超时。'));
        }, RPC_TIMEOUT_MS);
        targetKeyWaiters.set(requestId, {
          resolve: (value) => { clearTimeout(timer); resolve(value); },
          reject: (err) => { clearTimeout(timer); reject(err); }
        });
      });
      if (!sendCommand({
        type: 'set_target_rtsp_key',
        requestId,
        riKeyHex: typeof riKeyHex === 'string' ? riKeyHex : ''
      })) {
        const waiter = targetKeyWaiters.get(requestId);
        if (waiter) {
          targetKeyWaiters.delete(requestId);
          waiter.reject(new Error('EasyTier 服务不可用。'));
        }
      }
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

    getInviteToken: () => schedule(async () => {
      if (config.customPeers.length === 0) {
        throw new Error(MISSING_PEERS_FOR_INVITE_ERROR);
      }
      const created = ensureCredentialsPresent();
      if (created) {
        await saveConfig();
      }
      return encodeInviteToken({
        networkName: config.networkName,
        networkSecret: config.networkSecret,
        peers: config.customPeers
      });
    }),

    importInviteToken: (rawToken) => schedule(async () => {
      const decoded = decodeInviteToken(rawToken);
      const nextPeers = decoded.peers.length > 0 ? [...decoded.peers] : [...config.customPeers];
      if (nextPeers.length === 0) {
        throw new Error(INVITE_MISSING_PEERS_ERROR);
      }
      const changed =
        config.networkName !== decoded.networkName ||
        config.networkSecret !== decoded.networkSecret ||
        JSON.stringify(config.customPeers) !== JSON.stringify(nextPeers);
      config.networkName = decoded.networkName;
      config.networkSecret = decoded.networkSecret;
      config.customPeers = nextPeers;
      if (available) {
        config.enabled = true;
      }
      await saveConfig();
      syncConfigToState();
      update({ error: null });
      if (config.enabled && (changed || !child)) {
        await restartHelperIfEnabled();
      }
      return state;
    }),

    regenerateCredentials: () => schedule(async () => {
      const generated = generateCredentials();
      config.networkName = generated.networkName;
      config.networkSecret = generated.networkSecret;
      await saveConfig();
      syncConfigToState();
      update({ error: null });
      await restartHelperIfEnabled();
      return state;
    }),

    setCustomPeers: (rawPeers) => schedule(async () => {
      const normalized = normalizeCustomPeers(rawPeers);
      if (normalized.length === 0) {
        const wasEnabled = config.enabled;
        config.customPeers = [];
        config.enabled = false;
        await saveConfig();
        syncConfigToState();
        update({ error: null });
        if (wasEnabled || child) {
          await stopHelper();
        }
        return state;
      }
      const changed = JSON.stringify(config.customPeers) !== JSON.stringify(normalized);
      config.customPeers = normalized;
      await saveConfig();
      syncConfigToState();
      update({ error: null });
      if (config.enabled && (changed || !child)) {
        await restartHelperIfEnabled();
      }
      return state;
    }),

    teardown: () => schedule(() => stopHelper())
  };
}

module.exports = {
  INVITE_MISSING_PEERS_ERROR,
  INVITE_TOKEN_PREFIX,
  MISSING_PEERS_ERROR,
  MISSING_PEERS_FOR_INVITE_ERROR,
  createEasyTierController,
  decodeInviteToken,
  encodeInviteToken,
  formatEasyTierHostname,
  generateCredentials,
  normalizeCustomPeers,
  validatePeerUrl
};
