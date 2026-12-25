import { randomUUID } from "node:crypto";
import type { FastifyBaseLogger } from "fastify";
import {
  access,
  constants,
  mkdir,
  open,
  readdir,
  rename,
  rm,
  statfs,
} from "node:fs/promises";
import type { FileHandle } from "node:fs/promises";
import path from "node:path";
import type { Config } from "../config.js";
import { transaction, type Database } from "../db.js";
import { HttpError } from "../errors.js";
import type { Files } from "../library/files.js";
import type { CopyStatus, Metadata } from "../schemas.js";
import {
  copyArguments,
  difference,
  edges,
  intelEncoder,
  patience,
  pictures,
  spawnFfmpeg,
  squeezed,
  works,
  type Encoder,
} from "./ffmpeg.js";

const GB = 1e9;
const minute = 60_000;
/** A recording that changed more recently is probably still being written. */
const settled = 5 * minute;
/** Measured copies had 15 to 30% of the size of their originals. */
const estimatedShare = 0.3;

/**
 * Estimated size of a smaller copy, or null if there is no use in one. Other
 * formats than H.264 in streams are archives, which are small already.
 * `metadata` is null for a file that was not read yet, which is most likely a
 * recording.
 */
export function smallerCopyBytes(
  kind: Config["roots"][number]["kind"] | undefined,
  size: number,
  metadata: Metadata | null,
): number | null {
  const video = metadata?.video;
  // The chip decodes 8-bit 4:2:0 only.
  const suitable =
    !metadata ||
    (video?.codec === "h264" &&
      ["yuv420p", "yuvj420p"].includes(video.pixelFormat ?? ""));
  return kind === "stream" && suitable
    ? Math.round(size * estimatedShare)
    : null;
}

type Job = {
  id: string;
  file_id: string;
  state: CopyStatus["state"];
  created_at: number;
  finished_at: number | null;
  error: string | null;
  /** Size and time of the original that the copy was made from. */
  source: string | null;
  size: number | null;
};
type Running = {
  id: string;
  /** Ends ffmpeg. */
  kill?: () => void;
  startedAt: number;
  progress: number;
  /** The job was deleted or the server stops: the result is not wanted. */
  dropped: boolean;
};
/** A failure whose message is for the user. */
class CopyError extends Error {}

/**
 * Makes smaller copies of recordings, one at a time. A copy belongs to the
 * devices that asked for it and is deleted when none of them needs it any more.
 * A job that was interrupted starts over.
 */
