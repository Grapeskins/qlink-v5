const dgram = require('node:dgram');

const MDNS_ADDRESS = '224.0.0.251';
const MDNS_PORT = 5353;
const DEFAULT_SERVICE = '_nvstream._tcp.local';
const TYPE_A = 1;
const TYPE_PTR = 12;
const TYPE_TXT = 16;
const TYPE_SRV = 33;
const MAX_POINTER_JUMPS = 16;
const DEFAULT_QUERY_INTERVAL_MS = 15000;
const DEFAULT_HOST_TTL_MS = 60000;

function encodeDnsName(name) {
  const labels = String(name ?? '').replace(/\.$/, '').split('.').filter(Boolean);
  const parts = [];
  for (const label of labels) {
    const bytes = Buffer.from(label, 'utf8');
    if (bytes.length === 0 || bytes.length > 63) {
      throw new Error(`Invalid DNS label length: ${label}`);
    }
    parts.push(Buffer.from([bytes.length]), bytes);
  }
  parts.push(Buffer.from([0]));
  return Buffer.concat(parts);
}

function buildMdnsQuery(serviceName = DEFAULT_SERVICE) {
  const header = Buffer.alloc(12);
  header.writeUInt16BE(0, 0); // ID
  header.writeUInt16BE(0, 2); // Flags: standard query
  header.writeUInt16BE(1, 4); // QDCOUNT = 1
  const qname = encodeDnsName(serviceName);
  const footer = Buffer.alloc(4);
  footer.writeUInt16BE(TYPE_PTR, 0); // QTYPE = PTR
  footer.writeUInt16BE(1, 2);        // QCLASS = IN
  return Buffer.concat([header, qname, footer]);
}

function decodeDnsName(buf, startOffset) {
  if (!Buffer.isBuffer(buf) || startOffset < 0 || startOffset >= buf.length) return null;
  const labels = [];
  let offset = startOffset;
  let nextOffset = -1;
  let jumps = 0;
  const visited = new Set();

  while (offset < buf.length) {
    const len = buf[offset];
    if (len === 0) {
      if (nextOffset === -1) nextOffset = offset + 1;
      break;
    }
    if ((len & 0xc0) === 0xc0) {
      if (offset + 1 >= buf.length) return null;
      const pointer = ((len & 0x3f) << 8) | buf[offset + 1];
      if (pointer >= buf.length || visited.has(pointer) || ++jumps > MAX_POINTER_JUMPS) {
        return null;
      }
      visited.add(pointer);
      if (nextOffset === -1) nextOffset = offset + 2;
      offset = pointer;
      continue;
    }
    if ((len & 0xc0) !== 0) return null; // Reserved label bits
    offset += 1;
    if (offset + len > buf.length) return null;
    labels.push(buf.subarray(offset, offset + len).toString('utf8'));
    offset += len;
  }

  if (nextOffset === -1) return null;
  return { name: labels.join('.'), nextOffset };
}

function parseTxtRecord(rdata) {
  const txt = {};
  let offset = 0;
  while (offset < rdata.length) {
    const len = rdata[offset++];
    if (offset + len > rdata.length) break;
    const entry = rdata.subarray(offset, offset + len).toString('utf8');
    offset += len;
    const eq = entry.indexOf('=');
    if (eq > 0) {
      txt[entry.slice(0, eq)] = entry.slice(eq + 1);
    } else if (entry) {
      txt[entry] = '';
    }
  }
  return txt;
}

function parseMdnsPacket(buf) {
  if (!Buffer.isBuffer(buf) || buf.length < 12) return null;
  const qdCount = buf.readUInt16BE(4);
  const anCount = buf.readUInt16BE(6);
  const nsCount = buf.readUInt16BE(8);
  const arCount = buf.readUInt16BE(10);

  let offset = 12;
  for (let i = 0; i < qdCount; i++) {
    const q = decodeDnsName(buf, offset);
    if (!q || q.nextOffset + 4 > buf.length) return null;
    offset = q.nextOffset + 4;
  }

  const records = [];
  const totalRRs = anCount + nsCount + arCount;
  for (let i = 0; i < totalRRs; i++) {
    const decoded = decodeDnsName(buf, offset);
    if (!decoded || decoded.nextOffset + 10 > buf.length) break;
    const name = decoded.name;
    const type = buf.readUInt16BE(decoded.nextOffset);
    const rrClass = buf.readUInt16BE(decoded.nextOffset + 2) & 0x7fff;
    const ttl = buf.readUInt32BE(decoded.nextOffset + 4);
    const rdLen = buf.readUInt16BE(decoded.nextOffset + 8);
    const rdataStart = decoded.nextOffset + 10;
    const rdataEnd = rdataStart + rdLen;
    if (rdataEnd > buf.length) break;
    offset = rdataEnd;

    const rdata = buf.subarray(rdataStart, rdataEnd);
    if (type === TYPE_PTR) {
      const target = decodeDnsName(buf, rdataStart);
      if (target) records.push({ type: 'PTR', name, ttl, rrClass, target: target.name });
    } else if (type === TYPE_SRV) {
      if (rdLen < 6) continue;
      const priority = rdata.readUInt16BE(0);
      const weight = rdata.readUInt16BE(2);
      const port = rdata.readUInt16BE(4);
      const target = decodeDnsName(buf, rdataStart + 6);
      if (target) records.push({ type: 'SRV', name, ttl, rrClass, priority, weight, port, target: target.name });
    } else if (type === TYPE_A) {
      if (rdLen !== 4) continue;
      const ip = `${rdata[0]}.${rdata[1]}.${rdata[2]}.${rdata[3]}`;
      records.push({ type: 'A', name, ttl, rrClass, ip });
    } else if (type === TYPE_TXT) {
      records.push({ type: 'TXT', name, ttl, rrClass, txt: parseTxtRecord(rdata) });
    }
  }

  return { records };
}

