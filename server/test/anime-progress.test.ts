import assert from "node:assert/strict";
import { test } from "node:test";
import {
  animeProgress,
  type ProgressInput,
} from "../src/library/anime-progress.js";
import { parseSeries } from "../src/library/series.js";

const item = (file: string, watched = true) => ({
  series: parseSeries("root", "anime", file),
  watched,
});
const first = item("[A] Orbit/S02/13.mkv");
const second = item("[A] Orbit/S02/14.mkv");
const third = item("[A] Orbit/S02/15.mkv");
const edition = item("[B] Orbit/S02/13.mkv");
const mapping = {
  malId: 42,
  seriesKey: first.series!.key,
  season: 2,
  first: 13,
  last: 15,
  offset: -12,
  confirmed: true,
};

function fake() {
  const entry = {
    status: "watching",
    num_episodes_watched: 0,
    is_rewatching: false,
    score: 7,
  };
  const data = {
    id: 42,
    num_episodes: 3,
    my_list_status: entry as typeof entry | null,
  };
  const calls: Parameters<ProgressInput["request"]>[0][] = [];
  const request: ProgressInput["request"] = async (req) => {
    calls.push(req);
    if (req.method === "GET")
      return { status: 200, data: structuredClone(data) };
    const form = new URLSearchParams(req.body);
    entry.num_episodes_watched = Number(form.get("num_watched_episodes"));
    entry.status = form.get("status") ?? entry.status;
    return { status: 200, data: structuredClone(entry) };
  };
  const run = (overrides: Partial<ProgressInput> = {}) =>
    animeProgress({
      enabled: true,
      load: () => ({
        malId: 42,
        mappings: [mapping],
        items: [first, second],
        approved: true,
        token: "invented",
        request,
        ...overrides,
      }),
    });
  return { run, data, calls, entry, request };
}

test("off by default without opening inputs", async () => {
  for (const enabled of [undefined, false])
    assert.deepEqual(
      await animeProgress({ enabled, load: () => assert.fail() }),
      { kind: "disabled" },
    );
});

test("preview prior watches once, advance and finish with only the proposed fields", async () => {
  const { run, entry, calls } = fake();
  entry.status = "plan_to_watch";
  const preview = await run({ approved: false });
  assert.equal(preview.kind, "preview");
  assert.deepEqual(preview.priorWatches, [1, 2]);
  assert.ok(preview.change);
  assert.deepEqual(preview.change, {
    malId: 42,
    remote: 0,
    total: 3,
    count: 2,
    from: "plan_to_watch",
    status: "watching",
    body: "num_watched_episodes=2&status=watching",
  });
  assert.equal(calls.length, 1);
  const sent = await run({ lastCount: preview.lastCount });
  assert.equal(sent.kind, "sent");
  assert.deepEqual(sent.change, preview.change);
  assert.equal(calls[2]?.body, preview.change.body);
  assert.equal(calls[2]?.path, "/v2/anime/42/my_list_status");
  assert.equal(
    calls[2]?.headers["Content-Type"],
    "application/x-www-form-urlencoded",
  );
  const finished = await run({
    lastCount: sent.lastCount,
    items: [first, second, third],
  });
  assert.equal(finished.kind, "sent");
  assert.equal(calls[5]?.body, "num_watched_episodes=3&status=completed");
  assert.equal(entry.score, 7);
  assert.deepEqual(
    calls.map((c) => c.method),
    ["GET", "GET", "PATCH", "GET", "GET", "PATCH", "GET"],
  );
  for (const { headers, path, body, method } of calls) {
    assert.equal(headers.Authorization, "Bearer invented");
    if (method === "GET")
      assert.equal(path, "/v2/anime/42?fields=num_episodes,my_list_status");
    assert.doesNotMatch(JSON.stringify({ path, body, finished }), /invented/);
  }
});

