import { DatabaseSync } from "node:sqlite";
import { existsSync, renameSync, chmodSync, unlinkSync } from "node:fs";
import { randomUUID } from "node:crypto";

const schema = `
  CREATE TABLE IF NOT EXISTS device (id TEXT PRIMARY KEY, name TEXT NOT NULL, platform TEXT NOT NULL, refresh_hash TEXT UNIQUE NOT NULL, refresh_expires INTEGER NOT NULL, revoked INTEGER NOT NULL DEFAULT 0, previous_refresh_hash TEXT, previous_refresh_until INTEGER);
  CREATE TABLE IF NOT EXISTS media_file (id TEXT PRIMARY KEY, root_id TEXT NOT NULL, path TEXT NOT NULL, size INTEGER NOT NULL, mtime TEXT NOT NULL, probe TEXT, UNIQUE(root_id,path));
  CREATE TABLE IF NOT EXISTS login_limit (ip TEXT PRIMARY KEY, attempts INTEGER NOT NULL, reset INTEGER NOT NULL);`;
/**
 * State belongs to an item, not to a file: an archived recording gets another
 * extension and must keep its state. `folder` and `name` are only how a file
 * finds its item.
 */
const itemSchema = `
  CREATE TABLE item (id TEXT PRIMARY KEY, root_id TEXT NOT NULL, folder TEXT NOT NULL, name TEXT NOT NULL, kind TEXT, seq INTEGER UNIQUE, published TEXT, UNIQUE(root_id,folder,name));
  CREATE TABLE item_state (item_id TEXT PRIMARY KEY REFERENCES item(id), position_ms INTEGER, position_duration_ms INTEGER, position_at INTEGER, position_device TEXT, marked_at INTEGER, reset_at INTEGER) WITHOUT ROWID;
  CREATE TABLE watch_range (item_id TEXT NOT NULL REFERENCES item(id), kind TEXT NOT NULL, start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL, at INTEGER NOT NULL, PRIMARY KEY(item_id,kind,start_ms)) WITHOUT ROWID;
  CREATE TABLE track_pref (root_id TEXT NOT NULL, folder TEXT NOT NULL, value TEXT NOT NULL, at INTEGER NOT NULL, device_id TEXT NOT NULL, seq INTEGER UNIQUE NOT NULL, PRIMARY KEY(root_id,folder)) WITHOUT ROWID;
  CREATE TABLE sync_counter (id INTEGER PRIMARY KEY CHECK(id=1), value INTEGER NOT NULL);
  INSERT INTO sync_counter VALUES (1,0);
  ALTER TABLE media_file ADD COLUMN item_id TEXT REFERENCES item(id);
  ALTER TABLE media_file ADD COLUMN missing INTEGER NOT NULL DEFAULT 0;
  CREATE INDEX media_file_item ON media_file(item_id);`;
function addItems(db: DatabaseSync) {
  db.exec(itemSchema);
  const find = db.prepare(
    "SELECT id FROM item WHERE root_id=? AND folder=? AND name=?",
  );
  const insert = db.prepare(
    "INSERT INTO item(id,root_id,folder,name) VALUES(?,?,?,?)",
  );
  const link = db.prepare("UPDATE media_file SET item_id=? WHERE id=?");
  const files = db.prepare("SELECT id,root_id,path FROM media_file").all() as {
    id: string;
    root_id: string;
    path: string;
  }[];
  for (const file of files) {
    // Written out here, not shared with the library code: a migration must
    // keep doing the same when that code changes.
    const slash = file.path.lastIndexOf("/");
    const folder = slash < 0 ? "" : file.path.slice(0, slash);
    const name = file.path
      .slice(slash + 1)
      .replace(/\.(mkv|mp4|ts|webm|mov|avi|m4v)$/i, "");
    const found = find.get(file.root_id, folder, name) as
      { id: string } | undefined;
    const id = found?.id ?? randomUUID();
    if (!found) insert.run(id, file.root_id, folder, name);
    link.run(id, file.id);
  }
}
/**
 * Long work on a file, at most one of a kind for each. A copy is kept for as
 * long as a device that asked for it still needs it.
 */
