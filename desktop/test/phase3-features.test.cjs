const test = require('node:test');
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const fs = require('node:fs');
const fsp = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');

const {
  collectDroppedFiles,
  sanitizeUploadName,
  uploadDroppedPaths
} = require('../lib/file-transfer-client.cjs');
const {
  createClipboardSyncController,
  parseWindowsFileNameW
} = require('../lib/clipboard-sync.cjs');
const {
  buildMagicPacket,
  computeSubnetBroadcast,
  normalizeMac
} = require('../lib/wol.cjs');
const {
  clearCooldownLocks,
  diagnosePowerFailure,
  discoverBemfaDevices,
  executePowerAction
} = require('../lib/power-card.cjs');
const { createPowerStore } = require('../lib/power-store.cjs');
const {
  buildMirrorUrls,
  compareSemver,
  createDesktopUpdater
} = require('../lib/updater.cjs');
const { migrateLegacyQLinkV4 } = require('../lib/legacy-migration.cjs');

test('file-transfer-client collects dropped files and nested directories safely and uploads in chunks', async () => {
  const tmpDir = await fsp.mkdtemp(path.join(os.tmpdir(), 'qlink-ft-'));
  try {
    const fileA = path.join(tmpDir, 'report.txt');
    const subDir = path.join(tmpDir, 'docs');
    const fileB = path.join(subDir, 'notes.md');
    await fsp.mkdir(subDir, { recursive: true });
    await fsp.writeFile(fileA, Buffer.alloc(10000, 0x41));
    await fsp.writeFile(fileB, Buffer.from('hello qlink v5', 'utf8'));

    const collected = await collectDroppedFiles([fileA, subDir, path.join(tmpDir, 'missing.bin')]);
    assert.equal(collected.length, 2);
    assert.equal(collected[0].uploadName, 'report.txt');
    assert.equal(collected[1].uploadName, 'notes.md');
    assert.equal(collected[1].relativeDir, 'docs');
    assert.equal(sanitizeUploadName('bad<>:"/\\|?*name.txt '), 'bad_________name.txt');

    const calls = [];
    const receivedChunks = new Map();
    const fakeRequest = async ({ method, path: reqPath, body }) => {
      calls.push({ method, path: reqPath });
      if (method === 'GET' && reqPath === '/sidelantern/v1/files') {
        return { httpStatus: 200, body: JSON.stringify({ upload: true, upload_chunk_bytes: 4096 }) };
      }
      if (method === 'POST' && reqPath === '/sidelantern/v1/files/uploads') {
        const meta = JSON.parse(body);
        const id = `up_${receivedChunks.size + 1}`;
        receivedChunks.set(id, { meta, chunks: [] });
        return { httpStatus: 201, body: JSON.stringify({ id }) };
      }
      if (method === 'PUT' && reqPath.startsWith('/sidelantern/v1/files/uploads?')) {
        const url = new URL(`https://local${reqPath}`);
        const id = url.searchParams.get('id');
        receivedChunks.get(id).chunks.push(Buffer.from(body));
        return { httpStatus: 200, body: JSON.stringify({ ok: true }) };
      }
      if (method === 'POST' && reqPath.startsWith('/sidelantern/v1/files/uploads/complete?')) {
        return { httpStatus: 200, body: JSON.stringify({ complete: true }) };
      }
      return { httpStatus: 404, body: '{}' };
    };

    const progressEvents = [];
    const result = await uploadDroppedPaths(
      { host: '10.144.0.2', httpsPort: 47984 },
      { uniqueId: 'u1', certPem: 'c', keyPem: 'k' },
      [fileA, subDir],
      { requestFn: fakeRequest, onProgress: (p) => progressEvents.push(p) }
    );

    assert.equal(result.ok, true);
    assert.equal(result.uploaded.length, 2);
    assert.equal(Buffer.concat(receivedChunks.get('up_1').chunks).length, 10000);
    assert.equal(Buffer.concat(receivedChunks.get('up_2').chunks).toString('utf8'), 'hello qlink v5');
    assert.equal(progressEvents[progressEvents.length - 1].percent, 100);
  } finally {
    await fsp.rm(tmpDir, { recursive: true, force: true });
  }
});

