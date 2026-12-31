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
import {
  metadataSchema,
  type Metadata,
  type AnimeTitle,
  type Series,
} from "../schemas.js";
import { smallerCopyBytes } from "../media/copies.js";
import { inventory, type Inventory, type Recording } from "./overflow.js";

function missing(error: unknown) {
  const code = (error as NodeJS.ErrnoException).code;
  return code === "ENOENT" || code === "ENOTDIR";
}

const unavailable = () =>
  new HttpError(
    503,
    "recording_unavailable",
    "Recording temporarily unavailable",
  );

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
      displayTitle?: string | null;
    };
export class Files {
  private findTitle;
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
    this.findTitle = db.prepare(
      "SELECT title FROM anime_title WHERE series_key=? AND season=?",
    );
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

  setAnimeTitle({ itemId, seriesKey, season, title }: AnimeTitle) {
    transaction(this.db, () => {
      // Indexed variants of one item share the folder and filename stem.
      const file = this.db
        .prepare(
          "SELECT root_id,path FROM media_file WHERE item_id=? AND missing=0 LIMIT 1",
        )
        .get(itemId) as Pick<FileRow, "root_id" | "path"> | undefined;
      const root = this.config.roots.find((r) => r.id === file?.root_id);
      const series =
        file &&
        root?.kind === "anime" &&
        parseSeries(root.id, root.kind, file.path);
      if (!series)
        throw new HttpError(404, "not_found", "No eligible anime item");
      if (series.key !== seriesKey || (series.season ?? null) !== season)
        throw new HttpError(
          409,
          "scope_changed",
          "Reload the folder before editing",
        );
      if (title === null)
        this.db
          .prepare("DELETE FROM anime_title WHERE series_key=? AND season=?")
          .run(seriesKey, season ?? -1);
      else
        this.db
          .prepare(
            "INSERT INTO anime_title(series_key,season,title) VALUES(?,?,?) ON CONFLICT(series_key,season) DO UPDATE SET title=excluded.title",
          )
          .run(seriesKey, season ?? -1, title);
    });
  }

