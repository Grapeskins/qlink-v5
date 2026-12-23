const crypto = require('node:crypto');
const http = require('node:http');
const https = require('node:https');
const os = require('node:os');
const { extractX509SignatureBytes } = require('./client-identity.cjs');

const DEFAULT_HTTP_PORT = 47989;
const DEFAULT_TIMEOUT_MS = 10000;
const DEFAULT_PAIR_PIN_TIMEOUT_MS = 300000;
const MAX_RESPONSE_BYTES = 2 * 1024 * 1024;
const MAX_CLIPBOARD_RESPONSE_BYTES = 24 * 1024 * 1024;

function decodeXmlEntities(text) {
  return String(text ?? '')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"')
    .replace(/&apos;/g, "'")
    .replace(/&#(\d+);/g, (_m, dec) => String.fromCodePoint(Number(dec)))
    .replace(/&#x([0-9a-fA-F]+);/g, (_m, hex) => String.fromCodePoint(parseInt(hex, 16)))
    .replace(/&amp;/g, '&');
}

function parseAttributes(attrText) {
  const attrs = {};
  const re = /([A-Za-z_][\w:.-]*)\s*=\s*(?:"([^"]*)"|'([^']*)')/g;
  let match;
  while ((match = re.exec(attrText)) !== null) {
    attrs[match[1]] = decodeXmlEntities(match[2] ?? match[3] ?? '');
  }
  return attrs;
}

function parseRootXml(xml) {
  const text = String(xml ?? '');
  const rootMatch = /<root\b([^>]*)(?:\/>|>([\s\S]*?)<\/root>)/i.exec(text);
  if (!rootMatch) {
    throw new Error('Malformed GameStream XML response (missing <root>).');
  }
  const attrs = parseAttributes(rootMatch[1] || '');
  const inner = rootMatch[2] || '';
  const statusCode = attrs.status_code !== undefined ? Number(attrs.status_code) : 200;
  const statusMessage = attrs.status_message || '';

  const tags = {};
  const tagRe = /<([A-Za-z_][\w.-]*)(?:\s[^>]*)?>([^<]*)<\/\1>/g;
  let m;
  while ((m = tagRe.exec(inner)) !== null) {
    tags[m[1]] = decodeXmlEntities(m[2].trim());
  }

  return { attrs, inner, tags, statusCode, statusMessage };
}

function normalizeEndpoint(endpoint) {
  if (!endpoint || typeof endpoint.host !== 'string' || !endpoint.host.trim()) {
    throw new Error('GameStream endpoint host is required.');
  }
  const host = endpoint.host.trim();
  const httpPort = Number.isInteger(endpoint.httpPort) && endpoint.httpPort > 0
    ? endpoint.httpPort
    : (Number.isInteger(endpoint.port) && endpoint.port > 0 ? endpoint.port : DEFAULT_HTTP_PORT);
  const httpsPort = Number.isInteger(endpoint.httpsPort) && endpoint.httpsPort > 0
    ? endpoint.httpsPort
    : httpPort - 5;
  return {
    host,
    httpPort,
    httpsPort,
    hostHeader: typeof endpoint.hostHeader === 'string' && endpoint.hostHeader.trim() ? endpoint.hostHeader.trim() : '',
    serverCertPem: typeof endpoint.serverCertPem === 'string' ? endpoint.serverCertPem : ''
  };
}

function buildQuery(params) {
  const parts = [];
  for (const [key, value] of Object.entries(params)) {
    if (value === undefined || value === null) continue;
    parts.push(`${encodeURIComponent(key)}=${encodeURIComponent(String(value))}`);
  }
  return parts.join('&');
}

function normalizeCertPem(pem) {
  return String(pem ?? '').replace(/\r\n/g, '\n').trim();
}

function rawCertToPem(raw) {
  const b64 = raw.toString('base64');
  const lines = [];
  for (let i = 0; i < b64.length; i += 64) lines.push(b64.slice(i, i + 64));
  return `-----BEGIN CERTIFICATE-----\n${lines.join('\n')}\n-----END CERTIFICATE-----`;
}

function createPinnedHttpsAgent({ identity, serverCertPem = '', maxSockets = 2 } = {}) {
  let expectedCert = null;
  if (serverCertPem) {
    expectedCert = new crypto.X509Certificate(serverCertPem);
  }
  return new https.Agent({
    keepAlive: true,
    keepAliveMsecs: 15000,
    maxSockets,
    cert: identity?.certPem,
    key: identity?.keyPem,
    ...(expectedCert
      ? {
          ca: serverCertPem,
          rejectUnauthorized: true,
          checkServerIdentity(_host, peer) {
            if (!peer?.raw || !peer.raw.equals(expectedCert.raw)) {
              const error = new Error('Remote host TLS certificate does not match paired identity.');
              error.code = 'SIDELANTERN_CERT_MISMATCH';
              return error;
            }
            return undefined;
          }
        }
      : { rejectUnauthorized: false })
  });
}

function requestGameStream({
  protocol,
  host,
  port,
  method = 'GET',
  path: reqPath,
  headers: extraHeaders = null,
  body = undefined,
  identity,
  serverCertPem = '',
  hostHeader = '',
  timeoutMs = DEFAULT_TIMEOUT_MS,
  maxResponseBytes = MAX_RESPONSE_BYTES,
  agent = undefined,
  binary = false,
  signal
}) {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      reject(new Error('GameStream request aborted.'));
      return;
    }
    const isHttps = protocol === 'https';
    const transport = isHttps ? https : http;
    const headers = { Connection: agent ? 'keep-alive' : 'close', ...(extraHeaders || {}) };
    if (hostHeader) headers.Host = hostHeader;
    const payload = body === undefined || body === null
      ? undefined
      : (Buffer.isBuffer(body) ? body : Buffer.from(String(body), 'utf8'));
    if (payload !== undefined) {
      headers['Content-Length'] = payload.length;
    }

    let expectedCert = null;
    if (isHttps && serverCertPem) {
      try {
        expectedCert = new crypto.X509Certificate(serverCertPem);
      } catch (error) {
        reject(new Error('Invalid paired host TLS certificate.', { cause: error }));
        return;
      }
    }

    const options = {
      hostname: host,
      port,
      path: reqPath,
      method,
      headers,
      timeout: timeoutMs,
      ...(isHttps
        ? {
            cert: identity?.certPem,
            key: identity?.keyPem,
            ...(expectedCert
              ? {
                  ca: serverCertPem,
                  rejectUnauthorized: true,
                  checkServerIdentity(_host, peer) {
                    if (!peer?.raw || !peer.raw.equals(expectedCert.raw)) {
                      const error = new Error('Remote host TLS certificate does not match paired identity.');
                      error.code = 'SIDELANTERN_CERT_MISMATCH';
                      return error;
                    }
                    return undefined;
                  }
                }
              : { rejectUnauthorized: false }),
            agent: agent || false
          }
        : { agent: agent || false })
    };

    const req = transport.request(options, (res) => {
      const chunks = [];
      let total = 0;
      res.on('data', (chunk) => {
        total += chunk.length;
        if (total > maxResponseBytes) {
          req.destroy(new Error('GameStream response exceeded size limit.'));
          return;
        }
        chunks.push(chunk);
      });
      res.on('end', () => {
        const buf = Buffer.concat(chunks);
        resolve({
          httpStatus: res.statusCode || 0,
          headers: res.headers || {},
          body: binary ? buf : buf.toString('utf8')
        });
      });
    });

    const onAbort = () => {
      req.destroy(new Error('GameStream request aborted.'));
    };
    if (signal) {
      if (signal.aborted) {
        onAbort();
        return;
      }
      signal.addEventListener('abort', onAbort, { once: true });
    }

    req.on('timeout', () => {
      req.destroy(new Error(`GameStream request timed out (${reqPath}).`));
    });
    req.on('error', (error) => {
      signal?.removeEventListener('abort', onAbort);
      reject(error);
    });
    req.on('close', () => {
      signal?.removeEventListener('abort', onAbort);
    });
    req.end(payload);
  });
}

