import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import {
  copyFile,
  mkdir,
  mkdtemp,
  readFile,
  rename,
  rm,
  stat,
  utimes,
  writeFile,
} from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { after, before, test } from "node:test";
import argon2 from "argon2";
import { buildApp } from "../src/app.js";
import { configSchema } from "../src/config.js";
import { silentEnd } from "../src/media/remux.js";
import { generate } from "./conversion-media.js";

type App = Awaited<ReturnType<typeof buildApp>>;
const anime = [
  ...["aac.mkv", "flac.mkv", "opus.mkv", "ac3.mkv", "dts.mkv", "anime.mkv"],
  ...["holes-aac.mkv", "holes-ac3.mkv", "late-aac.mkv", "late-ac3.mkv"],
  ...["short-aac.mkv", "short-ac3.mkv", "still.mkv", "mixed.mkv"],
  ...["end-0.5.mkv", "end-5.mkv"],
  ...["early-aac.mkv", "early-opus.mkv", "single.mp4", "edited.mp4"],
  ...["cut.mkv", "high10.mkv", "vp9.mkv"],
  ...["quiet-hole.mkv", "quiet-end.mkv", "quiet-large.mkv", "quiet-hour.mkv"],
];
const streams = ["archive.mkv"];
let scratch: string, app: App, off: App;
const headers = new Map<App, { authorization: string }>();
const files = new Map<string, string>();
const at = (name: string) =>
  path.join(scratch, streams.includes(name) ? "streams" : "anime", name);

before(async () => {
  scratch = await mkdtemp(path.join(tmpdir(), "vokoma-conversion-"));
  const clips = process.env.VOKOMA_CONVERSION_MEDIA ?? scratch + "/clips";
  for (const name of [clips, "anime", "streams", "drive"])
    await mkdir(path.resolve(scratch, name), { recursive: true });
  generate(clips, [...anime, ...streams]);
  for (const name of [...anime, ...streams]) {
    await copyFile(path.join(clips, name), at(name));
    await utimes(at(name), 1000, 1000);
  }
  await writeFile(path.join(scratch, "inventory.json"), await inventory());
  const password = randomUUID();
  const passwordHash = await argon2.hash(password);
  const start = async (copy: boolean) => {
    const app = await buildApp(
      configSchema.parse({
        dataDirectory: path.join(scratch, `data-${copy}`),
        account: { username: "fixture", passwordHash },
        tokenSecret: randomUUID(),
        ...(copy && { conversion: { copy } }),
        roots: [
          {
            ...{ id: "anime", name: "Anime", kind: "anime" },
            path: path.join(scratch, "anime"),
          },
          {
            ...{ id: "streams", name: "Streams", kind: "stream" },
            path: path.join(scratch, "streams"),
            overflow: {
              mountPath: path.join(scratch, "drive"),
              inventoryFile: path.join(scratch, "inventory.json"),
            },
          },
        ],
      }),
    );
    const login = await app.inject({
      method: "POST",
      url: "/api/auth/login",
      payload: {
        ...{ username: "fixture", password },
        ...{ deviceName: "test", platform: "test" },
      },
    });
    headers.set(app, {
      authorization: `Bearer ${login.json().accessToken}`,
    });
    return app;
  };
  app = await start(true);
  off = await start(false);
  for (const root of ["anime", "streams"])
    for (const e of (await get(`/api/roots/${root}/entries`)).json().entries)
      files.set(e.name, e.fileId);
});
after(async () => {
  await Promise.all([app?.close(), off?.close()]);
  await rm(scratch, { recursive: true, force: true });
});

/** A recording that is only on the drive, which is not mounted. */
async function inventory() {
  return JSON.stringify({
    version: 1,
    recordings: [
      {
        original_path: path.join(scratch, "streams", "away.mkv"),
        ...{ relative_path: "away.mkv", drive_path: "away.mkv" },
        ...{ size_bytes: 1000, mtime_ns: "1000", sha256: "a".repeat(64) },
      },
    ],
  });
}

const get = (url: string, server = app) =>
  server.inject({ url, headers: headers.get(server)! });
const metadata = async (name: string, server = app) =>
  (await get(`/api/files/${files.get(name)}?conversion=1`, server)).json();

