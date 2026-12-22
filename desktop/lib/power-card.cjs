const https = require('node:https');
const http = require('node:http');
const { execFile } = require('node:child_process');
const { sendWolToDevice } = require('./wol.cjs');

const BEMFA_BASE = 'https://apis.bemfa.com/va';
const COOLDOWN_MS = 5000;

const BEMFA_PRESETS = {
  standard: {
    id: 'standard',
    label: '通用巴法云开机卡（推荐 · on / off）',
    bootCmd: 'on',
    forceOffCmd: 'off'
  },
  pulse: {
    id: 'pulse',
    label: '点动触发固件（boot / forceoff）',
    bootCmd: 'boot',
    forceOffCmd: 'forceoff'
  },
  custom: {
    id: 'custom',
    label: '自刷固件自定义指令',
    bootCmd: 'on',
    forceOffCmd: 'off'
  }
};

const POWER_TOPIC_HINT_RE = /pc|boot|power|wake|switch|host|jarvis|006|电脑|开机|主机/i;

// 5 秒防连点冷却锁：key = `${deviceId}:${action}` -> timestamp
const actionLocks = new Map();

function clearCooldownLocks() {
  actionLocks.clear();
}

function checkCooldown(deviceId, action, now = Date.now()) {
  const key = `${deviceId || 'local'}:${action}`;
  const last = actionLocks.get(key) || 0;
  const elapsed = now - last;
  if (elapsed < COOLDOWN_MS) {
    const retryAfterMs = COOLDOWN_MS - elapsed;
    const sec = Math.max(1, Math.ceil(retryAfterMs / 1000));
    return {
      blocked: true,
      retryAfterMs,
      error: `操作过于频繁，请等待 ${sec} 秒后再试（5 秒防连点保护）`
    };
  }
  actionLocks.set(key, now);
  return { blocked: false, retryAfterMs: 0 };
}

function translateBemfaError(code, fallbackMsg = '') {
  const num = Number(code);
  switch (num) {
    case 0:
      return '';
    case 10002:
      return '指令参数格式有误，请检查主题名称或自定义固件指令是否填写正确。';
    case 40000:
    case 40004:
      return '巴法云私钥无效或未复制完整，请回到巴法云控制台重新完整复制 32 位私钥。';
    case 40001:
      return '巴法云接口请求方式异常，请升级 QLink 到最新版本后重试。';
    case 40002:
      return '账号下找不到该主题，请确认已在巴法云控制台创建主题并完成硬件配网。';
    case 40003:
      return '发送频率过高被云端限流，请等待几秒后再重试。';
    case 40005:
      return '主题名称格式不合法，仅支持字母与数字组合。';
    default:
      if (/invalid|uid|key|auth/i.test(String(fallbackMsg))) {
        return '巴法云私钥校验未通过，请重新完整复制 32 位私钥。';
      }
      return fallbackMsg
        ? `巴法云返回异常：${String(fallbackMsg).slice(0, 80)}`
        : '无法连接巴法云服务，请检查当前网络是否正常。';
  }
}

