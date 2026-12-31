import { spawn, type ChildProcess } from "node:child_process";
import {
  mkdir,
  open,
  readdir,
  readFile,
  rename,
  rm,
  stat,
  statfs,
  utimes,
  writeFile,
} from "node:fs/promises";
import type { FileHandle } from "node:fs/promises";
import path from "node:path";
import type { FastifyBaseLogger, FastifyReply } from "fastify";
import { z } from "zod";
import type { Config } from "../config.js";
import { HttpError } from "../errors.js";
import type { Metadata } from "../schemas.js";
import { settled } from "./copies.js";
import { bytesRead, spawnFfmpeg, supervise, Unkillable } from "./ffmpeg.js";

const GB = 1e9;
const MiB = 1024 * 1024;
/** Changed only by tests. */
export const limits = {
  /** One track. A larger one is not offered. */
  trackBytes: 32 * MiB,
  /** All attachments that are taken out of one video. */
  fontBytes: 64 * MiB,
  /** For ffprobe to read the header. */
  headerMs: 30_000,
  /** How long an extraction goes on after the last request for it was dropped. */
  graceMs: 30_000,
  /** Running and waiting extractions. */
  jobs: 4,
};

type Source = { metadata: Metadata; changedAt: number };
type OpenSource = Source & {
  handle: FileHandle;
  /** Fails with 409 if the file is no longer the one that was opened. */
  validate: () => Promise<void>;
};
/** Stored beside the tracks and fonts of a file. */
const infoSchema = z.object({
  containerStartMs: z.number(),
  tracks: z.array(z.number()),
  omittedFonts: z.number(),
  /** Of the tracks and fonts together, to notice damage. */
  sizeBytes: z.number(),
});
type Info = z.infer<typeof infoSchema>;
type Job = {
  waiting: number;
  grace?: NodeJS.Timeout;
  abort: AbortController;
  done: Promise<void>;
};

const matroska = (container: string) =>
  container.split(",").includes("matroska");
/** Stream indexes of the ASS tracks, or undefined if none are offered. */
export function styledTracks({ metadata, changedAt }: Source) {
  if (!matroska(metadata.container) || Date.now() - changedAt < settled) return;
  const tracks = metadata.subtitleTracks
    .filter(({ codec }) => codec === "ass" || codec === "ssa")
    .map(({ index }) => index);
  return tracks.length ? tracks : undefined;
}

/**
 * Whether these bytes are a TTF, OTF or TTC font. The declared type is no help:
 * many fonts are labelled `application/octet-stream`. Whether a font is sound
 * inside is for the renderer to decide, which tolerates small faults.
 */
export function isFont(data: Buffer) {
  if (data.length < 12) return false;
  const kind = data.toString("latin1", 0, 4);
  if (kind === "ttcf") {
    const fonts = data.readUInt32BE(8);
    return fonts > 0 && 12 + fonts * 4 <= data.length;
  }
  if (!["\0\x01\0\0", "OTTO", "true"].includes(kind)) return false;
  const tables = data.readUInt16BE(4);
  return tables > 0 && 12 + tables * 16 <= data.length;
}

const failed = () =>
  new HttpError(422, "subtitles_failed", "Subtitles cannot be extracted");
const unavailable = () =>
  new HttpError(503, "subtitles_unavailable", "Try the subtitles again later");

const headerSchema = z.object({
  format: z.object({ start_time: z.string() }),
  streams: z.array(
    z.object({
      index: z.number(),
      codec_type: z.string().optional(),
      codec_name: z.string().optional(),
      extradata_size: z.number().default(0),
    }),
  ),
});
/**
 * Reads the start time and attachments, which stored probes lack. Embedded
 * names are not even read, so they can never reach a path or the log.
 */
const spawnProbe = (handle: FileHandle) =>
  spawn(
    "ffprobe",
    [
      ...["-v", "error", "-of", "json"],
      ...["-format_whitelist", "matroska,webm"],
      ...["-protocol_whitelist", "file,pipe"],
      "-show_entries",
      "format=start_time:stream=index,codec_type,codec_name,extradata_size",
      "/proc/self/fd/3",
    ],
    { stdio: ["ignore", "pipe", "ignore", handle.fd] },
  );
