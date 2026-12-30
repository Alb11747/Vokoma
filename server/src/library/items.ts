import path from "node:path";
import { randomUUID } from "node:crypto";
import type { Config } from "../config.js";
import { transaction, type Database } from "../db.js";
import type { Metadata, SyncItem } from "../schemas.js";
import { joinRanges, type WatchRange, type WatchState } from "../sync/merge.js";
import { isWatched, type LibraryKind } from "../sync/watched.js";
import { seriesForItem } from "./series.js";
// Keep the serving types and the library's supported extensions in sync.
// Use the indexed name without probing or reading extra bytes on every seek.
const types = new Map([
  ["mkv", "video/x-matroska"],
  ["mp4", "video/mp4"],
  ["ts", "video/mp2t"],
  ["webm", "video/webm"],
  ["mov", "video/quicktime"],
  ["avi", "video/x-msvideo"],
  ["m4v", "video/mp4"],
]);
const extensions = [...types.keys()];
const media = new RegExp(`\\.(${extensions.join("|")})$`, "i");
export const isMedia = (name: string) => media.test(name);
export function mediaType(name: string, probe?: string | null) {
  const extension = media.exec(name)?.[1]?.toLowerCase();
  // A recording can be replaced with an MP4 without changing its .ts name.
  // Reuse the metadata fetched before browser playback, including for ranges.
  if (extension === "ts" && probe) {
    const formats = (JSON.parse(probe) as Metadata).container.split(",");
    if (formats.includes("mp4")) return "video/mp4";
    if (formats.includes("webm")) return "video/webm";
  }
  return types.get(extension ?? "") ?? "application/octet-stream";
}
export type ItemRow = {
  id: string;
  root_id: string;
  folder: string;
  name: string;
  kind: LibraryKind | null;
  seq: number | null;
  published: string | null;
};
type StateRow = {
  position_ms: number | null;
  position_duration_ms: number | null;
  position_at: number | null;
  position_device: string | null;
  marked_at: number | null;
  reset_at: number | null;
};
type OfferedFile = {
  id: string;
  path: string;
  size: number;
  mtime: string;
  probe: string | null;
};

/**
 * Items and what devices know about them. Every item with state or a live bookmark has a
 * `published` copy: the complete answer devices get. `publish` builds it again
 * and gives it a new change number only if something in it is different, so
 * callers may publish whenever something might have changed.
 *
 * Everything that writes here must run inside a transaction.
 */