function genAesKey(saltBytes, pin) {
  return crypto
    .createHash('sha256')
    .update(Buffer.concat([saltBytes, Buffer.from(String(pin), 'utf8')]))
    .digest()
    .subarray(0, 16);
}

function aes128EcbEncrypt(key, plaintext) {
  const cipher = crypto.createCipheriv('aes-128-ecb', key, null);
  cipher.setAutoPadding(false);
  return Buffer.concat([cipher.update(plaintext), cipher.final()]);
}

function aes128EcbDecrypt(key, ciphertext) {
  const decipher = crypto.createDecipheriv('aes-128-ecb', key, null);
  decipher.setAutoPadding(false);
  return Buffer.concat([decipher.update(ciphertext), decipher.final()]);
}

function parseSupportedDisplayModes(xml) {
  const modes = [];
  const blockRegex = /<DisplayMode\b[^>]*>([\s\S]*?)<\/DisplayMode>/gi;
  let match;
  while ((match = blockRegex.exec(String(xml || ''))) !== null) {
    const inner = match[1];
    const w = Number(/<Width\b[^>]*>(\d+)<\/Width>/i.exec(inner)?.[1] || 0);
    const h = Number(/<Height\b[^>]*>(\d+)<\/Height>/i.exec(inner)?.[1] || 0);
    const r = Number(/<RefreshRate\b[^>]*>(\d+)<\/RefreshRate>/i.exec(inner)?.[1] || 0);
    if (w >= 640 && h >= 360) {
      modes.push({ width: w, height: h, refreshRate: r > 0 ? r : 60 });
    }
  }
  return modes;
}

