// GrassBag Versioned Cache Storage Service Worker.
// - Cache-first for heavy immutable runtime binaries (WASM, fonts, shaders, icons)
//   so repeat visits launch in < 300ms with zero network wait.
// - Network-first for HTML / bootstrap / manifests so new deploys roll out cleanly
//   and automatically evict older `grassbag-web-*` caches on activation.
// - Strictly same-origin & within scope: never intercepts cross-origin API/DSH traffic.

const CACHE_VERSION = '__GRASSBAG_WEB_CACHE_VERSION__';
const CACHE_PREFIX = 'grassbag-web-';

const CACHE_FIRST_RE = /\.(?:wasm|woff2|ttf|otf|frag|png|svg|ico|mjs|js)(?:\?.*)?$/i;
const NETWORK_FIRST_RE = /(?:\/|index\.html|404\.html|flutter_bootstrap\.js|manifest\.json|FontManifest\.json|AssetManifest\.(?:json|bin\.json)|gb_sw\.js)$/i;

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

  // Never serve stale shell/bootstrap/manifests.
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
        .catch(() => caches.match(req))
    );
    return;
  }

  // Heavy binary/asset files: instant Cache Storage hit on repeat visits.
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
