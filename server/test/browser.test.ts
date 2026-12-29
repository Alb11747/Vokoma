import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { after, before, test } from "node:test";
import { setImmediate } from "node:timers/promises";
import argon2 from "argon2";
import { buildApp } from "../src/app.js";
import { configSchema } from "../src/config.js";
import { openDatabase } from "../src/db.js";
import { Files } from "../src/library/files.js";
import { Copies } from "../src/media/copies.js";
import { Sync } from "../src/sync/sync.js";

const origin = "https://example.invalid";
const login = "/api/auth/login";
const session = "/api/auth/session";
const logout = "/api/auth/logout";
const credentials = { username: "fixture", password: "fixture +&%=" };
const native = { ...credentials, deviceName: "fixture", platform: "web" };
const form = { "content-type": "application/x-www-form-urlencoded" };
const payload = new URLSearchParams(credentials).toString();
const year = 365 * 24 * 60 * 60 * 1000;
let scratch: string;
let app: Awaited<ReturnType<typeof buildApp>>;
let db: ReturnType<typeof openDatabase>;

before(async () => {
  scratch = await mkdtemp(path.join(tmpdir(), "vokoma-browser-"));
  const root = path.join(scratch, "media");
  await mkdir(root);
  await writeFile(path.join(root, "fixture.mp4"), "0123456789");
  const config = configSchema.parse({
    dataDirectory: path.join(scratch, "data"),
    account: {
      username: credentials.username,
      passwordHash: await argon2.hash(credentials.password),
    },
    tokenSecret: randomBytes(32).toString("hex"),
    roots: [{ id: "media", name: "Media", kind: "anime", path: root }],
    browserOrigin: origin,
  });
  app = await buildApp(config);
  db = openDatabase(path.join(config.dataDirectory, "vokoma.sqlite"));
});
after(async () => {
  db?.close();
  await app?.close();
  if (scratch) await rm(scratch, { recursive: true, force: true });
});

async function signIn(previous?: string) {
  const response = await app.inject({
    method: "POST",
    url: login,
    headers: { ...form, origin, ...(previous && { cookie: previous }) },
    payload,
  });
  assert.equal(response.statusCode, 303);
  assert.equal(response.headers.location, "/");
  assert.equal(response.body, "");
  assert.equal(response.headers["cache-control"], "private, no-store");
  const issued = String(response.headers["set-cookie"]);
  assert.match(
    issued,
    /^__Host-vokoma=[\w-]{43}; Max-Age=31536000; Path=\/; Secure; HttpOnly; SameSite=Strict$/,
  );
  const cookie = issued.split(";")[0]!;
  const identity = await app.inject({ url: session, headers: { cookie } });
  assert.equal(identity.statusCode, 200);
  const { deviceId } = identity.json();
  assert.equal(typeof deviceId, "string");
  assert.deepEqual(identity.json(), { deviceId });
  return { cookie, deviceId, issued };
}

test("browser mode requires a configured canonical origin", async () => {
  for (const invalid of [
    "http://example.invalid",
    origin + "/",
    origin + ":443",
    origin + "/page",
    "https://",
  ])
    assert.equal(
      configSchema.shape.browserOrigin.safeParse(invalid).success,
      false,
    );
  const disabled = await buildApp(
    configSchema.parse({
      dataDirectory: ".",
      account: { username: "fixture", passwordHash: "$argon2id$fixture" },
      tokenSecret: randomBytes(32).toString("hex"),
      roots: [],
    }),
    { contractOnly: true },
  );
  try {
    const { cookie } = await signIn();
    const result = await disabled.inject({
      method: "POST",
      url: login,
      headers: { ...form, origin },
      payload,
    });
    assert.equal(result.statusCode, 403);
    assert.equal(
      (await disabled.inject({ url: session, headers: { cookie } })).statusCode,
      403,
    );
  } finally {
    await disabled.close();
  }
});

