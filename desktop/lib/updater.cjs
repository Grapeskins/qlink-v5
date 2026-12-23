const crypto = require('node:crypto');
const fs = require('node:fs');
const fsp = require('node:fs/promises');
const http = require('node:http');
const https = require('node:https');
const os = require('node:os');
const path = require('node:path');
const { spawn } = require('node:child_process');

const { installHotPatchZip } = require('./hot-patch.cjs');

const DEFAULT_MANIFEST_URL = 'https://github.com/Grapeskins/qlink-v5/releases/latest/download/version-windows.json';
const DEFAULT_PATCH_MANIFEST_URL = 'https://github.com/Grapeskins/qlink-v5/releases/download/app-patch-latest/version-app-patch.json';
const MIRROR_PREFIXES = Object.freeze([
  'https://ghfast.top/',
  'https://gh-proxy.com/',
  ''
]);

const SHA256_HEX_RE = /^[0-9a-f]{64}$/i;
const TRUSTED_DOWNLOAD_HOSTS = new Set(['github.com', 'objects.githubusercontent.com']);
const TRUSTED_GITHUB_REPO_PATH_PREFIX = '/Grapeskins/qlink-v5/releases/';
const MAX_MANIFEST_BYTES = 2 * 1024 * 1024;

function isTrustedDownloadUrl(rawUrl) {
  try {
    const parsed = new URL(String(rawUrl || '').trim());
    if (parsed.protocol !== 'https:') return false;
    const host = parsed.hostname.toLowerCase();
    if (!TRUSTED_DOWNLOAD_HOSTS.has(host)) return false;
    if (host === 'github.com') {
      return parsed.pathname.toLowerCase().startsWith(TRUSTED_GITHUB_REPO_PATH_PREFIX.toLowerCase());
    }
    return true;
  } catch {
    return false;
  }
}

function parseSemver(version) {
  const clean = String(version || '').trim().replace(/^v/i, '').split('-')[0];
  const parts = clean.split('.').map(n => Number.parseInt(n, 10));
  if (parts.length === 0 || parts.some(n => !Number.isFinite(n) || n < 0)) return [0, 0, 0];
  while (parts.length < 3) parts.push(0);
  return parts.slice(0, 3);
}

function compareSemver(a, b) {
  const pa = parseSemver(a);
  const pb = parseSemver(b);
  for (let i = 0; i < 3; i += 1) {
    if (pa[i] !== pb[i]) return pa[i] - pb[i];
  }
  return 0;
}

function buildMirrorUrls(rawUrl, prefixes = MIRROR_PREFIXES) {
  const clean = String(rawUrl || '').trim();
  if (!clean) return [];
  if (clean.startsWith('https://github.com/')) {
    return prefixes.map(p => (p ? `${p}${clean}` : clean));
  }
  return [clean];
}

function httpGetBuffer(urlStr, { timeoutMs = 12000, maxRedirects = 5 } = {}) {
  return new Promise((resolve, reject) => {
    const parsed = new URL(urlStr);
    const mod = parsed.protocol === 'https:' ? https : http;
    const req = mod.request(
      {
        hostname: parsed.hostname,
        port: parsed.port || (parsed.protocol === 'https:' ? 443 : 80),
        path: parsed.pathname + parsed.search,
        method: 'GET',
        headers: { 'User-Agent': 'QLink-Desktop-Updater/5.0.0' },
        timeout: timeoutMs
      },
      (res) => {
        const status = res.statusCode || 0;
        if (status >= 300 && status < 400 && res.headers.location && maxRedirects > 0) {
          res.resume();
          const nextUrl = new URL(res.headers.location, urlStr).toString();
          if (parsed.protocol === 'https:' && new URL(nextUrl).protocol !== 'https:') {
            return reject(new Error('Refusing insecure HTTPS to HTTP redirect'));
          }
          return resolve(httpGetBuffer(nextUrl, { timeoutMs, maxRedirects: maxRedirects - 1 }));
        }
        const chunks = [];
        let received = 0;
        res.on('data', (c) => {
          received += c.length;
          if (received > MAX_MANIFEST_BYTES) {
            req.destroy();
            reject(new Error('Manifest response exceeded size limit'));
            return;
          }
          chunks.push(c);
        });
        res.on('end', () => resolve({ status, headers: res.headers, body: Buffer.concat(chunks) }));
      }
    );
    req.on('timeout', () => { req.destroy(); reject(new Error('timeout')); });
    req.on('error', reject);
    req.end();
  });
}

