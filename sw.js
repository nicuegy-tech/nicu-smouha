// NICU service worker: shows team alerts even when the app is closed or the phone is locked.
self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', (event) => event.waitUntil(self.clients.claim()));

self.addEventListener('push', (event) => {
  let data = {};
  try { data = event.data ? event.data.json() : {}; } catch (e) { data = { body: event.data && event.data.text() }; }
  const title = data.title || '🚨 NICU Team Alert';
  event.waitUntil((async () => {
    const wins = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
    wins.forEach(c => c.postMessage({ type: 'PUSH_ALARM', alarmId: data.alarmId }));
    await self.registration.showNotification(title, {
      body: data.body || 'A team member updated an order. Open the app.',
      tag: data.tag || 'nicu-alert',
      renotify: true,
      requireInteraction: true,
      vibrate: [300, 150, 300, 150, 400],
      icon: '/icon-192.png',
      badge: '/icon-192.png',
      data: { url: '/' }
    });
  })());
});

self.addEventListener('notificationclick', (event) => {
  event.notification.close();
  event.waitUntil((async () => {
    const wins = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
    for (const c of wins) { if ('focus' in c) return c.focus(); }
    return self.clients.openWindow('/');
  })());
});
