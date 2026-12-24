const { createHash, X509Certificate } = require('node:crypto');
const https = require('node:https');

const LOOPBACK = '127.0.0.1';
const READ_TIMEOUT_MS = 5000;
const PAIR_TIMEOUT_MS = 30000;
const MAX_RESPONSE_BYTES = 4 * 1024 * 1024;
const MAX_BITRATE_KBPS = 2147483647;
const ENCODERS = new Set(['auto', 'videotoolbox', 'nvenc', 'quicksync', 'amdvce', 'software']);
const QUALITY_PRESETS = new Set(['auto', 'low_latency', 'balanced', 'high_quality']);
const NVENC_PRESET_OVERRIDE_KEYS = ['nvenc_preset', 'nvenc_twopass', 'nvenc_spatial_aq', 'nvenc_vbv_increase'];
const FORMAT_MODES = new Set(['auto', 'disabled']);
const BOOLEAN_DISABLED = new Set(['off', 'false', 'disabled', 'no', '0']);
const PAIRING_ID = /^[a-f0-9]{32}$/i;
const DEVICE_UUID = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i;
const DISPLAY_ID = /^(?:\{[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}\}|macos-(?:edid|iokit|cg)-[a-f0-9]{16}|macos-virtual-sidelantern)$/i;
const PERMISSION_IDS = new Set(['screen_recording', 'input', 'microphone', 'system_audio', 'local_network', 'notifications']);
const CONFIG_METADATA = new Set(['status', 'version', 'platform']);
const APP_FIELDS = {
  command: 'cmd',
  workingDirectory: 'working-dir',
  imagePath: 'image-path',
};

class SunshineResponseError extends Error {
  constructor(statusCode) {
    super(`Sunshine 管理请求失败（HTTP ${statusCode}）。`);
    this.statusCode = statusCode;
  }
}

function requestJson(endpoint, options) {
  const { path, method = 'GET', authorized = true, data, timeoutMs = READ_TIMEOUT_MS } = options;
  const signal = AbortSignal.timeout(timeoutMs);
  const payload = data === undefined ? undefined : JSON.stringify(data);
  const headers = { Accept: 'application/json' };
  if (authorized) headers.Authorization = endpoint.authorization;
  if (payload !== undefined) {
    headers['Content-Type'] = 'application/json';
    headers['Content-Length'] = Buffer.byteLength(payload);
  }

  return new Promise((resolve, reject) => {
    function fail(error) {
      if (signal.aborted) {
        reject(new Error('Sunshine 管理请求超时。'));
      } else if (typeof error.code === 'string' && /CERT|SELF_SIGNED/.test(error.code)) {
        reject(new Error('Sunshine 管理证书与私有实例不匹配或无效。'));
      } else {
        reject(new Error('无法连接 Sunshine 管理服务。'));
      }
    }

    const request = https.request({
      hostname: LOOPBACK,
      port: endpoint.port,
      method,
      path,
      headers,
      signal,
      agent: false,
      ca: endpoint.cert.toString(),
      rejectUnauthorized: true,
      checkServerIdentity(_hostname, peer) {
        if (!peer.raw?.equals(endpoint.cert.raw)) {
          const error = new Error('Unexpected Sunshine certificate');
          error.code = 'SIDELANTERN_CERT_MISMATCH';
          return error;
        }
      },
    }, response => {
      response.on('error', fail);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        reject(new SunshineResponseError(response.statusCode));
        response.destroy();
        return;
      }

      const chunks = [];
      let received = 0;
      response.on('data', chunk => {
        received += chunk.length;
        if (received > MAX_RESPONSE_BYTES) {
          reject(new Error('Sunshine 管理响应过大。'));
          response.destroy();
          return;
        }
        chunks.push(chunk);
      });
      response.on('end', () => {
        try {
          const result = JSON.parse(Buffer.concat(chunks).toString('utf8'));
          if (!result || typeof result !== 'object' || Array.isArray(result)) {
            throw new TypeError('Expected a JSON object');
          }
          resolve(result);
        } catch {
          reject(new Error('Sunshine 返回了无效的管理响应。'));
        }
      });
    });
    request.on('error', fail);
    request.end(payload);
  });
}