export class Copies {
  private statements;
  private folder: string;
  private running: Running | undefined;
  private working: Promise<void> | undefined;
  private again = false;
  private closed = false;
  private timer: NodeJS.Timeout | undefined;
  private waiting: CopyStatus["waitingFor"] = null;
  private recording = new Set<string>();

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
    private encoder: Encoder = intelEncoder(config.copies),
  ) {
    this.folder = path.join(config.dataDirectory, "copies");
    this.statements = {
      byId: db.prepare(
        "SELECT job.* FROM job JOIN copy_request ON job_id=id AND device_id=? WHERE id=?",
      ),
      byFile: db.prepare("SELECT * FROM job WHERE kind='copy' AND file_id=?"),
      queued: db.prepare(
        "SELECT * FROM job WHERE kind='copy' AND state='queued' ORDER BY created_at,rowid",
      ),
      ready: db.prepare(
        "SELECT * FROM job WHERE kind='copy' AND state='ready'",
      ),
      insert: db.prepare(
        "INSERT INTO job(id,kind,file_id,state,created_at) VALUES(?,'copy',?,'queued',?)",
      ),
      delete: db.prepare("DELETE FROM job WHERE id=?"),
      start: db.prepare("UPDATE job SET state='running' WHERE id=?"),
      finish: db.prepare(
        "UPDATE job SET state=?,finished_at=?,error=?,source=?,size=? WHERE id=?",
      ),
      ask: db.prepare(
        "INSERT INTO copy_request(job_id,device_id,requested_at) VALUES(?,?,?) ON CONFLICT DO UPDATE SET requested_at=excluded.requested_at,saved_at=NULL",
      ),
      saved: db.prepare(
        "UPDATE copy_request SET saved_at=? WHERE job_id=? AND device_id=?",
      ),
      withdraw: db.prepare(
        "DELETE FROM copy_request WHERE job_id=? AND device_id=?",
      ),
      // Copies whose devices all withdrew or were signed out, copies saved by
      // every one of them some time ago, and results that nobody fetched.
      unneeded: db.prepare(
        `SELECT job.id FROM job
         LEFT JOIN copy_request ON job_id=job.id
           AND device_id IN (SELECT id FROM device WHERE revoked=0)
         WHERE job.kind='copy' GROUP BY job.id
         HAVING count(device_id)=0
           OR (count(saved_at)=count(device_id) AND max(saved_at)<=?)
           OR (count(saved_at)<count(device_id) AND max(job.finished_at,max(requested_at))<=?)`,
      ),
    };
  }

  /** Cleans up after the last run and finds out whether copies can be made. */
  async start() {
    this.db.exec("UPDATE job SET state='queued' WHERE state='running'");
    const keep = new Set<string>();
    await mkdir(this.folder, { recursive: true });
    const sizes = new Map<string, number>();
    for (const name of await readdir(this.folder)) {
      const handle = await open(path.join(this.folder, name));
      sizes.set(name, (await handle.stat()).size);
      await handle.close();
    }
    for (const job of this.statements.ready.all() as Job[])
      if (sizes.get(`${job.id}.mkv`) === job.size) keep.add(`${job.id}.mkv`);
      else this.statements.delete.run(job.id);
    // Only files this class made: parts of interrupted copies and copies
    // without a job, after the database was restored from a backup.
    for (const name of sizes.keys())
      if (!keep.has(name) && /^[0-9a-f-]{36}\.(mkv|part)$/.test(name))
        await rm(path.join(this.folder, name));
    await this.sweep();
    const problem = await this.unavailable();
    if (problem)
      this.log.warn({ problem }, "Smaller copies of streams are not offered");
    this.files.offersCopies = !problem;
    this.timer = setInterval(() => this.wake(), minute).unref();
    this.wake();
  }
  private async unavailable(): Promise<string | null> {
    const { device } = this.encoder;
    if (device)
      try {
        await access(device, constants.R_OK | constants.W_OK);
      } catch (error) {
        return (error as Error).message;
      }
    return works(this.encoder);
  }
  async close() {
    this.closed = true;
    clearInterval(this.timer);
    this.stop();
    await this.working;
  }

  /** Asks for a copy for this device. Asking again is safe. */
  async request(deviceId: string, fileId: string): Promise<CopyStatus> {
    const { metadata, handle, source } = await this.read(fileId);
    await handle.close();
    const kind = this.files.kindOf(fileId);
    // Not the same as a file that cannot be copied: this can change.
    if (!this.files.offersCopies)
      throw new HttpError(
        503,
        "copies_unavailable",
        "The server cannot make smaller copies now",
      );
    if (smallerCopyBytes(kind, metadata.sizeBytes, metadata) === null)
      throw new HttpError(
        409,
        "copy_not_offered",
        "No smaller copy can be made of this file",
      );
    let job = this.statements.byFile.get(fileId) as Job | undefined;
    if (
      job?.state === "failed" ||
      (job?.state === "ready" && job.source !== source)
    ) {
      await this.delete(job.id);
      job = this.statements.byFile.get(fileId) as Job | undefined;
    }
    const id = job?.id ?? randomUUID();
    transaction(this.db, () => {
      if (!job) this.statements.insert.run(id, fileId, Date.now());
      this.statements.ask.run(id, deviceId, Date.now());
    });
    this.wake();
    return this.status(deviceId, id);
  }
  private find(deviceId: string, id: string): Job {
    const job = this.statements.byId.get(deviceId, id) as Job | undefined;
    if (!job) throw new HttpError(404, "not_found", "Copy not found");
    return job;
  }
  status(deviceId: string, id: string): CopyStatus {
    const job = this.find(deviceId, id);
    const queued = this.statements.queued.all() as Job[];
    const running = this.running?.id === id ? this.running : undefined;
    const elapsed = running ? Date.now() - running.startedAt : 0;
    const waits = job.state === "queued";
    return {
      copyId: id,
      state: job.state,
      ahead: waits
        ? queued.findIndex((q) => q.id === id) + (this.running ? 1 : 0)
        : 0,
      waitingFor: !waits
        ? null
        : !this.files.offersCopies
          ? "encoder"
          : this.recording.has(id)
            ? "recording"
            : this.running
              ? null
              : this.waiting,
      progress: running?.progress ?? null,
      // The first seconds say little about the speed.
      remainingSeconds:
        running && running.progress > 0 && elapsed > 20_000
          ? Math.round(
              ((elapsed / running.progress) * (1 - running.progress)) / 1000,
            )
          : null,
      sizeBytes: job.size,
      error: job.error,
    };
  }
  /** The device has the whole copy. */
  saved(deviceId: string, id: string) {
    this.find(deviceId, id);
    this.statements.saved.run(Date.now(), id, deviceId);
  }
  /** The device does not want the copy any more. */
  async withdraw(deviceId: string, id: string) {
    this.find(deviceId, id);
    this.statements.withdraw.run(id, deviceId);
    await this.sweep();
    this.wake();
  }
  async content(deviceId: string, id: string): Promise<FileHandle> {
    if (this.find(deviceId, id).state !== "ready")
      throw new HttpError(404, "not_found", "Copy not ready");
    try {
      return await open(this.file(id));
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
      // Someone made space by hand. The device asks for a new copy after a 404.
      this.log.warn({ copyId: id }, "The file of a smaller copy is gone");
      await this.delete(id);
      throw new HttpError(404, "not_found", "Copy not found");
    }
  }

  private file(id: string, extension = "mkv") {
    return path.join(this.folder, `${id}.${extension}`);
  }
  private async delete(id: string) {
    this.statements.delete.run(id);
    if (this.running?.id === id) this.stop();
    // An unfinished file is removed by the job that writes it.
    await rm(this.file(id), { force: true });
  }
  private stop() {
    if (!this.running) return;
    this.running.dropped = true;
    this.running.kill?.();
  }
  /** Deletes what nobody needs any more. */
  async sweep() {
    const { keepHoursAfterDownload, keepDays } = this.config.copies;
    for (const { id } of this.statements.unneeded.all(
      Date.now() - keepHoursAfterDownload * 60 * minute,
      Date.now() - keepDays * 24 * 60 * minute,
    ) as { id: string }[])
      await this.delete(id);
  }

  /** Looks for work, unless a copy is being made; that looks again itself. */
  wake() {
    this.again = true;
    if (this.working || this.closed) return;
    this.working = this.work()
      .catch((err) => this.log.error({ err }, "Copies stopped"))
      .finally(() => (this.working = undefined));
  }
  private async work() {
    while (this.again && !this.closed) {
      this.again = false;
      await this.sweep();
      const job = this.files.offersCopies ? await this.next() : undefined;
      if (!job || this.closed) continue;
      this.again = true;
      await this.make(job);
    }
  }
  /** The oldest job that may start now. */
  private async next(): Promise<Job | undefined> {
    const { minFreeGB, maxTotalGB } = this.config.copies;
    this.recording.clear();
    for (const job of this.statements.queued.all() as Job[]) {
      let size;
      try {
        const { metadata, handle, changedAt } = await this.read(job.file_id);
        await handle.close();
        size = metadata.sizeBytes * estimatedShare;
        if (Date.now() - changedAt < settled) {
          this.recording.add(job.id);
          continue;
        }
      } catch (error) {
        this.fail(job.id, error);
        continue;
      }
      // Withdrawn while its file was read.
      if (!this.queued(job.id)) continue;
      const disk = await statfs(this.folder);
      const used = (this.statements.ready.all() as Job[]).reduce(
        (sum, ready) => sum + ready.size!,
        0,
      );
      if (size > maxTotalGB * GB) {
        this.fail(
          job.id,
          new CopyError("The copy would be larger than the server allows."),
        );
        continue;
      }
      this.waiting =
        disk.bavail * disk.bsize - size < minFreeGB * GB
          ? "disk"
          : used + size > maxTotalGB * GB
            ? "copies"
            : null;
      return this.waiting ? undefined : job;
    }
    return undefined;
  }
  private queued(id: string) {
    return (this.statements.queued.all() as Job[]).some((q) => q.id === id);
  }
  private fail(id: string, error: unknown) {
    this.log.error({ err: error, copyId: id }, "Could not make a smaller copy");
    const message =
      error instanceof CopyError
        ? error.message
        : error instanceof HttpError && error.statusCode === 404
          ? "The recording is no longer on the server."
          : "The server could not convert this recording.";
    this.statements.finish.run("failed", Date.now(), message, null, null, id);
  }
  private async make(job: Job) {
    const running: Running = {
      id: job.id,
      startedAt: Date.now(),
      progress: 0,
      dropped: false,
    };
    // Withdrawn or closed since `next` looked.
    if (!this.queued(job.id)) return;
    this.running = running;
    this.statements.start.run(job.id);
    const part = this.file(job.id, "part");
    try {
      const { size, source, missing, backward } = await this.encode(
        job,
        running,
        part,
      );
      if (running.dropped) return await rm(part, { force: true });
      await rename(part, this.file(job.id));
      this.statements.finish.run(
        "ready",
        Date.now(),
        null,
        source,
        size,
        job.id,
      );
      this.log.info(
        {
          copyId: job.id,
          size,
          missingPictures: missing,
          misplacedPackets: backward,
          ms: Date.now() - running.startedAt,
        },
        "Made a smaller copy",
      );
      // Withdrawn during the rename.
      if (running.dropped) await rm(this.file(job.id), { force: true });
    } catch (error) {
      await rm(part, { force: true });
      if (!running.dropped) this.fail(job.id, error);
    } finally {
      this.running = undefined;
    }
  }
  private async encode(job: Job, running: Running, part: string) {
    const { metadata, handle, source } = await this.read(job.file_id);
    try {
      const { video } = metadata;
      if (!video) throw new Error("No video");
      const nothing = { size: 0, source, missing: 0, backward: 0 };
      if (running.dropped) return nothing;
      const child = spawnFfmpeg(
        copyArguments(this.encoder, video.index, part, metadata.sizeBytes),
        handle,
      );
      let report = "";
      let line = "";
      let backward = 0;
      child.stderr!.setEncoding("utf8").on("data", (text: string) => {
        report = (report + text).slice(-64 * 1024);
        // The report is only the end of the log; this counts all of it.
        const lines = (line + text).split("\n");
        line = lines.pop()!;
        for (const one of lines) if (squeezed.test(one)) backward++;
      });
      // A dead disk or graphics chip would otherwise block the queue forever.
      let moved = Date.now();
      let frames = "";
      let stuck = false;
      const watch = setInterval(() => {
        if (stuck || Date.now() - moved < patience.stalled) return;
        stuck = true;
        running.kill!();
      }, patience.stalled / 10);
      child.stdout!.setEncoding("utf8").on("data", (text: string) => {
        const written = /frame=\s*(\d+)/.exec(text)?.[1];
        if (written && written !== frames) {
          frames = written;
          moved = Date.now();
        }
        const done = Number(/out_time_us=(\d+)/.exec(text)?.[1]) / 1000;
        if (done > 0 && metadata.durationMs)
          running.progress = Math.min(done / metadata.durationMs, 0.999);
      });
      let grace: NodeJS.Timeout | undefined;
      const code = await new Promise<number | null>((resolve, reject) => {
        child.on("error", reject);
        child.on("close", resolve);
        running.kill = () => {
          child.kill("SIGKILL");
          // A process that hangs in the driver of the chip cannot be ended.
          // Another one beside it would hang too.
          grace ??= setTimeout(() => {
            this.files.offersCopies = false;
            this.log.error(
              { copyId: job.id },
              "ffmpeg cannot be ended. No more smaller copies until a restart",
            );
            reject(new Error("ffmpeg cannot be ended"));
          }, patience.killed);
        };
      }).finally(() => {
        clearInterval(watch);
        clearTimeout(grace);
      });
      if (running.dropped) return nothing;
      if (code !== 0) {
        // ffmpeg knows neither the name nor the path of the original.
        this.log.error({ code, stuck, report: report.slice(-3000) }, "ffmpeg");
        throw new Error(stuck ? "ffmpeg made no progress" : "ffmpeg failed");
      }
      const copy = await open(part, "r+");
      try {
        const counted = pictures(report);
        const wrong = difference(
          await edges(handle, video.index),
          await edges(copy, 0),
          counted,
          backward,
        );
        if (wrong) {
          this.log.error({ wrong, copyId: job.id }, "Copy differs");
          throw new CopyError(
            "The smaller copy did not match the original recording.",
          );
        }
        await copy.sync();
        const now = await this.read(job.file_id);
        await now.handle.close();
        if (now.source !== source)
          throw new CopyError("The recording changed while the copy was made.");
        const { size } = await copy.stat();
        const missing = counted!.original - counted!.copy;
        return { size, source, missing, backward };
      } finally {
        await copy.close();
      }
    } finally {
      await handle.close();
    }
  }
}
