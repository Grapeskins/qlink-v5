const fs = require('node:fs/promises');
const path = require('node:path');

const DEFAULT_MAX_LOG_BYTES = 2 * 1024 * 1024;
const READ_TAIL_WINDOW_BYTES = 512 * 1024;
const MANAGED_SOURCES = Object.freeze(['desktop', 'player', 'tsnet', 'easytier']);
const LOG_SOURCES = Object.freeze(['desktop', 'player', 'tsnet', 'easytier', 'sunshine']);

const BEGIN_PRIVATE_KEY_RE = /-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----/;
const END_PRIVATE_KEY_RE = /-----END [A-Z0-9 ]*PRIVATE KEY-----/;
const PEM_PRIVATE_KEY_BLOCK_RE = /-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----/g;
const PEM_PRIVATE_KEY_HEADER_RE = /-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*/g;
const PEM_PRIVATE_KEY_FOOTER_RE = /-----END [A-Z0-9 ]*PRIVATE KEY-----.*/g;

function redactLogLine(text) {
  if (text === null || text === undefined) return '';
  let result = String(text);
  result = result.replace(PEM_PRIVATE_KEY_BLOCK_RE, '[REDACTED PRIVATE KEY]');
  result = result.replace(PEM_PRIVATE_KEY_HEADER_RE, '[REDACTED PRIVATE KEY]');
  result = result.replace(PEM_PRIVATE_KEY_FOOTER_RE, '[REDACTED PRIVATE KEY]');
  result = result.replace(/(\brikey\s*=\s*)[0-9a-fA-F]+/gi, '$1[REDACTED]');
  result = result.replace(/("riKeyHex"\s*:\s*")((?:\\.|[^"\\])*)(")/gi, '$1[REDACTED]$3');
  result = result.replace(/(\briKeyHex\s*[:=]\s*)[0-9a-fA-F]{8,}/gi, '$1[REDACTED]');
  result = result.replace(/("password"\s*:\s*")((?:\\.|[^"\\])*)(")/gi, '$1[REDACTED]$3');
  result = result.replace(/(\bpassword\s*=\s*)([^\s&;,'"]+)/gi, '$1[REDACTED]');
  result = result.replace(/(\bpin\s*=\s*)\d+/gi, '$1[REDACTED]');
  result = result.replace(/("pin"\s*:\s*")\d+(")/gi, '$1[REDACTED]$2');
  result = result.replace(/(\bAuthorization\s*:\s*(?:Basic|Bearer)\s+)[^\s"']+/gi, '$1[REDACTED]');
  result = result.replace(/("network_?secret"\s*:\s*")((?:\\.|[^"\\])*)(")/gi, '$1[REDACTED]$3');
  result = result.replace(/(\bnetwork_?secret\s*[:=]\s*)(["'])((?:\\.|(?!\2)[^\\\r\n])*)(\2)/gi, '$1$2[REDACTED]$4');
  result = result.replace(/(\bnetwork_?secret\s*[:=]\s*)[^\s&;,'"]+/gi, '$1[REDACTED]');
  result = result.replace(/sl-et:\/\/v1\/[A-Za-z0-9_-]+/g, 'sl-et://v1/[REDACTED]');
  return result;
}

function sanitizeLineSequence(lines, pemState = { inPrivateKey: false }) {
  const sanitized = [];
  for (const rawLine of lines) {
    const line = String(rawLine ?? '');
    if (pemState.inPrivateKey) {
      if (END_PRIVATE_KEY_RE.test(line)) {
        pemState.inPrivateKey = false;
      }
      continue;
    }
    if (BEGIN_PRIVATE_KEY_RE.test(line)) {
      if (!END_PRIVATE_KEY_RE.test(line)) {
        pemState.inPrivateKey = true;
      }
      sanitized.push(redactLogLine(line));
      continue;
    }
    sanitized.push(redactLogLine(line));
  }
  return sanitized;
}

function extractTimestampMs(line) {
  const isoMatch = /^\[(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z)\]/.exec(line);
  if (isoMatch) {
    const parsed = Date.parse(isoMatch[1]);
    return Number.isFinite(parsed) ? parsed : null;
  }
  const sunshineMatch = /^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}(?:\.\d+)?)\]/.exec(line);
  if (sunshineMatch) {
    const parsed = Date.parse(sunshineMatch[1]);
    return Number.isFinite(parsed) ? parsed : null;
  }
  return null;
}

async function readTailLinesFromFile(filePath, maxLines) {
  try {
    const stat = await fs.stat(filePath);
    if (!stat.isFile() || stat.size === 0) return [];
    let content;
    if (stat.size > READ_TAIL_WINDOW_BYTES) {
      const handle = await fs.open(filePath, 'r');
      try {
        const buffer = Buffer.alloc(READ_TAIL_WINDOW_BYTES);
        const { bytesRead } = await handle.read(buffer, 0, READ_TAIL_WINDOW_BYTES, stat.size - READ_TAIL_WINDOW_BYTES);
        content = buffer.subarray(0, bytesRead).toString('utf8');
        const firstNewline = content.indexOf('\n');
        if (firstNewline >= 0) {
          content = content.slice(firstNewline + 1);
        }
      } finally {
        await handle.close();
      }
    } else {
      content = await fs.readFile(filePath, 'utf8');
    }
    const rawLines = content.split(/\r?\n/);
    if (rawLines.length > 0 && rawLines[rawLines.length - 1] === '') {
      rawLines.pop();
    }
    const sanitized = sanitizeLineSequence(rawLines);
    return sanitized.length > maxLines ? sanitized.slice(sanitized.length - maxLines) : sanitized;
  } catch (error) {
    if (error && (error.code === 'ENOENT' || error.code === 'ENOTDIR')) return [];
    return [];
  }
}

function normalizeManagedSource(source) {
  return MANAGED_SOURCES.includes(source) ? source : 'desktop';
}

function createDiagnosticsLog({
  dataDirectory,
  maxBytes = DEFAULT_MAX_LOG_BYTES,
  now = () => new Date()
} = {}) {
  if (!dataDirectory || typeof dataDirectory !== 'string') {
    throw new Error('createDiagnosticsLog requires dataDirectory');
  }

  const logsDirectory = path.join(dataDirectory, 'logs');
  const sunshineLogFile = path.join(dataDirectory, 'host', 'config', 'sunshine.log');
  const engineConsoleLogFile = path.join(dataDirectory, 'host', 'logs', 'engine-console.log');
  const effectiveMaxBytes = Math.max(256, Number(maxBytes) || DEFAULT_MAX_LOG_BYTES);

  const queues = Object.fromEntries(MANAGED_SOURCES.map((s) => [s, Promise.resolve()]));
  const partialBuffers = Object.fromEntries(MANAGED_SOURCES.map((s) => [s, '']));
  const pemStates = Object.fromEntries(MANAGED_SOURCES.map((s) => [s, { inPrivateKey: false }]));
  let dirReadyPromise = null;

  function ensureLogsDir() {
    if (!dirReadyPromise) {
      dirReadyPromise = fs.mkdir(logsDirectory, { recursive: true }).catch((err) => {
        dirReadyPromise = null;
        throw err;
      });
    }
    return dirReadyPromise;
  }

  function logPathFor(source) {
    return path.join(logsDirectory, `${source}.log`);
  }

  function enqueueWrite(source, lines) {
    if (!lines.length) return queues[source];
    const timestamp = now().toISOString();
    const payload = lines.map((line) => `[${timestamp}] ${line}\n`).join('');
    const payloadBytes = Buffer.byteLength(payload, 'utf8');
    const logFile = logPathFor(source);
    const rotatedFile = `${logFile}.1`;

    const job = queues[source].then(async () => {
      try {
        await ensureLogsDir();
        let currentSize = 0;
        try {
          const stat = await fs.stat(logFile);
          currentSize = stat.size;
        } catch (err) {
          if (!err || err.code !== 'ENOENT') throw err;
        }
        if (currentSize > 0 && currentSize + payloadBytes > effectiveMaxBytes) {
          await fs.rm(rotatedFile, { force: true }).catch(() => {});
          await fs.rename(logFile, rotatedFile).catch(() => {});
        }
        await fs.appendFile(logFile, payload, 'utf8');
      } catch {
        // Logging must never throw or crash the host process.
      }
    });
    queues[source] = job;
    return job;
  }

  function append(source, line) {
    const target = normalizeManagedSource(source);
    if (line === null || line === undefined) return queues[target];
    const rawLines = String(line).split(/\r?\n/).filter((item) => item.length > 0);
    if (!rawLines.length) return queues[target];
    const clean = sanitizeLineSequence(rawLines, pemStates[target]);
    return enqueueWrite(target, clean);
  }

  function appendChunk(source, chunk) {
    const target = normalizeManagedSource(source);
    if (chunk === null || chunk === undefined) return queues[target];
    const text = Buffer.isBuffer(chunk) ? chunk.toString('utf8') : String(chunk);
    if (!text) return queues[target];
    partialBuffers[target] += text;

    const complete = [];
    while (true) {
      const idx = partialBuffers[target].indexOf('\n');
      if (idx === -1) break;
      const rawLine = partialBuffers[target].slice(0, idx).replace(/\r$/, '');
      partialBuffers[target] = partialBuffers[target].slice(idx + 1);
      if (rawLine.length > 0) {
        complete.push(rawLine);
      }
    }

    if (partialBuffers[target].length > 8192) {
      complete.push(partialBuffers[target]);
      partialBuffers[target] = '';
    }

    if (!complete.length) return queues[target];
    const clean = sanitizeLineSequence(complete, pemStates[target]);
    return enqueueWrite(target, clean);
  }

  async function flush() {
    await Promise.all(Object.values(queues));
  }

  async function readSingleSource(source, limit) {
    if (source === 'sunshine') {
      const [mainLines, consoleLines] = await Promise.all([
        readTailLinesFromFile(sunshineLogFile, limit),
        readTailLinesFromFile(engineConsoleLogFile, limit)
      ]);
      const combined = [...mainLines, ...consoleLines];
      return combined.length > limit ? combined.slice(combined.length - limit) : combined;
    }

    const logFile = logPathFor(source);
    const rotatedFile = `${logFile}.1`;
    let lines = await readTailLinesFromFile(logFile, limit);
    if (lines.length < limit) {
      const prevLines = await readTailLinesFromFile(rotatedFile, limit - lines.length);
      if (prevLines.length) {
        lines = [...prevLines, ...lines];
      }
    }
    const trailing = partialBuffers[source].trim();
    if (trailing && !pemStates[source].inPrivateKey) {
      const cleanTrailing = sanitizeLineSequence([trailing], { inPrivateKey: false });
      lines = [...lines, ...cleanTrailing];
    }
    return lines.length > limit ? lines.slice(lines.length - limit) : lines;
  }

  async function readLogs({ source = 'all', maxLines = 200 } = {}) {
    await flush();
    const limit = Math.max(1, Math.min(2000, Math.floor(Number(maxLines) || 200)));
    const normalizedSource = source === 'all' || LOG_SOURCES.includes(source) ? source : 'all';

    if (normalizedSource !== 'all') {
      const lines = await readSingleSource(normalizedSource, limit);
      return {
        entries: lines.map((text) => ({ source: normalizedSource, text })),
        sources: [...LOG_SOURCES]
      };
    }

    const perSource = await Promise.all(
      LOG_SOURCES.map(async (src, sourceOrder) => {
        const lines = await readSingleSource(src, limit);
        let lastTs = null;
        return lines.map((text, index) => {
          const ts = extractTimestampMs(text);
          if (ts !== null) lastTs = ts;
          return { source: src, text, ts: lastTs, sourceOrder, index };
        });
      })
    );

    const merged = perSource.flat();
    merged.sort((a, b) => {
      if (a.ts !== null && b.ts !== null && a.ts !== b.ts) {
        return a.ts - b.ts;
      }
      if (a.ts !== null && b.ts === null) return 1;
      if (a.ts === null && b.ts !== null) return -1;
      if (a.sourceOrder !== b.sourceOrder) return a.sourceOrder - b.sourceOrder;
      return a.index - b.index;
    });

    const tail = merged.length > limit ? merged.slice(merged.length - limit) : merged;
    return {
      entries: tail.map(({ source: src, text }) => ({ source: src, text })),
      sources: [...LOG_SOURCES]
    };
  }

  async function exportDiagnosticBundle({ targetFile, summary = {}, maxLinesPerSource = 400 } = {}) {
    if (!targetFile || typeof targetFile !== 'string') {
      throw new Error('exportDiagnosticBundle requires targetFile');
    }
    await flush();
    const limit = Math.max(1, Math.min(2000, Math.floor(Number(maxLinesPerSource) || 400)));
    const sections = await Promise.all(
      LOG_SOURCES.map(async (src) => ({
        source: src,
        lines: await readSingleSource(src, limit)
      }))
    );

    const headerLines = [
      '=== SideLantern Diagnostic Report ===',
      `Generated: ${now().toISOString()}`
    ];
    if (summary && typeof summary === 'object') {
      for (const [key, value] of Object.entries(summary)) {
        if (value === undefined || value === null || value === '') continue;
        const formatted = typeof value === 'object' ? JSON.stringify(value) : String(value);
        headerLines.push(`${key}: ${formatted}`);
      }
    }

    const blocks = [headerLines.join('\n')];
    for (const { source, lines } of sections) {
      blocks.push(`\n=== [${source}] (${lines.length} lines) ===\n${lines.length ? lines.join('\n') : '(no entries)'}`);
    }

    const report = `${redactLogLine(blocks.join('\n'))}\n`;
    await fs.mkdir(path.dirname(targetFile), { recursive: true });
    await fs.writeFile(targetFile, report, 'utf8');
    return {
      filePath: targetFile,
      bytes: Buffer.byteLength(report, 'utf8')
    };
  }

  return {
    logsDirectory,
    append,
    appendChunk,
    flush,
    readLogs,
    exportDiagnosticBundle
  };
}

module.exports = {
  DEFAULT_MAX_LOG_BYTES,
  LOG_SOURCES,
  createDiagnosticsLog,
  redactLogLine
};
