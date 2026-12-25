import { after, afterEach, before, beforeEach, test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { once } from "node:events";
import {
  copyFile,
  mkdir,
  mkdtemp,
  readdir,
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
  difference,
  patience,
  pictures,
  type Encoder,
} from "../src/media/ffmpeg.js";
import type { CopyStatus } from "../src/schemas.js";

const software: Encoder = {
  device: null,
  init: [],
  input: [],
  output: [
    ...["-c:v", "libx265", "-preset", "ultrafast", "-crf", "40"],
    ...["-x265-params", "pools=none:frame-threads=1:log-level=error"],
  ],
};
/** Takes as long as the clip, so that a test can do things meanwhile. */
const slow: Encoder = { ...software, input: ["-readrate", "1"] };

let scratch: string, clips: string, root: string, config: Config;
let app: Awaited<ReturnType<typeof buildApp>>;
let passwordHash: string;

const ffmpeg = (...args: string[]) =>
  execFileSync("ffmpeg", ["-v", "error", ...args]);
function clip(name: string, seconds: number, codec: string, ...more: string[]) {
  ffmpeg(
    ...["-f", "lavfi", "-i", "testsrc2=size=128x72:rate=30"],
    ...["-f", "lavfi", "-i", "sine=frequency=440"],
    ...["-t", String(seconds), "-c:v", codec, "-threads", "1"],
    ...["-pix_fmt", "yuv420p", "-c:a", "aac", ...more, path.join(clips, name)],
  );
}
before(async () => {
  scratch = await mkdtemp(path.join(tmpdir(), "vokoma-copies-"));
  clips = path.join(scratch, "clips");
  await mkdir(clips);
  clip("stream.ts", 4, "libx264", "-g", "30");
  clip("later.ts", 4, "libx264", "-g", "30", "-output_ts_offset", "64");
  clip("long.ts", 30, "libx264", "-preset", "ultrafast");
  const x265 = "pools=none:frame-threads=1:log-level=error";
  clip("small.mkv", 1, "libx265", "-x265-params", x265);
  // One recording with a minute missing from its time stamps.
  await writeFile(
    path.join(clips, "gap.ts"),
    Buffer.concat([
      await readFile(path.join(clips, "stream.ts")),
      await readFile(path.join(clips, "later.ts")),
    ]),
  );
  // One whose time stamps start again in the middle.
  await writeFile(
    path.join(clips, "back.ts"),
    Buffer.concat([
      await readFile(path.join(clips, "stream.ts")),
      await readFile(path.join(clips, "long.ts")),
    ]),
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
    copies: { minFreeGB: 0 },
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
const start = async (encoder = software) => {
  // The log has the reason when a copy fails.
  app = await buildApp(config, { encoder, logger: true });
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
  const headers = { authorization: `Bearer ${login.json().accessToken}` };
  const send = (method: "GET" | "POST" | "DELETE", url: string) =>
    app.inject({ method, url, headers });
  const status = async (id: string) =>
    (await send("GET", `/api/copies/${id}`)).json() as CopyStatus;
  return {
    send,
    status,
    entries: async () =>
      (await send("GET", "/api/roots/s/entries")).json().entries as {
        name: string;
        fileId: string;
        sizeBytes: number;
        smallerCopyBytes?: number;
      }[],
    async file(name: string) {
      return (await this.entries()).find((e) => e.name === name)!.fileId;
    },
    async ask(fileId: string) {
      const answer = await send("POST", `/api/files/${fileId}/copy`);
      assert.equal(answer.statusCode, 200, answer.body);
      return answer.json() as CopyStatus;
    },
    async until(id: string, done: (status: CopyStatus) => boolean) {
      for (let i = 0; i < 400; i++) {
        const now = await status(id);
        if (done(now)) return now;
        await sleep(50);
      }
      throw new Error(`Still ${JSON.stringify(await status(id))}`);
    },
  };
}
const finished = (s: CopyStatus) => s.state === "ready" || s.state === "failed";
const stored = () => readdir(path.join(config.dataDirectory, "copies"));
/** Changes the database like time or an administrator would. */
function edit(sql: string) {
  const db = openDatabase(path.join(config.dataDirectory, "vokoma.sqlite"));
  db.exec(sql);
  db.close();
}
/** Commands of running ffmpeg processes that write into this test's folder. */
async function encoders() {
  const found: string[] = [];
  for (const pid of await readdir("/proc"))
    if (/^\d+$/.test(pid)) {
      const command = await readFile(`/proc/${pid}/cmdline`, "utf8").catch(
        () => "",
      );
      if (command.startsWith("ffmpeg") && command.includes(scratch))
        found.push(pid);
    }
  return found;
}

test("a copy keeps length, sound and breaks, and goes when it was saved", async () => {
  await record("gap.ts", "-i odd name.ts");
  await start();
  const phone = await device();
  const [entry] = await phone.entries();
  assert.equal(
    entry!.smallerCopyBytes,
    Math.round(entry!.sizeBytes * 0.3),
    "offered before the file was read",
  );
  const details = await phone.send("GET", `/api/files/${entry!.fileId}`);
  assert.equal(details.json().smallerCopyBytes, entry!.smallerCopyBytes);

  const { copyId } = await phone.ask(entry!.fileId);
  assert.equal((await phone.ask(entry!.fileId)).copyId, copyId);
  const ready = await phone.until(copyId, finished);
  assert.equal(ready.error, null);
  const content = await phone.send("GET", `/api/copies/${copyId}/content`);
  assert.equal(content.rawPayload.length, ready.sizeBytes);
  assert.match(String(content.headers.etag), /^"[a-f0-9]{64}"$/);
  const saved = path.join(scratch, "saved.mkv");
  await writeFile(saved, content.rawPayload);
  const probed = JSON.parse(
    execFileSync("ffprobe", [
      ...["-v", "error", "-of", "json", "-count_packets"],
      ...["-show_entries", "stream=codec_name,nb_read_packets:format=duration"],
      saved,
    ]).toString(),
  );
  assert.equal(probed.streams[0].codec_name, "hevc");
  assert.equal(probed.streams[0].nb_read_packets, "240");
  assert.equal(probed.streams[1].codec_name, "aac");
  assert.ok(Math.abs(probed.format.duration - 68) < 0.5);

  // Not a library file, and the original is untouched.
  assert.equal((await phone.entries()).length, 1);
  assert.deepEqual(
    await readFile(path.join(root, "-i odd name.ts")),
    await readFile(path.join(clips, "gap.ts")),
  );

  const done = await phone.send("POST", `/api/copies/${copyId}/saved`);
  assert.equal(done.statusCode, 204);
  await app.close();
  await start();
  assert.deepEqual(await stored(), [`${copyId}.mkv`], "kept for a day");
  await app.close();
  edit(`UPDATE copy_request SET saved_at=saved_at-${25 * 3600_000}`);
  await start();
  const gone = await phone.send("GET", `/api/copies/${copyId}`);
  assert.equal(gone.statusCode, 404);
  assert.deepEqual(await stored(), []);
});

test("only streams that gain from it are offered", async () => {
  await record("small.mkv");
  await record("stream.ts");
  await start();
  const phone = await device();
  const id = await phone.file("small.mkv");
  assert.equal(
    (await phone.send("GET", `/api/files/${id}`)).json().smallerCopyBytes,
    null,
  );
  const offered = (await phone.entries())
    .filter((e) => e.smallerCopyBytes)
    .map((e) => e.name);
  assert.deepEqual(offered, ["stream.ts"], "the list knows it too now");
  const refused = await phone.send("POST", `/api/files/${id}/copy`);
  assert.equal(refused.statusCode, 409);
  assert.equal(refused.json().error.code, "copy_not_offered");
  await app.close();

  config.roots[0]!.kind = "anime";
  await start();
  assert.ok((await phone.entries()).every((e) => !e.smallerCopyBytes));
  await app.close();

  config.roots[0]!.kind = "stream";
  await start({ ...software, device: path.join(scratch, "no-device") });
  assert.ok((await phone.entries()).every((e) => !e.smallerCopyBytes));
  const stream = await phone.file("stream.ts");
  const without = await phone.send("POST", `/api/files/${stream}/copy`);
  assert.equal(without.statusCode, 503);
  assert.equal(without.json().error.code, "copies_unavailable");
  await app.close();

  await start({ ...software, output: ["-c:v", "no-such-encoder"] });
  assert.ok((await phone.entries()).every((e) => !e.smallerCopyBytes));
});

test("one at a time; cancelling and signing out stop what nobody else wants", async () => {
  await record("long.ts", "1.ts");
  await record("long.ts", "2.ts");
  await start(slow);
  const phone = await device();
  const tablet = await device();
  const first = await phone.ask(await phone.file("1.ts"));
  const second = await phone.ask(await phone.file("2.ts"));
  await tablet.ask(await tablet.file("2.ts"));
  await phone.until(first.copyId, (s) => s.progress! > 0);
  assert.equal((await encoders()).length, 1);
  const waiting = await phone.status(second.copyId);
  assert.deepEqual([waiting.state, waiting.ahead], ["queued", 1]);

  await phone.send("DELETE", `/api/copies/${first.copyId}`);
  assert.equal(
    (await phone.send("GET", `/api/copies/${first.copyId}`)).statusCode,
    404,
  );
  await phone.until(second.copyId, (s) => s.progress! > 0);
  assert.equal((await encoders()).length, 1);
  assert.deepEqual(await stored(), [`${second.copyId}.part`]);

  // The tablet still wants the second one.
  await phone.send("DELETE", `/api/copies/${second.copyId}`);
  assert.equal((await tablet.status(second.copyId)).state, "running");
  await tablet.send("POST", "/api/auth/logout");
  for (let i = 0; i < 100 && (await stored()).length; i++) await sleep(20);
  assert.deepEqual(await stored(), []);
  assert.deepEqual(await encoders(), []);
});

test("a killed server leaves no ffmpeg, and the copy starts over", async () => {
  await record("long.ts");
  await start(slow);
  const phone = await device();
  const { copyId } = await phone.ask(await phone.file("long.ts"));
  await app.close();
  assert.deepEqual(await encoders(), []);

  const server = spawn(
    process.execPath,
    [
      ...["--import", "tsx", "--input-type=module", "-e"],
      `import {buildApp} from ${JSON.stringify(new URL("../src/app.ts", import.meta.url).href)};
       await buildApp(${JSON.stringify(config)}, {encoder: ${JSON.stringify(slow)}});
       setInterval(() => {}, 1000);`,
    ],
    { stdio: ["ignore", "ignore", "inherit"] },
  );
  for (let i = 0; i < 400 && !(await stored()).length; i++) await sleep(50);
  assert.equal((await encoders()).length, 1);
  server.kill("SIGKILL");
  await once(server, "exit");
  for (let i = 0; i < 50 && (await encoders()).length; i++) await sleep(20);
  assert.deepEqual(await encoders(), []);
  assert.deepEqual(await stored(), [`${copyId}.part`]);
  await writeFile(path.join(config.dataDirectory, "copies", "note.txt"), "");

  await start();
  const ready = await phone.until(copyId, finished);
  assert.equal(ready.error, null);
  assert.deepEqual((await stored()).sort(), [`${copyId}.mkv`, "note.txt"]);
});

test("copies wait for space and for the end of a recording", async () => {
  await record("stream.ts", "old.ts");
  await record("stream.ts", "new.ts", 10);
  config.copies.minFreeGB = 1e9;
  await start();
  const phone = await device();
  const fresh = await phone.ask(await phone.file("new.ts"));
  const old = await phone.ask(await phone.file("old.ts"));
  await phone.until(old.copyId, (s) => s.waitingFor === "disk");
  assert.equal((await phone.status(fresh.copyId)).waitingFor, "recording");
  await app.close();

  // Room for one copy only.
  config.copies.minFreeGB = 0;
  await record("stream.ts", "new.ts");
  config.copies.maxTotalGB = ((await sizeOf("old.ts")) * 0.3 * 1.01) / 1e9;
  await start();
  const states = async () =>
    Promise.all([phone.status(fresh.copyId), phone.status(old.copyId)]);
  await phone.until(fresh.copyId, finished);
  const second = await phone.until(old.copyId, (s) => s.waitingFor !== null);
  assert.equal(second.waitingFor, "copies");
  assert.deepEqual(
    (await states()).map((s) => s.state),
    ["ready", "queued"],
  );
  // Deleting the first one makes room.
  await phone.send("DELETE", `/api/copies/${fresh.copyId}`);
  assert.equal((await phone.until(old.copyId, finished)).state, "ready");
});
const sizeOf = async (name: string) =>
  (await readFile(path.join(root, name))).length;

test("failures are told, and asking again tries again", async () => {
  await record("stream.ts");
  await record("stream.ts", "gone.ts");
  await start({ ...software, input: ["-t", "2"] });
  const phone = await device();
  const file = await phone.file("stream.ts");
  const goneFile = await phone.file("gone.ts");
  // Half of the pictures are missing.
  const short = await phone.ask(file);
  const failed = await phone.until(short.copyId, finished);
  assert.equal(failed.state, "failed");
  assert.match(failed.error!, /did not match/);
  assert.deepEqual(await stored(), []);
  await app.close();

  config.copies.minFreeGB = 1e9;
  await start();
  const gone = await phone.ask(goneFile);
  await app.close();
  await rm(path.join(root, "gone.ts"));
  config.copies.minFreeGB = 0;
  await start();
  const missing = await phone.until(gone.copyId, finished);
  assert.match(missing.error!, /no longer on the server/);
  const lost = await phone.send("POST", `/api/files/${goneFile}/copy`);
  assert.equal(lost.statusCode, 404);

  const again = await phone.ask(file);
  assert.notEqual(again.copyId, short.copyId);
  assert.equal((await phone.until(again.copyId, finished)).state, "ready");
  // A copy of a file that changed since is made again.
  await record("long.ts", "stream.ts");
  const changed = await phone.ask(file);
  assert.notEqual(changed.copyId, again.copyId);
  assert.equal((await phone.until(changed.copyId, finished)).state, "ready");
  // Nobody fetched it for a week.
  await app.close();
  edit(
    `UPDATE job SET finished_at=finished_at-${8 * 86400_000}; UPDATE copy_request SET requested_at=requested_at-${8 * 86400_000}`,
  );
  await start();
  assert.deepEqual(await stored(), []);
});

test("a copy that is squeezed, cut off or gone is not kept", async () => {
  await record("back.ts");
  await record("stream.ts");
  await start();
  const phone = await device();
  const back = await phone.ask(await phone.file("back.ts"));
  assert.match(
    (await phone.until(back.copyId, finished)).error!,
    /did not match/,
  );

  const file = await phone.file("stream.ts");
  const { copyId } = await phone.ask(file);
  assert.equal((await phone.until(copyId, finished)).state, "ready");
  await rm(path.join(config.dataDirectory, "copies", `${copyId}.mkv`));
  const content = await phone.send("GET", `/api/copies/${copyId}/content`);
  assert.equal(content.statusCode, 404);
  const again = await phone.ask(file);
  assert.notEqual(again.copyId, copyId);
  await phone.until(again.copyId, finished);
  await phone.send("DELETE", `/api/copies/${again.copyId}`);
  await app.close();

  // Without loss it becomes larger than the original.
  await start({ ...software, output: ["-c:v", "ffv1"] });
  const large = await phone.ask(file);
  assert.match(
    (await phone.until(large.copyId, finished)).error!,
    /did not match/,
  );
  assert.deepEqual(await stored(), []);
});

test("an ffmpeg that hangs stops copies, not the server", async (t) => {
  await record("stream.ts", "1.ts");
  await record("stream.ts", "2.ts");
  // Like a process that cannot be killed: its child keeps the pipes open.
  const bin = path.join(path.dirname(root), "bin");
  await mkdir(bin);
  const fake = (when: string) =>
    writeFile(
      path.join(bin, "ffmpeg"),
      `#!/bin/sh\ncase "$*" in ${when}) sleep 3 & wait;; esac\nPATH=\${PATH#*:} exec ffmpeg "$@"\n`,
      { mode: 0o755 },
    );
  const before = { path: process.env.PATH, ...patience };
  t.after(() => {
    process.env.PATH = before.path;
    Object.assign(patience, before);
  });
  process.env.PATH = `${bin}:${before.path}`;
  patience.killed = 200;
  patience.stalled = 500;
  await fake("*matroska,webm*");
  await start();
  const phone = await device();
  const first = await phone.ask(await phone.file("1.ts"));
  const second = await phone.ask(await phone.file("2.ts"));
  assert.equal((await phone.until(first.copyId, finished)).state, "failed");
  const waiting = await phone.status(second.copyId);
  assert.deepEqual([waiting.state, waiting.waitingFor], ["queued", "encoder"]);
  assert.ok((await phone.entries()).every((e) => !e.smallerCopyBytes));
  await app.close();

  patience.trial = 200;
  await fake("*");
  await start();
  assert.equal((await phone.status(second.copyId)).waitingFor, "encoder");
  await app.close();

  // Nothing about copies may stop the server.
  await rm(path.join(config.dataDirectory, "copies"), { recursive: true });
  await writeFile(path.join(config.dataDirectory, "copies"), "");
  await start();
  assert.equal((await phone.entries()).length, 2);
});

test("the check of a finished copy", () => {
  const original = { origin: 90, first: 90.1, last: 190.1 };
  const copy = { origin: 0, first: 0.1, last: 100.1 };
  const all = { original: 6000, copy: 6000 };
  assert.equal(difference(original, copy, all, 0), null);
  assert.equal(difference(original, copy, { ...all, copy: 5940 }, 100), null);
  assert.match(difference(original, copy, { ...all, copy: 5900 }, 0)!, /5900/);
  assert.match(difference(original, copy, null, 0)!, /did not report/);
  assert.match(difference(original, { ...copy, last: 99.5 }, all, 0)!, /last/);
  assert.match(
    difference(original, { origin: 0, first: 0.7, last: 100.7 }, all, 0)!,
    /first/,
  );
  assert.match(difference(original, copy, all, 101)!, /jump back/);
  assert.equal(pictures("frame=1"), null);
});
