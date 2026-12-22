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
    return { url: String(peerUrl).trim(), host: u.hostname, port };
  } catch {
    return null;
  }
}

/**
 * Concurrently probes candidate EasyTier public relay nodes and returns the fastest reachable ones.
 */
async function probeBestEasyTierPeers({
  candidates = CANDIDATE_EASYTIER_PEERS,
  extraPeers = [],
  maxCount = 2,
  timeoutMs = 2000,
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
      const res = await probeFn(item.host, item.port, timeoutMs);
      return { ...item, reachable: Boolean(res?.reachable), rttMs: Number(res?.rttMs || 0) };
    })
  );

  const reachable = results
    .filter(r => r.reachable)
    .sort((a, b) => a.rttMs - b.rttMs);

  return {
    bestPeers: reachable.slice(0, Math.max(1, maxCount)).map(r => r.url),
    allResults: results
  };
}

module.exports = {
  CANDIDATE_EASYTIER_PEERS,
  parsePeerHostPort,
  probeBestEasyTierPeers
};
