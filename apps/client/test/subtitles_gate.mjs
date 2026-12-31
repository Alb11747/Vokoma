// Browser gate for styled subtitles: plays generated files in the finished
// website and compares the lines on screen with the picture under them.
// README.md tells how to run it.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { mkdirSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { setTimeout as sleep } from 'node:timers/promises';

const { DRIVER, BROWSER = 'chrome', OUT = '/tmp/subtitles', ORIGIN = 'http://127.0.0.1:8099', PROGRAM } = process.env;
const { launch } = createRequire(`${DRIVER}/`)('puppeteer-core');
const chrome = BROWSER === 'chrome';
const out = `${OUT}/${BROWSER}`;
mkdirSync(out, { recursive: true });

/** Runs in the page. Looks at the picture and the lines over it. */
function probe() {
  const canvas = document.createElement('canvas');
  canvas.width = 320;
  canvas.height = 180;
  const pixels = canvas.getContext('2d', { willReadFrequently: true });
  const native = window.Worker;
  const workers = new Set();
  /** Large ones that a worker was given. */
  const fonts = [];
  window.Worker = class extends native {
    constructor(...args) {
      super(...args);
      if (args[1]?.name === 'jassub-worker') workers.add(this);
    }
    postMessage(message, ...rest) {
      const find = (value) => {
        if (value instanceof Uint8Array) {
          if (value.length > 2 ** 20) fonts.push(new WeakRef(value));
        } else if (value && Object.getPrototypeOf(value) === Object.prototype) Object.values(value).forEach(find);
        else if (Array.isArray(value)) value.forEach(find);
      };
      find(message);
      super.postMessage(message, ...rest);
    }
    terminate() {
      workers.delete(this);
      super.terminate();
    }
  };
  // Without keeping them.
  const create = document.createElement.bind(document);
  const videos = [];
  document.createElement = (...args) => {
    const element = create(...args);
    if (element instanceof HTMLVideoElement) videos.push(new WeakRef(element));
    return element;
  };
  const alpha = (x, y) => pixels.getImageData((x / 1920) * 320, (y / 1080) * 180, 1, 1).data[3] > 100;
  // The middle and a corner: only the square of the test font fills both.
  const square = ([x, y]) => [alpha(x + 50, y + 50), alpha(x + 91, y + 9)];
  const kind = (place) => ({ '1,1': 'yes', '0,0': 'no' })[square(place).map(Number)] ?? 'wrong font';
  window.gate = {
    workers,
    /** What is still in memory, whether in use or not. */
    kept: () => [videos, fonts].map((all) => all.filter((one) => one.deref()).length),
    /** How many there were. */
    seen: () => [videos, fonts].map((all) => all.length),
    get video() {
      return document.querySelector('video');
    },
    get lines() {
      return this.video?.parentElement.querySelector('canvas');
    },
    look() {
      const { video, lines } = this;
      if (!video) return {};
      pixels.clearRect(0, 0, 320, 180);
      pixels.drawImage(video, 0, 0, 320, 180);
      let counter = 0;
      for (let bit = 0; bit < 16; bit++) {
        if (pixels.getImageData(bit * 20 + 10, 20, 1, 1).data[0] > 128) counter += 2 ** bit;
      }
      const result = { now: performance.now(), counter, time: video.currentTime, seeking: video.seeking, full: 'no', signs: 'no', blink: 'no' };
      if (!lines || lines.style.visibility !== 'visible' || !lines.width) return result;
      pixels.clearRect(0, 0, 320, 180);
      pixels.drawImage(lines, 0, 0, 320, 180);
      result.full = kind([200, 900]);
      result.signs = kind([1600, 100]);
      result.blink = kind(result.signs === 'yes' ? [1800, 100] : [400, 900]);
      return result;
    },
    /** Every look for a while, in step with the screen. */
    async record(ms) {
      const looks = [];
      const end = performance.now() + ms;
      const { video } = this;
      let shown = NaN;
      const seen = (_, { mediaTime }) => {
        shown = mediaTime;
        video.requestVideoFrameCallback(seen);
      };
      video.requestVideoFrameCallback(seen);
      while (performance.now() < end) {
        await new Promise(requestAnimationFrame);
        looks.push({ ...this.look(), shown });
      }
      return looks;
    },
  };
}

const browser = await launch(
  chrome
    ? {
        executablePath: PROGRAM ?? '/usr/bin/google-chrome',
        headless: true,
        args: ['--no-sandbox', '--enable-unsafe-swiftshader', '--autoplay-policy=no-user-gesture-required', '--mute-audio'],
      }
    : {
        browser: 'firefox',
        executablePath: PROGRAM ?? '/usr/bin/firefox',
        headless: true,
        extraPrefsFirefox: { 'media.autoplay.default': 0, 'media.volume_scale': '0.0' },
      },
);

const errors = [];
const failures = [];
function check(ok, text) {
  if (!ok) failures.push(text);
  if (!ok) console.log('  FAILED', text);
  return ok;
}
const gate = async (command, body) =>
  (await fetch(`${ORIGIN}/gate/${command}`, { method: 'POST', body: JSON.stringify(body) })).text();
/** Requests since the last call. */
const requests = async () => JSON.parse(await gate('log'));