test("origin and credential checks precede renewal or mutation", async () => {
  const { cookie, deviceId } = await signIn();
  for (const headers of [
    {},
    { origin: "null" },
    { origin: origin + ".invalid" },
    { origin, "sec-fetch-site": "cross-site" },
    { origin, "sec-fetch-site": "same-site" },
  ]) {
    for (const request of [
      { url: login, headers: { ...form, ...headers }, payload },
      { url: logout, headers: { cookie, ...headers } },
    ]) {
      const res = await app.inject({ method: "POST", ...request });
      assert.equal(res.statusCode, 403);
      assert.equal(res.headers["set-cookie"], undefined);
    }
    if (headers.origin) {
      const res = await app.inject({
        url: session,
        headers: { cookie, ...headers },
      });
      assert.equal(res.statusCode, 403);
      assert.equal(res.headers["set-cookie"], undefined);
    }
  }
  for (const headers of [
    { cookie: cookie + "; " + cookie },
    { cookie, authorization: "Basic invalid" },
    { cookie, authorization: "Bearer invalid" },
    { cookie: "__Host-vokoma=" },
  ]) {
    const res = await app.inject({ url: "/api/roots", headers });
    assert.equal(res.statusCode, 401);
    assert.equal(res.headers["set-cookie"], undefined);
  }
  const sync = (headers: Record<string, string>) =>
    app.inject({
      method: "POST",
      url: "/api/sync",
      headers,
      payload: { since: 0, deviceTime: Date.now(), changes: [] },
    });
  assert.equal((await sync({ cookie })).statusCode, 403);
  const bound = { cookie, origin, "x-vokoma-device": deviceId };
  assert.equal((await sync(bound)).statusCode, 200);
  const res = await app.inject({
    method: "POST",
    url: logout,
    headers: bound,
  });
  assert.equal(res.statusCode, 204);
  assert.match(
    String(res.headers["set-cookie"]),
    /^__Host-vokoma=; Max-Age=0;/,
  );
  const replay = await app.inject({ url: session, headers: { cookie } });
  assert.equal(replay.statusCode, 401);
});

test("browser metadata blocks JSON login even without a cookie", async () => {
  for (const headers of [
    { origin },
    { origin: "null" },
    { origin: origin + ".invalid" },
    { "sec-fetch-site": "same-origin" },
    { "sec-fetch-mode": "cors" },
  ]) {
    const response = await app.inject({
      method: "POST",
      url: login,
      headers,
      payload: native,
    });
    assert.equal(response.statusCode, 403);
    assert.equal(response.headers["set-cookie"], undefined);
    assert.doesNotMatch(response.body, /fixture|accessToken|refreshToken/);
  }
});

test("bad credentials and failed device creation preserve the current session", async () => {
  const { cookie, deviceId } = await signIn();
  const attempt = (body: string) =>
    app.inject({
      method: "POST",
      url: login,
      headers: { ...form, origin, cookie },
      payload: body,
    });
  const wrong = await attempt("username=fixture&password=wrong");
  assert.equal(wrong.statusCode, 401);
  assert.equal(wrong.headers["set-cookie"], undefined);
  const current = () => app.inject({ url: session, headers: { cookie } });
  assert.deepEqual((await current()).json(), { deviceId });
  db.exec(`CREATE TRIGGER fail_login BEFORE INSERT ON device
           BEGIN SELECT RAISE(ABORT, 'fixture insertion failure'); END`);
  try {
    const failed = await attempt(payload);
    assert.equal(failed.statusCode, 500);
    assert.equal(failed.headers["set-cookie"], undefined);
    assert.deepEqual((await current()).json(), { deviceId });
  } finally {
    db.exec("DROP TRIGGER fail_login");
  }
});