function httpDownloadToFile(urlStr, destPath, { expectedSize = 0, onProgress = () => {}, timeoutMs = 45000, maxRedirects = 5 } = {}) {
  return new Promise((resolve, reject) => {
    const parsed = new URL(urlStr);
    const mod = parsed.protocol === 'https:' ? https : http;
    let ws = null;
    const req = mod.request(
      {
        hostname: parsed.hostname,
        port: parsed.port || (parsed.protocol === 'https:' ? 443 : 80),
        path: parsed.pathname + parsed.search,
        method: 'GET',
        headers: { 'User-Agent': 'QLink-Desktop-Updater/5.0.0' },
        timeout: timeoutMs
      },
      (res) => {
        const status = res.statusCode || 0;
        if (status >= 300 && status < 400 && res.headers.location && maxRedirects > 0) {
          res.resume();
          const nextUrl = new URL(res.headers.location, urlStr).toString();
          if (parsed.protocol === 'https:' && new URL(nextUrl).protocol !== 'https:') {
            return reject(new Error('Refusing insecure HTTPS to HTTP redirect'));
          }
          return resolve(httpDownloadToFile(nextUrl, destPath, { expectedSize, onProgress, timeoutMs, maxRedirects: maxRedirects - 1 }));
        }
        if (status !== 200) {
          res.resume();
          return reject(new Error(`HTTP ${status}`));
        }
        const contentLength = Number(res.headers['content-length'] || 0);
        const total = contentLength > 0 ? contentLength : expectedSize;
        ws = fs.createWriteStream(destPath);
        let downloaded = 0;
        let lastPct = -1;

        res.on('data', (chunk) => {
          downloaded += chunk.length;
          if (total > 0) {
            const pct = Math.min(99, Math.round((downloaded * 100) / total));
            if (pct !== lastPct) {
              lastPct = pct;
              onProgress({ percent: pct, downloadedBytes: downloaded, totalBytes: total });
            }
          }
        });
        ws.on('finish', () => resolve({ size: downloaded }));
        ws.on('error', (err) => { res.destroy(); reject(err); });
        res.on('error', (err) => { ws.destroy(); reject(err); });
        res.pipe(ws);
      }
    );
    req.on('timeout', () => { if (ws) ws.destroy(); req.destroy(); reject(new Error('timeout')); });
    req.on('error', (err) => { if (ws) ws.destroy(); reject(err); });
    req.end();
  });
}

async function sha256File(filePath) {
  const hash = crypto.createHash('sha256');
  await new Promise((resolve, reject) => {
    const rs = fs.createReadStream(filePath);
    rs.on('data', chunk => hash.update(chunk));
    rs.on('end', resolve);
    rs.on('error', reject);
  });
  return hash.digest('hex');
}

async function isValidPeExecutable(filePath, expectedSize = 0) {
  try {
    const st = await fsp.stat(filePath);
    if (!st.isFile() || st.size < 1024) return false;
    if (expectedSize > 0 && st.size !== expectedSize) return false;
    const fh = await fsp.open(filePath, 'r');
    try {
      const header = Buffer.alloc(2);
      const { bytesRead } = await fh.read(header, 0, 2, 0);
      return bytesRead === 2 && header[0] === 0x4d && header[1] === 0x5a; // 'MZ'
    } finally {
      await fh.close();
    }
  } catch {
    return false;
  }
}

async function isValidZipArchive(filePath, expectedSize = 0) {
  try {
    const st = await fsp.stat(filePath);
    if (!st.isFile() || st.size < 22) return false;
    if (expectedSize > 0 && st.size !== expectedSize) return false;
    const fh = await fsp.open(filePath, 'r');
    try {
      const header = Buffer.alloc(4);
      const { bytesRead } = await fh.read(header, 0, 4, 0);
      return bytesRead === 4 && header[0] === 0x50 && header[1] === 0x4b; // 'PK'
    } finally {
      await fh.close();
    }
  } catch {
    return false;
  }
}