function selectNativeDisplayMode(modes) {
  if (!Array.isArray(modes) || modes.length === 0) return null;
  return modes.reduce((best, cur) => {
    if (!best) return cur;
    const bestPixels = best.width * best.height;
    const curPixels = cur.width * cur.height;
    if (curPixels !== bestPixels) return curPixels > bestPixels ? cur : best;
    return cur.refreshRate > best.refreshRate ? cur : best;
  }, null);
}

function parseServerInfoXml(xml) {
  const root = parseRootXml(xml);
  if (root.statusCode !== 200) {
    throw new Error(root.statusMessage || `serverinfo returned status ${root.statusCode}`);
  }
  const t = root.tags;
  const httpsPort = Number(t.HttpsPort || 0) || 0;
  const externalPort = Number(t.ExternalPort || 0) || 0;
  const displayModes = parseSupportedDisplayModes(xml);
  const nativeDisplayMode = selectNativeDisplayMode(displayModes);
  return {
    hostname: t.hostname || '',
    uniqueId: t.uniqueid || '',
    state: t.state || '',
    pairStatus: Number(t.PairStatus || 0) === 1,
    appVersion: t.appversion || '',
    gfeVersion: t.GfeVersion || '',
    httpsPort,
    externalPort,
    externalIp: t.ExternalIP || '',
    localIp: t.LocalIP || '',
    mac: t.mac || '',
    serverCodecModeSupport: Number(t.ServerCodecModeSupport || 0) || 0,
    maxLumaPixelsHevc: Number(t.MaxLumaPixelsHEVC || 0) || 0,
    currentGame: Number(t.currentgame || 0) || 0,
    hostPlatform: (t.HostPlatform || '').toLowerCase(),
    manualVideoVersion: Number(t.manual_video_version || root.attrs.manual_video_version || 0) || 0,
    displayModes,
    nativeDisplayMode,
    raw: t
  };
}

/**
 * Fetches GameStream /serverinfo, using mTLS HTTPS when identity is provided and falling back to HTTP.
 * When `options.requireHttps` is true, requires pinned mTLS HTTPS and never falls back to HTTP.
 */