test("a stale tab cannot sync or sign out the replacement device", async (t) => {
  const old = await signIn();
  const { cookie, deviceId } = await signIn(old.cookie);
  const run = t.mock.method(Sync.prototype, "run");
  // Make a mistaken renewal visible even immediately after login.
  db.prepare("UPDATE device SET refresh_expires=? WHERE id=?").run(
    Date.now() + 60_000,
    deviceId,
  );
  for (const headers of [
    { cookie, origin },
    { cookie, origin, "x-vokoma-device": old.deviceId },
  ]) {
    for (const request of [
      { url: logout },
      {
        url: "/api/sync",
        payload: { since: 0, deviceTime: Date.now(), changes: [] },
      },
    ]) {
      const response = await app.inject({
        method: "POST",
        headers,
        ...request,
      });
      assert.equal(response.statusCode, 401);
      assert.equal(response.headers["set-cookie"], undefined);
    }
  }
  assert.equal(run.mock.callCount(), 0);
  const current = await app.inject({ url: session, headers: { cookie } });
  assert.deepEqual(current.json(), { deviceId });
});

for (const reason of ["replaced", "expired"]) {
  test(`sync rejects a session ${reason} during file refresh`, async (t) => {
    const { cookie, deviceId } = await signIn();
    const list = await app.inject({
      url: "/api/roots/media/entries",
      headers: { cookie },
    });
    const { itemId } = list.json().entries[0];
    const position = db.prepare(
      "SELECT position_ms FROM item_state WHERE item_id=?",
    );
    const before = position.get(itemId);
    const started = Promise.withResolvers<void>();
    const resume = Promise.withResolvers<void>();
    t.mock.method(Files.prototype, "refresh", () => {
      started.resolve();
      return resume.promise;
    });
    const at = Date.now();
    const pending = app.inject({
      method: "POST",
      url: "/api/sync",
      headers: { cookie, origin, "x-vokoma-device": deviceId },
      payload: {
        since: 0,
        deviceTime: at,
        changes: [
          { type: "position", itemId, at, positionMs: 500, durationMs: 1000 },
        ],
      },
    });
    await Promise.race([
      started.promise,
      pending.then(() => assert.fail("Sync did not reach file refresh")),
    ]);
    try {
      if (reason === "replaced") await signIn(cookie);
      else
        db.prepare("UPDATE device SET refresh_expires=? WHERE id=?").run(
          Date.now(),
          deviceId,
        );
    } finally {
      resume.resolve();
    }
    const result = await pending;
    assert.equal(result.statusCode, 401);
    assert.equal(result.headers["set-cookie"], undefined);
    assert.deepEqual(position.get(itemId), before);
  });
}

test("browser logout clears the cookie before delayed copy cleanup finishes", async (t) => {
  const { cookie, deviceId } = await signIn();
  const started = Promise.withResolvers<void>();
  const resume = Promise.withResolvers<void>();
  const sweep = t.mock.method(Copies.prototype, "sweep", () => {
    started.resolve();
    return resume.promise;
  });
  const pending = app.inject({
    method: "POST",
    url: logout,
    headers: { cookie, origin, "x-vokoma-device": deviceId },
  });
  try {
    // Once the sweep starts, allow injection to deliver the completed
    // response. A handler waiting on the sweep would still be blocked.
    const response = await Promise.race([
      pending,
      started.promise.then(() => setImmediate()),
    ]);
    assert.ok(response);
    assert.equal(response.statusCode, 204);
    assert.match(
      String(response.headers["set-cookie"]),
      /^__Host-vokoma=; Max-Age=0;/,
    );
    assert.equal(sweep.mock.callCount(), 1);
    const replay = await app.inject({ url: session, headers: { cookie } });
    assert.equal(replay.statusCode, 401);
    await signIn();
  } finally {
    resume.resolve();
    await pending;
  }
});

