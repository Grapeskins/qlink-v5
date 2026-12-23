'use strict';

const { probeTcpPort } = require('./public-wan.cjs');

const CANDIDATE_EASYTIER_PEERS = Object.freeze([
  'tcp://easytier.weiai.org.cn:11010',
  'tcp://et.gbc.moe:11011',
  'tcp://public.easytier.top:11010',
  'tcp://public.easytier.net:11010',
  'tcp://et.ie12.com:11010',
  'tcp://et.sumnight.top:11010',
  'tcp://et1.fuis.top:11010',
  'tcp://et.01130328.xyz:11010'
]);

function parsePeerHostPort(peerUrl) {
  try {
    const u = new URL(String(peerUrl || '').trim());
    const port = Number(u.port);
    if (!u.hostname || !Number.isInteger(port) || port < 1 || port > 65535) return null;
    const protocol = u.protocol.replace(':', '').toLowerCase();
    return { url: String(peerUrl).trim(), protocol, host: u.hostname, port };
  } catch {
    return null;
  }
}

/**
 * Concurrently probes candidate EasyTier public relay nodes and returns the fastest stable ones.
 * - UDP nodes are preserved without TCP mis-probing.
 * - TCP nodes are probed twice (1500ms default) to filter out flapping/timeout nodes.
 */
async function probeBestEasyTierPeers({
  candidates = CANDIDATE_EASYTIER_PEERS,
  extraPeers = [],
  maxCount = 2,
  timeoutMs = 1500,
  probeFn = probeTcpPort
} = {}) {
  const unique = [];
  const seen = new Set();
  for (const raw of [...extraPeers, ...candidates]) {
    const parsed = parsePeerHostPort(raw);
    if (!parsed || seen.has(parsed.url)) continue;
    seen.add(parsed.url);
    unique.push(parsed);
  }

  const results = await Promise.all(
    unique.map(async (item) => {
      if (item.protocol === 'udp') {
        return { ...item, reachable: true, skippedProbe: true, rttMs: 0, stable: true };
      }
      const first = await probeFn(item.host, item.port, timeoutMs);
      if (!first?.reachable) {
        return { ...item, reachable: false, stable: false, rttMs: 0 };
      }
      const second = await probeFn(item.host, item.port, timeoutMs);
      if (!second?.reachable) {
        return { ...item, reachable: false, stable: false, rttMs: Number(first?.rttMs || 0) };
      }
      const avgRtt = Math.round((Number(first?.rttMs || 0) + Number(second?.rttMs || 0)) / 2);
      return { ...item, reachable: true, stable: true, rttMs: avgRtt };
    })
  );

  const reachableTcp = results
    .filter((r) => r.reachable && !r.skippedProbe)
    .sort((a, b) => a.rttMs - b.rttMs);
  const preservedUdp = results.filter((r) => r.skippedProbe).map((r) => r.url);

  const bestPeers = [
    ...reachableTcp.slice(0, Math.max(1, maxCount)).map((r) => r.url),
    ...preservedUdp
  ].slice(0, Math.max(1, maxCount + preservedUdp.length));

  return {
    bestPeers,
    allResults: results
  };
}

module.exports = {
  CANDIDATE_EASYTIER_PEERS,
  parsePeerHostPort,
  probeBestEasyTierPeers
};
