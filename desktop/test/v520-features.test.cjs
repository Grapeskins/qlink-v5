const assert = require('node:assert/strict');
const fs = require('node:fs');
const fsp = require('node:fs/promises');
const http = require('node:http');
const os = require('node:os');
const path = require('node:path');
const test = require('node:test');

const publicWan = require('../lib/public-wan.cjs');
const upnp = require('../lib/upnp.cjs');
const { mergeRemoteDevices } = require('../lib/remote-devices.cjs');
const { collectRemoteFiles, uploadDroppedPaths } = require('../lib/file-transfer-client.cjs');
const { createSessionDropHelper } = require('../lib/session-drop-helper.cjs');

test('upnp.getExternalIpAddress parses SOAP response and autoMapPorts respects custom ports + returns externalIp', async () => {
  const mappedPorts = [];
  const fakeHttp = async (url, method, headers = {}, body = null) => {
    if (method === 'GET' && url.includes('igd.xml')) {
      return {
        status: 200,
        body: `<root><device><serviceList><service>
          <serviceType>urn:schemas-upnp-org:service:WANIPConnection:1</serviceType>
          <controlURL>/ctl/IPConn</controlURL>
        </service></serviceList></device></root>`
      };
    }
    const action = String(headers.SOAPAction || '');
    if (action.includes('GetExternalIPAddress')) {
      return {
        status: 200,
        body: `<s:Envelope><s:Body><u:GetExternalIPAddressResponse><NewExternalIPAddress>100.64.22.18</NewExternalIPAddress></u:GetExternalIPAddressResponse></s:Body></s:Envelope>`
      };
    }
    if (action.includes('AddPortMapping')) {
      const m = String(body || '').match(/<NewExternalPort>(\d+)<\/NewExternalPort>/);
      if (m) mappedPorts.push(Number(m[1]));
      return { status: 200, body: '<ok/>' };
    }
    return { status: 200, body: '' };
  };

  const ext = await upnp.getExternalIpAddress('http://192.168.1.1:5000/ctl/IPConn', 'urn:schemas-upnp-org:service:WANIPConnection:1', { httpReq: fakeHttp });
  assert.equal(ext.ok, true);
  assert.equal(ext.ip, '100.64.22.18');

  const res = await upnp.autoMapPorts({
    ports: [
      { port: 47984, proto: 'TCP', desc: 'HTTPS' },
      { port: 47989, proto: 'TCP', desc: 'HTTP' }
    ],
    httpReq: fakeHttp,
    netsOverride: { Ethernet: [{ family: 'IPv4', internal: false, address: '192.168.1.10', netmask: '255.255.255.0', mac: 'aa:bb:cc:dd:ee:ff' }] },
    gatewayFn: async () => ['192.168.1.1'],
    discoverFn: async () => [{ location: 'http://192.168.1.1:5000/igd.xml', host: '192.168.1.1', localNic: '192.168.1.10' }]
  });

  assert.equal(res.ok, true);
  assert.equal(res.externalIp, '100.64.22.18');
  assert.equal(res.total, 2);
  assert.deepEqual(mappedPorts, [47984, 47989]);
});