test("count editions once and stop at the first gap even with remote progress", async () => {
  const { run, calls } = fake();
  const mappings = [
    { ...mapping, last: 13 },
    { ...mapping, first: 14 },
    { ...mapping, seriesKey: edition.series!.key },
    { ...mapping, malId: 41, first: 1, last: 12, offset: 0 },
  ];
  const items = [
    first,
    edition,
    third,
    first,
    item("[A] Orbit/S02/OVA 14.mkv"),
    item("[A] Orbit/S01/14.mkv"),
    item("[A] Orbit/S02/14.mkv", false),
    item("[A] Orbit/14.mkv"),
    { watched: true },
  ];
  assert.equal((await run({ mappings, items })).kind, "sent");
  assert.equal(calls[1]?.body, "num_watched_episodes=1");
  assert.equal((await run({ items: [second, third] })).kind, "unchanged");
  assert.equal(
    (await run({ mappings: [{ ...mapping, offset: 0 }] })).kind,
    "unchanged",
  );
  assert.equal(calls.length, 5);
});

test("reject ambiguous or incomplete ranges before reading", async () => {
  const { run, calls } = fake();
  for (const mappings of [
    [],
    [{ ...mapping, confirmed: false }],
    [mapping, { ...mapping, malId: 43 }],
    [mapping, { ...mapping, first: 16, last: 18, offset: -15 }],
    [{ ...mapping, offset: -13 }],
    [{ ...mapping, offset: Number.MAX_SAFE_INTEGER }],
    [{ ...mapping, first: 16 }],
  ]) {
    assert.equal((await run({ mappings })).kind, "blocked");
  }
  assert.equal(calls.length, 0);
});

test("never infer completion from a local range", async () => {
  const { run, data, calls } = fake();
  data.num_episodes = 0;
  await run({ items: [first, second, third] });
  assert.equal(calls[1]?.body, "num_watched_episodes=3");
  const single = fake();
  single.data.num_episodes = 1;
  assert.equal((await single.run()).kind, "blocked");
  await single.run({ items: [first] });
  assert.equal(
    single.calls[2]?.body,
    "num_watched_episodes=1&status=completed",
  );
});

test("respect remote edits, missing entries and invalid snapshots", async () => {
  for (const reason of [
    "completed",
    "dropped",
    "on_hold",
    "rewatching",
    "not-listed",
    "removed",
    "decreased",
    "invalid-response",
  ]) {
    const { entry, data, run, calls } = fake();
    if (reason === "rewatching") entry.is_rewatching = true;
    else if (reason === "not-listed" || reason === "removed")
      data.my_list_status = null;
    else if (reason === "invalid-response") data.id++;
    else if (reason !== "decreased") entry.status = reason;
    const lastCount = ["removed", "decreased"].includes(reason) ? 1 : undefined;
    const result = await run({ lastCount });
    assert.equal(result.kind, "blocked");
    assert.equal(result.reason, reason);
    assert.equal(calls.length, 1);
  }
  const { run, entry, calls } = fake();
  await run({ approved: false });
  entry.num_episodes_watched = 3;
  assert.deepEqual(await run(), { kind: "unchanged", lastCount: 3 });
  entry.num_episodes_watched = 1;
  assert.deepEqual(await run({ lastCount: 3 }), {
    kind: "blocked",
    reason: "decreased",
    lastCount: 3,
  });
  assert.equal(calls.length, 3);
});

test("read back after a concurrent edit and retain the higher count", async () => {
  const { run, request, entry } = fake();
  const result = await run({
    request: async (req) => {
      const response = await request(req);
      if (req.method === "PATCH") entry.num_episodes_watched = 3;
      return response;
    },
  });
  assert.deepEqual(result, {
    kind: "blocked",
    reason: "changed",
    lastCount: 3,
  });
});

test("lost reply followed by restart rereads without repeating the write", async () => {
  const { run, request, calls } = fake();
  const result = await run({
    request: async (req) => {
      const response = await request(req);
      if (req.method === "PATCH") throw Error(req.headers.Authorization);
      return response;
    },
  });
  assert.deepEqual(result, { kind: "retry", retryMs: 1000, lastCount: 2 });
  assert.deepEqual(await run({ lastCount: result.lastCount }), {
    kind: "unchanged",
    lastCount: 2,
  });
  assert.deepEqual(
    calls.map((c) => c.method),
    ["GET", "PATCH", "GET"],
  );
});

