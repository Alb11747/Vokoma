import { randomUUID } from "node:crypto";
import {
  open,
  readdir,
  rename,
  rm,
  stat,
  type FileHandle,
} from "node:fs/promises";
import path from "node:path";
import { promisify } from "node:util";
import { gzip, gunzip } from "node:zlib";
import type { FastifyBaseLogger } from "fastify";
import type { Config } from "../config.js";
import { transaction, type Database } from "../db.js";
import { HttpError } from "../errors.js";
import type { Metadata } from "../schemas.js";
import type { Files } from "../library/files.js";
import { chatSpikes } from "../media/auto-speed.js";
import { settled } from "../media/copies.js";
import { recording, timeline, type Point } from "./clock.js";
import { range, render, type Line, type Status } from "./messages.js";
import { Assets } from "./assets.js";
import { Images } from "./images.js";

const compress = promisify(gzip),
  decompress = promisify(gunzip);
type Block = { from: number; to: number; start: number; size: number };
type Index = {
  heatmap: number[];
  blocks: Block[];
  room: string;
  deleted: string[];
};
type Job = {
  id: string;
  item_id: string;
  file_id: string;
  source: string | null;
  state: string;
  size: number | null;
  finished_at: number | null;
  result: string | null;
};
type Opened = {
  handle: FileHandle;
  stat: () => Promise<{ size: bigint; mtimeNs: bigint }>;
  metadata: Metadata;
  source: string;
  changedAt: number;
};
const select =
  "SELECT job.*,chat.item_id,chat.result FROM chat JOIN job ON job.id=chat.job_id";
const minute = 60000;
const retry = 5 * minute;
const expiredEmpty = (job: Job) =>
  job.state === "ready" &&
  !job.size &&
  Date.now() - job.finished_at! >= 7 * 86400000;

