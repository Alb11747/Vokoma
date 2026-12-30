import { test, type TestContext } from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import {
  mkdir,
  mkdtemp,
  open,
  readFile,
  readdir,
  rename,
  rm,
  stat,
  utimes,
  writeFile,
} from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { setTimeout as sleep } from "node:timers/promises";
import argon2 from "argon2";
import { buildApp } from "../src/app.js";
import { configSchema } from "../src/config.js";
import { openDatabase } from "../src/db.js";
import {
  archiveOf,
  Archives,
  parseArchives,
  placeChapters,
  type Archive,
} from "../src/streams/archives.js";

const hour = 3600_000;
const created = Date.parse("2025-03-04T05:06:10Z");
const archive = (more: Partial<Archive> = {}): Archive => ({
  id: "1001",
  broadcastId: "9001",
  channel: "mock_cast",
  createdAt: new Date(created).toISOString(),
  lengthMs: 3 * hour,
  chapters: [
    { startMs: 0, durationMs: hour, title: "Sky Garden" },
    { startMs: hour, durationMs: hour, title: "Ending" },
    { startMs: 2 * hour, durationMs: hour, title: "Paper Boats" },
  ],
  ...more,
});
const name = (start: number, title = "Title") =>
  `[${new Date(start).toISOString().replaceAll(":", "-")}] mock_cast - ${title}`;

test("a recording belongs to the one archive during which it started", () => {
  const a = archive();
  const at = (ms: number, archives = [a], channel = "mock_cast") =>
    archiveOf(archives, { channel, start: created + ms })?.id;
  assert.equal(at(-2500), "1001");
  assert.equal(at(-15_000), "1001");
  assert.equal(at(-15_001), undefined);
  assert.equal(at(2 * hour), "1001");
  assert.equal(at(3 * hour), undefined);
  assert.equal(at(0, [a], "other_cast"), undefined);
  // The next broadcast started within seconds, so both are possible.
  const b = archive({
    id: "1002",
    createdAt: new Date(created + 3 * hour + 5000).toISOString(),
  });
  assert.equal(at(3 * hour - 5000, [a, b]), undefined);
  assert.equal(at(3 * hour - 20_000, [a, b]), "1001");
  assert.equal(at(3 * hour + 3000, [a, b]), "1002");
});

test("chapters move to their places in the recording", () => {
  const start = created - 2500;
  assert.deepEqual(placeChapters(archive(), start, 3 * hour + 6000), [
    { startMs: 0, endMs: hour + 2500, title: "Sky Garden" },
    { startMs: hour + 2500, endMs: 2 * hour + 2500, title: "Ending" },
    { startMs: 2 * hour + 2500, endMs: 3 * hour + 2500, title: "Paper Boats" },
  ]);
  // The first part is missing.
  assert.deepEqual(placeChapters(archive(), created + 1.5 * hour, 1.5 * hour), [
    { startMs: 0, endMs: hour / 2, title: "Ending" },
    { startMs: hour / 2, endMs: 1.5 * hour, title: "Paper Boats" },
  ]);
});

test("a recording must last until the archive ends or the next one starts", () => {
  const places = (duration: number, next?: number) =>
    placeChapters(archive(), created, duration, next).length;
  for (const sign of [-1, 1]) {
    assert.equal(places(3 * hour + sign * 30_000), 3);
    assert.equal(places(3 * hour + sign * 30_001), 0);
    assert.equal(places(1.5 * hour + sign * 30_000, created + 1.5 * hour), 2);
    assert.equal(places(1.5 * hour + sign * 30_001, created + 1.5 * hour), 0);
  }
  assert.equal(places(1.5 * hour), 0);
});

test("a middle part proves nothing about an interruption before it", () => {
  // Twitch left out 5 minutes without a stream, so the chapter at 1:00 of the
  // archive is really at 1:05.
  const part = (at: number, next: number) =>
    placeChapters(archive(), created + at, next - at, created + next);
  assert.deepEqual(part(0.75 * hour, 1.5 * hour), []);
  assert.deepEqual(part(15_001, 1.5 * hour), []);
  for (const at of [-15_000, 15_000])
    assert.equal(part(at, 1.5 * hour).length, 2);
});

const node = ({ id, createdAt, lengthMs, chapters }: Archive, more = {}) => ({
  node: {
    id,
    createdAt,
    lengthSeconds: lengthMs / 1000,
    status: "RECORDED",
    broadcastIdentifier: { id: "9001" },
    moments: {
      edges: chapters.map((c) => ({
        node: {
          positionMilliseconds: c.startMs,
          durationMilliseconds: c.durationMs,
          description: c.title,
        },
      })),
    },
    ...more,
  },
});
const answer = (...edges: unknown[]) => ({
  data: { user: { videos: { edges } } },
  extensions: {},
});

