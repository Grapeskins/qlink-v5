const assert = require('node:assert/strict');
const { fork } = require('node:child_process');
const { createHash } = require('node:crypto');
const dgram = require('node:dgram');
const { once } = require('node:events');
const fs = require('node:fs/promises');
const { createServer } = require('node:net');
const { tmpdir } = require('node:os');
const path = require('node:path');
const test = require('node:test');
const { prepareProfile, syncProfilePort } = require('../lib/profile.cjs');
const { engineArguments, ensurePortsAvailable, parseWindowsNetstatPorts } = require('../lib/engine.cjs');

const storage = {
  encryptString: value => Buffer.from(value, 'utf8'),
  decryptString: value => value.toString('utf8')
};

test('stages a separate executable, config and working credentials without touching the source', async t => {
  const temp = await fs.realpath(await fs.mkdtemp(path.join(tmpdir(), 'side-lantern-test-')));
  t.after(() => fs.rm(temp, {recursive: true, force: true}));
  const source = path.join(temp, 'source');
  const target = path.join(temp, 'private');
  await fs.mkdir(path.join(source, 'assets'), {recursive: true});
  await fs.mkdir(path.join(source, 'config'));
  await fs.writeFile(path.join(source, 'sunshine.exe'), 'engine');
  await fs.writeFile(path.join(source, 'assets', 'apps.json'), '{"apps":[]}');
  await fs.writeFile(path.join(source, 'config', 'sunshine.conf'), 'original');
  await assert.rejects(prepareProfile({source, target: path.join(source, 'unwanted'), port: 48989, storage, platform: 'win32'}), /独立/);
  await assert.rejects(fs.stat(path.join(source, 'unwanted')), {code: 'ENOENT'});
  const linkedTarget = path.join(temp, 'linked');
  await fs.mkdir(linkedTarget);
  await fs.symlink(path.join(source, 'config'), path.join(linkedTarget, 'config'), 'junction');
  await assert.rejects(prepareProfile({source, target: linkedTarget, port: 48989, storage, platform: 'win32'}), /外部目录/);
  await assert.rejects(fs.stat(path.join(source, 'config', 'sl-management.json')), {code: 'ENOENT'});

  const inputs = {source, target, port: 48989, storage, platform: 'win32'};
  const profile = await prepareProfile(inputs);
  const conf = await fs.readFile(profile.config, 'utf8');
  const auth = JSON.parse(await fs.readFile(profile.credentials, 'utf8'));
  assert.match(conf, /^port = 48989$/m);
  assert.doesNotMatch(conf, /^sunshine_name\s*=/m);
  assert.match(conf, /^origin_web_ui_allowed = pc$/m);
  assert.match(conf, /^upnp = disabled$/m);
  assert.equal(auth.username, profile.username);
  assert.equal(auth.password, createHash('sha256').update(profile.password + auth.salt).digest().reverse().toString('hex').toUpperCase());
  assert.equal(await fs.readFile(profile.executable, 'utf8'), 'engine');
  await fs.appendFile(profile.config, 'unknown_option = keep\n');
  assert.equal((await prepareProfile(inputs)).password, profile.password);
  assert.match(await fs.readFile(profile.config, 'utf8'), /unknown_option = keep/);
  assert.equal(await fs.readFile(path.join(source, 'config', 'sunshine.conf'), 'utf8'), 'original');
  const installed = await prepareProfile({...inputs, target: path.join(temp, 'installed'), port: 47989, installed: true});
  assert.equal(installed.executable, path.join(source, 'sunshine.exe'));
  await assert.rejects(fs.access(path.join(installed.root, 'sunshine.exe')), {code: 'ENOENT'});
  const installedConf = await fs.readFile(installed.config, 'utf8');
  assert.match(installedConf, /^port = 47989$/m);
  assert.doesNotMatch(installedConf, /^sunshine_name\s*=/m);
});

