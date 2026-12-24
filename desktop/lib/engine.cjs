const { execFile, fork } = require('node:child_process');
const dgram = require('node:dgram');
const { readFile } = require('node:fs/promises');
const net = require('node:net');
const path = require('node:path');
const { setTimeout: delay } = require('node:timers/promises');
const { promisify } = require('node:util');

const execFileAsync = promisify(execFile);
const LOOPBACK_HOST = '127.0.0.1';
const TCP_PROBE_TIMEOUT_MS = 300;
const TCP_PORT_OFFSETS = [-5, 0, 21];
const UDP_PORT_OFFSETS = [9, 10, 11, 13];

function createPortConflictError(port, udp, base, systemCode) {
  const protocol = udp ? 'UDP' : 'TCP';
  const wrapped = new Error(`端口 ${port}/${protocol} 已被占用或无法使用（${systemCode}）。`);
  wrapped.code = 'PORT_CONFLICT';
  wrapped.conflictPort = port;
  wrapped.conflictProtocol = protocol;
  wrapped.conflictBasePort = base;
  wrapped.systemCode = systemCode || '';
  return wrapped;
}

function extractNetstatPort(endpoint) {
  if (!endpoint) return null;
  const colon = endpoint.lastIndexOf(':');
  if (colon === -1) return null;
  const raw = endpoint.slice(colon + 1);
  if (!/^\d+$/.test(raw)) return null;
  const port = Number(raw);
  return port >= 1 && port <= 65535 ? port : null;
}

function parseWindowsNetstatPorts(output) {
  const tcp = new Set();
  const udp = new Set();
  if (typeof output !== 'string' || !output) return {tcp, udp};

  for (const line of output.split(/\r?\n/)) {
    const tokens = line.trim().split(/\s+/);
    if (tokens.length < 3) continue;
    const proto = tokens[0].toUpperCase();
    if (proto === 'TCP') {
      if (tokens.length < 4 || tokens[3].toUpperCase() !== 'LISTENING') continue;
      const port = extractNetstatPort(tokens[1]);
      if (port !== null) tcp.add(port);
    } else if (proto === 'UDP') {
      const port = extractNetstatPort(tokens[1]);
      if (port !== null) udp.add(port);
    }
  }
  return {tcp, udp};
}

async function queryWindowsOccupiedPorts() {
  const netstatPath = path.join(process.env.SystemRoot || 'C:\\Windows', 'System32', 'netstat.exe');
  try {
    const {stdout} = await execFileAsync(netstatPath, ['-ano'], {
      windowsHide: true,
      timeout: 5000,
      maxBuffer: 4 * 1024 * 1024
    });
    return parseWindowsNetstatPorts(stdout);
  } catch {
    return null;
  }
}

function probeTcpLoopback(port, timeoutMs = TCP_PROBE_TIMEOUT_MS) {
  return new Promise(resolve => {
    let settled = false;
    const client = net.createConnection({host: LOOPBACK_HOST, port});
    const finish = occupied => {
      if (settled) return;
      settled = true;
      client.destroy();
      resolve(occupied);
    };
    client.setTimeout(timeoutMs, () => finish(false));
    client.once('connect', () => finish(true));
    client.once('error', () => finish(false));
    client.once('close', () => finish(false));
  });
}

async function closeSocket(socket, udp) {
  if (udp) {
    try {
      await new Promise(resolve => socket.close(resolve));
    } catch (error) {
      if (error.code !== 'ERR_SOCKET_DGRAM_NOT_RUNNING') throw error;
    }
    return;
  }
  if (!socket.listening) return;
  await new Promise(resolve => {
    socket.close(() => resolve());
    socket.closeAllConnections?.();
  });
}

async function checkPort(port, udp, base, options = {}) {
  if (!udp && !options.skipTcpConnect && await probeTcpLoopback(port)) {
    throw createPortConflictError(port, false, base, 'EADDRINUSE');
  }
  const socket = udp ? dgram.createSocket('udp4') : net.createServer();
  if (!udp) {
    socket.on('connection', conn => conn.destroy());
  }
  try {
    await new Promise((resolve, reject) => {
      socket.once('error', reject);
      if (udp) socket.bind({port, address: LOOPBACK_HOST, exclusive: true}, resolve);
      else socket.listen({port, host: LOOPBACK_HOST, exclusive: true}, resolve);
    });
  } catch (error) {
    throw createPortConflictError(port, udp, base, error.code);
  } finally {
    await closeSocket(socket, udp);
  }
}

