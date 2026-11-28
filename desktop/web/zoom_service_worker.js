/* Zoom Accounting public-asset worker.
   It does not cache signed-in API responses, attachments, or recovery records.
   It does not reload an open page. */
'use strict';

const CACHE = 'zoom-accounting-public-v3';
const STATIC = /\.(?:js|wasm|png|css|svg|woff2)$/;
const PRIVATE = /^\/(?:companies|login|logout|session|admin|health|db-health|diagnostics|client|setup)(?:\/|$)/;

self.addEventListener('install', () => {
  // Wait until open pages close before replacing the worker.
});

self.addEventListener('activate', (event) => {
  event.waitUntil(
    caches.keys().then((keys) => Promise.all(
      keys.filter((key) => key !== CACHE).map((key) => caches.delete(key)),
    )),
  );
});

self.addEventListener('fetch', (event) => {
  const request = event.request;
  if (request.method !== 'GET') {
    return;
  }
  const url = new URL(request.url);
  if (url.origin !== self.location.origin) {
    return;
  }
  if (request.headers.get('authorization') || PRIVATE.test(url.pathname)) {
    return;
  }
  if (!STATIC.test(url.pathname)) {
    return;
  }
  event.respondWith(
    fetch(request).then((response) => {
      if (response && response.ok) {
        const copy = response.clone();
        caches.open(CACHE).then((cache) => cache.put(request, copy));
      }
      return response;
    }).catch(() => caches.match(request)),
  );
});