export class Items {
  private statements;
  constructor(
    private db: Database,
    private config: Config,
    { refreshOnStart = true } = {},
  ) {
    this.statements = {
      byId: db.prepare("SELECT * FROM item WHERE id=?"),
      byName: db.prepare(
        "SELECT id FROM item WHERE root_id=? AND folder=? AND name=?",
      ),
      insert: db.prepare(
        "INSERT INTO item(id,root_id,folder,name,kind) VALUES(?,?,?,?,?)",
      ),
      // One item can have several files while an archive replaces a recording.
      offered: db.prepare(
        "SELECT id,path,size,mtime,probe FROM media_file WHERE item_id=? AND missing=0 ORDER BY path LIKE '%.mkv' DESC, path LIMIT 1",
      ),
      paths: db.prepare("SELECT path FROM media_file WHERE item_id=?"),
      state: db.prepare("SELECT * FROM item_state WHERE item_id=?"),
      bookmarked: db.prepare(
        "SELECT 1 FROM bookmark WHERE item_id=? AND deleted=0 LIMIT 1",
      ),
      saveState: db.prepare(
        "INSERT OR REPLACE INTO item_state(item_id,position_ms,position_duration_ms,position_at,position_device,marked_at,reset_at) VALUES(?,?,?,?,?,?,?)",
      ),
      ranges: db.prepare(
        "SELECT start_ms AS startMs,end_ms AS endMs,kind,at FROM watch_range WHERE item_id=? ORDER BY kind,start_ms",
      ),
      dropRanges: db.prepare("DELETE FROM watch_range WHERE item_id=?"),
      saveRange: db.prepare(
        "INSERT INTO watch_range(item_id,kind,start_ms,end_ms,at) VALUES(?,?,?,?,?)",
      ),
      publish: db.prepare("UPDATE item SET published=?,seq=? WHERE id=?"),
      // Unique and growing, but not without holes. Starting from the clock
      // keeps numbers growing after an older database backup is restored;
      // otherwise devices would skip changes with numbers they saw before.
      next: db.prepare(
        "UPDATE sync_counter SET value=max(value+1,?) RETURNING value",
      ),
    };
    // A one-off import publishes only the items it changes in its own transaction.
    if (!refreshOnStart) return;
    // Settings, roots and this program may have changed since the last start,
    // and with them what counts as watched.
    transaction(db, () => {
      const setKind = db.prepare(
        "UPDATE item SET kind=? WHERE root_id=? AND kind IS NOT ?",
      );
      for (const root of config.roots)
        setKind.run(root.kind, root.id, root.kind);
      for (const { item_id } of db
        .prepare(
          "SELECT item_id FROM item_state UNION SELECT item_id FROM bookmark WHERE deleted=0",
        )
        .all() as { item_id: string }[])
        this.publish(item_id);
    });
  }
  nextSeq(): number {
    return (this.statements.next.get(Date.now()) as { value: number }).value;
  }
  /** The item, unless devices cannot know it. */
  get(id: string): (ItemRow & { kind: LibraryKind }) | undefined {
    const row = this.statements.byId.get(id) as ItemRow | undefined;
    return row?.kind ? { ...row, kind: row.kind } : undefined;
  }
  /** Finds or creates the item of a file: same folder and name, any extension. */
  idFor(rootId: string, folder: string, fileName: string): string {
    const name = fileName.replace(media, "");
    const found = this.statements.byName.get(rootId, folder, name) as
      { id: string } | undefined;
    if (found) return found.id;
    const id = randomUUID();
    const kind = this.config.roots.find((r) => r.id === rootId)!.kind;
    this.statements.insert.run(id, rootId, folder, name, kind);
    return id;
  }
  /** Paths an item's file had or could have, for one that has none right now. */
  possiblePaths(item: ItemRow): string[] {
    const known = this.statements.paths.all(item.id) as { path: string }[];
    return [
      ...new Set([
        ...known.map((file) => file.path),
        ...extensions.map((e) =>
          path.posix.join(item.folder, `${item.name}.${e}`),
        ),
      ]),
    ];
  }
  offered(id: string): OfferedFile | undefined {
    return this.statements.offered.get(id) as OfferedFile | undefined;
  }
  state(id: string): WatchState {
    const row = this.statements.state.get(id) as StateRow | undefined;
    return {
      position:
        row && row.position_at !== null
          ? {
              positionMs: row.position_ms!,
              durationMs: row.position_duration_ms,
              at: row.position_at,
              deviceId: row.position_device!,
            }
          : null,
      markedAt: row?.marked_at ?? null,
      resetAt: row?.reset_at ?? null,
      ranges: this.statements.ranges.all(id) as WatchRange[],
    };
  }
  saveState(id: string, state: WatchState) {
    const { position } = state;
    this.statements.saveState.run(
      id,
      position?.positionMs ?? null,
      position?.durationMs ?? null,
      position?.at ?? null,
      position?.deviceId ?? null,
      state.markedAt,
      state.resetAt,
    );
    this.statements.dropRanges.run(id);
    // Not limited: only the user's own signed-in app writes these, and normal
    // playback leaves a few thousand ranges at most.
    for (const r of state.ranges)
      this.statements.saveRange.run(id, r.kind, r.startMs, r.endMs, r.at);
    this.publish(id);
  }
  publish(id: string) {
    const item = this.get(id);
    if (!item) return;
    if (!this.statements.state.get(id) && !this.statements.bookmarked.get(id)) {
      // The last bookmark's tombstone already carries the change. A fresh
      // sync must no longer include the unwatched item's old descriptor.
      if (item.published !== null || item.seq !== null)
        this.statements.publish.run(null, null, id);
      return;
    }
    const { position, markedAt, resetAt, ranges: stored } = this.state(id);
    const file = this.offered(id);
    const servable = this.config.roots.some((r) => r.id === item.root_id);
    const probed = file?.probe
      ? (JSON.parse(file.probe) as Metadata).durationMs
      : null;
    const durationMs = probed ?? position?.durationMs ?? null;
    const ranges = joinRanges(stored);
    const series = seriesForItem(item);
    const answer: SyncItem = {
      ...(series && { series }),
      itemId: item.id,
      name: item.name,
      rootId: item.root_id,
      folder: item.folder,
      kind: item.kind,
      file:
        file && servable
          ? {
              fileId: file.id,
              name: path.posix.basename(file.path),
              sizeBytes: file.size,
            }
          : null,
      durationMs,
      position: position && {
        positionMs: position.positionMs,
        deviceId: position.deviceId,
        at: position.at,
      },
      watched:
        markedAt !== null ||
        isWatched(item.kind, durationMs, ranges, this.config.watched),
      markedWatchedAt: markedAt,
      markedUnwatchedAt: resetAt,
      ranges,
    };
    const published = JSON.stringify(answer);
    if (published !== item.published)
      this.statements.publish.run(published, this.nextSeq(), id);
  }
}
