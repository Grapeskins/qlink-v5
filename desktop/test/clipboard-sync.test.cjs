const assert = require('node:assert/strict');
const https = require('node:https');
const { once } = require('node:events');
const { test } = require('node:test');

const {
  createClipboardSyncController,
  hasConcealedClipboardFormat,
  sha256Hex
} = require('../lib/clipboard-sync.cjs');
const {
  fetchClipboard,
  fetchStreamModes,
  pushClipboard
} = require('../lib/gamestream-client.cjs');
const { issued, other } = require('./fixtures/identities.cjs');

function sleep(ms) {
  return new Promise(resolve => setTimeout(resolve, ms));
}

function createFakeClipboard(initialText = '') {
  let text = initialText;
  const formats = new Map();
  let writeCount = 0;
  let readCount = 0;
  return {
    has(fmt) {
      return formats.has(fmt);
    },
    readBuffer(fmt) {
      const val = formats.get(fmt);
      return Buffer.isBuffer(val) ? val : Buffer.alloc(0);
    },
    readText() {
      readCount += 1;
      return text;
    },
    writeText(next) {
      writeCount += 1;
      formats.clear();
      text = String(next);
    },
    setText(next, extraFormats = null) {
      formats.clear();
      if (extraFormats) {
        for (const [k, v] of Object.entries(extraFormats)) {
          formats.set(k, v);
        }
      }
      text = String(next);
    },
    getText() {
      return text;
    },
    getWriteCount() {
      return writeCount;
    },
    getReadCount() {
      return readCount;
    }
  };
}