function instanceDisplayName(instanceName, serviceName) {
  const suffix = `.${serviceName}`;
  const lower = instanceName.toLowerCase();
  if (lower.endsWith(suffix.toLowerCase())) {
    return instanceName.slice(0, instanceName.length - suffix.length);
  }
  return instanceName.split('.')[0] || instanceName;
}

function createLanDiscovery({
  serviceName = DEFAULT_SERVICE,
  createSocket = () => dgram.createSocket({ type: 'udp4', reuseAddr: true }),
  queryIntervalMs = DEFAULT_QUERY_INTERVAL_MS,
  hostTtlMs = DEFAULT_HOST_TTL_MS,
  now = () => Date.now(),
  onChange = () => {}
} = {}) {
  let socket = null;
  let timer = null;
  let running = false;

  // Track partial records by lowercase name so multi-packet responses resolve cleanly.
  const ptrInstances = new Set();
  const srvByInstance = new Map(); // instanceLower -> { instanceName, target, port, lastSeen }
  const txtByInstance = new Map(); // instanceLower -> { txt, lastSeen }
  const ipByTarget = new Map();    // targetLower -> { ip, lastSeen }
  let lastSnapshotJson = '[]';
  let currentHosts = [];

  function rebuildHosts() {
    const currentTime = now();
    const results = [];
    const seen = new Set();

    for (const [key, srv] of srvByInstance.entries()) {
      if (currentTime - srv.lastSeen > hostTtlMs) {
        srvByInstance.delete(key);
        txtByInstance.delete(key);
        ptrInstances.delete(key);
        continue;
      }
      const targetLower = srv.target.toLowerCase();
      const addrEntry = ipByTarget.get(targetLower);
      if (!addrEntry || currentTime - addrEntry.lastSeen > hostTtlMs) continue;

      const hostKey = `${addrEntry.ip}:${srv.port}`;
      if (seen.has(hostKey)) continue;
      seen.add(hostKey);

      const txt = txtByInstance.get(key)?.txt || {};
      results.push({
        id: `lan:${addrEntry.ip}:${srv.port}`,
        name: instanceDisplayName(srv.instanceName, serviceName),
        hostname: srv.target.replace(/\.local\.?$/i, ''),
        address: addrEntry.ip,
        port: srv.port,
        txt,
        route: 'lan',
        online: true,
        lastSeen: Math.max(srv.lastSeen, addrEntry.lastSeen)
      });
    }

    results.sort((a, b) => a.name.localeCompare(b.name) || a.address.localeCompare(b.address));
    const comparable = JSON.stringify(results.map(({ lastSeen: _ts, ...rest }) => rest));
    currentHosts = results;
    if (comparable !== lastSnapshotJson) {
      lastSnapshotJson = comparable;
      onChange(currentHosts);
    }
  }

  function handleMessage(msg, rinfo) {
    const parsed = parseMdnsPacket(msg);
    if (!parsed || !parsed.records.length) return;
    const ts = now();
    const serviceLower = serviceName.toLowerCase();

    for (const rec of parsed.records) {
      const nameLower = rec.name.toLowerCase();
      if (rec.type === 'PTR' && nameLower === serviceLower) {
        if (rec.ttl === 0) {
          const targetLower = rec.target.toLowerCase();
          ptrInstances.delete(targetLower);
          srvByInstance.delete(targetLower);
        } else {
          ptrInstances.add(rec.target.toLowerCase());
        }
      } else if (rec.type === 'SRV' && (nameLower.endsWith(`.${serviceLower}`) || ptrInstances.has(nameLower))) {
        if (rec.ttl === 0) {
          srvByInstance.delete(nameLower);
        } else {
          ptrInstances.add(nameLower);
          srvByInstance.set(nameLower, {
            instanceName: rec.name,
            target: rec.target,
            port: rec.port,
            lastSeen: ts
          });
          if (rinfo?.address && !ipByTarget.has(rec.target.toLowerCase())) {
            ipByTarget.set(rec.target.toLowerCase(), { ip: rinfo.address, lastSeen: ts });
          }
        }
      } else if (rec.type === 'TXT' && (nameLower.endsWith(`.${serviceLower}`) || ptrInstances.has(nameLower))) {
        txtByInstance.set(nameLower, { txt: rec.txt, lastSeen: ts });
      } else if (rec.type === 'A') {
        if (rec.ttl === 0) {
          ipByTarget.delete(nameLower);
        } else {
          ipByTarget.set(nameLower, { ip: rec.ip, lastSeen: ts });
        }
      }
    }

    rebuildHosts();
  }

  function getPhysicalIpv4Interfaces() {
    const os = require('node:os');
    const result = [];
    const seen = new Set();
    let ifaces = {};
    try {
      ifaces = os.networkInterfaces();
    } catch {
      return result;
    }
    for (const [name, addrs] of Object.entries(ifaces)) {
      if (!Array.isArray(addrs)) continue;
      if (/(?:vEthernet|WSL|Hyper-V|Docker|VMware|VirtualBox|Loopback|Tailscale|EasyTier|ZeroTier|Mihomo|Clash|TAP|TUN)/i.test(name)) {
        continue;
      }
      for (const addr of addrs) {
        if (addr.family !== 'IPv4' && addr.family !== 4) continue;
        if (addr.internal) continue;
        if (/^127\.|^169\.254\.|^10\.126\.|^100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\./.test(addr.address)) continue;
        if (seen.has(addr.address)) continue;
        seen.add(addr.address);
        result.push(addr.address);
      }
    }
    return result;
  }

  function sendQuery() {
    if (!socket || !running) return;
    const activeSocket = socket;
    const query = buildMdnsQuery(serviceName);
    const ifaces = getPhysicalIpv4Interfaces();
    if (ifaces.length === 0) {
      try {
        activeSocket.send(query, 0, query.length, MDNS_PORT, MDNS_ADDRESS, () => {});
      } catch {
        // Ignore transient network errors when offline.
      }
      return;
    }
    let idx = 0;
    const sendNext = () => {
      if (socket !== activeSocket || !running || idx >= ifaces.length) return;
      const ifaceIp = ifaces[idx++];
      try {
        if (typeof activeSocket.setMulticastInterface === 'function') {
          activeSocket.setMulticastInterface(ifaceIp);
        }
        activeSocket.send(query, 0, query.length, MDNS_PORT, MDNS_ADDRESS, () => {
          sendNext();
        });
      } catch {
        // Ignore per-interface transient errors and continue to next NIC.
        sendNext();
      }
    };
    sendNext();
  }

  function bindSocket(bindPort, allowFallback) {
    if (!running) return;
    const sock = createSocket();
    socket = sock;
    let bound = false;

    const fallbackToEphemeral = () => {
      if (socket !== sock || !running) return;
      socket = null;
      try { sock.close(); } catch {}
      bindSocket(0, false);
    };

    sock.on('message', handleMessage);
    sock.on('error', (err) => {
      if (socket !== sock || !running) return;
      if (!bound && allowFallback && (err?.code === 'EADDRINUSE' || err?.code === 'EACCES' || err?.code === 'EPERM')) {
        fallbackToEphemeral();
        return;
      }
      // Keep running quietly on transient UDP errors.
    });

    const onBound = () => {
      if (socket !== sock || !running) return;
      bound = true;
      const ifaces = getPhysicalIpv4Interfaces();
      if (ifaces.length === 0) {
        try {
          sock.addMembership(MDNS_ADDRESS);
        } catch {
          // Multicast membership may fail if no network interface is up yet.
        }
      } else {
        for (const ifaceIp of ifaces) {
          try {
            sock.addMembership(MDNS_ADDRESS, ifaceIp);
          } catch {
            // Skip interfaces that reject multicast membership.
          }
        }
      }
      sendQuery();
    };

    try {
      sock.bind(bindPort, onBound);
    } catch {
      if (allowFallback) {
        fallbackToEphemeral();
      }
    }
  }

  function start() {
    if (running) return;
    running = true;
    bindSocket(MDNS_PORT, true);

    timer = setInterval(() => {
      rebuildHosts();
      sendQuery();
    }, queryIntervalMs);
    timer.unref?.();
  }

  function stop() {
    running = false;
    if (timer) {
      clearInterval(timer);
      timer = null;
    }
    if (socket) {
      const s = socket;
      socket = null;
      try { s.close(); } catch {}
    }
  }

  return {
    start,
    stop,
    refresh() {
      rebuildHosts();
      sendQuery();
    },
    getHosts: () => currentHosts.map(h => ({ ...h })),
    // Exposed for deterministic testing
    _handleMessage: handleMessage
  };
}

module.exports = {
  DEFAULT_SERVICE,
  MDNS_ADDRESS,
  MDNS_PORT,
  buildMdnsQuery,
  createLanDiscovery,
  decodeDnsName,
  encodeDnsName,
  parseMdnsPacket
};