test('clipboard-sync handles bidirectional PNG image sync and Windows FileNameW parsing', async () => {
  const samplePaths = parseWindowsFileNameW(Buffer.from('C:\\a.txt\0D:\\b.png\0\0', 'ucs2'));
  assert.deepEqual(samplePaths, ['C:\\a.txt', 'D:\\b.png']);
  assert.deepEqual(parseWindowsFileNameW(Buffer.alloc(0)), []);

  const fakePng = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x01, 0x02]);
  let currentImageBuf = null;
  let writtenImage = null;
  const pushedPayloads = [];

  const mockClipboard = {
    async has() { return false; },
    async readText() { return ''; },
    async writeText() {},
    async readImage() {
      if (!currentImageBuf) return { isEmpty: () => true };
      const buf = currentImageBuf;
      return { isEmpty: () => false, toPNG: () => buf };
    },
    async writeImage(img) {
      writtenImage = img.toPNG();
      currentImageBuf = writtenImage;
    }
  };
  const mockNativeImage = {
    createFromBuffer(buf) {
      return { isEmpty: () => buf.length === 0, toPNG: () => buf };
    }
  };

  let hostRev = 1;
  let hostGetPayload = { revision: 1, kind: 'none', has_text: false };

  const controller = createClipboardSyncController({
    clipboard: mockClipboard,
    nativeImage: mockNativeImage,
    localIntervalMs: 25,
    hostIntervalMs: 25,
    fetchClipboard: async (_ep, _id, opts) => {
      if (opts?.metaOnly) return { httpStatus: 200, data: { revision: hostRev } };
      if (opts?.since === hostRev) return { httpStatus: 304, data: null };
      return { httpStatus: 200, data: hostGetPayload };
    },
    pushClipboard: async (_ep, _id, payload) => {
      pushedPayloads.push(payload);
      hostRev += 1;
      return { httpStatus: 200, data: { revision: hostRev, applied: true } };
    }
  });

  controller.start({ endpoint: { host: '10.144.0.2', httpsPort: 47984 }, identity: { uniqueId: 'u1' } });
  await new Promise(r => setTimeout(r, 60));

  // Local -> Host image push
  currentImageBuf = fakePng;
  await new Promise(r => setTimeout(r, 80));
  assert.equal(pushedPayloads.length, 1);
  assert.equal(pushedPayloads[0].kind, 'image');
  assert.equal(pushedPayloads[0].image_png_base64, fakePng.toString('base64'));

  // Host -> Local image apply
  const remotePng = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x99, 0x88]);
  hostRev += 1;
  hostGetPayload = {
    revision: hostRev,
    kind: 'image',
    has_text: false,
    has_image: true,
    image_base64: remotePng.toString('base64')
  };
  await new Promise(r => setTimeout(r, 90));
  assert.deepEqual(writtenImage, remotePng);

  controller.stop('test_done');
});