function diagnosePowerFailure({
  stage = 'unknown',
  cardOnline = null,
  hostOnline = false,
  everOnlineWhileHostOn = false,
  elapsedSec = 0,
  errorCode = null,
  topicCount = null
} = {}) {
  if (errorCode != null && Number(errorCode) !== 0) {
    return {
      code: `bemfa_${errorCode}`,
      title: '私钥或指令参数校验未通过',
      message: translateBemfaError(errorCode)
    };
  }
  if (stage === 'discover' && topicCount === 0) {
    return {
      code: 'no_topics',
      title: '账号下暂未发现任何开机卡主题',
      message: '已连上巴法云但账号下无设备：请确认是否已建主题；若板子灯亮仍为空，可能是商家出厂刷了测试私钥，请重置配网填入自己的私钥。'
    };
  }
  if (cardOnline === false && hostOnline) {
    return {
      code: 'card_wifi_offline',
      title: '开机卡未连上 Wi-Fi',
      message: '电脑开着时板子仍离线，说明板子未连上家中 Wi-Fi：请连 2.4GHz（拆开双频合一）、避免中文/特殊符号密码、热点配网弹出“无网络是否切换”时务必点「保持连接」。'
    };
  }
  if (cardOnline === false && !hostOnline && everOnlineWhileHostOn) {
    return {
      code: 'erp_power_cut',
      title: '主板关机切断了待机供电',
      message: '检测到这台电脑开着时开机卡在线、关机后变离线，说明主板关机切断了 5VSB 待机供电！请进 BIOS 关闭 ErP Ready 并开启待机供电。'
    };
  }
  if (stage === 'boot_timeout' && cardOnline === true && elapsedSec >= 45) {
    return {
      code: 'power_sw_unresponsive',
      title: '指令已送达但主板未开机',
      message: '巴法云已签收且板子在线，但主机超过 50 秒未启动：请检查主板 POWER SW 杜邦线是否松动；光耦款开机卡区分正负极，把杜邦头反插 180° 即可解决。'
    };
  }
  if (cardOnline === false) {
    return {
      code: 'card_offline',
      title: '硬件开机卡当前离线',
      message: '请确认开机卡已接通供电、连上 2.4GHz Wi-Fi，且主板 BIOS 已关闭 ErP Ready（保持关机待机供电）。'
    };
  }
  return null;
}

function defaultHttpJson(urlStr, { method = 'GET', headers = {}, body = null, timeoutMs = 8000 } = {}) {
  return new Promise((resolve, reject) => {
    let parsedUrl;
    try {
      parsedUrl = new URL(urlStr);
    } catch {
      return reject(new Error('无效的请求地址'));
    }
    const mod = parsedUrl.protocol === 'https:' ? https : http;
    const data = body != null ? Buffer.from(typeof body === 'string' ? body : JSON.stringify(body), 'utf8') : null;
    const reqHeaders = {
      'User-Agent': 'QLink/5.0.0',
      ...(data ? { 'Content-Type': 'application/json; charset=utf-8', 'Content-Length': data.length } : {}),
      ...headers
    };
    const req = mod.request(
      {
        hostname: parsedUrl.hostname,
        port: parsedUrl.port || (parsedUrl.protocol === 'https:' ? 443 : 80),
        path: parsedUrl.pathname + parsedUrl.search,
        method,
        headers: reqHeaders,
        timeout: timeoutMs
      },
      (res) => {
        let raw = '';
        res.on('data', (chunk) => { raw += chunk; });
        res.on('end', () => {
          let json = null;
          try { json = raw ? JSON.parse(raw) : {}; } catch {}
          resolve({ status: res.statusCode || 0, raw, json });
        });
      }
    );
    req.on('timeout', () => {
      req.destroy();
      reject(new Error('连接云端超时，请检查网络'));
    });
    req.on('error', (err) => reject(err));
    if (data) req.write(data);
    req.end();
  });
}

function validateBemfaUid(uid) {
  const clean = String(uid || '').trim();
  if (!/^[a-fA-F0-9]{32}$/.test(clean)) {
    return { ok: false, uid: clean, error: '巴法云私钥应为 32 位字母与数字组合，请重新完整复制。' };
  }
  return { ok: true, uid: clean };
}

async function queryBemfaOnline({ uid, topic, protocolType = 1, fetchFn = defaultHttpJson }) {
  const url = `${BEMFA_BASE}/online?uid=${encodeURIComponent(uid)}&topic=${encodeURIComponent(topic)}&type=${encodeURIComponent(protocolType)}`;
  try {
    const res = await fetchFn(url, { method: 'GET', timeoutMs: 6000 });
    const json = res.json || {};
    if (Number(json.code) === 0) {
      return { ok: true, online: Boolean(json.data), code: 0 };
    }
    return {
      ok: false,
      online: false,
      code: json.code,
      error: translateBemfaError(json.code, json.message)
    };
  } catch (err) {
    return { ok: false, online: false, error: `在线状态检测失败：${err.message}` };
  }
}