async function fetchServerInfo(endpoint, identity = null, options = {}) {
  const ep = normalizeEndpoint(endpoint);
  const query = buildQuery({
    uniqueid: identity?.uniqueId || '0123456789abcdef',
    uuid: crypto.randomUUID()
  });
  const reqPath = `/serverinfo?${query}`;
  const timeoutMs = options.timeoutMs ?? DEFAULT_TIMEOUT_MS;
  const requireHttps = options.requireHttps === true;

  if (requireHttps) {
    if (!identity?.certPem || !identity?.keyPem || !ep.serverCertPem || !(ep.httpsPort > 0)) {
      throw new Error('Pinned mTLS HTTPS serverinfo requires client identity, server certificate, and valid HTTPS port.');
    }
    const httpsRes = await requestGameStream({
      protocol: 'https',
      host: ep.host,
      port: ep.httpsPort,
      path: reqPath,
      identity,
      serverCertPem: ep.serverCertPem,
      hostHeader: ep.hostHeader,
      timeoutMs,
      signal: options.signal
    });
    if (httpsRes.httpStatus !== 200) {
      throw new Error(`HTTPS serverinfo failed with status ${httpsRes.httpStatus}.`);
    }
    const parsed = parseServerInfoXml(httpsRes.body);
    if (!parsed.pairStatus) {
      throw new Error('Remote host did not confirm paired status over pinned mTLS HTTPS.');
    }
    return parsed;
  }

  if (identity?.certPem && identity?.keyPem && ep.httpsPort > 0) {
    try {
      const res = await requestGameStream({
        protocol: 'https',
        host: ep.host,
        port: ep.httpsPort,
        path: reqPath,
        identity,
        serverCertPem: ep.serverCertPem,
        hostHeader: ep.hostHeader,
        timeoutMs,
        signal: options.signal
      });
      if (res.httpStatus === 200) {
        const parsed = parseServerInfoXml(res.body);
        if (parsed.pairStatus) return parsed;
      }
    } catch (error) {
      if (ep.serverCertPem && error?.code === 'SIDELANTERN_CERT_MISMATCH') {
        throw error;
      }
      // Fall back to HTTP serverinfo (unpaired host or non-standard HTTPS port).
    }
  }

  const httpRes = await requestGameStream({
    protocol: 'http',
    host: ep.host,
    port: ep.httpPort,
    path: reqPath,
    hostHeader: ep.hostHeader,
    timeoutMs,
    signal: options.signal
  });
  if (httpRes.httpStatus !== 200) {
    throw new Error(`HTTP serverinfo failed with status ${httpRes.httpStatus}.`);
  }
  const info = parseServerInfoXml(httpRes.body);

  // If HTTP reported a non-default HTTPS port and we have identity, retry HTTPS to verify PairStatus.
  if (identity?.certPem && identity?.keyPem && info.httpsPort > 0 && info.httpsPort !== ep.httpsPort && !ep.hostHeader) {
    try {
      const httpsRes = await requestGameStream({
        protocol: 'https',
        host: ep.host,
        port: info.httpsPort,
        path: reqPath,
        identity,
        serverCertPem: ep.serverCertPem,
        timeoutMs,
        signal: options.signal
      });
      if (httpsRes.httpStatus === 200) {
        const parsed = parseServerInfoXml(httpsRes.body);
        if (parsed.pairStatus) return parsed;
      }
    } catch {
      // Ignore fallback failure; return HTTP serverinfo.
    }
  }

  return info;
}

/**
 * Performs the full 5-step Moonlight/Sunshine PIN pairing handshake.
 */