test('wol, power-card, and power-store enforce online anti-misclick, cooldown, two-stage force reboot, and secret encryption', async () => {
  assert.equal(normalizeMac('aa-bb-cc-dd-ee-ff'), 'AA:BB:CC:DD:EE:FF');
  assert.equal(computeSubnetBroadcast('192.168.1.42', '255.255.255.0'), '192.168.1.255');
  const pkt = buildMagicPacket('AA:BB:CC:DD:EE:FF');
  assert.equal(pkt.length, 102);
  assert.equal(pkt.subarray(0, 6).equals(Buffer.alloc(6, 0xff)), true);

  clearCooldownLocks();
  const validUid = '0123456789abcdef0123456789abcdef';

  // Online anti-misclick
  const blockedOnline = await executePowerAction({
    deviceId: 'pc1',
    action: 'boot',
    isHostOnline: true,
    powerControl: { bemfa: { enabled: true, uid: validUid, topic: 'pc006' } }
  });
  assert.equal(blockedOnline.ok, false);
  assert.equal(blockedOnline.reason, 'host_online');

  // Force reboot requires explicit confirmation
  const blockedForce = await executePowerAction({
    deviceId: 'pc1',
    action: 'force-reboot',
    allowForce: false
  });
  assert.equal(blockedForce.ok, false);
  assert.equal(blockedForce.reason, 'confirm_required');

  // Bemfa discovery + va/online
  const fakeFetch = async (url, opts) => {
    if (url.includes('/alltopic')) {
      return { status: 200, json: { code: 0, data: [{ topic: 'pc006', name: '主机' }] } };
    }
    if (url.includes('/online')) {
      return { status: 200, json: { code: 0, data: true } };
    }
    if (url.includes('/postJsonMsg') && opts?.method === 'POST') {
      return { status: 200, json: { code: 0 } };
    }
    return { status: 404, json: {} };
  };
  const disc = await discoverBemfaDevices(validUid, { fetchFn: fakeFetch });
  assert.equal(disc.ok, true);
  assert.equal(disc.devices[0].topic, 'pc006');
  assert.equal(disc.devices[0].online, true);

  // Two-stage force reboot (0s wait for unit test speed)
  clearCooldownLocks();
  const stages = [];
  const forceRes = await executePowerAction({
    deviceId: 'pc1',
    action: 'force-reboot',
    allowForce: true,
    forceRebootWaitSec: 0,
    powerControl: { bemfa: { enabled: true, uid: validUid, topic: 'pc006' } },
    onStage: (s) => stages.push(s.stage),
    fetchFn: fakeFetch
  });
  assert.equal(forceRes.ok, true);
  assert.deepEqual(forceRes.stages, ['force_off_sent', 'waited', 'boot_sent']);
  assert.ok(stages.includes('done'));

  // 5s cooldown blocks immediate repeat
  const cooled = await executePowerAction({
    deviceId: 'pc1',
    action: 'force-reboot',
    allowForce: true,
    forceRebootWaitSec: 0,
    powerControl: { bemfa: { enabled: true, uid: validUid, topic: 'pc006' } },
    fetchFn: fakeFetch
  });
  assert.equal(cooled.ok, false);
  assert.equal(cooled.cooldown, true);

  // Diagnostic: ErP power cut
  const erpDiag = diagnosePowerFailure({ cardOnline: false, hostOnline: false, everOnlineWhileHostOn: true });
  assert.equal(erpDiag.code, 'erp_power_cut');

  // Power store encryption at rest + masking
  const tmpDir = await fsp.mkdtemp(path.join(os.tmpdir(), 'qlink-power-'));
  try {
    const fakeSafeStorage = {
      isEncryptionAvailable: () => true,
      encryptString: (s) => Buffer.from(`ENC:${s}`, 'utf8'),
      decryptString: (b) => b.toString('utf8').replace(/^ENC:/, '')
    };
    const store = createPowerStore({ dataDir: tmpDir, safeStorage: fakeSafeStorage });
    const masked = store.saveConfig('host-1', { bemfa: { enabled: true, uid: validUid, topic: 'pc006' } });
    assert.equal(masked.bemfa.uid, undefined);
    assert.equal(masked.bemfa.uidConfigured, true);
    const rawOnDisk = fs.readFileSync(path.join(tmpDir, 'power-configs.json'), 'utf8');
    assert.equal(rawOnDisk.includes(validUid), false);
    assert.equal(store.getDecrypted('host-1').bemfa.uid, validUid);
  } finally {
    await fsp.rm(tmpDir, { recursive: true, force: true });
  }
});

test('desktop updater compares semver, falls back across China mirrors, rejects HTML, verifies SHA-256, and launches installer', async () => {
  assert.ok(compareSemver('5.0.1', '5.0.0') > 0);
  assert.equal(compareSemver('5.0.0', 'v5.0.0'), 0);
  assert.ok(compareSemver('4.9.9', '5.0.0') < 0);

  const urls = buildMirrorUrls('https://github.com/Grapeskins/qlink-v5/releases/latest/download/version-windows.json');
  assert.equal(urls.length, 3);
  assert.ok(urls[0].startsWith('https://ghfast.top/'));
  assert.ok(urls[2].startsWith('https://github.com/'));

  const tmpDir = await fsp.mkdtemp(path.join(os.tmpdir(), 'qlink-upd-'));
  try {
    const fakeExe = Buffer.concat([Buffer.from('MZ'), Buffer.alloc(2048, 0x55)]);
    const expectedSha = crypto.createHash('sha256').update(fakeExe).digest('hex');
    let launchedPath = '';
    let downloadAttempt = 0;

    const updater = createDesktopUpdater({
      currentVersion: '5.0.0',
      updateDir: tmpDir,
      fetchBufferFn: async (url) => {
        if (url.startsWith('https://ghfast.top/')) throw new Error('mirror down');
        return {
          status: 200,
          body: Buffer.from(JSON.stringify({
            platform: 'windows',
            version: '5.1.0',
            filename: 'QLink-5.1.0-win-x64-setup.exe',
            sha256: expectedSha,
            size: fakeExe.length,
            downloadUrl: 'https://github.com/Grapeskins/qlink-v5/releases/download/v5.1.0/QLink-5.1.0-win-x64-setup.exe'
          }))
        };
      },
      downloadFileFn: async (_url, destPath, { onProgress }) => {
        downloadAttempt += 1;
        if (downloadAttempt === 1) {
          // Simulate broken mirror returning an HTML error page
          await fsp.writeFile(destPath, '<html>502 Bad Gateway</html>');
          return { size: 28 };
        }
        onProgress({ percent: 50, downloadedBytes: 1024, totalBytes: fakeExe.length });
        await fsp.writeFile(destPath, fakeExe);
        return { size: fakeExe.length };
      },
      launchInstallerFn: (p) => { launchedPath = p; }
    });

    const checkRes = await updater.checkForUpdate();
    assert.equal(checkRes.ok, true);
    assert.equal(checkRes.hasUpdate, true);
    assert.equal(checkRes.version, '5.1.0');

    const installRes = await updater.downloadAndInstall();
    assert.equal(installRes.ok, true);
    assert.equal(downloadAttempt, 2);
    assert.ok(launchedPath.endsWith('QLink-5.1.0-win-x64-setup.exe'));
  } finally {
    await fsp.rm(tmpDir, { recursive: true, force: true });
  }
});

