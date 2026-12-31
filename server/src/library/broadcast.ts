import { createHash } from "node:crypto";
import path from "node:path";
import { z } from "zod";
import { recording } from "../chat/clock.js";
import type { Config } from "../config.js";
import { transaction, type Database } from "../db.js";
import { HttpError } from "../errors.js";
import { settled } from "../media/copies.js";
import { metadataSchema } from "../schemas.js";
import { joinRanges } from "../sync/merge.js";
import { isWatched } from "../sync/watched.js";
import type { Files } from "./files.js";
import type { Items } from "./items.js";

export const broadcastSchema = z.object({
  revision: z.string(),
  durationMs: z.int().positive(),
  watched: z.boolean(),
  parts: z
    .array(
      z.object({
        itemId: z.string(),
        fileId: z.string(),
        durationMs: z.int().positive(),
        offsetMs: z.int().nonnegative(),
      }),
    )
    .min(2),
});

const maxGap = 10 * 60_000;
// A drive switch can repeat one ~2 s segment. Filename starts have ms
// precision and ffprobe durations round to the nearest ms. Allow another
// second for segment length variation and estimated container boundaries.
const maxOverlap = 3_000;

function evidence(items: Items, itemId: string) {
  const file = items.offered(itemId);
  if (!file?.probe || file.size <= 0) return;
  const result = metadataSchema.safeParse(JSON.parse(file.probe));
  if (!result.success) return;
  const { fileId, name, sizeBytes, durationMs } = result.data;
  if (
    fileId !== file.id ||
    name !== path.basename(file.path) ||
    sizeBytes !== file.size ||
    !durationMs ||
    !Number.isSafeInteger(durationMs) ||
    durationMs < 0
  )
    return;
  return { itemId, fileId, durationMs, source: `${file.size}:${file.mtime}` };
}

// No indexed broadcast ID yet. Chat clock offsets identify instants, not
// broadcasts. Consider every title on this channel before testing adjacency.
function membership(db: Database, config: Config, items: Items, id: string) {
  const target = items.get(id);
  if (target?.kind !== "stream") return;
  const info = recording(target.name);
  if (!info?.title.trim()) return;
  const roots = new Set(
    config.roots.filter((r) => r.kind === "stream").map((r) => r.id),
  );
  const rows = db
    .prepare("SELECT id,root_id,name FROM item WHERE kind='stream'")
    .all();
  const candidates = rows
    .flatMap((row) => {
      if (!roots.has(String(row.root_id))) return [];
      const part = recording(String(row.name));
      if (part?.channel !== info.channel) return [];
      return [{ ...part, id: String(row.id) }];
    })
    .sort((a, b) => a.start - b.start);
  // Keep missing and unprobed items in the order. Never bridge across
  // them or offer a prefix while the next apparent part is uncertain.
  type Evidence = NonNullable<ReturnType<typeof evidence>>;
  const members: Evidence[] = [];
  let boundary: Evidence[] = [];
  let previous: Evidence[] = [];
  let titles = new Set<string>();
  let invalid = false;
  let end = -Infinity;
  let furthest: Evidence | undefined;
  let knownEnd = false;
  let containsTarget = false;
  // A tie may include both a continuation and a title change. Decide
  // whether to split only after considering every title at that instant.
  for (const [start, batch] of Map.groupBy(candidates, (part) => part.start)) {
    const overlaps = start < end;
    const continues = batch.some((part) => titles.has(part.title));
    if (!overlaps && (!continues || (knownEnd && start - end >= maxGap))) {
      if (containsTarget) break;
      // A stale predecessor could have grown into this group. Check the
      // evidence for the cut too, without adding it to playback or revision.
      boundary = previous;
      // An earlier overlapping file can extend past the last start.
      if (furthest && !boundary.includes(furthest)) boundary.push(furthest);
      furthest = undefined;
      end = -Infinity;
      members.length = 0;
      invalid = false;
    }
    if (
      batch.length > 1 ||
      (overlaps && (!continues || end - start > maxOverlap))
    )
      invalid = true;
    titles = new Set(batch.map((part) => part.title));
    previous = [];
    for (const part of batch) {
      if (part.id === id) containsTarget = true;
      const file = evidence(items, part.id);
      if (!file || start + file.durationMs > Date.now() - settled)
        invalid = true;
      if (!file) continue;
      // Even a short continuation must add footage beyond the prior end.
      if (start + file.durationMs <= end) invalid = true;
      previous.push(file);
      members.push(file);
      if (start + file.durationMs > end) {
        end = start + file.durationMs;
        furthest = file;
      }
    }
    // Without a duration a same-title boundary cannot be proved.
    knownEnd = previous.length === batch.length;
  }
  if (containsTarget && !invalid && members.length >= 2)
    return { boundary, members };
}

export async function broadcast(
  db: Database,
  config: Config,
  items: Items,
  files: Files,
  id: string,
) {
  const read = () => membership(db, config, items, id);
  const snapshot = transaction(db, read, "read");
  if (!snapshot) return;
  const { boundary, members } = snapshot;
  // Only stat selected local files. For overflow, source compares against
  // the verified inventory even when the mount is offline.
  for (const member of [...boundary, ...members]) {
    try {
      const current = await files.source(member.fileId);
      if (
        current.source !== member.source ||
        Date.now() - current.changedAt < settled
      )
        return;
    } catch (error) {
      if (
        error instanceof HttpError &&
        [403, 404, 503].includes(error.statusCode)
      )
        return;
      // A whole local root can disappear before safeOpen resolves it.
      const code = (error as NodeJS.ErrnoException).code;
      if (code === "ENOENT" || code === "ENOTDIR") return;
      throw error;
    }
  }
  return transaction(
    db,
    () => {
      // A listing or archive replacement could have completed during stat.
      if (JSON.stringify(read()) !== JSON.stringify(snapshot)) return;
      // Both files play in full. A wall-clock overlap cannot tell us which
      // frames repeat, so keep the same offsets for seeks and watch credit.
      let durationMs = 0;
      const parts = members.map(({ itemId, fileId, durationMs: length }) => {
        const offsetMs = durationMs;
        durationMs += length;
        return { itemId, fileId, durationMs: length, offsetMs };
      });
      if (!Number.isSafeInteger(durationMs)) return;
      const ranges = parts.flatMap(({ itemId, durationMs, offsetMs }) => {
        const state = items.state(itemId);
        if (state.markedAt !== null)
          return [{ startMs: offsetMs, endMs: offsetMs + durationMs }];
        // A client may have reported a longer duration. Never let its ranges
        // grant credit on a neighbouring recording.
        return joinRanges(state.ranges)
          .filter((r) => r.startMs < durationMs)
          .map((r) => ({
            startMs: offsetMs + r.startMs,
            endMs: offsetMs + Math.min(durationMs, r.endMs),
          }));
      });
      return {
        revision: createHash("sha256")
          .update(JSON.stringify(parts))
          .digest("hex"),
        parts,
        durationMs,
        watched: isWatched("stream", durationMs, ranges, config.watched),
      };
    },
    "read",
  );
}