const jobSchema = `
  CREATE TABLE job (id TEXT PRIMARY KEY, kind TEXT NOT NULL, file_id TEXT NOT NULL REFERENCES media_file(id), state TEXT NOT NULL CHECK(state IN ('queued','running','ready','failed')), created_at INTEGER NOT NULL, finished_at INTEGER, error TEXT, source TEXT, size INTEGER, UNIQUE(kind,file_id));
  CREATE TABLE copy_request (job_id TEXT NOT NULL REFERENCES job(id) ON DELETE CASCADE, device_id TEXT NOT NULL REFERENCES device(id), requested_at INTEGER NOT NULL, saved_at INTEGER, PRIMARY KEY(job_id,device_id)) WITHOUT ROWID;`;
/**
 * What a job of the kind "preview" found out: `result` is the answer for
 * devices, except for what is in `job`. `used_at` decides what goes first when
 * space runs out.
 */
const previewSchema = `
  CREATE TABLE preview (job_id TEXT PRIMARY KEY REFERENCES job(id) ON DELETE CASCADE, used_at INTEGER NOT NULL, result TEXT) WITHOUT ROWID;`;
// Array position + 1 is the version. Never edit an applied migration; append one.
export const migrations: readonly ((db: DatabaseSync) => void)[] = [
  (db) => db.exec(schema),
  addItems,
  (db) => db.exec(jobSchema),
  (db) => db.exec(previewSchema),
  (db) =>
    db.exec(`CREATE TABLE chat_clock(item_id TEXT PRIMARY KEY REFERENCES item(id), source TEXT NOT NULL, points TEXT NOT NULL) WITHOUT ROWID;
    CREATE TABLE chat(item_id TEXT PRIMARY KEY REFERENCES item(id),job_id TEXT UNIQUE NOT NULL REFERENCES job(id) ON DELETE CASCADE, used_at INTEGER NOT NULL, result TEXT) WITHOUT ROWID;`),
  (db) =>
    db.exec("ALTER TABLE chat ADD COLUMN retry_ms INTEGER NOT NULL DEFAULT 0"),
  (db) =>
    db.exec(`CREATE TABLE bookmark (
      id TEXT PRIMARY KEY, item_id TEXT NOT NULL REFERENCES item(id),
      position_ms INTEGER NOT NULL CHECK(position_ms>=0),
      name TEXT NOT NULL CHECK(length(name)<=256),
      subfolder TEXT CHECK(length(subfolder) BETWEEN 1 AND 128),
      deleted INTEGER NOT NULL CHECK(deleted IN (0,1)),
      at INTEGER NOT NULL, device_id TEXT NOT NULL, seq INTEGER NOT NULL UNIQUE
    ) WITHOUT ROWID;
    CREATE INDEX bookmark_item ON bookmark(item_id) WHERE deleted=0;`),
  (db) =>
    db.exec(`CREATE TABLE series_pref (
      series_key TEXT PRIMARY KEY, value TEXT NOT NULL, at INTEGER NOT NULL,
      device_id TEXT NOT NULL, seq INTEGER NOT NULL UNIQUE
    ) WITHOUT ROWID;`),
  (db) =>
    db.exec(`
    CREATE TABLE passkey (
      id TEXT PRIMARY KEY, ref TEXT UNIQUE NOT NULL, public_key BLOB NOT NULL,
      counter INTEGER NOT NULL, transports TEXT NOT NULL, kind TEXT NOT NULL,
      backed_up INTEGER NOT NULL, revoked INTEGER NOT NULL DEFAULT 0
    );
    CREATE TABLE enrollment (
      singleton INTEGER PRIMARY KEY CHECK(singleton=1), handle BLOB NOT NULL,
      generation INTEGER NOT NULL DEFAULT 0, invite TEXT, deadline INTEGER,
      setup TEXT, pending TEXT
    );
    INSERT INTO enrollment(singleton,handle) VALUES (1,randomblob(32));
    CREATE TABLE ceremony (
      digest TEXT PRIMARY KEY, purpose TEXT NOT NULL, challenge TEXT NOT NULL,
      origin TEXT NOT NULL, expires INTEGER NOT NULL, generation INTEGER NOT NULL, setup TEXT
    );
    CREATE TABLE passkey_limit (bucket TEXT PRIMARY KEY, attempts INTEGER NOT NULL, reset INTEGER NOT NULL);
    ALTER TABLE device ADD COLUMN passkey_id TEXT REFERENCES passkey(id);
    UPDATE device SET revoked=1 WHERE refresh_hash GLOB 'web:*';
  `),
  // Parsed seasons are nonnegative. All unknown seasons in a group share -1.
  (db) =>
    db.exec(`CREATE TABLE anime_title (
      series_key TEXT NOT NULL, season INTEGER NOT NULL CHECK(season>=-1),
      title TEXT NOT NULL CHECK(length(title) BETWEEN 1 AND 200),
      PRIMARY KEY(series_key,season)
    ) WITHOUT ROWID;`),
];