export class Chat {
  private folder: string;
  private limit: number;
  private assets: Assets;
  readonly images: Images;
  private worker?: Promise<void>;
  private again = false;
  private timer?: NodeJS.Timeout;
  private stop = new AbortController();
  private enabled = false;
  constructor(
    private config: Config,
    private db: Database,
    private files: Files,
    private read: (id: string) => Promise<Opened>,
    private log: FastifyBaseLogger,
    private fetcher: typeof fetch,
  ) {
    this.folder = path.join(config.dataDirectory, "chat");
    this.limit = (config.chat?.maxTotalGB ?? 0) * 1e9;
    this.images = new Images(
      path.join(this.folder, "images"),
      (config.chat?.maxImagesMB ?? 0) * 1e6,
      fetcher,
      () => log.warn("Chat image cache unavailable"),
    );
    this.assets = new Assets(
      fetcher,
      config.chat?.twitchCredentialsFile,
      (service) => log.warn({ service }, "Chat assets unavailable"),
    );
  }
  private file(id: string, ext = "gz") {
    return path.join(this.folder, id + "." + ext);
  }
  async start() {
    if (!this.config.chat?.rustlogUrl) return;
    await this.images.start();
    this.db.exec(
      "UPDATE job SET state='queued' WHERE kind='chat' AND state='running'",
    );
    const keep = new Set<string>();
    for (const job of this.ready()) {
      if (!job.size) continue;
      const size = await stat(this.file(job.id)).then(
        (s) => s.size,
        (err) => {
          if (err.code !== "ENOENT") throw err;
          return 0;
        },
      );
      if (size === job.size) keep.add(job.id + ".gz");
      else this.drop(job.id);
    }
    for (const name of await readdir(this.folder))
      if (!keep.has(name) && /^[a-f0-9-]{36}\.(gz|part)$/.test(name))
        await rm(path.join(this.folder, name));
    await this.trim(0);
    this.enabled = true;
    this.timer = setInterval(() => this.wake(), minute).unref();
    this.wake();
  }
  async close() {
    clearInterval(this.timer);
    this.stop.abort();
    await this.worker;
  }
  private ready() {
    return this.db
      .prepare(select + " WHERE state='ready' ORDER BY used_at")
      .all() as Job[];
  }
  private drop(id: string) {
    this.db.prepare("DELETE FROM job WHERE id=? AND kind='chat'").run(id);
  }
  private async trim(extra: number) {
    const jobs = this.ready();
    let size = jobs.reduce((n, j) => n + (j.size ?? 0), extra);
    for (const job of jobs) {
      if (size <= this.limit) break;
      if (!job.size) continue;
      this.drop(job.id);
      await rm(this.file(job.id), { force: true });
      size -= job.size;
    }
  }
  private lookup(item: string) {
    return this.db.prepare(select + " WHERE chat.item_id=?").get(item) as
      Job | undefined;
  }
  private enqueue(file: string, itemId: string) {
    // Two requests can both have found no job before either adds one.
    if (this.lookup(itemId)) return;
    const id = randomUUID();
    transaction(this.db, () => {
      this.db
        .prepare(
          "INSERT INTO job(id,kind,file_id,state,created_at) VALUES(?,'chat',?,'queued',?)",
        )
        .run(id, file, Date.now());
      this.db
        .prepare("INSERT INTO chat(item_id,job_id,used_at) VALUES(?,?,?)")
        .run(itemId, id, Date.now());
    });
    this.wake();
  }
  private async refresh(file: string, itemId: string) {
    const { handle, source, metadata } = await this.read(file);
    await handle.close();
    let job = this.lookup(itemId);
    // Archives inherit their source recording. A newly discovered TS can
    // improve a filename-only result originally prepared from an archive.
    if (
      job &&
      job.state !== "running" &&
      (expiredEmpty(job) ||
        (job.file_id === file && job.source && job.source !== source) ||
        (job.file_id !== file &&
          (metadata.container === "mpegts" || job.state !== "ready")))
    ) {
      this.drop(job.id);
      await rm(this.file(job.id), { force: true });
      job = this.lookup(itemId);
    }
    // The long retry delay is for recordings nobody is watching.
    if (job?.state === "failed" && Date.now() - job.finished_at! >= retry) {
      this.db.prepare("UPDATE job SET state='queued' WHERE id=?").run(job.id);
      job = this.lookup(itemId);
      this.wake();
    }
    return job;
  }
  private async find(file: string) {
    const row = this.db
      .prepare(
        "SELECT item.id,item.name,item.kind FROM media_file JOIN item ON item.id=item_id WHERE media_file.id=?",
      )
      .get(file);
    if (!row) throw new HttpError(404, "not_found", "File not found");
    const info = recording(String(row.name));
    if (!this.config.chat?.rustlogUrl || row.kind !== "stream" || !info) return;
    if (!this.enabled) return { state: "failed" as const };
    const itemId = String(row.id);
    const current = await this.files.source(file);
    const { changedAt, source } = current;
    // Archives inherit the item's chat without opening the mount. Prefer
    // a matching probe, otherwise only assume MKV is an archive.
    const archive =
      current.remote &&
      (current.metadata
        ? current.metadata.container !== "mpegts"
        : /\.mkv$/i.test(current.name));
    const growing = Date.now() - changedAt < settled;
    let job = this.lookup(itemId);
    if (growing) {
      if (!job) this.enqueue(file, itemId);
      // A new archive counts as growing, but its item's chat stays usable.
      if (job?.state !== "ready") return { state: "preparing" as const };
    } else if (
      job?.state !== "ready" ||
      expiredEmpty(job) ||
      (job.file_id === file ? job.source !== source : !archive)
    )
      job = await this.refresh(file, itemId);
    if (!job) {
      this.enqueue(file, itemId);
    } else
      this.db
        .prepare("UPDATE chat SET used_at=? WHERE item_id=?")
        .run(Date.now(), itemId);
    if (job?.state === "ready" && job.result)
      return {
        state: "ready" as const,
        id: job.id,
        index: JSON.parse(job.result) as Index,
        channel: info.channel,
      };
    return {
      state:
        job?.state === "failed"
          ? ("failed" as const)
          : job?.state === "ready"
            ? ("none" as const)
            : ("preparing" as const),
    };
  }
  /** Preview requests must never trigger find(), which can open media,
   * enqueue chat or refresh a job. Only variants of this item share chat. */
  cachedSpikes(file: string, source: string) {
    if (!this.enabled) return;
    const row = this.db
      .prepare(
        `SELECT json_extract(chat.result, '$.heatmap') AS bins
         FROM media_file AS f JOIN chat ON chat.item_id=f.item_id
         JOIN job ON job.id=chat.job_id
         WHERE f.id=? AND job.state='ready'
           AND (job.file_id<>f.id OR job.source=?)`,
      )
      .get(file, source);
    if (typeof row?.bins === "string") return chatSpikes(JSON.parse(row.bins));
  }

