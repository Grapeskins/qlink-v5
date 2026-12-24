'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const { createNetworkRouter } = require('../lib/network-router.cjs');
const { waitForEngine } = require('../lib/engine.cjs');
const { createHostController } = require('../lib/host-controller.cjs');
const { classifyRemoteError, formatRemoteError } = require('../lib/remote-error.cjs');
const { resolvePacketSize } = require('../lib/player-controller.cjs');
const { extractControlServices } = require('../lib/upnp.cjs');
const { verifyPublicWan } = require('../lib/public-wan.cjs');
const { isTrustedDownloadUrl } = require('../lib/updater.cjs');
const { beginHotPatchBoot, resolveStartupEntry } = require('../lib/hot-patch.cjs');

test('OverlayLeaseManager: background probe cannot preempt active stream lease and clearTarget only fires at zero', async () => {
  const calls = [];
  const provider = {
    id: 'easytier',
    getState: () => ({ phase: 'running', enabled: true, peers: [] }),
    selectTarget: async ({ targetIp, basePort }) => {
      calls.push(`select:${targetIp}:${basePort}`);
      return { localPorts: { http: 50001, https: 50002, rtsp: 50003 } };
    },
    clearTarget: async () => {
      calls.push('clear');
    }
  };

  const router = createNetworkRouter({ providers: [provider] });
  const streamLease = await router.acquireTarget('easytier', {
    targetIp: '10.126.126.1',
    basePort: 47989,
    owner: 'stream',
    priority: 'stream',
    streaming: true
  });
  assert.equal(streamLease.skipped, false);
  assert.equal(router.hasActiveLease('easytier', { streamingOnly: true }), true);

  // Background probe targeting a DIFFERENT host must be skipped cleanly without calling select/clear
  const bgDifferent = await router.acquireTarget('easytier', {
    targetIp: '10.126.126.9',
    basePort: 47989,
    owner: 'wan-probe',
    priority: 'background'
  });
  assert.equal(bgDifferent.skipped, true);
  assert.equal(bgDifferent.reason, 'busy');

  // Re-entrant lease targeting the SAME host shares the target
  const sameLease = await router.acquireTarget('easytier', {
    targetIp: '10.126.126.1',
    basePort: 47989,
    owner: 'file-manager',
    priority: 'interactive'
  });
  assert.equal(sameLease.reused, true);
  await sameLease.release();
  await sameLease.release(); // idempotent
  assert.deepEqual(calls, ['select:10.126.126.1:47989']);

  await streamLease.release();
  assert.deepEqual(calls, ['select:10.126.126.1:47989', 'clear']);
});

test('OverlayLeaseManager: non-streaming lease auto-expires via maxTtlMs', async () => {
  let cleared = 0;
  const provider = {
    id: 'easytier',
    getState: () => ({ phase: 'running', enabled: true, peers: [] }),
    selectTarget: async () => ({ localPorts: { http: 50011, https: 50012 } }),
    clearTarget: async () => { cleared += 1; }
  };
  const router = createNetworkRouter({ providers: [provider] });
  await router.acquireTarget('easytier', {
    targetIp: '10.126.126.2',
    basePort: 47989,
    owner: 'details',
    priority: 'interactive',
    maxTtlMs: 40
  });
  await new Promise((r) => setTimeout(r, 120));
  assert.equal(cleared, 1);
  assert.equal(router.hasActiveLease('easytier'), false);
});

