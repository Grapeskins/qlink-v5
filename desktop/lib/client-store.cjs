const crypto = require('node:crypto');
const fs = require('node:fs/promises');
const path = require('node:path');

const DEFAULT_HOST_PORT = 47989;
const PRESET_RESOLUTIONS = Object.freeze([
  'match-host',
  '1280x720',
  '1920x1080',
  '2560x1440',
  '2560x1600',
  '3440x1440',
  '3840x2160'
]);
const MIN_RESOLUTION_WIDTH = 640;
const MAX_RESOLUTION_WIDTH = 7680;
const MIN_RESOLUTION_HEIGHT = 360;
const MAX_RESOLUTION_HEIGHT = 4320;
const VALID_FPS = [0, 30, 60, 120, 144, 165, 240];
const VALID_CODECS = ['auto', 'h264', 'hevc', 'av1'];
const VALID_DISPLAY_MODES = ['primary', 'secondary', 'extend'];
const VALID_MOUSE_MODES = ['relative', 'absolute'];
const VALID_WINDOW_MODES = ['windowed', 'fullscreen'];
const VALID_MIC_MODES = ['auto', 'manual', 'off'];
const VALID_ROUTES = ['lan', 'wan', 'tailscale', 'remote', 'manual'];
const VALID_PREFERRED_ROUTES = ['auto', 'lan', 'wan', 'easytier', 'manual'];

function isOverlayRoute(route) {
  const normalized = typeof route === 'string' ? route.trim().toLowerCase() : '';
  return normalized === 'tailscale' ||
    normalized === 'remote' ||
    normalized === 'overlay' ||
    normalized.startsWith('mesh:');
}

function sameUniqueId(a, b) {
  const left = typeof a === 'string' ? a.trim().toLowerCase() : '';
  const right = typeof b === 'string' ? b.trim().toLowerCase() : '';
  return Boolean(left && right && left === right);
}

function findPrimaryHostIndex(hosts, normalized) {
  let idx = hosts.findIndex(h => h.id === normalized.id);
  if (idx >= 0) return idx;
  if (normalized.uniqueId) {
    idx = hosts.findIndex(h => h.paired && sameUniqueId(h.uniqueId, normalized.uniqueId));
    if (idx >= 0) return idx;
    idx = hosts.findIndex(h => sameUniqueId(h.uniqueId, normalized.uniqueId));
    if (idx >= 0) return idx;
  }
  const addrLower = normalized.address.toLowerCase();
  return hosts.findIndex(h => h.address.toLowerCase() === addrLower && h.port === normalized.port);
}

