// Offline browser gate for converted playback: the real server and generated
// media behind a small loopback server that adds the session and can break
// answers. The page (apps/client/test/conversion_browser.dart) drives itself.
//
// tsx test/conversion-browser.ts <web build> <media folder> <port>
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
import { link, mkdir, mkdtemp, rm } from "node:fs/promises";
import { createServer, request } from "node:http";
import { tmpdir } from "node:os";
import path from "node:path";
import argon2 from "argon2";
import { buildApp } from "../src/app.js";
import { configSchema } from "../src/config.js";
import { generate } from "./conversion-media.js";

const [web, media, port] = process.argv.slice(2);
assert.ok(web && media && port);
const streams = ["archive.mkv", "archive.ts"];
const names = (process.env.FIXTURES ?? "").split(",").filter(Boolean);
await mkdir(media, { recursive: true });
generate(media, names);

const scratch = await mkdtemp(path.join(tmpdir(), "vokoma-gate-"));
for (const root of ["anime", "streams"]) await mkdir(path.join(scratch, root));
for (const name of names) {
  const root = streams.includes(name) ? "streams" : "anime";
  await link(path.join(media, name), path.join(scratch, root, name)).catch(() =>
    execFileSync("cp", [
      "-p",
      path.join(media, name),
      path.join(scratch, root, name),
    ]),
  );
  execFileSync("touch", ["-d", "2020-01-01", path.join(scratch, root, name)]);
}
const password = randomUUID();
const app = await buildApp(
  configSchema.parse({
    dataDirectory: path.join(scratch, "data"),
    account: { username: "gate", passwordHash: await argon2.hash(password) },
    tokenSecret: randomUUID(),
    conversion: { copy: process.env.CONVERSION !== "0" },
    roots: [
      { id: "anime", name: "Anime", kind: "anime", path: scratch + "/anime" },
      { id: "streams", name: "S", kind: "stream", path: scratch + "/streams" },
    ],
  }),
);
const login = await app.inject({
  method: "POST",
  url: "/api/auth/login",
  payload: {
    ...{ username: "gate", password },
    ...{ deviceName: "gate", platform: "test" },
  },
});
const authorization = `Bearer ${login.json().accessToken}`;
const inner = new URL(await app.listen({ host: "127.0.0.1", port: 0 }));

/** Requests since the page last asked, and what to answer instead. */
const log: { url: string; status: number; bytes: number }[] = [];
let faults: { match: string; status: number; code?: string; times: number }[] =
  [];
const started = Date.now();
const types: Record<string, string> = {
  ".html": "text/html",
  ".js": "text/javascript",
  ".wasm": "application/wasm",
  ".json": "application/json",
};

const server = createServer(async (req, res) => {
  const url = new URL(req.url!, "http://localhost");
  if (url.pathname.startsWith("/gate/")) {
    const body = Buffer.concat(await req.toArray()).toString();
    const command = url.pathname.slice(6);
    if (command === "log") return res.end(JSON.stringify(log.splice(0)));
    if (command === "fault") faults = JSON.parse(body);
    if (command === "kill") {
      // Only this server's own producers.
      const children = readFileSync(
        `/proc/self/task/${process.pid}/children`,
        "utf8",
      );
      for (const pid of children.trim().split(/\s+/).filter(Boolean))
        if (readFileSync(`/proc/${pid}/comm`, "utf8").trim() === "ffmpeg")
          process.kill(Number(pid), body as NodeJS.Signals);
    }
    if (command === "note")
      console.log(((Date.now() - started) / 1000).toFixed(1).padStart(6), body);
    if (command === "done") {
      console.log(body);
      res.end();
      server.close();
      server.closeAllConnections();
      await app.close();
      await rm(scratch, { recursive: true, force: true });
      process.exit(body.startsWith("passed") ? 0 : 1);
    }
    return res.end();
  }
  if (url.pathname.startsWith("/api/")) {
    const entry = { url: req.url!, status: 0, bytes: 0 };
    log.push(entry);
    const fault = faults.find((f) => f.times > 0 && req.url!.includes(f.match));
    if (fault) {
      fault.times--;
      entry.status = fault.status;
      res.writeHead(fault.status, { "content-type": "application/json" });
      return res.end(JSON.stringify({ error: { code: fault.code ?? "x" } }));
    }
    const forward = request(
      new URL(req.url!, inner),
      {
        method: req.method,
        headers: {
          authorization,
          ...(req.headers.range && { range: req.headers.range }),
        },
      },
      (answer) => {
        entry.status = answer.statusCode!;
        res.writeHead(answer.statusCode!, answer.headers);
        answer.on("data", (chunk: Buffer) => (entry.bytes += chunk.length));
        answer.pipe(res);
      },
    );
    forward.on("error", () => res.destroy());
    res.on("close", () => forward.destroy());
    return forward.end();
  }
  const name = url.pathname === "/" ? "/index.html" : url.pathname;
  const file = path.join(web, path.normalize(name));
  if (!existsSync(file)) return res.writeHead(404).end();
  let content = readFileSync(file);
  if (name === "/index.html")
    content = Buffer.from(
      content
        .toString()
        .replace("<head>", '<head><script src="/probe.js"></script>'),
    );
  res.setHeader("content-type", types[path.extname(name)] ?? "text/plain");
  res.end(content);
});
server.listen(Number(port), "127.0.0.1", () => console.log("ready"));
