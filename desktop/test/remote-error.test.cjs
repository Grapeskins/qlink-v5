const assert = require('node:assert/strict');
const { test } = require('node:test');
const {
  classifyRemoteError,
  extractErrorDetails,
  formatRemoteError,
  isLoopbackHostString,
  resolveHostLabel,
  sanitizeLoopbackAddress,
  toFriendlyRemoteError
} = require('../lib/remote-error.cjs');

test('formats ECONNREFUSED on overlay loopback proxy without leaking 127.0.0.1:<port> in zh-CN and en', () => {
  const err = Object.assign(new Error('connect ECONNREFUSED 127.0.0.1:54321'), { code: 'ECONNREFUSED' });

  const zh = formatRemoteError(err, {
    hostName: 'Mac-Studio',
    hostAddress: '100.64.0.21',
    isOverlay: true,
    language: 'zh-CN'
  });
  assert.match(zh, /Mac-Studio/);
  assert.match(zh, /离线|退出/);
  assert.equal(zh.includes('127.0.0.1'), false);
  assert.equal(zh.includes('54321'), false);
  assert.equal(zh.includes('ECONNREFUSED'), false);

  const en = formatRemoteError(err, {
    hostName: 'Mac-Studio',
    hostAddress: '100.64.0.21',
    isOverlay: true,
    language: 'en'
  });
  assert.match(en, /Mac-Studio/);
  assert.match(en, /offline|exited/i);
  assert.equal(en.includes('127.0.0.1'), false);
  assert.equal(en.includes('54321'), false);

  // Even without hostName or when hostAddress is loopback, never leaks 127.0.0.1
  const generic = formatRemoteError(err, {
    hostName: '',
    hostAddress: '127.0.0.1',
    isOverlay: true,
    language: 'en'
  });
  assert.match(generic, /remote host/i);
  assert.equal(generic.includes('127.0.0.1'), false);
  assert.equal(generic.includes('54321'), false);
});

test('handles socket hang up, ECONNRESET, EPIPE, AggregateError, and TLS socket disconnect', () => {
  const cases = [
    Object.assign(new Error('socket hang up'), { code: 'ECONNRESET' }),
    Object.assign(new Error('read ECONNRESET'), { code: 'ECONNRESET' }),
    Object.assign(new Error('write EPIPE'), { code: 'EPIPE' }),
    new Error('Client network socket disconnected before secure TLS connection was established'),
    new AggregateError(
      [Object.assign(new Error('connect ECONNREFUSED 127.0.0.1:51234'), { code: 'ECONNREFUSED' })],
      ''
    )
  ];

  for (const err of cases) {
    assert.equal(classifyRemoteError(err, { isOverlay: true }), 'connection_failed');
    const formatted = formatRemoteError(err, {
      hostName: 'Office PC',
      hostAddress: '100.64.0.8',
      isOverlay: true,
      language: 'en'
    });
    assert.match(formatted, /Office PC/);
    assert.match(formatted, /offline|exited/i);
    assert.equal(formatted.includes('127.0.0.1'), false);
  }
});

test('formats timeout errors cleanly without leaking query parameters or rikey', () => {
  const secretQueryErr = new Error(
    'GameStream request timed out (/resume?uniqueid=0123456789abcdef&rikey=DEADBEEF00112233445566778899AABB&rikeyid=42).'
  );
  assert.equal(classifyRemoteError(secretQueryErr, { isOverlay: true }), 'timeout');

  const zh = formatRemoteError(secretQueryErr, {
    hostName: 'Studio-Mac',
    hostAddress: '100.64.0.5',
    isOverlay: true,
    language: 'zh-CN'
  });
  assert.match(zh, /Studio-Mac/);
  assert.match(zh, /超时/);
  assert.equal(zh.includes('/resume'), false);
  assert.equal(zh.includes('uniqueid'), false);
  assert.equal(zh.includes('rikey'), false);
  assert.equal(zh.includes('DEADBEEF'), false);

  const etimedout = Object.assign(new Error('connect ETIMEDOUT 192.168.1.42:47989'), { code: 'ETIMEDOUT' });
  const en = formatRemoteError(etimedout, {
    hostName: '',
    hostAddress: '192.168.1.42',
    isOverlay: false,
    language: 'en'
  });
  assert.match(en, /192\.168\.1\.42/);
  assert.match(en, /timed out/i);
  assert.equal(en.includes('ETIMEDOUT'), false);
});

