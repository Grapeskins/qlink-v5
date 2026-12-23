'use strict';

const { isLoopbackAddress, translate: defaultTranslate } = require('../renderer/i18n.js');

const PRESERVED_ERROR_CODES = new Set([
  'SIDELANTERN_CERT_MISMATCH',
  'PORT_CONFLICT',
  'PLAYER_BINARY_MISSING',
  'ABORT_ERR'
]);

const TIMEOUT_ERROR_CODES = new Set([
  'ETIMEDOUT',
  'ESOCKETTIMEDOUT',
  'UND_ERR_CONNECT_TIMEOUT',
  'UND_ERR_HEADERS_TIMEOUT',
  'UND_ERR_BODY_TIMEOUT'
]);

const UNREACHABLE_ERROR_CODES = new Set([
  'EHOSTUNREACH',
  'ENETUNREACH',
  'EHOSTDOWN',
  'ENETDOWN'
]);

const CONNECTION_FAILED_ERROR_CODES = new Set([
  'ECONNREFUSED',
  'ECONNRESET',
  'EPIPE',
  'ECONNABORTED',
  'ERR_SOCKET_CLOSED',
  'UND_ERR_SOCKET'
]);

const LOOPBACK_ENDPOINT_RE = /(?:(?:https?|rtsp(?:enc)?):\/\/)?(?:(?<![\d.])127\.\d{1,3}\.\d{1,3}\.\d{1,3}|(?<![\w.-])localhost|\[::1\]|(?<![:\w.-])::1):\d+\b(?!:[0-9a-fA-F])/gi;
const TRANSPORT_KEYWORD_RE = /\b(?:connect(?:ion|ing)?|socket|refused|reset|closed|disconnect(?:ed)?|hang up|eof|pipe|tls|ssl|rtsp|proxy|handshake|network|failed|unreachable)\b/i;