function deduplicateHostsByUniqueId(hosts, recentHostId) {
  const groups = new Map();
  for (let i = 0; i < hosts.length; i += 1) {
    const uid = typeof hosts[i].uniqueId === 'string' ? hosts[i].uniqueId.trim().toLowerCase() : '';
    if (!uid) continue;
    if (!groups.has(uid)) groups.set(uid, []);
    groups.get(uid).push(i);
  }

  let changed = false;
  const removedIndices = new Set();
  const mergedByIndex = new Map();
  const idRemap = new Map();

  for (const indices of groups.values()) {
    if (indices.length <= 1) continue;
    changed = true;
    // Prefer paired > most recent lastConnectedAt > first occurrence
    let winnerIdx = indices[0];
    for (let k = 1; k < indices.length; k += 1) {
      const candidateIdx = indices[k];
      const winner = hosts[winnerIdx];
      const candidate = hosts[candidateIdx];
      if (candidate.paired !== winner.paired) {
        if (candidate.paired) winnerIdx = candidateIdx;
      } else if ((candidate.lastConnectedAt || 0) !== (winner.lastConnectedAt || 0)) {
        if ((candidate.lastConnectedAt || 0) > (winner.lastConnectedAt || 0)) {
          winnerIdx = candidateIdx;
        }
      }
    }

    const winner = hosts[winnerIdx];
    const dups = indices.filter(i => i !== winnerIdx).map(i => hosts[i]);
    for (const i of indices) {
      if (i !== winnerIdx) {
        removedIndices.add(i);
        idRemap.set(hosts[i].id, winner.id);
      }
    }

    const dupCert = dups.find(d => d.serverCertPem)?.serverCertPem || '';
    const dupPlatform = dups.find(d => d.platform)?.platform || '';
    const dupName = dups.find(d => d.name && d.name !== d.address)?.name || '';
    const dupPublicHost = dups.find(d => d.publicHost)?.publicHost || '';
    const dupPreferredRoute = dups.find(d => d.preferredRoute && d.preferredRoute !== 'auto')?.preferredRoute || 'auto';
    const dupManualAddress = dups.find(d => d.manualAddress)?.manualAddress || '';
    const dupManualPort = dups.find(d => d.manualPort)?.manualPort || 0;
    const maxConnectedAt = Math.max(
      winner.lastConnectedAt || 0,
      ...dups.map(d => d.lastConnectedAt || 0)
    );
    const resolvedName = winner.name === winner.address
      ? (dupName || winner.name)
      : winner.name;

    mergedByIndex.set(winnerIdx, {
      ...winner,
      name: resolvedName,
      paired: Boolean(winner.paired || dups.some(d => d.paired)),
      serverCertPem: winner.serverCertPem || dupCert,
      platform: winner.platform || dupPlatform,
      publicHost: winner.publicHost || dupPublicHost,
      preferredRoute: (winner.preferredRoute && winner.preferredRoute !== 'auto') ? winner.preferredRoute : dupPreferredRoute,
      manualAddress: winner.manualAddress || dupManualAddress,
      manualPort: winner.manualPort || dupManualPort,
      manual: Boolean(winner.manual || dups.some(d => d.manual)),
      lastConnectedAt: maxConnectedAt
    });
  }

  if (!changed) {
    return { hosts, recentHostId, changed: false };
  }

  const nextHosts = [];
  for (let i = 0; i < hosts.length; i += 1) {
    if (removedIndices.has(i)) continue;
    nextHosts.push(mergedByIndex.get(i) || hosts[i]);
  }
  const nextRecentHostId = recentHostId && idRemap.has(recentHostId)
    ? idRemap.get(recentHostId)
    : recentHostId;
  return { hosts: nextHosts, recentHostId: nextRecentHostId, changed: true };
}

function applyUpsertHost(state, rawHost) {
  const normalized = normalizeHostEntry(rawHost);
  const existingIndex = findPrimaryHostIndex(state.hosts, normalized);
  let saved;
  let nextHosts;
  let recentHostId = state.recentHostId;
  if (existingIndex >= 0) {
    const prev = state.hosts[existingIndex];
    const effectiveUniqueId = normalized.uniqueId || prev.uniqueId;
    const removedDupIds = new Set();
    const dups = effectiveUniqueId
      ? state.hosts.filter((h, i) => i !== existingIndex && sameUniqueId(h.uniqueId, effectiveUniqueId))
      : [];
    for (const dup of dups) removedDupIds.add(dup.id);
    const dupCert = dups.find(d => d.serverCertPem)?.serverCertPem || '';
    const dupPlatform = dups.find(d => d.platform)?.platform || '';
    const dupPublicHost = dups.find(d => d.publicHost)?.publicHost || '';
    const dupPreferredRoute = dups.find(d => d.preferredRoute && d.preferredRoute !== 'auto')?.preferredRoute || 'auto';
    const dupManualAddress = dups.find(d => d.manualAddress)?.manualAddress || '';
    const dupManualPort = dups.find(d => d.manualPort)?.manualPort || 0;
    const maxConnectedAt = Math.max(
      normalized.lastConnectedAt || 0,
      prev.lastConnectedAt || 0,
      ...dups.map(d => d.lastConnectedAt || 0)
    );
    const resolvedPublicHost = rawHost?.clearPublicHost === true
      ? ''
      : (normalized.publicHost || prev.publicHost || dupPublicHost || '');
    const resolvedPreferredRoute = normalized.preferredRoute !== 'auto'
      ? normalized.preferredRoute
      : ((prev.preferredRoute && prev.preferredRoute !== 'auto') ? prev.preferredRoute : dupPreferredRoute);
    saved = {
      ...prev,
      ...normalized,
      id: prev.id,
      providerId: normalized.providerId || (isOverlayRoute(normalized.route) ? prev.providerId : ''),
      paired: Boolean(normalized.paired || prev.paired || dups.some(d => d.paired)),
      serverCertPem: normalized.serverCertPem || prev.serverCertPem || dupCert,
      uniqueId: effectiveUniqueId,
      platform: normalized.platform || prev.platform || dupPlatform,
      manual: Boolean(normalized.manual || prev.manual || dups.some(d => d.manual)),
      preferredRoute: resolvedPreferredRoute,
      publicHost: resolvedPublicHost,
      manualAddress: normalized.manualAddress || prev.manualAddress || dupManualAddress || '',
      manualPort: normalized.manualPort || prev.manualPort || dupManualPort || 0,
      lastConnectedAt: maxConnectedAt
    };
    nextHosts = [];
    for (let i = 0; i < state.hosts.length; i += 1) {
      if (i === existingIndex) {
        nextHosts.push(saved);
      } else if (!removedDupIds.has(state.hosts[i].id)) {
        nextHosts.push(state.hosts[i]);
      }
    }
    if (recentHostId && removedDupIds.has(recentHostId)) {
      recentHostId = saved.id;
    }
  } else {
    saved = normalized;
    nextHosts = [saved, ...state.hosts];
  }
  return {
    nextState: { ...state, hosts: nextHosts, recentHostId },
    saved
  };
}