test("an answer counts as a whole, but not every archive in it must be sound", () => {
  const good = node(archive());
  assert.deepEqual(parseArchives(answer(good), "mock_cast"), {
    archives: [archive()],
    skipped: 0,
  });
  const running = node(archive({ id: "1002" }), { status: "RECORDING" });
  assert.deepEqual(
    parseArchives(
      answer(
        null,
        { node: null },
        node(archive({ id: "1003" }), { moments: null }),
        node(archive({ id: "../1004" })),
        node(archive({ id: "1005" }), { createdAt: "yesterday" }),
        running,
        good,
      ),
      "mock_cast",
    ),
    { archives: [archive()], skipped: 5 },
  );
  for (const bad of [
    { ...answer(good), errors: [{ message: "service timeout" }] },
    { data: { user: null } },
    { data: { user: { videos: null } } },
    {},
    null,
  ])
    assert.throws(() => parseArchives(bad, "mock_cast"));
});

async function library(t: TestContext) {
  const dataDirectory = await mkdtemp(path.join(tmpdir(), "vokoma-archives-"));
  const file = path.join(dataDirectory, "stream-archives.json");
  const db = openDatabase(":memory:");
  const add = (itemName: string, kind = "stream") =>
    db
      .prepare(
        "INSERT INTO item(id,root_id,folder,name,kind) VALUES(?,'s','',?,?)",
      )
      .run(randomUUID(), itemName, kind);
  add(name(created));
  let reply: () => Response | Promise<Response> = () => Response.json(answer());
  const asked: { variables: { login: string } }[] = [];
  const warnings: unknown[] = [];
  const open = (streamChapters = true) => {
    const archives = new Archives(
      { dataDirectory, streamChapters } as never,
      db,
      { warn: (...args: unknown[]) => warnings.push(args) } as never,
      async (url, init) => {
        assert.equal(String(url), "https://gql.twitch.tv/gql");
        assert.equal(new Headers(init!.headers).get("authorization"), null);
        asked.push(JSON.parse(String(init!.body)));
        // Like fetch, end with an error when the server stops.
        const stopped = new Promise<never>((_, reject) =>
          init!.signal!.addEventListener("abort", () =>
            reject(new Error("aborted")),
          ),
        );
        return Promise.race([stopped, (async () => reply())()]);
      },
    );
    t.after(() => archives.close());
    return archives;
  };
  t.after(async () => {
    db.close();
    await rm(dataDirectory, { recursive: true, force: true });
  });
  return {
    db,
    file,
    add,
    open,
    asked,
    warnings,
    folder: () => readdir(dataDirectory),
    reply: (next: typeof reply) => (reply = next),
    saved: async () =>
      JSON.parse(await readFile(file, "utf8")).archives as Archive[],
  };
}

test("archives are asked for once per channel and stay when Twitch drops them", async (t) => {
  const f = await library(t);
  f.add(name(created + 24 * hour));
  f.add("[2025-03-04T05-06-10.000Z] other_cast - Title");
  f.add("Mock Show S01E01", "anime");
  f.reply(() => Response.json(answer(node(archive()))));
  const archives = f.open();
  await archives.start();
  await archives.update();
  assert.deepEqual(f.asked.map((body) => body.variables.login).sort(), [
    "mock_cast",
    "other_cast",
  ]);
  assert.equal((await stat(f.file)).mode & 0o777, 0o600);
  assert.deepEqual(await f.folder(), ["stream-archives.json"]);
  // Later answers lack the archive, or only its chapters.
  f.reply(() => Response.json(answer()));
  await archives.update();
  assert.equal((await f.saved()).length, 1);
  f.reply(() => Response.json(answer(node(archive({ chapters: [] })))));
  await archives.update();
  assert.equal((await f.saved())[0]!.chapters.length, 3);
  assert.deepEqual(f.warnings, []);
});

test("an untitled chapter is left out, not its archive", async (t) => {
  const f = await library(t);
  const { chapters } = archive();
  chapters[1]!.title = "";
  const missing = node(archive({ id: "1002", chapters }));
  Object.assign(missing.node.moments.edges[1]!.node, { description: null });
  f.reply(() => Response.json(answer(node(archive({ chapters })), missing)));
  const archives = f.open();
  await archives.start();
  await archives.update();
  assert.deepEqual(f.warnings, []);
  const saved = await f.saved();
  assert.deepEqual(
    saved.map((a) => a.chapters),
    [chapters, chapters],
  );
  assert.deepEqual(
    placeChapters(saved[0]!, created, 3 * hour).map((c) => c.title),
    ["Sky Garden", "Paper Boats"],
  );
  // It must also load again.
  await f.open().start();
});

