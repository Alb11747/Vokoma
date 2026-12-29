import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { once } from 'node:events';
import { readFileSync, writeFileSync } from 'node:fs';
import { request } from 'node:http';
import { createServer } from 'node:https';
import { chromium } from 'playwright-core';

const image = process.argv[2];
const docker = (args, input) => execFileSync('docker', args, { input, encoding: 'utf8' }).trim();
const password = randomBytes(24).toString('hex');
const passwordHash = docker(['run', '--rm', '--network=none', '-i', image, 'hash-password'], password);

// The real entry point listens behind a loopback-only TLS proxy, just as the
// release runs behind an HTTPS terminator. All state dies with the container.
let port;
const proxy = createServer({
  key: readFileSync('key.pem'), cert: readFileSync('cert.pem'),
}, (req, res) => {
  const upstream = request({
    host: '127.0.0.1', port, path: req.url, method: req.method, headers: req.headers,
  }, response => {
    res.writeHead(response.statusCode, response.headers);
    response.pipe(res);
  });
  upstream.on('error', () => res.destroy());
  res.on('close', () => upstream.destroy());
  req.pipe(upstream);
});
proxy.listen(0, '127.0.0.1');
await once(proxy, 'listening');
const origin = 'https://127.0.0.1:' + proxy.address().port;
let container, browser;
try {
  writeFileSync('config.json', JSON.stringify({
    browserOrigin: origin, listen: { host: '0.0.0.0' }, dataDirectory: '/tmp/data',
    account: { username: 'fixture', passwordHash }, tokenSecret: randomBytes(32).toString('hex'),
    roots: [{ id: 'media', name: 'Smoke library', kind: 'movie', path: '/media' }],
  }));
  container = docker([
    'run', '--detach', '--read-only', '--tmpfs', '/tmp:rw,noexec,nosuid,size=64m',
    '-p', '127.0.0.1::3000', '-v', process.cwd() + '/media:/media:ro',
    '-v', process.cwd() + '/config.json:/config.json:ro', '-e', 'VOKOMA_CONFIG=/config.json', image,
  ]);
  port = Number(docker(['port', container, '3000/tcp']).split(':').at(-1));
  execFileSync('curl', ['--fail', '--silent', '--show-error', '--retry-all-errors',
    '--retry', '6', 'http://127.0.0.1:' + port + '/api/server']);

  browser = await chromium.launch({ channel: 'chrome', args: ['--enable-unsafe-swiftshader'] });
  const context = await browser.newContext({ ignoreHTTPSErrors: true, baseURL: origin, serviceWorkers: 'block' });
  const api = context.request;
  for (const [path, type] of [
    ['/', 'text/html'], ['/login.html', 'text/html'], ['/main.dart.js', 'text/javascript'],
    ['/sqlite3.wasm', 'application/wasm'], ['/canvaskit/canvaskit.wasm', 'application/wasm'],
  ]) {
    const response = await api.head(path);
    assert.equal(response.status(), 200, path);
    assert.equal(response.headers()['content-type'].split(';')[0], type);
    assert.equal(response.headers()['cache-control'], 'private, no-store');
    assert.ok(Number(response.headers()['content-length']) > 0);
  }
  for (const path of ['/missing', '/assets/', '/config.json', '/main.dart.js.map', '/api/missing']) {
    const response = await api.get(path);
    assert.equal(response.status(), 404, path);
    assert.equal((await response.json()).error.code, 'not_found');
  }
  assert.equal((await api.post('/index.html')).status(), 404);
  const index = await api.get('/index.html');
  assert.equal(index.status(), 200);
  assert.equal(await (await api.get('/')).text(), await index.text());
  const page = await context.newPage();
  await page.route('**/*', route => new URL(route.request().url()).origin === origin
    ? route.continue() : route.abort());
  async function signInFields() {
    await page.fill('[name=username]', 'fixture');
    await page.fill('[name=password]', password);
  }
  await page.goto('/');
  await page.waitForURL(origin + '/login.html');
  await signInFields();
  const [session, sync, wasm] = await Promise.all([
    page.waitForResponse(origin + '/api/auth/session'),
    page.waitForResponse(origin + '/api/sync'),
    page.waitForResponse(origin + '/sqlite3.wasm'),
    page.click('button'),
  ]);
  assert.equal(session.status(), 200);
  const { deviceId } = await session.json();
  assert.ok(deviceId);
  assert.equal(sync.status(), 200);
  assert.equal(sync.request().headers()['x-vokoma-device'], deviceId);
  assert.equal(wasm.status(), 200);

  // Replace the session through a second sign-in in the same cookie jar.
  await page.goto('/login.html');
  await signInFields();
  const [replacement] = await Promise.all([
    page.waitForResponse(origin + '/api/auth/session'), page.click('button'),
  ]);
  const current = await replacement.json();
  assert.ok(current.deviceId && current.deviceId !== deviceId);
  for (const path of ['/api/sync', '/api/auth/logout']) {
    const result = await api.post(path, {
      headers: { origin, 'X-Vokoma-Device': deviceId },
      data: path === '/api/sync' ? { since: 0, deviceTime: Date.now(), changes: [] } : undefined,
    });
    assert.equal(result.status(), 401);
    assert.equal(result.headers()['set-cookie'], undefined);
  }
  assert.deepEqual(await (await api.get('/api/auth/session')).json(), current);

  // Enable Flutter's accessibility tree to drive the real library and player.
  await page.locator('flt-semantics-placeholder').evaluate(element => element.click());
  await page.getByRole('button', { name: /Smoke library/ }).click();
  const [media] = await Promise.all([
    page.waitForResponse(response => response.url().endsWith('/content') && response.status() === 206),
    page.getByRole('button', { name: /fixture/i }).click(),
  ]);
  assert.equal(media.headers()['content-type'], 'video/webm');
  assert.match(media.headers()['content-range'], /^bytes 0-/);
  const video = page.locator('video');
  await page.waitForFunction(() => document.querySelector('video')?.readyState >= 2);
  await page.keyboard.press('Space');
  await page.waitForFunction(() => document.querySelector('video')?.currentTime > 0.2);
  await page.keyboard.press('Space');
  await page.waitForFunction(() => document.querySelector('video')?.paused);
  const before = await video.evaluate(element => element.currentTime);
  await page.keyboard.press('ArrowRight');
  await page.waitForFunction(start => {
    const player = document.querySelector('video');
    return player && !player.seeking && player.currentTime >= start + 4;
  }, before);
  await page.keyboard.press('Escape');
  const [logout] = await Promise.all([
    page.waitForResponse(origin + '/api/auth/logout'),
    page.getByRole('button', { name: 'Sign out' }).click(),
  ]);
  assert.equal(logout.request().headers()['x-vokoma-device'], current.deviceId);
  assert.equal(logout.status(), 204);
  await page.waitForURL(origin + '/login.html');
  assert.equal((await api.get('/api/auth/session')).status(), 401);
  assert.equal((await api.get(media.url(), { headers: { Range: 'bytes=0-1' } })).status(), 401);
} finally {
  proxy.close();
  proxy.closeAllConnections();
  if (container) docker(['rm', '-f', container]);
  await browser?.close();
}
