// =============================================================================
// Service worker suicida. Reemplaza al de la PWA de Flutter.
// =============================================================================
// Hasta diciembre de 2026 este dominio servia la app web de Flutter, que
// registraba un service worker en el navegador de cada visitante. Al
// reemplazarla por un sitio estatico apareció un problema que no es obvio:
//
//   Borrar el archivo NO desregistra el service worker instalado.
//
// Quien haya abierto la app web alguna vez —o la haya agregado a su pantalla
// de inicio— tiene uno activo que intercepta cada visita y le sirve la
// version de octubre desde SU PROPIA cache. El servidor ya no tiene esos
// archivos y da igual: nunca se los pide. La pagina nueva no llega a cargar,
// asi que el codigo que la desregistra desde ahi tampoco corre.
//
// Peor: si en esta ruta se sirve el HTML del sitio (que es lo que hacia el
// rewrite `**`), el navegador intenta actualizar el service worker, recibe
// Content-Type text/html en vez de JavaScript, lo rechaza, y el viejo queda
// instalado indefinidamente.
//
// Este archivo resuelve las dos cosas. El navegador busca actualizaciones de
// su service worker en esta misma URL; cuando encuentra este, lo instala, y
// al activarse se desregistra solo, borra todas las caches y recarga las
// pestañas abiertas, que ya reciben el sitio estatico.
//
// ⚠️ NO BORRAR ESTE ARCHIVO. Un telefono que no abre la pagina desde hace dos
// años sigue teniendo el service worker viejo instalado: el dia que la abra,
// esto es lo unico que lo limpia. Es barato tenerlo y caro no tenerlo.
// =============================================================================

self.addEventListener('install', function () {
  // No esperar a que se cierren las pestañas viejas.
  self.skipWaiting();
});

self.addEventListener('activate', function (event) {
  event.waitUntil(
    (async function () {
      try {
        const nombres = await caches.keys();
        await Promise.all(nombres.map(function (n) { return caches.delete(n); }));
      } catch (e) {
        // Si la cache no se deja borrar, igual conviene desregistrarse.
      }
      try {
        await self.registration.unregister();
      } catch (e) {
        // Idem: seguir y recargar.
      }
      try {
        const abiertas = await self.clients.matchAll({ type: 'window' });
        abiertas.forEach(function (c) { c.navigate(c.url); });
      } catch (e) {
        // Sin pestañas que recargar, o el navegador no lo permite.
      }
    })()
  );
});

// Mientras este activo, no interceptar nada: que todo vaya a la red.
self.addEventListener('fetch', function () {});
