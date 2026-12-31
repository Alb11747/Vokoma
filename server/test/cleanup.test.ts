import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import test from "node:test";
import { preview } from "../src/lifecycle/preview.js";

const day = 86_400_000;
const nowMs = 100 * day;
const disk = { mounted: true, measuredMs: nowMs, freePercent: 15 };
const part = {
  id: "a",
  revision: "1",
  watchedRevision: "1",
  finalized: true,
  watched: true,
  playing: false,
  downloading: false,
};
const stream = {
  id: "s",
  kind: "stream",
  complete: true,
  watched: true,
  location: "library",
  files: [part, { ...part, id: "b" }],
};
const state = { nowMs, clockTrusted: true, disk, groups: [stream] };
const bin = { ...stream, location: "bin", enteredBinMs: nowMs - 7 * day };
const season = { ...stream, kind: "anime" };

function kept(input: unknown) {
  const report = preview(input);
  assert.ok(report.length);
  for (const row of report) {
    assert.equal(row.decision, "keep", JSON.stringify(input));
    assert.ok(row.reason);
    assert.ok(!("expiresMs" in row));
  }
}

test("free space selects the retention period at both boundaries", () => {
  for (const [freePercent, days] of [
    [0, 1],
    [4.99, 1],
    [5, 7],
    [14.99, 7],
    [15, 60],
    [100, 60],
  ]) {
    const [row] = preview({ ...state, disk: { ...disk, freePercent } });
    assert.equal(row.decision, "recycle");
    assert.equal(row.enteredBinMs, nowMs);
    assert.equal(row.expiresMs, nowMs + days * day);
    assert.equal(row.due, false);
    assert.match(row.reason, new RegExp(days + " day"));
  }
});

test("rewatches preserve entry even when the free-space tier changes", () => {
  for (const [freePercent, days, due] of [
    [4, 1, true],
    [5, 7, true],
    [15, 60, false],
  ]) {
    const [row] = preview({
      ...state,
      disk: { ...disk, freePercent },
      groups: [bin],
    });
    assert.equal(row.decision, "in-bin");
    assert.equal(row.enteredBinMs, bin.enteredBinMs);
    assert.equal(row.expiresMs, bin.enteredBinMs + days * day);
    assert.equal(row.due, due);
  }
  kept({ ...state, groups: [{ ...bin, watched: false }] });
});

test("untrusted clocks, inconsistent entry dates and disk uncertainty hold even overdue files", () => {
  const overdue = { ...state, groups: [{ ...bin, enteredBinMs: day }] };
  for (const clockTrusted of [undefined, false])
    kept({ ...overdue, clockTrusted });
  for (const reading of [
    undefined,
    {},
    { ...disk, mounted: false },
    { ...disk, measuredMs: undefined },
    { ...disk, measuredMs: nowMs + 1 },
    { ...disk, measuredMs: nowMs - 300001 },
    ...[null, -1, 101].map((freePercent) => ({ ...disk, freePercent })),
  ])
    kept({ ...overdue, disk: reading });
  for (const group of [
    { ...bin, enteredBinMs: null },
    { ...bin, enteredBinMs: nowMs + 1 },
    { ...bin, location: "library" },
    { ...bin, location: "mixed" },
  ])
    kept({ ...state, groups: [group] });
});

test("one uncertain part blocks the entire recording or season", () => {
  for (const group of [stream, season, bin]) {
    for (const change of [
      { complete: false },
      { files: [] },
      { watched: undefined },
    ])
      kept({ ...state, groups: [{ ...group, ...change }] });
    for (const change of [
      { finalized: false },
      { watched: false },
      { playing: true },
      { downloading: true },
      { revision: "2" },
      { watchedRevision: null },
      ...Object.keys(part)
        .filter((k) => k !== "id")
        .map((k) => ({ [k]: undefined })),
    ])
      kept({
        ...state,
        groups: [{ ...group, files: [part, { ...part, id: "b", ...change }] }],
      });
  }
});

test("ambiguous membership holds all affected groups", () => {
  kept({ ...state, groups: [stream, { ...season, id: "other" }] });
  kept({
    ...state,
    groups: [stream, { ...season, files: [{ ...part, id: "c" }] }],
  });
});

test("only a watched, complete season gets a recommendation, with no expiry", () => {
  const groups = [
    season,
    { ...stream, id: "other", kind: "movie", files: [{ ...part, id: "c" }] },
    { ...stream, id: "unknown", kind: null, files: [{ ...part, id: "d" }] },
  ];
  const report = preview({ ...state, groups });
  assert.deepEqual(
    report.map((r) => r.decision),
    ["recommend", "keep", "keep"],
  );
  assert.ok(report.every((r) => r.reason && !("expiresMs" in r)));
});

test("the standalone command reads only supplied JSON and rejects malformed input without echoing it", () => {
  const run = (input: string) =>
    spawnSync(
      process.execPath,
      ["--import", "tsx", "src/lifecycle/command.ts"],
      { input, encoding: "utf8" },
    );
  const ok = run(JSON.stringify(state));
  assert.equal(ok.status, 0, ok.stderr);
  assert.deepEqual(JSON.parse(ok.stdout), preview(state));
  const bad = run("invalid-input");
  assert.equal(bad.status, 1);
  assert.equal(bad.stdout, "");
  assert.doesNotMatch(bad.stderr, /invalid-input/);
});