/** The transfer from `startMs` up to its end or an error. */
async function transfer(
  name: string,
  startMs: number,
  mode?: "copy" | "aac",
  index?: number,
) {
  const { conversion } = await metadata(name);
  assert.ok(conversion, name);
  index ??= conversion.audioTracks[0].index as number;
  mode ??= conversion.audioTracks[0].copy ? "copy" : "aac";
  const id = randomUUID();
  const url = (part: number | "close") =>
    `/api/files/${files.get(name)}/remux?startMs=p${startMs}` +
    `&revision=${conversion.revision}&convert=copy.${index}.${mode}&part=${id}.${part}`;
  const parts: Buffer[] = [];
  let first: Record<string, unknown> | undefined;
  for (;;) {
    const res = await get(url(parts.length));
    if (res.statusCode !== 200) {
      const failure = res.json().error.code as string;
      return { failure, first, body: Buffer.concat(parts), url, conversion };
    }
    first ??= res.headers;
    assert.ok(res.rawPayload.length <= 2 * 1024 * 1024);
    parts.push(res.rawPayload);
    if (res.headers["x-vokoma-part"] === `${parts.length - 1}/end`) break;
  }
  assert.equal((await get(url("close"))).statusCode, 204);
  const body = Buffer.concat(parts);
  assert.equal(body.subarray(-8).toString(), "freeVOKE");
  return { failure: undefined, first, body, url, conversion };
}
type Transfer = Awaited<ReturnType<typeof transfer>>;

type Packet = { hash: string; time: number; key: boolean; end: number };
function packets(file: string, stream: number): Packet[] {
  const text = execFileSync(
    "ffprobe",
    [
      ...["-v", "error", "-of", "json", "-select_streams", String(stream)],
      ...["-show_packets", "-show_data_hash", "md5"],
      ...["-show_entries"],
      ...["packet=pts_time,duration_time,flags,data_hash", file],
    ],
    { maxBuffer: 1e8 },
  ).toString();
  return JSON.parse(text).packets.map((p: Record<string, string>) => ({
    hash: p.data_hash!,
    time: Number(p.pts_time),
    end: Number(p.pts_time) + Number(p.duration_time ?? 0),
    key: p.flags!.startsWith("K"),
  }));
}
async function output({ body }: Transfer) {
  const file = path.join(scratch, "out.mp4");
  await writeFile(file, body);
  return { file, video: packets(file, 0), audio: packets(file, 1) };
}

/** Where the beeps start, in the timestamps of the file, after `from`. */
function beeps(file: string, from: number) {
  const pcm = execFileSync(
    "ffmpeg",
    [
      ...["-v", "error", "-copyts", "-i", file, "-map", "0:a:0"],
      ...["-af", "aresample=8000:async=1:first_pts=0"],
      ...["-ac", "1", "-f", "f32le", "-"],
    ],
    { maxBuffer: 1e8 },
  );
  const samples = new Float32Array(
    pcm.buffer.slice(pcm.byteOffset, pcm.byteOffset + pcm.length),
  );
  const starts: number[] = [];
  let quiet = 1000;
  samples.forEach((value, i) => {
    if (Math.abs(value) > 0.3) {
      if (quiet > 400 && i / 8000 > from) starts.push(i / 8000);
      quiet = 0;
    } else quiet++;
  });
  return starts;
}
const near = (actual: number, expected: number, by: number, text = "") =>
  assert.ok(
    Math.abs(actual - expected) <= by,
    `${text} ${actual} is not ${expected}`,
  );

test("copies the picture unchanged from a keyframe at or before the start", async () => {
  for (const [name, startsMs] of [
    ["aac.mkv", [0, 10000, 10010, 10011, 33300, 89000]],
    ["single.mp4", [0, 10010, 33300, 89000]],
    ["flac.mkv", [0, 33300]],
    ["opus.mkv", [0, 33300]],
    ["anime.mkv", [210, 33300]],
    ["early-aac.mkv", [300, 33300]],
    ["early-opus.mkv", [300, 33300]],
    ["ac3.mkv", [0, 10010, 33300, 89000]],
    ["dts.mkv", [0, 33300]],
  ] as const) {
    const all = packets(at(name), 0);
    for (const ms of startsMs) {
      const context = `${name} at ${ms}`;
      const result = await transfer(name, ms);
      assert.equal(result.failure, undefined, context);
      const { containerStartMs, mediaOffsetMs, audioTracks } =
        result.conversion;
      const { video, audio } = await output(result);
      const origin = Number(result.first!["x-vokoma-origin-ms"]);
      assert.equal(origin, containerStartMs + mediaOffsetMs);
      assert.ok(origin >= 0);
      const target = (origin + ms) / 1000;
      assert.ok(video[0]!.key, context);
      near(
        video[0]!.time * 1000 - origin,
        Number(result.first!["x-vokoma-first-ms"]),
        1,
        context,
      );
      assert.ok(video[0]!.time <= target + 0.04, context);
      assert.ok(audio[0]!.time <= target + 0.04, context);
      // From there to the end of the file, on the same clock.
      const rest = all.slice(-video.length);
      assert.deepEqual(
        video.map((p) => p.hash),
        rest.map((p) => p.hash),
        context,
      );
      for (const [i, p] of video.entries())
        near(p.time, rest[i]!.time + mediaOffsetMs / 1000, 0.0015, context);
      if (audioTracks[0].copy) {
        const sound = packets(at(name), audioTracks[0].index);
        assert.deepEqual(
          audio.map((p) => p.hash),
          sound.slice(-audio.length).map((p) => p.hash),
          context,
        );
      }
    }
  }
});

