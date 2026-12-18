import { randomUUID } from 'node:crypto';

// The subscription is a compatibility signal on an already authenticated
// socket, not a permission grant. Never select one of several Apps by chance.
export const MINIAPP_PROTOCOL_V2 = 'miniapp:v2';
export const MINIAPP_PROTOCOL_V3 = 'miniapp:v3';
export const miniAppChannel = MINIAPP_PROTOCOL_V2;
export const MINIAPP_SUPPORTED_PROTOCOLS = Object.freeze([
  MINIAPP_PROTOCOL_V3,
  MINIAPP_PROTOCOL_V2,
]);

export const PREVIEW_PUSH_LIMITS = Object.freeze({
  maxFiles: 256,
  maxFileBytes: 2 * 1024 * 1024,
  maxTotalBytes: 8 * 1024 * 1024,
  maxSessionIdLength: 64,
});

const PREVIEW_SESSION_ID_RE = /^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$/;
const UNSAFE_REL_PATH_RE = /[:\\\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]/;

export function isSafeMiniAppRelPath(relPath) {
  if (typeof relPath !== 'string' || !relPath || relPath.length > 512 || relPath.startsWith('/') || UNSAFE_REL_PATH_RE.test(relPath)) {
    return false;
  }
  return relPath.split('/').every((seg) => seg.length > 0 && seg !== '.' && seg !== '..');
}

export function selectBestMiniAppProtocol(client) {
  if (client?.welcomed !== true || !client.channels?.has?.('host')) return null;
  if (client.channels.has(MINIAPP_PROTOCOL_V3)) return MINIAPP_PROTOCOL_V3;
  if (client.channels.has(MINIAPP_PROTOCOL_V2)) return MINIAPP_PROTOCOL_V2;
  return null;
}

export function miniAppProtocolVersion(protocol) {
  if (protocol === MINIAPP_PROTOCOL_V3) return 3;
  if (protocol === MINIAPP_PROTOCOL_V2) return 2;
  return 0;
}

export function supportsMiniAppProtocol(client, protocol = MINIAPP_PROTOCOL_V2) {
  if (client?.welcomed !== true || !client.channels?.has?.('host')) return false;
  if (protocol === MINIAPP_PROTOCOL_V3) return client.channels.has(MINIAPP_PROTOCOL_V3);
  if (protocol === MINIAPP_PROTOCOL_V2) {
    return client.channels.has(MINIAPP_PROTOCOL_V3) || client.channels.has(MINIAPP_PROTOCOL_V2);
  }
  return typeof protocol === 'string' && client.channels.has(protocol);
}

export function supportsMiniAppHotPreview(client) {
  return supportsMiniAppProtocol(client, MINIAPP_PROTOCOL_V3);
}

export function miniAppRoute(hub, { requiredProtocol = null } = {}) {
  const apps = Array.from(hub?.clients?.values?.() ?? []).filter((client) =>
    client?.welcomed === true && client.channels?.has?.('host') &&
    (client.channels.has(MINIAPP_PROTOCOL_V3) || client.channels.has(MINIAPP_PROTOCOL_V2) || client.clientId?.startsWith?.('grassbag-')),
  );
  if (!apps.length) return { reason: 'offline', error: '请打开 GrassBag，连接当前 DSH 后重试。' };

  const v3Apps = apps.filter((c) => c.channels.has(MINIAPP_PROTOCOL_V3));
  const v2OnlyApps = apps.filter((c) => !c.channels.has(MINIAPP_PROTOCOL_V3) && c.channels.has(MINIAPP_PROTOCOL_V2));

  if (requiredProtocol === MINIAPP_PROTOCOL_V3) {
    if (v3Apps.length === 1) {
      return { client: v3Apps[0], protocol: MINIAPP_PROTOCOL_V3, protocolVersion: 3 };
    }
    if (v3Apps.length > 1) {
      return { reason: 'ambiguous', error: '有多个支持 miniapp:v3 的 GrassBag 窗口连接，请只保留需要操作的设备或窗口。' };
    }
    if (v2OnlyApps.length > 0) {
      return {
        reason: 'unsupported_v2',
        code: 'PREVIEW_PUSH_UNSUPPORTED_ON_V2',
        currentProtocol: MINIAPP_PROTOCOL_V2,
        requiredProtocol: MINIAPP_PROTOCOL_V3,
        error: '当前在线 GrassBag 设备仅支持 miniapp:v2，暂不支持 v3 实时热预览。建议改用离线 miniapp_validate 配合 miniapp_build({ previewOnly: true })。',
      };
    }
    if (apps.length > 1) {
      return { reason: 'ambiguous', error: '有多个 GrassBag 窗口连接，请只保留需要操作的设备或窗口。' };
    }
    return { reason: 'legacy', error: '当前 App 不支持安全预检。请将 GrassBag 和电脑端插件更新到配套版本。' };
  }

  // Prefer a single v3-capable client when all connected apps are protocol-aware (v3 + v2 mix),
  // while preserving ambiguity rejection whenever multiple v3/v2 or legacy windows compete.
  if (v3Apps.length === 1 && apps.every((c) => selectBestMiniAppProtocol(c) !== null)) {
    return { client: v3Apps[0], protocol: MINIAPP_PROTOCOL_V3, protocolVersion: 3 };
  }
  if (apps.length > 1) {
    return { reason: 'ambiguous', error: '有多个 GrassBag 窗口连接，请只保留需要操作的设备或窗口。' };
  }
  const best = selectBestMiniAppProtocol(apps[0]);
  if (!best) {
    return { reason: 'legacy', error: '当前 App 不支持安全预检。请将 GrassBag 和电脑端插件更新到配套版本。' };
  }
  return { client: apps[0], protocol: best, protocolVersion: miniAppProtocolVersion(best) };
}

