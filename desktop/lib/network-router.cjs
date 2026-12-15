/**
 * Provider-agnostic NetworkRouter coordinating registered MeshProviders,
 * route arbitration (LAN > Mesh Direct > Mesh Relay > WAN > Offline),
 * and target/hosting lifecycle across providers.
 */

const ROUTE_NONE = 'none';
const ROUTE_LAN = 'lan';
const ROUTE_MESH_DIRECT = 'mesh_direct';
const ROUTE_MESH_RELAY = 'mesh_relay';
const ROUTE_WAN = 'wan';

function normalizeConnectionMode(raw) {
  const mode = typeof raw === 'string' ? raw.trim().toLowerCase() : '';
  if (mode === 'direct' || mode === 'relay' || mode === 'idle') return mode;
  return 'unknown';
}

/**
 * Pure route arbitration across LAN, multiple mesh provider candidates, and WAN.
 * Priority: LAN > Mesh Direct (lowest positive RTT -> sticky -> order) >
 *           Mesh Relay (highest relayPreferenceRank -> sticky -> order) > WAN > None.
 */
function arbitrateRoute({
  lanReachable = false,
  candidates = [],
  wanReachable = false,
  lastProviderId = ''
} = {}) {
  if (lanReachable) {
    return {
      route: ROUTE_LAN,
      providerId: '',
      connectionMode: '',
      candidate: null
    };
  }

  const onlineCandidates = Array.isArray(candidates)
    ? candidates.filter((item) => item && item.online !== false && item.providerId)
    : [];

  if (onlineCandidates.length > 0) {
    const directCandidates = onlineCandidates.filter(
      (item) => normalizeConnectionMode(item.connectionMode) === 'direct'
    );

    if (directCandidates.length > 0) {
      const sorted = directCandidates
        .map((item, index) => ({ item, index }))
        .sort((a, b) => {
          const rttA = Number.isFinite(a.item.rttMs) && a.item.rttMs > 0 ? a.item.rttMs : Infinity;
          const rttB = Number.isFinite(b.item.rttMs) && b.item.rttMs > 0 ? b.item.rttMs : Infinity;
          if (rttA !== rttB) return rttA - rttB;
          const stickyA = lastProviderId && a.item.providerId === lastProviderId ? 0 : 1;
          const stickyB = lastProviderId && b.item.providerId === lastProviderId ? 0 : 1;
          if (stickyA !== stickyB) return stickyA - stickyB;
          return a.index - b.index;
        });
      const winner = sorted[0].item;
      return {
        route: ROUTE_MESH_DIRECT,
        providerId: winner.providerId,
        connectionMode: 'direct',
        candidate: winner
      };
    }

    const sortedRelay = onlineCandidates
      .map((item, index) => ({ item, index }))
      .sort((a, b) => {
        const rankA = Number.isFinite(a.item.relayPreferenceRank) ? a.item.relayPreferenceRank : 0;
        const rankB = Number.isFinite(b.item.relayPreferenceRank) ? b.item.relayPreferenceRank : 0;
        if (rankA !== rankB) return rankB - rankA;
        const stickyA = lastProviderId && a.item.providerId === lastProviderId ? 0 : 1;
        const stickyB = lastProviderId && b.item.providerId === lastProviderId ? 0 : 1;
        if (stickyA !== stickyB) return stickyA - stickyB;
        return a.index - b.index;
      });
    const winner = sortedRelay[0].item;
    return {
      route: ROUTE_MESH_RELAY,
      providerId: winner.providerId,
      connectionMode: normalizeConnectionMode(winner.connectionMode),
      candidate: winner
    };
  }

  if (wanReachable) {
    return {
      route: ROUTE_WAN,
      providerId: '',
      connectionMode: '',
      candidate: null
    };
  }

  return {
    route: ROUTE_NONE,
    providerId: '',
    connectionMode: '',
    candidate: null
  };
}