test('publicWan.verifyPublicWan rejects CGNAT, double NAT, mismatch, and unverified NAT while accepting direct NIC and verified UPnP', () => {
  // Direct public NIC
  const direct = publicWan.verifyPublicWan({
    detected: { ok: true, ip: '203.0.113.10', isDirect: true }
  });
  assert.equal(direct.status, 'ready');
  assert.equal(direct.reachable, true);
  assert.equal(direct.ip, '203.0.113.10');

  // CGNAT router WAN IP
  const cgnat = publicWan.verifyPublicWan({
    detected: { ok: true, ip: '203.0.113.10', isDirect: false },
    routerExternalIp: '100.64.10.5',
    upnpMapped: true
  });
  assert.equal(cgnat.status, 'cgnat');
  assert.equal(cgnat.reachable, false);
  assert.equal(cgnat.ip, '');

  // Double NAT (private WAN IP on router)
  const doubleNat = publicWan.verifyPublicWan({
    detected: { ok: true, ip: '203.0.113.10', isDirect: false },
    routerExternalIp: '192.168.1.2',
    upnpMapped: true
  });
  assert.equal(doubleNat.status, 'cgnat');
  assert.equal(doubleNat.reachable, false);

  // Public IP mismatch
  const mismatch = publicWan.verifyPublicWan({
    detected: { ok: true, ip: '203.0.113.10', isDirect: false },
    routerExternalIp: '198.51.100.20',
    upnpMapped: true
  });
  assert.equal(mismatch.status, 'nat_mismatch');
  assert.equal(mismatch.reachable, false);

  // Matching public IP + UPnP succeeded
  const verifiedUpnp = publicWan.verifyPublicWan({
    detected: { ok: true, ip: '203.0.113.10', isDirect: false },
    routerExternalIp: '203.0.113.10',
    upnpMapped: true
  });
  assert.equal(verifiedUpnp.status, 'ready');
  assert.equal(verifiedUpnp.reachable, true);
  assert.equal(verifiedUpnp.ip, '203.0.113.10');

  // Matching public IP but UPnP mapping failed
  const upnpFail = publicWan.verifyPublicWan({
    detected: { ok: true, ip: '203.0.113.10', isDirect: false },
    routerExternalIp: '203.0.113.10',
    upnpMapped: false
  });
  assert.equal(upnpFail.status, 'upnp_failed');
  assert.equal(upnpFail.reachable, false);

  // No UPnP router response
  const unverified = publicWan.verifyPublicWan({
    detected: { ok: true, ip: '203.0.113.10', isDirect: false },
    routerExternalIp: '',
    upnpMapped: false
  });
  assert.equal(unverified.status, 'unverified');
  assert.equal(unverified.reachable, false);
});

test('mergeRemoteDevices omits unreachable WAN route and only exposes verified reachable WAN route', () => {
  const saved = [{
    id: 'host-1',
    name: 'Jarvis',
    address: '10.144.0.2',
    port: 47989,
    httpsPort: 47984,
    route: 'remote',
    providerId: 'easytier',
    publicHost: '203.0.113.55',
    preferredRoute: 'wan',
    paired: true
  }];
  const peers = [{
    providerId: 'easytier',
    selfIp: '10.144.0.1',
    peers: [{ ip: '10.144.0.2', hostname: 'Jarvis', online: true, connectionMode: 'direct', rttMs: 18 }]
  }];

  const unreachableDevices = mergeRemoteDevices({
    savedHosts: saved,
    providerPeers: peers,
    publicProbes: { 'host-1': { address: '203.0.113.55', reachable: false, rttMs: 0 } }
  });
  assert.equal(unreachableDevices.length, 1);
  assert.equal(unreachableDevices[0].availableRoutes.some(r => r.key === 'wan'), false);
  assert.equal(unreachableDevices[0].route, 'remote');

  const reachableDevices = mergeRemoteDevices({
    savedHosts: saved,
    providerPeers: peers,
    publicProbes: { 'host-1': { address: '203.0.113.55', reachable: true, rttMs: 12 } }
  });
  assert.equal(reachableDevices[0].availableRoutes.some(r => r.key === 'wan' && r.reachable === true), true);
  assert.equal(reachableDevices[0].route, 'wan');
  assert.equal(reachableDevices[0].address, '203.0.113.55');
});

