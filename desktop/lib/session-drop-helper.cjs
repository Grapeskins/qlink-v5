'use strict';

const { spawn } = require('node:child_process');
const crypto = require('node:crypto');
const fs = require('node:fs');
const fsp = require('node:fs/promises');
const http = require('node:http');
const os = require('node:os');
const path = require('node:path');

const MAX_BODY_BYTES = 16 * 1024;
const BATCH_TTL_MS = 60_000;

const POWERSHELL_WORKER_SCRIPT = `
$ErrorActionPreference = 'Stop'
[Console]::InputEncoding = [System.Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
Add-Type -AssemblyName System.Windows.Forms

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class QLinkDropNative {
  [StructLayout(LayoutKind.Sequential)]
  public struct POINT {
    public int X;
    public int Y;
  }

  [DllImport("user32.dll")]
  public static extern bool SetProcessDpiAwarenessContext(IntPtr dpiContext);

  [DllImport("user32.dll")]
  public static extern int GetSystemMetrics(int nIndex);

  [DllImport("user32.dll")]
  public static extern IntPtr WindowFromPoint(POINT pt);

  [DllImport("user32.dll")]
  public static extern IntPtr GetAncestor(IntPtr hwnd, uint gaFlags);

  [DllImport("user32.dll", CharSet = CharSet.Unicode)]
  public static extern int GetClassName(IntPtr hwnd, StringBuilder lpClassName, int nMaxCount);
}
"@

try { [void][QLinkDropNative]::SetProcessDpiAwarenessContext([IntPtr](-4)) } catch {}

function Get-KnownUserFolders {
  $desktop = [Environment]::GetFolderPath('Desktop')
  $documents = [Environment]::GetFolderPath('MyDocuments')
  $downloads = ''
  try {
    $shell = New-Object -ComObject Shell.Application
    $ns = $shell.NameSpace('shell:Downloads')
    if ($ns -and $ns.Self) { $downloads = [string]$ns.Self.Path }
  } catch {}
  if (-not $downloads) {
    $downloads = Join-Path $env:USERPROFILE 'Downloads'
  }
  return @{
    ok = $true
    desktop = $desktop
    downloads = $downloads
    documents = $documents
  }
}

function Resolve-DropAt([double]$nx, [double]$ny) {
  $folders = Get-KnownUserFolders
  $desktop = $folders.desktop
  $cx = [Math]::Min(1.0, [Math]::Max(0.0, $nx))
  $cy = [Math]::Min(1.0, [Math]::Max(0.0, $ny))
  $vx = [QLinkDropNative]::GetSystemMetrics(76)
  $vy = [QLinkDropNative]::GetSystemMetrics(77)
  $vw = [QLinkDropNative]::GetSystemMetrics(78)
  $vh = [QLinkDropNative]::GetSystemMetrics(79)
  if ($vw -gt 0 -and $vh -gt 0) {
    $pt = New-Object QLinkDropNative+POINT
    $pt.X = $vx + [int][Math]::Floor($cx * ($vw - 1))
    $pt.Y = $vy + [int][Math]::Floor($cy * ($vh - 1))
    $hit = [QLinkDropNative]::WindowFromPoint($pt)
    if ($hit -ne [IntPtr]::Zero) {
      $root = [QLinkDropNative]::GetAncestor($hit, 2)
      if ($root -eq [IntPtr]::Zero) { $root = $hit }
      $sb = New-Object System.Text.StringBuilder 128
      $len = [QLinkDropNative]::GetClassName($root, $sb, 128)
      $cls = if ($len -gt 0) { $sb.ToString() } else { '' }
      if ($cls -eq 'CabinetWClass' -or $cls -eq 'ExploreWClass') {
        try {
          $shell = New-Object -ComObject Shell.Application
          $targetHwnd = $root.ToInt64()
          foreach ($w in $shell.Windows()) {
            try {
              if ([Int64]$w.HWND -eq $targetHwnd) {
                $dirPath = [string]$w.Document.Folder.Self.Path
                if ($dirPath -and (Test-Path -LiteralPath $dirPath -PathType Container)) {
                  $leaf = Split-Path -Leaf $dirPath
                  if (-not $leaf) { $leaf = $dirPath }
                  return @{
                    ok = $true
                    directory = $dirPath
                    kind = 'explorer'
                    label = $leaf
                    fallback_to_clipboard = $false
                  }
                }
              }
            } catch {}
          }
        } catch {}
      }
      if ($cls -eq 'Progman' -or $cls -eq 'WorkerW') {
        return @{
          ok = $true
          directory = $desktop
          kind = 'desktop'
          label = 'Desktop'
          fallback_to_clipboard = $false
        }
      }
      return @{
        ok = $true
        directory = $desktop
        kind = 'clipboard_fallback'
        label = 'Desktop'
        fallback_to_clipboard = $true
      }
    }
  }
  return @{
    ok = $true
    directory = $desktop
    kind = 'desktop'
    label = 'Desktop'
    fallback_to_clipboard = $false
  }
}

function Set-ClipboardFiles([object[]]$paths) {
  $sc = New-Object System.Collections.Specialized.StringCollection
  foreach ($p in $paths) {
    $s = [string]$p
    if ($s -and (Test-Path -LiteralPath $s)) {
      [void]$sc.Add($s)
    }
  }
  if ($sc.Count -gt 0) {
    [System.Windows.Forms.Clipboard]::SetFileDropList($sc)
  }
  return @{ ok = ($sc.Count -gt 0); count = $sc.Count }
}

[Console]::Out.WriteLine('{"ready":true}')
[Console]::Out.Flush()

while (($line = [Console]::In.ReadLine()) -ne $null) {
  if ([string]::IsNullOrWhiteSpace($line)) { continue }
  $reqId = $null
  try {
    $req = $line | ConvertFrom-Json
    if ($null -ne $req.reqId) { $reqId = $req.reqId }
    $res = switch ($req.cmd) {
      'info' { Get-KnownUserFolders }
      'resolve_drop' { Resolve-DropAt ([double]$req.norm_x) ([double]$req.norm_y) }
      'clipboard_files' { Set-ClipboardFiles @($req.paths) }
      default { @{ ok = $false; error = 'unknown_cmd' } }
    }
    if ($null -ne $reqId) { $res.reqId = $reqId }
    [Console]::Out.WriteLine(($res | ConvertTo-Json -Compress))
  } catch {
    $errObj = @{ ok = $false; error = $_.Exception.Message }
    if ($null -ne $reqId) { $errObj.reqId = $reqId }
    [Console]::Out.WriteLine(($errObj | ConvertTo-Json -Compress))
  }
  [Console]::Out.Flush()
}
`;

