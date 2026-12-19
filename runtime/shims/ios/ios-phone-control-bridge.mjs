/**
 * GrassBag iOS Phone Control Bridge (OpenMinis 3-Layer Architecture):
 *   Layer 1: OpenMinis/iCTRL & WDA JSON-RPC 2.0 HTTP Client (default http://127.0.0.1:8200/rpc)
 *   Layer 2: Direct Zero-Config Native iOS Bridges (via IosRuntimeController /v1/phone-control)
 *   Layer 3: iOS Shortcuts (`shortcuts://run-shortcut`) with strict URL encoding & anti-injection
 *
 * Fail-closed SafetyGate aligned with GrassBag Android SafetyGate guards every mutating action.
 */
import http from 'node:http';
import https from 'node:https';
import { URL } from 'node:url';

export const DEFAULT_ICTRL_BASE_URL = 'http://127.0.0.1:8200';
export const DEFAULT_ICTRL_RPC_PATH = '/rpc';
export const DEFAULT_ICTRL_TIMEOUT_MS = 15_000;
export const DEFAULT_ICTRL_MAX_RESPONSE_BYTES = 16 * 1024 * 1024;
export const MAX_SHORTCUT_NAME_LENGTH = 200;
export const MAX_SHORTCUT_INPUT_LENGTH = 8192;

export const ICTRL_NOT_RUNNING_GUIDANCE =
  '未检测到本机 iCTRL 服务（默认 http://127.0.0.1:8200）。' +
  '请先通过 Xcode/SideStore 启动 OpenMinis iCTRL XCUITest Runner 并完成配对握手；' +
  '无需跨应用点击时，仍可直接使用零配置原生能力（快捷指令、Deep Link、剪贴板、日历与提醒）。';

export const ICTRL_PAIRING_GUIDANCE =
  'iCTRL 服务已响应，但配对令牌未通过校验。请在 iCTRL 页面复制最新配对 Token 后重试握手。';

export const DANGEROUS_URL_SCHEMES = new Set([
  'javascript',
  'file',
  'data',
  'vbscript',
  'blob',
  'about',
  'itms-services',
  'ftp',
  'sftp',
  'ssh',
  'telnet',
  'ldap',
  'jar',
  'chrome',
  'edge',
]);

export const DEFAULT_ALLOWED_URL_SCHEMES = new Set([
  'https',
  'http',
  'shortcuts',
  'maps',
  'calshow',
  'mobilenotes',
  'x-apple-reminderkit',
  'weixin',
  'mqq',
  'bilibili',
  'zhihu',
  'amapuri',
  'iosamap',
  'baidumap',
]);

export const HARD_BLOCKED_BUNDLE_IDS = new Set([
  'com.apple.passbook',
  'com.apple.preferences',
  'com.alipay.iphoneclient',
  'com.unionpay.chsp',
  'com.icbc.iphoneclient',
  'com.cmbchina.mpb',
  'com.ccb.ccbmobilebank',
  'com.boc.bocmbci',
  'com.abchina.ebank',
  'com.bankcomm.maidanba',
  'com.pingan.paces.ccms',
  'com.paypal.ppclient',
]);

const HARD_BLOCKED_BUNDLE_PATTERNS = [
  'mobilebank',
  'ebank',
  'unionpay',
  'wallet',
  'alipay',
];

export const HIGH_RISK_BUNDLE_IDS = new Set([
  'com.tencent.xin',
  'com.tencent.mqq',
  'com.apple.mobilesms',
  'ph.telegra.telegraph',
  'net.whatsapp.whatsapp',
  'com.atebits.tweetie2',
]);

const HIGH_RISK_KEYWORD_PATTERNS = [
  /(支付|付款|转账|提现|下单|立即购买|确认购买|充值|免密|刷脸支付)/,
  /(密码|验证码|口令|交易密码|支付密码|动态码)/,
  /(删除|清空|卸载|注销账号|永久删除|抹掉)/,
  /(发送消息|立即发送|群发|发给|发送邮件|发短信)/,
  /\b(pay|payment|transfer|wire|checkout|purchase|password|passcode|otp|2fa|delete|erase|uninstall|reset\s+all|send\s+message|send\s+sms)\b/i,
];