class Player {
  static async start({ width = 1280, height = 800, scale = 1, cookie } = {}) {
    const context = await browser.createBrowserContext();
    const page = await context.newPage();
    const player = new Player();
    Object.assign(player, { context, page });
    page.on('pageerror', (e) => errors.push(`${e.stack ?? e}`));
    page.on('request', (r) => {
      if (!r.url().startsWith(ORIGIN) && !/^(blob|data):/.test(r.url())) errors.push(`other host ${r.url()}`);
    });
    page.on('console', (m) => process.env.VERBOSE && console.log('   >', m.type(), m.text().slice(0, 300)));
    await page.setViewport({ width, height, deviceScaleFactor: scale });
    await page.evaluateOnNewDocument(probe);
    if (cookie) await page.evaluateOnNewDocument(`document.cookie = '${cookie}=1'`);
    await page.goto(ORIGIN);
    await player.enable();
    return (Player.last = player);
  }
  /** Flutter's accessibility tree is what the clicks go to. */
  async enable() {
    await this.page.waitForSelector('flt-semantics-placeholder', { timeout: 30000 });
    await this.page.evaluate(() => document.querySelector('flt-semantics-placeholder').click());
    await this.until((name) => document.querySelector('flt-semantics-host')?.childElementCount > 0);
  }
  until(f, ...args) {
    return this.page.waitForFunction(f, { timeout: 30000, polling: 50 }, ...args);
  }
  labels() {
    return this.page.evaluate(() =>
      [...document.querySelectorAll('flt-semantics-host [role], flt-semantics-host [aria-label]')]
        .map((e) => `${e.getAttribute('role')}: ${e.getAttribute('aria-label') ?? e.textContent}`),
    );
  }
  async tap(text) {
    const place = await (
      await this.page.waitForFunction(
        (text) => {
          const all = [...document.querySelectorAll('flt-semantics-host [role], flt-semantics-host [aria-label]')];
          const found = all.filter((e) => (e.getAttribute('aria-label') ?? e.textContent).includes(text));
          const { x, y, width, height } = found.at(-1)?.getBoundingClientRect() ?? {};
          // Menus unfold, so wait until it stays where it is.
          const place = [text, x, y, width, height].join();
          const still = window.gate.place === place;
          window.gate.place = place;
          return width && still ? { x: x + width / 2, y: y + height / 2 } : null;
        },
        { timeout: 10000, polling: 100 },
        text,
      )
    ).jsonValue();
    await this.page.mouse.click(place.x, place.y);
    await sleep(150);
  }
  /** Everything that the page says, also in messages. */
  text() {
    return this.page.evaluate(() => {
      const labels = [...document.querySelectorAll('[aria-label]')].map((e) => e.getAttribute('aria-label'));
      return [document.querySelector('flt-semantics-host')?.textContent, ...labels].join('\n');
    });
  }
  async closeMenu() {
    // Not with Escape: the player sometimes gets no keys after the first video,
    // with any menu.
    await this.page.mouse.click(5, 200);
    await this.until(() => !document.querySelector('flt-semantics-host [role^=menu]'));
    await sleep(300);
  }
  look() {
    return this.page.evaluate(() => window.gate.look());
  }
  picture(name) {
    return this.page.screenshot({ path: `${out}/${name}.png` });
  }
  async close() {
    // Leaving the player gives back its place on the server, which has few.
    if ((await this.look()).time !== undefined) {
      await this.wake();
      await this.tap('Back');
      await this.until(() => !window.gate.video);
      await sleep(500);
    }
    await this.context.close();
  }
}

const frame = 1001 / 24000;
/** `both.mkv` is a loop of these in `long.mkv`. */
const loop = 1439 * frame;
/** Whether the second square belongs to a picture. */
const blinks = (counter, base) => {
  const part = (((base + counter * frame) % 1) + 1) % 1;
  return part >= 0.25 - 1e-6 && part < 0.75 - 1e-6;
};
/**
 * Compares the lines with the picture in every look. Lines more than one picture
 * early would mean a wrong clock. They can be late, because they are drawn after
 * the picture, which takes longer without a graphics chip.
 */
function checkTiming(name, looks, base = 0) {
  // How far the clock is ahead of the picture. More than usual is a picture that
  // comes late, which says nothing about the lines.
  const ahead = looks.map(({ time, counter }) => time - counter * frame);
  const usual = [...ahead].sort((a, b) => a - b)[Math.floor(ahead.length / 2)];
  let early = 0;
  let delay;
  const delays = [];
  for (const [i, { counter, blink, now }] of looks.entries()) {
    const shown = blink === 'yes';
    if (blinks(counter, base) === shown) {
      if (delay) delays.push(now - delay);
      delay = undefined;
      // A change that was in time at once.
      if (i && blinks(looks[i - 1].counter, base) !== shown && looks[i - 1].blink !== blink) delays.push(0);
      continue;
    }
    if (ahead[i] > usual + 1.5 * frame) continue;
    if (blinks(counter + 1, base) !== shown && ![1, 2, 3, 4, 5, 6, 7, 8].some((n) => blinks(counter - n, base) === shown)) {
      early++;
      if (process.env.VERBOSE) console.log(looks.slice(Math.max(0, i - 4), i + 4).map((l) => `${Math.round(l.now)} pic ${l.counter} cb ${(l.shown / frame).toFixed(1)} time ${(l.time / frame).toFixed(1)} ${l.blink}`).join('\n'), '\n');
    }
    delay ??= now;
  }
  delays.sort((a, b) => a - b);
  const pictures = new Set(looks.map((l) => l.counter)).size;
  const wrong = looks.filter((l) => l.blink === 'wrong font').length;
  const [middle, most] = [0.5, 0.95].map((part) => Math.round(delays[Math.floor(delays.length * part)] ?? NaN));
  const text = `${name}: ${pictures} pictures, ${delays.length} changes, late by ${middle} ms (median), ${most} ms (95%), early ${early}, wrong font ${wrong}`;
  console.log('  ' + text);
  timings.push(...delays);
  check(pictures > 10 && delays.length > 1 && early === 0 && wrong === 0 && middle <= 2000 * frame, text);
}
const timings = [];