async function discoverBemfaDevices(rawUid, { fetchFn = defaultHttpJson } = {}) {
  const valid = validateBemfaUid(rawUid);
  if (!valid.ok) {
    return {
      ok: false,
      devices: [],
      error: valid.error,
      diagnostic: diagnosePowerFailure({ errorCode: 40004 })
    };
  }
  const uid = valid.uid;
  const protoList = [
    { type: 1, label: 'MQTT' },
    { type: 3, label: 'TCP' }
  ];

  const settled = await Promise.allSettled(
    protoList.map(async (p) => {
      const url = `${BEMFA_BASE}/alltopic?uid=${encodeURIComponent(uid)}&type=${p.type}`;
      const res = await fetchFn(url, { method: 'GET', timeoutMs: 8000 });
      return { ...p, res };
    })
  );
  const responses = settled.filter((s) => s.status === 'fulfilled').map((s) => s.value);
  if (!responses.length) {
    const firstErr = settled.find((s) => s.status === 'rejected')?.reason;
    return {
      ok: false,
      devices: [],
      error: `无法访问巴法云：${firstErr?.message || '网络请求失败'}`,
      diagnostic: null
    };
  }

  const authFail = responses.find((r) => r.res?.json && Number(r.res.json.code) !== 0);
  const anySuccess = responses.some((r) => r.res?.json && Number(r.res.json.code) === 0);
  if (!anySuccess) {
    const code = authFail?.res?.json?.code ?? 40004;
    return {
      ok: false,
      devices: [],
      code,
      error: translateBemfaError(code, authFail?.res?.json?.message),
      diagnostic: diagnosePowerFailure({ errorCode: code })
    };
  }

  const rawTopics = [];
  const seen = new Set();
  for (const r of responses) {
    const json = r.res?.json;
    if (!json || Number(json.code) !== 0) continue;
    const list = Array.isArray(json.data) ? json.data : [];
    for (const item of list) {
      const topic = String(item?.topic || '').trim();
      if (!topic) continue;
      const key = `${r.type}:${topic}`;
      if (seen.has(key)) continue;
      seen.add(key);
      rawTopics.push({
        topic,
        name: String(item?.name || topic).trim(),
        protocolType: r.type,
        protocolLabel: r.label,
        initialOnline: typeof item?.online === 'boolean' ? item.online : null
      });
    }
  }

  if (!rawTopics.length) {
    const diag = diagnosePowerFailure({ stage: 'discover', topicCount: 0 });
    return {
      ok: true,
      devices: [],
      diagnostic: diag,
      message: diag.message
    };
  }

  const checked = await Promise.all(
    rawTopics.map(async (item) => {
      const st = await queryBemfaOnline({ uid, topic: item.topic, protocolType: item.protocolType, fetchFn });
      const online = st.ok ? st.online : Boolean(item.initialOnline);
      const looksLikePower = POWER_TOPIC_HINT_RE.test(`${item.topic} ${item.name}`);
      return {
        topic: item.topic,
        name: item.name,
        protocolType: item.protocolType,
        protocolLabel: item.protocolLabel,
        online,
        recommended: online || looksLikePower
      };
    })
  );

  checked.sort((a, b) => {
    const onlineDiff = Number(b.online) - Number(a.online);
    if (onlineDiff !== 0) return onlineDiff;
    const recDiff = Number(b.recommended) - Number(a.recommended);
    if (recDiff !== 0) return recDiff;
    return a.topic.localeCompare(b.topic);
  });

  return {
    ok: true,
    devices: checked,
    diagnostic: checked.some((d) => d.online)
      ? null
      : diagnosePowerFailure({ stage: 'discover', cardOnline: false, hostOnline: true })
  };
}