test('collectRemoteFiles recursively walks nested remote folders with pagination and preserves hierarchy', async () => {
  const tree = {
    'Projects': [
      { name: 'readme.md', kind: 'file', size: 120 },
      { name: 'src', kind: 'directory', size: 0 },
      { name: 'empty', kind: 'directory', size: 0 }
    ],
    'Projects/src': [
      { name: 'index.js', kind: 'file', size: 300 },
      { name: 'util.js', kind: 'file', size: 200 }
    ],
    'Projects/empty': []
  };

  const fakeRequest = async ({ path: reqPath }) => {
    const url = new URL(`https://local${reqPath}`);
    const p = url.searchParams.get('path') || '';
    const offset = Number(url.searchParams.get('offset') || 0);
    const all = tree[p] || [];
    const slice = all.slice(offset, offset + 1);
    const nextOffset = offset + 1 < all.length ? offset + 1 : null;
    return {
      httpStatus: 200,
      body: JSON.stringify({ entries: slice, next_offset: nextOffset, truncated: nextOffset !== null })
    };
  };

  const result = await collectRemoteFiles(
    { host: '127.0.0.1', httpsPort: 47984 },
    { uniqueId: 'u1', certPem: 'c', keyPem: 'k' },
    {
      root: 'drive-C',
      items: [
        { remotePath: 'notes.txt', name: 'notes.txt', kind: 'file', size: 50 },
        { remotePath: 'Projects', name: 'Projects', kind: 'directory', size: 0 }
      ],
      requestFn: fakeRequest
    }
  );

  assert.deepEqual(
    result.files.map(f => ({ remote: f.remotePath, dest: f.relativeDestPath })),
    [
      { remote: 'notes.txt', dest: 'notes.txt' },
      { remote: 'Projects/readme.md', dest: 'Projects/readme.md' },
      { remote: 'Projects/src/index.js', dest: 'Projects/src/index.js' },
      { remote: 'Projects/src/util.js', dest: 'Projects/src/util.js' }
    ]
  );
  assert.ok(result.directories.includes('Projects/empty'));
});

test('createSessionDropHelper authenticates loopback requests, resolves drops, and accumulates clipboard batches', async (t) => {
  const tmpDir = await fsp.mkdtemp(path.join(os.tmpdir(), 'qlink-drop-helper-'));
  const stateFile = path.join(tmpDir, 'session-drop-helper.json');
  t.after(() => fsp.rm(tmpDir, { recursive: true, force: true }));

  const clipboardCalls = [];
  const fakeWorker = {
    async invoke(payload) {
      if (payload.cmd === 'info') {
        return { ok: true, desktop: 'C:\\Users\\Alice\\Desktop', downloads: 'C:\\Users\\Alice\\Downloads', documents: 'C:\\Users\\Alice\\Documents' };
      }
      if (payload.cmd === 'resolve_drop') {
        return { ok: true, directory: 'D:\\Work\\Demo', kind: 'explorer', label: 'Demo', fallback_to_clipboard: false };
      }
      if (payload.cmd === 'clipboard_files') {
        clipboardCalls.push([...payload.paths]);
        return { ok: true, count: payload.paths.length };
      }
      return { ok: false, error: 'unknown' };
    },
    stop() {}
  };

  const helper = createSessionDropHelper({ stateFile, platform: 'win32', worker: fakeWorker });
  const started = await helper.start();
  t.after(() => helper.stop());
  assert.equal(started.ok, true);
  assert.ok(started.port > 0);

  const saved = JSON.parse(await fsp.readFile(stateFile, 'utf8'));
  assert.equal(saved.port, started.port);
  assert.equal(saved.token, started.token);

  const post = (endpoint, body, tokenHeader = started.token) => new Promise((resolve, reject) => {
    const data = JSON.stringify(body);
    const req = http.request({
      hostname: '127.0.0.1',
      port: started.port,
      path: endpoint,
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'Content-Length': Buffer.byteLength(data),
        ...(tokenHeader ? { 'X-QLink-Helper-Token': tokenHeader } : {})
      }
    }, (res) => {
      const chunks = [];
      res.on('data', c => chunks.push(c));
      res.on('end', () => resolve({ status: res.statusCode, body: JSON.parse(Buffer.concat(chunks).toString('utf8')) }));
    });
    req.on('error', reject);
    req.end(data);
  });

  // Wrong token -> 403
  const forbidden = await post('/resolve-drop', { norm_x: 0.5, norm_y: 0.5 }, 'wrong-token');
  assert.equal(forbidden.status, 403);

  // Valid resolve-drop
  const resolved = await post('/resolve-drop', { norm_x: 0.5, norm_y: 0.5 });
  assert.equal(resolved.status, 200);
  assert.equal(resolved.body.directory, 'D:\\Work\\Demo');
  assert.equal(resolved.body.kind, 'explorer');
  assert.equal(resolved.body.label, 'Demo');

  // Batch clipboard accumulation
  const clip1 = await post('/clipboard-files', { paths: [path.resolve(tmpDir, 'a.txt')], batch_id: 'batch-1' });
  const clip2 = await post('/clipboard-files', { paths: [path.resolve(tmpDir, 'b.txt')], batch_id: 'batch-1' });
  assert.equal(clip1.status, 200);
  assert.equal(clip2.status, 200);
  assert.equal(clipboardCalls.length, 2);
  assert.equal(clipboardCalls[1].length, 2);

  // Reject relative paths
  const badClip = await post('/clipboard-files', { paths: ['relative.txt'] });
  assert.equal(badClip.status, 400);

  await helper.stop();
  assert.equal(fs.existsSync(stateFile), false);
});