function applyRemoveHost(state, id) {
  const target = state.hosts.find(h => h.id === id);
  const removedIds = new Set();
  for (const h of state.hosts) {
    if (h.id === id || (target?.uniqueId && sameUniqueId(h.uniqueId, target.uniqueId))) {
      removedIds.add(h.id);
    }
  }
  if (removedIds.size === 0) {
    removedIds.add(id);
  }
  const nextHosts = state.hosts.filter(h => !removedIds.has(h.id));
  const recentHostId = state.recentHostId && removedIds.has(state.recentHostId)
    ? null
    : state.recentHostId;
  return { ...state, hosts: nextHosts, recentHostId };
}

const DEFAULT_STREAM_SETTINGS = Object.freeze({
  resolution: '2560x1440',
  fps: 60,
  bitrateKbps: 20000,
  remoteBitrateKbps: 30000,
  codec: 'auto',
  hdr: false,
  displayMode: 'primary',
  captureSystemKeys: false,
  clipboardSync: true,
  micMode: 'auto',
  showStatsOverlay: false,
  mouseMode: 'relative',
  windowMode: 'windowed',
  hostAudio: false
});

function parseAndValidateResolution(raw) {
  if (typeof raw !== 'string') {
    throw new Error(`无效的分辨率设置（请使用 宽x高 格式，例如 1920x1080）：${raw}`);
  }
  const trimmed = raw.trim();
  if (trimmed === 'match-host') {
    return { width: 1920, height: 1080, normalized: 'match-host', matchHost: true };
  }
  const match = /^(\d+)\s*[xX×]\s*(\d+)$/.exec(trimmed);
  if (!match) {
    throw new Error(`无效的分辨率格式（请使用 宽x高，例如 1920x1080）：${raw}`);
  }
  const width = Number(match[1]);
  const height = Number(match[2]);
  if (
    !Number.isInteger(width) ||
    !Number.isInteger(height) ||
    width < MIN_RESOLUTION_WIDTH ||
    width > MAX_RESOLUTION_WIDTH ||
    height < MIN_RESOLUTION_HEIGHT ||
    height > MAX_RESOLUTION_HEIGHT
  ) {
    throw new Error(
      `分辨率超出支持范围（宽 ${MIN_RESOLUTION_WIDTH}–${MAX_RESOLUTION_WIDTH}，高 ${MIN_RESOLUTION_HEIGHT}–${MAX_RESOLUTION_HEIGHT}）：${width}x${height}`
    );
  }
  if (width % 2 !== 0 || height % 2 !== 0) {
    throw new Error(`视频编码器要求分辨率的宽和高必须为偶数：${width}x${height}`);
  }
  return {
    width,
    height,
    normalized: `${width}x${height}`
  };
}

