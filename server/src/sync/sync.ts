import { createHash } from "node:crypto";
import type { z } from "zod";
import { transaction, type Database } from "../db.js";
import type { Files } from "../library/files.js";
import { seriesForItem } from "../library/series.js";
import type { Items } from "../library/items.js";
import {
  changeSchema,
  type Change,
  type SyncItem,
  type syncRequestSchema,
  type syncResponseSchema,
} from "../schemas.js";
import {
  emptyState,
  isNewer,
  mergeStates,
  toServerTime,
  type WatchState,
} from "./merge.js";
type Request = z.infer<typeof syncRequestSchema>;
type Response = z.infer<typeof syncResponseSchema>;
type PrefChange = Extract<Change, { type: "trackPref" | "seriesTrackPref" }>;
type BookmarkChange = Extract<Change, { type: "bookmark" }>;
type Bookmark = Response["bookmarks"][number];
type BookmarkRow = Omit<Bookmark, "deleted"> & { deleted: number; seq: number };
const selectBookmark = `SELECT id AS bookmarkId,item_id AS itemId,position_ms AS positionMs,
  name,subfolder,deleted,at,device_id AS deviceId,seq FROM bookmark`;
function unpack({ seq, deleted, ...fields }: BookmarkRow) {
  return { seq, bookmark: { ...fields, deleted: Boolean(deleted) } };
}
function rank({
  at,
  deviceId,
  deleted,
  positionMs,
  name,
  subfolder,
}: Bookmark) {
  // true sorts after false, so a delete wins a full clock and device tie.
  return {
    at,
    deviceId,
    value: JSON.stringify([deleted, positionMs, name, subfolder]),
  };
}
type PrefRow = {
  value: string;
  at: number;
  device_id: string;
  seq: number;
};
type FolderPrefRow = PrefRow & { root_id: string; folder: string };
type SeriesPrefRow = PrefRow & { series_key: string };
/** Recently played items checked per library folder on every sync. */
const RECENT = 10;