async function verifyBemfaDevice({ uid, topic, protocolType = 1 }, { fetchFn = defaultHttpJson } = {}) {
  const valid = validateBemfaUid(uid);
  if (!valid.ok) {
    return {
      ok: false,
      checks: { auth: false, protocol: false, online: false },
      online: false,
      error: valid.error,
      diagnostic: diagnosePowerFailure({ errorCode: 40004 })
    };
  }
  const cleanTopic = String(topic || '').trim();
  if (!cleanTopic) {
    return {
      ok: false,
      checks: { auth: true, protocol: false, online: false },
      online: false,
      error: '请先选择要绑定的硬件主题'
    };
  }
  const proto = Number(protocolType) === 3 ? 3 : 1;
  const allUrl = `${BEMFA_BASE}/alltopic?uid=${encodeURIComponent(valid.uid)}&type=${proto}`;
  let allRes;
  try {
    allRes = await fetchFn(allUrl, { method: 'GET', timeoutMs: 8000 });
  } catch (err) {
    return {
      ok: false,
      checks: { auth: false, protocol: false, online: false },
      online: false,
      error: `巴法云连通失败：${err.message}`
    };
  }
  const allJson = allRes.json || {};
  if (Number(allJson.code) !== 0) {
    return {
      ok: false,
      checks: { auth: false, protocol: false, online: false },
      online: false,
      error: translateBemfaError(allJson.code, allJson.message),
      diagnostic: diagnosePowerFailure({ errorCode: allJson.code })
    };
  }
  const list = Array.isArray(allJson.data) ? allJson.data : [];
  const topicMatched = list.some((t) => String(t?.topic || '').trim() === cleanTopic);
  const onlineRes = await queryBemfaOnline({ uid: valid.uid, topic: cleanTopic, protocolType: proto, fetchFn });
  const online = Boolean(onlineRes.ok && onlineRes.online);

  return {
    ok: topicMatched,
    checks: {
      auth: true,
      protocol: topicMatched,
      online
    },
    online,
    protocolType: proto,
    protocolLabel: proto === 3 ? 'TCP' : 'MQTT',
    diagnostic: online ? null : diagnosePowerFailure({ cardOnline: false, hostOnline: true }),
    message: topicMatched
      ? (online ? '三项无损验通全部通过（未触碰实体电源键）' : '账号与协议已锁定，等待开机卡连上 Wi-Fi 后自动亮绿')
      : '所选主题不在当前协议下，请重新扫描设备列表'
  };
}

async function sendBemfaMessage({ uid, topic, protocolType = 1, msg }, { fetchFn = defaultHttpJson } = {}) {
  const valid = validateBemfaUid(uid);
  if (!valid.ok) return { ok: false, error: valid.error, code: 40004 };
  const cleanTopic = String(topic || '').trim();
  const cleanMsg = String(msg || '').trim();
  if (!cleanTopic || !cleanMsg) {
    return { ok: false, error: '主题名称或发送指令不能为空', code: 10002 };
  }
  const proto = Number(protocolType) === 3 ? 3 : 1;
  try {
    const res = await fetchFn(`${BEMFA_BASE}/postJsonMsg`, {
      method: 'POST',
      body: {
        uid: valid.uid,
        topic: cleanTopic,
        type: proto,
        msg: cleanMsg
      },
      timeoutMs: 8000
    });
    const json = res.json || {};
    if (Number(json.code) === 0) {
      return { ok: true, code: 0, message: '巴法云已签收硬件指令' };
    }
    return {
      ok: false,
      code: json.code,
      error: translateBemfaError(json.code, json.message),
      diagnostic: diagnosePowerFailure({ errorCode: json.code })
    };
  } catch (err) {
    return { ok: false, error: `发送巴法云指令失败：${err.message}` };
  }
}

async function triggerWebhook({ url, method = 'POST', headers = {}, body = '' }, { fetchFn = defaultHttpJson } = {}) {
  const cleanUrl = String(url || '').trim();
  if (!/^https?:\/\//i.test(cleanUrl)) {
    return { ok: false, error: 'Webhook 地址必须以 http:// 或 https:// 开头' };
  }
  try {
    const res = await fetchFn(cleanUrl, {
      method: String(method || 'POST').toUpperCase(),
      headers: headers && typeof headers === 'object' ? headers : {},
      body: body || undefined,
      timeoutMs: 8000
    });
    const ok = res.status >= 200 && res.status < 300;
    return {
      ok,
      status: res.status,
      message: ok ? `Webhook 触发成功 (HTTP ${res.status})` : `Webhook 返回 HTTP ${res.status}`,
      error: ok ? null : `Webhook 返回 HTTP ${res.status}`
    };
  } catch (err) {
    return { ok: false, error: `Webhook 请求失败：${err.message}` };
  }
}

