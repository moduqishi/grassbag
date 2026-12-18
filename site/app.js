/**
 * GrassBag v11 — Interactive Product Showcases & Release Hydration
 *
 * Modules:
 *   1. 澄息 (Calm Focus Dial) — 60-tick radial SVG dial + clickable countdown
 *   2. 拾页 (Editorial Quote Card) — interactive quote flipper + bookmark toggle
 *   3. 脉搏 (Habit Tracker) — clickable habits + live 70-cell activity heatmap
 *   4. 微账 (Minimal Ledger) — interactive quick-add + animated 7-day bar chart
 *   5. One-Sentence Mini-App Composer — preset chips + live step feedback
 *   6. 3-State Workbench (多代理协同 / 随身代码台 / 后台虚拟屏 + 一键接管)
 *   7. Release Manifest hydration (./data/latest-release.json) & CLI copy
 */

// ---------------------------------------------------------------------------
// 1. 澄息 · 番茄专注 (Deep Teal Dial)
// ---------------------------------------------------------------------------
(() => {
  const ticksGroup = document.getElementById('calmTicks');
  const progressRing = document.getElementById('calmProgressRing');
  const toggleBtn = document.getElementById('calmToggleBtn');
  const timeEl = document.getElementById('calmTime');
  const stateEl = document.getElementById('calmState');
  const badgeEl = document.getElementById('calmTrackBadge');
  const chips = Array.from(document.querySelectorAll('.calm-chip'));

  if (!toggleBtn || !progressRing || !timeEl) return;

  // Build 60 crisp radial dial tick marks
  if (ticksGroup) {
    const ns = 'http://www.w3.org/2000/svg';
    for (let i = 0; i < 60; i += 1) {
      const major = i % 5 === 0;
      const angle = (i * 6 * Math.PI) / 180;
      const rOuter = 104;
      const rInner = major ? 96 : 99.5;
      const line = document.createElementNS(ns, 'line');
      line.setAttribute('x1', String(110 + Math.cos(angle) * rInner));
      line.setAttribute('y1', String(110 + Math.sin(angle) * rInner));
      line.setAttribute('x2', String(110 + Math.cos(angle) * rOuter));
      line.setAttribute('y2', String(110 + Math.sin(angle) * rOuter));
      line.setAttribute('stroke', major ? 'rgba(13, 110, 110, 0.42)' : 'rgba(13, 110, 110, 0.16)');
      line.setAttribute('stroke-width', major ? '2' : '1.2');
      line.setAttribute('stroke-linecap', 'round');
      ticksGroup.appendChild(line);
    }
  }

  const CIRC = 2 * Math.PI * 88;
  let totalSec = 25 * 60;
  let remainSec = totalSec;
  let running = false;
  let timer = null;

  function render() {
    const mm = String(Math.floor(remainSec / 60)).padStart(2, '0');
    const ss = String(remainSec % 60).padStart(2, '0');
    timeEl.textContent = `${mm}:${ss}`;
    const frac = 1 - remainSec / totalSec;
    progressRing.style.strokeDashoffset = String(CIRC * frac);
    toggleBtn.classList.toggle('is-running', running);
    stateEl.textContent = running ? '专注中 · 轻点暂停' : '轻点开始';
  }

  toggleBtn.addEventListener('click', () => {
    running = !running;
    if (running) {
      timer = setInterval(() => {
        if (remainSec > 0) {
          remainSec -= 1;
          render();
        } else {
          running = false;
          clearInterval(timer);
          render();
        }
      }, 1000);
    } else if (timer) {
      clearInterval(timer);
      timer = null;
    }
    render();
  });

  chips.forEach((chip) => {
    chip.addEventListener('click', () => {
      chips.forEach((c) => c.classList.remove('is-active'));
      chip.classList.add('is-active');
      if (badgeEl) badgeEl.textContent = chip.dataset.track || '松林微雨';
      const min = Number(chip.dataset.min || 25);
      if (timer) {
        clearInterval(timer);
        timer = null;
      }
      running = false;
      totalSec = min * 60;
      remainSec = totalSec;
      render();
    });
  });

  render();
})();

