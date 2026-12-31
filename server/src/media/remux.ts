import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import type { FileHandle } from "node:fs/promises";
import { Readable } from "node:stream";
import type { FastifyReply } from "fastify";
import { HttpError } from "../errors.js";
import type { Metadata } from "../schemas.js";
import { spawnFfmpeg, supervise } from "./ffmpeg.js";
import {
  conversionArgs,
  tolerance,
  type Audio,
  type Conversion,
} from "./conversion.js";
import { boxes, gapBox, init, Sound, Timeline } from "./fragment.js";

export function sourceRevision(id: string, source: string) {
  return createHash("sha256")
    .update(id + ":" + source)
    .digest("hex");
}

export function revision(m: Metadata, source: string) {
  if (
    m.tsClock !== null &&
    m.container === "mpegts" &&
    m.video?.codec === "h264" &&
    m.video.pixelFormat === "yuv420p" &&
    m.audioTracks[0]?.codec === "aac" &&
    m.durationMs &&
    m.durationMs > 0
  )
    return sourceRevision(m.fileId, source);
}

export function remuxArgs(m: Metadata, seekMs: number) {
  return [
    "-nostdin",
    "-hide_banner",
    "-loglevel",
    "error",
    "-copyts",
    "-probesize",
    "512k",
    "-analyzeduration",
    "1000000",
    "-format_whitelist",
    "mpegts",
    "-protocol_whitelist",
    "file,pipe",
    ...(seekMs > 0 ? ["-ss", String(seekMs / 1000)] : []),
    "-i",
    "/proc/self/fd/3",
    "-map",
    "0:" + m.video!.index,
    "-map",
    "0:" + m.audioTracks[0]!.index,
    "-c",
    "copy",
    "-bsf:a",
    "aac_adtstoasc",
    "-video_track_timescale",
    "90000",
    "-movie_timescale",
    "90000",
    "-movflags",
    "+frag_keyframe+default_base_moof+delay_moov+skip_trailer",
    "-f",
    "mp4",
    "pipe:1",
  ];
}

// Limit speculative reads before delivery, including a demuxer that ignores
// -ss or a damaged GOP with no next keyframe. rchar includes cached reads.
// Linux reports bytes already read, so one sampling interval can overshoot.
export const startupBudget = { bytes: 64 * 1024 * 1024 };
// Also for copied audio. ffmpeg would keep every picture in memory up to the
// first sound, and there may be none. Two inputs read the file, so this is
// enough for groups of pictures of 64 MiB.
const copyBudget = 128 * 1024 * 1024;

/**
 * Whether a process has read more than `limit` bytes. One whose reads cannot be
 * measured counts as over it, unless it is ending: from then on the kernel
 * refuses to say what it read. A process gives up its memory first, when its
 * state can still be "running", and is a zombie only later.
 */
export function readsOver(
  pid: number,
  limit: number,
  onError: (error: unknown) => void,
  /** Changed only by tests. */
  proc = "/proc",
) {
  try {
    const io = readFileSync(`${proc}/${pid}/io`, "utf8");
    const used = /^rchar: (\d+)$/m.exec(io)?.[1];
    if (used === undefined) throw new Error("No rchar");
    return Number(used) > limit;
  } catch (error) {
    let status: string;
    try {
      status = readFileSync(`${proc}/${pid}/status`, "utf8");
    } catch (gone) {
      const { code } = gone as NodeJS.ErrnoException;
      if (code === "ENOENT" || code === "ESRCH") return false;
      onError(gone);
      return true;
    }
    if (/^State:\s+\S/m.test(status) && !/^VmSize:/m.test(status)) return false;
    onError(error);
    return true;
  }
}

const failed = () =>
  new HttpError(422, "remux_failed", "Cannot start playback at this position");

const unsafe = () =>
  new HttpError(422, "unsafe_start", "Cannot start playback at this position");
/** The client continues with converted audio, which has no holes. */
export const audioGap = "audio_gap";
const hole = () =>
  new HttpError(422, audioGap, "The audio has a gap at this position");

/** How much picture after the last copied sound is kept in memory. */
export const silentEnd = { bytes: 32 * 1024 * 1024 };

/** For MKV and MP4 files. Without it, a transport stream is expected. */
export type Copy = {
  source: Conversion;
  audio: Audio;
  /** A recording: a break in the picture is missing footage, not a still. */
  stream: boolean;
};

