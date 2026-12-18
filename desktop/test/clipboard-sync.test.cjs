const assert = require('node:assert/strict');
const fs = require('node:fs');
const https = require('node:https');
const path = require('node:path');
const { once } = require('node:events');
const { test } = require('node:test');

const {
  createClipboardSyncController,
  createClipboardSyncLifecycle,
  hasConcealedClipboardFormat,
  osClipboardFormat,
  readLocalTextSnapshot,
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

test('hasConcealedClipboardFormat recognizes macOS and Windows markers accurately', async () => {
  const cb = createFakeClipboard('secret');
  assert.equal(await hasConcealedClipboardFormat(cb), false);

  for (const fmt of [
    'org.nspasteboard.ConcealedType',
    'org.nspasteboard.TransientType',
    'org.nspasteboard.AutoGeneratedType',
    'com.agilebits.onepassword',
    'ExcludeClipboardContentFromMonitorProcessing',
    'Clipboard Viewer Ignore'
  ]) {
    cb.setText('secret', { [fmt]: Buffer.alloc(0) });
    assert.equal(await hasConcealedClipboardFormat(cb), true, `expected concealed for ${fmt}`);
  }

  // Windows DWORD 0 = concealed, DWORD 1 = allowed
  const dwordZero = Buffer.alloc(4);
  dwordZero.writeUInt32LE(0, 0);
  const dwordOne = Buffer.alloc(4);
  dwordOne.writeUInt32LE(1, 0);

  cb.setText('secret', { CanIncludeInClipboardHistory: dwordZero });
  assert.equal(await hasConcealedClipboardFormat(cb), true);

  cb.setText('normal', { CanIncludeInClipboardHistory: dwordOne });
  assert.equal(await hasConcealedClipboardFormat(cb), false);

  cb.setText('secret', { CanUploadToCloudClipboard: dwordZero });
  assert.equal(await hasConcealedClipboardFormat(cb), true);

  cb.setText('normal', { CanUploadToCloudClipboard: dwordOne });
  assert.equal(await hasConcealedClipboardFormat(cb), false);
});

test('Electron 45 async Promise clipboard API syncs bidirectionally and honors osclipboard concealed formats', async (t) => {
  let text = 'pre-existing-local';
  const osFormats = new Map();
  let writeFailuresRemaining = 0;

  // Mirrors Electron 45's W3C-style async clipboard (no readBuffer, all methods return Promises).
  // Uses microtask yields instead of setTimeout(1) so Windows ~15.6 ms timer granularity does not
  // stretch each readLocalTextSnapshot() call to ~140 ms.
  const electron45Clipboard = {
    async has(mime) {
      await Promise.resolve();
      return osFormats.has(mime);
    },
    async read() {
      await Promise.resolve();
      const types = ['text/plain', ...osFormats.keys()];
      return [{
        types,
        async getType(type) {
          const val = osFormats.get(type);
          if (!val) throw new Error(`missing type ${type}`);
          return {
            async arrayBuffer() {
              return val.buffer.slice(val.byteOffset, val.byteOffset + val.byteLength);
            }
          };
        }
      }];
    },
    async readText() {
      await Promise.resolve();
      return text;
    },
    async writeText(next) {
      await Promise.resolve();
      if (writeFailuresRemaining > 0) {
        writeFailuresRemaining -= 1;
        throw new Error('transient async clipboard lock');
      }
      osFormats.clear();
      text = String(next);
    }
  };

  // Verify Promise<false> from has() is NOT falsely treated as concealed, and osclipboard markers work.
  assert.equal(await hasConcealedClipboardFormat(electron45Clipboard), false);
  const initialSnap = await readLocalTextSnapshot(electron45Clipboard);
  assert.equal(initialSnap.status, 'ok');
  assert.equal(initialSnap.text, 'pre-existing-local');

  osFormats.set(osClipboardFormat('org.nspasteboard.ConcealedType'), Buffer.alloc(0));
  assert.equal(await hasConcealedClipboardFormat(electron45Clipboard), true);
  osFormats.clear();

  const dwordZero = Buffer.alloc(4);
  dwordZero.writeUInt32LE(0, 0);
  const dwordOne = Buffer.alloc(4);
  dwordOne.writeUInt32LE(1, 0);

  osFormats.set(osClipboardFormat('CanIncludeInClipboardHistory'), dwordZero);
  assert.equal(await hasConcealedClipboardFormat(electron45Clipboard), true);
  osFormats.set(osClipboardFormat('CanIncludeInClipboardHistory'), dwordOne);
  assert.equal(await hasConcealedClipboardFormat(electron45Clipboard), false);
  osFormats.clear();

  const mock = createMockHostClipboardServer('pre-existing-host');
  mock.server.listen(0, '127.0.0.1');
  await once(mock.server, 'listening');
  t.after(() => mock.server.close());

  const { port } = mock.server.address();
  const endpoint = { host: '127.0.0.1', httpPort: port + 5, httpsPort: port, serverCertPem: issued.cert };
  const identity = { uniqueId: '0123456789abcdef', certPem: other.cert, keyPem: other.key };

  const sync = createClipboardSyncController({
    clipboard: electron45Clipboard,
    fetchClipboard,
    pushClipboard,
    localIntervalMs: 25,
    hostIntervalMs: 30
  });
  t.after(() => sync.stop());

  sync.start({ endpoint, identity });
  for (let i = 0; i < 40 && !sync.getState().primed; i += 1) {
    await sleep(15);
  }
  await sleep(40);
  assert.equal(sync.getState().primed, true);

  // Baseline anti-clobber with async readText()
  assert.equal(text, 'pre-existing-local');
  assert.equal(mock.getHostText(), 'pre-existing-host');

  // Local -> Host push works with Electron 45 async clipboard
  text = 'copied-on-mac-electron45';
  for (let i = 0; i < 40 && mock.getHostText() !== 'copied-on-mac-electron45'; i += 1) {
    await sleep(20);
  }
  assert.equal(mock.getHostText(), 'copied-on-mac-electron45');

  // Concealed copy via osclipboard format is skipped
  osFormats.set(osClipboardFormat('org.nspasteboard.ConcealedType'), Buffer.alloc(0));
  text = '1password-secret-token';
  await sleep(90);
  assert.equal(mock.getHostText(), 'copied-on-mac-electron45');
  text = 'copied-on-mac-electron45';
  osFormats.clear();
  // Let any in-flight pollHost that observed preFetchStatus='concealed' finish cleanly as 304
  // before mutating host text so localChangedDuringFetch does not drop the new host revision.
  await sleep(90);

  // Host -> Local pull retries cleanly when async writeText() rejects once
  writeFailuresRemaining = 1;
  mock.setHostText('copied-on-windows-host');
  for (let i = 0; i < 40 && text !== 'copied-on-windows-host'; i += 1) {
    await sleep(20);
  }
  assert.equal(text, 'copied-on-windows-host');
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

test('pollHost retries after transient clipboard.writeText throw and computes sha256 locally ignoring server hash', async (t) => {
  const localCb = createFakeClipboard('initial-local');
  let failNextWrite = true;
  const origWriteText = localCb.writeText.bind(localCb);
  localCb.writeText = (next) => {
    if (failNextWrite) {
      failNextWrite = false;
      throw new Error('transient clipboard lock');
    }
    origWriteText(next);
  };

  const fetchSinceHistory = [];
  let pushCount = 0;
  const sync = createClipboardSyncController({
    clipboard: localCb,
    fetchClipboard: async (_ep, _id, opts = {}) => {
      if (opts.metaOnly) {
        return { httpStatus: 200, headers: {}, data: { revision: 1, has_text: false, hash: '' } };
      }
      fetchSinceHistory.push(opts.since);
      if (opts.since === 2) {
        return { httpStatus: 304, headers: {}, data: null };
      }
      // Deliberately return a spoofed hash matching nothing / wrong digest.
      return {
        httpStatus: 200,
        headers: {},
        data: {
          revision: 2,
          has_text: true,
          text: 'host-text-retry',
          hash: '0'.repeat(64)
        }
      };
    },
    pushClipboard: async () => {
      pushCount += 1;
      return { httpStatus: 200, headers: {}, data: { revision: 3, applied: true } };
    },
    localIntervalMs: 25,
    hostIntervalMs: 30
  });
  t.after(() => sync.stop());

  sync.start({ endpoint: { host: '127.0.0.1', httpsPort: 47984 }, identity: { uniqueId: 'u' } });
  await sleep(160);

  // First GET?since=1 threw in writeText -> revision stayed 1 -> second GET?since=1 succeeded -> third GET?since=2 got 304.
  assert.ok(fetchSinceHistory.filter(s => s === 1).length >= 2, `expected retry at since=1, got ${JSON.stringify(fetchSinceHistory)}`);
  assert.ok(fetchSinceHistory.includes(2), `expected advancement to since=2 after write succeeded, got ${JSON.stringify(fetchSinceHistory)}`);
  assert.equal(localCb.getText(), 'host-text-retry');
  assert.equal(sync.getState().lastHostRevision, 2);
  // Local sha256 matched applied text, so pollLocal must NOT echo it back to host despite spoofed server hash!
  assert.equal(pushCount, 0);
});

test('pollHost vs pollLocal race preserves fresh local copy and never regresses lastHostRevision', async (t) => {
  const localCb = createFakeClipboard('baseline-local');
  let releaseDelayedGet = null;
  let getCount = 0;
  let pushedTexts = [];

  const sync = createClipboardSyncController({
    clipboard: localCb,
    fetchClipboard: async (_ep, _id, opts = {}) => {
      if (opts.metaOnly) {
        return { httpStatus: 200, headers: {}, data: { revision: 5, has_text: false, hash: '' } };
      }
      getCount += 1;
      if (getCount === 1) {
        await new Promise(resolve => { releaseDelayedGet = resolve; });
        // Returns revision 6 with stale host text while user copied locally during the GET.
        return {
          httpStatus: 200,
          headers: {},
          data: {
            revision: 6,
            has_text: true,
            text: 'stale-host-text',
            hash: sha256Hex('stale-host-text')
          }
        };
      }
      return { httpStatus: 304, headers: {}, data: null };
    },
    pushClipboard: async (_ep, _id, text) => {
      pushedTexts.push(text);
      return { httpStatus: 200, headers: {}, data: { revision: 7, applied: true } };
    },
    localIntervalMs: 20,
    hostIntervalMs: 25
  });
  t.after(() => sync.stop());

  sync.start({ endpoint: { host: '127.0.0.1', httpsPort: 47984 }, identity: { uniqueId: 'u' } });
  // Wait until delayed GET #1 is in flight.
  for (let i = 0; i < 40 && !releaseDelayedGet; i += 1) {
    await sleep(10);
  }
  assert.ok(releaseDelayedGet, 'expected first pollHost GET to be in flight');

  // User copies fresh local text while GET #1 is still in flight; pollLocal pushes rev 7!
  localCb.setText('fresh-local-copy');
  await sleep(60);
  assert.deepEqual(pushedTexts, ['fresh-local-copy']);
  assert.equal(sync.getState().lastHostRevision, 7);

  // Now release stale GET #1 (rev 6 < rev 7): must NOT clobber local clipboard or regress lastHostRevision!
  releaseDelayedGet();
  await sleep(60);
  assert.equal(localCb.getText(), 'fresh-local-copy');
  assert.equal(localCb.getWriteCount(), 0);
  assert.equal(sync.getState().lastHostRevision, 7);
});

test('pollHost skips clobbering local clipboard when local text changes mid-GET before pollLocal ticks', async (t) => {
  const localCb = createFakeClipboard('before-get');
  let releaseGet = null;
  let getCount = 0;

  const sync = createClipboardSyncController({
    clipboard: localCb,
    fetchClipboard: async (_ep, _id, opts = {}) => {
      if (opts.metaOnly) {
        return { httpStatus: 200, headers: {}, data: { revision: 1, has_text: false, hash: '' } };
      }
      getCount += 1;
      if (getCount === 1) {
        await new Promise(resolve => { releaseGet = resolve; });
        return {
          httpStatus: 200,
          headers: {},
          data: { revision: 2, has_text: true, text: 'from-host', hash: sha256Hex('from-host') }
        };
      }
      return { httpStatus: 304, headers: {}, data: null };
    },
    pushClipboard: async () => ({ httpStatus: 200, headers: {}, data: { revision: 3, applied: true } }),
    localIntervalMs: 5000, // Deliberately long so pollLocal does NOT tick before GET finishes.
    hostIntervalMs: 25
  });
  t.after(() => sync.stop());

  sync.start({ endpoint: { host: '127.0.0.1', httpsPort: 47984 }, identity: { uniqueId: 'u' } });
  for (let i = 0; i < 40 && !releaseGet; i += 1) {
    await sleep(10);
  }
  assert.ok(releaseGet);

  // Local clipboard changes during GET before pollLocal ever runs.
  localCb.setText('copied-during-get');
  releaseGet();
  await sleep(60);

  assert.equal(localCb.getText(), 'copied-during-get');
  assert.equal(localCb.getWriteCount(), 0);
});

test('local clipboard clear resets lastSentToHostHash and hostDisabled suppresses redundant PUTs without resetting backoff', async (t) => {
  const localCb = createFakeClipboard('start');
  let hostRevision = 1;
  let hostText = '';
  let hostDisabled = false;
  let putCalls = 0;
  let getCallsWhileDisabled = 0;

  const sync = createClipboardSyncController({
    clipboard: localCb,
    fetchClipboard: async (_ep, _id, opts = {}) => {
      if (hostDisabled) {
        getCallsWhileDisabled += 1;
        return { httpStatus: 403, headers: {}, data: { error: 'clipboard_disabled', enabled: false } };
      }
      if (opts.metaOnly) {
        return { httpStatus: 200, headers: {}, data: { revision: hostRevision, has_text: false, hash: '' } };
      }
      if (opts.since === hostRevision) {
        return { httpStatus: 304, headers: {}, data: null };
      }
      return {
        httpStatus: 200,
        headers: {},
        data: { revision: hostRevision, has_text: Boolean(hostText), text: hostText, hash: hostText ? sha256Hex(hostText) : '' }
      };
    },
    pushClipboard: async (_ep, _id, text) => {
      putCalls += 1;
      if (hostDisabled) {
        return { httpStatus: 403, headers: {}, data: { error: 'clipboard_disabled', enabled: false } };
      }
      hostText = text;
      hostRevision += 1;
      return { httpStatus: 200, headers: {}, data: { revision: hostRevision, applied: true } };
    },
    localIntervalMs: 20,
    hostIntervalMs: 25,
    disabledBackoffMs: 180
  });
  t.after(() => sync.stop());

  sync.start({ endpoint: { host: '127.0.0.1', httpsPort: 47984 }, identity: { uniqueId: 'u' } });
  await sleep(60);

  // Push 'alpha' from client to host.
  localCb.setText('alpha');
  await sleep(60);
  assert.equal(putCalls, 1);

  // Clear local clipboard (clears lastSentToHostHash), then host bumps rev with 'alpha'.
  localCb.setText('');
  await sleep(40);
  hostText = 'alpha';
  hostRevision += 1;
  await sleep(60);
  assert.equal(localCb.getText(), 'alpha', 'clearing local clipboard must allow receiving previously sent text from host');

  // Now disable host and verify pollLocal fires ZERO PUTs and does NOT reset the 180ms backoff timer.
  hostDisabled = true;
  await sleep(50);
  assert.equal(sync.getState().hostDisabled, true);
  const putsBefore = putCalls;
  const getsBefore = getCallsWhileDisabled;

  localCb.setText('copy-1-while-disabled');
  await sleep(40);
  localCb.setText('copy-2-while-disabled');
  await sleep(40);
  assert.equal(putCalls, putsBefore, 'pollLocal must not send PUTs while hostDisabled is true');
  assert.equal(getCallsWhileDisabled, getsBefore, 'local copies must not reset or accelerate 403 backoff timer');
});

test('fetchClipboard supports JSON-escaped 1 MiB UTF-8 payloads larger than 2 MiB up to 8 MiB', async (t) => {
  // 500 KiB of ASCII 0x01 control chars -> JSON-escapes to ~3 MiB (> old 2 MiB limit, < 8 MiB limit).
  const escapedSource = '\x01'.repeat(500 * 1024);
  const payload = JSON.stringify({
    version: 1,
    enabled: true,
    revision: 42,
    has_text: true,
    mime: 'text/plain; charset=utf-8',
    hash: sha256Hex(escapedSource),
    text: escapedSource
  });
  assert.ok(Buffer.byteLength(payload, 'utf8') > 2 * 1024 * 1024);
  assert.ok(Buffer.byteLength(payload, 'utf8') < 8 * 1024 * 1024);

  const server = https.createServer({
    cert: issued.cert,
    key: issued.key,
    requestCert: true,
    rejectUnauthorized: false
  }, (_req, res) => {
    res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store' });
    res.end(payload);
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => server.close());

  const { port } = server.address();
  const res = await fetchClipboard(
    { host: '127.0.0.1', httpPort: port + 5, httpsPort: port, serverCertPem: issued.cert },
    { uniqueId: '0123456789abcdef', certPem: other.cert, keyPem: other.key }
  );
  assert.equal(res.httpStatus, 200);
  assert.equal(res.data?.revision, 42);
  assert.equal(res.data?.text, escapedSource);
});

test('createClipboardSyncLifecycle does not restart after 404 on stats updates and stops immediately on app_quit mid-stream', async () => {
  let phase = 'streaming';
  let enabled = true;
  let activeSession = {
    hostId: 'host-1',
    endpoint: { host: '127.0.0.1', httpsPort: 47984, hostHeader: '' }
  };
  let controllerActive = false;
  let startCount = 0;
  const stopReasons = [];

  const fakeController = {
    start() {
      startCount += 1;
      controllerActive = true;
    },
    stop(reason = '') {
      controllerActive = false;
      stopReasons.push(reason);
    },
    isActive() {
      return controllerActive;
    }
  };

  const lifecycle = createClipboardSyncLifecycle({
    controller: fakeController,
    getPhase: () => phase,
    isEnabled: () => enabled,
    getActiveSession: () => activeSession,
    ensureIdentity: async () => ({ uniqueId: 'id-1', certPem: 'c', keyPem: 'k' })
  });

  // Initial stream start triggers controller.start once.
  lifecycle.sync('stream_phase_changed');
  await sleep(10);
  assert.equal(startCount, 1);
  assert.equal(controllerActive, true);

  // Legacy host returns 404 -> controller stops itself, but sessionKey remains pinned.
  fakeController.stop('host_unsupported_404');
  assert.equal(controllerActive, false);

  // Repeated 1 Hz player.onChange stats updates must NOT restart clipboard sync!
  for (let i = 0; i < 5; i += 1) {
    lifecycle.sync('stream_phase_changed');
  }
  await sleep(10);
  assert.equal(startCount, 1);

  // Client toggles clipboardSync OFF -> ON: resets sessionKey and allows restart.
  enabled = false;
  lifecycle.sync('client_toggle_off');
  assert.equal(lifecycle.getSessionKey(), '');
  enabled = true;
  lifecycle.sync('');
  await sleep(10);
  assert.equal(startCount, 2);
  assert.equal(controllerActive, true);

  // Quitting mid-stream while phase is STILL 'streaming' and activeSession is STILL set must stop immediately!
  lifecycle.stop('app_quit');
  assert.equal(controllerActive, false);
  assert.equal(lifecycle.getSessionKey(), '');
  assert.equal(stopReasons.at(-1), 'app_quit');

  // Reconnecting after stream stop starts fresh again.
  phase = 'idle';
  activeSession = null;
  lifecycle.sync('stream_phase_changed');
  phase = 'streaming';
  activeSession = { hostId: 'host-1', endpoint: { host: '127.0.0.1', httpsPort: 47984, hostHeader: '' } };
  lifecycle.sync('stream_phase_changed');
  await sleep(10);
  assert.equal(startCount, 3);

  // Verify main.cjs wires quitGuard to stopClipboardSync('app_quit') directly (not syncClipboardLifecycle).
  const mainSource = fs.readFileSync(path.join(__dirname, '..', 'main.cjs'), 'utf8');
  assert.ok(mainSource.includes("run: () => stopClipboardSync('app_quit')"));
  assert.equal(mainSource.includes("syncClipboardLifecycle('app_quit')"), false);
});

test('fetchClipboard and pushClipboard normalize Sunshine unpaired HTTP 200 XML 401 and stop polling', async (t) => {
  let requests = 0;
  const server = https.createServer({
    cert: issued.cert,
    key: issued.key,
    requestCert: true,
    rejectUnauthorized: false
  }, (_req, res) => {
    requests += 1;
    res.writeHead(200, { 'Content-Type': 'application/xml' });
    res.end('<?xml version="1.0" encoding="utf-8"?><root status_code="401" query=""/>');
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => server.close());

  const { port } = server.address();
  const endpoint = { host: '127.0.0.1', httpPort: port + 5, httpsPort: port, serverCertPem: issued.cert };
  const identity = { uniqueId: '0123456789abcdef', certPem: other.cert, keyPem: other.key };

  const getRes = await fetchClipboard(endpoint, identity, { metaOnly: true });
  assert.equal(getRes.httpStatus, 401);
  assert.equal(getRes.data?.error, 'device_not_paired');

  const putRes = await pushClipboard(endpoint, identity, 'secret');
  assert.equal(putRes.httpStatus, 401);
  assert.equal(putRes.data?.error, 'device_not_paired');

  requests = 0;
  const logs = [];
  const localCb = createFakeClipboard('local');
  const sync = createClipboardSyncController({
    clipboard: localCb,
    fetchClipboard,
    pushClipboard,
    localIntervalMs: 25,
    hostIntervalMs: 25,
    onLog: (m) => logs.push(m)
  });
  t.after(() => sync.stop());

  sync.start({ endpoint, identity });
  await sleep(120);
  assert.equal(sync.isActive(), false, 'controller must stop immediately on unpaired 401');
  assert.equal(sync.getState().primed, false);
  assert.equal(requests, 1, 'controller must not keep polling after unpaired 401');
  assert.ok(logs.some(l => l.includes('host_unpaired_401')));
});

test('non-JSON HTTP 200 responses never prime baseline or reset lastHostRevision', async (t) => {
  const localCb = createFakeClipboard('local-text');
  let call = 0;
  const sync = createClipboardSyncController({
    clipboard: localCb,
    fetchClipboard: async (_ep, _id, opts = {}) => {
      call += 1;
      if (opts.metaOnly) {
        if (call === 1) return { httpStatus: 200, headers: {}, data: null };
        return { httpStatus: 200, headers: {}, data: { revision: 9, has_text: false, hash: '' } };
      }
      return { httpStatus: 200, headers: {}, data: null };
    },
    pushClipboard: async () => ({ httpStatus: 200, headers: {}, data: null }),
    localIntervalMs: 200,
    hostIntervalMs: 25
  });
  t.after(() => sync.stop());

  sync.start({ endpoint: { host: '127.0.0.1', httpsPort: 47984 }, identity: { uniqueId: 'u' } });
  await sleep(120);
  assert.equal(sync.getState().primed, true);
  assert.equal(sync.getState().lastHostRevision, 9);
  assert.equal(localCb.getText(), 'local-text');
});

test('hostWriteInFlight and hostWriteSeq prevent stale mid-read pollLocal and mid-writeText echoes', async (t) => {
  // Case A: pollLocal is mid-await readText() while pollHost completes async writeText('from-host').
  // Resumed pollLocal must discard its stale snapshot and NOT push 'old-local' back to host.
  let textA = 'old-local';
  let releaseSlowLocalRead = null;
  let readCallsA = 0;
  let hostRevA = 1;
  let pushedA = [];
  let hostSentA = false;

  const cbA = {
    async has() { return false; },
    async readText() {
      readCallsA += 1;
      // Call 1 = primeLocalBaseline (0ms); Call 2 = first pollLocal tick (~10ms, before pollHost at 45ms).
      if (readCallsA === 2) {
        const stale = textA;
        await new Promise(resolve => { releaseSlowLocalRead = resolve; });
        return stale;
      }
      return textA;
    },
    async writeText(next) {
      textA = String(next);
    }
  };

  const syncA = createClipboardSyncController({
    clipboard: cbA,
    fetchClipboard: async (_ep, _id, opts = {}) => {
      if (opts.metaOnly) {
        return { httpStatus: 200, headers: {}, data: { revision: hostRevA, has_text: false, hash: '' } };
      }
      if (!hostSentA) {
        hostSentA = true;
        hostRevA = 2;
        return {
          httpStatus: 200,
          headers: {},
          data: { revision: hostRevA, has_text: true, text: 'from-host', hash: sha256Hex('from-host') }
        };
      }
      return { httpStatus: 304, headers: {}, data: null };
    },
    pushClipboard: async (_ep, _id, pushed) => {
      pushedA.push(pushed);
      hostRevA += 1;
      return { httpStatus: 200, headers: {}, data: { revision: hostRevA, applied: true } };
    },
    localIntervalMs: 10,
    hostIntervalMs: 45
  });
  t.after(() => syncA.stop());

  syncA.start({ endpoint: { host: '127.0.0.1', httpsPort: 47984 }, identity: { uniqueId: 'u' } });
  for (let i = 0; i < 40 && !releaseSlowLocalRead; i += 1) {
    await sleep(10);
  }
  assert.ok(releaseSlowLocalRead, 'expected pollLocal readText to be suspended');
  // Wait for pollHost to write 'from-host' while pollLocal is suspended in readText().
  for (let i = 0; i < 40 && textA !== 'from-host'; i += 1) {
    await sleep(10);
  }
  assert.equal(textA, 'from-host');
  releaseSlowLocalRead();
  await sleep(80);
  assert.deepEqual(pushedA, [], 'stale mid-read pollLocal must not overwrite host with pre-write local text');

  // Case B: pollLocal ticks while pollHost's async writeText() has mutated OS clipboard but not yet settled.
  let textB = 'initial-b';
  let releaseWriteB = null;
  let pushedB = [];
  let hostSentB = false;

  const cbB = {
    async has() { return false; },
    async readText() { return textB; },
    async writeText(next) {
      textB = String(next); // OS clipboard visibly changes before Promise resolves
      await new Promise(resolve => { releaseWriteB = resolve; });
    }
  };

  const syncB = createClipboardSyncController({
    clipboard: cbB,
    fetchClipboard: async (_ep, _id, opts = {}) => {
      if (opts.metaOnly) {
        return { httpStatus: 200, headers: {}, data: { revision: 1, has_text: false, hash: '' } };
      }
      if (!hostSentB) {
        hostSentB = true;
        return {
          httpStatus: 200,
          headers: {},
          data: { revision: 2, has_text: true, text: 'from-host-b', hash: sha256Hex('from-host-b') }
        };
      }
      return { httpStatus: 304, headers: {}, data: null };
    },
    pushClipboard: async (_ep, _id, pushed) => {
      pushedB.push(pushed);
      return { httpStatus: 200, headers: {}, data: { revision: 3, applied: true } };
    },
    localIntervalMs: 10,
    hostIntervalMs: 20
  });
  t.after(() => syncB.stop());

  syncB.start({ endpoint: { host: '127.0.0.1', httpsPort: 47984 }, identity: { uniqueId: 'u' } });
  for (let i = 0; i < 40 && !releaseWriteB; i += 1) {
    await sleep(10);
  }
  assert.ok(releaseWriteB, 'expected pollHost writeText to be in flight');
  // Let several localIntervalMs ticks fire while writeText() is settling.
  await sleep(60);
  releaseWriteB();
  await sleep(60);
  assert.equal(textB, 'from-host-b');
  assert.deepEqual(pushedB, [], 'pollLocal must not echo newly written host text while writeText is settling');
});