Object.assign(Player.prototype, {
  /** Opens a file from the folder or, if one is open, from the player. */
  async open(name) {
    this.name = name;
    if ((await this.labels()).some((l) => l === 'button: Back')) {
      await this.wake();
      await this.tap('Back');
      await this.until(() => !window.gate.video);
      await sleep(300);
    } else if (!this.inFolder) await this.tap('Anime');
    this.inFolder = true;
    await this.tap(`${name}\n`);
    await this.until(() => window.gate.video?.readyState >= 2 && !window.gate.video.seeking);
  },
  /** Which track is visible, once that is stable. */
  async shows(expected, text = this.name) {
    const end = Date.now() + 20000;
    let look;
    do {
      look = await this.look();
      if (look[expected] === 'yes' || (expected === 'none' && look.full === 'no' && look.signs === 'no')) break;
      await sleep(100);
    } while (Date.now() < end);
    if (expected === 'none') {
      await sleep(700);
      look = await this.look();
    }
    const seen = look.full === 'yes' ? 'full' : look.signs === 'yes' ? 'signs' : 'none';
    if (check(seen === expected && look.full !== 'wrong font', `${text} shows ${JSON.stringify(look)}, not ${expected}`)) return true;
    const canvas = await this.page.evaluate(() => window.gate.lines && [window.gate.lines.style.cssText, window.gate.lines.width]);
    console.log('  ', canvas, await this.workers(), 'workers', await this.text(), (await requests()).slice(-6));
    return false;
  },
  async wake() {
    await this.page.mouse.move(300 + Math.random() * 50, 300);
    await sleep(100);
  },
  async pick(label) {
    await this.wake();
    await this.tap('Subtitles');
    await sleep(400);
    const labels = await this.labels();
    await this.tap(label);
    await sleep(300);
    return labels;
  },
  async play() {
    await this.page.keyboard.press('Space');
    await this.until(() => !window.gate.video.paused);
  },
  async pause() {
    await this.page.keyboard.press('Space');
    await this.until(() => window.gate.video.paused);
  },
  /** Clicks the seek bar. */
  async seek(part) {
    await this.wake();
    const { width, height } = this.page.viewport();
    await this.page.mouse.click(36 + (width - 72) * part, height - 76);
    // The start of the file is not always zero for the element.
    const landed = async () => {
      const label = (await this.labels()).find((l) => l.startsWith('group:') && / \/ /.test(l)) ?? '';
      const [at, end] = [...label.matchAll(/(\d+):(\d+)(?=\s|$)/g)].map(([, m, s]) => m * 60 + +s);
      return Math.abs(at - part * end) <= Math.max(2.5, end * 0.02) && this.page.evaluate(() => window.gate.video?.readyState >= 2 && !window.gate.video.seeking);
    };
    for (let i = 0; !(await landed()); i++) {
      if (i > 60) throw new Error(`No seek to ${part}: ${await this.labels()}`);
      await sleep(50);
    }
  },
  record(ms) {
    return this.page.evaluate((ms) => window.gate.record(ms), ms);
  },
  async timing(text, ms = 2500, base) {
    checkTiming(`${this.name} ${text}`, await this.record(ms), base);
  },
  workers() {
    return this.page.evaluate(() => window.gate.workers.size);
  },
});
const ask = (log) => log.map((r) => r.url).filter((u) => u.startsWith('/api/files/'));
const sources = (log) =>
  [...new Set(ask(log).map((u) => (/\/content/.test(u) ? 'direct' : /convert=([^&]*)/.exec(u)?.[1])).filter(Boolean))].join(' ');

