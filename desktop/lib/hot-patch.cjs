const fs = require('node:fs');
const fsp = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const { execFile } = require('node:child_process');
const { promisify } = require('node:util');

const execFileAsync = promisify(execFile);
const ACTIVE_META_FILE = 'active.json';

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

function getHotPatchBaseDir() {
  if (process.env.QLINK_HOTFIX_DIR) {
    return path.resolve(process.env.QLINK_HOTFIX_DIR);
  }
  const base = process.platform === 'win32'
    ? (process.env.LOCALAPPDATA || path.join(os.homedir(), 'AppData', 'Local'))
    : path.join(os.homedir(), '.local', 'share');
  return path.join(base, 'SideLantern', 'app-hotfix');
}

function readMetaSync(baseDir) {
  try {
    const raw = fs.readFileSync(path.join(baseDir, ACTIVE_META_FILE), 'utf8');
    const parsed = JSON.parse(raw);
    return parsed && typeof parsed === 'object' ? parsed : {};
  } catch {
    return {};
  }
}

function isProcessAlive(pid) {
  const num = Number(pid);
  if (!Number.isInteger(num) || num <= 0) return false;
  try {
    process.kill(num, 0);
    return true;
  } catch (err) {
    return err?.code === 'EPERM';
  }
}

function writeMetaSync(baseDir, meta) {
  fs.mkdirSync(baseDir, { recursive: true });
  const target = path.join(baseDir, ACTIVE_META_FILE);
  const tmp = `${target}.${process.pid}.${Date.now()}.tmp`;
  fs.writeFileSync(tmp, JSON.stringify(meta, null, 2) + '\n', 'utf8');
  fs.renameSync(tmp, target);
}

function sanitizeVersionDirName(version) {
  const clean = String(version || '').trim().replace(/[^0-9A-Za-z._-]/g, '_');
  if (!clean || clean === '.' || clean === '..') {
    throw new Error(`无效的热更版本号：${version}`);
  }
  return `v-${clean}`;
}

/**
 * Resolve which main.cjs entry point should be loaded at startup.
 * Automatically ignores stale hotfixes (<= coreVersion), incompatible minCoreVersion,
 * missing entry files, or previously failed hotfix versions.
 */
function isPathInsideDir(parentDir, childPath) {
  const rel = path.relative(path.resolve(parentDir), path.resolve(childPath));
  return Boolean(rel && !rel.startsWith('..') && !path.isAbsolute(rel));
}

function resolveStartupEntry({ coreVersion, builtinMain, baseDir = getHotPatchBaseDir() }) {
  const meta = readMetaSync(baseDir);
  const activeVersion = typeof meta.activeVersion === 'string' ? meta.activeVersion.trim() : '';
  const dirName = typeof meta.dirName === 'string' ? meta.dirName.trim() : '';
  const minCoreVersion = typeof meta.minCoreVersion === 'string' ? meta.minCoreVersion.trim() : '0.0.0';
  const failed = Array.isArray(meta.failedVersions) ? meta.failedVersions : [];

  // If a previous boot started this hot-patch version and that process is no longer alive without confirming ready, auto-rollback!
  if (activeVersion && meta.pendingBootVersion === activeVersion) {
    const pid = Number(meta.pendingBootPid || 0);
    if (pid > 0 && pid !== process.pid && isProcessAlive(pid)) {
      // Another live instance is currently booting this version; do not blacklist it!
      return {
        isHotPatch: false,
        version: coreVersion,
        mainPath: builtinMain,
        appDir: path.dirname(builtinMain)
      };
    }
    markHotPatchFailed(activeVersion, baseDir);
    return {
      isHotPatch: false,
      version: coreVersion,
      mainPath: builtinMain,
      appDir: path.dirname(builtinMain)
    };
  }

  if (
    activeVersion &&
    dirName &&
    !failed.includes(activeVersion) &&
    compareSemver(activeVersion, coreVersion) > 0 &&
    compareSemver(coreVersion, minCoreVersion) >= 0
  ) {
    const candidateDir = path.resolve(baseDir, dirName);
    if (isPathInsideDir(baseDir, candidateDir)) {
      const candidateMain = path.join(candidateDir, 'main.cjs');
      const candidateHtml = path.join(candidateDir, 'renderer', 'index.html');
      if (fs.existsSync(candidateMain) && fs.existsSync(candidateHtml)) {
        return {
          isHotPatch: true,
          version: activeVersion,
          mainPath: candidateMain,
          appDir: candidateDir
        };
      }
    }
  }

  return {
    isHotPatch: false,
    version: coreVersion,
    mainPath: builtinMain,
    appDir: path.dirname(builtinMain)
  };
}