test('removes only the legacy default hostname from existing profiles', async t => {
  const temp = await fs.realpath(await fs.mkdtemp(path.join(tmpdir(), 'side-lantern-test-')));
  t.after(() => fs.rm(temp, {recursive: true, force: true}));
  const source = path.join(temp, 'source');
  const target = path.join(temp, 'installed');
  await fs.mkdir(source);
  await fs.writeFile(path.join(source, 'sunshine.exe'), 'engine');
  const inputs = {source, target, port: 47989, storage, installed: true, platform: 'win32'};
  const {config} = await prepareProfile(inputs);
  const existingSettings = '# 用户设置\r\nport = 47989\r\nmax_bitrate = 10000\r\n';
  await fs.writeFile(config, 'sunshine_name = SideLantern\r\n' + existingSettings);
  await prepareProfile(inputs);
  assert.equal(await fs.readFile(config, 'utf8'), existingSettings);

  const customized = existingSettings + 'sunshine_name = 客厅电脑';
  await fs.writeFile(config, customized);
  await prepareProfile(inputs);
  assert.equal(await fs.readFile(config, 'utf8'), customized);
});

test('worker stops its own engine when the desktop IPC owner disappears', {timeout: 6000}, async t => {
  const temp = await fs.mkdtemp(path.join(tmpdir(), 'side-lantern-worker-'));
  t.after(() => fs.rm(temp, {recursive: true, force: true}));
  const worker = fork(path.join(__dirname, '../lib/engine-worker.cjs'), [], {stdio: ['ignore', 'ignore', 'ignore', 'ipc']});
  t.after(() => { if (worker.connected) worker.disconnect(); });
  const exit = once(worker, 'exit');
  const reply = once(worker, 'message');
  worker.send({ executable: process.execPath, args: ['-e', 'setInterval(() => {}, 1000)'],
    cwd: temp, consoleLog: path.join(temp, 'engine.log') });
  const [message] = await reply;
  assert.equal(message.type, 'started');
  assert.doesNotThrow(() => process.kill(message.pid, 0));

  worker.disconnect();
  await exit;
  assert.throws(() => process.kill(message.pid, 0), {code: 'ESRCH'});
});

test('engine startup pins writable paths to its private profile even if settings were changed on disk', () => {
  const config = 'E:\\dev\\host\\config\\sunshine.conf';
  assert.deepEqual(engineArguments({config}, 48989, 'win32'), [
    config, 'port=48989', 'origin_web_ui_allowed=pc', 'system_tray=disabled', 'upnp=disabled',
    'minimum_fps_target=5',
    'credentials_file=sl-management.json', 'file_state=sunshine_state.json',
    'file_apps=apps.json', 'pkey=credentials/cakey.pem', 'cert=credentials/cacert.pem', 'log_path=sunshine.log',
    'install_steam_audio_drivers=disabled', 'nvenc_opengl_vulkan_on_dxgi=disabled'
  ]);
});