  /**
   * Opens a path inside a root. Symlinks are followed; containment is enforced on
   * the real path of the opened descriptor, so links that stay inside the root work
   * and anything that resolves outside it is refused, including rename races.
   * `kind` "any" accepts a folder or a regular file.
   */
  private async safeOpen(
    rootId: string,
    relative: string,
    kind: "folder" | "file" | "any",
    mount?: string,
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
    // A local disk can disappear after startup. Only an overflow root
    // has another source to consult, and access failures still propagate.
    const base = await realpath(mount ?? root.path).catch((error) => {
      if (!mount && root.overflow && missing(error))
        throw new HttpError(404, "not_found", "Local root unavailable");
      throw error;
    });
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
      if (
        (actual !== base && !actual.startsWith(base + path.sep)) ||
        (mount && actual !== path.resolve(base, relative))
      )
        throw new HttpError(403, "unsafe_path", "Path escaped root");
      const stat = await handle.stat();
      const ok =
        kind === "folder"
          ? stat.isDirectory()
          : kind === "file"
            ? stat.isFile()
            : stat.isDirectory() || stat.isFile();
      if (kind === "file" && root.overflow && !stat.size)
        throw new HttpError(404, "not_found", "Empty recording");
      if (!ok) throw new HttpError(404, "not_found", "Entry not found");
      return handle;
    } catch (error) {
      await handle?.close();
      const code = (error as NodeJS.ErrnoException).code;
      if (missing(error))
        throw new HttpError(404, "not_found", "Entry not found");
      if (code === "EACCES" || code === "EPERM" || code === "ELOOP")
        throw new HttpError(403, "forbidden", "Access refused");
      throw error;
    }
  }
  // null means the inventory failed. Local discoveries still count, but
  // absence from this partial view must never retire a published file.
  private async snapshot(rootId: string) {
    const overflow = this.config.roots.find((r) => r.id === rootId)?.overflow;
    if (!overflow) return undefined;
    try {
      return await inventory(overflow.inventoryFile);
    } catch {
      this.log.warn({ rootId }, "Overflow inventory unavailable");
      return null;
    }
  }
  private async current(
    rootId: string,
    snapshot: Inventory | null | undefined,
  ) {
    if (!snapshot) return snapshot !== null;
    try {
      return await snapshot.current();
    } catch {
      this.log.warn({ rootId }, "Could not recheck overflow inventory");
      return false;
    }
  }
  async list(rootId: string, relative: string) {
    return this.listFolder(rootId, relative, await this.snapshot(rootId));
  }
  private async listFolder(
    rootId: string,
    relative: string,
    snapshot: Inventory | null | undefined,
  ) {
    const folder = path.posix
      .normalize(relative)
      .replace(/\/$/, "")
      .replace(/^\.$/, "");
    const remote = snapshot?.tree.get(folder);
    let dir: FileHandle | undefined;
    try {
      // safeOpen sees the raw path so ".." is refused before any normalisation.
      dir = await this.safeOpen(rootId, relative, "folder");
    } catch (error) {
      if (!(error instanceof HttpError && error.statusCode === 404))
        throw error;
      if (!remote) {
        if (
          (await this.available(rootId)) &&
          (await this.current(rootId, snapshot))
        )
          transaction(this.db, () =>
            this.publishMissing(rootId, folder, new Set(), new Set()),
          );
        throw error;
      }
    }
    const { kind } = this.config.roots.find((r) => r.id === rootId)!;
    const entries: Entry[] = [];
    const files: Omit<Recording, "digest">[] = [];
    // Files that could not be checked: neither listed nor known to be gone.
    const unknown = new Set<string>();
    let nonempty: boolean;
    try {
      const listing = dir
        ? await readdir(`/proc/self/fd/${dir.fd}`, {
            encoding: "buffer",
            withFileTypes: true,
          })
        : [];
      nonempty = listing.length > 0;
      for (const dirent of listing) {
        const raw = dirent.name;
        const name = raw.toString("utf8");
        // Names that are not valid UTF-8 cannot be sent to or requested by clients.
        if (!Buffer.from(name, "utf8").equals(raw)) {
          this.log.warn({ rootId }, "Skipping a non-UTF-8 file name");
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
          this.log.warn({ rootId }, "Skipping entry");
        } finally {
          await handle?.close();
        }
      }
    } finally {
      await dir?.close();
    }
    const local = new Set([...entries, ...files].map((entry) => entry.name));
    for (const [name, entry] of remote ?? []) {
      if (local.has(name)) continue;
      if (entry === "folder") entries.push({ name, type: "folder" });
      else files.push(entry);
    }
    // The local root can disappear while checking the listed entries.
    const available =
      ((snapshot === undefined && nonempty) ||
        (await this.available(rootId))) &&
      (await this.current(rootId, snapshot));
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
          this.offersCopies && likely && local.has(file.name)
            ? smallerCopyBytes(kind, file.size, cached)
            : null;
        const series = parseSeries(rootId, kind, file.path);
        entries.push({
          ...(series && { series }),
          ...(series &&
            kind === "anime" && {
              displayTitle:
                (this.findTitle.get(series.key, series.season ?? -1)?.title as
                  string | undefined) ?? null,
            }),
          name: file.name,
          type: "file",
          fileId: id,
          itemId,
          sizeBytes: file.size,
          ...(cached?.durationMs != null && { durationMs: cached.durationMs }),
          ...(copy !== null && { smallerCopyBytes: copy }),
        });
      }
      if (available)
        this.publishMissing(
          rootId,
          folder,
          new Set([...unknown, ...files.map((f) => f.path)]),
          changed,
        );
      else for (const id of changed) this.items.publish(id);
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
    try {
      if ((await readdir(root.path)).length) return true;
    } catch (error) {
      if (root.overflow && missing(error)) return false;
      throw error;
    }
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
    const snapshots = new Map<string, Inventory | null | undefined>();
    for (const root of this.config.roots)
      if (root.overflow) snapshots.set(root.id, await this.snapshot(root.id));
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
              if (
                snapshots
                  .get(rootId)
                  ?.tree.get(folder)
                  ?.has(path.basename(candidate)) ||
                (await this.check(rootId, candidate)) === "present"
              ) {
                stale.set(key, { rootId, folder });
                return;
              }
          } catch {
            this.log.warn({ itemId: id }, "Could not check a file");
          }
        }),
      ),
    );

    for (const { rootId, folder } of stale.values())
      try {
        await this.listFolder(rootId, folder, snapshots.get(rootId));
      } catch (err) {
        // A folder that is gone is an answer, and list() has recorded it.
        if (!(err instanceof HttpError))
          this.log.warn({ rootId }, "Could not read a folder again");
      }
  }
  /** The kind of library that a known file is in. */
  kindOf(id: string) {
    const row = this.find.get(id) as FileRow | undefined;
    return this.config.roots.find((r) => r.id === row?.root_id)?.kind;
  }
  private async resolve(id: string, localOnly = false) {
    const row = this.find.get(id) as FileRow | undefined;
    if (!row) throw new HttpError(404, "not_found", "File not found");
    const overflow = this.config.roots.find(
      (r) => r.id === row.root_id,
    )?.overflow;
    try {
      const handle = await this.safeOpen(row.root_id, row.path, "file");
      return { row, handle, remote: false as const };
    } catch (error) {
      if (
        localOnly ||
        !overflow ||
        !(error instanceof HttpError && error.statusCode === 404)
      )
        throw error;
      const snapshot = await this.snapshot(row.root_id);
      if (!snapshot) throw unavailable();
      const folder = path.dirname(row.path);
      const entry = snapshot.tree
        .get(folder === "." ? "" : folder)
        ?.get(path.basename(row.path));
      if (!entry || entry === "folder" || entry.path !== row.path) throw error;
      return { row, entry, mount: overflow.mountPath, remote: true as const };
    }
  }
  async cachedOverflow(id: string) {
    const row = this.find.get(id) as FileRow | undefined;
    if (
      !row?.probe ||
      !this.config.roots.find((r) => r.id === row.root_id)?.overflow
    )
      return;
    const current = await this.source(id);
    if (current.remote && current.metadata) {
      // Keep the offline metadata fast path, but never advertise a clock
      // copied from a different descriptor or an older inventory digest.
      if (JSON.parse(row.probe).clockIdentity !== current.identity)
        delete current.metadata.tsClock;
      return {
        row,
        remote: true as const,
        metadata: current.metadata,
        identity: current.identity,
      };
    }
  }
  // Cached derivatives remain useful even while the mount is offline.
  async source(id: string) {
    const file = await this.resolve(id);
    if (file.remote) {
      const { row, entry } = file;
      const cached =
        row.probe && row.size === entry.size && row.mtime === entry.mtime
          ? metadataSchema.parse(JSON.parse(row.probe))
          : null;
      return {
        remote: true as const,
        identity: entry.digest,
        metadata: cached,
        name: path.basename(row.path),
        source: `${entry.size}:${entry.mtime}`,
        changedAt: Number(BigInt(entry.mtime) / 1_000_000n),
      };
    }
    const { size, mtimeNs } = await file.handle
      .stat({ bigint: true })
      .finally(() => file.handle.close());
    return {
      remote: false as const,
      source: `${size}:${mtimeNs}`,
      changedAt: Number(mtimeNs / 1_000_000n),
    };
  }
  async get(id: string, localOnly = false) {
    const file = await this.resolve(id, localOnly);
    if (!file.remote)
      return { ...file, stat: () => file.handle.stat({ bigint: true }) };
    const { row, entry, mount } = file;
    const handle = await this.safeOpen(
      row.root_id,
      row.path,
      "file",
      mount,
    ).catch(() => {
      throw unavailable();
    });
    // Mounts can round timestamps. Cache against the verified source, while
    // each stat still checks the size of the actual descriptor.
    const stat = async () => {
      const current = await handle.stat({ bigint: true }).catch(() => {
        throw unavailable();
      });
      if (current.size !== BigInt(entry.size)) throw unavailable();
      return {
        size: current.size,
        mtimeNs: BigInt(entry.mtime),
        digest: entry.digest,
      };
    };
    try {
      await stat();
      return {
        row,
        handle,
        remote: true as const,
        stat,
        sourceMtime: entry.mtime,
      };
    } catch (error) {
      await handle.close();
      throw error;
    }
  }
}