async function pairHost(endpoint, identity, pin, options = {}) {
  const ep = normalizeEndpoint(endpoint);
  if (!identity?.certPem || !identity?.keyPem || !identity?.uniqueId) {
    throw new Error('Valid client identity is required to pair.');
  }
  const pinStr = String(pin ?? '').trim();
  if (!/^\d{4}$/.test(pinStr)) {
    throw new Error('Pairing PIN must be exactly 4 digits.');
  }

  const deviceName = (options.deviceName || os.hostname() || 'QLink').slice(0, 64);
  const timeoutMs = options.timeoutMs ?? DEFAULT_TIMEOUT_MS;
  const pinTimeoutMs = options.pinTimeoutMs ?? DEFAULT_PAIR_PIN_TIMEOUT_MS;
  const salt = crypto.randomBytes(16);
  const aesKey = genAesKey(salt, pinStr);
  const clientCertHex = Buffer.from(identity.certPem, 'utf8').toString('hex').toUpperCase();
  const clientCertSig = identity.certSignature || extractX509SignatureBytes(identity.certPem);

  const pairRequest = async (protocol, port, extraParams, reqTimeout, serverCertPem = '') => {
    const query = buildQuery({
      uniqueid: identity.uniqueId,
      uuid: crypto.randomUUID(),
      devname: 'roth',
      devicename: deviceName,
      updateState: 1,
      ...extraParams
    });
    const res = await requestGameStream({
      protocol,
      host: ep.host,
      port,
      path: `/pair?${query}`,
      identity: protocol === 'https' ? identity : undefined,
      serverCertPem,
      hostHeader: ep.hostHeader,
      timeoutMs: reqTimeout,
      signal: options.signal
    });
    const parsed = parseRootXml(res.body);
    if (parsed.statusCode !== 200) {
      throw new Error(parsed.statusMessage || `Pairing rejected (status ${parsed.statusCode}).`);
    }
    return parsed;
  };

  // Step 1: getservercert (holds open until user approves PIN on the remote host)
  const step1 = await pairRequest('http', ep.httpPort, {
    phrase: 'getservercert',
    clientcert: clientCertHex,
    salt: salt.toString('hex').toUpperCase()
  }, pinTimeoutMs);

  if (step1.tags.paired !== '1' || !step1.tags.plaincert) {
    throw new Error(step1.statusMessage || 'Remote host declined pairing or returned no certificate.');
  }
  const serverCertPem = Buffer.from(step1.tags.plaincert, 'hex').toString('utf8');
  const serverX509 = new crypto.X509Certificate(serverCertPem);
  const serverCertSig = extractX509SignatureBytes(serverCertPem);

  // Step 2: clientchallenge
  const clientChallenge = crypto.randomBytes(16);
  const encClientChallenge = aes128EcbEncrypt(aesKey, clientChallenge);
  const step2 = await pairRequest('http', ep.httpPort, {
    clientchallenge: encClientChallenge.toString('hex').toUpperCase()
  }, timeoutMs);

  if (step2.tags.paired !== '1' || !step2.tags.challengeresponse) {
    throw new Error(step2.statusMessage || 'Pairing failed during client challenge.');
  }
  const challengeRespBytes = aes128EcbDecrypt(aesKey, Buffer.from(step2.tags.challengeresponse, 'hex'));
  if (challengeRespBytes.length < 48) {
    throw new Error('Malformed server challenge response.');
  }
  const serverResponseHash = challengeRespBytes.subarray(0, 32);
  const serverChallenge = challengeRespBytes.subarray(32, 48);

  // Step 3: serverchallengeresp
  const clientSecret = crypto.randomBytes(16);
  const clientHash = crypto
    .createHash('sha256')
    .update(Buffer.concat([serverChallenge, clientCertSig, clientSecret]))
    .digest();
  const encClientHash = aes128EcbEncrypt(aesKey, clientHash);

  const step3 = await pairRequest('http', ep.httpPort, {
    serverchallengeresp: encClientHash.toString('hex').toUpperCase()
  }, timeoutMs);

  if (step3.tags.paired !== '1' || !step3.tags.pairingsecret) {
    throw new Error(step3.statusMessage || 'Pairing failed during server challenge response.');
  }
  const serverPairingSecret = Buffer.from(step3.tags.pairingsecret, 'hex');
  if (serverPairingSecret.length <= 16) {
    throw new Error('Server pairing secret is too short.');
  }
  const serverSecret = serverPairingSecret.subarray(0, 16);
  const serverSignature = serverPairingSecret.subarray(16);

  // Verify server response hash (MITM / wrong PIN check)
  const expectedServerHash = crypto
    .createHash('sha256')
    .update(Buffer.concat([clientChallenge, serverCertSig, serverSecret]))
    .digest();
  if (expectedServerHash.length !== serverResponseHash.length ||
      !crypto.timingSafeEqual(expectedServerHash, serverResponseHash)) {
    throw new Error('PIN mismatch or remote host verification failed.');
  }

  // Verify server RSA-SHA256 signature over serverSecret
  if (!crypto.verify('sha256', serverSecret, serverX509.publicKey, serverSignature)) {
    throw new Error('Remote host signature verification failed.');
  }

  // Step 4: clientpairingsecret
  const clientSignature = crypto.sign('sha256', clientSecret, identity.keyPem);
  const clientPairingSecret = Buffer.concat([clientSecret, clientSignature]);
  const step4 = await pairRequest('http', ep.httpPort, {
    clientpairingsecret: clientPairingSecret.toString('hex').toUpperCase()
  }, timeoutMs);

  if (step4.tags.paired !== '1') {
    throw new Error(step4.statusMessage || 'Remote host rejected client pairing secret.');
  }

  // Step 5: pairchallenge over mTLS HTTPS
  const step5 = await pairRequest('https', ep.httpsPort, {
    phrase: 'pairchallenge'
  }, timeoutMs, serverCertPem);

  if (step5.tags.paired !== '1') {
    throw new Error(step5.statusMessage || 'HTTPS pairchallenge failed.');
  }

  return {
    paired: true,
    serverCertPem: normalizeCertPem(serverCertPem)
  };
}

