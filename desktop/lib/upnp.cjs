const dgram = require('dgram')
const http = require('http')
const os = require('os')
const { execFile } = require('child_process')
const { URL } = require('url')

const VIRTUAL_IFACE_RE = /vethernet|wsl|docker|hyper-v|vmware|vmnet|virtualbox|vbox|easytier|wintun|wireguard|tailscale|zerotier|tap-windows|tap0|tun\d|utun|loopback|npcap|bluetooth|isatap|teredo|hamachi|radmin/i

const SSDP_SEARCH_TARGETS = [
  'urn:schemas-upnp-org:device:InternetGatewayDevice:2',
  'urn:schemas-upnp-org:device:InternetGatewayDevice:1',
  'urn:schemas-upnp-org:service:WANIPConnection:1',
  'upnp:rootdevice',
]

const DIRECT_GATEWAY_ENDPOINTS = [
  { port: 1900, paths: ['/igd.xml', '/rootDesc.xml', '/gatedesc.xml'] },
  { port: 5000, paths: ['/rootDesc.xml', '/igd.xml', '/gatedesc.xml', '/upnp/IGD.xml'] },
  { port: 37215, paths: ['/upnp/IGD.xml', '/igd.xml', '/rootDesc.xml', '/gatedesc.xml'] },
  { port: 5200, paths: ['/igd.xml', '/rootDesc.xml', '/gatedesc.xml'] },
  { port: 5555, paths: ['/igd.xml', '/rootDesc.xml', '/gatedesc.xml'] },
  { port: 49000, paths: ['/igddesc.xml', '/igd.xml', '/rootDesc.xml'] },
  { port: 49152, paths: ['/gatedesc.xml', '/igd.xml', '/rootDesc.xml', '/description.xml'] },
  { port: 49153, paths: ['/gatedesc.xml', '/igd.xml', '/rootDesc.xml'] },
  { port: 52869, paths: ['/gatedesc.xml', '/picsdesc.xml', '/rootDesc.xml'] },
  { port: 5431, paths: ['/dyndev/uuid:0000e000-0000-0000-0000-000000000000', '/igddesc.xml'] },
  { port: 80, paths: ['/igd.xml', '/rootDesc.xml', '/gatedesc.xml', '/upnp/IGD.xml'] },
]

const PORTS_TO_MAP = [
  { port: 47984, proto: 'TCP', desc: 'QLink-Host-HTTPS' },
  { port: 47989, proto: 'TCP', desc: 'QLink-Host-HTTP' },
  { port: 48010, proto: 'TCP', desc: 'QLink-Host-RTSP' },
  { port: 47998, proto: 'UDP', desc: 'QLink-Host-Video' },
  { port: 47999, proto: 'UDP', desc: 'QLink-Host-Control' },
  { port: 48000, proto: 'UDP', desc: 'QLink-Host-Audio' },
  { port: 48002, proto: 'UDP', desc: 'QLink-Host-Mic' },
  { port: 48010, proto: 'UDP', desc: 'QLink-Host-Ping' },
  { port: 47994, proto: 'TCP', desc: 'QLink-AutoPair' },
]

function isPhysicalLanIpv4(ip) {
  if (!ip || typeof ip !== 'string') return false
  const parts = ip.split('.').map(Number)
  if (parts.length !== 4 || parts.some((n) => !Number.isInteger(n) || n < 0 || n > 255)) return false
  const [a, b, c] = parts
  if (a === 127 || a === 0) return false
  if (a === 169 && b === 254) return false
  if (a === 10 && b === 126 && c === 126) return false // EasyTier virtual subnet
  if (a === 100 && b >= 64 && b <= 127) return false
  if (a === 192 && b === 168) return true
  if (a === 10) return true
  if (a === 172 && b >= 16 && b <= 31) return true
  return false
}

function lanPriority(ip) {
  if (ip.startsWith('192.168.')) return 0
  if (ip.startsWith('10.')) return 1
  return 2
}

