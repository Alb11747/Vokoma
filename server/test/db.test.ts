import { test } from "node:test";
import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import {
  copyFileSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
  mkdirSync,
} from "node:fs";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { openDatabase, migrations } from "../src/db.js";

// Tests of the mechanism itself stay on version 1, so that a new migration does
// not change them.
const v1 = migrations.slice(0, 1);
function fixture(t: import("node:test").TestContext) {
  const dir = mkdtempSync(join(tmpdir(), "vokoma-db-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return { dir, path: join(dir, "database.sqlite") };
}
function version(db: DatabaseSync) {
  return db.prepare("PRAGMA user_version").get()!.user_version;
}
function seed(path: string) {
  const db = openDatabase(path, v1);
  db.exec("INSERT INTO login_limit VALUES ('fixture', 3, 123)");
  db.close();
}

test("fresh database runs migrations once and needs no backup", (t) => {
  const { path, dir } = fixture(t);
  let db = openDatabase(path, v1);
  assert.equal(version(db), 1);
  assert.equal(
    db
      .prepare(
        "SELECT previous_refresh_hash, previous_refresh_until FROM device",
      )
      .all().length,
    0,
  );
  db.close();
  db = openDatabase(path, v1);
  assert.equal(version(db), 1);
  db.close();
  assert.deepEqual(readdirSync(dir), ["database.sqlite"]);
});

test("current unversioned database is stamped without schema or data changes", (t) => {
  const { path } = fixture(t);
  let db = new DatabaseSync(path);
  // Frozen CREATE text from main before versioned migrations were introduced.
  db.exec(
    readFileSync(new URL("./fixtures/schema-v1.sql", import.meta.url), "utf8"),
  );
  db.exec("INSERT INTO login_limit VALUES ('fixture', 3, 123)");
  const schema = db.prepare("SELECT * FROM sqlite_schema").all();
  db.close();
  db = openDatabase(path, v1);
  assert.equal(version(db), 1);
  assert.deepEqual(db.prepare("SELECT * FROM sqlite_schema").all(), schema);
  assert.equal(
    db.prepare("SELECT attempts FROM login_limit").get()!.attempts,
    3,
  );
  db.close();
  const backup = new DatabaseSync(`${path}.bak`);
  assert.equal(version(backup), 0);
  assert.equal(
    backup.prepare("SELECT attempts FROM login_limit").get()!.attempts,
    3,
  );
  backup.close();
});

test("a later migration replaces the previous backup", (t) => {
  const { path, dir } = fixture(t);
  seed(path);
  // A later migration replaces the backup rather than accumulating copies.
  const db = openDatabase(path, [
    ...v1,
    (db) => db.exec("CREATE TABLE next (id TEXT)"),
  ]);
  assert.equal(version(db), 2);
  db.close();
  assert.deepEqual(readdirSync(dir).sort(), [
    "database.sqlite",
    "database.sqlite.bak",
  ]);
  const backup = new DatabaseSync(`${path}.bak`);
  assert.equal(version(backup), 1);
  backup.close();
});

test("newer database is refused without changing it or creating a backup", (t) => {
  const { path, dir } = fixture(t);
  const db = new DatabaseSync(path);
  db.exec("PRAGMA user_version=99");
  db.close();
  const before = readFileSync(path);
  assert.throws(
    () => openDatabase(path, v1),
    /version 99 is newer than supported version 1/,
  );
  assert.deepEqual(readFileSync(path), before);
  assert.deepEqual(readdirSync(dir), ["database.sqlite"]);
});

test("failing migration rolls back schema, data and version", (t) => {
  const { path } = fixture(t);
  seed(path);
  const before = readFileSync(path);
  assert.throws(
    () =>
      openDatabase(path, [
        ...v1,
        (db) => {
          db.exec(
            "ALTER TABLE device ADD COLUMN example TEXT; DELETE FROM login_limit",
          );
          throw new Error("fixture failure");
        },
      ]),
    /migration 2 failed/,
  );
  assert.deepEqual(readFileSync(path), before);
  // VACUUM INTO preserves the logical snapshot, not SQLite page/header bytes.
  const backup = new DatabaseSync(`${path}.bak`);
  assert.equal(version(backup), 1);
  assert.equal(
    backup.prepare("SELECT attempts FROM login_limit").get()!.attempts,
    3,
  );
  assert.equal(
    backup
      .prepare(
        "SELECT name FROM pragma_table_info('device') WHERE name='example'",
      )
      .get(),
    undefined,
  );
  backup.close();
  const db = openDatabase(path, v1);
  assert.equal(version(db), 1);
  assert.equal(
    db.prepare("SELECT attempts FROM login_limit").get()!.attempts,
    3,
  );
  db.close();
});

test("backup includes committed data still in the WAL", (t) => {
  const { path } = fixture(t);
  const writer = openDatabase(path, v1);
  try {
    writer.exec(
      "PRAGMA wal_autocheckpoint=0; PRAGMA user_version=0; INSERT INTO login_limit VALUES ('wal',4,123)",
    );
    const db = openDatabase(path, v1);
    db.close();
    const backup = new DatabaseSync(`${path}.bak`);
    try {
      assert.equal(version(backup), 0);
      assert.equal(
        backup.prepare("SELECT attempts FROM login_limit WHERE ip='wal'").get()!
          .attempts,
        4,
      );
    } finally {
      backup.close();
    }
  } finally {
    writer.close();
  }
});

test("a failed backup stops startup without changing the database", (t) => {
  const { path, dir } = fixture(t);
  const db = new DatabaseSync(path);
  db.exec(
    readFileSync(new URL("./fixtures/schema-v1.sql", import.meta.url), "utf8"),
  );
  db.exec("INSERT INTO login_limit VALUES ('fixture', 3, 123)");
  db.close();
  const before = readFileSync(path);
  // A directory cannot be replaced by the completed backup, even when tests run as root.
  mkdirSync(`${path}.bak`);
  assert.throws(() => openDatabase(path, v1), { code: "EISDIR" });
  assert.deepEqual(readFileSync(path), before);
  assert.deepEqual(readdirSync(dir).sort(), [
    "database.sqlite",
    "database.sqlite.bak",
  ]);
});

test("concurrent openers recheck the version after acquiring the write lock", async (t) => {
  const { path } = fixture(t);
  // An opener may still be reading when this commits.
  const locker = new DatabaseSync(path, { timeout: 5000 });
  locker.exec("BEGIN IMMEDIATE");
  t.after(() => locker.close());
  const children = [0, 1].map(() => {
    const child = spawn(
      process.execPath,
      [
        "--import",
        "tsx",
        "--input-type=module",
        "-e",
        `
      import {DatabaseSync} from 'node:sqlite';
      import {openDatabase, migrations} from ${JSON.stringify(new URL("../src/db.ts", import.meta.url).href)};
      const exec = DatabaseSync.prototype.exec;
      let announced = false;
      DatabaseSync.prototype.exec = function(sql) {
        if (sql === 'BEGIN IMMEDIATE' && !announced) {
          announced = true;
          process.send('waiting');
        }
        return exec.call(this, sql);
      };
      const db = openDatabase(${JSON.stringify(path)}, [...migrations.slice(0, 1),
        db => db.exec('ALTER TABLE device ADD COLUMN concurrency_fixture TEXT')]);
      db.close();
      process.disconnect();
    `,
      ],
      { stdio: ["ignore", "pipe", "pipe", "ipc"] },
    );
    let diagnostic = "";
    child.stderr.on("data", (chunk) => {
      diagnostic += chunk;
    });
    t.after(() => {
      if (child.exitCode === null) child.kill();
    });
    const completed = once(child, "exit").then(([code]) =>
      assert.equal(code, 0, diagnostic),
    );
    const waiting = Promise.race([
      once(child, "message").then(([message]) =>
        assert.equal(message, "waiting"),
      ),
      completed.then(() => {
        throw new Error("opener exited before waiting for the lock");
      }),
    ]);
    return { completed, waiting };
  });
  await Promise.all(children.map((child) => child.waiting));
  locker.exec("COMMIT");
  await Promise.all(children.map((child) => child.completed));
  const db = new DatabaseSync(path);
  try {
    assert.equal(version(db), 2);
    assert.equal(
      db.prepare("SELECT concurrency_fixture FROM device").all().length,
      0,
    );
  } finally {
    db.close();
  }
});

test("version 2 keeps devices and files, and gives every file its item", (t) => {
  const { path } = fixture(t);
  let db = openDatabase(path, v1);
  db.exec(
    "INSERT INTO device(id,name,platform,refresh_hash,refresh_expires,previous_refresh_hash,previous_refresh_until) VALUES ('d','Phone','android','hash',99,'old',50); INSERT INTO login_limit VALUES ('fixture',3,123)",
  );
  const insert = db.prepare(
    "INSERT INTO media_file(id,root_id,path,size,mtime,probe) VALUES(?,?,?,7,'8',?)",
  );
  const paths = [
    ["a", "one", "Folder/Part 1.ts", '{"durationMs":5}'],
    ["b", "one", "Folder/Part 1.MKV", null],
    ["c", "one", "Folder/Part 1.5.ts", null],
    ["d", "one", "Part 1.ts", null],
    ["e", "two", "Folder/Part 1.ts", null],
    ["f", "one", "Folder/Deep/Part 1.ts", null],
    ["g", "one", "Folder/Part 1.ts.mkv", null],
  ] as const;
  for (const row of paths) insert.run(...row);
  const devices = db.prepare("SELECT *,NULL AS passkey_id FROM device").all();
  const files = db.prepare("SELECT * FROM media_file ORDER BY id").all();
  db.close();

  db = openDatabase(path);
  assert.equal(version(db), migrations.length);
  assert.deepEqual(db.prepare("SELECT * FROM device").all(), devices);
  assert.equal(
    db.prepare("SELECT attempts FROM login_limit").get()!.attempts,
    3,
  );
  assert.deepEqual(
    db
      .prepare(
        "SELECT id,root_id,path,size,mtime,probe FROM media_file ORDER BY id",
      )
      .all(),
    files,
  );
  const items = db
    .prepare(
      "SELECT media_file.id AS file, item.id AS item, item.root_id, folder, name FROM media_file JOIN item ON item.id=item_id ORDER BY media_file.id",
    )
    .all() as Record<string, string>[];
  assert.deepEqual(
    items.map((i) => [i.root_id, i.folder, i.name]),
    [
      ["one", "Folder", "Part 1"],
      ["one", "Folder", "Part 1"],
      ["one", "Folder", "Part 1.5"],
      ["one", "", "Part 1"],
      ["two", "Folder", "Part 1"],
      ["one", "Folder/Deep", "Part 1"],
      ["one", "Folder", "Part 1.ts"],
    ],
  );
  assert.equal(items[0]!.item, items[1]!.item);
  assert.equal(new Set(items.map((i) => i.item)).size, 6);
  assert.equal(db.prepare("SELECT count(*) AS n FROM item").get()!.n, 6);
  assert.deepEqual(db.prepare("PRAGMA foreign_key_check").all(), []);
  db.close();
  const backup = new DatabaseSync(`${path}.bak`);
  assert.equal(version(backup), 1);
  backup.close();
});

test("versions 3 and 4 add jobs and keeps what users did", (t) => {
  const { path } = fixture(t);
  let db = openDatabase(path, migrations.slice(0, 2));
  db.exec(`
    INSERT INTO device(id,name,platform,refresh_hash,refresh_expires) VALUES ('d','Phone','android','hash',99);
    INSERT INTO item(id,root_id,folder,name,kind,seq,published) VALUES ('i','one','','Part 1','stream',5,'{}');
    INSERT INTO item_state(item_id,position_ms,position_at,position_device) VALUES ('i',1000,2,'d');
    INSERT INTO watch_range VALUES ('i','played',0,1000,2);
    INSERT INTO track_pref VALUES ('one','','{}',2,'d',6);
    INSERT INTO media_file(id,root_id,path,size,mtime,item_id) VALUES ('f','one','Part 1.ts',7,'8','i');`);
  const tables = ["device", "item", "item_state", "watch_range", "track_pref"];
  const content = () =>
    [...tables, "media_file", "sync_counter"].map((table) =>
      db.prepare(`SELECT * FROM ${table}`).all(),
    );
  const before = content();
  for (const device of before[0]!) device.passkey_id = null;
  db.close();

  db = openDatabase(path);
  assert.equal(version(db), migrations.length);
  assert.deepEqual(content(), before);
  db.exec(`
    INSERT INTO job(id,kind,file_id,state,created_at) VALUES ('j','copy','f','queued',1);
    INSERT INTO job(id,kind,file_id,state,created_at) VALUES ('k','other','f','queued',1);
    INSERT INTO copy_request(job_id,device_id,requested_at) VALUES ('j','d',1);`);
  db.exec(`
    INSERT INTO preview(job_id,used_at) VALUES ('k',1);`);
  assert.throws(() =>
    db.exec(
      "INSERT INTO job(id,kind,file_id,state,created_at) VALUES ('l','copy','f','queued',1)",
    ),
  );
  db.exec("DELETE FROM job WHERE id='j'");
  assert.deepEqual(db.prepare("SELECT * FROM copy_request").all(), []);
  db.exec("DELETE FROM job WHERE id='k'");
  assert.deepEqual(db.prepare("SELECT * FROM preview").all(), []);
  db.close();
  const backup = new DatabaseSync(`${path}.bak`);
  assert.equal(version(backup), 2);
  backup.close();
});

test("version 5 preserves the item and its existing preview job", (t) => {
  const { path } = fixture(t);
  let db = openDatabase(path, migrations.slice(0, 4));
  db.exec(`
    INSERT INTO item(id,root_id,folder,name,kind) VALUES('i','r','','Clip','stream');
    INSERT INTO media_file(id,root_id,path,size,mtime,item_id) VALUES('f','r','Clip.ts',7,'8','i');
    INSERT INTO job(id,kind,file_id,state,created_at) VALUES('p','preview','f','ready',1);
    INSERT INTO preview VALUES('p',4,'{}');`);
  db.close();
  db = openDatabase(path);
  assert.equal(version(db), migrations.length);
  assert.equal(
    db
      .prepare(
        "SELECT used_at FROM preview JOIN job ON job_id=id WHERE file_id='f'",
      )
      .get()!.used_at,
    4,
  );
  db.exec("INSERT INTO chat_clock VALUES('i','7:8','[]')");
  assert.deepEqual(db.prepare("PRAGMA foreign_key_check").all(), []);
  db.close();
});

test("version 6 keeps queued chat and adds retry delays", (t) => {
  const { path } = fixture(t);
  let db = openDatabase(path, migrations.slice(0, 5));
  db.exec(`
    INSERT INTO item(id,root_id,folder,name,kind) VALUES('i','r','','Clip','stream');
    INSERT INTO media_file(id,root_id,path,size,mtime,item_id) VALUES('f','r','Clip.ts',7,'8','i');
    INSERT INTO job(id,kind,file_id,state,created_at) VALUES('c','chat','f','queued',1);
    INSERT INTO chat VALUES('i','c',4,NULL);`);
  db.close();
  db = openDatabase(path);
  assert.equal(
    db.prepare("SELECT retry_ms FROM chat WHERE job_id='c'").get()!.retry_ms,
    0,
  );
  db.close();
});

test("version 7 adds bookmarks without changing existing sync state", (t) => {
  const { path } = fixture(t);
  let db = openDatabase(path, migrations.slice(0, 6));
  db.exec(`
    INSERT INTO item(id,root_id,folder,name,kind,seq,published) VALUES('i','r','','Clip','stream',7,'{}');
    INSERT INTO item_state(item_id,position_ms,position_at,position_device) VALUES('i',42,3,'d');
    UPDATE sync_counter SET value=7;`);
  db.close();
  db = openDatabase(path);
  assert.equal(version(db), migrations.length);
  assert.deepEqual(db.prepare("SELECT * FROM bookmark").all(), []);
  assert.equal(db.prepare("SELECT value FROM sync_counter").get()!.value, 7);
  assert.equal(
    db.prepare("SELECT position_ms FROM item_state").get()!.position_ms,
    42,
  );
  const insert = db.prepare(
    "INSERT INTO bookmark VALUES(?,?,0,'',NULL,0,3,'d',8)",
  );
  assert.throws(() => insert.run("a", "missing"), /FOREIGN KEY/);
  insert.run("a", "i");
  assert.throws(() => insert.run("b", "i"), /UNIQUE/);
  db.close();
  const backup = new DatabaseSync(`${path}.bak`);
  assert.equal(version(backup), 6);
  backup.close();
});

test("version 8 preserves folder choices and backs up a restorable version 7", (t) => {
  const { path, dir } = fixture(t);
  const previous = migrations.slice(0, 7);
  let db = openDatabase(path, previous);
  db.exec(`
    INSERT INTO track_pref VALUES('r','Show','{"audioLanguage":"ja","subtitles":{}}',2,'d',3);
    UPDATE sync_counter SET value=3;`);
  const choices = db.prepare("SELECT * FROM track_pref").all();
  db.close();

  db = openDatabase(path);
  assert.equal(version(db), migrations.length);
  assert.deepEqual(db.prepare("SELECT * FROM track_pref").all(), choices);
  assert.deepEqual(db.prepare("SELECT * FROM series_pref").all(), []);
  db.exec(
    "INSERT INTO series_pref VALUES('key','{}',4,'d',4); UPDATE sync_counter SET value=4",
  );
  db.close();
  assert.throws(
    () => openDatabase(path, previous),
    /newer than supported version 7/,
  );
  const restored = join(dir, "restored.sqlite");
  copyFileSync(`${path}.bak`, restored);
  db = openDatabase(restored, previous);
  assert.equal(version(db), 7);
  assert.deepEqual(db.prepare("SELECT * FROM track_pref").all(), choices);
  assert.equal(db.prepare("SELECT value FROM sync_counter").get()!.value, 3);
  assert.throws(() => db.prepare("SELECT * FROM series_pref"), /no such table/);
  db.close();
});

test("version 9 retires password cookies and keeps native devices", (t) => {
  const { path } = fixture(t);
  let db = openDatabase(path, migrations.slice(0, 8));
  db.exec(`INSERT INTO device(id,name,platform,refresh_hash,refresh_expires)
 VALUES('browser','old','web','web:old',1),('native','phone','web','plain',1)`);
  db.close();
  db = openDatabase(path);
  assert.equal(
    db.prepare("SELECT revoked FROM device WHERE id='browser'").get()!.revoked,
    1,
  );
  assert.equal(
    db.prepare("SELECT revoked FROM device WHERE id='native'").get()!.revoked,
    0,
  );
  db.close();
  const backup = new DatabaseSync(path + ".bak", { readOnly: true });
  assert.equal(version(backup), 8);
  backup.close();
});

test("version 10 keeps existing state and a migration-only rollback keeps later writes", (t) => {
  const { path } = fixture(t);
  const previous = migrations.slice(0, 9);
  const compatible = migrations.slice(0, 10);
  let db = openDatabase(path, previous);
  db.exec(`INSERT INTO item(id,root_id,folder,name) VALUES('i','r','Sky','01');
    INSERT INTO item_state(item_id,position_ms) VALUES('i',1200);
    INSERT INTO series_pref VALUES('k','{}',1,'d',1);
    UPDATE sync_counter SET value=1;`);
  db.close();

  db = openDatabase(path, compatible);
  assert.equal(
    db.prepare("SELECT position_ms FROM item_state").get()!.position_ms,
    1200,
  );
  assert.equal(
    db.prepare("SELECT series_key FROM series_pref").get()!.series_key,
    "k",
  );
  db.exec(`INSERT INTO anime_title VALUES('k',0,'Sky');
    INSERT INTO bookmark VALUES('b','i',2300,'Return',NULL,0,2,'d',2);
    UPDATE sync_counter SET value=2;`);
  db.close();

  assert.throws(
    () => openDatabase(path, previous),
    /newer than supported version 9/,
  );
  db = openDatabase(path, compatible);
  assert.equal(
    db.prepare("SELECT position_ms FROM bookmark").get()!.position_ms,
    2300,
  );
  assert.equal(db.prepare("SELECT value FROM sync_counter").get()!.value, 2);
  db.close();
  const backup = new DatabaseSync(path + ".bak", { readOnly: true });
  assert.equal(version(backup), 9);
  assert.equal(
    backup.prepare("SELECT count(*) AS n FROM bookmark").get()!.n,
    0,
  );
  backup.close();
});