test("honor rate limits, grow delays and stop on authorization errors", async () => {
  const { run } = fake();
  for (const status of [401, 403, 400, 429, 503]) {
    const result = await run({
      failures: 2,
      request: async () => ({
        status,
        retryAfter: status === 429 ? "15" : undefined,
        data: "invented",
      }),
    });
    assert.deepEqual(
      result,
      status === 429 || status === 503
        ? {
            kind: "retry",
            lastCount: undefined,
            retryMs: status === 429 ? 15000 : 4000,
          }
        : {
            kind: "blocked",
            lastCount: undefined,
            reason: status === 400 ? "request-failed" : "authorization",
          },
    );
  }
});

test("preview discloses historical watches after a gap even with nothing to send", async () => {
  const { run } = fake();
  assert.deepEqual(await run({ approved: false, items: [third, second] }), {
    kind: "preview",
    malId: 42,
    lastCount: 0,
    remote: 0,
    priorWatches: [2, 3],
    change: null,
  });
});

test("expired verification credentials retain the sent count", async () => {
  const { run, request, calls } = fake();
  const result = await run({
    request: (req) =>
      calls.length === 2 ? Promise.resolve({ status: 401 }) : request(req),
  });
  assert.deepEqual(result, {
    kind: "blocked",
    reason: "authorization",
    lastCount: 2,
  });
});

test("a manual reduction after a lost reply survives the next run", async () => {
  const { run, request, entry, calls } = fake();
  const result = await run({
    request: async (req) => {
      const response = await request(req);
      if (req.method === "PATCH") throw Error("lost reply");
      return response;
    },
  });
  assert.equal(result.kind, "retry");
  entry.num_episodes_watched = 1;
  assert.deepEqual(await run({ lastCount: result.lastCount }), {
    kind: "blocked",
    reason: "decreased",
    lastCount: 2,
  });
  assert.equal(calls.length, 3);
});

test("an uncertain write that never landed needs a new preview and approval", async () => {
  for (const status of [408, 503, 429, 403]) {
    const { run, request, calls } = fake();
    const result = await run({
      request: async (req) =>
        req.method === "PATCH" ? { status } : request(req),
    });
    assert.ok(result.kind === "retry" || result.kind === "blocked");
    if (status === 429 || status === 403) {
      assert.equal(result.lastCount, 0);
      continue;
    }
    assert.deepEqual(await run({ lastCount: result.lastCount }), {
      kind: "blocked",
      reason: "decreased",
      lastCount: 2,
    });
    const preview = await run({ approved: false, lastCount: result.lastCount });
    assert.equal(preview.kind, "preview");
    assert.equal(preview.lastCount, 2);
    assert.ok(preview.change);
    assert.equal(preview.change.remote, 0);
    assert.equal(calls.length, 3);
    assert.equal(
      (await run({ approved: true, lastCount: preview.remote })).kind,
      "sent",
    );
  }
});

test("overlapping season destinations cannot fill a gap or finish a series", async () => {
  const { run, data, calls } = fake();
  const seasonOne = { ...mapping, season: 1, first: 1, last: 2, offset: 0 };
  const seasonTwo = { ...mapping, first: 1, last: 1, offset: 1 };
  const items = [item("[A] Orbit/S01/01.mkv"), item("[A] Orbit/S02/01.mkv")];
  data.num_episodes = 2;
  assert.deepEqual(await run({ items, mappings: [seasonOne, seasonTwo] }), {
    kind: "blocked",
    reason: "overlap",
    lastCount: undefined,
  });
  assert.equal(calls.length, 0);
  data.num_episodes = 3;
  assert.equal(
    (await run({ items, mappings: [seasonOne, { ...seasonTwo, offset: 2 }] }))
      .kind,
    "sent",
  );
  assert.equal(calls[1]?.body, "num_watched_episodes=1");
});

test("preserve planned status with existing progress", async () => {
  const { entry, run, calls } = fake();
  entry.status = "plan_to_watch";
  entry.num_episodes_watched = 1;
  assert.deepEqual(await run(), {
    kind: "blocked",
    reason: "plan_to_watch",
    lastCount: 1,
  });
  assert.equal(calls.length, 1);
  const single = fake();
  single.entry.status = "plan_to_watch";
  single.data.num_episodes = 1;
  await single.run({ items: [first] });
  assert.equal(
    single.calls[1]?.body,
    "num_watched_episodes=1&status=completed",
  );
});

