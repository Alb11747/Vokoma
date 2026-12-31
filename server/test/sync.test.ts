import { createHash } from "node:crypto";
import { before, beforeEach, test } from "node:test";
import assert from "node:assert/strict";
import {
  mkdir,
  mkdtemp,
  readdir,
  readlink,
  truncate,
  utimes,
  readFile,
  rename,
  rm,
  symlink,
  unlink,
  writeFile,
} from "node:fs/promises";
import { get } from "node:http";
import { setTimeout as sleep } from "node:timers/promises";
import { DatabaseSync } from "node:sqlite";
import { tmpdir } from "node:os";
import path from "node:path";
import argon2 from "argon2";
import { buildApp } from "../src/app.js";
import { configSchema, type Config } from "../src/config.js";
import { migrations, openDatabase, transaction } from "../src/db.js";
import { inventory } from "../src/library/overflow.js";
import { downloadCandidates } from "../src/library/download-candidates.js";
import { Files } from "../src/library/files.js";
import { parseSeries } from "../src/library/series.js";
import { Items } from "../src/library/items.js";
import { emptyState } from "../src/sync/merge.js";
import { Sync } from "../src/sync/sync.js";
import type { syncItemSchema, syncResponseSchema } from "../src/schemas.js";
import type { z } from "zod";
type App = Awaited<ReturnType<typeof buildApp>>;
type Answer = z.infer<typeof syncResponseSchema>;
type Item = z.infer<typeof syncItemSchema>;
type Entry = {
  series?: Item["series"];
  displayTitle?: string | null;
  name: string;
  fileId: string;
  itemId: string;
};
const minute = 60_000;

let passwordHash: string;
let scratch: string, streams: string, anime: string, config: Config, app: App;
before(async () => {
  passwordHash = await argon2.hash("test-password", { type: argon2.argon2id });
});
/** Every test gets its own empty library, database and server. */
beforeEach(async (t) => {
  scratch = await mkdtemp(path.join(tmpdir(), "vokoma-sync-"));
  streams = path.join(scratch, "streams");
  anime = path.join(scratch, "anime");
  await mkdir(path.join(streams, "channel"), { recursive: true });
  await mkdir(path.join(anime, "Show"), { recursive: true });
  config = {
    listen: { host: "127.0.0.1", port: 3000 },
    trustProxy: false,
    dataDirectory: path.join(scratch, "data"),
    account: { username: "placeholder", passwordHash },
    tokenSecret: "test-secret-only-for-generated-fixtures",
    watched: { ignoreStartMinutes: 15, ignoreEndMinutes: 5 },
    copies: configSchema.shape.copies.parse(undefined),
    conversion: { copy: false },
    subtitles: configSchema.shape.subtitles.parse(undefined),
    roots: [
      { id: "streams", name: "Streams", kind: "stream", path: streams },
      { id: "anime", name: "Anime", kind: "anime", path: anime },
    ],
  };
  app = await buildApp(config);
  const [opened, directory] = [() => app, scratch];
  (t as import("node:test").TestContext).after(async () => {
    await opened().close();
    await rm(directory, { recursive: true, force: true });
  });
});

async function restart(change: Partial<Config> = {}) {
  await app.close();
  config = { ...config, ...change };
  app = await buildApp(config);
}
async function login() {
  const res = await app.inject({
    method: "POST",
    url: "/api/auth/login",
    payload: {
      username: "placeholder",
      password: "test-password",
      deviceName: "test",
      platform: "test",
    },
  });
  assert.equal(res.statusCode, 200);
  return new Device(res.json().accessToken, res.json().deviceId);
}
class Device {
  /** How far this device's clock is ahead of the server's. */
  skew = 0;
  constructor(
    readonly token: string,
    readonly id: string,
  ) {}
  headers() {
    return { authorization: `Bearer ${this.token}` };
  }
  now() {
    return Date.now() + this.skew;
  }
  async list(rootId: string, folder: string): Promise<Entry[]> {
    const res = await app.inject({
      url: `/api/roots/${rootId}/entries?path=${encodeURIComponent(folder)}`,
      headers: this.headers(),
    });
    assert.equal(res.statusCode, 200);
    return res.json().entries;
  }
  send(payload: object) {
    return app.inject({
      method: "POST",
      url: "/api/sync",
      headers: this.headers(),
      payload,
    });
  }
  async sync(changes: object[] = [], since = 0): Promise<Answer> {
    const res = await this.send({ since, deviceTime: this.now(), changes });
    assert.equal(res.statusCode, 200, res.body);
    return res.json();
  }
  position(itemId: string, positionMs: number, age = 0, durationMs = 1000) {
    const at = this.now() - age;
    return { type: "position", itemId, at, positionMs, durationMs };
  }
  range(itemId: string, startMs: number, endMs: number, age = 0) {
    const at = this.now() - age;
    return { type: "range", itemId, at, kind: "played", startMs, endMs };
  }
  mark(type: "markWatched" | "markUnwatched", itemId: string, age = 0) {
    return { type, itemId, at: this.now() - age };
  }
}
const stream = (name: string) => path.join(streams, "channel", name);
async function addStream(device: Device, name = "Part 1") {
  await writeFile(stream(`${name}.ts`), "recording");
  const entries = await device.list("streams", "channel");
  return entries.find((e) => e.name === `${name}.ts`)!;
}
/** An answer without the one field that always differs. */
const stable = ({ serverTime, ...rest }: Answer) => {
  assert.ok(Math.abs(serverTime - Date.now()) < 5000);
  return rest;
};
const only = (answer: Pick<Answer, "items">): Item => {
  assert.equal(answer.items.length, 1);
  return answer.items[0]!;
};

test("series hints leave folder and stream entries, file IDs and order intact", async () => {
  const device = await login();
  const names = ["Show - 2.mkv", "Show - 10.mkv"];
  for (const name of names) {
    await writeFile(path.join(anime, "Show", name), "x");
    await writeFile(stream(name), "x");
  }
  assert.deepEqual(await device.list("anime", ""), [
    { type: "folder", name: "Show" },
  ]);
  const files = await device.list("anime", "Show");
  assert.deepEqual(
    files.map((file) => file.name),
    names,
  );
  const key = parseSeries("anime", "anime", "Show/Show - 2.mkv")!.key;
  for (const [i, file] of files.entries()) {
    assert.ok(file.fileId && file.itemId);
    assert.deepEqual(file, {
      type: "file",
      name: names[i],
      fileId: file.fileId,
      itemId: file.itemId,
      sizeBytes: 1,
      displayTitle: null,
      series: { key, title: "Show", episode: i === 0 ? 2 : 10 },
    });
  }
  assert.deepEqual(await device.list("anime", "Show"), files);
  const recordings = await device.list("streams", "channel");
  assert.deepEqual(
    recordings.map((file) => file.name),
    names,
  );
  for (const file of recordings) {
    assert.deepEqual(file, {
      type: "file",
      name: file.name,
      fileId: file.fileId,
      itemId: file.itemId,
      sizeBytes: 1,
    });
  }
});

test("a paused video is found by another device with all it needs to open it", async () => {
  const pc = await login();
  const phone = await login();
  const file = await addStream(pc);
  const empty = await phone.sync();
  assert.deepEqual(empty, {
    serverTime: empty.serverTime,
    items: [],
    trackPrefs: [],
    seriesTrackPrefs: [],
    bookmarks: [],
    ignored: [],
    cursor: 0,
    more: false,
  });
  const sent = await pc.sync([
    pc.position(file.itemId, 61_000, 0, 7_200_000),
    pc.range(file.itemId, 0, 61_000),
  ]);
  const got = await phone.sync();
  assert.deepEqual(got.items, sent.items);
  const item = only(got);
  assert.ok(Math.abs(item.position!.at - Date.now()) < 5000);
  assert.deepEqual(item, {
    itemId: file.itemId,
    name: "Part 1",
    rootId: "streams",
    folder: "channel",
    kind: "stream",
    file: { fileId: file.fileId, name: "Part 1.ts", sizeBytes: 9 },
    durationMs: 7_200_000,
    position: { positionMs: 61_000, at: item.position!.at, deviceId: pc.id },
    watched: false,
    markedWatchedAt: null,
    markedUnwatchedAt: null,
    ranges: [
      { startMs: 0, endMs: 61_000, kind: "played", at: item.ranges[0]!.at },
    ],
  });
  // Nothing new after the cursor.
  const again = await phone.sync([], got.cursor);
  assert.deepEqual(
    [again.items, again.cursor, again.more],
    [[], got.cursor, false],
  );
});

test("fast and slow clocks do not decide which position is newest", async () => {
  const fast = await login();
  const slow = await login();
  fast.skew = 3 * 3_600_000;
  slow.skew = -24 * 3_600_000;
  const { itemId } = await addStream(fast);
  await fast.sync([fast.position(itemId, 111, 60_000)]);
  await slow.sync([slow.position(itemId, 222, 30_000)]);
  // Older than the slow device's change although its clock says later.
  const answer = await fast.sync([fast.position(itemId, 333, 45_000)]);
  const { position } = only(answer);
  assert.equal(position!.positionMs, 222);
  assert.ok(Math.abs(position!.at - (Date.now() - 30_000)) < 5000);
  // A clock that was set back makes changes from the future: they count as now.
  await slow.sync([slow.position(itemId, 444, -3_600_000)]);
  assert.ok(only(await slow.sync()).position!.at <= Date.now());
});

/** The sync code on the running server's database, with times under control. */
function direct(t: import("node:test").TestContext, pageSize?: number) {
  const db = openDatabase(path.join(config.dataDirectory, "vokoma.sqlite"));
  t.after(() => db.close());
  const items = new Items(db, config);
  const log = { warn: assert.fail } as never;
  return new Sync(db, items, new Files(config, db, items, log), pageSize);
}
test("changes sent again change nothing, also after another device's change", async (t) => {
  const { itemId } = await addStream(await login());
  const sync = direct(t);
  const at = Date.now() - 60_000;
  const position = { type: "position", itemId, durationMs: 1000 };
  const changes = [
    { ...position, at, positionMs: 100 },
    { type: "range", itemId, at, kind: "played", startMs: 0, endMs: 100 },
    { type: "markWatched", itemId, at },
    { type: "markUnwatched", itemId, at: at - 10 },
    {
      type: "trackPref",
      rootId: "streams",
      folder: "channel",
      at,
      choice: { audioLanguage: "ja", subtitles: {} },
    },
  ];
  // The device's clock is an hour ahead. Every attempt has a new deviceTime.
  const send = (device: string, now: number, list: object[]) =>
    sync.run(device, now, {
      since: 0,
      deviceTime: now + 3_600_000,
      changes: list.map((c) => ({
        ...c,
        at: (c as { at: number }).at + 3_600_000,
      })),
    });
  const first = stable(await send("a", at + 1000, changes));
  assert.equal(only(first).position!.at, at);
  assert.deepEqual(stable(await send("a", at + 9000, changes)), first);
  const newer = await send("b", at + 9000, [
    { ...position, at: at + 5000, positionMs: 200 },
  ]);
  const late = await send("a", at + 20_000, changes);
  assert.deepEqual(stable(late), stable(newer));
  assert.equal(only(late).position!.positionMs, 200);
});

