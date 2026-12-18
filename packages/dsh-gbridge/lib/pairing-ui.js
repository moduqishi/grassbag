/**
 * Standalone responsive HTML Pairing & QR Code Dashboard served at `/gbridge/ui`
 * on DSH's existing `ctx.webServer` (and optionally on the Desktop LAN bridge).
 *
 * Mirrors the focused Desktop panel:
 * - Default view: recommended QR code, live per-pairing confirmation ("等待手机扫码" /
 *   "已连接到你的手机" / explicit LAN error + Retry), and "复制配对链接".
 * - Secondary options (extra NICs, port, token copy/rotate, pause LAN, connection count)
 *   live inside a collapsible "更多" panel.
 */

function escapeHtml(raw) {
  return String(raw ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

export function serializeForInlineScript(value) {
  return (JSON.stringify(value) ?? 'null')
    .replace(/</g, '\\u003c')
    .replace(/>/g, '\\u003e')
    .replace(/&/g, '\\u0026')
    .replace(/\u2028/g, '\\u2028')
    .replace(/\u2029/g, '\\u2029');
}

export function renderPairingDashboardHtml(
  snapshot,
  {
    apiPath = '/api/gbridge/pairing',
    presetsApiPath = '/api/gbridge/presets',
    modelsApiPath = '/api/gbridge/models-dev',
    cspNonce = '',
  } = {},
) {
  const safeJson = serializeForInlineScript(snapshot ?? {});
  const title = `GrassBag 手机连接 · ${escapeHtml(snapshot?.hostName || 'DSH')}`;
  const scriptOpenTag = cspNonce ? `<script nonce="${escapeHtml(cspNonce)}">` : '<script>';
  return `<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>${title}</title>
<style>
  :root {
    --bg: #f4f7f6;
    --card: rgba(255,255,255,0.90);
    --stroke: rgba(15,23,42,0.09);
    --text: #0f172a;
    --text2: #475569;
    --text3: #64748b;
    --muted: #64748b;
    --accent: #0f766e;
    --accent-fg: #ffffff;
    --accent-soft: rgba(15,118,110,0.11);
    --ok: #15803d;
    --ok-soft: rgba(21,128,61,0.12);
    --warn: #b45309;
    --warn-soft: rgba(180,83,9,0.12);
    --err: #dc2626;
    --err-soft: rgba(220,38,38,0.12);
  }
  @media (prefers-color-scheme: dark) {
    :root {
      --bg: #0b1115;
      --card: rgba(19,27,33,0.90);
      --stroke: rgba(255,255,255,0.10);
      --text: #f1f5f9;
      --text2: #cbd5e1;
      --text3: #94a3b8;
      --muted: #94a3b8;
      --accent: #2dd4bf;
      --accent-fg: #042f2e;
      --accent-soft: rgba(45,212,191,0.14);
      --ok: #4ade80;
      --ok-soft: rgba(74,222,128,0.14);
      --warn: #fbbf24;
      --warn-soft: rgba(251,191,36,0.14);
      --err: #f87171;
      --err-soft: rgba(248,113,113,0.14);
    }
  }
  * { box-sizing: border-box; }
  body {
    margin: 0;
    min-height: 100vh;
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", Roboto, sans-serif;
    background: radial-gradient(circle at top right, rgba(45,212,191,0.14), transparent 45%), var(--bg);
    color: var(--text);
    display: flex;
    align-items: center;
    justify-content: center;
    padding: 24px;
  }
  .shell {
    width: 100%;
    max-width: 680px;
    background: var(--card);
    border: 1px solid var(--stroke);
    border-radius: 24px;
    padding: 26px;
    backdrop-filter: blur(18px);
    box-shadow: 0 20px 50px rgba(0,0,0,0.08);
  }
  .head { display: flex; align-items: center; justify-content: space-between; gap: 14px; flex-wrap: wrap; }
  .brand { display: flex; align-items: center; gap: 12px; }
  .logo {
    width: 42px; height: 42px; border-radius: 13px;
    background: linear-gradient(135deg, #34d399, #0f766e);
    display: flex; align-items: center; justify-content: center; flex-shrink: 0;
  }
  h1 { margin: 0; font-size: 19px; font-weight: 700; letter-spacing: -0.02em; }
  .sub { margin: 3px 0 0; font-size: 12.5px; color: var(--text3); }
  .grid { display: grid; grid-template-columns: 244px 1fr; gap: 22px; margin-top: 22px; align-items: center; }
  @media (max-width: 640px) { .grid { grid-template-columns: 1fr; } }
  .qr-card {
    background: #fff; border-radius: 20px; padding: 14px;
    border: 1px solid rgba(15,23,42,0.08);
    display: flex; flex-direction: column; align-items: center; gap: 10px;
  }
  .qr-card svg { width: 216px; height: 216px; display: block; border-radius: 10px; }
  .qr-cap { font-size: 11.5px; color: #475569; text-align: center; font-weight: 500; }
  .status-box {
    border-radius: 14px; padding: 13px 14px; margin-bottom: 14px;
    background: var(--accent-soft);
  }
  .status-box.ok { background: var(--ok-soft); }
  .status-box.warn { background: var(--warn-soft); }
  .status-box.err { background: var(--err-soft); }
  .status-title { display: flex; align-items: center; gap: 8px; font-size: 14px; font-weight: 700; color: var(--accent); }
  .status-box.ok .status-title { color: var(--ok); }
  .status-box.warn .status-title { color: var(--warn); }
  .status-box.err .status-title { color: var(--err); }
  .dot { width: 8px; height: 8px; border-radius: 50%; background: currentColor; flex-shrink: 0; }
  .status-desc { margin-top: 5px; font-size: 12px; line-height: 1.45; color: var(--text2); }
  .actions { display: flex; flex-wrap: wrap; gap: 8px; }
  .btn {
    border: 1px solid var(--stroke); background: transparent; color: var(--text);
    border-radius: 11px; padding: 9px 14px; font-size: 13px; font-weight: 600; cursor: pointer;
  }
  .btn.primary { background: var(--accent); border-color: var(--accent); color: var(--accent-fg); }
  .btn:disabled { opacity: 0.5; cursor: default; }
  .toast { margin-top: 10px; font-size: 12px; color: var(--accent); min-height: 18px; font-weight: 600; }
  .more-panel {
    display: none; margin-top: 18px; padding-top: 16px; border-top: 1px solid var(--stroke);
  }
  .more-panel.open { display: block; }
  .chips { display: flex; flex-wrap: wrap; gap: 6px; margin-bottom: 12px; }
  .chip {
    border: 1px solid var(--stroke); background: transparent; color: var(--text2);
    border-radius: 10px; padding: 6px 10px; font-size: 12px; font-weight: 600; cursor: pointer;
  }
  .chip.active { background: var(--accent-soft); border-color: var(--accent); color: var(--accent); }
  .box {
    border: 1px solid var(--stroke); border-radius: 12px; padding: 10px 12px;
    margin-bottom: 12px; background: rgba(127,127,127,0.04);
  }
  .label { font-size: 11px; font-weight: 600; color: var(--text3); margin-bottom: 5px; }
  .mono { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 12px; word-break: break-all; color: var(--text); }
  .meta { display: flex; flex-wrap: wrap; gap: 12px; margin-top: 12px; font-size: 12px; color: var(--text3); }
</style>
</head>
<body>
  <main class="shell">
    <div class="head">
      <div class="brand">
        <div class="logo">
          <svg width="24" height="24" viewBox="0 0 64 64" fill="none">
            <path d="M18 44c0-13 10-24 27-25-1.2 16-10 26-24 26h-3v-1Z" fill="#ecfdf5"/>
            <path d="M19 45c8-6.5 16-13 23-19" stroke="#0f766e" stroke-width="4" stroke-linecap="round"/>
          </svg>
        </div>
        <div>
          <h1>GrassBag 手机连接</h1>
          <p class="sub" id="subtitle">加载中…</p>
        </div>
      </div>
    </div>

    <div class="grid">
      <div class="qr-card">
        <div id="qr-slot"></div>
        <div class="qr-cap">打开手机 GrassBag → 连接电脑 → 扫码</div>
      </div>
      <div>
        <div class="status-box" id="status-box">
          <div class="status-title"><span class="dot"></span><span id="status-title">等待手机扫码连接</span></div>
          <div class="status-desc" id="status-desc">扫码完成后，这里会自动确认连接状态。</div>
        </div>

        <div class="actions">
          <button class="btn primary" id="primary-btn">复制配对链接</button>
          <button class="btn" id="new-pair-btn" style="display:none">配对新设备</button>
          <button class="btn" id="more-btn">更多</button>
        </div>
        <div class="toast" id="toast"></div>
      </div>
    </div>

    <div class="more-panel" id="more-panel">
      <div id="nic-section" style="display:none">
        <div class="label">切换本机网卡地址</div>
        <div class="chips" id="ip-chips"></div>
      </div>
      <div class="box">
        <div class="label">配对链接</div>
        <div class="mono" id="pair-url">--</div>
      </div>
      <div class="actions">
        <button class="btn" id="refresh-qr-btn">刷新二维码</button>
        <button class="btn" id="copy-token-btn">复制令牌</button>
        <button class="btn" id="rotate-btn">重置令牌</button>
        <button class="btn" id="toggle-lan-btn" style="display:none">暂停局域网桥接</button>
        <button class="btn" id="refresh-btn">刷新状态</button>
      </div>
      <div class="box" id="auto-update-box" style="margin-top:12px;margin-bottom:0">
        <div style="display:flex;align-items:center;justify-content:space-between;gap:10px;flex-wrap:wrap">
          <label style="display:inline-flex;align-items:center;gap:6px;font-size:12.5px;font-weight:600;cursor:pointer">
            <input type="checkbox" id="auto-update-cb" />
            自动更新连接助手与已装插件
          </label>
          <button class="btn" id="check-update-btn" style="padding:5px 11px;font-size:12px">检查并更新</button>
        </div>
        <div id="auto-update-desc" style="font-size:11.5px;color:var(--text3);margin-top:5px"></div>
      </div>
      <div class="meta" id="meta-bar"></div>
    </div>

    <section id="models-autocomplete-card" style="margin-top:20px;padding-top:18px;border-top:1px solid var(--stroke)">
      <div style="display:flex;align-items:center;justify-content:space-between;gap:10px;flex-wrap:wrap">
        <div>
          <div style="font-size:15px;font-weight:700">自动补全模型参数（models.dev）</div>
          <div style="font-size:12px;color:var(--text3);margin-top:3px">自动为已配置渠道补全模型显示名称、上下文窗口、最大输出 Token、视觉多模态与推理挡位。</div>
        </div>
        <div style="display:flex;align-items:center;gap:10px;flex-wrap:wrap">
          <label style="display:inline-flex;align-items:center;gap:5px;font-size:12px;color:var(--text2);cursor:pointer">
            <input type="checkbox" id="models-overwrite-cb" />
            覆盖校准已有参数
          </label>
          <button class="btn primary" id="autocomplete-models-btn" style="padding:6px 12px;font-size:12px">一键补全模型参数</button>
        </div>
      </div>
      <div id="models-autocomplete-status" style="margin-top:8px;font-size:12px;color:var(--accent);display:none"></div>
    </section>

    <section class="preset-card" id="preset-card" style="margin-top:20px;padding-top:18px;border-top:1px solid var(--stroke)">
      <div style="display:flex;align-items:flex-start;justify-content:space-between;gap:10px;flex-wrap:wrap;margin-bottom:10px">
        <div>
          <div style="font-size:15px;font-weight:700">导出本机预设到手机</div>
          <div style="font-size:12px;color:var(--muted);margin-top:3px">导出标准 .zip 预设包（含 preset-*.insert.yml 与 prompt-inject.md），可在手机 GrassBag 直接导入。</div>
        </div>
        <div style="display:flex;gap:8px;flex-wrap:wrap">
          <input type="file" id="import-preset-input" accept=".zip,.tgz,.gz,.yml,.yaml,.json,.md,.txt" style="display:none" />
          <button class="btn" id="import-preset-btn" style="padding:6px 12px;font-size:12px">导入预设</button>
          <button class="btn primary" id="export-all-presets-btn" style="padding:6px 12px;font-size:12px">导出全部 .zip</button>
          <button class="btn" id="refresh-presets-btn" style="padding:6px 12px;font-size:12px">刷新预设</button>
        </div>
      </div>
      <div id="presets-list" style="display:flex;flex-direction:column;gap:8px;font-size:12.5px;color:var(--muted)">正在加载预设列表…</div>
    </section>
  </main>
${scriptOpenTag}
const API_PATH = ${serializeForInlineScript(apiPath)};
const PRESETS_API_PATH = ${serializeForInlineScript(presetsApiPath)};
const MODELS_API_PATH = ${serializeForInlineScript(modelsApiPath)};
let state = ${safeJson};
let selectedIdx = 0;
let moreOpen = false;
let busy = false;

function showToast(msg) {
  const el = document.getElementById('toast');
  el.textContent = msg;
  clearTimeout(showToast._t);
  showToast._t = setTimeout(() => { el.textContent = ''; }, 2800);
}

async function copyTextSafe(text) {
  if (navigator.clipboard && typeof navigator.clipboard.writeText === 'function') {
    try { await navigator.clipboard.writeText(text); return true; } catch (_err) {}
  }
  try {
    const ta = document.createElement('textarea');
    ta.value = text;
    ta.setAttribute('readonly', 'true');
    ta.style.position = 'fixed';
    ta.style.opacity = '0';
    ta.style.top = '-9999px';
    document.body.appendChild(ta);
    ta.focus();
    ta.select();
    const ok = document.execCommand('copy');
    document.body.removeChild(ta);
    return Boolean(ok);
  } catch { return false; }
}

function setBusyState(nextBusy) {
  busy = nextBusy;
  for (const id of ['primary-btn', 'new-pair-btn', 'refresh-qr-btn', 'rotate-btn', 'toggle-lan-btn', 'refresh-btn', 'check-update-btn', 'auto-update-cb']) {
    const btn = document.getElementById(id);
    if (btn) btn.disabled = nextBusy;
  }
}

const SVG_NS = 'http://www.w3.org/2000/svg';
const SVG_PATH_RE = /^[0-9.eE+\\- ,MmLlHhVvCcSsQqTtAaZz]+$/;
const MAX_PRESET_IMPORT_BYTES = 16 * 1024 * 1024;
const POLL_BASE_MS = 3000;
const POLL_MAX_MS = 30000;
let pollTimer = null;
let pollDelayMs = POLL_BASE_MS;
let pollStopped = false;

function isSafeQrSpec(qr) {
  if (!qr || typeof qr !== 'object') return false;
  if (typeof qr.viewBoxSize !== 'number' || !Number.isFinite(qr.viewBoxSize) || !Number.isInteger(qr.viewBoxSize) || qr.viewBoxSize <= 0) {
    return false;
  }
  if (typeof qr.pathData !== 'string' || !qr.pathData || !SVG_PATH_RE.test(qr.pathData)) {
    return false;
  }
  return true;
}

function renderQrSvg(qr, hasErr) {
  if (!isSafeQrSpec(qr)) {
    const placeholder = document.createElement('div');
    placeholder.style.width = '216px';
    placeholder.style.height = '216px';
    placeholder.style.display = 'flex';
    placeholder.style.alignItems = 'center';
    placeholder.style.justifyContent = 'center';
    placeholder.style.textAlign = 'center';
    placeholder.style.padding = '12px';
    placeholder.style.color = hasErr ? '#dc2626' : '#64748b';
    placeholder.style.fontSize = '12px';
    placeholder.textContent = hasErr ? '局域网服务启动失败，请点击重试' : '开启手机配对后显示二维码';
    return placeholder;
  }
  const size = String(qr.viewBoxSize);
  const svg = document.createElementNS(SVG_NS, 'svg');
  svg.setAttribute('xmlns', SVG_NS);
  svg.setAttribute('width', '216');
  svg.setAttribute('height', '216');
  svg.setAttribute('viewBox', '0 0 ' + size + ' ' + size);
  svg.setAttribute('shape-rendering', 'crispEdges');
  const rect = document.createElementNS(SVG_NS, 'rect');
  rect.setAttribute('width', size);
  rect.setAttribute('height', size);
  rect.setAttribute('fill', '#ffffff');
  const path = document.createElementNS(SVG_NS, 'path');
  path.setAttribute('d', qr.pathData);
  path.setAttribute('fill', '#0f172a');
  svg.appendChild(rect);
  svg.appendChild(path);
  return svg;
}

function render() {
  const eps = Array.isArray(state.endpoints) ? state.endpoints : [];
  if (selectedIdx >= eps.length) selectedIdx = 0;
  const active = eps[selectedIdx] || null;
  const isShared = state.mode === 'shared-webserver';
  const lanActive = state.mode === 'lan-bridge' && state.lan && state.lan.listening;
  const isReachable = Boolean(isShared || lanActive);
  const lanError = (state.lan && !state.lan.listening && state.lan.error) ? String(state.lan.error) : '';
  const ps = state.pairingSession || {};
  const pairStatus = lanError ? 'error' : (ps.status || 'waiting');
  const deviceLabel = ps.deviceLabel || '你的手机';

  document.getElementById('subtitle').textContent = state.hostName || 'DSH';
  const qrSlot = document.getElementById('qr-slot');
  if (qrSlot) {
    while (qrSlot.firstChild) qrSlot.removeChild(qrSlot.firstChild);
    qrSlot.appendChild(renderQrSvg(active && active.qr, Boolean(lanError)));
  }
  document.getElementById('pair-url').textContent = active ? active.url : '当前无可用局域网配对链接';

  const statusBox = document.getElementById('status-box');
  const statusTitle = document.getElementById('status-title');
  const statusDesc = document.getElementById('status-desc');
  const primaryBtn = document.getElementById('primary-btn');
  const newPairBtn = document.getElementById('new-pair-btn');

  newPairBtn.style.display = 'none';
  if (lanError) {
    statusBox.className = 'status-box err';
    statusTitle.textContent = '局域网监听启动失败';
    statusDesc.textContent = lanError;
    primaryBtn.textContent = '重试启动';
    primaryBtn.dataset.mode = 'retry-lan';
  } else if (!isReachable && !isShared) {
    statusBox.className = 'status-box warn';
    statusTitle.textContent = '手机配对已暂停';
    statusDesc.textContent = '开启后将显示二维码供手机扫码配对。';
    primaryBtn.textContent = '开启手机配对';
    primaryBtn.dataset.mode = 'enable-lan';
  } else if (pairStatus === 'connected') {
    statusBox.className = 'status-box ok';
    statusTitle.textContent = '已连接到' + deviceLabel;
    statusDesc.textContent = '手机已建立实时连接，可以直接打开这台电脑上的会话。';
    primaryBtn.textContent = '复制配对链接';
    primaryBtn.dataset.mode = 'copy-url';
    newPairBtn.style.display = 'inline-block';
  } else if (pairStatus === 'connecting') {
    statusBox.className = 'status-box';
    statusTitle.textContent = '正在连接你的手机…';
    statusDesc.textContent = '已收到手机扫码请求，正在完成实时连接确认。';
    primaryBtn.textContent = '复制配对链接';
    primaryBtn.dataset.mode = 'copy-url';
  } else {
    statusBox.className = 'status-box';
    statusTitle.textContent = '等待手机扫码连接';
    statusDesc.textContent = '扫码完成后，这里会自动更新为已连接状态。';
    primaryBtn.textContent = '复制配对链接';
    primaryBtn.dataset.mode = 'copy-url';
  }

  document.getElementById('more-panel').className = 'more-panel' + (moreOpen ? ' open' : '');
  document.getElementById('more-btn').textContent = moreOpen ? '收起更多' : '更多';

  const nicSection = document.getElementById('nic-section');
  const chips = document.getElementById('ip-chips');
  chips.innerHTML = '';
  if (eps.length > 1) {
    nicSection.style.display = 'block';
    eps.forEach((ep, idx) => {
      const b = document.createElement('button');
      b.className = 'chip' + (idx === selectedIdx ? ' active' : '');
      b.textContent = (ep.label || ep.iface) + ' · ' + ep.ip;
      b.onclick = () => { selectedIdx = idx; render(); };
      chips.appendChild(b);
    });
  } else {
    nicSection.style.display = 'none';
  }

  const toggleBtn = document.getElementById('toggle-lan-btn');
  if (!isShared) {
    toggleBtn.style.display = 'inline-block';
    toggleBtn.textContent = (state.lan && state.lan.enabled) ? '暂停局域网桥接' : '开启局域网桥接';
  } else {
    toggleBtn.style.display = 'none';
  }
  const canRotate = state.canRotateToken !== undefined ? Boolean(state.canRotateToken) : state.mode === 'lan-bridge';
  document.getElementById('rotate-btn').style.display = canRotate ? 'inline-block' : 'none';
  document.getElementById('copy-token-btn').style.display = state.token ? 'inline-block' : 'none';

  const metaBar = document.getElementById('meta-bar');
  if (metaBar) {
    while (metaBar.firstChild) metaBar.removeChild(metaBar.firstChild);
    const metaItems = [
      ['端口：', String(state.activePort || '--')],
      ['当前在线连接数：', String(state.connectedClients || 0)],
      ['版本：', 'dsh-gbridge v' + String(state.bridgeVersion || '0.2.0')],
    ];
    for (const [label, value] of metaItems) {
      const span = document.createElement('span');
      span.appendChild(document.createTextNode(label));
      const strong = document.createElement('strong');
      strong.textContent = value;
      span.appendChild(strong);
      metaBar.appendChild(span);
    }
  }
  const au = state.autoUpdate || null;
  const auBox = document.getElementById('auto-update-box');
  if (auBox) {
    if (!au) {
      auBox.style.display = 'none';
    } else {
      auBox.style.display = 'block';
      document.getElementById('auto-update-cb').checked = Boolean(au.autoUpdateBridge || au.autoUpdatePlugins);
      const totalUp = (au.bridgeUpdateAvailable ? 1 : 0) + Number(au.pluginUpdatesAvailable || 0);
      document.getElementById('auto-update-desc').textContent = totalUp > 0
        ? ('发现 ' + totalUp + ' 个可用更新（最新助手 v' + (au.bridgeLatestVersion || state.bridgeVersion) + '）')
        : ('后台空闲时自动校验 SHA-256 并热更新（当前 v' + (state.bridgeVersion || '') + '）');
    }
  }
}

function escapeHtml(s) {
  return String(s ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

async function parseSafeJson(res) {
  const text = await res.text();
  if (!text) return null;
  try { return JSON.parse(text); } catch { return null; }
}

function stopPolling(reasonMsg) {
  pollStopped = true;
  if (pollTimer !== null) {
    clearTimeout(pollTimer);
    pollTimer = null;
  }
  if (reasonMsg) showToast(reasonMsg);
}

function scheduleNextPoll(delayMs = pollDelayMs) {
  if (pollStopped) return;
  if (pollTimer !== null) {
    clearTimeout(pollTimer);
    pollTimer = null;
  }
  pollTimer = setTimeout(async () => {
    pollTimer = null;
    if (pollStopped) return;
    if (document.hidden || busy) {
      scheduleNextPoll(pollDelayMs);
      return;
    }
    const result = await refreshState(true);
    if (pollStopped) return;
    if (result && result.authExpired) {
      stopPolling('登录状态已失效（HTTP ' + result.status + '），已停止自动轮询，请重新认证');
      return;
    }
    if (result && result.ok) {
      pollDelayMs = POLL_BASE_MS;
    } else if (!result || !result.skipped) {
      pollDelayMs = Math.min(POLL_MAX_MS, pollDelayMs * 2);
    }
    scheduleNextPoll(pollDelayMs);
  }, delayMs);
}

async function refreshState(silent = false) {
  if (busy) return { ok: false, skipped: true };
  if (!silent) setBusyState(true);
  try {
    const res = await fetch(API_PATH, { method: 'GET', credentials: 'same-origin', cache: 'no-store' });
    if (res.status === 401 || res.status === 403) {
      stopPolling('登录状态已失效（HTTP ' + res.status + '），已停止自动轮询，请重新认证');
      return { ok: false, authExpired: true, status: res.status };
    }
    const data = await parseSafeJson(res);
    if (!res.ok) throw new Error((data && data.error && data.error.message) || ('HTTP ' + res.status));
    if (data && typeof data === 'object') { state = data; render(); }
    if (!silent) {
      pollDelayMs = POLL_BASE_MS;
      if (pollStopped) {
        pollStopped = false;
        scheduleNextPoll(pollDelayMs);
      }
    }
    return { ok: true, status: res.status };
  } catch (e) {
    if (!silent) showToast('刷新失败：' + (e && e.message ? e.message : String(e)));
    return { ok: false };
  } finally {
    if (!silent) setBusyState(false);
  }
}

async function callAction(payload) {
  if (busy) return;
  setBusyState(true);
  try {
    const res = await fetch(API_PATH, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      credentials: 'same-origin',
      body: JSON.stringify(payload),
    });
    const data = await parseSafeJson(res);
    if (!res.ok) throw new Error((data && data.error && data.error.message) || ('HTTP ' + res.status));
    if (data && typeof data === 'object') { state = data; render(); }
  } finally {
    setBusyState(false);
  }
}

document.getElementById('primary-btn').onclick = async (ev) => {
  const mode = ev.currentTarget.dataset.mode;
  if (mode === 'retry-lan' || mode === 'enable-lan') {
    try { await callAction({ action: 'setLanEnabled', enabled: true }); showToast('已启动局域网连接服务'); }
    catch (e) { showToast('启动失败：' + e.message); }
    return;
  }
  const eps = state.endpoints || [];
  const active = eps[selectedIdx];
  if (!active) return showToast('暂无可复制的配对链接');
  const ok = await copyTextSafe(active.url);
  showToast(ok ? '已复制配对链接' : '复制失败，请手动选中复制');
};
document.getElementById('new-pair-btn').onclick = async () => {
  try { await callAction({ action: 'newPairingCode' }); showToast('已刷新二维码，等待新设备扫码'); }
  catch (e) { showToast('刷新失败：' + e.message); }
};
document.getElementById('more-btn').onclick = () => { moreOpen = !moreOpen; render(); };
document.getElementById('refresh-qr-btn').onclick = async () => {
  try { await callAction({ action: 'newPairingCode' }); showToast('已刷新二维码'); }
  catch (e) { showToast('刷新失败：' + e.message); }
};
document.getElementById('copy-token-btn').onclick = async () => {
  if (!state.token) return showToast('当前复用 DSH 登录态，无需单独令牌');
  const ok = await copyTextSafe(state.token);
  showToast(ok ? '已复制访问令牌' : '复制失败，请手动选中复制');
};
document.getElementById('rotate-btn').onclick = async () => {
  try { await callAction({ action: 'rotateToken' }); showToast('已重置令牌，旧设备需重新扫码'); }
  catch (e) { showToast('重置失败：' + e.message); }
};
document.getElementById('toggle-lan-btn').onclick = async () => {
  try {
    const next = !(state.lan && state.lan.enabled);
    await callAction({ action: 'setLanEnabled', enabled: next });
    showToast(next ? '已开启局域网桥接' : '已暂停局域网桥接');
  } catch (e) { showToast('操作失败：' + e.message); }
};
document.getElementById('refresh-btn').onclick = async () => { await refreshState(false); };
document.getElementById('auto-update-cb').onchange = async (ev) => {
  const on = Boolean(ev.target.checked);
  try {
    await callAction({ action: 'setAutoUpdate', autoUpdateBridge: on, autoUpdatePlugins: on });
    showToast(on ? '已开启插件自动更新' : '已关闭插件自动更新');
  } catch (e) { showToast('保存失败：' + e.message); }
};
document.getElementById('check-update-btn').onclick = async () => {
  try {
    await callAction({ action: 'checkPluginUpdates' });
    const au = state.autoUpdate || {};
    const total = (au.bridgeUpdateAvailable ? 1 : 0) + Number(au.pluginUpdatesAvailable || 0);
    if (total > 0) {
      await callAction({ action: 'applyPluginUpdates', target: 'all', force: true });
      showToast('已触发更新（共 ' + total + ' 项），热重载后自动恢复');
    } else {
      showToast('连接助手与已装插件均已是最新版本');
    }
  } catch (e) { showToast('检查更新失败：' + e.message); }
};

scheduleNextPoll(POLL_BASE_MS);

function buildPresetExportUrl(id, format) {
  if (PRESETS_API_PATH.indexOf('/gbridge/v1/') >= 0) {
    if (id === '__ALL__') return PRESETS_API_PATH + '/export-all';
    return PRESETS_API_PATH + '/' + encodeURIComponent(id) + '/export' + (format === 'yaml' ? '?format=yaml' : '');
  }
  if (id === '__ALL__') return PRESETS_API_PATH + '?exportAll=1';
  return PRESETS_API_PATH + '?export=' + encodeURIComponent(id) + (format === 'yaml' ? '&format=yaml' : '');
}

async function triggerZipDownload(url, fallbackName) {
  const res = await fetch(url, { method: 'GET', credentials: 'same-origin' });
  if (!res.ok) {
    const err = await parseSafeJson(res);
    throw new Error((err && err.error && err.error.message) || ('HTTP ' + res.status));
  }
  const blob = await res.blob();
  const disp = res.headers.get('content-disposition') || '';
  const m = /filename="([^"]+)"/i.exec(disp);
  const name = (m && m[1]) ? m[1] : fallbackName;
  const objUrl = URL.createObjectURL(blob);
  try {
    const a = document.createElement('a');
    a.href = objUrl;
    a.download = name;
    a.style.display = 'none';
    document.body.appendChild(a);
    a.click();
    document.body.removeChild(a);
  } finally {
    setTimeout(() => URL.revokeObjectURL(objUrl), 2500);
  }
  return name;
}

async function loadPresetsList() {
  const container = document.getElementById('presets-list');
  if (!container) return;
  try {
    const res = await fetch(PRESETS_API_PATH, { method: 'GET', credentials: 'same-origin', cache: 'no-store' });
    const data = await parseSafeJson(res);
    if (!res.ok) throw new Error((data && data.error && data.error.message) || ('HTTP ' + res.status));
    const raw = Array.isArray(data && data.presets) ? data.presets : (Array.isArray(data && data.presets && data.presets.presets) ? data.presets.presets : []);
    container.innerHTML = '';
    if (!raw.length) {
      container.textContent = '当前宿主机暂无可导出的预设。';
      return;
    }
    raw.forEach((p) => {
      const row = document.createElement('div');
      row.style.cssText = 'display:flex;align-items:center;justify-content:space-between;gap:10px;flex-wrap:wrap;padding:9px 11px;border-radius:11px;border:1px solid var(--stroke);background:rgba(127,127,127,0.04)';
      const info = document.createElement('div');
      info.style.cssText = 'flex:1 1 200px;min-width:160px';
      info.innerHTML = '<div style="font-size:13px;font-weight:700;color:var(--text)">' + escapeHtml(p.name || p.id) +
        ' <span style="font-family:monospace;font-size:11px;font-weight:400;color:var(--muted)">' + escapeHtml(p.id) + '</span>' +
        (p.isDefault ? ' <span style="font-size:10.5px;padding:1px 6px;border-radius:6px;background:var(--accent-soft);color:var(--accent)">默认</span>' : '') +
        '</div>' + (p.description ? '<div style="font-size:11.5px;color:var(--muted);margin-top:2px">' + escapeHtml(p.description) + '</div>' : '');
      const btns = document.createElement('div');
      btns.style.cssText = 'display:flex;gap:6px;flex-shrink:0';
      const zipBtn = document.createElement('button');
      zipBtn.className = 'btn primary';
      zipBtn.style.cssText = 'padding:5px 10px;font-size:12px';
      zipBtn.textContent = '导出 .zip';
      zipBtn.onclick = async () => {
        try {
          const fname = await triggerZipDownload(buildPresetExportUrl(p.id, 'zip'), 'preset-' + p.id + '-export.zip');
          showToast('已导出 ' + fname);
        } catch (e) { showToast('导出失败：' + (e && e.message ? e.message : String(e))); }
      };
      const yamlBtn = document.createElement('button');
      yamlBtn.className = 'btn';
      yamlBtn.style.cssText = 'padding:5px 10px;font-size:12px';
      yamlBtn.textContent = '复制 YAML';
      yamlBtn.onclick = async () => {
        try {
          const r = await fetch(buildPresetExportUrl(p.id, 'yaml'), { method: 'GET', credentials: 'same-origin' });
          const d = await parseSafeJson(r);
          if (!r.ok) throw new Error((d && d.error && d.error.message) || ('HTTP ' + r.status));
          const ok = await copyTextSafe((d && d.yaml) || '');
          showToast(ok ? ('已复制「' + (p.name || p.id) + '」YAML') : '复制失败');
        } catch (e) { showToast('复制失败：' + (e && e.message ? e.message : String(e))); }
      };
      btns.appendChild(zipBtn);
      btns.appendChild(yamlBtn);
      row.appendChild(info);
      row.appendChild(btns);
      container.appendChild(row);
    });
  } catch (e) {
    container.textContent = '加载预设列表失败：' + (e && e.message ? e.message : String(e));
  }
}

document.getElementById('import-preset-btn').onclick = () => {
  document.getElementById('import-preset-input').click();
};
document.getElementById('import-preset-input').onchange = async (ev) => {
  const file = ev.target && ev.target.files && ev.target.files[0];
  if (!file) return;
  ev.target.value = '';
  if (typeof file.size === 'number' && file.size > MAX_PRESET_IMPORT_BYTES) {
    showToast('导入失败：预设文件超过 16 MiB 上限，已中止读取');
    return;
  }
  try {
    const buf = await file.arrayBuffer();
    if (buf.byteLength > MAX_PRESET_IMPORT_BYTES) {
      showToast('导入失败：预设文件超过 16 MiB 上限，已中止读取');
      return;
    }
    const bytes = new Uint8Array(buf);
    let bin = '';
    const chunk = 0x8000;
    for (let i = 0; i < bytes.length; i += chunk) {
      bin += String.fromCharCode.apply(null, bytes.subarray(i, i + chunk));
    }
    const importUrl = PRESETS_API_PATH.indexOf('/gbridge/v1/') >= 0
      ? (PRESETS_API_PATH + '/import')
      : PRESETS_API_PATH;
    const res = await fetch(importUrl, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      credentials: 'same-origin',
      body: JSON.stringify({ filename: file.name || 'preset.zip', dataBase64: btoa(bin), overwrite: true }),
    });
    const data = await parseSafeJson(res);
    if (!res.ok) throw new Error((data && data.error && data.error.message) || ('HTTP ' + res.status));
    const pname = (data && data.preset && (data.preset.name || data.preset.id)) || file.name;
    showToast('已导入预设「' + pname + '」');
    await loadPresetsList();
  } catch (e) {
    showToast('导入失败：' + (e && e.message ? e.message : String(e)));
  }
};
document.getElementById('export-all-presets-btn').onclick = async () => {
  try {
    const fname = await triggerZipDownload(buildPresetExportUrl('__ALL__', 'zip'), 'dsh-presets-all-export.zip');
    showToast('已导出 ' + fname);
  } catch (e) { showToast('导出失败：' + (e && e.message ? e.message : String(e))); }
};
document.getElementById('refresh-presets-btn').onclick = () => { void loadPresetsList(); };
document.getElementById('autocomplete-models-btn').onclick = async () => {
  const btn = document.getElementById('autocomplete-models-btn');
  const statusEl = document.getElementById('models-autocomplete-status');
  const overwrite = Boolean(document.getElementById('models-overwrite-cb').checked);
  btn.disabled = true;
  statusEl.style.display = 'block';
  statusEl.style.color = 'var(--text3)';
  statusEl.textContent = '正在从 models.dev 检索并补全模型参数…';
  try {
    const res = await fetch(MODELS_API_PATH, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      credentials: 'same-origin',
      body: JSON.stringify({ action: 'applyAll', overwrite }),
    });
    const data = await parseSafeJson(res);
    if (!res.ok) throw new Error((data && data.error && data.error.message) || ('HTTP ' + res.status));
    statusEl.style.color = 'var(--accent)';
    if (data && data.modelsUpdated > 0) {
      statusEl.textContent = '已自动补全 ' + data.providersUpdated + ' 个渠道共 ' + data.modelsUpdated + ' 个模型的参数。';
    } else {
      statusEl.textContent = '已扫描全部渠道，当前可识别模型参数均已完整（勾选「覆盖校准」可强制同步最新参数）。';
    }
  } catch (e) {
    statusEl.style.color = 'var(--err)';
    statusEl.textContent = '补全失败：' + (e && e.message ? e.message : String(e));
  } finally {
    btn.disabled = false;
  }
};

render();
void loadPresetsList();
</script>
</body>
</html>`;
}