function parseHeader(text: string) {
  const header = headerSchema.safeParse(JSON.parse(text));
  const start = Number(header.data?.format.start_time);
  if (!header.success || !Number.isFinite(start)) throw failed();
  const isDeclared = (codec?: string) => codec === "ttf" || codec === "otf";
  return {
    // Whole microseconds, like ffprobe's own text.
    containerStartMs: Math.round(start * 1e6) / 1000,
    attachments: header.data.streams
      .filter((s) => s.codec_type === "attachment")
      .map((s) => ({
        index: s.index,
        size: s.extradata_size,
        declared: isDeclared(s.codec_name),
      }))
      // If they do not all fit, other attachments must not displace fonts.
      .sort((a, b) => Number(b.declared) - Number(a.declared)),
  };
}

/** Reads descriptor 3 once. Every file it writes has a name made here. */
export const extractArguments = (
  tracks: number[],
  attachments: number[],
  folder: string,
) => [
  ...["-hide_banner", "-nostdin", "-y", "-loglevel", "error"],
  // Otherwise ffmpeg calls it a success when the disk fails halfway, and the
  // lines up to there would be kept as the whole track. Damage inside the file
  // is no such error: ffmpeg skips it and goes on.
  "-xerror",
  // Keep the file's own times, also when they start below zero.
  "-copyts",
  ...attachments.flatMap((index) => [
    `-dump_attachment:${index}`,
    path.join(folder, `${index}.attachment`),
  ]),
  ...["-format_whitelist", "matroska,webm"],
  ...["-protocol_whitelist", "file,pipe", "-i", "/proc/self/fd/3"],
  ...tracks.flatMap((index) => [
    ...["-map", `0:${index}`, "-c", "copy", "-copypriorss", "1"],
    ...["-avoid_negative_ts", "disabled"],
    // ffmpeg can stop a line before this size. With twice the limit, a track
    // that was cut off is still larger than the limit.
    ...["-fs", String(2 * limits.trackBytes)],
    ...["-f", "ass", path.join(folder, `${index}.ass`)],
  ]),
];

/**
 * Takes the ASS tracks and fonts out of local Matroska files for the web player.
 * The lines are spread over the whole file, so this reads all of it: once, for
 * all tracks, one file at a time. The results are kept in the data directory
 * under the revision of the file until newer ones need the space.
 */
export class Subtitles {
  private folder: string;
  private part: string;
  private jobs = new Map<string, Job>();
  /** Settles after everything that was queued so far. */
  private last: Promise<unknown> = Promise.resolve();
  private closed = false;
  /** Set until started, and for good when a process cannot be ended. */
  private broken = true;

  constructor(
    private config: Config,
    /** Opens a local file, if it still has this revision. */
    private read: (fileId: string, revision: string) => Promise<OpenSource>,
    private log: FastifyBaseLogger,
  ) {
    this.folder = path.join(config.dataDirectory, "subtitles");
    // Only one extraction runs at a time.
    this.part = path.join(this.folder, "part");
  }

  async start() {
    if (!this.config.subtitles.enabled) return;
    await mkdir(this.folder, { recursive: true });
    await rm(this.part, { recursive: true, force: true });
    await this.makeRoom();
    this.broken = false;
  }
  async close() {
    this.closed = true;
    for (const job of this.jobs.values()) {
      clearTimeout(job.grace);
      job.abort.abort();
    }
    await this.last;
  }

  /** Sends a track or the fonts, and extracts them first if necessary. */
  async send(
    reply: FastifyReply,
    fileId: string,
    revision: string,
    part: string,
  ) {
    const source = await this.read(fileId, revision);
    await source.handle.close();
    const tracks = styledTracks(source);
    if (!tracks || (part !== "fonts" && !tracks.includes(Number(part))))
      throw new HttpError(
        422,
        "unsupported_subtitles",
        "Expected an ASS track of a finished local Matroska file",
      );
    // A result can be evicted right before it is opened, but hardly twice.
    for (let attempt = 0; attempt < 2; attempt++) {
      const found = await this.find(revision, part);
      if (!found) {
        await this.wait(reply, fileId, revision);
        continue;
      }
      const { info, handle, size } = found;
      reply.header("Content-Length", size);
      if (part === "fonts")
        reply
          .header("X-Vokoma-Omitted-Fonts", info.omittedFonts)
          .type("application/octet-stream");
      else
        reply
          .header("X-Vokoma-Container-Start-Ms", info.containerStartMs)
          .type("text/x-ssa; charset=utf-8");
      reply.send(handle.createReadStream());
      return;
    }
    throw unavailable();
  }