function timingSafeEqualStr(a, b) {
  const sa = String(a || '');
  const sb = String(b || '');
  if (!sa || sa.length !== sb.length) return false;
  return crypto.timingSafeEqual(Buffer.from(sa, 'utf8'), Buffer.from(sb, 'utf8'));
}

function createPowerShellWorker({ onLog = () => {} } = {}) {
  let child = null;
  let readyPromise = null;
  let pending = null;
  let nextReqId = 1;
  let queue = Promise.resolve();
  let disposed = false;

  function resetChild(targetChild) {
    if (child === targetChild) {
      child = null;
      readyPromise = null;
    }
    try { targetChild?.kill(); } catch {}
  }

  function failPending(err) {
    if (pending) {
      const p = pending;
      pending = null;
      clearTimeout(p.timer);
      p.reject(err);
    }
  }

  function ensureStarted() {
    if (disposed) return Promise.reject(new Error('worker disposed'));
    if (child && readyPromise) return readyPromise;

    readyPromise = new Promise((resolve, reject) => {
      const encoded = Buffer.from(POWERSHELL_WORKER_SCRIPT, 'utf16le').toString('base64');
      const ps = spawn('powershell.exe', [
        '-NoProfile',
        '-NonInteractive',
        '-OutputFormat', 'Text',
        '-ExecutionPolicy', 'Bypass',
        '-STA',
        '-EncodedCommand', encoded
      ], {
        windowsHide: true,
        stdio: ['pipe', 'pipe', 'pipe']
      });
      child = ps;
      let buffer = '';
      let isReady = false;

      const startTimer = setTimeout(() => {
        if (!isReady) {
          try { ps.kill(); } catch {}
          reject(new Error('session drop worker startup timeout'));
        }
      }, 10000);
      startTimer.unref?.();

      ps.stdout.setEncoding('utf8');
      ps.stdout.on('data', (chunk) => {
        if (child !== ps) return;
        buffer += chunk;
        let idx;
        while ((idx = buffer.indexOf('\n')) !== -1) {
          const line = buffer.slice(0, idx).trim();
          buffer = buffer.slice(idx + 1);
          if (!line) continue;
          if (!isReady) {
            try {
              const obj = JSON.parse(line);
              if (obj?.ready) {
                isReady = true;
                clearTimeout(startTimer);
                resolve();
                continue;
              }
            } catch {}
          }
          if (pending) {
            let parsed;
            try {
              parsed = JSON.parse(line);
            } catch (err) {
              const p = pending;
              pending = null;
              clearTimeout(p.timer);
              p.reject(err);
              continue;
            }
            if (parsed && parsed.reqId != null && parsed.reqId !== pending.reqId) {
              onLog(`[drop-helper] ignored stale response reqId=${parsed.reqId} (expected=${pending.reqId})`);
              continue;
            }
            const p = pending;
            pending = null;
            clearTimeout(p.timer);
            p.resolve(parsed);
          }
        }
      });

      ps.stderr.setEncoding('utf8');
      ps.stderr.on('data', (chunk) => {
        const msg = chunk.trim();
        if (msg && !msg.startsWith('#< CLIXML')) {
          onLog(`[drop-helper] ps stderr: ${msg.slice(0, 300)}`);
        }
      });

      ps.on('exit', (code) => {
        clearTimeout(startTimer);
        if (!isReady) reject(new Error(`session drop worker exited (${code})`));
        if (child === ps) {
          child = null;
          readyPromise = null;
          failPending(new Error(`session drop worker exited (${code})`));
        }
      });

      ps.on('error', (err) => {
        clearTimeout(startTimer);
        if (!isReady) reject(err);
        if (child === ps) {
          child = null;
          readyPromise = null;
          failPending(err);
        }
      });
    });

    return readyPromise;
  }

  function invoke(payload, timeoutMs = 3000) {
    const task = queue.then(async () => {
      await ensureStarted();
      if (!child || !child.stdin.writable) {
        throw new Error('session drop worker unavailable');
      }
      return new Promise((resolve, reject) => {
        const reqId = nextReqId++;
        const activeChild = child;
        const timer = setTimeout(() => {
          if (pending && pending.reqId === reqId) {
            pending = null;
            onLog(`[drop-helper] request timeout (reqId=${reqId}), restarting PowerShell worker`);
            resetChild(activeChild);
            reject(new Error('session drop worker request timeout'));
          }
        }, timeoutMs);
        timer.unref?.();
        pending = { reqId, resolve, reject, timer };
        activeChild.stdin.write(`${JSON.stringify({ ...payload, reqId })}\n`, 'utf8');
      });
    });
    queue = task.catch(() => {});
    return task;
  }

  function stop() {
    disposed = true;
    failPending(new Error('worker stopped'));
    if (child) {
      try { child.stdin.end(); } catch {}
      try { child.kill(); } catch {}
      child = null;
      readyPromise = null;
    }
  }

  return { ensureStarted, invoke, stop };
}