async function checkPowerCardOnline(powerControl, { hostOnline = false, fetchFn = defaultHttpJson } = {}) {
  if (!powerControl || typeof powerControl !== 'object') {
    return { configured: false, provider: 'none', online: false, diagnostic: null };
  }
  const bemfa = powerControl.bemfa;
  if (bemfa && bemfa.enabled && bemfa.uid && bemfa.topic) {
    const res = await queryBemfaOnline({
      uid: bemfa.uid,
      topic: bemfa.topic,
      protocolType: bemfa.protocolType || 1,
      fetchFn
    });
    const online = Boolean(res.ok && res.online);
    const everOnlineWhileHostOn = Boolean(powerControl.everOnlineWhileHostOn || (hostOnline && online));
    return {
      configured: true,
      provider: 'bemfa',
      online,
      everOnlineWhileHostOn,
      lastCheckedAt: new Date().toISOString(),
      error: res.ok ? null : res.error,
      diagnostic: online
        ? null
        : diagnosePowerFailure({
            cardOnline: false,
            hostOnline,
            everOnlineWhileHostOn,
            errorCode: res.code
          })
    };
  }
  if (powerControl.wol?.enabled && powerControl.wol?.mac) {
    return {
      configured: true,
      provider: 'wol',
      online: true,
      lastCheckedAt: new Date().toISOString(),
      diagnostic: null
    };
  }
  if (powerControl.webhook?.enabled && powerControl.webhook?.bootUrl) {
    return {
      configured: true,
      provider: 'webhook',
      online: true,
      lastCheckedAt: new Date().toISOString(),
      diagnostic: null
    };
  }
  return { configured: false, provider: 'none', online: false, diagnostic: null };
}