test("a newer change counts although its deviceTime was used before", async (t) => {
  const { itemId } = await addStream(await login());
  const sync = direct(t);
  const now = Date.now();
  const send = (device: string, receivedAt: number, positionMs: number) =>
    sync.run(device, receivedAt, {
      since: 0,
      deviceTime: 5000,
      changes: [
        { type: "position", itemId, at: 5000, positionMs, durationMs: null },
      ],
    });
  await send("a", now - 9000, 1);
  await send("b", now - 5000, 2);
  assert.equal(only(await send("a", now, 3)).position!.positionMs, 3);
});

test("a device ahead of a restored server gets everything, also when it sends changes", async () => {
  const device = await login();
  const one = await addStream(device, "Part 1");
  const two = await addStream(device, "Part 2");
  const { cursor } = await device.sync([device.position(one.itemId, 1)]);
  const answer = await device.sync(
    [device.position(two.itemId, 2)],
    cursor + 1,
  );
  assert.equal(answer.items.length, 2);
});

test("an empty library folder is an unmounted disk, not deleted files", async () => {
  const device = await login();
  const { itemId } = await addStream(device);
  const first = await device.sync([device.position(itemId, 77)]);
  await rename(path.join(streams, "channel"), path.join(scratch, "away"));
  assert.deepEqual((await device.sync([], first.cursor)).items, []);
  assert.deepEqual(await device.list("streams", ""), []);
  const missing = await app.inject({
    url: "/api/roots/streams/entries?path=channel",
    headers: device.headers(),
  });
  assert.equal(missing.statusCode, 404);
  assert.equal(only(await device.sync()).file!.name, "Part 1.ts");
  // With anything else in the library, the folder really is gone.
  await mkdir(path.join(streams, "other"));
  assert.equal(only(await device.sync([], first.cursor)).file, null);
});

test("a file with an uppercase extension is noticed when it comes back", async () => {
  const device = await login();
  await writeFile(stream("Part 1.MKV"), "archive");
  const [file] = await device.list("streams", "channel");
  const first = await device.sync([device.position(file!.itemId, 1)]);
  await rename(stream("Part 1.MKV"), path.join(scratch, "away"));
  const gone = await device.sync([], first.cursor);
  assert.equal(only(gone).file, null);
  await rename(path.join(scratch, "away"), stream("Part 1.MKV"));
  const back = await device.sync([], gone.cursor);
  assert.equal(only(back).file!.fileId, file!.fileId);
});

test("an unreadable file does not make every sync read its folder again", async (t) => {
  const device = await login();
  const { itemId } = await addStream(device);
  const { cursor } = await device.sync([device.position(itemId, 1)]);
  // Refused for everyone, also root: a link that leaves the library.
  await rename(stream("Part 1.ts"), path.join(scratch, "outside.ts"));
  await symlink(path.join(scratch, "outside.ts"), stream("Part 1.ts"));
  const list = t.mock.method(Files.prototype, "list");
  assert.deepEqual((await device.sync([], cursor)).items, []);
  assert.equal(list.mock.callCount(), 0);
});

test("changes reach the same state in every order", async () => {
  const device = await login();
  const base = Date.now() - 100_000;
  const states: Item[] = [];
  const orders = [
    [0, 1, 2, 3, 4, 5],
    [5, 4, 3, 2, 1, 0],
    [3, 0, 5, 1, 4, 2],
    [2, 5, 0, 4, 3, 1],
  ];
  for (const [n, order] of orders.entries()) {
    const { itemId } = await addStream(device, `Copy ${n}`);
    const at = (seconds: number) => ({ itemId, at: base + seconds * 1000 });
    const range = (s: number, startMs: number, endMs: number) => ({
      ...at(s),
      ...{ type: "range", kind: "played", startMs, endMs },
    });
    const position = { type: "position", durationMs: 1000 };
    const changes = [
      range(1, 0, 100),
      { type: "markUnwatched", ...at(3) },
      range(5, 100, 200),
      { ...position, ...at(2), positionMs: 100 },
      { ...position, ...at(6), positionMs: 200 },
      { type: "markWatched", ...at(2) },
    ];
    for (const i of order) {
      // One fixed clock offset, because latency would shift the times.
      const res = await app.inject({
        method: "POST",
        url: "/api/sync",
        headers: device.headers(),
        payload: { since: 0, deviceTime: Date.now(), changes: [changes[i]] },
      });
      assert.equal(res.statusCode, 200);
    }
    const all = (await device.sync()).items;
    states.push(all.find((i) => i.itemId === itemId)!);
  }
  const comparable = states.map((s) => ({
    position: s.position!.positionMs,
    watched: s.watched,
    marked: s.markedWatchedAt,
    ranges: s.ranges.map((r) => [r.startMs, r.endMs, r.kind]),
  }));
  for (const s of comparable)
    assert.deepEqual(s, {
      position: 200,
      watched: false,
      marked: null,
      ranges: [[100, 200, "played"]],
    });
});

test("mark unwatched beats an offline device's older ranges, not newer ones", async () => {
  const a = await login();
  const b = await login();
  const { itemId } = await addStream(a);
  await a.sync([
    a.position(itemId, 500, 60_000),
    a.mark("markWatched", itemId, 50_000),
  ]);
  assert.equal(only(await a.sync()).watched, true);
  const reset = only(await a.sync([a.mark("markUnwatched", itemId, 30_000)]));
  assert.equal(reset.watched, false);
  assert.equal(reset.markedWatchedAt, null);
  assert.equal(reset.position!.positionMs, 500);
  const late = only(
    await b.sync([
      b.range(itemId, 0, 300, 40_000),
      b.mark("markWatched", itemId, 40_000),
      b.range(itemId, 700, 800, 10_000),
    ]),
  );
  assert.equal(late.watched, false);
  assert.deepEqual(
    late.ranges.map((r) => [r.startMs, r.endMs]),
    [[700, 800]],
  );
});

test("bad and unknown changes are reported and do not block the others", async () => {
  const device = await login();
  const { itemId } = await addStream(device);
  const good = device.position(itemId, 5);
  const answer = await device.sync([
    { ...good, itemId: "deleted" },
    { ...good, positionMs: -1 },
    null as unknown as object,
    { type: "fromTheFuture", itemId, at: 1 },
    { ...device.range(itemId, 5, 5) },
    { ...good, at: "yesterday" },
    good,
    {
      type: "trackPref",
      rootId: "streams",
      folder: "nowhere",
      at: 1,
      choice: { audioLanguage: null, subtitles: {} },
    },
  ]);
  assert.deepEqual(answer.ignored, [
    { index: 0, reason: "unknown_item" },
    { index: 1, reason: "invalid" },
    { index: 2, reason: "invalid" },
    { index: 3, reason: "invalid" },
    { index: 4, reason: "invalid" },
    { index: 5, reason: "invalid" },
    { index: 7, reason: "unknown_folder" },
  ]);
  assert.equal(only(answer).position!.positionMs, 5);
  // The envelope itself must be right.
  for (const bad of [
    {},
    { since: -1, deviceTime: 1, changes: [] },
    { since: 0, changes: [] },
    { since: 0, deviceTime: 1, changes: Array(10_001).fill(0) },
  ])
    assert.equal((await device.send(bad)).statusCode, 400);
});

test("the size limit applies after sign-in", async () => {
  const device = await login();
  const { itemId } = await addStream(device);
  const change = device.position(itemId, 5);
  const body = (size: number) => ({
    since: 0,
    deviceTime: device.now(),
    changes: [change, "x".repeat(size)],
  });
  const large = await device.send(body(1024 * 1024));
  assert.equal(large.statusCode, 413);
  assert.equal(large.json().error.code, "payload_too_large");
  assert.equal((await device.send(body(1000 * 1024))).statusCode, 200);
  for (const authorization of [undefined, "Bearer wrong"]) {
    const res = await app.inject({
      method: "POST",
      url: "/api/sync",
      headers: { ...(authorization && { authorization }) },
      payload: body(1024 * 1024),
    });
    assert.equal(res.statusCode, 401);
  }
  // Refused before the body arrives, not only before it is used.
  await app.listen({ host: "127.0.0.1", port: 0 });
  const { port } = app.server.address() as import("node:net").AddressInfo;
  const { request } = await import("node:http");
  const status = await new Promise((resolve, reject) => {
    const req = request(
      {
        port,
        host: "127.0.0.1",
        method: "POST",
        path: "/api/sync",
        headers: {
          "content-type": "application/json",
          "content-length": 500_000,
        },
      },
      (res) => {
        resolve(res.statusCode);
        req.destroy();
      },
    );
    req.on("error", reject);
    req.write("{");
  });
  assert.equal(status, 401);
});

test("an archive that replaces its recording keeps the state, without anyone opening the folder", async () => {
  const device = await login();
  const file = await addStream(device);
  const first = await device.sync([
    device.position(file.itemId, 77),
    device.range(file.itemId, 0, 77),
  ]);
  await writeFile(stream("Part 1.mkv"), "archive");
  // Both exist: one item, and a listing makes the archive the offered file.
  const both = await device.list("streams", "channel");
  assert.deepEqual(
    both.map((e) => [e.name, e.itemId]),
    [
      ["Part 1.mkv", file.itemId],
      ["Part 1.ts", file.itemId],
    ],
  );
  const second = await device.sync([], first.cursor);
  assert.equal(only(second).file!.name, "Part 1.mkv");
  await unlink(stream("Part 1.mkv"));
  const third = await device.sync([], second.cursor);
  assert.equal(only(third).file!.fileId, file.fileId);
  // The usual case: swapped while no device looks at the folder.
  await rename(stream("Part 1.ts"), stream("Part 1.mkv"));
  const fourth = await device.sync([], third.cursor);
  const item = only(fourth);
  assert.equal(item.itemId, file.itemId);
  assert.equal(item.file!.name, "Part 1.mkv");
  assert.equal(item.position!.positionMs, 77);
  assert.equal(item.ranges.length, 1);
  assert.deepEqual((await device.sync([], fourth.cursor)).items, []);
});