  private async info(revision: string): Promise<Info | null> {
    try {
      const file = path.join(this.folder, revision, "info.json");
      return infoSchema.parse(JSON.parse(await readFile(file, "utf8")));
    } catch (error) {
      if (
        error instanceof SyntaxError ||
        error instanceof z.ZodError ||
        (error as NodeJS.ErrnoException).code === "ENOENT"
      )
        return null;
      throw error;
    }
  }
  /** Looks at every file, unlike `info`. */
  private async intact(revision: string): Promise<Info | null> {
    const info = await this.info(revision);
    if (!info) return null;
    const folder = path.join(this.folder, revision);
    let size = 0;
    for (const file of await readdir(folder))
      if (file !== "info.json")
        size += (await stat(path.join(folder, file))).size;
    return size === info.sizeBytes ? info : null;
  }
  private async find(revision: string, part: string) {
    const info = await this.info(revision);
    if (!info) return null;
    // It was too large. Reading the file again would not change that.
    if (part !== "fonts" && !info.tracks.includes(Number(part))) throw failed();
    const folder = path.join(this.folder, revision);
    let handle: FileHandle | undefined;
    try {
      handle = await open(
        path.join(folder, part === "fonts" ? part : `${part}.ass`),
      );
      const now = new Date();
      await utimes(folder, now, now);
      return { info, handle, size: (await handle.stat()).size };
    } catch (error) {
      await handle?.close();
      if ((error as NodeJS.ErrnoException).code === "ENOENT") return null;
      throw error;
    }
  }

  /**
   * Waits for the extraction of a file, which all requests for it share. When
   * the last one is dropped, it goes on for a while, so that a reload or a
   * change of network does not start it over.
   */
  private async wait(reply: FastifyReply, fileId: string, revision: string) {
    let job = this.jobs.get(revision);
    if (!job) {
      if (this.closed || this.broken) throw unavailable();
      if (this.jobs.size >= limits.jobs)
        throw new HttpError(503, "subtitles_busy", "Too many extractions");
      const abort = new AbortController();
      const made: Job = {
        waiting: 0,
        abort,
        done: this.last
          .then(() => this.extract(fileId, revision, abort.signal))
          .finally(() => this.forget(revision, made)),
      };
      this.last = made.done.catch(() => {});
      this.jobs.set(revision, (job = made));
    }
    const current = job;
    clearTimeout(current.grace);
    current.waiting++;
    let leave!: () => void;
    const left = new Promise<never>((_, reject) => {
      leave = () =>
        reject(new HttpError(408, "request_closed", "Request closed"));
    });
    reply.raw.once("close", leave);
    if (reply.raw.destroyed) leave();
    try {
      await Promise.race([current.done, left]);
    } finally {
      reply.raw.off("close", leave);
      if (!--current.waiting && this.jobs.get(revision) === current)
        current.grace = setTimeout(() => {
          this.forget(revision, current);
          current.abort.abort();
        }, limits.graceMs);
    }
  }
  private forget(revision: string, job: Job) {
    clearTimeout(job.grace);
    if (this.jobs.get(revision) === job) this.jobs.delete(revision);
  }