function validateStreamSettings(input, base = DEFAULT_STREAM_SETTINGS) {
  const merged = { ...DEFAULT_STREAM_SETTINGS, ...base, ...(input || {}) };
  const { normalized: resolution } = parseAndValidateResolution(merged.resolution);
  const fps = Number(merged.fps);
  if (!VALID_FPS.includes(fps)) {
    throw new Error(`无效的帧率设置：${merged.fps}`);
  }
  const bitrateKbps = Math.round(Number(merged.bitrateKbps));
  if (!Number.isFinite(bitrateKbps) || bitrateKbps < 2000 || bitrateKbps > 150000) {
    throw new Error(`局域网码率必须在 2000–150000 Kbps 之间：${merged.bitrateKbps}`);
  }
  const remoteBitrateKbps = Math.round(Number(merged.remoteBitrateKbps));
  if (!Number.isFinite(remoteBitrateKbps) || remoteBitrateKbps < 2000 || remoteBitrateKbps > 150000) {
    throw new Error(`远程码率必须在 2000–150000 Kbps 之间：${merged.remoteBitrateKbps}`);
  }
  if (!VALID_CODECS.includes(merged.codec)) {
    throw new Error(`无效的解码器偏好：${merged.codec}`);
  }
  if (!VALID_DISPLAY_MODES.includes(merged.displayMode)) {
    throw new Error(`无效的显示模式：${merged.displayMode}`);
  }
  if (!VALID_MOUSE_MODES.includes(merged.mouseMode)) {
    throw new Error(`无效的鼠标模式：${merged.mouseMode}`);
  }
  if (!VALID_WINDOW_MODES.includes(merged.windowMode)) {
    throw new Error(`无效的窗口模式：${merged.windowMode}`);
  }
  const micMode = merged.micMode === undefined ? DEFAULT_STREAM_SETTINGS.micMode : merged.micMode;
  if (!VALID_MIC_MODES.includes(micMode)) {
    throw new Error(`无效的麦克风模式：${micMode}`);
  }
  return {
    resolution,
    fps,
    bitrateKbps,
    remoteBitrateKbps,
    codec: merged.codec,
    hdr: Boolean(merged.hdr),
    displayMode: merged.displayMode,
    captureSystemKeys: Boolean(merged.captureSystemKeys),
    clipboardSync: merged.clipboardSync === undefined ? DEFAULT_STREAM_SETTINGS.clipboardSync : Boolean(merged.clipboardSync),
    micMode,
    showStatsOverlay: Boolean(merged.showStatsOverlay),
    mouseMode: merged.mouseMode,
    windowMode: merged.windowMode,
    hostAudio: Boolean(merged.hostAudio)
  };
}

function resolveStreamBitrateKbps(streamSettings, route) {
  const settings = streamSettings || DEFAULT_STREAM_SETTINGS;
  if (isOverlayRoute(route) || String(route || '').trim().toLowerCase() === 'wan') {
    return Number.isFinite(settings.remoteBitrateKbps)
      ? settings.remoteBitrateKbps
      : DEFAULT_STREAM_SETTINGS.remoteBitrateKbps;
  }
  return Number.isFinite(settings.bitrateKbps)
    ? settings.bitrateKbps
    : DEFAULT_STREAM_SETTINGS.bitrateKbps;
}