  async status(file: string): Promise<Status> {
    const result = await this.find(file);
    return {
      state: result?.state ?? "none",
      heatmap: result?.index?.heatmap ?? [],
      chatSpikes: result?.index && chatSpikes(result.index.heatmap),
    };
  }
  async messages(file: string, from: number, to: number) {
    if (to <= from || to - from > 5 * minute)
      throw new HttpError(400, "invalid_range", "Request up to five minutes");
    const result = await this.find(file);
    if (!result?.index) return [];
    const { index, id, channel } = result;
    const lines: Line[] = [];
    let handle: FileHandle;
    try {
      handle = await open(this.file(id), "r");
    } catch (err) {
      // Eviction may race a range read. Requeue on the next request.
      if ((err as NodeJS.ErrnoException).code !== "ENOENT") throw err;
      this.drop(id);
      return [];
    }
    try {
      for (const block of index.blocks) {
        if (block.to <= from || block.from >= to) continue;
        const data = Buffer.alloc(block.size);
        await handle.read(data, 0, data.length, block.start);
        const group = JSON.parse((await decompress(data)).toString()) as Line[];
        lines.push(
          ...group.filter((l) => l.positionMs >= from && l.positionMs < to),
        );
      }
    } finally {
      await handle.close();
    }
    if (!lines.length) return [];
    const sets = await this.assets.sets(channel, index.room);
    const deleted = new Set(index.deleted);
    return lines.map((line) =>
      render({ ...line, deleted: line.deleted || deleted.has(line.id) }, sets),
    );
  }
  private wake() {
    this.again = true;
    if (this.worker || this.stop.signal.aborted) return;
    this.worker = this.work()
      .catch(() => this.log.error("Chat queue stopped"))
      .finally(() => (this.worker = undefined));
  }
  private async work() {
    while (this.again && !this.stop.signal.aborted) {
      this.again = false;
      const queued = this.db
        .prepare(
          select +
            " WHERE state IN ('queued','running') OR (state='failed' AND finished_at+retry_ms<?) ORDER BY used_at DESC",
        )
        .all(Date.now()) as Job[];
      for (const job of queued) {
        if (this.stop.signal.aborted) return;
        if (this.lookup(job.item_id)?.id !== job.id) continue;
        await this.make(job);
      }
    }
  }
  private async make(job: Job) {
    const part = this.file(job.id, "part");
    this.db.prepare("UPDATE job SET state='running' WHERE id=?").run(job.id);
    const defer = () => {
      this.db.prepare("UPDATE job SET state='queued' WHERE id=?").run(job.id);
    };
    let opened: Opened | undefined;
    try {
      if (
        Date.now() - (await this.files.source(job.file_id)).changedAt <
        settled
      )
        return defer();
      opened = await this.read(job.file_id);
      const itemId = job.item_id;
      const { metadata, handle, source, changedAt } = opened;
      if (Date.now() - changedAt < settled) return defer();
      const info = recording(metadata.name);
      const duration = metadata.durationMs;
      let index: Index | undefined,
        size = 0;
      if (info && duration && duration > 0) {
        if (duration > 7 * 86400000)
          throw new Error("Invalid recording duration");
        const saved = this.db
          .prepare("SELECT points,source FROM chat_clock WHERE item_id=?")
          .get(itemId);
        let points: Point[] = saved ? JSON.parse(String(saved.points)) : [];
        if (metadata.container === "mpegts" && saved?.source !== source) {
          points = await timeline(
            handle,
            metadata.sizeBytes,
            duration,
            this.stop.signal,
          );
          const current = await opened.stat();
          if (source !== `${current.size}:${current.mtimeNs}`) return defer();
          this.db
            .prepare("INSERT OR REPLACE INTO chat_clock VALUES(?,?,?)")
            .run(itemId, source, JSON.stringify(points));
        }
        if (!points.length) points = [{ at: 0, offset: info.start }];
        if (duration + points.at(-1)!.offset > Date.now() - settled)
          return defer();
        const output = await open(part, "w");
        try {
          index = await this.download(output, info.channel, duration, points);
          size = (await output.stat()).size;
        } finally {
          await output.close();
        }
      }
      const after = await opened.stat();
      if (
        this.stop.signal.aborted ||
        source !== `${after.size}:${after.mtimeNs}`
      )
        return defer();
      if (size) {
        await this.trim(size);
        await rename(part, this.file(job.id));
      }
      transaction(this.db, () => {
        this.db
          .prepare("UPDATE chat SET retry_ms=0,result=? WHERE job_id=?")
          .run(size ? JSON.stringify(index) : null, job.id);
        this.db
          .prepare(
            "UPDATE job SET state='ready',size=?,source=?,finished_at=? WHERE id=?",
          )
          .run(size, source, Date.now(), job.id);
      });
    } catch (error) {
      if (this.stop.signal.aborted) defer();
      else if (error instanceof HttpError && error.statusCode === 404)
        this.drop(job.id);
      else {
        this.log.warn({ jobId: job.id }, "Chat preparation failed, will retry");
        transaction(this.db, () => {
          this.db
            .prepare(
              "UPDATE chat SET retry_ms=min(86400000,max(?,retry_ms*2)) WHERE job_id=?",
            )
            .run(retry, job.id);
          this.db
            .prepare(
              "UPDATE job SET state='failed',source=?,finished_at=? WHERE id=?",
            )
            .run(opened?.source ?? null, Date.now(), job.id);
        });
      }
    } finally {
      await opened?.handle.close();
      await rm(part, { force: true });
    }
  }

