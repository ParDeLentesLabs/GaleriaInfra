/* Service worker del monitor: guarda la app para abrirla sin conexión. Los datos (/monitor/datos/) y la
 * API van siempre a la red; la app guarda la última copia de los datos en el dispositivo. */
const VERSION = 'monitor-1.2.0';
const APP = ['./', 'index.html', 'estilos.css', 'app.js', 'manifest.webmanifest', 'iconos/favicon.svg', 'iconos/icono-192.png', 'iconos/icono-512.png'];

self.addEventListener('install', (ev) => {
  ev.waitUntil(caches.open(VERSION).then((c) => c.addAll(APP)).then(() => self.skipWaiting()));
});

self.addEventListener('activate', (ev) => {
  ev.waitUntil(caches.keys()
    .then((claves) => Promise.all(claves.filter((k) => k !== VERSION).map((k) => caches.delete(k))))
    .then(() => self.clients.claim()));
});

self.addEventListener('fetch', (ev) => {
  const url = new URL(ev.request.url);
  if (ev.request.method !== 'GET' || url.origin !== self.location.origin) return;
  if (!url.pathname.startsWith('/monitor/') || url.pathname.startsWith('/monitor/datos/')) return;
  // Red primero (así se ve enseguida la versión nueva); sin red, lo guardado.
  ev.respondWith(fetch(ev.request)
    .then((r) => {
      if (r.ok) { const copia = r.clone(); caches.open(VERSION).then((c) => c.put(ev.request, copia)); }
      return r;
    })
    .catch(() => caches.match(ev.request, { ignoreSearch: true }).then((r) => r || caches.match('index.html'))));
});
