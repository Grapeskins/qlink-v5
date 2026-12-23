'use strict';

const http = require('node:http');
const https = require('node:https');
const net = require('node:net');
const os = require('node:os');
const { performance } = require('node:perf_hooks');

const IPV4_RE = /^(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?:\.(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}$/;

function isPublicIpv4(ip) {
  if (!IPV4_RE.test(String(ip || '').trim())) return false;
  const [a, b] = ip.split('.').map(Number);
  if (a === 10 || a === 127 || a === 0) return false;
  if (a === 169 && b === 254) return false;
  if (a === 172 && b >= 16 && b <= 31) return false;
  if (a === 192 && b === 168) return false;
  if (a === 100 && b >= 64 && b <= 127) return false; // CGNAT
  if (a >= 224) return false;
  return true;
}

function fetchText(url, timeoutMs = 3000) {
  return new Promise((resolve, reject) => {
    const mod = url.startsWith('https') ? https : http;
    const req = mod.get(url, { family: 4, timeout: timeoutMs, headers: { 'User-Agent': 'QLink/5.2' } }, (res) => {
      let data = '';
      res.on('data', (chunk) => {
        data += chunk;
        if (data.length > 4096) req.destroy(new Error('response too large'));
      });
      res.on('end', () => resolve({ status: res.statusCode || 0, text: data.trim() }));
    });
    req.on('timeout', () => {
      req.destroy();
      reject(new Error('timeout'));
    });
    req.on('error', reject);
  });
}

function getLocalIPv4s() {
  const nets = os.networkInterfaces();
  const list = [];
  for (const name of Object.keys(nets)) {
    for (const item of nets[name] || []) {
      if ((item.family === 'IPv4' || item.family === 4) && !item.internal) {
        list.push({ name, address: item.address });
      }
    }
  }
  return list;
}

async function detectPublicIPv4({ fetchFn = fetchText, timeoutMs = 3000 } = {}) {
  const endpoints = [
    'https://4.ipw.cn',
    'https://api-ipv4.ip.sb/ip',
    'https://ifconfig.me/ip'
  ];
  try {
    return await Promise.any(
      endpoints.map(async (url) => {
        const { status, text } = await fetchFn(url, timeoutMs);
        if (status === 200 && isPublicIpv4(text)) {
          const locals = getLocalIPv4s();
          const isDirect = locals.some((l) => l.address === text);
          return { ok: true, ip: text, isDirect, source: url };
        }
        throw new Error(`invalid response from ${url}`);
      })
    );
  } catch {
    return { ok: false, ip: '', isDirect: false, error: '公网 IPv4 检测失败' };
  }
}

function probeTcpPort(host, port, timeoutMs = 800) {
  return new Promise((resolve) => {
    const cleanHost = String(host || '').trim();
    const portNum = Number(port);
    if (!cleanHost || !Number.isInteger(portNum) || portNum < 1 || portNum > 65535) {
      return resolve({ reachable: false, rttMs: 0 });
    }
    const start = performance.now();
    const socket = new net.Socket();
    let settled = false;
    const finish = (reachable) => {
      if (settled) return;
      settled = true;
      socket.destroy();
      const rttMs = reachable ? Math.max(1, Math.round(performance.now() - start)) : 0;
      resolve({ reachable, rttMs });
    };
    socket.setTimeout(timeoutMs);
    socket.once('connect', () => finish(true));
    socket.once('timeout', () => finish(false));
    socket.once('error', () => finish(false));
    try {
      socket.connect(portNum, cleanHost);
    } catch {
      finish(false);
    }
  });
}

function buildSunshineUpnpPorts(basePort = 47989) {
  const p = Number.isInteger(basePort) && basePort >= 1029 && basePort <= 65514 ? basePort : 47989;
  return [
    { port: p - 5, proto: 'TCP', desc: 'QLink-Host-HTTPS' },
    { port: p, proto: 'TCP', desc: 'QLink-Host-HTTP' },
    { port: p + 21, proto: 'TCP', desc: 'QLink-Host-RTSP' },
    { port: p + 9, proto: 'UDP', desc: 'QLink-Host-Video' },
    { port: p + 10, proto: 'UDP', desc: 'QLink-Host-Control' },
    { port: p + 11, proto: 'UDP', desc: 'QLink-Host-Audio' },
    { port: p + 13, proto: 'UDP', desc: 'QLink-Host-Mic' },
    { port: p + 21, proto: 'UDP', desc: 'QLink-Host-Ping' },
    { port: 47994, proto: 'TCP', desc: 'QLink-AutoPair' }
  ];
}

function verifyPublicWan({
  detected = null,
  routerExternalIp = '',
  upnpMapped = false,
  upnpDiagnostics = null,
  manualMode = false,
  manualHost = ''
} = {}) {
  const detectedIp = String(detected?.ip || '').trim();
  const routerIp = String(routerExternalIp || '').trim();
  const cleanManualHost = String(manualHost || '').trim();
  const diag = upnpDiagnostics || null;

  if (manualMode) {
    const effectiveIp = cleanManualHost || detectedIp || routerIp;
    if (effectiveIp) {
      return {
        status: 'ready',
        reachable: true,
        ip: effectiveIp,
        detectedIp,
        routerIp,
        mode: 'manual',
        reason: 'manual_forwarded',
        label: `公网手动转发/DDNS 已启用 (${effectiveIp})`,
        diagnostics: diag
      };
    }
  }

  if (!detected?.ok || !isPublicIpv4(detectedIp)) {
    return {
      status: 'unavailable',
      reachable: false,
      ip: '',
      detectedIp: '',
      routerIp,
      mode: '',
      reason: 'no_public_ip',
      label: '未检测到公网 IPv4',
      diagnostics: diag
    };
  }

  if (detected.isDirect) {
    return {
      status: 'ready',
      reachable: true,
      ip: detectedIp,
      detectedIp,
      routerIp: detectedIp,
      mode: 'direct',
      reason: 'direct_nic',
      label: `公网直连就绪 (${detectedIp})`,
      diagnostics: diag
    };
  }

  if (routerIp) {
    if (!isPublicIpv4(routerIp)) {
      return {
        status: 'cgnat',
        reachable: false,
        ip: '',
        detectedIp,
        routerIp,
        mode: '',
        reason: 'cgnat_or_double_nat',
        label: `无独立公网 IPv4（路由器 WAN: ${routerIp}）`,
        diagnostics: diag
      };
    }
    if (routerIp !== detectedIp) {
      return {
        status: 'nat_mismatch',
        reachable: false,
        ip: '',
        detectedIp,
        routerIp,
        mode: '',
        reason: 'wan_ip_mismatch',
        label: `多层 NAT（出口 ${detectedIp} 与路由器 ${routerIp} 不一致）`,
        diagnostics: diag
      };
    }
    if (upnpMapped) {
      return {
        status: 'ready',
        reachable: true,
        ip: detectedIp,
        detectedIp,
        routerIp,
        mode: 'upnp',
        reason: 'upnp_verified',
        label: `公网直连就绪 (${detectedIp} · UPnP)`,
        diagnostics: diag
      };
    }
    return {
      status: 'upnp_failed',
      reachable: false,
      ip: '',
      detectedIp,
      routerIp,
      mode: '',
      reason: 'upnp_mapping_failed',
      label: `有公网 IP (${detectedIp})，但 UPnP 映射未成功`,
      diagnostics: diag
    };
  }

  return {
    status: 'unverified',
    reachable: false,
    ip: '',
    detectedIp,
    routerIp: '',
    mode: '',
    reason: 'no_upnp_or_nat',
    label: diag?.summary
      ? `局域网/NAT 环境（${diag.summary}）`
      : '局域网/NAT 环境（未开启 UPnP 或无独立公网 IP）',
    diagnostics: diag
  };
}

module.exports = {
  buildSunshineUpnpPorts,
  detectPublicIPv4,
  getLocalIPv4s,
  isPublicIpv4,
  probeTcpPort,
  verifyPublicWan
};