test("a deleted file leaves the item and its state, and can come back", async () => {
  const device = await login();
  const { itemId } = await addStream(device);
  await mkdir(path.join(streams, "other"));
  const first = await device.sync([device.position(itemId, 77)]);
  await rename(path.join(streams, "channel"), path.join(scratch, "away"));
  const gone = await device.sync([device.position(itemId, 88)], first.cursor);
  assert.equal(only(gone).file, null);
  assert.equal(only(gone).position!.positionMs, 88);
  assert.deepEqual(gone.ignored, []);
  await rename(path.join(scratch, "away"), path.join(streams, "channel"));
  const back = await device.sync([], gone.cursor);
  assert.equal(only(back).file!.name, "Part 1.ts");
  assert.equal(only(back).itemId, itemId);
});

test("watched follows the library kind, the settings and marks by hand", async () => {
  const device = await login();
  const recording = await addStream(device);
  await writeFile(path.join(anime, "Show", "01.mkv"), "episode");
  const episode = (await device.list("anime", "Show"))[0]!;
  const watched = async (since = 0) =>
    Object.fromEntries(
      (await device.sync([], since)).items.map((i) => [i.kind, i.watched]),
    );
  await device.sync([
    device.position(recording.itemId, 0, 0, 180 * minute),
    device.range(recording.itemId, 10 * minute, 175 * minute),
    device.position(episode.itemId, 0, 0, 20 * minute),
    device.range(episode.itemId, 4.5 * minute, 20 * minute),
  ]);
  assert.deepEqual(await watched(), { stream: true, anime: false });
  await device.sync([device.range(episode.itemId, 0, minute)]);
  const { cursor } = await device.sync();
  assert.deepEqual(await watched(), { stream: true, anime: true });
  // New server settings reach devices as a change; what stays equal does not.
  await restart({ watched: { ignoreStartMinutes: 5, ignoreEndMinutes: 5 } });
  assert.deepEqual(await watched(cursor), { stream: false });
  await device.sync([device.mark("markWatched", recording.itemId)]);
  assert.deepEqual(await watched(), { stream: true, anime: true });
});

test("track preferences belong to a folder and the newest choice wins", async () => {
  const a = await login();
  const b = await login();
  await addStream(a);
  const pref = (device: Device, audioLanguage: string, age: number) => ({
    type: "trackPref",
    rootId: "streams",
    folder: "channel",
    at: device.now() - age,
    choice: {
      audioLanguage,
      subtitles: {
        ja: { kind: "full", language: "en" },
        en: { kind: "off", language: null },
        "": { kind: "signs", language: null },
      },
    },
  });
  const first = await a.sync([pref(a, "ja", 5000)]);
  const { at, ...stored } = first.trackPrefs[0]!;
  assert.ok(Math.abs(at - (Date.now() - 5000)) < 3000);
  assert.deepEqual(stored, {
    rootId: "streams",
    folder: "channel",
    choice: pref(a, "ja", 0).choice,
  });
  const older = await b.sync([pref(b, "en", 60_000)], first.cursor);
  assert.deepEqual([older.trackPrefs, older.cursor], [[], first.cursor]);
  const newer = await b.sync([pref(b, "en", 0)], first.cursor);
  assert.equal(newer.trackPrefs[0]!.choice.audioLanguage, "en");
  assert.ok(newer.cursor > first.cursor);
});

test("a version 1 database keeps its logins and files, and restarts change nothing", async () => {
  const device = await login();
  await writeFile(stream("Part 1.ts"), "recording");
  await app.close();
  // Turn the data directory back into what version 1 left behind.
  const file = path.join(config.dataDirectory, "vokoma.sqlite");
  const current = new DatabaseSync(file);
  const devices = current.prepare("SELECT * FROM device").all();
  current.close();
  await rm(config.dataDirectory, { recursive: true });
  await mkdir(config.dataDirectory);
  const old = openDatabase(file, migrations.slice(0, 1));
  for (const d of devices)
    old
      .prepare(
        "INSERT INTO device(id,name,platform,refresh_hash,refresh_expires) VALUES(?,?,?,?,?)",
      )
      .run(d.id!, d.name!, d.platform!, d.refresh_hash!, d.refresh_expires!);
  old.exec(
    "INSERT INTO media_file VALUES ('old-id','streams','channel/Part 1.ts',1,'1',NULL)",
  );
  old.close();
  app = await buildApp(config);
  assert.ok((await readFile(`${file}.bak`)).length > 0);
  const [entry] = await device.list("streams", "channel");
  assert.equal(entry!.fileId, "old-id");
  const answer = await device.sync([device.position(entry!.itemId, 9)]);
  assert.equal(only(answer).kind, "stream");
  await restart();
  assert.deepEqual(stable(await device.sync()), stable(answer));
});

test("pages lose nothing while items change, and numbers are unique and grow", async () => {
  await login();
  await app.close();
  const db = openDatabase(path.join(config.dataDirectory, "vokoma.sqlite"));
  const items = new Items(db, config);
  const log = { warn: assert.fail } as never;
  const files = new Files(config, db, items, log);
  const sync = new Sync(db, items, files, 3);
  try {
    for (let i = 0; i < 10; i++)
      await writeFile(stream(`Part ${i}.ts`), "recording");
    const { entries } = await files.list("streams", "channel");
    const ids = (entries as Entry[]).map((e) => e.itemId);
    const send = (since: number, changes: object[] = []) =>
      sync.run("a", Date.now(), { since, deviceTime: Date.now(), changes });
    const position = (itemId: string, positionMs: number) => ({
      type: "position",
      itemId,
      at: Date.now(),
      positionMs,
      durationMs: null,
    });
    const pref = {
      type: "trackPref",
      rootId: "streams",
      folder: "channel",
      at: Date.now(),
      choice: { audioLanguage: "en", subtitles: {} },
    };
    const entriesOf = (a: Answer) => a.items.length + a.trackPrefs.length;
    // One transaction touches everything.
    const first = await send(0, [...ids.map((id) => position(id, 1)), pref]);
    assert.deepEqual([entriesOf(first), first.more], [3, true]);
    const numbers = db
      .prepare(
        "SELECT seq FROM item WHERE seq IS NOT NULL UNION ALL SELECT seq FROM track_pref",
      )
      .all()
      .map((row) => row.seq as number);
    assert.equal(new Set(numbers).size, 11);

    const seen = new Map<string, number>();
    const read = (answer: Answer) => {
      for (const i of answer.items) seen.set(i.itemId, i.position!.positionMs);
    };
    read(first);
    let answer = first;
    let prefs = first.trackPrefs.length;
    // Another device changes one item already read and one not yet read
    // after each of the first pages.
    for (let page = 0; answer.more; page++) {
      assert.ok(page < 20);
      if (page < 3)
        await send(Number.MAX_SAFE_INTEGER, [
          position(ids[page]!, 100 + page),
          position(ids[9 - page]!, 200 + page),
        ]);
      const next = await send(answer.cursor);
      assert.ok(next.cursor > answer.cursor);
      answer = next;
      read(answer);
      prefs += answer.trackPrefs.length;
    }
    assert.equal(prefs, 1);
    const expected = new Map(
      ids.map((id) => [id, items.state(id).position!.positionMs]),
    );
    assert.deepEqual(
      [...seen].sort(),
      [...expected].sort(),
      "the device has every item in its final state",
    );
    // A device that is ahead of the server (restored backup) starts over.
    const ahead = await send(answer.cursor + 1_000_000_000);
    assert.deepEqual([entriesOf(ahead), ahead.more], [3, true]);
  } finally {
    db.close();
    app = await buildApp(config);
  }
});

test("a request full of changes for one item is quick", async () => {
  const device = await login();
  const { itemId } = await addStream(device);
  const sent = Date.now();
  const changes = Array.from({ length: 10_000 }, (_, i) => ({
    type: "range",
    itemId,
    at: sent - 10_000 + i,
    kind: "played",
    startMs: i * 5000,
    endMs: i * 5000 + 5000,
  }));
  const body = { since: 0, deviceTime: sent, changes };
  const res = await device.send(body);
  // These are over the limit; the app has to split them.
  assert.equal(res.statusCode, 413);
  const started = performance.now();
  const half = await device.send({ ...body, changes: changes.slice(0, 7000) });
  assert.equal(half.statusCode, 200);
  assert.deepEqual(only(half.json()).ranges.length, 1);
  assert.ok(performance.now() - started < 3000);
});