test("names the exact codecs", async () => {
  for (const [name, codecs] of [
    ["aac.mkv", /^avc1\.64000c, mp4a\.40\.2$/],
    ["anime.mkv", /^hvc1\.2\.4\.L60(\.[0-9a-f]{1,2})+, mp4a\.40\.2$/],
    ["flac.mkv", /, flac$/],
    ["opus.mkv", /, opus$/],
    ["archive.mkv", /^av01\.0\.00M\.08, mp4a\.40\.2$/],
  ] as const) {
    const { first, conversion } = await transfer(name, 1000);
    assert.match(String(first!["x-vokoma-codecs"]), codecs);
    assert.ok(
      String(first!["x-vokoma-codecs"]).startsWith(
        conversion.videoCodec.slice(0, 9),
      ),
    );
  }
});

test("converted audio has sound or silence under every picture, on time", async () => {
  for (const [name, startsMs, silent] of [
    // From, to, and where nothing is to be heard.
    [
      "holes-ac3.mkv",
      [0, 19000, 25000, 33000, 50000, 80000],
      [20.5, 32.5, 45.5, 75.5],
    ],
    ["holes-aac.mkv", [25000, 60000], [20.5, 32.5, 45.5, 75.5]],
    ["late-ac3.mkv", [0, 1000, 5000], [0, 1.8]],
    ["late-aac.mkv", [0], [0, 1.8]],
    ["short-ac3.mkv", [0, 65000, 82000], [70, 91]],
    // Its first sound comes within 20 ms after a mark of silence.
    ["ac3.mkv", [60067], []],
    ["quiet-hole.mkv", [0, 35000, 60000, 100000, 165000], [20.5, 170.5]],
    ["quiet-end.mkv", [0, 45000, 100000], [20.5, 201]],
  ] as const)
    for (const ms of startsMs) {
      const context = `${name} at ${ms}`;
      const result = await transfer(name, ms, "aac");
      assert.equal(result.failure, undefined, context);
      const { file, video, audio } = await output(result);
      assert.ok(audio[0]!.time <= ms / 1000, context);
      // ffprobe 6 gives the priming packet no duration.
      for (const [i, p] of audio.entries())
        if (i > 1) near(p.time, audio[i - 1]!.end, 0.002, context);
      assert.ok(audio.at(-1)!.end >= video.at(-1)!.time, context);
      const start = Math.ceil(video[0]!.time);
      const expected = [];
      const seconds = name.startsWith("quiet") ? 200 : 90;
      for (let t = start; t < seconds; t++) {
        let audible = true;
        for (let i = 0; i < silent.length; i += 2)
          if (t >= silent[i]! && t < silent[i + 1]!) audible = false;
        if (audible) expected.push(t);
      }
      // Older ffmpeg versions put the start of some files a little before 0.
      // Then the picture and the sound both move by this much.
      const offset = result.conversion.mediaOffsetMs / 1000;
      // A beep can be cut in two where the sound begins.
      const heard = beeps(file, start - 0.02);
      assert.equal(heard.length, expected.length, `${context}: ${heard}`);
      for (const [i, t] of heard.entries())
        near(t, expected[i]! + offset, 0.005, context);
    }
});