/**
 * Attempts GameStream /unpair (tolerates 404 on Sunshine hosts which manage unpair locally).
 */
async function unpairHost(endpoint, identity, options = {}) {
  const ep = normalizeEndpoint(endpoint);
  const query = buildQuery({
    uniqueid: identity?.uniqueId || '0123456789abcdef',
    uuid: crypto.randomUUID()
  });
  try {
    const res = await requestGameStream({
      protocol: 'http',
      host: ep.host,
      port: ep.httpPort,
      path: `/unpair?${query}`,
      hostHeader: ep.hostHeader,
      timeoutMs: options.timeoutMs ?? 5000,
      signal: options.signal
    });
    return { ok: true, serverAcknowledged: res.httpStatus === 200 };
  } catch {
    return { ok: true, serverAcknowledged: false };
  }
}

/**
 * Fetches the remote host's GameStream app list over mTLS HTTPS.
 */
async function fetchAppList(endpoint, identity, options = {}) {
  const ep = normalizeEndpoint(endpoint);
  const query = buildQuery({
    uniqueid: identity.uniqueId,
    uuid: crypto.randomUUID()
  });
  const res = await requestGameStream({
    protocol: 'https',
    host: ep.host,
    port: ep.httpsPort,
    path: `/applist?${query}`,
    identity,
    serverCertPem: ep.serverCertPem,
    hostHeader: ep.hostHeader,
    timeoutMs: options.timeoutMs ?? DEFAULT_TIMEOUT_MS,
    signal: options.signal
  });
  if (res.httpStatus !== 200) {
    throw new Error(`Failed to fetch app list (HTTP ${res.httpStatus}).`);
  }
  const root = parseRootXml(res.body);
  if (root.statusCode !== 200) {
    throw new Error(root.statusMessage || `applist returned status ${root.statusCode}`);
  }
  const apps = [];
  const appRe = /<App\b[^>]*>([\s\S]*?)<\/App>/gi;
  let match;
  while ((match = appRe.exec(root.inner)) !== null) {
    const block = match[1];
    const idMatch = /<ID>([^<]*)<\/ID>/i.exec(block);
    const titleMatch = /<AppTitle>([^<]*)<\/AppTitle>/i.exec(block);
    const hdrMatch = /<IsHdrSupported>([^<]*)<\/IsHdrSupported>/i.exec(block);
    if (!idMatch) continue;
    apps.push({
      id: Number(idMatch[1].trim()),
      title: decodeXmlEntities((titleMatch?.[1] || '').trim()) || `App ${idMatch[1].trim()}`,
      isHdrSupported: Number(hdrMatch?.[1]?.trim() || 0) === 1
    });
  }
  return apps;
}

/**
 * Queries SideLantern's /sidelantern/v1/stream-modes endpoint.
 * Gracefully degrades to primary-only on 404 (upstream Sunshine / GFE).
 */
async function fetchStreamModes(endpoint, identity, options = {}) {
  const fallback = {
    supported: false,
    version: 0,
    joinCurrent: false,
    manualVideoVersion: 0,
    clipboardVersion: 0,
    clipboardEnabled: false,
    modes: [{ id: 'primary', available: true, reason: '' }]
  };
  const ep = normalizeEndpoint(endpoint);
  const query = buildQuery({
    uniqueid: identity.uniqueId,
    uuid: crypto.randomUUID()
  });
  let res;
  try {
    res = await requestGameStream({
      protocol: 'https',
      host: ep.host,
      port: ep.httpsPort,
      path: `/sidelantern/v1/stream-modes?${query}`,
      identity,
      serverCertPem: ep.serverCertPem,
      hostHeader: ep.hostHeader,
      timeoutMs: options.timeoutMs ?? DEFAULT_TIMEOUT_MS,
      signal: options.signal
    });
  } catch {
    return fallback;
  }

  if (res.httpStatus === 404) return fallback;
  let root;
  try {
    root = parseRootXml(res.body);
  } catch {
    return fallback;
  }
  if (root.statusCode === 404) return fallback;
  if (root.statusCode !== 200) {
    throw new Error(root.statusMessage || `stream-modes returned status ${root.statusCode}`);
  }

  const modes = [];
  const modeRe = /<mode\b([^>]*?)\/?>/gi;
  let match;
  while ((match = modeRe.exec(root.inner)) !== null) {
    const attrs = parseAttributes(match[1]);
    if (!attrs.id) continue;
    modes.push({
      id: attrs.id,
      available: attrs.available === '1' || attrs.available === 'true',
      reason: attrs.reason || ''
    });
  }
  return {
    supported: true,
    version: Number(root.attrs.version || 1) || 1,
    joinCurrent: root.attrs.join_current === '1',
    manualVideoVersion: Number(root.attrs.manual_video_version || 0) || 0,
    clipboardVersion: Number(root.attrs.clipboard_version || 0) || 0,
    clipboardEnabled: root.attrs.clipboard_enabled === '1' || root.attrs.clipboard_enabled === 'true',
    modes: modes.length ? modes : fallback.modes
  };
}