test("an archive keeps the channel name of its recordings", async (t) => {
  const f = await library(t);
  f.reply(() => Response.json(answer(node(archive()))));
  const archives = f.open();
  await archives.start();
  await archives.update();
  // Renamed: Twitch knows only the new name, also for the old archives.
  f.add("[2025-04-04T05-06-10.000Z] new_cast - Title");
  f.reply(() =>
    f.asked.at(-1)!.variables.login === "new_cast"
      ? Response.json(answer(node(archive()), node(archive({ id: "1002" }))))
      : Response.json({ data: { user: null } }),
  );
  await archives.update();
  assert.deepEqual(
    (await f.saved()).map((a) => a.channel),
    ["mock_cast", "new_cast"],
  );
});

test("an update replaces the saved file by a complete one", async (t) => {
  const f = await library(t);
  f.reply(() => Response.json(answer(node(archive()))));
  const archives = f.open();
  await archives.start();
  await archives.update();
  const before = await readFile(f.file, "utf8");
  // Whoever has the old file open, like a backup, still reads all of it.
  const reader = await open(f.file);
  try {
    f.reply(() => Response.json(answer(node(archive({ id: "1002" })))));
    await archives.update();
    assert.equal((await f.saved()).length, 2);
    assert.equal(await reader.readFile("utf8"), before);
  } finally {
    await reader.close();
  }
});

test("a first answer waits for a running update, but only if it could help", async (t) => {
  const f = await library(t);
  const later = created + 24 * hour;
  f.add(name(later));
  f.add(name(created + 48 * hour));
  f.add("Mock Show S01E01", "anime");
  const metadata = async () => ({ durationMs: 3 * hour }) as never;
  const ids = f.db.prepare("SELECT id FROM item ORDER BY rowid").all();
  for (const [i, { id }] of ids.entries())
    f.db
      .prepare(
        "INSERT INTO media_file(id,root_id,path,size,mtime,probe,item_id) VALUES(?,'s',?,1,'2','{}',?)",
      )
      .run("f" + i, "file" + i, id!);
  const at = (id: string, start: number, more = {}) =>
    archive({ id, createdAt: new Date(start).toISOString(), ...more });
  await writeFile(
    f.file,
    JSON.stringify({
      version: 1,
      archives: [
        at("1", created),
        at("2", created + 48 * hour, { chapters: [] }),
      ],
    }),
  );
  let release!: (response: Response) => void;
  const hold = () =>
    f.reply(() => new Promise<Response>((resolve) => (release = resolve)));
  hold();
  const archives = f.open();
  await archives.start();
  const count = async (id: string) =>
    (await archives.chapters(id, metadata)).length;
  // These would never settle if they waited.
  assert.equal(await count("f0"), 3);
  assert.equal(await count("f2"), 0, "its archive has no chapters");
  assert.equal(await count("f3"), 0, "not a recording");
  assert.equal(archives.cached("f1", "1:2"), undefined);
  // A failed update still leads to an answer.
  const failed = count("f1");
  release(new Response("busy", { status: 503 }));
  assert.equal(await failed, 0);
  f.reply(() => new Response("busy", { status: 503 }));
  await archives.update();
  hold();
  const updated = archives.update();
  const waiting = count("f1");
  release(Response.json(answer(node(at("3", later)))));
  assert.equal(await waiting, 3);
  await updated;
  // So does stopping the server.
  f.add(name(created + 72 * hour));
  f.db.exec(
    "UPDATE media_file SET item_id=(SELECT id FROM item ORDER BY rowid DESC LIMIT 1) WHERE id='f1'",
  );
  hold();
  void archives.update();
  const stopped = count("f1");
  await archives.close();
  assert.equal(await stopped, 0);
});

test("a small fault that lasts does not hide a complete failure", async (t) => {
  const f = await library(t);
  f.reply(() => Response.json(answer(null, node(archive()))));
  const archives = f.open();
  await archives.start();
  await archives.update();
  await archives.update();
  f.reply(() => new Response("busy", { status: 503 }));
  await archives.update();
  await archives.update();
  assert.deepEqual(
    f.warnings.map((args) => (args as unknown[])[0]),
    [
      { failed: 0, skipped: 1 },
      { failed: 1, skipped: 0 },
    ],
  );
});