function createMockHostClipboardServer(initialText = '') {
  let revision = initialText ? 1 : 0;
  let text = initialText;
  let enabled = true;
  let activeStream = true;
  let unsupported404 = false;
  const requests = [];

  const server = https.createServer({
    cert: issued.cert,
    key: issued.key,
    requestCert: true,
    rejectUnauthorized: false
  }, async (req, res) => {
    const url = new URL(req.url, 'https://127.0.0.1');
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const body = Buffer.concat(chunks).toString('utf8');
    requests.push({ method: req.method, path: url.pathname, search: url.search, body });

    if (url.pathname === '/sidelantern/v1/stream-modes') {
      res.writeHead(200, { 'Content-Type': 'application/xml' });
      res.end(
        `<root status_code="200" version="1" join_current="0" manual_video_version="1" clipboard_version="1" clipboard_enabled="${enabled ? 1 : 0}">` +
        `<mode id="primary" available="1" reason=""/></root>`
      );
      return;
    }

    if (url.pathname !== '/sidelantern/v1/clipboard' || unsupported404) {
      res.writeHead(404, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ error: 'not_found' }));
      return;
    }

    if (!enabled) {
      res.writeHead(403, { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store' });
      res.end(JSON.stringify({ error: 'clipboard_disabled', enabled: false }));
      return;
    }

    if (!activeStream) {
      res.writeHead(409, { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store' });
      res.end(JSON.stringify({ error: 'no_active_stream' }));
      return;
    }

    if (req.method === 'GET') {
      const since = Number(url.searchParams.get('since') || '0') || 0;
      const metaOnly = url.searchParams.get('meta_only') === '1';
      if (since > 0 && since === revision) {
        res.writeHead(304, { 'Cache-Control': 'no-store', 'X-Clipboard-Revision': String(revision) });
        res.end();
        return;
      }
      const hasText = text.length > 0;
      const payload = {
        version: 1,
        enabled: true,
        revision,
        has_text: hasText,
        mime: 'text/plain; charset=utf-8',
        hash: hasText ? sha256Hex(text) : ''
      };
      if (!metaOnly) payload.text = hasText ? text : '';
      res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store' });
      res.end(JSON.stringify(payload));
      return;
    }

    if (req.method === 'PUT') {
      const parsed = JSON.parse(body);
      const nextText = String(parsed.text || '');
      const nextHash = sha256Hex(nextText);
      const currentHash = text ? sha256Hex(text) : '';
      if (text && currentHash === nextHash) {
        res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store' });
        res.end(JSON.stringify({ version: 1, enabled: true, revision, hash: nextHash, applied: false }));
        return;
      }
      text = nextText;
      revision += 1;
      res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store' });
      res.end(JSON.stringify({ version: 1, enabled: true, revision, hash: nextHash, applied: true }));
    }
  });

  return {
    server,
    requests,
    setHostText(next) {
      text = String(next);
      revision += 1;
    },
    getHostText() {
      return text;
    },
    setEnabled(val) {
      enabled = Boolean(val);
    },
    setActiveStream(val) {
      activeStream = Boolean(val);
    },
    setUnsupported404(val) {
      unsupported404 = Boolean(val);
    }
  };
}

test('hasConcealedClipboardFormat recognizes macOS and Windows markers accurately', () => {
  const cb = createFakeClipboard('secret');
  assert.equal(hasConcealedClipboardFormat(cb), false);

  for (const fmt of [
    'org.nspasteboard.ConcealedType',
    'org.nspasteboard.TransientType',
    'org.nspasteboard.AutoGeneratedType',
    'com.agilebits.onepassword',
    'ExcludeClipboardContentFromMonitorProcessing',
    'Clipboard Viewer Ignore'
  ]) {
    cb.setText('secret', { [fmt]: Buffer.alloc(0) });
    assert.equal(hasConcealedClipboardFormat(cb), true, `expected concealed for ${fmt}`);
  }

  // Windows DWORD 0 = concealed, DWORD 1 = allowed
  const dwordZero = Buffer.alloc(4);
  dwordZero.writeUInt32LE(0, 0);
  const dwordOne = Buffer.alloc(4);
  dwordOne.writeUInt32LE(1, 0);

  cb.setText('secret', { CanIncludeInClipboardHistory: dwordZero });
  assert.equal(hasConcealedClipboardFormat(cb), true);

  cb.setText('normal', { CanIncludeInClipboardHistory: dwordOne });
  assert.equal(hasConcealedClipboardFormat(cb), false);

  cb.setText('secret', { CanUploadToCloudClipboard: dwordZero });
  assert.equal(hasConcealedClipboardFormat(cb), true);

  cb.setText('normal', { CanUploadToCloudClipboard: dwordOne });
  assert.equal(hasConcealedClipboardFormat(cb), false);
});

test('bidirectional clipboard sync over pinned mTLS HTTPS prevents connect clobber, echo loops, concealed leaks, and handles 403/404/409', async (t) => {
  const mock = createMockHostClipboardServer('pre-existing-host-clipboard');
  mock.server.listen(0, '127.0.0.1');
  await once(mock.server, 'listening');
  t.after(() => mock.server.close());

  const { port } = mock.server.address();
  const endpoint = {
    host: '127.0.0.1',
    httpPort: port + 5,
    httpsPort: port,
    serverCertPem: issued.cert
  };
  const identity = {
    uniqueId: '0123456789abcdef',
    certPem: other.cert,
    keyPem: other.key
  };

  // stream-modes parses clipboardVersion & clipboardEnabled
  const modes = await fetchStreamModes(endpoint, identity);
  assert.equal(modes.clipboardVersion, 1);
  assert.equal(modes.clipboardEnabled, true);

  const localCb = createFakeClipboard('pre-existing-local-clipboard');
  const logs = [];
  const sync = createClipboardSyncController({
    clipboard: localCb,
    fetchClipboard,
    pushClipboard,
    localIntervalMs: 30,
    hostIntervalMs: 40,
    disabledBackoffMs: 140,
    onLog: msg => logs.push(msg)
  });
  t.after(() => sync.stop());

  // 1. Baseline priming: neither side's pre-existing clipboard is clobbered
  sync.start({ endpoint, identity });
  await sleep(110);
  assert.equal(localCb.getText(), 'pre-existing-local-clipboard');
  assert.equal(mock.getHostText(), 'pre-existing-host-clipboard');
  assert.equal(localCb.getWriteCount(), 0);
  assert.ok(mock.requests.some(r => r.method === 'GET' && r.search.includes('meta_only=1')));
  assert.equal(mock.requests.filter(r => r.method === 'PUT').length, 0);

  // 2. Local -> Host push with zero echo back
  localCb.setText('copied on client 你好');
  await sleep(120);
  assert.equal(mock.getHostText(), 'copied on client 你好');
  assert.equal(localCb.getWriteCount(), 0);
  assert.equal(mock.requests.filter(r => r.method === 'PUT').length, 1);

  // 3. Host -> Local pull with zero echo back
  mock.setHostText('copied on host 🚀');
  await sleep(120);
  assert.equal(localCb.getText(), 'copied on host 🚀');
  assert.equal(localCb.getWriteCount(), 1);
  assert.equal(mock.requests.filter(r => r.method === 'PUT').length, 1);

  // 4. Re-copying previous text on client still syncs (A -> B -> A round-trip)
  localCb.setText('copied on client 你好');
  await sleep(120);
  assert.equal(mock.getHostText(), 'copied on client 你好');
  assert.equal(mock.requests.filter(r => r.method === 'PUT').length, 2);

  // 5. Concealed local item is never pushed to host
  localCb.setText('my-1password-secret', { 'org.nspasteboard.ConcealedType': Buffer.alloc(0) });
  await sleep(100);
  assert.equal(mock.getHostText(), 'copied on client 你好');
  assert.equal(mock.requests.filter(r => r.method === 'PUT').length, 2);

  // 6. Host 403 backs off polling and recovers automatically when re-enabled
  mock.setEnabled(false);
  await sleep(90);
  assert.equal(sync.getState().hostDisabled, true);
  const reqCountDuringDisable = mock.requests.length;
  await sleep(70);
  // Under 140ms backoff, we shouldn't hammer every 40ms
  assert.ok(mock.requests.length - reqCountDuringDisable <= 1);

  mock.setEnabled(true);
  mock.setHostText('recovered after re-enable');
  await sleep(220);
  assert.equal(sync.getState().hostDisabled, false);
  assert.equal(localCb.getText(), 'recovered after re-enable');

  // 7. 409 transient retry does not stop sync
  mock.setActiveStream(false);
  await sleep(90);
  assert.equal(sync.isActive(), true);
  mock.setActiveStream(true);
  mock.setHostText('after transient 409');
  await sleep(120);
  assert.equal(localCb.getText(), 'after transient 409');

  // 8. 404 legacy host stops sync cleanly
  mock.setUnsupported404(true);
  await sleep(100);
  assert.equal(sync.isActive(), false);

  // 9. Verify no clipboard text content ever appeared in logs
  const joinedLogs = logs.join('\n');
  for (const secret of [
    'pre-existing-local-clipboard',
    'pre-existing-host-clipboard',
    'copied on client',
    'copied on host',
    'my-1password-secret',
    'recovered after re-enable',
    'after transient 409'
  ]) {
    assert.equal(joinedLogs.includes(secret), false, `log leaked clipboard text: ${secret}`);
  }
});
