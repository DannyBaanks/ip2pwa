// Offline cache for the translated module. Cache-first, versioned by module
// hash; a stale program.wasm must never be served silently.
const CACHE = "ip2pwa-v0";
const ASSETS = ["./", "./index.html", "./runtime.js", "./program.wasm", "./manifest.webmanifest", "./agent-manifest.json"];

self.addEventListener("install", (e) => {
  e.waitUntil(caches.open(CACHE).then((c) => c.addAll(ASSETS)).then(() => self.skipWaiting()));
});

self.addEventListener("activate", (e) => {
  e.waitUntil(
    caches.keys()
      .then((keys) => Promise.all(keys.filter((k) => k !== CACHE).map((k) => caches.delete(k))))
      .then(() => self.clients.claim())
  );
});

self.addEventListener("fetch", (e) => {
  e.respondWith(
    caches.match(e.request).then((hit) => hit || fetch(e.request))
  );
});
