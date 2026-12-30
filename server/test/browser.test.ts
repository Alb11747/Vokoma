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

import {
  Browser,
  TestKey,
  origin,
  proxy,
  webConfig,
} from "./passkey-fixture.js";
import {
  issueEnrollment,
  cancelEnrollment,
  revokeKey,
} from "../src/passkeys.js";
const key = new TestKey();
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
    ...(await webConfig(scratch)),
  });
  app = await buildApp(config, { webRoot: root });
  db = openDatabase(path.join(config.dataDirectory, "vokoma.sqlite"));
  const setup = new Browser(app);
  await setup.register(db, key);
  const confirmed = await setup.login(key, "confirm");
  assert.equal(confirmed.statusCode, 204, confirmed.body);
});
after(async () => {
  db?.close();
  await app?.close();
  if (scratch) await rm(scratch, { recursive: true, force: true });
});

async function signIn(previous?: string) {
  const response = await new Browser(app, previous).login(key);
  assert.equal(response.statusCode, 204, response.body);
  assert.equal(response.body, "");
  assert.equal(response.headers["cache-control"], "private, no-store");
  const issued = [response.headers["set-cookie"]]
    .flat()
    .find((v) => v?.startsWith("__Host-vokoma="))!;
  assert.match(
    issued,
    /^__Host-vokoma=[\w-]{43}; Max-Age=31536000; Path=\/; Secure; HttpOnly; SameSite=Strict$/,
  );
  const cookie = issued.split(";")[0]!;
  const identity = await app.inject({
    url: session,
    headers: { ...proxy, cookie },
  });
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
    "https://127.0.0.1",
  ])
    assert.equal(
      configSchema.shape.browserOrigin.safeParse(invalid).success,
      false,
    );
  const disabled = await buildApp(
    configSchema.parse({
      browserOrigin: origin,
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
      headers: { ...proxy, ...form, origin },
      payload,
    });
    assert.equal(result.statusCode, 404);
    const json = await disabled.inject({
      method: "POST",
      url: login,
      headers: { host: proxy.host },
      payload: { username: "fixture", password: "fixture" },
    });
    assert.equal(json.statusCode, 404);
    assert.equal(
      (await disabled.inject({ url: session, headers: { ...proxy, cookie } }))
        .statusCode,
      404,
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
      {
        url: "/api/auth/passkeys/login/options",
        headers: { ...proxy, ...headers },
        payload: { mode: "signIn" },
      },
      { url: logout, headers: { ...proxy, cookie, ...headers } },
    ]) {
      const res = await app.inject({ method: "POST", ...request });
      assert.equal(res.statusCode, 403);
      assert.equal(res.headers["set-cookie"], undefined);
    }
    if (headers.origin) {
      const res = await app.inject({
        url: session,
        headers: { ...proxy, cookie, ...headers },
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
    const res = await app.inject({
      url: "/api/roots",
      headers: { ...proxy, ...headers },
    });
    assert.equal(res.statusCode, 401);
    assert.equal(res.headers["set-cookie"], undefined);
  }
  const sync = (headers: Record<string, string>) =>
    app.inject({
      method: "POST",
      url: "/api/sync",
      headers: { ...proxy, ...headers },
      payload: { since: 0, deviceTime: Date.now(), changes: [] },
    });
  assert.equal((await sync({ cookie })).statusCode, 403);
  const bound = { cookie, origin, "x-vokoma-device": deviceId };
  assert.equal((await sync(bound)).statusCode, 200);
  const res = await app.inject({
    method: "POST",
    url: logout,
    headers: { ...proxy, ...bound },
  });
  assert.equal(res.statusCode, 204);
  assert.match(
    String(res.headers["set-cookie"]),
    /^__Host-vokoma=; Max-Age=0;/,
  );
  const replay = await app.inject({
    url: session,
    headers: { ...proxy, cookie },
  });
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
  const wrong = await new Browser(app, cookie).login(new TestKey());
  assert.equal(wrong.statusCode, 401);
  assert.equal(wrong.headers["set-cookie"], undefined);
  const current = () =>
    app.inject({ url: session, headers: { ...proxy, cookie } });
  assert.deepEqual((await current()).json(), { deviceId });
  db.exec(`CREATE TRIGGER fail_login BEFORE INSERT ON device
           BEGIN SELECT RAISE(ABORT, 'fixture insertion failure'); END`);
  try {
    const failed = await new Browser(app, cookie).login(key);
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
        headers: { ...proxy, ...headers },
        ...request,
      });
      assert.equal(response.statusCode, 401);
      assert.equal(response.headers["set-cookie"], undefined);
    }
  }
  assert.equal(run.mock.callCount(), 0);
  const current = await app.inject({
    url: session,
    headers: { ...proxy, cookie },
  });
  assert.deepEqual(current.json(), { deviceId });
});