test("loader failures expose no details or replacement count", async () => {
  assert.deepEqual(
    await animeProgress({
      enabled: true,
      load: () => {
        throw Error("invented private marker");
      },
    }),
    { kind: "blocked", reason: "load-failed" },
  );
});

test("an uncertain write that landed holds on a stale read and converges on recheck", async () => {
  for (const outcome of [503, 408, "throw"] as const) {
    const { run, request, data, entry, calls } = fake();
    const firstRun = await run({
      request: async (req) => {
        const response = await request(req);
        if (req.method === "PATCH") {
          if (outcome === "throw") throw Error("lost reply");
          return { status: outcome };
        }
        return response;
      },
    });
    assert.deepEqual(firstRun, { kind: "retry", retryMs: 1000, lastCount: 2 });
    assert.equal(firstRun.kind, "retry");
    assert.equal(entry.num_episodes_watched, 2);

    const stale = await run({
      lastCount: firstRun.lastCount,
      request: async (req) => {
        const response = await request(req);
        if (req.method === "GET") {
          return {
            status: 200,
            data: {
              ...structuredClone(data),
              my_list_status: { ...entry, num_episodes_watched: 0 },
            },
          };
        }
        return response;
      },
    });
    assert.deepEqual(stale, {
      kind: "blocked",
      reason: "decreased",
      lastCount: 2,
    });
    assert.ok("lastCount" in stale);
    assert.deepEqual(
      calls.map((c) => c.method),
      ["GET", "PATCH", "GET"],
    );

    const preview = await run({ approved: false, lastCount: stale.lastCount });
    assert.deepEqual(preview, {
      kind: "preview",
      malId: 42,
      lastCount: 2,
      remote: 2,
      priorWatches: [1, 2],
      change: null,
    });
    assert.equal(preview.kind, "preview");
    assert.deepEqual(await run({ lastCount: preview.lastCount }), {
      kind: "unchanged",
      lastCount: 2,
    });
    assert.deepEqual(
      calls.map((c) => c.method),
      ["GET", "PATCH", "GET", "GET", "GET"],
    );
  }
});

test("a 2xx write with a stale verification read blocks without replaying and converges", async () => {
  for (const status of [200, 204] as const) {
    const { run, request, data, entry, calls } = fake();
    let wrote = false;
    const result = await run({
      request: async (req) => {
        const response = await request(req);
        if (req.method === "PATCH") {
          wrote = true;
          return status === 204 ? { status } : response;
        }
        if (wrote) {
          return {
            status: 200,
            data: {
              ...structuredClone(data),
              my_list_status: { ...entry, num_episodes_watched: 0 },
            },
          };
        }
        return response;
      },
    });
    assert.deepEqual(result, {
      kind: "blocked",
      reason: "decreased",
      lastCount: 2,
    });
    assert.ok("lastCount" in result);
    assert.deepEqual(
      calls.map((c) => c.method),
      ["GET", "PATCH", "GET"],
    );

    const preview = await run({
      approved: false,
      lastCount: result.lastCount,
    });
    assert.deepEqual(preview, {
      kind: "preview",
      malId: 42,
      lastCount: 2,
      remote: 2,
      priorWatches: [1, 2],
      change: null,
    });
    assert.equal(preview.kind, "preview");
    assert.deepEqual(await run({ lastCount: preview.lastCount }), {
      kind: "unchanged",
      lastCount: 2,
    });
    assert.deepEqual(
      calls.map((c) => c.method),
      ["GET", "PATCH", "GET", "GET", "GET"],
    );
  }

  const { run, request, data, entry, calls } = fake();
  entry.status = "plan_to_watch";
  let wrote = false;
  const result = await run({
    request: async (req) => {
      const response = await request(req);
      if (req.method === "PATCH") {
        wrote = true;
        return response;
      }
      if (wrote) {
        return {
          status: 200,
          data: {
            ...structuredClone(data),
            my_list_status: { ...entry, status: "plan_to_watch" },
          },
        };
      }
      return response;
    },
  });
  assert.equal(calls[1]?.body, "num_watched_episodes=2&status=watching");
  assert.deepEqual(result, {
    kind: "blocked",
    reason: "changed",
    lastCount: 2,
  });
  assert.ok("lastCount" in result);
  assert.deepEqual(
    calls.map((c) => c.method),
    ["GET", "PATCH", "GET"],
  );

  const preview = await run({ approved: false, lastCount: result.lastCount });
  assert.deepEqual(preview, {
    kind: "preview",
    malId: 42,
    lastCount: 2,
    remote: 2,
    priorWatches: [1, 2],
    change: null,
  });
  assert.equal(preview.kind, "preview");
  assert.deepEqual(await run({ lastCount: preview.lastCount }), {
    kind: "unchanged",
    lastCount: 2,
  });
  assert.deepEqual(
    calls.map((c) => c.method),
    ["GET", "PATCH", "GET", "GET", "GET"],
  );
});

