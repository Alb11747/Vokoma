import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import type { FileHandle } from "node:fs/promises";
import { Readable } from "node:stream";
import type { FastifyReply } from "fastify";
import { HttpError } from "../errors.js";
import type { Metadata } from "../schemas.js";
import { spawnFfmpeg, supervise } from "./ffmpeg.js";
import { boxes, gapBox, init, Timeline } from "./fragment.js";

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

const failed = () =>
  new HttpError(422, "remux_failed", "Cannot start playback at this position");

export async function remux(
  reply: FastifyReply,
  handle: FileHandle,
  m: Metadata,
  rev: string,
  startMs: number,
  remote: boolean,
  lease?: AbortSignal,
) {
  const clock = m.tsClock;
  if (!clock || !m.durationMs) throw failed();
  const { originMs, leadMs } = clock;
  const durationMs = Math.round(m.durationMs - leadMs);
  if (startMs >= durationMs)
    throw new HttpError(400, "invalid_position", "Outside recording");
  // Input seeking may skip to the next GOP. Try a wider lead once for long
  // GOPs and reconnect gaps. Never fall back to scanning a distant prefix.
  for (const lead of [6000, 30000]) {
    if (lease ? lease.aborted : reply.raw.destroyed) throw failed();
    const seek = startMs > lead ? startMs + leadMs - lead : 0;
    const child = spawnFfmpeg(remuxArgs(m, seek), handle);
    child.stderr!.resume();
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
        !remote ||
        !child.pid ||
        child.exitCode !== null ||
        child.signalCode !== null
      )
        return;
      try {
        const io = readFileSync(`/proc/${child.pid}/io`, "utf8");
        const used = Number(/^rchar: (\d+)/m.exec(io)?.[1]);
        if (used <= startupBudget.bytes) return;
      } catch (error) {
        if ((error as NodeJS.ErrnoException).code === "ENOENT") return; // child exited
        reply.log.error({ error }, "Cannot measure remux reads");
      }
      overBudget = true;
      cancel();
    }
    const meter = remote ? setInterval(checkBudget, 20) : undefined;
    const startup = setTimeout(cancel, 30000);
    const headers: Record<string, string> = {};
    async function* output() {
      let timeline: Timeline | undefined;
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
            timeline = new Timeline(info.base, originMs);
          }
          if (box.type === "moof") {
            const part = timeline?.fragment(box.data);
            if (first) {
              if (
                !part ||
                !codec ||
                part.firstMs < Math.max(0, seek - leadMs) - 10000
              )
                throw failed();
              if (part.firstMs > startMs + 40) {
                if (lead === 6000 && seek) return;
                throw failed();
              }
              checkBudget();
              if (overBudget) throw failed();
              clearInterval(meter);
              clearTimeout(startup);
              Object.assign(headers, {
                "X-Vokoma-Revision": rev,
                "X-Vokoma-Origin-Ms": String(originMs),
                "X-Vokoma-First-Ms": String(part.firstMs),
                "X-Vokoma-Duration-Ms": String(durationMs),
                "X-Vokoma-Codecs": codec,
                "X-Vokoma-Completion": "VOKE",
                "X-Accel-Buffering": "no",
                "Content-Type": "video/mp4",
              });
              first = false;
              yield* deliver(Buffer.concat(prefix));
              prefix.length = 0;
            }
            if (part?.gaps.length) yield* deliver(gapBox(part.gaps));
            // The final picture may cover a long gap in MSE before the
            // following fragment reveals it. Report the actual picture end.
            if (part) {
              const end = Buffer.from("0000freeVOK2" + part.endMs);
              end.writeUInt32BE(end.length);
              yield* deliver(end);
            }
          }
          if (!first) yield* deliver(box.data);
        }
        if (first || !(await finished)) throw failed();
        // Old clients ignore unknown free boxes. A clean HTTP EOF alone
        // cannot distinguish a proxy cut between boxes from success.
        yield* deliver(Buffer.from("0000000c66726565564f4b45", "hex"));
      } catch (error) {
        if (overBudget) throw failed();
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