// ---------------------------------------------------------------------------
// 2. 拾页 · 书摘卡片 (Warm Editorial Paper)
// ---------------------------------------------------------------------------
(() => {
  const quotes = [
    {
      cat: '设计美学 · P.42',
      text: '「留白并非空无一物，而是让意义得以呼吸与生长的容器。」',
      note: '克制的界面层次，恰如一本排版从容的纸质杂志。',
      source: '《设计中的设计》· 原研哉',
      starred: true,
    },
    {
      cat: '人文随笔 · P.108',
      text: '「我步入丛林，因为我希望生活得有意义，吸取生命中所有的精髓。」',
      note: '在喧嚣的信息流里，主动为深度阅读划出一片林间空地。',
      source: '《瓦尔登湖》· 亨利·戴维·梭罗',
      starred: true,
    },
    {
      cat: '科学思维 · P.164',
      text: '「真正优雅的秩序从不喧哗，它藏在比例、对称与反复推敲的细节里。」',
      note: '好工具也是如此：把复杂度留在底层，把平静交还给你。',
      source: '《万物皆数》· 米卡埃尔·洛奈',
      starred: false,
    },
    {
      cat: '诗意生活 · P.89',
      text: '「雨天听雨，雪天赏雪，夏天感受暑气，冬天体会刺骨寒风。」',
      note: '把每一页读过的句子按心境排列，像整理四季的书签。',
      source: '《日日是好日》· 森下典子',
      starred: false,
    },
  ];

  const sheet = document.getElementById('pageSheet');
  const catEl = document.getElementById('pageCategory');
  const quoteEl = document.getElementById('pageQuote');
  const noteEl = document.getElementById('pageNote');
  const srcEl = document.getElementById('pageSource');
  const idxEl = document.getElementById('pageIndex');
  const starBtn = document.getElementById('pageStarBtn');
  const nextBtn = document.getElementById('pageNextBtn');

  if (!sheet || !nextBtn || !starBtn) return;

  let cur = 0;

  function render() {
    const item = quotes[cur];
    catEl.textContent = item.cat;
    quoteEl.textContent = item.text;
    noteEl.textContent = item.note;
    srcEl.textContent = item.source;
    idxEl.textContent = `${String(cur + 1).padStart(2, '0')} / ${String(quotes.length).padStart(2, '0')}`;
    starBtn.setAttribute('aria-pressed', String(item.starred));
  }

  nextBtn.addEventListener('click', () => {
    sheet.classList.add('is-flipping');
    setTimeout(() => {
      cur = (cur + 1) % quotes.length;
      render();
      sheet.classList.remove('is-flipping');
    }, 170);
  });

  starBtn.addEventListener('click', () => {
    quotes[cur].starred = !quotes[cur].starred;
    starBtn.setAttribute('aria-pressed', String(quotes[cur].starred));
  });

  render();
})();

// ---------------------------------------------------------------------------
// 3. 脉搏 · 习惯打卡 (Swiss Minimal + Heatmap)
// ---------------------------------------------------------------------------
(() => {
  const rows = Array.from(document.querySelectorAll('.pulse-row'));
  const pctEl = document.getElementById('pulsePct');
  const bestEl = document.getElementById('pulseStreakBest');
  const heatGrid = document.getElementById('pulseHeatGrid');

  if (!rows.length || !heatGrid) return;

  const baseStreaks = [14, 9, 18, 6];
  const baseDone = [true, true, false, false];
  const state = rows.map((_, i) => ({ done: baseDone[i], streak: baseStreaks[i] }));

  // Build deterministic 5×14 = 70 heatmap cells (last cell responds to today's completion!)
  const seedLevels = [
    1, 2, 3, 2, 4, 3, 2, 1, 3, 4, 4, 2, 3, 2,
    2, 3, 4, 3, 2, 3, 4, 2, 4, 3, 3, 4, 2, 3,
    1, 2, 2, 4, 3, 4, 3, 3, 2, 4, 4, 3, 4, 2,
  ];
  const cells = seedLevels.map((lv) => {
    const d = document.createElement('span');
    d.className = 'pulse-cell';
    d.dataset.lv = String(lv);
    heatGrid.appendChild(d);
    return d;
  });

  function render() {
    const doneCount = state.filter((s) => s.done).length;
    const pct = Math.round((doneCount / state.length) * 100);
    if (pctEl) pctEl.textContent = `${pct}%`;

    let best = 0;
    state.forEach((s, i) => {
      rows[i].classList.toggle('is-done', s.done);
      const streakSpan = rows[i].querySelector('.pulse-streak');
      if (streakSpan) streakSpan.textContent = `${s.streak} 天`;
      if (s.streak > best) best = s.streak;
    });
    if (bestEl) bestEl.textContent = `最长连胜 ${best} 天`;

    // Today's cell illuminates brightly as habits are checked off
    const lastCell = cells[cells.length - 1];
    if (lastCell) {
      lastCell.dataset.lv = String(doneCount);
    }
  }

  rows.forEach((row, i) => {
    row.addEventListener('click', () => {
      state[i].done = !state[i].done;
      state[i].streak = Math.max(0, state[i].streak + (state[i].done ? 1 : -1));
      render();
    });
  });

  render();
})();

