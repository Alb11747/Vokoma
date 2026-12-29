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
  const members: NonNullable<ReturnType<typeof evidence>>[] = [];
  let invalid = false;
  let end = -Infinity;
  let knownEnd = false;
  let previous: (typeof candidates)[number] | undefined;
  let containsTarget = false;
  for (const part of candidates) {
    const overlaps = part.start < end || previous?.start === part.start;
    if (
      !overlaps &&
      (previous?.title !== part.title ||
        (knownEnd && part.start - end >= maxGap))
    ) {
      if (containsTarget) break;
      members.length = 0;
      invalid = false;
    }
    const file = evidence(items, part.id);
    if (
      overlaps ||
      !file ||
      part.start + file.durationMs > Date.now() - settled
    )
      invalid = true;
    if (file) members.push(file);
    // Without a duration a same-title boundary cannot be proved.
    knownEnd = !!file;
    end = Math.max(end, file ? part.start + file.durationMs : part.start);
    previous = part;
    if (part.id === id) containsTarget = true;
  }
  if (containsTarget && !invalid && members.length >= 2) return members;
}

export async function broadcast(
  db: Database,
  config: Config,
  items: Items,
  files: Files,
  id: string,
) {
  const read = () => membership(db, config, items, id);
  const members = transaction(db, read, "read");
  if (!members) return;
  // Only stat selected local files. For overflow, source compares against
  // the verified inventory even when the mount is offline.
  for (const member of members) {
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
      if (JSON.stringify(read()) !== JSON.stringify(members)) return;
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