test('stages a macOS profile from Contents/MacOS/Sunshine or MacOS/Sunshine without copying binaries', async t => {
  const temp = await fs.mkdtemp(path.join(tmpdir(), 'side-lantern-mac-test-'));
  t.after(() => fs.rm(temp, {recursive: true, force: true}));

  const appSource = path.join(temp, 'Sunshine.app');
  const appTarget = path.join(temp, 'private-app');
  await fs.mkdir(path.join(appSource, 'Contents', 'MacOS'), {recursive: true});
  await fs.mkdir(path.join(appSource, 'Contents', 'Resources', 'assets'), {recursive: true});
  await fs.writeFile(path.join(appSource, 'Contents', 'MacOS', 'Sunshine'), 'mac-engine');
  await fs.writeFile(path.join(appSource, 'Contents', 'Resources', 'assets', 'apps.json'), '{"apps":[]}');

  const profile = await prepareProfile({source: appSource, target: appTarget, port: 48989, storage, platform: 'darwin'});
  assert.equal(profile.executable, path.join(await fs.realpath(appSource), 'Contents', 'MacOS', 'Sunshine'));
  assert.equal(profile.workingDirectory, path.dirname(profile.executable));
  assert.equal(profile.configDirectory, path.join(await fs.realpath(appTarget), 'config'));
  assert.equal(profile.terminationHelper, null);
  await assert.rejects(fs.access(path.join(appTarget, 'assets')), {code: 'ENOENT'});
  const conf = await fs.readFile(profile.config, 'utf8');
  assert.match(conf, /^port = 48989$/m);
  assert.doesNotMatch(conf, /vigembus/);

  const helperSource = path.join(temp, 'engine-dir');
  const helperTarget = path.join(temp, 'private-helper');
  await fs.mkdir(path.join(helperSource, 'MacOS'), {recursive: true});
  await fs.mkdir(path.join(helperSource, 'Resources', 'assets'), {recursive: true});
  await fs.writeFile(path.join(helperSource, 'MacOS', 'Sunshine'), 'mac-engine');
  await fs.writeFile(path.join(helperSource, 'Resources', 'assets', 'apps.json'), '{"apps":[]}');
  const helperProfile = await prepareProfile({source: helperSource, target: helperTarget, port: 47989, storage, installed: true, platform: 'darwin'});
  assert.equal(helperProfile.executable, path.join(await fs.realpath(helperSource), 'MacOS', 'Sunshine'));
});

test('rotates management.secret and sl-management.json on ROTATE_SECRET without losing pairings or apps', async t => {
  const temp = await fs.realpath(await fs.mkdtemp(path.join(tmpdir(), 'side-lantern-rotate-secret-')));
  t.after(() => fs.rm(temp, {recursive: true, force: true}));

  const engine = path.join(temp, 'engine');
  const target = path.join(temp, 'host');
  await fs.mkdir(path.join(engine, 'MacOS'), {recursive: true});
  await fs.mkdir(path.join(engine, 'Resources', 'assets'), {recursive: true});
  await fs.writeFile(path.join(engine, 'MacOS', 'Sunshine'), 'mac-engine');
  await fs.writeFile(path.join(engine, 'Resources', 'assets', 'apps.json'), '{"apps":[]}');

  await fs.mkdir(path.join(target, 'config'), {recursive: true});
  await fs.writeFile(path.join(target, 'management.secret'), 'legacy-keychain-cipher');
  await fs.writeFile(path.join(target, 'config', 'sl-management.json'), '{"username":"side-lantern","salt":"old","password":"OLD"}');
  await fs.writeFile(path.join(target, 'config', 'sunshine_state.json'), '{"root":{"uniqueid":"keep-me"}}');
  await fs.writeFile(path.join(target, 'config', 'apps.json'), '{"apps":[{"name":"KeepApp"}]}');

  const localStorage = {
    encryptString: value => Buffer.from(`sl-local-v1:${value}`, 'utf8'),
    decryptString: bytes => {
      const text = Buffer.from(bytes).toString('utf8');
      if (!text.startsWith('sl-local-v1:')) {
        const error = new Error('rotate');
        error.code = 'ROTATE_SECRET';
        throw error;
      }
      return text.slice('sl-local-v1:'.length);
    }
  };

  const profile = await prepareProfile({source: engine, target, port: 47989, storage: localStorage, installed: true, platform: 'darwin'});
  assert.ok(profile.password.length > 0);
  const rotatedSecret = await fs.readFile(path.join(target, 'management.secret'), 'utf8');
  assert.equal(rotatedSecret, `sl-local-v1:${profile.password}`);
  const creds = JSON.parse(await fs.readFile(profile.credentials, 'utf8'));
  assert.notEqual(creds.salt, 'old');
  assert.equal(await fs.readFile(path.join(target, 'config', 'sunshine_state.json'), 'utf8'), '{"root":{"uniqueid":"keep-me"}}');
  assert.equal(await fs.readFile(path.join(target, 'config', 'apps.json'), 'utf8'), '{"apps":[{"name":"KeepApp"}]}');
});

