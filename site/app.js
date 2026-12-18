/* ==========================================================================
   GrassBag Showcase v10 — Interactions & Release Manifest Hydration
   ========================================================================== */

(() => {
  'use strict';

  const FALLBACK_MANIFEST = {
    release: {
      tagName: 'v2.2.6',
      htmlUrl: 'https://github.com/moduqishi/grassbag/releases/tag/v2.2.6',
      releasesUrl: 'https://github.com/moduqishi/grassbag/releases',
    },
    platforms: {
      android: {
        fileName: 'grassbag-v2.2.6+217-arm64-v8a.apk',
        downloadUrl: 'https://github.com/moduqishi/grassbag/releases/download/v2.2.6/grassbag-v2.2.6%2B217-arm64-v8a.apk',
        sizeLabel: '45.0 MB',
        sha256: 'df36e47030d7715d8dad12bf512ad323d7c8b6e7a09f9956c2662e2194fb2320',
      },
      macos: {
        fileName: 'grassbag-v2.2.6+217-macos-arm64.zip',
        downloadUrl: 'https://github.com/moduqishi/grassbag/releases/download/v2.2.6/grassbag-v2.2.6%2B217-macos-arm64.zip',
        sizeLabel: '16.5 MB',
        sha256: '49f90b3715249026454c74a81b7e501eee53f60eeea42de3d6e0693fb2d1f95e',
      },
      ios: {
        fileName: 'grassbag-v2.2.6+217-ios-ipados-unsigned.ipa',
        downloadUrl: 'https://github.com/moduqishi/grassbag/releases/download/v2.2.6/grassbag-v2.2.6%2B217-ios-ipados-unsigned.ipa',
        sizeLabel: '34.2 MB',
        sha256: '4e322cd47e76f9d75bf0a592f4c5f4e0889150ad87d10e1b628f0286f92b73b4',
      },
    },
    extras: {
      checksums: {
        downloadUrl: 'https://github.com/moduqishi/grassbag/releases/download/v2.2.6/SHA256SUMS.txt',
      },
    },
  };

  // Safe clean platform copy (keeps visible UI concise and strictly on-brand)
  const PLATFORM_REQUIREMENTS = {
    android: 'Android 8.0+ · 内置本机 Ubuntu 运行环境',
    macos: 'macOS 12+ · 原生 Swift 桌面端',
    ios: 'iOS / iPadOS 15+ 远程 · 17+ 本机容器（需自签）',
  };

  const shaCache = {
    android: FALLBACK_MANIFEST.platforms.android.sha256,
    macos: FALLBACK_MANIFEST.platforms.macos.sha256,
    ios: FALLBACK_MANIFEST.platforms.ios.sha256,
  };

  // Toast helper
  const toastEl = document.getElementById('toast');
  let toastTimer = null;
  function showToast(msg) {
    if (!toastEl) return;
    toastEl.textContent = msg;
    toastEl.classList.add('is-visible');
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => {
      toastEl.classList.remove('is-visible');
    }, 2200);
  }

  async function copyText(text, okMsg) {
    try {
      if (navigator.clipboard && navigator.clipboard.writeText) {
        await navigator.clipboard.writeText(text);
      } else {
        const ta = document.createElement('textarea');
        ta.value = text;
        ta.style.position = 'fixed';
        ta.style.opacity = '0';
        document.body.appendChild(ta);
        ta.select();
        document.execCommand('copy');
        ta.remove();
      }
      showToast(okMsg);
    } catch {
      showToast('已选中，请手动复制');
    }
  }

  // Hydrate v2.2.6 release manifest
  function applyManifest(data) {
    const tag = data?.release?.tagName || FALLBACK_MANIFEST.release.tagName;
    const tagEl = document.getElementById('releaseTag');
    const footerVer = document.getElementById('footerVersion');
    const relLink = document.getElementById('releasesLink');
    const sumLink = document.getElementById('checksumsLink');
    if (tagEl) tagEl.textContent = tag;
    if (footerVer) footerVer.textContent = tag;
    if (relLink && data?.release?.htmlUrl) relLink.href = data.release.htmlUrl;
    if (sumLink && data?.extras?.checksums?.downloadUrl) {
      sumLink.href = data.extras.checksums.downloadUrl;
    }

    const mapping = [
      ['android', 'Android'],
      ['macos', 'Macos'],
      ['ios', 'Ios'],
    ];
    for (const [key, suffix] of mapping) {
      const entry = data?.platforms?.[key] || FALLBACK_MANIFEST.platforms[key];
      const sizeEl = document.getElementById(`dlSize${suffix}`);
      const reqEl = document.getElementById(`dlReq${suffix}`);
      const fileEl = document.getElementById(`dlFile${suffix}`);
      const shaEl = document.getElementById(`dlSha${suffix}`);
      const linkEl = document.getElementById(`dlLink${suffix}`);
      if (sizeEl && entry.sizeLabel) sizeEl.textContent = entry.sizeLabel;
      if (reqEl) reqEl.textContent = PLATFORM_REQUIREMENTS[key];
      if (fileEl && entry.fileName) fileEl.textContent = entry.fileName;
      if (linkEl && entry.downloadUrl) linkEl.href = entry.downloadUrl;
      if (entry.sha256) {
        shaCache[key] = entry.sha256;
        if (shaEl) shaEl.textContent = `SHA-256: ${entry.sha256.slice(0, 8)}…`;
      }
    }
  }

  fetch('./data/latest-release.json', { cache: 'no-cache' })
    .then((res) => (res.ok ? res.json() : FALLBACK_MANIFEST))
    .then(applyManifest)
    .catch(() => applyManifest(FALLBACK_MANIFEST));

  // Copy CLI & SHA-256 buttons
  document.getElementById('copyCliBtn')?.addEventListener('click', () => {
    const cmd = document.getElementById('gbridgeCmd')?.textContent?.trim() || 'npm i -g dsh-gbridge';
    copyText(cmd, '已复制安装命令');
  });

  document.querySelectorAll('[data-copy-sha]').forEach((btn) => {
    btn.addEventListener('click', () => {
      const key = btn.getAttribute('data-copy-sha');
      const full = shaCache[key];
      if (full) copyText(full, `已复制 ${key.toUpperCase()} 完整 SHA-256`);
    });
  });

  // ==========================================================================
  // Act 3 Mini-App 1: 澄息 · Focus Timer
  // ==========================================================================
  const chengxiTime = document.getElementById('chengxiTime');
  const chengxiStatus = document.getElementById('chengxiStatus');
  const chengxiRing = document.getElementById('chengxiRing');
  const chengxiBtn = document.getElementById('chengxiBtn');
  const TOTAL_FOCUS_SEC = 25 * 60;
  let focusRemaining = TOTAL_FOCUS_SEC;
  let focusTimer = null;

  function renderFocus() {
    const m = String(Math.floor(focusRemaining / 60)).padStart(2, '0');
    const s = String(focusRemaining % 60).padStart(2, '0');
    if (chengxiTime) chengxiTime.textContent = `${m}:${s}`;
    if (chengxiRing) {
      const circumference = 314.16;
      const frac = 1 - focusRemaining / TOTAL_FOCUS_SEC;
      const offset = circumference * (1 - Math.max(0.25, frac));
      chengxiRing.style.strokeDashoffset = offset.toFixed(2);
    }
  }

  chengxiBtn?.addEventListener('click', () => {
    if (focusTimer) {
      clearInterval(focusTimer);
      focusTimer = null;
      chengxiBtn.textContent = '继续专注';
      if (chengxiStatus) chengxiStatus.textContent = '已暂停';
    } else {
      if (chengxiStatus) chengxiStatus.textContent = '沉浸计次中';
      chengxiBtn.textContent = '暂停专注';
      focusTimer = setInterval(() => {
        focusRemaining = focusRemaining > 0 ? focusRemaining - 1 : TOTAL_FOCUS_SEC;
        renderFocus();
      }, 1000);
    }
  });
  renderFocus();

  // ==========================================================================
  // Act 3 Mini-App 2: 拾页 · Quote Switcher
  // ==========================================================================
  const QUOTES = [
    { text: '「真正的克制，是把复杂的工序藏进安静的界面里。」', src: '《器物与秩序》 · 第 42 页' },
    { text: '「工具应当像空气一样存在，只在伸手时恰好回应。」', src: '《日常的设计》 · 第 118 页' },
    { text: '「好的工具从不争夺注意力，而是把时间还给人。」', src: '《少即是多》 · 第 76 页' },
  ];
  let quoteIdx = 0;
  const shiyeQuote = document.getElementById('shiyeQuote');
  const shiyeSource = document.getElementById('shiyeSource');
  document.getElementById('shiyeNextBtn')?.addEventListener('click', () => {
    quoteIdx = (quoteIdx + 1) % QUOTES.length;
    if (shiyeQuote) shiyeQuote.textContent = QUOTES[quoteIdx].text;
    if (shiyeSource) shiyeSource.textContent = QUOTES[quoteIdx].src;
  });

  // ==========================================================================
  // Act 3 Mini-App 3: 脉搏 · Interactive Habit Heatmap
  // ==========================================================================
  const maiboGrid = document.getElementById('maiboGrid');
  const maiboStreak = document.getElementById('maiboStreak');
  const initialLevels = [
    2, 3, 1, 3, 3, 2, 0,
    3, 2, 3, 3, 2, 3, 1,
    3, 3, 2, 3, 3, 3, 2,
    2, 3, 3, 3, 3, 2, 3,
  ];
  if (maiboGrid) {
    initialLevels.forEach((lv, i) => {
      const cell = document.createElement('button');
      cell.type = 'button';
      cell.className = 'hm-cell';
      cell.dataset.lv = String(lv);
      cell.setAttribute('aria-label', `第 ${i + 1} 天打卡强度`);
      cell.addEventListener('click', () => {
        const next = (Number(cell.dataset.lv) + 1) % 4;
        cell.dataset.lv = String(next);
        if (maiboStreak) {
          const active = maiboGrid.querySelectorAll('.hm-cell:not([data-lv="0"])').length;
          maiboStreak.textContent = String(Math.max(1, active - 6));
        }
      });
      maiboGrid.appendChild(cell);
    });
  }

  // ==========================================================================
  // Act 3 Mini-App 4: 微账 · Minimalist Ledger Bars
  // ==========================================================================
  const LEDGER_DATA = {
    month: {
      label: '本月结余',
      amount: '¥4,280.00',
      bars: [
        { lbl: '7月', h: 48 },
        { lbl: '8月', h: 64 },
        { lbl: '9月', h: 52 },
        { lbl: '10月', h: 72 },
        { lbl: '11月', h: 60 },
        { lbl: '12月', h: 88, peak: true },
      ],
    },
    quarter: {
      label: '本季结余',
      amount: '¥12,640.00',
      bars: [
        { lbl: 'Q1', h: 54 },
        { lbl: 'Q2', h: 66 },
        { lbl: 'Q3', h: 78 },
        { lbl: '10月', h: 68 },
        { lbl: '11月', h: 74 },
        { lbl: 'Q4', h: 94, peak: true },
      ],
    },
  };
  const ledgerBars = document.getElementById('ledgerBars');
  const ledgerLabels = document.getElementById('ledgerLabels');
  const ledgerPeriodLabel = document.getElementById('ledgerPeriodLabel');
  const ledgerAmount = document.getElementById('ledgerAmount');

  function renderLedger(period) {
    const info = LEDGER_DATA[period] || LEDGER_DATA.month;
    if (ledgerPeriodLabel) ledgerPeriodLabel.textContent = info.label;
    if (ledgerAmount) ledgerAmount.textContent = info.amount;
    if (!ledgerBars) return;
    ledgerBars.innerHTML = '';
    if (ledgerLabels) ledgerLabels.innerHTML = '';
    info.bars.forEach((b) => {
      const bar = document.createElement('div');
      bar.className = `mb-bar${b.peak ? ' is-peak' : ''}`;
      bar.style.height = `${b.h}%`;
      ledgerBars.appendChild(bar);
      if (ledgerLabels) {
        const lbl = document.createElement('span');
        lbl.className = 'mb-lbl';
        lbl.textContent = b.lbl;
        ledgerLabels.appendChild(lbl);
      }
    });
  }
  renderLedger('month');

  document.querySelectorAll('.ma-period-toggle button').forEach((btn) => {
    btn.addEventListener('click', () => {
      const period = btn.getAttribute('data-period');
      document.querySelectorAll('.ma-period-toggle button').forEach((b) => {
        b.classList.toggle('is-active', b === btn);
      });
      renderLedger(period);
    });
  });

  // ==========================================================================
  // Act 3 One-Sentence Creator Bar
  // ==========================================================================
  const creatorInput = document.getElementById('creatorInput');
  const creatorSubmit = document.getElementById('creatorSubmit');
  const creatorFeedback = document.getElementById('creatorFeedback');
  const maCards = Array.from(document.querySelectorAll('.ma-card'));
  let spotTimer = null;

  const TARGET_NAMES = {
    focus: '澄息 · 番茄专注',
    reading: '拾页 · 书摘卡片',
    habit: '脉搏 · 习惯打卡',
    ledger: '微账 · 极简记账',
  };

  function inferTarget(text) {
    if (/书|摘|阅读|笔记/.test(text)) return 'reading';
    if (/习惯|打卡|晨间|追踪/.test(text)) return 'habit';
    if (/账|花销|预算|收支/.test(text)) return 'ledger';
    return 'focus';
  }

  function spotlightMiniapp(targetKey, label) {
    maCards.forEach((c) => {
      c.classList.toggle('is-spotlight', c.getAttribute('data-miniapp') === targetKey);
    });
    if (creatorFeedback) {
      creatorFeedback.textContent = `已就绪：${label}，可直接点击上方卡片体验`;
    }
    clearTimeout(spotTimer);
    spotTimer = setTimeout(() => {
      maCards.forEach((c) => c.classList.remove('is-spotlight'));
    }, 2800);
  }

  document.querySelectorAll('.creator-chip').forEach((chip) => {
    chip.addEventListener('click', () => {
      const prompt = chip.getAttribute('data-prompt') || '';
      const target = chip.getAttribute('data-target') || 'focus';
      if (creatorInput) creatorInput.value = prompt;
      spotlightMiniapp(target, TARGET_NAMES[target] || '小程序');
    });
  });

  creatorSubmit?.addEventListener('click', () => {
    const val = creatorInput?.value?.trim() || '做一个专注计时小程序';
    const target = inferTarget(val);
    spotlightMiniapp(target, TARGET_NAMES[target]);
  });

  creatorInput?.addEventListener('keydown', (e) => {
    if (e.key === 'Enter') {
      e.preventDefault();
      creatorSubmit?.click();
    }
  });

  // ==========================================================================
  // Act 4 Segmented Control (Multi-agent / Code Diff / Virtual Screen)
  // ==========================================================================
  const wbBtns = Array.from(document.querySelectorAll('[data-wb-tab]'));
  const wbPanels = Array.from(document.querySelectorAll('[data-wb-panel]'));
  const wbThumb = document.getElementById('wbThumb');
  const wbChromeTitle = document.getElementById('wbChromeTitle');
  const wbChromeStatus = document.getElementById('wbChromeStatus');

  const WB_META = [
    { title: '多代理协同 · grassbag-app', status: '3 路并行' },
    { title: '随身代码台 · latest-release.json', status: '已通过校验' },
    { title: '后台虚拟屏 · 静默代操', status: '等待确认' },
  ];

  let activeWbTab = 0;
  function setWbTab(idx, fromUser = false) {
    if (idx === activeWbTab && !fromUser) return;
    activeWbTab = idx;
    if (fromUser) {
      window.__gbChoreography?.lockWorkbenchAutoTab(8000);
    }
    wbBtns.forEach((b, i) => {
      const on = i === idx;
      b.classList.toggle('is-active', on);
      b.setAttribute('aria-selected', String(on));
    });
    wbPanels.forEach((p, i) => {
      p.classList.toggle('is-active', i === idx);
    });
    if (wbThumb) {
      wbThumb.style.transform = `translate3d(${idx * 100}%, 0, 0)`;
    }
    if (wbChromeTitle) wbChromeTitle.textContent = WB_META[idx].title;
    if (wbChromeStatus) wbChromeStatus.textContent = WB_META[idx].status;
  }

  wbBtns.forEach((btn) => {
    btn.addEventListener('click', () => {
      setWbTab(Number(btn.getAttribute('data-wb-tab')), true);
    });
  });

  window.__gbChoreography?.registerWorkbenchAutoTab((idx) => setWbTab(idx, false));

  // Multi-agent queue button
  const queueMessages = [
    '「完成后顺便检查移动端 390px 首屏留白」',
    '「生成对比摘要并同步到发布说明草稿」',
    '「校验全部 ./app/ 链接与离线图标完整性」',
  ];
  let qIdx = 0;
  document.getElementById('agQueueBtn')?.addEventListener('click', () => {
    qIdx = (qIdx + 1) % queueMessages.length;
    const el = document.getElementById('agQueueText');
    if (el) el.textContent = queueMessages[qIdx];
    showToast('已加入待执行队列');
  });

  // Virtual screen takeover interaction
  const vdispBadge = document.getElementById('vdispBadge');
  const vdispAmberBar = document.getElementById('vdispAmberBar');
  const vdispTakeoverBtn = document.getElementById('vdispTakeoverBtn');
  const vdispResetBtn = document.getElementById('vdispResetBtn');
  const vdispFinalStep = document.getElementById('vdispFinalStep');

  vdispTakeoverBtn?.addEventListener('click', () => {
    if (vdispBadge) {
      vdispBadge.textContent = '已由你接管';
      vdispBadge.classList.add('is-active-control');
    }
    if (vdispAmberBar) {
      vdispAmberBar.textContent = '已切换至前台手动控制，确认后即可完成提交。';
      vdispAmberBar.classList.add('is-done');
    }
    vdispTakeoverBtn.textContent = '已接管操作';
    vdispTakeoverBtn.classList.add('is-done');
    if (vdispResetBtn) vdispResetBtn.hidden = false;
    if (vdispFinalStep) {
      vdispFinalStep.classList.remove('is-wait');
      vdispFinalStep.classList.add('is-done');
    }
    if (wbChromeStatus && activeWbTab === 2) wbChromeStatus.textContent = '人工接管中';
  });

  vdispResetBtn?.addEventListener('click', () => {
    if (vdispBadge) {
      vdispBadge.textContent = '等待确认';
      vdispBadge.classList.remove('is-active-control');
    }
    if (vdispAmberBar) {
      vdispAmberBar.textContent = '关键操作前已自动暂停，请确认提交。';
      vdispAmberBar.classList.remove('is-done');
    }
    if (vdispTakeoverBtn) {
      vdispTakeoverBtn.textContent = '等待确认 · 一键接管';
      vdispTakeoverBtn.classList.remove('is-done');
    }
    vdispResetBtn.hidden = true;
    if (vdispFinalStep) {
      vdispFinalStep.classList.add('is-wait');
      vdispFinalStep.classList.remove('is-done');
    }
    if (wbChromeStatus && activeWbTab === 2) wbChromeStatus.textContent = '等待确认';
  });

  // Expose tiny helper for verification
  window.__gbApp = {
    setWbTab,
  };
})();