function beginHotPatchBoot(version, baseDir = getHotPatchBaseDir()) {
  try {
    const meta = readMetaSync(baseDir);
    writeMetaSync(baseDir, { ...meta, pendingBootVersion: String(version || ''), pendingBootPid: process.pid });
  } catch {
    // Best-effort boot guard.
  }
}

function confirmHotPatchBoot(version, baseDir = getHotPatchBaseDir()) {
  try {
    const meta = readMetaSync(baseDir);
    if (meta.pendingBootVersion && (!version || meta.pendingBootVersion === String(version))) {
      writeMetaSync(baseDir, { ...meta, pendingBootVersion: '', pendingBootPid: 0 });
    }
  } catch {
    // Best-effort boot confirmation.
  }
}

function markHotPatchFailed(version, baseDir = getHotPatchBaseDir()) {
  try {
    const meta = readMetaSync(baseDir);
    const failed = new Set(Array.isArray(meta.failedVersions) ? meta.failedVersions : []);
    if (version) failed.add(String(version));
    writeMetaSync(baseDir, {
      ...meta,
      activeVersion: '',
      dirName: '',
      pendingBootVersion: '',
      pendingBootPid: 0,
      failedVersions: [...failed]
    });
  } catch {
    // Best-effort rollback marker.
  }
}

async function defaultExtractZip(zipPath, destDir) {
  await fsp.mkdir(destDir, { recursive: true });
  if (process.platform === 'win32') {
    const psScript = [
      'Add-Type -AssemblyName System.IO.Compression.FileSystem;',
      '$zip = [System.IO.Compression.ZipFile]::OpenRead($env:QLINK_ZIP_PATH);',
      'try {',
      '  $root = [System.IO.Path]::GetFullPath($env:QLINK_DEST_DIR).TrimEnd("\\") + "\\";',
      '  foreach ($e in $zip.Entries) {',
      '    $dest = [System.IO.Path]::GetFullPath((Join-Path $root $e.FullName));',
      '    if (-not $dest.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase)) { throw "Zip-Slip entry rejected: $($e.FullName)"; }',
      '    if ($e.FullName.EndsWith("/") -or $e.FullName.EndsWith("\\")) { New-Item -ItemType Directory -Path $dest -Force | Out-Null; continue; }',
      '    New-Item -ItemType Directory -Path ([System.IO.Path]::GetDirectoryName($dest)) -Force | Out-Null;',
      '    [System.IO.Compression.ZipFileExtensions]::ExtractToFile($e, $dest, $true);',
      '  }',
      '} finally { $zip.Dispose(); }'
    ].join(' ');
    await execFileAsync(
      'powershell.exe',
      ['-NoProfile', '-NonInteractive', '-Command', psScript],
      {
        windowsHide: true,
        timeout: 60000,
        env: { ...process.env, QLINK_ZIP_PATH: zipPath, QLINK_DEST_DIR: destDir }
      }
    );
    return;
  }
  const { stdout: entryList } = await execFileAsync('unzip', ['-Z1', zipPath], { timeout: 15000 });
  for (const line of String(entryList || '').split(/\r?\n/)) {
    const trimmed = line.trim();
    if (!trimmed) continue;
    if (path.isAbsolute(trimmed) || trimmed.startsWith('/') || trimmed.split(/[\\/]/).includes('..')) {
      throw new Error(`Zip-Slip entry rejected: ${trimmed}`);
    }
  }
  await execFileAsync('unzip', ['-oq', zipPath, '-d', destDir], { timeout: 60000 });
}

