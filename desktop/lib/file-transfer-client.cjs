const fs = require('node:fs');
const fsp = require('node:fs/promises');
const path = require('node:path');
const { normalizeEndpoint, requestGameStream } = require('./gamestream-client.cjs');

const DEFAULT_CHUNK_BYTES = 48 * 1024; // 48 KiB (matches Sunshine src/file_transfer.cpp upload_chunk_bytes)
const MAX_WALK_FILES = 200;

function sanitizeUploadName(rawName) {
  const clean = String(rawName || '')
    .replace(/[<>:"/\\|?*\x00-\x1f]/g, '_')
    .replace(/[. ]+$/g, '')
    .trim();
  if (!clean || clean === '.' || clean === '..') {
    return 'dropped-file.bin';
  }
  return clean.slice(0, 180);
}

/**
 * Expand a list of dropped file/folder paths into concrete regular files.
 * Folders are walked recursively (up to MAX_WALK_FILES) and given flattened
 * safe names (e.g. `Folder_sub_report.pdf`) compatible with Sunshine's inbox upload API.
 */
async function collectDroppedFiles(droppedPaths, { maxFiles = MAX_WALK_FILES } = {}) {
  const results = [];
  const queue = [];
  for (const rawPath of Array.isArray(droppedPaths) ? droppedPaths : []) {
    if (typeof rawPath !== 'string' || !rawPath.trim()) continue;
    const resolved = path.resolve(rawPath.trim());
    queue.push({ fullPath: resolved, prefix: '' });
  }

  while (queue.length > 0 && results.length < maxFiles) {
    const item = queue.shift();
    let stat;
    try {
      stat = await fsp.stat(item.fullPath);
    } catch {
      continue;
    }
    if (stat.isFile()) {
      const baseName = path.basename(item.fullPath);
      const uploadName = sanitizeUploadName(item.prefix ? `${item.prefix}_${baseName}` : baseName);
      results.push({
        localPath: item.fullPath,
        uploadName,
        size: stat.size
      });
    } else if (stat.isDirectory()) {
      let entries = [];
      try {
        entries = await fsp.readdir(item.fullPath, { withFileTypes: true });
      } catch {
        continue;
      }
      const dirName = path.basename(item.fullPath);
      const nextPrefix = item.prefix ? `${item.prefix}_${dirName}` : dirName;
      for (const entry of entries) {
        if (queue.length + results.length >= maxFiles * 2) break;
        queue.push({
          fullPath: path.join(item.fullPath, entry.name),
          prefix: nextPrefix
        });
      }
    }
  }
  return results;
}

async function fetchFileCapabilities(endpoint, identity, { requestFn = requestGameStream, signal } = {}) {
  const ep = normalizeEndpoint(endpoint);
  const res = await requestFn({
    protocol: 'https',
    host: ep.host,
    port: ep.httpsPort,
    method: 'GET',
    path: '/sidelantern/v1/files',
    identity,
    serverCertPem: ep.serverCertPem,
    hostHeader: ep.hostHeader,
    timeoutMs: 8000,
    signal
  });
  let data = null;
  try {
    data = res.body ? JSON.parse(res.body) : null;
  } catch {
    data = null;
  }
  return { httpStatus: res.httpStatus, data };
}

async function uploadSingleFile(endpoint, identity, fileEntry, {
  chunkBytes = DEFAULT_CHUNK_BYTES,
  requestFn = requestGameStream,
  onProgress = () => {},
  signal
} = {}) {
  const ep = normalizeEndpoint(endpoint);
  const createRes = await requestFn({
    protocol: 'https',
    host: ep.host,
    port: ep.httpsPort,
    method: 'POST',
    path: '/sidelantern/v1/files/uploads',
    headers: { 'Content-Type': 'application/json; charset=utf-8' },
    body: JSON.stringify({ name: fileEntry.uploadName, size: fileEntry.size }),
    identity,
    serverCertPem: ep.serverCertPem,
    hostHeader: ep.hostHeader,
    timeoutMs: 15000,
    signal
  });
  let createJson = null;
  try { createJson = createRes.body ? JSON.parse(createRes.body) : null; } catch {}
  if (createRes.httpStatus !== 201 || !createJson?.id) {
    const errCode = createJson?.error || `HTTP ${createRes.httpStatus}`;
    throw new Error(`创建远端上传任务失败：${errCode}`);
  }

  const uploadId = String(createJson.id);
  const effectiveChunk = Math.max(4096, Math.min(chunkBytes, DEFAULT_CHUNK_BYTES));
  let offset = 0;

  const fh = await fsp.open(fileEntry.localPath, 'r');
  try {
    const buf = Buffer.allocUnsafe(Math.min(effectiveChunk, Math.max(1, fileEntry.size)));
    while (offset < fileEntry.size) {
      if (signal?.aborted) {
        throw new Error('文件传输已取消');
      }
      const toRead = Math.min(buf.length, fileEntry.size - offset);
      const { bytesRead } = await fh.read(buf, 0, toRead, offset);
      if (bytesRead <= 0) break;
      const slice = bytesRead === buf.length ? buf : buf.subarray(0, bytesRead);
      const putRes = await requestFn({
        protocol: 'https',
        host: ep.host,
        port: ep.httpsPort,
        method: 'PUT',
        path: `/sidelantern/v1/files/uploads?id=${encodeURIComponent(uploadId)}&offset=${offset}`,
        headers: { 'Content-Type': 'application/octet-stream' },
        body: slice,
        identity,
        serverCertPem: ep.serverCertPem,
        hostHeader: ep.hostHeader,
        timeoutMs: 30000,
        signal
      });
      if (putRes.httpStatus !== 200) {
        let putJson = null;
        try { putJson = putRes.body ? JSON.parse(putRes.body) : null; } catch {}
        throw new Error(`上传分片失败：${putJson?.error || `HTTP ${putRes.httpStatus}`}`);
      }
      offset += bytesRead;
      onProgress({
        sentBytes: offset,
        totalBytes: fileEntry.size,
        percent: fileEntry.size > 0 ? Math.min(99, Math.round((offset * 100) / fileEntry.size)) : 100
      });
    }
  } catch (err) {
    // Best-effort cancel on failure
    await requestFn({
      protocol: 'https',
      host: ep.host,
      port: ep.httpsPort,
      method: 'DELETE',
      path: `/sidelantern/v1/files/uploads?id=${encodeURIComponent(uploadId)}`,
      identity,
      serverCertPem: ep.serverCertPem,
      hostHeader: ep.hostHeader,
      timeoutMs: 5000
    }).catch(() => {});
    throw err;
  } finally {
    await fh.close().catch(() => {});
  }

  const completeRes = await requestFn({
    protocol: 'https',
    host: ep.host,
    port: ep.httpsPort,
    method: 'POST',
    path: `/sidelantern/v1/files/uploads/complete?id=${encodeURIComponent(uploadId)}`,
    identity,
    serverCertPem: ep.serverCertPem,
    hostHeader: ep.hostHeader,
    timeoutMs: 15000,
    signal
  });
  if (completeRes.httpStatus !== 200) {
    let completeJson = null;
    try { completeJson = completeRes.body ? JSON.parse(completeRes.body) : null; } catch {}
    throw new Error(`完成远端文件写入失败：${completeJson?.error || `HTTP ${completeRes.httpStatus}`}`);
  }
  onProgress({ sentBytes: fileEntry.size, totalBytes: fileEntry.size, percent: 100 });
  return { id: uploadId, name: fileEntry.uploadName, size: fileEntry.size };
}

async function uploadDroppedPaths(endpoint, identity, droppedPaths, {
  requestFn = requestGameStream,
  onProgress = () => {},
  signal
} = {}) {
  const files = await collectDroppedFiles(droppedPaths);
  if (files.length === 0) {
    return { ok: false, uploaded: [], error: '未检测到可传输的本地文件' };
  }

  let chunkBytes = DEFAULT_CHUNK_BYTES;
  try {
    const cap = await fetchFileCapabilities(endpoint, identity, { requestFn, signal });
    if (cap.httpStatus === 200 && cap.data) {
      if (cap.data.upload === false) {
        return { ok: false, uploaded: [], error: '远端主机未开启文件接收目录' };
      }
      if (Number.isFinite(Number(cap.data.upload_chunk_bytes)) && Number(cap.data.upload_chunk_bytes) > 0) {
        chunkBytes = Math.min(DEFAULT_CHUNK_BYTES, Number(cap.data.upload_chunk_bytes));
      }
    }
  } catch {
    // Proceed with default chunk size if capability probe fails transiently.
  }

  const totalBytesAll = files.reduce((sum, f) => sum + f.size, 0);
  let completedBytesAll = 0;
  const uploaded = [];

  for (let i = 0; i < files.length; i += 1) {
    const file = files[i];
    const result = await uploadSingleFile(endpoint, identity, file, {
      chunkBytes,
      requestFn,
      signal,
      onProgress: ({ sentBytes }) => {
        const overallSent = completedBytesAll + sentBytes;
        const overallPct = totalBytesAll > 0
          ? Math.min(99, Math.round((overallSent * 100) / totalBytesAll))
          : Math.round(((i + 1) * 100) / files.length);
        onProgress({
          fileIndex: i + 1,
          totalFiles: files.length,
          fileName: file.uploadName,
          percent: overallPct,
          sentBytes: overallSent,
          totalBytes: totalBytesAll
        });
      }
    });
    completedBytesAll += file.size;
    uploaded.push(result);
  }

  onProgress({
    fileIndex: files.length,
    totalFiles: files.length,
    fileName: files[files.length - 1].uploadName,
    percent: 100,
    sentBytes: totalBytesAll,
    totalBytes: totalBytesAll
  });

  return { ok: true, uploaded, totalBytes: totalBytesAll };
}

module.exports = {
  DEFAULT_CHUNK_BYTES,
  collectDroppedFiles,
  fetchFileCapabilities,
  sanitizeUploadName,
  uploadDroppedPaths,
  uploadSingleFile
};