function getPhysicalLanInterfaces(netsOverride = null) {
  const nets = netsOverride || os.networkInterfaces()
  const out = []
  const seen = new Set()
  for (const [name, list] of Object.entries(nets || {})) {
    if (VIRTUAL_IFACE_RE.test(name)) continue
    for (const item of list || []) {
      const isV4 = item && (item.family === 'IPv4' || item.family === 4)
      if (!isV4 || item.internal) continue
      if (item.mac && item.mac === '00:00:00:00:00:00') continue
      if (!isPhysicalLanIpv4(item.address)) continue
      if (seen.has(item.address)) continue
      seen.add(item.address)
      out.push({
        name,
        address: item.address,
        netmask: item.netmask || '255.255.255.0',
      })
    }
  }
  return out.sort((a, b) => lanPriority(a.address) - lanPriority(b.address) || a.address.localeCompare(b.address))
}

function getPrimaryLanIp(netsOverride = null) {
  const ifaces = getPhysicalLanInterfaces(netsOverride)
  return ifaces.length ? ifaces[0].address : null
}

function inferGatewayFromIp(ip) {
  const parts = String(ip || '').split('.')
  if (parts.length !== 4) return null
  return `${parts[0]}.${parts[1]}.${parts[2]}.1`
}

function parseDefaultGatewaysFromRouteOutput(stdout) {
  const gateways = []
  const seen = new Set()
  const lines = String(stdout || '').split(/\r?\n/)
  for (const line of lines) {
    const trimmed = line.trim()
    // Windows route print: 0.0.0.0   0.0.0.0   192.168.0.1   192.168.0.104   25
    const m = trimmed.match(/^0\.0\.0\.0\s+0\.0\.0\.0\s+(\d{1,3}(?:\.\d{1,3}){3})\s+(\d{1,3}(?:\.\d{1,3}){3})\s+(\d+)/)
    if (m) {
      const gw = m[1]
      const ifaceIp = m[2]
      const metric = Number(m[3]) || 999
      if (isPhysicalLanIpv4(gw) && !seen.has(gw)) {
        seen.add(gw)
        gateways.push({ gateway: gw, ifaceIp, metric })
      }
    }
  }
  gateways.sort((a, b) => a.metric - b.metric)
  return gateways.map((g) => g.gateway)
}

function getDefaultGateways(localIfaces = null) {
  const ifaces = localIfaces || getPhysicalLanInterfaces()
  const fallback = [...new Set(ifaces.map((i) => inferGatewayFromIp(i.address)).filter(Boolean))]
  return new Promise((resolve) => {
    if (process.platform !== 'win32') {
      return resolve(fallback)
    }
    execFile('route', ['print', '0.0.0.0'], { windowsHide: true, timeout: 2500, encoding: 'utf8' }, (err, stdout) => {
      if (err) return resolve(fallback)
      const parsed = parseDefaultGatewaysFromRouteOutput(stdout)
      const merged = [...new Set([...parsed, ...fallback])]
      resolve(merged)
    })
  })
}

function buildSsdpQuery(st) {
  return Buffer.from(
    'M-SEARCH * HTTP/1.1\r\n' +
    'HOST: 239.255.255.250:1900\r\n' +
    'MAN: "ssdp:discover"\r\n' +
    'MX: 2\r\n' +
    `ST: ${st}\r\n\r\n`
  )
}

function parseSsdpResponse(text) {
  const locMatch = text.match(/^LOCATION:\s*(http[^\r\n]+)/im)
  if (!locMatch) return null
  const location = locMatch[1].trim()
  const stMatch = text.match(/^ST:\s*([^\r\n]+)/im)
  const serverMatch = text.match(/^SERVER:\s*([^\r\n]+)/im)
  let host = ''
  try {
    host = new URL(location).hostname
  } catch {}
  return {
    location,
    host,
    st: stMatch ? stMatch[1].trim() : '',
    server: serverMatch ? serverMatch[1].trim() : '',
  }
}

function rankResponders(responders, gatewayIps = []) {
  const gwSet = new Set(gatewayIps)
  const score = (r) => {
    let s = 0
    if (gwSet.has(r.host)) s -= 100
    if (/InternetGatewayDevice:2/i.test(r.st)) s -= 30
    else if (/InternetGatewayDevice:1/i.test(r.st)) s -= 25
    else if (/WANIPConnection/i.test(r.st)) s -= 20
    else if (/upnp:rootdevice/i.test(r.st)) s -= 5
    return s
  }
  return [...responders].sort((a, b) => score(a) - score(b))
}

