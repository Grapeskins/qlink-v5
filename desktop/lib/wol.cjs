const dgram = require('node:dgram');
const os = require('node:os');
const { execFile } = require('node:child_process');

const VIRTUAL_IFACE_RE = /vethernet|wsl|docker|hyper-v|vmware|vmnet|virtualbox|vbox|easytier|wintun|wireguard|tailscale|zerotier|tap-windows|tap0|tun\d|utun|loopback|npcap|bluetooth|isatap|teredo|hamachi|radmin/i;
const WIRED_IFACE_RE = /以太网|ethernet|local area connection|本地连接|lan|en\d|eth\d|realtek.*gbe|intel.*ethernet|killer.*e\d/i;
const WIFI_IFACE_RE = /wlan|wi-?fi|wireless|无线/i;

function normalizeMac(mac) {
  const clean = String(mac || '').trim().toUpperCase().replace(/[^0-9A-F]/g, '');
  if (clean.length !== 12) return '';
  return clean.match(/.{2}/g).join(':');
}

function isValidIpv4(ip) {
  const parts = String(ip || '').trim().split('.');
  if (parts.length !== 4) return false;
  return parts.every((p) => /^\d+$/.test(p) && Number(p) >= 0 && Number(p) <= 255);
}

function computeSubnetBroadcast(ip, netmask) {
  if (!isValidIpv4(ip) || !isValidIpv4(netmask)) return '255.255.255.255';
  const ipParts = ip.split('.').map(Number);
  const maskParts = netmask.split('.').map(Number);
  const bcast = ipParts.map((octet, idx) => (octet | (~maskParts[idx] & 255)) & 255);
  return bcast.join('.');
}

function getLocalWiredInterfaces() {
  const ifaces = os.networkInterfaces() || {};
  const list = [];
  for (const [name, entries] of Object.entries(ifaces)) {
    if (VIRTUAL_IFACE_RE.test(name)) continue;
    for (const item of entries || []) {
      const isV4 = item && (item.family === 'IPv4' || item.family === 4);
      if (!isV4 || item.internal) continue;
      const mac = normalizeMac(item.mac);
      if (!mac || mac === '00:00:00:00:00:00') continue;
      if (item.address.startsWith('10.126.126.') || item.address.startsWith('169.254.')) continue;
      const isWifi = WIFI_IFACE_RE.test(name);
      const isWired = WIRED_IFACE_RE.test(name) || !isWifi;
      list.push({
        name,
        mac,
        ip: item.address,
        netmask: item.netmask || '255.255.255.0',
        broadcast: computeSubnetBroadcast(item.address, item.netmask || '255.255.255.0'),
        isWired,
        isWifi
      });
    }
  }
  list.sort((a, b) => Number(b.isWired) - Number(a.isWired) || a.name.localeCompare(b.name));
  return list;
}

function buildMagicPacket(mac) {
  const normalized = normalizeMac(mac);
  if (!normalized) {
    throw new Error('无效的网卡 MAC 地址格式（示例：AA:BB:CC:DD:EE:FF）');
  }
  const macBytes = Buffer.from(normalized.replace(/:/g, ''), 'hex');
  const packet = Buffer.alloc(6 + 16 * 6);
  packet.fill(0xff, 0, 6);
  for (let i = 0; i < 16; i += 1) {
    macBytes.copy(packet, 6 + i * 6);
  }
  return packet;
}

function sendMagicPacket({ mac, address = '255.255.255.255', port = 9, count = 3, intervalMs = 80 } = {}) {
  return new Promise((resolve) => {
    let packet;
    try {
      packet = buildMagicPacket(mac);
    } catch (err) {
      return resolve({ ok: false, error: err.message });
    }
    const targetPort = Math.max(1, Math.min(65535, Number(port) || 9));
    const targetAddress = String(address || '255.255.255.255').trim();
    const repeat = Math.max(1, Math.min(5, Number(count) || 3));
    const socket = dgram.createSocket('udp4');
    let settled = false;
    const finish = (result) => {
      if (settled) return;
      settled = true;
      try { socket.close(); } catch {}
      resolve(result);
    };

    socket.on('error', (err) => {
      finish({ ok: false, address: targetAddress, port: targetPort, error: `发送 WoL 魔术包失败：${err.message}` });
    });

    socket.bind(0, () => {
      try {
        socket.setBroadcast(true);
      } catch {}
      let sentCount = 0;
      const sendOne = () => {
        if (settled) return;
        socket.send(packet, 0, packet.length, targetPort, targetAddress, (err) => {
          if (err) {
            return finish({ ok: false, address: targetAddress, port: targetPort, error: `发送 WoL 魔术包失败：${err.message}` });
          }
          sentCount += 1;
          if (sentCount >= repeat) {
            return finish({
              ok: true,
              mac: normalizeMac(mac),
              address: targetAddress,
              port: targetPort,
              packetsSent: sentCount
            });
          }
          setTimeout(sendOne, intervalMs);
        });
      };
      sendOne();
    });
  });
}