test('formats EHOSTUNREACH and ENETUNREACH as unreachable in zh-CN and en', () => {
  const hostUnreach = Object.assign(new Error('connect EHOSTUNREACH 192.168.1.99:47989'), { code: 'EHOSTUNREACH' });
  const netUnreach = Object.assign(new Error('connect ENETUNREACH 100.64.0.44:47989'), { code: 'ENETUNREACH' });

  assert.equal(classifyRemoteError(hostUnreach), 'unreachable');
  assert.equal(classifyRemoteError(netUnreach, { isOverlay: true }), 'unreachable');

  const zh = formatRemoteError(hostUnreach, {
    hostName: 'Home-PC',
    hostAddress: '192.168.1.99',
    isOverlay: false,
    language: 'zh-CN'
  });
  assert.match(zh, /Home-PC/);
  assert.match(zh, /无法访问/);

  const en = formatRemoteError(netUnreach, {
    hostName: 'Work-Mac',
    hostAddress: '100.64.0.44',
    isOverlay: true,
    language: 'en'
  });
  assert.match(en, /Work-Mac/);
  assert.match(en, /cannot reach/i);
});

test('preserves application and protocol domain errors untouched', () => {
  const preserved = [
    new Error('PIN mismatch or remote host verification failed.'),
    Object.assign(new Error('Remote host TLS certificate does not match paired identity.'), {
      code: 'SIDELANTERN_CERT_MISMATCH'
    }),
    Object.assign(new Error('A pairing session with this uniqueid already exists'), {
      statusCode: 400
    }),
    new Error('GameStream request aborted.'),
    Object.assign(new Error('Port 47989 is already in use'), { code: 'PORT_CONFLICT' }),
    Object.assign(new Error('原生播放器（sidelantern-player）尚未安装或构建。'), {
      code: 'PLAYER_BINARY_MISSING'
    }),
    new Error('PIN did not match or timed out. Please start pairing again on the client.'),
    new Error('RTSP handshake failed (error -1)')
  ];

  for (const err of preserved) {
    assert.equal(classifyRemoteError(err, { isOverlay: true }), null);
    const wrapped = toFriendlyRemoteError(err, {
      hostName: 'Mac-Studio',
      hostAddress: '100.64.0.21',
      isOverlay: true,
      language: 'zh-CN'
    });
    assert.equal(wrapped, err, `expected preserved error instance for: ${err.message}`);
    assert.equal(wrapped.message, err.message);
  }
});

test('distinguishes overlay vs non-overlay loopback sanitization and preserves raw diagnostics in toFriendlyRemoteError', () => {
  // Overlay error mentioning localhost:<port> or rtsp://127.0.0.1:<port>
  const rtspLoopback = new Error('RTSP DESCRIBE failed for rtsp://127.0.0.1:50003 (error -1)');
  const formattedOverlay = formatRemoteError(rtspLoopback, {
    hostName: 'Studio-PC',
    hostAddress: '100.64.0.21',
    isOverlay: true,
    language: 'en'
  });
  assert.match(formattedOverlay, /Studio-PC/);
  assert.equal(formattedOverlay.includes('127.0.0.1'), false);
  assert.equal(formattedOverlay.includes('50003'), false);

  // Non-transport error that somehow still references 127.0.0.1:<port> for a remote host gets scrubbed
  const unexpectedLoopback = new Error('Unexpected response from localhost:54321');
  const scrubbed = formatRemoteError(unexpectedLoopback, {
    hostName: 'Studio-PC',
    hostAddress: '100.64.0.21',
    isOverlay: false,
    language: 'en'
  });
  assert.equal(scrubbed, 'Unexpected response from Studio-PC');
  assert.equal(scrubbed.includes('localhost:54321'), false);

  // Explicit non-overlay local target keeps non-transport message untouched
  const localMsg = new Error('Custom debug message for 127.0.0.1:47989');
  assert.equal(
    formatRemoteError(localMsg, {
      hostName: 'Local',
      hostAddress: '127.0.0.1',
      isOverlay: false,
      language: 'en'
    }),
    'Custom debug message for 127.0.0.1:47989'
  );

  // sanitizeLoopbackAddress handles IPv4 loopback, localhost, and IPv6 loopback without touching LAN IPs
  assert.equal(
    sanitizeLoopbackAddress('err 127.0.0.1:54321 and [::1]:54322 and 192.168.127.1:47989', 'Mac-Studio'),
    'err Mac-Studio and Mac-Studio and 192.168.127.1:47989'
  );

  // toFriendlyRemoteError keeps cause and technicalMessage intact for desktop.log
  const rawErr = Object.assign(new Error('connect ECONNREFUSED 127.0.0.1:54321'), { code: 'ECONNREFUSED' });
  const friendly = toFriendlyRemoteError(rawErr, {
    hostName: 'Mac-Studio',
    hostAddress: '100.64.0.21',
    isOverlay: true,
    language: 'zh-CN'
  });
  assert.notEqual(friendly, rawErr);
  assert.equal(friendly.cause, rawErr);
  assert.equal(friendly.remoteErrorKind, 'connection_failed');
  assert.match(friendly.technicalMessage, /ECONNREFUSED/);
  assert.match(friendly.technicalMessage, /127\.0\.0\.1:54321/);
  assert.equal(friendly.message.includes('127.0.0.1'), false);
});