export class Sync {
  private statements;
  private lastCheckedBookmarkItem = "";
  constructor(
    private db: Database,
    private items: Items,
    private files: Files,
    private pageSize = 200,
  ) {
    this.statements = {
      titles: db.prepare(
        "SELECT series_key AS seriesKey, NULLIF(season,-1) AS season, title FROM anime_title ORDER BY series_key, season",
      ),
      counter: db.prepare("SELECT value FROM sync_counter"),
      itemsAfter: db.prepare(
        "SELECT id,seq,published FROM item WHERE seq>? ORDER BY seq LIMIT ?",
      ),
      prefsAfter: db.prepare(
        "SELECT * FROM track_pref WHERE seq>? ORDER BY seq LIMIT ?",
      ),
      seriesPrefsAfter: db.prepare(
        "SELECT * FROM series_pref WHERE seq>? ORDER BY seq LIMIT ?",
      ),
      seriesPref: db.prepare("SELECT * FROM series_pref WHERE series_key=?"),
      saveSeriesPref: db.prepare(
        "INSERT OR REPLACE INTO series_pref(series_key,value,at,device_id,seq) VALUES(?,?,?,?,?)",
      ),
      bookmarksAfter: db.prepare(
        `${selectBookmark} WHERE seq>? ORDER BY seq LIMIT ?`,
      ),
      bookmark: db.prepare(`${selectBookmark} WHERE id=?`),
      saveBookmark:
        db.prepare(`INSERT INTO bookmark(id,item_id,position_ms,name,subfolder,deleted,at,device_id,seq)
        VALUES(?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET
        position_ms=excluded.position_ms,name=excluded.name,subfolder=excluded.subfolder,
        deleted=excluded.deleted,at=excluded.at,device_id=excluded.device_id,seq=excluded.seq`),
      bookmarked: db.prepare(
        "SELECT DISTINCT item_id FROM bookmark WHERE deleted=0 AND item_id>? ORDER BY item_id LIMIT ?",
      ),
      recent: db.prepare(
        "SELECT item_id FROM (SELECT item_id, row_number() OVER (PARTITION BY root_id ORDER BY position_at DESC) AS place FROM item_state JOIN item ON item.id=item_id WHERE position_at IS NOT NULL) WHERE place<=?",
      ),
      knownFolder: db.prepare(
        "SELECT 1 FROM item WHERE root_id=? AND folder=? AND kind IS NOT NULL LIMIT 1",
      ),
      pref: db.prepare("SELECT * FROM track_pref WHERE root_id=? AND folder=?"),
      savePref: db.prepare(
        "INSERT OR REPLACE INTO track_pref(root_id,folder,value,at,device_id,seq) VALUES(?,?,?,?,?,?)",
      ),
    };
  }
  /** `receivedAt` is the server's clock when the request arrived. */
  async run(
    deviceId: string,
    receivedAt: number,
    request: Request,
    recheckSession?: () => void,
  ): Promise<Response> {
    const ignored: Response["ignored"] = [];
    const changes: { index: number; change: Change }[] = [];
    request.changes.forEach((raw, index) => {
      const parsed = changeSchema.safeParse(raw);
      if (parsed.success) changes.push({ index, change: parsed.data });
      else ignored.push({ index, reason: "invalid" });
    });
    // Before the changes get numbers of their own and move the counter.
    const start = this.start(request.since);
    // Before the transaction, because this reads the disk. An item that turns
    // out to have another file gets a new change number and is in this answer
    // or a later page.
    // Rotate through live bookmarks so offline imports cannot turn every
    // incremental sync into a scan of the entire library.
    const bookmarked = this.statements.bookmarked.all(
      this.lastCheckedBookmarkItem,
      RECENT,
    ) as { item_id: string }[];
    this.lastCheckedBookmarkItem =
      bookmarked.length < RECENT ? "" : bookmarked.at(-1)!.item_id;
    await this.files.refresh([
      ...bookmarked.map((row) => row.item_id),
      ...(
        this.statements.itemsAfter.all(start, this.pageSize) as { id: string }[]
      ).map((row) => row.id),
      ...changes.flatMap(({ change }) =>
        "itemId" in change && change.type !== "seriesTrackPref"
          ? [change.itemId]
          : [],
      ),
      ...(this.statements.recent.all(RECENT) as { item_id: string }[]).map(
        (row) => row.item_id,
      ),
    ]);
    return transaction(this.db, () => {
      // A browser session may have expired or been replaced during disk
      // access. Keep this synchronous check under the same lock as apply.
      recheckSession?.();
      if (changes.length)
        this.apply(deviceId, request.deviceTime, receivedAt, changes, ignored);
      ignored.sort((a, b) => a.index - b.index);
      return {
        serverTime: Date.now(),
        ...this.page(start),
        ...this.titles(request.titleRevision),
        ignored,
      };
    });
  }
  // Hash the small set of manual edits independently of watch history.
  // A restore or a final clear must converge even with no published items.
  private titles(previous: Request["titleRevision"]) {
    if (previous === undefined) return {};
    const animeTitles = this.statements.titles.all() as NonNullable<
      Response["animeTitles"]
    >;
    const titleRevision = createHash("sha256")
      .update(JSON.stringify(animeTitles))
      .digest("hex");
    return previous === titleRevision
      ? { titleRevision }
      : { titleRevision, animeTitles };
  }
  private apply(
    deviceId: string,
    deviceTime: number,
    serverTime: number,
    changes: { index: number; change: Change }[],
    ignored: Response["ignored"],
  ) {
    const byItem = new Map<string, WatchState[]>();
    for (const { index, change } of changes) {
      const at = toServerTime(change.at, deviceTime, serverTime);
      if (change.type === "trackPref" || change.type === "seriesTrackPref") {
        const reason = this.applyPref(deviceId, at, change);
        if (reason) ignored.push({ index, reason });
        continue;
      }
      if (change.type === "bookmark") {
        if (!this.items.get(change.itemId))
          ignored.push({ index, reason: "unknown_item" });
        else if (!this.applyBookmark(deviceId, at, change))
          ignored.push({ index, reason: "invalid" });
        continue;
      }
      let states = byItem.get(change.itemId);
      if (!states) {
        if (!this.items.get(change.itemId)) {
          ignored.push({ index, reason: "unknown_item" });
          continue;
        }
        byItem.set(change.itemId, (states = []));
      }
      states.push(asState(change, at, deviceId));
    }
    for (const [id, states] of byItem) {
      // Join this request's changes before the stored state, and its ranges in
      // one go: merging sorts all ranges, too slow to do for each change.
      const sent = states
        .map((s) => ({ ...s, ranges: [] }))
        .reduce(mergeStates, emptyState);
      this.items.saveState(
        id,
        mergeStates(this.items.state(id), {
          ...sent,
          ranges: states.flatMap((s) => s.ranges),
        }),
      );
    }
  }
  private applyBookmark(deviceId: string, at: number, change: BookmarkChange) {
    const { bookmarkId, itemId, positionMs, name, subfolder, deleted } = change;
    const row = this.statements.bookmark.get(bookmarkId) as
      BookmarkRow | undefined;
    if (row) {
      if (row.itemId !== itemId) return false;
      if (
        !isNewer(rank({ ...change, at, deviceId }), rank(unpack(row).bookmark))
      )
        return true;
    }
    this.statements.saveBookmark.run(
      bookmarkId,
      itemId,
      positionMs,
      name,
      subfolder,
      Number(deleted),
      at,
      deviceId,
      this.items.nextSeq(),
    );
    this.items.publish(itemId);
    return true;
  }
  private applyPref(deviceId: string, at: number, change: PrefChange) {
    const { choice } = change;
    const series = change.type === "seriesTrackPref";
    if (series) {
      const item = this.items.get(change.itemId);
      if (!item) return "unknown_item";
      if (seriesForItem(item)?.key !== change.seriesKey) return "invalid";
    } else if (!this.statements.knownFolder.get(change.rootId, change.folder))
      return "unknown_folder";
    const key = series ? [change.seriesKey] : [change.rootId, change.folder];
    const select = series ? this.statements.seriesPref : this.statements.pref;
    const save = series
      ? this.statements.saveSeriesPref
      : this.statements.savePref;
    const next = {
      at,
      deviceId,
      // One spelling for equal choices, so repeating one changes nothing.
      value: JSON.stringify({
        audioLanguage: choice.audioLanguage,
        subtitles: Object.fromEntries(
          Object.entries(choice.subtitles)
            .sort(([a], [b]) => (a < b ? -1 : 1))
            .map(([audio, { kind, language }]) => [audio, { kind, language }]),
        ),
      }),
    };
    const row = select.get(...key) as PrefRow | undefined;
    if (
      !row ||
      isNewer(next, { at: row.at, deviceId: row.device_id, value: row.value })
    )
      save.run(...key, next.value, at, deviceId, this.items.nextSeq());
  }
  /**
   * A device that saw a higher number than the server ever gave out talks to a
   * restored older database, and gets everything again.
   */
  private start(since: number): number {
    const { value } = this.statements.counter.get() as { value: number };
    return since > value ? 0 : since;
  }
  /**
   * Pages follow the change numbers. Something that changes while a device
   * reads them moves behind the last page, so it can come twice but is never
   * left out.
   */
  private page(start: number): Omit<Response, "serverTime" | "ignored"> {
    const limit = this.pageSize + 1;
    const rows = [
      ...(
        this.statements.itemsAfter.all(start, limit) as {
          seq: number;
          published: string;
        }[]
      ).map((row) => ({ seq: row.seq, item: row })),
      ...(this.statements.prefsAfter.all(start, limit) as FolderPrefRow[]).map(
        (row) => ({ seq: row.seq, pref: row }),
      ),
      ...(
        this.statements.seriesPrefsAfter.all(start, limit) as SeriesPrefRow[]
      ).map((row) => ({ seq: row.seq, seriesPref: row })),
      ...(
        this.statements.bookmarksAfter.all(start, limit) as BookmarkRow[]
      ).map(unpack),
    ].sort((a, b) => a.seq - b.seq);
    const page = rows.slice(0, this.pageSize);
    return {
      cursor: page.at(-1)?.seq ?? start,
      more: rows.length > page.length,
      items: page.flatMap((row) =>
        "item" in row ? [JSON.parse(row.item.published) as SyncItem] : [],
      ),
      bookmarks: page.flatMap((row) =>
        "bookmark" in row ? [row.bookmark] : [],
      ),
      seriesTrackPrefs: page.flatMap((row) =>
        "seriesPref" in row
          ? [
              {
                seriesKey: row.seriesPref.series_key,
                at: row.seriesPref.at,
                choice: JSON.parse(
                  row.seriesPref.value,
                ) as PrefChange["choice"],
              },
            ]
          : [],
      ),
      trackPrefs: page.flatMap((row) =>
        "pref" in row
          ? [
              {
                rootId: row.pref.root_id,
                folder: row.pref.folder,
                at: row.pref.at,
                choice: JSON.parse(row.pref.value) as PrefChange["choice"],
              },
            ]
          : [],
      ),
    };
  }
}

/** One change as a state of its own, so that applying it is a merge. */
function asState(
  change: Exclude<Change, PrefChange | BookmarkChange>,
  at: number,
  deviceId: string,
): WatchState {
  switch (change.type) {
    case "position":
      return {
        ...emptyState,
        position: {
          positionMs: change.positionMs,
          durationMs: change.durationMs,
          at,
          deviceId,
        },
      };
    case "range": {
      const { startMs, endMs, kind } = change;
      return { ...emptyState, ranges: [{ startMs, endMs, kind, at }] };
    }
    case "markWatched":
      return { ...emptyState, markedAt: at };
    case "markUnwatched":
      return { ...emptyState, resetAt: at };
  }
}