function createSessionDropHelper({
  stateFile,
  platform = process.platform,
  worker = null,
  onLog = () => {}
} = {}) {
  const token = crypto.randomBytes(24).toString('hex');
  const activeWorker = worker || (platform === 'win32' ? createPowerShellWorker({ onLog }) : null);
  const batches = new Map(); // batchId -> { paths: string[], expiresAt: number }
  let server = null;
  let boundPort = 0;
  let stopped = false;

  function pruneBatches(now) {
    for (const [id, entry] of batches.entries()) {
      if (entry.expiresAt <= now) batches.delete(id);
    }
  }

  function sendJson(res, status, payload) {
    const body = JSON.stringify(payload);
    res.writeHead(status, {
      'Content-Type': 'application/json; charset=utf-8',
      'Content-Length': Buffer.byteLength(body),
      'Cache-Control': 'no-store'
    });
    res.end(body);
  }

  function readJsonBody(req) {
    return new Promise((resolve, reject) => {
      const chunks = [];
      let total = 0;
      req.on('data', (chunk) => {
        total += chunk.length;
        if (total > MAX_BODY_BYTES) {
          req.destroy();
          reject(new Error('payload_too_large'));
          return;
        }
        chunks.push(chunk);
      });
      req.on('end', () => {
        try {
          const text = Buffer.concat(chunks).toString('utf8');
          resolve(text ? JSON.parse(text) : {});
        } catch {
          reject(new Error('invalid_json'));
        }
      });
      req.on('error', reject);
    });
  }

  async function handleRequest(req, res) {
    if (req.method !== 'POST') {
      return sendJson(res, 405, { ok: false, error: 'method_not_allowed' });
    }
    const headerToken = String(req.headers['x-qlink-helper-token'] || '');
    if (!timingSafeEqualStr(headerToken, token)) {
      return sendJson(res, 403, { ok: false, error: 'forbidden' });
    }

    let body;
    try {
      body = await readJsonBody(req);
    } catch (err) {
      return sendJson(res, err.message === 'payload_too_large' ? 413 : 400, { ok: false, error: err.message });
    }

    if (!activeWorker) {
      return sendJson(res, 503, { ok: false, error: 'unsupported_platform' });
    }

    if (req.url === '/resolve-drop') {
      const nx = Number(body?.norm_x);
      const ny = Number(body?.norm_y);
      if (!Number.isFinite(nx) || !Number.isFinite(ny)) {
        return sendJson(res, 400, { ok: false, error: 'invalid_coordinates' });
      }
      try {
        const result = await activeWorker.invoke({ cmd: 'resolve_drop', norm_x: nx, norm_y: ny });
        if (result?.ok && typeof result.directory === 'string' && result.directory.trim()) {
          return sendJson(res, 200, {
            ok: true,
            directory: result.directory,
            kind: String(result.kind || 'desktop'),
            label: String(result.label || path.basename(result.directory) || 'Desktop'),
            fallback_to_clipboard: Boolean(result.fallback_to_clipboard)
          });
        }
        return sendJson(res, 500, { ok: false, error: result?.error || 'resolve_failed' });
      } catch (err) {
        return sendJson(res, 500, { ok: false, error: err?.message || 'resolve_error' });
      }
    }

    if (req.url === '/clipboard-files') {
      const rawPaths = Array.isArray(body?.paths) ? body.paths : [];
      const cleanPaths = rawPaths
        .map(p => (typeof p === 'string' ? p.trim() : ''))
        .filter(p => p && path.isAbsolute(p));
      if (cleanPaths.length === 0) {
        return sendJson(res, 400, { ok: false, error: 'no_paths' });
      }
      const batchId = typeof body?.batch_id === 'string' ? body.batch_id.trim().slice(0, 64) : '';
      const now = Date.now();
      pruneBatches(now);
      let effectivePaths = cleanPaths;
      if (batchId) {
        const existing = batches.get(batchId);
        const merged = existing ? [...existing.paths] : [];
        for (const p of cleanPaths) {
          if (!merged.includes(p)) merged.push(p);
        }
        batches.set(batchId, { paths: merged, expiresAt: now + BATCH_TTL_MS });
        effectivePaths = merged;
      }
      try {
        const result = await activeWorker.invoke({ cmd: 'clipboard_files', paths: effectivePaths });
        return sendJson(res, result?.ok ? 200 : 500, {
          ok: Boolean(result?.ok),
          count: Number(result?.count || 0)
        });
      } catch (err) {
        return sendJson(res, 500, { ok: false, error: err?.message || 'clipboard_error' });
      }
    }

    return sendJson(res, 404, { ok: false, error: 'not_found' });
  }

  async function writeStateFile(folders) {
    if (!stateFile) return;
    const dir = path.dirname(stateFile);
    await fsp.mkdir(dir, { recursive: true });
    const payload = {
      port: boundPort,
      token,
      pid: process.pid,
      desktop: folders.desktop || path.join(os.homedir(), 'Desktop'),
      downloads: folders.downloads || path.join(os.homedir(), 'Downloads'),
      documents: folders.documents || path.join(os.homedir(), 'Documents'),
      updatedAt: Date.now()
    };
    const tmp = `${stateFile}.tmp-${process.pid}`;
    await fsp.writeFile(tmp, JSON.stringify(payload, null, 2), 'utf8');
    await fsp.rename(tmp, stateFile);
  }

  return {
    async start() {
      if (platform !== 'win32' && !worker) {
        return { ok: false, error: 'unsupported_platform' };
      }
      if (server) return { ok: true, port: boundPort, token };
      stopped = false;

      const folders = {
        desktop: path.join(os.homedir(), 'Desktop'),
        downloads: path.join(os.homedir(), 'Downloads'),
        documents: path.join(os.homedir(), 'Documents')
      };

      await new Promise((resolve, reject) => {
        server = http.createServer((req, res) => {
          void handleRequest(req, res);
        });
        server.on('error', (err) => {
          server = null;
          reject(err);
        });
        server.listen(0, '127.0.0.1', () => {
          const addr = server.address();
          boundPort = typeof addr === 'object' && addr ? addr.port : 0;
          resolve();
        });
      });

      await writeStateFile(folders).catch((err) => {
        onLog(`[drop-helper] failed to write initial state file: ${err?.message || err}`);
      });

      // Warm up worker in background and refresh known folders (handles OneDrive-redirected Desktop/Documents)
      if (activeWorker) {
        void activeWorker.invoke({ cmd: 'info' }, 10000)
          .then(async (info) => {
            if (stopped || !server) return;
            if (info?.ok) {
              const updated = {
                desktop: info.desktop || folders.desktop,
                downloads: info.downloads || folders.downloads,
                documents: info.documents || folders.documents
              };
              if (!stopped && server) {
                await writeStateFile(updated).catch(() => {});
              }
            }
          })
          .catch((err) => {
            if (!stopped) {
              onLog(`[drop-helper] worker warm-up note: ${err?.message || err}`);
            }
          });
      }

      onLog(`[drop-helper] listening on 127.0.0.1:${boundPort}`);
      return { ok: true, port: boundPort, token };
    },

    async stop() {
      stopped = true;
      if (activeWorker && typeof activeWorker.stop === 'function') {
        activeWorker.stop();
      }
      if (server) {
        const s = server;
        server = null;
        boundPort = 0;
        await new Promise(resolve => s.close(() => resolve()));
      }
      if (stateFile) {
        try {
          if (fs.existsSync(stateFile)) fs.unlinkSync(stateFile);
        } catch {}
      }
    },

    getPort: () => boundPort,
    getToken: () => token
  };
}

module.exports = {
  createSessionDropHelper
};