function normalizeHostEntry(raw) {
  if (!raw || typeof raw !== 'object') throw new Error('无效的远程设备信息。');
  const address = typeof raw.address === 'string' ? raw.address.trim() : '';
  if (!address || address.length > 253 || /[\s/\\]/.test(address)) {
    throw new Error('请输入有效的 IP 地址或主机名。');
  }
  const port = raw.port === undefined || raw.port === null || raw.port === ''
    ? DEFAULT_HOST_PORT
    : Number(raw.port);
  if (!Number.isInteger(port) || port < 1029 || port > 65514) {
    throw new Error('端口必须在 1029 到 65514 之间。');
  }
  const httpsPort = Number.isInteger(raw.httpsPort) && raw.httpsPort >= 1 && raw.httpsPort <= 65535
    ? raw.httpsPort
    : port - 5;
  const name = (typeof raw.name === 'string' ? raw.name.trim() : '').slice(0, 64) || address;
  const rawRoute = typeof raw.route === 'string' ? raw.route.trim().toLowerCase() : '';
  const route = VALID_ROUTES.includes(rawRoute)
    ? rawRoute
    : (rawRoute.startsWith('mesh:') || rawRoute === 'overlay' ? 'remote' : 'manual');
  const providerId = typeof raw.providerId === 'string' && raw.providerId.trim()
    ? raw.providerId.trim().toLowerCase()
    : (route === 'tailscale'
        ? 'tailscale'
        : (rawRoute.startsWith('mesh:') ? rawRoute.slice('mesh:'.length) : ''));
  const id = typeof raw.id === 'string' && raw.id.trim()
    ? raw.id.trim()
    : `host:${crypto.randomBytes(6).toString('hex')}`;

  const rawPref = typeof raw.preferredRoute === 'string' ? raw.preferredRoute.trim().toLowerCase() : 'auto';
  const preferredRoute = VALID_PREFERRED_ROUTES.includes(rawPref) ? rawPref : 'auto';
  const manualAddress = typeof raw.manualAddress === 'string' && raw.manualAddress.trim()
    ? raw.manualAddress.trim()
    : (Boolean(raw.manual) || route === 'manual' ? address : '');
  const manualPort = Number.isInteger(Number(raw.manualPort)) && Number(raw.manualPort) > 0
    ? Number(raw.manualPort)
    : (manualAddress ? port : 0);

  const publicHost = typeof raw.publicHost === 'string' ? raw.publicHost.trim() : '';

  return {
    id,
    name,
    address,
    port,
    httpsPort,
    route,
    providerId,
    preferredRoute,
    publicHost,
    manualAddress,
    manualPort,
    uniqueId: typeof raw.uniqueId === 'string' ? raw.uniqueId.trim() : '',
    platform: typeof raw.platform === 'string' ? raw.platform.trim().toLowerCase() : '',
    paired: Boolean(raw.paired),
    serverCertPem: typeof raw.serverCertPem === 'string' ? raw.serverCertPem : '',
    manual: Boolean(raw.manual),
    lastConnectedAt: Number.isFinite(raw.lastConnectedAt) ? raw.lastConnectedAt : 0
  };
}

function parseResolution(resolution) {
  try {
    const { width, height } = parseAndValidateResolution(resolution);
    return { width, height };
  } catch {
    const [w, h] = String(resolution || '2560x1440').split('x').map(Number);
    if (Number.isInteger(w) && Number.isInteger(h) && w > 0 && h > 0) {
      return { width: w, height: h };
    }
    return { width: 2560, height: 1440 };
  }
}

