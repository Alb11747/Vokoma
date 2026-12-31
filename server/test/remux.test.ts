import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { get as httpGet, type IncomingMessage } from "node:http";
import { buffer } from "node:stream/consumers";
import { randomUUID } from "node:crypto";
import {
  mkdir,
  mkdtemp,
  rm,
  stat,
  utimes,
  writeFile,
  rename,
  readFile,
} from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { setTimeout as sleep } from "node:timers/promises";
import { test } from "node:test";
import argon2 from "argon2";
import { openDatabase } from "../src/db.js";
import {
  webConfig,
  proxy,
  origin,
  Browser,
  TestKey,
} from "./passkey-fixture.js";
import { buildApp } from "../src/app.js";
import { configSchema } from "../src/config.js";
import { patience } from "../src/media/ffmpeg.js";
import {
  remuxArgs,
  readsOver,
  revision,
  startupBudget,
} from "../src/media/remux.js";
import { RemuxParts } from "../src/media/parts.js";
import Fastify from "fastify";
import { boxes } from "../src/media/fragment.js";
import { Readable } from "node:stream";

test("fragment reader handles split headers and streams large mdat", async () => {
  const payload = Buffer.alloc(2000000);
  payload.writeUInt32BE(payload.length);
  payload.write("mdat", 4);
  const parts = await Array.fromAsync(
    boxes(
      Readable.from([
        payload.subarray(0, 3),
        payload.subarray(3, 99),
        payload.subarray(99),
      ]),
    ),
  );
  assert.equal(parts[1]?.data.length, 91);
  assert.deepEqual(Buffer.concat(parts.map((b) => b.data)), payload);
  await assert.rejects(
    Array.fromAsync(boxes(Readable.from([payload.subarray(0, 99)]))),
    /Unsupported/,
  );
});

