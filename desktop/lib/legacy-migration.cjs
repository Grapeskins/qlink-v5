const fs = require('node:fs');
const path = require('node:path');

const MARKER_FILENAME = 'legacy-v4-migrated.json';
const DEFAULT_FALLBACK_PEERS = Object.freeze(['tcp://easytier.weiai.org.cn:11010']);
const DEAD_PEER_HOSTS = new Set(['public.easytier.cn']);

function filterReachableLegacyPeers(rawList) {
  const out = [];
  const seen = new Set();
  for (const item of rawList || []) {
    const clean = String(item || '').trim();
    if (!clean || seen.has(clean)) continue;
    try {
      const parsed = new URL(clean);
      if (DEAD_PEER_HOSTS.has(parsed.hostname.toLowerCase())) continue;
    } catch {
      continue;
    }
    seen.add(clean);
    out.push(clean);
  }
  return out;
}

function readJsonSafe(filePath) {
  try {
    if (!filePath || !fs.existsSync(filePath)) return null;
    const raw = fs.readFileSync(filePath, 'utf8');
    const parsed = JSON.parse(raw);
    return parsed && typeof parsed === 'object' ? parsed : null;
  } catch {
    return null;
  }
}

/**
 * One-shot automatic migration from legacy QLink v4.0 (`%APPDATA%\QLink\config.json` or
 * `%ProgramData%\QLink\legacy-v4-config.json`) into QLink v5.0 stores:
 * - EasyTier room name / room secret / custom peers
 * - Saved remote devices
 * - Bemfa ESP8266 power card & WoL configs (protected via powerStore DPAPI)
 */
async function migrateLegacyQLinkV4({
  dataDir,
  legacyConfigPath = process.env.APPDATA ? path.join(process.env.APPDATA, 'QLink', 'config.json') : '',
  backupConfigPath = process.env.ProgramData ? path.join(process.env.ProgramData, 'QLink', 'legacy-v4-config.json') : '',
  onEasyTierRoom = null,
  onDevice = null,
  powerStore = null,
  onLog = () => {}
} = {}) {
  if (!dataDir) return { migrated: false, reason: 'missing_data_dir' };
  const markerPath = path.join(dataDir, MARKER_FILENAME);
  if (fs.existsSync(markerPath)) {
    return { migrated: false, reason: 'already_migrated' };
  }

  const sourcePath = (legacyConfigPath && fs.existsSync(legacyConfigPath))
    ? legacyConfigPath
    : (backupConfigPath && fs.existsSync(backupConfigPath) ? backupConfigPath : '');
  if (!sourcePath) {
    return { migrated: false, reason: 'no_legacy_config' };
  }

  const legacy = readJsonSafe(sourcePath);
  if (!legacy) {
    return { migrated: false, reason: 'invalid_legacy_json' };
  }

  const summary = {
    sourcePath,
    migratedAt: new Date().toISOString(),
    easyTierRoom: false,
    devicesImported: 0,
    powerConfigsImported: 0
  };

  // 1. Migrate EasyTier room name / secret / peers (v4 stores peers in `publicPeers`)
  const roomName = String(legacy.networkName || legacy.roomName || legacy.easytier?.networkName || '').trim();
  const roomSecret = String(legacy.networkSecret || legacy.roomSecret || legacy.easytier?.networkSecret || '').trim();
  const rawLegacyPeers = Array.isArray(legacy.publicPeers)
    ? legacy.publicPeers
    : (Array.isArray(legacy.peers)
      ? legacy.peers
      : (Array.isArray(legacy.easytier?.peers)
        ? legacy.easytier.peers
        : (Array.isArray(legacy.customPeers) ? legacy.customPeers : [])));
  const legacyPeers = filterReachableLegacyPeers(rawLegacyPeers);
  const effectivePeers = legacyPeers.length > 0 ? legacyPeers : [...DEFAULT_FALLBACK_PEERS];
  if ((roomName || roomSecret || legacyPeers.length > 0) && typeof onEasyTierRoom === 'function') {
    try {
      await onEasyTierRoom({ networkName: roomName, networkSecret: roomSecret, peers: effectivePeers });
      summary.easyTierRoom = true;
    } catch (err) {
      onLog(`legacy migration EasyTier import warning: ${err?.message || err}`);
    }
  }

  // 2. Migrate saved remote devices & per-device power controls (v4 stores devices in `savedDevices`)
  const devices = Array.isArray(legacy.savedDevices)
    ? legacy.savedDevices
    : (Array.isArray(legacy.devices)
      ? legacy.devices
      : (Array.isArray(legacy.hosts) ? legacy.hosts : []));
  for (const dev of devices) {
    if (!dev || typeof dev !== 'object') continue;
    const lanFallback = Array.isArray(dev.lanIps) && dev.lanIps.length > 0 ? dev.lanIps[0] : '';
    const hostAddress = String(
      dev.virtualIp || dev.ip || dev.address || dev.easytierIp || dev.publicHost || lanFallback || ''
    ).trim();
    const hostName = String(dev.name || dev.hostname || hostAddress).trim();
    const hostId = String(dev.id || dev.uniqueId || hostAddress || hostName).trim();
    if (hostAddress && typeof onDevice === 'function') {
      try {
        await onDevice({
          id: hostId,
          name: hostName,
          address: hostAddress,
          httpPort: Number(dev.httpPort || dev.port || 47989)
        });
        summary.devicesImported += 1;
      } catch (err) {
        onLog(`legacy migration device import warning (${hostName}): ${err?.message || err}`);
      }
    }
    const powerCfg = dev.powerControl || dev.power || null;
    if (powerCfg && typeof powerCfg === 'object' && powerStore && typeof powerStore.saveConfig === 'function') {
      try {
        powerStore.saveConfig(hostId, powerCfg);
        summary.powerConfigsImported += 1;
      } catch (err) {
        onLog(`legacy migration power config warning (${hostName}): ${err?.message || err}`);
      }
    }
  }

  // 3. Migrate top-level Bemfa/WoL power control if present
  const rootPower = legacy.powerControl || (legacy.bemfa || legacy.wol ? { bemfa: legacy.bemfa, wol: legacy.wol } : null);
  if (rootPower && typeof rootPower === 'object' && powerStore && typeof powerStore.saveConfig === 'function') {
    try {
      powerStore.saveConfig('default', rootPower);
      summary.powerConfigsImported += 1;
    } catch (err) {
      onLog(`legacy migration root power config warning: ${err?.message || err}`);
    }
  }

  fs.mkdirSync(dataDir, { recursive: true });
  fs.writeFileSync(markerPath, JSON.stringify(summary, null, 2) + '\n', 'utf8');
  onLog(`legacy QLink v4 migration complete: devices=${summary.devicesImported}, power=${summary.powerConfigsImported}`);
  return { migrated: true, summary };
}

module.exports = {
  MARKER_FILENAME,
  migrateLegacyQLinkV4
};