test("re-login retires only the presented device before a delayed response renews", async (t) => {
  const old = await signIn();
  const other = await signIn();
  const sweep = t.mock.method(Copies.prototype, "sweep");
  const started = Promise.withResolvers<void>();
  const resume = Promise.withResolvers<void>();
  const list = Files.prototype.list;
  t.mock.method(
    Files.prototype,
    "list",
    async function (this: Files, root: string, folder: string) {
      started.resolve();
      await resume.promise;
      return list.call(this, root, folder);
    },
  );
  db.prepare("UPDATE device SET refresh_expires=? WHERE id=?").run(
    Date.now() + 60_000,
    old.deviceId,
  );
  const pending = app.inject({
    url: "/api/roots/media/entries",
    headers: { cookie: old.cookie },
  });
  await Promise.race([
    started.promise,
    pending.then(() => assert.fail("Listing did not reach the barrier")),
  ]);
  try {
    const replacement = await signIn(old.cookie);
    assert.notEqual(replacement.deviceId, old.deviceId);
    assert.notEqual(replacement.cookie, old.cookie);
    assert.ok(sweep.mock.callCount() > 0);
    const read = (cookie: string) =>
      app.inject({ url: session, headers: { cookie } });
    assert.equal((await read(old.cookie)).statusCode, 401);
    assert.equal((await read(other.cookie)).statusCode, 200);
    assert.equal((await read(replacement.cookie)).statusCode, 200);
  } finally {
    resume.resolve();
  }
  const delayed = await pending;
  assert.equal(delayed.statusCode, 200);
  assert.equal(delayed.headers["set-cookie"], undefined);
});

test("range and HEAD requests renew a stable session, expiry and CLI revocation stop it", async (t) => {
  const { cookie, deviceId, issued } = await signIn();
  const list = await app.inject({
    url: "/api/roots/media/entries",
    headers: { cookie },
  });
  const url = `/api/files/${list.json().entries[0].fileId}/content`;
  const expire = db.prepare("UPDATE device SET refresh_expires=? WHERE id=?");
  expire.run(Date.now() + 60_000, deviceId);
  const start = Date.now();
  t.mock.timers.enable({ apis: ["Date"], now: start });
  const [head, part, beyond] = await Promise.all(
    [
      { method: "HEAD", range: "bytes=0-1" },
      { method: "GET", range: "bytes=2-4" },
      { method: "GET", range: "bytes=10-" },
    ].map(({ method, range }) =>
      app.inject({ method, url, headers: { cookie, range } }),
    ),
  );
  assert.equal(head!.statusCode, 200);
  assert.equal(head!.headers["content-type"], "video/mp4");
  assert.equal(head!.body, "");
  assert.equal(part!.statusCode, 206);
  assert.equal(part!.headers["content-type"], "video/mp4");
  assert.equal(part!.body, "234");
  assert.equal(beyond!.statusCode, 416);
  assert.match(String(beyond!.headers["content-type"]), /^application\/json/);
  assert.equal(beyond!.headers["content-range"], "bytes */10");
  const burst = [head!, part!, beyond!];
  for (const response of burst)
    assert.equal(response.headers["cache-control"], "private, no-store");
  assert.deepEqual(
    burst
      .filter((response) => response.headers["set-cookie"])
      .map((response) => String(response.headers["set-cookie"])),
    [issued],
  );
  t.mock.timers.tick(1000);
  const next = await app.inject({
    url,
    headers: { cookie, range: "bytes=0-1" },
  });
  assert.equal(next.statusCode, 206);
  assert.equal(String(next.headers["set-cookie"]), issued);
  const row = db
    .prepare("SELECT refresh_expires FROM device WHERE id=?")
    .get(deviceId) as { refresh_expires: number };
  assert.equal(row.refresh_expires, Date.now() + year);
  expire.run(Date.now(), deviceId);
  const denied = await app.inject({ url, headers: { cookie } });
  assert.equal(denied.statusCode, 401);
  assert.equal(denied.headers["set-cookie"], undefined);
  const other = await signIn();
  db.prepare("UPDATE device SET revoked=1 WHERE id=?").run(other.deviceId);
  const revoked = await app.inject({ url, headers: { cookie: other.cookie } });
  assert.equal(revoked.statusCode, 401);
});

