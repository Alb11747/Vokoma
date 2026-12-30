import { createHash } from "node:crypto";
import path from "node:path";
import { z } from "zod";
import { recording } from "../chat/clock.js";
import { rootSchema, type Config } from "../config.js";
import type { Database } from "../db.js";
import { HttpError } from "../errors.js";
import { smallerCopyBytes } from "../media/copies.js";
import { metadataSchema } from "../schemas.js";
import type { Items } from "./items.js";
import { seriesForItem } from "./series.js";

const candidateSchema = z.object({
  itemId: z.string(),
  fileId: z.string(),
  folder: z.string(),
  name: z.string(),
  sizeBytes: z.number(),
  copySize: z
    .int()
    .positive()
    .optional()
    .describe("Estimated bytes for a smaller copy of a known local source."),
  season: z.int().nullable(),
  episode: z.number().nullable(),
  startMs: z
    .int()
    .nullable()
    .describe("Recording start in UTC Unix milliseconds."),
  watched: z.boolean(),
  variants: z
    .array(z.object({ itemId: z.string(), watched: z.boolean() }))
    .optional()
    .describe("Other indexed items with this channel and exact start time."),
});
export const downloadCandidatesSchema = z.object({
  scope: z.object({
    rootId: z.string(),
    kind: rootSchema.shape.kind,
    title: z.string().nullable(),
    seriesKey: z.string().nullable(),
    channel: z.string().nullable(),
  }),
  candidates: z.array(candidateSchema),
  nextCursor: z.string().nullable(),
});

type Candidate = z.infer<typeof candidateSchema>;
type Key = [number, number, string];

// A recording start is unique after deduplication. Even if its preferred
// file changes between pages, never emit the same instant twice.
function key(row: Candidate): Key {
  return row.startMs === null
    ? [row.season ?? 1, row.episode!, row.itemId]
    : [1, row.startMs, ""];
}

function compare(a: Key, b: Key) {
  return a[0] - b[0] || a[1] - b[1] || a[2].localeCompare(b[2], "en");
}

function page(
  rows: Candidate[],
  binding: string,
  limit: number,
  cursor?: string,
) {
  let after = rows;
  if (cursor !== undefined) {
    const parsed = z
      .tuple([
        z.literal(binding),
        z.coerce.number().int().positive(),
        z.coerce.number(),
        z.string(),
      ])
      .safeParse(cursor.split(":"));
    if (!parsed.success)
      throw new HttpError(400, "invalid_request", "Invalid candidate cursor");
    const [, ...boundary] = parsed.data;
    after = rows.filter((row) => compare(key(row), boundary) > 0);
  }
  after.sort((a, b) => compare(key(a), key(b)));
  const candidates = after.slice(0, limit);
  const last = candidates.at(-1);
  const nextCursor =
    last && after.length > limit ? [binding, ...key(last)].join(":") : null;
  return { candidates, nextCursor };
}

export function downloadCandidates(
  db: Database,
  config: Config,
  items: Items,
  offersCopies: boolean,
  itemId: string,
  { limit, cursor }: { limit: number; cursor?: string },
) {
  const anchor = items.get(itemId);
  const root = config.roots.find((r) => r.id === anchor?.root_id);
  if (!anchor || !root || anchor.kind !== root.kind) return;
  const series = seriesForItem(anchor);
  const stream = root.kind === "stream" ? recording(anchor.name) : null;
  if (!series && !stream) return;
  const scope = {
    rootId: root.id,
    kind: root.kind,
    title: series?.title ?? null,
    seriesKey: series?.key ?? null,
    channel: stream?.channel ?? null,
  };

  // The root index includes previously visited sibling seasons. Read only
  // the watched bit of the sync projection, never ranges or probe data.
  // Put the anchor first so it keeps all variants even when a different
  // item has an archive. Within each item follow Items.offered ordering.
  const files = db
    .prepare(
      `SELECT i.id, i.folder, i.name, f.id AS fileId, f.path, f.size,
              json_extract(i.published, '$.watched') AS watched
       FROM item i JOIN media_file f ON f.item_id=i.id AND f.root_id=i.root_id
       WHERE i.root_id=? AND i.kind=? AND f.missing=0 AND f.size>0
       ORDER BY i.id=? DESC, f.path LIKE '%.mkv' DESC, f.path`,
    )
    .all(root.id, root.kind, itemId);
  const seen = new Set<string>();
  const unique = new Map<string | number, Candidate>();
  for (const row of files) {
    const id = String(row.id);
    if (seen.has(id)) continue;
    seen.add(id);
    const folder = String(row.folder);
    const name = String(row.name);
    let season: number | null = null;
    let episode: number | null = null;
    let startMs: number | null = null;
    if (stream) {
      const info = recording(name);
      if (info?.channel !== stream.channel) continue;
      startMs = info.start;
    } else {
      const info = seriesForItem({
        root_id: root.id,
        kind: root.kind,
        folder,
        name,
      });
      if (
        !info ||
        info.key !== series?.key ||
        info.special ||
        info.season === 0 ||
        info.episode === undefined
      )
        continue;
      season = info.season ?? null;
      episode = info.episode;
    }
    // Same channel and instant only. Do not infer broadcast membership
    // from titles or proximity. Each item keeps its own watched flag.
    const key = startMs ?? id;
    const previous = unique.get(key);
    if (previous) {
      previous.variants ??= [];
      previous.variants.push({ itemId: id, watched: row.watched === 1 });
      continue;
    }
    unique.set(key, {
      itemId: id,
      fileId: String(row.fileId),
      folder,
      name: path.posix.basename(String(row.path)),
      sizeBytes: Number(row.size),
      season,
      episode,
      startMs,
      watched: row.watched === 1,
    });
  }
  if (unique.get(stream?.start ?? itemId)?.itemId !== itemId) return;
  const binding = createHash("sha256")
    .update(JSON.stringify([itemId, scope]))
    .digest("base64url");
  const result = page([...unique.values()], binding, limit, cursor);
  // Overflow roots mix local and remote paths without indexing locality.
  // Never invoke smallerCopyBytes with unknown metadata: it assumes H.264.
  if (stream && offersCopies && !root.overflow) {
    for (const row of result.candidates) {
      const file = items.offered(row.itemId);
      if (!file?.probe || file.id !== row.fileId) continue;
      const { data } = metadataSchema.safeParse(JSON.parse(file.probe));
      if (
        !data ||
        data.fileId !== row.fileId ||
        data.name !== row.name ||
        data.sizeBytes !== row.sizeBytes
      )
        continue;
      const estimate = smallerCopyBytes(root.kind, row.sizeBytes, data);
      if (estimate && estimate > 0) row.copySize = estimate;
    }
  }
  return { scope, ...result };
}