// ---------------------------------------------------------------------------
// 4. 微账 · 极简记账 (Refined Ledger + Bars)
// ---------------------------------------------------------------------------
(() => {
  const totalEl = document.getElementById('ledgerTotal');
  const todayEl = document.getElementById('ledgerToday');
  const barsWrap = document.getElementById('ledgerBars');
  const entriesEl = document.getElementById('ledgerEntries');
  const addBtns = Array.from(document.querySelectorAll('.ledger-add-btn'));

  if (!barsWrap || !totalEl || !todayEl || !entriesEl) return;

  let monthTotal = 2486;
  let todaySpend = 94;
  const days = [
    { lbl: '一', val: 68 },
    { lbl: '二', val: 112 },
    { lbl: '三', val: 54 },
    { lbl: '四', val: 138 },
    { lbl: '五', val: 86 },
    { lbl: '六', val: 76 },
    { lbl: '日', val: todaySpend, today: true },
  ];

  const colEls = days.map((d) => {
    const col = document.createElement('div');
    col.className = `l-bar-col${d.today ? ' is-today' : ''}`;
    const fill = document.createElement('div');
    fill.className = 'l-bar-fill';
    const lbl = document.createElement('span');
    lbl.className = 'l-bar-lbl';
    lbl.textContent = d.lbl;
    col.appendChild(fill);
    col.appendChild(lbl);
    barsWrap.appendChild(col);
    return fill;
  });

  function fmt(n) {
    return `¥ ${n.toLocaleString('en-US', { minimumFractionDigits: 2, maximumFractionDigits: 2 })}`;
  }

  function renderBars() {
    const maxVal = Math.max(...days.map((d) => d.val), 120);
    days.forEach((d, i) => {
      const hPct = Math.max(14, Math.round((d.val / maxVal) * 76));
      colEls[i].style.height = `${hPct}%`;
    });
  }

  addBtns.forEach((btn) => {
    btn.addEventListener('click', () => {
      const name = btn.dataset.name || '日常消费';
      const amt = Number(btn.dataset.amt || 28);
      monthTotal += amt;
      todaySpend += amt;
      days[days.length - 1].val = todaySpend;

      totalEl.textContent = fmt(monthTotal);
      todayEl.textContent = fmt(todaySpend);
      totalEl.classList.remove('is-bump');
      void totalEl.offsetWidth;
      totalEl.classList.add('is-bump');
      setTimeout(() => totalEl.classList.remove('is-bump'), 240);

      const li = document.createElement('li');
      const nameSpan = document.createElement('span');
      nameSpan.textContent = `${name} · 刚刚记下`;
      const amtStrong = document.createElement('strong');
      amtStrong.textContent = `¥ ${amt}`;
      li.appendChild(nameSpan);
      li.appendChild(amtStrong);
      entriesEl.prepend(li);
      while (entriesEl.children.length > 3) {
        entriesEl.removeChild(entriesEl.lastElementChild);
      }
      renderBars();
    });
  });

  renderBars();
})();