function readSettings(config) {
  const bitrate = Number(config.max_bitrate);
  const rawPreset = typeof config.encoding_quality_preset === 'string'
    ? config.encoding_quality_preset.trim().toLowerCase()
    : '';
  return {
    encoder: ENCODERS.has(config.encoder) ? config.encoder : 'auto',
    encodingQualityPreset: QUALITY_PRESETS.has(rawPreset) ? rawPreset : 'auto',
    maxBitrateMbps: Number.isInteger(bitrate) && bitrate >= 0 && bitrate <= MAX_BITRATE_KBPS ? bitrate / 1000 : 0,
    hevc: Number(config.hevc_mode) === 1 ? 'disabled' : 'auto',
    av1: Number(config.av1_mode) === 1 ? 'disabled' : 'auto',
    audio: !BOOLEAN_DISABLED.has(String(config.stream_audio).toLowerCase()),
    adaptiveStreaming: !BOOLEAN_DISABLED.has(String(config.adaptive_streaming).toLowerCase()),
    clipboardSync: !BOOLEAN_DISABLED.has(String(config.clipboard_sync).toLowerCase()),
    micForwarding: !BOOLEAN_DISABLED.has(String(config.mic_forwarding).toLowerCase()),
  };
}

function mergeSettings(config, settings) {
  const encodingQualityPreset = settings?.encodingQualityPreset ?? 'auto';
  const adaptiveStreaming = settings?.adaptiveStreaming ?? true;
  const clipboardSync = settings?.clipboardSync ?? true;
  const micForwarding = settings?.micForwarding ?? true;
  if (!settings || !ENCODERS.has(settings.encoder) || !QUALITY_PRESETS.has(encodingQualityPreset)
      || !FORMAT_MODES.has(settings.hevc) || !FORMAT_MODES.has(settings.av1)
      || typeof settings.audio !== 'boolean' || typeof adaptiveStreaming !== 'boolean'
      || typeof clipboardSync !== 'boolean' || typeof micForwarding !== 'boolean') {
    throw new TypeError('串流设置无效。');
  }
  const mbps = settings.maxBitrateMbps;
  const kbps = Math.round(mbps * 1000);
  if (!Number.isFinite(mbps) || mbps < 0 || kbps > MAX_BITRATE_KBPS || kbps / 1000 !== mbps) {
    throw new RangeError('码率必须为非负数字，最多三位小数。');
  }

  const previousPreset = readSettings(config).encodingQualityPreset;
  const owned = {
    encoder: settings.encoder === 'auto' ? undefined : settings.encoder,
    encoding_quality_preset: encodingQualityPreset === 'auto' ? undefined : encodingQualityPreset,
    max_bitrate: kbps || undefined,
    hevc_mode: settings.hevc === 'disabled' ? 1 : undefined,
    av1_mode: settings.av1 === 'disabled' ? 1 : undefined,
    stream_audio: settings.audio ? undefined : 'disabled',
    adaptive_streaming: adaptiveStreaming
      ? (Object.hasOwn(config, 'adaptive_streaming') ? 'enabled' : undefined)
      : 'disabled',
    clipboard_sync: clipboardSync
      ? (Object.hasOwn(config, 'clipboard_sync') ? 'enabled' : undefined)
      : 'disabled',
    mic_forwarding: micForwarding
      ? (Object.hasOwn(config, 'mic_forwarding') ? 'enabled' : undefined)
      : 'disabled',
  };
  const merged = Object.fromEntries(Object.entries(config).filter(([key]) => !CONFIG_METADATA.has(key)));
  for (const [key, value] of Object.entries(owned)) {
    if (value === undefined) delete merged[key];
    else merged[key] = value;
  }
  if (encodingQualityPreset !== previousPreset) {
    for (const key of NVENC_PRESET_OVERRIDE_KEYS) {
      delete merged[key];
    }
  }
  return merged;
}

function requireSuccess(response, message) {
  if (response.status !== true) throw new Error(message);
}

function validIdentifier(value, expression) {
  return typeof value === 'string' && expression.test(value);
}

function applicationRevision(app) {
  return createHash('sha256').update(JSON.stringify(app)).digest('hex');
}