test("verified overflow survives missing folders, mount outages and a local return", async () => {
  const mountPath = path.join(scratch, "mount");
  const inventoryFile = path.join(scratch, "inventory");
  config.roots[0]!.overflow = { mountPath, inventoryFile };
  const relative_path = "channel/year/part.ts";
  const local = path.join(streams, relative_path);
  const mounted = path.join(mountPath, relative_path);
  const row = {
    original_path: local,
    drive_path: "stored/" + relative_path,
    relative_path,
    size_bytes: 9,
    sha256: "a".repeat(64),
    mtime_ns: "1700000000123456789",
  };
  const publish = (...recordings: (typeof row)[]) =>
    writeFile(inventoryFile, JSON.stringify({ version: 1, recordings }));
  await publish();
  await restart();
  const d = await login();
  const roots = await app.inject({ url: "/api/roots", headers: d.headers() });
  assert.deepEqual(roots.json().roots[0], {
    id: "streams",
    name: "Streams",
    kind: "stream",
  });
  await mkdir(path.dirname(local));
  await writeFile(local, "recording");
  const [entry] = await d.list("streams", "channel/year");
  const { fileId, itemId } = entry!;
  const saved = only(
    await d.sync([d.position(itemId, 321), d.range(itemId, 0, 321)]),
  );
  const url = "/api/files/" + fileId + "/content";
  const read = (
    range?: string,
    validator?: string,
    method: "GET" | "HEAD" = "GET",
  ) =>
    app.inject({
      url,
      method,
      headers: {
        ...d.headers(),
        ...(range && { range }),
        ...(validator && { "if-range": validator }),
      },
    });
  const original = await read();
  assert.equal(original.body, "recording");
  await rename(path.join(streams, "channel"), path.join(scratch, "away"));
  await writeFile(path.join(streams, "marker"), "mounted");
  assert.equal(only(await d.sync()).file, null);
  await unlink(path.join(streams, "marker"));
  await publish(row);
  assert.equal((await d.list("streams", ""))[0]?.name, "channel");
  await rename(streams, streams + ".offline");
  // A sync can rediscover a missing item without browsing or a mounted drive.
  assert.deepEqual(only(await d.sync()), saved);
  assert.deepEqual(await d.list("streams", ""), [
    { name: "channel", type: "folder" },
  ]);
  assert.deepEqual(await d.list("streams", "channel"), [
    { name: "year", type: "folder" },
  ]);
  assert.deepEqual(await d.list("streams", "channel/year"), [entry]);
  assert.equal((await app.inject({ url })).statusCode, 401);
  const down = await read("bytes=1-2");
  assert.equal(down.statusCode, 503);
  assert.equal(down.headers["content-range"], undefined);
  assert.ok(!down.body.includes(scratch));
  await mkdir(path.dirname(mounted), { recursive: true });
  await writeFile(mounted, "short");
  assert.equal((await read()).statusCode, 503);
  await rename(mounted, mounted + ".other");
  await writeFile(mounted + ".other", "recording");
  await symlink(mounted + ".other", mounted);
  assert.equal((await read()).statusCode, 503);
  await unlink(mounted);
  await rename(mounted + ".other", mounted);
  const head = await read("bytes=1-2", undefined, "HEAD");
  assert.equal(head.statusCode, 200);
  assert.equal(head.headers["content-length"], "9");
  assert.equal(head.body, "");
  assert.notEqual(head.headers.etag, original.headers.etag);
  const part = await read("bytes=1-3", String(head.headers.etag));
  assert.equal(part.statusCode, 206);
  assert.equal(part.headers["content-range"], "bytes 1-3/9");
  assert.equal(part.body, "eco");
  assert.equal(
    (await read("bytes=1-3", String(original.headers.etag))).statusCode,
    200,
  );
  assert.equal((await read("bytes=9-")).statusCode, 416);
  assert.equal((await read("bytes=-2")).body, "ng");
  await rename(mountPath, mountPath + ".offline");
  assert.equal((await read()).statusCode, 503);
  assert.deepEqual(only(await d.sync()), saved);
  await rename(mountPath + ".offline", mountPath);
  assert.equal((await read()).body, "recording");
  await rename(streams + ".offline", streams);
  await rename(path.join(scratch, "away"), path.join(streams, "channel"));
  await writeFile(mounted, "different");
  assert.equal((await read()).body, "recording");
  assert.deepEqual(await d.list("streams", "channel/year"), [entry]);
  assert.deepEqual(only(await d.sync()), saved);
  await unlink(local);
  // A single malformed entry invalidates the entire snapshot.
  for (const bad of [
    row,
    { ...row, relative_path: "../other.ts" },
    { ...row, relative_path: "/absolute.ts" },
    { ...row, relative_path: "other\\part.ts" },
    { ...row, relative_path: "new.ts", sha256: "oops" },
    { ...row, relative_path: "new.ts", mtime_ns: "1.2" },
  ]) {
    await publish(row, bad);
    assert.equal((await read()).statusCode, 503);
  }
  await writeFile(inventoryFile, Buffer.from([0xff]));
  await writeFile(path.join(path.dirname(local), "fresh.ts"), "new");
  const [fresh] = await d.list("streams", "channel/year");
  assert.equal(fresh!.name, "fresh.ts");
  await d.sync([d.position(fresh!.itemId, 111)]);
  await writeFile(path.join(path.dirname(local), "fresh.ts"), "changed");
  await d.list("streams", "channel/year");
  const items = (await d.sync()).items;
  assert.deepEqual(
    items.find((item) => item.itemId === itemId),
    saved,
  );
  assert.equal(
    items.find((item) => item.itemId === fresh!.itemId)?.file?.sizeBytes,
    7,
  );
  await publish();
  assert.equal((await read()).statusCode, 404);
});

test(
  "cancelling overflow playback releases the mounted descriptor",
  { timeout: 10000 },
  async () => {
    const mountPath = path.join(scratch, "mount");
    const inventoryFile = path.join(scratch, "inventory");
    config.roots[0]!.overflow = { mountPath, inventoryFile };
    await mkdir(mountPath);
    const file = path.join(mountPath, "clip.ts");
    await writeFile(file, "");
    const size = 32 * 1024 * 1024;
    await truncate(file, size);
    await writeFile(
      inventoryFile,
      JSON.stringify({
        version: 1,
        recordings: [
          {
            relative_path: "clip.ts",
            original_path: "clip.ts",
            drive_path: "clip.ts",
            size_bytes: size,
            sha256: "d".repeat(64),
            mtime_ns: "1700000000000000000",
          },
        ],
      }),
    );
    await restart();
    const d = await login();
    const entry = (await d.list("streams", "")).find(
      (item) => item.name === "clip.ts",
    )!;
    const address = await app.listen({ host: "127.0.0.1", port: 0 });
    await new Promise<void>((resolve, reject) => {
      const req = get(
        address + "/api/files/" + entry.fileId + "/content",
        { headers: d.headers() },
        (response) => {
          if (response.statusCode !== 200)
            return reject(new Error("Expected playback"));
          response.once("data", () => {
            response.destroy();
            resolve();
          });
          response.on("error", reject);
        },
      );
      req.on("error", reject);
    });
    const inUse = async () => {
      const descriptors = await readdir("/proc/self/fd");
      const targets = await Promise.all(
        descriptors.map((fd) =>
          readlink("/proc/self/fd/" + fd).catch((error) => {
            if (error.code !== "ENOENT") throw error;
          }),
        ),
      );
      return targets.includes(file);
    };
    for (let i = 0; i < 100 && (await inUse()); i++) await sleep(10);
    assert.equal(await inUse(), false);
  },
);

test("overflow publication during a scan cannot publish a missing file", async () => {
  const inventoryFile = path.join(scratch, "inventory");
  config.roots[0]!.overflow = {
    inventoryFile,
    mountPath: path.join(scratch, "mount"),
  };
  await writeFile(
    inventoryFile,
    JSON.stringify({ version: 1, recordings: [] }),
  );
  const d = await login();
  const entry = await addStream(d);
  const saved = only(await d.sync([d.position(entry.itemId, 44)]));
  const before = await inventory(inventoryFile);
  const file = stream(entry.name);
  await writeFile(
    inventoryFile + ".next",
    JSON.stringify({
      version: 1,
      recordings: [
        {
          original_path: file,
          relative_path: "channel/" + entry.name,
          drive_path: entry.name,
          size_bytes: 9,
          sha256: "e".repeat(64),
          mtime_ns: "1700000000000000000",
        },
      ],
    }),
  );
  await rename(inventoryFile + ".next", inventoryFile);
  await rename(file, path.join(scratch, "moved"));
  const db = openDatabase(path.join(config.dataDirectory, "vokoma.sqlite"));
  try {
    const items = new Items(db, config);
    const files = new Files(config, db, items, app.log);
    // Supply precisely the view a sync had before the verifier renamed the inventory.
    await files["listFolder"]("streams", "channel", before);
    assert.equal(items.offered(entry.itemId)?.id, entry.fileId);
  } finally {
    db.close();
  }
  assert.deepEqual(only(await d.sync()), saved);
});

test("a missing overflow root preserves local-only siblings during listing and sync", async () => {
  const inventoryFile = path.join(scratch, "inventory");
  config.roots[0]!.overflow = {
    inventoryFile,
    mountPath: path.join(scratch, "mount"),
  };
  await writeFile(
    inventoryFile,
    JSON.stringify({
      version: 1,
      recordings: [
        {
          original_path: "other.ts",
          drive_path: "other.ts",
          relative_path: "channel/other.ts",
          size_bytes: 9,
          sha256: "a".repeat(64),
          mtime_ns: "1700000000000000000",
        },
      ],
    }),
  );
  await restart();
  const d = await login();
  const local = await addStream(d);
  const saved = only(await d.sync([d.position(local.itemId, 42)]));
  await rename(streams, streams + ".offline");
  assert.deepEqual(
    (await d.list("streams", "channel")).map((entry) => entry.name),
    ["other.ts"],
  );
  assert.deepEqual(only(await d.sync()), saved);
});

function bookmark(itemId: string, at = 100) {
  return {
    type: "bookmark",
    bookmarkId: "e481644b-310b-4bcb-887d-849e0971d230",
    itemId,
    at,
    positionMs: 42,
    name: "Opening",
    subfolder: "Favourites",
    deleted: false,
  };
}

test("bookmark changes are validated individually and cannot move between items", async () => {
  const device = await login();
  const { itemId } = await addStream(device);
  const other = await addStream(device, "Other");
  const good = bookmark(itemId, device.now());
  const result = await device.sync([
    { ...good, bookmarkId: "bad" },
    { ...good, itemId: "missing" },
    { ...good, positionMs: -1 },
    {
      ...good,
      bookmarkId: good.bookmarkId.toUpperCase(),
      deviceId: "fake",
      folder: "Anime",
    },
    { ...good, itemId: other.itemId, at: good.at + 1 },
    { ...good, name: "a".repeat(257) },
    { ...good, subfolder: "a".repeat(129) },
    { ...good, subfolder: "" },
    { ...good, deleted: 1 },
    device.position(other.itemId, 15),
  ]);
  assert.deepEqual(
    result.ignored,
    [0, 1, 2, 4, 5, 6, 7, 8].map((index) => ({
      index,
      reason: index === 1 ? "unknown_item" : "invalid",
    })),
  );
  assert.equal(
    result.items.find((i) => i.itemId === other.itemId)!.position!.positionMs,
    15,
  );
  assert.deepEqual(result.bookmarks, [
    {
      bookmarkId: good.bookmarkId,
      itemId,
      positionMs: 42,
      name: "Opening",
      subfolder: "Favourites",
      deleted: false,
      deviceId: device.id,
      at: result.bookmarks[0]!.at,
    },
  ]);
  assert.equal(result.items.find((i) => i.itemId === itemId)!.kind, "stream");
  // An older device sends only watch changes and can advance past bookmarks.
  const legacy = await device.sync(
    [device.mark("markWatched", itemId)],
    result.cursor,
  );
  assert.deepEqual(legacy.bookmarks, []);
  assert.equal(only(legacy).watched, true);
  assert.deepEqual((await device.sync()).bookmarks, result.bookmarks);
});

