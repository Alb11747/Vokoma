// Offline Chrome gate for the standalone Flutter target remux_chrome.dart.
// WIRE holds the synthetic server's <startMs>.mp4 and <startMs>.json pairs.
// Never forward captured cookies or other unrelated response headers.
const { chromium } = require(process.env.PLAYWRIGHT || 'playwright');
const fs = require('node:fs');
const path = require('node:path');
const assert = require('node:assert/strict');
const web = path.resolve(__dirname, '../build/web');
const wire = process.env.WIRE;
const headers = (ms) => JSON.parse(fs.readFileSync(path.join(wire, ms + '.json'))).headers;
const revision = headers(0)['x-vokoma-revision'];
assert.match(revision, /^[a-f0-9]{64}$/);
for (const ms of [0, 12700, 36000, 86600, 'paired']) {
  const fields = headers(ms);
  if (ms === 'paired') assert.match(fields['x-vokoma-revision'], /^[a-f0-9]{64}$/);
  else assert.equal(fields['x-vokoma-revision'], revision, 'mixed source revisions at ' + ms);
  assert.deepEqual(Object.keys(fields).sort(), [
    'x-vokoma-codecs',
    'x-vokoma-completion',
    'x-vokoma-duration-ms',
    'x-vokoma-first-ms',
    'x-vokoma-origin-ms',
    'x-vokoma-revision',
  ]);
}