const CONTROL_CHARS_RE = /[\x00-\x1F\x7F]/;
const PAYLOAD_CONTROL_CHARS_RE = /[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/;
const VALID_SCHEME_RE = /^[a-zA-Z][a-zA-Z0-9+\-.]*$/;
const VALID_BUNDLE_ID_RE = /^[a-z0-9][a-z0-9._-]{1,127}$/;
const VALID_BUTTONS = new Set(['home', 'volume_up', 'volume_down', 'lock', 'siri']);

function round1(v) {
  return Math.round(v * 10) / 10;
}

function clamp(v, min, max) {
  if (!Number.isFinite(v)) return min;
  return Math.min(max, Math.max(min, v));
}

function matchHighRiskKeyword(input) {
  if (typeof input !== 'string' || !input.trim()) return null;
  for (const re of HIGH_RISK_KEYWORD_PATTERNS) {
    const m = input.match(re);
    if (m) return m[0];
  }
  return null;
}

/**
 * Strictly encodes an iOS Shortcuts URL (`shortcuts://run-shortcut?name=...`).
 * Prevents query injection, control-char smuggling, and scheme confusion.
 */
export function buildShortcutUrl(name, inputText = '') {
  if (typeof name !== 'string') {
    throw new TypeError('快捷指令名称必须是字符串');
  }
  const trimmedName = name.trim();
  if (!trimmedName) {
    throw new Error('快捷指令名称不能为空');
  }
  if (trimmedName.length > MAX_SHORTCUT_NAME_LENGTH) {
    throw new Error(`快捷指令名称长度不能超过 ${MAX_SHORTCUT_NAME_LENGTH} 个字符`);
  }
  if (CONTROL_CHARS_RE.test(trimmedName)) {
    throw new Error('快捷指令名称包含非法控制字符');
  }
  if (trimmedName.includes('://')) {
    throw new Error('快捷指令名称不允许包含 URL 协议前缀');
  }

  const encodedName = encodeURIComponent(trimmedName);
  if (inputText === null || inputText === undefined || inputText === '') {
    return `shortcuts://run-shortcut?name=${encodedName}`;
  }
  const payload = String(inputText);
  if (payload.length > MAX_SHORTCUT_INPUT_LENGTH) {
    throw new Error(`快捷指令输入文本长度不能超过 ${MAX_SHORTCUT_INPUT_LENGTH} 个字符`);
  }
  if (PAYLOAD_CONTROL_CHARS_RE.test(payload)) {
    throw new Error('快捷指令输入包含非法控制字符');
  }
  return `shortcuts://run-shortcut?name=${encodedName}&input=text&text=${encodeURIComponent(payload)}`;
}

/**
 * Normalizes iOS display metrics and converts normalized [0..1] or physical px
 * coordinates into clamped logical points for iCTRL/WDA gestures.
 */
export function normalizeIosPoint({
  x,
  y,
  metrics = null,
  normalized = false,
  physical = false,
}) {
  if (!metrics || typeof metrics !== 'object') {
    return { x: Number(x) || 0, y: Number(y) || 0 };
  }
  const rawW = Number(metrics.logicalWidth ?? metrics.width ?? 390);
  const rawH = Number(metrics.logicalHeight ?? metrics.height ?? 844);
  const scale = Number(metrics.scale ?? metrics.pixelRatio ?? 3);
  const effectiveScale = Number.isFinite(scale) && scale > 0 ? scale : 1;
  const orientation = String(metrics.orientation ?? 'portrait').toLowerCase();
  const isLandscape = orientation === 'landscapeleft' ||
    orientation === 'landscape_left' ||
    orientation === 'landscaperight' ||
    orientation === 'landscape_right';

  let width = Number.isFinite(rawW) && rawW > 0 ? rawW : 390;
  let height = Number.isFinite(rawH) && rawH > 0 ? rawH : 844;
  if (isLandscape && width < height) {
    [width, height] = [height, width];
  } else if (!isLandscape && orientation !== 'unknown' && width > height) {
    [width, height] = [height, width];
  }

  if (normalized) {
    return {
      x: round1(clamp(Number(x), 0, 1) * width),
      y: round1(clamp(Number(y), 0, 1) * height),
    };
  }
  if (physical) {
    return {
      x: round1(clamp(Number(x) / effectiveScale, 0, width)),
      y: round1(clamp(Number(y) / effectiveScale, 0, height)),
    };
  }
  return {
    x: round1(clamp(Number(x), 0, width)),
    y: round1(clamp(Number(y), 0, height)),
  };
}

/**
 * Fail-closed SafetyGate for iOS phone control.
 */
export function createIosPhoneSafetyGate({
  onConfirmHighRisk = null,
  allowedUrlSchemes = DEFAULT_ALLOWED_URL_SCHEMES,
  extraBlockedBundleIds = [],
  maxAuditEntries = 200,
} = {}) {
  const allowedSchemes = new Set(Array.from(allowedUrlSchemes, (s) => String(s).trim().toLowerCase()));
  const extraBlocked = new Set(Array.from(extraBlockedBundleIds, (s) => String(s).trim().toLowerCase()));
  const auditLog = [];

  function record(decision) {
    const entry = { ...decision, timestamp: new Date().toISOString() };
    auditLog.push(entry);
    if (auditLog.length > maxAuditEntries) {
      auditLog.splice(0, auditLog.length - maxAuditEntries);
    }
    return entry;
  }

  function evaluateUrl(rawUrl, actionType = 'open_url') {
    const trimmed = typeof rawUrl === 'string' ? rawUrl.trim() : '';
    if (!trimmed) {
      return record({
        action: 'block',
        code: 'empty_url',
        reason: 'URL 不能为空',
        actionType,
        target: String(rawUrl ?? ''),
        matchedRule: 'url.non_empty',
      });
    }
    if (CONTROL_CHARS_RE.test(trimmed)) {
      return record({
        action: 'block',
        code: 'url_control_chars',
        reason: 'URL 包含非法控制字符，已拦截',
        actionType,
        target: trimmed,
        matchedRule: 'url.control_chars',
      });
    }
    const colonIdx = trimmed.indexOf(':');
    if (colonIdx <= 0) {
      return record({
        action: 'block',
        code: 'invalid_url_scheme',
        reason: 'URL 缺少合法协议头，已拦截',
        actionType,
        target: trimmed,
        matchedRule: 'url.scheme_syntax',
      });
    }
    const scheme = trimmed.slice(0, colonIdx).toLowerCase();
    if (!VALID_SCHEME_RE.test(scheme)) {
      return record({
        action: 'block',
        code: 'invalid_url_scheme',
        reason: 'URL 协议格式不合法，已拦截',
        actionType,
        target: trimmed,
        matchedRule: 'url.scheme_syntax',
      });
    }
    if (DANGEROUS_URL_SCHEMES.has(scheme)) {
      return record({
        action: 'block',
        code: 'dangerous_url_scheme',
        reason: `安全护栏已拦截危险协议：${scheme}:`,
        actionType,
        target: trimmed,
        matchedRule: `url.dangerous_scheme:${scheme}`,
      });
    }
    if (scheme === 'tel' || scheme === 'sms' || scheme === 'mailto' || scheme === 'facetime') {
      return record({
        action: 'requireConfirm',
        code: 'sensitive_comm_scheme',
        reason: `唤起通信协议 ${scheme}: 需要人工确认`,
        actionType,
        target: trimmed,
        matchedRule: `url.comm_scheme:${scheme}`,
      });
    }
    if (!allowedSchemes.has(scheme)) {
      return record({
        action: 'block',
        code: 'unlisted_url_scheme',
        reason: `未在安全白名单中的 URL 协议：${scheme}:`,
        actionType,
        target: trimmed,
        matchedRule: `url.scheme_allowlist:${scheme}`,
      });
    }

    let parsed;
    try {
      parsed = new URL(trimmed);
    } catch {
      return record({
        action: 'block',
        code: 'malformed_url',
        reason: 'URL 格式无效，已拦截',
        actionType,
        target: trimmed,
        matchedRule: 'url.parse',
      });
    }

    if ((scheme === 'http' || scheme === 'https') && !parsed.hostname) {
      return record({
        action: 'block',
        code: 'missing_http_host',
        reason: 'HTTP(S) 链接缺少主机名，已拦截',
        actionType,
        target: trimmed,
        matchedRule: 'url.http_host',
      });
    }

    if (scheme === 'shortcuts') {
      const scName = parsed.searchParams.get('name')?.trim() ?? '';
      if (parsed.hostname.toLowerCase() !== 'run-shortcut' || !scName) {
        return record({
          action: 'block',
          code: 'invalid_shortcut_url',
          reason: '仅允许标准 shortcuts://run-shortcut?name=... 格式',
          actionType,
          target: trimmed,
          matchedRule: 'url.shortcut_format',
        });
      }
    }

    const keyword = matchHighRiskKeyword(trimmed);
    if (keyword) {
      return record({
        action: 'requireConfirm',
        code: 'high_risk_url_keyword',
        reason: `链接包含高风险关键词（${keyword}），需要人工确认`,
        actionType,
        target: trimmed,
        matchedRule: `keyword:${keyword}`,
      });
    }

    return record({
      action: 'allow',
      code: 'ok',
      reason: '安全校验通过',
      actionType,
      target: trimmed,
      matchedRule: 'url.allow',
    });
  }

  function evaluateBundleId(bundleId, actionType = 'launch_app') {
    const normalized = typeof bundleId === 'string' ? bundleId.trim().toLowerCase() : '';
    if (!normalized) {
      return record({
        action: 'block',
        code: 'empty_bundle_id',
        reason: 'Bundle ID 不能为空',
        actionType,
        target: String(bundleId ?? ''),
        matchedRule: 'bundle.non_empty',
      });
    }
    if (!VALID_BUNDLE_ID_RE.test(normalized)) {
      return record({
        action: 'block',
        code: 'invalid_bundle_id',
        reason: `Bundle ID 格式不合法：${bundleId}`,
        actionType,
        target: String(bundleId),
        matchedRule: 'bundle.syntax',
      });
    }
    if (
      HARD_BLOCKED_BUNDLE_IDS.has(normalized) ||
      extraBlocked.has(normalized) ||
      HARD_BLOCKED_BUNDLE_PATTERNS.some((p) => normalized.includes(p))
    ) {
      return record({
        action: 'block',
        code: 'protected_bundle_id',
        reason: `安全护栏禁止自动操控金融、支付或系统设置应用：${bundleId}`,
        actionType,
        target: String(bundleId),
        matchedRule: `bundle.hard_block:${normalized}`,
      });
    }
    if (HIGH_RISK_BUNDLE_IDS.has(normalized)) {
      return record({
        action: 'requireConfirm',
        code: 'high_risk_bundle_id',
        reason: `操控通讯/社交应用（${bundleId}）需要人工确认`,
        actionType,
        target: String(bundleId),
        matchedRule: `bundle.high_risk:${normalized}`,
      });
    }
    return record({
      action: 'allow',
      code: 'ok',
      reason: '安全校验通过',
      actionType,
      target: String(bundleId),
      matchedRule: 'bundle.allow',
    });
  }

  function evaluateInteraction({ actionType, text = '', elementLabel = '', bundleId = '' }) {
    if (bundleId && String(bundleId).trim()) {
      const b = evaluateBundleId(bundleId, actionType);
      if (b.action !== 'allow') return b;
    }
    const combined = [elementLabel, text]
      .filter((s) => typeof s === 'string' && s.trim().length > 0)
      .map((s) => s.trim())
      .join(' ');
    const keyword = matchHighRiskKeyword(combined);
    if (keyword) {
      return record({
        action: 'requireConfirm',
        code: 'high_risk_keyword',
        reason: `检测到高风险操作关键词「${keyword}」，需人工确认后才能继续`,
        actionType,
        target: combined.slice(0, 80),
        matchedRule: `keyword:${keyword}`,
      });
    }
    return record({
      action: 'allow',
      code: 'ok',
      reason: '安全校验通过',
      actionType,
      target: combined.slice(0, 80),
      matchedRule: 'interaction.allow',
    });
  }

  async function enforce(decision) {
    if (decision.action === 'allow' || decision.action === 'block') {
      return decision;
    }
    if (typeof onConfirmHighRisk !== 'function') {
      return record({
        action: 'block',
        code: 'confirmation_unavailable',
        reason: `${decision.reason}（未配置人工确认通道，已按 fail-closed 原则自动拦截）`,
        actionType: decision.actionType,
        target: decision.target,
        matchedRule: `${decision.matchedRule}:fail_closed`,
      });
    }
    try {
      const approved = Boolean(await onConfirmHighRisk(decision));
      if (approved) {
        return record({
          action: 'allow',
          code: 'confirmed_by_user',
          reason: '已获人工确认放行',
          actionType: decision.actionType,
          target: decision.target,
          matchedRule: `${decision.matchedRule}:confirmed`,
        });
      }
      return record({
        action: 'block',
        code: 'user_rejected',
        reason: `用户已拒绝高风险操作：${decision.reason}`,
        actionType: decision.actionType,
        target: decision.target,
        matchedRule: `${decision.matchedRule}:rejected`,
      });
    } catch {
      return record({
        action: 'block',
        code: 'confirmation_error',
        reason: '高风险确认回调异常，已按 fail-closed 原则拦截',
        actionType: decision.actionType,
        target: decision.target,
        matchedRule: `${decision.matchedRule}:confirm_error`,
      });
    }
  }

  return {
    evaluateUrl,
    evaluateBundleId,
    evaluateInteraction,
    enforce,
    getAuditLog: () => auditLog.slice(),
  };
}

function postJsonHttp(
  urlObj,
  bodyObj,
  {
    headers = {},
    timeoutMs = DEFAULT_ICTRL_TIMEOUT_MS,
    maxResponseBytes = DEFAULT_ICTRL_MAX_RESPONSE_BYTES,
  } = {},
) {
  const payload = Buffer.from(JSON.stringify(bodyObj), 'utf8');
  const transport = urlObj.protocol === 'https:' ? https : http;
  const effectiveTimeoutMs =
    Number.isFinite(timeoutMs) && timeoutMs > 0 ? timeoutMs : DEFAULT_ICTRL_TIMEOUT_MS;
  const effectiveMaxBytes =
    Number.isFinite(maxResponseBytes) && maxResponseBytes > 0
      ? Math.floor(maxResponseBytes)
      : DEFAULT_ICTRL_MAX_RESPONSE_BYTES;

  return new Promise((resolve, reject) => {
    let settled = false;
    let totalTimer = null;

    const cleanup = () => {
      if (totalTimer !== null) {
        clearTimeout(totalTimer);
        totalTimer = null;
      }
    };

    const finishResolve = (value) => {
      if (settled) return;
      settled = true;
      cleanup();
      resolve(value);
    };

    const finishReject = (err) => {
      if (settled) return;
      settled = true;
      cleanup();
      reject(err);
    };

    const req = transport.request(
      {
        protocol: urlObj.protocol,
        hostname: urlObj.hostname,
        port: urlObj.port || (urlObj.protocol === 'https:' ? 443 : 80),
        path: `${urlObj.pathname}${urlObj.search}`,
        method: 'POST',
        timeout: effectiveTimeoutMs,
        headers: {
          'content-type': 'application/json; charset=utf-8',
          accept: 'application/json',
          'content-length': payload.length,
          ...headers,
        },
      },
      (res) => {
        const statusCode = res.statusCode || 500;

        res.on('error', (err) => {
          finishReject(err);
          req.destroy();
        });

        res.on('close', () => {
          if (!settled && !res.complete) {
            const err = new Error('Response stream closed before completion');
            err.code = 'ECONNRESET';
            finishReject(err);
            req.destroy();
          }
        });

        // Never buffer 3xx redirect bodies: discard immediately for fail-closed handling.
        if (statusCode >= 300 && statusCode < 400) {
          const rawLocation = res.headers?.location;
          const location = Array.isArray(rawLocation)
            ? String(rawLocation[0] || '')
            : String(rawLocation || '');
          finishResolve({
            statusCode,
            text: '',
            location,
          });
          res.resume();
          req.destroy();
          return;
        }

        // Content-Length pre-check before buffering any body chunks.
        const rawContentLength = res.headers?.['content-length'];
        const contentLengthStr = Array.isArray(rawContentLength)
          ? rawContentLength[0]
          : rawContentLength;
        if (contentLengthStr !== undefined) {
          const declaredBytes = Number.parseInt(String(contentLengthStr).trim(), 10);
          if (Number.isFinite(declaredBytes) && declaredBytes > effectiveMaxBytes) {
            const err = new Error(
              `Response content-length ${declaredBytes} exceeds limit of ${effectiveMaxBytes} bytes`,
            );
            err.code = 'ERESPONSE_TOO_LARGE';
            err.limitBytes = effectiveMaxBytes;
            err.observedBytes = declaredBytes;
            err.httpStatus = statusCode;
            finishReject(err);
            res.resume();
            req.destroy();
            return;
          }
        }

        const chunks = [];
        let totalBytes = 0;

        res.on('data', (chunk) => {
          if (settled) return;
          const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
          totalBytes += buf.length;
          if (totalBytes > effectiveMaxBytes) {
            const err = new Error(
              `Response body exceeded limit of ${effectiveMaxBytes} bytes`,
            );
            err.code = 'ERESPONSE_TOO_LARGE';
            err.limitBytes = effectiveMaxBytes;
            err.observedBytes = totalBytes;
            err.httpStatus = statusCode;
            finishReject(err);
            res.resume();
            req.destroy();
            return;
          }
          chunks.push(buf);
        });

        res.on('end', () => {
          if (settled) return;
          if (!res.complete) {
            const err = new Error('Response stream ended before completion');
            err.code = 'ECONNRESET';
            finishReject(err);
            return;
          }
          finishResolve({
            statusCode,
            text: Buffer.concat(chunks, totalBytes).toString('utf8'),
          });
        });
      },
    );

    totalTimer = setTimeout(() => {
      const err = new Error(`Request exceeded total timeout of ${effectiveTimeoutMs}ms`);
      err.code = 'ETIMEDOUT';
      finishReject(err);
      req.destroy();
    }, effectiveTimeoutMs);

    req.on('timeout', () => {
      const err = new Error(`Request timed out after ${effectiveTimeoutMs}ms`);
      err.code = 'ETIMEDOUT';
      finishReject(err);
      req.destroy();
    });
    req.on('error', (err) => {
      finishReject(err);
    });
    req.end(payload);
  });
}

/**
 * OpenMinis/iCTRL JSON-RPC 2.0 HTTP Client (default http://127.0.0.1:8200/rpc).
 */
export function createIosIctrlClient({
  baseUrl = DEFAULT_ICTRL_BASE_URL,
  rpcPath = DEFAULT_ICTRL_RPC_PATH,
  pairingToken = '',
  timeoutMs = DEFAULT_ICTRL_TIMEOUT_MS,
  maxResponseBytes = DEFAULT_ICTRL_MAX_RESPONSE_BYTES,
  allowNonLoopback = false,
  safetyGate = createIosPhoneSafetyGate(),
} = {}) {
  let nextId = 1;

  function resolveEndpoint() {
    let parsed;
    try {
      parsed = new URL(baseUrl);
    } catch {
      return null;
    }
    if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') return null;
    const host = parsed.hostname.toLowerCase();
    const isLoopback = host === '127.0.0.1' || host === 'localhost' || host === '::1' || host === '[::1]';
    if (!isLoopback && !allowNonLoopback) return null;
    parsed.pathname = rpcPath.startsWith('/') ? rpcPath : `/${rpcPath}`;
    parsed.search = '';
    parsed.hash = '';
    return parsed;
  }

  async function callRpc(method, params = {}) {
    const endpoint = resolveEndpoint();
    if (!endpoint) {
      return {
        ok: false,
        errorCode: 'invalid_endpoint',
        errorMessage: `iCTRL 地址不合法或非本机回环地址：${baseUrl}`,
        guidance: '请使用本机回环地址（如 http://127.0.0.1:8200），或显式开启 allowNonLoopback。',
      };
    }

    const id = `gb-ictrl-${nextId++}`;
    const headers = {};
    const token = String(pairingToken || '').trim();
    if (token) {
      headers.authorization = `Bearer ${token}`;
      headers['x-ictrl-token'] = token;
    }

    const effectiveMaxBytes =
      Number.isFinite(maxResponseBytes) && maxResponseBytes > 0
        ? Math.floor(maxResponseBytes)
        : DEFAULT_ICTRL_MAX_RESPONSE_BYTES;

    try {
      const res = await postJsonHttp(
        endpoint,
        { jsonrpc: '2.0', id, method, params },
        { headers, timeoutMs, maxResponseBytes: effectiveMaxBytes },
      );

      if (res.statusCode >= 300 && res.statusCode < 400) {
        const location = String(res.location || '').trim();
        return {
          ok: false,
          errorCode: 'ictrl_redirect_blocked',
          errorMessage: location
            ? `iCTRL 返回了重定向响应（HTTP ${res.statusCode} -> ${location}），已按 fail-closed 原则拦截`
            : `iCTRL 返回了重定向响应（HTTP ${res.statusCode}），已按 fail-closed 原则拦截`,
          guidance: '为防止绕过回环隔离或泄漏配对令牌，客户端禁止自动跟随 HTTP 重定向，请核查 iCTRL 服务地址。',
          httpStatus: res.statusCode,
          rpcId: id,
        };
      }
      if (res.statusCode === 401 || res.statusCode === 403) {
        return {
          ok: false,
          errorCode: 'pairing_unauthorized',
          errorMessage: `iCTRL 配对校验失败（HTTP ${res.statusCode}）`,
          guidance: ICTRL_PAIRING_GUIDANCE,
          httpStatus: res.statusCode,
          rpcId: id,
        };
      }
      if (res.statusCode < 200 || res.statusCode >= 300) {
        return {
          ok: false,
          errorCode: 'http_error',
          errorMessage: `iCTRL 返回 HTTP ${res.statusCode}`,
          guidance: res.text || ICTRL_NOT_RUNNING_GUIDANCE,
          httpStatus: res.statusCode,
          rpcId: id,
        };
      }

      const decoded = res.text.trim() ? JSON.parse(res.text) : {};
      if (!decoded || typeof decoded !== 'object' || Array.isArray(decoded)) {
        return {
          ok: false,
          errorCode: 'invalid_jsonrpc_response',
          errorMessage: 'iCTRL 响应不是合法的 JSON-RPC 2.0 对象',
          httpStatus: res.statusCode,
          rpcId: id,
        };
      }
      if (decoded.error) {
        const code = String(decoded.error.code ?? 'rpc_error');
        const message = String(decoded.error.message ?? decoded.error);
        const isAuth =
          code === '-32001' ||
          code === '401' ||
          /pair|unauth|token/i.test(message);
        return {
          ok: false,
          errorCode: isAuth ? 'pairing_unauthorized' : `rpc_error_${code}`,
          errorMessage: message,
          guidance: isAuth ? ICTRL_PAIRING_GUIDANCE : '',
          httpStatus: res.statusCode,
          rpcId: id,
        };
      }

      return {
        ok: true,
        data: 'result' in decoded ? decoded.result : decoded,
        httpStatus: res.statusCode,
        rpcId: id,
      };
    } catch (err) {
      const code = err?.code || '';
      if (code === 'ERESPONSE_TOO_LARGE') {
        const limit = Number.isFinite(err?.limitBytes) ? err.limitBytes : effectiveMaxBytes;
        return {
          ok: false,
          errorCode: 'response_too_large',
          errorMessage: `iCTRL 响应体超过安全上限（${limit} 字节），已中止读取`,
          guidance: '请检查 iCTRL 返回数据是否异常过大（如未压缩截图或异常响应流）。',
          ...(Number.isInteger(err?.httpStatus) ? { httpStatus: err.httpStatus } : {}),
          rpcId: id,
        };
      }
      if (code === 'ETIMEDOUT') {
        return {
          ok: false,
          errorCode: 'ictrl_timeout',
          errorMessage: `连接 iCTRL 服务超时（${timeoutMs}ms）`,
          guidance: ICTRL_NOT_RUNNING_GUIDANCE,
          rpcId: id,
        };
      }
      if (err instanceof SyntaxError) {
        return {
          ok: false,
          errorCode: 'invalid_json',
          errorMessage: `解析 iCTRL JSON 响应失败：${err.message}`,
          rpcId: id,
        };
      }
      return {
        ok: false,
        errorCode: 'ictrl_not_running',
        errorMessage: `无法连接 iCTRL 服务：${err?.message || code || 'unknown'}`,
        guidance: ICTRL_NOT_RUNNING_GUIDANCE,
        rpcId: id,
      };
    }
  }

  async function guardInteraction(args) {
    const initial = safetyGate.evaluateInteraction(args);
    const decision = await safetyGate.enforce(initial);
    if (decision.action === 'block') {
      return {
        ok: false,
        errorCode: `safety_blocked:${decision.code}`,
        errorMessage: decision.reason,
        guidance: '如需继续，请由用户本人手动完成或开启人工确认后重试。',
        safetyDecision: decision,
      };
    }
    return null;
  }

  return {
    safetyGate,
    callRpc,
    health: () => callRpc('health'),
    skill: () => callRpc('skill'),
    async status() {
      const res = await callRpc('status');
      if (!res.ok) {
        const needsPairing = res.errorCode === 'pairing_unauthorized';
        return {
          ok: true,
          data: {
            reachable: needsPairing,
            paired: false,
            needsPairing,
            guidance: res.guidance || ICTRL_NOT_RUNNING_GUIDANCE,
          },
          httpStatus: res.httpStatus,
          rpcId: res.rpcId,
        };
      }
      const d = res.data && typeof res.data === 'object' ? res.data : {};
      const paired = Boolean(
        d.paired === true ||
          d.authenticated === true ||
          (d.pairingRequired !== true && String(pairingToken || '').trim().length > 0) ||
          d.pairingRequired === false,
      );
      const needsPairing = Boolean(d.needsPairing === true || (d.pairingRequired === true && !paired));
      return {
        ok: true,
        data: {
          reachable: true,
          paired,
          needsPairing,
          version: String(d.version ?? d.ictrlVersion ?? ''),
          bundleId: String(d.activeBundleId ?? d.bundleId ?? ''),
          raw: d,
          guidance: needsPairing ? ICTRL_PAIRING_GUIDANCE : 'iCTRL 已就绪',
        },
        httpStatus: res.httpStatus,
        rpcId: res.rpcId,
      };
    },
    screenshot: ({ format = 'png', quality } = {}) =>
      callRpc('screenshot', {
        format,
        ...(Number.isFinite(quality) ? { quality: clamp(quality, 20, 100) } : {}),
      }),
    uiTree: ({ maxDepth, format = 'json', useHierarchyAlias = false } = {}) =>
      callRpc(useHierarchyAlias ? 'hierarchy' : 'ui_tree', {
        format,
        ...(Number.isInteger(maxDepth) && maxDepth > 0 ? { maxDepth } : {}),
      }),
    hierarchy: ({ maxDepth, format = 'json' } = {}) =>
      callRpc('hierarchy', {
        format,
        ...(Number.isInteger(maxDepth) && maxDepth > 0 ? { maxDepth } : {}),
      }),
    async tap({ x, y, elementLabel, bundleId, metrics, normalized = false, physical = false }) {
      const blocked = await guardInteraction({ actionType: 'tap', elementLabel, bundleId });
      if (blocked) return blocked;
      const pt = normalizeIosPoint({ x, y, metrics, normalized, physical });
      return callRpc('tap', pt);
    },
    async doubleTap({ x, y, elementLabel, bundleId, metrics, normalized = false, physical = false }) {
      const blocked = await guardInteraction({ actionType: 'double_tap', elementLabel, bundleId });
      if (blocked) return blocked;
      const pt = normalizeIosPoint({ x, y, metrics, normalized, physical });
      return callRpc('double_tap', pt);
    },
    async longPress({
      x,
      y,
      durationMs = 700,
      elementLabel,
      bundleId,
      metrics,
      normalized = false,
      physical = false,
    }) {
      const blocked = await guardInteraction({ actionType: 'long_press', elementLabel, bundleId });
      if (blocked) return blocked;
      const pt = normalizeIosPoint({ x, y, metrics, normalized, physical });
      return callRpc('long_press', { ...pt, durationMs: clamp(durationMs, 200, 5000) });
    },
    async swipe({
      x1,
      y1,
      x2,
      y2,
      durationMs = 300,
      bundleId,
      metrics,
      normalized = false,
      physical = false,
    }) {
      const blocked = await guardInteraction({ actionType: 'swipe', bundleId });
      if (blocked) return blocked;
      const start = normalizeIosPoint({ x: x1, y: y1, metrics, normalized, physical });
      const end = normalizeIosPoint({ x: x2, y: y2, metrics, normalized, physical });
      return callRpc('swipe', {
        x1: start.x,
        y1: start.y,
        x2: end.x,
        y2: end.y,
        durationMs: clamp(durationMs, 80, 3000),
      });
    },
    async typeText({ text, elementLabel, bundleId, submit = false }) {
      const blocked = await guardInteraction({
        actionType: 'type_text',
        text: String(text ?? ''),
        elementLabel,
        bundleId,
      });
      if (blocked) return blocked;
      return callRpc('type_text', { text: String(text ?? ''), submit: Boolean(submit) });
    },
    async pressButton({ button }) {
      const normalized = String(button ?? '').trim().toLowerCase();
      if (!VALID_BUTTONS.has(normalized)) {
        return {
          ok: false,
          errorCode: 'invalid_button',
          errorMessage: `不支持的按键：${button}（仅支持 home / volume_up / volume_down / lock / siri）`,
        };
      }
      return callRpc('press_button', { button: normalized });
    },
    async launchApp({ bundleId }) {
      const initial = safetyGate.evaluateBundleId(bundleId, 'launch_app');
      const decision = await safetyGate.enforce(initial);
      if (decision.action === 'block') {
        return {
          ok: false,
          errorCode: `safety_blocked:${decision.code}`,
          errorMessage: decision.reason,
          safetyDecision: decision,
        };
      }
      return callRpc('launch_app', { bundleId: String(bundleId).trim() });
    },
    async openUrl({ url }) {
      const initial = safetyGate.evaluateUrl(url, 'open_url');
      const decision = await safetyGate.enforce(initial);
      if (decision.action === 'block') {
        return {
          ok: false,
          errorCode: `safety_blocked:${decision.code}`,
          errorMessage: decision.reason,
          safetyDecision: decision,
        };
      }
      return callRpc('open_url', { url: String(url).trim() });
    },
    async runShortcut({ name, inputText = '' }) {
      let shortcutUrl;
      try {
        shortcutUrl = buildShortcutUrl(name, inputText);
      } catch (err) {
        return {
          ok: false,
          errorCode: 'invalid_shortcut_params',
          errorMessage: err.message,
        };
      }
      const blocked = await guardInteraction({
        actionType: 'run_shortcut',
        elementLabel: name,
        text: inputText,
      });
      if (blocked) return blocked;
      return callRpc('open_url', { url: shortcutUrl });
    },
  };
}

/**
 * Direct Zero-Config Native iOS Phone Control Bridge calling
 * `IosRuntimeController` `/v1/phone-control` on localhost.
 */
export function createIosNativePhoneBridge({
  port = Number(process.env.IOS_NATIVE_RPC_PORT || 0),
  token = process.env.IOS_NATIVE_RPC_TOKEN || '',
  timeoutMs = 12_000,
  maxResponseBytes = DEFAULT_ICTRL_MAX_RESPONSE_BYTES,
  safetyGate = createIosPhoneSafetyGate(),
} = {}) {
  async function invoke(action, params = {}) {
    if (!port || !token) {
      return {
        ok: false,
        errorCode: 'native_rpc_unconfigured',
        errorMessage: '未检测到 iOS 原生容器 RPC 通道（IOS_NATIVE_RPC_PORT / IOS_NATIVE_RPC_TOKEN 缺失）',
      };
    }
    const urlObj = new URL(`http://127.0.0.1:${port}/v1/phone-control`);
    try {
      const res = await postJsonHttp(
        urlObj,
        { action, params },
        { headers: { authorization: `Bearer ${token}` }, timeoutMs, maxResponseBytes },
      );
      const parsed = res.text.trim() ? JSON.parse(res.text) : {};
      if (res.statusCode >= 200 && res.statusCode < 300 && parsed.ok !== false) {
        return { ok: true, data: parsed };
      }
      return {
        ok: false,
        errorCode: parsed.errorCode || `http_${res.statusCode}`,
        errorMessage: parsed.error || `Native bridge returned HTTP ${res.statusCode}`,
        guidance: parsed.guidance || '',
      };
    } catch (err) {
      return {
        ok: false,
        errorCode: 'native_rpc_error',
        errorMessage: err?.message || 'Native phone control RPC failed',
      };
    }
  }

  return {
    deviceInfo: () => invoke('device_info'),
    clipboardRead: () => invoke('clipboard_read'),
    clipboardWrite: (text) => invoke('clipboard_write', { text: String(text ?? '') }),
    calendarStatus: () => invoke('calendar_status'),
    listCalendarEvents: ({ days = 7 } = {}) => invoke('calendar_list', { days }),
    createCalendarEvent: (params) => invoke('calendar_create', params),
    remindersStatus: () => invoke('reminders_status'),
    createReminder: (params) => invoke('reminders_create', params),
    notify: ({ title, body }) => invoke('notify', { title: String(title ?? ''), body: String(body ?? '') }),
    async openDeepLink({ url }) {
      const initial = safetyGate.evaluateUrl(url, 'open_deep_link');
      const decision = await safetyGate.enforce(initial);
      if (decision.action === 'block') {
        return {
          ok: false,
          errorCode: `safety_blocked:${decision.code}`,
          errorMessage: decision.reason,
          safetyDecision: decision,
        };
      }
      return invoke('open_deep_link', { url: String(url).trim() });
    },
    async runShortcut({ name, inputText = '' }) {
      let shortcutUrl;
      try {
        shortcutUrl = buildShortcutUrl(name, inputText);
      } catch (err) {
        return {
          ok: false,
          errorCode: 'invalid_shortcut_params',
          errorMessage: err.message,
        };
      }
      const initial = safetyGate.evaluateInteraction({
        actionType: 'run_shortcut',
        elementLabel: name,
        text: inputText,
      });
      const decision = await safetyGate.enforce(initial);
      if (decision.action === 'block') {
        return {
          ok: false,
          errorCode: `safety_blocked:${decision.code}`,
          errorMessage: decision.reason,
          safetyDecision: decision,
        };
      }
      return invoke('run_shortcut', { name: name.trim(), input: String(inputText ?? ''), url: shortcutUrl });
    },
  };
}

/**
 * Tool definitions aligned with GrassBag phone-tools contract for iOS hosts.
 */
export const IOS_PHONE_CONTROL_TOOLS = [
  {
    name: 'ios_phone_status',
    description: 'Check iOS OpenMinis/iCTRL runner reachability, pairing state, and native device metrics.',
  },
  {
    name: 'ios_phone_screenshot',
    description: 'Capture iOS screen via iCTRL JSON-RPC 2.0 (`screenshot`).',
  },
  {
    name: 'ios_phone_ui_tree',
    description: 'Read iOS accessibility UI hierarchy via iCTRL (`ui_tree` / `hierarchy`).',
  },
  {
    name: 'ios_phone_tap',
    description: 'Tap coordinates on iOS via iCTRL through SafetyGate (supports normalized 0..1 coordinates).',
  },
  {
    name: 'ios_phone_swipe',
    description: 'Swipe gesture on iOS via iCTRL through SafetyGate.',
  },
  {
    name: 'ios_phone_type',
    description: 'Type text on iOS via iCTRL through SafetyGate (blocks password/OTP/payment keywords without confirmation).',
  },
  {
    name: 'ios_phone_press_button',
    description: 'Press iOS hardware/system button (home, volume_up, volume_down, lock, siri) via iCTRL.',
  },
  {
    name: 'ios_phone_launch_app',
    description: 'Launch an iOS app by Bundle ID via iCTRL through SafetyGate.',
  },
  {
    name: 'ios_phone_open_url',
    description: 'Open a safe URL / Deep Link on iOS (uses zero-config native bridge or iCTRL) through SafetyGate.',
  },
  {
    name: 'ios_phone_run_shortcut',
    description: 'Trigger a user-defined iOS Shortcut via `shortcuts://run-shortcut` with strict URL encoding.',
  },
  {
    name: 'ios_phone_clipboard',
    description: 'Zero-config native iOS clipboard read/write.',
  },
  {
    name: 'ios_phone_device_info',
    description: 'Zero-config native iOS screen dimensions, orientation, scale, and battery status.',
  },
];
