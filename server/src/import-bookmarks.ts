import { createHash } from "node:crypto";
import { existsSync, writeFileSync } from "node:fs";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";
import { buffer } from "node:stream/consumers";
import { z } from "zod";
import { loadConfig, type Config } from "./config.js";
import { migrations, transaction, type Database } from "./db.js";
import { Items } from "./library/items.js";
import { bookmarkInput } from "./schemas.js";

const text = z
  .string()
  .min(1)
  .refine((s) => s.isWellFormed() && !s.includes("\0"));
export const importRecord = z.strictObject({
  rootId: text.refine((s) => !!s.trim()),
  path: text.refine(
    (s) =>
      !s.includes("\\") &&
      !/^[a-z]:/i.test(s) &&
      s.split("/").every((part) => part && part !== "." && part !== ".."),
  ),
  ...bookmarkInput,
});
type Entry = z.infer<typeof importRecord>;

// UUIDv8 with a domain-separated SHA-256 payload. Paths can change on archive.
function importId(itemId: string, { positionMs, name }: Entry) {
  const bytes = createHash("sha256")
    .update(JSON.stringify(["vokoma/potplayer", itemId, positionMs, name]))
    .digest();
  bytes[6] = (bytes[6]! & 15) | 0x80;
  bytes[8] = (bytes[8]! & 63) | 0x80;
  const hex = bytes.toString("hex", 0, 16);
  return [
    hex.slice(0, 8),
    hex.slice(8, 12),
    hex.slice(12, 16),
    hex.slice(16, 20),
    hex.slice(20),
  ].join("-");
}

function processEntries(
  db: Database,
  config: Config,
  entries: Entry[],
  apply: boolean,
) {
  if (
    db.prepare("PRAGMA user_version").get()?.user_version !== migrations.length
  )
    throw new Error("Incompatible database");
  const roots = new Map(config.roots.map((r) => [r.id, r.kind]));
  // Include missing files. Only the extension of an archive is case-insensitive.
  const exact =
    db.prepare(`SELECT i.id FROM media_file f JOIN item i ON i.id=f.item_id
    WHERE f.root_id=? AND f.path=? AND i.root_id=f.root_id AND i.kind=?`);
  const archives =
    db.prepare(`SELECT i.id, f.path FROM media_file f JOIN item i ON i.id=f.item_id
    WHERE f.root_id=? AND i.root_id=f.root_id AND i.kind='stream'
    AND f.path>=? AND f.path<? AND substr(f.path,1,length(f.path)-4)=?
    AND lower(substr(f.path,-4))='.mkv'`);
  const existing = db.prepare("SELECT 1 FROM bookmark WHERE id=?");
  // Include manual bookmarks and tombstones under other UUIDs as well.
  const key = (id: string, ms: number, name: string) =>
    JSON.stringify([id, ms, name]);
  const seen = new Set<string>();
  for (const row of db
    .prepare("SELECT item_id,position_ms,name FROM bookmark")
    .iterate())
    seen.add(
      key(String(row.item_id), Number(row.position_ms), String(row.name)),
    );

  const counts = {
    total: entries.length,
    additions: 0,
    skipped: 0,
    unmapped: 0,
    ambiguous: 0,
  };
  const additions: { id: string; itemId: string; entry: Entry }[] = [];
  const report = entries.map((entry, index) => {
    const { rootId, path, positionMs, name } = entry;
    const source = { row: index + 1, rootId, path };
    const kind = roots.get(rootId);
    const match = kind && exact.get(rootId, path, kind);
    let candidates = match ? [{ id: match.id, path }] : [];
    if (!match && kind === "stream" && /\.ts$/i.test(path)) {
      const stem = path.slice(0, -3);
      // The binary range limits the indexed lookup to this exact stem plus a dot.
      candidates = archives.all(rootId, stem + ".", stem + "/", stem) as {
        id: string;
        path: string;
      }[];
    }
    const ids = new Set(candidates.map((c) => String(c.id)));
    if (ids.size !== 1) {
      const status = ids.size ? "ambiguous" : "unmapped";
      counts[status]++;
      return {
        ...source,
        status,
        reason: !kind
          ? "unknown-root"
          : ids.size
            ? "multiple-items"
            : "no-index-match",
        candidates,
      };
    }
    const itemId = String(candidates[0]!.id);
    const id = importId(itemId, entry);
    const tuple = key(itemId, positionMs, name);
    const reason = seen.has(tuple)
      ? "duplicate"
      : existing.get(id)
        ? "existing-id"
        : undefined;
    const status = reason ? "skipped" : "additions";
    if (!reason) additions.push({ id, itemId, entry });
    counts[status]++;
    seen.add(tuple);
    return {
      ...source,
      status,
      reason,
      itemId,
      id,
      matchedPath: candidates[0]!.path,
    };
  });
  if (apply && counts.additions) {
    const items = new Items(db, config, { refreshOnStart: false });
    const insert =
      db.prepare(`INSERT INTO bookmark(id,item_id,position_ms,name,subfolder,deleted,at,device_id,seq)
      VALUES(?,?,?,?,NULL,0,?,'potplayer-import',?)`);
    const now = Date.now();
    const changed = new Set<string>();
    for (const { id, itemId, entry } of additions) {
      insert.run(
        id,
        itemId,
        entry.positionMs,
        entry.name,
        now,
        items.nextSeq(),
      );
      changed.add(itemId);
    }
    for (const id of changed) items.publish(id);
  }
  return { counts, report };
}

export async function importBookmarks(configFile: string, args: string[]) {
  const apply = args.length === 1 && args[0] === "--apply";
  const reportFile = args.length === 2 && args[0] === "--report" && args[1];
  let error = "Usage: import-bookmarks [--apply | --report NEW_FILE]";
  try {
    if (args.length && !apply && (!reportFile || reportFile.startsWith("-")))
      throw new Error();
    error = "Invalid bookmark JSON. Expected the extractor array on stdin.";
    const raw: unknown = JSON.parse(
      new TextDecoder("utf-8", { fatal: true }).decode(
        await buffer(process.stdin),
      ),
    );
    if (!Array.isArray(raw)) throw new Error();
    const entries = raw.map((value, index) => {
      error = `Invalid bookmark at row ${index + 1}.`;
      return importRecord.parse(value);
    });
    error = "Could not load the server configuration.";
    const config = await loadConfig(configFile);
    error =
      "Import failed. Check the existing database, schema version and write access for apply.";
    const file = path.join(config.dataDirectory, "vokoma.sqlite");
    if (!existsSync(file)) throw new Error();
    const db = new DatabaseSync(file, { readOnly: !apply });
    try {
      db.exec("PRAGMA busy_timeout=5000");
      const { counts, report } = transaction(
        db,
        () => processEntries(db, config, entries, apply),
        apply ? "write" : "read",
      );
      if (reportFile) {
        error = "Cannot create private report. Choose a new writable file.";
        writeFileSync(reportFile, JSON.stringify(report, null, 2) + "\n", {
          flag: "wx",
          mode: 0o600,
        });
      }
      console.log(
        JSON.stringify({ mode: apply ? "apply" : "preview", ...counts }),
      );
    } finally {
      db.close();
    }
  } catch {
    // Parser, config and filesystem exceptions can contain private values.
    console.error(error);
    process.exitCode = 1;
  }
}