test('waitForEngine fails fast on HTTP 401 and does not expose dev copy', async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'qlink-wait-'));
  const certFile = path.join(tmpDir, 'cacert.pem');
  fs.writeFileSync(certFile, 'dummy-cert', 'utf8');
  const start = Date.now();
  try {
    await assert.rejects(
      () => waitForEngine({
        engine: { exited: new Promise(() => {}), failure: () => 'running' },
        profile: { certificate: certFile, username: 'u', password: 'p' },
        port: 47989,
        timeout: 15000,
        createClient: () => ({
          ping: async () => true,
          getSettings: async () => {
            const err = new Error('Unauthorized');
            err.statusCode = 401;
            throw err;
          }
        })
      }),
      (err) => {
        assert.match(err.message, /401/);
        assert.doesNotMatch(err.message, /测试串流引擎未就绪/);
        assert.ok(err.cause);
        return true;
      }
    );
    assert.ok(Date.now() - start < 2000, 'should fail fast instead of waiting 15s');
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('host-controller schedules backoff recovery on transient initial startup failure', async () => {
  let attempts = 0;
  let scheduled = false;
  const controller = createHostController({
    open: async () => {
      attempts += 1;
      throw new Error('temporary startup timeout');
    },
    canRecover: () => true,
    onChange: () => {
      const st = controller.getState();
      if (st?.recovery && st.recovery.status === 'scheduled') {
        scheduled = true;
      }
    }
  });
  await assert.rejects(() => controller.start(), /temporary startup timeout/);
  assert.equal(attempts, 1);
  assert.equal(scheduled, true);
  assert.equal(controller.getState().phase, 'error');
  await controller.stop();
});

test('remote-error classifies overlay ECONNRESET as host_service_unavailable when overlayOnline is true', () => {
  const err = new Error('socket hang up');
  err.code = 'ECONNRESET';
  assert.equal(classifyRemoteError(err, { isOverlay: true, overlayOnline: true }), 'host_service_unavailable');
  const text = formatRemoteError(err, {
    hostName: 'jarvis',
    isOverlay: true,
    overlayOnline: true,
    overlayMode: 'direct',
    overlayRttMs: 11,
    language: 'zh-CN'
  });
  assert.match(text, /EasyTier/);
  assert.match(text, /jarvis/);
  assert.match(text, /11ms/);
  assert.doesNotMatch(text, /QLink 已退出/);
});

test('player-controller uses 1200B for EasyTier overlay, 1360B for pure WAN direct, and 1392B for LAN', () => {
  assert.equal(resolvePacketSize({ hostAddress: '10.126.126.1' }), 1200);
  assert.equal(resolvePacketSize({ route: 'remote', hostAddress: '127.0.0.1' }), 1200);
  assert.equal(resolvePacketSize({ route: 'wan', hostAddress: '101.67.158.80' }), 1360);
  assert.equal(resolvePacketSize({ hostAddress: '192.168.1.10' }), 1392);
});

test('upnp extractControlServices prioritizes WANPPPConnection over empty WANIPConnection', () => {
  const xml = `
    <root>
      <device>
        <serviceList>
          <service>
            <serviceType>urn:schemas-upnp-org:service:WANIPConnection:1</serviceType>
            <controlURL>/ctl/IPConn</controlURL>
          </service>
          <service>
            <serviceType>urn:schemas-upnp-org:service:WANPPPConnection:1</serviceType>
            <controlURL>/ctl/PPPConn</controlURL>
          </service>
        </serviceList>
      </device>
    </root>
  `;
  const services = extractControlServices(xml, 'http://192.168.1.1:5000/rootDesc.xml');
  assert.equal(services.length, 2);
  assert.match(services[0].serviceType, /WANPPPConnection:1/);
  assert.match(services[1].serviceType, /WANIPConnection:1/);
});

test('verifyPublicWan supports manualMode and preserves upnpDiagnostics', () => {
  const manual = verifyPublicWan({
    detected: { ok: true, ip: '36.24.218.144', isDirect: false },
    manualMode: true,
    manualHost: 'home.example.com'
  });
  assert.equal(manual.status, 'ready');
  assert.equal(manual.reachable, true);
  assert.equal(manual.ip, 'home.example.com');
  assert.equal(manual.mode, 'manual');

  const unverified = verifyPublicWan({
    detected: { ok: true, ip: '36.24.218.144', isDirect: false },
    upnpDiagnostics: { summary: '路由器未提供 UPnP 端口映射服务' }
  });
  assert.equal(unverified.status, 'unverified');
  assert.match(unverified.label, /路由器未提供 UPnP/);
});

test('updater isTrustedDownloadUrl restricts github.com URLs to Grapeskins/qlink-v5 releases', () => {
  assert.equal(
    isTrustedDownloadUrl('https://github.com/Grapeskins/qlink-v5/releases/download/v5.2.0/QLink-Setup.exe'),
    true
  );
  assert.equal(
    isTrustedDownloadUrl('https://github.com/attacker/evil-repo/releases/download/v1.0.0/evil.exe'),
    false
  );
  assert.equal(
    isTrustedDownloadUrl('http://github.com/Grapeskins/qlink-v5/releases/download/v5.2.0/QLink-Setup.exe'),
    false
  );
});

test('hot-patch resolveStartupEntry does not blacklist a live instance boot', () => {
  const baseDir = fs.mkdtempSync(path.join(os.tmpdir(), 'qlink-hotpatch-'));
  const patchDir = path.join(baseDir, 'v-5.3.0-1');
  fs.mkdirSync(path.join(patchDir, 'renderer'), { recursive: true });
  fs.writeFileSync(path.join(patchDir, 'main.cjs'), '// patch', 'utf8');
  fs.writeFileSync(path.join(patchDir, 'renderer', 'index.html'), '<html></html>', 'utf8');
  fs.writeFileSync(path.join(baseDir, 'active.json'), JSON.stringify({
    activeVersion: '5.3.0',
    minCoreVersion: '5.0.0',
    dirName: 'v-5.3.0-1',
    pendingBootVersion: '5.3.0',
    pendingBootPid: process.ppid || 1,
    failedVersions: []
  }), 'utf8');
  try {
    const resolved = resolveStartupEntry({
      coreVersion: '5.2.0',
      builtinMain: path.join(baseDir, 'builtin-main.cjs'),
      baseDir
    });
    assert.equal(resolved.isHotPatch, false);
    const metaAfter = JSON.parse(fs.readFileSync(path.join(baseDir, 'active.json'), 'utf8'));
    assert.deepEqual(metaAfter.failedVersions, [], 'must not blacklist live booting instance');
  } finally {
    fs.rmSync(baseDir, { recursive: true, force: true });
  }
  assert.equal(typeof beginHotPatchBoot, 'function');
});

test('UI contract & CSP gate: CSS vars, no inline style=, route-select arrow, power-card online guard, 47994 firewall', () => {
  const root = path.join(__dirname, '..');
  const css = fs.readFileSync(path.join(root, 'renderer', 'styles.css'), 'utf8');
  const html = fs.readFileSync(path.join(root, 'renderer', 'index.html'), 'utf8');
  const appJs = fs.readFileSync(path.join(root, 'renderer', 'app.js'), 'utf8');
  const setupCs = fs.readFileSync(path.join(root, 'installer', 'SetupSupport.cs'), 'utf8');

  assert.match(css, /--danger\s*:/);
  assert.match(css, /--ok\s*:/);
  assert.doesNotMatch(html, /\bstyle=/i);
  assert.doesNotMatch(appJs, /\.style\./);
  assert.match(css, /\.route-select\s*\{[^}]*background-color:/);
  assert.doesNotMatch(appJs, /activePowerDevice\.available/);
  assert.match(setupCs, /QLink-Desktop-In-TCP-47994/);
  assert.match(setupCs, /AutoPairTcpPort\s*=\s*"47994"/);
});

test('main.cjs releases stream lease on natural player exit, does not pre-advertise hosting, and resyncs WAN on port change', () => {
  const root = path.join(__dirname, '..');
  const mainJs = fs.readFileSync(path.join(root, 'main.cjs'), 'utf8');

  // player.onChange must release endpoint.lease instead of leaking streaming lease
  const onChangeBlock = mainJs.match(/onChange:\s*\(\)\s*=>\s*\{[\s\S]*?syncClipboardLifecycle\('stream_phase_changed'\);/);
  assert.ok(onChangeBlock, 'expected player onChange handler');
  assert.match(onChangeBlock[0], /prevSession\.endpoint\?\.lease/);
  assert.match(onChangeBlock[0], /lease\.release\(\)/);

  // setAllowRemoteControl must not call setHosting(next, hostPort) before host.start()
  const allowFn = mainJs.match(/async function setAllowRemoteControl\(enabled\)\s*\{[\s\S]*?return state\(\);\s*\}/);
  assert.ok(allowFn, 'expected setAllowRemoteControl function');
  assert.doesNotMatch(allowFn[0], /setHosting\(next,/);
  assert.match(allowFn[0], /setHosting\(false,\s*hostPort\)/);

  // setHostPort must re-sync WAN/UPnP when port changes
  const portFn = mainJs.match(/const setHostPort = createSerializedRunner\([\s\S]*?return state\(\);\s*\}\);/);
  assert.ok(portFn, 'expected setHostPort runner');
  assert.match(portFn[0], /syncLocalPublicWan\('port-changed'\)/);
});

test('upnp autoMapPorts checks subsequent SSDP responder when first returns 0.0.0.0', async () => {
  const { autoMapPorts } = require('../lib/upnp.cjs');
  let extIpCalls = 0;
  const responder1Xml = `
    <root><device><serviceList><service>
      <serviceType>urn:schemas-upnp-org:service:WANIPConnection:1</serviceType>
      <controlURL>/ctl/Empty</controlURL>
    </service></serviceList></device></root>
  `;
  const responder2Xml = `
    <root><device><serviceList><service>
      <serviceType>urn:schemas-upnp-org:service:WANPPPConnection:1</serviceType>
      <controlURL>/ctl/PPPReal</controlURL>
    </service></serviceList></device></root>
  `;
  const res = await autoMapPorts({
    ports: [{ proto: 'TCP', port: 47989, desc: 'test' }],
    discoverFn: async () => [
      { location: 'http://192.168.1.1:5000/r1.xml', localNic: '192.168.1.10' },
      { location: 'http://192.168.1.1:5001/r2.xml', localNic: '192.168.1.10' }
    ],
    httpReq: async (url, method, _headers, body) => {
      if (method === 'GET' && url.endsWith('/r1.xml')) return { status: 200, body: responder1Xml };
      if (method === 'GET' && url.endsWith('/r2.xml')) return { status: 200, body: responder2Xml };
      if (method === 'POST' && String(body).includes('GetExternalIPAddress')) {
        extIpCalls += 1;
        const ip = url.includes('/ctl/PPPReal') ? '36.24.218.144' : '0.0.0.0';
        return {
          status: 200,
          body: `<s:Envelope><s:Body><u:GetExternalIPAddressResponse><NewExternalIPAddress>${ip}</NewExternalIPAddress></u:GetExternalIPAddressResponse></s:Body></s:Envelope>`
        };
      }
      if (method === 'POST' && String(body).includes('AddPortMapping')) {
        return {
          status: 200,
          body: '<s:Envelope><s:Body><u:AddPortMappingResponse></u:AddPortMappingResponse></s:Body></s:Envelope>'
        };
      }
      return { status: 404, body: '' };
    }
  });
  assert.equal(res.ok, true);
  assert.equal(res.externalIp, '36.24.218.144');
  assert.equal(res.serviceType, 'urn:schemas-upnp-org:service:WANPPPConnection:1');
  assert.equal(extIpCalls, 2, 'should probe each candidate once and reuse the winning externalIp');
});

test('clipboard-sync readLocalRichFingerprint avoids full file read and cleanupClipboardStageDir removes stale revs', async () => {
  const { readLocalRichFingerprint, cleanupClipboardStageDir } = require('../lib/clipboard-sync.cjs');
  const tmpFile = path.join(os.tmpdir(), `qlink-clip-fp-${Date.now()}.txt`);
  fs.writeFileSync(tmpFile, 'hello clipboard fingerprint', 'utf8');
  try {
    const fileNameWBuf = Buffer.from(`${tmpFile}\0\0`, 'ucs2');
    const fakeClipboard = {
      async has(fmt) { return fmt === 'FileNameW'; },
      async readBuffer(fmt) { return fmt === 'FileNameW' ? fileNameWBuf : null; },
      async readText() { return ''; },
      async readImage() { return null; }
    };
    const fp1 = await readLocalRichFingerprint(fakeClipboard);
    assert.equal(fp1.status, 'ok');
    assert.equal(fp1.kind, 'files');
    assert.match(fp1.fingerprint, /^files:/);

    const fp2 = await readLocalRichFingerprint(fakeClipboard);
    assert.equal(fp2.fingerprint, fp1.fingerprint);

    const stageBase = path.join(os.tmpdir(), 'QLink-Clipboard');
    const staleDir = path.join(stageBase, '101');
    const keepDir = path.join(stageBase, '102');
    fs.mkdirSync(staleDir, { recursive: true });
    fs.mkdirSync(keepDir, { recursive: true });
    fs.writeFileSync(path.join(staleDir, 'old.txt'), 'old', 'utf8');
    fs.writeFileSync(path.join(keepDir, 'new.txt'), 'new', 'utf8');
    await cleanupClipboardStageDir(102);
    assert.equal(fs.existsSync(staleDir), false, 'stale rev directory should be deleted');
    assert.equal(fs.existsSync(keepDir), true, 'current rev directory should be kept');
    await cleanupClipboardStageDir(null);
    assert.equal(fs.existsSync(keepDir), false, 'all rev directories should be removed on stop');
  } finally {
    fs.rmSync(tmpFile, { force: true });
  }
});

test('Phase 3 & 4 contracts: drop-helper reqId/respawn, lan-discovery serial NIC send, virtual-display probe check, UI overhaul', () => {
  const root = path.join(__dirname, '..');
  const dropHelper = fs.readFileSync(path.join(root, 'lib', 'session-drop-helper.cjs'), 'utf8');
  const lanDisc = fs.readFileSync(path.join(root, 'lib', 'lan-discovery.cjs'), 'utf8');
  const vdd = fs.readFileSync(path.join(root, 'lib', 'virtual-display.cjs'), 'utf8');
  const html = fs.readFileSync(path.join(root, 'renderer', 'index.html'), 'utf8');
  const css = fs.readFileSync(path.join(root, 'renderer', 'styles.css'), 'utf8');
  const appJs = fs.readFileSync(path.join(root, 'renderer', 'app.js'), 'utf8');
  const popupJs = fs.readFileSync(path.join(root, 'renderer', 'pairing-popup.js'), 'utf8');
  const popupCss = fs.readFileSync(path.join(root, 'renderer', 'pairing-popup.css'), 'utf8');
  const preload = fs.readFileSync(path.join(root, 'preload.cjs'), 'utf8');
  const main = fs.readFileSync(path.join(root, 'main.cjs'), 'utf8');

  // session-drop-helper monotonic reqId + kill/respawn on timeout
  assert.match(dropHelper, /nextReqId/);
  assert.match(dropHelper, /parsed\.reqId !== pending\.reqId/);
  assert.match(dropHelper, /resetChild\(activeChild\)/);
  assert.match(dropHelper, /if \(child !== ps\) return;/);
  assert.match(dropHelper, /if \(child === ps\) \{\s*child = null;\s*readyPromise = null;\s*failPending\(/);

  // force reboot must use callback-object ask({ title, detail, label, command }) and never await ask(...)
  assert.doesNotMatch(appJs, /await\s+ask\(/);
  assert.match(appJs, /forceRebootConfirmTitle/);
  assert.match(appJs, /restartServiceTitle/);

  // #power-discovered-topics <select> must not reuse .update-progress-bar (height: 6px)
  assert.doesNotMatch(html, /id="power-discovered-topics"[^>]*update-progress-bar/);
  assert.match(css, /\.power-discovered-topics\s*\{/);

  // lan-discovery serializes setMulticastInterface + send via callback
  assert.match(lanDisc, /const sendNext = \(\) =>/);
  assert.match(lanDisc, /activeSocket\.send\(query, 0, query\.length, MDNS_PORT, MDNS_ADDRESS, \(\) => \{\s*sendNext\(\);/);

  // virtual-display checks existsSync(probeExecutable)
  assert.match(vdd, /existsSync\(probeExecutable\)/);

  // Phase 4 UI overhaul contracts
  assert.match(html, /id="status-strip"/);
  assert.match(html, /data-panel="network"/);
  assert.match(html, /id="wan-refresh-btn"/);
  assert.match(html, /id="wan-config-form"/);
  assert.match(html, /id="toast"/);
  assert.match(css, /\.device-more-menu/);
  assert.match(css, /\.dashboard\.dashboard-single/);
  assert.match(preload, /setPublicWanConfig/);
  assert.match(main, /setPublicWanConfig:/);

  // Bugfixes: no nonexistent #remote-feedback, no device.available in wake, no renderFmRemote() crash
  assert.doesNotMatch(appJs, /remote-feedback/);
  assert.doesNotMatch(appJs, /Boolean\(device\.available\)/);
  assert.doesNotMatch(appJs, /\brenderFmRemote\(\);/);
  assert.match(appJs, /showToast\(t\('remoteAccessCopied'\), 'ok'\)/);
  assert.match(appJs, /fmLocalReqId/);
  assert.match(appJs, /fmRemoteReqId/);

  // pairing-popup timer cleanup & QLink blue palette
  assert.match(popupJs, /if \(closeTimer\) \{\s*clearTimeout\(closeTimer\);\s*closeTimer = null;\s*\}/);
  assert.match(popupCss, /#2563eb/);
  assert.doesNotMatch(popupCss, /#245f45/);

  // startup boot log must use declared coreAppVersion (not undeclared coreVersion)
  assert.doesNotMatch(main, /\$\{coreVersion\}/);
  assert.match(main, /starting QLink core=v\$\{coreAppVersion\} active=v\$\{activeAppVersion\}/);
});

test('v5.2.3: sanitizeConfigMetadata removes stale reserved keys and preserves user settings', async () => {
  const os = require('node:os');
  const { sanitizeConfigMetadata } = require('../lib/profile.cjs');
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'qlink-sanitize-'));
  const conf = path.join(dir, 'sunshine.conf');
  try {
    fs.writeFileSync(conf, [
      'credentials_file = sl-management.json',
      'encoder = nvenc',
      'external_ip = 36.24.218.144',
      'platform = windows',
      'port = 47989',
      'status = true',
      'version = 5.1.1',
      ''
    ].join('\r\n'), 'utf8');
    const changed = await sanitizeConfigMetadata(conf);
    assert.equal(changed, true);
    const cleaned = fs.readFileSync(conf, 'utf8');
    assert.doesNotMatch(cleaned, /^status\s*=/mi);
    assert.doesNotMatch(cleaned, /^platform\s*=/mi);
    assert.doesNotMatch(cleaned, /^version\s*=/mi);
    assert.match(cleaned, /external_ip = 36\.24\.218\.144/);
    assert.match(cleaned, /encoder = nvenc/);
    assert.match(cleaned, /port = 47989/);
    assert.equal(await sanitizeConfigMetadata(conf), false);
    assert.deepEqual(fs.readdirSync(dir), ['sunshine.conf']);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('v5.2.3: sunshine-api accepts legacy string status="true" and reports actual status on failure', async () => {
  const api = fs.readFileSync(path.join(__dirname, '..', 'lib', 'sunshine-api.cjs'), 'utf8');
  assert.match(api, /config\.status !== true && config\.status !== 'true'/);
  assert.match(api, /无法读取 Sunshine 串流设置（status=\$\{actual\}）。/);
  const engine = fs.readFileSync(path.join(__dirname, '..', 'lib', 'engine.cjs'), 'utf8');
  assert.match(engine, /管理端口已连通但读取设置失败/);
});

test('v5.2.3: EasyTier setHosting serializes boot config writes without EPERM or leftover tmp files', async () => {
  const os = require('node:os');
  const { createEasyTierController } = require('../lib/easytier.cjs');
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'qlink-et-boot-'));
  const bootPath = path.join(dir, 'easytier-boot.json');
  const logs = [];
  try {
    const controller = createEasyTierController({
      binaryPath: path.join(dir, 'nonexistent.exe'),
      stateDirectory: path.join(dir, 'state'),
      bootConfigPath: bootPath,
      port: 47989,
      hostname: 'test-host',
      onLog: (msg) => logs.push(String(msg))
    });
    await Promise.all([
      controller.setHosting(true, 47989),
      controller.setHosting(false, 47989),
      controller.setHosting(true, 47990),
      controller.setHosting(false, 47990),
      controller.setHosting(true, 47989),
      controller.setHosting(false, 47989)
    ]);
    assert.deepEqual(logs.filter((line) => /failed to sync lockscreen boot config|EPERM/i.test(line)), []);
    assert.deepEqual(fs.readdirSync(dir), ['easytier-boot.json']);
    const parsed = JSON.parse(fs.readFileSync(bootPath, 'utf8'));
    assert.equal(parsed.hostingEnabled, false);
    assert.equal(parsed.basePort, 47989);

    // Ensure main.cjs start action does not call setHosting(true) before host.start() resolves.
    const main = fs.readFileSync(path.join(__dirname, '..', 'main.cjs'), 'utf8');
    const startBlock = main.match(/start:\s*async\s*\(\)\s*=>\s*\{([\s\S]*?)\n\s*\},/);
    assert.ok(startBlock, 'start action block should exist in main.cjs');
    assert.doesNotMatch(startBlock[1], /networkRouter\.setHosting\(true/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('v5.2.3: upnp diagnostics avoid blaming Windows Public firewall unconditionally and home strip stays compact', () => {
  const upnpSrc = fs.readFileSync(path.join(__dirname, '..', 'lib', 'upnp.cjs'), 'utf8');
  assert.doesNotMatch(upnpSrc, /疑似 Windows 公用网络防火墙拦截/);
  assert.match(upnpSrc, /路由器未响应 UPnP/);
  const appJs = fs.readFileSync(path.join(__dirname, '..', 'renderer', 'app.js'), 'utf8');
  assert.match(appJs, /if \(summaryWan\) \{\s*\/\/ Full public WAN diagnostics live in the dedicated Network panel/);
});