test('macOS engine arguments omit Windows-only settings', () => {
  const config = '/tmp/host/config/sunshine.conf';
  assert.deepEqual(engineArguments({config}, 48989, 'darwin'), [
    config, 'port=48989', 'origin_web_ui_allowed=pc', 'system_tray=disabled', 'upnp=disabled',
    'minimum_fps_target=5',
    'credentials_file=sl-management.json', 'file_state=sunshine_state.json',
    'file_apps=apps.json', 'pkey=credentials/cakey.pem', 'cert=credentials/cacert.pem', 'log_path=sunshine.log'
  ]);
});

test('port preflight rejects an existing local management listener without closing it', async t => {
  const listener = createServer();
  t.after(() => new Promise(resolve => listener.close(resolve)));
  listener.listen(0, '0.0.0.0');
  await once(listener, 'listening');
  const occupied = listener.address().port;
  await assert.rejects(
    ensurePortsAvailable(occupied - 1),
    error => error.code === 'PORT_CONFLICT' &&
      error.conflictPort === occupied &&
      error.conflictProtocol === 'TCP' &&
      error.conflictBasePort === occupied - 1 &&
      error.systemCode === 'EADDRINUSE' &&
      new RegExp(`${occupied}/TCP`).test(error.message)
  );
  assert.equal(listener.listening, true);
});

test('port preflight detects 127.0.0.1 TCP, :: TCP, and 0.0.0.0 UDP conflicts without binding 0.0.0.0', async t => {
  const engineSource = await fs.readFile(path.join(__dirname, '..', 'lib', 'engine.cjs'), 'utf8');
  assert.doesNotMatch(engineSource, /0\.0\.0\.0/);

  const loopbackListener = createServer();
  t.after(() => new Promise(resolve => loopbackListener.close(resolve)));
  loopbackListener.listen(0, '127.0.0.1');
  await once(loopbackListener, 'listening');
  const loopbackPort = loopbackListener.address().port;
  await assert.rejects(
    ensurePortsAvailable(loopbackPort - 1),
    error => error.code === 'PORT_CONFLICT' &&
      error.conflictPort === loopbackPort &&
      error.conflictProtocol === 'TCP' &&
      error.conflictBasePort === loopbackPort - 1 &&
      error.systemCode === 'EADDRINUSE'
  );
  assert.equal(loopbackListener.listening, true);

  const ipv6Listener = createServer();
  let ipv6Available = false;
  try {
    await new Promise((resolve, reject) => {
      ipv6Listener.once('error', reject);
      ipv6Listener.listen({port: 0, host: '::', ipv6Only: false}, resolve);
    });
    ipv6Available = true;
  } catch (error) {
    if (error.code !== 'EAFNOSUPPORT' && error.code !== 'EADDRNOTAVAIL') throw error;
  }
  if (ipv6Available) {
    t.after(() => new Promise(resolve => ipv6Listener.close(resolve)));
    const ipv6Port = ipv6Listener.address().port;
    await assert.rejects(
      ensurePortsAvailable(ipv6Port - 1),
      error => error.code === 'PORT_CONFLICT' &&
        error.conflictPort === ipv6Port &&
        error.conflictProtocol === 'TCP' &&
        error.conflictBasePort === ipv6Port - 1 &&
        error.systemCode === 'EADDRINUSE'
    );
    assert.equal(ipv6Listener.listening, true);
  }

  let freeBase = null;
  for (let attempt = 0; attempt < 20; attempt++) {
    const probe = dgram.createSocket('udp4');
    await new Promise((resolve, reject) => {
      probe.once('error', reject);
      probe.bind(0, '127.0.0.1', resolve);
    });
    const candidatePort = probe.address().port;
    await new Promise(resolve => probe.close(resolve));
    const candidateBase = candidatePort - 9;
    if (candidateBase < 1029 || candidateBase > 65514) continue;
    try {
      await ensurePortsAvailable(candidateBase);
      freeBase = candidateBase;
      break;
    } catch (error) {
      if (error.code !== 'PORT_CONFLICT') throw error;
    }
  }
  assert.notEqual(freeBase, null, 'failed to find an available port block for UDP conflict test');

  const udpListener = dgram.createSocket('udp4');
  await new Promise((resolve, reject) => {
    udpListener.once('error', reject);
    udpListener.bind({port: freeBase + 9, address: '0.0.0.0', exclusive: true}, resolve);
  });
  t.after(() => new Promise(resolve => {
    try {
      udpListener.close(resolve);
    } catch (error) {
      if (error.code === 'ERR_SOCKET_DGRAM_NOT_RUNNING') resolve();
      else throw error;
    }
  }));
  await assert.rejects(
    ensurePortsAvailable(freeBase),
    error => error.code === 'PORT_CONFLICT' &&
      error.conflictPort === freeBase + 9 &&
      error.conflictProtocol === 'UDP' &&
      error.conflictBasePort === freeBase &&
      (error.systemCode === 'EADDRINUSE' || error.systemCode === 'EACCES') &&
      new RegExp(`${freeBase + 9}/UDP`).test(error.message)
  );
});