async function sendWolToDevice(wolConfig = {}, { lanOnly = false } = {}) {
  const mac = normalizeMac(wolConfig.mac);
  if (!mac) {
    return { ok: false, error: '未配置有效的网卡 MAC 地址，无法发送网络唤醒包' };
  }
  const targets = [];
  const seen = new Set();
  const addTarget = (address, port) => {
    const cleanAddr = String(address || '').trim();
    const cleanPort = Math.max(1, Math.min(65535, Number(port) || 9));
    if (!cleanAddr) return;
    const key = `${cleanAddr}:${cleanPort}`;
    if (seen.has(key)) return;
    seen.add(key);
    targets.push({ address: cleanAddr, port: cleanPort });
  };

  if (wolConfig.broadcast) addTarget(wolConfig.broadcast, Number(wolConfig.lanPort) || 9);
  for (const iface of getLocalWiredInterfaces()) {
    if (iface.broadcast) addTarget(iface.broadcast, Number(wolConfig.lanPort) || 9);
  }
  addTarget('255.255.255.255', Number(wolConfig.lanPort) || 9);

  if (!lanOnly && wolConfig.wanHost) {
    addTarget(wolConfig.wanHost, Number(wolConfig.wanPort) || 9009);
  }

  const results = await Promise.all(
    targets.map((t) => sendMagicPacket({ mac, address: t.address, port: t.port, count: 3, intervalMs: 60 }))
  );
  const succeeded = results.filter((r) => r.ok);
  if (!succeeded.length) {
    return {
      ok: false,
      mac,
      results,
      error: results[0]?.error || '网络唤醒包发送失败'
    };
  }
  return {
    ok: true,
    mac,
    targets: succeeded.map((s) => `${s.address}:${s.port}`),
    results,
    message: `已向 ${mac} 发送网络唤醒包（${succeeded.length} 条路径）`
  };
}

function runPsJson(script, timeoutMs = 6000) {
  return new Promise((resolve) => {
    execFile(
      'powershell.exe',
      ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-Command', script],
      { windowsHide: true, timeout: timeoutMs, encoding: 'utf8' },
      (err, stdout) => {
        if (err || !stdout) return resolve(null);
        try {
          resolve(JSON.parse(stdout.trim()));
        } catch {
          resolve(null);
        }
      }
    );
  });
}

async function checkLocalWolReadiness() {
  const wiredInterfaces = getLocalWiredInterfaces();
  const primaryWired = wiredInterfaces.find((i) => i.isWired) || wiredInterfaces[0] || null;

  const ps = `
    $fastBoot = $null
    try {
      $p = Get-ItemProperty -Path 'HKLM:\\SYSTEM\\CurrentControlSet\\Control\\Session Manager\\Power' -Name 'HiberbootEnabled' -ErrorAction Stop
      $fastBoot = [int]$p.HiberbootEnabled
    } catch { $fastBoot = -1 }
    $adapters = @()
    try {
      $up = Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' }
      foreach ($a in $up) {
        $pm = $null
        try { $pm = Get-NetAdapterPowerManagement -Name $a.Name -ErrorAction SilentlyContinue } catch {}
        $adapters += [PSCustomObject]@{
          name = $a.Name
          desc = $a.InterfaceDescription
          mac = $a.MacAddress
          wakeMagic = if ($pm) { [string]$pm.WakeOnMagicPacket } else { 'Unknown' }
        }
      }
    } catch {}
    [PSCustomObject]@{
      fastBoot = $fastBoot
      adapters = $adapters
    } | ConvertTo-Json -Depth 4 -Compress
  `;
  const sys = process.platform === 'win32' ? await runPsJson(ps, 6000) : null;
  const items = [];

  items.push({
    id: 'wired-nic',
    name: '物理有线网卡与 MAC 地址',
    ok: Boolean(primaryWired && primaryWired.isWired),
    detail: primaryWired
      ? `${primaryWired.name} · MAC ${primaryWired.mac} · 广播 ${primaryWired.broadcast}`
      : '未检测到活动的有线网卡（WoL 网络唤醒需要插网线）',
    fixHint: primaryWired?.isWired ? '' : '请为被控主机接入有线网线，无线网卡绝大多数不支持关机后 WoL 唤醒。'
  });

  const fastBootVal = sys ? sys.fastBoot : -1;
  const fastBootOff = fastBootVal === 0;
  items.push({
    id: 'fast-startup',
    name: 'Windows 快速启动（需关闭）',
    ok: fastBootOff,
    detail: fastBootOff
      ? '已关闭快速启动，关机后网卡可保持待机监听'
      : (fastBootVal === 1
        ? '当前处于开启状态，会导致关机后 WoL 失效'
        : '无法读取注册表状态，建议手动确认已关闭'),
    fixHint: fastBootOff ? '' : '控制面板 → 电源选项 → 选择电源按钮的功能 → 取消勾选「启用快速启动」。'
  });

  const adapters = Array.isArray(sys?.adapters) ? sys.adapters : (sys?.adapters ? [sys.adapters] : []);
  const wolEnabledAdapter = adapters.find((a) => /enabled/i.test(String(a.wakeMagic || '')));
  items.push({
    id: 'nic-wol',
    name: '网卡魔术包唤醒权限',
    ok: Boolean(wolEnabledAdapter),
    detail: wolEnabledAdapter
      ? `${wolEnabledAdapter.name} 已开启 WakeOnMagicPacket`
      : (adapters.length
        ? `检测到网卡 ${adapters[0].name}（WakeOnMagicPacket=${adapters[0].wakeMagic}）`
        : '未读取到物理网卡电源管理状态'),
    fixHint: wolEnabledAdapter ? '' : '设备管理器 → 网络适配器 → 右键有线网卡属性 → 电源管理勾选「允许此设备唤醒计算机」。'
  });

  return {
    ok: items.every((i) => i.ok),
    items,
    primaryInterface: primaryWired,
    wiredInterfaces
  };
}

module.exports = {
  normalizeMac,
  computeSubnetBroadcast,
  getLocalWiredInterfaces,
  buildMagicPacket,
  sendMagicPacket,
  sendWolToDevice,
  checkLocalWolReadiness
};