test('legacy QLink v4 migration imports room, devices, and power config once and skips subsequent runs', async () => {
  const tmpDir = await fsp.mkdtemp(path.join(os.tmpdir(), 'qlink-mig-'));
  try {
    const legacyFile = path.join(tmpDir, 'legacy-config.json');
    const dataDir = path.join(tmpDir, 'v5-data');
    await fsp.writeFile(legacyFile, JSON.stringify({
      networkName: 'my-home-room',
      networkSecret: 'super-secret',
      peers: ['tcp://public.easytier.top:11010'],
      devices: [
        {
          id: 'jarvis',
          name: 'Jarvis',
          ip: '10.144.0.10',
          powerControl: { wol: { enabled: true, mac: 'AA:BB:CC:DD:EE:FF' } }
        }
      ]
    }));

    const importedRooms = [];
    const importedDevices = [];
    const store = createPowerStore({
      dataDir,
      safeStorage: {
        isEncryptionAvailable: () => true,
        encryptString: (s) => Buffer.from(s, 'utf8'),
        decryptString: (b) => b.toString('utf8')
      }
    });

    const first = await migrateLegacyQLinkV4({
      dataDir,
      legacyConfigPath: legacyFile,
      onEasyTierRoom: (r) => importedRooms.push(r),
      onDevice: (d) => importedDevices.push(d),
      powerStore: store
    });
    assert.equal(first.migrated, true);
    assert.equal(importedRooms.length, 1);
    assert.equal(importedRooms[0].networkName, 'my-home-room');
    assert.equal(importedDevices.length, 1);
    assert.equal(importedDevices[0].name, 'Jarvis');
    assert.equal(store.getDecrypted('jarvis').wol.mac, 'AA:BB:CC:DD:EE:FF');

    const second = await migrateLegacyQLinkV4({
      dataDir,
      legacyConfigPath: legacyFile,
      onEasyTierRoom: (r) => importedRooms.push(r),
      onDevice: (d) => importedDevices.push(d),
      powerStore: store
    });
    assert.equal(second.migrated, false);
    assert.equal(second.reason, 'already_migrated');
  } finally {
    await fsp.rm(tmpDir, { recursive: true, force: true });
  }
});