test('extracts cause chain and AggregateError details and sanitizes unbracketed ::1:<port>', () => {
  // Wrapped fetch-style TypeError -> cause: AggregateError -> errors: [ECONNREFUSED ::1:54321, 127.0.0.1:54321]
  const wrapped = new TypeError('fetch failed', {
    cause: new AggregateError(
      [
        Object.assign(new Error('connect ECONNREFUSED ::1:54321'), { code: 'ECONNREFUSED' }),
        Object.assign(new Error('connect ECONNREFUSED 127.0.0.1:54321'), { code: 'ECONNREFUSED' })
      ],
      ''
    )
  });

  const details = extractErrorDetails(wrapped);
  assert.deepEqual(details.codes, ['ECONNREFUSED']);
  assert.match(details.technicalMessage, /fetch failed/);
  assert.match(details.technicalMessage, /connect ECONNREFUSED ::1:54321/);
  assert.match(details.technicalMessage, /connect ECONNREFUSED 127\.0\.0\.1:54321/);
  assert.equal(classifyRemoteError(wrapped, { isOverlay: true }), 'connection_failed');

  const friendly = toFriendlyRemoteError(wrapped, {
    hostName: 'Mac-Studio',
    hostAddress: '100.64.0.21',
    isOverlay: true,
    language: 'en'
  });
  assert.match(friendly.message, /Mac-Studio/);
  assert.match(friendly.message, /offline|exited/i);
  assert.equal(friendly.message.includes('::1'), false);
  assert.equal(friendly.message.includes('54321'), false);
  assert.match(friendly.technicalMessage, /connect ECONNREFUSED ::1:54321/);

  // Nested cause with code only (no code text in outer message)
  const causedTimeout = new Error('request failed', {
    cause: Object.assign(new Error('socket stalled'), { code: 'ETIMEDOUT' })
  });
  assert.equal(classifyRemoteError(causedTimeout), 'timeout');
  const timeoutDetails = extractErrorDetails(causedTimeout);
  assert.match(timeoutDetails.technicalMessage, /ETIMEDOUT/);
  assert.match(timeoutDetails.technicalMessage, /socket stalled/);

  // Unbracketed ::1:<port> sanitization without touching non-loopback IPv6 addresses
  assert.equal(
    sanitizeLoopbackAddress(
      'err ::1:54321 and [::1]:54322 and 127.0.0.1:54323 and localhost:54324 and fd7a:115c:a1e0::1:47989 and fe80::1:47989 and ::1:2:3',
      'Mac-Studio'
    ),
    'err Mac-Studio and Mac-Studio and Mac-Studio and Mac-Studio and fd7a:115c:a1e0::1:47989 and fe80::1:47989 and ::1:2:3'
  );
  assert.equal(isLoopbackHostString('::1:54321'), true);
  assert.equal(resolveHostLabel({ hostName: '', hostAddress: '::1:54321' }), '');

  // Unclassified non-transport error mentioning ::1:54321 gets scrubbed
  const scrubbedIpv6 = formatRemoteError('Unexpected response from ::1:54321', {
    hostName: 'Studio-PC',
    hostAddress: '100.64.0.21',
    isOverlay: false,
    language: 'en'
  });
  assert.equal(scrubbedIpv6, 'Unexpected response from Studio-PC');

  // Go tsnet probeHost error strings (i/o timeout & connection refused) format cleanly
  const probeTimeout = formatRemoteError('dial tcp 100.64.0.21:47989: i/o timeout', {
    hostAddress: '100.64.0.21',
    isOverlay: true,
    language: 'zh-CN'
  });
  assert.match(probeTimeout, /100\.64\.0\.21/);
  assert.match(probeTimeout, /超时/);

  const probeRefused = formatRemoteError('dial tcp 127.0.0.1:54321: connect: connection refused', {
    hostAddress: '100.64.0.21',
    isOverlay: true,
    language: 'en'
  });
  assert.match(probeRefused, /100\.64\.0\.21/);
  assert.match(probeRefused, /offline|exited/i);
  assert.equal(probeRefused.includes('127.0.0.1'), false);
});