test("entry missing on verification after a successful write blocks without replaying", async () => {
  const { run, request, data, calls } = fake();
  const result = await run({
    request: async (req) => {
      const response = await request(req);
      if (req.method === "PATCH") data.my_list_status = null;
      return response;
    },
  });
  assert.deepEqual(result, {
    kind: "blocked",
    reason: "removed",
    lastCount: 2,
  });
  assert.ok("lastCount" in result);
  assert.deepEqual(
    calls.map((c) => c.method),
    ["GET", "PATCH", "GET"],
  );

  assert.deepEqual(await run({ lastCount: result.lastCount }), {
    kind: "blocked",
    reason: "removed",
    lastCount: 2,
  });
  assert.deepEqual(
    calls.map((c) => c.method),
    ["GET", "PATCH", "GET", "GET"],
  );
});

test("omitted list status blocks without writing and retains count on verification", async () => {
  for (const [lastCount, reason] of [
    [undefined, "not-listed"],
    [1, "removed"],
  ] as const) {
    const { run, request, calls } = fake();
    const result = await run({
      lastCount,
      request: async (req) => {
        await request(req);
        return { status: 200, data: { id: 42, num_episodes: 3 } };
      },
    });
    assert.deepEqual(result, { kind: "blocked", reason, lastCount });
    assert.deepEqual(
      calls.map((c) => c.method),
      ["GET"],
    );
  }

  const { run, request, calls } = fake();
  let wrote = false;
  const verified = await run({
    request: async (req) => {
      const response = await request(req);
      if (req.method === "PATCH") {
        wrote = true;
        return response;
      }
      if (wrote) return { status: 200, data: { id: 42, num_episodes: 3 } };
      return response;
    },
  });
  assert.deepEqual(verified, {
    kind: "blocked",
    reason: "removed",
    lastCount: 2,
  });
  assert.deepEqual(
    calls.map((c) => c.method),
    ["GET", "PATCH", "GET"],
  );
});

test("null list status is rejected without writing and retains count on verification", async () => {
  const initial = fake();
  assert.deepEqual(
    await initial.run({
      lastCount: 1,
      request: async (req) => {
        await initial.request(req);
        return {
          status: 200,
          data: {
            id: 42,
            num_episodes: 3,
            my_list_status: {
              status: null,
              num_episodes_watched: 0,
              is_rewatching: false,
            },
          },
        };
      },
    }),
    { kind: "blocked", reason: "invalid-response", lastCount: 1 },
  );
  assert.deepEqual(
    initial.calls.map((c) => c.method),
    ["GET"],
  );

  const { run, request, calls } = fake();
  let wrote = false;
  const verified = await run({
    request: async (req) => {
      const response = await request(req);
      if (req.method === "PATCH") {
        wrote = true;
        return response;
      }
      if (wrote) {
        return {
          status: 200,
          data: {
            id: 42,
            num_episodes: 3,
            my_list_status: {
              status: null,
              num_episodes_watched: 2,
              is_rewatching: false,
            },
          },
        };
      }
      return response;
    },
  });
  assert.deepEqual(verified, {
    kind: "blocked",
    reason: "invalid-response",
    lastCount: 2,
  });
  assert.deepEqual(
    calls.map((c) => c.method),
    ["GET", "PATCH", "GET"],
  );
});