function normalizeVirtualDisplay(result) {
  const mode = result.mode && typeof result.mode === 'object' ? result.mode : null;
  return {
    available: result.available === true,
    controllable: result.controllable === true,
    detected: result.detected === true,
    enabled: result.enabled === true,
    state: typeof result.state === 'string' ? result.state : '',
    outputId: typeof result.output_id === 'string' ? result.output_id : '',
    displayName: typeof result.display_name === 'string' ? result.display_name : '',
    mode,
    modes: Array.isArray(result.modes) ? result.modes : [],
    ...(typeof result.sync_resolution === 'boolean' ? { syncResolution: result.sync_resolution } : {}),
  };
}

function normalizeVirtualMic(result = {}) {
  const endpointsReady = result.endpoints_ready === true || result.installed === true;
  return {
    platform: typeof result.platform === 'string' ? result.platform : '',
    supported: result.supported === true,
    steamInstalled: result.steam_installed === true,
    driverInfFound: result.driver_inf_found === true,
    endpointsReady,
    renderEndpointReady: result.render_endpoint_ready === true,
    captureEndpointReady: result.capture_endpoint_ready === true,
    driverInfPath: typeof result.driver_inf_path === 'string' ? result.driver_inf_path : '',
    installed: endpointsReady,
    autoTrigger: result.auto_trigger === true,
    ok: result.ok === true || result.status === true,
    requiresElevation: result.requires_elevation === true,
    win32Error: Number.isInteger(result.win32_error) ? result.win32_error : 0,
    error: typeof result.error === 'string' ? result.error : '',
  };
}