  // A single file of independent gzip members. Range reads inflate only
  // intersecting members. Late CLEARMSGs can refer to earlier members.
  private async download(
    output: FileHandle,
    channel: string,
    duration: number,
    points: Point[],
  ) {
    const index: Index = {
      heatmap: Array(Math.ceil(duration / 5000)).fill(0),
      blocks: [],
      deleted: [],
      room: "",
    };
    let start = 0,
      skipped = 0;
    // A clock rollback can cross several segments. Give the later segment
    // precedence and bound every earlier one by the earliest later wall time.
    let boundary = Infinity;
    const ends: number[] = [];
    for (let i = points.length - 1; i >= 0; i--) {
      const point = points[i]!;
      ends[i] = Math.min(
        duration,
        points[i + 1]?.at ?? duration,
        boundary - point.offset,
      );
      boundary = Math.min(boundary, point.at + point.offset);
    }
    const seen = new Set<string>();
    for (const [i, point] of points.entries()) {
      const end = ends[i]!;
      for (let from = point.at; from < end; from += 10 * minute) {
        const to = Math.min(from + 10 * minute, end);
        const result = await range(
          this.fetcher,
          this.config.chat!.rustlogUrl!,
          channel,
          from + point.offset,
          to + point.offset,
          point.offset,
          this.stop.signal,
        );
        skipped += result.skipped;
        index.deleted.push(...result.deleted);
        const lines = result.lines.filter(({ id }) => {
          if (seen.has(id)) return false;
          seen.add(id);
          return true;
        });
        if (!lines.length) continue;
        for (const line of lines) {
          const room = line.tags["room-id"];
          if (room && /^\d{1,20}$/.test(room)) index.room = room;
          const bin = Math.floor(line.positionMs / 5000);
          index.heatmap[bin] = index.heatmap[bin]! + 1;
        }
        const bytes = await compress(JSON.stringify(lines));
        if (start + bytes.length > this.limit)
          throw new Error("Chat exceeds cache limit");
        await output.writeFile(bytes);
        index.blocks.push({ from, to, start, size: bytes.length });
        start += bytes.length;
      }
    }
    if (skipped) this.log.warn({ skipped }, "Skipped malformed chat rows");
    // Nothing readable means a changed log format, not a silent chat.
    if (skipped && !index.blocks.length)
      throw new Error("No readable chat rows");
    return index;
  }
}