test('parseWindowsNetstatPorts parses localized output, IPv4/IPv6 TCP LISTENING, and UDP endpoints', () => {
  const sample = [
    '',
    '活动连接',
    '',
    '  协议  本地地址          外部地址        状态           PID',
    '  TCP    0.0.0.0:47989          0.0.0.0:0              LISTENING       4321',
    '  tcp    127.0.0.1:47990        0.0.0.0:0              listening       4321',
    '  TCP    [::]:48010             [::]:0                 LISTENING       4321',
    '  TCP    [fe80::1%12]:47984     [::]:0                 LISTENING       4321',
    '  TCP    192.168.1.5:47989      192.168.1.10:55555     ESTABLISHED     5678',
    '  TCP    127.0.0.1:47991        127.0.0.1:51234        TIME_WAIT       0',
    '  TCP    127.0.0.1:47992        127.0.0.1:51235        CLOSE_WAIT      1234',
    '  UDP    0.0.0.0:47998          *:*                                    4321',
    '  udp    127.0.0.1:48000        *:*                                    4321',
    '  UDP    [::]:47999             *:*                                    4321',
    '  UDP    [::1]:48002            *:*                                    4321',
    '  UDP    0.0.0.0:*              *:*                                    1000',
    '  UDP    [::1]                  *:*                                    1000',
    ''
  ].join('\r\n');

  const parsed = parseWindowsNetstatPorts(sample);
  assert.deepEqual([...parsed.tcp].sort((a, b) => a - b), [47984, 47989, 47990, 48010]);
  assert.deepEqual([...parsed.udp].sort((a, b) => a - b), [47998, 47999, 48000, 48002]);
  assert.deepEqual(parseWindowsNetstatPorts(''), {tcp: new Set(), udp: new Set()});
});

