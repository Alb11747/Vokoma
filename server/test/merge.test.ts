import { test } from "node:test";
import assert from "node:assert/strict";
import {
  emptyState,
  joinRanges,
  mergeRanges,
  mergeStates,
  toServerTime,
  type RangeKind,
  type WatchRange,
  type WatchState,
} from "../src/sync/merge.js";
import { isWatched } from "../src/sync/watched.js";

const range = (
  startMs: number,
  endMs: number,
  at: number,
  kind: RangeKind = "played",
): WatchRange => ({ startMs, endMs, kind, at });
const state = (part: Partial<WatchState>): WatchState => ({
  ...emptyState,
  ...part,
});
const position = (at: number, positionMs: number, deviceId = "a") =>
  state({ position: { positionMs, durationMs: 1000, at, deviceId } });
const ranges = (...list: WatchRange[]) => state({ ranges: list });
const reset = (at: number) => state({ resetAt: at });
const mark = (at: number) => state({ markedAt: at });
const merge = (...states: WatchState[]) =>
  states.reduce(mergeStates, emptyState);
function permutations<T>(list: T[]): T[][] {
  return list.length < 2
    ? [list]
    : list.flatMap((item, i) =>
        permutations(list.filter((_, j) => j !== i)).map((p) => [item, ...p]),
      );
}
/** A small repeatable random source, so a failure can be reproduced. */
function random(seed: number) {
  let value = seed;
  return (below: number) => {
    value = (value * 1103515245 + 12345) % 2147483648;
    return Math.floor((value / 2147483648) * below);
  };
}

test("device times become server times by age, for fast, slow and future clocks", () => {
  const server = 1_000_000;
  for (const skew of [0, 3_600_000, -900_000]) {
    const device = server + skew;
    assert.equal(toServerTime(device - 5000, device, server), server - 5000);
    // A change "after" sending means the device's clock was set back.
    assert.equal(toServerTime(device + 5000, device, server), server);
  }
  assert.equal(toServerTime(0, 2_000_000, server), 0);
});

test("the newest position wins; a tie goes to the higher device ID", () => {
  assert.equal(
    merge(position(2, 20), position(1, 90)).position!.positionMs,
    20,
  );
  for (const order of permutations([
    position(5, 10, "a"),
    position(5, 20, "c"),
    position(5, 30, "b"),
    position(5, 15, "c"),
  ]))
    assert.deepEqual(merge(...order).position, {
      positionMs: 20,
      durationMs: 1000,
      at: 5,
      deviceId: "c",
    });
});

test("ranges that touch or overlap join with the later time; gaps stay", () => {
  assert.deepEqual(
    joinRanges(
      mergeRanges([
        range(10, 20, 5),
        range(0, 10, 1),
        range(15, 30, 3),
        range(40, 50, 9),
      ]),
    ),
    [range(0, 30, 5), range(40, 50, 9)],
  );
  assert.deepEqual(joinRanges([]), []);
});

test("played wins over skimmed where they overlap", () => {
  assert.deepEqual(
    joinRanges(
      mergeRanges([
        range(0, 100, 9, "skimmed"),
        range(20, 40, 1),
        range(60, 70, 1),
        range(90, 120, 1),
        range(110, 130, 2, "skimmed"),
      ]),
    ),
    [
      range(0, 20, 9, "skimmed"),
      range(20, 40, 1),
      range(40, 60, 9, "skimmed"),
      range(60, 70, 1),
      range(70, 90, 9, "skimmed"),
      range(90, 120, 1),
      range(120, 130, 2, "skimmed"),
    ],
  );
});

test("a reset drops older ranges and marks, keeps newer ones and the position", () => {
  const before = merge(position(1, 500), ranges(range(0, 10, 2)), mark(3));
  const after = merge(before, reset(3));
  assert.deepEqual(after, { ...position(1, 500), resetAt: 3 });
  // An offline device brings back old ranges: still dropped.
  assert.deepEqual(merge(after, ranges(range(0, 10, 3))).ranges, []);
  assert.deepEqual(merge(after, mark(2)).markedAt, null);
  // Watching after the reset counts, also when the reset arrives last.
  assert.deepEqual(merge(ranges(range(0, 10, 4)), reset(3)).ranges, [
    range(0, 10, 4),
  ]);
  assert.equal(merge(mark(4), reset(3)).markedAt, 4);
  assert.equal(merge(reset(5), reset(3)).resetAt, 5);
});

test("a reset between two touching ranges gives one result in any order", () => {
  for (const order of permutations([
    ranges(range(0, 10, 1)),
    reset(3),
    ranges(range(10, 20, 5)),
    ranges(range(0, 15, 2, "skimmed")),
  ]))
    assert.deepEqual(merge(...order).ranges, [range(10, 20, 5)]);
});