export function validatePreviewPushPayload(payload) {
  if (!payload || typeof payload !== 'object' || Array.isArray(payload)) {
    return { ok: false, code: 'INVALID_ARGUMENTS', error: 'miniapp_preview_push 参数必须是 JSON 对象。' };
  }

  let previewSessionId = payload.previewSessionId;
  if (previewSessionId === undefined || previewSessionId === null || previewSessionId === '') {
    previewSessionId = `pv_${randomUUID().replace(/-/g, '').slice(0, 12)}`;
  } else if (typeof previewSessionId !== 'string' || !PREVIEW_SESSION_ID_RE.test(previewSessionId)) {
    return {
      ok: false,
      code: 'INVALID_PREVIEW_SESSION_ID',
      error: 'previewSessionId 仅允许字母、数字与 . _ : -，且长度须在 1-64 字符之间。',
    };
  }

  const rawFiles = payload.files;
  if (!rawFiles || typeof rawFiles !== 'object' || Array.isArray(rawFiles)) {
    return { ok: false, code: 'INVALID_FILES', error: 'files 必须是相对路径到源码字符串的映射对象。' };
  }
  const entries = Object.entries(rawFiles);
  if (entries.length === 0) {
    return { ok: false, code: 'EMPTY_FILES', error: 'files 不能为空，请至少提供入口文件源码。' };
  }
  if (entries.length > PREVIEW_PUSH_LIMITS.maxFiles) {
    return {
      ok: false,
      code: 'TOO_MANY_FILES',
      error: `预览文件数超出上限（${entries.length} > ${PREVIEW_PUSH_LIMITS.maxFiles}）。`,
    };
  }

  const files = {};
  const seenLower = new Set();
  let totalBytes = 0;
  for (const [relPath, content] of entries) {
    if (!isSafeMiniAppRelPath(relPath)) {
      return { ok: false, code: 'UNSAFE_PATH', error: `非法文件路径（禁止绝对路径、.. 或控制字符）：${relPath}` };
    }
    const lower = relPath.toLowerCase();
    if (seenLower.has(lower)) {
      return { ok: false, code: 'DUPLICATE_PATH', error: `存在大小写冲突的重复文件路径：${relPath}` };
    }
    seenLower.add(lower);
    if (typeof content !== 'string') {
      return { ok: false, code: 'INVALID_FILE_CONTENT', error: `文件内容必须为 UTF-8 字符串：${relPath}` };
    }
    const fileBytes = Buffer.byteLength(content, 'utf8');
    if (fileBytes > PREVIEW_PUSH_LIMITS.maxFileBytes) {
      return {
        ok: false,
        code: 'FILE_TOO_LARGE',
        error: `单文件超过 2 MiB 预览上限：${relPath} (${fileBytes} bytes)`,
      };
    }
    totalBytes += fileBytes;
    if (totalBytes > PREVIEW_PUSH_LIMITS.maxTotalBytes) {
      return {
        ok: false,
        code: 'PAYLOAD_TOO_LARGE',
        error: `预览总负载超过 8 MiB 上限 (${totalBytes} bytes)`,
      };
    }
    files[relPath] = content;
  }

  let entryFile;
  if (payload.entryFile !== undefined && payload.entryFile !== null && payload.entryFile !== '') {
    if (typeof payload.entryFile !== 'string' || !isSafeMiniAppRelPath(payload.entryFile)) {
      return { ok: false, code: 'INVALID_ENTRY_FILE', error: 'entryFile 必须是合法相对路径。' };
    }
    if (!Object.prototype.hasOwnProperty.call(files, payload.entryFile)) {
      return { ok: false, code: 'MISSING_ENTRY_FILE', error: `入口文件不存在于 files 中：${payload.entryFile}` };
    }
    entryFile = payload.entryFile;
  }

  let theme;
  if (payload.theme !== undefined && payload.theme !== null) {
    if (typeof payload.theme !== 'object' || Array.isArray(payload.theme)) {
      return { ok: false, code: 'INVALID_THEME', error: 'theme 必须是 JSON 对象。' };
    }
    theme = payload.theme;
  }

  const appId = typeof payload.appId === 'string' && payload.appId.trim() ? payload.appId.trim().slice(0, 128) : undefined;
  const name = typeof payload.name === 'string' && payload.name.trim() ? payload.name.trim().slice(0, 128) : undefined;
  const captureTelemetry = payload.captureTelemetry === undefined ? true : Boolean(payload.captureTelemetry);
  const resetStorage = Boolean(payload.resetStorage);

  return {
    ok: true,
    normalized: {
      previewSessionId,
      files,
      ...(entryFile ? { entryFile } : {}),
      ...(appId ? { appId } : {}),
      ...(name ? { name } : {}),
      ...(theme ? { theme } : {}),
      captureTelemetry,
      resetStorage,
    },
  };
}
