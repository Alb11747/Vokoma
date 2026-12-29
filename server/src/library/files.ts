import { constants } from "node:fs";
import { open, realpath, readdir } from "node:fs/promises";
import type { FileHandle } from "node:fs/promises";
import path from "node:path";
import { randomUUID } from "node:crypto";
import type { FastifyBaseLogger } from "fastify";
import type { Config } from "../config.js";
import { transaction, type Database } from "../db.js";
import { concurrencyLimit } from "../concurrency.js";
import { HttpError } from "../errors.js";
import { isMedia, type Items } from "./items.js";
import { parseSeries } from "./series.js";
import type { Metadata, Series } from "../schemas.js";
import { smallerCopyBytes } from "../media/copies.js";
const collator = new Intl.Collator("en", {
  numeric: true,
  sensitivity: "base",
});
export type FileRow = {
  id: string;
  root_id: string;
  path: string;
  size: number;
  mtime: string;
  probe: string | null;
  item_id: string;
  /** 1 when the file was gone the last time its folder was read. */
  missing: number;
};
type Entry =
  | { name: string; type: "folder" }
  | {
      name: string;
      type: "file";
      fileId: string;
      itemId: string;
      sizeBytes: number;
      durationMs?: number;
      smallerCopyBytes?: number;
      series?: Series;
    };