test("failures keep what is saved and are logged once, without the channel", async (t) => {
  const f = await library(t);
  f.reply(() => Response.json(answer(node(archive()))));
  const archives = f.open();
  await archives.start();
  await archives.update();
  const before = await readFile(f.file, "utf8");
  const changed = node(archive({ lengthMs: hour }));
  for (const reply of [
    () => new Response("busy", { status: 503 }),
    () => new Response("<html>"),
    () => Response.json({ ...answer(changed), errors: [{ message: "part" }] }),
    () => {
      throw new Error("offline");
    },
  ]) {
    f.reply(reply);
    await archives.update();
    assert.equal(await readFile(f.file, "utf8"), before);
  }
  assert.equal(f.warnings.length, 1);
  assert.doesNotMatch(JSON.stringify(f.warnings), /mock_cast|gql/);
  // One bad entry does not hold back the others.
  f.reply(() => Response.json(answer(null, changed)));
  await archives.update();
  assert.equal((await f.saved())[0]!.lengthMs, hour);
  assert.equal(f.warnings.length, 2);
  f.reply(() => Response.json(answer(changed)));
  await archives.update();
  f.reply(() => new Response("busy", { status: 503 }));
  await archives.update();
  assert.equal(f.warnings.length, 3);
});

test("a file placed before the first start is kept and extended", async (t) => {
  const f = await library(t);
  const placed = archive({ id: "7", createdAt: "2025-01-01T00:00:00Z" });
  await writeFile(f.file, JSON.stringify({ version: 1, archives: [placed] }));
  f.reply(() => Response.json(answer(node(archive()))));
  const archives = f.open();
  await archives.start();
  await archives.update();
  assert.deepEqual(await f.saved(), [placed, archive()]);
});

test("an unreadable file is never replaced, and nothing is asked when off", async (t) => {
  const f = await library(t);
  for (const content of ["", '{"version":2,"archives":[]}']) {
    await writeFile(f.file, content);
    await assert.rejects(f.open().start());
    assert.equal(await readFile(f.file, "utf8"), content);
  }
  await f.open(false).start();
  assert.deepEqual(f.asked, []);
});