// Bind UDP sockets strictly to physical LAN NIC(s), send multi-ST burst, collect ALL responders
function discoverSsdpResponders({ timeoutMs = 3000, localIfaces = null, gatewayIps = [] } = {}) {
  const ifaces = localIfaces || getPhysicalLanInterfaces()
  if (!ifaces.length) return Promise.resolve([])

  return new Promise((resolve) => {
    const byLocation = new Map()
    const sockets = []
    let finished = false

    const finish = () => {
      if (finished) return
      finished = true
      for (const s of sockets) {
        try { s.close() } catch {}
      }
      resolve(rankResponders([...byLocation.values()], gatewayIps))
    }

    const timer = setTimeout(finish, timeoutMs)

    for (const iface of ifaces.slice(0, 3)) {
      const sock = dgram.createSocket({ type: 'udp4', reuseAddr: true })
      sockets.push(sock)

      sock.on('message', (msg, rinfo) => {
        const parsed = parseSsdpResponse(msg.toString('utf8'))
        if (!parsed) return
        if (!byLocation.has(parsed.location)) {
          byLocation.set(parsed.location, {
            ...parsed,
            rinfoIp: rinfo?.address || '',
            localNic: iface.address,
          })
        }
      })

      sock.on('error', () => {})

      try {
        sock.bind(0, iface.address, () => {
          try { sock.setMulticastInterface(iface.address) } catch {}
          try { sock.setMulticastTTL(2) } catch {}
          const sendBurst = () => {
            if (finished) return
            for (const st of SSDP_SEARCH_TARGETS) {
              const buf = buildSsdpQuery(st)
              try {
                sock.send(buf, 0, buf.length, 1900, '239.255.255.250')
              } catch {}
            }
          }
          sendBurst()
          setTimeout(sendBurst, 350)
        })
      } catch {
        try { sock.close() } catch {}
      }
    }

    // Safety in case timer was cleared
    timer.unref?.()
  })
}

function httpRequest(urlStr, method = 'GET', headers = {}, body = null, timeoutMs = 3500) {
  return new Promise((resolve, reject) => {
    let u
    try {
      u = new URL(urlStr)
    } catch (err) {
      return reject(err)
    }
    const req = http.request({
      hostname: u.hostname,
      port: u.port || 80,
      path: u.pathname + u.search,
      method,
      headers,
      timeout: timeoutMs,
    }, (res) => {
      const chunks = []
      res.on('data', (c) => chunks.push(c))
      res.on('end', () => resolve({ status: res.statusCode, body: Buffer.concat(chunks).toString('utf8') }))
    })
    req.on('timeout', () => { req.destroy(); reject(new Error('UPnP 请求超时')) })
    req.on('error', reject)
    if (body) req.write(body)
    req.end()
  })
}

// Full XML parser: respects <URLBase> and extracts ALL candidate WAN services
// (both WANPPPConnection and WANIPConnection) so PPPoE routers aren't skipped.
function extractControlServices(xml, locationUrl) {
  const text = String(xml || '')
  if (!text) return []

  const urlBaseMatch = text.match(/<URLBase[^>]*>([^<]+)<\/URLBase>/i)
  const effectiveBase = (urlBaseMatch && urlBaseMatch[1].trim()) ? urlBaseMatch[1].trim() : locationUrl

  const preferredOrder = [
    'urn:schemas-upnp-org:service:WANPPPConnection:1',
    'urn:schemas-upnp-org:service:WANIPConnection:2',
    'urn:schemas-upnp-org:service:WANIPConnection:1',
  ]

  const services = []
  const serviceBlockRe = /<service\b[^>]*>([\s\S]*?)<\/service>/gi
  let m
  while ((m = serviceBlockRe.exec(text)) !== null) {
    const block = m[1]
    const stM = block.match(/<serviceType[^>]*>([^<]+)<\/serviceType>/i)
    const ctrlM = block.match(/<controlURL[^>]*>([^<]+)<\/controlURL>/i)
    if (stM && ctrlM) {
      const serviceType = stM[1].trim()
      if (!/WAN(IP|PPP)Connection/i.test(serviceType)) continue
      try {
        const controlUrl = new URL(ctrlM[1].trim(), effectiveBase).toString()
        services.push({ serviceType, controlUrl, urlBase: effectiveBase })
      } catch {}
    }
  }

  services.sort((a, b) => {
    const ai = preferredOrder.findIndex((t) => t.toLowerCase() === a.serviceType.toLowerCase())
    const bi = preferredOrder.findIndex((t) => t.toLowerCase() === b.serviceType.toLowerCase())
    return (ai === -1 ? 99 : ai) - (bi === -1 ? 99 : bi)
  })
  return services
}

