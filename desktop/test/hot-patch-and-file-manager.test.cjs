const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const fs = require('node:fs');
const fsp = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const test = require('node:test');

const {
  installHotPatchZip,
  markHotPatchFailed,
  resolveStartupEntry
} = require('../lib/hot-patch.cjs');
const { createDesktopUpdater } = require('../lib/updater.cjs');
const {
  downloadRemoteFile,
  listRemoteDirectory,
  uploadDroppedPaths
} = require('../lib/file-transfer-client.cjs');

test('hot-patch install, version gating, and failure rollback', async (t) => {
  const baseDir = await fsp.mkdtemp(path.join(os.tmpdir(), 'qlink-hotpatch-'));
  t.after(() => fsp.rm(baseDir, { recursive: true, force: true }));

  const builtinMain = path.join(baseDir, 'builtin', 'main.cjs');
  await fsp.mkdir(path.dirname(builtinMain), { recursive: true });
  await fsp.writeFile(builtinMain, '// builtin\n');

  // Initially resolves built-in
  let entry = resolveStartupEntry({ coreVersion: '5.0.4', builtinMain, baseDir });
  assert.equal(entry.isHotPatch, false);
  assert.equal(entry.version, '5.0.4');

  // Install a valid hot-patch 5.0.5 requiring minCoreVersion 5.0.4
  const fakeZip = path.join(baseDir, 'patch.zip');
  await fsp.writeFile(fakeZip, 'PK\x03\x04fake');
  const installed = await installHotPatchZip({
    zipPath: fakeZip,
    version: '5.0.5',
    minCoreVersion: '5.0.4',
    baseDir,
    extractFn: async (_zip, destDir) => {
      await fsp.mkdir(path.join(destDir, 'renderer'), { recursive: true });
      await fsp.writeFile(path.join(destDir, 'main.cjs'), '// hotfix 5.0.5\n');
      await fsp.writeFile(path.join(destDir, 'preload.cjs'), '// preload\n');
      await fsp.writeFile(path.join(destDir, 'renderer', 'index.html'), '<html></html>');
      await fsp.writeFile(path.join(destDir, 'renderer', 'app.js'), '// app\n');
    }
  });
  assert.equal(installed.ok, true);

  // Core 5.0.4 loads hot-patch 5.0.5
  entry = resolveStartupEntry({ coreVersion: '5.0.4', builtinMain, baseDir });
  assert.equal(entry.isHotPatch, true);
  assert.equal(entry.version, '5.0.5');

  // Core 5.0.3 is below minCoreVersion -> falls back to built-in
  entry = resolveStartupEntry({ coreVersion: '5.0.3', builtinMain, baseDir });
  assert.equal(entry.isHotPatch, false);

  // Core 5.1.0 is newer than hot-patch -> ignores stale hot-patch
  entry = resolveStartupEntry({ coreVersion: '5.1.0', builtinMain, baseDir });
  assert.equal(entry.isHotPatch, false);

  // Mark 5.0.5 failed -> rolls back cleanly to built-in
  markHotPatchFailed('5.0.5', baseDir);
  entry = resolveStartupEntry({ coreVersion: '5.0.4', builtinMain, baseDir });
  assert.equal(entry.isHotPatch, false);
});

test('updater prefers compatible hot-patch over full installer and verifies ZIP + SHA-256', async (t) => {
  const tmpDir = await fsp.mkdtemp(path.join(os.tmpdir(), 'qlink-upd-patch-'));
  t.after(() => fsp.rm(tmpDir, { recursive: true, force: true }));

  const zipBytes = Buffer.from('PK\x03\x04' + '0'.repeat(64));
  const zipSha = crypto.createHash('sha256').update(zipBytes).digest('hex');

  let installedZip = null;
  let relaunched = false;
  let launchedExe = false;

  const updater = createDesktopUpdater({
    currentVersion: '5.0.4',
    coreVersion: '5.0.4',
    updateDir: tmpDir,
    mirrorPrefixes: [''],
    fetchBufferFn: async (url) => {
      if (url.includes('version-app-patch.json')) {
        return {
          status: 200,
          headers: {},
          body: Buffer.from(JSON.stringify({
            appVersion: '5.0.5',
            minCoreVersion: '5.0.4',
            filename: 'QLink-app-patch-5.0.5.zip',
            sha256: zipSha,
            size: zipBytes.length,
            downloadUrl: 'https://github.com/Grapeskins/qlink-v5/releases/download/app-patch-latest/QLink-app-patch-5.0.5.zip'
          }))
        };
      }
      return { status: 404, headers: {}, body: Buffer.from('') };
    },
    downloadFileFn: async (_url, destPath) => {
      await fsp.writeFile(destPath, zipBytes);
      return { size: zipBytes.length };
    },
    installHotPatchFn: async ({ zipPath, version }) => {
      installedZip = { zipPath, version };
      return { ok: true, version };
    },
    relaunchAppFn: () => { relaunched = true; },
    launchInstallerFn: () => { launchedExe = true; }
  });

  const check = await updater.checkForUpdate();
  assert.equal(check.ok, true);
  assert.equal(check.hasUpdate, true);
  assert.equal(check.updateKind, 'hot-patch');
  assert.equal(check.version, '5.0.5');

  const res = await updater.downloadAndInstall();
  assert.equal(res.ok, true);
  assert.equal(res.updateKind, 'hot-patch');
  assert.equal(installedZip?.version, '5.0.5');
  assert.equal(launchedExe, false);

  await new Promise(r => setTimeout(r, 350));
  assert.equal(relaunched, true);
});