export function openDatabase(path: string, steps = migrations) {
  const existing = path !== ":memory:" && existsSync(path);
  const db = new DatabaseSync(path);
  try {
    db.exec("PRAGMA busy_timeout=5000");
    const version = (
      db.prepare("PRAGMA user_version").get() as { user_version: number }
    ).user_version;
    if (version > steps.length)
      throw new Error(
        `Database schema version ${version} is newer than supported version ${steps.length}`,
      );
    if (version < steps.length) {
      if (existing) {
        // VACUUM INTO makes a consistent file copy, including committed WAL data.
        // Replace the previous backup only after the new copy is complete.
        const temporary = `${path}.backup-${randomUUID()}`;
        try {
          db.exec(`VACUUM INTO '${temporary.replaceAll("'", "''")}'`);
          chmodSync(temporary, 0o600);
          // Another opener may have migrated before this copy was taken. Keep
          // the copy only if it still holds the pre-migration version, so a
          // late opener cannot replace the real recovery copy.
          const copy = new DatabaseSync(temporary, { readOnly: true });
          let copied: number;
          try {
            copied = (
              copy.prepare("PRAGMA user_version").get() as {
                user_version: number;
              }
            ).user_version;
          } finally {
            copy.close();
          }
          if (copied === version) renameSync(temporary, `${path}.bak`);
        } finally {
          if (existsSync(temporary)) unlinkSync(temporary);
        }
      }
      for (let index = version; index < steps.length; index++) {
        db.exec("BEGIN IMMEDIATE");
        try {
          // Another opener may have migrated while this connection waited.
          const lockedVersion = (
            db.prepare("PRAGMA user_version").get() as { user_version: number }
          ).user_version;
          if (lockedVersion > steps.length)
            throw new Error(
              `Database schema version ${lockedVersion} is newer than supported version ${steps.length}`,
            );
          if (lockedVersion <= index) {
            steps[index]!(db);
            db.exec(`PRAGMA user_version=${index + 1}`);
          }
          db.exec("COMMIT");
        } catch (cause) {
          db.exec("ROLLBACK");
          throw new Error(`Database migration ${index + 1} failed`, { cause });
        }
      }
    }
    db.exec("PRAGMA journal_mode=WAL");
    return db;
  } catch (error) {
    db.close();
    throw error;
  }
}
export type Database = ReturnType<typeof openDatabase>;

/** Runs `work` in one transaction. Do not nest. */
export function transaction<T>(
  db: Database,
  work: () => T,
  mode: "read" | "write" = "write",
): T {
  db.exec(mode === "read" ? "BEGIN" : "BEGIN IMMEDIATE");
  try {
    const result = work();
    db.exec("COMMIT");
    return result;
  } catch (error) {
    db.exec("ROLLBACK");
    throw error;
  }
}