function extractControlInfo(xml, locationUrl) {
  const services = extractControlServices(xml, locationUrl)
  return services.length > 0 ? services[0] : null
}

// Direct HTTP fallback against default gateway(s) when Windows Public Firewall blocks UDP SSDP replies
async function probeGatewayHttpFallback(gatewayIps = [], { httpReq = httpRequest, timeoutMs = 900 } = {}) {
  const candidates = []
  for (const gw of gatewayIps.slice(0, 2)) {
    for (const ep of DIRECT_GATEWAY_ENDPOINTS) {
      for (const p of ep.paths) {
        candidates.push(`http://${gw}:${ep.port}${p}`)
      }
    }
  }
  if (!candidates.length) return null

  const results = await Promise.all(
    candidates.map(async (url) => {
      try {
        const res = await httpReq(url, 'GET', {}, null, timeoutMs)
        if (res.status >= 200 && res.status < 300 && res.body) {
          const ctrl = extractControlInfo(res.body, url)
          if (ctrl) return { location: url, ctrl }
        }
      } catch {}
      return null
    })
  )
  return results.find(Boolean) || null
}

function parseSoapError(xml) {
  const text = String(xml || '')
  const codeM = text.match(/<errorCode[^>]*>\s*(\d+)\s*<\/errorCode>/i)
  const descM = text.match(/<errorDescription[^>]*>([^<]+)<\/errorDescription>/i)
  return {
    code: codeM ? Number(codeM[1]) : null,
    description: descM ? descM[1].trim() : '',
  }
}

async function getExternalIpAddress(controlUrl, serviceType, { httpReq = httpRequest } = {}) {
  const soap = `<?xml version="1.0"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
  <s:Body>
    <u:GetExternalIPAddress xmlns:u="${serviceType}"></u:GetExternalIPAddress>
  </s:Body>
</s:Envelope>`

  try {
    const res = await httpReq(controlUrl, 'POST', {
      'Content-Type': 'text/xml; charset="utf-8"',
      'Content-Length': Buffer.byteLength(soap),
      SOAPAction: `"${serviceType}#GetExternalIPAddress"`,
    }, soap)
    if (res.status >= 200 && res.status < 300) {
      const m = String(res.body || '').match(/<NewExternalIPAddress[^>]*>\s*([^<\s]+)\s*<\/NewExternalIPAddress>/i)
      const ip = m ? m[1].trim() : ''
      return { ok: Boolean(ip), ip }
    }
    const err = parseSoapError(res.body)
    return { ok: false, ip: '', errorCode: err.code, errorDescription: err.description }
  } catch (err) {
    return { ok: false, ip: '', errorDescription: err?.message || 'error' }
  }
}

async function deletePortMapping(controlUrl, serviceType, { port, proto }, { httpReq = httpRequest } = {}) {
  const soap = `<?xml version="1.0"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
  <s:Body>
    <u:DeletePortMapping xmlns:u="${serviceType}">
      <NewRemoteHost></NewRemoteHost>
      <NewExternalPort>${port}</NewExternalPort>
      <NewProtocol>${proto}</NewProtocol>
    </u:DeletePortMapping>
  </s:Body>
</s:Envelope>`

  const res = await httpReq(controlUrl, 'POST', {
    'Content-Type': 'text/xml; charset="utf-8"',
    'Content-Length': Buffer.byteLength(soap),
    SOAPAction: `"${serviceType}#DeletePortMapping"`,
  }, soap)

  return res.status >= 200 && res.status < 300
}