test("copied audio never hides a hole", async () => {
  assert.equal(
    (await transfer("late-aac.mkv", 0, "copy")).failure,
    "unsupported_remux",
  );
  for (const [name, ms, end] of [
    ["holes-aac.mkv", 0, 20.5],
    ["holes-aac.mkv", 25000, 25],
    ["holes-aac.mkv", 33000, 45.5],
    ["holes-aac.mkv", 60000, 60],
  ] as const) {
    const context = `${name} at ${ms}`;
    const result = await transfer(name, ms, "copy");
    assert.equal(result.failure, "audio_gap", context);
    assert.equal((await get(result.url(1))).statusCode, 410);
    assert.ok(!result.body.includes("freeVOKE"));
    if (!result.body.length) continue;
    const { audio } = await output(result);
    assert.ok(audio.at(-1)!.end < end + 0.1, context);
  }
  assert.equal((await transfer("holes-aac.mkv", 80000)).failure, undefined);
});

test("copied audio may end before the picture", async () => {
  for (const [name, startsMs, end] of [
    ["end-0.5.mkv", [0, 89000], 89.5],
    ["end-5.mkv", [0, 70000, 87000], 85],
    ["short-aac.mkv", [0, 82000], 70],
  ] as const)
    for (const ms of startsMs) {
      const context = `${name} at ${ms}`;
      const result = await transfer(name, ms, "copy");
      assert.equal(result.failure, undefined, context);
      const { video, audio } = await output(result);
      near(audio.at(-1)!.end, end, 0.05, context);
      near(video.at(-1)!.time, 89.96, 0.05, context);
      assert.equal(
        video.at(-1)!.hash,
        packets(at(name), 0).at(-1)!.hash,
        context,
      );
    }
  const limit = silentEnd.bytes;
  try {
    silentEnd.bytes = 1000;
    const result = await transfer("short-aac.mkv", 0, "copy");
    assert.equal(result.failure, "audio_gap");
  } finally {
    silentEnd.bytes = limit;
  }
});

/** The most memory that ffmpeg took so far during [work], in MiB. */
async function memory(work: () => Promise<unknown>) {
  let peak = 0;
  const look = async () => {
    const list = `/proc/self/task/${process.pid}/children`;
    for (const pid of (await readFile(list, "utf8")).split(" ").filter(Boolean))
      try {
        const status = await readFile(`/proc/${pid}/status`, "utf8");
        const kib = /^VmHWM:\s+(\d+)/m.exec(status)?.[1];
        peak = Math.max(peak, Number(kib ?? 0) / 1024);
      } catch {
        // It has ended.
      }
  };
  const timer = setInterval(() => void look(), 10);
  try {
    await work();
    await look();
  } finally {
    clearInterval(timer);
  }
  return peak;
}

test("ffmpeg keeps no more in memory where the sound is missing", async (t) => {
  for (const [name, ms, mode] of [
    ["quiet-large.mkv", 0, "aac"],
    ["quiet-large.mkv", 25000, "aac"],
    ["quiet-large.mkv", 25000, "copy"],
    ["quiet-hour.mkv", 0, "aac"],
    ["quiet-hour.mkv", 1800000, "aac"],
  ] as const) {
    const context = `${name} at ${ms}, ${mode}`;
    const peak = await memory(async () => {
      const result = await transfer(name, ms, mode);
      assert.equal(
        result.failure,
        mode === "copy" ? "audio_gap" : undefined,
        context,
      );
    });
    t.diagnostic(`${context}: ${Math.round(peak)} MiB`);
    // It takes up to 95 MiB with sound everywhere. The pictures without sound
    // are 200 MiB, and an hour of silence is 1300 MiB.
    assert.ok(peak > 10 && peak < 160, `${context}: ${peak} MiB`);
  }
});

test("only a recording reports a gap in the picture", async () => {
  const still = await transfer("still.mkv", 0);
  assert.equal(still.failure, undefined);
  assert.ok(!still.body.includes("freeVOK1"));
  for (const ms of [0, 36000]) {
    const { failure, body } = await transfer("archive.mkv", ms);
    assert.equal(failure, undefined);
    const text = body.toString("latin1");
    const [gap] = JSON.parse(/freeVOK1(\[.*?\])/.exec(text)![1]!);
    near(gap.startMs, 30000, 60);
    near(gap.endMs, 42000, 60);
  }
});

