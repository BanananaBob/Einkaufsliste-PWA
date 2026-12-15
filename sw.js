// Service Worker der Einkaufsliste (Web-Version).
// App-Dateien: erst Netz (max. 4 s), sonst gespeicherte Fassung → startet
// auch im Laden ohne Empfang. Produktbilder der Weiterleitung und Schriften
// von Google werden dauerhaft gespeichert. Listen, Sync und Preise laufen
// immer übers Netz.
const APP = 'einkaufsliste-app-v2';
const BILDER = 'einkaufsliste-bilder-v1';
const MAX_BILDER = 600;

self.addEventListener('install', (e) => {
  self.skipWaiting();
  e.waitUntil(caches.open(APP).then((c) => Promise.all(
    ['./', 'index.html', 'manifest.json', 'flutter_bootstrap.js', 'main.dart.js',
     'canvaskit/canvaskit.js', 'canvaskit/canvaskit.wasm', 'icons/Icon-192.png']
      .map((u) => fetch(u, { cache: 'reload' })
        .then((r) => (r.ok ? c.put(u, r) : null)).catch(() => {})))));
});

self.addEventListener('activate', (e) => {
  e.waitUntil((async () => {
    for (const k of await caches.keys()) {
      if (k !== APP && k !== BILDER) await caches.delete(k);
    }
    await self.clients.claim();
  })());
});

function zeitlimit(ms) {
  return new Promise((_, nein) => setTimeout(() => nein(new Error('Zeitlimit')), ms));
}

async function erstNetz(req) {
  const cache = await caches.open(APP);
  // Immer beim Server nachfragen (no-cache = mit ETag prüfen), damit neue
  // Versionen sofort ankommen. Dauert es zu lange (Laden ohne Empfang), gibt
  // es die gespeicherte Fassung – die Abfrage läuft weiter und aktualisiert
  // den Speicher für den nächsten Start.
  const netz = fetch(req, { cache: 'no-cache' }).then((res) => {
    if (res && res.ok) cache.put(req, res.clone());
    return res;
  });
  netz.catch(() => {});
  try {
    return await Promise.race([netz, zeitlimit(6000)]);
  } catch (_) {
    const alt = await cache.match(req, { ignoreSearch: true });
    if (alt) return alt;
    if (req.mode === 'navigate') {
      const start = await cache.match('index.html') || await cache.match('./');
      if (start) return start;
    }
    return Response.error();
  }
}

async function erstSpeicher(req, name) {
  const cache = await caches.open(name);
  const alt = await cache.match(req);
  if (alt) return alt;
  const res = await fetch(req);
  const typ = res.headers.get('content-type') || '';
  if (res.ok && (name !== BILDER || typ.startsWith('image/'))) {
    await cache.put(req, res.clone());
    if (name === BILDER) aufraeumen(cache);
  }
  return res;
}

async function aufraeumen(cache) {
  const keys = await cache.keys();
  for (let i = 0; i < keys.length - MAX_BILDER; i++) await cache.delete(keys[i]);
}

self.addEventListener('fetch', (e) => {
  const req = e.request;
  if (req.method !== 'GET') return;
  const url = new URL(req.url);
  if (url.origin === self.location.origin) {
    e.respondWith(erstNetz(req));
  } else if (url.hostname.endsWith('gstatic.com') || url.hostname.endsWith('googleapis.com')) {
    e.respondWith(erstSpeicher(req, APP));
  } else if (url.pathname.endsWith('/functions/v1/proxy')) {
    // Gespeichert werden nur Bilder (siehe erstSpeicher), keine Preise.
    e.respondWith(erstSpeicher(req, BILDER));
  }
});
