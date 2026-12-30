// Flutter's test server streams fixtures with 200 and no Content-Length.
// Give only the generated WebM the byte ranges Chrome needs for seeking. It is
// also the content of /renamed, a file that is not what its name says.
self.addEventListener('activate', event => event.waitUntil(self.clients.claim()));
self.addEventListener('fetch', event => {
  const url = new URL(event.request.url);
  if (url.origin !== self.location.origin) return;
  if (url.pathname === '/renamed') return event.respondWith(Response.json({ container: 'matroska' }));
  if (url.pathname === '/renamed/content') url.pathname = '/engine_fixture.webm';
  if (url.pathname !== '/engine_fixture.webm') return;
  event.respondWith((async () => {
    const response = await fetch(url);
    if (!response.ok) return response;
    const data = await response.arrayBuffer();
    const range = /^bytes=(\d+)-(\d*)$/.exec(event.request.headers.get('range'));
    const start = range ? Number(range[1]) : 0;
    const end = range?.[2] ? Math.min(Number(range[2]) + 1, data.byteLength) : data.byteLength;
    const headers = { 'Content-Type': 'video/webm', 'Accept-Ranges': 'bytes', 'Content-Length': String(end - start) };
    if (range) headers['Content-Range'] = `bytes ${start}-${end - 1}/${data.byteLength}`;
    return new Response(data.slice(start, end), { status: range ? 206 : 200, headers });
  })());
});
