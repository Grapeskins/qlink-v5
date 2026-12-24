const { createHash, randomBytes } = require('node:crypto');
const fs = require('node:fs/promises');
const path = require('node:path');

async function resolveDirectory(directory) {
  try {
    return await fs.realpath(directory);
  } catch (error) {
    if (error.code !== 'ENOENT') throw error;
    return path.join(await resolveDirectory(path.dirname(directory)), path.basename(directory));
  }
}

function containsPath(parent, child) {
  const relative = path.relative(parent, child);
  return !relative || (!path.isAbsolute(relative) && relative !== '..' && !relative.startsWith(`..${path.sep}`));
}

async function createIfMissing(file, contents) {
  try {
    await fs.writeFile(file, contents, {flag: 'wx', mode: 0o600});
  } catch (error) {
    if (error.code !== 'EEXIST') throw error;
  }
}

async function migrateDefaultHostname(config) {
  const current = await fs.readFile(config, 'utf8');
  const updated = current.replace(/^sunshine_name = SideLantern(?:\r?\n|$)/gm, '');
  if (updated === current) return;

  // Keep the engine's hostname fallback and preserve the rest of the profile.
  const temporaryFile = `${config}.${randomBytes(8).toString('hex')}.tmp`;
  await fs.writeFile(temporaryFile, updated, {flag: 'wx', mode: 0o600});
  try {
    await fs.rename(temporaryFile, config);
  } finally {
    await fs.rm(temporaryFile, {force: true});
  }
}

const RESERVED_CONFIG_METADATA_LINE = /^[ \t]*(?:status|platform|version)[ \t]*=/i;

async function sanitizeConfigMetadata(config) {
  let current;
  try {
    current = await fs.readFile(config, 'utf8');
  } catch (error) {
    if (error.code === 'ENOENT') return false;
    throw error;
  }
  const lineEnding = current.includes('\r\n') ? '\r\n' : '\n';
  const hasTrailingNewline = current.endsWith('\n');
  const rawLines = current.split(/\r?\n/);
  if (hasTrailingNewline) rawLines.pop();

  const nextLines = rawLines.filter(line => !RESERVED_CONFIG_METADATA_LINE.test(line));
  if (nextLines.length === rawLines.length) return false;

  const updated = nextLines.join(lineEnding) + (hasTrailingNewline && nextLines.length > 0 ? lineEnding : '');
  const temporaryFile = `${config}.${randomBytes(8).toString('hex')}.tmp`;
  await fs.writeFile(temporaryFile, updated, {flag: 'wx', mode: 0o600});
  try {
    await fs.rename(temporaryFile, config);
  } finally {
    await fs.rm(temporaryFile, {force: true});
  }
  return true;
}

async function syncProfilePort(config, port) {
  if (!Number.isInteger(port) || port < 1029 || port > 65514) {
    throw new RangeError('主机端口必须是 1029 到 65514 之间的整数。');
  }
  let current;
  try {
    current = await fs.readFile(config, 'utf8');
  } catch (error) {
    if (error.code === 'ENOENT') return false;
    throw error;
  }
  const lineEnding = current.includes('\r\n') ? '\r\n' : '\n';
  const portLinePattern = /^[ \t]*port[ \t]*=.*$/;
  const hasTrailingNewline = current.endsWith('\n');
  const rawLines = current.split(/\r?\n/);
  if (hasTrailingNewline) rawLines.pop();

  let replacedFirst = false;
  const nextLines = [];
  for (const line of rawLines) {
    if (portLinePattern.test(line)) {
      if (!replacedFirst) {
        nextLines.push(`port = ${port}`);
        replacedFirst = true;
      }
      // Drop any duplicate subsequent port directives.
      continue;
    }
    nextLines.push(line);
  }
  if (!replacedFirst) {
    nextLines.push(`port = ${port}`);
  }
  const updated = nextLines.join(lineEnding) + (hasTrailingNewline || !replacedFirst ? lineEnding : '');
  if (updated === current) return false;

  const temporaryFile = `${config}.${randomBytes(8).toString('hex')}.tmp`;
  await fs.writeFile(temporaryFile, updated, {flag: 'wx', mode: 0o600});
  try {
    await fs.rename(temporaryFile, config);
  } finally {
    await fs.rm(temporaryFile, {force: true});
  }
  return true;
}

async function resolveMacEngine(sourceDirectory) {
  const layouts = [
    {executable: path.join('Contents', 'MacOS', 'Sunshine'), assets: path.join('Contents', 'Resources', 'assets')},
    {executable: path.join('MacOS', 'Sunshine'), assets: path.join('Resources', 'assets')},
    {executable: 'sunshine', assets: 'assets'}
  ];
  for (const layout of layouts) {
    const executable = path.join(sourceDirectory, layout.executable);
    const assets = path.join(sourceDirectory, layout.assets);
    try {
      await fs.access(executable);
      await fs.access(assets);
      return executable;
    } catch {
      // Try next macOS bundle/staging layout.
    }
  }
  throw new Error('找不到可用的 macOS Sunshine 引擎程序或资源目录。');
}