test('file-transfer-client lists remote directories, downloads binary chunks, and negotiates 2 MiB uploads', async (t) => {
  const tmpDir = await fsp.mkdtemp(path.join(os.tmpdir(), 'qlink-fm-'));
  t.after(() => fsp.rm(tmpDir, { recursive: true, force: true }));

  const endpoint = { host: '10.126.126.1', httpsPort: 47984 };
  const identity = { uniqueId: 'test-client' };

  // 1. listRemoteDirectory
  const listRes = await listRemoteDirectory(endpoint, identity, {
    root: 'drive-c',
    remotePath: 'Users',
    requestFn: async ({ path: reqPath }) => {
      assert.match(reqPath, /\/sidelantern\/v1\/files\/list\?root=drive-c&path=Users&offset=0/);
      return {
        httpStatus: 200,
        headers: {},
        body: JSON.stringify({
          entries: [{ name: 'demo.txt', kind: 'file', size: 12, modified_unix_ms: 1, version: 'v1' }],
          next_offset: null,
          truncated: false
        })
      };
    }
  });
  assert.equal(listRes.entries.length, 1);
  assert.equal(listRes.entries[0].name, 'demo.txt');

  // 2. downloadRemoteFile (2 chunks)
  const payload = Buffer.from('Hello QLink Dual-Pane Binary File Transfer!');
  const destFile = path.join(tmpDir, 'downloaded.bin');
  const dlRes = await downloadRemoteFile(endpoint, identity, {
    root: 'drive-c',
    remotePath: 'demo.bin',
    localDestPath: destFile,
    chunkBytes: 1024 * 1024,
    requestFn: async ({ binary }) => {
      assert.equal(binary, true);
      return {
        httpStatus: 200,
        headers: {
          'x-sidelantern-file-size': String(payload.length),
          'x-sidelantern-file-version': 'v1'
        },
        body: payload
      };
    }
  });
  assert.equal(dlRes.ok, true);
  assert.deepEqual(fs.readFileSync(destFile), payload);

  // 3. uploadDroppedPaths auto-negotiates up to 2 MiB chunk size when engine advertises it
  const srcFile = path.join(tmpDir, 'big.bin');
  const bigBuf = Buffer.alloc(128 * 1024, 0x41);
  await fsp.writeFile(srcFile, bigBuf);
  const putSizes = [];
  const upRes = await uploadDroppedPaths(endpoint, identity, [srcFile], {
    requestFn: async ({ method, path: reqPath, body }) => {
      if (method === 'GET' && reqPath === '/sidelantern/v1/files') {
        return {
          httpStatus: 200,
          headers: {},
          body: JSON.stringify({ upload: true, upload_chunk_bytes: 2 * 1024 * 1024 })
        };
      }
      if (method === 'POST' && reqPath === '/sidelantern/v1/files/uploads') {
        return { httpStatus: 201, headers: {}, body: JSON.stringify({ id: 'u1' }) };
      }
      if (method === 'PUT') {
        putSizes.push(body.length);
        return { httpStatus: 200, headers: {}, body: JSON.stringify({ id: 'u1' }) };
      }
      if (method === 'POST' && reqPath.includes('/complete')) {
        return { httpStatus: 200, headers: {}, body: JSON.stringify({ id: 'u1' }) };
      }
      return { httpStatus: 404, headers: {}, body: '{}' };
    }
  });
  assert.equal(upRes.ok, true);
  // Entire 128 KiB file sent in 1 single PUT instead of 3x 48 KiB PUTs!
  assert.deepEqual(putSizes, [128 * 1024]);
});
