const { arbitrateRoute, ROUTE_MESH_DIRECT } = require('./network-router.cjs');

const DEFAULT_PORT = 47989;

function normalizePlatform(raw) {
  const lower = String(raw || '').trim().toLowerCase();
  if (!lower) return '';
  if (lower.includes('darwin') || lower.includes('mac')) return 'macos';
  if (lower.includes('win')) return 'windows';
  if (lower.includes('linux')) return 'linux';
  if (lower.includes('ios')) return 'ios';
  if (lower.includes('android')) return 'android';
  return lower;
}

function cleanPeerName(hostname) {
  return String(hostname || '')
    .replace(/-(?:sl-server|sl-desktop)$/i, '')
    .trim() || String(hostname || '');
}

function normalizeDirectIpFamily(raw) {
  if (typeof raw !== 'string') return '';
  const lower = raw.trim().toLowerCase();
  return lower === 'ipv4' || lower === 'ipv6' ? lower : '';
}

function isOverlayRoute(route) {
  const normalized = String(route || '').trim().toLowerCase();
  return normalized === 'tailscale' ||
    normalized === 'remote' ||
    normalized === 'overlay' ||
    normalized.startsWith('mesh:');
}

function routeForProvider(providerId) {
  return providerId === 'tailscale' ? 'tailscale' : 'remote';
}

function peerDeviceId(providerId, ip, port) {
  if (providerId === 'tailscale') return `ts:${ip}:${port}`;
  return `mesh:${providerId}:${ip}:${port}`;
}

/**
 * Merges saved/manual/paired remote hosts, LAN-discovered mDNS hosts, and mesh provider peers
 * into a unified, deduplicated list for the Remote Devices view.
 *
 * Deduplicates across LAN and multiple providers by `uniqueId` when available, falling back to
 * `${address}:${port}`, and arbitrates routes with priority: LAN > Mesh Direct > Mesh Relay > Manual.
 */