// ---------------------------------------------------------------------------
// 5. One-Sentence Mini-App Composer
// ---------------------------------------------------------------------------
(() => {
  const form = document.getElementById('composerForm');
  const input = document.getElementById('composerInput');
  const chips = Array.from(document.querySelectorAll('.composer-chip'));
  const feedback = document.getElementById('composerFeedback');
  const fbText = document.getElementById('composerFeedbackText');
  const fbStep = document.getElementById('composerFeedbackStep');

  if (!form || !input || !feedback) return;

  let timers = [];
  function clearTimers() {
    timers.forEach((t) => clearTimeout(t));
    timers = [];
  }

  function triggerBuild(text) {
    const clean = text.trim();
    if (!clean) {
      input.focus();
      return;
    }
    clearTimers();
    feedback.hidden = false;
    fbText.textContent = `正在理解需求：「${clean.slice(0, 18)}${clean.length > 18 ? '…' : ''}」`;
    fbStep.textContent = '1 / 3';

    timers.push(
      setTimeout(() => {
        fbText.textContent = '正在编排界面与本地状态…';
        fbStep.textContent = '2 / 3';
      }, 650),
      setTimeout(() => {
        fbText.textContent = '已就绪 · 在 GrassBag 客户端里说一句话即可直接生成';
        fbStep.textContent = '3 / 3';
      }, 1450)
    );
  }

  form.addEventListener('submit', (e) => {
    e.preventDefault();
    triggerBuild(input.value || input.placeholder.replace(/^比如：|……$/g, ''));
  });

  chips.forEach((chip) => {
    chip.addEventListener('click', () => {
      const p = chip.dataset.prompt || '';
      input.value = p;
      input.focus();
      triggerBuild(p);
    });
  });
})();

// ---------------------------------------------------------------------------
// 6. Core Workbench — 3-State Tabs + Diff Expand + 一键接管
// ---------------------------------------------------------------------------
(() => {
  const meta = {
    multi: {
      title: '拆给多个代理，同时推进。',
      sub: '一个窗口里看清任务分工、每一行代码改动，以及后台自动执行的关键节点。',
      panel: 'panelMulti',
    },
    code: {
      title: '改了哪一行，抬眼就看清。',
      sub: '真实展示 v2.2.5 到 v2.2.6 的精简改动：iOS 安装包从 171.3 MB 降至 34.2 MB。',
      panel: 'panelCode',
    },
    screen: {
      title: '后台替你跑完，关键一步等你点头。',
      sub: '自动化流程在独立虚拟屏里安静运转，需要确认时随时一键接管。',
      panel: 'panelScreen',
    },
  };

  const tabs = Array.from(document.querySelectorAll('.wb-tab'));
  const titleEl = document.getElementById('wbTitle');
  const subEl = document.getElementById('wbSub');

  function activate(mode) {
    const m = meta[mode];
    if (!m) return;
    tabs.forEach((tab) => {
      const active = tab.dataset.mode === mode;
      tab.classList.toggle('is-active', active);
      tab.setAttribute('aria-selected', String(active));
    });
    if (titleEl) titleEl.textContent = m.title;
    if (subEl) subEl.textContent = m.sub;
    Object.values(meta).forEach(({ panel }) => {
      const el = document.getElementById(panel);
      if (!el) return;
      const show = panel === m.panel;
      el.hidden = !show;
      el.classList.toggle('is-active', show);
    });
  }

  tabs.forEach((tab) => {
    tab.addEventListener('click', () => activate(tab.dataset.mode));
  });

  // Diff expand button
  const expandBtn = document.getElementById('diffExpandBtn');
  const diffExtra = document.getElementById('diffExtra');
  if (expandBtn && diffExtra) {
    expandBtn.addEventListener('click', () => {
      const open = diffExtra.hidden;
      diffExtra.hidden = !open;
      expandBtn.textContent = open ? '收起上下文' : '展开上下文 (2 行)';
    });
  }

  // Virtual display 一键接管
  const takeoverBtn = document.getElementById('takeoverBtn');
  const vdispPill = document.getElementById('vdispPill');
  const vdispViewport = document.getElementById('vdispViewport');
  const vdispModeLabel = document.getElementById('vdispModeLabel');
  const vdispTip = document.getElementById('vdispTip');
  const vcConfirmBtn = document.getElementById('vcConfirmBtn');
  let manual = false;

  function renderTakeover() {
    if (!takeoverBtn) return;
    takeoverBtn.dataset.manual = String(manual);
    takeoverBtn.textContent = manual ? '交回后台自动执行' : '一键接管';
    if (vdispPill) {
      vdispPill.dataset.manual = String(manual);
      vdispPill.textContent = manual ? '已人工接管' : '自动执行中';
    }
    if (vdispViewport) vdispViewport.dataset.manual = String(manual);
    if (vdispModeLabel) vdispModeLabel.textContent = manual ? '你正在操作' : '后台托管';
    if (vdispTip) {
      vdispTip.textContent = manual
        ? '你已获得完整控制权，处理完成后点上方按钮即可让任务继续在后台跑。'
        : '后台执行期间不打断你的前台操作，需要时点一下就能立刻接手。';
    }
  }

  if (takeoverBtn) {
    takeoverBtn.addEventListener('click', () => {
      manual = !manual;
      renderTakeover();
    });
  }

  if (vcConfirmBtn) {
    vcConfirmBtn.addEventListener('click', () => {
      vcConfirmBtn.textContent = '已确认 · 等待发布';
      vcConfirmBtn.disabled = true;
      vcConfirmBtn.style.background = '#0f7a52';
    });
  }
})();