async function installHotPatchZip({
  zipPath,
  version,
  minCoreVersion = '5.0.0',
  baseDir = getHotPatchBaseDir(),
  extractFn = defaultExtractZip
}) {
  const cleanVer = String(version || '').trim().replace(/^v/i, '');
  if (!cleanVer) throw new Error('热更新包缺少有效版本号');
  const dirName = `${sanitizeVersionDirName(cleanVer)}-${Date.now()}`;
  const stagingDir = path.join(baseDir, `staging-${dirName}`);
  const finalDir = path.join(baseDir, dirName);

  await fsp.mkdir(baseDir, { recursive: true });
  try {
    await extractFn(zipPath, stagingDir);

    // Support both flat zip (main.cjs at root) and single-folder zip (desktop/main.cjs)
    let sourceRoot = stagingDir;
    if (!fs.existsSync(path.join(sourceRoot, 'main.cjs')) && fs.existsSync(path.join(sourceRoot, 'desktop', 'main.cjs'))) {
      sourceRoot = path.join(sourceRoot, 'desktop');
    }

    const requiredFiles = [
      path.join(sourceRoot, 'main.cjs'),
      path.join(sourceRoot, 'preload.cjs'),
      path.join(sourceRoot, 'renderer', 'index.html'),
      path.join(sourceRoot, 'renderer', 'app.js')
    ];
    for (const reqFile of requiredFiles) {
      if (!fs.existsSync(reqFile)) {
        throw new Error(`热更新包不完整，缺少 ${path.relative(sourceRoot, reqFile)}`);
      }
    }

    await fsp.rm(finalDir, { recursive: true, force: true }).catch(() => {});
    if (sourceRoot === stagingDir) {
      await fsp.rename(stagingDir, finalDir);
    } else {
      await fsp.rename(sourceRoot, finalDir);
      await fsp.rm(stagingDir, { recursive: true, force: true }).catch(() => {});
    }

    const prevMeta = readMetaSync(baseDir);
    const failed = (Array.isArray(prevMeta.failedVersions) ? prevMeta.failedVersions : [])
      .filter(v => v !== cleanVer);
    writeMetaSync(baseDir, {
      activeVersion: cleanVer,
      minCoreVersion: String(minCoreVersion || '5.0.0').trim(),
      dirName,
      installedAt: new Date().toISOString(),
      failedVersions: failed
    });

    // Best-effort prune old hotfix directories (keep current + 1 previous)
    try {
      const entries = await fsp.readdir(baseDir, { withFileTypes: true });
      const oldDirs = entries
        .filter(e => e.isDirectory() && e.name.startsWith('v-') && e.name !== dirName)
        .map(e => e.name)
        .sort((a, b) => compareSemver(b.slice(2), a.slice(2)));
      for (const stale of oldDirs.slice(1)) {
        await fsp.rm(path.join(baseDir, stale), { recursive: true, force: true }).catch(() => {});
      }
    } catch {
      // Ignore cleanup errors.
    }

    return { ok: true, version: cleanVer, appDir: finalDir };
  } catch (err) {
    await fsp.rm(stagingDir, { recursive: true, force: true }).catch(() => {});
    throw err;
  }
}

module.exports = {
  ACTIVE_META_FILE,
  beginHotPatchBoot,
  compareSemver,
  confirmHotPatchBoot,
  getHotPatchBaseDir,
  installHotPatchZip,
  markHotPatchFailed,
  parseSemver,
  resolveStartupEntry
};