const cases = {
  /** 3 and 8: before Play, then in time at every kind of playback. */
  async timing() {
    const p = await Player.start();
    for (const [name, track] of [['both', 'signs'], ['japanese', 'full']]) {
      await requests();
      await p.open(name);
      await p.shows(track, `${name} before Play`);
      console.log(`  ${name} plays ${sources(await requests())}`);
      await p.play();
      await p.timing('from the start');
      for (const part of [0.7, 0.2, 0.9, 0.4]) {
        await p.seek(part);
        await p.timing(`after a seek to ${part}`, 1200);
      }
      await p.pause();
      await sleep(500);
      const at = await p.look();
      check(blinks(at.counter, 0) === (at.blink === 'yes'), `${name} paused ${JSON.stringify(at)}`);
      await p.wake();
      await p.tap('Speed');
      await sleep(300);
      await p.tap('2.00×');
      await p.play();
      await p.timing('at 2x');
      await p.pause();
    }
    await p.close();
  },
  async long() {
    const p = await Player.start();
    await p.open('long');
    await p.shows('signs');
    await p.seek(0.98);
    await p.play();
    await sleep(500);
    const { time } = await p.look();
    check(time > 1200, `long is at ${time}`);
    // The pictures start again with every loop.
    await p.timing(`at ${time.toFixed(0)} s`, 2500, Math.floor(time / loop) * loop);
    await p.close();
  },
  /** 3 (d): lines change while one picture stays. */
  async held() {
    const p = await Player.start();
    await p.open('held');
    await p.shows('signs');
    await p.seek(0.33);
    await p.play();
    const looks = (await p.record(4500)).filter((l) => l.time > 10.6 && l.time < 13.4);
    const off = looks.filter(({ time, blink }) => {
      const near = [time - 0.2, time, time + 0.02].map((t) => blinks(t / frame, 0));
      return !near.includes(blink === 'yes');
    });
    const changes = looks.filter((l, i) => i && l.blink !== looks[i - 1].blink).length;
    console.log(`  ${looks.length} looks at a held picture, ${changes} changes, ${off.length} off`);
    check(looks.length > 30 && changes >= 5 && off.length === 0, `held: ${changes} changes, ${off.length} off`);
    await p.close();
  },
  /**
   * 1: exact moments, for a comparison with the libass of ffmpeg
   * (server/test/subtitle-reference.ts).
   */
  async reference() {
    const p = await Player.start({ width: 1920, height: 1080 });
    for (const [name, moments] of [
      ['heavy', [7.3, 12.4, 20.5, 22.5, 24.5, 26.4, 28.5]],
      ['narrow', [5]],
      ['wide', [5]],
    ]) {
      await p.open(name);
      await p.until(() => window.gate.lines?.style.visibility === 'visible');
      for (const at of moments) {
        const image = await p.page.evaluate(async (at) => {
          const { video } = window.gate;
          // Firefox gives the time that was asked for, not that of the picture.
          let shown;
          video.requestVideoFrameCallback((_, { mediaTime }) => (shown = mediaTime.toFixed(3)));
          video.currentTime = at;
          await new Promise((done) => video.addEventListener('seeked', done, { once: true }));
          await new Promise((done) => setTimeout(done, 900));
          const { lines } = window.gate;
          const copy = document.createElement('canvas');
          [copy.width, copy.height] = [lines.width, lines.height];
          copy.getContext('2d').drawImage(lines, 0, 0);
          return { url: copy.toDataURL('image/png'), size: [lines.width, lines.height], shown };
        }, at);
        console.log(`  ${name} at ${at}: ${image.size.join('x')}, picture ${image.shown}`);
        writeFileSync(`${out}/reference-${name}-${image.shown}.png`, Buffer.from(image.url.split(',')[1], 'base64'));
      }
    }
    await p.close();
  },
  /** 2: files that do not start at zero. */
  async clock() {
    const p = await Player.start();
    for (const name of ['later-aac', 'later-ac3', 'earlier-aac', 'earlier-ac3', 'opus']) {
      await requests();
      await p.open(name);
      await p.shows('full');
      const source = sources(await requests());
      await p.play();
      // A line cannot start below zero, so the first one is not where it was.
      if (name.startsWith('earlier')) await sleep(1000);
      await p.timing(`(${source})`, 1500);
      await p.seek(0.6);
      await p.timing(`(${source}) after a seek`, 1500);
      await p.pause();
    }
    await p.close();
  },
  /** 8: changes while paused. */
  async paused() {
    const p = await Player.start();
    await p.open('both');
    await p.shows('signs');
    await p.seek(0.5);
    const before = await p.look();
    const labels = await p.pick('Full');
    console.log('  ', labels.filter((l) => l.startsWith('menuitem')));
    await p.shows('full', 'switched while paused');
    await p.pick('Off');
    await p.shows('none', 'turned off while paused');
    check((await p.workers()) === 0, 'a worker is left after Off');
    await p.pick('Signs');
    await p.shows('signs', 'turned on while paused');
    const after = await p.look();
    check(after.counter === before.counter && after.time === before.time, 'the video moved');
    await p.close();
  },
  /** 4: on the video at every size, with the controls on top. */
  async layout() {
    for (const [name, width, height, scale] of [
      ['desktop', 1280, 800, 1],
      ['full-hd', 1920, 1080, 1],
      ['portrait', 390, 844, 3],
      ['landscape', 844, 390, 3],
    ]) {
      const p = await Player.start({ width, height, scale });
      await p.open('both');
      await sleep(2500);
      // Whatever an earlier page chose.
      const { full } = await p.look();
      await p.shows(full === 'yes' ? 'full' : 'signs', name);
      const place = () =>
        p.page.evaluate(() => {
          const { video, lines } = window.gate;
          const [v, c] = [video, lines].map((e) => e.getBoundingClientRect());
          const scale = Math.min(v.width / video.videoWidth, v.height / video.videoHeight);
          const [w, h] = [video.videoWidth * scale, video.videoHeight * scale];
          const wanted = [v.x + (v.width - w) / 2, v.y + (v.height - h) / 2, w, h];
          const off = [c.x, c.y, c.width, c.height].map((n, i) => Math.abs(n - wanted[i]));
          return { off: Math.max(...off), lines: lines.height };
        });
      let at = await place();
      check(at.off <= 1.5 && at.lines <= 1080, `${name} ${JSON.stringify(at)}`);
      await p.wake();
      await p.picture(`${name}-player`);
      await p.tap('Subtitles');
      await sleep(500);
      await p.picture(`${name}-menu`);
      await p.tap('Full');
      await p.shows('full', name);
      await p.page.setViewport({ width: height, height: width, deviceScaleFactor: scale });
      await sleep(1000);
      at = await place();
      check(at.off <= 1.5 && at.lines <= 1080, `${name} turned ${JSON.stringify(at)}`);
      await p.shows('full', `${name} turned`);
      await p.pick('Signs');
      await p.close();
    }
  },
  /** 5 and 7: the native choice, and the same on another device. */
  async selection() {
    const p = await Player.start();
    for (const [name, track, message] of [
      ['both', 'signs'],
      ['japanese', 'full'],
      ['plain-full', 'none', true],
      ['plain', 'none', true],
      ['commentary', 'signs'],
      ['untagged', 'full'],
    ]) {
      await p.open(name);
      await p.shows(track);
      const told = await p.text();
      check(told.includes('only available in the app') === !!message, `${name}: message ${!message}`);
    }
    await p.wake();
    await p.open('plain-full');
    await p.wake();
    await p.tap('Subtitles');
    await sleep(400);
    await p.picture('only-in-the-app');
    await p.closeMenu();
    await p.open('both');
    await p.pick('Full');
    await p.shows('full', 'picked');
    await sleep(1500);
    const second = await Player.start({ cookie: 'second' });
    await second.open('both');
    await second.shows('full', 'the second device');
    // The folder's choice for English sound does not change Japanese.
    await second.open('japanese');
    await second.shows('full', 'the second device in Japanese');
    await second.pick('Off');
    await second.shows('none', 'off');
    await second.open('both');
    await second.shows('full', 'the second device again');
    await second.pick('Signs');
    await second.shows('signs');
    // As it was, for what runs next.
    await second.open('japanese');
    await second.pick('Full');
    await second.shows('full');
    await Promise.all([p.close(), second.close()]);
  },
  /** Choices that come while something else is still loading. */
  async quick() {
    const p = await Player.start();
    for (let i = 0; i < 6; i++) {
      await p.open('both');
      await sleep(i * 60);
      await p.pick(i % 2 ? 'Full' : 'Signs');
      await p.pick(i % 2 ? 'Signs' : 'Full');
      await p.shows(i % 2 ? 'signs' : 'full', `quick ${i}`);
      check((await p.workers()) === 1, 'not one worker');
    }
    await p.close();
  },
  /** 6: run with CONVERSION=0, so that the browser plays the files itself. */
  async unknown() {
    const p = await Player.start();
    for (const name of ['both', 'commentary']) {
      const usual = name === 'both' ? 'full' : 'signs';
      await requests();
      await p.open(name);
      await p.shows(usual, `${name} with unknown sound`);
      const log = ask(await requests());
      check(sources(log.map((url) => ({ url }))) === 'direct', `${name} plays ${log}`);
      const asked = log.filter((u) => /\?/.test(u) && !/revision/.test(u));
      check(asked.length === 1 && asked[0].endsWith('?subtitles=1'), `${name} asks ${asked}`);
      await p.pick('Off');
      await p.shows('none', `${name} off`);
      await p.open(name);
      await p.shows(usual, `${name} opened again`);
    }
    await p.open('later-aac');
    // The first lines start with the first picture, a little after the start.
    await p.play();
    await p.shows('full', 'known single track');
    await p.timing('without details', 1500);
    await p.close();
  },
  /** 11: run with SUBTITLES=0. Nothing is asked for and there is no button. */
  async absent() {
    const p = await Player.start();
    await requests();
    await p.open('both');
    await sleep(1500);
    await p.wake();
    const log = ask(await requests());
    check(!log.some((u) => u.includes('subtitles')), `asks ${log}`);
    check(!(await p.labels()).some((l) => l.includes('Subtitles')), 'a button without subtitles');
    console.log('  ', log.map((u) => u.replace(/[0-9a-f-]{36,}/g, 'x')));
    await p.close();
  },
  /** 9: every failure ends the loading, leaves the video alone and can be retried. */
  async failures() {
    let p = await Player.start();
    const faults = {
      'no route': { match: '/subtitles?', status: 404, times: 9 },
      'file failed': { match: '/subtitles?', status: 422, code: 'subtitles_failed', times: 9 },
      'no fonts': { match: 'part=fonts', status: 422, times: 9 },
      'damaged track': { match: 'part=2', status: 200, body: 'x'.repeat(999), times: 9 },
      'no script': { match: 'subtitles/subtitles.js', status: 404, times: 9 },
      'no worker': { match: 'subtitles/worker.js', status: 404, times: 9 },
      'worker that never loads': { match: 'subtitles/worker.js', status: 0, times: 9 },
      'no wasm': { match: '.wasm', status: 404, times: 9 },
      'no fallback font': { match: 'default.woff2', status: 500, times: 9 },
    };
    for (const [text, fault] of Object.entries(faults)) {
      await gate('fault', []);
      if (!fault.match.startsWith('/') && !fault.match.startsWith('part')) {
        // The page keeps what it has loaded.
        await p.close();
        p = await Player.start();
      } else {
        await p.open('heavy');
        await sleep(1500);
      }
      await gate('fault', [fault]);
      await requests();
      const from = Date.now();
      await p.open('japanese');
      await p.play();
      await p.failed(text);
      const took = Date.now() - from;
      const asked = ask(await requests()).filter((u) => u.includes('/subtitles?')).length;
      const { time } = await p.look();
      await sleep(500);
      check((await p.look()).time > time, `${text}: the video stopped`);
      check((await p.workers()) === 0, `${text}: a worker is left`);
      console.log(`  ${text}: failed after ${(took / 1000).toFixed(1)} s, ${asked} requests`);
      check(asked <= 2, `${text}: asked ${asked} times`);
      await gate('fault', []);
      await p.pause();
      await p.pick('Try again');
      await p.shows('full', `${text}: tried again`);
      await p.shown();
    }
    await p.close();
  },
  /** 10 with copied playback: a producer that is lost, and converted sound after a hole. */
  async copied() {
    const p = await Player.start();
    await requests();
    await p.open('holes');
    // The server finds the hole while the player loads ahead.
    const recording = p.page.evaluate(async () => {
      const looks = [];
      const videos = [];
      const end = performance.now() + 12000;
      while (performance.now() < end) {
        await new Promise(requestAnimationFrame);
        const { video } = window.gate;
        if (!video) continue;
        if (!videos.includes(video)) videos.push(video);
        const picture = video.readyState >= 2 && !video.seeking;
        looks.push({ ...window.gate.look(), element: videos.indexOf(video), picture });
      }
      return looks;
    });
    await p.shows('signs');
    await p.play();
    const looks = await recording;
    await fetch(`${ORIGIN}/gate/kill`, { method: 'POST', body: 'SIGKILL' });
    await p.timing('after the producer was lost', 2500);
    const log = await requests();
    const parts = ask(log).filter((u) => /part=(\d+|fonts)$/.test(u));
    const elements = new Set(looks.map((l) => l.element)).size;
    check(sources(log) === 'copy.2.copy copy.2.aac' && elements === 2, `${elements} elements with ${sources(log)}`);
    check(parts.length === 2, `loaded again: ${parts}`);
    const from = looks.findIndex((l) => l.signs === 'yes');
    const shown = looks.slice(from);
    checkTiming('holes', shown.filter((l) => l.signs === 'yes'));
    const changed = shown.find((l) => l.element !== shown[0].element && l.picture);
    const back = shown.find((l) => l.now > changed?.now && l.signs === 'yes');
    console.log(`  the lines are back ${Math.round(back?.now - changed?.now)} ms after the new element has a picture`);
    check(back?.now - changed?.now < 500, 'the lines come back late');
    check(looks.at(-1).signs === 'yes' && (await p.workers()) === 1, 'no lines in the end');
    await p.close();
  },
  /** Gate C, as far as a machine without a graphics chip can tell. */
  async speed() {
    const p = await Player.start();
    const first = async (name) => {
      const from = Date.now();
      await p.open(name);
      const picture = Date.now() - from;
      await p.until(() => window.gate.lines?.style.visibility === 'visible');
      return [picture, Date.now() - from - picture];
    };
    for (const text of ['not extracted yet', 'cached', 'cached']) {
      const [picture, lines] = await first('heavy');
      console.log(`  ${text}: picture after ${picture} ms, lines ${lines} ms later`);
      if (text === 'cached') check(lines <= 2000, `lines ${lines} ms after the picture`);
    }
    const dropped = async (text) => {
      await p.seek(0.07);
      const before = await p.page.evaluate(() => ({ ...['droppedVideoFrames', 'totalVideoFrames'].map((n) => window.gate.video.getVideoPlaybackQuality()[n]) }));
      await p.play();
      await sleep(9000);
      await p.pause();
      const after = await p.page.evaluate(() => ({ ...['droppedVideoFrames', 'totalVideoFrames'].map((n) => window.gate.video.getVideoPlaybackQuality()[n]) }));
      console.log(`  ${text}: ${after[0] - before[0]} of ${after[1] - before[1]} pictures dropped`);
    };
    await dropped('heavy lines');
    await p.pick('Off');
    await dropped('without lines');
    await p.close();
  },
  /** Gate C1 and 2. Drop the file from the page cache first. */
  async large() {
    const p = await Player.start();
    for (const text of ['cold', 'cached']) {
      const from = Date.now();
      await p.open('large');
      const picture = Date.now() - from;
      await p.play();
      const stalls = await p.page.evaluate(async () => {
        let stalls = 0;
        window.gate.video.addEventListener('waiting', () => stalls++);
        while (window.gate.lines?.style.visibility !== 'visible') await new Promise(requestAnimationFrame);
        return stalls;
      });
      console.log(`  ${text}: picture after ${picture} ms, lines ${Date.now() - from - picture} ms later, ${stalls} stalls`);
      check(stalls === 0, `${stalls} stalls`);
      await p.pause();
    }
    await p.close();
  },
  /** Lines whose font is not in the file, and nothing of them after a change of the element. */
  async fallback() {
    const p = await Player.start();
    await p.open('plain');
    const seen = await p.page.evaluate(async () => {
      const { create } = await import('/subtitles/subtitles.js');
      const track = `[Script Info]
ScriptType: v4.00+
PlayResX: 1920
PlayResY: 1080
[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, Alignment
Style: Default,Missing,400,&H00FFFFFF,5
[Events]
Format: Layer, Start, End, Style, Text
Dialogue: 0,0:00:00.00,0:01:00.00,Default,HHHH
`;
      const { video } = window.gate;
      let lines;
      let done;
      const attached = (offset) =>
        new Promise((resolve) => {
          done = resolve;
          lines.attach(video.parentElement, video, offset);
        });
      lines = await create(track, [], 0, 0, () => done(), (error) => done(error));
      const error = await attached(0);
      const copy = document.createElement('canvas');
      [copy.width, copy.height] = [192, 108];
      const context = copy.getContext('2d');
      const count = (canvas = video.parentElement.querySelector('canvas')) => {
        context.clearRect(0, 0, 192, 108);
        context.drawImage(canvas, 0, 0, 192, 108);
        return context.getImageData(0, 0, 192, 108).data.filter((_, i) => i % 4 === 3 && _ > 100).length;
      };
      // The browser can need a few more pictures to show it.
      const from = performance.now();
      while (!count() && performance.now() < from + 1500) await new Promise(requestAnimationFrame);
      const drawn = count();
      const took = Math.round(performance.now() - from);
      // Another element, which has no picture yet. Nothing may be left over for it.
      const canvas = video.parentElement.querySelector('canvas');
      lines.attach(document.createElement('div'), document.createElement('video'), 0);
      await new Promise((done) => setTimeout(done, 500));
      const left = count(canvas);
      lines.close();
      return { error, drawn, took, left };
    });
    console.log('  ', seen);
    check(seen.drawn > 500 && seen.left === 0, JSON.stringify(seen));
    await p.close();
  },
  /** Screenshots of loading and failure at every size. */
  async states() {
    for (const [name, width, height, scale] of [
      ['desktop', 1280, 800, 1],
      ['full-hd', 1920, 1080, 1],
      ['portrait', 390, 844, 3],
      ['landscape', 844, 390, 3],
    ]) {
      const p = await Player.start({ width, height, scale });
      for (const [state, status] of [['loading', 503], ['failed', 422]]) {
        await gate('fault', [{ match: '/subtitles?', status, times: 9 }]);
        await p.open('japanese');
        await sleep(1200);
        await p.wake();
        await p.picture(`${name}-${state}`);
        await p.tap('Subtitles');
        await sleep(600);
        check((await p.text()).includes(status === 503 ? 'Loading subtitles' : 'Try again'), `${name} ${state}`);
        await p.picture(`${name}-${state}-menu`);
        await p.closeMenu();
      }
      await p.close();
    }
  },
  /** A busy server is asked again, but not at once. */
  async busy() {
    const p = await Player.start();
    await gate('fault', [{ match: 'part=2', status: 503, code: 'subtitles_busy', times: 1 }]);
    await requests();
    await p.open('japanese');
    await sleep(2000);
    await p.wake();
    await p.picture('loading-closed');
    await p.tap('Subtitles');
    await sleep(500);
    check((await p.labels()).some((l) => l.includes('Loading subtitles')), 'loading is not shown');
    await p.picture('loading');
    await p.closeMenu();
    await sleep(8000);
    check(ask(await requests()).filter((u) => u.includes('part=2')).length === 1, 'asked again too soon');
    await p.shows('full', 'after the pause');
    await p.close();
  },
  /** 10: closed videos leave nothing in memory. Every one has a font of 16 MiB. */
  async memory() {
    const p = await Player.start();
    const MiB = 2 ** 20;
    await gate('fault', [{ match: 'part=fonts', status: 200, font: 16 * MiB, times: 99 }]);
    const cdp = chrome && (await p.page.createCDPSession());
    const kept = () => p.page.evaluate(() => window.gate.kept());
    const collect = async () => {
      for (let i = 0; i < 4 && chrome; i++) {
        await cdp.send('HeapProfiler.collectGarbage');
        await sleep(200);
      }
      // Firefox cannot be told to, but does it when a page makes a lot of garbage.
      for (let i = 0; i < 60 && !chrome && (await kept()).some(Boolean); i++) {
        await p.page.evaluate(() => void new Uint8Array(32 * 2 ** 20).fill(1));
        await sleep(200);
      }
    };
    const memory = async () => {
      if (chrome) {
        const { backingStorageSize } = await cdp.send('Runtime.getHeapUsage');
        return `${Math.round(backingStorageSize / MiB)} MiB in buffers`;
      }
      // All processes, which includes what Firefox has not given back yet.
      const parents = new Map();
      for (const pid of readdirSync('/proc').filter((pid) => /^\d+$/.test(pid))) {
        try {
          parents.set(pid, /^PPid:\s*(\d+)/m.exec(readFileSync(`/proc/${pid}/status`, 'utf8'))[1]);
        } catch {} // Gone.
      }
      const ours = (pid) => pid && (pid === `${browser.process().pid}` || ours(parents.get(pid)));
      let kB = 0;
      for (const pid of [...parents.keys()].filter(ours)) {
        try {
          kB += Number(/^Pss:\s*(\d+)/m.exec(readFileSync(`/proc/${pid}/smaps_rollup`, 'utf8'))[1]);
        } catch {} // Gone.
      }
      return `${Math.round(kB / 1024)} MiB in all processes`;
    };
    for (let n = 1; n <= 8; n++) {
      await p.open(n % 2 ? 'both' : 'japanese');
      await p.until(() => window.gate.lines?.style.visibility === 'visible');
      await p.wake();
      await p.tap('Back');
      await p.until(() => !window.gate.video);
      if (n % 4) continue;
      await collect();
      const [videos, fonts] = await kept();
      const seen = await p.page.evaluate(() => window.gate.seen());
      const text = `after ${n} closed files: ${videos} of ${seen[0]} videos and ${fonts} of ${seen[1]} fonts left, ${await memory()}`;
      console.log('  ' + text);
      check(!videos && !fonts && seen[0] >= n && seen[1] === n, text);
    }
    await gate('fault', []);
    await p.close();
  },
  /** 9: a worker that stops later, and a drawing that fails. */
  async killed() {
    const p = await Player.start();
    for (const how of ['terminate', 'draw']) {
      await p.open('japanese');
      await p.shows('full');
      await p.page.evaluate((how) => {
        for (const worker of window.gate.workers) {
          if (how === 'terminate') Object.getPrototypeOf(Object.getPrototypeOf(worker)).terminate.call(worker);
          else worker.postMessage = () => { throw new Error('Forced'); };
        }
      }, how);
      const from = Date.now();
      await p.play();
      await p.failed(how);
      console.log(`  ${how}: failed after ${((Date.now() - from) / 1000).toFixed(1)} s`);
      check((await p.workers()) === 0, `${how}: a worker is left`);
      check((await p.look()).full === 'no', `${how}: old lines stay`);
      if (how === 'terminate') {
        await p.wake();
        await p.tap('Subtitles');
        await sleep(400);
        await p.picture('failed-menu');
        await p.closeMenu();
      }
      await p.pick('Try again');
      await p.shows('full', `${how}: tried again`);
    }
    await p.close();
  },
  /** 10: one worker, and nothing from an earlier file or element. */
  async lifetime() {
    const p = await Player.start();
    await p.open('both');
    await p.shows('signs');
    await requests();
    await p.play();
    for (let i = 0; i < 20; i++) {
      await p.page.keyboard.press(i % 3 ? 'ArrowRight' : 'ArrowLeft');
      if (i % 5 === 0) await p.seek(((i * 7) % 10) / 10);
      check((await p.workers()) <= 1, 'more than one worker');
    }
    await sleep(500);
    await p.timing('after 20 seeks', 1500);
    const fonts = ask(await requests()).filter((u) => u.includes('part='));
    check(!fonts.some((u) => /part=(\d+|fonts)$/.test(u)), `loaded again: ${fonts.length}`);
    for (let i = 0; i < 10; i++) {
      const name = ['japanese', 'plain', 'both'][i % 3];
      await p.open(name);
      if (i % 2) await p.shows({ japanese: 'full', plain: 'none', both: 'signs' }[name], `change ${i} ${name}`);
      check((await p.workers()) <= 1, 'more than one worker');
    }
    await p.tap('Back');
    await sleep(500);
    check((await p.workers()) === 0, 'a worker is left after the player');
    await p.close();
  },
};
Object.assign(Player.prototype, {
  /** Waits for the end of the loading. */
  async failed(text) {
    const end = Date.now() + 25000;
    let messages = 0;
    while (Date.now() < end) {
      if ((await this.text()).includes('Subtitles could not be loaded')) {
        messages++;
        break;
      }
      await sleep(200);
    }
    check(messages === 1, `${text}: no message`);
    if (text === 'terminate') await this.picture('failed');
  },
  async shown() {
    check((await this.workers()) === 1, 'not one worker');
  },
});

