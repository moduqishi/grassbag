// GrassBag Versioned Cache Storage Service Worker.
// - Network-first for HTML, bootstrap, manifests, and unhashed app bundles /
//   shaders (`main.dart.js`, `main.dart.wasm`, `main.dart.mjs`, `flutter.js`,
//   `*.frag`) so new deploys roll out atomically without version-skew crashes,
//   while seamlessly falling back to cache offline.
// - Cache-first for heavy immutable static runtime assets (CanvasKit/SkWasm
//   engine binaries, fonts, icons) so repeat visits launch fast.
// - Strictly same-origin & within scope: never intercepts cross-origin API/DSH traffic.

const CACHE_VERSION = '__GRASSBAG_WEB_CACHE_VERSION__';
const CACHE_PREFIX = 'grassbag-web-';

const CACHE_FIRST_RE = /\.(?:wasm|woff2|ttf|otf|png|svg|ico|mjs|js)(?:\?.*)?$/i;
const NETWORK_FIRST_RE = /(?:\/|(?:^|\/)(?:index\.html|404\.html|flutter_bootstrap\.js|flutter\.js|main\.dart\.(?:js|wasm|mjs)|manifest\.json|FontManifest\.json|AssetManifest\.(?:json|bin\.json)|gb_sw\.js)|\.frag)$/i;

self.addEventListener('install', (event) => {
  event.waitUntil(self.skipWaiting());
});

self.addEventListener('activate', (event) => {
  event.waitUntil(
    caches
      .keys()
      .then((keys) =>
        Promise.all(
          keys
            .filter((k) => k.startsWith(CACHE_PREFIX) && k !== CACHE_VERSION)
            .map((k) => caches.delete(k))
        )
      )
      .then(() => self.clients.claim())
  );
});

self.addEventListener('fetch', (event) => {
  const req = event.request;
  if (req.method !== 'GET') return;

  const url = new URL(req.url);
  if (url.origin !== self.location.origin) return;
  if (!url.href.startsWith(self.registration.scope)) return;

  // Never serve stale shell/bootstrap/manifests or unhashed app bundles/shaders.
  if (req.mode === 'navigate' || NETWORK_FIRST_RE.test(url.pathname)) {
    event.respondWith(
      fetch(req)
        .then((res) => {
          if (res && res.ok && res.type === 'basic') {
            const copy = res.clone();
            caches.open(CACHE_VERSION).then((c) => c.put(req, copy)).catch(() => {});
          }
          return res;
        })
        .catch(() =>
          caches
            .open(CACHE_VERSION)
            .then((c) => c.match(req))
            .then((cached) => cached || caches.match(req))
            .catch(() => caches.match(req))
        )
    );
    return;
  }

  // Heavy static binary/asset files (CanvasKit/SkWasm, fonts, icons): instant Cache Storage hit.
  if (CACHE_FIRST_RE.test(url.pathname)) {
    event.respondWith(
      caches.open(CACHE_VERSION).then((cache) =>
        cache.match(req).then((cached) => {
          if (cached) return cached;
          return fetch(req).then((res) => {
            if (res && res.ok && res.type === 'basic') {
              cache.put(req, res.clone()).catch(() => {});
            }
            return res;
          });
        })
      )
    );
  }
});