test('uploadDroppedPaths propagates drop_batch_id and returns drop destination metadata', async (t) => {
  const tmpDir = await fsp.mkdtemp(path.join(os.tmpdir(), 'qlink-drop-meta-'));
  t.after(() => fsp.rm(tmpDir, { recursive: true, force: true }));
  const f1 = path.join(tmpDir, 'a.txt');
  await fsp.writeFile(f1, 'hello', 'utf8');

  let seenBatchId = '';
  const fakeRequest = async ({ method, path: reqPath, body }) => {
    if (method === 'GET' && reqPath === '/sidelantern/v1/files') {
      return { httpStatus: 200, body: JSON.stringify({ upload: true, upload_chunk_bytes: 4096 }) };
    }
    if (method === 'POST' && reqPath === '/sidelantern/v1/files/uploads') {
      const meta = JSON.parse(body);
      seenBatchId = meta.drop_batch_id || '';
      return { httpStatus: 201, body: JSON.stringify({ id: 'u1', drop_kind: 'clipboard_fallback', drop_label: 'Desktop', copied_to_clipboard: true }) };
    }
    if (method === 'PUT') return { httpStatus: 200, body: '{}' };
    if (method === 'POST' && reqPath.includes('/complete')) {
      return { httpStatus: 200, body: JSON.stringify({ id: 'u1', complete: true, drop_kind: 'clipboard_fallback', drop_label: 'Desktop', copied_to_clipboard: true }) };
    }
    return { httpStatus: 404, body: '{}' };
  };

  const res = await uploadDroppedPaths(
    { host: '127.0.0.1', httpsPort: 47984 },
    { uniqueId: 'u1', certPem: 'c', keyPem: 'k' },
    [f1],
    { dropX: 0.4, dropY: 0.6, requestFn: fakeRequest }
  );
  assert.equal(res.ok, true);
  assert.ok(seenBatchId.length >= 8);
  assert.equal(res.dropKind, 'clipboard_fallback');
  assert.equal(res.dropLabel, 'Desktop');
  assert.equal(res.copiedToClipboard, true);
});