async function sendAddPortMappingSoap(controlUrl, serviceType, { port, internalPort, proto, desc, lanIp, leaseDuration = 0 }, httpReq) {
  const inPort = internalPort || port
  const soap = `<?xml version="1.0"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
  <s:Body>
    <u:AddPortMapping xmlns:u="${serviceType}">
      <NewRemoteHost></NewRemoteHost>
      <NewExternalPort>${port}</NewExternalPort>
      <NewProtocol>${proto}</NewProtocol>
      <NewInternalPort>${inPort}</NewInternalPort>
      <NewInternalClient>${lanIp}</NewInternalClient>
      <NewEnabled>1</NewEnabled>
      <NewPortMappingDescription>${desc}</NewPortMappingDescription>
      <NewLeaseDuration>${leaseDuration}</NewLeaseDuration>
    </u:AddPortMapping>
  </s:Body>
</s:Envelope>`

  const res = await httpReq(controlUrl, 'POST', {
    'Content-Type': 'text/xml; charset="utf-8"',
    'Content-Length': Buffer.byteLength(soap),
    SOAPAction: `"${serviceType}#AddPortMapping"`,
  }, soap)

  if (res.status >= 200 && res.status < 300) {
    return { ok: true, status: res.status }
  }
  const err = parseSoapError(res.body)
  return { ok: false, status: res.status, errorCode: err.code, errorDescription: err.description }
}

// Add port mapping with automatic SOAP error recovery (718 conflict -> delete & retry, 725 lease -> switch lease, 724 same-port)
async function addPortMapping(controlUrl, serviceType, { port, internalPort, proto, desc, lanIp }, { httpReq = httpRequest } = {}) {
  let res = await sendAddPortMappingSoap(controlUrl, serviceType, { port, internalPort, proto, desc, lanIp, leaseDuration: 0 }, httpReq)
  if (res.ok) return { ok: true, recovered: null }

  // 718: ConflictInMappingEntry — delete stale mapping (e.g. old IP) and re-add
  if (res.errorCode === 718) {
    try {
      await deletePortMapping(controlUrl, serviceType, { port, proto }, { httpReq })
    } catch {}
    res = await sendAddPortMappingSoap(controlUrl, serviceType, { port, internalPort, proto, desc, lanIp, leaseDuration: 0 }, httpReq)
    if (res.ok) return { ok: true, recovered: '718_conflict_replaced' }
  }

  // 725: OnlyPermanentLeasesSupported / lease duration restriction -> try 3600s lease if 0 was rejected (or 0 if non-zero)
  if (res.errorCode === 725) {
    res = await sendAddPortMappingSoap(controlUrl, serviceType, { port, internalPort, proto, desc, lanIp, leaseDuration: 3600 }, httpReq)
    if (res.ok) return { ok: true, recovered: '725_lease_adjusted' }
  }

  // 724: SamePortValuesRequired — router forbids externalPort != internalPort (e.g. WoL 9009 -> 9)
  if (res.errorCode === 724) {
    return {
      ok: false,
      errorCode: 724,
      errorDescription: res.errorDescription || 'SamePortValuesRequired',
      samePortRequired: true,
    }
  }

  return res
}

function ipv4ToInt(ip) {
  const parts = String(ip || '').trim().split('.').map(Number)
  if (parts.length !== 4 || parts.some((n) => !Number.isInteger(n) || n < 0 || n > 255)) return null
  return (((parts[0] << 24) >>> 0) + ((parts[1] << 16) >>> 0) + ((parts[2] << 8) >>> 0) + (parts[3] >>> 0)) >>> 0
}

function resolveLanIpForRouter(localIfaces, matchedLocalNic, matchedLocation, gatewayIps = []) {
  if (matchedLocalNic && localIfaces.some((i) => i.address === matchedLocalNic)) {
    return matchedLocalNic
  }
  const targetHosts = []
  if (matchedLocation) {
    try { targetHosts.push(new URL(matchedLocation).hostname) } catch {}
  }
  for (const gw of gatewayIps || []) {
    if (gw) targetHosts.push(gw)
  }
  for (const host of targetHosts) {
    const hostInt = ipv4ToInt(host)
    if (hostInt === null) continue
    const sameSubnet = localIfaces.find((iface) => {
      const localInt = ipv4ToInt(iface.address)
      const maskInt = ipv4ToInt(iface.netmask || '255.255.255.0')
      return localInt !== null && maskInt !== null && (((hostInt & maskInt) >>> 0) === ((localInt & maskInt) >>> 0))
    })
    if (sameSubnet) return sameSubnet.address
  }
  return localIfaces.length ? localIfaces[0].address : null
}