function createNetworkRouter({ providers = [], onChange = () => {} } = {}) {
  const providerMap = new Map();
  let activeTarget = null;

  function registerProvider(provider) {
    if (!provider || typeof provider.id !== 'string' || !provider.id.trim()) {
      throw new Error('MeshProvider must have a non-empty string id.');
    }
    providerMap.set(provider.id, provider);
    return provider;
  }

  for (const provider of providers) {
    registerProvider(provider);
  }

  function listProviders() {
    return [...providerMap.values()];
  }

  function getProvider(providerId) {
    if (!providerId) return listProviders()[0] || null;
    return providerMap.get(providerId) || null;
  }

  function resolveProviderForAddress(address) {
    for (const provider of providerMap.values()) {
      if (typeof provider.matchesAddress === 'function' && provider.matchesAddress(address)) {
        return provider;
      }
    }
    return null;
  }

  function getProviderPeerGroups() {
    return listProviders().map((provider) => {
      const state = provider.getState();
      return {
        providerId: provider.id,
        enabled: Boolean(state.enabled && state.phase === 'running'),
        phase: state.phase,
        selfIp: state.selfIp || state.ip || '',
        relayPreferenceRank: Number.isFinite(provider.relayPreferenceRank) ? provider.relayPreferenceRank : 0,
        peers: Array.isArray(state.peers) ? state.peers : []
      };
    });
  }

  function getOverlayEndpoints() {
    const endpoints = [];
    for (const provider of providerMap.values()) {
      if (typeof provider.getOverlayEndpoint === 'function') {
        const ep = provider.getOverlayEndpoint();
        if (ep && ep.ip) {
          endpoints.push(ep);
        }
      }
    }
    return endpoints;
  }

  function getRemoteAccessPayload() {
    const overlays = getOverlayEndpoints();
    const ts = overlays.find((ep) => ep.provider === 'tailscale');
    return {
      tailscaleIp: ts ? ts.ip : '',
      magicDns: ts ? (ts.dnsName || '') : '',
      overlays
    };
  }

  function getState() {
    return {
      providers: listProviders().map((provider) => provider.getState()),
      activeTarget: activeTarget ? { ...activeTarget } : null
    };
  }

  async function load() {
    for (const provider of providerMap.values()) {
      if (typeof provider.load === 'function') {
        await provider.load();
      }
    }
  }

  async function setHosting(enabled, basePort) {
    for (const provider of providerMap.values()) {
      if (typeof provider.setHosting === 'function') {
        await provider.setHosting(enabled, basePort).catch(() => {});
      }
    }
  }

  async function refreshPeers(providerId) {
    const targets = providerId ? [getProvider(providerId)].filter(Boolean) : listProviders();
    const results = [];
    for (const provider of targets) {
      if (provider.getState().phase === 'running' && typeof provider.refreshPeers === 'function') {
        const peers = await provider.refreshPeers().catch(() => []);
        results.push(...(Array.isArray(peers) ? peers : []));
      }
    }
    return results;
  }

  function warmupPeers(providerId, targetIps) {
    const provider = getProvider(providerId);
    if (!provider || provider.getState().phase !== 'running') return false;
    if (typeof provider.warmupPeers !== 'function') return false;
    return Boolean(provider.warmupPeers(targetIps));
  }

  async function waitForDirect(providerId, targetIp, timeoutMs) {
    const provider = getProvider(providerId);
    if (!provider || typeof provider.waitForDirect !== 'function') {
      return { targetIp, connectionMode: '', relay: '', directIpFamily: '' };
    }
    return provider.waitForDirect(targetIp, timeoutMs);
  }

  async function probeHost(providerId, params) {
    const provider = getProvider(providerId);
    if (!provider || typeof provider.probeHost !== 'function') {
      return { ok: false, error: '找不到指定的远程网络提供方。' };
    }
    return provider.probeHost(params);
  }

  async function selectTarget(providerId, params) {
    const provider = getProvider(providerId);
    if (!provider || typeof provider.selectTarget !== 'function') {
      throw new Error(`找不到远程网络提供方：${providerId || 'default'}`);
    }
    if (activeTarget && activeTarget.providerId !== provider.id) {
      const prevProvider = getProvider(activeTarget.providerId);
      if (prevProvider && typeof prevProvider.clearTarget === 'function') {
        await prevProvider.clearTarget().catch(() => {});
      }
      activeTarget = null;
    }
    const result = await provider.selectTarget(params);
    activeTarget = {
      providerId: provider.id,
      targetIp: params?.targetIp || '',
      basePort: params?.basePort || 47989,
      localPorts: result?.localPorts || null
    };
    onChange(getState());
    return {
      ...result,
      providerId: provider.id
    };
  }

  async function setTargetRtspKey(riKeyHex, providerId) {
    const targetProviderId = providerId || activeTarget?.providerId;
    const provider = getProvider(targetProviderId);
    if (!provider || typeof provider.setTargetRtspKey !== 'function') {
      return;
    }
    return provider.setTargetRtspKey(riKeyHex);
  }

  async function clearTarget(providerId) {
    const targetProviderId = providerId || activeTarget?.providerId;
    if (!targetProviderId) return;
    const provider = getProvider(targetProviderId);
    if (activeTarget && activeTarget.providerId === targetProviderId) {
      activeTarget = null;
    }
    if (provider && typeof provider.clearTarget === 'function') {
      await provider.clearTarget().catch(() => {});
    }
    onChange(getState());
  }

  async function teardown() {
    activeTarget = null;
    for (const provider of providerMap.values()) {
      if (typeof provider.teardown === 'function') {
        await provider.teardown().catch(() => {});
      }
    }
  }

  return {
    registerProvider,
    listProviders,
    getProvider,
    resolveProviderForAddress,
    getProviderPeerGroups,
    getOverlayEndpoints,
    getRemoteAccessPayload,
    getState,
    load,
    setHosting,
    refreshPeers,
    warmupPeers,
    waitForDirect,
    probeHost,
    selectTarget,
    setTargetRtspKey,
    clearTarget,
    teardown
  };
}

module.exports = {
  ROUTE_NONE,
  ROUTE_LAN,
  ROUTE_MESH_DIRECT,
  ROUTE_MESH_RELAY,
  ROUTE_WAN,
  arbitrateRoute,
  createNetworkRouter
};
