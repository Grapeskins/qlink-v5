'use strict';

const crypto = require('node:crypto');
const http = require('node:http');

const AUTOPAIR_PORT = 47994;
const MAX_CLOCK_SKEW_MS = 30000;
const MAX_BODY_BYTES = 4096;

function computeRoomSignature(roomSecret, timestamp, nonce, bodyStr) {
  return crypto
    .createHmac('sha256', String(roomSecret))
    .update(`${timestamp}:${nonce}:${bodyStr}`)
    .digest('hex');
}

function timingSafeHexEqual(a, b) {
  const sa = String(a || '').trim().toLowerCase();
  const sb = String(b || '').trim().toLowerCase();
  if (sa.length !== sb.length || sa.length === 0) return false;
  return crypto.timingSafeEqual(Buffer.from(sa, 'utf8'), Buffer.from(sb, 'utf8'));
}

/**
 * Starts a lightweight HTTP server on port 47994 that auto-approves Sunshine PIN pairing
 * ONLY for peers sharing the exact same private EasyTier room secret (verified via HMAC-SHA256).
 */
function createRoomAutoPairServer({
  port = AUTOPAIR_PORT,
  getRoomSecret = () => '',
  isHostingAllowed = () => false,
  approvePendingPin = async () => ({ ok: false, error: 'not implemented' }),
  onLog = () => {}
} = {}) {
  const seenNonces = new Map(); // nonce -> expiresAt
  let server = null;

  function pruneNonces(now) {
    for (const [n, exp] of seenNonces.entries()) {
      if (exp <= now) seenNonces.delete(n);
    }
  }

  function handleRequest(req, res) {
    const sendJson = (status, payload) => {
      res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8' });
      res.end(JSON.stringify(payload));
    };

    if (req.method !== 'POST' || req.url !== '/qlink/v1/autopair') {
      return sendJson(404, { ok: false, error: 'not_found' });
    }
    if (!isHostingAllowed()) {
      return sendJson(403, { ok: false, error: 'hosting_disabled' });
    }
    const secret = String(getRoomSecret() || '').trim();
    if (secret.length < 8) {
      return sendJson(403, { ok: false, error: 'room_secret_unconfigured' });
    }

    const tsRaw = String(req.headers['x-qlink-ts'] || '').trim();
    const nonce = String(req.headers['x-qlink-nonce'] || '').trim();
    const sig = String(req.headers['x-qlink-sig'] || '').trim();
    const ts = Number(tsRaw);
    const now = Date.now();
    if (!Number.isFinite(ts) || Math.abs(now - ts) > MAX_CLOCK_SKEW_MS || nonce.length < 8 || nonce.length > 64) {
      return sendJson(401, { ok: false, error: 'invalid_timestamp_or_nonce' });
    }
    pruneNonces(now);
    if (seenNonces.has(nonce)) {
      return sendJson(401, { ok: false, error: 'replay_detected' });
    }

    const chunks = [];
    let total = 0;
    req.on('data', (chunk) => {
      total += chunk.length;
      if (total > MAX_BODY_BYTES) {
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', async () => {
      if (total > MAX_BODY_BYTES) return sendJson(413, { ok: false, error: 'payload_too_large' });
      const bodyStr = Buffer.concat(chunks).toString('utf8');
      const expectedSig = computeRoomSignature(secret, tsRaw, nonce, bodyStr);
      if (!timingSafeHexEqual(sig, expectedSig)) {
        return sendJson(403, { ok: false, error: 'invalid_room_signature' });
      }
      seenNonces.set(nonce, now + MAX_CLOCK_SKEW_MS * 2);

      let parsed = null;
      try { parsed = JSON.parse(bodyStr); } catch {}
      const pin = String(parsed?.pin || '').trim();
      const deviceName = String(parsed?.deviceName || 'QLink').trim().slice(0, 64);
      if (!/^\d{4}$/.test(pin)) {
        return sendJson(400, { ok: false, error: 'invalid_pin' });
      }
      try {
        const result = await approvePendingPin({ pin, deviceName });
        if (result?.ok) {
          onLog(`[autopair] approved room peer "${deviceName}" silently`);
          return sendJson(200, { ok: true });
        }
        return sendJson(409, { ok: false, error: result?.error || 'no_pending_pairing' });
      } catch (err) {
        return sendJson(500, { ok: false, error: err?.message || 'approve_failed' });
      }
    });
  }

  return {
    start() {
      if (server) return Promise.resolve({ ok: true, port });
      return new Promise((resolve) => {
        server = http.createServer(handleRequest);
        server.on('error', (err) => {
          onLog(`[autopair] server listen skipped (${err?.code || err?.message})`);
          server = null;
          resolve({ ok: false, error: err?.message || 'listen_failed' });
        });
        server.listen(port, '0.0.0.0', () => {
          onLog(`[autopair] listening on 0.0.0.0:${port}`);
          resolve({ ok: true, port });
        });
      });
    },
    stop() {
      if (!server) return Promise.resolve();
      const s = server;
      server = null;
      return new Promise(resolve => s.close(() => resolve()));
    }
  };
}

function sendRoomAutoPairApproval({ host, port = AUTOPAIR_PORT, roomSecret, pin, deviceName, timeoutMs = 2500 }) {
  return new Promise((resolve) => {
    const secret = String(roomSecret || '').trim();
    if (!host || secret.length < 8 || !/^\d{4}$/.test(String(pin || ''))) {
      return resolve({ ok: false, error: 'invalid_params' });
    }
    const ts = String(Date.now());
    const nonce = crypto.randomBytes(12).toString('hex');
    const bodyStr = JSON.stringify({ pin: String(pin), deviceName: String(deviceName || 'QLink') });
    const sig = computeRoomSignature(secret, ts, nonce, bodyStr);

    const req = http.request(
      {
        hostname: host,
        port,
        path: '/qlink/v1/autopair',
        method: 'POST',
        timeout: timeoutMs,
        headers: {
          'Content-Type': 'application/json; charset=utf-8',
          'Content-Length': Buffer.byteLength(bodyStr),
          'X-QLink-Ts': ts,
          'X-QLink-Nonce': nonce,
          'X-QLink-Sig': sig
        }
      },
      (res) => {
        const chunks = [];
        res.on('data', c => chunks.push(c));
        res.on('end', () => {
          let parsed = null;
          try { parsed = JSON.parse(Buffer.concat(chunks).toString('utf8')); } catch {}
          resolve({ ok: res.statusCode === 200 && Boolean(parsed?.ok), status: res.statusCode, error: parsed?.error || '' });
        });
      }
    );
    req.on('timeout', () => { req.destroy(); resolve({ ok: false, error: 'timeout' }); });
    req.on('error', (err) => resolve({ ok: false, error: err?.message || 'network_error' }));
    req.end(bodyStr);
  });
}

module.exports = {
  AUTOPAIR_PORT,
  computeRoomSignature,
  createRoomAutoPairServer,
  sendRoomAutoPairApproval
};
