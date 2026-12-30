import { test, type TestContext } from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createServer, type ServerResponse } from "node:http";
import { once } from "node:events";
import { randomUUID } from "node:crypto";
import {
  mkdir,
  open,
  mkdtemp,
  readFile,
  readdir,
  stat,
  rename,
  writeFile,
  utimes,
  rm,
} from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { setTimeout as sleep } from "node:timers/promises";
import argon2 from "argon2";
import { buildApp } from "../src/app.js";
import { configSchema } from "../src/config.js";
import { openDatabase } from "../src/db.js";
import { Assets } from "../src/chat/assets.js";
import { recording, timeline } from "../src/chat/clock.js";

const stem = "[2025-01-02T03-04-05.123Z] mock_cast - 🌠 [one] - two";
const epoch = Date.parse("2025-01-02T03:04:05.123Z");
const instant = (ms: number) => new Date(epoch + ms).toISOString();
const image = Buffer.from(
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=",
  "base64",
);

// One metadata PES per second, video starts 73 seconds into the TS clock.
// The video clock keeps ticking normally across a minute missing in wall time.
function tag(second: number, cut = 6, shift = second >= cut ? 60000 : 0) {
  const data = Buffer.alloc(188, 255);
  const pts = (73 + second) * 90000;
  data.set([
    0x47,
    0x41,
    0x44,
    0x10 + (second % 16),
    0,
    0,
    1,
    0xbd,
    0,
    178,
    128,
    128,
    5,
    33 + ((Math.floor(pts / 2 ** 30) & 7) << 1),
    pts >> 22,
    ((pts >> 14) & 254) | 1,
    pts >> 7,
    ((pts << 1) & 254) | 1,
  ]);
  data.write(
    "ID3\x04\x00\x00\x00\x00\x00\x40TXXX\x00\x00\x00\x30\x00\x00\x03\x00" +
      JSON.stringify({
        ingest_r: epoch,
        transc_r: epoch + 10000 + second * 1000 + shift,
      }),
    18,
  );
  return data;
}
async function fixture(t: TestContext) {
  const dir = await mkdtemp(path.join(tmpdir(), "vokoma-chat-"));
  const root = path.join(dir, "clips"),
    dataDirectory = path.join(dir, "data");
  await mkdir(root);
  let logs = (url: URL, res: ServerResponse) => {
    res.writeHead(404).end();
  };
  const requests: URL[] = [];
  const server = createServer((req, res) => {
    const url = new URL(req.url!, base);
    requests.push(url);
    if (url.pathname.startsWith("/channel/")) return logs(url, res);
    if (url.pathname.includes("/redirect/"))
      return res.writeHead(302, { location: "/followed" }).end();
    if (url.pathname.includes("/wrong/"))
      return res.writeHead(200, { "content-type": "text/plain" }).end(image);
    if (url.pathname.includes("/bad/"))
      return res.writeHead(200, { "content-type": "image/png" }).end("hello");
    if (url.pathname.startsWith("/emoticons/"))
      return res.writeHead(200, { "content-type": "image/png" }).end(image);
    if (url.pathname === "/v3/users/twitch/123")
      return res.end(
        JSON.stringify({
          emote_set: { emotes: [{ name: "Sky", id: "emote_1" }] },
        }),
      );
    if (url.pathname === "/3/cached/emotes/global")
      return res.end(JSON.stringify([{ code: "Wave", id: "emote_2" }]));
    res.writeHead(503).end();
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const addr = server.address();
  assert.ok(addr && typeof addr === "object");
  const base = "http://127.0.0.1:" + addr.port;
  const password = randomUUID();
  const config = configSchema.parse({
    account: { username: "tester", passwordHash: await argon2.hash(password) },
    tokenSecret: randomUUID(),
    roots: [{ id: "s", kind: "stream", name: "Clips", path: root }],
    dataDirectory,
    chat: { rustlogUrl: base },
  });
  let app: Awaited<ReturnType<typeof buildApp>>;
  let authorization = "";
  const start = async () => {
    app = await buildApp(config, {
      chatFetch: (input, init) => {
        const url = new URL(String(input));
        return fetch(base + url.pathname + url.search, init);
      },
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
    server.close();
    await rm(dir, { recursive: true, force: true });
  });
  await start();
  const get = (url: string, auth = true) =>
    app.inject({ method: "GET", url, headers: auth ? { authorization } : {} });
  const clip = async (
    format: string,
    name = stem + "." + format,
    gap = false,
    rollback = false,
  ) => {
    const file = path.join(root, name);
    execFileSync("ffmpeg", [
      "-v",
      "error",
      "-f",
      "lavfi",
      "-i",
      "color=size=64x48:rate=5:duration=12",
      ...(gap
        ? ["-vf", "setpts=PTS+10/TB*gte(T\\,6)", "-fps_mode", "passthrough"]
        : []),
      "-c:v",
      "libx264",
      "-threads",
      "1",
      "-bf",
      "0",
      ...(format === "ts"
        ? ["-muxdelay", "0", "-output_ts_offset", "73", "-f", "mpegts"]
        : format === "mp4"
          ? ["-f", "mp4"]
          : []),
      file,
    ]);
    if (format === "ts") {
      const bytes = await readFile(file),
        parts: Buffer[] = [];
      let pos = 0;
      for (let i = 0; i < 12; i++) {
        const end = Math.floor((bytes.length * (i + 1)) / 12 / 188) * 188;
        parts.push(bytes.subarray(pos, end));
        if (rollback && i === 4) parts.push(Buffer.from([1, 2, 3]));
        parts.push(
          rollback
            ? tag(i, 4, i < 4 ? 0 : i < 8 ? 5000 : 2000)
            : tag(gap && i >= 6 ? i + 10 : i),
        );
        pos = end;
      }
      await writeFile(file, Buffer.concat(parts));
    }
    await utimes(file, epoch / 1000, epoch / 1000);
    const entries = (await get("/api/roots/s/entries")).json().entries;
    return (
      "/api/files/" +
      entries.find((e: { name: string }) => e.name === name).fileId +
      "/chat"
    );
  };
  async function until(url: string, state: string) {
    for (let i = 0; i < 100; i++) {
      const res = await get(url);
      assert.equal(res.statusCode, 200, res.body);
      if (res.json().state === state) return res.json();
      await sleep(30);
    }
    assert.fail((await get(url)).body);
  }
  return {
    get,
    previews: (url: string) =>
      app.inject({
        method: "POST",
        url: url.replace(/\/chat$/, "/previews"),
        headers: { authorization },
      }),
    config,
    root,
    clip,
    until,
    requests,
    dataDirectory,
    respond: (fn: typeof logs) => (logs = fn),
    restart: async (change?: (db: ReturnType<typeof openDatabase>) => void) => {
      await app.close();
      if (change) {
        const db = openDatabase(path.join(dataDirectory, "vokoma.sqlite"));
        change(db);
        db.close();
      }
      await start();
    },
  };
}

test("only the downloader's UTC prefix and a valid login identify a channel", () => {
  assert.deepEqual(recording(stem), {
    channel: "mock_cast",
    start: epoch,
    title: "🌠 [one] - two",
  });
  assert.equal(recording(stem.replace("_", ".")), undefined);
  assert.equal(recording(stem.replace("Z", "")), undefined);
  assert.equal(recording(stem.replace("01-02", "02-31")), undefined);
});

test("ID3 gap, IRC pieces, service outage, deletion, archive reuse and rebuilding from the item clock", async (t) => {
  const f = await fixture(t);
  const url = await f.clip("ts");
  const rows = [
    {
      timestamp: instant(78000),
      raw: "@id=b;system-msg=Gift\\ssub;login=spark :irc.example USERNOTICE #mock_cast :Thanks",
    },
    { timestamp: instant(30000), raw: ":skip PRIVMSG #mock_cast :gap" },
    {
      timestamp: instant(11000),
      raw: "@id=a;room-id=123;badges=subscriber/1;color=#123456;display-name=Spark;emotes=99:2-4;reply-parent-msg-id=z;reply-parent-msg-body=Go\\snow :spark!x PRIVMSG #mock_cast :😀 Pop Sky Wave Plain",
    },
    {
      timestamp: instant(79000),
      raw: "@target-msg-id=a :irc.example CLEARMSG #mock_cast :gone",
    },
  ];
  f.respond((url, res) => {
    assert.equal(url.searchParams.get("json"), "true");
    assert.equal(url.pathname, "/channel/mock_cast");
    res.end(JSON.stringify({ messages: rows }));
  });
  const query = "/messages?fromMs=0&toMs=12000";
  for (const endpoint of [url, url + query, "/api/chat/images/twitch/99"])
    assert.equal((await f.get(endpoint, false)).statusCode, 401);
  assert.equal(
    (await f.get(url + "/messages?fromMs=1&toMs=300002")).statusCode,
    400,
  );
  assert.deepEqual((await f.until(url, "ready")).heatmap, [1, 1, 0]);
  assert.deepEqual(
    f.requests.map((u) => [
      u.searchParams.get("from"),
      u.searchParams.get("to"),
    ]),
    [
      [instant(10000), instant(16000)],
      [instant(76000), instant(82000)],
    ],
  );
  const messages = (await f.get(url + query)).json();
  assert.deepEqual(
    messages.map((m: { positionMs: number }) => m.positionMs),
    [1000, 8000],
  );
  assert.deepEqual(
    messages[0].pieces.map((p: { image: string | null }) => p.image),
    [
      null,
      "/api/chat/images/twitch/99",
      null,
      "/api/chat/images/7tv/emote_1",
      null,
      "/api/chat/images/bttv/emote_2",
      null,
    ],
  );
  assert.equal(messages[0].replyParent.text, "Go now");
  assert.equal(messages[0].deleted, true);
  assert.equal(messages[0].login, "spark");
  assert.equal(messages[1].pieces[0].text, "Gift sub Thanks");
  const count = f.requests.length;
  const archive = await f.clip("mkv");
  assert.deepEqual((await f.get(archive + query)).json(), messages);
  assert.equal(f.requests.length, count);
  await f.restart((db) => db.exec("DELETE FROM job WHERE kind='chat'"));
  await f.until(archive, "ready");
  assert.deepEqual((await f.get(archive + query)).json(), messages);
});

test("404 is empty, failure retries after restart, MP4 under a ts name uses UTC", async (t) => {
  const f = await fixture(t);
  const url = await f.clip("mp4", stem + ".ts");
  f.respond((url, res) => {
    res.writeHead(500).end();
  });
  await f.until(url, "failed");
  assert.equal(f.requests[0]!.searchParams.get("from"), instant(0));
  await f.restart((db) =>
    db.exec("UPDATE job SET finished_at=0 WHERE kind='chat'"),
  );
  await f.until(url, "failed");
  assert.equal(f.requests.length, 2);
  f.respond((url, res) => {
    res.writeHead(404).end();
  });
  await f.restart((db) => {
    assert.equal(
      db.prepare("SELECT retry_ms FROM chat").get()!.retry_ms,
      600000,
    );
    db.exec("UPDATE job SET state='running' WHERE kind='chat'");
  });
  await f.until(url, "none");
  assert.equal(f.requests.length, 3);
  assert.deepEqual(await readdir(path.join(f.dataDirectory, "chat")), [
    "images",
  ]);
  await f.restart((db) =>
    db.exec("UPDATE job SET finished_at=0 WHERE kind='chat'"),
  );
  await f.until(url, "none");
  assert.equal(f.requests.length, 4);
});

test("image allowlist, redirect refusal, type, signature and disk cache", async (t) => {
  const f = await fixture(t);
  const prefix = "/api/chat/images/";
  for (const input of ["twitch/a.b", "twitch/a%2Fb", "unknown/test"])
    assert.equal((await f.get(prefix + input)).statusCode, 400);
  assert.equal(f.requests.length, 0);
  for (const input of ["redirect", "wrong", "bad"])
    assert.equal((await f.get(prefix + "twitch/" + input)).statusCode, 404);
  assert.equal(f.requests.length, 3);
  assert.deepEqual((await f.get(prefix + "twitch/good")).rawPayload, image);
  await f.restart();
  assert.deepEqual((await f.get(prefix + "twitch/good")).rawPayload, image);
  assert.equal(f.requests.length, 4);
});

test("shutdown halfway through a download never publishes a partial transcript", async (t) => {
  const f = await fixture(t);
  const file = await f.clip("ts");
  const waiting = Promise.withResolvers<void>();
  let requests = 0;
  f.respond((url, res) => {
    requests++;
    if (requests === 2) {
      waiting.resolve();
      return;
    }
    res.end(
      JSON.stringify({
        messages: [
          {
            timestamp: instant(11500),
            raw: ":first PRIVMSG #mock_cast :message",
          },
        ],
      }),
    );
  });
  assert.equal((await f.get(file)).json().state, "preparing");
  await waiting.promise;
  assert.deepEqual(
    (await f.get(file + "/messages?fromMs=0&toMs=5000")).json(),
    [],
  );
  await f.restart();
  assert.deepEqual((await f.until(file, "ready")).heatmap, [1, 0, 0]);
  assert.equal(requests, 4);
  const names = await readdir(path.join(f.dataDirectory, "chat"));
  assert.equal(names.filter((n) => n.endsWith(".gz")).length, 1);
  assert.ok(!names.some((n) => n.endsWith(".part")));
});

test("previews use only this part's ready chat without requesting logs", async (t) => {
  const f = await fixture(t);
  const url = await f.clip("ts", stem + ".ts", true);
  const other = await f.clip("ts", stem.replace("05.123", "35.123") + ".ts");
  const jobs = () => {
    const db = openDatabase(path.join(f.dataDirectory, "vokoma.sqlite"));
    try {
      return db.prepare("SELECT * FROM chat").all().length;
    } finally {
      db.close();
    }
  };
  const pending = await f.previews(url);
  assert.equal(jobs(), 0);
  assert.equal(pending.statusCode, 200);
  assert.ok(!("chatSpikes" in pending.json()));
  assert.equal(f.requests.length, 0);
  f.respond((_, res) => {
    const messages = Array.from({ length: 10 }, (_, i) => ({
      timestamp: instant(88000 + i),
      raw: `@id=m${i} :mock PRIVMSG #mock_cast :here`,
    }));
    res.end(JSON.stringify({ messages }));
  });
  const ready = await f.until(url, "ready");
  assert.deepEqual(ready.chatSpikes, [{ startMs: 0, endMs: 20000 }]);
  const requests = f.requests.length;
  assert.deepEqual((await f.previews(url)).json().chatSpikes, ready.chatSpikes);
  assert.ok(!("chatSpikes" in (await f.previews(other)).json()));
  assert.equal(jobs(), 1);
  assert.equal(f.requests.length, requests);
});

test("a break in video PTS keeps the player's positions after the break", async (t) => {
  const f = await fixture(t);
  const url = await f.clip("ts", stem + ".ts", true);
  f.respond((url, res) => {
    res.end(
      JSON.stringify({
        messages: [18000, 88000].map((ms) => ({
          timestamp: instant(ms),
          raw: ":mock PRIVMSG #mock_cast :here",
        })),
      }),
    );
  });
  assert.deepEqual((await f.until(url, "ready")).heatmap, [0, 1, 0, 1, 0]);
  const messages = (await f.get(url + "/messages?fromMs=0&toMs=22000")).json();
  assert.deepEqual(
    messages.map((m: { positionMs: number }) => m.positionMs),
    [8000, 18000],
  );
});

test("seeking across a 40 MB metadata gap locates a clock change between the initial samples without reading the entire recording", async (t) => {
  const dir = await mkdtemp(path.join(tmpdir(), "vokoma-clock-"));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const file = path.join(dir, "generated.ts");
  execFileSync("ffmpeg", [
    "-v",
    "error",
    "-f",
    "lavfi",
    "-i",
    "color=size=64x48:rate=5:duration=2",
    "-c:v",
    "libx264",
    "-threads",
    "1",
    "-bf",
    "0",
    "-muxdelay",
    "0",
    "-output_ts_offset",
    "73",
    file,
  ]);
  const handle = await open(file, "r+");
  try {
    // Sparse fixture. Only the header, video origin and ID3 packets occupy disk.
    const stride = 4000 * 188;
    for (let i = 0; i < 600; i++)
      if (i < 275 || i >= 330)
        await handle.write(
          Buffer.concat([tag(i, 215), Buffer.from([0x47])]),
          0,
          189,
          stride * (i + 1),
        );
    const size = (await handle.stat()).size;
    const reader = t.mock.method(handle, "read");
    const map = await timeline(handle, size, 600000);
    assert.equal(map.length, 2);
    assert.equal(map[0]!.offset, epoch + 10000);
    assert.equal(map[1]!.offset, epoch + 70000);
    assert.ok(Math.abs(map[1]!.at - 215000) <= 3000);
    const bytes = reader.mock.calls.reduce(
      (n, c) => n + Number(c.arguments[2]),
      0,
    );
    assert.ok(bytes < size / 4);
  } finally {
    await handle.close();
  }
});

test("frozen ingest, shifted packet grid and rising then falling offsets never replay messages", async (t) => {
  const f = await fixture(t);
  const url = await f.clip("ts", stem + ".ts", false, true);
  const rows = [11000, 19500, 20500, 22500].map((ms) => ({
    timestamp: instant(ms),
    raw: `@id=m${ms} :mock PRIVMSG #mock_cast :line\u2028two\u2029three`,
  }));
  f.respond((url, res) => {
    res.end(
      JSON.stringify({
        messages: [
          ...rows,
          rows[0],
          { raw: "broken", timestamp: instant(11000) },
          null,
        ],
      }),
    );
  });
  await f.until(url, "ready");
  assert.deepEqual(
    f.requests.map((u) => [
      u.searchParams.get("from"),
      u.searchParams.get("to"),
    ]),
    [
      [instant(10000), instant(14000)],
      [instant(19000), instant(20000)],
      [instant(20000), instant(24000)],
    ],
  );
  const messages = (await f.get(url + "/messages?fromMs=0&toMs=12000")).json();
  assert.deepEqual(
    messages.map((m: { positionMs: number }) => m.positionMs),
    [1000, 4500, 8500, 10500],
  );
  assert.equal(messages[0].pieces[0].text, "line\u2028two\u2029three");
});

test("a damaged chat image is replaced, and cache write failure still serves the image", async (t) => {
  const f = await fixture(t);
  const dir = path.join(f.dataDirectory, "chat", "images");
  const url = "/api/chat/images/twitch/cache";
  assert.deepEqual((await f.get(url)).rawPayload, image);
  const file = path.join(dir, "twitch-cache.img");
  await writeFile(file, "damaged");
  assert.deepEqual((await f.get(url)).rawPayload, image);
  assert.deepEqual(await readFile(file), image);
  await mkdir(path.join(dir, "twitch-blocked.part"));
  assert.deepEqual(
    (await f.get("/api/chat/images/twitch/blocked")).rawPayload,
    image,
  );
  assert.equal(f.requests.length, 3);
});

test("slow first load is bounded and stale emotes stay available during refresh", async (t) => {
  const blocked = Promise.withResolvers<Response>();
  const refreshing = Promise.withResolvers<Response>();
  const warnings: string[] = [];
  let refresh = false;
  const assets = new Assets(
    async (input) => {
      const url = String(input);
      if (url.endsWith("emotes/global"))
        return refresh
          ? refreshing.promise
          : Response.json([{ code: "Wave", id: "w" }]);
      if (url.endsWith("emote-sets/global")) return blocked.promise;
      if (url.endsWith("set/global")) return Response.json({ sets: {} });
      return new Response(null, { status: 404 });
    },
    undefined,
    (name) => warnings.push(name),
  );
  const started = Date.now();
  const first = await assets.sets("mock_cast", "123");
  assert.ok(Date.now() - started < 3500);
  assert.ok(first.emotes.has("Wave"));
  blocked.resolve(Response.json({ emotes: [] }));
  await sleep(5);
  refresh = true;
  t.mock.method(Date, "now", () => started + 7 * 3600000);
  const old = await Promise.race([
    assets.sets("mock_cast", "123"),
    sleep(200).then(() => null),
  ]);
  refreshing.resolve(Response.json([]));
  assert.ok(old?.emotes.has("Wave"));
  assert.deepEqual(warnings, []);
});

test("polling an unfinished file leaves the probe cache empty", async (t) => {
  const f = await fixture(t);
  const url = await f.clip("mkv");
  const file = path.join(f.root, stem + ".mkv");
  for (let i = 0; i < 3; i++) {
    await utimes(file, new Date(), new Date());
    assert.equal((await f.get(url)).json().state, "preparing");
  }
  await f.restart((db) =>
    assert.equal(db.prepare("SELECT probe FROM media_file").get()!.probe, null),
  );
  assert.equal(f.requests.length, 0);
});

test("a recording being watched retries before its long delay ends", async (t) => {
  const f = await fixture(t);
  const url = await f.clip("mkv");
  f.respond((url, res) => {
    res.writeHead(500).end();
  });
  await f.until(url, "failed");
  await f.restart((db) => {
    db.prepare("UPDATE job SET finished_at=? WHERE kind='chat'").run(
      Date.now() - 600000,
    );
    db.exec("UPDATE chat SET retry_ms=86400000");
  });
  f.respond((url, res) => {
    res.writeHead(404).end();
  });
  await sleep(200);
  assert.equal(f.requests.length, 1);
  await f.until(url, "none");
  assert.equal(f.requests.length, 2);
});

test("an answer without a single readable row is a failure, not an empty chat", async (t) => {
  const f = await fixture(t);
  const url = await f.clip("mkv");
  f.respond((url, res) => {
    res.end(JSON.stringify({ messages: [{ changed: true }] }));
  });
  await f.until(url, "failed");
});

test("chat that is ready stays available while the file still counts as growing", async (t) => {
  const f = await fixture(t);
  const url = await f.clip("mkv");
  f.respond((url, res) => {
    res.end(
      JSON.stringify({
        messages: [
          {
            timestamp: instant(3000),
            raw: ":mock PRIVMSG #mock_cast :here",
          },
        ],
      }),
    );
  });
  await f.until(url, "ready");
  const now = new Date();
  await utimes(path.join(f.root, stem + ".mkv"), now, now);
  assert.equal((await f.get(url)).json().state, "ready");
});

test("overflow uses the original clock for preparation and reuses chat across moves", async (t) => {
  const f = await fixture(t);
  const chat = await f.clip("ts");
  const name = stem + ".ts";
  const file = path.join(f.root, name);
  const { size, mtimeNs } = await stat(file, { bigint: true });
  const mountPath = path.join(f.dataDirectory, "remote");
  const inventoryFile = path.join(f.dataDirectory, "inventory");
  f.config.roots[0]!.overflow = { mountPath, inventoryFile };
  await mkdir(mountPath);
  const remote = path.join(mountPath, name);
  await rename(file, remote);
  await utimes(remote, new Date(), new Date());
  await writeFile(
    inventoryFile,
    JSON.stringify({
      version: 1,
      recordings: [
        {
          original_path: file,
          drive_path: name,
          relative_path: name,
          size_bytes: Number(size),
          sha256: "b".repeat(64),
          mtime_ns: String(mtimeNs),
        },
      ],
    }),
  );
  await f.restart();
  f.respond((url, res) =>
    res.end(
      JSON.stringify({
        messages: [
          { timestamp: instant(11000), raw: ":mock PRIVMSG #mock_cast :hello" },
        ],
      }),
    ),
  );
  const query = chat + "/messages?fromMs=0&toMs=12000";
  await f.until(chat, "ready");
  const messages = (await f.get(query)).json();
  assert.equal(messages[0].positionMs, 1000);
  const count = f.requests.length;
  await rename(remote, remote + ".offline");
  assert.deepEqual((await f.get(query)).json(), messages);
  await rename(remote + ".offline", file);
  await utimes(file, epoch / 1000, epoch / 1000);
  assert.deepEqual((await f.get(query)).json(), messages);
  assert.equal(f.requests.length, count);
});

test("overflow archive inherits ready TS messages without a mount", async (t) => {
  const f = await fixture(t);
  const ts = await f.clip("ts");
  f.respond((url, res) =>
    res.end(
      JSON.stringify({
        messages: [
          { timestamp: instant(11000), raw: ":mock PRIVMSG #mock_cast :hello" },
        ],
      }),
    ),
  );
  const ready = await f.until(ts, "ready");
  const query = "/messages?fromMs=0&toMs=12000";
  const messages = (await f.get(ts + query)).json();
  assert.equal(messages[0].positionMs, 1000);
  // Restart also refreshes badge and emote sets. Only transcript requests
  // would mean the inherited cache was missed.
  const transcripts = () =>
    f.requests.filter((url) => url.pathname.startsWith("/channel/")).length;
  const count = transcripts();
  const name = stem + ".mkv";
  const archive = await f.clip("mkv");
  const file = path.join(f.root, name);
  const { size, mtimeNs } = await stat(file, { bigint: true });
  const inventoryFile = path.join(f.dataDirectory, "inventory");
  f.config.roots[0]!.overflow = {
    mountPath: path.join(f.dataDirectory, "absent"),
    inventoryFile,
  };
  await writeFile(
    inventoryFile,
    JSON.stringify({
      version: 1,
      recordings: [
        {
          original_path: file,
          drive_path: name,
          relative_path: name,
          size_bytes: Number(size),
          sha256: "c".repeat(64),
          mtime_ns: String(mtimeNs),
        },
      ],
    }),
  );
  await rename(file, path.join(f.dataDirectory, "away.mkv"));
  await rename(
    path.join(f.root, stem + ".ts"),
    path.join(f.dataDirectory, "away.ts"),
  );
  await f.restart();
  const listing = await f.get("/api/roots/s/entries");
  assert.equal(listing.json().entries.length, 1);
  assert.deepEqual((await f.get(archive)).json(), ready);
  assert.deepEqual((await f.get(archive + query)).json(), messages);
  assert.equal(transcripts(), count);
});