test("browser TS playback retains PTS, audio lead and gaps through local and overflow seeks", async (t) => {
  const scratch = await mkdtemp(path.join(tmpdir(), "remux-"));
  t.after(() => rm(scratch, { recursive: true, force: true }));
  const root = path.join(scratch, "media"),
    mount = path.join(scratch, "overflow"),
    inventoryFile = path.join(scratch, "inventory.json");
  await mkdir(root);
  await mkdir(mount);
  const name = "generated.ts",
    file = path.join(root, name);
  // Non-zero MPEG clock, audio lead, irregular GOPs, reordered pictures,
  // and a 12s picture gap at 30s with either continuous or interrupted audio.
  const generate = (paired: boolean) =>
    execFileSync("ffmpeg", [
      "-v",
      "error",
      "-f",
      "lavfi",
      "-i",
      "testsrc2=s=240x136:r=25:d=90",
      "-f",
      "lavfi",
      "-i",
      `sine=sample_rate=48000:duration=${paired ? 90 : 102}`,
      "-vf",
      "setpts=PTS+0.32/TB+12/TB*gte(T\\,30)",
      ...(paired ? ["-af", "asetpts=PTS+12/TB*gte(T\\,30)"] : []),
      "-fps_mode",
      "passthrough",
      "-c:v",
      "libx264",
      "-threads",
      "1",
      "-preset",
      "veryfast",
      "-b:v",
      "900k",
      "-g",
      "250",
      "-bf",
      "3",
      "-x264-params",
      "scenecut=0:open-gop=0:b-adapt=0",
      "-force_key_frames",
      "1.92,6.04,28.2,42.32,60.64,80.64,85.52",
      "-c:a",
      "aac",
      "-muxdelay",
      "0",
      "-output_ts_offset",
      "73",
      file,
    ]);
  generate(false);
  await utimes(file, 10, 10);
  const { size, mtimeNs } = await stat(file, { bigint: true });
  await writeFile(
    inventoryFile,
    JSON.stringify({
      version: 1,
      recordings: [
        {
          original_path: file,
          relative_path: name,
          drive_path: name,
          size_bytes: Number(size),
          mtime_ns: String(mtimeNs),
          sha256: "a".repeat(64),
        },
      ],
    }),
  );

  const password = randomUUID();
  const app = await buildApp(
    configSchema.parse({
      ...(await webConfig(scratch)),
      account: {
        username: "fixture",
        passwordHash: await argon2.hash(password),
      },
      tokenSecret: randomUUID(),
      dataDirectory: path.join(scratch, "data"),
      roots: [
        {
          id: "s",
          name: "Streams",
          kind: "stream",
          path: root,
          overflow: { mountPath: mount, inventoryFile },
        },
      ],
    }),
    { webRoot: root },
  );
  t.after(() => app.close());
  const db = openDatabase(path.join(scratch, "data", "vokoma.sqlite"));
  t.after(() => db.close());
  const browser = new Browser(app),
    key = new TestKey();
  await browser.register(db, key);
  assert.equal((await browser.login(key, "confirm")).statusCode, 204);
  const headers = {
    ...proxy,
    cookie: "__Host-vokoma=" + browser.jar.get("__Host-vokoma"),
  };
  const list = await app.inject({ url: "/api/roots/s/entries", headers });
  const base = "/api/files/" + list.json().entries[0].fileId;
  let m = (await app.inject({ url: base, headers })).json();
  assert.equal(m.tsClock.originMs, 73320);
  assert.ok(m.remuxRevision);
  assert.equal(
    revision({ ...m, video: { ...m.video, pixelFormat: "yuv420p10le" } }, "x"),
    undefined,
  );
  assert.equal(revision({ ...m, audioTracks: [] }, "x"), undefined);
  const url = (ms: number) =>
    base + "/remux?startMs=" + ms + "&revision=" + m.remuxRevision;
  assert.equal(
    (await app.inject({ url: url(0), headers, method: "HEAD" })).statusCode,
    404,
  );
  assert.equal(
    (await app.inject({ url: base, headers: proxy })).statusCode,
    401,
  );
  assert.equal(
    (await app.inject({ url: url(0), headers: proxy })).statusCode,
    401,
  );
  const get = (ms: number) => app.inject({ url: url(ms), headers });
  assert.equal((await app.inject({ url: url(0) })).statusCode, 401);
  assert.equal((await get(-1)).statusCode, 400);
  assert.equal((await get(105000)).statusCode, 400);
  async function check(ms: number) {
    const res = await get(ms);
    assert.equal(
      res.statusCode,
      200,
      res.rawPayload.subarray(0, 200).toString(),
    );
    assert.equal(res.headers["x-vokoma-revision"], m.remuxRevision);
    assert.equal(res.headers["x-vokoma-completion"], "VOKE");
    assert.equal(res.rawPayload.subarray(-8).toString(), "freeVOKE");
    assert.ok(res.rawPayload.includes("freeVOK2"));
    assert.equal(Number(res.headers["x-vokoma-origin-ms"]), 73320);
    assert.match(
      String(res.headers["x-vokoma-codecs"]),
      /^avc1\.[0-9a-f]{6}, mp4a.40.2$/,
    );
    assert.ok(
      Math.abs(Number(res.headers["x-vokoma-duration-ms"]) - 102000) < 50,
    );
    const first = Number(res.headers["x-vokoma-first-ms"]);
    assert.ok(first <= ms && first >= ms - 30000);
    const out = path.join(scratch, "clip.mp4");
    await writeFile(out, res.rawPayload);
    const packets = JSON.parse(
      execFileSync(
        "ffprobe",
        [
          "-v",
          "error",
          "-show_packets",
          "-show_entries",
          "packet=stream_index,pts_time,flags",
          "-of",
          "json",
          out,
        ],
        { maxBuffer: 4000000 },
      ).toString(),
    ).packets as { stream_index: number; pts_time: string; flags: string }[];
    const video = packets.filter((p) => p.stream_index === 0);
    assert.ok(video[0]!.flags.startsWith("K"));
    assert.ok(Math.abs(Number(video[0]!.pts_time) * 1000 - 73320 - first) < 1);
    assert.ok(
      video.some(
        (p) =>
          Math.abs(
            Number(p.pts_time) * 1000 - 73320 - (ms === 36000 ? 42000 : ms),
          ) < 40,
      ),
    );
    if (!ms)
      assert.ok(
        Math.abs(
          Number(packets.find((p) => p.stream_index === 1)!.pts_time) -
            72.978667,
        ) < 0.001,
      );
    if (ms < 42000)
      assert.ok(
        res.rawPayload.includes('freeVOK1[{"startMs":30000,"endMs":42000}]'),
      );
    return res;
  }
  // Capture the complete Chrome set before replacing or moving the file.
  // Later checks deliberately exercise different revisions of these bytes.
  const wire = process.env.VOKOMA_REMUX_FIXTURES;
  if (wire) await mkdir(wire);
  async function capture(ms: number, label = String(ms)) {
    const res = await check(ms);
    if (!wire) return;
    const fields: Record<string, string> = {};
    for (const key of [
      "x-vokoma-revision",
      "x-vokoma-codecs",
      "x-vokoma-completion",
      "x-vokoma-origin-ms",
      "x-vokoma-first-ms",
      "x-vokoma-duration-ms",
    ]) {
      const value = res.headers[key];
      assert.ok(typeof value === "string" || typeof value === "number");
      fields[key] = String(value);
    }
    await writeFile(path.join(wire, label + ".mp4"), res.rawPayload);
    await writeFile(
      path.join(wire, label + ".json"),
      JSON.stringify({ headers: fields }),
    );
  }
  for (const ms of wire ? [0, 36000, 86600, 12700] : [0, 36000])
    await capture(ms);
  // Measure demuxer I/O for a distant seek, stopping at a short output window.
  const args = remuxArgs(m, 80000);
  args[args.indexOf("error")] = "verbose";
  args[args.indexOf("/proc/self/fd/3")] = file;
  args.splice(-1, 0, "-to", "157");
  const run = spawnSync("ffmpeg", args, { maxBuffer: 4000000 });
  assert.equal(run.status, 0);
  const read = Number(
    /Statistics: (\d+) bytes read/.exec(run.stderr.toString())?.[1],
  );
  assert.ok(read < Number(size) / 2, String(read));
  // A paused fetch must backpressure the encoder. Replacing a fetch must reap
  // the blocked child even when the browser has consumed only the headers.
  const address = await app.listen({ host: "127.0.0.1", port: 0 });
  const children = async () =>
    (await readFile(`/proc/self/task/${process.pid}/children`, "utf8")).trim();
  const before = await children();
  const partUrl = (id: string, index: number | string) =>
    url(0).replace("startMs=0", "startMs=p0") + "&part=" + id + "." + index;
  const part = (id: string, index: number | string) =>
    app.inject({ url: partUrl(id, index), headers });
  const id = randomUUID(),
    other = randomUUID();
  assert.equal(
    (await app.inject({ url: base, headers })).headers["x-vokoma-parts"],
    "1",
  );
  assert.equal(
    (await app.inject({ url: partUrl(id, 0), headers: proxy })).statusCode,
    401,
  );
  assert.equal((await part(id, 1)).statusCode, 410);
  const first = await part(id, 0);
  assert.equal(first.statusCode, 200);
  assert.equal(first.rawPayload.length, 2 * 1024 * 1024);
  assert.equal(first.headers["x-vokoma-part"], "0/more");
  const started = await children();
  assert.notEqual(started, before);
  assert.equal((await part(id, 2)).statusCode, 409);
  assert.equal((await part(other, 0)).statusCode, 200);
  assert.equal((await part(other, "close")).statusCode, 204);
  assert.deepEqual((await part(id, 0)).rawPayload, first.rawPayload);
  assert.equal(await children(), started);
  const all = [first.rawPayload];
  for (let i = 1; i < 20; i++) {
    const next = await part(id, i);
    assert.equal(next.statusCode, 200);
    assert.ok(next.rawPayload.length <= 2 * 1024 * 1024);
    assert.equal((await part(id, i - 1)).statusCode, 409);
    all.push(next.rawPayload);
    if (next.headers["x-vokoma-part"] === i + "/end") break;
    assert.equal(next.headers["x-vokoma-part"], i + "/more");
  }
  assert.deepEqual(Buffer.concat(all), (await get(0)).rawPayload);
  assert.equal((await part(id, "close")).statusCode, 204);
  assert.equal(await children(), before);
  // Interrupt only this test's own blocked producer after a successful
  // part. A stopped process must be killed before the browser times out.
  for (const signal of ["SIGKILL", "SIGSTOP"] as const) {
    const transfer = randomUUID();
    assert.equal((await part(transfer, 0)).statusCode, 200);
    const added = (await children())
      .split(/\s+/)
      .filter((pid) => !before.split(/\s+/).includes(pid));
    assert.equal(added.length, 1);
    const pid = Number(added[0]);
    assert.ok(pid > 1);
    assert.equal(
      (await readFile(`/proc/${pid}/comm`, "utf8")).trim(),
      "ffmpeg",
    );
    process.kill(pid, signal);
    const begin = Date.now();
    const next = await part(transfer, 1);
    assert.equal(next.statusCode, 410, signal);
    assert.equal(next.json().error.code, "transfer_expired");
    assert.ok(Date.now() - begin < 25000, signal);
    assert.equal(await children(), before);
    assert.equal((await part(transfer, 1)).statusCode, 410);
  }
  const stalled = patience.stalled;
  t.after(() => {
    patience.stalled = stalled;
  });
  patience.stalled = 400;
  for (const seek of [0, 5000, 2000, 3000]) {
    // Node fetch overwrites Host. Preserve the proxy authority on this socket.
    const response = await new Promise<IncomingMessage>((resolve, reject) => {
      // A reused TCP connection can buffer the next clip after the first
      // transfer grows its window. Start each paused reader on a fresh socket.
      httpGet(address + url(seek), { headers, agent: false }, resolve).on(
        "error",
        reject,
      );
    });
    assert.equal(response.statusCode, 200);
    await sleep(seek ? 100 : 900);
    assert.notEqual(await children(), before);
    if (!seek) {
      const resumed = await buffer(response);
      assert.ok(resumed.byteLength > Number(size) / 2);
      assert.equal(resumed.subarray(-8).toString(), "freeVOKE");
    } else if (seek === 3000) {
      // Fail the fixture's own blocked FFmpeg after the 200 response.
      const added = (await children())
        .split(/\s+/)
        .filter((id) => !before.split(/\s+/).includes(id));
      assert.equal(added.length, 1);
      const pid = Number(added[0]);
      assert.ok(pid > 1);
      const command = await readFile(`/proc/${pid}/comm`, "utf8");
      assert.equal(command.trim(), "ffmpeg");
      // The HTTP server destroys the response when the producer fails.
      const chunks: Buffer[] = [];
      response.on("error", (error: NodeJS.ErrnoException) => {
        assert.equal(error.code, "ECONNRESET");
      });
      response.on("data", (chunk: Buffer) => chunks.push(chunk));
      const closed = new Promise<void>((resolve) =>
        response.once("close", resolve),
      );
      process.kill(pid, "SIGKILL");
      await closed;
      const partial = Buffer.concat(chunks);
      assert.ok(partial.includes("moof"));
      assert.ok(!partial.includes("freeVOKE"));
    } else response.destroy();
    for (let i = 0; i < 100 && (await children()) !== before; i++)
      await sleep(10);
    assert.equal(await children(), before);
  }
  patience.stalled = stalled;
  // A transfer identifier is not authorization. Recheck the browser
  // session even on a replay of already buffered bytes.
  const second = new Browser(app);
  assert.equal((await second.login(key)).statusCode, 204);
  const secondHeaders = {
    ...proxy,
    cookie: "__Host-vokoma=" + second.jar.get("__Host-vokoma"),
  };
  const session = await app.inject({
    url: "/api/auth/session",
    headers: secondHeaders,
  });
  const revoked = randomUUID();
  const another = (index: number | string) =>
    app.inject({ url: partUrl(revoked, index), headers: secondHeaders });
  assert.equal((await another(0)).statusCode, 200);
  assert.equal((await part(revoked, "close")).statusCode, 409);
  assert.equal(
    (
      await app.inject({
        method: "POST",
        url: "/api/auth/logout",
        headers: {
          ...secondHeaders,
          origin,
          "x-vokoma-device": session.json().deviceId,
        },
      })
    ).statusCode,
    204,
  );
  assert.equal((await another(0)).statusCode, 401);
  assert.equal((await another(1)).statusCode, 401);
  const changed = randomUUID();
  assert.equal((await part(changed, 0)).statusCode, 200);
  // Identical size and mtime, different descriptor identity.
  await rename(file, path.join(scratch, "old"));
  assert.equal((await part(changed, 1)).statusCode, 409);
  await writeFile(file, await readFile(path.join(scratch, "old")));
  await utimes(file, 10, 10);
  assert.equal((await get(0)).statusCode, 409);
  m = (await app.inject({ url: base, headers })).json();
  await rename(file, path.join(mount, name));
  assert.equal((await get(0)).statusCode, 409);
  m = (await app.inject({ url: base, headers })).json();
  assert.equal(m.tsClock, undefined);
  // Exercise the production path without a test-only output cutoff. A
  // deliberately tiny allowance must fail before sending a partial 200.
  const budget = startupBudget.bytes;
  try {
    startupBudget.bytes = 1;
    assert.equal((await get(86600)).statusCode, 422);
    startupBudget.bytes = Number(size) / 2;
    await check(86600);
  } finally {
    startupBudget.bytes = budget;
  }
  await check(12700);
  const overflow = randomUUID();
  assert.equal((await part(overflow, 0)).statusCode, 200);
  const index = await readFile(inventoryFile, "utf8");
  await writeFile(inventoryFile, index.replace("a".repeat(64), "b".repeat(64)));
  assert.equal((await get(0)).statusCode, 409);
  assert.equal((await part(overflow, 1)).statusCode, 409);
  await rename(path.join(mount, name), file);
  await utimes(file, 1, 1);
  assert.equal((await get(0)).statusCode, 409);
  await rename(file, path.join(scratch, "offline"));
  assert.equal((await get(0)).statusCode, 503);

  // A replacement can keep the original transport filename and file id.
  execFileSync("ffmpeg", [
    "-v",
    "error",
    "-i",
    path.join(scratch, "offline"),
    "-t",
    "3",
    "-c",
    "copy",
    "-movflags",
    "+faststart",
    "-f",
    "mp4",
    file,
  ]);
  const direct = (await app.inject({ url: base, headers })).json();
  assert.match(direct.container, /\bmp4\b/);
  assert.equal(direct.remuxRevision, undefined);
  const content = await app.inject({
    url: base + "/content",
    headers: { ...headers, range: "bytes=0-" },
  });
  assert.equal(content.statusCode, 206);
  assert.equal(content.headers["content-type"], "video/mp4");
  assert.deepEqual(content.rawPayload, await readFile(file));
  if (wire) {
    await writeFile(path.join(wire, "direct.mp4"), content.rawPayload);
    await rename(file, path.join(scratch, "direct"));
    generate(true);
    m = (await app.inject({ url: base, headers })).json();
    await capture(12700, "paired");
  }
});