test("bookmark-only items survive absence, return, archive replacement and startup without watch history", async () => {
  const device = await login();
  const { itemId } = await addStream(device);
  const first = await device.sync([bookmark(itemId, device.now())]);
  assert.equal(only(first).file!.name, "Part 1.ts");
  await rename(stream("Part 1.ts"), path.join(scratch, "away"));
  const missing = await device.sync([], first.cursor);
  assert.equal(only(missing).file, null);
  assert.deepEqual((await device.sync()).bookmarks, first.bookmarks);
  await rename(path.join(scratch, "away"), stream("Part 1.ts"));
  const back = await device.sync([], missing.cursor);
  assert.equal(only(back).file!.name, "Part 1.ts");
  await rename(stream("Part 1.ts"), stream("Part 1.mkv"));
  const archive = await device.sync([], back.cursor);
  assert.equal(only(archive).file!.name, "Part 1.mkv");
  await restart({
    roots: config.roots.map((root) => ({ ...root, kind: "movie" })),
  });
  const after = await device.sync([], archive.cursor);
  const item = only(after);
  assert.equal(item.itemId, itemId);
  assert.equal(item.kind, "movie");
  assert.deepEqual(
    [
      item.position,
      item.watched,
      item.markedWatchedAt,
      item.markedUnwatchedAt,
      item.ranges,
    ],
    [null, false, null, null, []],
  );
  assert.deepEqual((await device.sync()).bookmarks, first.bookmarks);
  const db = new DatabaseSync(
    path.join(config.dataDirectory, "vokoma.sqlite"),
    { readOnly: true },
  );
  try {
    assert.deepEqual(db.prepare("SELECT * FROM item_state").all(), []);
  } finally {
    db.close();
  }
});

test("bookmark ties, reordered deletes and retries converge without consuming extra numbers", async (t) => {
  const db = openDatabase(":memory:");
  t.after(() => db.close());
  const items = new Items(db, config);
  const files = new Files(config, db, items, { warn: assert.fail } as never);
  await writeFile(stream("Clip.ts"), "fixture");
  const { itemId } = (await files.list("streams", "channel"))
    .entries[0] as Entry;
  const sync = new Sync(db, items, files);
  const send = (deviceId: string, changes: object[], since = 0, delay = 0) =>
    sync.run(deviceId, 500 + delay, {
      deviceTime: 200 + delay,
      since,
      changes,
    });
  const change = bookmark(itemId);
  const tombstone = {
    ...change,
    deleted: true,
    positionMs: 0,
    name: "",
    subfolder: null,
  };
  const removed = await send("a", [tombstone]);
  assert.equal(removed.bookmarks[0]!.at, 400);
  assert.equal(removed.bookmarks[0]!.deleted, true);
  const counter = () =>
    db.prepare("SELECT value FROM sync_counter").get()!.value;
  const before = counter();
  const retry = await send(
    "a",
    [change, tombstone, { ...change, at: 99 }],
    removed.cursor,
    50,
  );
  assert.deepEqual(retry.bookmarks, []);
  assert.equal(retry.cursor, removed.cursor);
  assert.equal(counter(), before);
  const newerDevice = await send("b", [change]);
  assert.equal(newerDevice.bookmarks[0]!.deviceId, "b");
  const other = {
    ...change,
    bookmarkId: "931e8621-71bb-489e-be7a-4e09782c2d9c",
  };
  const both = await send("b", [
    { ...change, name: "Z" },
    change,
    other,
    { ...other, name: "Z" },
  ]);
  assert.deepEqual(
    both.bookmarks.map((b) => b.name),
    ["Z", "Z"],
  );
  const deleted = await send("b", [tombstone]);
  const stale = await send("z", [{ ...change, at: 99 }], deleted.cursor);
  assert.deepEqual(stale.bookmarks, []);
  const latest = await send("a", [{ ...change, at: 101 }], deleted.cursor);
  assert.equal(latest.bookmarks[0]!.deleted, false);
});

test("one-row pages share a cursor across bookmarks, items and preferences", async (t) => {
  const db = openDatabase(":memory:");
  t.after(() => db.close());
  const items = new Items(db, config);
  const files = new Files(config, db, items, { warn: assert.fail } as never);
  await writeFile(path.join(anime, "Show", "01.mkv"), "fixture");
  const { itemId, series } = (await files.list("anime", "Show"))
    .entries[0] as Entry;
  const sync = new Sync(db, items, files, 1);
  const page = (since: number, changes: object[] = []) =>
    sync.run("a", 200, { since, deviceTime: 200, changes });
  const pref = {
    type: "trackPref",
    rootId: "anime",
    folder: "Show",
    at: 1,
    choice: { audioLanguage: null, subtitles: {} },
  };
  const first = await page(0, [
    pref,
    {
      type: "seriesTrackPref",
      itemId,
      seriesKey: series!.key,
      at: 2,
      choice: pref.choice,
    },
    bookmark(itemId),
  ]);
  const second = await page(first.cursor);
  const third = await page(second.cursor);
  const fourth = await page(third.cursor);
  assert.ok(third.cursor < fourth.cursor);
  assert.ok(first.cursor < second.cursor && second.cursor < third.cursor);
  assert.deepEqual(
    [first.more, second.more, third.more, fourth.more],
    [true, true, true, false],
  );
  const pages = [first, second, third, fourth];
  for (const p of pages)
    assert.equal(
      p.seriesTrackPrefs.length +
        p.items.length +
        p.trackPrefs.length +
        p.bookmarks.length,
      1,
    );
  assert.equal(pages.flatMap((p) => p.items)[0]!.kind, "anime");
  assert.equal(pages.flatMap((p) => p.bookmarks)[0]!.itemId, itemId);
  assert.equal(pages.flatMap((p) => p.trackPrefs)[0]!.folder, "Show");
  assert.equal(second.seriesTrackPrefs[0]!.seriesKey, series!.key);
  assert.equal((await page(fourth.cursor)).cursor, fourth.cursor);
});

test("last bookmark deletion leaves only tombstones in either write order", async (t) => {
  const db = openDatabase(":memory:");
  t.after(() => db.close());
  const items = new Items(db, config);
  const files = new Files(config, db, items, { warn: assert.fail } as never);
  await writeFile(stream("Clip.ts"), "fixture");
  const { itemId } = (await files.list("streams", "channel"))
    .entries[0] as Entry;
  const sync = new Sync(db, items, files);
  const send = (...changes: object[]) =>
    sync.run("a", 200, { since: 0, deviceTime: 200, changes });
  const first = bookmark(itemId);
  const second = {
    ...first,
    bookmarkId: "931e8621-71bb-489e-be7a-4e09782c2d9c",
  };
  const deleted = { ...first, deleted: true, at: 101 };
  await send(deleted, first);
  const early = await send();
  assert.deepEqual(early.items, []);
  assert.equal(early.bookmarks[0]!.deleted, true);
  await send(second);
  const removed = await send({ ...second, deleted: true, at: 101 });
  const late = await send();
  assert.deepEqual(late.items, early.items);
  assert.deepEqual(late.bookmarks, [
    early.bookmarks[0],
    { ...early.bookmarks[0], bookmarkId: second.bookmarkId },
  ]);
  assert.equal(late.cursor, removed.cursor);
  assert.equal(items.get(itemId)!.seq, null);
  assert.equal(items.get(itemId)!.published, null);
});

test("another live bookmark or existing watch state keeps the item published", async () => {
  const device = await login();
  const { itemId } = await addStream(device);
  const first = bookmark(itemId, device.now() - 60000);
  const second = {
    ...first,
    bookmarkId: "931e8621-71bb-489e-be7a-4e09782c2d9c",
  };
  const original = only(await device.sync([first, second]));
  const remaining = await device.sync([
    { ...first, deleted: true, at: device.now() },
  ]);
  assert.deepEqual(only(remaining), original);
  assert.equal(remaining.bookmarks.filter((b) => !b.deleted).length, 1);
  const played = only(
    await device.sync([
      device.position(itemId, 22),
      device.range(itemId, 0, 22),
    ]),
  );
  await device.sync([{ ...second, deleted: true, at: device.now() }]);
  await restart();
  const restored = await device.sync();
  assert.deepEqual(only(restored), played);
  assert.equal(restored.bookmarks.filter((b) => b.deleted).length, 2);
});

test("bookmark file checks rotate past the first ten items", async () => {
  const device = await login();
  for (let i = 0; i < 11; i++)
    await writeFile(stream(`Clip ${i}.ts`), "fixture");
  const entries = await device.list("streams", "channel");
  const initial = await device.sync(
    entries.map(({ itemId }) => ({
      ...bookmark(itemId, device.now()),
      bookmarkId: itemId,
    })),
  );
  const last = entries.sort((a, b) => (a.itemId < b.itemId ? -1 : 1)).at(-1)!;
  await rename(stream(last.name), path.join(scratch, "away"));
  const first = await device.sync([], initial.cursor);
  assert.deepEqual(first.items, []);
  const changed = only(await device.sync([], first.cursor));
  assert.equal(changed.itemId, last.itemId);
  assert.equal(changed.file, null);
});

test("series choices validate indexed evidence independently and coexist with legacy folder writes", async () => {
  const device = await login();
  const stream = await addStream(device);
  for (const name of ["Sky [One] - 01.ts", "Sky [Two] - 02.mkv"])
    await writeFile(path.join(anime, "Show", name), "fixture");
  const files = await device.list("anime", "Show");
  const one = files.find((entry) => entry.name.endsWith(".ts"))!;
  const two = files.find((entry) => entry.name.endsWith(".mkv"))!;
  const series = one.series!;
  const choice = { audioLanguage: "ja", subtitles: {} };
  const pref = {
    type: "seriesTrackPref",
    itemId: one.itemId,
    seriesKey: series.key,
    at: device.now(),
    choice,
  };
  const answer = await device.sync([
    { ...pref, itemId: stream.itemId },
    { ...pref, itemId: two.itemId },
    { ...pref, itemId: "unknown" },
    { ...pref, seriesKey: "fake" },
    { ...pref, choice: { audioLanguage: 2 } },
    pref,
    device.position(one.itemId, 20),
  ]);
  assert.deepEqual(
    answer.ignored,
    ["invalid", "invalid", "unknown_item", "invalid", "invalid"].map(
      (reason, index) => ({ index, reason }),
    ),
  );
  assert.deepEqual(only(answer).series, series);
  assert.equal(answer.seriesTrackPrefs.length, 1);
  assert.equal(answer.seriesTrackPrefs[0]!.seriesKey, series.key);
  assert.deepEqual(answer.trackPrefs, []);
  const legacy = await device.sync([
    {
      type: "trackPref",
      rootId: "anime",
      folder: "Show",
      at: device.now(),
      choice: { audioLanguage: "en", subtitles: {} },
    },
  ]);
  assert.deepEqual(legacy.seriesTrackPrefs, answer.seriesTrackPrefs);
  assert.equal(legacy.trackPrefs[0]!.choice.audioLanguage, "en");

  await unlink(path.join(anime, "Show", one.name));
  const absent = only(await device.sync());
  assert.equal(absent.file, null);
  assert.deepEqual(absent.series, series);
  const update = await device.sync([
    { ...pref, at: device.now(), choice: { ...choice, audioLanguage: "ko" } },
  ]);
  assert.deepEqual(update.ignored, []);
  assert.equal(update.seriesTrackPrefs[0]!.choice.audioLanguage, "ko");
  await writeFile(
    path.join(anime, "Show", one.name.replace(/\.ts$/, ".mkv")),
    "archive",
  );
  await restart();
  const replaced = await device.sync();
  assert.equal(only(replaced).itemId, one.itemId);
  assert.match(only(replaced).file!.name, /\.mkv$/);
  assert.deepEqual(only(replaced).series, series);
  assert.deepEqual(replaced.seriesTrackPrefs, update.seriesTrackPrefs);
});