function createDesktopUpdater({
  currentVersion = '5.0.0',
  coreVersion = currentVersion,
  manifestUrl = DEFAULT_MANIFEST_URL,
  patchManifestUrl = DEFAULT_PATCH_MANIFEST_URL,
  mirrorPrefixes = MIRROR_PREFIXES,
  updateDir = path.join(os.tmpdir(), 'QLink-Updates'),
  hotPatchBaseDir = undefined,
  fetchBufferFn = httpGetBuffer,
  downloadFileFn = httpDownloadToFile,
  installHotPatchFn = installHotPatchZip,
  relaunchAppFn = () => {},
  launchInstallerFn = (exePath) => {
    const child = process.platform === 'win32'
      ? spawn('cmd.exe', ['/d', '/s', '/c', 'start', '""', exePath], { detached: true, stdio: 'ignore', windowsHide: true })
      : spawn(exePath, [], { detached: true, stdio: 'ignore', windowsHide: false });
    child.on('error', () => {});
    child.unref();
  }
} = {}) {
  let latestManifest = null;

  async function fetchJsonViaMirrors(targetUrl) {
    if (!targetUrl) return null;
    const urls = buildMirrorUrls(targetUrl, mirrorPrefixes);
    for (const url of urls) {
      try {
        const res = await fetchBufferFn(url, { timeoutMs: 10000 });
        if (res.status !== 200) continue;
        return JSON.parse(res.body.toString('utf8'));
      } catch {
        // Try next mirror
      }
    }
    return null;
  }

  async function checkForUpdate() {
    const [fullParsed, patchParsed] = await Promise.all([
      fetchJsonViaMirrors(manifestUrl),
      patchManifestUrl ? fetchJsonViaMirrors(patchManifestUrl) : Promise.resolve(null)
    ]);

    let fullManifest = null;
    if (fullParsed) {
      const entry = fullParsed?.windows && typeof fullParsed.windows === 'object' ? fullParsed.windows : fullParsed;
      if (entry && typeof entry.version === 'string' && typeof entry.downloadUrl === 'string' && entry.downloadUrl.trim()) {
        fullManifest = {
          updateKind: 'full-installer',
          version: entry.version.trim(),
          filename: String(entry.filename || `QLink-${entry.version.trim()}-win-x64-setup.exe`),
          sha256: String(entry.sha256 || '').trim().toLowerCase(),
          size: Number(entry.size || 0),
          downloadUrl: entry.downloadUrl.trim(),
          releaseNotes: String(entry.releaseNotes || fullParsed.releaseNotes || ''),
          updatedAt: String(entry.updatedAt || fullParsed.updatedAt || '')
        };
      }
    }

    let patchManifest = null;
    if (patchParsed && typeof patchParsed.appVersion === 'string' && typeof patchParsed.downloadUrl === 'string' && patchParsed.downloadUrl.trim()) {
      const minCore = String(patchParsed.minCoreVersion || '5.0.0').trim();
      if (compareSemver(coreVersion, minCore) >= 0) {
        patchManifest = {
          updateKind: 'hot-patch',
          version: patchParsed.appVersion.trim(),
          minCoreVersion: minCore,
          filename: String(patchParsed.filename || `QLink-app-patch-${patchParsed.appVersion.trim()}.zip`),
          sha256: String(patchParsed.sha256 || '').trim().toLowerCase(),
          size: Number(patchParsed.size || 0),
          downloadUrl: patchParsed.downloadUrl.trim(),
          releaseNotes: String(patchParsed.releaseNotes || ''),
          updatedAt: String(patchParsed.updatedAt || '')
        };
      }
    }

    let chosen = null;
    if (patchManifest && fullManifest) {
      chosen = compareSemver(patchManifest.version, fullManifest.version) >= 0 ? patchManifest : fullManifest;
    } else {
      chosen = patchManifest || fullManifest;
    }

    if (!chosen) {
      return { ok: false, hasUpdate: false, currentVersion, error: '暂时无法连接更新服务器，请检查网络后重试' };
    }
    latestManifest = chosen;
    const hasUpdate = compareSemver(chosen.version, currentVersion) > 0;
    return {
      ok: true,
      hasUpdate,
      currentVersion,
      ...chosen
    };
  }

  async function downloadAndInstall({ onProgress = () => {} } = {}) {
    if (!latestManifest) {
      const checked = await checkForUpdate();
      if (!checked.ok || !checked.hasUpdate) {
        return { ok: false, error: checked.error || '当前已是最新版本' };
      }
    }
    const manifest = latestManifest;
    if (!isTrustedDownloadUrl(manifest.downloadUrl)) {
      return { ok: false, error: '更新包下载地址不在受信任的官方域名白名单中，已取消更新' };
    }
    if (!SHA256_HEX_RE.test(manifest.sha256 || '')) {
      return { ok: false, error: '更新清单缺少有效的 SHA-256 校验值，已取消更新' };
    }
    await fsp.mkdir(updateDir, { recursive: true });
    let safeName = String(manifest.filename || '').replace(/[^0-9A-Za-z._-]/g, '_');
    if (!safeName || safeName === '.' || safeName === '..') {
      safeName = manifest.updateKind === 'hot-patch' ? 'QLink-app-patch.zip' : 'QLink-setup.exe';
    }
    const targetPath = path.join(updateDir, safeName);
    const tmpPath = `${targetPath}.part`;

    const urls = buildMirrorUrls(manifest.downloadUrl, mirrorPrefixes);
    let downloaded = false;
    for (let i = 0; i < urls.length; i += 1) {
      const sourceLabel = i < urls.length - 1 ? '国内镜像' : '官方源';
      onProgress({ percent: 0, message: `正在通过${sourceLabel}下载更新包...` });
      try {
        await fsp.rm(tmpPath, { force: true }).catch(() => {});
        await downloadFileFn(urls[i], tmpPath, {
          expectedSize: manifest.size,
          onProgress: ({ percent, downloadedBytes, totalBytes }) => {
            onProgress({
              percent,
              downloadedBytes,
              totalBytes,
              message: `正在下载 (${sourceLabel}) ${percent}%`
            });
          }
        });
        const validFile = manifest.updateKind === 'hot-patch'
          ? await isValidZipArchive(tmpPath, manifest.size)
          : await isValidPeExecutable(tmpPath, manifest.size);
        if (validFile) {
          downloaded = true;
          break;
        }
      } catch {
        // Try next mirror
      }
      await fsp.rm(tmpPath, { force: true }).catch(() => {});
    }

    if (!downloaded) {
      return { ok: false, error: '下载更新安装包失败（所有镜像源均不可达），请稍后重试' };
    }

    onProgress({ percent: 100, message: '正在校验安装包 SHA-256 完整性...' });
    if (manifest.sha256) {
      const actualSha = await sha256File(tmpPath);
      if (actualSha.toLowerCase() !== manifest.sha256.toLowerCase()) {
        await fsp.rm(tmpPath, { force: true }).catch(() => {});
        return { ok: false, error: '安装包 SHA-256 校验失败，文件可能已损坏，已取消安装' };
      }
    }

    await fsp.rm(targetPath, { force: true }).catch(() => {});
    await fsp.rename(tmpPath, targetPath);

    if (manifest.updateKind === 'hot-patch') {
      onProgress({ percent: 100, message: '校验通过，正在应用快速热更新并重启...' });
      try {
        await installHotPatchFn({
          zipPath: targetPath,
          version: manifest.version,
          minCoreVersion: manifest.minCoreVersion,
          ...(hotPatchBaseDir ? { baseDir: hotPatchBaseDir } : {})
        });
      } catch (err) {
        return {
          ok: false,
          error: `应用热更新失败：${err?.message || err}`
        };
      }
      setTimeout(() => {
        try { relaunchAppFn(); } catch {}
      }, 300);
      return {
        ok: true,
        updateKind: 'hot-patch',
        version: manifest.version,
        message: '热更新完成，正在重启 QLink...'
      };
    }

    try {
      await launchInstallerFn(targetPath);
    } catch (err) {
      return {
        ok: false,
        installerPath: targetPath,
        error: `安装包已下载到 ${targetPath}，但自动启动失败（${err?.message || err}），请手动双击安装`
      };
    }
    return {
      ok: true,
      updateKind: 'full-installer',
      installerPath: targetPath,
      version: manifest.version,
      message: '校验通过，正在启动安装程序...'
    };
  }

  return {
    checkForUpdate,
    downloadAndInstall,
    getLatestManifest: () => latestManifest
  };
}

module.exports = {
  DEFAULT_MANIFEST_URL,
  DEFAULT_PATCH_MANIFEST_URL,
  MIRROR_PREFIXES,
  buildMirrorUrls,
  compareSemver,
  createDesktopUpdater,
  isTrustedDownloadUrl,
  isValidPeExecutable,
  isValidZipArchive,
  parseSemver,
  sha256File
};