test("any order, grouping and repetition of changes gives the same state", () => {
  const next = random(7);
  for (let round = 0; round < 300; round++) {
    const changes = Array.from({ length: 6 }, () => {
      const at = next(12);
      switch (next(6)) {
        case 0:
          return position(at, next(4), "abc"[next(3)]);
        case 1:
          return mark(at);
        case 2:
          return reset(at);
        default: {
          const start = next(20);
          return ranges(
            range(
              start,
              start + 1 + next(10),
              at,
              next(3) ? "played" : "skimmed",
            ),
          );
        }
      }
    });
    const expected = merge(...changes);
    for (let i = 0; i < 20; i++) {
      const shuffled = [...changes, changes[next(6)]!]
        .map((change) => ({ change, key: next(1000) }))
        .sort((a, b) => a.key - b.key)
        .map(({ change }) => change);
      const cut = next(7);
      assert.deepEqual(
        mergeStates(
          merge(...shuffled.slice(cut)),
          merge(...shuffled.slice(0, cut)),
        ),
        expected,
        `round ${round}`,
      );
    }
    // The painted ranges match a plain check of every moment.
    const alive = changes
      .flatMap((c) => c.ranges)
      .filter((r) => expected.resetAt === null || r.at > expected.resetAt);
    const covers = (list: WatchRange[], kind: RangeKind, t: number) =>
      Math.max(
        -1,
        ...list
          .filter((r) => r.kind === kind && r.startMs <= t && t < r.endMs)
          .map((r) => r.at),
      );
    const shown = joinRanges(expected.ranges);
    for (let t = 0; t < 32; t++) {
      const played = covers(alive, "played", t);
      const skimmed = covers(alive, "skimmed", t);
      assert.equal(covers(expected.ranges, "played", t), played);
      assert.equal(covers(expected.ranges, "skimmed", t), skimmed);
      assert.equal(covers(shown, "played", t) >= 0, played >= 0);
      assert.equal(
        covers(shown, "skimmed", t) >= 0,
        skimmed >= 0 && played < 0,
      );
    }
  }
});

test("ten thousand overlapping ranges merge quickly", () => {
  const many = Array.from({ length: 10_000 }, (_, i) =>
    range(i, i + 10_000, i),
  );
  const started = performance.now();
  assert.equal(joinRanges(mergeRanges(many)).length, 1);
  assert.ok(performance.now() - started < 2000);
});

const settings = { ignoreStartMinutes: 15, ignoreEndMinutes: 5 };
const minutes = (...pairs: [number, number][]) =>
  pairs.map(([a, b]) => ({ startMs: a * 60_000, endMs: b * 60_000 }));
test("anime, movies and TV are watched at 80 percent", () => {
  for (const kind of ["anime", "movie", "tv"] as const) {
    const watched = (...pairs: [number, number][]) =>
      isWatched(kind, 100 * 60_000, minutes(...pairs), settings);
    assert.equal(watched([0, 80]), true);
    assert.equal(watched([20, 60], [61, 101]), false);
    assert.equal(watched([10, 50], [60, 100]), true);
    assert.equal(watched([0, 79.9]), false);
    assert.equal(watched(), false);
  }
  assert.equal(isWatched("anime", null, minutes([0, 80]), settings), false);
});
test("streams are watched without a significant gap outside the ignored parts", () => {
  const watched = (...pairs: [number, number][]) =>
    isWatched("stream", 180 * 60_000, minutes(...pairs), settings);
  assert.equal(watched([15, 175]), true);
  assert.equal(watched([0, 10], [15, 175]), true);
  assert.equal(watched([16, 175]), true);
  assert.equal(watched([16.1, 175]), false);
  assert.equal(watched([15, 60], [61, 175]), true);
  assert.equal(watched([15, 60], [61.1, 175]), false);
  // Gaps of a minute each: fine below three minutes in total.
  assert.equal(watched([15, 60], [61, 90], [91, 174.1]), true);
  assert.equal(watched([15, 60], [61, 90], [91, 174]), false);
  assert.equal(watched(), false);
  assert.equal(
    isWatched("stream", 180 * 60_000, minutes([0, 180]), {
      ignoreStartMinutes: 0,
      ignoreEndMinutes: 0,
    }),
    true,
  );
  assert.equal(
    isWatched("stream", 180 * 60_000, minutes([15, 175]), {
      ignoreStartMinutes: 5,
      ignoreEndMinutes: 5,
    }),
    false,
  );
});
test("short recordings are not watched without being played", () => {
  const watched = (duration: number, ...pairs: [number, number][]) =>
    isWatched("stream", duration * 60_000, minutes(...pairs), settings);
  for (const duration of [0.5, 1, 2, 10, 20, 20.5, 21, 22, 23, 30])
    assert.equal(watched(duration), false, `${duration} minutes`);
  assert.equal(watched(10, [0, 10]), true);
  assert.equal(watched(10, [2, 10]), false);
  assert.equal(watched(2, [0.9, 1.1]), false);
  // The ignored parts count from three times their length: 60 minutes.
  assert.equal(watched(21, [15, 16]), false);
  assert.equal(watched(59.9, [15, 54.9]), false);
  assert.equal(watched(59.9, [0, 59.9]), true);
  assert.equal(watched(60, [15, 55]), true);
});
