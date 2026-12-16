const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const { test } = require('node:test');
const {
  createDiagnosticsLog,
  LOG_SOURCES,
  redactLogLine
} = require('../lib/diagnostics-log.cjs');

test('redactLogLine scrubs rikey, riKeyHex, password, pin, and PEM private keys', () => {
  const secretHex = '0123456789ABCDEF0123456789ABCDEF';
  assert.equal(
    redactLogLine(`GET /launch?rikey=${secretHex}&rikeyid=42`),
    'GET /launch?rikey=[REDACTED]&rikeyid=42'
  );
  assert.equal(
    redactLogLine(`{"type":"start","riKeyHex":"${secretHex}","width":1920}`),
    '{"type":"start","riKeyHex":"[REDACTED]","width":1920}'
  );
  assert.equal(
    redactLogLine('{"username":"side-lantern","password":"super-secret-password"}'),
    '{"username":"side-lantern","password":"[REDACTED]"}'
  );
  assert.equal(
    redactLogLine('POST /pair?pin=4829&client=mac'),
    'POST /pair?pin=[REDACTED]&client=mac'
  );
  assert.equal(
    redactLogLine('{"pin":"9876"}'),
    '{"pin":"[REDACTED]"}'
  );
  assert.equal(
    redactLogLine('invite token sl-et://v1/eyJuIjoic2wtYWJjZCIsInMiOiJzZWNyZXQifQ copied'),
    'invite token sl-et://v1/[REDACTED] copied'
  );
  assert.equal(
    redactLogLine('{"networkName":"sl-1","networkSecret":"deadbeef01234567"}'),
    '{"networkName":"sl-1","networkSecret":"[REDACTED]"}'
  );
  assert.equal(
    redactLogLine('{"network_name":"sl-1","network_secret":"snake-secret-999"}'),
    '{"network_name":"sl-1","network_secret":"[REDACTED]"}'
  );
  assert.equal(
    redactLogLine('network_secret = "toml-quoted-secret"'),
    'network_secret = "[REDACTED]"'
  );
  assert.equal(
    redactLogLine("network_secret = 'toml-single-secret'"),
    "network_secret = '[REDACTED]'"
  );
  assert.equal(
    redactLogLine('NetworkIdentity { network_name: "sl-1", network_secret: "rust-debug-secret" }'),
    'NetworkIdentity { network_name: "sl-1", network_secret: "[REDACTED]" }'
  );
  assert.equal(
    redactLogLine('NETWORK_SECRET=raw-upper-secret next=ok'),
    'NETWORK_SECRET=[REDACTED] next=ok'
  );
  assert.equal(
    redactLogLine('networkSecret=raw-camel-secret next=ok'),
    'networkSecret=[REDACTED] next=ok'
  );

  const pem = [
    'key dump:',
    '-----BEGIN RSA PRIVATE KEY-----',
    'MIIEowIBAAKCAQEAsecretbodyline1',
    'MIIEowIBAAKCAQEAsecretbodyline2',
    '-----END RSA PRIVATE KEY-----',
    'after key'
  ].join('\n');
  const redactedPem = redactLogLine(pem);
  assert.match(redactedPem, /\[REDACTED PRIVATE KEY\]/);
  assert.equal(redactedPem.includes('secretbodyline1'), false);
  assert.equal(redactedPem.includes('secretbodyline2'), false);
  assert.match(redactedPem, /after key/);
});

