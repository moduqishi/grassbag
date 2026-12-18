/**
 * Native In-DSH Desktop & Web Client Module for `dsh-gbridge` (`./client` export).
 *
 * Loaded by `@deepseek-ai/dsh-client-modules` inside BOTH DSH Desktop (Electron)
 * and `dsh web` browsers. Uses ONLY pre-seeded `react` + official DSH CSS theme tokens
 * (`--dsw-alias-*`), so it works natively in Light & Dark themes with ZERO runtime dependencies.
 *
 * Focused pairing flow:
 * - Default view shows ONLY: recommended QR code, copy pairing link, and live per-pairing
 *   status ("等待手机扫码" / "正在连接你的手机…" / "已连接到你的手机" / explicit LAN error + Retry).
 * - Secondary controls (other NICs, port, token copy/rotate, pause LAN, WS count) are tucked
 *   cleanly inside a collapsible "更多" drawer.
 */
window.__ModuleLoader__.load({
  id: 'dsh-gbridge',
  factory: function (require) {
    var module = { exports: {} };
    var exports = module.exports;
    Object.defineProperty(exports, Symbol.toStringTag, { value: 'Module' });

    var React = require('react');
    var ReactDOM = null;
    try { ReactDOM = require('react-dom'); } catch (_) { ReactDOM = null; }
    var h = React.createElement;
    var useState = React.useState;
    var useEffect = React.useEffect;
    var useCallback = React.useCallback;

    var PANEL_ID = 'gbridge';
    var BUNDLE_NAME = 'dsh-gbridge';
    var PAIRING_ROUTE = 'api/gbridge/pairing';
    var PRESETS_ROUTE = 'api/gbridge/presets';
    var MODELS_DEV_ROUTE = 'api/gbridge/models-dev';
    var useRefSafe = function (initialValue) {
      return typeof React.useRef === 'function' ? React.useRef(initialValue) : { current: initialValue };
    };

    var GBRIDGE_SCOPED_CSS = [
      ':root {',
      '  --gb-accent-ink: #0f766e;',
      '  --gb-accent-fill: #0f766e;',
      '  --gb-accent-fg: #ffffff;',
      '  --gb-accent-soft: rgba(15, 118, 110, 0.11);',
      '  --gb-accent-border: rgba(15, 118, 110, 0.26);',
      '  --gb-error-ink: var(--dsw-alias-state-error-primary, #dc2626);',
      '  --gb-error-soft: rgba(239, 68, 68, 0.10);',
      '  --gb-warn-ink: var(--dsw-alias-state-warn-primary, #d97706);',
      '  --gb-warn-soft: rgba(217, 119, 6, 0.12);',
      '  --gb-ok-ink: var(--dsw-alias-state-success-primary, #16a34a);',
      '  --gb-ok-soft: rgba(22, 163, 74, 0.13);',
      '  --gb-info-ink: var(--dsw-alias-state-business-primary, #2563eb);',
      '  --gb-info-soft: rgba(59, 130, 246, 0.13);',
      '  --gb-well-bg: var(--dsw-alias-bg-module-platform, rgba(127, 127, 127, 0.06));',
      '}',
      'body[data-ds-dark-theme] {',
      '  --gb-accent-ink: #2dd4bf;',
      '  --gb-accent-fill: #0d9488;',
      '  --gb-accent-fg: #ffffff;',
      '  --gb-accent-soft: rgba(45, 212, 191, 0.15);',
      '  --gb-accent-border: rgba(45, 212, 191, 0.32);',
      '  --gb-error-ink: var(--dsw-alias-state-error-primary, #f87171);',
      '  --gb-error-soft: rgba(248, 113, 113, 0.14);',
      '  --gb-warn-ink: var(--dsw-alias-state-warn-primary, #fbbf24);',
      '  --gb-warn-soft: rgba(251, 191, 36, 0.14);',
      '  --gb-ok-ink: var(--dsw-alias-state-success-primary, #4ade80);',
      '  --gb-ok-soft: rgba(74, 222, 128, 0.14);',
      '  --gb-info-ink: var(--dsw-alias-state-business-primary, #7aaaff);',
      '  --gb-info-soft: rgba(122, 170, 255, 0.15);',
      '}',
      '.gb-btn:disabled { opacity: 0.5 !important; cursor: not-allowed !important; }',
      '.gb-input:focus-visible { border-color: var(--dsw-alias-state-business-primary, #4176e6) !important; outline: none; }',
    ].join('\n');

    function detectDshDarkTheme() {
      try {
        if (typeof document !== 'undefined' && document.body && typeof document.body.hasAttribute === 'function') {
          if (document.body.hasAttribute('data-ds-dark-theme')) return true;
          // When DSH body exists without `data-ds-dark-theme`, DSH is explicitly in Light theme!
          if (document.documentElement && document.documentElement.querySelector('[data-dsh-root], #root, #app')) {
            return false;
          }
        }
        var explicitTheme = typeof document !== 'undefined' && document.documentElement
          ? (document.documentElement.getAttribute('data-theme') || '').toLowerCase()
          : '';
        if (explicitTheme === 'dark') return true;
        if (explicitTheme === 'light') return false;
        return Boolean(
          typeof window !== 'undefined' &&
          window.matchMedia &&
          window.matchMedia('(prefers-color-scheme: dark)').matches
        );
      } catch (_) {
        return false;
      }
    }

    function isZhLocale() {
      try {
        var lang = (document.documentElement.lang || navigator.language || 'zh').toLowerCase();
        return lang.indexOf('zh') === 0;
      } catch (_) {
        return true;
      }
    }

    function transportFetch(path, init) {
      var base = typeof document !== 'undefined' && document.baseURI ? document.baseURI : 'http://127.0.0.1/';
      var url = new URL(path, base);
      var carrier = typeof globalThis !== 'undefined' &&
        globalThis.__DSH_TRANSPORT__ &&
        typeof globalThis.__DSH_TRANSPORT__.fetch === 'function'
        ? globalThis.__DSH_TRANSPORT__.fetch
        : globalThis.fetch.bind(globalThis);
      return carrier(url, Object.assign({ credentials: 'same-origin' }, init || {}));
    }

    async function parseJsonSafe(res) {
      var text = await res.text();
      if (!text) return null;
      try {
        return JSON.parse(text);
      } catch (_err) {
        return null;
      }
    }

    async function fetchPairingState() {
      var res = await transportFetch(PAIRING_ROUTE, { method: 'GET' });
      var data = await parseJsonSafe(res);
      if (!res.ok) {
        throw new Error((data && data.error && data.error.message) || ('HTTP ' + res.status));
      }
      if (!data) throw new Error('Invalid pairing response');
      return data;
    }

    async function mutatePairingState(body) {
      var res = await transportFetch(PAIRING_ROUTE, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify(body),
      });
      var data = await parseJsonSafe(res);
      if (!res.ok) {
        throw new Error((data && data.error && data.error.message) || ('HTTP ' + res.status));
      }
      if (!data) throw new Error('Invalid pairing response');
      return data;
    }

    function copyTextViaTextarea(text) {
      return new Promise(function (resolve, reject) {
        try {
          var ta = document.createElement('textarea');
          ta.value = text;
          ta.style.position = 'fixed';
          ta.style.opacity = '0';
          document.body.appendChild(ta);
          ta.select();
          var ok = document.execCommand('copy');
          document.body.removeChild(ta);
          if (ok) resolve();
          else reject(new Error('copy command rejected'));
        } catch (err) {
          reject(err);
        }
      });
    }

    function copyTextSafe(text) {
      if (navigator.clipboard && typeof navigator.clipboard.writeText === 'function') {
        return navigator.clipboard.writeText(text).catch(function () {
          return copyTextViaTextarea(text);
        });
      }
      return copyTextViaTextarea(text);
    }

    function GrassBagGlyph(props) {
      var size = (props && props.size) || 18;
      return h(
        'svg',
        {
          width: size,
          height: size,
          viewBox: '0 0 24 24',
          fill: 'none',
          stroke: 'currentColor',
          strokeWidth: 1.8,
          strokeLinecap: 'round',
          strokeLinejoin: 'round',
          'aria-hidden': 'true',
        },
        h('rect', { x: 6, y: 2.5, width: 12, height: 19, rx: 3 }),
        h('path', { d: 'M10 18h4' }),
        h('path', { d: 'M9.5 10.5c1-2.5 3-3.5 5-3.5-.3 2.5-1.5 4.2-4.2 4.5' })
      );
    }

    function QrCodeBox(props) {
      var qr = props.qr;
      var boxSize = props.size || 208;
      var zh = props.zh;
      var loading = Boolean(props.loading);
      var hasLanErr = Boolean(props.hasLanError);
      if (!qr || !qr.pathData || !qr.viewBoxSize) {
        return h(
          'div',
          {
            style: {
              width: boxSize + 'px',
              height: boxSize + 'px',
              borderRadius: '18px',
              background: 'var(--dsw-alias-bg-layer-2, rgba(127,127,127,0.08))',
              border: '1px dashed var(--dsw-alias-border-l2, rgba(127,127,127,0.25))',
              display: 'flex',
              alignItems: 'center',
              justifyContent: 'center',
              textAlign: 'center',
              padding: '18px',
              fontSize: '12.5px',
              lineHeight: 1.5,
              color: hasLanErr ? '#ef4444' : 'var(--dsw-alias-label-tertiary, #64748b)',
            },
          },
          loading
            ? (zh ? '正在准备配对二维码…' : 'Preparing QR code…')
            : hasLanErr
              ? (zh ? '局域网服务未启动，请先点击右侧重试' : 'LAN listener failed. Retry on the right.')
              : (zh ? '开启手机配对后将在此显示二维码' : 'Enable pairing to show QR code')
        );
      }
      return h(
        'div',
        {
          style: {
            background: '#ffffff',
            borderRadius: '20px',
            padding: '14px',
            border: '1px solid rgba(15,23,42,0.10)',
            boxShadow: '0 10px 28px rgba(0,0,0,0.07)',
            display: 'inline-flex',
            flexDirection: 'column',
            alignItems: 'center',
            gap: '9px',
          },
        },
        h(
          'svg',
          {
            width: boxSize,
            height: boxSize,
            viewBox: '0 0 ' + qr.viewBoxSize + ' ' + qr.viewBoxSize,
            shapeRendering: 'crispEdges',
            style: { display: 'block', borderRadius: '8px' },
          },
          h('rect', { width: qr.viewBoxSize, height: qr.viewBoxSize, fill: '#ffffff' }),
          h('path', { d: qr.pathData, fill: '#0f172a' })
        ),
        h(
          'div',
          {
            style: {
              fontSize: '12px',
              fontWeight: 500,
              color: '#475569',
            },
          },
          zh ? '手机打开 GrassBag → 连接电脑 → 扫码' : 'Open GrassBag on phone → Scan QR'
        )
      );
    }

    function PairingDashboard(props) {
      var compact = Boolean(props && props.compact);
      var zh = isZhLocale();
      var stateTuple = useState(null);
      var data = stateTuple[0];
      var setData = stateTuple[1];
      var errTuple = useState('');
      var errorMsg = errTuple[0];
      var setErrorMsg = errTuple[1];
      var busyTuple = useState(false);
      var busy = busyTuple[0];
      var setBusy = busyTuple[1];
      var selTuple = useState(0);
      var selectedIdx = selTuple[0];
      var setSelectedIdx = selTuple[1];
      var moreTuple = useState(false);
      var showMore = moreTuple[0];
      var setShowMore = moreTuple[1];
      var toastTuple = useState('');
      var toast = toastTuple[0];
      var setToast = toastTuple[1];
      var portInputTuple = useState('');
      var portInput = portInputTuple[0];
      var setPortInput = portInputTuple[1];

      var mountedRef = React.useRef(true);
      var toastTimerRef = React.useRef(null);
      var portInitializedRef = React.useRef(false);
      var reqSeqRef = React.useRef(0);
      var busyRef = React.useRef(false);

      var notify = useCallback(function (msg) {
        if (!mountedRef.current) return;
        setToast(msg);
        if (toastTimerRef.current) clearTimeout(toastTimerRef.current);
        toastTimerRef.current = setTimeout(function () {
          if (!mountedRef.current) return;
          setToast(function (cur) { return cur === msg ? '' : cur; });
        }, 2800);
      }, []);

      var dataRef = useRefSafe(null);
      dataRef.current = data;

      var reload = useCallback(async function (silent) {
        if (silent && (busyRef.current || (typeof document !== 'undefined' && document.hidden))) {
          return;
        }
        var seq = ++reqSeqRef.current;
        if (!silent && mountedRef.current) {
          busyRef.current = true;
          setBusy(true);
        }
        try {
          var next = await fetchPairingState();
          if (!mountedRef.current || seq !== reqSeqRef.current) return;
          setData(next);
          setErrorMsg('');
          if (next && next.lan && next.lan.port && (!silent || !portInitializedRef.current)) {
            setPortInput(String(next.lan.port));
            portInitializedRef.current = true;
          }
        } catch (err) {
          if (!mountedRef.current || seq !== reqSeqRef.current) return;
          setErrorMsg(err && err.message ? err.message : String(err));
        } finally {
          if (!silent && mountedRef.current && seq === reqSeqRef.current) {
            busyRef.current = false;
            setBusy(false);
          }
        }
      }, []);

      useEffect(function () {
        mountedRef.current = true;
        reload(false);
        var pollTimer = null;
        var scheduleNextPoll = function () {
          if (!mountedRef.current) return;
          var cur = dataRef.current;
          var curShared = cur && cur.mode === 'shared-webserver';
          var curLanOn = cur && cur.lan && cur.lan.enabled;
          var curPs = cur && cur.pairingSession;
          var delay = 3000;
          if (cur && !curShared && !curLanOn) {
            delay = 20000;
          } else if (curPs && curPs.status === 'connected') {
            delay = 10000;
          }
          pollTimer = setTimeout(function () {
            Promise.resolve(reload(true)).then(scheduleNextPoll, scheduleNextPoll);
          }, delay);
        };
        scheduleNextPoll();
        var onVisChange = function () {
          if (typeof document !== 'undefined' && !document.hidden) {
            reload(true);
          }
        };
        if (typeof document !== 'undefined' && typeof document.addEventListener === 'function') {
          document.addEventListener('visibilitychange', onVisChange);
        }
        return function () {
          mountedRef.current = false;
          if (pollTimer) clearTimeout(pollTimer);
          if (typeof document !== 'undefined' && typeof document.removeEventListener === 'function') {
            document.removeEventListener('visibilitychange', onVisChange);
          }
          if (toastTimerRef.current) clearTimeout(toastTimerRef.current);
        };
      }, [reload]);

      var runAction = async function (payload, okMsg) {
        var seq = ++reqSeqRef.current;
        busyRef.current = true;
        setBusy(true);
        try {
          var next = await mutatePairingState(payload);
          if (!mountedRef.current || seq !== reqSeqRef.current) return;
          setData(next);
          setErrorMsg('');
          if (next && next.lan && next.lan.port) {
            setPortInput(String(next.lan.port));
            portInitializedRef.current = true;
          }
          if (okMsg) notify(okMsg);
        } catch (err) {
          if (!mountedRef.current || seq !== reqSeqRef.current) return;
          notify((zh ? '操作失败：' : 'Failed: ') + (err && err.message ? err.message : String(err)));
        } finally {
          if (mountedRef.current && seq === reqSeqRef.current) {
            busyRef.current = false;
            setBusy(false);
          }
        }
      };

      var isDarkUi = detectDshDarkTheme();
      var accentInk = 'var(--gb-accent-ink, ' + (isDarkUi ? '#2dd4bf' : '#0f766e') + ')';
      var accentSoft = 'var(--gb-accent-soft, ' + (isDarkUi ? 'rgba(45,212,191,0.16)' : 'rgba(15,118,110,0.14)') + ')';

      var endpoints = (data && Array.isArray(data.endpoints)) ? data.endpoints : [];
      var safeIdx = selectedIdx < endpoints.length ? selectedIdx : 0;
      var activeEp = endpoints[safeIdx] || null;
      var isShared = data && data.mode === 'shared-webserver';
      var lanActive = data && data.mode === 'lan-bridge' && data.lan && data.lan.listening;
      var isReachable = Boolean(isShared || lanActive);
      var lanError = (data && data.lan && !data.lan.listening && data.lan.error) ? String(data.lan.error) : '';
      var ps = (data && data.pairingSession) ? data.pairingSession : null;
      var pairStatus = lanError ? 'error' : ((ps && ps.status) || 'waiting');
      var pairedLabel = (ps && ps.deviceLabel) || (zh ? '你的手机' : 'your phone');

      var cardStyle = {
        background: 'var(--dsw-alias-settings-card-fill, var(--dsw-alias-bg-layer-1, rgba(127,127,127,0.05)))',
        border: '1px solid var(--dsw-alias-settings-card-stroke, var(--dsw-alias-border-l2, rgba(127,127,127,0.18)))',
        borderRadius: 'var(--dsw-radius-xl, 18px)',
        padding: compact ? '18px' : '24px',
        fontFamily: 'var(--dsw-font-family, -apple-system, BlinkMacSystemFont, sans-serif)',
        color: 'var(--dsw-alias-label-primary, inherit)',
      };

      var btnStyle = function (primary) {
        return {
          display: 'inline-flex',
          alignItems: 'center',
          justifyContent: 'center',
          gap: '6px',
          padding: '9px 15px',
          borderRadius: 'var(--dsw-radius-md, 10px)',
          border: primary ? 'none' : '1px solid var(--dsw-alias-border-l2, rgba(127,127,127,0.24))',
          background: primary ? '#0f766e' : 'var(--dsw-alias-bg-layer-2, transparent)',
          color: primary ? '#ffffff' : 'var(--dsw-alias-label-primary, inherit)',
          fontSize: '13px',
          fontWeight: 600,
          cursor: busy ? 'default' : 'pointer',
          opacity: busy ? 0.6 : 1,
        };
      };

      // Live per-pairing status banner
      var statusBannerBg = 'var(--gb-accent-soft, rgba(15,118,110,0.11))';
      var statusBannerFg = accentInk;
      var statusHeadline = zh ? '等待手机扫码连接' : 'Waiting for your phone to scan';
      var statusDetail = zh
        ? '扫码完成后，这里会自动更新为已连接状态。'
        : 'This panel will confirm automatically once your phone connects.';
      if (!data && !errorMsg) {
        statusHeadline = zh ? '正在准备配对…' : 'Preparing pairing…';
        statusDetail = zh ? '正在检查本机网络与连接服务。' : 'Checking local network and pairing service.';
      } else if (lanError) {
        statusBannerBg = 'var(--gb-error-soft, rgba(239,68,68,0.12))';
        statusBannerFg = 'var(--gb-error-ink, #ef4444)';
        statusHeadline = zh ? '局域网监听启动失败' : 'Failed to start LAN listener';
        statusDetail = lanError;
      } else if (!isReachable) {
        statusBannerBg = 'var(--gb-warn-soft, rgba(217,119,6,0.12))';
        statusBannerFg = 'var(--gb-warn-ink, #d97706)';
        statusHeadline = zh ? '手机配对已暂停' : 'Mobile pairing paused';
        statusDetail = zh ? '重新开启后即可生成二维码供手机扫码。' : 'Enable pairing to show a scannable QR code.';
      } else if (pairStatus === 'connected') {
        statusBannerBg = 'var(--gb-ok-soft, rgba(22,163,74,0.14))';
        statusBannerFg = 'var(--gb-ok-ink, #16a34a)';
        statusHeadline = zh ? ('已连接到' + pairedLabel) : ('Connected to ' + pairedLabel);
        statusDetail = zh
          ? '手机已成功建立实时会话连接，现在可以直接在手机上对话。'
          : 'Your phone is connected and ready to open sessions.';
      } else if (pairStatus === 'connecting') {
        statusBannerBg = 'var(--gb-info-soft, rgba(59,130,246,0.14))';
        statusBannerFg = 'var(--gb-info-ink, #2563eb)';
        statusHeadline = zh ? '正在连接你的手机…' : 'Connecting to your phone…';
        statusDetail = zh
          ? '已识别扫码请求，正在完成实时通道握手。'
          : 'Scan detected, completing live handshake.';
      }

      return h(
        'div',
        { style: cardStyle },
        // Clean Header
        h(
          'div',
          {
            style: {
              display: 'flex',
              alignItems: 'center',
              justifyContent: 'space-between',
              gap: '12px',
              marginBottom: '18px',
            },
          },
          h(
            'div',
            { style: { display: 'flex', alignItems: 'center', gap: '11px' } },
            h(
              'div',
              {
                style: {
                  width: '38px',
                  height: '38px',
                  borderRadius: '12px',
                  background: 'linear-gradient(135deg, #34d399, #0f766e)',
                  color: '#ffffff',
                  display: 'flex',
                  alignItems: 'center',
                  justifyContent: 'center',
                  flexShrink: 0,
                },
              },
              h(GrassBagGlyph, { size: 20 })
            ),
            h(
              'div',
              null,
              h(
                'div',
                { style: { fontSize: compact ? '15.5px' : '17.5px', fontWeight: 700 } },
                zh ? 'GrassBag 手机连接' : 'GrassBag Mobile Pairing'
              ),
              h(
                'div',
                { style: { fontSize: '12px', color: 'var(--dsw-alias-label-tertiary, #64748b)', marginTop: '2px' } },
                data ? (data.hostName || 'DSH') : (zh ? '手机配对面板' : 'Mobile pairing panel')
              )
            )
          )
        ),

        errorMsg
          ? h(
              'div',
              {
                style: {
                  padding: '10px 12px',
                  borderRadius: '12px',
                  background: 'rgba(220,38,38,0.10)',
                  color: '#ef4444',
                  fontSize: '12.5px',
                  marginBottom: '14px',
                  display: 'flex',
                  alignItems: 'center',
                  justifyContent: 'space-between',
                  gap: '10px',
                },
              },
              h('span', null, (zh ? '读取配对状态失败：' : 'Pairing status error: ') + errorMsg),
              h(
                'button',
                { type: 'button', style: btnStyle(false), onClick: function () { reload(false); } },
                zh ? '重试' : 'Retry'
              )
            )
          : null,

        // Focused Main Grid: Recommended QR + Live Status + Copy Link
        h(
          'div',
          {
            style: {
              display: 'flex',
              flexWrap: 'wrap',
              gap: '22px',
              alignItems: 'center',
            },
          },
          h(QrCodeBox, {
            qr: activeEp && activeEp.qr,
            size: compact ? 180 : 210,
            zh: zh,
            loading: !data && !errorMsg,
            hasLanError: Boolean(lanError),
          }),
          h(
            'div',
            { style: { flex: '1 1 250px', minWidth: '230px' } },
            // Live pairing confirmation card
            h(
              'div',
              {
                style: {
                  padding: '12px 14px',
                  borderRadius: '14px',
                  background: statusBannerBg,
                  marginBottom: '14px',
                },
              },
              h(
                'div',
                {
                  style: {
                    display: 'flex',
                    alignItems: 'center',
                    gap: '8px',
                    fontSize: '14px',
                    fontWeight: 700,
                    color: statusBannerFg,
                  },
                },
                h('span', {
                  style: {
                    width: '8px',
                    height: '8px',
                    borderRadius: '50%',
                    background: 'currentColor',
                    flexShrink: 0,
                  },
                }),
                statusHeadline
              ),
              h(
                'div',
                {
                  style: {
                    marginTop: '5px',
                    fontSize: '12px',
                    lineHeight: 1.45,
                    color: 'var(--dsw-alias-label-secondary, #475569)',
                  },
                },
                statusDetail
              )
            ),

            // Primary action(s): Copy Pairing Link (or Retry on LAN error / Enable if paused)
            h(
              'div',
              { style: { display: 'flex', flexWrap: 'wrap', gap: '8px', alignItems: 'center' } },
              lanError
                ? h(
                    'button',
                    {
                      type: 'button',
                      disabled: busy,
                      style: btnStyle(true),
                      onClick: function () {
                        runAction({ action: 'setLanEnabled', enabled: true }, zh ? '已重新启动局域网连接服务' : 'LAN listener restarted');
                      },
                    },
                    zh ? '重试启动' : 'Retry'
                  )
                : (!isReachable && data && !isShared)
                  ? h(
                      'button',
                      {
                        type: 'button',
                        disabled: busy,
                        style: btnStyle(true),
                        onClick: function () {
                          runAction({ action: 'setLanEnabled', enabled: true }, zh ? '已开启手机配对' : 'Pairing enabled');
                        },
                      },
                      zh ? '开启手机配对' : 'Enable Pairing'
                    )
                  : activeEp
                    ? h(
                        'button',
                        {
                          type: 'button',
                          disabled: busy,
                          style: btnStyle(true),
                          onClick: function () {
                            copyTextSafe(activeEp.url).then(
                              function () { notify(zh ? '已复制配对链接，可直接粘贴到手机 GrassBag' : 'Pairing link copied'); },
                              function () { notify(zh ? '复制失败，请手动选中复制' : 'Copy failed'); }
                            );
                          },
                        },
                        zh ? '复制配对链接' : 'Copy Pairing Link'
                      )
                    : null,
              pairStatus === 'connected'
                ? h(
                    'button',
                    {
                      type: 'button',
                      disabled: busy,
                      style: btnStyle(false),
                      onClick: function () {
                        runAction({ action: 'newPairingCode' }, zh ? '已刷新二维码，等待新设备扫码' : 'Fresh QR code ready');
                      },
                    },
                    zh ? '配对新设备' : 'Pair Another Device'
                  )
                : null,
              h(
                'button',
                {
                  type: 'button',
                  style: Object.assign({}, btnStyle(false), { padding: '9px 12px' }),
                  onClick: function () { setShowMore(function (v) { return !v; }); },
                },
                showMore ? (zh ? '收起更多' : 'Less') : (zh ? '更多' : 'More')
              )
            ),

            toast
              ? h(
                  'div',
                  {
                    style: {
                      marginTop: '10px',
                      fontSize: '12px',
                      fontWeight: 600,
                      color: accentInk,
                    },
                  },
                  toast
                )
              : null
          )
        ),

        // Collapsible "更多" drawer: NIC switcher, custom port, copy/rotate token, pause LAN, technical metadata
        showMore
          ? h(
              'div',
              {
                style: {
                  marginTop: '18px',
                  paddingTop: '16px',
                  borderTop: '1px solid var(--dsw-alias-border-l2, rgba(127,127,127,0.16))',
                  display: 'flex',
                  flexDirection: 'column',
                  gap: '12px',
                },
              },
              endpoints.length > 1
                ? h(
                    'div',
                    null,
                    h(
                      'div',
                      { style: { fontSize: '11.5px', fontWeight: 600, color: 'var(--dsw-alias-label-tertiary, #64748b)', marginBottom: '6px' } },
                      zh ? '切换网卡地址（默认已推荐当前局域网地址）' : 'Switch Network Adapter'
                    ),
                    h(
                      'div',
                      { style: { display: 'flex', flexWrap: 'wrap', gap: '6px' } },
                      endpoints.map(function (ep, idx) {
                        var active = idx === safeIdx;
                        return h(
                          'button',
                          {
                            key: ep.ip + ':' + ep.iface,
                            type: 'button',
                            onClick: function () { setSelectedIdx(idx); },
                            style: {
                              padding: '5px 10px',
                              borderRadius: '9px',
                              fontSize: '12px',
                              fontWeight: 600,
                              cursor: 'pointer',
                              border: active
                                ? ('1px solid ' + accentInk)
                                : '1px solid var(--dsw-alias-border-l2, rgba(127,127,127,0.22))',
                              background: active ? accentSoft : 'transparent',
                              color: active ? accentInk : 'var(--dsw-alias-label-secondary, inherit)',
                            },
                          },
                          (ep.label || ep.iface) + ' · ' + ep.ip
                        );
                      })
                    )
                  )
                : null,

              activeEp
                ? h(
                    'div',
                    {
                      style: {
                        padding: '9px 11px',
                        borderRadius: '10px',
                        border: '1px solid var(--dsw-alias-border-l2, rgba(127,127,127,0.2))',
                        background: 'var(--dsw-alias-bg-layer-2, rgba(127,127,127,0.05))',
                        fontFamily: 'ui-monospace, SFMono-Regular, Menlo, monospace',
                        fontSize: '11.5px',
                        wordBreak: 'break-all',
                      },
                    },
                    activeEp.url
                  )
                : null,

              h(
                'div',
                { style: { display: 'flex', flexWrap: 'wrap', gap: '8px' } },
                h(
                  'button',
                  {
                    type: 'button',
                    disabled: busy,
                    style: btnStyle(false),
                    onClick: function () {
                      runAction({ action: 'newPairingCode' }, zh ? '已刷新二维码' : 'QR code refreshed');
                    },
                  },
                  zh ? '刷新二维码' : 'Refresh QR'
                ),
                data && data.token
                  ? h(
                      'button',
                      {
                        type: 'button',
                        disabled: busy,
                        style: btnStyle(false),
                        onClick: function () {
                          copyTextSafe(data.token).then(
                            function () { notify(zh ? '已复制访问令牌' : 'Token copied'); },
                            function () { notify(zh ? '复制失败' : 'Copy failed'); }
                          );
                        },
                      },
                      zh ? '复制令牌' : 'Copy Token'
                    )
                  : null,
                data && (data.canRotateToken !== undefined ? data.canRotateToken : data.mode === 'lan-bridge')
                  ? h(
                      'button',
                      {
                        type: 'button',
                        disabled: busy,
                        style: btnStyle(false),
                        onClick: function () {
                          runAction({ action: 'rotateToken' }, zh ? '已重置令牌并更新二维码' : 'Token rotated');
                        },
                      },
                      zh ? '重置令牌' : 'Rotate Token'
                    )
                  : null,
                data && !isShared
                  ? h(
                      'button',
                      {
                        type: 'button',
                        disabled: busy,
                        style: btnStyle(false),
                        onClick: function () {
                          var nextEnabled = !(data.lan && data.lan.enabled);
                          runAction(
                            { action: 'setLanEnabled', enabled: nextEnabled },
                            nextEnabled
                              ? (zh ? '已开启局域网桥接' : 'LAN Bridge enabled')
                              : (zh ? '已暂停局域网桥接' : 'LAN Bridge paused')
                          );
                        },
                      },
                      data.lan && data.lan.enabled
                        ? (zh ? '暂停局域网桥接' : 'Pause LAN Bridge')
                        : (zh ? '开启局域网桥接' : 'Enable LAN Bridge')
                    )
                  : null
              ),

              !compact && data && !isShared && data.lan && data.lan.enabled
                ? h(
                    'div',
                    {
                      style: {
                        display: 'flex',
                        alignItems: 'center',
                        gap: '8px',
                        flexWrap: 'wrap',
                        fontSize: '12px',
                        color: 'var(--dsw-alias-label-secondary, #475569)',
                      },
                    },
                    h('span', null, zh ? '监听端口（冲突自动顺延）：' : 'Port (auto-avoids conflict):'),
                    h('input', {
                      type: 'number',
                      min: 1024,
                      max: 65535,
                      value: portInput,
                      onChange: function (e) { setPortInput(e.target.value); },
                      style: {
                        width: '88px',
                        padding: '5px 8px',
                        borderRadius: '8px',
                        border: '1px solid var(--dsw-alias-border-l2, rgba(127,127,127,0.25))',
                        background: 'var(--dsw-alias-bg-layer-1, transparent)',
                        color: 'var(--dsw-alias-label-primary, inherit)',
                        fontFamily: 'ui-monospace, SFMono-Regular, Menlo, monospace',
                        fontSize: '12px',
                      },
                    }),
                    h(
                      'button',
                      {
                        type: 'button',
                        disabled: busy,
                        style: btnStyle(false),
                        onClick: function () {
                          var p = Number(portInput);
                          if (!Number.isInteger(p) || p < 1024 || p > 65535) {
                            notify(zh ? '请输入 1024-65535 之间的端口号' : 'Enter a port between 1024 and 65535');
                            return;
                          }
                          runAction({ action: 'setLanPort', port: p }, zh ? '已切换监听端口' : 'Port updated');
                        },
                      },
                      zh ? '应用端口' : 'Apply Port'
                    )
                  )
                : null,

              data && data.autoUpdate
                ? h(
                    'div',
                    {
                      style: {
                        display: 'flex',
                        alignItems: 'center',
                        justifyContent: 'space-between',
                        gap: '10px',
                        flexWrap: 'wrap',
                        padding: '8px 10px',
                        borderRadius: '10px',
                        border: '1px solid var(--dsw-alias-border-l2, rgba(127,127,127,0.22))',
                        background: 'var(--gb-well-bg)',
                      },
                    },
                    h(
                      'label',
                      {
                        style: {
                          display: 'inline-flex',
                          alignItems: 'center',
                          gap: '6px',
                          fontSize: '12px',
                          fontWeight: 600,
                          cursor: 'pointer',
                        },
                      },
                      h('input', {
                        type: 'checkbox',
                        disabled: busy,
                        checked: Boolean(data.autoUpdate.autoUpdateBridge || data.autoUpdate.autoUpdatePlugins),
                        onChange: function (e) {
                          var nextOn = Boolean(e.target.checked);
                          runAction(
                            { action: 'setAutoUpdate', autoUpdateBridge: nextOn, autoUpdatePlugins: nextOn },
                            nextOn
                              ? (zh ? '已开启插件自动更新' : 'Auto-update enabled')
                              : (zh ? '已关闭插件自动更新' : 'Auto-update disabled')
                          );
                        },
                      }),
                      zh ? '自动更新连接助手与插件' : 'Auto-update bridge & plugins'
                    ),
                    h(
                      'button',
                      {
                        type: 'button',
                        disabled: busy,
                        style: btnStyle(false),
                        onClick: function () {
                          runAction(
                            { action: 'applyPluginUpdates', target: 'all', force: true },
                            zh ? '已检查并应用可用更新' : 'Checked and applied updates'
                          );
                        },
                      },
                      zh ? '检查并更新' : 'Check & Update'
                    )
                  )
                : null,

              data
                ? h(
                    'div',
                    {
                      style: {
                        fontSize: '11.5px',
                        color: 'var(--dsw-alias-label-tertiary, #64748b)',
                        display: 'flex',
                        flexWrap: 'wrap',
                        gap: '12px',
                      },
                    },
                    h('span', null, (zh ? '端口：' : 'Port: ') + (data.activePort || '--')),
                    h('span', null, (zh ? '当前在线连接数：' : 'Active streams: ') + (data.connectedClients || 0)),
                    h('span', null, 'dsh-gbridge v' + data.bridgeVersion)
                  )
                : null
            )
          : null
      );
    }

    async function fetchHostPresets() {
      var res = await transportFetch(PRESETS_ROUTE, { method: 'GET' });
      var data = await parseJsonSafe(res);
      if (!res.ok) {
        throw new Error((data && data.error && data.error.message) || ('HTTP ' + res.status));
      }
      var list = Array.isArray(data && data.presets) ? data.presets : [];
      return { presets: list, selectedDefault: (data && data.selectedDefault) || 'standard' };
    }

    async function downloadPresetArchive(queryString, fallbackFilename) {
      var res = await transportFetch(PRESETS_ROUTE + '?' + queryString, { method: 'GET' });
      if (!res.ok) {
        var errData = await parseJsonSafe(res);
        throw new Error((errData && errData.error && errData.error.message) || ('HTTP ' + res.status));
      }
      var blob = await res.blob();
      var disp = res.headers && typeof res.headers.get === 'function' ? (res.headers.get('content-disposition') || '') : '';
      var m = /filename="([^"]+)"/i.exec(disp);
      var filename = (m && m[1]) ? m[1] : fallbackFilename;
      if (typeof URL !== 'undefined' && typeof URL.createObjectURL === 'function') {
        // Desktop DSH Electron exposes `window.dshDesktop.fileActions.save` for native Save As dialog.
        var desktopSave = typeof window !== 'undefined' &&
          window.dshDesktop &&
          window.dshDesktop.fileActions &&
          typeof window.dshDesktop.fileActions.save === 'function'
          ? window.dshDesktop.fileActions.save
          : null;
        if (desktopSave) {
          var desktopUrl = URL.createObjectURL(blob);
          try {
            var saveResult = await desktopSave({
              url: desktopUrl,
              name: filename,
              mediaType: 'application/zip',
              mode: 'saveAs',
            });
            if (saveResult && saveResult.status === 'cancelled') {
              return { filename: filename, size: blob.size, cancelled: true };
            }
            return {
              filename: filename,
              size: blob.size,
              path: saveResult && saveResult.path ? saveResult.path : '',
              cancelled: false,
            };
          } catch (_desktopErr) {
            // Fall through to standard anchor download if Electron IPC save declines.
          } finally {
            setTimeout(function () { URL.revokeObjectURL(desktopUrl); }, 2500);
          }
        }
        var fallbackUrl = URL.createObjectURL(blob);
        if (typeof document !== 'undefined') {
          try {
            var a = document.createElement('a');
            a.href = fallbackUrl;
            a.download = filename;
            a.style.display = 'none';
            document.body.appendChild(a);
            a.click();
            document.body.removeChild(a);
          } finally {
            setTimeout(function () { URL.revokeObjectURL(fallbackUrl); }, 2500);
          }
        } else {
          URL.revokeObjectURL(fallbackUrl);
        }
      }
      return { filename: filename, size: blob.size, cancelled: false };
    }

    async function fetchPresetYamlPayload(presetId) {
      var res = await transportFetch(
        PRESETS_ROUTE + '?export=' + encodeURIComponent(presetId) + '&format=yaml',
        { method: 'GET' }
      );
      var data = await parseJsonSafe(res);
      if (!res.ok) {
        throw new Error((data && data.error && data.error.message) || ('HTTP ' + res.status));
      }
      return data;
    }

    async function importPresetFromFile(file) {
      var buf = await file.arrayBuffer();
      var bytes = new Uint8Array(buf);
      var bin = '';
      var chunk = 0x8000;
      for (var i = 0; i < bytes.length; i += chunk) {
        bin += String.fromCharCode.apply(null, bytes.subarray(i, i + chunk));
      }
      var b64 = btoa(bin);
      var res = await transportFetch(PRESETS_ROUTE, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({
          filename: file.name || 'preset.zip',
          dataBase64: b64,
          overwrite: true,
        }),
      });
      var data = await parseJsonSafe(res);
      if (!res.ok) {
        throw new Error((data && data.error && data.error.message) || ('HTTP ' + res.status));
      }
      return data;
    }

    function PresetExportSection() {
      var zh = isZhLocale();
      var presetsTuple = useState([]);
      var presets = presetsTuple[0];
      var setPresets = presetsTuple[1];
      var loadingTuple = useState(true);
      var loading = loadingTuple[0];
      var setLoading = loadingTuple[1];
      var busyIdTuple = useState('');
      var busyId = busyIdTuple[0];
      var setBusyId = busyIdTuple[1];
      var errTuple = useState('');
      var errMsg = errTuple[0];
      var setErrMsg = errTuple[1];
      var noteTuple = useState('');
      var noteMsg = noteTuple[0];
      var setNoteMsg = noteTuple[1];
      var mountedRef = useRefSafe(true);
      var noteTimerRef = useRefSafe(null);
      var fileInputRef = useRefSafe(null);

      var showNote = useCallback(function (msg) {
        if (!mountedRef.current) return;
        setNoteMsg(msg);
        if (noteTimerRef.current) clearTimeout(noteTimerRef.current);
        noteTimerRef.current = setTimeout(function () {
          if (!mountedRef.current) return;
          setNoteMsg(function (cur) { return cur === msg ? '' : cur; });
        }, 3200);
      }, []);

      var loadPresets = useCallback(async function () {
        if (mountedRef.current) {
          setLoading(true);
          setErrMsg('');
        }
        try {
          var res = await fetchHostPresets();
          if (!mountedRef.current) return;
          setPresets(res.presets);
        } catch (err) {
          if (!mountedRef.current) return;
          setErrMsg(err && err.message ? err.message : String(err));
        } finally {
          if (mountedRef.current) setLoading(false);
        }
      }, []);

      useEffect(function () {
        mountedRef.current = true;
        loadPresets();
        return function () {
          mountedRef.current = false;
          if (noteTimerRef.current) clearTimeout(noteTimerRef.current);
        };
      }, [loadPresets]);

      var smallBtnStyle = function (primary) {
        var isDisabled = Boolean(busyId) || loading;
        return {
          padding: '6px 11px',
          borderRadius: '9px',
          border: primary ? 'none' : '1px solid var(--dsw-alias-border-l2, rgba(127,127,127,0.24))',
          background: primary ? 'var(--gb-accent-fill, #0f766e)' : 'var(--gb-well-bg, rgba(127,127,127,0.06))',
          color: primary ? '#ffffff' : 'var(--dsw-alias-label-primary, inherit)',
          fontSize: '12px',
          fontWeight: 600,
          cursor: isDisabled ? 'default' : 'pointer',
          opacity: isDisabled ? 0.55 : 1,
          whiteSpace: 'nowrap',
        };
      };

      var handleExportOne = async function (p) {
        setBusyId('zip:' + p.id);
        setErrMsg('');
        try {
          var out = await downloadPresetArchive('export=' + encodeURIComponent(p.id), 'preset-' + p.id + '-export.zip');
          if (!out.cancelled) {
            var loc = out.path ? ('（' + out.path + '）') : '';
            showNote(zh ? ('已导出 ' + out.filename + loc + '，可直接导入手机 GrassBag') : ('Exported ' + out.filename));
          }
        } catch (err) {
          setErrMsg(err && err.message ? err.message : String(err));
        } finally {
          if (mountedRef.current) setBusyId('');
        }
      };

      var handleCopyYaml = async function (p) {
        setBusyId('yaml:' + p.id);
        setErrMsg('');
        try {
          var payload = await fetchPresetYamlPayload(p.id);
          await copyTextSafe((payload && payload.yaml) || '');
          showNote(zh ? ('已复制「' + (p.name || p.id) + '」的预设 YAML') : ('Copied YAML for ' + (p.name || p.id)));
        } catch (err) {
          setErrMsg(err && err.message ? err.message : String(err));
        } finally {
          if (mountedRef.current) setBusyId('');
        }
      };

      var handleExportAll = async function () {
        setBusyId('all');
        setErrMsg('');
        try {
          var out = await downloadPresetArchive('exportAll=1', 'dsh-presets-all-export.zip');
          if (!out.cancelled) {
            var loc = out.path ? ('（' + out.path + '）') : '';
            showNote(zh ? ('已批量导出全部预设：' + out.filename + loc) : ('Exported all presets: ' + out.filename));
          }
        } catch (err) {
          setErrMsg(err && err.message ? err.message : String(err));
        } finally {
          if (mountedRef.current) setBusyId('');
        }
      };

      var handleFilePicked = async function (ev) {
        var file = ev && ev.target && ev.target.files && ev.target.files[0];
        if (!file) return;
        if (ev.target) ev.target.value = '';
        setBusyId('import');
        setErrMsg('');
        try {
          var res = await importPresetFromFile(file);
          var pname = (res && res.preset && (res.preset.name || res.preset.id)) || file.name;
          showNote(zh ? ('已导入预设「' + pname + '」') : ('Imported preset "' + pname + '"'));
          await loadPresets();
        } catch (err) {
          setErrMsg(err && err.message ? err.message : String(err));
        } finally {
          if (mountedRef.current) setBusyId('');
        }
      };

      return h(
        'div',
        {
          style: {
            marginTop: '16px',
            borderRadius: '18px',
            border: '1px solid var(--dsw-alias-border-l2, rgba(127,127,127,0.18))',
            background: 'var(--dsw-alias-bg-layer-1, rgba(127,127,127,0.03))',
            padding: '18px 20px',
          },
        },
        h('input', {
          ref: fileInputRef,
          type: 'file',
          accept: '.zip,.tgz,.gz,.yml,.yaml,.json,.md,.txt',
          style: { display: 'none' },
          onChange: handleFilePicked,
        }),
        h(
          'div',
          {
            style: {
              display: 'flex',
              alignItems: 'flex-start',
              justifyContent: 'space-between',
              gap: '12px',
              flexWrap: 'wrap',
              marginBottom: '12px',
            },
          },
          h(
            'div',
            null,
            h(
              'div',
              { style: { fontSize: '15px', fontWeight: 700, color: 'var(--dsw-alias-label-primary, inherit)' } },
              zh ? ('预设导出与同步（' + presets.length + '）') : ('Agent Preset Export (' + presets.length + ')')
            ),
            h(
              'div',
              { style: { fontSize: '12px', color: 'var(--dsw-alias-label-tertiary, #64748b)', marginTop: '3px', lineHeight: 1.45 } },
              zh
                ? '一键导出为标准 .zip 预设包（含 preset-*.insert.yml 与 prompt-inject.md），可在手机 GrassBag「预设管理 → 导入本地预设」直接导入。'
                : 'Export any preset as a portable .zip bundle (with preset-*.insert.yml & prompt-inject.md) for GrassBag mobile.'
            )
          ),
          h(
            'div',
            { style: { display: 'flex', gap: '8px', flexWrap: 'wrap' } },
            h(
              'button',
              {
                type: 'button',
                disabled: Boolean(busyId),
                style: smallBtnStyle(false),
                onClick: function () {
                  if (fileInputRef.current) fileInputRef.current.click();
                },
              },
              busyId === 'import' ? (zh ? '导入中…' : 'Importing…') : (zh ? '导入预设' : 'Import')
            ),
            presets.length > 0
              ? h(
                  'button',
                  {
                    type: 'button',
                    disabled: Boolean(busyId),
                    style: smallBtnStyle(true),
                    onClick: handleExportAll,
                  },
                  busyId === 'all' ? (zh ? '打包中…' : 'Exporting…') : (zh ? '导出全部 .zip' : 'Export All .zip')
                )
              : null,
            h(
              'button',
              {
                type: 'button',
                disabled: loading,
                style: smallBtnStyle(false),
                onClick: loadPresets,
              },
              zh ? '刷新' : 'Refresh'
            )
          )
        ),
        errMsg
          ? h(
              'div',
              {
                role: 'alert',
                style: {
                  marginBottom: '10px',
                  padding: '8px 11px',
                  borderRadius: '10px',
                  fontSize: '12px',
                  color: 'var(--gb-error-ink, #dc2626)',
                  background: 'var(--gb-error-soft, rgba(239,68,68,0.10))',
                },
              },
              errMsg
            )
          : null,
        noteMsg
          ? h(
              'div',
              {
                role: 'status',
                'aria-live': 'polite',
                style: {
                  marginBottom: '10px',
                  padding: '8px 11px',
                  borderRadius: '10px',
                  fontSize: '12px',
                  fontWeight: 600,
                  color: 'var(--gb-accent-ink, #0f766e)',
                  background: 'var(--gb-accent-soft, rgba(15,118,110,0.11))',
                },
              },
              noteMsg
            )
          : null,
        loading && presets.length === 0
          ? h(
              'div',
              { style: { padding: '14px 0', fontSize: '12.5px', color: 'var(--dsw-alias-label-tertiary, #64748b)' } },
              zh ? '正在读取本机 DSH 预设列表…' : 'Loading presets…'
            )
          : presets.length === 0
            ? h(
                'div',
                { style: { padding: '14px 0', fontSize: '12.5px', color: 'var(--dsw-alias-label-tertiary, #64748b)' } },
                zh ? '当前宿主机暂未发现可导出的智能体预设。' : 'No agent presets found on this host.'
              )
            : h(
                'div',
                { style: { display: 'flex', flexDirection: 'column', gap: '8px' } },
                presets.map(function (p) {
                  var isZipBusy = busyId === 'zip:' + p.id;
                  var isYamlBusy = busyId === 'yaml:' + p.id;
                  return h(
                    'div',
                    {
                      key: p.id,
                      style: {
                        display: 'flex',
                        alignItems: 'center',
                        justifyContent: 'space-between',
                        gap: '12px',
                        flexWrap: 'wrap',
                        padding: '10px 12px',
                        borderRadius: '12px',
                        border: '1px solid var(--dsw-alias-border-l2, rgba(127,127,127,0.16))',
                        background: 'var(--dsw-alias-bg-layer-2, rgba(127,127,127,0.04))',
                      },
                    },
                    h(
                      'div',
                      { style: { minWidth: '180px', flex: '1 1 220px' } },
                      h(
                        'div',
                        { style: { display: 'flex', alignItems: 'center', gap: '6px', flexWrap: 'wrap' } },
                        h(
                          'span',
                          { style: { fontSize: '13.5px', fontWeight: 700, color: 'var(--dsw-alias-label-primary, inherit)' } },
                          p.name || p.id
                        ),
                        h(
                          'span',
                          {
                            style: {
                              fontSize: '11px',
                              fontFamily: 'ui-monospace, SFMono-Regular, Menlo, monospace',
                              color: 'var(--dsw-alias-label-tertiary, #64748b)',
                            },
                          },
                          p.id
                        ),
                        p.isDefault
                          ? h(
                              'span',
                              {
                                style: {
                                  fontSize: '10.5px',
                                  fontWeight: 600,
                                  padding: '1px 6px',
                                  borderRadius: '6px',
                                  background: 'var(--gb-accent-soft, rgba(15,118,110,0.14))',
                                  color: 'var(--gb-accent-ink, #0f766e)',
                                },
                              },
                              zh ? '默认' : 'Default'
                            )
                          : null,
                        p.source === 'local'
                          ? h(
                              'span',
                              {
                                style: {
                                  fontSize: '10.5px',
                                  fontWeight: 600,
                                  padding: '1px 6px',
                                  borderRadius: '6px',
                                  background: 'var(--gb-info-soft, rgba(59,130,246,0.14))',
                                  color: 'var(--gb-info-ink, #2563eb)',
                                },
                              },
                              zh ? '本地' : 'Local'
                            )
                          : null
                      ),
                      p.description
                        ? h(
                            'div',
                            {
                              style: {
                                fontSize: '12px',
                                color: 'var(--dsw-alias-label-secondary, #64748b)',
                                marginTop: '2px',
                                lineHeight: 1.4,
                              },
                            },
                            p.description
                          )
                        : null
                    ),
                    h(
                      'div',
                      { style: { display: 'flex', gap: '6px', flexShrink: 0 } },
                      h(
                        'button',
                        {
                          type: 'button',
                          disabled: Boolean(busyId),
                          style: smallBtnStyle(true),
                          onClick: function () { handleExportOne(p); },
                        },
                        isZipBusy ? (zh ? '导出中…' : 'Exporting…') : (zh ? '导出 .zip' : 'Export .zip')
                      ),
                      h(
                        'button',
                        {
                          type: 'button',
                          disabled: Boolean(busyId),
                          style: smallBtnStyle(false),
                          onClick: function () { handleCopyYaml(p); },
                        },
                        isYamlBusy ? (zh ? '复制中…' : 'Copying…') : (zh ? '复制 YAML' : 'Copy YAML')
                      )
                    )
                  );
                })
              )
      );
    }

    // ---------------- Models.dev Automatic Parameter Completion for DSH Models Settings ----------------

    function formatCapacityToken(num) {
      var n = Number(num);
      if (!Number.isFinite(n) || n <= 0) return '';
      var rounded = Math.round(n);
      if (rounded >= 1000000 && rounded % 1000000 === 0) {
        return String(rounded / 1000000) + 'M';
      }
      if (rounded >= 1000 && rounded % 1000 === 0) {
        return String(rounded / 1000) + 'K';
      }
      return String(rounded);
    }

    function humanizeTokenBadge(num) {
      var n = Number(num);
      if (!Number.isFinite(n) || n <= 0) return '';
      if (n >= 1000000) {
        var m = Math.round((n / 1000000) * 10) / 10;
        return String(m) + 'M';
      }
      if (n >= 1024 && n % 1024 === 0 && n % 1000 !== 0) {
        return String(Math.round(n / 1024)) + 'K';
      }
      if (n >= 1000) {
        return String(Math.round(n / 1000)) + 'K';
      }
      return String(Math.round(n));
    }

    async function queryModelsDevApi(paramsObj) {
      var qs = new URLSearchParams();
      Object.keys(paramsObj || {}).forEach(function (k) {
        var v = paramsObj[k];
        if (v !== undefined && v !== null && v !== '') {
          qs.set(k, String(v));
        }
      });
      var path = qs.toString() ? (MODELS_DEV_ROUTE + '?' + qs.toString()) : MODELS_DEV_ROUTE;
      var res = await transportFetch(path, { method: 'GET' });
      var data = await parseJsonSafe(res);
      if (!res.ok) {
        throw new Error((data && data.error && data.error.message) || ('HTTP ' + res.status));
      }
      return data || {};
    }

    async function mutateModelsDevApi(payload) {
      var res = await transportFetch(MODELS_DEV_ROUTE, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify(payload || {}),
      });
      var data = await parseJsonSafe(res);
      if (!res.ok) {
        throw new Error((data && data.error && data.error.message) || ('HTTP ' + res.status));
      }
      return data || {};
    }

    function setNativeReactInputValue(inputEl, nextVal) {
      if (!inputEl) return false;
      var strVal = String(nextVal === undefined || nextVal === null ? '' : nextVal);
      if (inputEl.value === strVal) return false;
      try {
        var proto = typeof window !== 'undefined' && window.HTMLInputElement
          ? window.HTMLInputElement.prototype
          : Object.getPrototypeOf(inputEl);
        var desc = proto ? Object.getOwnPropertyDescriptor(proto, 'value') : null;
        if (desc && typeof desc.set === 'function') {
          desc.set.call(inputEl, strVal);
        } else {
          inputEl.value = strVal;
        }
        inputEl.dispatchEvent(new Event('input', { bubbles: true }));
        inputEl.dispatchEvent(new Event('change', { bubbles: true }));
        return true;
      } catch (_err) {
        return false;
      }
    }

    function isDomElementInActiveView(el) {
      if (!el || typeof el.closest !== 'function') return true;
      if (el.closest('[hidden], [aria-hidden="true"]')) return false;
      return true;
    }

    function ensureParentDetailsOpen(el) {
      if (!el || typeof el.closest !== 'function') return;
      var det = el.closest('details');
      if (det && !det.open) {
        det.open = true;
      }
    }

    function extractEditorContextHints(el) {
      var info = { provider: '', baseURL: '' };
      if (!el || typeof el.closest !== 'function') return info;
      var card = el.closest('li, form, section, article, [role="tabpanel"]') || el.parentElement;
      if (!card || typeof card.querySelectorAll !== 'function') return info;
      var inputs = card.querySelectorAll('input, select');
      for (var i = 0; i < inputs.length; i++) {
        var inp = inputs[i];
        if (!isDomElementInActiveView(inp)) continue;
        var lbl = String(inp.getAttribute('aria-label') || inp.getAttribute('placeholder') || '').toLowerCase();
        var val = String(inp.value || '').trim();
        if (!val) continue;
        if (!info.baseURL && (lbl.indexOf('api 地址') >= 0 || lbl.indexOf('base url') >= 0 || /^https?:\/\//i.test(val))) {
          if (/^https?:\/\//i.test(val)) info.baseURL = val;
        }
        if (!info.provider && (inp.tagName === 'SELECT' || lbl.indexOf('provider id') >= 0)) {
          if (!/\s/.test(val) && val.indexOf('openai-') !== 0 && val.indexOf('anthropic-') !== 0) {
            info.provider = val;
          }
        }
      }
      return info;
    }

    function isModelIdInputEl(el) {
      if (!el || el.tagName !== 'INPUT' || el.type !== 'text') return false;
      var aria = String(el.getAttribute('aria-label') || '');
      return /^(?:模型\s*ID|Model\s*ID)\s+\d+$/i.test(aria.trim());
    }

    function isAddModelButtonEl(btn) {
      if (!btn || btn.tagName !== 'BUTTON') return false;
      var txt = String(btn.textContent || '').trim();
      return txt === '添加模型' || txt === 'Add model';
    }

    function findVisibleAddModelButton(scopeEl) {
      var root = scopeEl || (typeof document !== 'undefined' ? document : null);
      if (!root || typeof root.querySelectorAll !== 'function') return null;
      var btns = root.querySelectorAll('button');
      for (var i = 0; i < btns.length; i++) {
        if (isAddModelButtonEl(btns[i]) && !btns[i].disabled && isDomElementInActiveView(btns[i])) {
          return btns[i];
        }
      }
      return null;
    }

    function findDomModelRows(scopeEl) {
      var root = scopeEl || (typeof document !== 'undefined' ? document : null);
      if (!root || typeof root.querySelectorAll !== 'function') return [];
      var inputs = root.querySelectorAll('input[type="text"]');
      var rows = [];
      for (var i = 0; i < inputs.length; i++) {
        var inp = inputs[i];
        if (!isModelIdInputEl(inp) || !isDomElementInActiveView(inp)) continue;
        var aria = String(inp.getAttribute('aria-label') || '').trim();
        var posMatch = /(\d+)$/.exec(aria);
        var pos = posMatch ? posMatch[1] : '';
        var rowTop = inp.parentElement;
        var entryBox = rowTop ? rowTop.parentElement : null;
        if (!entryBox) continue;
        rows.push({
          position: pos,
          entryEl: entryBox,
          idInput: inp,
        });
      }
      return rows;
    }

    function waitNextUiTick(ms) {
      return new Promise(function (resolve) {
        setTimeout(resolve, ms || 28);
      });
    }

    async function applySpecToDomModelRow(rowInfo, spec, opts) {
      if (!rowInfo || !rowInfo.entryEl || !spec) return { changed: false, fields: [] };
      var overwrite = Boolean(opts && opts.overwrite);
      var setIdToo = Boolean(opts && opts.setId);
      var entryEl = rowInfo.entryEl;
      var changedFields = [];
      var prevActive = typeof document !== 'undefined' ? document.activeElement : null;

      ensureParentDetailsOpen(entryEl);

      if (setIdToo && rowInfo.idInput) {
        if (setNativeReactInputValue(rowInfo.idInput, spec.id)) {
          changedFields.push('id');
        }
      }

      // 1. Display Name input (second text input in top row)
      var topInputs = entryEl.querySelectorAll('input[type="text"]');
      var nameInput = null;
      for (var i = 0; i < topInputs.length; i++) {
        var nmAria = String(topInputs[i].getAttribute('aria-label') || '');
        if (/^(?:显示名称|Display\s*name)\s+\d+$/i.test(nmAria.trim())) {
          nameInput = topInputs[i];
          break;
        }
      }
      if (nameInput && spec.name) {
        var curName = String(nameInput.value || '').trim();
        var curId = String((rowInfo.idInput && rowInfo.idInput.value) || spec.id || '').trim();
        if (!curName || curName === curId || overwrite) {
          if (setNativeReactInputValue(nameInput, spec.name)) {
            changedFields.push('name');
          }
        }
      }

      // 2. Temporarily expand "模型选项 / Model options" disclosure if collapsed, then collapse back after fill
      // so batch fill & blur autofill never create a 2,500px wall of open drawers or shift button click targets!
      var toggleBtn = entryEl.querySelector('button[aria-expanded]');
      var wasCollapsed = Boolean(toggleBtn && toggleBtn.getAttribute('aria-expanded') === 'false');
      if (wasCollapsed) {
        toggleBtn.click();
        await waitNextUiTick(28);
      }

      // 3. Context window & Max output tokens inputs
      var allInputs = entryEl.querySelectorAll('input[type="text"]');
      var ctxInput = null;
      var maxInput = null;
      for (var j = 0; j < allInputs.length; j++) {
        var lbl = String(allInputs[j].getAttribute('aria-label') || '').trim();
        if (/^(?:上下文窗口|Context\s*window)\s+\d+$/i.test(lbl)) ctxInput = allInputs[j];
        else if (/^(?:最大输出|Max\s*output)/i.test(lbl)) maxInput = allInputs[j];
      }
      if (ctxInput && spec.contextWindow) {
        var curCtx = String(ctxInput.value || '').trim();
        if (!curCtx || overwrite) {
          if (setNativeReactInputValue(ctxInput, formatCapacityToken(spec.contextWindow))) {
            changedFields.push('contextWindow');
          }
        }
      }
      if (maxInput && spec.maxTokens) {
        var curMax = String(maxInput.value || '').trim();
        if (!curMax || overwrite) {
          if (setNativeReactInputValue(maxInput, formatCapacityToken(spec.maxTokens))) {
            changedFields.push('maxTokens');
          }
        }
      }

      // 4. Image modality checkbox inside `<fieldset>` (with retry if `inputLoading` briefly disables it)
      var wantImage = Boolean(spec.supportsImage || (Array.isArray(spec.inputModalities) && spec.inputModalities.indexOf('image') >= 0));
      var syncImageModality = function () {
        var fieldset = entryEl.querySelector('fieldset');
        if (!fieldset) return 'missing';
        var checkboxes = fieldset.querySelectorAll('input[type="checkbox"]');
        var imgCheckbox = checkboxes.length >= 2 ? checkboxes[1] : null;
        if (!imgCheckbox) return 'missing';
        if (imgCheckbox.disabled) return 'disabled';
        if (wantImage && !imgCheckbox.checked) {
          imgCheckbox.click();
          return 'changed';
        }
        if (!wantImage && overwrite && imgCheckbox.checked) {
          imgCheckbox.click();
          return 'changed';
        }
        return 'unchanged';
      };
      var imgStatus = syncImageModality();
      if (imgStatus === 'disabled') {
        await waitNextUiTick(140);
        imgStatus = syncImageModality();
      }
      if (imgStatus === 'changed') {
        changedFields.push('image');
      }

      if (wasCollapsed && toggleBtn && toggleBtn.getAttribute('aria-expanded') === 'true') {
        await waitNextUiTick(12);
        toggleBtn.click();
      }
      if (
        prevActive &&
        typeof document !== 'undefined' &&
        document.activeElement !== prevActive &&
        document.contains &&
        document.contains(prevActive) &&
        typeof prevActive.focus === 'function'
      ) {
        try { prevActive.focus({ preventScroll: true }); } catch (_) {}
      }

      return { changed: changedFields.length > 0, fields: changedFields };
    }

    async function autoCompleteDomRowsInScope(scopeEl, providerHint, overwrite) {
      var rows = findDomModelRows(scopeEl);
      if (rows.length === 0) return { hasOpenRows: false, totalRows: 0, updatedRows: 0 };
      var hints = extractEditorContextHints(rows[0].idInput);
      var ids = [];
      for (var i = 0; i < rows.length; i++) {
        var val = String(rows[i].idInput.value || '').trim();
        if (val && ids.indexOf(val) === -1) ids.push(val);
      }
      if (ids.length === 0) return { hasOpenRows: true, totalRows: rows.length, updatedRows: 0 };
      var lookupRes = await mutateModelsDevApi({
        action: 'lookup',
        ids: ids,
        provider: providerHint || hints.provider || '',
        baseURL: hints.baseURL || '',
      });
      var matches = (lookupRes && lookupRes.matches) || {};
      var updatedRows = 0;
      for (var r = 0; r < rows.length; r++) {
        var rowId = String(rows[r].idInput.value || '').trim();
        var spec = rowId ? matches[rowId] : null;
        if (!spec) continue;
        var applied = await applySpecToDomModelRow(rows[r], spec, { overwrite: overwrite, setId: false });
        if (applied.changed) updatedRows += 1;
      }
      return { hasOpenRows: true, totalRows: rows.length, updatedRows: updatedRows };
    }

    async function insertOrFillModelInDomScope(scopeEl, spec, overwrite) {
      if (!scopeEl || !spec) return false;
      var rows = findDomModelRows(scopeEl);
      var targetRow = null;
      for (var i = 0; i < rows.length; i++) {
        var v = String(rows[i].idInput.value || '').trim();
        if (!v || v.toLowerCase() === String(spec.id).toLowerCase()) {
          targetRow = rows[i];
          break;
        }
      }
      if (!targetRow) {
        var addBtn = findVisibleAddModelButton(scopeEl);
        if (!addBtn) return false;
        ensureParentDetailsOpen(addBtn);
        addBtn.click();
        await waitNextUiTick(36);
        var nextRows = findDomModelRows(scopeEl);
        targetRow = nextRows.length > 0 ? nextRows[nextRows.length - 1] : null;
      }
      if (!targetRow) return false;
      await applySpecToDomModelRow(targetRow, spec, { overwrite: overwrite !== false, setId: true });
      return true;
    }

    function renderModelSpecBadges(spec, zh) {
      var badges = [];
      if (spec.contextWindow) {
        badges.push((zh ? '上下文 ' : 'Ctx ') + humanizeTokenBadge(spec.contextWindow));
      }
      if (spec.maxTokens) {
        badges.push((zh ? '输出 ' : 'Out ') + humanizeTokenBadge(spec.maxTokens));
      }
      if (spec.supportsImage) {
        badges.push(zh ? '视觉' : 'Vision');
      }
      if (spec.reasoning) {
        badges.push(zh ? '推理' : 'Reasoning');
      }
      return badges;
    }

    function ModelsSearchPicker(props) {
      var zh = props.zh;
      var providerHint = props.providerHint || '';
      var placeholder = props.placeholder || (zh
        ? '输入模型 ID 或名称搜索 models.dev（如 claude-sonnet-4-5、deepseek-r1、gemini-2.5-pro）…'
        : 'Search models.dev by ID or name (e.g. claude-sonnet-4-5, gpt-5, gemini-2.5-pro)…');
      var actionLabel = props.actionLabel || (zh ? '添加并补全' : 'Add & Fill');
      var onPick = props.onPick;
      var busy = Boolean(props.busy);

      var qTuple = useState('');
      var query = qTuple[0];
      var setQuery = qTuple[1];
      var listTuple = useState([]);
      var items = listTuple[0];
      var setItems = listTuple[1];
      var loadingTuple = useState(false);
      var loading = loadingTuple[0];
      var setLoading = loadingTuple[1];
      var errTuple = useState('');
      var errText = errTuple[0];
      var setErrText = errTuple[1];
      var seqRef = useRefSafe(0);

      useEffect(function () {
        var cancelled = false;
        var seq = ++seqRef.current;
        var delay = query.trim() ? 170 : 10;
        var timer = setTimeout(async function () {
          setLoading(true);
          setErrText('');
          try {
            var res = await queryModelsDevApi({
              q: query.trim(),
              provider: providerHint,
              limit: 8,
            });
            if (cancelled || seq !== seqRef.current) return;
            setItems(Array.isArray(res.suggestions) ? res.suggestions : []);
          } catch (err) {
            if (cancelled || seq !== seqRef.current) return;
            setErrText(err && err.message ? err.message : String(err));
          } finally {
            if (!cancelled && seq === seqRef.current) setLoading(false);
          }
        }, delay);
        return function () {
          cancelled = true;
          clearTimeout(timer);
        };
      }, [query, providerHint]);

      return h(
        'div',
        {
          style: {
            marginTop: '8px',
            padding: '10px',
            borderRadius: '11px',
            border: '1px solid var(--dsw-alias-border-l3, rgba(127,127,127,0.22))',
            background: 'var(--dsw-alias-bg-layer-1, rgba(127,127,127,0.03))',
          },
        },
        h('input', {
          className: 'gb-input',
          type: 'text',
          value: query,
          placeholder: placeholder,
          onChange: function (e) { setQuery(e.target.value); },
          style: {
            width: '100%',
            boxSizing: 'border-box',
            height: '32px',
            padding: '0 10px',
            borderRadius: '8px',
            border: '1px solid var(--dsw-alias-border-l3, rgba(127,127,127,0.25))',
            background: 'var(--gb-well-bg, transparent)',
            color: 'var(--dsw-alias-label-primary, inherit)',
            fontSize: '12.5px',
          },
        }),
        errText
          ? h(
              'div',
              { role: 'alert', style: { marginTop: '6px', fontSize: '11.5px', color: 'var(--gb-error-ink, #dc2626)' } },
              errText
            )
          : null,
        loading && items.length === 0
          ? h(
              'div',
              { style: { marginTop: '8px', fontSize: '11.5px', color: 'var(--dsw-alias-label-tertiary, #64748b)' } },
              zh ? '正在检索 models.dev 参数库…' : 'Searching models.dev catalog…'
            )
          : items.length === 0
            ? h(
                'div',
                { style: { marginTop: '8px', fontSize: '11.5px', color: 'var(--dsw-alias-label-tertiary, #64748b)' } },
                zh ? '未找到匹配模型，请尝试输入核心模型名（如 sonnet、gpt-4o、qwen3）。' : 'No matching models found.'
              )
            : h(
                'div',
                {
                  style: {
                    marginTop: '8px',
                    display: 'flex',
                    flexDirection: 'column',
                    gap: '5px',
                    maxHeight: '236px',
                    overflowY: 'auto',
                  },
                },
                items.map(function (spec) {
                  var badges = renderModelSpecBadges(spec, zh);
                  return h(
                    'div',
                    {
                      key: (spec.providerId || '') + '/' + spec.id,
                      style: {
                        display: 'flex',
                        alignItems: 'center',
                        justifyContent: 'space-between',
                        gap: '8px',
                        flexWrap: 'wrap',
                        padding: '6px 8px',
                        borderRadius: '8px',
                        background: 'var(--dsw-alias-bg-layer-2, rgba(127,127,127,0.05))',
                        border: '1px solid var(--dsw-alias-border-l4, rgba(127,127,127,0.14))',
                      },
                    },
                    h(
                      'div',
                      { style: { minWidth: '160px', flex: '1 1 200px' } },
                      h(
                        'div',
                        { style: { display: 'flex', alignItems: 'center', gap: '6px', flexWrap: 'wrap' } },
                        h(
                          'span',
                          { style: { fontSize: '12.5px', fontWeight: 600, color: 'var(--dsw-alias-label-primary, inherit)' } },
                          spec.name || spec.id
                        ),
                        h(
                          'span',
                          {
                            style: {
                              fontSize: '11px',
                              fontFamily: 'ui-monospace, SFMono-Regular, Menlo, monospace',
                              color: 'var(--dsw-alias-label-tertiary, #64748b)',
                            },
                          },
                          spec.id
                        )
                      ),
                      badges.length > 0
                        ? h(
                            'div',
                            { style: { display: 'flex', gap: '5px', flexWrap: 'wrap', marginTop: '3px' } },
                            badges.map(function (b) {
                              return h(
                                'span',
                                {
                                  key: b,
                                  style: {
                                    fontSize: '10.5px',
                                    padding: '1px 5px',
                                    borderRadius: '5px',
                                    background: 'var(--gb-accent-soft, rgba(15,118,110,0.12))',
                                    color: 'var(--gb-accent-ink, #0f766e)',
                                    fontWeight: 600,
                                  },
                                },
                                b
                              );
                            })
                          )
                        : null
                    ),
                    h(
                      'button',
                      {
                        type: 'button',
                        className: 'gb-btn',
                        disabled: busy,
                        onClick: function () {
                          if (typeof onPick === 'function') onPick(spec);
                        },
                        style: {
                          padding: '4px 10px',
                          borderRadius: '7px',
                          border: 'none',
                          background: 'var(--gb-accent-fill, #0f766e)',
                          color: '#ffffff',
                          fontSize: '11.5px',
                          fontWeight: 600,
                          cursor: busy ? 'default' : 'pointer',
                          opacity: busy ? 0.6 : 1,
                          flexShrink: 0,
                        },
                      },
                      actionLabel
                    )
                  );
                })
              )
      );
    }

    /**
     * Slot component for `settings.models.provider-card` (registered for `llm-pi-ai` and `llm-deepseek`).
     * Renders a sleek, non-intrusive 1-click parameter auto-complete & `models.dev` model picker bar
     * directly inside configured or custom provider cards!
     */
    function ProviderCardModelAutoComplete(props) {
      var zh = isZhLocale();
      var entry = props && props.provider;
      var configured = Boolean(props && props.configured);
      var busyTuple = useState(false);
      var busy = busyTuple[0];
      var setBusy = busyTuple[1];
      var pickerOpenTuple = useState(false);
      var pickerOpen = pickerOpenTuple[0];
      var setPickerOpen = pickerOpenTuple[1];
      var overwriteTuple = useState(false);
      var overwrite = overwriteTuple[0];
      var setOverwrite = overwriteTuple[1];
      var statusTuple = useState('');
      var statusMsg = statusTuple[0];
      var setStatusMsg = statusTuple[1];
      var isErrTuple = useState(false);
      var isError = isErrTuple[0];
      var setIsError = isErrTuple[1];
      var boxRef = useRefSafe(null);
      var mountedRef = useRefSafe(true);
      useEffect(function () {
        mountedRef.current = true;
        return function () { mountedRef.current = false; };
      }, []);

      // Keep dormant unconfigured catalog rows completely clean
      if (!entry || (!configured && !entry.declared)) {
        return null;
      }
      // `deepseek-account` has fixed account-managed models without a custom model array
      if (entry.provider === 'deepseek-account') {
        return null;
      }

      var providerId = String(entry.provider || '');
      var settingsNs = String(entry.settingsNs || 'llm-pi-ai');
      var settingsPath = Array.isArray(entry.settingsPath) ? entry.settingsPath : undefined;

      var getOwningCardEl = function () {
        var el = boxRef.current;
        if (!el || typeof el.closest !== 'function') return null;
        return el.closest('li') || el.parentElement;
      };

      var handleAutoCompleteCard = async function () {
        setBusy(true);
        setIsError(false);
        setStatusMsg('');
        try {
          var cardEl = getOwningCardEl();
          var isEditingCard = Boolean(cardEl && findVisibleAddModelButton(cardEl));
          var domResult = await autoCompleteDomRowsInScope(cardEl, providerId, overwrite);
          if (!mountedRef.current) return;
          if (domResult.hasOpenRows || isEditingCard) {
            if (domResult.updatedRows > 0) {
              setStatusMsg(
                zh
                  ? ('已在当前表单自动补全 ' + domResult.updatedRows + ' 个模型的参数，请点击下方保存/应用生效。')
                  : ('Auto-filled ' + domResult.updatedRows + ' model row(s) in the open editor. Click Apply to save.')
              );
            } else if (domResult.totalRows === 0) {
              setStatusMsg(zh ? '当前展开的表单尚未添加模型行，请先添加模型或点右侧「搜索添加模型」填入。' : 'No model rows in open editor yet.');
            } else {
              setStatusMsg(
                zh
                  ? '当前表单中的模型参数已是完整状态（勾选「覆盖校准」可强制同步 models.dev）。'
                  : 'All open model rows already have parameters filled.'
              );
            }
            return;
          }

          var res = await mutateModelsDevApi({
            action: 'applyProvider',
            settingsNs: settingsNs,
            provider: providerId,
            settingsPath: settingsPath,
            overwrite: overwrite,
          });
          if (!mountedRef.current) return;
          if (res.inheritsBuiltinCatalog) {
            setStatusMsg(
              zh
                ? '该渠道当前使用内置全量模型目录；如需自定义模型列表，请先点卡片右上角「编辑」展开后再添加。'
                : 'Using built-in model catalog. Click Edit on this provider card to customize its model list.'
            );
          } else if (res.updatedCount > 0) {
            setStatusMsg(
              zh
                ? ('已从 models.dev 自动补全 ' + res.updatedCount + '/' + res.totalModels + ' 个模型的上下文、输出上限、多模态与推理参数。')
                : ('Auto-completed parameters for ' + res.updatedCount + '/' + res.totalModels + ' model(s).')
            );
          } else {
            setStatusMsg(
              zh
                ? ('已检查 ' + res.totalModels + ' 个模型，参数均已完整（勾选「覆盖校准」可强制同步最新参数）。')
                : ('Checked ' + res.totalModels + ' model(s); no missing parameters.')
            );
          }
        } catch (err) {
          if (!mountedRef.current) return;
          setIsError(true);
          setStatusMsg(err && err.message ? err.message : String(err));
        } finally {
          if (mountedRef.current) setBusy(false);
        }
      };

      var handlePickSpec = async function (spec) {
        setBusy(true);
        setIsError(false);
        setStatusMsg('');
        try {
          var cardEl = getOwningCardEl();
          var openRows = findDomModelRows(cardEl);
          var hasAddBtn = Boolean(findVisibleAddModelButton(cardEl));
          if (openRows.length > 0 || hasAddBtn) {
            var filledInDom = await insertOrFillModelInDomScope(cardEl, spec, true);
            if (!mountedRef.current) return;
            if (filledInDom) {
              setStatusMsg(
                zh
                  ? ('已将「' + (spec.name || spec.id) + '」及完整参数填入当前表单，请点击保存/应用生效。')
                  : ('Filled "' + (spec.name || spec.id) + '" into open form. Click Apply to save.')
              );
              return;
            }
          }

          var res = await mutateModelsDevApi({
            action: 'applyProvider',
            settingsNs: settingsNs,
            provider: providerId,
            settingsPath: settingsPath,
            addModelIds: [spec.id],
            overwrite: overwrite,
          });
          if (!mountedRef.current) return;
          if (res.inheritsBuiltinCatalog) {
            await copyTextSafe(spec.id);
            setStatusMsg(
              zh
                ? ('该渠道当前继承内置模型目录，为避免覆盖内置模型，已复制「' + spec.id + '」；请点右上角「编辑」展开后再添加。')
                : ('Provider uses built-in catalog; copied "' + spec.id + '". Open Edit first to customize models.')
            );
            return;
          }
          setStatusMsg(
            zh
              ? ('已将「' + (spec.name || spec.id) + '」添加/更新至该渠道（共 ' + res.totalModels + ' 个模型，参数已补全）。')
              : ('Added/updated "' + (spec.name || spec.id) + '" with full models.dev specs.')
          );
        } catch (err) {
          if (!mountedRef.current) return;
          setIsError(true);
          setStatusMsg(err && err.message ? err.message : String(err));
        } finally {
          if (mountedRef.current) setBusy(false);
        }
      };

      var chipBtnStyle = function (accent) {
        return {
          padding: '4px 10px',
          borderRadius: '7px',
          border: accent ? 'none' : '1px solid var(--dsw-alias-border-l3, rgba(127,127,127,0.24))',
          background: accent ? 'var(--gb-accent-soft, rgba(15,118,110,0.13))' : 'transparent',
          color: accent ? 'var(--gb-accent-ink, #0f766e)' : 'var(--dsw-alias-label-secondary, inherit)',
          fontSize: '11.5px',
          fontWeight: 600,
          cursor: busy ? 'default' : 'pointer',
          opacity: busy ? 0.6 : 1,
        };
      };

      return h(
        'div',
        {
          ref: boxRef,
          style: {
            marginTop: '8px',
            padding: '7px 10px',
            borderRadius: '10px',
            background: 'var(--dsw-alias-bg-layer-2, rgba(127,127,127,0.04))',
            border: '1px dashed var(--dsw-alias-border-l3, rgba(127,127,127,0.22))',
            fontSize: '12px',
          },
        },
        h(
          'div',
          {
            style: {
              display: 'flex',
              alignItems: 'center',
              justifyContent: 'space-between',
              gap: '8px',
              flexWrap: 'wrap',
            },
          },
          h(
            'div',
            { style: { display: 'flex', alignItems: 'center', gap: '8px', flexWrap: 'wrap' } },
            h(
              'span',
              { style: { fontSize: '11.5px', fontWeight: 600, color: 'var(--dsw-alias-label-secondary, #475569)' } },
              zh ? 'models.dev 参数助手' : 'models.dev Auto-Complete'
            ),
            h(
              'label',
              {
                style: {
                  display: 'inline-flex',
                  alignItems: 'center',
                  gap: '4px',
                  fontSize: '11px',
                  color: 'var(--dsw-alias-label-tertiary, #64748b)',
                  cursor: 'pointer',
                  userSelect: 'none',
                },
              },
              h('input', {
                type: 'checkbox',
                checked: overwrite,
                onChange: function (e) { setOverwrite(Boolean(e.target.checked)); },
                style: { margin: 0 },
              }),
              zh ? '覆盖校准' : 'Overwrite'
            )
          ),
          h(
            'div',
            { style: { display: 'flex', alignItems: 'center', gap: '6px', flexWrap: 'wrap' } },
            h(
              'button',
              {
                type: 'button',
                disabled: busy,
                style: chipBtnStyle(true),
                onClick: handleAutoCompleteCard,
              },
              busy ? (zh ? '补全中…' : 'Completing…') : (zh ? '自动补全参数' : 'Auto-Complete Specs')
            ),
            h(
              'button',
              {
                type: 'button',
                disabled: busy,
                style: chipBtnStyle(false),
                onClick: function () { setPickerOpen(function (v) { return !v; }); },
              },
              pickerOpen ? (zh ? '收起搜索' : 'Hide Search') : (zh ? '搜索添加模型' : 'Search & Add')
            )
          )
        ),
        statusMsg
          ? h(
              'div',
              {
                role: isError ? 'alert' : 'status',
                'aria-live': 'polite',
                style: {
                  marginTop: '6px',
                  fontSize: '11.5px',
                  lineHeight: 1.4,
                  color: isError ? 'var(--gb-error-ink, #dc2626)' : 'var(--gb-accent-ink, #0f766e)',
                  fontWeight: 500,
                },
              },
              statusMsg
            )
          : null,
        pickerOpen
          ? h(ModelsSearchPicker, {
              zh: zh,
              providerHint: providerId,
              busy: busy,
              actionLabel: zh ? '添加/填入' : 'Add / Fill',
              onPick: handlePickSpec,
            })
          : null
      );
    }

    /**
     * Compact standalone calibration bar for GrassBag's own Settings/Plugin Config surfaces
     * (where no `ModelRow` editor inputs exist in the DOM).
     */
    function StandaloneModelsCalibrateCard() {
      var zh = isZhLocale();
      var overwriteTuple = useState(false);
      var overwrite = overwriteTuple[0];
      var setOverwrite = overwriteTuple[1];
      var busyTuple = useState(false);
      var busy = busyTuple[0];
      var setBusy = busyTuple[1];
      var msgTuple = useState('');
      var msg = msgTuple[0];
      var setMsg = msgTuple[1];
      var errTuple = useState(false);
      var isErr = errTuple[0];
      var setIsErr = errTuple[1];
      var mountedRef = useRefSafe(true);

      useEffect(function () {
        mountedRef.current = true;
        return function () { mountedRef.current = false; };
      }, []);

      var handleCalibrateAll = async function () {
        setBusy(true);
        setIsErr(false);
        setMsg('');
        try {
          var apiRes = await mutateModelsDevApi({
            action: 'applyAll',
            overwrite: overwrite,
          });
          if (!mountedRef.current) return;
          if (apiRes.modelsUpdated > 0) {
            setMsg(
              zh
                ? ('已自动补全 ' + apiRes.providersUpdated + ' 个渠道共 ' + apiRes.modelsUpdated + ' 个模型的参数。')
                : ('Updated ' + apiRes.modelsUpdated + ' model(s) across ' + apiRes.providersUpdated + ' provider(s).')
            );
          } else {
            setMsg(
              zh
                ? '已检查全部自定义模型渠道，参数均已完整（勾选「覆盖校准」可强制同步最新 models.dev 参数）。'
                : 'All configured custom models already have complete parameters.'
            );
          }
        } catch (err) {
          if (!mountedRef.current) return;
          setIsErr(true);
          setMsg(err && err.message ? err.message : String(err));
        } finally {
          if (mountedRef.current) setBusy(false);
        }
      };

      return h(
        'div',
        {
          style: {
            marginTop: '14px',
            padding: '13px 16px',
            borderRadius: '14px',
            border: '1px solid var(--dsw-alias-border-l2, rgba(127,127,127,0.18))',
            background: 'var(--dsw-alias-settings-card-fill, var(--dsw-alias-bg-layer-1, rgba(127,127,127,0.03)))',
          },
        },
        h(
          'div',
          {
            style: {
              display: 'flex',
              alignItems: 'center',
              justifyContent: 'space-between',
              gap: '10px',
              flexWrap: 'wrap',
            },
          },
          h(
            'div',
            { style: { minWidth: '200px', flex: '1 1 240px' } },
            h(
              'div',
              { style: { fontSize: '13.5px', fontWeight: 700, color: 'var(--dsw-alias-label-primary, inherit)' } },
              zh ? '模型参数自动校准（models.dev）' : 'Model Parameter Auto-Calibration (models.dev)'
            ),
            h(
              'div',
              { style: { fontSize: '11.5px', color: 'var(--dsw-alias-label-tertiary, #64748b)', marginTop: '2px' } },
              zh
                ? '在「设置 → 模型」页面输入模型 ID 时可实时下拉补全；也可在此一键批量补全已保存渠道。'
                : 'Live autocomplete is active in Settings → Models; or batch-complete all saved providers here.'
            )
          ),
          h(
            'div',
            { style: { display: 'flex', alignItems: 'center', gap: '10px', flexWrap: 'wrap' } },
            h(
              'label',
              { style: { display: 'inline-flex', alignItems: 'center', gap: '4px', fontSize: '11.5px', cursor: 'pointer' } },
              h('input', {
                type: 'checkbox',
                checked: overwrite,
                onChange: function (e) { setOverwrite(Boolean(e.target.checked)); },
                style: { margin: 0 },
              }),
              zh ? '覆盖校准' : 'Overwrite'
            ),
            h(
              'button',
              {
                type: 'button',
                className: 'gb-btn',
                disabled: busy,
                onClick: handleCalibrateAll,
                style: {
                  padding: '6px 12px',
                  borderRadius: '9px',
                  border: 'none',
                  background: 'var(--gb-accent-fill, #0f766e)',
                  color: '#ffffff',
                  fontSize: '12px',
                  fontWeight: 600,
                  cursor: busy ? 'default' : 'pointer',
                },
              },
              busy ? (zh ? '正在补全…' : 'Completing…') : (zh ? '一键补全已保存渠道' : 'Calibrate Saved Models')
            )
          )
        ),
        msg
          ? h(
              'div',
              {
                role: isErr ? 'alert' : 'status',
                'aria-live': 'polite',
                style: {
                  marginTop: '8px',
                  padding: '7px 10px',
                  borderRadius: '8px',
                  fontSize: '11.5px',
                  fontWeight: 600,
                  color: isErr ? 'var(--gb-error-ink, #dc2626)' : 'var(--gb-accent-ink, #0f766e)',
                  background: isErr ? 'var(--gb-error-soft, rgba(239,68,68,0.10))' : 'var(--gb-accent-soft, rgba(15,118,110,0.11))',
                },
              },
              msg
            )
          : null
      );
    }

    /**
     * Slot component for `settings.models.footer` on DSH's Models Settings page.
     * - Remains visible even while creating a brand-new manual "自定义模型 API" (`CustomProviderCard`)!
     * - Renders a live floating keyboard-navigable `models.dev` suggestion popover directly anchored
     *   under any focused native `ModelRow` ID `<input>` while typing (with capture-phase `Escape`
     *   guard so pressing Escape dismisses the dropdown without closing DSH's Settings modal!).
     * - Automatically fills blank display name, contextWindow, maxTokens, and vision modality on blur.
     */
    function ModelsFooterAutoComplete() {
      var zh = isZhLocale();
      var autoBlurTuple = useState(true);
      var autoBlurEnabled = autoBlurTuple[0];
      var setAutoBlurEnabled = autoBlurTuple[1];
      var overwriteTuple = useState(false);
      var overwrite = overwriteTuple[0];
      var setOverwrite = overwriteTuple[1];
      var searchOpenTuple = useState(false);
      var searchOpen = searchOpenTuple[0];
      var setSearchOpen = searchOpenTuple[1];
      var busyTuple = useState(false);
      var busy = busyTuple[0];
      var setBusy = busyTuple[1];
      var msgTuple = useState('');
      var msg = msgTuple[0];
      var setMsg = msgTuple[1];
      var errTuple = useState(false);
      var isErr = errTuple[0];
      var setIsErr = errTuple[1];

      // Live floating autocomplete popover state for native DSH `ModelRow` ID inputs
      var popTuple = useState(null); // { inputEl, rect, items, activeIdx }
      var popState = popTuple[0];
      var setPopState = popTuple[1];

      var footerRef = useRefSafe(null);
      var mountedRef = useRefSafe(true);
      var autoBlurRef = useRefSafe(true);
      var popStateRef = useRefSafe(null);
      var suppressBlurInputRef = useRefSafe(null);
      autoBlurRef.current = autoBlurEnabled;
      popStateRef.current = popState;

      var getModelsPageScope = function () {
        var el = footerRef.current;
        if (el && el.parentElement) return el.parentElement;
        return typeof document !== 'undefined' ? document : null;
      };

      var commitPopoverSelection = useCallback(async function (targetInput, spec) {
        if (!targetInput || !spec) return;
        suppressBlurInputRef.current = targetInput;
        setPopState(null);
        var rowTop = targetInput.parentElement;
        var entryEl = rowTop ? rowTop.parentElement : null;
        if (!entryEl) return;
        var applied = await applySpecToDomModelRow(
          { entryEl: entryEl, idInput: targetInput },
          spec,
          { overwrite: true, setId: true }
        );
        setTimeout(function () {
          if (suppressBlurInputRef.current === targetInput) suppressBlurInputRef.current = null;
        }, 250);
        if (mountedRef.current && applied.changed) {
          var summaryBadges = renderModelSpecBadges(spec, isZhLocale()).join(' · ');
          setIsErr(false);
          setMsg(
            isZhLocale()
              ? ('已选定并补全「' + (spec.name || spec.id) + '」' + (summaryBadges ? ('（' + summaryBadges + '）') : ''))
              : ('Selected & filled "' + (spec.name || spec.id) + '"' + (summaryBadges ? (' (' + summaryBadges + ')') : ''))
          );
        }
      }, []);

      useEffect(function () {
        mountedRef.current = true;
        var scope = getModelsPageScope();
        if (!scope || typeof scope.addEventListener !== 'function') {
          return function () { mountedRef.current = false; };
        }
        var inflightByInput = new WeakSet();
        var suggestTimer = null;
        var suggestSeq = 0;

        var computeAnchorRect = function (inp) {
          if (!inp || typeof inp.getBoundingClientRect !== 'function') return null;
          var r = inp.getBoundingClientRect();
          if (!r || (r.width === 0 && r.height === 0)) return null;
          var winH = typeof window !== 'undefined' && window.innerHeight ? window.innerHeight : 800;
          var flipUp = winH - r.bottom < 230 && r.top > 240;
          return {
            left: Math.max(8, r.left),
            top: flipUp ? Math.max(8, r.top - 4) : (r.bottom + 4),
            flipUp: flipUp,
            width: Math.max(r.width, 336),
          };
        };

        var onInput = function (ev) {
          if (!autoBlurRef.current) return;
          var target = ev && ev.target;
          if (!isModelIdInputEl(target) || target.disabled || !isDomElementInActiveView(target)) return;
          var q = String(target.value || '').trim();
          if (suggestTimer) clearTimeout(suggestTimer);
          if (q.length < 2) {
            setPopState(null);
            return;
          }
          var mySeq = ++suggestSeq;
          suggestTimer = setTimeout(function () {
            var hints = extractEditorContextHints(target);
            queryModelsDevApi({
              q: q,
              provider: hints.provider,
              baseURL: hints.baseURL,
              limit: 6,
            })
              .then(function (res) {
                if (!mountedRef.current || mySeq !== suggestSeq) return;
                if (typeof document !== 'undefined' && document.activeElement !== target) return;
                var list = Array.isArray(res && res.suggestions) ? res.suggestions : [];
                if (list.length === 0 || (list.length === 1 && list[0].id === q)) {
                  setPopState(null);
                  return;
                }
                var rect = computeAnchorRect(target);
                if (!rect) return;
                setPopState({
                  inputEl: target,
                  rect: rect,
                  items: list,
                  activeIdx: 0,
                });
              })
              .catch(function () {});
          }, 130);
        };

        // Capture-phase keydown so Escape dismisses ONLY our autocomplete popover without bubbling
        // to DSH's `useModalLayer` (which would close the entire Settings modal!).
        var onKeyDownCapture = function (ev) {
          var cur = popStateRef.current;
          if (!cur || !cur.items || cur.items.length === 0) return;
          if (ev.isComposing || ev.keyCode === 229) return;
          if (ev.target !== cur.inputEl) return;
          if (ev.key === 'Escape') {
            ev.preventDefault();
            ev.stopPropagation();
            setPopState(null);
            return;
          }
          if (ev.key === 'ArrowDown') {
            ev.preventDefault();
            setPopState(function (prev) {
              if (!prev) return null;
              return Object.assign({}, prev, { activeIdx: (prev.activeIdx + 1) % prev.items.length });
            });
            return;
          }
          if (ev.key === 'ArrowUp') {
            ev.preventDefault();
            setPopState(function (prev) {
              if (!prev) return null;
              return Object.assign({}, prev, { activeIdx: (prev.activeIdx - 1 + prev.items.length) % prev.items.length });
            });
            return;
          }
          if (ev.key === 'Enter') {
            var chosen = cur.items[cur.activeIdx] || cur.items[0];
            if (chosen) {
              ev.preventDefault();
              ev.stopPropagation();
              commitPopoverSelection(cur.inputEl, chosen);
            }
          }
        };

        var onFocusOut = function (ev) {
          var target = ev && ev.target;
          if (popStateRef.current && popStateRef.current.inputEl === target) {
            setTimeout(function () {
              setPopState(function (cur) {
                return cur && cur.inputEl === target ? null : cur;
              });
            }, 120);
          }
          if (!autoBlurRef.current) return;
          if (!isModelIdInputEl(target) || target.disabled || !isDomElementInActiveView(target)) return;
          if (suppressBlurInputRef.current === target) return;
          var typedId = String(target.value || '').trim();
          if (typedId.length < 3 || inflightByInput.has(target)) return;
          var rowTop = target.parentElement;
          var entryEl = rowTop ? rowTop.parentElement : null;
          if (!entryEl) return;

          var hints = extractEditorContextHints(target);
          inflightByInput.add(target);
          queryModelsDevApi({ q: typedId, provider: hints.provider, baseURL: hints.baseURL, limit: 1 })
            .then(async function (res) {
              if (!mountedRef.current) return;
              var spec = res && res.match;
              if (!spec) return;
              if (String(target.value || '').trim() !== typedId) return;
              var applied = await applySpecToDomModelRow(
                { entryEl: entryEl, idInput: target },
                spec,
                { overwrite: false, setId: false }
              );
              if (mountedRef.current && applied.changed) {
                var summaryBadges = renderModelSpecBadges(spec, isZhLocale()).join(' · ');
                setIsErr(false);
                setMsg(
                  isZhLocale()
                    ? ('已自动补全「' + (spec.name || typedId) + '」参数' + (summaryBadges ? ('（' + summaryBadges + '）') : ''))
                    : ('Auto-filled "' + (spec.name || typedId) + '"' + (summaryBadges ? (' (' + summaryBadges + ')') : ''))
                );
              }
            })
            .catch(function () {})
            .then(function () {
              inflightByInput.delete(target);
            });
        };

        var onScrollOrResize = function () {
          var cur = popStateRef.current;
          if (!cur || !cur.inputEl) return;
          var nextRect = computeAnchorRect(cur.inputEl);
          if (!nextRect) {
            setPopState(null);
            return;
          }
          setPopState(function (prev) {
            return prev ? Object.assign({}, prev, { rect: nextRect }) : null;
          });
        };

        scope.addEventListener('input', onInput);
        scope.addEventListener('keydown', onKeyDownCapture, true);
        scope.addEventListener('focusout', onFocusOut);
        if (typeof window !== 'undefined' && typeof window.addEventListener === 'function') {
          window.addEventListener('scroll', onScrollOrResize, true);
          window.addEventListener('resize', onScrollOrResize);
        }
        return function () {
          mountedRef.current = false;
          if (suggestTimer) clearTimeout(suggestTimer);
          scope.removeEventListener('input', onInput);
          scope.removeEventListener('keydown', onKeyDownCapture, true);
          scope.removeEventListener('focusout', onFocusOut);
          if (typeof window !== 'undefined' && typeof window.removeEventListener === 'function') {
            window.removeEventListener('scroll', onScrollOrResize, true);
            window.removeEventListener('resize', onScrollOrResize);
          }
        };
      }, [commitPopoverSelection]);

      var handleCompleteOpenOrAll = async function () {
        setBusy(true);
        setIsErr(false);
        setMsg('');
        try {
          var scope = getModelsPageScope();
          var domRes = await autoCompleteDomRowsInScope(scope, '', overwrite);
          var apiRes = await mutateModelsDevApi({
            action: 'applyAll',
            overwrite: overwrite,
          });
          if (!mountedRef.current) return;
          var parts = [];
          if (domRes.hasOpenRows) {
            parts.push(
              zh
                ? ('当前打开表单已补全 ' + domRes.updatedRows + '/' + domRes.totalRows + ' 行')
                : ('Open form: ' + domRes.updatedRows + '/' + domRes.totalRows + ' row(s) filled')
            );
          }
          if (apiRes.modelsUpdated > 0) {
            parts.push(
              zh
                ? ('已保存渠道更新 ' + apiRes.providersUpdated + ' 个渠道共 ' + apiRes.modelsUpdated + ' 个模型')
                : ('Saved providers: ' + apiRes.modelsUpdated + ' model(s) updated')
            );
          }
          if (parts.length === 0) {
            setMsg(
              zh
                ? '已扫描当前模型配置，所有可识别模型参数均已完整（勾选「覆盖校准」可强制同步最新参数）。'
                : 'All recognizable models already have complete parameters.'
            );
          } else {
            setMsg(parts.join(zh ? '；' : '; ') + (domRes.updatedRows > 0 ? (zh ? '（请点击表单保存生效）' : ' (click Apply on open form)') : ''));
          }
        } catch (err) {
          if (!mountedRef.current) return;
          setIsErr(true);
          setMsg(err && err.message ? err.message : String(err));
        } finally {
          if (mountedRef.current) setBusy(false);
        }
      };

      var handlePickIntoOpenForm = async function (spec) {
        setBusy(true);
        setIsErr(false);
        setMsg('');
        try {
          var scope = getModelsPageScope();
          var ok = await insertOrFillModelInDomScope(scope, spec, true);
          if (!mountedRef.current) return;
          if (ok) {
            setMsg(
              zh
                ? ('已将「' + (spec.name || spec.id) + '」及完整参数填入当前打开的模型表单。')
                : ('Filled "' + (spec.name || spec.id) + '" into the open model form.')
            );
          } else {
            await copyTextSafe(spec.id);
            if (!mountedRef.current) return;
            setMsg(
              zh
                ? ('当前未展开模型编辑表单，已复制模型 ID「' + spec.id + '」；展开任意渠道或「添加模型提供商 → 自定义模型 API」即可一键填入。')
                : ('No open model form detected; copied "' + spec.id + '" to clipboard.')
            );
          }
        } catch (err) {
          if (!mountedRef.current) return;
          setIsErr(true);
          setMsg(err && err.message ? err.message : String(err));
        } finally {
          if (mountedRef.current) setBusy(false);
        }
      };

      var floatingPopoverNode = null;
      if (
        popState &&
        popState.rect &&
        Array.isArray(popState.items) &&
        popState.items.length > 0 &&
        ReactDOM &&
        typeof ReactDOM.createPortal === 'function' &&
        typeof document !== 'undefined' &&
        document.body
      ) {
        floatingPopoverNode = ReactDOM.createPortal(
          h(
            'div',
            {
              role: 'listbox',
              style: {
                position: 'fixed',
                zIndex: 1150,
                left: popState.rect.left + 'px',
                top: popState.rect.top + 'px',
                transform: popState.rect.flipUp ? 'translateY(-100%)' : 'none',
                width: Math.min(popState.rect.width, 440) + 'px',
                maxHeight: '228px',
                overflowY: 'auto',
                padding: '5px',
                borderRadius: '11px',
                background: 'var(--dsw-specific-menu, var(--dsw-alias-bg-layer-2, #ffffff))',
                backdropFilter: 'var(--dsw-menu-backdrop-filter, blur(20px))',
                border: '1px solid var(--dsw-alias-border-l2, rgba(127,127,127,0.25))',
                boxShadow: 'var(--dsw-elevation-prominent, 0 10px 28px rgba(0,0,0,0.22))',
                fontFamily: 'var(--dsw-font-family, -apple-system, BlinkMacSystemFont, sans-serif)',
              },
            },
            popState.items.map(function (spec, idx) {
              var active = idx === popState.activeIdx;
              var badges = renderModelSpecBadges(spec, zh);
              return h(
                'div',
                {
                  key: (spec.providerId || '') + '/' + spec.id,
                  role: 'option',
                  'aria-selected': active,
                  onMouseEnter: function () {
                    setPopState(function (prev) {
                      return prev ? Object.assign({}, prev, { activeIdx: idx }) : null;
                    });
                  },
                  onMouseDown: function (ev) {
                    ev.preventDefault();
                    commitPopoverSelection(popState.inputEl, spec);
                  },
                  style: {
                    padding: '6px 8px',
                    borderRadius: '8px',
                    cursor: 'pointer',
                    background: active ? 'var(--gb-accent-soft, rgba(15,118,110,0.13))' : 'transparent',
                    display: 'flex',
                    flexDirection: 'column',
                    gap: '2px',
                  },
                },
                h(
                  'div',
                  { style: { display: 'flex', alignItems: 'center', justifyContent: 'space-between', gap: '8px' } },
                  h(
                    'span',
                    {
                      style: {
                        fontSize: '12.5px',
                        fontWeight: 600,
                        color: 'var(--dsw-alias-label-primary, inherit)',
                        fontFamily: 'ui-monospace, SFMono-Regular, Menlo, monospace',
                      },
                    },
                    spec.id
                  ),
                  h(
                    'span',
                    { style: { fontSize: '11px', color: 'var(--dsw-alias-label-tertiary, #64748b)' } },
                    spec.name || ''
                  )
                ),
                badges.length > 0
                  ? h(
                      'div',
                      { style: { display: 'flex', gap: '5px', flexWrap: 'wrap' } },
                      badges.map(function (b) {
                        return h(
                          'span',
                          {
                            key: b,
                            style: {
                              fontSize: '10px',
                              padding: '0 5px',
                              borderRadius: '4px',
                              background: 'var(--gb-well-bg, rgba(127,127,127,0.08))',
                              color: 'var(--gb-accent-ink, #0f766e)',
                              fontWeight: 600,
                            },
                          },
                          b
                        );
                      })
                    )
                  : null
              );
            })
          ),
          document.body
        );
      }

      return h(
        'div',
        {
          ref: footerRef,
          style: {
            marginTop: '14px',
            padding: '13px 15px',
            borderRadius: '14px',
            border: '1px solid var(--dsw-alias-border-l2, rgba(127,127,127,0.18))',
            background: 'var(--dsw-alias-settings-card-fill, var(--dsw-alias-bg-layer-1, rgba(127,127,127,0.04)))',
            fontFamily: 'var(--dsw-font-family, -apple-system, BlinkMacSystemFont, sans-serif)',
          },
        },
        floatingPopoverNode,
        h(
          'div',
          {
            style: {
              display: 'flex',
              alignItems: 'center',
              justifyContent: 'space-between',
              gap: '10px',
              flexWrap: 'wrap',
            },
          },
          h(
            'div',
            { style: { minWidth: '210px', flex: '1 1 240px' } },
            h(
              'div',
              { style: { fontSize: '13.5px', fontWeight: 700, color: 'var(--dsw-alias-label-primary, inherit)' } },
              zh ? '自动补全模型参数（models.dev）' : 'Model Parameter Auto-Complete (models.dev)'
            ),
            h(
              'div',
              { style: { fontSize: '11.5px', color: 'var(--dsw-alias-label-tertiary, #64748b)', marginTop: '2px', lineHeight: 1.45 } },
              zh
                ? '在「获取可用模型」或输入模型 ID 时实时联想并自动补全显示名称、上下文窗口、最大输出 Token 与视觉多模态；已保存渠道同时补全推理挡位。'
                : 'Live suggestions & auto-fill for display name, context window, max output tokens, vision modality, and saved reasoning efforts.'
            )
          ),
          h(
            'div',
            { style: { display: 'flex', alignItems: 'center', gap: '8px', flexWrap: 'wrap' } },
            h(
              'button',
              {
                type: 'button',
                className: 'gb-btn',
                disabled: busy,
                onClick: handleCompleteOpenOrAll,
                style: {
                  padding: '6px 12px',
                  borderRadius: '9px',
                  border: 'none',
                  background: 'var(--gb-accent-fill, #0f766e)',
                  color: '#ffffff',
                  fontSize: '12px',
                  fontWeight: 600,
                  cursor: busy ? 'default' : 'pointer',
                  opacity: busy ? 0.6 : 1,
                },
              },
              busy ? (zh ? '正在补全…' : 'Completing…') : (zh ? '一键补全模型参数' : 'Auto-Complete All')
            ),
            h(
              'button',
              {
                type: 'button',
                className: 'gb-btn',
                'aria-expanded': searchOpen,
                disabled: busy,
                onClick: function () { setSearchOpen(function (v) { return !v; }); },
                style: {
                  padding: '6px 11px',
                  borderRadius: '9px',
                  border: '1px solid var(--dsw-alias-border-l2, rgba(127,127,127,0.24))',
                  background: 'var(--gb-well-bg, transparent)',
                  color: 'var(--dsw-alias-label-primary, inherit)',
                  fontSize: '12px',
                  fontWeight: 600,
                  cursor: 'pointer',
                },
              },
              searchOpen ? (zh ? '收起检索库' : 'Hide Catalog') : (zh ? '检索 models.dev 并填入' : 'Search models.dev')
            )
          )
        ),
        h(
          'div',
          {
            style: {
              marginTop: '8px',
              display: 'flex',
              alignItems: 'center',
              gap: '16px',
              flexWrap: 'wrap',
              fontSize: '11.5px',
              color: 'var(--dsw-alias-label-secondary, #475569)',
            },
          },
          h(
            'label',
            { style: { display: 'inline-flex', alignItems: 'center', gap: '5px', cursor: 'pointer', userSelect: 'none' } },
            h('input', {
              type: 'checkbox',
              checked: autoBlurEnabled,
              onChange: function (e) {
                var checked = Boolean(e.target.checked);
                setAutoBlurEnabled(checked);
                if (!checked) setPopState(null);
              },
              style: { margin: 0 },
            }),
            zh ? '输入模型 ID 时实时联想与失焦补全' : 'Live suggestions & auto-fill on Model ID input'
          ),
          h(
            'label',
            { style: { display: 'inline-flex', alignItems: 'center', gap: '5px', cursor: 'pointer', userSelect: 'none' } },
            h('input', {
              type: 'checkbox',
              checked: overwrite,
              onChange: function (e) { setOverwrite(Boolean(e.target.checked)); },
              style: { margin: 0 },
            }),
            zh ? '覆盖校准已有参数' : 'Overwrite existing capacities'
          )
        ),
        msg
          ? h(
              'div',
              {
                role: isErr ? 'alert' : 'status',
                'aria-live': 'polite',
                style: {
                  marginTop: '8px',
                  padding: '7px 10px',
                  borderRadius: '8px',
                  fontSize: '11.5px',
                  fontWeight: 600,
                  color: isErr ? 'var(--gb-error-ink, #dc2626)' : 'var(--gb-accent-ink, #0f766e)',
                  background: isErr ? 'var(--gb-error-soft, rgba(239,68,68,0.10))' : 'var(--gb-accent-soft, rgba(15,118,110,0.11))',
                },
              },
              msg
            )
          : null,
        searchOpen
          ? h(ModelsSearchPicker, {
              zh: zh,
              providerHint: '',
              busy: busy,
              actionLabel: zh ? '填入/复制' : 'Fill / Copy',
              onPick: handlePickIntoOpenForm,
            })
          : null
      );
    }

    function MainPairingPage() {
      return h(
        'div',
        {
          style: {
            height: '100%',
            minHeight: 0,
            overflowY: 'auto',
            width: '100%',
            boxSizing: 'border-box',
            padding: 'calc(24px + var(--dsh-frame-top-clearance, 0px)) 24px 48px',
          },
        },
        h(
          'div',
          {
            style: {
              maxWidth: '760px',
              margin: '0 auto',
              width: '100%',
            },
          },
          h(PairingDashboard, { compact: false }),
          h(PresetExportSection, null)
        )
      );
    }

    function ActivationCard(props) {
      var zh = isZhLocale();
      var onDismiss = props && props.onDismiss;
      var onOpenDetails = props && props.onOpenDetails;
      return h(
        'div',
        { style: { padding: '8px 0' } },
        h(PairingDashboard, { compact: true }),
        (onDismiss || onOpenDetails)
          ? h(
              'div',
              { style: { display: 'flex', justifyContent: 'flex-end', gap: '8px', marginTop: '12px' } },
              onOpenDetails
                ? h(
                    'button',
                    {
                      type: 'button',
                      onClick: onOpenDetails,
                      style: {
                        padding: '7px 13px',
                        borderRadius: '9px',
                        border: '1px solid var(--dsw-alias-border-l2, rgba(127,127,127,0.24))',
                        background: 'transparent',
                        color: 'var(--dsw-alias-label-primary, inherit)',
                        fontSize: '12.5px',
                        fontWeight: 600,
                        cursor: 'pointer',
                      },
                    },
                    zh ? '查看插件详情' : 'Plugin Details'
                  )
                : null,
              onDismiss
                ? h(
                    'button',
                    {
                      type: 'button',
                      onClick: onDismiss,
                      style: {
                        padding: '7px 14px',
                        borderRadius: '9px',
                        border: 'none',
                        background: '#0f766e',
                        color: '#ffffff',
                        fontSize: '12.5px',
                        fontWeight: 600,
                        cursor: 'pointer',
                      },
                    },
                    zh ? '完成' : 'Done'
                  )
                : null
            )
          : null
      );
    }

    function BundleConfigView() {
      return h(
        'div',
        { style: { marginTop: '8px' } },
        h(PairingDashboard, { compact: false }),
        h(StandaloneModelsCalibrateCard, null),
        h(PresetExportSection, null)
      );
    }

    function SettingsSectionView() {
      return h(
        'div',
        { style: { padding: '4px 0 16px' } },
        h(PairingDashboard, { compact: false }),
        h(StandaloneModelsCalibrateCard, null),
        h(PresetExportSection, null)
      );
    }

    exports.inject = ['slots'];
    exports.apply = function apply(ctx) {
      // Inject scoped Light/Dark CSS tokens (`body[data-ds-dark-theme]`) via Cordis `ctx.effect`
      var mountScopedStyles = function () {
        if (typeof document === 'undefined' || !document.head || typeof document.createElement !== 'function') {
          return function () {};
        }
        var existing = document.head.querySelector && document.head.querySelector('style[data-gbridge-ui="1"]');
        if (existing) return function () {};
        var styleEl = document.createElement('style');
        if (typeof styleEl.setAttribute === 'function') {
          styleEl.setAttribute('data-gbridge-ui', '1');
        }
        styleEl.textContent = GBRIDGE_SCOPED_CSS;
        document.head.appendChild(styleEl);
        return function () {
          if (styleEl.parentNode) styleEl.parentNode.removeChild(styleEl);
        };
      };
      if (ctx && typeof ctx.effect === 'function') {
        ctx.effect(mountScopedStyles);
      } else {
        mountScopedStyles();
      }
      var safeInject = function (slotName, registerFn) {
        try {
          if (ctx && ctx.slots && typeof ctx.slots.inject === 'function') {
            ctx.slots.inject(slotName, registerFn);
          }
        } catch (_) {}
      };

      // 1. Dedicated Sidebar entry + Main panel page ("手机连接 / GrassBag")
      safeInject('main', function () {
        return ctx.slots.register({ name: 'main', key: PANEL_ID }, MainPairingPage);
      });
      safeInject('sidebar.panellist', function () {
        return ctx.slots.register(
          {
            name: 'sidebar.panellist',
            id: PANEL_ID,
            order: 50,
            label: function () { return isZhLocale() ? '手机连接' : 'GrassBag'; },
          },
          GrassBagGlyph
        );
      });

      // 2. Immediate QR pairing card on plugin activation & inside Plugin Details
      safeInject('plugins.bundle.activation', function () {
        return ctx.slots.register(
          { name: 'plugins.bundle.activation', key: BUNDLE_NAME },
          ActivationCard
        );
      });
      safeInject('plugins.bundle.config', function () {
        return ctx.slots.register(
          { name: 'plugins.bundle.config', key: BUNDLE_NAME },
          BundleConfigView
        );
      });

      // 3. Settings section inside DSH Settings dialog
      safeInject('settings.section', function () {
        return ctx.slots.register(
          {
            name: 'settings.section',
            id: PANEL_ID,
            order: 85,
            label: function () { return isZhLocale() ? 'GrassBag 手机连接' : 'GrassBag Mobile'; },
          },
          SettingsSectionView
        );
      });
      safeInject('settings.section.icon', function () {
        return ctx.slots.register(
          { name: 'settings.section.icon', id: PANEL_ID, order: 85 },
          GrassBagGlyph
        );
      });

      // 3b. Official DSH Models Settings extensions (`@deepseek-ai/dsh-client-ui-settings-models`):
      // Inject `models.dev` automatic parameter completion into both `llm-pi-ai` & `llm-deepseek`
      // provider cards AND into the Models section footer (for unsaved custom provider drafts + batch completion).
      safeInject('settings.models.provider-card', function () {
        return ctx.slots.register(
          { name: 'settings.models.provider-card', key: 'llm-pi-ai' },
          ProviderCardModelAutoComplete
        );
      });
      safeInject('settings.models.provider-card', function () {
        return ctx.slots.register(
          { name: 'settings.models.provider-card', key: 'llm-deepseek' },
          ProviderCardModelAutoComplete
        );
      });
      safeInject('settings.models.footer', function () {
        return ctx.slots.register(
          { name: 'settings.models.footer', id: 'gbridge-models-autocomplete', order: 40 },
          ModelsFooterAutoComplete
        );
      });

      // 4. GrassBag Deep-Link Router for UI-bearing DSH plugins (`#gb-nav=<kind>:<target>`)
      // Enables GrassBag mobile WebView to jump directly into any plugin's sidebar panel,
      // plugin detail/config surface, plugins directory, or settings section.
      var navServices = {
        layout: null,
        pluginNavigation: null,
        settingsDialog: null,
      };
      var bindOptionalService = function (key) {
        try {
          if (ctx && typeof ctx.get === 'function' && ctx.get(key)) {
            navServices[key] = ctx.get(key);
          }
          if (ctx && typeof ctx.inject === 'function') {
            ctx.inject([key], function (subCtx) {
              navServices[key] = subCtx && subCtx[key] ? subCtx[key] : (subCtx && typeof subCtx.get === 'function' ? subCtx.get(key) : null);
            });
          }
        } catch (err) {
          if (typeof console !== 'undefined' && console.debug) {
            console.debug('[gbridge-client] optional service bind skipped:', key, err);
          }
        }
      };
      bindOptionalService('layout');
      bindOptionalService('pluginNavigation');
      bindOptionalService('settingsDialog');

      var resolveService = function (key) {
        if (navServices[key]) return navServices[key];
        try {
          if (ctx && typeof ctx.get === 'function') {
            var svc = ctx.get(key);
            if (svc) {
              navServices[key] = svc;
              return svc;
            }
          }
        } catch (err) {
          if (typeof console !== 'undefined' && console.debug) {
            console.debug('[gbridge-client] service resolve error:', key, err);
          }
        }
        return null;
      };

      var executeDeepNav = function (kind, target) {
        var layout = resolveService('layout');
        var pluginNav = resolveService('pluginNavigation');
        var settingsDialog = resolveService('settingsDialog');
        if (kind === 'plugin' && target) {
          var acted = false;
          if (layout && typeof layout.selectPanel === 'function') {
            layout.selectPanel('plugins');
            acted = true;
          }
          if (pluginNav && typeof pluginNav.openBundle === 'function') {
            pluginNav.openBundle(target);
            return true;
          }
          return acted && Boolean(pluginNav);
        }
        if (kind === 'plugins') {
          if (layout && typeof layout.selectPanel === 'function') {
            layout.selectPanel('plugins');
          }
          if (pluginNav && typeof pluginNav.openList === 'function') {
            pluginNav.openList();
            return true;
          }
          return Boolean(layout && typeof layout.selectPanel === 'function');
        }
        if (kind === 'panel' && target) {
          if (layout && typeof layout.selectPanel === 'function') {
            layout.selectPanel(target);
            return true;
          }
          return false;
        }
        if (kind === 'settings') {
          if (settingsDialog && typeof settingsDialog.open === 'function') {
            settingsDialog.open(target || undefined);
            return true;
          }
          if (layout && typeof layout.openSettings === 'function') {
            layout.openSettings(target || undefined);
            return true;
          }
          return false;
        }
        return false;
      };

      var activeNavTimer = null;
      var scheduleDeepNav = function (kind, target) {
        if (!kind) return false;
        if (activeNavTimer) {
          clearInterval(activeNavTimer);
          activeNavTimer = null;
        }
        if (executeDeepNav(kind, target)) return true;
        var attempts = 0;
        activeNavTimer = setInterval(function () {
          attempts += 1;
          if (executeDeepNav(kind, target) || attempts >= 25) {
            clearInterval(activeNavTimer);
            activeNavTimer = null;
          }
        }, 160);
        return true;
      };

      var parseAndRunHashNav = function () {
        if (typeof window === 'undefined' || !window.location) return;
        var hash = String(window.location.hash || '');
        var m = /gb-nav=([^&#]+)/.exec(hash);
        if (!m || !m[1]) return;
        var raw = m[1];
        var colon = raw.indexOf(':');
        var kind = colon >= 0 ? decodeURIComponent(raw.slice(0, colon)) : decodeURIComponent(raw);
        var target = colon >= 0 ? decodeURIComponent(raw.slice(colon + 1)) : '';
        scheduleDeepNav(kind, target);
      };

      if (typeof window !== 'undefined') {
        var setupWindowHooks = function () {
          window.__GB_NAVIGATE__ = function (kind, target) {
            return scheduleDeepNav(String(kind || ''), String(target || ''));
          };
          if (typeof window.addEventListener === 'function') {
            window.addEventListener('hashchange', parseAndRunHashNav);
          }
          var initTimer = typeof setTimeout === 'function' ? setTimeout(parseAndRunHashNav, 60) : null;
          return function () {
            if (initTimer) clearTimeout(initTimer);
            if (activeNavTimer) {
              clearInterval(activeNavTimer);
              activeNavTimer = null;
            }
            if (typeof window.removeEventListener === 'function') {
              window.removeEventListener('hashchange', parseAndRunHashNav);
            }
          };
        };
        if (ctx && typeof ctx.effect === 'function') {
          ctx.effect(setupWindowHooks);
        } else {
          var cleanupHooks = setupWindowHooks();
          if (ctx && typeof ctx.on === 'function') {
            ctx.on('dispose', cleanupHooks);
          }
        }
      }
    };

    return module.exports;
  },
});
