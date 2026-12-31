import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { randomBytes, randomUUID } from "node:crypto";
import { existsSync, readdirSync, readFileSync, readlinkSync } from "node:fs";
import {
  chmod,
  cp,
  mkdir,
  mkdtemp,
  readdir,
  readFile,
  rename,
  rm,
  stat,
  utimes,
  writeFile,
} from "node:fs/promises";
import { createServer, type AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import path from "node:path";
import { after, before, test } from "node:test";
import { setTimeout as sleep } from "node:timers/promises";
import argon2 from "argon2";
import { buildApp } from "../src/app.js";
import { configSchema } from "../src/config.js";
import { patience } from "../src/media/ffmpeg.js";
import { isFont, limits } from "../src/media/subtitles.js";
import { Browser, TestKey, proxy, webConfig } from "./passkey-fixture.js";
import { openDatabase } from "../src/db.js";

const password = randomUUID();
const defaults = { ...limits };
const patient = { ...patience };
let scratch: string;
let media: string;
let passwordHash: string;
/** While it exists, ffmpeg waits before it starts. */
let hold: string;
let runs: string;
/** While it exists, ffmpeg reads the video from the port that it holds. */
let port: string;
/** While it exists, ffprobe leaves a process behind that cannot be ended. */
let hang: string;
const environment = process.env.PATH;

const ffmpeg = (...args: string[]) =>
  execFileSync("ffmpeg", ["-v", "error", "-nostdin", "-y", ...args]);

/** A line in hundredths of a second, as in the format. */
type Line = { start: number; end: number; text: string };
const full: Line[] = [
  // Not in the order of time, which the file has to keep.
  { start: 300, end: 400, text: "later, but first in the script" },
  // Still above zero in `early.mkv`. Matroska has no lines below it.
  { start: 60, end: 123, text: "Hello" },
  { start: 150, end: 201, text: "{\\pos(10,20)\\fnTest}A sign, with a comma" },
  // More than twice as long as the other track.
  ...Array.from({ length: 20 }, (_, n) => ({
    start: 210 + n,
    end: 300 + n,
    text: `Line ${n} of a longer track`,
  })),
];
const signs: Line[] = [{ start: 200, end: 350, text: "日本語" }];
const clock = (t: number) =>
  `0:00:${String(Math.floor(t / 100)).padStart(2, "0")}.${String(t % 100).padStart(2, "0")}`;
const script = (lines: Line[]) =>
  `[Script Info]
ScriptType: v4.00+
PlayResX: 640
PlayResY: 360

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Default,Test,20,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,2,2,10,10,10,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
` +
  lines
    .map(
      ({ start, end, text }) =>
        `Dialogue: 0,${clock(start)},${clock(end)},Default,,0,0,0,,${text}\n`,
    )
    .join("");
function parse(ass: string): Line[] {
  const time = (text: string) => {
    const [h, m, s, cs] = text.split(/[:.]/).map(Number);
    return ((h! * 60 + m!) * 60 + s!) * 100 + cs!;
  };
  return [
    ...ass.matchAll(/^Dialogue: 0,([^,]+),([^,]+),Default,,0,0,0,,(.*?)\r?$/gm),
  ].map(([, start, end, text]) => ({
    start: time(start!),
    end: time(end!),
    text: text!,
  }));
}
/** Enough of a font for its container. The server does not draw with it. */
function font(size: number, magic = "\0\x01\0\0") {
  const data = randomBytes(size);
  data.write(magic, 0, "latin1");
  data.writeUInt16BE(1, 4);
  return data;
}
function unpack(body: Buffer) {
  const fonts: Buffer[] = [];
  for (let at = 0; at < body.length;) {
    const size = body.readUInt32BE(at);
    fonts.push(body.subarray(at + 4, at + 4 + size));
    at += 4 + size;
  }
  assert.equal(
    fonts.reduce((sum, f) => sum + 4 + f.length, 0),
    body.length,
  );
  return fonts;
}
const old = (file: string) => utimes(file, 10, 10);

const wanted = font(5_000);
const mislabelled = font(70_000, "OTTO");
const oversized = font(300_000);
const damaged = randomBytes(4_000);

before(async () => {
  scratch = await mkdtemp(path.join(tmpdir(), "vokoma-subtitles-"));
  media = path.join(scratch, "media");
  await mkdir(media);
  passwordHash = await argon2.hash(password);
  const at = (name: string) => path.join(scratch, name);
  await writeFile(at("full.ass"), script(full));
  await writeFile(at("signs.ass"), script(signs));
  const attach: string[] = [];
  for (const [n, [data, type, name]] of (
    [
      [wanted, "font/ttf", "wanted.ttf"],
      [mislabelled, "application/octet-stream", "../../x"],
      [damaged, "application/x-truetype-font", "damaged.ttf"],
      [randomBytes(1_000), "text/plain", "notes.txt"],
      [oversized, "font/ttf", "huge.ttf"],
    ] as const
  ).entries()) {
    await writeFile(at(`attachment${n}`), data);
    attach.push(
      ...["-attach", at(`attachment${n}`)],
      ...[`-metadata:s:t:${n}`, `mimetype=${type}`],
      ...[`-metadata:s:t:${n}`, `filename=${name}`],
    );
  }
  ffmpeg(
    ...["-f", "lavfi", "-i", "testsrc2=s=64x64:r=25:d=5"],
    ...["-f", "lavfi", "-i", "sine=sample_rate=48000:d=5"],
    ...["-i", at("full.ass"), "-i", at("signs.ass")],
    ...["-map", "0", "-map", "1", "-map", "2", "-map", "3"],
    ...["-c:v", "libx264", "-bf", "0", "-c:a", "libopus", "-c:s", "copy"],
    // Otherwise the muxer moves everything to make the first sound 0.
    ...["-avoid_negative_ts", "disabled"],
    ...attach,
    at("source.mkv"),
  );
  const shifted = (name: string, seconds: number) =>
    ffmpeg(
      ...["-itsoffset", String(seconds), "-i", at("source.mkv")],
      ...["-map", "0", "-c", "copy", "-copyts", "-copypriorss", "1"],
      ...["-avoid_negative_ts", "disabled", path.join(media, name)],
    );
  await cp(at("source.mkv"), path.join(media, "episode.mkv"));
  shifted("late.mkv", 7.3);
  shifted("early.mkv", -0.5);
  ffmpeg(
    ...["-i", at("source.mkv"), "-map", "0:v", "-map", "0:a", "-c", "copy"],
    path.join(media, "plain.mkv"),
  );
  for (const name of await readdir(media)) await old(path.join(media, name));

  hold = at("hold");
  runs = at("runs");
  await writeFile(runs, "");
  port = at("port");
  hang = at("hang");
  const find = (name: string) =>
    execFileSync("sh", ["-c", `command -v ${name}`])
      .toString()
      .trim();
  await mkdir(at("bin"));
  await writeFile(
    at("bin/ffmpeg"),
    `#!/bin/sh
echo run >> '${runs}'
while [ -e '${hold}' ]; do sleep 0.05; done
if [ -e '${port}' ]; then
  for a; do
    case "$a" in
      /proc/self/fd/3) a="tcp://127.0.0.1:$(cat '${port}')" ;;
      file,pipe) a=file,pipe,tcp ;;
    esac
    set -- "$@" "$a"
    shift
  done
fi
exec '${find("ffmpeg")}' "$@"
`,
  );
  await writeFile(
    at("bin/ffprobe"),
    `#!/bin/sh
if [ -e '${hang}' ]; then sleep 8; exit; fi
exec '${find("ffprobe")}' "$@"
`,
  );
  for (const name of ["ffmpeg", "ffprobe"])
    await chmod(at(`bin/${name}`), 0o755);
  process.env.PATH = `${at("bin")}:${environment}`;
});
after(async () => {
  process.env.PATH = environment;
  if (scratch) await rm(scratch, { recursive: true, force: true });
});

async function start(
  t: { after: (done: () => Promise<void>) => void },
  options: {
    root?: string;
    subtitles?: object;
    minFreeGB?: number;
    more?: object;
    logger?: boolean;
  } = {},
) {
  const root = options.root ?? media;
  const dataDirectory = await mkdtemp(path.join(scratch, "data-"));
  const app = await buildApp(
    configSchema.parse({
      dataDirectory,
      account: { username: "fixture", passwordHash },
      tokenSecret: randomUUID(),
      previews: { minFreeGB: options.minFreeGB ?? 0 },
      subtitles: options.subtitles ?? { enabled: true },
      roots: [{ id: "media", name: "Media", kind: "anime", path: root }],
      ...options.more,
    }),
    { webRoot: root, logger: options.logger },
  );
  t.after(async () => {
    Object.assign(limits, defaults);
    Object.assign(patience, patient);
    for (const file of [hold, port, hang]) await rm(file, { force: true });
    await app.close();
  });
  const signIn = await app.inject({
    method: "POST",
    url: "/api/auth/login",
    payload: {
      username: "fixture",
      password,
      deviceName: "test",
      platform: "linux",
    },
  });
  const headers = { authorization: `Bearer ${signIn.json().accessToken}` };
  const get = (url: string) => app.inject({ url, headers });
  const list = async (name: string) => {
    const { entries } = (await get("/api/roots/media/entries")).json();
    const entry = entries.find((e: { name: string }) => e.name === name);
    return `/api/files/${entry.fileId}`;
  };
  const styled = async (name: string) => {
    const base = await list(name);
    const metadata = (await get(`${base}?subtitles=1`)).json();
    const url = (part: string | number, revision?: string) =>
      `${base}/subtitles?revision=${revision ?? metadata.subtitles.revision}&part=${part}`;
    return { base, metadata, url };
  };
  const cache = path.join(dataDirectory, "subtitles");
  return { app, headers, get, list, styled, cache, dataDirectory };
}
const count = async () => (await readFile(runs, "utf8")).split("\n").length - 1;
async function until(done: () => boolean | Promise<boolean>) {
  for (let n = 0; !(await done()); n++) {
    assert.ok(n < 200, "Timed out");
    await sleep(50);
  }
}
/** Descriptors of this process on a file. */
const descriptors = (file: string) =>
  readdirSync("/proc/self/fd").filter((fd) => {
    try {
      return readlinkSync(`/proc/self/fd/${fd}`).startsWith(file);
    } catch {
      return false;
    }
  }).length;
/** Running ffmpeg and ffprobe processes started by this one. */
const children = () =>
  readdirSync("/proc").filter((pid) => {
    try {
      return (
        /^\d+$/.test(pid) &&
        readFileSync(`/proc/${pid}/status`, "utf8").includes(
          `PPid:\t${process.pid}\n`,
        ) &&
        /ffmpeg|ffprobe/.test(readFileSync(`/proc/${pid}/cmdline`, "utf8"))
      );
    } catch {
      return false;
    }
  }).length;

test("tracks, times and fonts are those of the file, wherever its clock starts", async (t) => {
  limits.fontBytes = 200_000;
  const { app, get, styled } = await start(t);
  for (const [name, shift] of [
    ["episode.mkv", 0],
    ["late.mkv", 730],
    ["early.mkv", -50],
  ] as const) {
    const { metadata, url } = await styled(name);
    assert.deepEqual(metadata.subtitles.tracks, [2, 3], name);
    const probed = execFileSync("ffprobe", [
      ...["-v", "error", "-show_entries", "format=start_time"],
      ...["-of", "csv=p=0", path.join(media, name)],
    ]);
    const containerStart = Number(probed) * 1000;
    // So that the files really cover a clock from below, at and above zero.
    assert.ok(
      Math.abs(containerStart - shift * 10) < 50,
      `${name} starts at ${probed}`,
    );
    for (const [index, lines] of [
      [2, full],
      [3, signs],
    ] as const) {
      const response = await get(url(index));
      assert.equal(response.statusCode, 200, response.body);
      assert.equal(response.headers["cache-control"], "private, no-store");
      assert.equal(response.headers["etag"], undefined);
      assert.equal(
        response.headers["content-type"],
        "text/x-ssa; charset=utf-8",
      );
      assert.equal(
        Number(response.headers["x-vokoma-container-start-ms"]),
        containerStart,
      );
      assert.match(response.body, /^Style: Default,Test,20,/m);
      assert.deepEqual(
        parse(response.body),
        lines.map(({ start, end, text }) => ({
          start: start + shift,
          end: end + shift,
          text,
        })),
        name,
      );
    }
    const fonts = await get(url("fonts"));
    assert.equal(fonts.statusCode, 200);
    assert.equal(fonts.headers["cache-control"], "private, no-store");
    // The one with a wrong label is there; text, damaged and large ones are not.
    assert.deepEqual(unpack(fonts.rawPayload), [wanted, mislabelled]);
    assert.equal(fonts.headers["x-vokoma-omitted-fonts"], "2");
  }
  assert.equal((await app.inject({ url: "/api/server" })).statusCode, 200);
});

test("embedded names reach neither the disk nor the log", async (t) => {
  const written: string[] = [];
  const write = process.stdout.write;
  // The test runner reports its results here, too, with the names of tests.
  process.stdout.write = function (this: typeof process.stdout, ...args) {
    const text = String(args[0]);
    if (!text.startsWith('{"level":')) return write.apply(this, args);
    written.push(text);
    return true;
  } as typeof write;
  let context: Awaited<ReturnType<typeof start>>;
  try {
    context = await start(t, { logger: true });
    const { url } = await context.styled("episode.mkv");
    assert.equal((await context.get(url("fonts"))).statusCode, 200);
    await sleep(100);
  } finally {
    process.stdout.write = write;
  }
  const { cache, dataDirectory } = context;
  const [folder, ...others] = await readdir(cache);
  assert.deepEqual(others, []);
  assert.deepEqual((await readdir(path.join(cache, folder!))).sort(), [
    "2.ass",
    "3.ass",
    "fonts",
    "info.json",
  ]);
  // `../../x`, from the folder it was written in.
  assert.ok(!existsSync(path.join(cache, "..", "x")));
  assert.ok(!existsSync(path.join(dataDirectory, "..", "x")));
  const log = written.join("");
  assert.match(log, /Extracted subtitles/);
  assert.doesNotMatch(log, /wanted\.ttf|damaged\.ttf|\.\.\/x|episode/);
});

test("a file is read once, also for simultaneous and dropped requests", async (t) => {
  const { app, headers, get, styled, cache } = await start(t);
  const origin = await app.listen({ port: 0, host: "127.0.0.1" });
  const { url } = await styled("episode.mkv");
  const before = await count();
  await writeFile(hold, "");
  const dropped = new AbortController();
  const lost = [2, "fonts"].map((part) =>
    fetch(origin + url(part), { headers, signal: dropped.signal }).then(
      () => assert.fail("Answered"),
      (error: Error) => assert.equal(error.name, "AbortError"),
    ),
  );
  await until(async () => (await count()) > before);
  dropped.abort();
  await Promise.all(lost);
  await sleep(300);
  assert.equal(children(), 1);
  const joined = [2, 3, "fonts"].map((part) =>
    fetch(origin + url(part), { headers }),
  );
  await sleep(100);
  await rm(hold);
  for (const response of await Promise.all(joined)) {
    assert.equal(response.status, 200);
    await response.arrayBuffer();
  }
  assert.equal((await get(url(2))).statusCode, 200);
  assert.equal(await count(), before + 1);
  assert.ok(!existsSync(path.join(cache, "part")));
  await until(() => !descriptors(media) && !descriptors(cache));
});

test("an extraction nobody waits for ends, and leaves nothing behind", async (t) => {
  assert.equal(defaults.graceMs, 30_000);
  limits.graceMs = 400;
  limits.jobs = 2;
  const { app, headers, get, styled, cache } = await start(t);
  const origin = await app.listen({ port: 0, host: "127.0.0.1" });
  const running = await styled("episode.mkv");
  const queued = await styled("late.mkv");
  const third = await styled("early.mkv");
  const before = await count();
  await writeFile(hold, "");
  const dropped = new AbortController();
  const lost: Promise<unknown>[] = [];
  for (const { url } of [running, queued]) {
    lost.push(
      fetch(origin + url(2), { headers, signal: dropped.signal }).catch(
        () => {},
      ),
    );
    await sleep(100);
  }
  await until(async () => (await count()) > before);
  assert.ok(existsSync(path.join(cache, "part")));
  const busy = await get(third.url(2));
  assert.equal(busy.statusCode, 503);
  assert.equal(busy.json().error.code, "subtitles_busy");
  dropped.abort();
  await Promise.all(lost);
  await until(() => !children());
  await until(() => !existsSync(path.join(cache, "part")));
  assert.equal(descriptors(media), 0);
  assert.deepEqual(await readdir(cache), []);
  // The one in the queue never started. Asking again starts over.
  assert.equal(await count(), before + 1);
  await rm(hold);
  assert.equal((await get(running.url(2))).statusCode, 200);
  assert.equal(await count(), before + 2);
});

test("a server that stops ends the extraction and answers", async (t) => {
  const { app, headers, styled, cache } = await start(t);
  const origin = await app.listen({ port: 0, host: "127.0.0.1" });
  const { url } = await styled("episode.mkv");
  const before = await count();
  await writeFile(hold, "");
  const waiting = fetch(origin + url(2), { headers });
  await until(async () => (await count()) > before);
  await app.close();
  assert.equal((await waiting).status, 503);
  assert.equal(children(), 0);
  assert.deepEqual(await readdir(cache), []);
});

test("a read error halfway is a failure, not a shorter track", async (t) => {
  const { get, styled, cache } = await start(t);
  const { url } = await styled("episode.mkv");
  // A broken connection stands for a bad disk: ffmpeg handles both alike.
  const data = await readFile(path.join(media, "episode.mkv"));
  const end = data.lastIndexOf("Line 9 of a longer track");
  assert.ok(end > 0);
  const server = createServer((socket) => {
    socket.on("error", () => {});
    socket.write(data.subarray(0, end));
    // Long enough for ffmpeg to have read all of it.
    setTimeout(() => socket.resetAndDestroy(), 500);
  }).listen(0, "127.0.0.1");
  t.after(async () => void server.close());
  await until(() => server.listening);
  await writeFile(port, String((server.address() as AddressInfo).port));
  const response = await get(url(2));
  assert.equal(response.statusCode, 422, response.body);
  assert.equal(response.json().error.code, "subtitles_failed");
  assert.deepEqual(await readdir(cache), []);
  // The disk works again.
  await rm(port);
  assert.deepEqual(parse((await get(url(2))).body), full);
});

test("a slightly damaged file still gives its other lines", async (t) => {
  const root = path.join(scratch, "damaged");
  await mkdir(root);
  const file = path.join(root, "episode.mkv");
  const data = await readFile(path.join(media, "episode.mkv"));
  const picture = execFileSync("ffprobe", [
    ...["-v", "error", "-select_streams", "v", "-show_entries", "packet=pos"],
    ...["-of", "csv=p=0", path.join(media, "episode.mkv")],
  ]).toString();
  const at = Number(picture.split("\n")[50]) + 20;
  assert.ok(at > 20);
  data.fill(0xff, at, at + 20);
  // The order, layer and style before the text of one line, and its text.
  const line = data.indexOf("Line 9 of a longer track");
  assert.ok(line > 0);
  data.fill(0xff, line - 12, line + 6);
  await writeFile(file, data);
  await old(file);
  const { get, styled } = await start(t, { root });
  const response = await get((await styled("episode.mkv")).url(2));
  assert.equal(response.statusCode, 200, response.body);
  assert.deepEqual(
    parse(response.body),
    full.filter(({ text }) => !text.startsWith("Line 9 ")),
  );
});

test("a header that cannot be read blocks neither others nor the end", async (t) => {
  assert.equal(defaults.headerMs, 30_000);
  limits.headerMs = 200;
  patience.killed = 200;
  const { app, get, styled, cache } = await start(t);
  const first = await styled("episode.mkv");
  const second = await styled("late.mkv");
  await writeFile(hang, "");
  const startedAt = Date.now();
  // The shell is killed, but its child keeps the output open for 8 s.
  const answers = await Promise.all([get(first.url(2)), get(second.url(2))]);
  await rm(hang);
  for (const answer of [...answers, await get(second.url(2))]) {
    assert.equal(answer.statusCode, 503, answer.body);
    assert.equal(answer.json().error.code, "subtitles_unavailable");
  }
  assert.deepEqual(await readdir(cache), []);
  await app.close();
  assert.ok(Date.now() - startedAt < 4_000);
});

test("a file that is replaced during the extraction is not kept", async (t) => {
  const root = path.join(scratch, "replaced");
  await mkdir(root);
  const file = path.join(root, "episode.mkv");
  await cp(path.join(media, "episode.mkv"), file);
  await cp(path.join(media, "late.mkv"), path.join(root, "next.part"));
  await old(file);
  const { get, styled, cache } = await start(t, { root });
  const { url, metadata } = await styled("episode.mkv");
  const before = await count();
  await writeFile(hold, "");
  const waiting = get(url(2));
  await until(async () => (await count()) > before);
  await rename(path.join(root, "next.part"), file);
  await rm(hold);
  const response = await waiting;
  assert.equal(response.statusCode, 409, response.body);
  assert.equal(response.json().error.code, "source_changed");
  assert.deepEqual(await readdir(cache), []);
  assert.equal((await get(url(2))).statusCode, 409);
  await old(file);
  const changed = await styled("episode.mkv");
  assert.notEqual(
    changed.metadata.subtitles.revision,
    metadata.subtitles.revision,
  );
  assert.equal(
    parse((await get(changed.url(2))).body)[0]!.start,
    full[0]!.start + 730,
  );
});

test("the longest unused results are deleted, and a full disk refuses", async (t) => {
  // Each result has about 77 kB, so there is room for two.
  limits.fontBytes = 200_000;
  const { get, styled, cache } = await start(t, {
    subtitles: { enabled: true, maxTotalGB: 0.0002 },
  });
  const episodes = [];
  for (const name of ["episode.mkv", "late.mkv", "early.mkv"])
    episodes.push(await styled(name));
  const [a, b, c] = episodes as [
    (typeof episodes)[0],
    (typeof episodes)[0],
    (typeof episodes)[0],
  ];
  const before = await count();
  for (const { url } of [a, b, a, c]) {
    assert.equal((await get(url("fonts"))).statusCode, 200);
    await sleep(20);
  }
  assert.equal(await count(), before + 3);
  assert.deepEqual(
    (await readdir(cache)).sort(),
    [a, c].map(({ metadata }) => metadata.subtitles.revision).sort(),
  );
  // Lost files are noticed and made again.
  await rm(path.join(cache, a.metadata.subtitles.revision, "2.ass"));
  assert.equal((await get(a.url(2))).statusCode, 200);
  assert.equal(await count(), before + 4);

  const crowded = await start(t, { minFreeGB: 1e9 });
  const refused = await crowded.get(
    (await crowded.styled("episode.mkv")).url(2),
  );
  assert.equal(refused.statusCode, 503, refused.body);
  assert.equal(refused.json().error.code, "subtitles_unavailable");
  assert.deepEqual(await readdir(crowded.cache), []);
  assert.equal(await count(), before + 4);
});

test("a restart removes unfinished and damaged results", async (t) => {
  const first = await start(t);
  const { url, metadata } = await first.styled("episode.mkv");
  await first.get(url(2));
  await first.app.close();
  const { cache, dataDirectory } = first;
  await mkdir(path.join(cache, "part"));
  await writeFile(path.join(cache, "part", "2.ass"), "unfinished");
  await cp(
    path.join(cache, metadata.subtitles.revision),
    path.join(cache, "a".repeat(64)),
    { recursive: true },
  );
  await writeFile(path.join(cache, "a".repeat(64), "2.ass"), "cut off");
  await start(t, { more: { dataDirectory } });
  assert.deepEqual(await readdir(cache), [metadata.subtitles.revision]);
});

test("a track that is too large is refused, the others are not", async (t) => {
  // ffmpeg does not even write all of the longer one.
  limits.trackBytes = 720;
  const { get, styled } = await start(t);
  const { url } = await styled("episode.mkv");
  const before = await count();
  const large = await get(url(2));
  assert.equal(large.statusCode, 422, large.body);
  assert.equal(large.json().error.code, "subtitles_failed");
  const small = await get(url(3));
  assert.equal(small.statusCode, 200);
  assert.deepEqual(parse(small.body), signs);
  assert.equal((await get(url(2))).statusCode, 422);
  assert.equal(await count(), before + 1);
});

test("one request can ask for the conversion and the subtitles", async (t) => {
  const { get, list } = await start(t, {
    more: { conversion: { copy: true } },
  });
  assert.deepEqual((await get("/api/roots")).json(), {
    roots: [{ id: "media", name: "Media", kind: "anime" }],
    conversion: true,
    subtitles: true,
  });
  const base = await list("early.mkv");
  const { subtitles } = (await get(`${base}?subtitles=1`)).json();
  const { conversion } = (await get(`${base}?conversion=1`)).json();
  assert.ok(subtitles && conversion);
  const both = (await get(`${base}?conversion=1&subtitles=1`)).json();
  assert.deepEqual(both.subtitles, subtitles);
  assert.deepEqual(both.conversion, conversion);
  // Both use one clock, so that the client can place the lines.
  const track = await get(
    `${base}/subtitles?revision=${subtitles.revision}&part=2`,
  );
  assert.equal(
    Number(track.headers["x-vokoma-container-start-ms"]),
    conversion.containerStartMs,
  );
});

test("only finished local Matroska files with ASS offer subtitles", async (t) => {
  const root = path.join(scratch, "streams");
  const mount = path.join(scratch, "offline");
  const inventoryFile = path.join(scratch, "inventory.json");
  await mkdir(root);
  await mkdir(mount);
  await cp(path.join(media, "plain.mkv"), path.join(root, "plain.mkv"));
  await old(path.join(root, "plain.mkv"));
  await cp(path.join(media, "episode.mkv"), path.join(root, "recent.mkv"));
  const { size, mtimeNs } = await stat(path.join(media, "episode.mkv"), {
    bigint: true,
  });
  await writeFile(
    inventoryFile,
    JSON.stringify({
      version: 1,
      recordings: [
        {
          original_path: "archived.mkv",
          relative_path: "archived.mkv",
          drive_path: "archived.mkv",
          size_bytes: Number(size),
          mtime_ns: String(mtimeNs),
          sha256: "a".repeat(64),
        },
      ],
    }),
  );
  const { get, list, styled } = await start(t, {
    more: {
      roots: [
        {
          id: "media",
          name: "Streams",
          kind: "stream",
          path: root,
          overflow: { mountPath: mount, inventoryFile },
        },
      ],
    },
  });
  const before = await count();
  const revision = "b".repeat(64);
  for (const name of ["plain.mkv", "recent.mkv"]) {
    const { base, metadata } = await styled(name);
    assert.equal(metadata.name, name);
    assert.ok(!("subtitles" in metadata), name);
    const response = await get(
      `${base}/subtitles?revision=${revision}&part=fonts`,
    );
    assert.equal(response.statusCode, 409, response.body);
  }
  // The mount is offline: opening it would answer 503, as without the parameter.
  const archived = await list("archived.mkv");
  assert.equal((await get(archived)).statusCode, 503);
  assert.equal((await get(`${archived}?subtitles=1`)).statusCode, 404);
  assert.equal(
    (await get(`${archived}/subtitles?revision=${revision}&part=2`)).statusCode,
    404,
  );
  assert.equal(await count(), before);
});

test("requests need a session, a known part and the current revision", async (t) => {
  const { app, headers, get, styled } = await start(t);
  const { url, metadata } = await styled("episode.mkv");
  assert.equal((await app.inject({ url: url(2) })).statusCode, 401);
  assert.equal(
    (await app.inject({ url: url(2), headers, method: "HEAD" })).statusCode,
    404,
  );
  for (const part of ["../2", "2.ass", "-1", "02", ""])
    assert.equal((await get(url(part))).statusCode, 400, part);
  // The picture, the sound and a track that does not exist.
  for (const part of [0, 1, 9])
    assert.equal((await get(url(part))).statusCode, 422);
  assert.equal((await get(url(2, "c".repeat(64)))).statusCode, 409);
  assert.equal((await get(url(2, "x"))).statusCode, 400);
  assert.match(metadata.subtitles.revision, /^[a-f0-9]{64}$/);
});

test("the browser origin allows only GET", async (t) => {
  const web = await webConfig(scratch);
  const { app, styled, dataDirectory } = await start(t, { more: web });
  const { url, base } = await styled("episode.mkv");
  const db = openDatabase(path.join(dataDirectory, "vokoma.sqlite"));
  t.after(async () => db.close());
  const browser = new Browser(app);
  const key = new TestKey();
  await browser.register(db, key);
  assert.equal((await browser.login(key, "confirm")).statusCode, 204);
  const cookie = "__Host-vokoma=" + browser.jar.get("__Host-vokoma");
  const headers = { ...proxy, cookie };
  const track = await app.inject({ url: url(3), headers });
  assert.equal(track.statusCode, 200, track.body);
  assert.equal(track.headers["cache-control"], "private, no-store");
  assert.equal(track.headers["x-content-type-options"], "nosniff");
  const metadata = await app.inject({ url: `${base}?subtitles=1`, headers });
  assert.deepEqual(metadata.json().subtitles.tracks, [2, 3]);
  assert.equal(
    (await app.inject({ url: url(3), headers: proxy })).statusCode,
    401,
  );
  for (const method of ["HEAD", "POST"] as const)
    assert.equal(
      (await app.inject({ url: url(3), headers, method })).statusCode,
      404,
    );
});

test("nothing changes until it is switched on", async (t) => {
  const on = await start(t);
  assert.equal((await on.get("/api/roots")).json().subtitles, true);
  const { metadata } = await on.styled("episode.mkv");
  const off = await start(t, { subtitles: {} });
  assert.deepEqual((await off.get("/api/roots")).json(), {
    roots: [{ id: "media", name: "Media", kind: "anime" }],
  });
  const base = await off.list("episode.mkv");
  const plain = (await off.get(base)).json();
  assert.deepEqual((await off.get(`${base}?subtitles=1`)).json(), plain);
  assert.ok(!("subtitles" in plain));
  const { revision } = metadata.subtitles;
  const response = await off.get(
    `${base}/subtitles?revision=${revision}&part=2`,
  );
  assert.equal(response.statusCode, 404);
  assert.ok(!existsSync(off.cache));
  // Without the parameter, the answer is also the old one when switched on.
  const same = (await on.get(await on.list("episode.mkv"))).json();
  assert.ok(!("subtitles" in same));
});

test("fonts are recognised by their first bytes", () => {
  assert.ok(isFont(font(100)));
  assert.ok(isFont(font(100, "OTTO")));
  assert.ok(isFont(font(100, "true")));
  const collection = Buffer.alloc(100);
  collection.write("ttcf");
  collection.writeUInt32BE(2, 8);
  assert.ok(isFont(collection));
  assert.ok(!isFont(collection.subarray(0, 19)));
  assert.ok(!isFont(font(100).subarray(0, 27)));
  assert.ok(!isFont(font(100, "wOFF")));
  assert.ok(!isFont(Buffer.alloc(0)));
});