// ---------------------------------------------------------------------------
// 7. Release Manifest Hydration & CLI Copy
// ---------------------------------------------------------------------------
(() => {
  const copyBtn = document.getElementById('cliCopyBtn');
  const cliCmd = document.getElementById('cliCmd');
  if (copyBtn && cliCmd) {
    copyBtn.addEventListener('click', () => {
      const text = cliCmd.textContent.trim();
      if (navigator.clipboard && navigator.clipboard.writeText) {
        navigator.clipboard.writeText(text).catch(() => {});
      }
      copyBtn.classList.add('is-copied');
      copyBtn.textContent = '已复制';
      setTimeout(() => {
        copyBtn.classList.remove('is-copied');
        copyBtn.textContent = '复制';
      }, 1800);
    });
  }

  fetch('./data/latest-release.json')
    .then((r) => (r.ok ? r.json() : null))
    .then((data) => {
      if (!data?.release?.tagName) return;
      const tag = data.release.tagName;
      const date = (data.release.publishedAt || '').slice(0, 10) || '2026-12-18';
      const heroTag = document.getElementById('heroVersionTag');
      if (heroTag) heroTag.textContent = tag;
      const dlVer = document.getElementById('dlVersionText');
      if (dlVer) dlVer.textContent = `最新版本 ${tag} · ${date}`;

      const map = [
        ['android', 'sizeAndroid', 'linkAndroid', false],
        ['macos', 'sizeMacos', 'linkMacos', false],
        ['ios', 'sizeIos', 'linkIos', true],
      ];
      map.forEach(([key, sizeId, linkId, showPrev]) => {
        const p = data.platforms?.[key];
        if (!p) return;
        const sEl = document.getElementById(sizeId);
        if (sEl) {
          if (showPrev && p.sizeLabel === '34.2 MB') {
            sEl.innerHTML = `${p.sizeLabel} <small class="dl-prev-size">← 171.3 MB</small>`;
          } else {
            sEl.textContent = p.sizeLabel;
          }
        }
        const aEl = document.getElementById(linkId);
        if (aEl && p.downloadUrl) aEl.href = p.downloadUrl;
      });

      const relNotes = document.getElementById('linkReleaseNotes');
      if (relNotes && data.release.htmlUrl) relNotes.href = data.release.htmlUrl;
      const sumLink = document.getElementById('linkChecksums');
      if (sumLink && data.extras?.checksums?.downloadUrl) sumLink.href = data.extras.checksums.downloadUrl;
    })
    .catch(() => {
      // Static HTML already carries verified v2.2.6 values
    });
})();