test("startup republishes historical series descriptors once from indexed stems", async () => {
  const device = await login();
  await writeFile(path.join(anime, "Show", "Sky - 01.5.mkv"), "fixture");
  const entry = (await device.list("anime", "Show"))[0]!;
  const initial = await device.sync([bookmark(entry.itemId)]);
  await app.close();
  const db = openDatabase(path.join(config.dataDirectory, "vokoma.sqlite"));
  db.exec("UPDATE item SET published=json_remove(published,'$.series')");
  db.close();
  app = await buildApp(config);
  const refreshed = await device.sync([], initial.cursor);
  assert.deepEqual(only(refreshed).series, entry.series);
  assert.equal(entry.series!.episode, 1.5);
  await restart();
  assert.deepEqual((await device.sync([], refreshed.cursor)).items, []);
});

test("series retries use canonical subtitles, adjusted time, device and value order", async (t) => {
  const device = await login();
  await writeFile(path.join(anime, "Show", "01.mkv"), "fixture");
  const entry = (await device.list("anime", "Show"))[0]!;
  const sync = direct(t);
  const ja = { kind: "full", language: "en" };
  const en = { kind: "off", language: null };
  const send = (
    id: string,
    audioLanguage: string,
    at = 30,
    subtitles = { ja, en },
  ) =>
    sync.run(id, 100, {
      since: 0,
      deviceTime: 50,
      changes: [
        {
          type: "seriesTrackPref",
          itemId: entry.itemId,
          seriesKey: entry.series!.key,
          at,
          choice: { audioLanguage, subtitles },
        },
      ],
    });
  const first = await send("a", "ja");
  assert.equal(first.seriesTrackPrefs[0]!.at, 80);
  assert.equal((await send("a", "ja", 30, { en, ja })).cursor, first.cursor);
  assert.equal((await send("z", "ko", 29)).cursor, first.cursor);
  const next = await send("b", "en");
  assert.equal(next.seriesTrackPrefs[0]!.choice.audioLanguage, "en");
  assert.equal((await send("a", "ja")).cursor, next.cursor);
  assert.equal(
    (await send("b", "ja")).seriesTrackPrefs[0]!.choice.audioLanguage,
    "ja",
  );
});

// Plain text fixtures with synthetic cached probes. A request that tried to
// probe the content could never derive a usable duration from these files.
async function broadcastFixture(t: import("node:test").TestContext) {
  const d = await login();
  const db = openDatabase(path.join(config.dataDirectory, "vokoma.sqlite"));
  t.after(() => db.close());
  const epoch = Date.UTC(2025, 0, 1);
  const url = (id: string) => "/api/items/" + id + "/broadcast";
  const get = (id: string) =>
    app.inject({ url: url(id), headers: d.headers() });
  const probe = ({ name, fileId }: Entry, durationMs: number | null) => {
    db.prepare("UPDATE media_file SET probe=? WHERE id=?").run(
      JSON.stringify({
        name,
        fileId,
        sizeBytes: 9,
        durationMs,
        container: "mpegts",
        video: null,
        audioTracks: [],
        subtitleTracks: [],
        chapters: [],
      }),
      fileId,
    );
  };
  const add = async (
    start: number,
    duration: number | null,
    suffix = "mock_cast - Title",
    ext = "ts",
  ) => {
    const stamp = new Date(epoch + start).toISOString().replaceAll(":", "-");
    const name = `[${stamp}] ${suffix}.${ext}`;
    await writeFile(stream(name), "recording");
    await utimes(stream(name), epoch / 1000, epoch / 1000);
    const entry = (await d.list("streams", "channel")).find(
      (e) => e.name === name,
    )!;
    probe(entry, duration);
    return entry;
  };
  return { d, db, get, url, probe, add, epoch };
}

test("broadcast uses canonical archive, strict gap boundaries and stable membership", async (t) => {
  const { d, get, url, probe, add } = await broadcastFixture(t);
  const b = await add(2 * minute, minute, "Mock_Cast - Title");
  const a = await add(0, 2 * minute);
  assert.equal((await app.inject({ url: url(a.itemId) })).statusCode, 401);
  assert.equal((await get("unknown")).statusCode, 404);
  const initial = (await get(a.itemId)).json();
  assert.deepEqual(initial.parts, [
    { itemId: a.itemId, fileId: a.fileId, durationMs: 2 * minute, offsetMs: 0 },
    {
      itemId: b.itemId,
      fileId: b.fileId,
      durationMs: minute,
      offsetMs: 2 * minute,
    },
  ]);
  assert.equal(initial.durationMs, 3 * minute);
  assert.equal(
    initial.revision,
    createHash("sha256").update(JSON.stringify(initial.parts)).digest("hex"),
  );
  assert.deepEqual((await get(b.itemId)).json(), initial);
  const c = await add(13 * minute, minute);
  assert.equal((await get(c.itemId)).statusCode, 404);
  probe(b, minute + 1);
  const extended = (await get(c.itemId)).json();
  assert.equal(extended.parts[2].offsetMs, 3 * minute + 1);
  assert.notEqual(extended.revision, initial.revision);
  probe(c, minute + 1);
  const resized = (await get(c.itemId)).json();
  assert.notEqual(resized.revision, extended.revision);
  const archive = await add(0, 2 * minute, "mock_cast - Title", "mkv");
  assert.equal(archive.itemId, a.itemId);
  const current = (await get(a.itemId)).json();
  assert.notEqual(current.revision, resized.revision);
  assert.equal(current.parts.length, 3);
  assert.equal(current.parts[0].fileId, archive.fileId);
  probe(archive, null);
  await d.sync([d.position(a.itemId, 1, 0, 2 * minute)]);
  assert.equal((await get(a.itemId)).statusCode, 404);
  probe(archive, 2 * minute);
  assert.deepEqual((await get(a.itemId)).json(), current);
});

test("broadcast plays both sides of a repeated segment in full and keeps local progress", async (t) => {
  const { d, get, add, probe } = await broadcastFixture(t);
  const a = await add(0, minute);
  const start = minute - 2_125;
  const b = await add(start, minute);
  await d.sync([
    d.position(b.itemId, 500, 0, minute),
    d.range(a.itemId, 0, minute),
    d.range(b.itemId, 25_000, minute),
  ]);
  const joined = (await get(a.itemId)).json();
  assert.deepEqual(joined.parts, [
    { itemId: a.itemId, fileId: a.fileId, durationMs: minute, offsetMs: 0 },
    {
      itemId: b.itemId,
      fileId: b.fileId,
      durationMs: minute,
      offsetMs: minute,
    },
  ]);
  assert.equal(joined.durationMs, 2 * minute);
  // Missing 25 s exceeds 20% of two minutes. The repeated footage in
  // the first part must not grant credit for the start of the second.
  assert.equal(joined.watched, false);
  await d.sync([d.range(b.itemId, 0, 1_000)]);
  const after = (await get(b.itemId)).json();
  assert.deepEqual(after, { ...joined, watched: true });
  const saved = (await d.sync()).items.find((i) => i.itemId === b.itemId);
  assert.equal(saved?.position?.positionMs, 500);

  probe(a, start + 3_000);
  assert.equal((await get(b.itemId)).statusCode, 200);
  probe(a, start + 3_001);
  for (const part of [a, b])
    assert.equal((await get(part.itemId)).statusCode, 404);
});

test("broadcast refuses contained parts and overlapping title changes", async (t) => {
  const { get, add } = await broadcastFixture(t);
  const a = await add(0, minute);
  await add(minute - 2_000, 2_000);
  assert.equal((await get(a.itemId)).statusCode, 404);
  const b = await add(0, minute, "other - Title");
  await add(2 * minute, minute, "other - New");
  const c = await add(minute - 2_000, minute, "other - New");
  for (const part of [b, c])
    assert.equal((await get(part.itemId)).statusCode, 404);
});

test("broadcast refuses large overlaps, different titles, empty titles and unknown middle parts", async (t) => {
  const { get, probe, add, db } = await broadcastFixture(t);
  const a = await add(0, minute);
  const b = await add(2 * minute, minute);
  const middle = await add(minute, minute);
  probe(a, minute + 30_000);
  assert.equal((await get(b.itemId)).statusCode, 404);
  probe(a, minute);
  for (const duration of [null, 0, -1, 1.5]) {
    probe(middle, duration);
    assert.equal((await get(a.itemId)).statusCode, 404);
  }
  probe(middle, minute);
  db.prepare("UPDATE media_file SET missing=1 WHERE id=?").run(middle.fileId);
  assert.equal((await get(b.itemId)).statusCode, 404);
  const other = await add(3 * minute, minute, "mock_cast - Different");
  assert.equal((await get(other.itemId)).statusCode, 404);
  const blank = await add(0, minute, "empty - ");
  await add(minute, minute, "empty - ");
  assert.equal((await get(blank.itemId)).statusCode, 404);
  await add(minute, minute, "mock_cast - Simultaneous");
  assert.equal((await get(b.itemId)).statusCode, 404);
});