/** One start of ffmpeg, `seekMs` into the file. */
type Attempt = { seekMs: number; args: string[] };
function plan(m: Metadata, startMs: number, copy: Copy | undefined) {
  if (copy) {
    const { source, audio } = copy;
    return {
      originMs: source.containerStartMs + source.mediaOffsetMs,
      durationMs: Math.round(m.durationMs!),
      // ffmpeg finds the keyframe before the seek point. A lead only helps
      // when the audio there comes later than the picture.
      attempts: [0, 30000].map((lead): Attempt => {
        const seekMs = Math.max(0, startMs - lead);
        return { seekMs, args: conversionArgs(m, source, audio, seekMs) };
      }),
    };
  }
  const clock = m.tsClock;
  if (!clock || !m.durationMs) throw failed();
  const { originMs, leadMs } = clock;
  return {
    originMs,
    durationMs: Math.round(m.durationMs - leadMs),
    attempts: [6000, 30000].map((lead): Attempt => {
      const seekMs = startMs > lead ? startMs + leadMs - lead : 0;
      return { seekMs, args: remuxArgs(m, seekMs) };
    }),
  };
}

export async function remux(
  reply: FastifyReply,
  handle: FileHandle,
  m: Metadata,
  rev: string,
  startMs: number,
  remote: boolean,
  lease?: AbortSignal,
  copy?: Copy,
) {
  const { originMs, durationMs, attempts } = plan(m, startMs, copy);
  const leadMs = m.tsClock?.leadMs ?? 0;
  if (startMs >= durationMs)
    throw new HttpError(400, "invalid_position", "Outside recording");
  const copied = copy?.audio.mode === "copy";
  const budget = copied ? copyBudget : remote ? startupBudget.bytes : undefined;
  // Input seeking may skip to the next GOP. Try a wider lead once for long
  // GOPs and reconnect gaps. Never fall back to scanning a distant prefix.
  for (const { seekMs, args } of attempts) {
    if (lease ? lease.aborted : reply.raw.destroyed) throw failed();
    const retry = seekMs > 0 && args !== attempts.at(-1)!.args;
    const child = spawnFfmpeg(args, handle);
    // ffmpeg calls a cut off file a success, and only says so here.
    let cutOff = false;
    let report = "";
    child.stderr!.on("data", (chunk: Buffer) => {
      report = (report + chunk.toString("latin1")).slice(-2000);
      cutOff ||= /ended prematurely|partial file/.test(report);
    });
    const stdout = child.stdout!;
    let bytes = 0;
    // A suspended yield is downstream backpressure, not a producer stall.
    let waiting = true;
    const { done, kill } = supervise(child, () =>
      waiting ? bytes : Date.now(),
    );
    function* deliver(data: Buffer) {
      waiting = false;
      yield data;
      waiting = true;
    }
    // Observe spawn failures even if the client goes away during startup.
    const finished = done.then(
      (result) => result.code === 0,
      (err) => {
        reply.log.error({ err }, "Browser remux process failed");
        return false;
      },
    );
    const cancel = () => {
      if (child.exitCode === null && child.signalCode === null) kill();
      stdout.destroy();
    };
    if (lease) lease.addEventListener("abort", cancel);
    else reply.raw.once("close", cancel);
    let overBudget = false;
    function checkBudget() {
      if (
        !budget ||
        !child.pid ||
        child.exitCode !== null ||
        child.signalCode !== null
      )
        return;
      const over = readsOver(child.pid, budget, (error) =>
        reply.log.error({ error }, "Cannot measure remux reads"),
      );
      if (!over) return;
      overBudget = true;
      cancel();
    }
    const meter = budget ? setInterval(checkBudget, 20) : undefined;
    const startup = setTimeout(cancel, 30000);
    const headers: Record<string, string> = {};
    async function* output() {
      let timeline: Timeline | undefined;
      let sound: Sound | undefined;
      /** What follows the last sound so far, while more may come. */
      let held: Buffer[] | undefined;
      let heldBytes = 0;
      function* send(data: Buffer) {
        if (!held) return yield* deliver(data);
        heldBytes += data.length;
        // Too much to keep. Converted audio needs no waiting.
        if (heldBytes > silentEnd.bytes) throw hole();
        held.push(data);
      }
      function* release() {
        const waiting = held ?? [];
        held = undefined;
        heldBytes = 0;
        for (const data of waiting) yield* deliver(data);
      }
      let codec: string | undefined;
      let first = true;
      const prefix: Buffer[] = [];
      let length = 0;
      try {
        for await (const box of boxes(stdout)) {
          bytes += box.data.length;
          if (first && box.type !== "moof") {
            length += box.data.length;
            if (length > 2 * 1024 * 1024 || box.type === "mdat") throw failed();
            prefix.push(box.data);
          }
          if (box.type === "moov") {
            const info = init(box.data);
            codec = info.codec;
            timeline = new Timeline(info.video, originMs);
            if (copy) sound = new Sound(info.audio, originMs);
          }
          if (box.type === "moof") {
            const part = timeline?.fragment(box.data);
            const gaps = !copy || copy.stream ? (part?.gaps ?? []) : [];
            const heard = sound?.fragment(box.data, gaps);
            // Leading pictures may need some from before the keyframe.
            const firstMs = copy ? part?.keyMs : part?.firstMs;
            if (first) {
              if (!part || firstMs === undefined || !codec) throw failed();
              if (!copy && firstMs < Math.max(0, seekMs - leadMs) - 10000)
                throw failed();
              const silent =
                copy && (!heard || heard.firstMs > startMs + tolerance);
              // An edit list can hide the keyframe before zero. A browser would
              // drop it, and every picture up to the next one.
              if (copy && firstMs + originMs < 0) throw unsafe();
              if (firstMs > startMs + tolerance || silent) {
                if (retry) return;
                if (!copy) throw failed();
                throw silent && copied ? hole() : unsafe();
              }
              checkBudget();
              if (overBudget) throw copied ? hole() : failed();
              clearInterval(meter);
              clearTimeout(startup);
              Object.assign(headers, {
                "X-Vokoma-Revision": rev,
                "X-Vokoma-Origin-Ms": String(originMs),
                "X-Vokoma-First-Ms": String(firstMs),
                "X-Vokoma-Duration-Ms": String(durationMs),
                "X-Vokoma-Codecs": codec,
                "X-Vokoma-Completion": "VOKE",
                "X-Accel-Buffering": "no",
                "Content-Type": "video/mp4",
              });
            }
            if (copied) {
              if (heard?.hole) throw hole();
              // Every sound before the last picture was written is in here. If
              // no more comes, the sound just ends early, and the browser plays
              // on without it. So wait, and send this only at the end.
              if (part && sound!.endsBefore(part.lastDecodeMs)) held ??= [];
              else yield* release();
            }
            if (first) {
              first = false;
              yield* send(Buffer.concat(prefix));
              prefix.length = 0;
            }
            if (gaps.length) yield* send(gapBox(gaps));
            // The final picture may cover a long gap in MSE before the
            // following fragment reveals it. Report the actual picture end.
            if (part) {
              const end = Buffer.from("0000freeVOK2" + part.endMs);
              end.writeUInt32BE(end.length);
              yield* send(end);
            }
          }
          if (!first) yield* send(box.data);
        }
        if (first || !(await finished) || (copy && cutOff)) throw failed();
        yield* release();
        // Old clients ignore unknown free boxes. A clean HTTP EOF alone
        // cannot distinguish a proxy cut between boxes from success.
        yield* deliver(Buffer.from("0000000c66726565564f4b45", "hex"));
      } catch (error) {
        if (overBudget) throw copied ? hole() : failed();
        throw error;
      } finally {
        clearInterval(meter);
        clearTimeout(startup);
        if (lease) lease.removeEventListener("abort", cancel);
        else reply.raw.off("close", cancel);
        cancel();
        await finished;
      }
    }
    const stream = output();
    // Validate the first fragment before committing a 200. Only the small
    // initialization boxes may precede it. Fastify consumes the rest on demand.
    const next = await stream.next();
    if (next.done) continue;
    if (lease) return { headers, stream, prefix: next.value };
    reply.headers(headers);
    const body = Readable.from(
      (async function* () {
        try {
          yield next.value;
          yield* stream;
        } finally {
          await stream.return(undefined);
        }
      })(),
      { objectMode: false },
    );
    body.once("close", cancel);
    reply.send(body);
    return;
  }
  throw failed();
}