test("part leases isolate devices and scopes, bound capacity and reap abandoned producers", async (t) => {
  const app = Fastify();
  const pool = new RemuxParts(500);
  let opens = 0,
    closed = 0;
  app.get<{
    Params: { device: string; scope: string; id: string; index: string };
  }>("/:device/:scope/:id/:index", async (req, reply) => {
    const { device, scope, id, index } = req.params;
    await pool.send(reply, device, scope, id, index, async (signal) => {
      opens++;
      return {
        headers: {},
        prefix: Buffer.alloc(1),
        stream: (async function* () {
          yield Buffer.alloc(3 * 1024 * 1024);
        })(),
        validate: async () => {},
        close: async () => {
          assert.ok(signal.aborted);
          if (id === "two") {
            assert.equal(await status("/a/media/two/1"), 410);
            assert.equal(await status("/b/media/two/1"), 409);
          }
          closed++;
        },
      };
    });
    return reply;
  });
  t.after(async () => {
    await pool.close();
    await app.close();
  });
  const status = async (url: string) => (await app.inject({ url })).statusCode;
  assert.equal(await status("/a/media/one/0"), 200);
  assert.equal(await status("/b/media/one/close"), 409);
  assert.equal(await status("/a/different/one/1"), 409);
  assert.equal(await status("/a/media/one/0"), 200);
  assert.equal(opens, 1);
  for (const id of ["two", "three", "four"])
    assert.equal(await status("/a/media/" + id + "/0"), 200);
  assert.equal(await status("/a/media/five/0"), 429);
  assert.equal(await status("/a/media/two/close"), 204);
  assert.equal(closed, 1);
  for (let i = 0; closed < 4 && i < 100; i++) await sleep(20);
  assert.equal(closed, 4);
  assert.equal(await status("/a/media/one/1"), 410);
  assert.equal(opens, 4);
});