function createSunshineClient({ port, username, password, certificate }) {
  if (!Number.isInteger(port) || port < 1 || port > 65535) {
    throw new RangeError('Sunshine 管理端口无效。');
  }
  if (typeof username !== 'string' || !username || username.includes(':')
      || typeof password !== 'string' || !password) {
    throw new TypeError('Sunshine 管理凭据无效。');
  }

  const endpoint = {
    port,
    authorization: `Basic ${Buffer.from(`${username}:${password}`).toString('base64')}`,
    cert: new X509Certificate(certificate),
  };
  const read = path => requestJson(endpoint, { path });
  const write = (path, method, data, timeoutMs) => requestJson(endpoint, { path, method, data, timeoutMs });
  let configWrite = Promise.resolve();
  let legacyPairing = false;
  let hasSessionEndpoint = true;
  let hasDisplayEndpoint = true;
  let hasPermissionsEndpoint = true;
  let hasVirtualDisplayEndpoint = true;
  let hasVirtualMicEndpoint = true;
  let hasRemoteAccessEndpoint = true;

  async function getConfig() {
    const config = await read('/api/config');
    if (config.status !== true && config.status !== 'true') {
      const actual = config.status === undefined ? 'missing' : JSON.stringify(config.status);
      throw new Error(`无法读取 Sunshine 串流设置（status=${actual}）。`);
    }
    return config;
  }

  async function readApps() {
    const result = await read('/api/apps');
    if (!Array.isArray(result.apps) || result.apps.some(app => typeof app?.name !== 'string')) {
      throw new Error('Sunshine 返回了无效的串流应用列表。');
    }
    return result.apps;
  }

  async function currentApplication({index, revision} = {}) {
    if (!Number.isSafeInteger(index) || index < 0 || !validIdentifier(revision, /^[a-f0-9]{64}$/)) {
      throw new TypeError('串流应用标识无效。');
    }
    const app = (await readApps())[index];
    if (!app || applicationRevision(app) !== revision) {
      throw new Error('串流应用列表已变更，请刷新后再试。');
    }
    return app;
  }

  return {
    async ping() {
      const result = await requestJson(endpoint, { path: '/api/configLocale', authorized: false });
      requireSuccess(result, 'Sunshine 管理服务尚未就绪。');
      return true;
    },

    async getSettings() {
      return readSettings(await getConfig());
    },

    async getApplications() {
      return (await readApps()).map((app, index) => ({
        index,
        revision: applicationRevision(app),
        name: app.name,
        ...Object.fromEntries(Object.entries(APP_FIELDS).map(([key, field]) =>
          [key, typeof app[field] === 'string' ? app[field] : ''])),
      }));
    },

    async saveApplication(input) {
      if (typeof input?.name !== 'string' || !input.name.trim() || input.name.includes('\0')) {
        throw new TypeError('请输入串流应用名称。');
      }
      const fields = {};
      for (const [key, field] of Object.entries(APP_FIELDS)) {
        const value = input[key];
        if (typeof value !== 'string' || value.includes('\0')) throw new TypeError('串流应用设置无效。');
        fields[field] = value.trim() ? value : null;
      }
      const previous = input.index === -1 ? {} : await currentApplication(input);
      const result = await write('/api/apps', 'POST', {...previous, ...fields, name: input.name.trim(), index: input.index});
      requireSuccess(result, '无法保存串流应用。');
    },

    async deleteApplication(input) {
      await currentApplication(input);
      const result = await write(`/api/apps/${input.index}`, 'DELETE');
      requireSuccess(result, '无法删除串流应用。');
    },

    async saveSettings(settings, outputId) {
      if (outputId !== undefined && outputId !== '' && !validIdentifier(outputId, DISPLAY_ID)) {
        throw new TypeError('串流显示器标识无效。');
      }
      const writeThisConfig = configWrite.then(async () => {
        const config = mergeSettings(await getConfig(), settings);
        if (outputId === '') delete config.output_name;
        else if (outputId !== undefined) config.output_name = outputId;
        const response = await write('/api/config', 'POST', config);
        requireSuccess(response, '无法保存 Sunshine 串流设置。');
        return readSettings(config);
      });
      configWrite = writeThisConfig.catch(() => {});
      return writeThisConfig;
    },

    async setExternalIp(ip) {
      const cleanIp = String(ip || '').trim();
      const writeThisConfig = configWrite.then(async () => {
        const config = await getConfig();
        const sanitized = Object.fromEntries(
          Object.entries(config).filter(([key]) => !CONFIG_METADATA.has(key))
        );
        if (String(sanitized.external_ip || '').trim() === cleanIp && sanitized.upnp === 'disabled') {
          return { changed: false, externalIp: cleanIp };
        }
        const next = { ...sanitized, external_ip: cleanIp, upnp: 'disabled' };
        const response = await write('/api/config', 'POST', next);
        requireSuccess(response, '无法同步公网 IP 到串流引擎。');
        return { changed: true, externalIp: cleanIp };
      });
      configWrite = writeThisConfig.catch(() => {});
      return writeThisConfig;
    },

    async getDevices() {
      const result = await read('/api/clients/list');
      requireSuccess(result, '无法读取已配对设备。');
      if (!Array.isArray(result.named_certs)) throw new Error('Sunshine 返回了无效的设备列表。');
      return result.named_certs.filter(device => validIdentifier(device?.uuid, DEVICE_UUID))
        .map(device => ({
          id: device.uuid,
          name: typeof device.name === 'string' ? device.name : '',
          enabled: device.enabled !== false,
        }));
    },

    async getSessions() {
      if (!hasSessionEndpoint) return null;
      let result;
      try {
        result = await read('/api/sessions');
      } catch (error) {
        if (!(error instanceof SunshineResponseError) || error.statusCode !== 404) throw error;
        hasSessionEndpoint = false;
        return null;
      }
      requireSuccess(result, '无法读取当前串流会话。');
      if (!Array.isArray(result.sessions)) throw new Error('Sunshine 返回了无效的串流会话列表。');
      return result.sessions.filter(session => validIdentifier(session?.device_id, DEVICE_UUID))
        .map(session => ({
          deviceId: session.device_id,
          name: typeof session.name === 'string' ? session.name : '',
          source: typeof session.source === 'string' ? session.source : null,
        }));
    },

    async getOutput() {
      const config = await getConfig();
      return typeof config.output_name === 'string' ? config.output_name : '';
    },

    async getDisplays() {
      if (!hasDisplayEndpoint) return null;
      let result;
      try {
        result = await read('/api/displays');
      } catch (error) {
        if (!(error instanceof SunshineResponseError) || error.statusCode !== 404) throw error;
        hasDisplayEndpoint = false;
        return null;
      }
      requireSuccess(result, '无法读取引擎显示器列表。');
      if (!Array.isArray(result.displays)) throw new Error('Sunshine 返回了无效的显示器列表。');
      return result.displays;
    },

    async getPairings() {
      let result;
      try {
        result = await read('/api/pin');
      } catch (error) {
        if (error instanceof SunshineResponseError && error.statusCode === 404) {
          legacyPairing = true;
          return null;
        }
        throw error;
      }
      legacyPairing = false;
      if (!Array.isArray(result.pairings)) throw new Error('Sunshine 返回了无效的配对请求列表。');
      return result.pairings.filter(pairing => validIdentifier(pairing?.id, PAIRING_ID))
        .map(pairing => ({
          id: pairing.id,
          name: typeof pairing.name === 'string' ? pairing.name : '',
          address: typeof pairing.address === 'string' ? pairing.address : '',
          expiresInMs: Number.isFinite(pairing.expires_in_ms) ? Math.max(0, Math.round(pairing.expires_in_ms)) : null,
          viaOverlay: pairing.via_overlay === true,
          overlayProvider: typeof pairing.overlay_provider === 'string' ? pairing.overlay_provider : '',
        }));
    },

    async approvePairing({ id, pin, name }) {
      const useLegacy = id === null && legacyPairing;
      if (!useLegacy && !validIdentifier(id, PAIRING_ID)) throw new TypeError('需要选择有效的配对请求。');
      if (!validIdentifier(pin, /^[0-9]{4}$/)) throw new TypeError('PIN 必须是四位数字。');
      if (typeof name !== 'string' || !name.trim() || Buffer.byteLength(name) > 128) {
        throw new TypeError('设备名称必须在 1 到 128 字节之间。');
      }
      const data = { pin, name };
      if (!useLegacy) data.pairing_id = id;
      const result = await write('/api/pin', 'POST', data, PAIR_TIMEOUT_MS);
      requireSuccess(result, '配对未完成。请确认 PIN 或重新发起配对。');
    },

    async cancelPairing(id) {
      if (!validIdentifier(id, PAIRING_ID)) throw new TypeError('需要选择有效的配对请求。');
      const result = await write('/api/pin', 'DELETE', { pairing_id: id });
      requireSuccess(result, '无法取消配对请求。该请求可能已结束。');
    },

    async unpair(id) {
      if (!validIdentifier(id, DEVICE_UUID)) throw new TypeError('设备标识无效。');
      const result = await write('/api/clients/unpair', 'POST', { uuid: id });
      requireSuccess(result, '无法解除设备配对。');
    },

    async getPermissions() {
      if (!hasPermissionsEndpoint) return null;
      let result;
      try {
        result = await read('/api/permissions');
      } catch (error) {
        if (!(error instanceof SunshineResponseError) || error.statusCode !== 404) throw error;
        hasPermissionsEndpoint = false;
        return null;
      }
      if (!Array.isArray(result.permissions)) throw new Error('Sunshine 返回了无效的权限状态列表。');
      return result.permissions
        .filter(item => item && PERMISSION_IDS.has(item.id) && typeof item.status === 'string')
        .map(item => ({
          id: item.id,
          status: item.status,
          required: item.required === true,
          verifiable: item.verifiable !== false,
          requestable: item.requestable !== false,
        }));
    },

    async requestPermission(id) {
      if (typeof id !== 'string' || !PERMISSION_IDS.has(id)) {
        throw new TypeError('权限标识无效。');
      }
      const result = await write('/api/permissions/request', 'POST', { id });
      requireSuccess(result, '无法发起系统权限授权请求。');
    },

    async getVirtualDisplay() {
      if (!hasVirtualDisplayEndpoint) return null;
      let result;
      try {
        result = await read('/api/virtual-display');
      } catch (error) {
        if (!(error instanceof SunshineResponseError) || error.statusCode !== 404) throw error;
        hasVirtualDisplayEndpoint = false;
        return null;
      }
      requireSuccess(result, '无法读取虚拟显示器状态。');
      return normalizeVirtualDisplay(result);
    },

    async setVirtualDisplay(payload) {
      const hasEnabled = payload && payload.enabled !== undefined;
      const hasSyncResolution = payload && payload.syncResolution !== undefined;
      if (!hasEnabled && !hasSyncResolution) {
        throw new TypeError('虚拟显示器开关参数无效。');
      }
      const body = {};
      if (hasEnabled) {
        if (typeof payload.enabled !== 'boolean') {
          throw new TypeError('虚拟显示器开关参数无效。');
        }
        body.enabled = payload.enabled;
        if (payload.enabled && (payload.width !== undefined || payload.height !== undefined || payload.refreshRate !== undefined)) {
          if (!Number.isSafeInteger(payload.width) || payload.width <= 0 ||
              !Number.isSafeInteger(payload.height) || payload.height <= 0 ||
              (payload.refreshRate !== undefined && (!Number.isSafeInteger(payload.refreshRate) || payload.refreshRate <= 0))) {
            throw new TypeError('虚拟显示器模式参数无效。');
          }
          body.width = payload.width;
          body.height = payload.height;
          if (payload.refreshRate !== undefined) body.refreshRate = payload.refreshRate;
        }
      }
      if (hasSyncResolution) {
        if (typeof payload.syncResolution !== 'boolean') {
          throw new TypeError('虚拟显示器分辨率同步参数无效。');
        }
        body.sync_resolution = payload.syncResolution;
      }
      let result;
      try {
        result = await write('/api/virtual-display', 'POST', body);
      } catch (error) {
        if (error instanceof SunshineResponseError && error.statusCode === 409) {
          throw new Error(hasEnabled
            ? (payload.enabled
              ? '请先结束使用虚拟副屏的串流，再更改虚拟显示器设置。'
              : '请先结束使用虚拟副屏的串流，再关闭虚拟显示器。')
            : '当前状态冲突，请稍后重试。');
        }
        throw error;
      }
      requireSuccess(result, '无法更新虚拟显示器设置。');
      return normalizeVirtualDisplay(result);
    },

    async getVirtualMic() {
      if (!hasVirtualMicEndpoint) return null;
      let result;
      try {
        result = await read('/api/virtual-mic');
      } catch (error) {
        if (!(error instanceof SunshineResponseError) || error.statusCode !== 404) throw error;
        hasVirtualMicEndpoint = false;
        return null;
      }
      requireSuccess(result, '无法读取虚拟麦克风状态。');
      return normalizeVirtualMic(result);
    },

    async installVirtualMic() {
      if (!hasVirtualMicEndpoint) return null;
      let result;
      try {
        result = await write('/api/virtual-mic', 'POST', { action: 'install' }, PAIR_TIMEOUT_MS);
      } catch (error) {
        if (!(error instanceof SunshineResponseError) || error.statusCode !== 404) throw error;
        hasVirtualMicEndpoint = false;
        return null;
      }
      if (!result || (result.status !== true && typeof result.ok !== 'boolean')) {
        throw new Error('无法安装虚拟麦克风驱动。');
      }
      return normalizeVirtualMic(result);
    },

    async setRemoteAccess(payload) {
      if (!hasRemoteAccessEndpoint) return null;
      const tailscaleIp = payload?.tailscaleIp ?? '';
      const magicDns = payload?.magicDns ?? '';
      const overlays = Array.isArray(payload?.overlays) ? payload.overlays : undefined;
      if (typeof tailscaleIp !== 'string' || typeof magicDns !== 'string') {
        throw new TypeError('远程访问配置参数无效。');
      }
      const body = overlays ? { tailscaleIp, magicDns, overlays } : { tailscaleIp, magicDns };
      let result;
      try {
        result = await write('/api/remote-access', 'POST', body);
      } catch (error) {
        if (!(error instanceof SunshineResponseError) || error.statusCode !== 404) throw error;
        hasRemoteAccessEndpoint = false;
        return null;
      }
      requireSuccess(result, '无法更新引擎远程访问配置。');
      return {
        tailscaleIp: typeof result.tailscaleIp === 'string' ? result.tailscaleIp : '',
        magicDns: typeof result.magicDns === 'string' ? result.magicDns : '',
        ...(Array.isArray(result.overlays) ? { overlays: result.overlays } : {}),
      };
    },
  };
}

module.exports = { createSunshineClient };