test("a recording has its chapters from the first play on, also on another drive", async (t) => {
  const dir = await mkdtemp(path.join(tmpdir(), "vokoma-archives-"));
  const root = path.join(dir, "media"),
    mountPath = path.join(dir, "mount"),
    inventoryFile = path.join(dir, "inventory"),
    dataDirectory = path.join(dir, "data");
  for (const folder of [root, mountPath, dataDirectory]) await mkdir(folder);
  const inventory = (...recordings: unknown[]) =>
    writeFile(inventoryFile, JSON.stringify({ version: 1, recordings }));
  await inventory();
  const clip = async (start: number, seconds: number, extension = "ts") => {
    const file = path.join(root, name(start) + "." + extension);
    execFileSync("ffmpeg", [
      ...["-v", "error", "-f", "lavfi", "-i", "sine=duration=" + seconds],
      ...["-c:a", "aac", "-b:a", "16k", file],
    ]);
    const time = Date.now() / 1000 - 3600;
    await utimes(file, time, time);
    return file;
  };
  const start = created - 2000;
  const first = await clip(start, 100);
  // Cut off after 100 s; the rest is in a second recording.
  const second = await clip(start + 101_000, 60);
  await clip(created - 48 * hour, 5);
  await writeFile(
    path.join(dataDirectory, "stream-archives.json"),
    JSON.stringify({
      version: 1,
      archives: [
        archive({
          lengthMs: 156_000,
          chapters: [
            { startMs: 0, durationMs: 40_000, title: "Sky Garden" },
            { startMs: 40_000, durationMs: 80_000, title: "Ending" },
            { startMs: 120_000, durationMs: 36_000, title: "Paper Boats" },
          ],
        }),
      ],
    }),
  );
  const password = randomUUID();
  const settings = {
    account: { username: "tester", passwordHash: await argon2.hash(password) },
    tokenSecret: randomUUID(),
    dataDirectory,
    copies: { minFreeGB: 0, device: path.join(dir, "none") },
    previews: { minFreeGB: 0 },
    roots: [
      {
        id: "s",
        kind: "stream",
        name: "Clips",
        path: root,
        overflow: { mountPath, inventoryFile },
      },
    ],
  };
  let app: Awaited<ReturnType<typeof buildApp>> | undefined;
  let authorization = "";
  const run = async (streamChapters?: boolean) => {
    await app?.close();
    app = await buildApp(configSchema.parse({ ...settings, streamChapters }), {
      chatFetch: async () => new Response("offline", { status: 503 }),
    });
    const login = await app.inject({
      method: "POST",
      url: "/api/auth/login",
      payload: {
        username: "tester",
        password,
        platform: "test",
        deviceName: "fixture",
      },
    });
    authorization = "Bearer " + login.json().accessToken;
  };
  t.after(async () => {
    await app?.close();
    await rm(dir, { recursive: true, force: true });
  });
  const send = (url: string, method: "GET" | "POST" = "GET") =>
    app!.inject({ url, method, headers: { authorization } });
  const chapters = async (id: string) =>
    (await send(`/api/files/${id}/chapters`)).json().chapters;

  await run(true);
  const list = async () =>
    (await send("/api/roots/s/entries")).json().entries as {
      name: string;
      fileId: string;
      durationMs: number | null;
    }[];
  const entries = await list();
  const idOf = (file: string) =>
    entries.find((e) => e.name === path.basename(file))!.fileId;
  assert.ok(entries.every((e) => !e.durationMs));
  const a = idOf(first),
    b = idOf(second);
  const ofFirst = await chapters(a);
  assert.deepEqual(
    ofFirst.map((c: { title: string }) => c.title),
    ["Sky Garden", "Ending"],
  );
  assert.equal(ofFirst[1].startMs, 42_000);
  const ofSecond = await chapters(b);
  assert.deepEqual(
    ofSecond.map((c: { startMs: number; title: string }) => [
      c.startMs,
      c.title,
    ]),
    [
      [0, "Ending"],
      [21_000, "Paper Boats"],
    ],
  );
  // Neither asked for nor read without an archive.
  const older = entries.find((e) => e.fileId !== a && e.fileId !== b)!;
  assert.deepEqual(await chapters(older.fileId), []);
  assert.ok(!(await list()).find((e) => e.fileId === older.fileId)!.durationMs);
  assert.equal((await send("/api/files/unknown/chapters")).statusCode, 404);
  assert.equal(
    (await app!.inject({ url: `/api/files/${a}/chapters` })).statusCode,
    401,
  );

  // A download keeps the answer about its previews.
  let previews;
  for (let i = 0; previews?.state !== "ready" && i < 200; i++) {
    if (i) await sleep(100);
    previews = (await send(`/api/files/${b}/previews`, "POST")).json();
  }
  assert.equal(previews.state, "ready");
  assert.deepEqual(previews.streamChapters, ofSecond);

  // The second recording is gone, but it still tells why the first ends.
  await rm(second);
  await list();
  assert.deepEqual(await chapters(a), ofFirst);

  // Moved to the other drive: read before, so the mount is not needed.
  const { size, mtimeNs } = await stat(first, { bigint: true });
  const moved = path.basename(first);
  await rename(first, path.join(mountPath, moved));
  await inventory({
    original_path: first,
    drive_path: moved,
    relative_path: moved,
    size_bytes: Number(size),
    mtime_ns: String(mtimeNs),
    sha256: "a".repeat(64),
  });
  await rename(mountPath, mountPath + "-offline");
  await list();
  assert.deepEqual(await chapters(a), ofFirst);
  // Never read, so it needs the mount once.
  const db = openDatabase(path.join(dataDirectory, "vokoma.sqlite"));
  db.prepare("UPDATE media_file SET probe=NULL WHERE id=?").run(a);
  db.close();
  assert.equal((await send(`/api/files/${a}/chapters`)).statusCode, 503);
  await rename(mountPath + "-offline", mountPath);
  assert.deepEqual(await chapters(a), ofFirst);

  // Off by default.
  await run();
  assert.deepEqual(await chapters(a), []);
});

test("an archived copy with the same name has the same chapters", async (t) => {
  const f = await library(t);
  await writeFile(
    f.file,
    JSON.stringify({ version: 1, archives: [archive()] }),
  );
  const archives = f.open();
  await archives.start();
  const db = (archives as unknown as { db: ReturnType<typeof openDatabase> })
    .db;
  const { id } = db.prepare("SELECT id FROM item").get() as { id: string };
  for (const extension of ["ts", "mkv"])
    db.prepare(
      "INSERT INTO media_file(id,root_id,path,size,mtime,probe,item_id) VALUES(?,'s',?,1,'2',?,?)",
    ).run(
      extension,
      name(created) + "." + extension,
      JSON.stringify({ durationMs: 3 * hour }),
      id,
    );
  const ts = archives.cached("ts", "1:2");
  assert.equal(ts?.length, 3);
  assert.deepEqual(archives.cached("mkv", "1:2"), ts);
  // The file has changed since it was read.
  assert.equal(archives.cached("ts", "1:3"), undefined);
  // A recording without a duration.
  assert.deepEqual(
    await archives.chapters("ts", async () => ({ durationMs: null }) as never),
    [],
  );
});
