const assert = require('node:assert/strict');
const { fork } = require('node:child_process');
const { createHash } = require('node:crypto');
const { once } = require('node:events');
const fs = require('node:fs/promises');
const { createServer } = require('node:net');
const { tmpdir } = require('node:os');
const path = require('node:path');
const test = require('node:test');
const { prepareProfile, syncProfilePort } = require('../lib/profile.cjs');
const { engineArguments, ensurePortsAvailable } = require('../lib/engine.cjs');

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
      new RegExp(`${occupied}/TCP`).test(error.message)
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
