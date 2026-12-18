{{flutter_js}}
{{flutter_build_config}}

(function () {
  var boot = window.__grassbagBoot;
  var settled = false;

  function resolveRelativeUrl(relPath) {
    try {
      return new URL(relPath, document.baseURI).toString();
    } catch (_) {
      return relPath;
    }
  }

  // Proactively unregister legacy Flutter service workers so users who visited
  // an older CDN-backed deployment do not stay stuck on cached gstatic assets.
  if ('serviceWorker' in navigator) {
    navigator.serviceWorker
      .getRegistrations()
      .then(function (registrations) {
        return Promise.all(
          registrations.map(function (reg) {
            var scriptUrl =
              (reg.active && reg.active.scriptURL) ||
              (reg.waiting && reg.waiting.scriptURL) ||
              (reg.installing && reg.installing.scriptURL) ||
              '';
            if (!scriptUrl || scriptUrl.indexOf('flutter_service_worker.js') !== -1) {
              return reg.unregister().catch(function () {});
            }
            return undefined;
          })
        );
      })
      .catch(function () {});
  }

  // Always prefer the self-hosted local CanvasKit bundle over gstatic.com CDN.
  if (window._flutter && window._flutter.buildConfig) {
    window._flutter.buildConfig.useLocalCanvasKit = true;
  }

  var config = {
    canvasKitBaseUrl: resolveRelativeUrl('canvaskit/'),
    canvasKitForceCpuOnly: false,
    fontFallbackBaseUrl: resolveRelativeUrl('assets/fonts/fallback/'),
  };

  function failBoot(err) {
    if (settled) return;
    settled = true;
    var detail =
      err && err.message
        ? String(err.message)
        : typeof err === 'string'
          ? err
          : '加载引擎或资源时发生异常，请检查网络连接后重试。';
    if (boot && typeof boot.showError === 'function') {
      boot.showError('GrassBag 网页版加载失败', detail);
    }
  }

  window.addEventListener(
    'flutter-first-frame',
    function () {
      settled = true;
      if (boot && typeof boot.dismiss === 'function') {
        boot.dismiss();
      }
    },
    { once: true }
  );

  window.addEventListener(
    'error',
    function (event) {
      if (settled) return;
      var target = event && event.target;
      if (target && target.tagName === 'SCRIPT' && target.src) {
        failBoot('关键脚本加载失败：' + target.src);
      }
    },
    true
  );

  if (boot && typeof boot.setStage === 'function') {
    boot.setStage('正在加载 GrassBag 网页版…', '正在下载本地渲染引擎与中文字体…');
  }

  try {
    var loadPromise = _flutter.loader.load({
      config: config,
      onEntrypointLoaded: async function (engineInitializer) {
        try {
          if (boot && typeof boot.setStage === 'function') {
            boot.setStage('正在启动 GrassBag…', '正在初始化渲染引擎与中文字体…');
          }
          var appRunner = await engineInitializer.initializeEngine(config);
          if (boot && typeof boot.setStage === 'function') {
            boot.setStage('即将就绪…', '正在渲染首屏界面…');
          }
          await appRunner.runApp();
        } catch (err) {
          failBoot(err);
        }
      },
    });
    if (loadPromise && typeof loadPromise.catch === 'function') {
      loadPromise.catch(failBoot);
    }
    if (
      window.flutterCanvasKitLoaded &&
      typeof window.flutterCanvasKitLoaded.catch === 'function'
    ) {
      window.flutterCanvasKitLoaded.catch(failBoot);
    }
  } catch (err) {
    failBoot(err);
  }
})();
