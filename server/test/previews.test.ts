import { after, afterEach, before, beforeEach, test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import {
  copyFile,
  mkdir,
  mkdtemp,
  readdir,
  rename,
  stat,
  readFile,
  rm,
  utimes,
  writeFile,
} from "node:fs/promises";
import { setTimeout as sleep } from "node:timers/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import argon2 from "argon2";
import { buildApp } from "../src/app.js";
import { configSchema, type Config } from "../src/config.js";
import { openDatabase } from "../src/db.js";
import {
  jpegOffsets,
  loudness,
  patience,
  type Encoder,
} from "../src/media/ffmpeg.js";
import type { PreviewsStatus } from "../src/schemas.js";

let scratch: string, clips: string, root: string, config: Config;
let app: Awaited<ReturnType<typeof buildApp>>;
let passwordHash: string;

const ffmpeg = (...args: string[]) =>
  execFileSync("ffmpeg", ["-v", "error", ...args], { maxBuffer: 1e9 });
/** A clip whose brightness tells the time: 2 more every second. */
function clip(
  name: string,
  { from = 0, seconds = 30, size = "64x36", rate = 10 },
  ...more: string[]
) {
  const light = `nullsrc=size=${size}:rate=${rate},geq=lum='20+2*floor(T+${from})':cb=128:cr=128`;
  ffmpeg(
    ...["-f", "lavfi", "-i", light, "-f", "lavfi", "-i", "sine=frequency=440"],
    ...["-t", String(seconds), "-c:v", "libx264", "-preset", "ultrafast"],
    ...["-threads", "1", "-g", String(rate * 2), "-pix_fmt", "yuv420p"],
    ...["-c:a", "aac", ...more, path.join(clips, name)],
  );
}
const join = async (name: string, ...parts: string[]) =>
  writeFile(
    path.join(clips, name),
    Buffer.concat(
      await Promise.all(parts.map((p) => readFile(path.join(clips, p)))),
    ),
  );
before(async () => {
  scratch = await mkdtemp(path.join(tmpdir(), "vokoma-previews-"));
  clips = path.join(scratch, "clips");
  await mkdir(clips);
  clip("start.ts", {}, "-output_ts_offset", "62");
  clip("later.ts", { from: 62, seconds: 20 }, "-output_ts_offset", "124");
  clip("large.ts", { from: 30, size: "96x54" }, "-output_ts_offset", "92");
  // 32 s are missing from its time stamps.
  await join("gap.ts", "start.ts", "later.ts");
  // The picture size changes.
  await join("size.ts", "start.ts", "large.ts");
  // Pictures that refer across keyframes: usual in HEVC, not in H.264.
  clip(
    "hevc.mkv",
    {},
    ...["-c:v", "libx265", "-x265-params"],
    "open-gop=1:pools=none:frame-threads=1:log-level=error",
  );
  clip(
    "open.mkv",
    { seconds: 80 },
    ...["-x264-params", "open-gop=1:bframes=2:scenecut=0"],
  );
  ffmpeg(
    ...["-f", "lavfi", "-i", "sine=frequency=1000:duration=8"],
    ...["-f", "lavfi", "-i", "anullsrc=duration=8"],
    ...[
      "-filter_complex",
      "[0]asplit[a][b];[a]volume=0dB[a];[b]volume=-9dB[b]",
    ],
    ...["-map", "[a]", "-map", "[b]", "-map", "1", "-c:a", "flac"],
    path.join(clips, "tracks.mkv"),
  );
  passwordHash = await argon2.hash("test-password", { type: argon2.argon2id });
});
after(() => rm(scratch, { recursive: true, force: true }));

beforeEach(async () => {
  const dir = await mkdtemp(path.join(scratch, "case-"));
  root = path.join(dir, "media");
  await mkdir(root);
  config = configSchema.parse({
    dataDirectory: path.join(dir, "data"),
    account: { username: "placeholder", passwordHash },
    tokenSecret: "test-secret-only-for-generated-fixtures",
    copies: { minFreeGB: 0, device: path.join(dir, "no-device") },
    previews: { minFreeGB: 0 },
    roots: [{ id: "s", name: "Streams", kind: "stream", path: root }],
  });
});
afterEach(() => app.close());

/** Puts a clip into the library, as if recorded an hour ago. */
async function record(name: string, as = name, age = 3600) {
  const file = path.join(root, as);
  await copyFile(path.join(clips, name), file);
  const time = Date.now() / 1000 - age;
  await utimes(file, time, time);
}
const start = async (encoder?: Encoder) => {
  app = await buildApp(config, { logger: true, ...(encoder && { encoder }) });
};
async function device() {
  const login = await app.inject({
    method: "POST",
    url: "/api/auth/login",
    payload: {
      username: "placeholder",
      password: "test-password",
      deviceName: "test",
      platform: "test",
    },
  });
  const headers: Record<string, string> = {
    authorization: `Bearer ${login.json().accessToken}`,
  };
  const send = (method: "GET" | "POST", url: string, range?: string) =>
    app.inject({
      method,
      url,
      headers: { ...headers, ...(range && { range }) },
    });
  const file = async (name: string) => {
    const list = await send("GET", "/api/roots/s/entries");
    return (list.json().entries as { name: string; fileId: string }[]).find(
      (e) => e.name === name,
    )!.fileId;
  };
  const ask = async (name: string) => {
    const answer = await send(
      "POST",
      `/api/files/${await file(name)}/previews`,
    );
    assert.equal(answer.statusCode, 200, answer.body);
    return answer.json() as PreviewsStatus;
  };
  return {
    send,
    file,
    ask,
    async until(name: string, state: PreviewsStatus["state"] = "ready") {
      for (let i = 0; i < 400; i++) {
        const now = await ask(name);
        if (now.state === state) return now;
        await sleep(50);
      }
      throw new Error(`Still ${JSON.stringify(await ask(name))}`);
    },
    /** The second of the clip that each image shows. */
    async times({ previewId, images }: PreviewsStatus) {
      const { offsets, sizeBytes, count, columns, width, height } = images!;
      const shown: number[] = [];
      for (const [i, from] of offsets.entries()) {
        const to = (offsets[i + 1] ?? sizeBytes) - 1;
        const part = await send(
          "GET",
          `/api/previews/${previewId}/content`,
          `bytes=${from}-${to}`,
        );
        assert.equal(part.statusCode, 206);
        const jpeg = path.join(scratch, "sheet.jpg");
        await writeFile(jpeg, part.rawPayload);
        const gray = ffmpeg(
          ...["-i", jpeg, "-pix_fmt", "yuvj444p", "-f", "rawvideo", "-"],
        );
        const line = width * columns;
        for (let n = 0; n < images!.columns * images!.rows; n++) {
          const x = (n % columns) * width + width / 2;
          const y = Math.floor(n / columns) * height + height / 2;
          // JPEG uses the full range, the clip the narrow one.
          const light = (gray[y * line + x]! * 219) / 255 + 16;
          shown.push((light - 20) / 2);
        }
      }
      return shown.slice(0, count);
    },
  };
}
const stored = () => readdir(path.join(config.dataDirectory, "previews"));
/** Changes the database like time would. */
function edit(sql: string) {
  const db = openDatabase(path.join(config.dataDirectory, "vokoma.sqlite"));
  db.exec(sql);
  db.close();
}
/** Every image must show a time from its own interval. */
function matches(times: number[], interval: number, except: number[] = []) {
  for (const [n, time] of times.entries())
    if (!except.includes(n))
      assert.ok(
        time > n * interval - 1 && time < (n + 1) * interval + 1,
        `image ${n} shows ${time.toFixed(1)} s`,
      );
}

test("images share the time line of the app, also after a break", async () => {
  await record("gap.ts", "-i odd name.ts");
  await record("size.ts");
  await start();
  const phone = await device();
  const first = await phone.ask("-i odd name.ts");
  assert.equal(first.state, "queued");
  assert.equal(first.images, null);
  const gap = await phone.until("-i odd name.ts");
  assert.equal(gap.previewId, first.previewId);
  assert.equal(gap.images!.intervalMs, 10_000);
  assert.equal(gap.images!.count, 9);
  const times = await phone.times(gap);
  // Nothing was recorded from 30 to 62 s: the last picture stays.
  matches(times, 10, [3, 4, 5]);
  for (const n of [3, 4, 5]) assert.ok(Math.abs(times[n]! - 28) < 2);
  assert.equal(gap.loudness!.length, 1);

  const size = await phone.until("size.ts");
  assert.equal(size.images!.count, 6);
  matches(await phone.times(size), 10);
  assert.equal((await stored()).length, 2);
});

test("other videos have an image every 5 s", async () => {
  config.roots[0]!.kind = "anime";
  await record("hevc.mkv");
  await record("open.mkv");
  await start();
  const phone = await device();
  const hevc = await phone.until("hevc.mkv");
  assert.equal(hevc.images!.count, 6);
  matches(await phone.times(hevc), 5);
  const open = await phone.until("open.mkv");
  // Older versions of ffmpeg repeat the last picture once more.
  assert.ok([16, 17].includes(open.images!.count));
  matches(await phone.times(open), 5);
  await app.close();

  // In recordings only keyframes are decoded, which does not work for this one.
  config.roots[0]!.kind = "stream";
  await rm(config.dataDirectory, { recursive: true });
  await start();
  const other = await (await device()).until("open.mkv");
  assert.equal(other.images, null);
  assert.equal(other.loudness!.length, 1);
});

test("every audio track has its loudness", async () => {
  await record("tracks.mkv");
  await start();
  const phone = await device();
  const ready = await phone.until("tracks.mkv");
  const { images, loudness } = ready;
  assert.deepEqual(ready.silenceByTrack, [
    [],
    [],
    [{ startMs: 0, endMs: 8000 }],
  ]);
  assert.equal(images, null);
  assert.equal(loudness!.length, 3);
  assert.ok(Math.abs(loudness![0]! - loudness![1]! - 9) < 0.3);
  assert.equal(loudness![2], null);
  assert.deepEqual(await stored(), []);
  // Known also after a restart.
  await app.close();
  await start();
  assert.deepEqual(await phone.ask("tracks.mkv"), ready);
  // A preview saved before silence detection stays ready with the same ID.
  edit("UPDATE preview SET result=json_remove(result, '$.silenceByTrack')");
  const legacy = await phone.ask("tracks.mkv");
  assert.equal(legacy.previewId, ready.previewId);
  assert.equal(legacy.state, "ready");
  assert.deepEqual(legacy.loudness, loudness);
  assert.ok(!("silenceByTrack" in legacy));
});

test("a changed file and lost images are read again, a failure is not", async () => {
  await record("start.ts");
  await writeFile(path.join(root, "bad.ts"), "");
  await start();
  const phone = await device();
  const { previewId } = await phone.until("start.ts");
  await rm(path.join(config.dataDirectory, "previews", `${previewId}.jpgs`));
  const url = `/api/previews/${previewId}/content`;
  assert.equal((await phone.send("GET", url)).statusCode, 404);
  const again = await phone.until("start.ts");
  assert.notEqual(again.previewId, previewId);
  await record("later.ts", "start.ts");
  const changed = await phone.until("start.ts");
  assert.notEqual(changed.previewId, again.previewId);
  assert.equal((await stored()).length, 1);
  await app.close();

  await fakeFfmpeg("exit 1");
  await start();
  await record("large.ts", "start.ts");
  const failed = await phone.until("start.ts", "failed");
  await restoreFfmpeg();
  assert.equal((await phone.ask("start.ts")).previewId, failed.previewId);
  await app.close();
  await start();
  assert.equal((await phone.ask("start.ts")).state, "failed");
  edit(`UPDATE job SET finished_at=finished_at-${8 * 86400_000}`);
  await phone.until("start.ts");
  // The file is gone: nothing to keep, and no 500.
  const id = await phone.file("start.ts");
  await rm(path.join(root, "start.ts"));
  const gone = await phone.send("POST", `/api/files/${id}/previews`);
  assert.equal(gone.statusCode, 404);
});

test("a recording is left alone until it is finished; space is limited", async () => {
  await record("start.ts", "new.ts", 10);
  await record("start.ts", "1.ts");
  await record("start.ts", "2.ts");
  await start();
  const phone = await device();
  await phone.ask("new.ts");
  const first = await phone.until("1.ts");
  assert.equal((await phone.ask("new.ts")).state, "queued");
  await app.close();
  config.previews.maxTotalGB = (first.images!.sizeBytes * 1.5) / 1e9;
  await start();
  const second = await phone.until("2.ts");
  assert.deepEqual(await stored(), [`${second.previewId}.jpgs`]);
  assert.notEqual((await phone.ask("1.ts")).state, "ready");
});

test("previews do not wait for a smaller copy", async () => {
  await record("start.ts", "1.ts");
  await record("start.ts", "2.ts");
  // As slow as playback, so it takes 30 s.
  await start({
    device: null,
    init: [],
    input: ["-readrate", "1"],
    output: ["-c:v", "libx264", "-preset", "ultrafast"],
  });
  const phone = await device();
  const { copyId } = (
    await phone.send("POST", `/api/files/${await phone.file("1.ts")}/copy`)
  ).json();
  const copy = async () =>
    (await phone.send("GET", `/api/copies/${copyId}`)).json().state;
  while ((await copy()) !== "running") await sleep(20);
  await phone.until("2.ts");
  assert.equal(await copy(), "running");
});

const realPath = process.env.PATH;
const restoreFfmpeg = () => (process.env.PATH = realPath);
/** Replaces the ffmpeg that makes previews. */
async function fakeFfmpeg(script: string) {
  const bin = path.join(path.dirname(root), "bin");
  await mkdir(bin);
  await writeFile(
    path.join(bin, "ffmpeg"),
    `#!/bin/sh\ncase "$*" in *skip_frame*) ${script};; esac\nPATH=\${PATH#*:} exec ffmpeg "$@"\n`,
    { mode: 0o755 },
  );
  process.env.PATH = `${bin}:${realPath}`;
}

test("an ffmpeg that hangs stops previews, not the server", async (t) => {
  await record("start.ts", "1.ts");
  await record("start.ts", "2.ts");
  const before = { ...patience };
  t.after(() => {
    restoreFfmpeg();
    Object.assign(patience, before);
  });
  patience.stalled = 500;
  // One that can be ended is a failure of its file only.
  await fakeFfmpeg(`mkdir "${root}/../once" 2>/dev/null && exec sleep 60`);
  await start();
  const phone = await device();
  await phone.until("1.ts", "failed");
  await phone.until("2.ts");
  await app.close();

  // Like a process that cannot be killed: its child keeps the pipes open.
  patience.killed = 200;
  await rm(path.join(path.dirname(root), "bin"), { recursive: true });
  await fakeFfmpeg("sleep 3 & wait");
  await record("later.ts", "1.ts");
  await record("later.ts", "2.ts");
  await start();
  await phone.until("1.ts", "failed");
  assert.equal((await phone.ask("2.ts")).state, "queued");
  await sleep(100);
  assert.equal((await phone.ask("2.ts")).state, "queued");
  await app.close();

  await rm(path.join(config.dataDirectory, "previews"), { recursive: true });
  await writeFile(path.join(config.dataDirectory, "previews"), "");
  await start();
  assert.equal((await phone.ask("2.ts")).state, "queued");
});

test("reading ffmpeg's report", () => {
  const part = (lufs: string) =>
    `[ebur128@track1 @ 0x5a] Summary:\n\n  Integrated loudness:\n    I:         ${lufs} LUFS\n`;
  assert.equal(loudness(part("-23.4") + part("-19.0"), 1), -19);
  assert.equal(loudness(part("-70.0"), 1), null);
  assert.equal(loudness(part("-23.4"), 0), null);
  const jpeg = [0xff, 0xd8, 1, 0xff, 0xd9];
  assert.deepEqual(jpegOffsets(Buffer.from([...jpeg, ...jpeg])), [0, 5]);
  assert.deepEqual(jpegOffsets(Buffer.alloc(0)), []);
});

test("overflow keeps matching previews and offers no new scans", async () => {
  const mountPath = path.join(scratch, "remote"),
    inventoryFile = path.join(scratch, "inventory");
  await mkdir(mountPath);
  config.roots[0]!.overflow = { mountPath, inventoryFile };
  await record("start.ts");
  const name = "start.ts";
  const file = path.join(root, name);
  const remote = path.join(mountPath, name);
  const { size, mtimeNs } = await stat(file, { bigint: true });
  const recording = {
    original_path: file,
    relative_path: name,
    drive_path: name,
    size_bytes: Number(size),
    sha256: "a".repeat(64),
    mtime_ns: String(mtimeNs),
  };
  await writeFile(
    inventoryFile,
    JSON.stringify({ version: 1, recordings: [recording] }),
  );
  await start({
    device: null,
    init: [],
    input: [],
    output: ["-c:v", "libx264"],
  });
  const phone = await device();
  const id = await phone.file(name);
  const url = "/api/files/" + id;
  assert.ok((await phone.send("GET", url)).json().smallerCopyBytes);
  const ready = await phone.until(name);
  await rename(file, remote);
  await utimes(remote, new Date(), new Date());
  await rename(root, root + ".offline");
  const list = (await phone.send("GET", "/api/roots/s/entries")).json().entries;
  assert.equal(list.length, 1);
  assert.equal(list[0].smallerCopyBytes, undefined);
  await rename(remote, remote + ".offline");
  const cached = await phone.send("GET", url);
  assert.equal(cached.statusCode, 200);
  assert.equal(cached.json().smallerCopyBytes, null);
  assert.equal(cached.json().video.codec, "h264");
  assert.equal((await phone.send("POST", url + "/copy")).statusCode, 409);
  assert.deepEqual(await phone.ask(name), ready);
  // Simulate an existing smaller copy without running a second encoder.
  await writeFile(
    path.join(config.dataDirectory, "copies", "cached.mkv"),
    "copy",
  );
  edit(`INSERT INTO job(id,kind,file_id,state,created_at,finished_at,source,size)
    VALUES('cached','copy','${id}','ready',${Date.now()},${Date.now()},'${size}:${mtimeNs}',4)`);
  assert.equal((await phone.send("POST", url + "/copy")).json().state, "ready");
  assert.equal(
    (await phone.send("GET", "/api/copies/cached/content")).body,
    "copy",
  );
  await writeFile(
    inventoryFile,
    JSON.stringify({
      version: 1,
      recordings: [{ ...recording, mtime_ns: "1700000000000000000" }],
    }),
  );
  assert.equal((await phone.send("POST", url + "/previews")).statusCode, 409);
  const db = openDatabase(path.join(config.dataDirectory, "vokoma.sqlite"));
  try {
    assert.equal(
      db
        .prepare(
          "SELECT count(*) AS n FROM job WHERE state IN ('queued','running')",
        )
        .get()!.n,
      0,
    );
  } finally {
    db.close();
  }
});

test("jobs queued before overflow cannot start remote scans after restart", async () => {
  await record("start.ts", "queued.ts", 10);
  const encoder = {
    device: null,
    init: [],
    input: [],
    output: ["-c:v", "libx264"],
  };
  await start(encoder);
  const phone = await device();
  const id = await phone.file("queued.ts");
  const copy = (await phone.send("POST", "/api/files/" + id + "/copy")).json();
  assert.equal(copy.state, "queued");
  assert.equal((await phone.ask("queued.ts")).state, "queued");
  await app.close();
  const mountPath = path.join(scratch, "queued"),
    inventoryFile = path.join(scratch, "queued.json");
  await mkdir(mountPath);
  const file = path.join(root, "queued.ts");
  const { size } = await stat(file);
  await rename(file, path.join(mountPath, "queued.ts"));
  config.roots[0]!.overflow = { mountPath, inventoryFile };
  await writeFile(
    inventoryFile,
    JSON.stringify({
      version: 1,
      recordings: [
        {
          original_path: file,
          relative_path: "queued.ts",
          drive_path: "queued.ts",
          size_bytes: size,
          sha256: "c".repeat(64),
          mtime_ns: "1700000000000000000",
        },
      ],
    }),
  );
  await start(encoder);
  const db = openDatabase(path.join(config.dataDirectory, "vokoma.sqlite"));
  try {
    const jobs = db.prepare("SELECT kind,state FROM job");
    for (
      let i = 0;
      i < 100 && jobs.all().some((job) => job.state === "queued");
      i++
    )
      await sleep(20);
    assert.deepEqual(
      jobs.all().map((job) => [job.kind, job.state]),
      [["copy", "failed"]],
    );
  } finally {
    db.close();
  }
});