test("broadcast checks the cached predecessor used to prove a gap", async (t) => {
  const { add, get, epoch } = await broadcastFixture(t);
  const prior = await add(0, minute);
  const a = await add(15 * minute, minute);
  const b = await add(16 * minute, minute);
  const initial = (await get(a.itemId)).json();
  assert.deepEqual(
    initial.parts.map((part: Entry) => part.itemId),
    [a.itemId, b.itemId],
  );
  // The first recording grew after indexing. Its old end no longer
  // establishes a separate broadcast even though both later probes match.
  await truncate(stream(prior.name), 15 * 9);
  await utimes(stream(prior.name), epoch / 1000, epoch / 1000);
  for (const part of [a, b])
    assert.equal((await get(part.itemId)).statusCode, 404);
});

for (const order of [
  ["Different", "Title"],
  ["Title", "Different"],
]) {
  test(`broadcast rejects simultaneous continuations inserted as ${order.join(" then ")}`, async (t) => {
    const { add, get } = await broadcastFixture(t);
    const a = await add(0, minute);
    const b = await add(minute, minute);
    const parts = [a, b];
    for (const title of order)
      parts.push(await add(2 * minute, minute, "mock_cast - " + title));
    for (const part of parts)
      assert.equal((await get(part.itemId)).statusCode, 404);
  });
}

test("broadcast judges the middle once, clips excess credit and preserves revision across watch changes", async (t) => {
  const { d, add, get } = await broadcastFixture(t);
  const a = await add(0, 60 * minute);
  const b = await add(60 * minute, 60 * minute);
  await d.sync([
    d.range(a.itemId, 0, 90 * minute),
    d.range(b.itemId, 10 * minute, 60 * minute),
  ]);
  const before = (await get(a.itemId)).json();
  assert.equal(before.watched, false);
  await d.sync([d.mark("markWatched", b.itemId)]);
  const after = (await get(b.itemId)).json();
  assert.equal(after.watched, true);
  assert.equal(before.revision, after.revision);
});

test("broadcast verifies local and offline overflow metadata without retiring files", async (t) => {
  const inventoryFile = path.join(scratch, "inventory");
  config.roots[0]!.overflow = {
    inventoryFile,
    mountPath: path.join(scratch, "offline"),
  };
  const publish = (recordings: object[]) =>
    writeFile(inventoryFile, JSON.stringify({ version: 1, recordings }));
  await publish([]);
  await restart();
  const { add, get, db, epoch } = await broadcastFixture(t);
  const a = await add(0, minute);
  const b = await add(minute, minute);
  const initial = (await get(a.itemId)).json();
  assert.equal(initial.parts.length, 2);
  const local = stream(b.name);
  const row = {
    original_path: local,
    drive_path: "stored/" + b.name,
    relative_path: "channel/" + b.name,
    size_bytes: 9,
    mtime_ns: String(BigInt(epoch) * 1000000n),
    sha256: "a".repeat(64),
  };
  await publish([row]);
  await utimes(local, epoch / 1000 + 1, epoch / 1000 + 1);
  assert.equal((await get(a.itemId)).statusCode, 404);
  await rename(local, path.join(scratch, "away"));
  assert.deepEqual((await get(a.itemId)).json(), initial);
  await publish([{ ...row, size_bytes: 10 }]);
  assert.equal((await get(a.itemId)).statusCode, 404);
  await rename(inventoryFile, inventoryFile + ".old");
  assert.equal((await get(a.itemId)).statusCode, 404);
  assert.equal(
    db.prepare("SELECT missing FROM media_file WHERE id=?").get(b.fileId)!
      .missing,
    0,
  );
});

// Seed only the index. No file or directory on disk can supply a candidate.
async function candidateIndex(t: import("node:test").TestContext) {
  await restart({
    roots: [
      ...config.roots,
      ...config.roots.map((root) => ({ ...root, id: root.id + "2" })),
    ],
  });
  const device = await login();
  const db = openDatabase(path.join(config.dataDirectory, "vokoma.sqlite"));
  t.after(() => db.close());
  const items = new Items(db, config);
  const insert = db.prepare(
    "INSERT INTO media_file(id,root_id,path,size,mtime,item_id,missing) VALUES(?,?,?,?,'1',?,?)",
  );
  let count = 0;
  function add(root: string, file: string, size = 12, missing = 0) {
    const folder = file.substring(0, file.lastIndexOf("/"));
    const itemId = items.idFor(root, folder, path.posix.basename(file));
    const fileId = String(++count);
    insert.run(fileId, root, file, size, itemId, missing);
    return { itemId, fileId };
  }
  function get(itemId: string, query = "") {
    return app.inject({
      url: `/api/items/${itemId}/download-candidates${query}`,
      headers: device.headers(),
    });
  }
  async function page(itemId: string, query = "") {
    const response = await get(itemId, query);
    assert.equal(response.statusCode, 200, response.body);
    return response.json();
  }
  return { db, items, add, get, page };
}

test("download pages follow indexed seasons and editions, retaining watched episodes", async (t) => {
  const { db, items, add, get, page } = await candidateIndex(t);
  const first = add("anime", "Show/S1/Show E0.mkv");
  const anchor = add("anime", "Show/Show - 2.5.mkv");
  const next = add("anime", "Show/Season 2/Show E1.mkv");
  const other = add("anime", "Show/S1/[Other] Show E3.mkv");
  add("anime", "Show/Show E4 [Other].mkv");
  add("anime", "Show/S1/Mixed E2.mkv");
  add("anime2", "Show/S1/Show E3.mkv");
  const ineligible = [
    add("anime", "Show/S0/Show E3.mkv"),
    add("anime", "Show/Extras/Show E3.mkv"),
    add("anime", "Show/Show OVA 3.mkv"),
    add("anime", "Show/Show.mkv"),
    add("anime", "Show/Show E3.mkv", 0),
    add("anime", "Show/Show E4.mkv", 12, 1),
  ];
  transaction(db, () =>
    items.saveState(first.itemId, { ...emptyState, markedAt: 1 }),
  );
  const a = await page(anchor.itemId, "?limit=1");
  assert.deepEqual(a.scope, {
    rootId: "anime",
    kind: "anime",
    title: "Show",
    seriesKey: parseSeries("anime", "anime", "Show/Show - 2.5.mkv")!.key,
    channel: null,
  });
  assert.deepEqual(a.candidates, [
    {
      ...first,
      folder: "Show/S1",
      name: "Show E0.mkv",
      sizeBytes: 12,
      season: 1,
      episode: 0,
      startMs: null,
      watched: true,
    },
  ]);
  assert.ok(a.nextCursor);
  const query = "?cursor=" + encodeURIComponent(a.nextCursor);
  assert.equal((await get(other.itemId, query)).statusCode, 400);
  db.prepare("UPDATE media_file SET missing=1 WHERE id=?").run(first.fileId);
  const b = await page(anchor.itemId, query);
  assert.deepEqual(
    b.candidates.map((c: { itemId: string }) => c.itemId),
    [anchor.itemId, next.itemId],
  );
  assert.equal(b.candidates[0].season, null);
  assert.equal(b.candidates[0].episode, 2.5);
  assert.equal(b.candidates[1].season, 2);
  assert.equal(b.candidates[1].folder, "Show/Season 2");
  assert.equal(b.nextCursor, null);
  for (const row of [first, ...ineligible])
    assert.equal((await get(row.itemId)).statusCode, 404);
  for (const query of ["?limit=0", "?limit=101", "?cursor=bad"])
    assert.equal((await get(anchor.itemId, query)).statusCode, 400);
  const url = `/api/items/${anchor.itemId}/download-candidates`;
  assert.equal((await app.inject({ url })).statusCode, 401);
  assert.equal((await get("unknown")).statusCode, 404);
  await restart({ roots: [] });
  assert.equal((await get(anchor.itemId)).statusCode, 404);
});

test("download recordings use strict root and channel identity, never guessed broadcasts", async (t) => {
  const { db, items, add, get, page } = await candidateIndex(t);
  const stamp = "[2026-01-01T00-00-00.000Z]";
  const later = "[2026-01-01T00-00-01.000Z]";
  const anchor = add("streams", `z/${stamp} Example - Part.ts`);
  const rival = add("streams", `a/${stamp} example - Rival.mkv`);
  add("streams", `a/${stamp} example - Rival.ts`);
  const third = add("streams", `b/${stamp} example - Third.mkv`);
  const laterRival = add("streams", `a/${later} example - Rival.ts`);
  transaction(db, () => {
    items.saveState(rival.itemId, { ...emptyState, markedAt: 1 });
    items.saveState(laterRival.itemId, { ...emptyState, markedAt: 1 });
  });
  const name = `${later} EXAMPLE - Part.mkv`;
  const original = add("streams", `z/${later} EXAMPLE - Part.ts`);
  const archive = add("streams", `z/${name}`, 8);
  assert.equal(original.itemId, archive.itemId);
  add("streams2", "[2026-01-01T00-00-02.000Z] example - Part.ts");
  add("streams", "[2026-01-01T00-00-03.000Z] other - Part.ts");
  const invalid = add(
    "streams",
    "[2026-02-30T00-00-04.000Z] example - Part.ts",
  );
  assert.equal((await get(invalid.itemId)).statusCode, 404);
  const a = await page(anchor.itemId, "?limit=1");
  assert.deepEqual(a.scope, {
    kind: "stream",
    rootId: "streams",
    channel: "example",
    seriesKey: null,
    title: null,
  });
  assert.equal(a.candidates[0].itemId, anchor.itemId);
  assert.equal(a.candidates[0].fileId, anchor.fileId);
  assert.equal(a.candidates[0].watched, false);
  assert.deepEqual(a.candidates[0].variants, [
    { itemId: rival.itemId, watched: true },
    { itemId: third.itemId, watched: false },
  ]);
  const b = await page(
    anchor.itemId,
    "?cursor=" + encodeURIComponent(a.nextCursor),
  );
  assert.deepEqual(b.candidates, [
    {
      ...archive,
      folder: "z",
      name,
      sizeBytes: 8,
      season: null,
      episode: null,
      startMs: Date.UTC(2026, 0, 1, 0, 0, 1),
      variants: [{ itemId: laterRival.itemId, watched: true }],
      watched: false,
    },
  ]);
  assert.equal(b.nextCursor, null);
});

