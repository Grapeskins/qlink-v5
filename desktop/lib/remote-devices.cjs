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

/**
 * Merges saved/manual/paired remote hosts, LAN-discovered mDNS hosts, and Tailscale peers
 * into a unified, deduplicated list for the Remote Devices view.
 */
function mergeRemoteDevices({
  savedHosts = [],
  lanHosts = [],
  tailscalePeers = [],
  tailscaleEnabled = false,
  localAddresses = [],
  localPort = DEFAULT_PORT
} = {}) {
  const selfIps = new Set(localAddresses.map(ip => String(ip || '').toLowerCase()).filter(Boolean));
  const byKey = new Map();
  const ordered = [];

  const addOrMerge = (key, entry) => {
    const existing = byKey.get(key);
    if (!existing) {
      byKey.set(key, entry);
      ordered.push(entry);
      return;
    }
    existing.online = existing.online || entry.online;
    existing.paired = existing.paired || entry.paired;
    existing.manual = existing.manual || entry.manual;
    if (!existing.platform && entry.platform) existing.platform = entry.platform;
    if (!existing.uniqueId && entry.uniqueId) existing.uniqueId = entry.uniqueId;
    if (!existing.dnsName && entry.dnsName) existing.dnsName = entry.dnsName;
    if (entry.sideLanternHost) existing.sideLanternHost = true;
    if (entry.route === 'lan' && existing.route === 'manual') existing.route = 'lan';
    if (entry.route === 'tailscale' && existing.route === 'manual') existing.route = 'tailscale';
    if (existing.route !== 'lan') {
      if (!existing.connectionMode && entry.connectionMode) existing.connectionMode = entry.connectionMode;
      if (existing.connectionMode === 'direct' && !existing.directIpFamily && entry.directIpFamily) {
        existing.directIpFamily = entry.directIpFamily;
      }
    }
    if (entry.lastConnectedAt > existing.lastConnectedAt) existing.lastConnectedAt = entry.lastConnectedAt;
  };

  // 1. Saved / paired / manual hosts (preserve canonical ID and paired status)
  for (const host of savedHosts) {
    const port = Number(host.port || DEFAULT_PORT);
    const key = `${String(host.address || '').toLowerCase()}:${port}`;
    addOrMerge(key, {
      id: host.id,
      name: host.name || host.address,
      address: host.address,
      port,
      httpsPort: Number(host.httpsPort || port - 5),
      route: host.route || 'manual',
      platform: normalizePlatform(host.platform),
      uniqueId: host.uniqueId || '',
      paired: Boolean(host.paired),
      manual: Boolean(host.manual),
      online: host.route === 'manual' ? true : false,
      sideLanternHost: false,
      connectionMode: '',
      directIpFamily: '',
      dnsName: '',
      lastConnectedAt: Number(host.lastConnectedAt || 0)
    });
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
      platform: normalizePlatform(host.txt?.platform),
      uniqueId: host.txt?.uniqueid || '',
      paired: false,
      manual: false,
      online: true,
      sideLanternHost: true,
      connectionMode: '',
      directIpFamily: '',
      dnsName: '',
      lastConnectedAt: 0
    });
  }

  // 3. Tailscale peers (show SideLantern hosts and any saved peer; keep all desktop/server peers accessible)
  if (tailscaleEnabled) {
    for (const peer of tailscalePeers) {
      if (!peer || !peer.ip) continue;
      const ipLower = peer.ip.toLowerCase();
      if (selfIps.has(ipLower)) continue;
      const peerPort = Number.isInteger(peer.basePort) && peer.basePort >= 1029 && peer.basePort <= 65514
        ? peer.basePort
        : DEFAULT_PORT;
      const key = `${ipLower}:${peerPort}`;
      const alreadySaved = byKey.has(key);
      // Include SideLantern hosts and desktop OS peers (or any peer the user previously saved)
      const osNorm = normalizePlatform(peer.os);
      const isDesktopPeer = osNorm === 'macos' || osNorm === 'windows' || osNorm === 'linux';
      if (!peer.sideLanternHost && !alreadySaved && !isDesktopPeer) continue;

      const connectionMode = typeof peer.connectionMode === 'string' ? peer.connectionMode : '';
      addOrMerge(key, {
        id: `ts:${peer.ip}:${peerPort}`,
        name: cleanPeerName(peer.hostname || peer.dnsName || peer.ip),
        address: peer.ip,
        port: peerPort,
        httpsPort: peerPort - 5,
        route: 'tailscale',
        platform: osNorm,
        uniqueId: '',
        paired: false,
        manual: false,
        online: Boolean(peer.online),
        sideLanternHost: Boolean(peer.sideLanternHost),
        connectionMode,
        directIpFamily: connectionMode === 'direct' ? normalizeDirectIpFamily(peer.directIpFamily) : '',
        dnsName: peer.dnsName || '',
        lastConnectedAt: 0
      });
    }
  }

  // Sort: online first, paired first, SideLantern hosts first, recent first, then name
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
  cleanPeerName
};
