import { randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import type { FastifyBaseLogger } from "fastify";
import {
  access,
  mkdir,
  open,
  readdir,
  readFile,
  rename,
  rm,
  stat,
  statfs,
} from "node:fs/promises";
import type { FileHandle } from "node:fs/promises";
import path from "node:path";
import type { Chat } from "../chat/chat.js";
import type { Archives } from "../streams/archives.js";
import { SilenceParser } from "./auto-speed.js";
import type { Config } from "../config.js";
import { transaction, type Database } from "../db.js";
import { HttpError } from "../errors.js";
import type { Files } from "../library/files.js";
import type { Metadata, PreviewsStatus } from "../schemas.js";
import { settled } from "./copies.js";
import {
  imageCount,
  jpegOffsets,
  loudness,
  neededPictures,
  previewArguments,
  sheet,
  spawnFfmpeg,
  supervise,
  Unkillable,
} from "./ffmpeg.js";

const GB = 1e9;
const minute = 60_000;
/** A file that failed is tried again after this time, or when it changed. */
const failedFor = 7 * 24 * 60 * minute;
/** The images are not used if pictures are further apart on average. */
const rarePictures = 30_000;

type Result = Pick<PreviewsStatus, "images" | "loudness" | "silenceByTrack">;
type Job = {
  id: string;
  file_id: string;
  state: PreviewsStatus["state"];
  finished_at: number | null;
  /** Size and time of the file that was read. */
  source: string | null;
  size: number | null;
  result: string | null;
};

/**
 * Reads files once for their preview images and loudness, one file at a time,
 * the one that was asked for last first. It has a queue of its own, because a
 * smaller copy takes hours. The results are deleted when space runs out, the
 * longest unused first, and made again when somebody asks.
 */
export class Previews {
  private statements;
  private folder: string;
  private working: Promise<void> | undefined;
  private again = false;
  private closed = false;
  /** Set for good when no more files can be read before a restart. */
  private broken = true;
  private full = false;
  private kill: (() => void) | undefined;
  private timer: NodeJS.Timeout | undefined;

  constructor(
    private config: Config,
    private db: Database,
    private files: Files,
    private read: (fileId: string) => Promise<{
      metadata: Metadata;
      handle: FileHandle;
      source: string;
      changedAt: number;
    }>,
    private log: FastifyBaseLogger,
    private chat: Pick<Chat, "cachedSpikes">,
    private archives: Pick<Archives, "cached">,
  ) {
    this.folder = path.join(config.dataDirectory, "previews");
    const jobs =
      "SELECT job.*,result FROM job JOIN preview ON job_id=id WHERE kind='preview'";
    this.statements = {
      byId: db.prepare(`${jobs} AND id=?`),
      byFile: db.prepare(`${jobs} AND file_id=?`),
      queued: db.prepare(
        `${jobs} AND state='queued' ORDER BY used_at DESC,job.rowid DESC`,
      ),
      ready: db.prepare(`${jobs} AND state='ready' ORDER BY used_at`),
      insert: db.prepare(
        "INSERT INTO job(id,kind,file_id,state,created_at) VALUES(?,'preview',?,'queued',?)",
      ),
      use: db.prepare(
        "INSERT INTO preview(job_id,used_at) VALUES(?,?) ON CONFLICT DO UPDATE SET used_at=excluded.used_at",
      ),
      delete: db.prepare("DELETE FROM job WHERE id=?"),
      state: db.prepare("UPDATE job SET state=? WHERE id=?"),
      finish: db.prepare(
        "UPDATE job SET state=?,finished_at=?,source=?,size=? WHERE id=?",
      ),
      result: db.prepare("UPDATE preview SET result=? WHERE job_id=?"),
    };
  }

  /** Cleans up after the last run. */
  async start() {
    this.db.exec(
      "UPDATE job SET state='queued' WHERE kind='preview' AND state='running'",
    );
    await mkdir(this.folder, { recursive: true });
    const keep = new Set<string>();
    const names = await readdir(this.folder);
    for (const job of this.ready()) {
      if (!job.size) continue;
      const file = this.file(job.id);
      const size = await stat(file).then(
        (s) => s.size,
        () => null,
      );
      if (size === job.size) keep.add(path.basename(file));
      else this.statements.delete.run(job.id);
    }
    // Only files this class made.
    for (const name of names)
      if (!keep.has(name) && /^[0-9a-f-]{36}\.(jpgs|part)$/.test(name))
        await rm(path.join(this.folder, name));
    await this.makeRoom();
    this.broken = false;
    // For recordings that were not finished, and for disk space.
    this.timer = setInterval(() => this.wake(), minute).unref();
    this.wake();
  }
  async close() {
    this.closed = true;
    clearInterval(this.timer);
    this.kill?.();
    await this.working;
  }

  /** The previews of a file, or how far they are. Asking again is safe. */
  async request(fileId: string): Promise<PreviewsStatus> {
    const { remote, source } = await this.files.source(fileId);
    let job = this.statements.byFile.get(fileId) as Job | undefined;
    // Someone made space by hand.
    const lost = !!job?.size && !(await exists(this.file(job.id)));
    job = this.statements.byFile.get(fileId) as Job | undefined;
    if (
      job?.source &&
      (job.source !== source ||
        lost ||
        (job.state === "failed" && Date.now() - job.finished_at! > failedFor))
    ) {
      await this.delete(job.id);
      job = this.statements.byFile.get(fileId) as Job | undefined;
    }
    if (remote && job?.state !== "ready")
      throw new HttpError(
        409,
        "previews_unavailable",
        "Previews require a local recording",
      );
    const id = job?.id ?? randomUUID();
    transaction(this.db, () => {
      if (!job) this.statements.insert.run(id, fileId, Date.now());
      this.statements.use.run(id, Date.now());
    });
    if (!job) this.wake();
    const result = job?.result ? (JSON.parse(job.result) as Result) : null;
    return {
      previewId: id,
      state: job?.state ?? "queued",
      images: result?.images ?? null,
      loudness: result?.loudness ?? null,
      silenceByTrack: result?.silenceByTrack,
      chatSpikes:
        this.files.kindOf(fileId) === "stream"
          ? this.chat.cachedSpikes(fileId, source)
          : undefined,
      streamChapters: this.archives.cached(fileId, source),
    };
  }
  async content(id: string): Promise<FileHandle> {
    const job = this.statements.byId.get(id) as Job | undefined;
    if (!job?.size) throw new HttpError(404, "not_found", "Previews not found");
    try {
      return await open(this.file(id));
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
      this.log.warn({ previewId: id }, "The file of preview images is gone");
      await this.delete(id);
      throw new HttpError(404, "not_found", "Previews not found");
    }
  }

  private file(id: string, extension = "jpgs") {
    return path.join(this.folder, `${id}.${extension}`);
  }
  private ready() {
    return this.statements.ready.all() as Job[];
  }
  private async delete(id: string) {
    this.statements.delete.run(id);
    await rm(this.file(id), { force: true });
  }
  private async makeRoom() {
    const ready = this.ready();
    let used = ready.reduce((sum, job) => sum + job.size!, 0);
    for (const job of ready) {
      if (used <= this.config.previews.maxTotalGB * GB) return;
      if (!job.size) continue;
      await this.delete(job.id);
      used -= job.size;
    }
  }

  /** Looks for work, unless a file is being read; that looks again itself. */
  private wake() {
    this.again = true;
    if (this.working || this.closed || this.broken) return;
    this.working = this.work()
      .catch((err) => this.log.error({ err }, "Previews stopped"))
      .finally(() => (this.working = undefined));
  }
  private async work() {
    while (this.again && !this.closed && !this.broken) {
      this.again = false;
      const disk = await statfs(this.folder);
      const full =
        disk.bavail * disk.bsize < this.config.previews.minFreeGB * GB;
      if (full && !this.full)
        this.log.warn("No more previews are made: the disk is too full");
      this.full = full;
      if (full) return;
      for (const job of this.statements.queued.all() as Job[]) {
        if (!(await this.make(job))) continue;
        // Something newer may have been asked for.
        this.again = true;
        break;
      }
    }
  }
  /** False if the file cannot be read now. */
  private async make(job: Job): Promise<boolean> {
    let opened;
    try {
      opened = await this.read(job.file_id);
    } catch (err) {
      // Not kept as a failure: the disk of the library may just be missing.
      // The next request finds out.
      this.log.warn({ err, previewId: job.id }, "No previews of a lost file");
      this.statements.delete.run(job.id);
      return false;
    }
    const { metadata, handle, source, changedAt } = opened;
    const part = this.file(job.id, "part");
    const startedAt = Date.now();
    try {
      if (startedAt - changedAt < settled || this.closed) return false;
      this.statements.state.run("running", job.id);
      const result = await this.run(job, metadata, handle, part);
      if (!result) return true;
      const now = await handle.stat({ bigint: true });
      if (`${now.size}:${now.mtimeNs}` !== source) {
        this.statements.state.run("queued", job.id);
        return false;
      }
      const size = result.images?.sizeBytes ?? null;
      if (size) await rename(part, this.file(job.id));
      transaction(this.db, () => {
        this.statements.result.run(JSON.stringify(result), job.id);
        this.statements.finish.run("ready", Date.now(), source, size, job.id);
      });
      this.log.info(
        { previewId: job.id, size, ms: Date.now() - startedAt },
        "Made previews",
      );
      await this.makeRoom();
    } catch (err) {
      this.log.error({ err, previewId: job.id }, "Could not make previews");
      this.statements.finish.run("failed", Date.now(), source, null, job.id);
    } finally {
      await handle.close();
      await rm(part, { force: true });
    }
    return true;
  }
  /** Null if the server stops; the job starts over at the next start. */
  private async run(
    job: Job,
    metadata: Metadata,
    handle: FileHandle,
    part: string,
  ): Promise<Result | null> {
    const stream = this.files.kindOf(job.file_id) === "stream";
    const interval = stream ? 10 : 5;
    const { video, audioTracks } = metadata;
    if (!video && !audioTracks.length) return { images: null, loudness: [] };
    const child = spawnFfmpeg(
      previewArguments(
        video?.index ?? null,
        neededPictures(video?.codec ?? "", stream),
        audioTracks.map((track) => track.index),
        interval,
        part,
        stream,
      ),
      handle,
      true,
    );
    const silence = stream
      ? new SilenceParser(audioTracks.length, metadata.durationMs)
      : undefined;
    let report = "";
    child.stderr!.setEncoding("utf8").on("data", (text: string) => {
      silence?.write(text);
      report = (report + text).slice(-256 * 1024);
    });
    child.stdout!.resume();
    const { kill, done } = supervise(child, () => bytesRead(child.pid));
    this.kill = kill;
    if (this.closed) kill();
    const { code, stuck } = await done
      .catch((error) => {
        // Another one beside it would hang too.
        if (error instanceof Unkillable) {
          this.broken = true;
          this.log.error("ffmpeg cannot be ended. No previews until a restart");
        }
        throw error;
      })
      .finally(() => (this.kill = undefined));
    if (this.closed) return null;
    if (code !== 0) {
      // ffmpeg knows neither the name nor the path of the file.
      this.log.error({ code, stuck, report: report.slice(-3000) }, "ffmpeg");
      throw new Error(stuck ? "ffmpeg made no progress" : "ffmpeg failed");
    }
    const { pictures, images: count } = imageCount(report);
    // See `neededPictures`. If a recording is not like that, there are too few
    // pictures, and wrong images are worse than none.
    const duration = metadata.durationMs ?? 0;
    const usable =
      !!count &&
      duration / pictures < rarePictures &&
      count * interval * 1000 > duration / 2;
    const data = usable ? await readFile(part) : Buffer.alloc(0);
    const offsets = jpegOffsets(data);
    // Beyond the limit of `previewArguments`, images are missing at the end.
    const images = Math.min(count, offsets.length * sheet.columns * sheet.rows);
    if (usable && !images) throw new Error("No images were written");
    return {
      images: images
        ? {
            intervalMs: interval * 1000,
            count: images,
            ...sheet,
            sizeBytes: data.length,
            offsets,
          }
        : null,
      silenceByTrack: silence?.finish(),
      loudness: audioTracks.map((_, n) => loudness(report, n)),
    };
  }
}

const exists = (file: string) =>
  access(file).then(
    () => true,
    () => false,
  );
/** Everything the process has read so far, to see that it still works. */
function bytesRead(pid: number | undefined): string | null {
  try {
    return /rchar: (\d+)/.exec(readFileSync(`/proc/${pid}/io`, "utf8"))![1]!;
  } catch {
    return null; // It has just ended.
  }
}