test("releases every producer, and tells failures apart", async () => {
  const children = async () =>
    (await readFile(`/proc/self/task/${process.pid}/children`, "utf8")).trim();
  const idle = await children();
  const cut = await transfer("cut.mkv", 0);
  assert.notEqual(cut.failure, undefined);
  assert.ok(!cut.body.includes("freeVOKE"));
  assert.equal((await transfer("edited.mp4", 0)).failure, "unsafe_start");
  assert.equal((await transfer("edited.mp4", 33300)).failure, undefined);
  assert.equal(await children(), idle);

  // Large enough to block after the first part.
  const { conversion } = await metadata("dts.mkv");
  const base = `/api/files/${files.get("dts.mkv")}/remux?startMs=p0&revision=${conversion.revision}`;
  const track = conversion.audioTracks[0].index;
  const url = (id: string, part: number | "close", mode = "aac") =>
    `${base}&convert=copy.${track}.${mode}&part=${id}.${part}`;
  const id = randomUUID();
  const first = await get(url(id, 0));
  assert.equal(first.statusCode, 200);
  assert.deepEqual((await get(url(id, 0))).rawPayload, first.rawPayload);
  // The audio belongs to the transfer.
  assert.equal((await get(url(id, 1, "copy"))).statusCode, 409);
  assert.equal((await get(url(id, "close"))).statusCode, 204);
  assert.equal(await children(), idle);

  for (const [query, status, code] of [
    [`convert=copy.99.aac&part=${id}.0`, 422, "unsupported_remux"],
    [`convert=copy.0.aac&part=${id}.0`, 422, "unsupported_remux"],
    [`convert=copy.${track}.copy&part=${id}.0`, 422, "unsupported_remux"],
    [`convert=copy.${track}.mp3&part=${id}.0`, 400, undefined],
    [`convert=copy.${track}.aac`, 400, undefined],
  ] as const) {
    const res = await get(`${base}&${query}`);
    assert.equal(res.statusCode, status, query);
    if (code) assert.equal(res.json().error.code, code);
  }

  const replaced = randomUUID();
  assert.equal((await get(url(replaced, 0))).statusCode, 200);
  await rename(at("dts.mkv"), at("dts.mkv") + ".old");
  await copyFile(at("dts.mkv") + ".old", at("dts.mkv"));
  assert.equal((await get(url(replaced, 1))).statusCode, 409);
  await rename(at("dts.mkv") + ".old", at("dts.mkv"));
  assert.equal(await children(), idle);
});

test("offers only settled local files that can be copied", async () => {
  for (const name of ["high10.mkv", "vp9.mkv"]) {
    const m = await metadata(name);
    assert.equal(m.conversion, undefined);
    assert.ok(m.audioTracks.length);
  }
  await utimes(at("aac.mkv"), new Date(), new Date());
  const m = await metadata("aac.mkv");
  assert.equal(m.conversion, undefined);
  await utimes(at("aac.mkv"), 1000, 1000);
  const { conversion, ...rest } = await metadata("aac.mkv");
  // ffprobe 6 counts the priming of the sound.
  near(conversion.firstPictureMs, 0, 25);
  assert.equal(rest.copySource, undefined);
  // Without the question, nothing is added and nothing else changes.
  const plain = await get(`/api/files/${files.get("aac.mkv")}`);
  assert.deepEqual(plain.json(), rest);

  const away = `/api/files/${files.get("away.mkv")}`;
  const before = await stat(path.join(scratch, "drive"));
  assert.equal((await get(away + "?conversion=1")).statusCode, 404);
  assert.equal((await get(away)).statusCode, 503);
  assert.equal(
    (await stat(path.join(scratch, "drive"))).atimeMs,
    before.atimeMs,
  );
  const revision = createHash("sha256").update("x").digest("hex");
  const remux = await get(
    `${away}/remux?startMs=p0&revision=${revision}&convert=copy.1.aac&part=${randomUUID()}.0`,
  );
  assert.equal(remux.statusCode, 404);
});

test("changes nothing while it is off", async () => {
  const on = (await get("/api/roots")).json();
  assert.equal(on.conversion, true);
  assert.deepEqual((await get("/api/roots", off)).json(), { roots: on.roots });
  const listing = (await get("/api/roots/anime/entries", off)).json();
  const id = listing.entries.find(
    (e: { name: string }) => e.name === "ac3.mkv",
  ).fileId;
  const plain = (await get(`/api/files/${id}`, off)).json();
  const asked = (await get(`/api/files/${id}?conversion=1`, off)).json();
  assert.deepEqual(asked, plain);
  assert.equal(plain.conversion, undefined);
  assert.equal(plain.copySource, undefined);
  const { conversion } = await metadata("ac3.mkv");
  const remux = await get(
    `/api/files/${id}/remux?startMs=p0&revision=${conversion.revision}&convert=copy.1.aac&part=${randomUUID()}.0`,
    off,
  );
  assert.notEqual(remux.statusCode, 200);
});