function createClientStore({ dataDirectory, onChange = () => {} }) {
  const storeFile = path.join(dataDirectory, 'client-state.json');
  const legacyHostStateFile = path.join(dataDirectory, 'host', 'config', 'sunshine_state.json');

  let state = {
    allowRemoteControl: false,
    migratedFromLegacyHost: false,
    recentHostId: null,
    hosts: [],
    streamSettings: { ...DEFAULT_STREAM_SETTINGS },
    publicWanConfig: { mode: 'auto', manualHost: '' }
  };
  let writeQueue = Promise.resolve();

  function normalizePublicWanConfig(input) {
    const mode = input?.mode === 'manual' ? 'manual' : 'auto';
    const manualHost = typeof input?.manualHost === 'string'
      ? input.manualHost.trim().slice(0, 253)
      : '';
    return { mode, manualHost };
  }

  function cloneState() {
    return {
      allowRemoteControl: state.allowRemoteControl,
      migratedFromLegacyHost: state.migratedFromLegacyHost,
      recentHostId: state.recentHostId,
      hosts: state.hosts.map(h => ({ ...h })),
      streamSettings: { ...state.streamSettings },
      publicWanConfig: normalizePublicWanConfig(state.publicWanConfig)
    };
  }

  async function persist() {
    await fs.mkdir(dataDirectory, { recursive: true });
    const tmpFile = `${storeFile}.${crypto.randomBytes(6).toString('hex')}.tmp`;
    await fs.writeFile(tmpFile, JSON.stringify(state, null, 2), { mode: 0o600 });
    await fs.rename(tmpFile, storeFile);
  }

  function enqueue(operation) {
    const job = writeQueue.then(async () => {
      const result = await operation();
      onChange(cloneState());
      return result;
    });
    writeQueue = job.catch(() => {});
    return job;
  }

  async function legacyHostExists() {
    try {
      await fs.access(legacyHostStateFile);
      return true;
    } catch {
      return false;
    }
  }

  return {
    getState: cloneState,

    async load() {
      try {
        const raw = JSON.parse(await fs.readFile(storeFile, 'utf8'));
        const hosts = Array.isArray(raw.hosts)
          ? raw.hosts.map((entry) => {
              try {
                return normalizeHostEntry(entry);
              } catch {
                return null;
              }
            }).filter(Boolean)
          : [];
        let streamSettings = { ...DEFAULT_STREAM_SETTINGS };
        try {
          streamSettings = validateStreamSettings(raw.streamSettings);
        } catch {
          // Keep safe defaults if persisted streamSettings has an invalid field.
        }
        const deduped = deduplicateHostsByUniqueId(
          hosts,
          typeof raw.recentHostId === 'string' ? raw.recentHostId : null
        );
        state = {
          allowRemoteControl: raw.allowRemoteControl === true,
          migratedFromLegacyHost: raw.migratedFromLegacyHost === true,
          recentHostId: deduped.recentHostId,
          hosts: deduped.hosts,
          streamSettings,
          publicWanConfig: normalizePublicWanConfig(raw.publicWanConfig)
        };
        if (deduped.changed) {
          await persist().catch(() => {});
        }
      } catch (error) {
        if (error.code !== 'ENOENT') {
          console.error('Could not read client store, using defaults:', error.message);
        }
        const upgraded = await legacyHostExists();
        state = {
          allowRemoteControl: upgraded,
          migratedFromLegacyHost: upgraded,
          recentHostId: null,
          hosts: [],
          streamSettings: { ...DEFAULT_STREAM_SETTINGS },
          publicWanConfig: { mode: 'auto', manualHost: '' }
        };
        if (upgraded) {
          await persist().catch(() => {});
        }
      }
      onChange(cloneState());
      return cloneState();
    },

    setAllowRemoteControl(enabled) {
      return enqueue(async () => {
        state = { ...state, allowRemoteControl: Boolean(enabled) };
        await persist();
        return cloneState();
      });
    },

    setPublicWanConfig(patch) {
      return enqueue(async () => {
        const next = normalizePublicWanConfig({ ...state.publicWanConfig, ...(patch || {}) });
        state = { ...state, publicWanConfig: next };
        await persist();
        return cloneState();
      });
    },

    updateStreamSettings(patch) {
      return enqueue(async () => {
        const next = validateStreamSettings(patch, state.streamSettings);
        state = { ...state, streamSettings: next };
        await persist();
        return cloneState();
      });
    },

    upsertHost(rawHost) {
      return enqueue(async () => {
        const { nextState, saved } = applyUpsertHost(state, rawHost);
        state = nextState;
        await persist();
        return { ...saved };
      });
    },

    removeHost(id) {
      return enqueue(async () => {
        state = applyRemoveHost(state, id);
        await persist();
        return cloneState();
      });
    },

    markHostPaired(id, details) {
      return enqueue(async () => {
        const idx = state.hosts.findIndex(h => h.id === id);
        if (idx < 0) throw new Error('找不到需要配对的远程设备。');
        const target = state.hosts[idx];
        const detailUniqueId = typeof details?.uniqueId === 'string' ? details.uniqueId.trim() : '';
        const effectiveUniqueId = detailUniqueId || target.uniqueId;
        const dups = effectiveUniqueId
          ? state.hosts.filter((h, i) => i !== idx && sameUniqueId(h.uniqueId, effectiveUniqueId))
          : [];
        const removedDupIds = new Set(dups.map(d => d.id));
        const dupCert = dups.find(d => d.serverCertPem)?.serverCertPem || '';
        const dupPlatform = dups.find(d => d.platform)?.platform || '';
        const dupName = dups.find(d => d.name && d.name !== d.address)?.name || '';
        const dupPublicHost = dups.find(d => d.publicHost)?.publicHost || '';
        const dupPreferredRoute = dups.find(d => d.preferredRoute && d.preferredRoute !== 'auto')?.preferredRoute || 'auto';
        const dupManualAddress = dups.find(d => d.manualAddress)?.manualAddress || '';
        const dupManualPort = dups.find(d => d.manualPort)?.manualPort || 0;
        const maxConnectedAt = Math.max(
          target.lastConnectedAt || 0,
          ...dups.map(d => d.lastConnectedAt || 0)
        );
        const resolvedName = target.name === target.address
          ? (details.hostname || dupName || target.name)
          : target.name;
        const detailPublicHost = typeof details?.publicHost === 'string' ? details.publicHost.trim() : '';
        const updated = {
          ...target,
          paired: true,
          serverCertPem: details.serverCertPem || target.serverCertPem || dupCert,
          uniqueId: effectiveUniqueId,
          name: resolvedName,
          platform: details.platform || target.platform || dupPlatform,
          httpsPort: details.httpsPort || target.httpsPort,
          publicHost: detailPublicHost || target.publicHost || dupPublicHost || '',
          preferredRoute: (target.preferredRoute && target.preferredRoute !== 'auto') ? target.preferredRoute : dupPreferredRoute,
          manualAddress: target.manualAddress || dupManualAddress || '',
          manualPort: target.manualPort || dupManualPort || 0,
          manual: Boolean(target.manual || dups.some(d => d.manual)),
          lastConnectedAt: maxConnectedAt
        };
        const nextHosts = [];
        for (let i = 0; i < state.hosts.length; i += 1) {
          if (i === idx) {
            nextHosts.push(updated);
          } else if (!removedDupIds.has(state.hosts[i].id)) {
            nextHosts.push(state.hosts[i]);
          }
        }
        const recentHostId = state.recentHostId && removedDupIds.has(state.recentHostId)
          ? updated.id
          : state.recentHostId;
        state = { ...state, hosts: nextHosts, recentHostId };
        await persist();
        return { ...updated };
      });
    },

    markHostUnpaired(id) {
      return enqueue(async () => {
        const idx = state.hosts.findIndex(h => h.id === id);
        if (idx < 0) return cloneState();
        const targetUid = state.hosts[idx].uniqueId;
        const nextHosts = state.hosts.map((h, i) => (
          i === idx || sameUniqueId(h.uniqueId, targetUid)
            ? { ...h, paired: false, serverCertPem: '' }
            : h
        ));
        state = { ...state, hosts: nextHosts };
        await persist();
        return cloneState();
      });
    },

    setHostPreferredRoute(id, preferredRoute) {
      const clean = VALID_PREFERRED_ROUTES.includes(String(preferredRoute || '').toLowerCase())
        ? String(preferredRoute).toLowerCase()
        : 'auto';
      return enqueue(async () => {
        const idx = state.hosts.findIndex(h => h.id === id);
        if (idx < 0) return cloneState();
        const targetUid = state.hosts[idx].uniqueId;
        const nextHosts = state.hosts.map((h, i) => (
          i === idx || (targetUid && sameUniqueId(h.uniqueId, targetUid))
            ? { ...h, preferredRoute: clean }
            : h
        ));
        state = { ...state, hosts: nextHosts };
        await persist();
        return cloneState();
      });
    },

    markRecentHost(id) {
      return enqueue(async () => {
        const nowTs = Date.now();
        const nextHosts = state.hosts.map(h => (h.id === id ? { ...h, lastConnectedAt: nowTs } : h));
        state = { ...state, recentHostId: id, hosts: nextHosts };
        await persist();
        return cloneState();
      });
    }
  };
}

module.exports = {
  DEFAULT_HOST_PORT,
  DEFAULT_STREAM_SETTINGS,
  PRESET_RESOLUTIONS,
  applyRemoveHost,
  applyUpsertHost,
  createClientStore,
  deduplicateHostsByUniqueId,
  isOverlayRoute,
  normalizeHostEntry,
  parseAndValidateResolution,
  parseResolution,
  resolveStreamBitrateKbps,
  validateStreamSettings
};