export class Files {
  private find;
  private findPath;
  private save;
  private inFolder;
  private setMissing;
  /** Set once the server knows that it can make smaller copies. */
  offersCopies = false;
  private openLimit = concurrencyLimit(8);
  constructor(
    private config: Config,
    private db: Database,
    private items: Items,
    private log: FastifyBaseLogger,
  ) {
    this.find = db.prepare("SELECT * FROM media_file WHERE id=?");
    this.findPath = db.prepare(
      "SELECT * FROM media_file WHERE root_id=? AND path=?",
    );
    this.save = db.prepare(
      "INSERT INTO media_file(id,root_id,path,size,mtime,item_id) VALUES(?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET size=excluded.size,mtime=excluded.mtime,probe=NULL,missing=0",
    );
    this.inFolder = db.prepare(
      "SELECT media_file.* FROM media_file JOIN item ON item.id=item_id WHERE item.root_id=? AND item.folder=?",
    );
    this.setMissing = db.prepare("UPDATE media_file SET missing=? WHERE id=?");
  }
  /**
   * Opens a path inside a root. Symlinks are followed; containment is enforced on
   * the real path of the opened descriptor, so links that stay inside the root work
   * and anything that resolves outside it is refused, including rename races.
   * `kind` "any" accepts a folder or a regular file.
   */
  async safeOpen(
    rootId: string,
    relative: string,
    kind: "folder" | "file" | "any",
  ): Promise<FileHandle> {
    const root = this.config.roots.find((r) => r.id === rootId);
    if (!root) throw new HttpError(404, "not_found", "Root not found");
    if (
      relative.includes("\0") ||
      relative.includes("\\") ||
      path.isAbsolute(relative) ||
      relative.split("/").includes("..")
    )
      throw new HttpError(403, "unsafe_path", "Path refused");
    // Outside the try: a missing or unreadable root is a configuration error (500).
    const base = await realpath(root.path);
    let handle: FileHandle | undefined;
    try {
      // O_NONBLOCK keeps a FIFO from blocking the open; it is rejected below.
      handle = await open(
        path.resolve(base, relative),
        constants.O_RDONLY |
          constants.O_NONBLOCK |
          (kind === "folder" ? constants.O_DIRECTORY : 0),
      );
      // Linux /proc is required, including inside the container.
      const actual = await realpath(`/proc/self/fd/${handle.fd}`);
      if (actual !== base && !actual.startsWith(base + path.sep))
        throw new HttpError(403, "unsafe_path", "Path escaped root");
      const stat = await handle.stat();
      const ok =
        kind === "folder"
          ? stat.isDirectory()
          : kind === "file"
            ? stat.isFile()
            : stat.isDirectory() || stat.isFile();
      if (!ok) throw new HttpError(404, "not_found", "Entry not found");
      return handle;
    } catch (error) {
      await handle?.close();
      const code = (error as NodeJS.ErrnoException).code;
      if (code === "ENOENT" || code === "ENOTDIR")
        throw new HttpError(404, "not_found", "Entry not found");
      if (code === "EACCES" || code === "EPERM" || code === "ELOOP")
        throw new HttpError(403, "forbidden", "Access refused");
      throw error;
    }
  }
  async list(rootId: string, relative: string) {
    const folder = path.posix
      .normalize(relative)
      .replace(/\/$/, "")
      .replace(/^\.$/, "");
    let dir: FileHandle;
    try {
      // safeOpen sees the raw path so ".." is refused before any normalisation.
      dir = await this.safeOpen(rootId, relative, "folder");
    } catch (error) {
      if (
        error instanceof HttpError &&
        error.statusCode === 404 &&
        (await this.available(rootId))
      )
        transaction(this.db, () =>
          this.publishMissing(rootId, folder, new Set(), new Set()),
        );
      throw error;
    }
    const { kind } = this.config.roots.find((r) => r.id === rootId)!;
    const entries: Entry[] = [];
    const files: { name: string; path: string; size: number; mtime: string }[] =
      [];
    // Files that could not be checked: neither listed nor known to be gone.
    const unknown = new Set<string>();
    let available = true;
    try {
      const listing = await readdir(`/proc/self/fd/${dir.fd}`, {
        encoding: "buffer",
        withFileTypes: true,
      });
      if (!listing.length) available = await this.available(rootId);
      for (const dirent of listing) {
        const raw = dirent.name;
        const name = raw.toString("utf8");
        // Names that are not valid UTF-8 cannot be sent to or requested by clients.
        if (!Buffer.from(name, "utf8").equals(raw)) {
          this.log.warn({ rootId, folder }, "Skipping a non-UTF-8 file name");
          continue;
        }
        if (name.startsWith(".")) continue;
        // Regular non-media files need no open; folders and symlinks must be
        // opened to learn what they are and whether they stay inside the root.
        if (dirent.isFile() && !isMedia(name)) continue;
        const rel = path.posix.join(folder, name);
        let handle: FileHandle | undefined;
        try {
          handle = await this.safeOpen(rootId, rel, "any");
          const stat = await handle.stat({ bigint: true });
          if (stat.isDirectory()) entries.push({ name, type: "folder" });
          else if (isMedia(name) && stat.size > 0n)
            files.push({
              name,
              path: rel,
              size: Number(stat.size),
              mtime: stat.mtimeNs.toString(),
            });
        } catch (error) {
          if (!(error instanceof HttpError && error.statusCode === 404))
            unknown.add(rel);
          // One unreadable, vanished or escaping entry must not break the folder.
          this.log.warn({ err: error, rootId, path: rel }, "Skipping entry");
        } finally {
          await handle?.close();
        }
      }
    } finally {
      await dir.close();
    }
    if (!available) return { path: folder, entries };
    // Synchronous from here: one transaction, and only new or changed rows are written.
    transaction(this.db, () => {
      const changed = new Set<string>();
      for (const file of files) {
        const old = this.findPath.get(rootId, file.path) as FileRow | undefined;
        const unchanged =
          old && old.size === file.size && old.mtime === file.mtime;
        const id = old?.id ?? randomUUID();
        const itemId =
          old?.item_id ?? this.items.idFor(rootId, folder, file.name);
        if (!unchanged)
          this.save.run(id, rootId, file.path, file.size, file.mtime, itemId);
        else if (old.missing) this.setMissing.run(0, id);
        if (!unchanged || old.missing) changed.add(itemId);
        const cached =
          unchanged && old.probe ? (JSON.parse(old.probe) as Metadata) : null;
        // An unread `.mkv` in a stream library is most likely an archive.
        const likely = cached || !/\.mkv$/i.test(file.name);
        const copy =
          this.offersCopies && likely
            ? smallerCopyBytes(kind, file.size, cached)
            : null;
        const series = parseSeries(rootId, kind, file.path);
        entries.push({
          ...(series && { series }),
          name: file.name,
          type: "file",
          fileId: id,
          itemId,
          sizeBytes: file.size,
          ...(cached?.durationMs != null && { durationMs: cached.durationMs }),
          ...(copy !== null && { smallerCopyBytes: copy }),
        });
      }
      this.publishMissing(
        rootId,
        folder,
        new Set([...unknown, ...files.map((f) => f.path)]),
        changed,
      );
    });
    entries.sort(
      (a, b) =>
        (a.type === b.type ? 0 : a.type === "folder" ? -1 : 1) ||
        collator.compare(a.name, b.name) ||
        a.name.localeCompare(b.name),
    );
    return { path: folder, entries };
  }
  /**
   * Marks the known files of a folder as gone, except the paths in `present`,
   * and publishes their items together with those in `changed`.
   */
  private publishMissing(
    rootId: string,
    folder: string,
    present: Set<string>,
    changed: Set<string>,
  ) {
    for (const row of this.inFolder.all(rootId, folder) as FileRow[])
      if (!row.missing && !present.has(row.path)) {
        this.setMissing.run(1, row.id);
        changed.add(row.item_id);
      }
    for (const id of changed) this.items.publish(id);
  }
  /**
   * Whether a library is there. The folder of an unmounted disk often still
   * exists, but is empty; that says nothing about the files.
   */
  private async available(rootId: string): Promise<boolean> {
    const root = this.config.roots.find((r) => r.id === rootId);
    if (!root) return false;
    if ((await readdir(root.path)).length) return true;
    this.log.warn({ rootId }, "Library folder is empty; is its disk mounted?");
    return false;
  }
  /** "unreadable" files exist, so reading their folder again would not help. */
  private async check(
    rootId: string,
    relative: string,
  ): Promise<"present" | "gone" | "unreadable"> {
    let handle: FileHandle | undefined;
    try {
      handle = await this.safeOpen(rootId, relative, "file");
      return (await handle.stat()).size > 0 ? "present" : "gone";
    } catch (error) {
      if (!(error instanceof HttpError)) throw error;
      return error.statusCode === 404 ? "gone" : "unreadable";
    } finally {
      await handle?.close();
    }
  }
  /**
   * Checks that the file offered for each item still exists, and reads the
   * folder again when it does not or when a file came back. Nothing else would
   * notice that an archive replaced a recording until someone opens the folder.
   */
  async refresh(itemIds: Iterable<string>) {
    const stale = new Map<string, { rootId: string; folder: string }>();
    await Promise.all(
      [...new Set(itemIds)].map((id) =>
        this.openLimit(async () => {
          const item = this.items.get(id);
          if (!item || !this.config.roots.some((r) => r.id === item.root_id))
            return;
          const { root_id: rootId, folder } = item;
          const key = JSON.stringify([rootId, folder]);
          if (stale.has(key)) return;
          try {
            const offered = this.items.offered(id);
            if (offered) {
              if ((await this.check(rootId, offered.path)) === "gone")
                stale.set(key, { rootId, folder });
              return;
            }
            for (const candidate of this.items.possiblePaths(item))
              if ((await this.check(rootId, candidate)) === "present") {
                stale.set(key, { rootId, folder });
                return;
              }
          } catch (err) {
            this.log.warn({ err, itemId: id }, "Could not check a file");
          }
        }),
      ),
    );
    const available = new Map<string, boolean>();
    for (const { rootId, folder } of stale.values())
      try {
        if (!available.has(rootId))
          available.set(rootId, await this.available(rootId));
        if (!available.get(rootId)) continue;
        await this.list(rootId, folder);
      } catch (err) {
        // A folder that is gone is an answer, and list() has recorded it.
        if (!(err instanceof HttpError))
          this.log.warn({ err, rootId }, "Could not read a folder again");
      }
  }
  /** The kind of library that a known file is in. */
  kindOf(id: string) {
    const row = this.find.get(id) as FileRow | undefined;
    return this.config.roots.find((r) => r.id === row?.root_id)?.kind;
  }
  async get(id: string) {
    const row = this.find.get(id) as FileRow | undefined;
    if (!row) throw new HttpError(404, "not_found", "File not found");
    return { row, handle: await this.safeOpen(row.root_id, row.path, "file") };
  }
}
