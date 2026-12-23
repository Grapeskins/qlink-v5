const crypto = require('node:crypto');
const fs = require('node:fs');
const fsp = require('node:fs/promises');
const path = require('node:path');
const { createPinnedHttpsAgent, normalizeEndpoint, requestGameStream } = require('./gamestream-client.cjs');

const DEFAULT_CHUNK_BYTES = 48 * 1024; // 48 KiB fallback for older engines
const MAX_UPLOAD_CHUNK_BYTES = 2 * 1024 * 1024; // Auto-negotiate up to 2 MiB when engine supports it
const DEFAULT_DOWNLOAD_CHUNK_BYTES = 1024 * 1024; // 1 MiB
const MAX_WALK_FILES = 200;

function createTransferAgent(endpoint, identity, requestFn) {
  if (requestFn !== requestGameStream) return null;
  const ep = normalizeEndpoint(endpoint);
  try {
    return createPinnedHttpsAgent({
      identity,
      serverCertPem: ep.serverCertPem,
      maxSockets: 2
    });
  } catch {
    return null;
  }
}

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
      const uploadName = sanitizeUploadName(baseName);
      results.push({
        localPath: item.fullPath,
        uploadName,
        relativeDir: item.prefix || '',
        size: stat.size
      });
    } else if (stat.isDirectory()) {
      let entries = [];
      try {
        entries = await fsp.readdir(item.fullPath, { withFileTypes: true });
      } catch {
        continue;
      }
      const dirName = sanitizeUploadName(path.basename(item.fullPath));
      const nextPrefix = item.prefix ? `${item.prefix}/${dirName}` : dirName;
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

async function fetchFileCapabilities(endpoint, identity, { requestFn = requestGameStream, agent = undefined, signal } = {}) {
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
    agent,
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

async function listRemoteDirectory(endpoint, identity, {
  root,
  remotePath = '',
  offset = 0,
  requestFn = requestGameStream,
  agent = undefined,
  signal
} = {}) {
  const ep = normalizeEndpoint(endpoint);
  const params = new URLSearchParams({
    root: String(root || ''),
    path: String(remotePath || ''),
    offset: String(Math.max(0, Number(offset) || 0))
  });
  const res = await requestFn({
    protocol: 'https',
    host: ep.host,
    port: ep.httpsPort,
    method: 'GET',
    path: `/sidelantern/v1/files/list?${params.toString()}`,
    identity,
    serverCertPem: ep.serverCertPem,
    hostHeader: ep.hostHeader,
    agent,
    timeoutMs: 12000,
    signal
  });
  let data = null;
  try { data = res.body ? JSON.parse(res.body) : null; } catch {}
  if (res.httpStatus !== 200 || !data) {
    throw new Error(`读取远端目录失败：${data?.error || `HTTP ${res.httpStatus}`}`);
  }
  return {
    entries: Array.isArray(data.entries) ? data.entries : [],
    nextOffset: data.next_offset ?? null,
    truncated: Boolean(data.truncated)
  };
}

/**
 * Recursively expand selected remote files and folders into concrete downloadable files
 * while preserving relative directory hierarchy.
 */
async function collectRemoteFiles(endpoint, identity, {
  root,
  items = [],
  maxFiles = 500,
  requestFn = requestGameStream,
  agent = undefined,
  signal
} = {}) {
  const files = [];
  const directories = [];
  const queue = [];

  for (const item of Array.isArray(items) ? items : []) {
    const remotePath = String(item?.remotePath || '').replace(/^\/+|\/+$/g, '');
    if (!remotePath) continue;
    const rawName = String(item?.name || remotePath.split('/').pop() || 'item');
    const safeSeg = sanitizeUploadName(rawName);
    if (item?.kind === 'directory') {
      queue.push({ remotePath, relDest: safeSeg });
    } else {
      files.push({
        remotePath,
        relativeDestPath: safeSeg,
        name: rawName,
        size: Number(item?.size || 0)
      });
    }
  }

  while (queue.length > 0 && files.length < maxFiles) {
    if (signal?.aborted) throw new Error('文件下载已取消');
    const current = queue.shift();
    directories.push(current.relDest);

    let offset = 0;
    while (files.length < maxFiles) {
      const page = await listRemoteDirectory(endpoint, identity, {
        root,
        remotePath: current.remotePath,
        offset,
        requestFn,
        agent,
        signal
      });
      for (const entry of page.entries) {
        if (files.length >= maxFiles) break;
        const entryName = String(entry?.name || '').trim();
        if (!entryName || entryName === '.' || entryName === '..') continue;
        const childRemote = current.remotePath ? `${current.remotePath}/${entryName}` : entryName;
        const childRel = `${current.relDest}/${sanitizeUploadName(entryName)}`;
        if (entry.kind === 'directory') {
          if (queue.length + files.length < maxFiles * 2) {
            queue.push({ remotePath: childRemote, relDest: childRel });
          }
        } else {
          files.push({
            remotePath: childRemote,
            relativeDestPath: childRel,
            name: entryName,
            size: Number(entry?.size || 0)
          });
        }
      }
      if (page.nextOffset === null || page.nextOffset === undefined || page.nextOffset <= offset) {
        break;
      }
      offset = Number(page.nextOffset);
    }
  }

  return { files, directories };
}

async function downloadRemoteFile(endpoint, identity, {
  root,
  remotePath,
  localDestPath,
  chunkBytes = DEFAULT_DOWNLOAD_CHUNK_BYTES,
  requestFn = requestGameStream,
  agent = undefined,
  overwrite = false,
  onProgress = () => {},
  signal
} = {}) {
  const ep = normalizeEndpoint(endpoint);
  const ownedAgent = !agent ? createTransferAgent(endpoint, identity, requestFn) : null;
  const activeAgent = agent || ownedAgent || undefined;
  const effectiveChunk = Math.max(64 * 1024, Math.min(chunkBytes, DEFAULT_DOWNLOAD_CHUNK_BYTES));
  const tmpDest = `${localDestPath}.qlink-part`;
  const startTime = Date.now();

  await fsp.mkdir(path.dirname(localDestPath), { recursive: true });
  let fh = null;
  try {
    fh = await fsp.open(tmpDest, 'w');
    let offset = 0;
    let totalSize = 0;
    let version = '';

    while (true) {
      if (signal?.aborted) throw new Error('文件下载已取消');
      const params = new URLSearchParams({
        root: String(root || ''),
        path: String(remotePath || ''),
        offset: String(offset),
        length: String(effectiveChunk)
      });
      if (version) params.set('version', version);
      const res = await requestFn({
        protocol: 'https',
        host: ep.host,
        port: ep.httpsPort,
        method: 'GET',
        path: `/sidelantern/v1/files/download?${params.toString()}`,
        identity,
        serverCertPem: ep.serverCertPem,
        hostHeader: ep.hostHeader,
        agent: activeAgent,
        binary: true,
        maxResponseBytes: effectiveChunk + 64 * 1024,
        timeoutMs: 30000,
        signal
      });
      if (res.httpStatus !== 200) {
        let errMsg = `HTTP ${res.httpStatus}`;
        try {
          const parsed = JSON.parse(Buffer.isBuffer(res.body) ? res.body.toString('utf8') : String(res.body || ''));
          if (parsed?.error) errMsg = parsed.error;
        } catch {}
        throw new Error(`下载远端文件失败：${errMsg}`);
      }
      const chunkBuf = Buffer.isBuffer(res.body) ? res.body : Buffer.from(String(res.body || ''), 'binary');
      const rawSizeHeader = res.headers['x-sidelantern-file-size'];
      if (rawSizeHeader !== undefined) {
        const headerSize = Number(rawSizeHeader);
        if (Number.isFinite(headerSize) && headerSize >= 0) totalSize = headerSize;
      } else if (offset === 0) {
        throw new Error('下载响应缺少文件大小头（X-SideLantern-File-Size）');
      }
      if (!version && res.headers['x-sidelantern-file-version']) {
        version = String(res.headers['x-sidelantern-file-version']);
      }
      if (chunkBuf.length > 0) {
        await fh.write(chunkBuf, 0, chunkBuf.length, offset);
        offset += chunkBuf.length;
      }
      const elapsedSec = Math.max(0.05, (Date.now() - startTime) / 1000);
      onProgress({
        receivedBytes: offset,
        totalBytes: totalSize,
        bytesPerSec: Math.round(offset / elapsedSec),
        percent: totalSize > 0 ? Math.min(99, Math.round((offset * 100) / totalSize)) : 100
      });
      if (offset >= totalSize) break;
      if (chunkBuf.length === 0) {
        throw new Error(`下载被意外截断（已接收 ${offset}/${totalSize} 字节）`);
      }
    }

    await fh.close();
    fh = null;
    let finalDest = localDestPath;
    if (!overwrite && fs.existsSync(finalDest)) {
      const parsed = path.parse(localDestPath);
      let idx = 1;
      while (idx < 1000) {
        const candidate = path.join(parsed.dir, `${parsed.name} (${idx})${parsed.ext}`);
        if (!fs.existsSync(candidate)) {
          finalDest = candidate;
          break;
        }
        idx += 1;
      }
    }
    await fsp.rename(tmpDest, finalDest);
    const elapsedSec = Math.max(0.05, (Date.now() - startTime) / 1000);
    onProgress({
      receivedBytes: totalSize,
      totalBytes: totalSize,
      bytesPerSec: Math.round(totalSize / elapsedSec),
      percent: 100
    });
    return { ok: true, localPath: finalDest, renamed: finalDest !== localDestPath, size: totalSize };
  } catch (err) {
    if (fh) await fh.close().catch(() => {});
    await fsp.rm(tmpDest, { force: true }).catch(() => {});
    throw err;
  } finally {
    if (ownedAgent) ownedAgent.destroy();
  }
}

async function uploadSingleFile(endpoint, identity, fileEntry, {
  chunkBytes = DEFAULT_CHUNK_BYTES,
  requestFn = requestGameStream,
  agent = undefined,
  dropX = undefined,
  dropY = undefined,
  dropBatchId = '',
  targetRoot = '',
  targetPath = '',
  onProgress = () => {},
  signal
} = {}) {
  const ep = normalizeEndpoint(endpoint);
  const ownedAgent = !agent ? createTransferAgent(endpoint, identity, requestFn) : null;
  const activeAgent = agent || ownedAgent || undefined;
  const startTime = Date.now();
  try {
    const createPayload = { name: fileEntry.uploadName, size: fileEntry.size };
    if (fileEntry.relativeDir) createPayload.relative_dir = fileEntry.relativeDir;
    if (targetRoot) {
      createPayload.target_root = targetRoot;
      if (targetPath) createPayload.target_path = targetPath;
    } else if (Number.isFinite(Number(dropX)) && Number.isFinite(Number(dropY))) {
      createPayload.drop_x = Number(dropX);
      createPayload.drop_y = Number(dropY);
      if (dropBatchId) createPayload.drop_batch_id = String(dropBatchId);
    }
    const createRes = await requestFn({
      protocol: 'https',
      host: ep.host,
      port: ep.httpsPort,
      method: 'POST',
      path: '/sidelantern/v1/files/uploads',
      headers: { 'Content-Type': 'application/json; charset=utf-8' },
      body: JSON.stringify(createPayload),
      identity,
      serverCertPem: ep.serverCertPem,
      hostHeader: ep.hostHeader,
      agent: activeAgent,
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
    const effectiveChunk = Math.max(4096, Math.min(chunkBytes, MAX_UPLOAD_CHUNK_BYTES));
    let offset = 0;
    let fh = null;

    try {
      fh = await fsp.open(fileEntry.localPath, 'r');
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
          agent: activeAgent,
          timeoutMs: 30000,
          signal
        });
        if (putRes.httpStatus !== 200) {
          let putJson = null;
          try { putJson = putRes.body ? JSON.parse(putRes.body) : null; } catch {}
          throw new Error(`上传分片失败：${putJson?.error || `HTTP ${putRes.httpStatus}`}`);
        }
        offset += bytesRead;
        const elapsedSec = Math.max(0.05, (Date.now() - startTime) / 1000);
        onProgress({
          sentBytes: offset,
          totalBytes: fileEntry.size,
          bytesPerSec: Math.round(offset / elapsedSec),
          percent: fileEntry.size > 0 ? Math.min(99, Math.round((offset * 100) / fileEntry.size)) : 100
        });
      }
      if (offset !== fileEntry.size) {
        throw new Error(`本地文件在上传期间发生变化（已读 ${offset}/${fileEntry.size} 字节）`);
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
        agent: activeAgent,
        timeoutMs: 15000,
        signal
      });
      let completeJson = null;
      try { completeJson = completeRes.body ? JSON.parse(completeRes.body) : null; } catch {}
      if (completeRes.httpStatus !== 200) {
        throw new Error(`完成远端文件写入失败：${completeJson?.error || `HTTP ${completeRes.httpStatus}`}`);
      }
      const dropKind = String(completeJson?.drop_kind || createJson?.drop_kind || '');
      const dropLabel = String(completeJson?.drop_label || createJson?.drop_label || '');
      const copiedToClipboard = Boolean(completeJson?.copied_to_clipboard ?? createJson?.copied_to_clipboard);
      const elapsedSec = Math.max(0.05, (Date.now() - startTime) / 1000);
      onProgress({
        sentBytes: fileEntry.size,
        totalBytes: fileEntry.size,
        bytesPerSec: Math.round(fileEntry.size / elapsedSec),
        percent: 100
      });
      return { id: uploadId, name: fileEntry.uploadName, size: fileEntry.size, dropKind, dropLabel, copiedToClipboard };
    } catch (err) {
      // Best-effort cancel on any failure after uploadId was created
      await requestFn({
        protocol: 'https',
        host: ep.host,
        port: ep.httpsPort,
        method: 'DELETE',
        path: `/sidelantern/v1/files/uploads?id=${encodeURIComponent(uploadId)}`,
        identity,
        serverCertPem: ep.serverCertPem,
        hostHeader: ep.hostHeader,
        agent: activeAgent,
        timeoutMs: 5000
      }).catch(() => {});
      throw err;
    } finally {
      if (fh) await fh.close().catch(() => {});
    }
  } finally {
    if (ownedAgent) ownedAgent.destroy();
  }
}

