const { fork } = require('node:child_process');
const dgram = require('node:dgram');
const { readFile } = require('node:fs/promises');
const net = require('node:net');
const path = require('node:path');
const { setTimeout: delay } = require('node:timers/promises');

const LOOPBACK_HOST = '127.0.0.1';
const TCP_PROBE_TIMEOUT_MS = 300;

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
  await new Promise(resolve => socket.close(() => resolve()));
}

async function checkPort(port, udp, base) {
  if (!udp && await probeTcpLoopback(port)) {
    throw createPortConflictError(port, false, base, 'EADDRINUSE');
  }
  const socket = udp ? dgram.createSocket('udp4') : net.createServer();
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

async function ensurePortsAvailable(base) {
  await checkPort(base + 1, false, base);
  await Promise.all([
    ...[-5, 0, 21].map(offset => checkPort(base + offset, false, base)),
    ...[9, 10, 11, 13].map(offset => checkPort(base + offset, true, base))
  ]);
}

function engineArguments(profile, port, platform = process.platform) {
  const args = [
    profile.config, `port=${port}`, 'origin_web_ui_allowed=pc', 'system_tray=disabled', 'upnp=disabled',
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
        throw new Error('等待测试串流引擎退出超时。');
      }
    }
  };
}

async function waitForEngine({engine, profile, port, createClient, timeout = 20000}) {
  const expiredAt = Date.now() + timeout;
  let exited = false;
  engine.exited.then(() => { exited = true; });
  let lastError;
  while (Date.now() < expiredAt && !exited) {
    try {
      const certificate = await readFile(profile.certificate);
      const client = createClient({port: port + 1, username: profile.username, password: profile.password, certificate});
      const settings = await client.getSettings();
      if (!exited) return {client, settings};
    } catch (error) {
      lastError = error;
    }
    await Promise.race([delay(400), engine.exited]);
  }
  if (exited) throw new Error(`测试串流引擎已退出（${engine.failure()}）。请查看引擎日志。`);
  throw new Error(`测试串流引擎未就绪。请查看引擎日志。`, {cause: lastError});
}

module.exports = {engineArguments, ensurePortsAvailable, launchEngine, waitForEngine};
