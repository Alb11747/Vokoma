import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import {
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { test, type TestContext } from "node:test";
import { importRecord } from "../src/import-bookmarks.js";
import { openDatabase } from "../src/db.js";
import { syncResponseSchema } from "../src/schemas.js";

const entry = {
  rootId: "s",
  path: "folder/Old.ts",
  positionMs: 123,
  name: "Private 🎬",
};
function fixture(t: TestContext) {
  const dir = mkdtempSync(path.join(tmpdir(), "import-"));
  const config = path.join(dir, "config.json");
  const report = path.join(dir, "report.json");
  writeFileSync(
    config,
    JSON.stringify({
      dataDirectory: dir,
      roots: ["stream", "anime"].map((kind) => ({
        id: kind[0],
        kind,
        name: kind,
        path: path.join(dir, kind),
      })),
      account: { username: "test", passwordHash: "$argon2id$test" },
      tokenSecret: "x".repeat(32),
    }),
  );
  const db = openDatabase(path.join(dir, "vokoma.sqlite"));
  t.after(() => {
    db.close();
    rmSync(dir, { recursive: true, force: true });
  });
  db.exec(`
    INSERT INTO item(id,root_id,folder,name,kind) VALUES
      ('old','s','folder','Old','stream'),('new','s','folder','New','stream'),
      ('show','a','folder','New','anime'),('other','s','folder','Other','stream');
    INSERT INTO media_file(id,root_id,path,item_id,size,mtime,missing) VALUES
      ('1','s','folder/Old.ts','old',1,'1',1),
      ('2','s','folder/New.mkv','new',1,'1',0),
      ('3','a','folder/New.mkv','show',1,'1',0);
  `);
  function run(input: unknown, args: string[] = [], success = true) {
    const result = spawnSync(
      process.execPath,
      ["--import", "tsx", "src/main.ts", "import-bookmarks", ...args],
      {
        env: {
          ...process.env,
          VOKOMA_CONFIG: config,
          VOKOMA_DATA_DIRECTORY: dir,
        },
        input: Buffer.isBuffer(input) ? input : JSON.stringify(input),
        encoding: "utf8",
      },
    );
    assert.equal(result.status, success ? 0 : 1, result.stderr);
    assert.doesNotMatch(
      result.stdout + result.stderr,
      /Private|folder|Old\.ts|New\.mkv/,
    );
    if (!success) {
      assert.equal(result.stdout, "");
      assert.match(
        result.stderr,
        /Invalid bookmark|Import failed|Cannot create|Usage:/,
      );
      return;
    }
    return JSON.parse(result.stdout);
  }
  function snapshot() {
    return [
      "bookmark",
      "item",
      "item_state",
      "watch_range",
      "sync_counter",
    ].map((table) => db.prepare("SELECT * FROM " + table).all());
  }
  return { db, run, report, snapshot };
}

test("preview is read-only, reports private mappings only on request and never guesses", (t) => {
  const { db, run, report, snapshot } = fixture(t);
  // Two distinct items for case variants of one archive extension.
  db.exec(`INSERT INTO media_file(id,root_id,path,item_id,size,mtime,missing)
    VALUES('4','s','folder/New.MKV','other',1,'1',1)`);
  const input = [
    entry,
    { ...entry, path: "folder/New.ts" },
    { ...entry, path: "folder/New.mkv" },
    { ...entry, path: "other/Old.ts" },
    { ...entry, path: "folder/old.ts" },
    { ...entry, rootId: "S" },
    { ...entry, rootId: "a", path: "folder/New.ts" },
    { ...entry, rootId: "a", path: "folder/New.mkv" },
  ];
  const before = snapshot();
  assert.deepEqual(run(input), {
    mode: "preview",
    total: 8,
    additions: 3,
    skipped: 0,
    ambiguous: 1,
    unmapped: 4,
  });
  run(input, ["--report", report]);
  assert.equal(statSync(report).mode & 0o777, 0o600);
  const rows = JSON.parse(readFileSync(report, "utf8"));
  assert.equal(rows[0].itemId, "old");
  assert.equal(rows[1].candidates.length, 2);
  assert.equal(rows[2].itemId, "new");
  assert.equal(rows[5].reason, "unknown-root");
  assert.equal(rows[7].itemId, "show");
  run([], ["--report", report], false);
  assert.deepEqual(JSON.parse(readFileSync(report, "utf8")), rows);
  assert.deepEqual(snapshot(), before);
  assert.equal(run(input, ["--apply"]).additions, 3);
  assert.equal(db.prepare("SELECT count(*) n FROM bookmark").get()!.n, 3);
});

test("apply publishes missing and archived items exactly once without creating or changing history", (t) => {
  const { db, run, snapshot } = fixture(t);
  db.exec(`INSERT INTO item_state(item_id,position_ms,position_at,position_device) VALUES('new',10,11,'test');
    INSERT INTO watch_range VALUES('new','played',0,10,11)`);
  const input = [
    entry,
    { ...entry, path: "folder/New.ts" },
    { ...entry, path: "folder/New.mkv" },
    { ...entry, name: "" },
    { ...entry, positionMs: 0 },
  ];
  const before = snapshot();
  assert.deepEqual(run(input, ["--apply"]), {
    mode: "apply",
    total: 5,
    additions: 4,
    skipped: 1,
    unmapped: 0,
    ambiguous: 0,
  });
  const after = snapshot();
  assert.deepEqual(after.slice(2, 4), before.slice(2, 4));
  const items = db
    .prepare(
      "SELECT id,seq,published FROM item WHERE published IS NOT NULL ORDER BY id",
    )
    .all();
  const bookmarks = db
    .prepare(
      `SELECT id AS bookmarkId,item_id AS itemId,position_ms AS positionMs,name,subfolder,at,device_id AS deviceId,seq FROM bookmark`,
    )
    .all();
  assert.equal(new Set([...items, ...bookmarks].map((row) => row.seq)).size, 6);
  const page = syncResponseSchema.parse({
    serverTime: Date.now(),
    cursor: 1,
    more: false,
    ignored: [],
    trackPrefs: [],
    seriesTrackPrefs: [],
    items: items.map((row) => JSON.parse(String(row.published))),
    bookmarks: bookmarks.map((row) => ({ ...row, deleted: false })),
  });
  assert.equal(page.items[0]!.file?.name, "New.mkv");
  assert.equal(page.items[1]!.file, null);
  assert.equal(page.items[1]!.position, null);
  assert.equal(page.items[1]!.watched, false);
  assert.equal(run(input.reverse(), ["--apply"]).skipped, 5);
  assert.deepEqual(snapshot(), after);
  db.exec(
    "UPDATE bookmark SET name='edited',subfolder='kept',deleted=(item_id='old')",
  );
  const edited = snapshot();
  assert.equal(run(input, ["--apply"]).skipped, 5);
  assert.deepEqual(snapshot(), edited);
});

test("manual bookmarks, tombstones and conflicting UUIDs are preserved", (t) => {
  const { db, run, report, snapshot } = fixture(t);
  const input = [
    entry,
    { ...entry, name: "gone" },
    { ...entry, name: "conflict" },
  ];
  run(input, ["--report", report]);
  const id = JSON.parse(readFileSync(report, "utf8"))[2].id;
  const insert = db.prepare(
    "INSERT INTO bookmark VALUES(?,?,123,?,'manual',?,1,'test',?)",
  );
  insert.run("one", "old", entry.name, 0, 1);
  insert.run("two", "old", "gone", 1, 2);
  insert.run(id, "other", "unrelated", 0, 3);
  const before = snapshot();
  assert.equal(run(input, ["--apply"]).skipped, 3);
  assert.deepEqual(snapshot(), before);
});

test("rejects malformed extractor fields", () => {
  for (const invalid of [
    { path: "../file" },
    { path: "/file" },
    { path: "a\\b" },
    { path: "C:/file" },
    { path: "a//b" },
    { name: "\0" },
    { name: "\ud800" },
    { name: "x".repeat(257) },
    { positionMs: -1 },
    { positionMs: 1.5 },
    { positionMs: 2 ** 53 },
    { unknown: true },
  ])
    assert.equal(
      importRecord.safeParse({ ...entry, ...invalid }).success,
      false,
    );
});

test("invalid input or flags and mid-import errors leave everything unchanged", (t) => {
  const { db, run, snapshot } = fixture(t);
  const before = snapshot();
  run([entry, { ...entry, positionMs: -1 }], ["--apply"], false);
  run(Buffer.from("[Private"), ["--apply"], false);
  run([entry], ["--apply", "--oops"], false);
  assert.deepEqual(snapshot(), before);
  db.exec(`CREATE TRIGGER fail BEFORE INSERT ON bookmark WHEN NEW.name='fail'
    BEGIN SELECT RAISE(ABORT,'Private'); END`);
  run([entry, { ...entry, name: "fail" }], ["--apply"], false);
  assert.deepEqual(snapshot(), before);
});