for (const reason of ["replaced", "expired"]) {
  test(`sync rejects a session ${reason} during file refresh`, async (t) => {
    const { cookie, deviceId } = await signIn();
    const list = await app.inject({
      url: "/api/roots/media/entries",
      headers: { ...proxy, cookie },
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
      headers: { ...proxy, cookie, origin, "x-vokoma-device": deviceId },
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
    headers: { ...proxy, cookie, origin, "x-vokoma-device": deviceId },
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
    const replay = await app.inject({
      url: session,
      headers: { ...proxy, cookie },
    });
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
    headers: { ...proxy, cookie: old.cookie },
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
      app.inject({ url: session, headers: { ...proxy, cookie } });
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
    headers: { ...proxy, cookie },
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
      app.inject({ method, url, headers: { ...proxy, cookie, range } }),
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
    headers: { ...proxy, cookie, range: "bytes=0-1" },
  });
  assert.equal(next.statusCode, 206);
  assert.equal(String(next.headers["set-cookie"]), issued);
  const row = db
    .prepare("SELECT refresh_expires FROM device WHERE id=?")
    .get(deviceId) as { refresh_expires: number };
  assert.equal(row.refresh_expires, Date.now() + year);
  expire.run(Date.now(), deviceId);
  const denied = await app.inject({ url, headers: { ...proxy, cookie } });
  assert.equal(denied.statusCode, 401);
  assert.equal(denied.headers["set-cookie"], undefined);
  const other = await signIn();
  db.prepare("UPDATE device SET revoked=1 WHERE id=?").run(other.deviceId);
  const revoked = await app.inject({
    url,
    headers: { ...proxy, cookie: other.cookie },
  });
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
  assert.equal(row.refresh_hash, "web:passkey:" + digest);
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
    assert.equal(
      (await app.inject({ url: session, headers: { ...proxy, ...headers } }))
        .statusCode,
      401,
    );
  assert.equal((await refresh(refreshToken)).statusCode, 200);
});

test("browser host requires independent ingress and denies native-only operations", async () => {
  const { cookie } = await signIn();
  for (const headers of [
    { host: proxy.host },
    { ...proxy, host: "native.invalid" },
    { ...proxy, host: proxy.host + ":8443" },
    { ...proxy, "x-vokoma-web-ingress": "x".repeat(43) },
    { host: "native.invalid" },
  ]) {
    const response = await app.inject({
      url: session,
      headers: { ...headers, cookie },
    });
    assert.equal(response.statusCode, 404);
    assert.equal(response.headers["set-cookie"], undefined);
  }
  for (const [method, url] of [
    ["POST", login],
    ["POST", "/api/auth/refresh"],
    ["POST", "/api/files/file/copy"],
    ["GET", "/api/copies/copy"],
    ["GET", "/api/copies/copy/content"],
    ["HEAD", "/api/copies/copy/content"],
    ["DELETE", "/api/copies/copy"],
    ["POST", "/api/copies/copy/saved"],
    ["POST", "/api/diagnostics/benchmark"],
  ]) {
    const response = await app.inject({
      method,
      url,
      headers: { ...proxy, cookie, origin },
    });
    assert.equal(response.statusCode, 404, url);
  }
  for (const body of [native, payload]) {
    const result = await app.inject({
      method: "POST",
      url: login,
      headers: { ...proxy, ...(typeof body === "string" ? form : {}) },
      payload: body,
    });
    assert.equal(result.statusCode, 404);
  }
  const noForm = await app.inject({
    method: "POST",
    url: login,
    headers: form,
    payload,
  });
  assert.equal(noForm.statusCode, 415);
});

test("confirmation requires exactly the pending key and UV, then permits a fresh retry", async () => {
  const old = await signIn(),
    browser = new Browser(app, old.cookie),
    fresh = new TestKey();
  await browser.register(db, fresh);
  const before = async () =>
    assert.deepEqual(
      (
        await app.inject({
          url: session,
          headers: { ...proxy, cookie: old.cookie },
        })
      ).json(),
      { deviceId: old.deviceId },
    );
  await before();
  assert.equal((await browser.login(key, "confirm")).statusCode, 401);
  assert.equal((await browser.login(fresh, "confirm", 1)).statusCode, 401);
  await before();
  const response = await browser.login(fresh, "confirm");
  assert.equal(response.statusCode, 204);
  assert.equal(
    (
      await app.inject({
        url: session,
        headers: { ...proxy, cookie: old.cookie },
      })
    ).statusCode,
    401,
  );
  const other = new Browser(app);
  assert.equal((await other.login(fresh)).statusCode, 204);
  const ref = db
    .prepare("SELECT ref FROM passkey WHERE id=?")
    .get(fresh.id.toString("base64url"))!.ref as string;
  revokeKey(db, ref);
  for (const client of [browser, other]) {
    const cookie = "__Host-vokoma=" + client.jar.get("__Host-vokoma");
    assert.equal(
      (await app.inject({ url: session, headers: { ...proxy, cookie } }))
        .statusCode,
      401,
    );
  }
  assert.equal((await other.login(fresh)).statusCode, 401);
});

test("passkey requests refused per address spare the shared limits", async () => {
  for (const setup of [true, false]) {
    db.exec("DELETE FROM passkey_limit");
    const request = (remoteAddress: string) =>
      app.inject({
        remoteAddress,
        method: "POST",
        url: setup
          ? "/api/auth/passkeys/register/options"
          : "/api/auth/passkeys/login/options",
        headers: { ...proxy, origin },
        payload: setup ? {} : { mode: "signIn" },
      });
    const allowed = setup ? 5 : 60;
    const status = setup ? 401 : 200;
    for (let i = 0; i < allowed; i++)
      assert.equal((await request("192.0.2.1")).statusCode, status);
    assert.equal((await request("192.0.2.1")).statusCode, 429);
    assert.equal((await request("192.0.2.2")).statusCode, status);
    for (const bucket of setup ? ["setup", "total"] : ["total"])
      assert.equal(
        db
          .prepare("SELECT attempts FROM passkey_limit WHERE bucket=?")
          .get(bucket)?.attempts,
        allowed + 1,
      );
  }
});

test("invitation replacement, one use, cancellation and deadline", async () => {
  db.exec("DELETE FROM passkey_limit");
  const browser = new Browser(app);
  const request = (code: string) => browser.post("register/options", {}, code);
  const old = issueEnrollment(db),
    code = issueEnrollment(db);
  assert.throws(() =>
    issueEnrollment(db, () => {
      throw new Error("Delivery failed");
    }),
  );
  assert.equal((await request(old)).statusCode, 401);
  const options = await request(code.toLowerCase().replaceAll("-", " "));
  assert.equal(options.statusCode, 200);
  assert.equal((await request(code)).statusCode, 401);
  cancelEnrollment(db);
  const result = await browser.post(
    "register/verify",
    new TestKey().response(options.json().challenge, true),
  );
  assert.equal(result.statusCode, 401);
  const expired = issueEnrollment(db);
  db.exec("UPDATE enrollment SET deadline=0");
  assert.equal((await request(expired)).statusCode, 401);
  assert.equal((await request(expired)).statusCode, 401);
  assert.equal((await request(expired)).statusCode, 429);
});

test("abandonment and operator cancellation invalidate pending confirmation", async () => {
  db.exec("DELETE FROM passkey_limit");
  for (const operator of [false, true]) {
    const browser = new Browser(app),
      fresh = new TestKey();
    await browser.register(db, fresh);
    const challenge = (
      await browser.post("login/options", { mode: "confirm" })
    ).json().challenge;
    if (operator) cancelEnrollment(db);
    else
      assert.equal(
        (await browser.post("login/options", { mode: "cancelSetup" }))
          .statusCode,
        204,
      );
    assert.equal(
      (await browser.post("login/verify", fresh.response(challenge)))
        .statusCode,
      401,
    );
    assert.equal((await new Browser(app).login(fresh)).statusCode, 401);
  }
});

test("challenges are one-use, short lived and bound to origin, browser and user", async () => {
  db.exec("DELETE FROM passkey_limit");
  const browser = new Browser(app);
  const options = async () =>
    (await browser.post("login/options", { mode: "signIn" })).json().challenge;
  const challenge = await options();
  const response = key.response(challenge);
  assert.equal(
    (await new Browser(app).post("login/verify", response)).statusCode,
    401,
  );
  const results = await Promise.all([
    browser.post("login/verify", response),
    browser.post("login/verify", response),
  ]);
  assert.deepEqual(results.map((r) => r.statusCode).sort(), [204, 401]);
  const expired = key.response(await options());
  db.exec("UPDATE ceremony SET expires=0");
  assert.equal((await browser.post("login/verify", expired)).statusCode, 401);
  const wrong = key.response(await options());
  Object.assign(wrong.response, { userHandle: "wrong" });
  assert.equal((await browser.post("login/verify", wrong)).statusCode, 401);
  assert.equal((await browser.login(key, "signIn", 1)).statusCode, 401);
  const noOrigin = await app.inject({
    url: "/api/auth/passkeys/login/options",
    method: "POST",
    headers: proxy,
    payload: { mode: "signIn" },
  });
  assert.equal(noOrigin.statusCode, 403);
});

test("confirmation is browser-bound, atomic, expiring and checks signed data", async () => {
  db.exec("DELETE FROM passkey_limit");
  const browser = new Browser(app),
    fresh = new TestKey();
  await browser.register(db, fresh);
  const setup = browser.jar.get("__Host-vokoma-setup")!;
  browser.jar.delete("__Host-vokoma-setup");
  assert.equal(
    (await browser.post("login/options", { mode: "confirm" })).statusCode,
    401,
  );
  browser.jar.set("__Host-vokoma-setup", setup);
  fresh.clientOrigin = "https://other.invalid";
  assert.equal((await browser.login(fresh, "confirm")).statusCode, 401);
  fresh.clientOrigin = origin;
  db.exec(`CREATE TRIGGER fail_activation BEFORE INSERT ON device
           BEGIN SELECT RAISE(ABORT, 'fixture insertion failure'); END`);
  try {
    assert.equal((await browser.login(fresh, "confirm")).statusCode, 500);
    assert.equal((await new Browser(app).login(fresh)).statusCode, 401);
  } finally {
    db.exec("DROP TRIGGER fail_activation");
  }
  fresh.counter = 1;
  assert.equal((await browser.login(fresh, "confirm")).statusCode, 204);
  assert.equal((await browser.login(fresh)).statusCode, 401);
  fresh.counter = 2;
  assert.equal((await browser.login(fresh)).statusCode, 204);
  const next = new TestKey();
  await browser.register(db, next);
  const options = await browser.post("login/options", { mode: "confirm" });
  db.exec("UPDATE enrollment SET deadline=0");
  assert.equal(
    (
      await browser.post(
        "login/verify",
        next.response(options.json().challenge),
      )
    ).statusCode,
    401,
  );
  assert.equal((await browser.login(next)).statusCode, 401);
});

test("the configured web authority requires its own DNS name and proof file", async () => {
  const config = configSchema.parse({
    dataDirectory: scratch,
    account: { username: "fixture", passwordHash: "$argon2id$fixture" },
    tokenSecret: randomBytes(32).toString("hex"),
    roots: [],
    ...(await webConfig(scratch)),
  });
  for (const overrides of [
    { nativeHost: proxy.host, browserOrigin: origin + ":8443" },
    { browserIngressFile: path.join(scratch, "missing") },
  ]) {
    await assert.rejects(
      buildApp({ ...config, ...overrides }, { webRoot: scratch }),
    );
  }
});