function parseJsonOrNull(body) {
  if (!body) return null;
  try {
    const parsed = JSON.parse(body);
    return parsed && typeof parsed === 'object' && !Array.isArray(parsed) ? parsed : null;
  } catch {
    return null;
  }
}

/**
 * Normalizes /sidelantern/v1/clipboard HTTP responses.
 * Fresh unpaired HTTPS connections on SunshineHTTPSServer return the GameStream
 * pairing-challenge XML (`HTTP 200 <root status_code="401"/>`) right after TLS
 * handshake before reading the HTTP path; normalize that to HTTP 401 JSON so
 * clipboard sync stops polling immediately instead of treating it as a 200 OK.
 */
function normalizeClipboardHttpResponse(res) {
  if (res.httpStatus === 304) {
    return { httpStatus: 304, headers: res.headers, data: null };
  }
  const data = parseJsonOrNull(res.body);
  if (res.httpStatus === 200 && !data && typeof res.body === 'string' && res.body.includes('<root')) {
    try {
      const root = parseRootXml(res.body);
      if (root.statusCode === 401) {
        return {
          httpStatus: 401,
          headers: res.headers,
          data: { error: 'device_not_paired' }
        };
      }
    } catch {
      // Ignore malformed XML; caller treats null data on HTTP 200 as invalid.
    }
  }
  return {
    httpStatus: res.httpStatus,
    headers: res.headers,
    data
  };
}

async function fetchClipboard(endpoint, identity, options = {}) {
  const ep = normalizeEndpoint(endpoint);
  const query = buildQuery({
    since: options.since !== undefined && options.since !== null ? options.since : undefined,
    meta_only: options.metaOnly ? 1 : undefined
  });
  const reqPath = query ? `/sidelantern/v1/clipboard?${query}` : '/sidelantern/v1/clipboard';
  const res = await requestGameStream({
    protocol: 'https',
    host: ep.host,
    port: ep.httpsPort,
    method: 'GET',
    path: reqPath,
    identity,
    serverCertPem: ep.serverCertPem,
    hostHeader: ep.hostHeader,
    timeoutMs: options.timeoutMs ?? 5000,
    maxResponseBytes: MAX_CLIPBOARD_RESPONSE_BYTES,
    signal: options.signal
  });
  return normalizeClipboardHttpResponse(res);
}

async function pushClipboard(endpoint, identity, payload, options = {}) {
  const ep = normalizeEndpoint(endpoint);
  const bodyObj = (payload && typeof payload === 'object')
    ? payload
    : { text: String(payload) };
  const res = await requestGameStream({
    protocol: 'https',
    host: ep.host,
    port: ep.httpsPort,
    method: 'PUT',
    path: '/sidelantern/v1/clipboard',
    headers: {
      'Content-Type': 'application/json; charset=utf-8'
    },
    body: JSON.stringify(bodyObj),
    identity,
    serverCertPem: ep.serverCertPem,
    hostHeader: ep.hostHeader,
    timeoutMs: options.timeoutMs ?? 15000,
    signal: options.signal
  });
  return normalizeClipboardHttpResponse(res);
}