test('installer cleanup-legacy and split release manifests are wired properly', () => {
  const setupCs = fs.readFileSync(path.join(__dirname, '..', 'installer', 'SetupSupport.cs'), 'utf8');
  const nsi = fs.readFileSync(path.join(__dirname, '..', 'installer', 'SideLantern.nsi'), 'utf8');
  const winYml = fs.readFileSync(path.join(__dirname, '..', '..', '.github', 'workflows', 'build-windows-installer.yml'), 'utf8');
  const andYml = fs.readFileSync(path.join(__dirname, '..', '..', '.github', 'workflows', 'build-android-apk.yml'), 'utf8');

  assert.match(setupCs, /case "cleanup-legacy": CleanupLegacyQLinkV4\(\); return 0;/);
  assert.match(setupCs, /legacy-v4-config\.json/);
  assert.match(nsi, /SetupSupport\.exe" cleanup-legacy/);
  assert.match(winYml, /version-windows\.json/);
  assert.doesNotMatch(winYml, /'version\.json'/);
  assert.match(andYml, /version-android\.json/);
  assert.doesNotMatch(andYml, /"version\.json"/);
});

test('Phase 3 review fixes: DIB image clipboard, 48 KiB chunk default, EasyTier room migration, and renderer UI wiring', async () => {
  // 1. Clipboard image push includes valid 32-bit bottom-up BITMAPINFOHEADER DIB for Win32 apps (Paint/WeChat/Office)
  const pngBytes = Buffer.from('89504e470d0a1a0a0000000d49484452', 'hex');
  // 2x2 BGRA bitmap: top row = [B=1,G=2,R=3,A=255]x2, bottom row = [B=9,G=8,R=7,A=255]x2
  const bgra = Buffer.from([
    1, 2, 3, 255, 1, 2, 3, 255,
    9, 8, 7, 255, 9, 8, 7, 255
  ]);
  const pushedPayloads = [];
  let localHasImg = false;
  const fakeClipboard = {
    has: async () => false,
    readText: async () => '',
    writeText: async () => {},
    readImage: async () => (localHasImg
      ? { isEmpty: () => false, toPNG: () => pngBytes, toBitmap: () => bgra, getSize: () => ({ width: 2, height: 2 }) }
      : { isEmpty: () => true }),
    writeImage: async () => {}
  };
  const controller = createClipboardSyncController({
    clipboard: fakeClipboard,
    localIntervalMs: 15,
    hostIntervalMs: 20,
    fetchClipboard: async () => ({ httpStatus: 200, data: { revision: 1, kind: 'none', has_text: false } }),
    pushClipboard: async (_ep, _id, payload) => {
      pushedPayloads.push(payload);
      return { httpStatus: 200, data: { revision: 2, applied: true } };
    }
  });
  controller.start({ endpoint: { host: '10.144.0.1', httpsPort: 47984 }, identity: {} });
  await new Promise(r => setTimeout(r, 40));
  localHasImg = true;
  await new Promise(r => setTimeout(r, 80));
  controller.stop('test');

  assert.equal(pushedPayloads.length, 1);
  assert.equal(pushedPayloads[0].kind, 'image');
  assert.equal(pushedPayloads[0].image_png_base64, pngBytes.toString('base64'));
  assert.ok(typeof pushedPayloads[0].image_dib_base64 === 'string' && pushedPayloads[0].image_dib_base64.length > 0);
  const dib = Buffer.from(pushedPayloads[0].image_dib_base64, 'base64');
  assert.equal(dib.readUInt32LE(0), 40); // biSize
  assert.equal(dib.readInt32LE(4), 2);   // biWidth
  assert.equal(dib.readInt32LE(8), 2);   // biHeight (positive = bottom-up)
  assert.equal(dib.readUInt16LE(14), 32); // biBitCount
  // First row in bottom-up DIB must be the bottom row of top-down BGRA ([9,8,7,255])
  assert.equal(dib[40], 9);
  assert.equal(dib[41], 8);
  assert.equal(dib[42], 7);

  // 2. main.cjs legacy migration uses easytierProvider.importInviteToken (not broken easyTierProvider.setPeers)
  const mainJs = fs.readFileSync(path.join(__dirname, '..', 'main.cjs'), 'utf8');
  assert.doesNotMatch(mainJs, /easyTierProvider\?\.setPeers/);
  assert.match(mainJs, /easytierProvider\?\.importInviteToken/);

  // 3. file-transfer-client default chunk size matches Sunshine host 48 KiB limit
  const ftJs = fs.readFileSync(path.join(__dirname, '..', 'lib', 'file-transfer-client.cjs'), 'utf8');
  assert.match(ftJs, /DEFAULT_CHUNK_BYTES\s*=\s*48\s*\*\s*1024/);

  // 4. Desktop renderer wires updater and remote wake 4-step wizard UI
  const html = fs.readFileSync(path.join(__dirname, '..', 'renderer', 'index.html'), 'utf8');
  const appJs = fs.readFileSync(path.join(__dirname, '..', 'renderer', 'app.js'), 'utf8');
  assert.match(html, /id="check-update-btn"/);
  assert.match(html, /id="install-update-btn"/);
  assert.match(html, /id="power-wake-dialog"/);
  assert.match(appJs, /api\.updaterCheck/);
  assert.match(appJs, /api\.updaterDownloadAndInstall/);
  assert.match(appJs, /action:\s*'boot'/);
  assert.match(appJs, /action:\s*'force-reboot'/);
  assert.match(appJs, /allowForce:\s*true/);
});