  private async extract(id: string, revision: string, signal: AbortSignal) {
    // Checked when its turn comes: a waiting job holds nothing open.
    if (signal.aborted || this.broken) throw unavailable();
    // An earlier one can have finished after the request looked for it.
    if (await this.intact(revision)) return;
    const disk = await statfs(this.folder);
    if (disk.bavail * disk.bsize < this.config.previews.minFreeGB * GB) {
      this.log.warn("No subtitles are extracted: the disk is too full");
      throw unavailable();
    }
    const startedAt = Date.now();
    const source = await this.read(id, revision);
    try {
      const tracks = styledTracks(source);
      if (!tracks) throw failed();
      await mkdir(this.part);
      let info: Info;
      try {
        info = await this.run(source.handle, tracks, signal);
      } catch (error) {
        // If a process cannot be ended, asking the disk again could hang, too.
        if (signal.aborted || this.broken) throw unavailable();
        // A replaced file is the better explanation for a failure.
        await source.validate();
        throw error;
      }
      if (signal.aborted) throw unavailable();
      await source.validate();
      await writeFile(path.join(this.part, "info.json"), JSON.stringify(info));
      const target = path.join(this.folder, revision);
      await rm(target, { recursive: true, force: true });
      await rename(this.part, target);
      this.log.info(
        { fileId: id, size: info.sizeBytes, ms: Date.now() - startedAt },
        "Extracted subtitles",
      );
    } finally {
      await source.handle.close();
      await rm(this.part, { recursive: true, force: true });
    }
    await this.makeRoom();
  }
  /** Waits for a process, but not for one that does not even end when killed. */
  private async end(
    child: ChildProcess,
    { kill, done }: ReturnType<typeof supervise>,
    signal: AbortSignal,
  ) {
    signal.addEventListener("abort", kill);
    if (signal.aborted) kill();
    try {
      return await done;
    } catch (error) {
      if (!(error instanceof Unkillable)) throw error;
      // Another one beside it would hang, too.
      this.broken = true;
      this.log.error("No more subtitles are extracted: a process hangs");
      // The server must be able to stop without it.
      child.unref();
      child.stdout!.destroy();
      child.stderr?.destroy();
      throw unavailable();
    } finally {
      signal.removeEventListener("abort", kill);
    }
  }
  private async readHeader(handle: FileHandle, signal: AbortSignal) {
    const child = spawnProbe(handle);
    // The timer below is stricter than waiting for a sign of life.
    const supervised = supervise(child, () => null);
    const timer = setTimeout(supervised.kill, limits.headerMs);
    let text = "";
    child.stdout!.setEncoding("utf8").on("data", (chunk: string) => {
      text += chunk;
      if (text.length > 8 * MiB) supervised.kill();
    });
    const { code } = await this.end(child, supervised, signal).finally(() =>
      clearTimeout(timer),
    );
    if (code !== 0) throw failed();
    return parseHeader(text);
  }
  private async run(
    handle: FileHandle,
    tracks: number[],
    signal: AbortSignal,
  ): Promise<Info> {
    const { containerStartMs, attachments } = await this.readHeader(
      handle,
      signal,
    );
    if (signal.aborted) throw unavailable();
    // ffmpeg writes an attachment whole, so large ones must be left out before.
    let budget = limits.fontBytes;
    const chosen = attachments.filter(({ size }) => {
      if (!size || size > budget) return false;
      budget -= size;
      return true;
    });
    let omittedFonts = attachments.filter(
      (a) => (a.size || a.declared) && !chosen.includes(a),
    ).length;
    const child = spawnFfmpeg(
      extractArguments(
        tracks,
        chosen.map(({ index }) => index),
        this.part,
      ),
      handle,
    );
    // Not logged, because it can quote the file.
    child.stderr!.resume();
    child.stdout!.resume();
    const { code, stuck } = await this.end(
      child,
      supervise(child, () => bytesRead(child.pid)),
      signal,
    );
    if (signal.aborted) throw unavailable();
    if (code !== 0) {
      this.log.error({ code, stuck }, "ffmpeg could not extract subtitles");
      throw failed();
    }
    const kept: number[] = [];
    let sizeBytes = 0;
    for (const index of tracks) {
      const file = path.join(this.part, `${index}.ass`);
      const { size } = await stat(file);
      if (size > limits.trackBytes) await rm(file);
      else {
        kept.push(index);
        sizeBytes += size;
      }
    }
    const fonts = await open(path.join(this.part, "fonts"), "wx");
    try {
      // In the order of the file.
      chosen.sort((a, b) => a.index - b.index);
      for (const { index, declared } of chosen) {
        const file = path.join(this.part, `${index}.attachment`);
        const data = await readFile(file);
        await rm(file);
        if (!isFont(data)) {
          if (declared) omittedFonts++;
          continue;
        }
        const length = Buffer.alloc(4);
        length.writeUInt32BE(data.length);
        await fonts.appendFile(length);
        await fonts.appendFile(data);
        sizeBytes += length.length + data.length;
      }
    } finally {
      await fonts.close();
    }
    return { containerStartMs, tracks: kept, omittedFonts, sizeBytes };
  }

  /** Deletes damaged results, then the longest unused until the rest fits. */
  private async makeRoom() {
    const results: { folder: string; size: number; usedAt: number }[] = [];
    for (const name of await readdir(this.folder)) {
      if (!/^[0-9a-f]{64}$/.test(name)) continue;
      const folder = path.join(this.folder, name);
      const info = await this.intact(name);
      if (!info) await rm(folder, { recursive: true });
      else
        results.push({
          folder,
          size: info.sizeBytes,
          usedAt: (await stat(folder)).mtimeMs,
        });
    }
    results.sort((a, b) => a.usedAt - b.usedAt);
    let used = results.reduce((sum, { size }) => sum + size, 0);
    // Never the newest: whoever waits for it could otherwise never get it.
    for (const { folder, size } of results.slice(0, -1)) {
      if (used <= this.config.subtitles.maxTotalGB * GB) return;
      await rm(folder, { recursive: true });
      used -= size;
    }
  }
}
