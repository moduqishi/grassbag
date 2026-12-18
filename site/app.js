/* ==========================================================================
   GrassBag Official Showcase Site (v5) Living Component & 3D Controller
   Zero external dependencies · 60fps GPU · Dual-source Release Sync
   ========================================================================== */

(function () {
  'use strict';

  const THEME_STORAGE_KEY = 'grassbag-site-theme';
  const REPO_API_LATEST = 'https://api.github.com/repos/moduqishi/grassbag/releases/latest';
  const REDUCED_MOTION = window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches;

  let scene3d = null;

  /* ------------------------------------------------------------------------
     1. Theme Toggle (Instantly syncs CSS tokens + WebGL2 3D Studio Lighting)
     ------------------------------------------------------------------------ */
  function getTheme() {
    return document.documentElement.getAttribute('data-theme') === 'light' ? 'light' : 'dark';
  }

  function applyTheme(theme, persist) {
    const normalized = theme === 'light' ? 'light' : 'dark';
    document.documentElement.setAttribute('data-theme', normalized);
    const meta = document.getElementById('theme-color-meta');
    if (meta) {
      meta.setAttribute('content', normalized === 'light' ? '#FAFAFC' : '#05070B');
    }
    if (persist) {
      try {
        localStorage.setItem(THEME_STORAGE_KEY, normalized);
      } catch (_) {}
    }
    scene3d?.setTheme(normalized === 'light');
  }

  function initTheme() {
    document.getElementById('theme-toggle')?.addEventListener('click', () => {
      applyTheme(getTheme() === 'light' ? 'dark' : 'light', true);
    });
    if (window.matchMedia) {
      const mq = window.matchMedia('(prefers-color-scheme: light)');
      mq.addEventListener?.('change', (ev) => {
        try {
          if (!localStorage.getItem(THEME_STORAGE_KEY)) {
            applyTheme(ev.matches ? 'light' : 'dark', false);
          }
        } catch (_) {}
      });
    }
  }

  /* ------------------------------------------------------------------------
     2. Pointer-Tracking Radial Spotlight Border + Subtle 3D Tilt + Magnetic CTAs
     ------------------------------------------------------------------------ */
  function initSpatialMotion() {
    if (REDUCED_MOTION) return;

    document.querySelectorAll('.tilt-surface').forEach((el) => {
      const allowTilt = el.hasAttribute('data-tilt');
      el.addEventListener('pointermove', (ev) => {
        if (window.innerWidth <= 900) return;
        const rect = el.getBoundingClientRect();
        const x = ev.clientX - rect.left;
        const y = ev.clientY - rect.top;
        el.style.setProperty('--mx', `${x.toFixed(0)}px`);
        el.style.setProperty('--my', `${y.toFixed(0)}px`);
        if (allowTilt) {
          const nx = x / rect.width - 0.5;
          const ny = y / rect.height - 0.5;
          el.style.transform = `perspective(1400px) rotateX(${(-ny * 2.2).toFixed(2)}deg) rotateY(${(nx * 2.6).toFixed(2)}deg)`;
        }
      });
      el.addEventListener('pointerleave', () => {
        if (allowTilt) el.style.transform = '';
      });
    });

    document.querySelectorAll('.magnetic-btn').forEach((btn) => {
      btn.addEventListener('pointermove', (ev) => {
        if (window.innerWidth <= 900) return;
        const rect = btn.getBoundingClientRect();
        const dx = ((ev.clientX - rect.left) / rect.width - 0.5) * 8;
        const dy = ((ev.clientY - rect.top) / rect.height - 0.5) * 6;
        btn.style.transform = `translate3d(${dx.toFixed(1)}px, ${dy.toFixed(1)}px, 0)`;
      });
      btn.addEventListener('pointerleave', () => {
        btn.style.transform = '';
      });
    });
  }

  /* ------------------------------------------------------------------------
     3. Stage 1: Living Dialogue Steer + Queue 1/3↔3/3 + Subagent Topology
     ------------------------------------------------------------------------ */
  function initOrchestrationStage() {
    // Quick Steer injection chips
    const steerWrap = document.getElementById('steer-chips');
    const steerText = document.getElementById('orch-steer-text');
    const steerBubble = document.getElementById('orch-steer-bubble');
    const liveReply = document.getElementById('orch-live-reply');

    steerWrap?.querySelectorAll('.steer-chip').forEach((chip) => {
      chip.addEventListener('click', () => {
        steerWrap.querySelectorAll('.steer-chip').forEach((c) => c.classList.toggle('is-active', c === chip));
        if (steerText) steerText.textContent = chip.getAttribute('data-steer') || '';
        if (liveReply) {
          liveReply.innerHTML = `${chip.getAttribute('data-ack') || ''}<span class="stream-caret" aria-hidden="true"></span>`;
        }
        if (steerBubble) {
          steerBubble.classList.remove('is-pop');
          void steerBubble.offsetWidth;
          steerBubble.classList.add('is-pop');
          window.setTimeout(() => steerBubble.classList.remove('is-pop'), 340);
        }
      });
    });

    // 37pt Floating Queue bar
    const queueItems = [
      '运行 flutter test test/focus_weekly_test.dart 并确认 16/16 通过',
      '给周报补齐 CSV 导出按钮与一键复制剪贴板反馈',
      '将周报逻辑封装为独立可交互专注小程序并热启动预览',
    ];
    let qIdx = 0;

    function renderQueue() {
      const counter = document.getElementById('queue-counter');
      const text = document.getElementById('queue-text');
      const fill = document.getElementById('queue-fill');
      if (counter) counter.textContent = `队列 ${qIdx + 1} / ${queueItems.length}`;
      if (text) text.textContent = queueItems[qIdx];
      if (fill) fill.style.width = `${(((qIdx + 1) / queueItems.length) * 100).toFixed(1)}%`;
    }

    document.getElementById('queue-prev')?.addEventListener('click', () => {
      qIdx = (qIdx - 1 + queueItems.length) % queueItems.length;
      renderQueue();
    });
    document.getElementById('queue-next')?.addEventListener('click', () => {
      qIdx = (qIdx + 1) % queueItems.length;
      renderQueue();
    });
    renderQueue();

    // Interactive Subagent Topology Nodes + Animated SVG Branch Flows
    const subagents = [
      {
        title: '架构分析 · wt/kernel-gate',
        stat: '运行中 · 14.2s',
        code: '[scan] 检索 app/lib/kernel/agent_kernel_port.dart ...\n[check] KernelCapabilities.subagentStreams 已验证就绪\n[think] 正在生成父子关系树环路保护与 120ms 尾窗节流...',
      },
      {
        title: '单测校验 · wt/focus-tests',
        stat: '✓ 16/16 通过 · 2.1s',
        code: '[run]  flutter test test/focus_weekly_test.dart\n[case] WeeklyFocusReport 空数组/满额/跨周 16/16 passed\n[done] 覆盖率 98.4% · 零告警已回传主代理',
      },
      {
        title: '小程序构建 · wt/miniapp-v3',
        stat: '✓ 热重载就绪 · 0.9s',
        code: '[gen]  生成 focus-week.tsx (Scripting TSX v3)\n[lint] 离线静态安全校验 0 违规权限 · AST 合法\n[live] 已注册至小程序工坊，支持 5 色实时切换',
      },
    ];

    const nodesGrid = document.getElementById('sub-nodes-grid');
    nodesGrid?.querySelectorAll('[data-sub-idx]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const idx = Number(btn.getAttribute('data-sub-idx')) || 0;
        const item = subagents[idx] || subagents[0];
        nodesGrid.querySelectorAll('[data-sub-idx]').forEach((b) => {
          const active = b === btn;
          b.classList.toggle('is-active', active);
          b.setAttribute('aria-selected', String(active));
        });
        for (let i = 0; i < 3; i += 1) {
          document.getElementById(`branch-flow-${i}`)?.classList.toggle('is-active', i === idx);
        }
        const tEl = document.getElementById('sub-tail-title');
        const sEl = document.getElementById('sub-tail-stat');
        const cEl = document.getElementById('sub-tail-code');
        if (tEl) tEl.textContent = item.title;
        if (sEl) sEl.textContent = item.stat;
        if (cEl) cEl.textContent = item.code;
      });
    });
  }

  /* ------------------------------------------------------------------------
     4. Stage 2: Floating Pocket IDE Dual-Line-Number Diff & RegExp
     ------------------------------------------------------------------------ */
  function initPocketIdeStage() {
    const diffs = {
      diff0: {
        file: 'app/lib/focus/weekly_report.dart',
        hunk: '@@ -39,7 +39,11 @@ final class WeeklyFocusReport {',
        lines: [
          { oldN: '39', newN: '39', kind: 'ctx', sign: ' ', code: '  const WeeklyFocusReport(this.dailyMinutes, {this.goal = 750});' },
          { oldN: '40', newN: '', kind: 'del', sign: '-', code: '  final List<int> dailyMinutes;' },
          { oldN: '41', newN: '', kind: 'del', sign: '-', code: '  int get total => dailyMinutes.reduce((a, b) => a + b);' },
          { oldN: '', newN: '40', kind: 'add', sign: '+', code: '  final List<int> dailyMinutes;' },
          { oldN: '', newN: '41', kind: 'add', sign: '+', code: '  final int goal;' },
          { oldN: '', newN: '42', kind: 'add', sign: '+', code: '  int get totalMinutes => dailyMinutes.fold(0, (a, b) => a + b);' },
          { oldN: '', newN: '43', kind: 'add', sign: '+', code: '  double get completionRate => goal <= 0 ? 0 : (totalMinutes / goal).clamp(0.0, 1.0);' },
          { oldN: '42', newN: '44', kind: 'ctx', sign: ' ', code: '  bool get reachedGoal => totalMinutes >= goal;' },
        ],
        defaultLine: 5,
      },
      diff1: {
        file: 'app/lib/ui/detail/workspace_search_pane.dart',
        hunk: '@@ -126,3 +126,9 @@ class WorkspaceSearchThrottle {',
        lines: [
          { oldN: '126', newN: '126', kind: 'ctx', sign: ' ', code: 'final class WorkspaceSearchThrottle {' },
          { oldN: '', newN: '127', kind: 'add', sign: '+', code: '  const WorkspaceSearchThrottle({this.windowMs = 120});' },
          { oldN: '', newN: '128', kind: 'add', sign: '+', code: '  final int windowMs;' },
          { oldN: '', newN: '129', kind: 'add', sign: '+', code: '  bool shouldEmit(int elapsedMs) => elapsedMs >= windowMs;' },
          { oldN: '', newN: '130', kind: 'add', sign: '+', code: '  RegExp compileQuery(String raw, {bool caseSensitive = false}) =>' },
          { oldN: '', newN: '131', kind: 'add', sign: '+', code: '      RegExp(raw, caseSensitive: caseSensitive, multiLine: true);' },
          { oldN: '128', newN: '132', kind: 'ctx', sign: ' ', code: '}' },
        ],
        defaultLine: 3,
      },
    };

    const regexPresets = [
      {
        pattern: 'WeeklyFocusReport',
        meta: '18ms · 5 处命中',
        hits: [
          ['app/lib/focus/weekly_report.dart:39', 'final class <mark>WeeklyFocusReport</mark> {'],
          ['app/lib/focus/weekly_report.dart:42', 'int get totalMinutes =&gt; dailyMinutes.fold(0, (a, b) =&gt; a + b);'],
          ['app/test/focus_weekly_test.dart:14', 'const report = <mark>WeeklyFocusReport</mark>([90, 110, 85, 100, 95, 115, 80]);'],
        ],
      },
      {
        pattern: 'shouldEmit\\(',
        meta: '14ms · 3 处命中',
        hits: [
          ['app/lib/ui/detail/workspace_search_pane.dart:129', 'bool <mark>shouldEmit(</mark>int elapsedMs) =&gt; elapsedMs &gt;= windowMs;'],
          ['app/lib/ui/detail/workspace_search_pane.dart:218', 'if (!throttle.<mark>shouldEmit(</mark>dt)) return;'],
          ['app/test/workspace_search_test.dart:42', 'expect(throttle.<mark>shouldEmit(</mark>120), isTrue);'],
        ],
      },
      {
        pattern: 'completionRate',
        meta: '11ms · 4 处命中',
        hits: [
          ['app/lib/focus/weekly_report.dart:43', 'double get <mark>completionRate</mark> =&gt; goal &lt;= 0 ? 0 : (totalMinutes / goal).clamp(0.0, 1.0);'],
          ['app/lib/focus/weekly_report_card.dart:88', 'final pct = (report.<mark>completionRate</mark> * 100).round();'],
          ['app/test/focus_weekly_test.dart:29', 'expect(report.<mark>completionRate</mark>, closeTo(0.90, 0.001));'],
        ],
      },
    ];

    const diffLinesEl = document.getElementById('diff-lines');
    const hunkBar = document.getElementById('diff-hunk-bar');
    const quoteRef = document.getElementById('quote-line-ref');
    const quoteToast = document.getElementById('quote-toast');
    const scanBeam = document.getElementById('ide-scan-beam');

    let currentDiffKey = 'diff0';

    function triggerScanBeam() {
      if (!scanBeam || REDUCED_MOTION) return;
      scanBeam.classList.remove('is-scanning');
      void scanBeam.offsetWidth;
      scanBeam.classList.add('is-scanning');
    }

    function escapeHtml(s) {
      return s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
    }

    function renderDiff(key) {
      currentDiffKey = key;
      const spec = diffs[key] || diffs.diff0;
      if (hunkBar) hunkBar.textContent = spec.hunk;
      if (!diffLinesEl) return;

      diffLinesEl.innerHTML = spec.lines
        .map(
          (ln, i) => `
        <div class="diff-line ${ln.kind === 'add' ? 'is-add' : ln.kind === 'del' ? 'is-del' : ''} ${i === spec.defaultLine ? 'is-selected' : ''}" data-line-idx="${i}">
          <span class="dl-num">${ln.oldN}</span>
          <span class="dl-num">${ln.newN}</span>
          <span class="dl-sign">${ln.sign}</span>
          <span class="dl-code">${escapeHtml(ln.code)}</span>
        </div>`
        )
        .join('');

      const updateSelection = (idx) => {
        const line = spec.lines[idx] || spec.lines[0];
        const num = line.newN || line.oldN || '1';
        diffLinesEl.querySelectorAll('.diff-line').forEach((el, i) => el.classList.toggle('is-selected', i === idx));
        if (quoteRef) quoteRef.textContent = `${spec.file.split('/').pop()}:${num} 已选中`;
        quoteToast?.classList.remove('is-visible');
      };

      diffLinesEl.querySelectorAll('.diff-line').forEach((row) => {
        row.addEventListener('click', () => updateSelection(Number(row.getAttribute('data-line-idx')) || 0));
      });
      updateSelection(spec.defaultLine);
      triggerScanBeam();
    }

    function renderRegex(idx) {
      const p = regexPresets[idx] || regexPresets[0];
      const pat = document.getElementById('regex-active-pattern');
      const badge = document.getElementById('regex-hit-badge');
      const list = document.getElementById('regex-results-list');
      if (pat) pat.textContent = p.pattern;
      if (badge) badge.textContent = p.meta;
      if (list) {
        list.innerHTML = p.hits
          .map(([f, code]) => `<div class="regex-hit-row"><span class="regex-hit-file">${f}</span><code>${code}</code></div>`)
          .join('');
      }
    }

    const tabsWrap = document.getElementById('ide-file-tabs');
    const viewDiff = document.getElementById('ide-view-diff');
    const viewRegex = document.getElementById('ide-view-regex');

    tabsWrap?.querySelectorAll('[data-ide-tab]').forEach((tab) => {
      tab.addEventListener('click', () => {
        const target = tab.getAttribute('data-ide-tab');
        tabsWrap.querySelectorAll('[data-ide-tab]').forEach((t) => {
          const active = t === tab;
          t.classList.toggle('is-active', active);
          t.setAttribute('aria-selected', String(active));
        });
        if (target === 'regex') {
          viewDiff?.classList.remove('is-active');
          viewRegex?.classList.add('is-active');
        } else {
          viewRegex?.classList.remove('is-active');
          viewDiff?.classList.add('is-active');
          renderDiff(target || 'diff0');
        }
      });
    });

    document.getElementById('quote-send-btn')?.addEventListener('click', () => {
      quoteToast?.classList.add('is-visible');
      window.clearTimeout(quoteToast?._t);
      if (quoteToast) {
        quoteToast._t = window.setTimeout(() => quoteToast.classList.remove('is-visible'), 2400);
      }
    });

    document.getElementById('regex-presets')?.querySelectorAll('[data-regex]').forEach((btn) => {
      btn.addEventListener('click', () => {
        document.querySelectorAll('[data-regex]').forEach((b) => b.classList.toggle('is-active', b === btn));
        renderRegex(Number(btn.getAttribute('data-regex')) || 0);
      });
    });

    renderDiff(currentDiffKey);
    renderRegex(0);
  }

  /* ------------------------------------------------------------------------
     5. Stage 3: Living Morphing Mini-App Component Collection
     ------------------------------------------------------------------------ */
  function initMiniappLivingStage() {
    const stage = document.getElementById('miniapp-stage');
    if (!stage) return;

    // 3 Material presets (Liquid Glass / Editorial Warm Paper / Swiss Minimal)
    const matWrap = document.getElementById('mini-material-pills');
    matWrap?.querySelectorAll('[data-material]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const mat = btn.getAttribute('data-material') || 'liquid';
        stage.setAttribute('data-material', mat);
        matWrap.querySelectorAll('[data-material]').forEach((b) => {
          const active = b === btn;
          b.classList.toggle('is-active', active);
          b.setAttribute('aria-selected', String(active));
        });
      });
    });

    // 5 Dynamic Accent Swatches
    const swatchWrap = document.getElementById('mini-accent-swatches');
    swatchWrap?.querySelectorAll('[data-accent]').forEach((sw) => {
      sw.addEventListener('click', () => {
        swatchWrap.querySelectorAll('[data-accent]').forEach((s) => s.classList.toggle('is-active', s === sw));
        stage.style.setProperty('--ma-accent', sw.getAttribute('data-accent') || '#38BDF8');
        stage.style.setProperty('--ma-accent-2', sw.getAttribute('data-accent-2') || '#2563EB');
      });
    });

    // Live Elastic Counter (+25 minutes) & Today Bar Boost
    let minutes = 1284.5;
    let todayPct = 78;
    const numEl = document.getElementById('ma-focus-num');
    const todayBar = document.getElementById('ma-today-bar');

    document.getElementById('ma-plus-btn')?.addEventListener('click', () => {
      const start = minutes;
      const target = minutes + 25;
      minutes = target;
      todayPct = Math.min(100, todayPct + 5);
      if (todayBar) todayBar.style.setProperty('--h', `${todayPct}%`);

      if (REDUCED_MOTION) {
        if (numEl) numEl.textContent = target.toLocaleString('en-US', { minimumFractionDigits: 1, maximumFractionDigits: 1 });
        return;
      }
      const t0 = performance.now();
      function animNum(now) {
        const p = Math.min(1, (now - t0) / 380);
        const eased = 1 - Math.pow(1 - p, 3);
        const val = start + (target - start) * eased;
        if (numEl) numEl.textContent = val.toLocaleString('en-US', { minimumFractionDigits: 1, maximumFractionDigits: 1 });
        if (p < 1) window.requestAnimationFrame(animNum);
      }
      window.requestAnimationFrame(animNum);
    });

    // Apple Music-grade Live 4px Equalizer Play/Pause Toggle
    const musicWidget = document.getElementById('ma-music-widget');
    const playIcon = document.getElementById('ma-play-icon');
    const trackStatus = document.getElementById('ma-track-status');
    document.getElementById('ma-play-btn')?.addEventListener('click', () => {
      const playing = musicWidget?.classList.toggle('is-playing');
      if (playIcon) playIcon.textContent = playing ? '❚❚' : '▶';
      if (trackStatus) trackStatus.textContent = playing ? '原生 Audio 引擎播放中 · 48kHz' : '已暂停 · 点击继续播放';
    });

    // Interactive Native Range Slider & Switch
    const range = document.getElementById('ma-goal-range');
    const goalVal = document.getElementById('ma-goal-val');
    range?.addEventListener('input', () => {
      if (goalVal) goalVal.textContent = `${range.value}%`;
    });

    const swBtn = document.getElementById('ma-turbo-switch');
    swBtn?.addEventListener('click', () => {
      const on = swBtn.classList.toggle('is-on');
      swBtn.setAttribute('aria-checked', String(on));
    });
  }

  /* ------------------------------------------------------------------------
     6. Stage 4: Android Siri 5-Color Aurora + 44dp Capsule & Handover
     ------------------------------------------------------------------------ */
  function initSiriCapsuleStage() {
    const card = document.getElementById('siri-spatial-card');
    const controls = document.getElementById('siri-controls');
    if (!card || !controls) return;

    const title = document.getElementById('capsule-title');
    const sub = document.getElementById('capsule-sub');
    const step3Title = document.getElementById('tele-step-3-title');
    const step3Desc = document.getElementById('tele-step-3-desc');

    function setState(mode) {
      card.setAttribute('data-state', mode);
      controls.querySelectorAll('[data-siri-mode]').forEach((b) => {
        const active = b.getAttribute('data-siri-mode') === mode;
        b.classList.toggle('is-active', active);
        b.setAttribute('aria-selected', String(active));
      });

      if (mode === 'handover') {
        if (title) title.textContent = '请接管 · 需要你完成登录滑块或支付确认';
        if (sub) sub.textContent = 'AI 已自动暂停屏幕点击，完成后点击右侧一键交还';
        if (step3Title) step3Title.textContent = '等待用户人工接管确认';
        if (step3Desc) step3Desc.textContent = '检测到敏感验证界面，已安全挂起自动化并切换暖金态胶囊。';
      } else if (mode === 'input') {
        if (title) title.textContent = '正在等待补充指令 · 原页面保持零遮挡';
        if (sub) sub.textContent = '在底部 50dp 光学玻璃框输入新要求，回车后立即续跑';
        if (step3Title) step3Title.textContent = '随时接受中途补充条件';
        if (step3Desc) step3Desc.textContent = '无需取消任务重来，AI 将结合你刚补充的要求继续后续动作。';
      } else {
        if (title) title.textContent = '正在自动操控 · 筛选评分 4.8+ 并加入购物车';
        if (sub) sub.textContent = '步骤 3 / 4 · 点击目标「Pro 主动降噪耳机」';
        if (step3Title) step3Title.textContent = '正在执行点击动作';
        if (step3Desc) step3Desc.textContent = '高亮目标按钮「加入购物车」，等待页面回执确认。';
      }
    }

    controls.querySelectorAll('[data-siri-mode]').forEach((btn) => {
      btn.addEventListener('click', () => setState(btn.getAttribute('data-siri-mode') || 'running'));
    });

    document.getElementById('capsule-handback-btn')?.addEventListener('click', () => setState('running'));
    document.getElementById('capsule-kbd-trigger')?.addEventListener('click', () => {
      setState(card.getAttribute('data-state') === 'input' ? 'running' : 'input');
    });

    document.getElementById('supplement-form')?.addEventListener('submit', (ev) => {
      ev.preventDefault();
      const input = document.getElementById('supplement-input');
      const val = input?.value?.trim();
      setState('running');
      if (val && title && sub) {
        title.textContent = `已吸收补充 · ${val}`;
        sub.textContent = 'AI 已更新执行计划并继续跨应用操控';
      }
    });
  }

  /* ------------------------------------------------------------------------
     7. Stage 5: 3D WebGL2 Spatial Dual-Node Bridge Switcher
     ------------------------------------------------------------------------ */
  function initRuntime3DStage() {
    const tabs = document.getElementById('runtime-tabs');
    const shell = document.getElementById('topo-3d-shell');
    if (!tabs || !shell) return;

    const specs = {
      local: {
        lk: '本机前端节点',
        lt: 'GrassBag 原生 App',
        ld: '离线完整读写历史 · 本地加密缓存',
        beam: '127.0.0.1 本地回环 · 0.8ms 零延迟',
        rk: '免 Root 沙箱节点',
        rt: '本机 Ubuntu / 双层容器',
        rd: '内置 Node.js · Git · 完整 CLI 工具链',
      },
      remote: {
        lk: '随身移动终端',
        lt: 'iPhone / iPad / Android',
        ld: '扫码配对一次 · 断网自动序列续传',
        beam: 'LAN / 公网加密直连 · 12ms 增强模式',
        rk: '远端主力开发机',
        rt: 'Mac Studio / Linux 主机',
        rd: '完整桌面代码库 · GPU 算力与本地 DSH 桥接',
      },
    };

    tabs.querySelectorAll('[data-runtime-mode]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const mode = btn.getAttribute('data-runtime-mode') || 'local';
        const s = specs[mode] || specs.local;
        shell.setAttribute('data-mode', mode);
        tabs.querySelectorAll('[data-runtime-mode]').forEach((b) => {
          const active = b === btn;
          b.classList.toggle('is-active', active);
          b.setAttribute('aria-selected', String(active));
        });
        document.getElementById('topo-left-kicker').textContent = s.lk;
        document.getElementById('topo-left-title').textContent = s.lt;
        document.getElementById('topo-left-desc').textContent = s.ld;
        document.getElementById('topo-beam-label').textContent = s.beam;
        document.getElementById('topo-right-kicker').textContent = s.rk;
        document.getElementById('topo-right-title').textContent = s.rt;
        document.getElementById('topo-right-desc').textContent = s.rd;
        scene3d?.setTopoMode(mode === 'remote');
      });
    });
  }

  /* ------------------------------------------------------------------------
     8. Dual-Source GitHub Releases Sync + OS Auto-Detection + Copy CLI
     ------------------------------------------------------------------------ */
  function detectOS() {
    const ua = navigator.userAgent || '';
    if (/Android/i.test(ua)) return 'android';
    if (/iPhone|iPad|iPod/i.test(ua) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1)) return 'ios';
    if (/Mac/i.test(ua)) return 'macos';
    return 'android';
  }

  function formatBytes(bytes) {
    if (!Number.isFinite(bytes) || bytes <= 0) return '—';
    const mb = bytes / (1024 * 1024);
    return mb >= 1 ? `${mb.toFixed(1)} MB` : `${Math.max(1, Math.round(bytes / 1024))} KB`;
  }

  function applyManifest(manifest) {
    if (!manifest?.release) return;
    const tag = manifest.release.tagName || 'v2.2.2';
    const heroVer = document.getElementById('hero-version-text');
    const footVer = document.getElementById('footer-version');
    const summary = document.getElementById('release-summary');
    if (heroVer) heroVer.textContent = `GrassBag ${tag}`;
    if (footVer) footVer.textContent = tag;
    if (summary) summary.textContent = `GrassBag ${tag} · 全平台原生开源 · 自动同步最新 GitHub Release`;

    const visitorOS = detectOS();
    const heroLbl = document.getElementById('hero-download-label');
    const osLabels = {
      android: `下载 Android 版 · ${tag}`,
      macos: `下载 macOS 版 · ${tag}`,
      ios: `下载 iOS / iPadOS 版 · ${tag}`,
    };
    if (heroLbl) heroLbl.textContent = osLabels[visitorOS] || `下载最新版 · ${tag}`;

    for (const key of ['android', 'macos', 'ios']) {
      const info = manifest.platforms?.[key];
      const cell = document.querySelector(`.dl-cell[data-platform="${key}"]`);
      const badge = cell?.querySelector('.dl-rec-badge');
      const isRec = key === visitorOS;
      cell?.classList.toggle('is-recommended', isRec);
      if (badge) badge.hidden = !isRec;

      if (info) {
        const f = document.getElementById(`dl-file-${key}`);
        const s = document.getElementById(`dl-size-${key}`);
        const a = document.getElementById(`dl-link-${key}`);
        if (f && info.fileName) f.textContent = info.fileName;
        if (s && info.sizeLabel) s.textContent = info.sizeLabel;
        if (a && info.downloadUrl) a.setAttribute('href', info.downloadUrl);
      }
    }

    const gbridge = document.getElementById('dl-link-gbridge');
    const sums = document.getElementById('dl-link-checksums');
    const rels = document.getElementById('dl-link-releases');
    if (gbridge && manifest.extras?.gbridge?.downloadUrl) gbridge.setAttribute('href', manifest.extras.gbridge.downloadUrl);
    if (sums && manifest.extras?.checksums?.downloadUrl) sums.setAttribute('href', manifest.extras.checksums.downloadUrl);
    if (rels && manifest.release.releasesUrl) rels.setAttribute('href', manifest.release.releasesUrl);
  }

  function convertGitHubRelease(raw) {
    if (!raw || typeof raw.tag_name !== 'string' || !Array.isArray(raw.assets)) return null;
    const find = (re) => raw.assets.find((a) => typeof a?.name === 'string' && re.test(a.name));
    const apk = find(/\.apk$/i);
    const mac = find(/macos.*\.zip$/i);
    const ipa = find(/\.ipa$/i);
    if (!apk && !mac && !ipa) return null;
    const pack = (a) => (a ? { fileName: a.name, downloadUrl: a.browser_download_url, sizeBytes: a.size, sizeLabel: formatBytes(a.size) } : null);
    return {
      schemaVersion: 1,
      release: { tagName: raw.tag_name, htmlUrl: raw.html_url, releasesUrl: 'https://github.com/moduqishi/grassbag/releases' },
      platforms: { android: pack(apk), macos: pack(mac), ios: pack(ipa) },
      extras: { gbridge: pack(find(/dsh-gbridge\.tgz$/i)), checksums: pack(find(/SHA256SUMS/i)) },
    };
  }

  async function initReleaseSync() {
    let base = null;
    try {
      const r = await fetch('./data/latest-release.json', { cache: 'no-cache' });
      if (r.ok) {
        base = await r.json();
        applyManifest(base);
      }
    } catch (_) {}

    try {
      const ctrl = new AbortController();
      const timer = window.setTimeout(() => ctrl.abort(), 4500);
      const r = await fetch(REPO_API_LATEST, { headers: { Accept: 'application/vnd.github+json' }, signal: ctrl.signal });
      window.clearTimeout(timer);
      if (r.ok) {
        const live = convertGitHubRelease(await r.json());
        if (live && live.release.tagName !== base?.release?.tagName) applyManifest(live);
      }
    } catch (_) {}

    const copyBtn = document.getElementById('copy-gbridge-cmd');
    copyBtn?.addEventListener('click', async () => {
      try {
        await navigator.clipboard.writeText('npm i -g dsh-gbridge');
        copyBtn.textContent = '已复制 ✓';
        window.setTimeout(() => {
          copyBtn.textContent = '复制命令';
        }, 1800);
      } catch (_) {
        copyBtn.textContent = 'npm i -g dsh-gbridge';
      }
    });
  }

  /* ------------------------------------------------------------------------
     Boot
     ------------------------------------------------------------------------ */
  document.addEventListener('DOMContentLoaded', () => {
    scene3d = window.GrassBagScene3D ? window.GrassBagScene3D.boot() : null;
    initTheme();
    initSpatialMotion();
    initOrchestrationStage();
    initPocketIdeStage();
    initMiniappLivingStage();
    initSiriCapsuleStage();
    initRuntime3DStage();
    initReleaseSync();
  });
})();
