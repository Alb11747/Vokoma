import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { once } from 'node:events';
import { readFileSync, writeFileSync } from 'node:fs';
import { request } from 'node:http';
import { createServer } from 'node:https';
import { chromium } from 'playwright-core';

const image = process.argv[2];
const proof = randomBytes(32).toString('base64url');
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
    host: '127.0.0.1', port, path: req.url, method: req.method, headers: { ...req.headers, 'x-vokoma-web-ingress': proof },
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
const origin = 'https://player.test:' + proxy.address().port;
let container, browser;
try {
  writeFileSync('proof', proof);
  writeFileSync('config.json', JSON.stringify({
    browserOrigin: origin, browserEnabled: true, browserIngressFile: '/proof', listen: { host: '0.0.0.0' }, dataDirectory: '/tmp/data',
    account: { username: 'fixture', passwordHash }, tokenSecret: randomBytes(32).toString('hex'),
    roots: [{ id: 'media', name: 'Smoke library', kind: 'movie', path: '/media' }],
  }));
  container = docker([
    'run', '--detach', '--read-only', '--tmpfs', '/tmp:rw,noexec,nosuid,size=64m',
    '-p', '127.0.0.1::3000', '-v', process.cwd() + '/media:/media:ro',
    '-v', process.cwd() + '/proof:/proof:ro',
    '-v', process.cwd() + '/config.json:/config.json:ro', '-e', 'VOKOMA_CONFIG=/config.json', image,
  ]);
  port = Number(docker(['port', container, '3000/tcp']).split(':').at(-1));
  execFileSync('curl', ['--fail', '--silent', '--show-error', '--retry-all-errors',
    '--retry', '6', 'http://127.0.0.1:' + port + '/api/server']);

  browser = await chromium.launch({ channel: 'chrome', args: ['--enable-unsafe-swiftshader', '--host-resolver-rules=MAP player.test 127.0.0.1'] });
  const context = await browser.newContext({ ignoreHTTPSErrors: true, baseURL: origin, serviceWorkers: 'block' });
  // Run probes in the same DNS and cookie context as the player.
  const probe = await context.newPage();
  await probe.goto('/login.html');
  async function inspect(path, method = 'GET', headers = {}, body) {
    return probe.evaluate(async ({ path, method, headers, body }) => {
      const response = await fetch(path, { method, headers, body });
      return { status: response.status, headers: Object.fromEntries(response.headers), text: await response.text() };
    }, { path, method, headers, body });
  }
  for (const [path, type] of [
    ['/', 'text/html'], ['/login.html', 'text/html'], ['/main.dart.js', 'text/javascript'],
    ['/login.js', 'text/javascript'], ['/passkeys.js', 'text/javascript'],
    ['/sqlite3.wasm', 'application/wasm'], ['/canvaskit/canvaskit.wasm', 'application/wasm'],
    ['/assets/japanese/regular.woff2', 'font/woff2'], ['/assets/japanese/NOTICES', 'text/plain'],
    // The page loads these only for styled subtitles, so nothing else would miss them.
    ...['subtitles.js', 'worker.js', 'jassub-worker.js', 'jassub-worker-modern.js'].map(name => ['/subtitles/' + name, 'text/javascript']),
    ...['jassub-worker.wasm', 'jassub-worker-modern.wasm'].map(name => ['/subtitles/' + name, 'application/wasm']),
    ['/subtitles/default.woff2', 'font/woff2'], ['/subtitles/NOTICES', 'text/plain'],
  ]) {
    const response = await inspect(path, 'HEAD');
    assert.equal(response.status, 200, path);
    assert.equal(response.headers['content-type'].split(';')[0], type);
    assert.equal(response.headers['cache-control'], 'private, no-store');
    assert.ok(Number(response.headers['content-length']) > 0);
  }
  for (const path of ['/missing', '/assets/', '/config.json', '/main.dart.js.map', '/api/missing']) {
    const response = await inspect(path);
    assert.equal(response.status, 404, path);
    assert.equal(JSON.parse(response.text).error.code, 'not_found');
  }
  assert.equal((await inspect('/index.html', 'POST')).status, 404);
  const index = await inspect('/index.html');
  assert.equal(index.status, 200);
  assert.equal((await inspect('/')).text, index.text);
  const page = await context.newPage();
  const outside = [];
  const missingFonts = [];
  const japanese = origin + '/assets/japanese/regular.woff2';
  let fontRequests = 0;
  await page.route('**/*', route => {
    const url = new URL(route.request().url());
    if (url.href === japanese) fontRequests++;
    if (url.pathname.startsWith('/assets/fonts/fallback/') && url.pathname.endsWith('.woff2')) missingFonts.push(url.pathname);
    if (url.origin === origin) return route.continue();
    outside.push(url.origin);
    return route.abort();
  });
  const cdp = await context.newCDPSession(page);
  await cdp.send('WebAuthn.enable');
  await cdp.send('WebAuthn.addVirtualAuthenticator', { options: {
    protocol: 'ctap2', transport: 'internal', hasResidentKey: true, hasUserVerification: true,
    isUserVerified: true, automaticPresenceSimulation: true,
  } });
  docker(['exec', container, 'node', 'dist/main.js', 'passkey-issue', '/tmp/invite']);
  const code = docker(['exec', container, 'cat', '/tmp/invite']);
  await page.setViewportSize({ width: 390, height: 844 });
  await page.goto('/');
  await page.waitForURL(origin + '/login.html');
  assert.equal(await page.locator('input[type=password]').count(), 0);
  await page.click('#setup');
  await page.fill('#code', '123');
  await page.click('#create');
  await page.locator('#message:not(:empty)').waitFor();
  assert.equal(await page.inputValue('#code'), '');
  await page.fill('#code', code);
  await page.click('#create');
  await page.locator('#confirm').waitFor();
  assert.equal((await inspect('/api/auth/session')).status, 401);
  await page.click('#confirm');
  await page.locator('#proceed').waitFor();
  assert.match(await page.innerText('#status'), /no active session/);
  await page.click('#stay');
  assert.equal((await inspect('/api/auth/session')).status, 401);
  await page.click('#confirm');
  await page.locator('#proceed').waitFor();
  const [session, sync, wasm] = await Promise.all([
    page.waitForResponse(origin + '/api/auth/session'),
    page.waitForResponse(origin + '/api/sync'),
    page.waitForResponse(origin + '/sqlite3.wasm'),
    page.click('#proceed'),
  ]);
  assert.equal(session.status(), 200);
  const { deviceId } = await session.json();
  assert.ok(deviceId);
  assert.equal(sync.status(), 200);
  assert.equal(sync.request().headers()['x-vokoma-device'], deviceId);
  assert.equal(wasm.status(), 200);

  // Replace the session through a second sign-in in the same cookie jar.
  await page.goto('/login.html');
  await page.setViewportSize({ width: 1280, height: 800 });
  await page.click('#signin');
  await page.locator('#syncFirst').waitFor();
  const [originalSync] = await Promise.all([
    page.waitForResponse(origin + '/api/sync'), page.click('#syncFirst'),
  ]);
  assert.equal(originalSync.request().headers()['x-vokoma-device'], deviceId);
  await page.goto('/login.html');
  await page.click('#signin');
  await page.locator('#proceed').waitFor();
  const [replacement] = await Promise.all([
    page.waitForResponse(origin + '/api/auth/session'), page.click('#proceed'),
  ]);
  const current = await replacement.json();
  assert.ok(current.deviceId && current.deviceId !== deviceId);
  for (const path of ['/api/sync', '/api/auth/logout']) {
    const result = await inspect(path, 'POST', {
      'X-Vokoma-Device': deviceId, ...(path === '/api/sync' ? { 'Content-Type': 'application/json' } : {}),
    }, path === '/api/sync' ? JSON.stringify({ since: 0, deviceTime: Date.now(), changes: [] }) : undefined);
    assert.equal(result.status, 401);
  }
  assert.deepEqual(JSON.parse((await inspect('/api/auth/session')).text), current);

  // Enable Flutter's accessibility tree to drive the real library and player.
  await page.locator('flt-semantics-placeholder').evaluate(element => element.click());
  const library = page.getByRole('button', { name: /Smoke library/ });
  await library.waitFor();
  assert.equal(fontRequests, 0);
  const [font] = await Promise.all([page.waitForResponse(japanese), library.click()]);
  assert.equal(font.status(), 200);
  const [media] = await Promise.all([
    page.waitForResponse(response => response.url().endsWith('/content') && response.status() === 206),
    page.getByRole('button', { name: /fixture-日本語/i }).click(),
  ]);
  assert.equal(fontRequests, 1);
  assert.deepEqual(outside, []);
  assert.deepEqual(missingFonts, []);
  assert.equal(media.headers()['content-type'], 'video/webm');
  assert.match(media.headers()['content-range'], /^bytes 0-/);
  const video = page.locator('video');
  await page.waitForFunction(() => document.querySelector('video')?.readyState >= 2);
  // Draw a line with the packaged renderer over the actual video.
  await page.evaluate(async () => {
    const { create } = await import('/subtitles/subtitles.js');
    const track = `[Script Info]
ScriptType: v4.00+
PlayResX: 320
PlayResY: 180
[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, Alignment
Style: Default,Missing,80,&H00FFFFFF,5
[Events]
Format: Layer, Start, End, Style, Text
Dialogue: 0,0:00:00.00,0:01:00.00,Default,Text
`;
    const video = document.querySelector('video');
    let lines;
    await new Promise((shown, failed) => {
      void create(track, [], 0, 0, shown, failed).then(created => {
        lines = created;
        lines.attach(video.parentElement, video, 0);
      }, failed);
    });
    const copy = document.createElement('canvas');
    copy.width = 32;
    copy.height = 18;
    const context = copy.getContext('2d');
    // The browser can need a few more pictures to show what the worker drew.
    const end = performance.now() + 5000;
    do {
      if (performance.now() > end) throw new Error('Nothing was drawn');
      await new Promise(requestAnimationFrame);
      context.drawImage(video.parentElement.querySelector('canvas'), 0, 0, 32, 18);
    } while (!context.getImageData(8, 5, 16, 8).data.some(value => value > 100));
    lines.close();
  });
  // Leave an actual playback edit unsent before replacing the session.
  await page.route('**/api/sync', route => route.fulfill({ status: 503 }));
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
  const marker = 'vokoma-history-' + current.deviceId;
  await page.waitForFunction(key => localStorage.getItem(key) === 'pending', marker);
  await page.goto('/login.html');
  await page.click('#signin');
  await page.locator('#syncFirst').waitFor();
  assert.match(await page.innerText('#status'), /haven’t synced/);
  await page.click('#stay');
  assert.deepEqual(JSON.parse((await inspect('/api/auth/session')).text), current);
  await page.click('#signin');
  await page.locator('#proceed').waitFor();
  await page.unroute('**/api/sync');
  const [freshSync] = await Promise.all([
    page.waitForResponse(origin + '/api/sync'), page.click('#proceed'),
  ]);
  const freshId = freshSync.request().headers()['x-vokoma-device'];
  assert.ok(freshId && freshId !== current.deviceId);
  assert.equal(freshSync.request().postDataJSON().since, 0);
  assert.deepEqual(freshSync.request().postDataJSON().changes, []);
  assert.equal(await page.evaluate(key => localStorage.getItem(key), marker), 'pending');
  await page.locator('flt-semantics-placeholder').evaluate(element => element.click());
  const [logout] = await Promise.all([
    page.waitForResponse(origin + '/api/auth/logout'),
    page.getByRole('button', { name: 'Sign out' }).click(),
  ]);
  assert.equal(logout.request().headers()['x-vokoma-device'], freshId);
  assert.equal(logout.status(), 204);
  await page.waitForURL(origin + '/login.html');
  assert.equal((await inspect('/api/auth/session')).status, 401);
  assert.equal((await inspect(media.url(), 'GET', { Range: 'bytes=0-1' })).status, 401);
  await page.click('#signin');
  await page.locator('#proceed').waitFor();
  assert.match(await page.innerText('#status'), /haven’t synced/);
  const [returned] = await Promise.all([
    page.waitForResponse(origin + '/api/auth/session'), page.click('#proceed'),
  ]);
  assert.equal(returned.status(), 200);
  assert.notEqual((await returned.json()).deviceId, current.deviceId);
  docker(['exec', container, 'node', 'dist/main.js', 'passkey-reset', '--confirm']);
  assert.equal((await inspect('/api/auth/session')).status, 401);
} finally {
  proxy.close();
  proxy.closeAllConnections();
  if (container) docker(['rm', '-f', container]);
  await browser?.close();
}
