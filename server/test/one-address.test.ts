import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { subscribe, unsubscribe } from "node:diagnostics_channel";
import { once } from "node:events";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { connect, type AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import path from "node:path";
import { after, before, test } from "node:test";
import argon2 from "argon2";
import type { FastifyInstance, RouteOptions } from "fastify";
import { buildApp } from "../src/app.js";
import { configSchema } from "../src/config.js";
import { openDatabase } from "../src/db.js";
import {
  Browser,
  TestKey,
  origin,
  proxy,
  webConfig,
} from "./passkey-fixture.js";

// The website and the apps share one address. This file holds their sign-in
// rules side by side, so that a change to one cannot silently change the other.

/**
 * Who may use each route: first the website, then the apps. "open" needs no
 * sign-in, "signedIn" needs a session cookie or a Bearer token, "never" is
 * refused. A new route fails the test below until it is added here. Give the
 * website "never" unless the web client needs the route.
 */
type Access = "open" | "signedIn" | "never";
const access: Record<string, [website: Access, apps: Access]> = {
  "GET /api/server": ["open", "open"],
  "HEAD /api/server": ["open", "open"],
  "POST /api/auth/login": ["never", "open"],
  "POST /api/auth/refresh": ["never", "open"],
  "POST /api/auth/logout": ["signedIn", "signedIn"],
  "GET /api/auth/session": ["signedIn", "never"],
  "HEAD /api/auth/session": ["signedIn", "never"],
  "POST /api/auth/passkeys/register/options": ["open", "never"],
  "POST /api/auth/passkeys/register/verify": ["open", "never"],
  "POST /api/auth/passkeys/login/options": ["open", "never"],
  "POST /api/auth/passkeys/login/verify": ["open", "never"],
  "GET /api/roots": ["signedIn", "signedIn"],
  "HEAD /api/roots": ["signedIn", "signedIn"],
  "GET /api/roots/:rootId/entries": ["signedIn", "signedIn"],
  "HEAD /api/roots/:rootId/entries": ["signedIn", "signedIn"],
  "GET /api/files/:fileId": ["signedIn", "signedIn"],
  "HEAD /api/files/:fileId": ["signedIn", "signedIn"],
  "GET /api/files/:fileId/content": ["signedIn", "signedIn"],
  "HEAD /api/files/:fileId/content": ["signedIn", "signedIn"],
  "GET /api/files/:fileId/remux": ["signedIn", "signedIn"],
  "GET /api/files/:fileId/subtitles": ["signedIn", "signedIn"],
  "PUT /api/anime-title": ["never", "signedIn"],
  "POST /api/sync": ["signedIn", "signedIn"],
  "GET /api/items/:itemId/download-candidates": ["never", "signedIn"],
  "HEAD /api/items/:itemId/download-candidates": ["never", "signedIn"],
  "GET /api/items/:itemId/broadcast": ["never", "signedIn"],
  "HEAD /api/items/:itemId/broadcast": ["never", "signedIn"],
  "GET /api/files/:fileId/chapters": ["never", "signedIn"],
  "HEAD /api/files/:fileId/chapters": ["never", "signedIn"],
  "POST /api/files/:fileId/copy": ["never", "signedIn"],
  "GET /api/copies/:copyId": ["never", "signedIn"],
  "HEAD /api/copies/:copyId": ["never", "signedIn"],
  "DELETE /api/copies/:copyId": ["never", "signedIn"],
  "GET /api/copies/:copyId/content": ["never", "signedIn"],
  "HEAD /api/copies/:copyId/content": ["never", "signedIn"],
  "POST /api/copies/:copyId/saved": ["never", "signedIn"],
  "GET /api/files/:fileId/chat": ["never", "signedIn"],
  "HEAD /api/files/:fileId/chat": ["never", "signedIn"],
  "GET /api/files/:fileId/chat/messages": ["never", "signedIn"],
  "HEAD /api/files/:fileId/chat/messages": ["never", "signedIn"],
  "GET /api/chat/images/:service/:id": ["never", "signedIn"],
  "HEAD /api/chat/images/:service/:id": ["never", "signedIn"],
  "POST /api/files/:fileId/previews": ["never", "signedIn"],
  "GET /api/previews/:previewId/content": ["never", "signedIn"],
  "HEAD /api/previews/:previewId/content": ["never", "signedIn"],
  "POST /api/diagnostics/benchmark": ["never", "signedIn"],
};

type Headers = Record<string, string>;
const credentials = { username: "fixture", password: "fixture +&%=" };
const login = { ...credentials, deviceName: "fixture", platform: "windows" };
const page = { origin, "sec-fetch-site": "same-origin" };
/** Answer of a stubbed handler: the request got past every check. */
const passed = 299;

let scratch: string;
let config: ReturnType<typeof configSchema.parse>;
let app: FastifyInstance;
let gate: FastifyInstance;
const registered: string[] = [];
let bearer: Headers, appDevice: string;
let cookie: Headers, device: Headers;

before(async () => {
  scratch = await mkdtemp(path.join(tmpdir(), "vokoma-one-address-"));
  const root = path.join(scratch, "web");
  await mkdir(root);
  await writeFile(path.join(root, "login.html"), "sign-in page");
  config = configSchema.parse({
    dataDirectory: path.join(scratch, "data"),
    account: {
      username: credentials.username,
      passwordHash: await argon2.hash(credentials.password),
    },
    tokenSecret: randomBytes(32).toString("hex"),
    roots: [],
    ...(await webConfig(scratch)),
  });
  app = (await buildApp(config, { webRoot: root })) as never;

  // The same server on the same database, but every handler only reports that
  // it was reached. Without this, a refusal looks like a missing file.
  const stub = (message: unknown) => {
    const { fastify } = message as { fastify: FastifyInstance };
    fastify.addHook("onRoute", (route: RouteOptions) => {
      for (const method of [route.method].flat())
        registered.push(`${method} ${route.url}`);
      delete route.schema;
      route.handler = (req, reply) =>
        reply.code(passed).send({ deviceId: req.deviceId, ip: req.ip });
    });
  };
  subscribe("fastify.initialization", stub);
  try {
    gate = (await buildApp(config, { webRoot: root })) as never;
  } finally {
    unsubscribe("fastify.initialization", stub);
  }

  const native = await app.inject({
    method: "POST",
    url: "/api/auth/login",
    payload: login,
  });
  assert.equal(native.statusCode, 200, native.body);
  appDevice = native.json().deviceId;
  bearer = { authorization: "Bearer " + native.json().accessToken };

  const key = new TestKey(),
    browser = new Browser(app as never),
    db = openDatabase(path.join(config.dataDirectory, "vokoma.sqlite"));
  await browser.register(db, key);
  db.close();
  assert.equal((await browser.login(key, "confirm")).statusCode, 204);
  cookie = { cookie: "__Host-vokoma=" + browser.jar.get("__Host-vokoma") };
  const session = await app.inject({
    url: "/api/auth/session",
    headers: { ...proxy, ...cookie },
  });
  device = { "x-vokoma-device": session.json().deviceId };
});
after(async () => {
  await gate?.close();
  await app?.close();
  if (scratch) await rm(scratch, { recursive: true, force: true });
});

/** Sends the request to every route and compares each status. */
async function each(
  headers: Headers,
  expected: (route: string, website: Access, apps: Access) => number,
) {
  const actual: Record<string, number> = {},
    wanted: Record<string, number> = {};
  for (const [route, [website, apps]] of Object.entries(access)) {
    const [method, url] = route.split(" ") as ["GET", string];
    const response = await gate.inject({
      method,
      url: url.replace(/:\w+/g, "x"),
      headers: { host: proxy.host, ...headers },
    });
    actual[route] = response.statusCode;
    wanted[route] = expected(route, website, apps);
    if (response.statusCode !== passed)
      assert.equal(response.headers["set-cookie"], undefined, route);
  }
  assert.deepEqual(actual, wanted);
}
const isPublic = (route: string) => route.endsWith(" /api/server");
const isRead = (route: string) => /^(GET|HEAD) /.test(route);

test("someone decided for every route whether the website may use it", () => {
  assert.deepEqual([...registered].sort(), Object.keys(access).sort());
});

test("an app with a token reaches exactly the app routes", async () => {
  await each(bearer, (_, _website, apps) => (apps === "never" ? 404 : passed));
  const { deviceId } = (
    await gate.inject({ url: "/api/roots", headers: bearer })
  ).json();
  assert.equal(deviceId, appDevice);
});

test("an app with a rejected token gets the 401 that makes it refresh", async () => {
  await each({ authorization: "Bearer expired" }, (_, _website, apps) =>
    apps === "never" ? 404 : apps === "open" ? passed : 401,
  );
});

test("a signed-in page reaches exactly the website routes", async () => {
  const headers = { ...proxy, ...page, ...cookie, ...device };
  await each(headers, (_, website) => (website === "never" ? 404 : passed));
  const { deviceId } = (
    await gate.inject({ url: "/api/roots", headers })
  ).json();
  assert.equal(deviceId, device["x-vokoma-device"]);
});

test("without credentials only open routes answer", async () => {
  await each({}, (_, _website, apps) =>
    apps === "never" ? 404 : apps === "open" ? passed : 401,
  );
  await each({ ...proxy, ...page }, (_, website) =>
    website === "never" ? 404 : website === "open" ? passed : 401,
  );
});

test("a closed website is refused while the apps work", async () => {
  // Closing means that nginx sends no proof. Even a valid session is refused.
  await each({ ...page, ...cookie, ...device }, () => 404);
  await each({ ...page, "sec-fetch-mode": "cors" }, (route, _website, apps) =>
    apps === "never"
      ? 404
      : apps === "signedIn"
        ? 401
        : isPublic(route)
          ? passed
          : 403,
  );
  for (const headers of [{}, cookie])
    assert.equal(
      (await app.inject({ url: "/login.html", headers })).statusCode,
      404,
    );
  // The real handlers, from signing in to signing out.
  const post = (url: string, payload?: object, headers?: Headers) =>
    app.inject({
      method: "POST",
      url,
      headers: { host: proxy.host, ...headers },
      ...(payload && { payload }),
    });
  const signedIn = await post("/api/auth/login", login);
  assert.equal(signedIn.statusCode, 200);
  const { refreshToken } = signedIn.json();
  const refreshed = await post("/api/auth/refresh", { refreshToken });
  assert.equal(refreshed.statusCode, 200);
  const authorization = "Bearer " + refreshed.json().accessToken;
  const roots = await app.inject({
    url: "/api/roots",
    headers: { authorization },
  });
  assert.equal(roots.statusCode, 200);
  assert.equal(
    (await post("/api/auth/logout", undefined, { authorization })).statusCode,
    204,
  );
});

test("mixed credentials are refused", async () => {
  // nginx cannot tell an empty Authorization from a missing one.
  for (const authorization of ["", "Basic x", bearer.authorization!]) {
    await each({ ...proxy, authorization }, () => 401);
    await each({ ...proxy, ...page, ...cookie, authorization }, () => 401);
    await each({ ...cookie, authorization }, (_, _website, apps) =>
      apps === "never" ? 404 : 401,
    );
  }
});

test("a proof that is wrong, or for another host, is refused, not ignored", async () => {
  for (const wrong of [
    { "x-vokoma-web-ingress": "" },
    { "x-vokoma-web-ingress": "x".repeat(43) },
    { "x-vokoma-web-ingress": `${proxy["x-vokoma-web-ingress"]}, ` },
    { ...proxy, host: "other.invalid" },
    { ...proxy, host: proxy.host + ":8443" },
  ])
    for (const headers of [{}, bearer, { ...page, ...cookie, ...device }])
      await each({ ...headers, ...wrong }, () => 404);
});

test("website requests need this origin", async () => {
  const signedIn = { ...proxy, ...cookie, ...device };
  for (const headers of [
    { origin: "https://other.invalid" },
    { origin, "sec-fetch-site": "same-site" },
    { origin, "sec-fetch-site": "cross-site" },
  ])
    await each({ ...signedIn, ...headers }, (route, website) =>
      website === "never" ? 404 : isPublic(route) ? passed : 403,
    );
  await each(signedIn, (route, website) =>
    website === "never" ? 404 : isRead(route) ? passed : 403,
  );
});

test("the setup code is accepted on one website route only", async () => {
  const code = { "x-vokoma-enrollment": "code" };
  await each({ ...proxy, ...page, ...code }, (route) =>
    route.endsWith("/register/options") ? passed : 404,
  );
  await each({ ...bearer, ...code }, () => 404);
});

test("other headers from a client change nothing", async () => {
  const claims = {
    forwarded: `for=192.0.2.1;host=${proxy.host};proto=https`,
    "x-forwarded-for": "192.0.2.1",
    "x-real-ip": "192.0.2.1",
    "x-forwarded-host": proxy.host,
    "x-original-url": "/api/server",
    "x-rewrite-url": "/api/server",
    "x-http-method-override": "GET",
    "x-vokoma-device": appDevice,
  };
  await each(claims, (_, _website, apps) =>
    apps === "never" ? 404 : apps === "open" ? passed : 401,
  );
  const { ip } = (
    await gate.inject({ url: "/api/server", headers: claims })
  ).json();
  assert.equal(ip, "127.0.0.1");
});

test("pages are served only with a valid proof", async () => {
  const get = async (headers: Headers) =>
    (await app.inject({ url: "/login.html", headers })).statusCode;
  assert.equal(await get(proxy), 200);
  assert.equal(await get({ ...proxy, ...bearer }), 401);
  for (const headers of [{}, page, bearer, { ...proxy, host: "other.invalid" }])
    assert.equal(await get(headers), 404);
});

test("repeated headers are refused", async () => {
  // inject() cannot repeat a header.
  await gate.listen({ host: "127.0.0.1", port: 0 });
  const { port } = gate.server.address() as AddressInfo;
  const send = async (...lines: string[]) => {
    const socket = connect(port, "127.0.0.1");
    socket.write(
      ["GET /api/roots HTTP/1.1", ...lines, "Connection: close", "", ""].join(
        "\r\n",
      ),
    );
    let answer = "";
    socket.setEncoding("utf8").on("data", (text) => (answer += text));
    await once(socket, "close");
    return Number(answer.split(" ")[1]);
  };
  const host = "Host: " + proxy.host,
    proof = "X-Vokoma-Web-Ingress: " + proxy["x-vokoma-web-ingress"],
    session = "Cookie: " + cookie.cookie,
    token = "Authorization: " + bearer.authorization;
  assert.equal(await send(host, proof, session), passed);
  assert.equal(await send(host, token), passed);
  assert.equal(await send(host, proof, proof, session), 404);
  assert.equal(await send(host, host, proof, session), 404);
  assert.equal(await send(host, proof, session, session), 401);
  assert.equal(await send(host, "Authorization:", token), 401);
  for (const first of [[], [proof]])
    assert.equal(
      await send(host, ...first, session, "Authorization:", token),
      401,
    );
});

test("the apps work with every combination of settings and proxy", async () => {
  // Settings from before the shared address, with its separate web host.
  const old = configSchema.parse({
    ...config,
    browserOrigin: "https://web.invalid",
    nativeHost: proxy.host,
  });
  const web = { ...proxy, host: "web.invalid" };
  for (const [settings, website, refused] of [
    [old, web, proxy],
    [config, proxy, web],
    [{ ...config, browserEnabled: false }, undefined, proxy],
  ] as const) {
    const server = await buildApp(settings, {
      webRoot: path.join(scratch, "web"),
    });
    try {
      const status = async (url: string, headers: Headers) =>
        (await server.inject({ url, headers })).statusCode;
      const native = { host: proxy.host };
      assert.equal(await status("/api/server", native), 200);
      assert.equal(await status("/api/roots", { ...native, ...bearer }), 200);
      const signedIn = await server.inject({
        method: "POST",
        url: "/api/auth/login",
        headers: native,
        payload: login,
      });
      assert.equal(signedIn.statusCode, 200);
      if (website) {
        assert.equal(await status("/login.html", website), 200);
        assert.equal(await status("/api/roots", website), 401);
      }
      assert.equal(await status("/login.html", refused), 404);
      assert.equal(await status("/api/roots", { ...refused, ...cookie }), 404);
    } finally {
      await server.close();
    }
  }
});