async function prepareProfile({source, target, port, storage, installed = false, platform = process.platform}) {
  if (!Number.isInteger(port) || port < 1029 || port > 65514 || (!installed && Math.abs(port - 47989) < 32)) {
    throw new Error(installed
      ? '主机端口必须是 1029 到 65514 之间的整数。'
      : '测试实例需要一组与 Sunshine 默认端口独立的端口。');
  }
  const sourceDirectory = await fs.realpath(path.resolve(source));
  const root = await resolveDirectory(path.resolve(target));
  if (containsPath(sourceDirectory, root) || containsPath(root, sourceDirectory)) {
    throw new Error('QLink 测试配置必须位于独立目录。');
  }
  const isMac = platform === 'darwin';
  if (!isMac && platform !== 'win32') {
    throw new Error('当前平台不受支持。');
  }
  const executable = isMac
    ? await resolveMacEngine(sourceDirectory)
    : path.join(installed ? sourceDirectory : root, 'sunshine.exe');
  const workingDirectory = isMac ? path.dirname(executable) : root;
  const configDirectory = path.join(root, 'config');
  const config = path.join(configDirectory, 'sunshine.conf');
  const credentials = path.join(configDirectory, 'sl-management.json');
  const certificate = path.join(configDirectory, 'credentials', 'cacert.pem');
  const logDirectory = path.join(root, 'logs');
  const consoleLog = path.join(logDirectory, 'engine-console.log');
  const secretFile = path.join(root, isMac ? 'management.secret' : 'management.dpapi');
  const terminationHelper = isMac || installed ? null : path.join(root, 'side-lantern-shutdown.exe');
  const username = 'side-lantern';

  if (!isMac) await fs.access(path.join(sourceDirectory, 'sunshine.exe'));
  const profileFiles = [
    config, credentials, certificate, consoleLog, secretFile,
    path.join(configDirectory, 'credentials', 'cakey.pem'),
    ...['apps.json', 'sunshine_state.json', 'sunshine.log'].map(name => path.join(configDirectory, name))
  ];
  if (!isMac) profileFiles.push(path.join(root, 'assets'));
  const binaries = isMac || installed ? [] : (await fs.readdir(sourceDirectory, {withFileTypes: true}))
    .filter(entry => entry.isFile() && /^(sunshine\.exe|.+\.dll)$/i.test(entry.name));
  profileFiles.push(...binaries.map(binary => path.join(root, binary.name)));
  if (terminationHelper) profileFiles.push(terminationHelper);
  for (const entry of profileFiles) {
    if (!containsPath(root, await resolveDirectory(entry))) throw new Error('测试配置包含指向外部目录的路径。');
  }
  await fs.mkdir(configDirectory, {recursive: true});
  await fs.mkdir(logDirectory, {recursive: true});
  for (const binary of binaries) {
    await fs.copyFile(path.join(sourceDirectory, binary.name), path.join(root, binary.name));
  }
  if (!isMac && !installed) {
    await fs.cp(path.join(sourceDirectory, 'assets'), path.join(root, 'assets'), {
      recursive: true, force: false, dereference: true
    });
  }

  let encrypted;
  try {
    encrypted = await fs.readFile(secretFile);
  } catch (error) {
    if (error.code !== 'ENOENT') throw error;
    await createIfMissing(secretFile, await storage.encryptString(randomBytes(32).toString('base64url')));
    encrypted = await fs.readFile(secretFile);
  }
  let password;
  try {
    password = await storage.decryptString(encrypted);
  } catch (error) {
    if (error.code !== 'ROTATE_SECRET') throw error;
    await fs.rm(secretFile, {force: true});
    await fs.rm(credentials, {force: true});
    await createIfMissing(secretFile, await storage.encryptString(randomBytes(32).toString('base64url')));
    password = await storage.decryptString(await fs.readFile(secretFile));
  }
  const computeHash = (pwd, saltHex) =>
    createHash('sha256').update(pwd + saltHex).digest().reverse().toString('hex').toUpperCase();
  let shouldWriteCredentials = true;
  try {
    const existingCreds = JSON.parse(await fs.readFile(credentials, 'utf8'));
    if (
      existingCreds
      && existingCreds.username === username
      && typeof existingCreds.salt === 'string'
      && existingCreds.salt.length > 0
      && existingCreds.password === computeHash(password, existingCreds.salt)
    ) {
      shouldWriteCredentials = false;
    }
  } catch (error) {
    if (error.code !== 'ENOENT' && !(error instanceof SyntaxError)) throw error;
  }
  if (shouldWriteCredentials) {
    const salt = randomBytes(16).toString('hex');
    const hash = computeHash(password, salt);
    const tempCredentials = `${credentials}.${process.pid}.${Date.now()}.tmp`;
    await fs.writeFile(tempCredentials, JSON.stringify({username, salt, password: hash}), 'utf8');
    await fs.rename(tempCredentials, credentials);
  }
  const initialConfig = [
    `port = ${port}`,
    'origin_web_ui_allowed = pc',
    'credentials_file = sl-management.json',
    'system_tray = disabled',
    ...(isMac ? [] : ['gamepad_driver = vigembus']),
    'upnp = disabled',
    ''
  ];
  await createIfMissing(config, initialConfig.join('\n'));
  await migrateDefaultHostname(config);
  await sanitizeConfigMetadata(config);
  await syncProfilePort(config, port);
  return {
    root, executable, workingDirectory, configDirectory, config, credentials, certificate,
    logDirectory, consoleLog, terminationHelper, username, password
  };
}

module.exports = {prepareProfile, migrateDefaultHostname, sanitizeConfigMetadata, syncProfilePort};
