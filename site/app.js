/**
 * GrassBag v8 — "THE UNFOLD"
 * Unified scroll-driven camera choreography, polarity triptych spotlight,
 * aperture-wipe storyboard, live theme transitions, and release hydration.
 * Zero external dependencies. 100% GPU-composited motion.
 */
(function () {
  'use strict';

  const reducedMotion = window.matchMedia('(prefers-reduced-motion: reduce)').matches;
  const THEME_STORAGE_KEY = 'grassbag-site-theme';
  const html = document.documentElement;

  /* ------------------------------------------------------------------
   * 1. Toast feedback helper
   * ------------------------------------------------------------------ */
  const toastEl = document.getElementById('toast');
  let toastTimer = 0;

  function showToast(message) {
    if (!toastEl) return;
    toastEl.textContent = message;
    toastEl.classList.add('is-visible');
    toastEl.setAttribute('aria-hidden', 'false');
    window.clearTimeout(toastTimer);
    toastTimer = window.setTimeout(() => {
      toastEl.classList.remove('is-visible');
      toastEl.setAttribute('aria-hidden', 'true');
    }, 2200);
  }

  /* ------------------------------------------------------------------
   * 2. Theme switching with View Transition circular ripple
   * ------------------------------------------------------------------ */
  function isDarkTheme() {
    return html.getAttribute('data-theme') === 'dark';
  }

  function applyThemeMedia(dark) {
    const imgs = document.querySelectorAll('.theme-swap-img');
    imgs.forEach((img) => {
      const nextSrc = dark ? img.dataset.dark : img.dataset.light;
      if (nextSrc && img.getAttribute('src') !== nextSrc) {
        img.setAttribute('src', nextSrc);
      }
    });
    const metaTheme = document.querySelector('meta[name="theme-color"]');
    if (metaTheme) {
      metaTheme.setAttribute('content', dark ? '#08080A' : '#F4F3EF');
    }
    if (window.__GB_ATMOSPHERE__ && typeof window.__GB_ATMOSPHERE__.setTheme === 'function') {
      window.__GB_ATMOSPHERE__.setTheme(dark);
    }
    updateStoryPeek();
  }

  function setTheme(dark, originEvent) {
    const nextValue = dark ? 'dark' : 'light';
    const commit = () => {
      html.setAttribute('data-theme', nextValue);
      try {
        localStorage.setItem(THEME_STORAGE_KEY, nextValue);
      } catch (_) {}
      applyThemeMedia(dark);
    };

    if (
      !reducedMotion &&
      originEvent &&
      typeof document.startViewTransition === 'function'
    ) {
      const x = typeof originEvent.clientX === 'number' && originEvent.clientX > 0
        ? originEvent.clientX
        : window.innerWidth - 90;
      const y = typeof originEvent.clientY === 'number' && originEvent.clientY > 0
        ? originEvent.clientY
        : 32;
      const maxRadius = Math.hypot(
        Math.max(x, window.innerWidth - x),
        Math.max(y, window.innerHeight - y)
      );

      const transition = document.startViewTransition(commit);
      transition.ready.then(() => {
        try {
          document.documentElement.animate(
            {
              clipPath: [
                `circle(0px at ${x}px ${y}px)`,
                `circle(${maxRadius}px at ${x}px ${y}px)`,
              ],
            },
            {
              duration: 560,
              easing: 'cubic-bezier(0.22, 1, 0.36, 1)',
              pseudoElement: '::view-transition-new(root)',
            }
          );
        } catch (_) {}
      }).catch(() => {});
      return;
    }

    commit();
  }

  const themeToggleBtn = document.getElementById('themeToggle');
  const footerThemeBtn = document.getElementById('footerThemeBtn');
  if (themeToggleBtn) {
    themeToggleBtn.addEventListener('click', (e) => setTheme(!isDarkTheme(), e));
  }
  if (footerThemeBtn) {
    footerThemeBtn.addEventListener('click', (e) => setTheme(!isDarkTheme(), e));
  }

  /* ------------------------------------------------------------------
   * 3. Header scroll state, progress hairline & gliding nav pill
   * ------------------------------------------------------------------ */
  const siteHeader = document.getElementById('siteHeader');
  const scrollRule = document.getElementById('scrollRule');
  const siteNav = document.getElementById('siteNav');
  const navGlide = document.getElementById('navGlide');
  const navLinks = siteNav ? Array.from(siteNav.querySelectorAll('a[data-nav]')) : [];

  function positionNavGlide(targetEl) {
    if (!navGlide || !siteNav || !targetEl) return;
    const navRect = siteNav.getBoundingClientRect();
    const rect = targetEl.getBoundingClientRect();
    if (rect.width === 0) return;
    navGlide.style.width = `${rect.width}px`;
    navGlide.style.transform = `translateX(${rect.left - navRect.left}px)`;
    navGlide.style.opacity = '1';
  }

  navLinks.forEach((link) => {
    link.addEventListener('mouseenter', () => positionNavGlide(link));
  });
  if (siteNav) {
    siteNav.addEventListener('mouseleave', () => {
      const active = siteNav.querySelector('a.is-active');
      if (active) positionNavGlide(active);
    });
  }

  function updateHeaderAndProgress() {
    const sy = window.scrollY;
    if (siteHeader) {
      siteHeader.classList.toggle('is-scrolled', sy > 12);
    }
    if (scrollRule) {
      const maxScroll = Math.max(1, document.documentElement.scrollHeight - window.innerHeight);
      const ratio = Math.min(1, Math.max(0, sy / maxScroll));
      scrollRule.style.transform = `scaleX(${ratio.toFixed(4)})`;
    }
  }

  // Active nav section observer
  const navTargets = navLinks
    .map((l) => document.getElementById(l.dataset.nav))
    .filter(Boolean);

  if (navTargets.length && 'IntersectionObserver' in window) {
    const navObserver = new IntersectionObserver(
      (entries) => {
        entries.forEach((entry) => {
          if (!entry.isIntersecting) return;
          const id = entry.target.id;
          navLinks.forEach((l) => {
            const match = l.dataset.nav === id;
            l.classList.toggle('is-active', match);
            if (match) positionNavGlide(l);
          });
        });
      },
      { rootMargin: '-40% 0px -50% 0px', threshold: 0 }
    );
    navTargets.forEach((el) => navObserver.observe(el));
  }

  window.addEventListener('resize', () => {
    const active = siteNav && siteNav.querySelector('a.is-active');
    if (active) positionNavGlide(active);
  }, { passive: true });

  /* ------------------------------------------------------------------
   * 4. Scroll-Driven Spatial Camera Stage (ACT I & II)
   * ------------------------------------------------------------------ */
  const cameraTrack = document.getElementById('cameraTrack');
  const deviceCenter = document.getElementById('deviceCenter');
  const wingLeft = document.getElementById('wingLeft');
  const wingRight = document.getElementById('wingRight');
  const padAperture = document.getElementById('padAperture');
  const padApertureBeam = document.getElementById('padApertureBeam');
  const stagePhaseCode = document.getElementById('stagePhaseCode');
  const stagePhaseText = document.getElementById('stagePhaseText');
  const chapterBtns = Array.from(document.querySelectorAll('[data-stage-jump]'));
  const cameraStage = document.getElementById('cameraStage');

  const PHASE_META = [
    {
      code: '00 / 02',
      text: '多屏协同星群 — 工作台、原生小程序与后台虚拟屏实时衔接',
    },
    {
      code: '01 / 02',
      text: '全高贴边双栏工作台 — 本机免 Root 容器与多代理流式协同',
    },
    {
      code: '02 / 02',
      text: '实时光学材质引擎 — 液态 / 磨砂 / 纯色与曲边折射参数调校',
    },
  ];

  let activePhase = 0;
  let mobileChapterOverride = 0;
  let currentProgress = 0;
  let pointerX = 0;
  let pointerY = 0;
  let smoothPX = 0;
  let smoothPY = 0;
  let cameraRaf = 0;

  function clamp01(v) {
    return Math.min(1, Math.max(0, v));
  }

  function smoothstep(a, b, x) {
    const t = clamp01((x - a) / (b - a));
    return t * t * (3 - 2 * t);
  }

  function isDesktopCamera() {
    return window.innerWidth > 760;
  }

  function updatePhaseHUD(phase) {
    if (phase === activePhase) return;
    activePhase = phase;
    const meta = PHASE_META[phase] || PHASE_META[0];
    if (stagePhaseCode) stagePhaseCode.textContent = meta.code;
    if (stagePhaseText) stagePhaseText.textContent = meta.text;
    if (cameraStage) cameraStage.dataset.phase = String(phase);
    chapterBtns.forEach((btn) => {
      const match = Number(btn.dataset.stageJump) === phase;
      btn.classList.toggle('is-active', match);
      btn.setAttribute('aria-selected', match ? 'true' : 'false');
    });
  }

  function readCameraTargetProgress() {
    if (!cameraTrack || !isDesktopCamera()) {
      return mobileChapterOverride === 2 ? 1 : mobileChapterOverride === 1 ? 0.52 : 0;
    }
    const rect = cameraTrack.getBoundingClientRect();
    const scrollable = Math.max(1, cameraTrack.offsetHeight - window.innerHeight);
    return clamp01(-rect.top / scrollable);
  }

  function renderCameraTransforms(p, px, py) {
    if (!deviceCenter || !padAperture) return;

    if (!isDesktopCamera()) {
      // Crisp non-sticky mobile mode controlled by chapter buttons
      deviceCenter.style.transform = 'none';
      const showSettings = mobileChapterOverride === 2;
      padAperture.style.clipPath = showSettings ? 'inset(0 0 0 0)' : 'inset(0 0 0 100%)';
      if (padApertureBeam) padApertureBeam.style.opacity = '0';
      updatePhaseHUD(mobileChapterOverride);
      return;
    }

    // Phase 0 -> 1 (0.0 .. 0.48): side phones glide outward, center pad flattens & expands
    const focusT = smoothstep(0.06, 0.48, p);
    // Phase 1 -> 2 (0.56 .. 0.90): horizontal optical aperture reveals live material settings
    const sweepT = smoothstep(0.56, 0.90, p);

    const rotX = (1 - focusT) * 6.5 + py * -2.2 * (1 - focusT * 0.5);
    const rotY = px * 2.8 * (1 - focusT * 0.45);
    const scale = 0.88 + focusT * 0.24;
    const translateY = (1 - focusT) * 18 + focusT * 34;

    deviceCenter.style.transform =
      `translate3d(0, ${translateY.toFixed(2)}px, 0) ` +
      `rotateX(${rotX.toFixed(2)}deg) rotateY(${rotY.toFixed(2)}deg) ` +
      `scale(${scale.toFixed(4)})`;

    if (wingLeft) {
      const lx = -focusT * 190 + px * -12 * (1 - focusT);
      const ly = -focusT * 30 + py * -8 * (1 - focusT);
      const lRot = -7 - focusT * 4;
      const lScale = 0.90 - focusT * 0.08;
      const lOp = Math.max(0, 1 - focusT * 1.25);
      wingLeft.style.transform =
        `translate3d(${lx.toFixed(1)}px, ${ly.toFixed(1)}px, -20px) ` +
        `rotateY(${(-lRot).toFixed(1)}deg) rotateZ(${(-2.2 * (1 - focusT)).toFixed(2)}deg) scale(${lScale.toFixed(3)})`;
      wingLeft.style.opacity = lOp.toFixed(3);
    }

    if (wingRight) {
      const rx = focusT * 190 + px * -12 * (1 - focusT);
      const ry = focusT * 24 + py * 8 * (1 - focusT);
      const rRot = 7 + focusT * 4;
      const rScale = 0.90 - focusT * 0.08;
      const rOp = Math.max(0, 1 - focusT * 1.25);
      wingRight.style.transform =
        `translate3d(${rx.toFixed(1)}px, ${ry.toFixed(1)}px, -20px) ` +
        `rotateY(${(-rRot).toFixed(1)}deg) rotateZ(${(2.2 * (1 - focusT)).toFixed(2)}deg) scale(${rScale.toFixed(3)})`;
      wingRight.style.opacity = rOp.toFixed(3);
    }

    // Optical aperture sweep across center Pad slab
    const leftEdgePct = (1 - sweepT) * 100;
    padAperture.style.clipPath = `inset(0 0 0 ${leftEdgePct.toFixed(2)}%)`;

    if (padApertureBeam) {
      const beamOp = sweepT > 0.01 && sweepT < 0.99 ? Math.sin(sweepT * Math.PI) : 0;
      padApertureBeam.style.left = `${leftEdgePct.toFixed(2)}%`;
      padApertureBeam.style.opacity = beamOp.toFixed(3);
    }

    const phase = p >= 0.60 ? 2 : p >= 0.28 ? 1 : 0;
    updatePhaseHUD(phase);
  }

  function stepCameraLoop() {
    const targetP = readCameraTargetProgress();
    const ease = reducedMotion ? 1 : 0.14;
    currentProgress += (targetP - currentProgress) * ease;
    smoothPX += (pointerX - smoothPX) * 0.08;
    smoothPY += (pointerY - smoothPY) * 0.08;

    renderCameraTransforms(currentProgress, smoothPX, smoothPY);

    const settled =
      Math.abs(targetP - currentProgress) < 0.001 &&
      Math.abs(pointerX - smoothPX) < 0.002 &&
      Math.abs(pointerY - smoothPY) < 0.002;

    if (!settled && !reducedMotion) {
      cameraRaf = requestAnimationFrame(stepCameraLoop);
    } else {
      cameraRaf = 0;
    }
  }

  function scheduleCamera() {
    if (!cameraRaf) {
      cameraRaf = requestAnimationFrame(stepCameraLoop);
    }
  }

  window.addEventListener('pointermove', (e) => {
    if (reducedMotion || !isDesktopCamera()) return;
    pointerX = (e.clientX / Math.max(1, window.innerWidth) - 0.5) * 2;
    pointerY = (e.clientY / Math.max(1, window.innerHeight) - 0.5) * 2;
    scheduleCamera();
  }, { passive: true });

  chapterBtns.forEach((btn) => {
    btn.addEventListener('click', () => {
      const idx = Number(btn.dataset.stageJump) || 0;
      if (!isDesktopCamera()) {
        mobileChapterOverride = idx;
        updatePhaseHUD(idx);
        renderCameraTransforms(idx === 2 ? 1 : idx === 1 ? 0.52 : 0, 0, 0);
        return;
      }
      if (!cameraTrack) return;
      const trackTop = cameraTrack.getBoundingClientRect().top + window.scrollY;
      const scrollable = Math.max(0, cameraTrack.offsetHeight - window.innerHeight);
      const targetRatio = idx === 0 ? 0.0 : idx === 1 ? 0.5 : 0.96;
      window.scrollTo({
        top: trackTop + scrollable * targetRatio,
        behavior: reducedMotion ? 'auto' : 'smooth',
      });
    });
  });

  /* ------------------------------------------------------------------
   * 5. Polarity Chamber Triptych Parallax & Spotlight (ACT III)
   * ------------------------------------------------------------------ */
  const triptychStage = document.getElementById('triptychStage');
  const triptychCards = Array.from(document.querySelectorAll('[data-triptych-card]'));
  const presetChips = Array.from(document.querySelectorAll('[data-triptych]'));

  function setTriptychFocus(index) {
    const safeIdx = ((index % 3) + 3) % 3;
    if (triptychStage) triptychStage.dataset.focus = String(safeIdx);
    triptychCards.forEach((card, i) => {
      card.classList.toggle('is-focused', i === safeIdx);
    });
    presetChips.forEach((chip, i) => {
      const active = i === safeIdx;
      chip.classList.toggle('is-active', active);
      chip.setAttribute('aria-selected', active ? 'true' : 'false');
    });
  }

  triptychCards.forEach((card, i) => {
    card.addEventListener('click', () => setTriptychFocus(i));
    card.addEventListener('keydown', (e) => {
      if (e.key === 'Enter' || e.key === ' ') {
        e.preventDefault();
        setTriptychFocus(i);
      }
    });
  });

  presetChips.forEach((chip) => {
    chip.addEventListener('click', () => {
      setTriptychFocus(Number(chip.dataset.triptych) || 0);
    });
  });

  function updateTriptychParallax() {
    if (!triptychStage || reducedMotion || window.innerWidth <= 760) {
      triptychCards.forEach((c) => c.style.setProperty('--py', '0px'));
      return;
    }
    const rect = triptychStage.getBoundingClientRect();
    const vh = window.innerHeight;
    const progress = (rect.top + rect.height * 0.5 - vh * 0.5) / vh;
    const clamped = Math.max(-1, Math.min(1, progress));
    if (triptychCards[0]) triptychCards[0].style.setProperty('--py', `${(clamped * 28).toFixed(1)}px`);
    if (triptychCards[1]) triptychCards[1].style.setProperty('--py', `${(clamped * -22).toFixed(1)}px`);
    if (triptychCards[2]) triptychCards[2].style.setProperty('--py', `${(clamped * 34).toFixed(1)}px`);
  }

  /* ------------------------------------------------------------------
   * 6. Kinetic Aperture Storyboard (ACT IV)
   * ------------------------------------------------------------------ */
  const STORY_DATA = [
    {
      label: '后台虚拟屏',
      title: '独立虚拟显示层，前台交互零打断',
      desc: 'AI 在系统级后台虚拟屏中运行目标应用，并以 34dp 同心圆角硬件模糊画中画安静悬浮在角落。你可以照常回复消息或处理文档，需要时轻点展开即可介入。',
      spec1K: '运行隔离',
      spec1V: '独立虚拟显示层 · 焦点零抢占',
      spec2K: '视觉形态',
      spec2V: '34dp 同心圆角画中画 · 实时硬件模糊',
      lightImg: './assets/real/real-virtual-pip-light.webp',
      darkImg: './assets/real/real-virtual-pip-dark.webp',
    },
    {
      label: '直触接管',
      title: '关键验证自动挂起，直接触控完成',
      desc: '当虚拟屏内遇到安全滑块、权限确认或支付校验时，系统立即暂停自动化操作并将画面平滑放大至前台。你直接在窗口内手动完成后，一键交还 AI 继续推进。',
      spec1K: '安全机制',
      spec1V: '高危与校验节点自动挂起等待人工',
      spec2K: '交互路径',
      spec2V: '放大直触窗口 · 一键交还 AI 继续',
      lightImg: './assets/real/real-virtual-takeover-light.webp',
      darkImg: './assets/real/real-virtual-takeover-dark.webp',
    },
    {
      label: '步骤时间线',
      title: '每一步操作清晰可溯，随时介入调整',
      desc: '面板以克制的时间线呈现当前步骤、耗时与挂起原因，同时保留「先收起去操作」「结束任务」与补充说明输入，让你始终掌握自动化任务的完整主权。',
      spec1K: '可观察性',
      spec1V: '分步记录 · 耗时与状态实时可见',
      spec2K: '控制权限',
      spec2V: '随时暂停、收起、补充说明或终止',
      lightImg: './assets/real/real-control-takeover.webp',
      darkImg: './assets/real/real-control-takeover.webp',
    },
    {
      label: '贴键盘输入',
      title: '贴合系统键盘，零遮挡轻声插话',
      desc: '任务进行中想到新的约束条件，轻唤 50dp 硬件模糊补充条即可贴合键盘顶部即时发送新指令，无需打断当前应用或重头来过。',
      spec1K: '响应方式',
      spec1V: '即时追加自然语言指令，动态改写计划',
      spec2K: '贴合工艺',
      spec2V: '50dp 高度贴键盘悬浮 · 零界面遮挡',
      lightImg: './assets/real/real-control-keyboard.webp',
      darkImg: './assets/real/real-control-keyboard.webp',
    },
  ];

  const storyboardStage = document.getElementById('storyboardStage');
  const storyTabs = Array.from(document.querySelectorAll('[data-story]'));
  const storySlides = Array.from(document.querySelectorAll('[data-story-slide]'));
  const storyTitle = document.getElementById('storyTitle');
  const storyDesc = document.getElementById('storyDesc');
  const storySpec1K = document.getElementById('storySpec1K');
  const storySpec1V = document.getElementById('storySpec1V');
  const storySpec2K = document.getElementById('storySpec2K');
  const storySpec2V = document.getElementById('storySpec2V');
  const storyCounter = document.getElementById('storyCounter');
  const storyCopyPanel = document.getElementById('storyCopyPanel');
  const storyProgressBar = document.getElementById('storyProgressBar');
  const storyPrev = document.getElementById('storyPrev');
  const storyNext = document.getElementById('storyNext');
  const storyAutoBtn = document.getElementById('storyAutoBtn');
  const storyPeekBtn = document.getElementById('storyPeekBtn');
  const storyPeekImg = document.getElementById('storyPeekImg');
  const storyPeekCode = document.getElementById('storyPeekCode');
  const storyPeekName = document.getElementById('storyPeekName');

  let storyIndex = 0;
  let storyAuto = !reducedMotion;
  let storyElapsed = 0;
  const STORY_DURATION = 6200;
  let storyLastTs = 0;
  let storySwapTimer = 0;

  function updateStoryPeek() {
    if (!storyPeekImg) return;
    const nextIdx = (storyIndex + 1) % STORY_DATA.length;
    const next = STORY_DATA[nextIdx];
    const src = isDarkTheme() ? next.darkImg : next.lightImg;
    storyPeekImg.setAttribute('src', src);
    if (storyPeekCode) storyPeekCode.textContent = `NEXT · 0${nextIdx + 1}`;
    if (storyPeekName) storyPeekName.textContent = `${next.label} →`;
  }

  function goToStory(nextIndex, userTriggered) {
    const target = ((nextIndex % STORY_DATA.length) + STORY_DATA.length) % STORY_DATA.length;
    if (target === storyIndex && !userTriggered) return;

    const prevIndex = storyIndex;
    storyIndex = target;
    storyElapsed = 0;

    if (storyboardStage) {
      storyboardStage.dataset.storyTone = String(target);
    }

    storyTabs.forEach((tab, i) => {
      const active = i === target;
      tab.classList.toggle('is-active', active);
      tab.setAttribute('aria-selected', active ? 'true' : 'false');
    });

    storySlides.forEach((slide, i) => {
      slide.classList.remove('is-leaving');
      if (i === prevIndex && prevIndex !== target) {
        slide.classList.remove('is-active');
        slide.classList.add('is-leaving');
      } else if (i === target) {
        slide.classList.add('is-active');
      } else {
        slide.classList.remove('is-active');
      }
    });

    const data = STORY_DATA[target];
    if (storyCounter) storyCounter.textContent = `0${target + 1} / 0${STORY_DATA.length}`;
    updateStoryPeek();

    if (storyCopyPanel) {
      storyCopyPanel.classList.add('is-swapping');
      window.clearTimeout(storySwapTimer);
      storySwapTimer = window.setTimeout(() => {
        if (storyTitle) storyTitle.textContent = data.title;
        if (storyDesc) storyDesc.textContent = data.desc;
        if (storySpec1K) storySpec1K.textContent = data.spec1K;
        if (storySpec1V) storySpec1V.textContent = data.spec1V;
        if (storySpec2K) storySpec2K.textContent = data.spec2K;
        if (storySpec2V) storySpec2V.textContent = data.spec2V;
        storyCopyPanel.classList.remove('is-swapping');
      }, 140);
    }
  }

  storyTabs.forEach((tab) => {
    tab.addEventListener('click', () => goToStory(Number(tab.dataset.story) || 0, true));
  });
  if (storyPrev) storyPrev.addEventListener('click', () => goToStory(storyIndex - 1, true));
  if (storyNext) storyNext.addEventListener('click', () => goToStory(storyIndex + 1, true));
  if (storyPeekBtn) storyPeekBtn.addEventListener('click', () => goToStory(storyIndex + 1, true));

  if (storyAutoBtn) {
    storyAutoBtn.addEventListener('click', () => {
      storyAuto = !storyAuto;
      storyAutoBtn.textContent = storyAuto ? '❚❚' : '▶';
      storyAutoBtn.setAttribute('aria-pressed', storyAuto ? 'false' : 'true');
    });
  }

  function tickStoryProgress(ts) {
    if (!storyLastTs) storyLastTs = ts;
    const dt = Math.min(80, ts - storyLastTs);
    storyLastTs = ts;

    if (storyAuto && !document.hidden) {
      storyElapsed += dt;
      if (storyElapsed >= STORY_DURATION) {
        goToStory(storyIndex + 1, false);
      }
      if (storyProgressBar) {
        storyProgressBar.style.transform = `scaleX(${Math.min(1, storyElapsed / STORY_DURATION).toFixed(4)})`;
      }
    }
    requestAnimationFrame(tickStoryProgress);
  }

  if (!reducedMotion && storyProgressBar) {
    requestAnimationFrame(tickStoryProgress);
  } else if (storyAutoBtn) {
    storyAutoBtn.textContent = '▶';
  }

  /* ------------------------------------------------------------------
   * 7. Scroll reveal observer
   * ------------------------------------------------------------------ */
  const revealEls = Array.from(document.querySelectorAll('.reveal-up'));
  if ('IntersectionObserver' in window) {
    const revObserver = new IntersectionObserver(
      (entries, obs) => {
        entries.forEach((entry) => {
          if (entry.isIntersecting) {
            entry.target.classList.add('is-visible');
            obs.unobserve(entry.target);
          }
        });
      },
      { threshold: 0.12, rootMargin: '0px 0px -48px 0px' }
    );
    revealEls.forEach((el) => revObserver.observe(el));
  } else {
    revealEls.forEach((el) => el.classList.add('is-visible'));
  }

  /* ------------------------------------------------------------------
   * 8. Scroll listener consolidation
   * ------------------------------------------------------------------ */
  let scrollTicking = false;
  function onScroll() {
    if (scrollTicking) return;
    scrollTicking = true;
    requestAnimationFrame(() => {
      updateHeaderAndProgress();
      updateTriptychParallax();
      scheduleCamera();
      scrollTicking = false;
    });
  }

  window.addEventListener('scroll', onScroll, { passive: true });
  window.addEventListener('resize', () => {
    if (!isDesktopCamera()) {
      mobileChapterOverride = 0;
    }
    updateHeaderAndProgress();
    updateTriptychParallax();
    renderCameraTransforms(readCameraTargetProgress(), smoothPX, smoothPY);
    scheduleCamera();
  }, { passive: true });

  /* ------------------------------------------------------------------
   * 9. Release Manifest Hydration & Device Detection
   * ------------------------------------------------------------------ */
  function detectPlatform() {
    const ua = (navigator.userAgent || '').toLowerCase();
    const plat = (navigator.platform || '').toLowerCase();
    if (/android/.test(ua)) return 'android';
    if (/iphone|ipad|ipod/.test(ua) || (plat === 'macintel' && navigator.maxTouchPoints > 1)) {
      return 'ios';
    }
    return 'macos';
  }

  function shortHash(hash) {
    if (!hash || hash.length < 16) return hash || '—';
    return `${hash.slice(0, 8)}…${hash.slice(-6)}`;
  }

  async function copyText(text, successMsg) {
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
        document.body.removeChild(ta);
      }
      showToast(successMsg);
      return true;
    } catch (_) {
      showToast('复制失败，请手动复制');
      return false;
    }
  }

  const copyCmdBtn = document.getElementById('copyCmdBtn');
  const copyCmdState = document.getElementById('copyCmdState');
  if (copyCmdBtn) {
    copyCmdBtn.addEventListener('click', async () => {
      const ok = await copyText('npm i -g dsh-gbridge', '已复制：npm i -g dsh-gbridge');
      if (ok && copyCmdState) {
        copyCmdState.textContent = '已复制 ✓';
        window.setTimeout(() => {
          copyCmdState.textContent = '复制';
        }, 2000);
      }
    });
  }

  const shaStore = {
    macos: 'b8778a103a53c21ac663bd47be3f3a5928f2be8ddcbe13cd84b93839e3d60de4',
    ios: '5c4be251ab483687e4ef0ca34a03315176d35e89efb576acb3e1b96e7d2eb812',
    android: '26463f283ffe06f1582b7202c761b22b63299b6cda549da26bd0d85fca9880be',
  };

  document.querySelectorAll('[data-sha-btn]').forEach((btn) => {
    btn.addEventListener('click', () => {
      const key = btn.dataset.shaBtn;
      const hash = shaStore[key];
      if (hash) {
        copyText(hash, `已复制 ${key.toUpperCase()} SHA-256`);
      }
    });
  });

  function applyDeviceHighlight(manifest) {
    const current = detectPlatform();
    const labels = {
      macos: '下载 macOS 版',
      ios: '下载 iOS / iPadOS 版',
      android: '下载 Android 版',
    };
    const heroBtn = document.getElementById('heroDownloadBtn');
    const heroLabel = document.getElementById('heroDownloadLabel');
    const platInfo = manifest && manifest.platforms && manifest.platforms[current];

    if (heroLabel) {
      heroLabel.textContent = labels[current] || '下载 GrassBag';
    }
    if (heroBtn && platInfo && platInfo.downloadUrl) {
      heroBtn.setAttribute('href', platInfo.downloadUrl);
    }

    document.querySelectorAll('[data-platform-card]').forEach((card) => {
      card.classList.toggle('is-recommended', card.dataset.platformCard === current);
    });
    document.querySelectorAll('[data-current-tag]').forEach((tag) => {
      tag.hidden = tag.dataset.currentTag !== current;
    });
  }

  function applyReleaseManifest(manifest) {
    if (!manifest || !manifest.release) return;
    const tag = manifest.release.tagName;

    const heroVersion = document.getElementById('heroVersionTag');
    const relVersion = document.getElementById('releaseVersionLabel');
    const notesTitle = document.getElementById('releaseNotesTitle');
    const portalKicker = document.getElementById('portalKicker');
    if (heroVersion) heroVersion.textContent = tag;
    if (relVersion) relVersion.textContent = tag;
    if (notesTitle) notesTitle.textContent = `查看 ${tag} 更新亮点`;
    if (portalKicker) portalKicker.textContent = `WEB EXPERIENCE · ${tag} · 无需安装`;

    const allRel = document.getElementById('allReleasesLink');
    if (allRel && manifest.release.releasesUrl) {
      allRel.setAttribute('href', manifest.release.releasesUrl);
    }

    const chk = document.getElementById('checksumsLink');
    if (chk && manifest.extras && manifest.extras.checksums && manifest.extras.checksums.downloadUrl) {
      chk.setAttribute('href', manifest.extras.checksums.downloadUrl);
    }

    const gbLink = document.getElementById('gbridgeLink');
    const gbSize = document.getElementById('gbridgeSize');
    if (gbLink && manifest.extras && manifest.extras.gbridge) {
      gbLink.setAttribute('href', manifest.extras.gbridge.downloadUrl);
      if (gbSize && manifest.extras.gbridge.sizeLabel) {
        gbSize.textContent = manifest.extras.gbridge.sizeLabel;
      }
    }

    ['macos', 'ios', 'android'].forEach((key) => {
      const entry = manifest.platforms && manifest.platforms[key];
      if (!entry) return;
      const reqEl = document.querySelector(`[data-platform-req="${key}"]`);
      const archEl = document.querySelector(`[data-platform-arch="${key}"]`);
      const fileEl = document.querySelector(`[data-platform-file="${key}"]`);
      const sizeEl = document.querySelector(`[data-platform-size="${key}"]`);
      const linkEl = document.querySelector(`[data-platform-link="${key}"]`);
      const shaEl = document.querySelector(`[data-sha-btn="${key}"]`);
      if (reqEl && entry.requirement) reqEl.textContent = entry.requirement;
      if (archEl && entry.arch) archEl.textContent = entry.arch;
      if (fileEl && entry.fileName) fileEl.textContent = entry.fileName;
      if (sizeEl && entry.sizeLabel) sizeEl.textContent = entry.sizeLabel;
      if (linkEl && entry.downloadUrl) linkEl.setAttribute('href', entry.downloadUrl);
      if (entry.sha256) {
        shaStore[key] = entry.sha256;
        if (shaEl) shaEl.textContent = shortHash(entry.sha256);
      }
    });

    const notesList = document.getElementById('releaseNotesList');
    if (notesList && Array.isArray(manifest.release.highlights) && manifest.release.highlights.length > 0) {
      notesList.innerHTML = '';
      manifest.release.highlights.forEach((line) => {
        const li = document.createElement('li');
        li.textContent = line;
        notesList.appendChild(li);
      });
    }

    applyDeviceHighlight(manifest);
  }

  async function loadReleaseManifest() {
    applyDeviceHighlight(null);
    try {
      const res = await fetch('./data/latest-release.json', { cache: 'no-cache' });
      if (!res.ok) return;
      const data = await res.json();
      applyReleaseManifest(data);
    } catch (_) {
      // Preserve clean static v2.2.5 fallback baked into HTML
    }
  }

  /* ------------------------------------------------------------------
   * 10. Boot
   * ------------------------------------------------------------------ */
  applyThemeMedia(isDarkTheme());
  updateHeaderAndProgress();
  updateTriptychParallax();
  renderCameraTransforms(readCameraTargetProgress(), 0, 0);
  updateStoryPeek();
  const initialActiveNav = siteNav && siteNav.querySelector('a.is-active');
  if (initialActiveNav) {
    window.requestAnimationFrame(() => positionNavGlide(initialActiveNav));
  }
  loadReleaseManifest();
})();