async function uploadDroppedPaths(endpoint, identity, droppedPaths, {
  requestFn = requestGameStream,
  dropX = undefined,
  dropY = undefined,
  targetRoot = '',
  targetPath = '',
  onProgress = () => {},
  signal
} = {}) {
  const files = await collectDroppedFiles(droppedPaths);
  if (files.length === 0) {
    return { ok: false, uploaded: [], error: '未检测到可传输的本地文件' };
  }

  const sharedAgent = createTransferAgent(endpoint, identity, requestFn);
  const startTime = Date.now();
  try {
    let chunkBytes = DEFAULT_CHUNK_BYTES;
    try {
      const cap = await fetchFileCapabilities(endpoint, identity, { requestFn, agent: sharedAgent || undefined, signal });
      if (cap.httpStatus === 200 && cap.data) {
        if (cap.data.upload === false) {
          return { ok: false, uploaded: [], error: '远端主机未开启文件接收目录' };
        }
        if (Number.isFinite(Number(cap.data.upload_chunk_bytes)) && Number(cap.data.upload_chunk_bytes) > 0) {
          chunkBytes = Math.min(MAX_UPLOAD_CHUNK_BYTES, Number(cap.data.upload_chunk_bytes));
        }
      }
    } catch {
      // Proceed with default chunk size if capability probe fails transiently.
    }

    const totalBytesAll = files.reduce((sum, f) => sum + f.size, 0);
    let completedBytesAll = 0;
    const uploaded = [];
    const dropBatchId = (!targetRoot && Number.isFinite(Number(dropX)) && Number.isFinite(Number(dropY)))
      ? crypto.randomBytes(8).toString('hex')
      : '';
    let lastDropKind = '';
    let lastDropLabel = '';
    let copiedToClipboard = false;

    for (let i = 0; i < files.length; i += 1) {
      const file = files[i];
      const result = await uploadSingleFile(endpoint, identity, file, {
        chunkBytes,
        requestFn,
        agent: sharedAgent || undefined,
        dropX,
        dropY,
        dropBatchId,
        targetRoot,
        targetPath,
        signal,
        onProgress: ({ sentBytes }) => {
          const overallSent = completedBytesAll + sentBytes;
          const elapsedSec = Math.max(0.05, (Date.now() - startTime) / 1000);
          const overallPct = totalBytesAll > 0
            ? Math.min(99, Math.round((overallSent * 100) / totalBytesAll))
            : Math.round(((i + 1) * 100) / files.length);
          onProgress({
            fileIndex: i + 1,
            totalFiles: files.length,
            fileName: file.uploadName,
            percent: overallPct,
            sentBytes: overallSent,
            totalBytes: totalBytesAll,
            bytesPerSec: Math.round(overallSent / elapsedSec)
          });
        }
      });
      completedBytesAll += file.size;
      if (result.dropKind) lastDropKind = result.dropKind;
      if (result.dropLabel) lastDropLabel = result.dropLabel;
      if (result.copiedToClipboard) copiedToClipboard = true;
      uploaded.push(result);
    }

    const elapsedSec = Math.max(0.05, (Date.now() - startTime) / 1000);
    onProgress({
      fileIndex: files.length,
      totalFiles: files.length,
      fileName: files[files.length - 1].uploadName,
      percent: 100,
      sentBytes: totalBytesAll,
      totalBytes: totalBytesAll,
      bytesPerSec: Math.round(totalBytesAll / elapsedSec)
    });

    return {
      ok: true,
      uploaded,
      totalBytes: totalBytesAll,
      dropKind: lastDropKind,
      dropLabel: lastDropLabel,
      copiedToClipboard
    };
  } finally {
    if (sharedAgent) sharedAgent.destroy();
  }
}

module.exports = {
  DEFAULT_CHUNK_BYTES,
  DEFAULT_DOWNLOAD_CHUNK_BYTES,
  MAX_UPLOAD_CHUNK_BYTES,
  collectDroppedFiles,
  collectRemoteFiles,
  downloadRemoteFile,
  fetchFileCapabilities,
  listRemoteDirectory,
  sanitizeUploadName,
  uploadDroppedPaths,
  uploadSingleFile
};