async function autoMapPorts({ ports = null, httpReq = httpRequest, discoverFn = null, gatewayFn = null, netsOverride = null } = {}) {
  const targetPorts = Array.isArray(ports) && ports.length > 0 ? ports : PORTS_TO_MAP
  const localIfaces = getPhysicalLanInterfaces(netsOverride)
  let lanIp = localIfaces.length ? localIfaces[0].address : null
  if (!lanIp) {
    return {
      ok: false,
      error: '未检测到本机物理局域网网卡 IP（请确认已连接路由器 Wi-Fi 或网线）',
      diagnostics: { lanIp: null, gatewayIps: [], ssdpResponders: 0, matchedVia: 'none', summary: '无物理局域网网卡' },
    }
  }

  const gatewayIps = gatewayFn ? await gatewayFn(localIfaces) : await getDefaultGateways(localIfaces)
  lanIp = resolveLanIpForRouter(localIfaces, null, null, gatewayIps) || lanIp
  const responders = discoverFn
    ? await discoverFn({ localIfaces, gatewayIps })
    : await discoverSsdpResponders({ timeoutMs: 3000, localIfaces, gatewayIps })

  let matchedLocation = null
  let matchedCtrl = null
  let matchedVia = 'none'
  let matchedLocalNic = null
  let matchedExternalIp = ''

  // 1. Inspect all SSDP responders in priority order (default gateway IP first)
  // Try all WAN services on each responder (both WANPPPConnection and WANIPConnection)
  // and prefer the one returning a valid non-empty external IPv4.
  for (const r of responders) {
    try {
      const xmlRes = await httpReq(r.location, 'GET', {}, null, 2500)
      if (xmlRes.status >= 200 && xmlRes.status < 300 && xmlRes.body) {
        const services = extractControlServices(xmlRes.body, r.location)
        for (const ctrl of services) {
          const ipProbe = await getExternalIpAddress(ctrl.controlUrl, ctrl.serviceType, { httpReq }).catch(() => null)
          if (ipProbe?.ok && ipProbe.ip && ipProbe.ip !== '0.0.0.0') {
            matchedLocation = r.location
            matchedCtrl = ctrl
            matchedVia = 'ssdp'
            matchedLocalNic = r.localNic || null
            matchedExternalIp = ipProbe.ip
            break
          }
          if (!matchedCtrl) {
            matchedLocation = r.location
            matchedCtrl = ctrl
            matchedVia = 'ssdp'
            matchedLocalNic = r.localNic || null
          }
        }
        if (matchedExternalIp) break
      }
    } catch {}
  }

  // 2. Direct gateway HTTP fallback (bypasses Windows Public Network firewall dropping UDP SSDP replies)
  if (!matchedCtrl && gatewayIps.length > 0) {
    const direct = await probeGatewayHttpFallback(gatewayIps, { httpReq })
    if (direct) {
      matchedLocation = direct.location
      matchedCtrl = direct.ctrl
      matchedVia = 'gateway_http_fallback'
    }
  }

  // Ensure port mappings target the exact physical NIC facing the discovered router
  lanIp = resolveLanIpForRouter(localIfaces, matchedLocalNic, matchedLocation, gatewayIps) || lanIp

  if (!matchedCtrl) {
    // Check if default gateway responds to HTTP at all (helps distinguish firewall vs router UPnP off)
    let gatewayHttpReachable = false
    if (gatewayIps[0]) {
      try {
        const ping = await httpReq(`http://${gatewayIps[0]}:80/`, 'GET', {}, null, 1200)
        gatewayHttpReachable = ping.status > 0
      } catch {}
    }

    const firewallSuspected = responders.length === 0 && gatewayHttpReachable
    const upnpDisabledSuspected = responders.length > 0 || gatewayHttpReachable

    const gwDisplay = gatewayIps[0] || '路由器管理页'
    const diagHint = firewallSuspected
      ? `已连通路由器 (${gwDisplay})，但未收到 UPnP 响应：请确认路由器已开启 UPnP，或检查系统防火墙是否拦截了局域网组播/UPnP 响应；也可手动将串流端口 47984-48010 及自动配对端口 TCP 47994 转发到 ${lanIp}。`
      : `已在物理网卡 (${lanIp}) 探测路由器 (${gwDisplay})，未发现可用的 WAN 端口映射服务：请确认家用路由器已开启 UPnP，或手动将串流端口 47984-48010 及自动配对端口 TCP 47994 转发到 ${lanIp}。`

    return {
      ok: false,
      lanIp,
      gatewayIps,
      error: diagHint,
      diagnostics: {
        lanIp,
        localNics: localIfaces.map((i) => `${i.name}:${i.address}`),
        gatewayIps,
        ssdpResponders: responders.length,
        matchedVia: 'none',
        gatewayHttpReachable,
        firewallSuspected,
        upnpDisabledSuspected,
        summary: firewallSuspected ? '路由器未响应 UPnP（请确认已开启 UPnP 或检查防火墙）' : '路由器未提供 UPnP 端口映射服务',
      },
    }
  }

  // Query router's WAN external IP (distinguishes true public IPv4 from CGNAT / double NAT)
  const externalIp = matchedExternalIp || ((await getExternalIpAddress(matchedCtrl.controlUrl, matchedCtrl.serviceType, { httpReq }))?.ip || '')

  let okCount = 0
  const failed = []
  const recovered = []
  const soapErrors = []

  for (const item of targetPorts) {
    try {
      const res = await addPortMapping(matchedCtrl.controlUrl, matchedCtrl.serviceType, { ...item, lanIp }, { httpReq })
      if (res.ok) {
        okCount += 1
        if (res.recovered) recovered.push(`${item.proto}:${item.port}(${res.recovered})`)
      } else {
        failed.push(`${item.proto}:${item.port}`)
        soapErrors.push({
          rule: `${item.proto}:${item.port}`,
          code: res.errorCode || null,
          desc: res.errorDescription || '',
          samePortRequired: Boolean(res.samePortRequired),
        })
      }
    } catch (err) {
      failed.push(`${item.proto}:${item.port}`)
      soapErrors.push({ rule: `${item.proto}:${item.port}`, code: null, desc: err.message || 'error' })
    }
  }

  const viaLabel = matchedVia === 'gateway_http_fallback' ? '（通过网关直连兜底发现）' : ''
  return {
    ok: okCount > 0,
    lanIp,
    externalIp,
    gateway: matchedLocation,
    gatewayIps,
    serviceType: matchedCtrl.serviceType,
    mappedCount: okCount,
    total: targetPorts.length,
    failed,
    diagnostics: {
      lanIp,
      externalIp,
      localNics: localIfaces.map((i) => `${i.name}:${i.address}`),
      gatewayIps,
      ssdpResponders: responders.length,
      matchedVia,
      recovered,
      soapErrors,
      summary: okCount === targetPorts.length
        ? `全部 ${okCount} 条规则映射成功${viaLabel}`
        : `成功 ${okCount}/${targetPorts.length} 条${viaLabel}`,
    },
    message: okCount === targetPorts.length
      ? `成功为本机 (${lanIp}) 一键映射全部 ${okCount} 条端口规则${viaLabel}！`
      : `已映射 ${okCount}/${targetPorts.length} 条端口到 ${lanIp}${viaLabel}${failed.length ? `（失败：${failed.join(', ')}）` : ''}`,
  }
}

module.exports = {
  PORTS_TO_MAP,
  SSDP_SEARCH_TARGETS,
  getPhysicalLanInterfaces,
  getPrimaryLanIp,
  getDefaultGateways,
  parseDefaultGatewaysFromRouteOutput,
  discoverSsdpResponders,
  probeGatewayHttpFallback,
  extractControlServices,
  extractControlInfo,
  parseSoapError,
  addPortMapping,
  deletePortMapping,
  getExternalIpAddress,
  autoMapPorts,
}
