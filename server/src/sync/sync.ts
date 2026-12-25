import type { z } from "zod";
import { transaction, type Database } from "../db.js";
import type { Files } from "../library/files.js";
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
type PrefChange = Extract<Change, { type: "trackPref" }>;
type PrefRow = {
  root_id: string;
  folder: string;
  value: string;
  at: number;
  device_id: string;
  seq: number;
};
/** Recently played items checked per library folder on every sync. */
const RECENT = 10;
/** How long a request is remembered; repeats come within seconds. */
const REMEMBER_MS = 24 * 3_600_000;

export class Sync {
  private statements;
  constructor(
    private db: Database,
    private items: Items,
    private files: Files,
    private pageSize = 200,
  ) {
    this.statements = {
      counter: db.prepare("SELECT value FROM sync_counter"),
      remember: db.prepare(
        "INSERT INTO sync_request(device_id,device_time,received_at) VALUES(?,?,?) ON CONFLICT DO UPDATE SET received_at=received_at RETURNING received_at",
      ),
      forget: db.prepare("DELETE FROM sync_request WHERE received_at<?"),
      itemsAfter: db.prepare(
        "SELECT id,seq,published FROM item WHERE seq>? ORDER BY seq LIMIT ?",
      ),
      prefsAfter: db.prepare(
        "SELECT * FROM track_pref WHERE seq>? ORDER BY seq LIMIT ?",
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
  ): Promise<Response> {
    const ignored: Response["ignored"] = [];
    const changes: { index: number; change: Change }[] = [];
    request.changes.forEach((raw, index) => {
      const parsed = changeSchema.safeParse(raw);
      if (parsed.success) changes.push({ index, change: parsed.data });
      else ignored.push({ index, reason: "invalid" });
    });
    // Before the transaction, because this reads the disk. An item that turns
    // out to have another file gets a new change number and is in this answer
    // or a later page.
    await this.files.refresh([
      ...(
        this.statements.itemsAfter.all(
          this.start(request.since),
          this.pageSize,
        ) as { id: string }[]
      ).map((row) => row.id),
      ...changes.flatMap(({ change }) =>
        "itemId" in change ? [change.itemId] : [],
      ),
      ...(this.statements.recent.all(RECENT) as { item_id: string }[]).map(
        (row) => row.item_id,
      ),
    ]);
    return transaction(this.db, () => {
      if (changes.length)
        this.apply(
          deviceId,
          request.deviceTime,
          this.firstArrival(deviceId, request.deviceTime, receivedAt),
          changes,
          ignored,
        );
      ignored.sort((a, b) => a.index - b.index);
      return { serverTime: Date.now(), ...this.page(request.since), ignored };
    });
  }
  /**
   * An HTTP client or proxy may send one request twice. Its changes would look
   * younger the second time and could replace newer ones, so the time of the
   * first arrival counts. The app itself sets a new `deviceTime` when it tries
   * again.
   */
  private firstArrival(
    deviceId: string,
    deviceTime: number,
    receivedAt: number,
  ): number {
    this.statements.forget.run(receivedAt - REMEMBER_MS);
    return (
      this.statements.remember.get(deviceId, deviceTime, receivedAt) as {
        received_at: number;
      }
    ).received_at;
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
      if (change.type === "trackPref") {
        if (!this.applyPref(deviceId, at, change))
          ignored.push({ index, reason: "unknown_folder" });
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
  private applyPref(deviceId: string, at: number, change: PrefChange) {
    const { rootId, folder, choice } = change;
    if (!this.statements.knownFolder.get(rootId, folder)) return false;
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
    const row = this.statements.pref.get(rootId, folder) as PrefRow | undefined;
    if (
      !row ||
      isNewer(next, { at: row.at, deviceId: row.device_id, value: row.value })
    )
      this.statements.savePref.run(
        rootId,
        folder,
        next.value,
        at,
        deviceId,
        this.items.nextSeq(),
      );
    return true;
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
  private page(
    since: number,
  ): Pick<Response, "cursor" | "more" | "items" | "trackPrefs"> {
    const start = this.start(since);
    const limit = this.pageSize + 1;
    const rows = [
      ...(
        this.statements.itemsAfter.all(start, limit) as {
          seq: number;
          published: string;
        }[]
      ).map((row) => ({ seq: row.seq, item: row })),
      ...(this.statements.prefsAfter.all(start, limit) as PrefRow[]).map(
        (row) => ({ seq: row.seq, pref: row }),
      ),
    ].sort((a, b) => a.seq - b.seq);
    const page = rows.slice(0, this.pageSize);
    return {
      cursor: page.at(-1)?.seq ?? start,
      more: rows.length > page.length,
      items: page.flatMap((row) =>
        "item" in row ? [JSON.parse(row.item.published) as SyncItem] : [],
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
  change: Exclude<Change, PrefChange>,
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