function defaultOsExecutor(cmd) {
  return new Promise((resolve) => {
    if (process.platform !== 'win32') {
      return resolve({ ok: false, error: '当前仅支持 Windows 主机电源指令' });
    }
    let args = [];
    if (cmd === 'shutdown') {
      args = ['/s', '/t', '5', '/c', 'QLink 远程关机：5秒后关机（可在终端运行 shutdown /a 取消）'];
    } else if (cmd === 'reboot') {
      args = ['/r', '/t', '5', '/c', 'QLink 远程重启：5秒后重启（可在终端运行 shutdown /a 取消）'];
    } else if (cmd === 'cancel-shutdown') {
      args = ['/a'];
    } else {
      return resolve({ ok: false, error: `不支持的系统指令: ${cmd}` });
    }
    execFile('shutdown.exe', args, { windowsHide: true, timeout: 5000 }, (err) => {
      if (err) return resolve({ ok: false, error: `执行系统电源指令失败：${err.message}` });
      resolve({ ok: true });
    });
  });
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

async function sendHardwareCommand(powerControl, kind, { fetchFn = defaultHttpJson, wolSender = sendWolToDevice } = {}) {
  const bemfa = powerControl?.bemfa;
  const wol = powerControl?.wol;
  const webhook = powerControl?.webhook;
  const primary = powerControl?.primary || (bemfa?.enabled ? 'bemfa' : (wol?.enabled ? 'wol' : (webhook?.enabled ? 'webhook' : 'none')));

  const tryBemfa = async () => {
    if (!bemfa || !bemfa.enabled || !bemfa.uid || !bemfa.topic) {
      return { ok: false, skipped: true, error: '未配置巴法云开机卡' };
    }
    if (kind === 'boot') {
      const onlineRes = await queryBemfaOnline({
        uid: bemfa.uid,
        topic: bemfa.topic,
        protocolType: bemfa.protocolType || 1,
        fetchFn
      });
      if (onlineRes.ok && !onlineRes.online) {
        return {
          ok: false,
          offline: true,
          channel: 'bemfa',
          error: '巴法云硬件开机卡当前离线',
          diagnostic: diagnosePowerFailure({
            cardOnline: false,
            hostOnline: false,
            everOnlineWhileHostOn: Boolean(powerControl?.everOnlineWhileHostOn)
          })
        };
      }
    }
    const preset = BEMFA_PRESETS[bemfa.preset] || BEMFA_PRESETS.standard;
    const msg = kind === 'force-off'
      ? (bemfa.forceOffCmd || preset.forceOffCmd || 'off')
      : (bemfa.bootCmd || preset.bootCmd || 'on');
    const r = await sendBemfaMessage(
      { uid: bemfa.uid, topic: bemfa.topic, protocolType: bemfa.protocolType || 1, msg },
      { fetchFn }
    );
    return { ...r, channel: 'bemfa' };
  };

  const tryWol = async () => {
    if (kind !== 'boot') {
      return { ok: false, skipped: true, error: 'WoL 仅支持开机，不支持强断电' };
    }
    if (!wol || !wol.enabled || !wol.mac) {
      return { ok: false, skipped: true, error: '未配置 WoL 网卡 MAC' };
    }
    const r = await wolSender(wol);
    return { ...r, channel: 'wol' };
  };

  const tryWebhook = async () => {
    if (!webhook || !webhook.enabled) {
      return { ok: false, skipped: true, error: '未配置 Webhook' };
    }
    const url = kind === 'force-off' ? (webhook.forceOffUrl || '') : (webhook.bootUrl || '');
    if (!url) {
      return { ok: false, skipped: true, error: kind === 'force-off' ? '未配置强断电 Webhook 地址' : '未配置开机 Webhook 地址' };
    }
    const r = await triggerWebhook(
      { url, method: webhook.method || 'POST', headers: webhook.headers || {}, body: webhook.body || '' },
      { fetchFn }
    );
    return { ...r, channel: 'webhook' };
  };

  const order = [];
  if (primary === 'bemfa') order.push(tryBemfa, tryWol, tryWebhook);
  else if (primary === 'wol') order.push(tryWol, tryBemfa, tryWebhook);
  else if (primary === 'webhook') order.push(tryWebhook, tryBemfa, tryWol);
  else order.push(tryBemfa, tryWol, tryWebhook);

  let firstAttempt = null;
  for (let i = 0; i < order.length; i += 1) {
    const res = await order[i]();
    if (res.skipped) continue;
    if (!firstAttempt) firstAttempt = res;
    if (res.ok) {
      return {
        ...res,
        fallbackUsed: firstAttempt !== res,
        primaryError: firstAttempt !== res ? firstAttempt.error : null
      };
    }
  }
  return firstAttempt || { ok: false, error: '尚未为该设备配置任何远程开机通道' };
}

async function executePowerAction({
  deviceId = 'local',
  action,
  isHostOnline = false,
  powerControl = null,
  allowForce = false,
  forceRebootWaitSec = 8,
  skipCooldown = false,
  onStage = null,
  osExecutor = defaultOsExecutor,
  wolSender = sendWolToDevice,
  fetchFn = defaultHttpJson
} = {}) {
  const act = String(action || '').trim().toLowerCase();
  const validActions = ['boot', 'wake', 'shutdown', 'reboot', 'cancel-shutdown', 'force-off', 'force-reboot'];
  if (!validActions.includes(act)) {
    return { ok: false, error: `不支持的电源操作：${act}` };
  }

  // 1. 在线防误触拦截：电脑运行中严禁下发硬件短按开机（避免直接把干活的电脑按关机！）
  if ((act === 'boot' || act === 'wake') && isHostOnline) {
    return {
      ok: false,
      blocked: true,
      reason: 'host_online',
      error: '电脑当前在线运行中，已自动拦截硬件开机指令以防误关机。'
    };
  }

  // 2. 危险强断电/强重启必须携带明确二次确认标志
  if ((act === 'force-off' || act === 'force-reboot') && !allowForce) {
    return {
      ok: false,
      blocked: true,
      reason: 'confirm_required',
      error: '强制断电/强重启属于高危操作，请长按 2 秒确认后再执行。'
    };
  }

  // 3. 5 秒防连点保护（cancel-shutdown 除外）
  if (!skipCooldown && act !== 'cancel-shutdown') {
    const lock = checkCooldown(deviceId, act);
    if (lock.blocked) {
      return { ok: false, cooldown: true, retryAfterMs: lock.retryAfterMs, error: lock.error };
    }
  }

  // 4. OS 安全关机 / 重启 / 取消
  if (act === 'shutdown' || act === 'reboot' || act === 'cancel-shutdown') {
    if ((act === 'shutdown' || act === 'reboot') && !isHostOnline) {
      return { ok: false, error: '目标电脑当前已离线，无法下发系统安全电源指令。' };
    }
    const r = await osExecutor(act);
    if (!r.ok) return r;
    const msgMap = {
      shutdown: '已发送系统安全关机指令（5 秒后执行，桌面可取消）',
      reboot: '已发送系统安全重启指令（5 秒后执行）',
      'cancel-shutdown': '已取消计划中的关机/重启任务'
    };
    return { ok: true, action: act, channel: 'os', message: msgMap[act] };
  }

  // 5. 正常远程开机（支持主备自动切换）
  if (act === 'boot' || act === 'wake') {
    if (onStage) onStage({ stage: 'sending', message: '正在下发远程开机指令...' });
    const r = await sendHardwareCommand(powerControl, 'boot', { fetchFn, wolSender });
    if (r.ok && onStage) {
      onStage({ stage: 'sent', channel: r.channel, message: r.message || '开机指令已签收' });
    }
    return { ...r, action: 'boot' };
  }

  // 6. 应急强制断电
  if (act === 'force-off') {
    const r = await sendHardwareCommand(powerControl, 'force-off', { fetchFn, wolSender });
    return {
      ...r,
      action: 'force-off',
      message: r.ok ? '已下发硬件强制断电指令' : r.error
    };
  }

  // 7. 两段式「死机一键强重启」：强断电 -> 倒计时等 8 秒放完电容 -> 自动补发短按开机
  if (act === 'force-reboot') {
    const stages = [];
    if (onStage) onStage({ stage: 'force_off', message: '第 1 步：正在发送强制断电指令...' });
    const offRes = await sendHardwareCommand(powerControl, 'force-off', { fetchFn, wolSender });
    if (!offRes.ok) {
      return {
        ok: false,
        action: 'force-reboot',
        stages,
        error: `强断电阶段失败：${offRes.error}`
      };
    }
    stages.push('force_off_sent');

    const parsedWait = forceRebootWaitSec == null || forceRebootWaitSec === '' ? 8 : Number(forceRebootWaitSec);
    const waitSec = Number.isFinite(parsedWait) ? Math.max(0, Math.min(20, parsedWait)) : 8;
    for (let rem = waitSec; rem > 0; rem -= 1) {
      if (onStage) {
        onStage({ stage: 'waiting', remainingSec: rem, message: `第 2 步：等待主板电容放电（剩余 ${rem} 秒）...` });
      }
      await sleep(1000);
    }
    stages.push('waited');

    if (onStage) onStage({ stage: 'booting', message: '第 3 步：正在自动补发短按开机指令...' });
    const bootRes = await sendHardwareCommand(powerControl, 'boot', { fetchFn, wolSender });
    if (!bootRes.ok) {
      return {
        ok: false,
        action: 'force-reboot',
        stages,
        error: `已完成强断电，但自动补发开机失败：${bootRes.error}`
      };
    }
    stages.push('boot_sent');
    if (onStage) onStage({ stage: 'done', message: '已完成强断电并补发开机，正在等待主机上线...' });
    return {
      ok: true,
      action: 'force-reboot',
      channel: bootRes.channel,
      stages,
      message: '已完成两段式强重启（强断电 → 电容放电 → 自动补发开机），正在等待主机上线。'
    };
  }

  return { ok: false, error: '未知操作' };
}

module.exports = {
  BEMFA_PRESETS,
  COOLDOWN_MS,
  clearCooldownLocks,
  validateBemfaUid,
  translateBemfaError,
  diagnosePowerFailure,
  discoverBemfaDevices,
  verifyBemfaDevice,
  sendBemfaMessage,
  triggerWebhook,
  checkPowerCardOnline,
  executePowerAction
};
