const fs = require('node:fs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');

const DPAPI_PREFIX = 'dpapi:';

function dpapiProtect(plainText, { safeStorage } = {}) {
  const value = String(plainText || '');
  if (!value) return '';
  if (safeStorage && typeof safeStorage.isEncryptionAvailable === 'function' && safeStorage.isEncryptionAvailable()) {
    return DPAPI_PREFIX + safeStorage.encryptString(value).toString('base64');
  }
  if (process.platform === 'win32') {
    try {
      const b64 = Buffer.from(value, 'utf8').toString('base64');
      const ps = `Add-Type -AssemblyName System.Security; $b=[Convert]::FromBase64String('${b64}'); $e=[System.Security.Cryptography.ProtectedData]::Protect($b,$null,[System.Security.Cryptography.DataProtectionScope]::CurrentUser); [Convert]::ToBase64String($e)`;
      const out = execFileSync(
        'powershell.exe',
        ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-Command', ps],
        { windowsHide: true, timeout: 5000, encoding: 'utf8' }
      ).trim();
      if (out) return DPAPI_PREFIX + out;
    } catch {
      // Fallback below if DPAPI unavailable in headless CI
    }
  }
  return value;
}

function dpapiUnprotect(storedText, { safeStorage } = {}) {
  const raw = String(storedText || '');
  if (!raw) return '';
  if (!raw.startsWith(DPAPI_PREFIX)) return raw;
  const payload = raw.slice(DPAPI_PREFIX.length);
  if (safeStorage && typeof safeStorage.isEncryptionAvailable === 'function' && safeStorage.isEncryptionAvailable()) {
    try {
      return safeStorage.decryptString(Buffer.from(payload, 'base64'));
    } catch {
      // Try Windows PowerShell DPAPI fallback below
    }
  }
  if (process.platform === 'win32') {
    try {
      const ps = `Add-Type -AssemblyName System.Security; $b=[Convert]::FromBase64String('${payload}'); $d=[System.Security.Cryptography.ProtectedData]::Unprotect($b,$null,[System.Security.Cryptography.DataProtectionScope]::CurrentUser); [Text.Encoding]::UTF8.GetString($d)`;
      return execFileSync(
        'powershell.exe',
        ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-Command', ps],
        { windowsHide: true, timeout: 5000, encoding: 'utf8' }
      ).trim();
    } catch {
      return '';
    }
  }
  return '';
}

function createPowerStore({ dataDir, safeStorage = null } = {}) {
  const storePath = path.join(dataDir, 'power-configs.json');
  let cache = {};

  function load() {
    try {
      if (!fs.existsSync(storePath)) {
        cache = {};
        return cache;
      }
      const parsed = JSON.parse(fs.readFileSync(storePath, 'utf8'));
      cache = (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) ? parsed : {};
    } catch {
      cache = {};
    }
    return cache;
  }

  function persist() {
    fs.mkdirSync(path.dirname(storePath), { recursive: true });
    const tmpPath = `${storePath}.tmp`;
    fs.writeFileSync(tmpPath, JSON.stringify(cache, null, 2) + '\n', 'utf8');
    fs.renameSync(tmpPath, storePath);
  }

  function decryptConfig(entry) {
    if (!entry || typeof entry !== 'object') return null;
    const copy = structuredClone(entry);
    if (copy.bemfa && typeof copy.bemfa.uid === 'string') {
      copy.bemfa.uid = dpapiUnprotect(copy.bemfa.uid, { safeStorage });
    }
    return copy;
  }

  function maskConfig(entry) {
    const dec = decryptConfig(entry);
    if (!dec) return null;
    if (dec.bemfa && dec.bemfa.uid) {
      dec.bemfa.uidConfigured = true;
      dec.bemfa.uidMasked = `${dec.bemfa.uid.slice(0, 4)}****${dec.bemfa.uid.slice(-4)}`;
      delete dec.bemfa.uid;
    }
    return dec;
  }

  load();

  return {
    getAllMasked() {
      const out = {};
      for (const [hostId, cfg] of Object.entries(cache)) {
        out[hostId] = maskConfig(cfg);
      }
      return out;
    },

    getDecrypted(hostId) {
      return decryptConfig(cache[String(hostId || '')]);
    },

    saveConfig(hostId, config) {
      const key = String(hostId || '').trim();
      if (!key) throw new Error('缺少设备 ID');
      const existing = decryptConfig(cache[key]) || {};
      const next = structuredClone(config || {});
      if (next.bemfa) {
        const rawUid = typeof next.bemfa.uid === 'string' && next.bemfa.uid.trim()
          ? next.bemfa.uid.trim()
          : (existing.bemfa?.uid || '');
        next.bemfa.uid = rawUid ? dpapiProtect(rawUid, { safeStorage }) : '';
        delete next.bemfa.uidConfigured;
        delete next.bemfa.uidMasked;
      }
      cache[key] = next;
      persist();
      return maskConfig(next);
    },

    removeConfig(hostId) {
      const key = String(hostId || '').trim();
      if (key && Object.prototype.hasOwnProperty.call(cache, key)) {
        delete cache[key];
        persist();
      }
    }
  };
}

module.exports = {
  DPAPI_PREFIX,
  createPowerStore,
  dpapiProtect,
  dpapiUnprotect
};