test("a new preferred archive cannot repeat a paged recording", async (t) => {
  const { add, page } = await candidateIndex(t);
  const stamp = "[2026-01-01T00-00-00.000Z]";
  const first = add("streams", `a/${stamp} example - First.ts`);
  const anchor = add("streams", "[2026-01-01T00-00-01.000Z] example - Next.ts");
  const a = await page(anchor.itemId, "?limit=1");
  assert.equal(a.candidates[0].itemId, first.itemId);
  assert.ok(a.nextCursor);
  const archive = add("streams", `z/${stamp} example - Archive.mkv`);
  const refreshed = await page(anchor.itemId, "?limit=1");
  assert.equal(refreshed.candidates[0].itemId, archive.itemId);
  assert.deepEqual(refreshed.candidates[0].variants, [
    { itemId: first.itemId, watched: false },
  ]);
  const b = await page(
    anchor.itemId,
    "?cursor=" + encodeURIComponent(a.nextCursor),
  );
  assert.equal(b.candidates.length, 1);
  assert.equal(b.candidates[0].itemId, anchor.itemId);
  assert.equal(b.candidates[0].variants, undefined);
  assert.equal(b.nextCursor, null);
});

test("candidate copy estimates require known local eligible video", async (t) => {
  const { db, items, add } = await candidateIndex(t);
  const name = "[2026-01-01T00-00-00.000Z] example - Part.ts";
  const { itemId, fileId } = add("streams", name, 100);
  const estimate = (enabled = true) =>
    downloadCandidates(db, config, items, enabled, itemId, { limit: 1 })!
      .candidates[0]!.copySize;
  const cache = (codec: string, sizeBytes = 100) =>
    db.prepare("UPDATE media_file SET probe=? WHERE id=?").run(
      JSON.stringify({
        fileId,
        name,
        sizeBytes,
        durationMs: minute,
        container: "mpegts",
        video: {
          index: 0,
          codec,
          width: 1280,
          height: 720,
          pixelFormat: "yuv420p",
          frameRate: "30/1",
        },
        audioTracks: [],
        subtitleTracks: [],
        chapters: [],
      }),
      fileId,
    );
  assert.equal(estimate(), undefined);
  cache("av1");
  assert.equal(estimate(), undefined);
  cache("h264", 99);
  assert.equal(estimate(), undefined);
  cache("h264");
  assert.equal(estimate(false), undefined);
  assert.equal(estimate(), 30);
  config.roots[0]!.overflow = {
    mountPath: path.join(scratch, "absent"),
    inventoryFile: path.join(scratch, "absent.json"),
  };
  assert.equal(estimate(), undefined);
});

function editTitle(
  device: Device,
  file: Entry,
  title: string | null,
  overrides: object = {},
) {
  return app.inject({
    method: "PUT",
    url: "/api/anime-title",
    headers: device.headers(),
    payload: {
      itemId: file.itemId,
      seriesKey: file.series?.key ?? "x".repeat(43),
      season: file.series?.season ?? null,
      title,
      ...overrides,
    },
  });
}

test("display titles follow parsed groups, including unknown-season collisions and specials", async () => {
  const other = path.join(scratch, "other");
  await mkdir(other);
  await restart({
    roots: [
      ...config.roots,
      { id: "other", name: "Other", kind: "anime", path: other },
    ],
  });
  const phone = await login();
  const desktop = await login();
  const names = [
    "Sky [S01] - 01.mkv",
    "Sky [S02] - 01.mkv",
    "Sky S00E01.mkv",
    "Sky S02E01.mkv",
    "[East] Sky - 01.mkv",
  ];
  for (const name of names) await writeFile(path.join(anime, name), "x");
  await writeFile(path.join(other, names[0]!), "x");
  const list = () => desktop.list("anime", "");
  const find = async (name: string) =>
    (await list()).find((e) => e.name === name)!;
  const first = await find(names[0]!);
  assert.equal(first.series!.season, undefined);
  const candidates = async () => {
    const res = await app.inject({
      url: `/api/items/${first.itemId}/download-candidates`,
      headers: phone.headers(),
    });
    assert.equal(res.statusCode, 200);
    return res.json();
  };
  const before = stable(
    await phone.sync([
      phone.position(first.itemId, 200),
      {
        type: "seriesTrackPref",
        itemId: first.itemId,
        seriesKey: first.series!.key,
        at: phone.now(),
        choice: { audioLanguage: "ja", subtitles: {} },
      },
    ]),
  );
  assert.equal(before.seriesTrackPrefs.length, 1);
  const downloads = await candidates();
  assert.equal(
    (await editTitle(phone, first, "  Night Sky  ")).statusCode,
    200,
  );
  assert.deepEqual(stable(await phone.sync()), before);
  assert.deepEqual(await candidates(), downloads);
  for (const [i, name] of names.entries()) {
    const entry = await find(name);
    assert.equal(entry.displayTitle, i < 2 ? "Night Sky" : null, name);
    if (i < 4) assert.equal(entry.series!.key, first.series!.key);
  }
  assert.equal((await desktop.list("other", ""))[0]!.displayTitle, null);
  const zero = await find(names[2]!);
  assert.equal(zero.series!.season, 0);
  assert.equal((await editTitle(phone, zero, "Zero")).statusCode, 200);
  assert.equal((await editTitle(phone, first, "星空")).statusCode, 200);
  await restart();
  assert.equal((await find(names[2]!)).displayTitle, "Zero");
  assert.deepEqual(await find(names[0]!), { ...first, displayTitle: "星空" });
  for (let n = 0; n < 2; n++)
    assert.equal((await editTitle(phone, first, null)).statusCode, 200);
  assert.deepEqual(await find(names[0]!), first);

  const folder = "Sky/S01";
  await mkdir(path.join(anime, folder, "OVAs"), { recursive: true });
  const episodes = async () =>
    (await desktop.list("anime", folder)).filter((e) => e.itemId);
  for (const name of ["01.mkv", "02.mkv"])
    await writeFile(path.join(anime, folder, name), "x");
  const anchor = (await episodes())[0]!;
  assert.equal((await editTitle(phone, anchor, "New Sky")).statusCode, 200);
  for (const name of ["03.mkv", "OVAs/01.mkv"])
    await writeFile(path.join(anime, folder, name), "x");
  await restart();
  assert.deepEqual(
    (await episodes()).map((e) => e.displayTitle),
    Array(3).fill("New Sky"),
  );
  const special = (await desktop.list("anime", folder + "/OVAs"))[0]!;
  assert.equal(special.series!.special, "ova");
  assert.equal(special.displayTitle, "New Sky");
});

test("display title writes require authentication, current anime evidence and exact scope", async () => {
  const phone = await login();
  await writeFile(path.join(anime, "01.mkv"), "x");
  await writeFile(path.join(anime, "Sky - 01.mkv"), "x");
  const entries = await phone.list("anime", "");
  const first = entries.find((e) => e.name.startsWith("Sky"))!;
  const unparsed = entries.find((e) => e.name === "01.mkv")!;
  const payload = {
    itemId: first.itemId,
    seriesKey: first.series!.key,
    season: null,
    title: "Sky",
  };
  assert.equal(
    (await app.inject({ method: "PUT", url: "/api/anime-title", payload }))
      .statusCode,
    401,
  );
  assert.equal((await editTitle(phone, first, "Saved")).statusCode, 200);
  for (const change of [
    { title: " " },
    { title: "a\nb" },
    { title: "a\u2028b" },
    { title: "\0" },
    { title: "\ud800" },
    { title: "x".repeat(201) },
    { title: 3 },
    { title: undefined },
    { season: undefined },
    { season: -1 },
    { extra: 1 },
  ])
    assert.equal((await editTitle(phone, first, null, change)).statusCode, 400);
  for (const change of [{ seriesKey: "x".repeat(43) }, { season: 0 }])
    assert.equal((await editTitle(phone, first, null, change)).statusCode, 409);
  for (const file of [
    unparsed,
    await addStream(phone),
    { ...first, itemId: "missing" },
  ])
    assert.equal((await editTitle(phone, file, "Invalid")).statusCode, 404);
  const roots = config.roots;
  await restart({ roots: roots.filter((r) => r.id !== "anime") });
  assert.equal((await editTitle(phone, first, null)).statusCode, 404);
  await restart({ roots });
  assert.equal(
    (await phone.list("anime", "")).find((e) => e.itemId === first.itemId)!
      .displayTitle,
    "Saved",
  );
  await unlink(path.join(anime, first.name));
  await phone.list("anime", "");
  assert.equal((await editTitle(phone, first, null)).statusCode, 404);
});

test("title snapshots converge on empty watch pages without moving the cursor", async () => {
  const phone = await login();
  const desktop = await login();
  await writeFile(path.join(anime, "Sky - 01.mkv"), "x");
  await writeFile(path.join(anime, "Sky S00E01.mkv"), "x");
  const entries = await phone.list("anime", "");
  const first = entries.find((e) => e.name === "Sky - 01.mkv")!;
  const special = entries.find((e) => e.name === "Sky S00E01.mkv")!;
  const legacy = await phone.sync([phone.position(first.itemId, 100)]);
  assert.equal("titleRevision" in legacy, false);
  assert.equal("animeTitles" in legacy, false);
  async function fetch(device: Device, titleRevision: string | null) {
    const res = await device.send({
      since: legacy.cursor,
      changes: [],
      deviceTime: device.now(),
      titleRevision,
    });
    assert.equal(res.statusCode, 200, res.body);
    const page: Answer = res.json();
    assert.equal(page.cursor, legacy.cursor);
    assert.equal(page.more, false);
    assert.deepEqual(page.items, []);
    assert.ok(page.titleRevision);
    return page;
  }
  const initial = await fetch(phone, null);
  assert.deepEqual(initial.animeTitles, []);
  let revision = initial.titleRevision!;
  for (const title of ["Night Sky", "Blue Sky", null]) {
    assert.equal((await editTitle(phone, first, title)).statusCode, 200);
    const a = await fetch(phone, revision);
    const b = await fetch(desktop, revision);
    assert.deepEqual(
      a.animeTitles,
      title === null
        ? []
        : [{ seriesKey: first.series!.key, season: null, title }],
    );
    assert.deepEqual(b.animeTitles, a.animeTitles);
    assert.equal(b.titleRevision, a.titleRevision);
    assert.notEqual(a.titleRevision, revision);
    revision = a.titleRevision!;
    assert.equal((await editTitle(phone, first, title)).statusCode, 200);
    assert.equal("animeTitles" in (await fetch(desktop, revision)), false);
  }
  assert.equal(revision, initial.titleRevision);
  assert.equal((await editTitle(phone, special, "Sky Extras")).statusCode, 200);
  const saved = await fetch(desktop, null);
  assert.deepEqual(saved.animeTitles, [
    { seriesKey: special.series!.key, season: 0, title: "Sky Extras" },
  ]);
  await restart();
  assert.equal(
    "animeTitles" in (await fetch(phone, saved.titleRevision!)),
    false,
  );
});