async function ensurePortsAvailable(base, options = {}) {
  const platform = options.platform ?? process.platform;
  const queryOccupied = options.queryWindowsOccupiedPorts ?? queryWindowsOccupiedPorts;
  let occupied = null;
  if (platform === 'win32') {
    try {
      occupied = await queryOccupied();
    } catch {
      occupied = null;
    }
    if (occupied) {
      if (occupied.tcp?.has(base + 1)) {
        throw createPortConflictError(base + 1, false, base, 'EADDRINUSE');
      }
      for (const offset of TCP_PORT_OFFSETS) {
        if (occupied.tcp?.has(base + offset)) {
          throw createPortConflictError(base + offset, false, base, 'EADDRINUSE');
        }
      }
      for (const offset of UDP_PORT_OFFSETS) {
        if (occupied.udp?.has(base + offset)) {
          throw createPortConflictError(base + offset, true, base, 'EADDRINUSE');
        }
      }
    }
  }

  const probeOptions = {skipTcpConnect: Boolean(occupied)};
  await checkPort(base + 1, false, base, probeOptions);
  await Promise.all([
    ...TCP_PORT_OFFSETS.map(offset => checkPort(base + offset, false, base, probeOptions)),
    ...UDP_PORT_OFFSETS.map(offset => checkPort(base + offset, true, base, probeOptions))
  ]);
}

function engineArguments(profile, port, platform = process.platform) {
  const args = [
    profile.config, `port=${port}`, 'origin_web_ui_allowed=pc', 'system_tray=disabled', 'upnp=disabled',
    'minimum_fps_target=5',
    'credentials_file=sl-management.json', 'file_state=sunshine_state.json',
    'file_apps=apps.json', 'pkey=credentials/cakey.pem', 'cert=credentials/cacert.pem', 'log_path=sunshine.log'
  ];
  if (platform === 'win32') {
    args.push('install_steam_audio_drivers=disabled', 'nvenc_opengl_vulkan_on_dxgi=disabled');
  }
  return args;
}

function launchEngine(profile, port, options = {}) {
  const platform = options.platform ?? process.platform;
  const worker = fork(path.join(__dirname, 'engine-worker.cjs'), [], {
    env: {...process.env, ELECTRON_RUN_AS_NODE: '1'},
    stdio: ['ignore', 'ignore', 'ignore', 'ipc'],
    execPath: options.execPath ?? process.execPath,
    detached: true, windowsHide: true
  });
  let engineExit;
  let workerError;
  worker.on('message', message => {
    if (message.type === 'error' || message.type === 'exit') engineExit = message;
  });
  const exited = new Promise(resolve => {
    worker.once('error', error => { workerError = error; resolve(); });
    worker.once('exit', resolve);
  });

  worker.send({
    executable: profile.executable,
    args: engineArguments(profile, port, platform),
    cwd: profile.workingDirectory ?? profile.root,
    consoleLog: profile.consoleLog,
    terminationHelper: profile.terminationHelper,
    disableGlobalNvidiaPreferences: platform === 'win32',
    envOverrides: platform === 'darwin' && profile.configDirectory
      ? {SIDELANTERN_ENGINE_CONFIG_DIR: profile.configDirectory, SIDELANTERN_MANUAL_PERMISSIONS: '1'}
      : {}
  }, error => { if (error) workerError = error; });

  return {
    exited,
    failure() {
      return workerError?.code ?? engineExit?.code ?? engineExit?.signal ?? '未知原因';
    },
    async stop() {
      if (worker.connected) worker.disconnect();
      const marker = Symbol('timeout');
      if (await Promise.race([exited, delay(15000, marker, {ref: false})]) === marker) {
        throw new Error('等待本机串流服务退出超时。');
      }
    }
  };
}

async function waitForEngine({engine, profile, port, createClient, timeout = 30000}) {
  const expiredAt = Date.now() + timeout;
  let exited = false;
  engine.exited.then(() => { exited = true; });
  let lastError;
  let pinged = false;
  while (Date.now() < expiredAt && !exited) {
    try {
      const certificate = await readFile(profile.certificate);
      const client = createClient({port: port + 1, username: profile.username, password: profile.password, certificate});
      if (typeof client.ping === 'function') {
        await client.ping();
        pinged = true;
      }
      const settings = await client.getSettings();
      if (!exited) return {client, settings};
    } catch (error) {
      lastError = error;
      const statusCode = error?.statusCode;
      const msg = String(error?.message || '');
      if (statusCode === 401 || statusCode === 403) {
        throw new Error(`本机串流服务管理凭据校验失败（HTTP ${statusCode}），请重启 QLink 自动修复。`, {cause: error});
      }
      if (error?.code === 'SIDELANTERN_CERT_MISMATCH' || /证书与私有实例不匹配/.test(msg)) {
        throw new Error(`本机串流服务证书与当前实例不匹配（${msg}）。请查看引擎日志。`, {cause: error});
      }
    }
    await Promise.race([delay(400), engine.exited]);
  }
  if (exited) throw new Error(`本机串流服务已退出（${engine.failure()}）。请查看引擎日志。`);
  const detail = lastError?.code || lastError?.statusCode || lastError?.message || '超时无响应';
  const context = pinged ? `管理端口已连通但读取设置失败：${detail}` : `原因：${detail}`;
  throw new Error(`本机串流服务启动超时或未就绪（${context}）。请查看引擎日志。`, {cause: lastError});
}

module.exports = {engineArguments, ensurePortsAvailable, launchEngine, parseWindowsNetstatPorts, waitForEngine};
