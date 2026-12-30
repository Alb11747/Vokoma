// Offline Chrome gate for the standalone Flutter target remux_chrome.dart.
// WIRE holds the synthetic server's <startMs>.mp4 and <startMs>.json pairs.
// Never forward captured cookies or other unrelated response headers.
const { chromium } = require(process.env.PLAYWRIGHT || 'playwright');
const fs = require('node:fs');
const path = require('node:path');
const assert = require('node:assert/strict');
const web = path.resolve(__dirname, '../build/web');
const wire = process.env.WIRE;
const headers = ms => JSON.parse(fs.readFileSync(path.join(wire, ms + '.json'))).headers;
const revision = headers(0)['x-vokoma-revision'];
assert.match(revision, /^[a-f0-9]{64}$/);
for (const ms of [0, 12700, 36000, 86600]) {
  const fields = headers(ms);
  assert.equal(fields['x-vokoma-revision'], revision, 'mixed source revisions at ' + ms);
  assert.deepEqual(Object.keys(fields).sort(), [
    'x-vokoma-codecs', 'x-vokoma-duration-ms', 'x-vokoma-first-ms',
    'x-vokoma-origin-ms', 'x-vokoma-revision',
  ]);
}

async function test() {
  const browser = await chromium.launch({executablePath: process.env.CHROME});
  try {
    const page = await browser.newPage();
    const requests = [];
    const errors = [];
    page.on('pageerror', error => errors.push(String(error)));
    page.on('console', message => console.log(message.text()));
    await page.addInitScript(() => {
      const create = document.createElement.bind(document);
      window.framesSeen = [];
      window.ahead = 0;
      const fetch = window.fetch;
      window.aborted = false;
      window.fetch = (url, init) => {
        if (String(url).includes('startMs=60000')) {
          init.signal.addEventListener('abort', () => { window.aborted = true; });
        }
        return fetch(url, init);
      };
      document.createElement = (...args) => {
        const element = create(...args);
        if (element instanceof HTMLVideoElement) {
          element.requestVideoFrameCallback((_, frame) => window.framesSeen.push(frame.mediaTime));
          element.addEventListener('progress', () => {
            const b = element.buffered;
            if (element.currentTime >= 73.32 && b.length) {
              window.ahead = Math.max(window.ahead, b.end(b.length - 1) - element.currentTime);
            }
          });
          element.addEventListener('timeupdate', () => {
            window.decoded = Math.max(window.decoded, element.webkitAudioDecodedByteCount);
          });
        }
        return element;
      };
      window.decoded = 0;
    });
    await page.route('**/*', async route => {
      const url = new URL(route.request().url());
      if (url.origin !== 'https://fixture.invalid') return route.abort();
      const name = url.pathname.slice(1) || 'index.html';
      if (name === 'api/files/test') return route.fulfill({json: {container:'mpegts', remuxRevision: revision}});
      if (name === 'api/files/unsupported') return route.fulfill({json:{container:'mpegts'}});
      if (name === 'api/files/replaced') return route.fulfill({json:{container:'mov,mp4,m4a,3gp,3g2,mj2'}});
      if (name === 'api/files/replaced/content') {
        const file = path.join(wire, 'direct.mp4');
        const size = fs.statSync(file).size;
        return route.fulfill({path:file, status:206, contentType:'video/mp4',
          headers:{'content-range':'bytes 0-' + (size-1) + '/' + size}});
      }
      if (name === 'api/files/test/remux') {
        assert.equal(url.searchParams.get('revision'), revision);
        const ms = url.searchParams.get('startMs');
        requests.push(ms);
        if (ms === '60000') return;
        if (ms === '75000' || ms === '70000') return route.fulfill({status: ms === '75000' ? 409 : 422});
        assert.ok(['0', '12700', '36000', '86600'].includes(ms));
        const fields = Object.fromEntries(Object.entries(headers(ms)).filter(([k]) => k.startsWith('x-vokoma-')));
        // A 90 kHz transport clock can put the first picture between milliseconds.
        // Exercise a one-tick offset on the resumed clip, leaving integer cases too.
        if (ms === '12700') fields['x-vokoma-origin-ms'] = String(Number(fields['x-vokoma-origin-ms']) + 1 / 90);
        return route.fulfill({path: path.join(wire, ms + '.mp4'), headers: fields});
      }
      const file = ['sqlite3.wasm', 'engine_fixture.webm'].includes(name) ? name : path.join(web, name);
      if (!fs.existsSync(file)) return route.fulfill({status: 404});
      if (name === 'engine_fixture.webm') {
        const size = fs.statSync(file).size;
        return route.fulfill({path:file, status:206, headers:{'content-range':'bytes 0-' + (size-1) + '/' + size}});
      }
      return route.fulfill({path:file});
    });
    await page.goto('https://fixture.invalid/');
    await page.waitForFunction(() => /^(passed|failed)/.test(document.title), null, {timeout:45000});
    const {decoded, ahead, framesSeen, aborted} = await page.evaluate(() => ({
      decoded: window.decoded, ahead: window.ahead, framesSeen: window.framesSeen, aborted: window.aborted,
    }));
    console.log({ahead, framesSeen, aborted});
    console.log(browser.version(), requests, 'audio bytes', decoded, await page.locator('body').innerText());
    assert.equal(await page.title(), 'passed');
    assert.deepEqual(errors, []);
    assert.ok(aborted);
    assert.ok(decoded > 0);
    // Allow for a whole final fragment and the 12 s discontinuity.
    assert.ok(ahead > 0 && ahead < 45, "read ahead " + ahead);
    for (const target of [0, 86.6, 12.7, 42]) {
      assert.ok(framesSeen.some(pts => Math.abs(pts - 73.32 - target) < 0.041), 'frame at ' + target);
    }
    assert.deepEqual(requests, ['0','86600','12700','12700','75000','86600','0','36000','70000','60000']);
  } finally {
    await browser.close();
  }
}
test().catch(error => { console.error(error); process.exitCode = 1; });
