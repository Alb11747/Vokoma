import type { WatchRange } from "./merge.js";

export type LibraryKind = "anime" | "stream" | "movie" | "tv";
export type WatchedSettings = {
  ignoreStartMinutes: number;
  ignoreEndMinutes: number;
};
const MINUTE = 60_000;

/**
 * Whether enough of an item was seen (docs/ARCHITECTURE.md, section 8).
 * Skimmed parts count. `ranges` are sorted and disjoint, see `joinRanges`.
 */
export function isWatched(
  kind: LibraryKind,
  durationMs: number | null,
  ranges: readonly Pick<WatchRange, "startMs" | "endMs">[],
  settings: WatchedSettings,
): boolean {
  if (!durationMs || durationMs <= 0) return false;
  if (kind !== "stream")
    return sum(gaps(ranges, 0, durationMs)) <= durationMs * 0.2;
  const ignoredStart = settings.ignoreStartMinutes * MINUTE;
  const ignoredEnd = settings.ignoreEndMinutes * MINUTE;
  // In a short recording the ignored parts are most of it, and it would count
  // as watched after a minute. Judge all of it instead.
  const long = durationMs >= 3 * (ignoredStart + ignoredEnd);
  const start = long ? ignoredStart : 0;
  const end = long ? durationMs - ignoredEnd : durationMs;
  const missed = gaps(ranges, start, end);
  const total = sum(missed);
  return (
    missed.every((gap) => gap <= MINUTE) &&
    total < 3 * MINUTE &&
    // Three minutes is most of a recording of a few minutes.
    total <= (end - start) * 0.2
  );
}

const sum = (values: number[]) => values.reduce((a, b) => a + b, 0);
function gaps(
  ranges: readonly Pick<WatchRange, "startMs" | "endMs">[],
  start: number,
  end: number,
): number[] {
  const result: number[] = [];
  let seen = start;
  for (const range of ranges) {
    if (range.startMs >= end) break;
    if (range.startMs > seen) result.push(range.startMs - seen);
    seen = Math.max(seen, range.endMs);
  }
  if (seen < end) result.push(end - seen);
  return result;
}