const partSize = 2 * 1024 * 1024;
const support = { 'x-vokoma-parts': '1' };
function piece(body, index, fields) {
  const offset = index * partSize;
  const bytes = body.subarray(offset, offset + partSize);
  return {
    body: bytes,
    headers: {
      ...fields,
      'content-length': String(bytes.length),
      'x-vokoma-part': index + (offset + bytes.length === body.length ? '/end' : '/more'),
    },
  };
}
async function test() {
  const browser = await chromium.launch({ executablePath: process.env.CHROME });
  try {
    const page = await browser.newPage();
    const requests = [];
    const errors = [];
    page.on('pageerror', (error) => errors.push(String(error)));
    page.on('console', (message) => console.log(message.text()));
    await page.addInitScript(() => {
      const create = document.createElement.bind(document);
      window.framesSeen = [];
      window.ahead = 0;
      const fetch = window.fetch;
      window.aborted = false;
      window.fetch = (url, init) => {
        if (String(url).includes('startMs=p60000') && !String(url).includes('.close')) {
          init.signal.addEventListener('abort', () => {
            window.aborted = true;
          });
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
    await page.route('**/*', async (route) => {
      const url = new URL(route.request().url());
      if (url.origin !== 'https://fixture.invalid') return route.abort();
      const name = url.pathname.slice(1) || 'index.html';
      if (name === 'api/files/test')
        return route.fulfill({ headers: support, json: { container: 'mpegts', remuxRevision: revision } });
      if (name === 'api/files/unsupported') return route.fulfill({ headers: support, json: { container: 'mpegts' } });
      if (name === 'api/files/old') return route.fulfill({ json: { container: 'mpegts', remuxRevision: revision } });
      if (name === 'api/files/replaced') return route.fulfill({ json: { container: 'mov,mp4,m4a,3gp,3g2,mj2' } });
      if (name === 'api/files/replaced/content') {
        const file = path.join(wire, 'direct.mp4');
        const size = fs.statSync(file).size;
        return route.fulfill({
          path: file,
          status: 206,
          contentType: 'video/mp4',
          headers: { 'content-range': 'bytes 0-' + (size - 1) + '/' + size },
        });
      }
      if (name === 'api/files/test/remux') {
        assert.equal(url.searchParams.get('revision'), revision);
        const [, part] = url.searchParams.get('part').split('.');
        if (part === 'close') return route.fulfill({ status: 204 });
        const ms = url.searchParams.get('startMs').slice(1);
        if (part === '0') requests.push(ms);
        if (ms === '60000') return;
        if (ms === '75000' || ms === '70000') return route.fulfill({ status: ms === '75000' ? 409 : 422 });
        assert.ok(['0', '12700', '36000', '86600'].includes(ms));
        const fields = Object.fromEntries(Object.entries(headers(ms)).filter(([k]) => k.startsWith('x-vokoma-')));
        // A 90 kHz transport clock can put the first picture between milliseconds.
        // Exercise a one-tick offset on the resumed clip, leaving integer cases too.
        if (ms === '12700') fields['x-vokoma-origin-ms'] = String(Number(fields['x-vokoma-origin-ms']) + 1 / 90);
        const body = fs.readFileSync(path.join(wire, ms + '.mp4'));
        if (ms === '86600' || ms === '36000') {
          // Split through all three markers, even inside the box header.
          const split = [0, body.indexOf('freeVOK2') + 6, body.length - 10, body.length - 1, body.length];
          for (let i = partSize; i < body.length; i += partSize) split.push(i);
          if (ms === '36000') split.push(body.indexOf('freeVOK1') + 7);
          split.sort((a, b) => a - b);
          const data = body.subarray(split[+part], split[+part + 1]);
          return route.fulfill({
            body: data,
            headers: {
              ...fields,
              'content-length': String(data.length),
              'x-vokoma-part': part + (+part === split.length - 2 ? '/end' : '/more'),
            },
          });
        }
        return route.fulfill(piece(body, Number(part), fields));
      }
      const file = ['sqlite3.wasm', 'engine_fixture.webm'].includes(name) ? name : path.join(web, name);
      if (!fs.existsSync(file)) return route.fulfill({ status: 404 });
      if (name === 'engine_fixture.webm') {
        const size = fs.statSync(file).size;
        return route.fulfill({
          path: file,
          status: 206,
          headers: { 'content-range': 'bytes 0-' + (size - 1) + '/' + size },
        });
      }
      return route.fulfill({ path: file });
    });
    await page.goto('https://fixture.invalid/');
    await page.waitForFunction(() => /^(passed|failed)/.test(document.title), null, { timeout: 45000 });
    const { decoded, ahead, framesSeen, aborted } = await page.evaluate(() => ({
      decoded: window.decoded,
      ahead: window.ahead,
      framesSeen: window.framesSeen,
      aborted: window.aborted,
    }));
    console.log({ ahead, framesSeen, aborted });
    console.log(browser.version(), requests, 'audio bytes', decoded, await page.locator('body').innerText());
    assert.equal(await page.title(), 'passed');
    assert.deepEqual(errors, []);
    assert.ok(aborted);
    assert.ok(decoded > 0);
    // Allow for a whole final fragment and the 12 s discontinuity.
    assert.ok(ahead > 0 && ahead < 45, 'read ahead ' + ahead);
    for (const target of [0, 86.6, 12.7, 42]) {
      assert.ok(
        framesSeen.some((pts) => Math.abs(pts - 73.32 - target) < 0.041),
        'frame at ' + target,
      );
    }
    assert.deepEqual(requests, ['0', '86600', '12700', '12700', '75000', '86600', '0', '36000', '70000', '60000']);
    await recovery(browser);
  } finally {
    await browser.close();
  }
}
test().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});

// Use a real socket for reset vs clean EOF. The browser still loads the
// compiled client and WASM through isolated fixture routes.
async function recovery(browser) {
  const http = require('node:http');
  const requests = {};
  const waiting = new Map();
  const cancelled = new Set();
  const partial = new Map();
  const stalled = new Map();
  const leases = new Map();
  const replay = new Map();
  const inflight = ['headers', 'body', 'timeout'];
  let pausedCut;
  let releaseGap;
  const refused = new Map();
  const errors = [];
  const original = fs.readFileSync(path.join(wire, '0.mp4'));
  const paired = fs.readFileSync(path.join(wire, 'paired.mp4'));
  const pairedCut = paired.indexOf('freeVOK1') - 4;
  assert.ok(pairedCut > 0);
  const resume = fs.readFileSync(path.join(wire, '12700.mp4'));
  const media = [];
  for (let i = 0; i < original.length;) {
    const size = original.readUInt32BE(i);
    assert.ok(size >= 8 && i + size <= original.length);
    if (original.toString('ascii', i + 4, i + 8) === 'mdat') media.push([i, size]);
    i += size;
  }
  const gap = resume.indexOf('freeVOK1') - 4;
  assert.ok(gap > 0 && media.length >= 4);
  // The muxer emits a constant-duration video run. Also exercise
  // streams with an extended final video sample, without changing any PTS,
  // coded picture, gap metadata or subsequent fragment. Expand the muxer's
  // constant-duration video run and fix up both tracks' data offsets.
  const moof = resume.indexOf('freeVOK230000') + 'freeVOK230000'.length;
  assert.equal(resume.toString('ascii', moof + 4, moof + 8), 'moof');
  const traf = resume.indexOf('traf', moof) - 4;
  const tfhd = resume.indexOf('tfhd', traf) - 4;
  const run = resume.indexOf('trun', tfhd) - 4;
  const audio = resume.indexOf('trun', run + 8) - 4;
  assert.equal(resume.readUInt32BE(run + 8), 0xa05);
  const count = resume.readUInt32BE(run + 12);
  const cadence = resume.readUInt32BE(tfhd + 16);
  const expanded = Buffer.from(resume.subarray(0, gap));
  for (const offset of [moof, traf, run, run + 16, audio + 16]) {
    expanded.writeUInt32BE(expanded.readUInt32BE(offset) + count * 4, offset);
  }
  expanded.writeUInt32BE(0x01000b05, run + 8);
  const samples = Buffer.alloc(count * 12);
  const base = run + 24;
  const pts = Array.from({ length: count }, (_, i) => i * cadence + expanded.readUInt32BE(base + i * 8 + 4));
  const last = pts.indexOf(Math.max(...pts));
  for (let i = 0; i < count; i++) {
    samples.writeUInt32BE(cadence + (i === last ? 12 * 90000 : 0), i * 12);
    samples.writeUInt32BE(expanded.readUInt32BE(base + i * 8), i * 12 + 4);
    samples.writeInt32BE(pts[i] - i * cadence - (i > last ? 12 * 90000 : 0), i * 12 + 8);
  }
  const gapCut = Buffer.concat([expanded.subarray(0, base), samples, expanded.subarray(base + count * 8)]);
  const page = await browser.newPage();
  page.on('pageerror', (e) => errors.push(String(e)));
  const server = http.createServer(async (req, res) => {
    const url = new URL(req.url, 'http://localhost');
    const [, api, files, name, action] = url.pathname.split('/');
    if (api === 'release') {
      if (!releaseGap) return res.writeHead(409).end();
      releaseGap();
      releaseGap = null;
      return res.end();
    }
    if (api === 'resume') {
      const retry = stalled.get(files);
      if (!retry || retry.res.destroyed) return res.writeHead(409).end();
      retry.resume();
      return res.end();
    }
    if (api === 'cut') {
      // The element can decode part zero before the server sees part one.
      // Join the player signal and the actual partial write in either order.
      const open = await partial.get(files)?.promise;
      if (!open || open.destroyed) return res.writeHead(409).end();
      partial.delete(files);
      if (files === 'paused') pausedCut = Date.now();
      open.destroy();
      return res.end();
    }
    if (api === 'pending') {
      if (waiting.has(files)) res.end();
      else waiting.set(files, res);
      return;
    }
    if (api !== 'api' || files !== 'files') return res.writeHead(404).end();
    const pinned = name === 'paired' ? headers('paired')['x-vokoma-revision'] : revision;
    if (!action) return res.writeHead(200, support).end(JSON.stringify({ container: 'mpegts', remuxRevision: pinned }));
    if (action !== 'remux' || url.searchParams.get('revision') !== pinned) {
      errors.push('unexpected media request');
      return res.writeHead(400).end();
    }
    const ms = Number(url.searchParams.get('startMs').slice(1));
    const [id, part] = url.searchParams.get('part').split('.');
    if (part === 'close') {
      leases.delete(id);
      return res.writeHead(204).end();
    }
    const index = Number(part);
    const clip = ms === 86600 ? 86600 : name === 'gap' || ms === 12700 ? 12700 : 0;
    const fields = headers(name === 'paired' ? 'paired' : clip);
    const body = name === 'paired' ? paired : clip ? fs.readFileSync(path.join(wire, clip + '.mp4')) : original;
    const emit = ({ headers, body }) => res.writeHead(200, headers).end(body);
    const send = () => emit(piece(body, index, fields));
    const previous = leases.get(id);
    if (name === 'padding') {
      // Valid but unplayable free boxes count against the wire budget.
      const data = Buffer.alloc(partSize);
      for (let i = 0; i < partSize; i += partSize / 2) {
        data.writeUInt32BE(partSize / 2, i);
        data.write('free', i + 4);
      }
      (requests.padding ??= []).push(index);
      return res
        .writeHead(200, { ...fields, 'content-length': data.length, 'x-vokoma-part': index + '/more' })
        .end(data);
    }
    if (previous === 'expired') return res.writeHead(410).end();
    if (previous === 'normal') return send();
    if (previous === 'cut' && index === 1) {
      const data = piece(body, index, fields);
      if (!replay.has(name)) {
        replay.set(name, id);

        res.writeHead(200, data.headers);
        // A real mid-mdat reset after the first part has decoded.
        res.write(data.body.subarray(0, 65536), () => partial.get(name).resolve(res));
        return;
      }
      assert.equal(replay.get(name), id);
    }
    if (previous === 'prefix') {
      const prefix = name === 'gap' ? gapCut : paired.subarray(0, pairedCut);
      const data = piece(prefix, index, fields);
      if ((index + 1) * partSize >= prefix.length) leases.set(id, 'expired');
      data.headers['x-vokoma-part'] = index + '/more';
      return emit(data);
    }
    const attempt = (requests[name] ??= []).push(ms);
    if (name.startsWith('temporary') || name.startsWith('persistent')) {
      if (!refused.has(name)) refused.set(name, Date.now());
      if (name.startsWith('persistent') || Date.now() - refused.get(name) < 3000) {
        return res.writeHead(name.endsWith('429') ? 429 : 502, { 'content-type': 'application/json' }).end('{}');
      }
    }
    leases.set(id, 'normal');
    if (name.startsWith('temporary')) return send();
    if (name === 'paired' || name === 'gap') {
      if (attempt === 1) {
        leases.set(id, 'prefix');
        return emit(piece(name === 'gap' ? gapCut : paired.subarray(0, pairedCut), index, fields));
      }
      releaseGap = send;
      return;
    }
    if (name === 'recoverProducer' || name === 'exhaustProducer') {
      assert.equal(index, 0);
      assert.equal(previous, undefined);
      if (name === 'recoverProducer' && attempt === 3) return send();
      leases.set(id, 'expired');
      const bytes = original.subarray(0, media[2][0] + media[2][1]);
      return res.writeHead(200, { ...fields, 'content-length': bytes.length, 'x-vokoma-part': '0/more' }).end(bytes);
    }
    if (inflight.includes(name)) {
      if (attempt === 1) {
        leases.set(id, 'expired');
        const bytes = original.subarray(0, media[2][0] + media[2][1]);
        return res.writeHead(200, { ...fields, 'content-length': bytes.length, 'x-vokoma-part': '0/more' }).end(bytes);
      }
      const data = piece(body, index, fields);
      if (name === 'body') res.writeHead(200, data.headers).write(data.body.subarray(0, 8));
      stalled.set(name, { res, resume: () => (name === 'body' ? res.end(data.body.subarray(8)) : emit(data)) });
      waiting.get(name)?.end();
      waiting.set(name, null);
      return;
    }
    if (name === 'replacement') return send();
    if (attempt === 1 && ['paused', 'seek', 'replace', 'dispose'].includes(name)) {
      partial.set(name, Promise.withResolvers());
      leases.set(id, 'cut');
      return send();
    }
    if (name === 'paused' && Date.now() - pausedCut < 70000) errors.push('retried while paused');
    if (attempt === 1 || name === 'exhaust') {
      // Break off a declared part just after the initialization segment.
      leases.delete(id);
      const data = piece(body, index, fields);
      res.writeHead(200, data.headers);
      res.write(body.subarray(0, body.indexOf('freeVOK2') - 4), () => res.destroy());
      return;
    }
    if (attempt === 2 && ['seek', 'replace', 'dispose'].includes(name)) {
      waiting.get(name)?.end();
      waiting.set(name, null);
      res.on('close', () => cancelled.add(name));
      return;
    }
    if (name === '401' || name === '409') return res.writeHead(Number(name)).end();
    if (['revision', 'duration-ms', 'origin-ms', 'codecs'].includes(name)) {
      fields['x-vokoma-' + name] = name === 'codecs' ? 'avc1.42001E' : '1';
    }
    return send();
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  try {
    const origin = 'http://127.0.0.1:' + server.address().port;
    await page.route('**/*', async (route) => {
      const url = new URL(route.request().url());
      if (url.origin !== origin) return route.abort();
      if (url.pathname === '/release/paired') return route.continue();
      if (url.pathname === '/release') {
        // Prove this save ran while the raw clock was ahead of the last
        // confirmed picture. Without VOK2 the saved position would be wrong.
        const raw = await page.evaluate(() => window.gapVideo.currentTime);
        console.log('pending save: raw media clock', raw);
        if (!(raw > Number(headers(12700)['x-vokoma-origin-ms']) / 1000 + 30)) errors.push('gap not exercised: ' + raw);
        return route.continue();
      }
      if (/^\/(api|pending|cut|resume)\//.test(url.pathname)) return route.continue();
      const name = url.pathname.slice(1) || 'index.html';
      const file = name === 'sqlite3.wasm' ? name : path.join(web, name);
      return fs.existsSync(file) ? route.fulfill({ path: file }) : route.fulfill({ status: 404 });
    });
    await page.addInitScript(() => {
      const create = document.createElement.bind(document);
      document.createElement = (...args) => {
        const el = create(...args);
        if (el instanceof HTMLVideoElement && !window.gapVideo) window.gapVideo = el;
        return el;
      };
    });
    await page.goto(origin + '/?producers');
    await page.waitForFunction(() => /^(passed|failed)/.test(document.title), null, { timeout: 45000 });
    console.log(requests);
    assert.equal(await page.title(), 'passed');
    assert.deepEqual(errors, []);
    assert.equal(requests.recoverProducer.length, 3);
    assert.equal(requests.exhaustProducer.length, 8);
    for (const name of ['recoverProducer', 'exhaustProducer']) {
      assert.equal(requests[name][0], 0);
      assert.ok(requests[name].slice(1).every((ms) => ms > 0 && ms < 15720));
    }
    await page.goto(origin + '/?inflight');
    await page.waitForFunction(() => /^(passed|failed)/.test(document.title), null, { timeout: 60000 });
    console.log(requests);
    assert.equal(await page.title(), 'passed');
    assert.deepEqual(errors, []);
    for (const name of inflight) assert.equal(requests[name].length, 2, name);
    await page.goto(origin + '/?recover');
    await page.waitForFunction(() => /^(passed|failed)/.test(document.title), null, { timeout: 150000 });
    console.log(requests, cancelled);
    assert.equal(await page.title(), 'passed');
    assert.deepEqual(errors, []);
    assert.deepEqual(cancelled, new Set(['seek', 'replace', 'dispose']));

    assert.equal(partial.size, 0);
    assert.deepEqual(requests.paused, [0, 0]);
    assert.deepEqual([...replay.keys()], ['paused', 'seek', 'replace', 'dispose']);
    assert.equal(requests.exhaust.length, 8);
    assert.equal(requests.replacement.length, 1);
    assert.equal(requests.padding.length, 32);
    assert.equal(requests.seek[2], 86600);
    assert.ok(requests.gap[1] > 12700 && requests.gap[1] < 30000);
    for (const name of [
      'paused',
      'paired',
      'empty',
      'gap',
      '401',
      '409',
      'revision',
      'duration-ms',
      'origin-ms',
      'codecs',
      'replace',
      'dispose',
    ]) {
      assert.equal(requests[name].length, 2, name);
    }
    await page.goto(origin + '/?refusals');
    await page.waitForFunction(() => /^(passed|failed)/.test(document.title), null, { timeout: 90000 });
    console.log(requests);
    assert.equal(await page.title(), 'passed');
    assert.deepEqual(errors, []);
    for (const name of ['temporary502', 'temporary429', 'persistent429', 'persistent502']) {
      assert.ok(
        requests[name].every((ms) => ms === 12700),
        name,
      );
      if (name.startsWith('temporary')) {
        assert.ok(requests[name].length >= 3 && requests[name].length <= 5, name);
      } else {
        assert.equal(requests[name].length, 8, name);
      }
    }
  } finally {
    server.close();
    server.closeAllConnections();
    await page.close();
  }
}