async function startOrResumeApp(verb, endpoint, identity, options = {}) {
  const ep = normalizeEndpoint(endpoint);
  const width = Number(options.width || 1920);
  const height = Number(options.height || 1080);
  const fps = Number(options.fps || 60);
  const bitrateKbps = Number(options.bitrateKbps || 20000);
  const appId = Number(options.appId ?? 0);
  if (!Number.isInteger(appId) || appId <= 0) {
    throw new Error('A valid positive appId is required to launch a stream.');
  }

  const riKeyHex = (options.riKeyHex || crypto.randomBytes(16).toString('hex')).toUpperCase();
  const riKeyId = Number.isInteger(options.riKeyId) ? options.riKeyId : crypto.randomInt(1, 0x7fffffff);

  const params = {
    uniqueid: identity.uniqueId,
    uuid: crypto.randomUUID(),
    appid: appId,
    mode: `${width}x${height}x${fps}`,
    additionalStates: 1,
    sops: options.sops ? 1 : 0,
    rikey: riKeyHex,
    rikeyid: riKeyId,
    localAudioPlayMode: options.hostAudio ? 1 : 0,
    continuousAudio: options.continuousAudio === false ? 0 : 1,
    surroundAudioInfo: options.surroundAudioInfo ?? 196610,
    remoteControllersBitmap: 0,
    gcmap: 0,
    gcpersist: 0,
    corever: 1
  };
  if (options.displayMode && ['primary', 'secondary', 'extend'].includes(options.displayMode) && options.useSideLanternMode !== false) {
    params.sidelantern_mode = options.displayMode;
  }
  if (options.manualVideo) {
    params.sidelantern_manual_video = 1;
  }
  if (options.hdr) {
    params.hdrMode = 1;
  }

  const res = await requestGameStream({
    protocol: 'https',
    host: ep.host,
    port: ep.httpsPort,
    path: `/${verb}?${buildQuery(params)}`,
    identity,
    serverCertPem: ep.serverCertPem,
    hostHeader: ep.hostHeader,
    timeoutMs: options.timeoutMs ?? 20000,
    signal: options.signal
  });
  const root = parseRootXml(res.body);
  if (root.statusCode !== 200) {
    const reason = root.tags.sidelantern_reason;
    const error = new Error(root.statusMessage || `${verb} failed with status ${root.statusCode}`);
    if (reason) error.reason = reason;
    error.statusCode = root.statusCode;
    throw error;
  }
  const sessionUrl = root.tags.sessionUrl0 || '';
  if (!sessionUrl) {
    throw new Error(`${verb} response did not include sessionUrl0.`);
  }
  return {
    sessionUrl,
    riKeyHex,
    riKeyId,
    appId,
    width,
    height,
    fps,
    bitrateKbps
  };
}

function launchApp(endpoint, identity, options = {}) {
  return startOrResumeApp('launch', endpoint, identity, options);
}

function resumeApp(endpoint, identity, options = {}) {
  return startOrResumeApp('resume', endpoint, identity, options);
}

/**
 * Cancels the active GameStream session on the remote host.
 */
async function cancelApp(endpoint, identity, options = {}) {
  const ep = normalizeEndpoint(endpoint);
  const query = buildQuery({
    uniqueid: identity.uniqueId,
    uuid: crypto.randomUUID()
  });
  const res = await requestGameStream({
    protocol: 'https',
    host: ep.host,
    port: ep.httpsPort,
    path: `/cancel?${query}`,
    identity,
    serverCertPem: ep.serverCertPem,
    hostHeader: ep.hostHeader,
    timeoutMs: options.timeoutMs ?? DEFAULT_TIMEOUT_MS,
    signal: options.signal
  });
  const root = parseRootXml(res.body);
  if (root.statusCode !== 200) {
    throw new Error(root.statusMessage || `cancel returned status ${root.statusCode}`);
  }
  return { cancelled: root.tags.cancel === '1' };
}

module.exports = {
  DEFAULT_PAIR_PIN_TIMEOUT_MS,
  aes128EcbDecrypt,
  aes128EcbEncrypt,
  cancelApp,
  createPinnedHttpsAgent,
  fetchAppList,
  fetchClipboard,
  fetchServerInfo,
  fetchStreamModes,
  genAesKey,
  launchApp,
  normalizeEndpoint,
  pairHost,
  parseRootXml,
  pushClipboard,
  requestGameStream,
  resumeApp,
  unpairHost
};