const wanted = process.argv.slice(2);
for (const [name, run] of Object.entries(cases)) {
  if (wanted.length ? !wanted.includes(name) : false) continue;
  console.log(name);
  const from = Date.now();
  await requests();
  await gate('fault', []);
  try {
    await run();
  } catch (error) {
    check(false, `${name}: ${error.stack.replace(/\n.*node_modules.*/g, '')} ${await Player.last?.labels().catch(() => '')}`);
    await Player.last?.picture(`failed-${name}`).catch(() => {});
    const refused = (await requests()).filter((r) => r.status >= 400 || (!r.status && r.url.startsWith('/api/files')));
    console.log('  refused', refused.map((r) => `${r.status} ${r.url}`));
  }
  for (const e of errors.splice(0)) {
    // Firefox reports this for every page under this driver, also without subtitles.
    if (e.includes('Permission denied to access property "length"')) continue;
    // Asked for.
    if (/Forced|disallowed MIME type/.test(e)) continue;
    check(false, `${name}: page error ${e}`);
  }
  console.log(`  ${((Date.now() - from) / 1000).toFixed(1)} s`);
}
if (timings.length > 20) {
  // One recording has too few changes to be strict about them. The slowest ones
  // depend on the machine more than on the code.
  timings.sort((a, b) => a - b);
  const [middle, most] = [0.5, 0.95].map((part) => Math.round(timings[Math.floor(timings.length * part)]));
  const text = `${timings.length} changes in all, late by ${middle} ms (median), ${most} ms (95%)`;
  console.log(text);
  check(middle <= 1000 * frame, text);
}
console.log(await browser.version());
await browser.close();
console.log(failures.length ? `${failures.length} failed\n${failures.join('\n')}` : 'passed');
process.exit(failures.length ? 1 : 0);
