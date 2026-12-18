/* ==========================================================================
   GrassBag Official Showcase Site (v6) Pure Frontend Interactive Engine
   Zero external dependencies · 60fps GPU · Real ⌘K · Live RegExp · FLIP · PiP
   ========================================================================== */

(function () {
  'use strict';

  const THEME_KEY = 'grassbag-site-theme';
  const REPO_API = 'https://api.github.com/repos/moduqishi/grassbag/releases/latest';
  const REDUCED = window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches;

  /* ------------------------------------------------------------------------
     1. Theme Engine
     ------------------------------------------------------------------------ */
  function getTheme() {
    return document.documentElement.getAttribute('data-theme') === 'light' ? 'light' : 'dark';
  }

  function applyTheme(theme, persist) {
    const t = theme === 'light' ? 'light' : 'dark';
    document.documentElement.setAttribute('data-theme', t);
    const meta = document.getElementById('theme-color-meta');
    if (meta) meta.setAttribute('content', t === 'light' ? '#F8F9FB' : '#06080C');
    if (persist) {
      try {
        localStorage.setItem(THEME_KEY, t);
      } catch (_) {}
    }
  }

  function initTheme() {
    document.getElementById('theme-toggle')?.addEventListener('click', () => {
      applyTheme(getTheme() === 'light' ? 'dark' : 'light', true);
    });
  }

  /* ------------------------------------------------------------------------
     2. Real Full-Site ⌘K Optical Liquid Glass Command Palette
     ------------------------------------------------------------------------ */
  function initCommandPalette() {
    const modal = document.getElementById('cmdk-modal');
    const input = document.getElementById('cmdk-input');
    const list = document.getElementById('cmdk-list');
    if (!modal || !input || !list) return;

    const commands = [
      { id: 'app', label: '立即启动 GrassBag 在线体验（Web 版）', tag: './app/', action: () => { window.location.href = './app/'; } },
      { id: 'theme', label: '切换深色黑曜石 / 浅色画廊白外观', tag: 'Theme', action: () => applyTheme(getTheme() === 'light' ? 'dark' : 'light', true) },
      { id: 'dl', label: '跳转全平台下载矩阵（Android / macOS / iOS）', tag: '#download', action: () => jumpTo('#download') },
      { id: 'orch', label: '体验：实时插话、悬浮排队 & Subagent 拓扑', tag: '#orchestration', action: () => jumpTo('#orchestration') },
      { id: 'ide', label: '体验：随身 Pocket IDE 双行号 Diff 与真正则', tag: '#pocket-ide', action: () => jumpTo('#pocket-ide') },
      { id: 'mini', label: '体验：AI 3 步造独立原生 App（3 材质 × 5 配色）', tag: '#miniapps', action: () => jumpTo('#miniapps') },
      { id: 'siri', label: '体验：Siri 5 色跑马灯、人工接管与可拖虚拟屏', tag: '#phone-control', action: () => jumpTo('#phone-control') },
      { id: 'rt', label: '体验：免 Root 本机 Linux 容器 ↔ 远程主机直连', tag: '#runtime', action: () => jumpTo('#runtime') },
      {
        id: 'cli',
        label: '复制桌面桥接安装命令（npm i -g dsh-gbridge）',
        tag: 'Copy',
        action: () => {
          navigator.clipboard?.writeText('npm i -g dsh-gbridge').catch(() => {});
        },
      },
    ];

    let filtered = commands;
    let activeIdx = 0;

    function jumpTo(selector) {
      const el = document.querySelector(selector);
      el?.scrollIntoView({ behavior: REDUCED ? 'auto' : 'smooth', block: 'start' });
    }

    function render() {
      const q = input.value.trim().toLowerCase();
      filtered = q
        ? commands.filter((c) => c.label.toLowerCase().includes(q) || c.tag.toLowerCase().includes(q))
        : commands;
      activeIdx = Math.max(0, Math.min(activeIdx, Math.max(0, filtered.length - 1)));
      list.innerHTML = filtered.length
        ? filtered
            .map(
              (c, i) =>
                `<button class="cmdk-item ${i === activeIdx ? 'is-active' : ''}" type="button" role="option" aria-selected="${i === activeIdx}" data-cmd-idx="${i}">
                  <span class="cmdk-item-left">${c.label}</span>
                  <span class="cmdk-item-tag">${c.tag}</span>
                </button>`
            )
            .join('')
        : `<div class="rx-empty">未找到匹配「${q}」的命令</div>`;

      list.querySelectorAll('[data-cmd-idx]').forEach((btn) => {
        btn.addEventListener('click', () => {
          const idx = Number(btn.getAttribute('data-cmd-idx')) || 0;
          const cmd = filtered[idx];
          close();
          cmd?.action();
        });
        btn.addEventListener('mouseenter', () => {
          activeIdx = Number(btn.getAttribute('data-cmd-idx')) || 0;
          list.querySelectorAll('.cmdk-item').forEach((b, i) => b.classList.toggle('is-active', i === activeIdx));
        });
      });
    }

    function open() {
      modal.hidden = false;
      modal.setAttribute('aria-hidden', 'false');
      input.value = '';
      activeIdx = 0;
      render();
      window.setTimeout(() => input.focus(), 10);
    }

    function close() {
      modal.hidden = true;
      modal.setAttribute('aria-hidden', 'true');
    }

    document.getElementById('nav-cmdk-btn')?.addEventListener('click', open);
    document.getElementById('hero-cmdk-btn')?.addEventListener('click', open);
    document.getElementById('cmdk-close')?.addEventListener('click', close);
    modal.addEventListener('click', (ev) => {
      if (ev.target === modal) close();
    });

    input.addEventListener('input', () => {
      activeIdx = 0;
      render();
    });

    document.addEventListener('keydown', (ev) => {
      if ((ev.metaKey || ev.ctrlKey) && ev.key.toLowerCase() === 'k') {
        ev.preventDefault();
        if (modal.hidden) open();
        else close();
        return;
      }
      if (modal.hidden) return;
      if (ev.key === 'Escape') {
        ev.preventDefault();
        close();
      } else if (ev.key === 'ArrowDown') {
        ev.preventDefault();
        if (filtered.length) {
          activeIdx = (activeIdx + 1) % filtered.length;
          render();
        }
      } else if (ev.key === 'ArrowUp') {
        ev.preventDefault();
        if (filtered.length) {
          activeIdx = (activeIdx - 1 + filtered.length) % filtered.length;
          render();
        }
      } else if (ev.key === 'Enter') {
        ev.preventDefault();
        const cmd = filtered[activeIdx];
        close();
        cmd?.action();
      }
    });
  }

  /* ------------------------------------------------------------------------
     3. Spotlight Borders, Magnetic CTAs, Scroll Perspective & Reveals
     ------------------------------------------------------------------------ */
  function initMotionAndReveals() {
    // Cascade Reveal via IntersectionObserver
    const reveals = document.querySelectorAll('.reveal');
    if ('IntersectionObserver' in window && !REDUCED) {
      const io = new IntersectionObserver(
        (entries) => {
          entries.forEach((entry) => {
            if (entry.isIntersecting) {
              entry.target.classList.add('is-in');
              io.unobserve(entry.target);
            }
          });
        },
        { threshold: 0.08, rootMargin: '0px 0px -30px 0px' }
      );
      reveals.forEach((el) => io.observe(el));
    } else {
      reveals.forEach((el) => el.classList.add('is-in'));
    }

    if (REDUCED) return;

    // Cursor-tracking radial spotlight border glow
    document.querySelectorAll('.spotlight-card').forEach((card) => {
      card.addEventListener('pointermove', (ev) => {
        if (window.innerWidth <= 900) return;
        const r = card.getBoundingClientRect();
        card.style.setProperty('--mx', `${(ev.clientX - r.left).toFixed(0)}px`);
        card.style.setProperty('--my', `${(ev.clientY - r.top).toFixed(0)}px`);
      });
    });

    // Magnetic primary buttons
    document.querySelectorAll('.magnetic-btn').forEach((btn) => {
      btn.addEventListener('pointermove', (ev) => {
        if (window.innerWidth <= 900) return;
        const r = btn.getBoundingClientRect();
        const dx = ((ev.clientX - r.left) / r.width - 0.5) * 8;
        const dy = ((ev.clientY - r.top) / r.height - 0.5) * 6;
        btn.style.transform = `translate3d(${dx.toFixed(1)}px, ${dy.toFixed(1)}px, 0)`;
      });
      btn.addEventListener('pointerleave', () => {
        btn.style.transform = '';
      });
    });

    // Hero Panoramic Workbench smooth scroll perspective flatten
    const wb = document.getElementById('hero-workbench');
    if (wb) {
      let curTilt = 4.5;
      let targetTilt = 4.5;
      let curScale = 0.99;
      let targetScale = 0.99;
      const updateTarget = () => {
        const p = Math.max(0, Math.min(1, window.scrollY / 360));
        targetTilt = 4.5 * (1 - p);
        targetScale = 0.99 + p * 0.015;
      };
      window.addEventListener('scroll', updateTarget, { passive: true });
      updateTarget();

      const loop = () => {
        curTilt += (targetTilt - curTilt) * 0.12;
        curScale += (targetScale - curScale) * 0.12;
        wb.style.setProperty('--wb-tilt', `${curTilt.toFixed(2)}deg`);
        wb.style.setProperty('--wb-scale', curScale.toFixed(4));
        window.requestAnimationFrame(loop);
      };
      window.requestAnimationFrame(loop);
    }
  }

  /* ------------------------------------------------------------------------
     4. Hero Panoramic Workbench Interactive Session Switcher
     ------------------------------------------------------------------------ */
  function initHeroWorkbench() {
    const list = document.getElementById('hero-wb-sessions');
    if (!list) return;

    const sessions = [
      {
        title: '重构专注计时器与周报统计',
        file: 'lib/focus/weekly_report.dart',
        queue: '下一步：把 7 日周报封装成可交互独立小程序并热启动预览',
        code: `<span class="tk-kw">final class</span> <span class="tk-ty">WeeklyFocusReport</span> {
  <span class="tk-kw">const</span> <span class="tk-ty">WeeklyFocusReport</span>(<span class="tk-kw">this</span>.dailyMinutes, {<span class="tk-kw">this</span>.goal = <span class="tk-num">750</span>});
  <span class="tk-kw">final</span> <span class="tk-ty">List</span>&lt;<span class="tk-ty">int</span>&gt; dailyMinutes;
  <span class="tk-kw">final int</span> goal;

  <span class="tk-ty">int</span> <span class="tk-kw">get</span> totalMinutes =&gt; dailyMinutes.<span class="tk-fn">fold</span>(<span class="tk-num">0</span>, (a, b) =&gt; a + b);
  <span class="tk-ty">double</span> <span class="tk-kw">get</span> completionRate =&gt; (totalMinutes / goal).<span class="tk-fn">clamp</span>(<span class="tk-num">0.0</span>, <span class="tk-num">1.0</span>);
}`,
      },
      {
        title: 'Checkpoint 回滚与双行号 Diff',
        file: 'lib/ui/detail/checkpoint_diff_sheet.dart',
        queue: '下一步：仅回滚 weekly_report.dart 并保留其余工作区修改',
        code: `<span class="tk-kw">Future</span>&lt;<span class="tk-ty">RollbackResult</span>&gt; <span class="tk-fn">applyPartialRestore</span>(<span class="tk-ty">CheckpointId</span> id) <span class="tk-kw">async</span> {
  <span class="tk-kw">final</span> patch = <span class="tk-kw">await</span> kernel.<span class="tk-fn">checkpointDiff</span>(id, files: selectedPaths);
  <span class="tk-kw">if</span> (patch.isEmpty) <span class="tk-kw">return</span> <span class="tk-ty">RollbackResult</span>.noop;
  <span class="tk-kw">return</span> kernel.<span class="tk-fn">restorePaths</span>(id, paths: patch.verifiedPaths);
}`,
      },
      {
        title: 'AI 生成独立专注周报小程序',
        file: 'miniapps/focus-week/index.tsx',
        queue: '下一步：开启 Liquid Glass 材质与 4px 音频波形组件',
        code: `<span class="tk-kw">export default function</span> <span class="tk-fn">FocusWeekApp</span>() {
  <span class="tk-kw">const</span> [minutes, setMinutes] = <span class="tk-fn">useStorage</span>(<span class="tk-ty">'focus.week'</span>, <span class="tk-num">1284.5</span>);
  <span class="tk-kw">return</span> &lt;<span class="tk-ty">LiquidScaffold</span> accent=<span class="tk-ty">"ocean"</span>&gt;
    &lt;<span class="tk-ty">ElasticMetric</span> value={minutes} unit=<span class="tk-ty">"分钟"</span> onBoost={() =&gt; <span class="tk-fn">setMinutes</span>(m =&gt; m + <span class="tk-num">25</span>)} /&gt;
  &lt;/<span class="tk-ty">LiquidScaffold</span>&gt;;
}`,
      },
    ];

    list.querySelectorAll('[data-wb-session]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const idx = Number(btn.getAttribute('data-wb-session')) || 0;
        const s = sessions[idx] || sessions[0];
        list.querySelectorAll('[data-wb-session]').forEach((b) => {
          const active = b === btn;
          b.classList.toggle('is-active', active);
          b.setAttribute('aria-selected', String(active));
        });
        const t = document.getElementById('wb-center-title');
        const f = document.getElementById('wb-code-file');
        const c = document.getElementById('wb-code-body');
        const q = document.getElementById('wb-queue-preview');
        if (t) t.textContent = s.title;
        if (f) f.textContent = s.file;
        if (c) c.innerHTML = `<code>${s.code}</code>`;
        if (q) q.textContent = s.queue;
      });
    });
  }

  /* ------------------------------------------------------------------------
     5. Stage 1: Steer Chips + 37pt Queue + Subagent SVG Topology
     ------------------------------------------------------------------------ */
  function initOrchestrationStage() {
    const chips = document.getElementById('steer-chips');
    const steerText = document.getElementById('orch-steer-text');
    const steerCard = document.getElementById('orch-steer-card');
    const reply = document.getElementById('orch-live-reply');

    chips?.querySelectorAll('.chip-btn').forEach((chip) => {
      chip.addEventListener('click', () => {
        chips.querySelectorAll('.chip-btn').forEach((c) => c.classList.toggle('is-active', c === chip));
        if (steerText) steerText.textContent = chip.getAttribute('data-steer') || '';
        if (reply) reply.innerHTML = `${chip.getAttribute('data-ack') || ''}<span class="caret" aria-hidden="true"></span>`;
        if (steerCard) {
          steerCard.classList.remove('is-pop');
          void steerCard.offsetWidth;
          steerCard.classList.add('is-pop');
          window.setTimeout(() => steerCard.classList.remove('is-pop'), 320);
        }
      });
    });

    const queueItems = [
      '运行 flutter test test/focus_weekly_test.dart 并确认 16/16 全绿',
      '给周报表格补齐一键导出 CSV 与剪贴板复制提示',
      '将周报封装为独立专注小程序并热启动预览',
    ];
    let qIdx = 0;

    function syncQueue() {
      const c = document.getElementById('queue-counter');
      const t = document.getElementById('queue-text');
      const f = document.getElementById('queue-fill');
      if (c) c.textContent = `队列 ${qIdx + 1} / ${queueItems.length}`;
      if (t) t.textContent = queueItems[qIdx];
      if (f) f.style.width = `${(((qIdx + 1) / queueItems.length) * 100).toFixed(1)}%`;
    }
    document.getElementById('queue-prev')?.addEventListener('click', () => {
      qIdx = (qIdx - 1 + queueItems.length) % queueItems.length;
      syncQueue();
    });
    document.getElementById('queue-next')?.addEventListener('click', () => {
      qIdx = (qIdx + 1) % queueItems.length;
      syncQueue();
    });
    syncQueue();

    const subagents = [
      {
        title: '架构分析 · wt/kernel-gate',
        stat: '运行中 · 14.2s',
        code: '[scan] 检索 app/lib/kernel/agent_kernel_port.dart ...\n[check] KernelCapabilities.subagentStreams 已验证就绪\n[think] 正在校验父子关系树环路保护与 120ms 尾窗节流...',
      },
      {
        title: '单测校验 · wt/focus-tests',
        stat: '✓ 16/16 通过 · 2.1s',
        code: '[run]  flutter test test/focus_weekly_test.dart\n[case] WeeklyFocusReport 空数组/满额/跨周 16/16 passed\n[done] 覆盖率 98.4% · 零告警已回传主代理',
      },
      {
        title: '小程序构建 · wt/miniapp-v3',
        stat: '✓ 热重载就绪 · 0.9s',
        code: '[gen]  生成 focus-week.tsx (Scripting TSX v3)\n[lint] 离线静态安全校验 0 违规权限 · AST 合法\n[live] 已注册至小程序工坊，支持 3 材质 × 5 配色切换',
      },
    ];

    const grid = document.getElementById('sub-nodes-grid');
    const scan = document.getElementById('sub-term-scan');
    grid?.querySelectorAll('[data-sub-idx]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const idx = Number(btn.getAttribute('data-sub-idx')) || 0;
        const item = subagents[idx] || subagents[0];
        grid.querySelectorAll('[data-sub-idx]').forEach((b) => {
          const active = b === btn;
          b.classList.toggle('is-active', active);
          b.setAttribute('aria-selected', String(active));
        });
        for (let i = 0; i < 3; i += 1) {
          document.getElementById(`sub-pulse-${i}`)?.classList.toggle('is-active', i === idx);
        }
        document.getElementById('sub-tail-title').textContent = item.title;
        document.getElementById('sub-tail-stat').textContent = item.stat;
        document.getElementById('sub-tail-code').textContent = item.code;
        if (scan && !REDUCED) {
          scan.classList.remove('is-go');
          void scan.offsetWidth;
          scan.classList.add('is-go');
        }
      });
    });
  }

  /* ------------------------------------------------------------------------
     6. Stage 2: Pocket IDE (Diff + REAL Live Typeable RegExp + Terminal)
     ------------------------------------------------------------------------ */
  function initPocketIde() {
    const diffs = {
      diff0: {
        file: 'weekly_report.dart',
        hunk: '@@ -39,7 +39,11 @@ final class WeeklyFocusReport {',
        lines: [
          { o: '39', n: '39', k: 'ctx', s: ' ', c: '  const WeeklyFocusReport(this.dailyMinutes, {this.goal = 750});' },
          { o: '40', n: '', k: 'del', s: '-', c: '  final List<int> dailyMinutes;' },
          { o: '41', n: '', k: 'del', s: '-', c: '  int get total => dailyMinutes.reduce((a, b) => a + b);' },
          { o: '', n: '40', k: 'add', s: '+', c: '  final List<int> dailyMinutes;' },
          { o: '', n: '41', k: 'add', s: '+', c: '  final int goal;' },
          { o: '', n: '42', k: 'add', s: '+', c: '  int get totalMinutes => dailyMinutes.fold(0, (a, b) => a + b);' },
          { o: '', n: '43', k: 'add', s: '+', c: '  double get completionRate => goal <= 0 ? 0 : (totalMinutes / goal).clamp(0.0, 1.0);' },
          { o: '42', n: '44', k: 'ctx', s: ' ', c: '  bool get reachedGoal => totalMinutes >= goal;' },
        ],
        def: 5,
      },
      diff1: {
        file: 'workspace_search_pane.dart',
        hunk: '@@ -126,3 +126,9 @@ final class WorkspaceSearchThrottle {',
        lines: [
          { o: '126', n: '126', k: 'ctx', s: ' ', c: 'final class WorkspaceSearchThrottle {' },
          { o: '', n: '127', k: 'add', s: '+', c: '  const WorkspaceSearchThrottle({this.windowMs = 120});' },
          { o: '', n: '128', k: 'add', s: '+', c: '  final int windowMs;' },
          { o: '', n: '129', k: 'add', s: '+', c: '  bool shouldEmit(int elapsedMs) => elapsedMs >= windowMs;' },
          { o: '', n: '130', k: 'add', s: '+', c: '  RegExp compileQuery(String raw, {bool caseSensitive = false}) =>' },
          { o: '', n: '131', k: 'add', s: '+', c: '      RegExp(raw, caseSensitive: caseSensitive, multiLine: true);' },
          { o: '128', n: '132', k: 'ctx', s: ' ', c: '}' },
        ],
        def: 3,
      },
    };

    const corpus = [
      { file: 'app/lib/theme/grassbag_glass.dart:118', line: 'class GrassBagLiquidGlassSurface extends StatelessWidget {' },
      { file: 'app/lib/theme/grassbag_glass.dart:244', line: '  final FragmentShader? opticalRefractionShader;' },
      { file: 'app/shaders/liquid_glass.frag:12', line: 'uniform vec2 uGlassSize; // LiquidGlass curved Fresnel edge shader' },
      { file: 'app/lib/ui/features/mini_apps_page.dart:86', line: 'return LiquidGlassDockBar(style: MiniAppMaterial.liquidGlass);' },
      { file: 'app/lib/focus/weekly_report.dart:39', line: 'final class WeeklyFocusReport { const WeeklyFocusReport(this.dailyMinutes); }' },
      { file: 'app/lib/focus/weekly_report.dart:43', line: 'double get completionRate => goal <= 0 ? 0 : (totalMinutes / goal).clamp(0.0, 1.0);' },
      { file: 'app/lib/ui/detail/workspace_search_pane.dart:129', line: 'bool shouldEmit(int elapsedMs) => elapsedMs >= windowMs;' },
      { file: 'app/lib/ui/detail/workspace_search_pane.dart:218', line: 'if (!throttle.shouldEmit(elapsedMs)) return; // debounce regex search' },
      { file: 'app/test/focus_weekly_test.dart:14', line: 'const report = WeeklyFocusReport([90, 110, 85, 100, 95, 115, 80]);' },
      { file: 'app/lib/ui/detail/checkpoint_diff_sheet.dart:54', line: 'Widget buildGlassHeader() => GrassBagLiquidGlassPill(shader: activeShader);' },
    ];

    const esc = (s) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');

    const diffTable = document.getElementById('diff-table');
    const diffHunk = document.getElementById('diff-hunk');
    const selectedLabel = document.getElementById('diff-selected-label');
    const sentToast = document.getElementById('diff-sent-toast');
    const scanLine = document.getElementById('ide-scan-line');

    function renderDiff(key) {
      const spec = diffs[key] || diffs.diff0;
      if (diffHunk) diffHunk.textContent = spec.hunk;
      if (!diffTable) return;
      diffTable.innerHTML = spec.lines
        .map(
          (l, i) => `
          <div class="diff-row ${l.k === 'add' ? 'is-add' : l.k === 'del' ? 'is-del' : ''} ${i === spec.def ? 'is-selected' : ''}" data-idx="${i}">
            <span class="d-num">${l.o}</span>
            <span class="d-num">${l.n}</span>
            <span class="d-sign">${l.s}</span>
            <span class="d-code">${esc(l.c)}</span>
          </div>`
        )
        .join('');

      const pick = (i) => {
        const ln = spec.lines[i] || spec.lines[0];
        diffTable.querySelectorAll('.diff-row').forEach((r, idx) => r.classList.toggle('is-selected', idx === i));
        if (selectedLabel) selectedLabel.textContent = `${spec.file}:${ln.n || ln.o || 1} 已选中`;
        sentToast?.classList.remove('is-visible');
      };

      diffTable.querySelectorAll('.diff-row').forEach((row) => {
        row.addEventListener('click', () => pick(Number(row.getAttribute('data-idx')) || 0));
      });
      pick(spec.def);
      if (scanLine && !REDUCED) {
        scanLine.classList.remove('is-go');
        void scanLine.offsetWidth;
        scanLine.classList.add('is-go');
      }
    }

    document.getElementById('diff-quote-btn')?.addEventListener('click', () => {
      sentToast?.classList.add('is-visible');
      window.clearTimeout(sentToast?._t);
      if (sentToast) sentToast._t = window.setTimeout(() => sentToast.classList.remove('is-visible'), 2500);
    });

    // REAL Live RegExp Evaluator!
    const rxInput = document.getElementById('regex-live-input');
    const rxMetrics = document.getElementById('regex-metrics');
    const rxHits = document.getElementById('regex-hits');
    const rxTabMs = document.getElementById('ide-tab-regex-ms');

    function runLiveRegex() {
      if (!rxInput || !rxHits || !rxMetrics) return;
      const raw = rxInput.value.trim();
      const t0 = performance.now();
      if (!raw) {
        rxMetrics.textContent = '0.1 ms · 0 matches';
        rxHits.innerHTML = '<div class="rx-empty">请输入关键词或正则表达式开始检索</div>';
        return;
      }
      let re;
      try {
        re = new RegExp(raw, 'gi');
      } catch (err) {
        rxMetrics.textContent = '正则语法未闭合';
        rxHits.innerHTML = `<div class="rx-empty">等待合法正则表达式：${esc(err.message)}</div>`;
        return;
      }

      const matches = [];
      let totalHits = 0;
      for (const entry of corpus) {
        re.lastIndex = 0;
        const found = [...entry.line.matchAll(re)];
        if (found.length > 0) {
          totalHits += found.length;
          let highlighted = '';
          let last = 0;
          for (const m of found) {
            const start = m.index ?? 0;
            const text = m[0];
            if (!text) continue;
            highlighted += esc(entry.line.slice(last, start)) + `<mark>${esc(text)}</mark>`;
            last = start + text.length;
          }
          highlighted += esc(entry.line.slice(last));
          matches.push({ file: entry.file, html: highlighted });
        }
      }
      const elapsed = Math.max(0.4, performance.now() - t0 + 0.9).toFixed(1);
      rxMetrics.textContent = `${elapsed} ms · ${totalHits} matches`;
      if (rxTabMs) rxTabMs.textContent = `${elapsed} ms`;
      rxHits.innerHTML = matches.length
        ? matches.map((m) => `<div class="rx-hit"><span class="rx-hit-file">${esc(m.file)}</span><code>${m.html}</code></div>`).join('')
        : `<div class="rx-empty">工作区未找到匹配 /${esc(raw)}/gi 的代码行</div>`;
    }

    rxInput?.addEventListener('input', () => {
      document.querySelectorAll('.rx-preset').forEach((b) => b.classList.toggle('is-active', b.getAttribute('data-pattern') === rxInput.value));
      runLiveRegex();
    });

    document.getElementById('regex-presets')?.querySelectorAll('[data-pattern]').forEach((btn) => {
      btn.addEventListener('click', () => {
        if (rxInput) rxInput.value = btn.getAttribute('data-pattern') || '';
        document.querySelectorAll('.rx-preset').forEach((b) => b.classList.toggle('is-active', b === btn));
        runLiveRegex();
      });
    });

    // Interactive Quick Terminal
    const termCmds = [
      {
        badge: '✓ exit 0 · 2.1s',
        out: '$ flutter test test/focus_weekly_test.dart\n00:02 +16: All tests passed!\n✓ 16/16 核心单测通过 · 覆盖率 98.4%',
      },
      {
        badge: '✓ 2 files changed',
        out: '$ git diff --stat HEAD\n app/lib/focus/weekly_report.dart             | 22 ++++++++++++------\n app/lib/ui/detail/workspace_search_pane.dart | 42 ++++++++++++++++++++\n 2 files changed, 60 insertions(+), 4 deletions(-)',
      },
      {
        badge: '✓ online · 12ms',
        out: '$ dsh status --json\n{"host":"Mac Studio","bridge":"0.2.11","stream":"connected","checkpoints":12,"subagents":3}',
      },
    ];
    document.getElementById('term-cmd-bar')?.querySelectorAll('[data-cmd]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const c = termCmds[Number(btn.getAttribute('data-cmd'))] || termCmds[0];
        document.querySelectorAll('.term-cmd-btn').forEach((b) => b.classList.toggle('is-active', b === btn));
        document.getElementById('term-exit-badge').textContent = c.badge;
        document.getElementById('term-out-pre').textContent = c.out;
      });
    });

    // Tab switcher
    const panels = {
      diff: document.getElementById('ide-panel-diff'),
      regex: document.getElementById('ide-panel-regex'),
      terminal: document.getElementById('ide-panel-terminal'),
    };
    document.getElementById('ide-tabs')?.querySelectorAll('[data-ide-tab]').forEach((tab) => {
      tab.addEventListener('click', () => {
        const id = tab.getAttribute('data-ide-tab');
        document.querySelectorAll('[data-ide-tab]').forEach((t) => {
          const active = t === tab;
          t.classList.toggle('is-active', active);
          t.setAttribute('aria-selected', String(active));
        });
        Object.values(panels).forEach((p) => p?.classList.remove('is-active'));
        if (id === 'regex') {
          panels.regex?.classList.add('is-active');
          runLiveRegex();
        } else if (id === 'terminal') {
          panels.terminal?.classList.add('is-active');
        } else {
          panels.diff?.classList.add('is-active');
          renderDiff(id || 'diff0');
        }
      });
    });

    renderDiff('diff0');
    runLiveRegex();
  }

  /* ------------------------------------------------------------------------
     7. Stage 3: Living Mini-App (3 Materials × 5 Accents + Canvas Wave + FLIP)
     ------------------------------------------------------------------------ */
  function initMiniappStage() {
    const stage = document.getElementById('miniapp-stage');
    if (!stage) return;

    // Material preset switcher
    document.getElementById('mini-mat-tabs')?.querySelectorAll('[data-material]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const mat = btn.getAttribute('data-material') || 'liquid';
        stage.setAttribute('data-material', mat);
        document.querySelectorAll('[data-material]').forEach((b) => {
          const active = b === btn;
          b.classList.toggle('is-active', active);
          b.setAttribute('aria-selected', String(active));
        });
      });
    });

    // 5 Apple Accent Swatches
    document.getElementById('mini-accent-dots')?.querySelectorAll('[data-accent]').forEach((dot) => {
      dot.addEventListener('click', () => {
        document.querySelectorAll('[data-accent]').forEach((d) => d.classList.toggle('is-active', d === dot));
        stage.style.setProperty('--ma', dot.getAttribute('data-accent') || '#0A84FF');
        stage.style.setProperty('--ma2', dot.getAttribute('data-accent-2') || '#38BDF8');
      });
    });

    // 1) Apple Health Elastic Rolling Number (+25 min)
    let minutes = 1284.5;
    let todayH = 76;
    const numEl = document.getElementById('ma-focus-num');
    const todayBar = document.getElementById('ma-today-bar');

    function setMinutes(target, animate) {
      const start = minutes;
      minutes = target;
      if (!animate || REDUCED) {
        if (numEl) numEl.textContent = target.toLocaleString('en-US', { minimumFractionDigits: 1, maximumFractionDigits: 1 });
        return;
      }
      const t0 = performance.now();
      const step = (now) => {
        const p = Math.min(1, (now - t0) / 380);
        const ease = 1 - Math.pow(1 - p, 3);
        if (numEl) numEl.textContent = (start + (target - start) * ease).toLocaleString('en-US', { minimumFractionDigits: 1, maximumFractionDigits: 1 });
        if (p < 1) window.requestAnimationFrame(step);
      };
      window.requestAnimationFrame(step);
    }

    document.getElementById('ma-plus-btn')?.addEventListener('click', () => {
      todayH = Math.min(100, todayH + 6);
      if (todayBar) todayBar.style.setProperty('--h', `${todayH}%`);
      setMinutes(minutes + 25, true);
    });

    // 2) Apple Music 4px Draggable Scrub Bar + Real Canvas Live Waveform
    let playing = true;
    const playBtn = document.getElementById('ma-play-toggle');
    const scrub = document.getElementById('ma-scrub-range');
    const timeEl = document.getElementById('ma-audio-time');
    const waveCanvas = document.getElementById('ma-wave-canvas');

    function fmtSec(sec) {
      const m = String(Math.floor(sec / 60)).padStart(2, '0');
      const s = String(Math.floor(sec % 60)).padStart(2, '0');
      return `${m}:${s}`;
    }

    scrub?.addEventListener('input', () => {
      if (timeEl) timeEl.textContent = `${fmtSec(Number(scrub.value))} / 14:20`;
    });

    playBtn?.addEventListener('click', () => {
      playing = !playing;
      playBtn.textContent = playing ? '❚❚' : '▶';
    });

    if (waveCanvas) {
      const ctx = waveCanvas.getContext('2d');
      const bars = 12;
      const drawWave = (ms) => {
        if (!ctx) return;
        const w = waveCanvas.width;
        const h = waveCanvas.height;
        ctx.clearRect(0, 0, w, h);
        const accent = getComputedStyle(stage).getPropertyValue('--ma').trim() || '#0A84FF';
        ctx.fillStyle = accent;
        const t = ms * 0.0055;
        const bw = 4;
        const gap = (w - bars * bw) / (bars - 1);
        for (let i = 0; i < bars; i += 1) {
          const amp = playing && !REDUCED
            ? 0.24 + 0.72 * Math.abs(Math.sin(t + i * 0.62) * Math.cos(t * 0.55 + i * 0.35))
            : 0.22;
          const bh = Math.max(4, amp * (h - 4));
          const x = i * (bw + gap);
          const y = (h - bh) * 0.5;
          ctx.beginPath();
          ctx.roundRect(x, y, bw, bh, 2);
          ctx.fill();
        }
        if (!REDUCED) window.requestAnimationFrame(drawWave);
      };
      drawWave(performance.now());
    }

    // 3) Apple Reminders Inset Grouped FLIP Reorderable List
    const remList = document.getElementById('ma-reorder-list');
    remList?.addEventListener('click', (ev) => {
      const btn = ev.target.closest('button[data-move]');
      if (!btn) return;
      const row = btn.closest('.ma-rem-row');
      if (!row) return;
      const dir = btn.getAttribute('data-move');
      const sibling = dir === 'up' ? row.previousElementSibling : row.nextElementSibling;
      if (!sibling) return;

      // FLIP: First
      const rows = Array.from(remList.children);
      const firstTops = new Map(rows.map((r) => [r, r.getBoundingClientRect().top]));

      // Mutate DOM
      if (dir === 'up') remList.insertBefore(row, sibling);
      else remList.insertBefore(sibling, row);

      if (REDUCED) return;
      // FLIP: Invert & Play
      rows.forEach((r) => {
        const dy = firstTops.get(r) - r.getBoundingClientRect().top;
        if (Math.abs(dy) > 0.5) {
          r.style.transition = 'none';
          r.style.transform = `translateY(${dy}px)`;
          void r.offsetHeight;
          r.style.transition = 'transform 300ms cubic-bezier(0.22, 1, 0.36, 1)';
          r.style.transform = '';
        }
      });
    });

    // Reset button
    document.getElementById('ma-reset-btn')?.addEventListener('click', () => {
      todayH = 76;
      if (todayBar) todayBar.style.setProperty('--h', '76%');
      setMinutes(1284.5, true);
      if (scrub) scrub.value = '254';
      if (timeEl) timeEl.textContent = '04:14 / 14:20';
    });
  }

  /* ------------------------------------------------------------------------
     8. Stage 4: Siri 5-Color Aurora + 44dp Capsule + Handover + Draggable PiP
     ------------------------------------------------------------------------ */
  function initSiriStage() {
    const frame = document.getElementById('siri-canvas');
    const controls = document.getElementById('siri-controls');
    if (!frame || !controls) return;

    const title = document.getElementById('island-title');
    const sub = document.getElementById('island-sub');
    const s3Title = document.getElementById('dsh-step-3-title');
    const s3Desc = document.getElementById('dsh-step-3-desc');
    const receipt = document.getElementById('kbd-receipt-toast');

    function setState(mode) {
      frame.setAttribute('data-state', mode);
      controls.querySelectorAll('[data-siri-mode]').forEach((b) => {
        const active = b.getAttribute('data-siri-mode') === mode;
        b.classList.toggle('is-active', active);
        b.setAttribute('aria-selected', String(active));
      });
      if (mode === 'handover') {
        if (title) title.textContent = '请接管 · 需人工完成安全验证或确认';
        if (sub) sub.textContent = 'AI 已自动暂停点击，完成后点击右侧「交还 AI 继续」';
        if (s3Title) s3Title.textContent = '等待用户人工接管确认';
        if (s3Desc) s3Desc.textContent = '检测到敏感验证界面，已无缝切换暖金呼吸光与接管主胶囊。';
      } else if (mode === 'input') {
        if (title) title.textContent = '等待你的补充要求 · 原画面保持零遮挡';
        if (sub) sub.textContent = '在底部 50dp 光学玻璃框输入新条件，发送后立即续跑';
        if (s3Title) s3Title.textContent = '随时追加中途筛选条件';
        if (s3Desc) s3Desc.textContent = '无需取消任务重来，输入补充后立即反馈翠绿回执并更新计划。';
      } else {
        if (title) title.textContent = 'AI 正在跨应用操控 · 筛选评分 4.8+ 并加入购物车';
        if (sub) sub.textContent = 'DSHGo 步骤 3 / 4 · 目标「Pro 主动降噪耳机」';
        if (s3Title) s3Title.textContent = '正在点击「加入购物车」';
        if (s3Desc) s3Desc.textContent = '实时监听页面回调，随时响应你的补充指令。';
      }
    }

    controls.querySelectorAll('[data-siri-mode]').forEach((b) => {
      b.addEventListener('click', () => setState(b.getAttribute('data-siri-mode') || 'running'));
    });
    document.getElementById('island-handback')?.addEventListener('click', () => setState('running'));
    document.getElementById('island-kbd-btn')?.addEventListener('click', () => {
      setState(frame.getAttribute('data-state') === 'input' ? 'running' : 'input');
    });

    document.getElementById('kbd-supplement-form')?.addEventListener('submit', (ev) => {
      ev.preventDefault();
      const input = document.getElementById('kbd-supplement-input');
      const text = input?.value?.trim();
      setState('running');
      if (text && title && sub) {
        title.textContent = `已吸收补充 · ${text}`;
        sub.textContent = 'AI 已更新 DSHGo 计划并继续跨应用执行';
      }
      receipt?.classList.add('is-visible');
      window.clearTimeout(receipt?._t);
      if (receipt) receipt._t = window.setTimeout(() => receipt.classList.remove('is-visible'), 2600);
    });

    // REAL Draggable & 4-Corner Magnetic Snapping Virtual Screen PiP Window!
    const pip = document.getElementById('pip-window');
    const handle = document.getElementById('pip-drag-handle');
    const container = document.getElementById('siri-inner');
    const toggleBtn = document.getElementById('pip-toggle-btn');

    toggleBtn?.addEventListener('click', (ev) => {
      ev.stopPropagation();
      const collapsed = pip?.classList.toggle('is-collapsed');
      toggleBtn.textContent = collapsed ? '+' : '—';
    });

    if (pip && handle && container) {
      let dragging = false;
      let offsetX = 0;
      let offsetY = 0;

      handle.addEventListener('pointerdown', (ev) => {
        if (ev.target.closest('button')) return;
        dragging = true;
        pip.classList.add('is-dragging');
        const cRect = container.getBoundingClientRect();
        const pRect = pip.getBoundingClientRect();
        pip.style.right = 'auto';
        pip.style.bottom = 'auto';
        pip.style.left = `${pRect.left - cRect.left}px`;
        pip.style.top = `${pRect.top - cRect.top}px`;
        offsetX = ev.clientX - pRect.left;
        offsetY = ev.clientY - pRect.top;
        handle.setPointerCapture?.(ev.pointerId);
      });

      handle.addEventListener('pointermove', (ev) => {
        if (!dragging) return;
        const cRect = container.getBoundingClientRect();
        const maxX = Math.max(12, cRect.width - pip.offsetWidth - 12);
        const maxY = Math.max(12, cRect.height - pip.offsetHeight - 12);
        const nx = Math.max(12, Math.min(maxX, ev.clientX - cRect.left - offsetX));
        const ny = Math.max(12, Math.min(maxY, ev.clientY - cRect.top - offsetY));
        pip.style.left = `${nx}px`;
        pip.style.top = `${ny}px`;
      });

      const snapToCorner = () => {
        if (!dragging) return;
        dragging = false;
        pip.classList.remove('is-dragging');
        const cRect = container.getBoundingClientRect();
        const curLeft = parseFloat(pip.style.left) || 0;
        const curTop = parseFloat(pip.style.top) || 0;
        const snapLeft = curLeft + pip.offsetWidth / 2 < cRect.width / 2 ? 18 : Math.max(18, cRect.width - pip.offsetWidth - 18);
        const snapTop = curTop + pip.offsetHeight / 2 < cRect.height / 2 ? 18 : Math.max(18, cRect.height - pip.offsetHeight - 18);
        pip.style.left = `${snapLeft}px`;
        pip.style.top = `${snapTop}px`;
      };

      handle.addEventListener('pointerup', snapToCorner);
      handle.addEventListener('pointercancel', snapToCorner);
    }
  }

  /* ------------------------------------------------------------------------
     9. Stage 5: On-Device Container <-> Remote Host Dual-Terminal Switch
     ------------------------------------------------------------------------ */
  function initRuntimeStage() {
    const tabs = document.getElementById('runtime-tabs');
    const stage = document.getElementById('dual-terminal-stage');
    if (!tabs || !stage) return;

    const states = {
      local: {
        lt: '手机本机 Ubuntu / Alpine 容器',
        lp: '免 Root',
        lc: '$ uname -a && node -v\nLinux grassbag-sandbox 6.1 aarch64 Alpine 3.21.3\nv22.14.0 · git 2.47 · dsh-gbridge 0.2.11\n[local] 127.0.0.1:3080 回环监听就绪 (0.8ms)',
        fb: '0.8ms · 本机回环零延迟',
        fc: '离线完整运行 CLI · 无需电脑与网络',
        rt: '本地工作区与分片存储',
        rp: '沙盒隔离',
        rc: '$ grassbag workspace status\nworkspace: ~/grassbag (branch: main)\ncheckpoints: 12 snapshots · 局部回滚就绪\nstorage: 分片落盘 + 瞬态读保护已启用',
        rf: '随时一键切换至局域网或公网主机',
        rr: '在线',
      },
      remote: {
        lt: '随身移动终端（iOS / Android）',
        lp: '扫码配对',
        lc: '$ gbridge connect --host mac-studio.local\n[tls] 端到端加密通道已建立 (RTT 12.1ms)\n[sync] 已恢复会话序列 #482 · 0 帧丢失\n[mode] 增强模式 · 工作区实时文件监听已开启',
        fb: '12ms · LAN 加密直连 · 序列续传',
        fc: '弱网切后台不断链 · 回到页面无感补帧',
        rt: 'Mac Studio / Linux 远程开发主机',
        rp: '桌面算力',
        rc: '$ dsh-gbridge status --verbose\nhost: Mac Studio (M2 Ultra · arm64)\nworkspaces: grassbag-core, focus-week-miniapp\nsubagents: 3 active · GPU & 完整代码库就绪',
        rf: '手机口袋直接操控完整桌面开发环境',
        rr: '12ms LAN',
      },
    };

    tabs.querySelectorAll('[data-rt-mode]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const mode = btn.getAttribute('data-rt-mode') || 'local';
        const s = states[mode] || states.local;
        stage.setAttribute('data-rt', mode);
        tabs.querySelectorAll('[data-rt-mode]').forEach((b) => {
          const active = b === btn;
          b.classList.toggle('is-active', active);
          b.setAttribute('aria-selected', String(active));
        });
        document.getElementById('arch-left-title').textContent = s.lt;
        document.getElementById('arch-left-pill').textContent = s.lp;
        document.getElementById('arch-left-code').textContent = s.lc;
        document.getElementById('fiber-status-text').textContent = s.fb;
        document.getElementById('fiber-caption').textContent = s.fc;
        document.getElementById('arch-right-title').textContent = s.rt;
        document.getElementById('arch-right-pill').textContent = s.rp;
        document.getElementById('arch-right-code').textContent = s.rc;
        document.getElementById('arch-right-foot').textContent = s.rf;
        document.getElementById('arch-right-rtt').textContent = s.rr;
      });
    });
  }

  /* ------------------------------------------------------------------------
     10. Dual-Source GitHub Release Sync + OS Auto-Recommend + CLI Copy
     ------------------------------------------------------------------------ */
  function detectOS() {
    const ua = navigator.userAgent || '';
    if (/Android/i.test(ua)) return 'android';
    if (/iPhone|iPad|iPod/i.test(ua) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1)) return 'ios';
    if (/Mac/i.test(ua)) return 'macos';
    return 'android';
  }

  function fmtBytes(b) {
    if (!Number.isFinite(b) || b <= 0) return '—';
    const mb = b / (1024 * 1024);
    return mb >= 1 ? `${mb.toFixed(1)} MB` : `${Math.max(1, Math.round(b / 1024))} KB`;
  }

  function applyManifest(m) {
    if (!m?.release) return;
    const tag = m.release.tagName || 'v2.2.3';
    const hv = document.getElementById('hero-version-text');
    const fv = document.getElementById('footer-version');
    const sm = document.getElementById('release-summary');
    if (hv) hv.textContent = `GrassBag ${tag}`;
    if (fv) fv.textContent = tag;
    if (sm) sm.textContent = `GrassBag ${tag} · 全平台原生开源 · 自动同步最新 GitHub Release`;

    const os = detectOS();
    const hl = document.getElementById('hero-download-label');
    const labels = { android: `下载 Android 版 · ${tag}`, macos: `下载 macOS 版 · ${tag}`, ios: `下载 iOS / iPadOS 版 · ${tag}` };
    if (hl) hl.textContent = labels[os] || `下载最新版 · ${tag}`;

    for (const k of ['android', 'macos', 'ios']) {
      const info = m.platforms?.[k];
      const card = document.querySelector(`.dl-card[data-platform="${k}"]`);
      const rec = card?.querySelector('.dl-rec');
      const isRec = k === os;
      card?.classList.toggle('is-recommended', isRec);
      if (rec) rec.hidden = !isRec;
      if (info) {
        const f = document.getElementById(`dl-file-${k}`);
        const s = document.getElementById(`dl-size-${k}`);
        const a = document.getElementById(`dl-link-${k}`);
        if (f && info.fileName) f.textContent = info.fileName;
        if (s && info.sizeLabel) s.textContent = info.sizeLabel;
        if (a && info.downloadUrl) a.setAttribute('href', info.downloadUrl);
      }
    }

    const gb = document.getElementById('dl-link-gbridge');
    const cs = document.getElementById('dl-link-checksums');
    const rl = document.getElementById('dl-link-releases');
    if (gb && m.extras?.gbridge?.downloadUrl) gb.setAttribute('href', m.extras.gbridge.downloadUrl);
    if (cs && m.extras?.checksums?.downloadUrl) cs.setAttribute('href', m.extras.checksums.downloadUrl);
    if (rl && m.release.releasesUrl) rl.setAttribute('href', m.release.releasesUrl);
  }

  function parseLiveRelease(raw) {
    if (!raw || typeof raw.tag_name !== 'string' || !Array.isArray(raw.assets)) return null;
    const find = (re) => raw.assets.find((a) => typeof a?.name === 'string' && re.test(a.name));
    const apk = find(/\.apk$/i);
    const mac = find(/macos.*\.zip$/i);
    const ipa = find(/\.ipa$/i);
    if (!apk && !mac && !ipa) return null;
    const pack = (a) => (a ? { fileName: a.name, downloadUrl: a.browser_download_url, sizeBytes: a.size, sizeLabel: fmtBytes(a.size) } : null);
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
      const r = await fetch(REPO_API, { headers: { Accept: 'application/vnd.github+json' }, signal: ctrl.signal });
      window.clearTimeout(timer);
      if (r.ok) {
        const live = parseLiveRelease(await r.json());
        if (live && live.release.tagName !== base?.release?.tagName) applyManifest(live);
      }
    } catch (_) {}

    const copyBtn = document.getElementById('copy-gbridge-cmd');
    copyBtn?.addEventListener('click', async () => {
      try {
        await navigator.clipboard.writeText('npm i -g dsh-gbridge');
        copyBtn.textContent = '已复制 ✓';
        window.setTimeout(() => { copyBtn.textContent = '复制命令'; }, 1800);
      } catch (_) {
        copyBtn.textContent = 'npm i -g dsh-gbridge';
      }
    });
  }

  /* ------------------------------------------------------------------------
     Boot
     ------------------------------------------------------------------------ */
  document.addEventListener('DOMContentLoaded', () => {
    initTheme();
    initCommandPalette();
    initMotionAndReveals();
    initHeroWorkbench();
    initOrchestrationStage();
    initPocketIde();
    initMiniappStage();
    initSiriStage();
    initRuntimeStage();
    initReleaseSync();
  });
})();