test('Windows port preflight uses netstat snapshot for TCP/UDP conflicts and falls back when netstat fails', async t => {
  await assert.rejects(
    ensurePortsAvailable(47989, {
      platform: 'win32',
      queryWindowsOccupiedPorts: async () => ({
        tcp: new Set([47990, 47984]),
        udp: new Set([47998])
      })
    }),
    error => error.code === 'PORT_CONFLICT' &&
      error.conflictPort === 47990 &&
      error.conflictProtocol === 'TCP' &&
      error.conflictBasePort === 47989 &&
      error.systemCode === 'EADDRINUSE' &&
      /47990\/TCP/.test(error.message)
  );

  await assert.rejects(
    ensurePortsAvailable(47989, {
      platform: 'win32',
      queryWindowsOccupiedPorts: async () => ({
        tcp: new Set([47984]),
        udp: new Set()
      })
    }),
    error => error.code === 'PORT_CONFLICT' &&
      error.conflictPort === 47984 &&
      error.conflictProtocol === 'TCP' &&
      error.conflictBasePort === 47989 &&
      error.systemCode === 'EADDRINUSE' &&
      /47984\/TCP/.test(error.message)
  );

  await assert.rejects(
    ensurePortsAvailable(47989, {
      platform: 'win32',
      queryWindowsOccupiedPorts: async () => ({
        tcp: new Set(),
        udp: new Set([47998])
      })
    }),
    error => error.code === 'PORT_CONFLICT' &&
      error.conflictPort === 47998 &&
      error.conflictProtocol === 'UDP' &&
      error.conflictBasePort === 47989 &&
      error.systemCode === 'EADDRINUSE' &&
      /47998\/UDP/.test(error.message)
  );

  const loopbackListener = createServer();
  t.after(() => new Promise(resolve => loopbackListener.close(resolve)));
  loopbackListener.listen(0, '127.0.0.1');
  await once(loopbackListener, 'listening');
  const loopbackOccupied = loopbackListener.address().port;
  await assert.rejects(
    ensurePortsAvailable(loopbackOccupied - 1, {
      platform: 'win32',
      queryWindowsOccupiedPorts: async () => ({tcp: new Set(), udp: new Set()})
    }),
    error => error.code === 'PORT_CONFLICT' &&
      error.conflictPort === loopbackOccupied &&
      error.conflictProtocol === 'TCP' &&
      error.conflictBasePort === loopbackOccupied - 1 &&
      (error.systemCode === 'EADDRINUSE' || error.systemCode === 'EACCES')
  );

  const listener = createServer();
  t.after(() => new Promise(resolve => listener.close(resolve)));
  listener.listen(0, '0.0.0.0');
  await once(listener, 'listening');
  const occupied = listener.address().port;
  await assert.rejects(
    ensurePortsAvailable(occupied - 1, {
      platform: 'win32',
      queryWindowsOccupiedPorts: async () => null
    }),
    error => error.code === 'PORT_CONFLICT' &&
      error.conflictPort === occupied &&
      error.conflictProtocol === 'TCP' &&
      error.conflictBasePort === occupied - 1 &&
      error.systemCode === 'EADDRINUSE'
  );
  assert.equal(listener.listening, true);
});

test('prepareProfile accepts custom installed host ports and syncProfilePort updates sunshine.conf cleanly', async t => {
  const temp = await fs.realpath(await fs.mkdtemp(path.join(tmpdir(), 'side-lantern-custom-port-')));
  t.after(() => fs.rm(temp, {recursive: true, force: true}));
  const source = path.join(temp, 'source');
  const target = path.join(temp, 'installed');
  await fs.mkdir(source);
  await fs.writeFile(path.join(source, 'sunshine.exe'), 'engine');

  const profile = await prepareProfile({source, target, port: 48989, storage, installed: true, platform: 'win32'});
  assert.match(await fs.readFile(profile.config, 'utf8'), /^port = 48989$/m);

  // Changing port on an existing profile preserves other settings and deduplicates multiple port directives
  await fs.appendFile(profile.config, 'encoder = nvenc\nport = 47989\n  port = 46000\n');
  const changed = await syncProfilePort(profile.config, 49989);
  assert.equal(changed, true);
  const updatedConf = await fs.readFile(profile.config, 'utf8');
  assert.equal(updatedConf.match(/^[ \t]*port[ \t]*=/gm)?.length, 1);
  assert.match(updatedConf, /^port = 49989$/m);
  assert.match(updatedConf, /^encoder = nvenc$/m);
  assert.equal(await syncProfilePort(profile.config, 49989), false);

  // Re-running prepareProfile with a different port syncs sunshine.conf
  await prepareProfile({source, target, port: 47989, storage, installed: true, platform: 'win32'});
  assert.match(await fs.readFile(profile.config, 'utf8'), /^port = 47989$/m);

  // Out-of-range installed port is rejected
  await assert.rejects(prepareProfile({source, target, port: 1028, storage, installed: true, platform: 'win32'}), /1029/);
  await assert.rejects(prepareProfile({source, target, port: 65515, storage, installed: true, platform: 'win32'}), /65514/);
});
