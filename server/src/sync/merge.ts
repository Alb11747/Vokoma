/**
 * How changes from several devices become one state. Pure functions: every
 * merge gives the same result in any order and when repeated, so it does not
 * matter which device was offline for how long.
 */
export type RangeKind = "played" | "skimmed";
/** `at` is in server time, like every time in this file. */
export type WatchRange = {
  startMs: number;
  endMs: number;
  kind: RangeKind;
  at: number;
};
export type Position = {
  positionMs: number;
  durationMs: number | null;
  at: number;
  deviceId: string;
};
export type WatchState = {
  position: Position | null;
  /** When the user marked the item as watched by hand. */
  markedAt: number | null;
  /** When the user last marked it as unwatched. */
  resetAt: number | null;
  /** As stored: see `mergeRanges`. Use `joinRanges` for what is shown. */
  ranges: WatchRange[];
};
export const emptyState: WatchState = {
  position: null,
  markedAt: null,
  resetAt: null,
  ranges: [],
};

/**
 * Converts a device's time to server time by the age the change had when it was
 * sent, so it does not matter whether the device's clock is right.
 */
export function toServerTime(
  at: number,
  deviceTime: number,
  serverTime: number,
): number {
  return Math.max(0, Math.min(serverTime, at + (serverTime - deviceTime)));
}

/** Whether `next` replaces `current`. `value` only settles a full tie. */
export function isNewer(
  next: { at: number; deviceId: string; value: string },
  current: { at: number; deviceId: string; value: string },
): boolean {
  if (next.at !== current.at) return next.at > current.at;
  if (next.deviceId !== current.deviceId)
    return next.deviceId > current.deviceId;
  return next.value > current.value;
}

const ranked = (p: Position) => ({
  at: p.at,
  deviceId: p.deviceId,
  value: JSON.stringify([p.positionMs, p.durationMs]),
});
const latest = (a: number | null, b: number | null) =>
  a === null ? b : b === null ? a : Math.max(a, b);

export function mergeStates(a: WatchState, b: WatchState): WatchState {
  const resetAt = latest(a.resetAt, b.resetAt);
  const markedAt = latest(a.markedAt, b.markedAt);
  const live = (at: number) => resetAt === null || at > resetAt;
  return {
    position:
      a.position && b.position
        ? isNewer(ranked(b.position), ranked(a.position))
          ? b.position
          : a.position
        : (a.position ?? b.position),
    markedAt: markedAt !== null && live(markedAt) ? markedAt : null,
    resetAt,
    ranges: mergeRanges([...a.ranges, ...b.ranges].filter((r) => live(r.at))),
  };
}

/**
 * The stored form: for each kind, disjoint ranges that keep the newest time of
 * every moment. Neighbours with different times stay separate, and a played
 * range does not remove a skimmed one. Otherwise a reset between two changes
 * would give another result depending on the order they arrive in.
 */
export function mergeRanges(ranges: readonly WatchRange[]): WatchRange[] {
  return (["played", "skimmed"] as const).flatMap((kind) =>
    newestPerMoment(ranges.filter((r) => r.kind === kind)),
  );
}

function newestPerMoment(ranges: WatchRange[]): WatchRange[] {
  // Cut the time line at every start and end. Paint the pieces from the newest
  // range to the oldest; a painted piece is never painted again. `next` skips
  // painted pieces, which keeps thousands of overlapping ranges fast.
  const cuts = [...new Set(ranges.flatMap((r) => [r.startMs, r.endMs]))].sort(
    (a, b) => a - b,
  );
  const index = new Map(cuts.map((cut, i) => [cut, i]));
  const next = cuts.map((_, i) => i);
  const unpainted = (from: number) => {
    let i = from;
    while (next[i] !== i) {
      next[i] = next[next[i]!]!;
      i = next[i]!;
    }
    return i;
  };
  const times = new Array<number | undefined>(cuts.length);
  for (const range of [...ranges].sort((a, b) => b.at - a.at)) {
    const end = index.get(range.endMs)!;
    for (
      let i = unpainted(index.get(range.startMs)!);
      i < end;
      i = unpainted(i)
    ) {
      times[i] = range.at;
      next[i] = i + 1;
    }
  }
  const result: WatchRange[] = [];
  times.forEach((at, i) => {
    if (at === undefined) return;
    const last = result.at(-1);
    if (last?.at === at && last.endMs === cuts[i]) last.endMs = cuts[i + 1]!;
    else
      result.push({
        startMs: cuts[i]!,
        endMs: cuts[i + 1]!,
        kind: ranges[0]!.kind,
        at,
      });
  });
  return result;
}

/**
 * What devices get: ranges that touch are joined and keep the later time, and
 * played wins over skimmed. Sorted and disjoint.
 */
export function joinRanges(stored: readonly WatchRange[]): WatchRange[] {
  const joined = (kind: RangeKind) => {
    const result: WatchRange[] = [];
    for (const range of stored
      .filter((r) => r.kind === kind)
      .sort((a, b) => a.startMs - b.startMs)) {
      const last = result.at(-1);
      if (last && range.startMs <= last.endMs) {
        last.endMs = Math.max(last.endMs, range.endMs);
        last.at = Math.max(last.at, range.at);
      } else result.push({ ...range });
    }
    return result;
  };
  const played = joined("played");
  const skimmed: WatchRange[] = [];
  let first = 0;
  for (const range of joined("skimmed")) {
    let start = range.startMs;
    while (first < played.length && played[first]!.endMs <= start) first++;
    for (
      let i = first;
      i < played.length && played[i]!.startMs < range.endMs;
      i++
    ) {
      if (played[i]!.startMs > start)
        skimmed.push({ ...range, startMs: start, endMs: played[i]!.startMs });
      start = played[i]!.endMs;
    }
    if (start < range.endMs) skimmed.push({ ...range, startMs: start });
  }
  return [...played, ...skimmed].sort((a, b) => a.startMs - b.startMs);
}