test('static regression checks: route labels, editable file manager paths, listLocalDirectory st scope, and OLE before SDL_Init', () => {
  const root = path.resolve(__dirname, '..', '..');
  const appJs = fs.readFileSync(path.join(root, 'desktop', 'renderer', 'app.js'), 'utf8');
  const indexHtml = fs.readFileSync(path.join(root, 'desktop', 'renderer', 'index.html'), 'utf8');
  const mainCjs = fs.readFileSync(path.join(root, 'desktop', 'main.cjs'), 'utf8');
  const playerCpp = fs.readFileSync(path.join(root, 'player', 'src', 'player_app.cpp'), 'utf8');

  assert.equal(appJs.includes('手动/公网'), false, 'app.js should not label manual routes as 手动/公网');
  assert.ok(appJs.includes('手动地址 ('), 'app.js should label manual routes as 手动地址 (...)');
  assert.equal(appJs.includes("cb.disabled = entry.kind === 'directory'"), false, 'remote folders must be selectable');

  assert.ok(indexHtml.includes('<input type="text" class="fm-path fm-path-input" id="fm-local-path"'));
  assert.ok(indexHtml.includes('<input type="text" class="fm-path fm-path-input" id="fm-remote-path"'));
  assert.ok(indexHtml.includes('id="fm-remote-quick"'));
  assert.ok(indexHtml.includes('id="summary-host-wan"'));

  // listLocalDirectory must declare `let st;` outside try block
  const listDirIdx = mainCjs.indexOf('async function listLocalDirectory');
  const listDirSnippet = mainCjs.slice(listDirIdx, listDirIdx + 1600);
  assert.ok(listDirSnippet.includes('let st;'));
  assert.equal(listDirSnippet.includes('const st = await fs.stat(full);'), false);

  // OleInitialize must occur before SDL_Init in player_app.cpp
  const oleIdx = playerCpp.indexOf('OleInitialize(nullptr)');
  const sdlIdx = playerCpp.indexOf('SDL_Init(SDL_INIT_VIDEO');
  assert.ok(oleIdx > 0 && sdlIdx > 0 && oleIdx < sdlIdx, 'OleInitialize must be called before SDL_Init');

  // Local drives view disables checkboxes, unknown remote drives return an error, and upload guards __drives__
  assert.ok(appJs.includes('const isDrivesView = !fmState.localDir;'));
  assert.ok(appJs.includes('远端电脑未找到磁盘'));
  assert.ok(mainCjs.includes("if (targetRoot === '__drives__')"));
  assert.ok(mainCjs.includes("const destLabel = asciiLabel || 'FOLDER';"));

  const winDropCpp = fs.readFileSync(path.join(root, 'player', 'src', 'win_drop_target.cpp'), 'utf8');
  assert.ok(winDropCpp.includes('#define NOMINMAX') && winDropCpp.indexOf('#define NOMINMAX') < winDropCpp.indexOf('#include <windows.h>'));
});

test('createSessionDropHelper does not recreate state file if info warm-up resolves after stop()', async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'qlink-drop-race-'));
  const stateFile = path.join(tmpDir, 'session-drop-helper.json');
  let resolveInfo;
  const slowWorker = {
    invoke: (payload) => {
      if (payload.cmd === 'info') {
        return new Promise((resolve) => { resolveInfo = resolve; });
      }
      return Promise.resolve({ ok: true });
    },
    stop: () => {}
  };

  const helper = createSessionDropHelper({ stateFile, platform: 'win32', worker: slowWorker });
  await helper.start();
  assert.equal(fs.existsSync(stateFile), true);
  await helper.stop();
  assert.equal(fs.existsSync(stateFile), false);

  // Now the delayed info warm-up resolves after stop()
  resolveInfo({ ok: true, desktop: 'C:\\Users\\Test\\Desktop', downloads: 'C:\\Users\\Test\\Downloads', documents: 'C:\\Users\\Test\\Documents' });
  await new Promise((r) => setTimeout(r, 30));
  assert.equal(fs.existsSync(stateFile), false, 'stateFile must not be recreated after stop()');
  fs.rmSync(tmpDir, { recursive: true, force: true });
});