test("the read limit ignores a process that is ending, and only that", async (t) => {
  const proc = await mkdtemp(path.join(tmpdir(), "proc-"));
  t.after(() => rm(proc, { recursive: true, force: true }));
  const folder = path.join(proc, "7");
  const errors: unknown[] = [];
  const over = () => {
    errors.length = 0;
    return readsOver(7, 1000, (error) => errors.push(error), proc);
  };
  assert.equal(over(), false, "gone");
  assert.equal(errors.length, 0);

  await mkdir(folder, { recursive: true });
  const io = path.join(folder, "io");
  const status = (text: string) => writeFile(path.join(folder, "status"), text);
  const running = "Name:\tffmpeg\nState:\tR (running)\nVmSize:\t  9000 kB\n";
  await status(running);
  await writeFile(io, "rchar: 1000\nwchar: 5000\n");
  assert.equal(over(), false, "at the limit");
  await writeFile(io, "rchar: 1001\nwchar: 0\n");
  assert.equal(over(), true, "over the limit");
  assert.equal(errors.length, 0);

  // A folder cannot be read either, also not by root. The real refusal is
  // EACCES, which depends on the user who runs the test.
  await rm(io);
  await mkdir(io);
  assert.equal(over(), true, "alive, but not measurable");
  assert.equal(errors.length, 1);
  // Memory is gone, but the state still says running.
  await status("Name:\tffmpeg\nState:\tR (running)\nThreads:\t1\n");
  assert.equal(over(), false, "ending");
  await status("Name:\tffmpeg\nState:\tZ (zombie)\nThreads:\t1\n");
  assert.equal(over(), false, "ended");
  assert.equal(errors.length, 0);
  await status("");
  assert.equal(over(), true, "unknown state");
  assert.equal(errors.length, 1);

  await rm(io, { recursive: true });
  await writeFile(io, "");
  await status(running);
  assert.equal(over(), true, "alive, but without a counter");
  assert.equal(errors.length, 1);
  // The real kernel: this process is alive and has read something.
  assert.equal(readsOver(process.pid, 0, assert.fail), true);
  assert.equal(readsOver(process.pid, Infinity, assert.fail), false);
});