test('createDiagnosticsLog redacts streamed secrets, rotates files at maxBytes, and reads across sources', async (t) => {
  const dir = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'sl-diaglog-')));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));

  let tick = 0;
  const diag = createDiagnosticsLog({
    dataDirectory: dir,
    maxBytes: 300,
    now: () => new Date(Date.UTC(2026, 3, 20, 12, 0, tick++))
  });

  // Stream a multi-line PEM private key and JSON secrets through appendChunk
  diag.appendChunk('player', 'decoder setup ok codec=hevc\n');
  diag.appendChunk('player', 'debug {"riKeyHex":"AABBCCDDEEFF00112233445566778899","password":"pw123"}\n');
  diag.appendChunk('player', '-----BEGIN PRIVATE KEY-----\n');
  diag.appendChunk('player', 'SENSITIVE_BASE64_PAYLOAD_SHOULD_NOT_APPEAR\n');
  diag.appendChunk('player', '-----END PRIVATE KEY-----\n');
  diag.appendChunk('player', 'partial-line-start ');
  diag.appendChunk('player', 'and-end pin=1234\n');

  diag.append('tsnet', 'connected direct ip=100.64.0.10');

  // Write enough lines to desktop.log to trigger rotation (> 300 bytes)
  for (let i = 1; i <= 12; i++) {
    diag.append('desktop', `desktop event number ${i} padding-text-for-rotation-check`);
  }

  // Create Sunshine host engine logs with a secret that must be redacted on read
  await fs.mkdir(path.join(dir, 'host', 'config'), { recursive: true });
  await fs.mkdir(path.join(dir, 'host', 'logs'), { recursive: true });
  await fs.writeFile(
    path.join(dir, 'host', 'config', 'sunshine.log'),
    '[2026-04-20 12:00:05.000]: Info: launch url rikey=DEADBEEF12345678\n'
  );
  await fs.writeFile(
    path.join(dir, 'host', 'logs', 'engine-console.log'),
    'console line pin=7788\n'
  );

  await diag.flush();

  // Verify rotation happened for desktop.log -> desktop.log.1
  const rotatedStat = await fs.stat(path.join(dir, 'logs', 'desktop.log.1'));
  const currentStat = await fs.stat(path.join(dir, 'logs', 'desktop.log'));
  assert.ok(rotatedStat.size > 0);
  assert.ok(currentStat.size > 0);

  // Verify player.log on disk contains zero secrets
  const playerDisk = await fs.readFile(path.join(dir, 'logs', 'player.log'), 'utf8');
  assert.equal(playerDisk.includes('AABBCCDDEEFF00112233445566778899'), false);
  assert.equal(playerDisk.includes('pw123'), false);
  assert.equal(playerDisk.includes('SENSITIVE_BASE64_PAYLOAD'), false);
  assert.equal(playerDisk.includes('pin=1234'), false);
  assert.match(playerDisk, /riKeyHex":"\[REDACTED\]/);
  assert.match(playerDisk, /\[REDACTED PRIVATE KEY\]/);
  assert.match(playerDisk, /partial-line-start and-end pin=\[REDACTED\]/);

  // Verify tail reading across rotation boundary for desktop
  const desktopTail = await diag.readLogs({ source: 'desktop', maxLines: 5 });
  assert.deepEqual(desktopTail.sources, [...LOG_SOURCES]);
  assert.equal(desktopTail.entries.length, 5);
  assert.match(desktopTail.entries[4].text, /desktop event number 12/);

  // Verify sunshine source reads both sunshine.log and engine-console.log redacted
  const sunshineLogs = await diag.readLogs({ source: 'sunshine', maxLines: 20 });
  assert.equal(sunshineLogs.entries.length, 2);
  assert.equal(sunshineLogs.entries.some((e) => e.text.includes('DEADBEEF12345678')), false);
  assert.equal(sunshineLogs.entries.some((e) => e.text.includes('pin=7788')), false);
  assert.match(sunshineLogs.entries[0].text, /rikey=\[REDACTED\]/);
  assert.match(sunshineLogs.entries[1].text, /pin=\[REDACTED\]/);

  // Verify 'all' aggregates sources and respects maxLines
  const allLogs = await diag.readLogs({ source: 'all', maxLines: 10 });
  assert.ok(allLogs.entries.length <= 10);
  assert.ok(allLogs.entries.some((e) => e.source === 'desktop'));

  // Export diagnostic bundle
  const bundlePath = path.join(dir, 'export', 'SideLantern-diagnostics-test.txt');
  const exported = await diag.exportDiagnosticBundle({
    targetFile: bundlePath,
    summary: {
      appVersion: '0.1.0',
      platform: 'darwin',
      note: 'rikey=CAFEBABE12345678'
    }
  });
  assert.equal(exported.filePath, bundlePath);
  assert.ok(exported.bytes > 0);

  const report = await fs.readFile(bundlePath, 'utf8');
  assert.match(report, /=== SideLantern Diagnostic Report ===/);
  assert.match(report, /appVersion: 0\.1\.0/);
  assert.match(report, /=== \[desktop\]/);
  assert.match(report, /=== \[player\]/);
  assert.match(report, /=== \[tsnet\]/);
  assert.match(report, /=== \[sunshine\]/);
  assert.equal(report.includes('CAFEBABE12345678'), false);
  assert.equal(report.includes('DEADBEEF12345678'), false);
  assert.equal(report.includes('SENSITIVE_BASE64_PAYLOAD'), false);
});