function isLoopbackHostString(value) {
  if (typeof value !== 'string') return false;
  let candidate = value.trim();
  if (!candidate) return false;
  candidate = candidate.replace(/^(?:https?|rtsp(?:enc)?):\/\//i, '');
  candidate = candidate.replace(/\/.*$/, '');
  if (candidate.startsWith('[')) {
    const end = candidate.indexOf(']');
    if (end !== -1) candidate = candidate.slice(1, end);
  } else if (/^::1:\d+$/.test(candidate)) {
    candidate = '::1';
  } else if (/^[^:]+:\d+$/.test(candidate)) {
    candidate = candidate.slice(0, candidate.lastIndexOf(':'));
  }
  return isLoopbackAddress(candidate);
}

function hasLoopbackEndpoint(text) {
  if (typeof text !== 'string' || !text) return false;
  LOOPBACK_ENDPOINT_RE.lastIndex = 0;
  return LOOPBACK_ENDPOINT_RE.test(text);
}

function sanitizeLoopbackAddress(message, replacement = 'remote host') {
  if (typeof message !== 'string' || !message) return '';
  LOOPBACK_ENDPOINT_RE.lastIndex = 0;
  return message.replace(LOOPBACK_ENDPOINT_RE, replacement);
}

function extractErrorDetails(error) {
  const codes = new Set();
  const messages = [];
  const seenMessages = new Set();
  let statusCode = 0;
  const visited = new Set();

  function addMessage(raw) {
    if (typeof raw !== 'string') return;
    const trimmed = raw.trim();
    if (!trimmed || seenMessages.has(trimmed)) return;
    seenMessages.add(trimmed);
    messages.push(trimmed);
  }

  function visit(item, depth) {
    if (item === null || item === undefined || depth > 4) return;
    if (typeof item === 'string') {
      addMessage(item);
      return;
    }
    if (typeof item !== 'object') return;
    if (visited.has(item)) return;
    visited.add(item);

    if (typeof item.code === 'string' && item.code.trim()) {
      codes.add(item.code.trim().toUpperCase());
    }
    if (typeof item.errno === 'string' && item.errno.trim()) {
      codes.add(item.errno.trim().toUpperCase());
    }
    if (!statusCode && Number.isInteger(item.statusCode) && item.statusCode > 0) {
      statusCode = item.statusCode;
    }
    if (typeof item.message === 'string') {
      addMessage(item.message);
    }
    if (Array.isArray(item.errors)) {
      for (const child of item.errors) {
        visit(child, depth + 1);
      }
    }
    if (item.cause) {
      visit(item.cause, depth + 1);
    }
  }

  visit(error, 0);

  const primaryMessage = typeof error === 'string'
    ? error.trim()
    : (typeof error?.message === 'string' && error.message.trim()
        ? error.message.trim()
        : (messages[0] || ''));

  const codeList = [...codes];
  const joinedMessages = messages.join(' | ');
  const missingCodes = codeList.filter((c) => !joinedMessages.toUpperCase().includes(c));
  const technicalMessage = joinedMessages
    ? (missingCodes.length ? `[${missingCodes.join(',')}] ${joinedMessages}` : joinedMessages)
    : (codeList.length ? codeList.join(', ') : String(error ?? ''));

  return {
    rawMessage: primaryMessage || (codeList.length ? codeList[0] : ''),
    technicalMessage,
    codes: codeList,
    messages,
    statusCode
  };
}

function isPreservedDomainError(details) {
  if (details.codes.some((code) => PRESERVED_ERROR_CODES.has(code))) {
    return true;
  }
  if (details.statusCode > 0) {
    return true;
  }
  const combined = details.messages.join('\n');
  if (/\b(?:GameStream request aborted|request aborted)\b/i.test(combined)) {
    return true;
  }
  if (/\b(?:PIN mismatch|signature verification failed|certificate does not match)\b/i.test(combined)) {
    return true;
  }
  return false;
}

function classifyRemoteError(error, { isOverlay = false, overlayOnline = false, hostReady } = {}) {
  const details = extractErrorDetails(error);
  if (isPreservedDomainError(details)) {
    return null;
  }

  const combined = details.messages.join('\n');

  if (
    details.codes.some((code) => TIMEOUT_ERROR_CODES.has(code)) ||
    /GameStream request timed out/i.test(combined) ||
    /\bE(?:SOCKET)?TIMEDOUT\b/i.test(combined) ||
    /\b(?:i\/o timeout|context deadline exceeded)\b/i.test(combined) ||
    /\b(?:connect(?:ion|ing)?|socket|network|rtsp|handshake|proxy|dial)\b[^\n]*\btimed?\s*out\b/i.test(combined) ||
    /\btimed?\s*out\b[^\n]*\b(?:connect(?:ion|ing)?|socket|network|rtsp|handshake|proxy|dial)\b/i.test(combined) ||
    (hasLoopbackEndpoint(combined) && /\btimed?\s*out\b/i.test(combined))
  ) {
    return 'timeout';
  }

  if (
    details.codes.some((code) => UNREACHABLE_ERROR_CODES.has(code)) ||
    /\b(?:EHOSTUNREACH|ENETUNREACH|EHOSTDOWN|ENETDOWN)\b/i.test(combined) ||
    /\b(?:no route to host|network is unreachable|host is unreachable)\b/i.test(combined)
  ) {
    return 'unreachable';
  }

  if (
    details.codes.some((code) => CONNECTION_FAILED_ERROR_CODES.has(code)) ||
    /\b(?:ECONNREFUSED|ECONNRESET|EPIPE|ECONNABORTED)\b/i.test(combined) ||
    /socket hang up/i.test(combined) ||
    /client network socket disconnected before secure tls connection was established/i.test(combined) ||
    /\b(?:connection refused|connection reset|broken pipe|socket closed|failed to connect|unable to connect|cannot connect)\b/i.test(combined) ||
    /无法建立远程网络本地代理端口/i.test(combined)
  ) {
    if (overlayOnline || hostReady === false) {
      return 'host_service_unavailable';
    }
    return 'connection_failed';
  }

  if (hasLoopbackEndpoint(combined) && (isOverlay || TRANSPORT_KEYWORD_RE.test(combined))) {
    if (overlayOnline || hostReady === false) {
      return 'host_service_unavailable';
    }
    return 'connection_failed';
  }

  return null;
}

function resolveHostLabel({ hostName = '', hostAddress = '' } = {}) {
  const name = typeof hostName === 'string' ? hostName.trim() : '';
  if (name && !isLoopbackHostString(name)) {
    return name;
  }
  const address = typeof hostAddress === 'string' ? hostAddress.trim() : '';
  if (address && !isLoopbackHostString(address)) {
    return address;
  }
  return '';
}

function formatRemoteError(error, {
  hostName = '',
  hostAddress = '',
  isOverlay = false,
  overlayOnline = false,
  overlayMode = '',
  overlayRttMs = 0,
  hostReady,
  language = 'en',
  translate = defaultTranslate
} = {}) {
  const details = extractErrorDetails(error);
  const hostLabel = resolveHostLabel({ hostName, hostAddress });
  const kind = classifyRemoteError(error, { isOverlay, overlayOnline, hostReady });

  if (kind === 'host_service_unavailable') {
    const rttText = Number.isFinite(overlayRttMs) && overlayRttMs > 0 ? `${Math.round(overlayRttMs)}ms` : '';
    const modeLabel = overlayMode === 'relay'
      ? (language === 'zh-CN' ? '中转' : 'relay')
      : (language === 'zh-CN' ? '直连' : 'direct');
    const localized = translate(language, 'remoteErrorHostServiceUnavailable', {
      host: hostLabel || (language === 'zh-CN' ? '对方设备' : 'remote host'),
      mode: modeLabel,
      rtt: rttText
    });
    if (localized && localized !== 'remoteErrorHostServiceUnavailable') {
      return localized;
    }
    return language === 'zh-CN'
      ? `已通过 EasyTier ${modeLabel}连通「${hostLabel || '对方设备'}」${rttText ? `（${rttText}）` : ''}，但对方串流主机服务未就绪或已异常退出，请在对方电脑检查「主机设置」并重试启动。`
      : `Connected to "${hostLabel || 'remote host'}" via EasyTier ${modeLabel}${rttText ? ` (${rttText})` : ''}, but the host streaming service is not ready or stopped unexpectedly. Check Host Settings on the remote PC and retry.`;
  }

  if (kind === 'timeout') {
    return hostLabel
      ? translate(language, 'remoteErrorTimeout', { host: hostLabel })
      : translate(language, 'remoteErrorTimeoutGeneric');
  }
  if (kind === 'unreachable') {
    return hostLabel
      ? translate(language, 'remoteErrorUnreachable', { host: hostLabel })
      : translate(language, 'remoteErrorUnreachableGeneric');
  }
  if (kind === 'connection_failed') {
    return hostLabel
      ? translate(language, 'remoteErrorConnectionFailed', { host: hostLabel })
      : translate(language, 'remoteErrorConnectionFailedGeneric');
  }

  const raw = details.rawMessage;
  if (raw && hasLoopbackEndpoint(raw) && (isOverlay || !isLoopbackHostString(hostAddress))) {
    const replacement = hostLabel || translate(language, 'remoteErrorFallbackHost');
    return sanitizeLoopbackAddress(raw, replacement);
  }

  return raw;
}

function toFriendlyRemoteError(error, options = {}) {
  const details = extractErrorDetails(error);
  const kind = classifyRemoteError(error, { isOverlay: Boolean(options.isOverlay) });
  const formatted = formatRemoteError(error, options);

  if (error instanceof Error && formatted === details.rawMessage) {
    return error;
  }

  const friendly = new Error(
    formatted || details.rawMessage || 'Remote host error',
    error instanceof Error ? { cause: error } : undefined
  );
  friendly.technicalMessage = details.technicalMessage;
  friendly.remoteErrorKind = kind || (formatted !== details.rawMessage ? 'loopback_sanitized' : 'unknown');
  return friendly;
}

module.exports = {
  classifyRemoteError,
  extractErrorDetails,
  formatRemoteError,
  hasLoopbackEndpoint,
  isLoopbackHostString,
  resolveHostLabel,
  sanitizeLoopbackAddress,
  toFriendlyRemoteError
};