function mergeRemoteDevices({
  savedHosts = [],
  lanHosts = [],
  providerPeers = null,
  tailscalePeers = [],
  tailscaleEnabled = false,
  publicProbes = {},
  localAddresses = [],
  localPort = DEFAULT_PORT
} = {}) {
  const selfIps = new Set(localAddresses.map((ip) => String(ip || '').toLowerCase()).filter(Boolean));
  const byAddrKey = new Map();
  const byUniqueId = new Map();
  const ordered = [];

  const indexEntry = (entry, addrKey) => {
    if (addrKey) byAddrKey.set(addrKey, entry);
    if (entry.uniqueId) {
      byUniqueId.set(entry.uniqueId.toLowerCase(), entry);
    }
  };

  const findExisting = (addrKey, uniqueId) => {
    if (uniqueId) {
      const byUid = byUniqueId.get(uniqueId.toLowerCase());
      if (byUid) return byUid;
    }
    if (addrKey) {
      return byAddrKey.get(addrKey) || null;
    }
    return null;
  };

  const registerOverlayCandidate = (entry, candidate) => {
    if (!candidate) return;
    if (!entry._overlayCandidates) entry._overlayCandidates = [];
    const existingIdx = entry._overlayCandidates.findIndex(
      (c) => c.providerId === candidate.providerId && c.address.toLowerCase() === candidate.address.toLowerCase() && c.port === candidate.port
    );
    if (existingIdx >= 0) {
      entry._overlayCandidates[existingIdx] = { ...entry._overlayCandidates[existingIdx], ...candidate };
    } else {
      entry._overlayCandidates.push(candidate);
    }
  };

  const buildAvailableRoutes = (entry) => {
    const routes = [];
    if (entry._lanReachable && entry._lanEndpoint) {
      routes.push({
        key: 'lan',
        address: entry._lanEndpoint.address,
        port: entry._lanEndpoint.port,
        httpsPort: entry._lanEndpoint.httpsPort,
        rttMs: 0,
        connectionMode: 'direct'
      });
    }
    if (entry._wanEndpoint && entry._wanEndpoint.address && entry._wanEndpoint.reachable) {
      routes.push({
        key: 'wan',
        address: entry._wanEndpoint.address,
        port: entry._wanEndpoint.port,
        httpsPort: entry._wanEndpoint.httpsPort,
        rttMs: Number.isFinite(entry._wanEndpoint.rttMs) && entry._wanEndpoint.rttMs > 0 ? Math.round(entry._wanEndpoint.rttMs) : 0,
        reachable: true,
        connectionMode: 'direct'
      });
    }
    const candidates = entry._overlayCandidates || [];
    const et = candidates.find(c => c.providerId === 'easytier') || candidates[0];
    if (et) {
      routes.push({
        key: 'easytier',
        providerId: et.providerId,
        address: et.address,
        port: et.port,
        httpsPort: et.httpsPort,
        rttMs: Number.isFinite(et.rttMs) && et.rttMs > 0 ? Math.round(et.rttMs) : 0,
        connectionMode: et.connectionMode || ''
      });
    }
    if (entry._manualEndpoint && entry._manualEndpoint.address) {
      routes.push({
        key: 'manual',
        address: entry._manualEndpoint.address,
        port: entry._manualEndpoint.port,
        httpsPort: entry._manualEndpoint.httpsPort,
        rttMs: 0,
        connectionMode: ''
      });
    }
    return routes;
  };

  const applyBestRoute = (entry) => {
    const candidates = entry._overlayCandidates || [];
    const pref = entry.preferredRoute || 'auto';

    // Explicit manual route preference (falls back to auto if unavailable)
    if (pref === 'lan' && entry._lanReachable && entry._lanEndpoint) {
      entry.route = 'lan';
      entry.providerId = '';
      entry.connectionMode = '';
      entry.directIpFamily = '';
      entry.rttMs = 0;
      entry.address = entry._lanEndpoint.address;
      entry.port = entry._lanEndpoint.port;
      entry.httpsPort = entry._lanEndpoint.httpsPort;
      entry.online = true;
      return;
    }
    if (pref === 'wan' && entry._wanEndpoint?.address && entry._wanEndpoint?.reachable) {
      entry.route = 'wan';
      entry.providerId = '';
      entry.connectionMode = 'direct';
      entry.directIpFamily = 'ipv4';
      entry.rttMs = Number.isFinite(entry._wanEndpoint.rttMs) && entry._wanEndpoint.rttMs > 0 ? Math.round(entry._wanEndpoint.rttMs) : 0;
      entry.address = entry._wanEndpoint.address;
      entry.port = entry._wanEndpoint.port;
      entry.httpsPort = entry._wanEndpoint.httpsPort;
      entry.online = true;
      return;
    }
    if (pref === 'easytier' && candidates.length > 0) {
      const et = candidates.find(c => c.providerId === 'easytier') || candidates[0];
      entry.route = routeForProvider(et.providerId);
      entry.providerId = et.providerId;
      entry.address = et.address;
      entry.port = et.port;
      entry.httpsPort = et.httpsPort;
      entry.connectionMode = et.connectionMode || '';
      entry.directIpFamily = entry.connectionMode === 'direct' ? normalizeDirectIpFamily(et.directIpFamily) : '';
      entry.rttMs = Number.isFinite(et.rttMs) && et.rttMs > 0 ? Math.round(et.rttMs) : 0;
      if (et.dnsName) entry.dnsName = et.dnsName;
      entry.online = true;
      return;
    }
    if (pref === 'manual' && entry._manualEndpoint?.address) {
      entry.route = 'manual';
      entry.providerId = '';
      entry.connectionMode = '';
      entry.directIpFamily = '';
      entry.rttMs = 0;
      entry.address = entry._manualEndpoint.address;
      entry.port = entry._manualEndpoint.port;
      entry.httpsPort = entry._manualEndpoint.httpsPort;
      entry.online = true;
      return;
    }

    if (entry._lanReachable) {
      entry.route = 'lan';
      entry.providerId = '';
      entry.connectionMode = '';
      entry.directIpFamily = '';
      entry.rttMs = 0;
      if (entry._lanEndpoint) {
        entry.address = entry._lanEndpoint.address;
        entry.port = entry._lanEndpoint.port;
        entry.httpsPort = entry._lanEndpoint.httpsPort;
      }
      return;
    }

    // Smart auto-selection: prefer verified direct Public IPv4 (bare UDP, zero EasyTier proxy/relay overhead)
    if (entry._wanEndpoint?.reachable && entry._wanEndpoint.address) {
      entry.route = 'wan';
      entry.providerId = '';
      entry.connectionMode = 'direct';
      entry.directIpFamily = 'ipv4';
      entry.rttMs = Number.isFinite(entry._wanEndpoint.rttMs) && entry._wanEndpoint.rttMs > 0 ? Math.round(entry._wanEndpoint.rttMs) : 0;
      entry.address = entry._wanEndpoint.address;
      entry.port = entry._wanEndpoint.port;
      entry.httpsPort = entry._wanEndpoint.httpsPort;
      entry.online = true;
      return;
    }

    if (candidates.length > 0) {
      const decision = arbitrateRoute({
        lanReachable: false,
        candidates,
        wanReachable: false,
        lastProviderId: entry.providerId || ''
      });
      if (decision.candidate) {
        const winner = decision.candidate;
        entry.route = routeForProvider(winner.providerId);
        entry.providerId = winner.providerId;
        entry.address = winner.address;
        entry.port = winner.port;
        entry.httpsPort = winner.httpsPort;
        entry.connectionMode = decision.route === ROUTE_MESH_DIRECT ? 'direct' : (winner.connectionMode || '');
        entry.directIpFamily = entry.connectionMode === 'direct' ? normalizeDirectIpFamily(winner.directIpFamily) : '';
        entry.rttMs = Number.isFinite(winner.rttMs) && winner.rttMs > 0 ? Math.round(winner.rttMs) : 0;
        if (winner.dnsName) entry.dnsName = winner.dnsName;
        entry.online = true;
      }
    }
  };

  const addOrMerge = (addrKey, entry, overlayCandidate = null, isSavedHost = false) => {
    const existing = findExisting(addrKey, entry.uniqueId);
    if (!existing) {
      if (entry.route === 'lan' && entry.online) {
        entry._lanReachable = true;
        entry._lanEndpoint = { address: entry.address, port: entry.port, httpsPort: entry.httpsPort };
      }
      if (overlayCandidate) {
        registerOverlayCandidate(entry, overlayCandidate);
      }
      indexEntry(entry, addrKey);
      ordered.push(entry);
      return;
    }

    if (isSavedHost) {
      // When savedHosts contains legacy duplicates sharing the same uniqueId, keep the winning
      // saved entry's endpoint tuple (id/address/port/httpsPort/route/providerId/online) coherent
      // instead of producing hybrid mismatched endpoints; live LAN/overlay steps 2 & 3 will set
      // online: true and the active endpoint when actually reachable.
      if (!existing.paired && entry.paired) {
        const existingHadRawIpName = existing.name === existing.address;
        existing.id = entry.id;
        existing.address = entry.address;
        existing.port = entry.port;
        existing.httpsPort = entry.httpsPort;
        existing.route = entry.route;
        existing.providerId = entry.providerId;
        existing.online = entry.online;
        if (existingHadRawIpName && entry.name && entry.name !== entry.address) {
          existing.name = entry.name;
        }
      } else if (existing.name === existing.address && entry.name && entry.name !== entry.address) {
        existing.name = entry.name;
      }
      existing.paired = existing.paired || entry.paired;
      existing.manual = existing.manual || entry.manual;
      if (!existing.platform && entry.platform) existing.platform = entry.platform;
      if (!existing.uniqueId && entry.uniqueId) {
        existing.uniqueId = entry.uniqueId;
      }
      if ((!existing.preferredRoute || existing.preferredRoute === 'auto') && entry.preferredRoute && entry.preferredRoute !== 'auto') {
        existing.preferredRoute = entry.preferredRoute;
      }
      if (!existing.publicHost && entry.publicHost) {
        existing.publicHost = entry.publicHost;
      }
      if ((!existing._wanEndpoint || !existing._wanEndpoint.reachable) && entry._wanEndpoint?.address) {
        existing._wanEndpoint = entry._wanEndpoint;
      }
      if (!existing.dnsName && entry.dnsName) existing.dnsName = entry.dnsName;
      if (entry.lastConnectedAt > existing.lastConnectedAt) existing.lastConnectedAt = entry.lastConnectedAt;
      indexEntry(existing, addrKey);
      return;
    }
    existing.online = existing.online || entry.online;
    existing.paired = existing.paired || entry.paired;
    existing.manual = existing.manual || entry.manual;
    if (!existing.platform && entry.platform) existing.platform = entry.platform;
    if (!existing.uniqueId && entry.uniqueId) {
      existing.uniqueId = entry.uniqueId;
    }
    if (!existing.dnsName && entry.dnsName) existing.dnsName = entry.dnsName;
    if (entry.sideLanternHost) existing.sideLanternHost = true;
    if (entry.route === 'lan' && entry.online) {
      existing._lanReachable = true;
      existing._lanEndpoint = { address: entry.address, port: entry.port, httpsPort: entry.httpsPort };
    }
    if (overlayCandidate) {
      registerOverlayCandidate(existing, overlayCandidate);
    } else if (entry.route === 'lan' && existing.route === 'manual') {
      existing.route = 'lan';
    } else if (isOverlayRoute(entry.route) && existing.route === 'manual') {
      existing.route = entry.route;
      if (entry.providerId) existing.providerId = entry.providerId;
    }
    if (existing.route !== 'lan' && !overlayCandidate) {
      if (!existing.connectionMode && entry.connectionMode) existing.connectionMode = entry.connectionMode;
      if (existing.connectionMode === 'direct' && !existing.directIpFamily && entry.directIpFamily) {
        existing.directIpFamily = entry.directIpFamily;
      }
    }
    if (entry.lastConnectedAt > existing.lastConnectedAt) existing.lastConnectedAt = entry.lastConnectedAt;
    indexEntry(existing, addrKey);
    applyBestRoute(existing);
  };

  // 1. Saved / paired / manual hosts (preserve canonical ID and paired status)
  for (const host of savedHosts) {
    const port = Number(host.port || DEFAULT_PORT);
    const key = `${String(host.address || '').toLowerCase()}:${port}`;
    const route = host.route || 'manual';
    const providerId = typeof host.providerId === 'string' && host.providerId
      ? host.providerId
      : (route === 'tailscale' ? 'tailscale' : '');
    const probe = publicProbes[host.id] || (host.publicHost ? publicProbes[host.publicHost] : null) || null;
    const wanAddress = String(host.publicHost || probe?.address || '').trim();
    const probeMatches = Boolean(probe && (!host.publicHost || !probe.address || probe.address === host.publicHost));
    const wanEndpoint = wanAddress
      ? {
          address: wanAddress,
          port,
          httpsPort: Number(host.httpsPort || port - 5),
          reachable: Boolean(probeMatches && probe.reachable),
          rttMs: probeMatches ? Number(probe.rttMs || 0) : 0
        }
      : null;
    addOrMerge(key, {
      id: host.id,
      name: host.name || host.address,
      address: host.address,
      port,
      httpsPort: Number(host.httpsPort || port - 5),
      route,
      providerId,
      preferredRoute: host.preferredRoute || 'auto',
      publicHost: wanAddress,
      _wanEndpoint: wanEndpoint,
      _manualEndpoint: host.manualAddress
        ? {
            address: host.manualAddress,
            port: Number(host.manualPort || port),
            httpsPort: Number(host.manualPort || port) - 5
          }
        : (host.manual || route === 'manual'
            ? { address: host.address, port, httpsPort: Number(host.httpsPort || port - 5) }
            : null),
      platform: normalizePlatform(host.platform),
      uniqueId: typeof host.uniqueId === 'string' ? host.uniqueId.trim() : '',
      paired: Boolean(host.paired),
      manual: Boolean(host.manual),
      online: route === 'manual' ? true : Boolean(host.online),
      hostReady: typeof host.hostReady === 'boolean' ? host.hostReady : undefined,
      sideLanternHost: false,
      connectionMode: '',
      directIpFamily: '',
      rttMs: 0,
      dnsName: '',
      lastConnectedAt: Number(host.lastConnectedAt || 0)
    }, null, true);
  }

  // 2. LAN mDNS discovered hosts (skip local machine's own port)
  for (const host of lanHosts) {
    const ipLower = String(host.address || '').toLowerCase();
    const port = Number(host.port || DEFAULT_PORT);
    if (selfIps.has(ipLower) && port === localPort) continue;
    const key = `${ipLower}:${port}`;
    addOrMerge(key, {
      id: host.id || `lan:${host.address}:${port}`,
      name: host.name || host.hostname || host.address,
      address: host.address,
      port,
      httpsPort: port - 5,
      route: 'lan',
      providerId: '',
      platform: normalizePlatform(host.txt?.platform),
      uniqueId: typeof host.txt?.uniqueid === 'string' ? host.txt.uniqueid.trim() : '',
      paired: false,
      manual: false,
      online: true,
      sideLanternHost: true,
      connectionMode: '',
      directIpFamily: '',
      rttMs: 0,
      dnsName: '',
      lastConnectedAt: 0
    });
  }

  // 3. Mesh provider peers (supports multi-provider array or legacy tailscalePeers/tailscaleEnabled)
  const groups = Array.isArray(providerPeers)
    ? providerPeers
    : [{
        providerId: 'tailscale',
        enabled: Boolean(tailscaleEnabled),
        relayPreferenceRank: 100,
        peers: tailscalePeers
      }];

  for (const group of groups) {
    if (!group || !group.enabled) continue;
    const providerId = String(group.providerId || 'tailscale');
    const relayPreferenceRank = Number.isFinite(group.relayPreferenceRank) ? group.relayPreferenceRank : 0;
    const peers = Array.isArray(group.peers) ? group.peers : [];

    for (const peer of peers) {
      if (!peer || !peer.ip) continue;
      const ipLower = peer.ip.toLowerCase();
      if (selfIps.has(ipLower)) continue;
      const peerPort = Number.isInteger(peer.basePort) && peer.basePort >= 1029 && peer.basePort <= 65514
        ? peer.basePort
        : DEFAULT_PORT;
      const key = `${ipLower}:${peerPort}`;
      const peerUniqueId = typeof peer.uniqueId === 'string' ? peer.uniqueId.trim() : '';
      const alreadySaved = Boolean(findExisting(key, peerUniqueId));
      const osNorm = normalizePlatform(peer.os);
      const isDesktopPeer = osNorm === 'macos' || osNorm === 'windows' || osNorm === 'linux';
      const isEasyTierMember = providerId === 'easytier' && Boolean(peer.online);
      if (!peer.sideLanternHost && !alreadySaved && !isDesktopPeer && !isEasyTierMember) continue;

      const connectionMode = typeof peer.connectionMode === 'string' ? peer.connectionMode : '';
      const directIpFamily = connectionMode === 'direct' ? normalizeDirectIpFamily(peer.directIpFamily) : '';
      const rttMs = Number.isFinite(peer.rttMs) && peer.rttMs > 0 ? Math.round(peer.rttMs) : 0;
      const candidate = {
        providerId,
        address: peer.ip,
        port: peerPort,
        httpsPort: peerPort - 5,
        online: Boolean(peer.online),
        connectionMode,
        directIpFamily,
        dnsName: peer.dnsName || '',
        rttMs,
        relayPreferenceRank
      };

      addOrMerge(key, {
        id: peerDeviceId(providerId, peer.ip, peerPort),
        name: cleanPeerName(peer.hostname || peer.dnsName || peer.ip),
        address: peer.ip,
        port: peerPort,
        httpsPort: peerPort - 5,
        route: routeForProvider(providerId),
        providerId,
        platform: osNorm,
        uniqueId: peerUniqueId,
        paired: false,
        manual: false,
        online: Boolean(peer.online),
        sideLanternHost: Boolean(peer.sideLanternHost),
        connectionMode,
        directIpFamily,
        rttMs,
        dnsName: peer.dnsName || '',
        lastConnectedAt: 0
      }, candidate);
    }
  }

  // Finalize availableRoutes and strip internal arbitration scratch fields before returning
  for (const entry of ordered) {
    applyBestRoute(entry);
    entry.preferredRoute = entry.preferredRoute || 'auto';
    entry.availableRoutes = buildAvailableRoutes(entry);
    delete entry._overlayCandidates;
    delete entry._lanReachable;
    delete entry._lanEndpoint;
    delete entry._wanEndpoint;
    delete entry._manualEndpoint;
  }

  // Sort: online first, paired first, recent first, SideLantern hosts first, then name
  ordered.sort((a, b) => {
    if (a.online !== b.online) return a.online ? -1 : 1;
    if (a.paired !== b.paired) return a.paired ? -1 : 1;
    if (a.lastConnectedAt !== b.lastConnectedAt) return b.lastConnectedAt - a.lastConnectedAt;
    if (a.sideLanternHost !== b.sideLanternHost) return a.sideLanternHost ? -1 : 1;
    return a.name.localeCompare(b.name);
  });

  return ordered;
}

module.exports = {
  mergeRemoteDevices,
  normalizePlatform,
  cleanPeerName,
  isOverlayRoute
};
