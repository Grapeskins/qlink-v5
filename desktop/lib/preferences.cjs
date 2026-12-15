const DEFAULT_HOST_PORT = 47989;
const COEXIST_HOST_PORT = 48989;
const MIN_HOST_PORT = 1029;
const MAX_HOST_PORT = 65514;
const DEV_PORT_ISOLATION_RADIUS = 32;
const DISCOVERY_PORT = 47980;
const RESERVED_HOST_PORTS = new Set([DISCOVERY_PORT - 21, DISCOVERY_PORT, DISCOVERY_PORT + 5]);

function isReservedHostPort(port) {
  return RESERVED_HOST_PORTS.has(port);
}

function isValidHostPort(port) {
  return Number.isInteger(port) && port >= MIN_HOST_PORT && port <= MAX_HOST_PORT && !isReservedHostPort(port);
}

function validateHostPort(port, { installed = true, translateError } = {}) {
  const numeric = typeof port === 'string' && port.trim() !== '' ? Number(port.trim()) : port;
  if (!Number.isInteger(numeric) || numeric < MIN_HOST_PORT || numeric > MAX_HOST_PORT) {
    throw new Error(translateError
      ? translateError('hostPortRangeInvalid')
      : `主机端口必须是 ${MIN_HOST_PORT} 到 ${MAX_HOST_PORT} 之间的整数。`);
  }
  if (isReservedHostPort(numeric)) {
    throw new Error(translateError
      ? translateError('hostPortReservedDiscovery', { port: DISCOVERY_PORT })
      : `端口 ${numeric} 会与远程发现保留端口（${DISCOVERY_PORT}）冲突，请选择其他端口。`);
  }
  if (!installed && Math.abs(numeric - DEFAULT_HOST_PORT) < DEV_PORT_ISOLATION_RADIUS) {
    throw new Error('测试实例需要一组与 Sunshine 默认端口（47989）独立的端口。');
  }
  return numeric;
}

function resolveActiveHostPort({ installed = true, preferences = null, envTestPort } = {}) {
  const preferred = preferences?.hostPort;
  if (isValidHostPort(preferred)) {
    if (installed || Math.abs(preferred - DEFAULT_HOST_PORT) >= DEV_PORT_ISOLATION_RADIUS) {
      return preferred;
    }
  }
  if (installed) return DEFAULT_HOST_PORT;
  const fallback = Number(envTestPort ?? COEXIST_HOST_PORT);
  return isValidHostPort(fallback) ? fallback : COEXIST_HOST_PORT;
}

function languageFromWindows(preferredLanguages) {
  for (const language of preferredLanguages) {
    const prefix = language.toLowerCase().split(/[-_]/)[0];
    if (prefix === 'zh') return 'zh-CN';
    if (prefix === 'en') return 'en';
  }
  return 'en';
}

function validatePreferences(value, defaultLanguage) {
  const language = value?.language ?? defaultLanguage;
  if (!value || !['system', 'light', 'dark'].includes(value.theme) ||
      typeof value.launchAtLogin !== 'boolean' || !['zh-CN', 'en'].includes(language)) {
    throw new Error('无效的应用设置。');
  }
  const result = {theme: value.theme, launchAtLogin: value.launchAtLogin, language};
  if (value.permissionGuide !== undefined) {
    const guide = value.permissionGuide;
    if (!guide || !Number.isInteger(guide.step) || guide.step < 0 || guide.step > 4 ||
        typeof guide.complete !== 'boolean' || (guide.complete && guide.step !== 4)) {
      throw new Error('无效的应用设置。');
    }
    result.permissionGuide = {step: guide.step, complete: guide.complete};
  }
  if (value.hostPort !== undefined) {
    if (!isValidHostPort(value.hostPort)) {
      throw new Error('无效的应用设置。');
    }
    result.hostPort = value.hostPort;
  }
  if (value.pairingPopupEnabled !== undefined) {
    if (typeof value.pairingPopupEnabled !== 'boolean') {
      throw new Error('无效的应用设置。');
    }
    result.pairingPopupEnabled = value.pairingPopupEnabled;
  }
  return result;
}

function resolvePairingPopupEnabled(preferences = null) {
  return preferences?.pairingPopupEnabled !== false;
}

module.exports = {
  DEFAULT_HOST_PORT,
  COEXIST_HOST_PORT,
  MIN_HOST_PORT,
  MAX_HOST_PORT,
  DISCOVERY_PORT,
  RESERVED_HOST_PORTS,
  isReservedHostPort,
  isValidHostPort,
  validateHostPort,
  resolveActiveHostPort,
  languageFromSystem: languageFromWindows,
  languageFromWindows,
  validatePreferences,
  resolvePairingPopupEnabled
};