test("rollback-safe digest isolation in both directions, independent of platform", async () => {
  const { cookie, deviceId } = await signIn();
  const token = cookie.split("=")[1]!;
  const digest = createHash("sha256").update(token).digest("hex");
  const row = db
    .prepare(
      "SELECT refresh_hash, previous_refresh_hash FROM device WHERE id=?",
    )
    .get(deviceId) as {
    refresh_hash: string;
    previous_refresh_hash: string | null;
  };
  assert.equal(row.refresh_hash, "web:" + digest);
  assert.equal(row.previous_refresh_hash, null);
  // The old refresh handler looks up this exact bare hash, even on rollback.
  assert.equal(
    db.prepare("SELECT id FROM device WHERE refresh_hash=?").get(digest),
    undefined,
  );
  const refresh = (refreshToken: string) =>
    app.inject({
      method: "POST",
      url: "/api/auth/refresh",
      payload: { refreshToken },
    });
  assert.equal((await refresh(token)).statusCode, 401);
  const loginResult = await app.inject({
    method: "POST",
    url: login,
    payload: native,
  });
  assert.equal(loginResult.statusCode, 200);
  assert.equal(loginResult.headers["set-cookie"], undefined);
  const { accessToken, refreshToken } = loginResult.json();
  const authorization = "Bearer " + accessToken;
  for (const headers of [
    { cookie: "__Host-vokoma=" + refreshToken },
    { cookie, authorization },
    { authorization },
  ])
    assert.equal((await app.inject({ url: session, headers })).statusCode, 401);
  assert.equal((await refresh(refreshToken)).statusCode, 200);
});

test("form failures never echo fields and share the native limiter", async () => {
  const html = "text/html,application/xhtml+xml,*/*;q=0.8";
  const wrong = "username=fixture&password=secret-marker";
  const post = (body: string, accept: string, source = origin) =>
    app.inject({
      method: "POST",
      url: login,
      headers: { ...form, origin: source, accept },
      payload: body,
    });
  const duplicate = await post(payload + "&password=secret-marker", html);
  assert.equal(duplicate.statusCode, 400);
  assert.doesNotMatch(duplicate.body, /fixture|secret-marker/);
  const foreign = await post(wrong, html, "null");
  assert.equal(foreign.statusCode, 403);
  assert.equal(foreign.headers.location, undefined);
  assert.equal(foreign.json().error.code, "forbidden");
  const invalid = await post(wrong, html);
  assert.equal(invalid.statusCode, 303);
  assert.equal(invalid.headers.location, "/login.html#invalid");
  assert.equal(invalid.headers["set-cookie"], undefined);
  assert.equal(invalid.body, "");
  for (const accept of [
    "application/json",
    "*/*",
    "text/html;q=0, */*",
    "text/html-extra",
  ]) {
    const failure = await post(wrong, accept);
    assert.equal(failure.statusCode, 401);
    assert.equal(failure.json().error.code, "invalid_credentials");
    assert.doesNotMatch(failure.body, /fixture|secret-marker/);
    assert.equal(failure.headers["set-cookie"], undefined);
  }
  const blocked = await post(payload, "text/html");
  assert.equal(blocked.statusCode, 303);
  assert.equal(blocked.headers.location, "/login.html#limited");
  assert.equal(blocked.headers["set-cookie"], undefined);
  assert.equal(blocked.body, "");
  assert.equal((await post(payload, "application/json")).statusCode, 429);
  const limited = await app.inject({
    method: "POST",
    url: login,
    headers: { accept: html },
    payload: native,
  });
  assert.equal(limited.statusCode, 429);
  assert.equal(limited.json().error.code, "rate_limited");
});
