import type { Readable } from "node:stream";
import { HttpError } from "../errors.js";

const invalid = () =>
  new HttpError(422, "remux_failed", "Unsupported fragmented recording");

// Only the layout emitted by our pinned MP4 muxer. Keep at most one metadata
// box in memory. mdat payloads can be many MB and pass through in pipe chunks.
export async function* boxes(stream: Readable) {
  let remaining = 0,
    header = Buffer.alloc(8),
    used = 0;
  let metadata: Buffer | undefined;
  let type = "";
  for await (const chunk of stream) {
    let data: Buffer = chunk;
    while (data.length) {
      if (!remaining) {
        const n = Math.min(8 - used, data.length);
        data.copy(header, used, 0, n);
        data = data.subarray(n);
        used += n;
        if (used < 8) break;
        const size = header.readUInt32BE();
        type = header.toString("ascii", 4, 8);
        if (size < 8 || (type !== "mdat" && size > 1024 * 1024))
          throw invalid();
        remaining = size - 8;
        if (type === "mdat") {
          yield { type, data: header };
          header = Buffer.alloc(8);
          used = 0;
          continue;
        }
        metadata = Buffer.alloc(size);
        header.copy(metadata);
      }
      const n = Math.min(remaining, data.length);
      const part = data.subarray(0, n);
      remaining -= n;
      data = data.subarray(n);
      if (metadata) {
        part.copy(metadata, used);
        used += n;
        if (!remaining) {
          yield { type, data: metadata };
          metadata = undefined;
          used = 0;
        }
      } else yield { type, data: part };
    }
  }
  if (remaining || used) throw invalid();
}

function* children(parent: Buffer, start = 8) {
  for (let i = start; i + 8 <= parent.length;) {
    const size = parent.readUInt32BE(i);
    if (size < 8 || size > parent.length - i) throw invalid();
    yield {
      type: parent.toString("ascii", i + 4, i + 8),
      data: parent.subarray(i, i + size),
    };
    i += size;
  }
}

function child(parent: Buffer, type: string, start?: number) {
  for (const box of children(parent, start))
    if (box.type === type) return box.data;
  throw invalid();
}

const hex = (value: number) => value.toString(16);
function hevc(box: Buffer) {
  const profile = box[9]!;
  const compatibility = Array.from(
    box.readUInt32BE(10).toString(2).padStart(32, "0"),
  )
    .reverse()
    .join("");
  const constraints = [...box.subarray(14, 20)];
  while (constraints.at(-1) === 0) constraints.pop();
  return [
    "hvc1",
    ["", "A", "B", "C"][profile >> 6]! + (profile & 31),
    hex(parseInt(compatibility, 2)),
    (profile & 32 ? "H" : "L") + box[20],
    ...constraints.map(hex),
  ].join(".");
}
function av1(box: Buffer) {
  const flags = box[10]!;
  return [
    "av01",
    box[9]! >> 5,
    String(box[9]! & 31).padStart(2, "0") + (flags & 128 ? "H" : "M"),
    flags & 64 ? (flags & 32 ? "12" : "10") : "08",
  ].join(".");
}

/** The track's codec for MediaSource, from its sample description. */
function codecOf(track: Buffer) {
  const table = child(child(child(track, "mdia"), "minf"), "stbl");
  const entry = children(child(table, "stsd"), 16).next().value;
  // Fixed fields come before the boxes, more of them for a picture.
  if (entry?.type === "avc1") {
    const avc = child(entry.data, "avcC", 86);
    if (avc[8] === 1) return "avc1." + avc.toString("hex", 9, 12);
  }
  if (entry?.type === "hvc1") return hevc(child(entry.data, "hvcC", 86));
  if (entry?.type === "av01") return av1(child(entry.data, "av1C", 86));
  // Only AAC-LC gets here.
  if (entry?.type === "mp4a") return "mp4a.40.2";
  if (entry?.type === "Opus") return "opus";
  if (entry?.type === "fLaC") return "flac";
  throw invalid();
}

// The movie clock is explicitly set to 90 kHz, and so is that of the picture.
// The first edit delays the track, the second removes the B-frame composition
// lead. Chrome applies both even though the first fragment's raw decode time is
// zero.
function trackOf(track: Buffer) {
  const header = child(child(track, "mdia"), "mdhd");
  const scale = header.readUInt32BE(header[8] === 1 ? 28 : 20) / 1000;
  if (!scale) throw invalid();
  const { delay, trim } = editsOf(track);
  /** Ticks per millisecond, and where the track starts in milliseconds. */
  return { codec: codecOf(track), scale, baseMs: delay / 90 - trim / scale };
}
function editsOf(track: Buffer) {
  const box = Array.from(children(track)).find((b) => b.type === "edts");
  // Sound that ended before the start has no samples, and no edits.
  if (!box) return { delay: 0, trim: 0 };
  const edits = child(box.data, "elst");
  const wide = edits[8] === 1;
  const time = (i: number) =>
    wide ? Number(edits.readBigInt64BE(i)) : edits.readInt32BE(i);
  const count = edits.readUInt32BE(12);
  if (count !== 1 && count !== 2) throw invalid();
  const delay =
    count === 2
      ? wide
        ? Number(edits.readBigUInt64BE(16))
        : edits.readUInt32BE(16)
      : 0;
  const trim = time(16 + (count - 1) * (wide ? 20 : 12) + (wide ? 8 : 4));
  if (delay < 0 || trim < 0) throw invalid();
  return { delay, trim };
}

/** The picture and the sound, in the order in which they were mapped. */
export function init(data: Buffer) {
  const [video, audio, ...more] = Array.from(children(data))
    .filter((box) => box.type === "trak")
    .map((box) => trackOf(box.data));
  if (!video || !audio || more.length || video.scale !== 90) throw invalid();
  return { video, audio, codec: `${video.codec}, ${audio.codec}` };
}

type Track = ReturnType<typeof trackOf>;

/** The samples of a track in a fragment, in decoding order. */
function samples(moof: Buffer, id: number, { scale, baseMs }: Track) {
  for (const { type, data: traf } of children(moof)) {
    if (type !== "traf") continue;
    const header = child(traf, "tfhd");
    if (header.readUInt32BE(12) !== id) continue;
    const tfdt = child(traf, "tfdt");
    let decode =
      tfdt[8] === 1 ? Number(tfdt.readBigUInt64BE(12)) : tfdt.readUInt32BE(12);
    const flags = header.readUInt32BE(8);
    if (!(flags & 8) || flags & 3) throw invalid();
    const fallback = header.readUInt32BE(16);
    const run = child(traf, "trun"),
      fields = run.readUInt32BE(8);
    const count = run.readUInt32BE(12);
    if (!count || count > 30000) throw invalid();
    let pos = 16 + (fields & 1 ? 4 : 0) + (fields & 4 ? 4 : 0);
    const result: { decodeMs: number; ms: number; durationMs: number }[] = [];
    for (let i = 0; i < count; i++) {
      const duration = fields & 256 ? run.readUInt32BE(pos) : fallback;
      if (fields & 256) pos += 4;
      if (fields & 512) pos += 4;
      if (fields & 1024) pos += 4;
      const composition =
        fields & 2048
          ? run[8]
            ? run.readInt32BE(pos)
            : run.readUInt32BE(pos)
          : 0;
      if (fields & 2048) pos += 4;
      result.push({
        decodeMs: baseMs + decode / scale,
        ms: baseMs + (decode + composition) / scale,
        durationMs: duration / scale,
      });
      decode += duration;
    }
    return { samples: result, fallbackMs: fallback / scale };
  }
}

const median = (values: number[]) =>
  values.sort((a, b) => a - b)[Math.floor(values.length / 2)];

// A gap can be encoded as a single extended sample duration, so MSE reports
// it as buffered. Reconstruct presentation order before locating missing time.
// With B frames the extended decode duration can belong to a *later* picture.
export class Timeline {
  private next: number | undefined;
  constructor(
    private track: Track,
    private originMs: number,
  ) {}
  fragment(moof: Buffer) {
    const run = samples(moof, 1, this.track);
    if (!run) return; // audio-only fragment
    const times = run.samples.map((s) => s.ms - this.originMs);
    const keyMs = times[0]!;
    times.sort((a, b) => a - b);
    const steps = times
      .slice(1)
      .map((t, i) => t - times[i]!)
      .filter((n) => n > 0 && n < 1000);
    const cadence = median(steps) ?? Math.min(run.fallbackMs, 100);
    const gaps = [];
    for (const t of times) {
      if (this.next !== undefined && t - this.next >= 1000)
        gaps.push({ startMs: Math.round(this.next), endMs: Math.round(t) });
      this.next = t + cadence;
    }
    return {
      /** The first picture that can be decoded, and the first in time. */
      keyMs: Math.round(keyMs),
      firstMs: Math.round(times[0]!),
      endMs: Math.round(this.next!),
      lastDecodeMs: run.samples.at(-1)!.decodeMs - this.originMs,
      gaps,
    };
  }
}

type Span = { startMs: number; endMs: number };

/** How much sound may be missing, in milliseconds. */
const allowedSilence = 100;

/**
 * Finds places without sound under the picture. A browser stops there, although
 * it has the picture. Like a gap in the picture, one can be hidden in a single
 * extended sample duration.
 */
export class Sound {
  private next: number | undefined;
  private typical: number | undefined;
  constructor(
    private track: Track,
    private originMs: number,
  ) {}

  /** Null if this fragment has no sound. */
  fragment(moof: Buffer, pictureGaps: Span[]) {
    const run = samples(moof, 2, this.track);
    if (!run) return null;
    // The last sample can be extended up to the next fragment.
    this.typical = median(run.samples.map((s) => s.durationMs)) ?? this.typical;
    let hole = false;
    for (const s of run.samples) {
      const at = s.ms - this.originMs;
      if (this.next !== undefined && this.lacks(this.next, at, pictureGaps))
        hole = true;
      this.next = at + Math.min(s.durationMs, this.typical!);
    }
    return { firstMs: run.samples[0]!.ms - this.originMs, hole };
  }

  /** Whether the sound so far ends before `untilMs`. */
  endsBefore(untilMs: number) {
    return this.next === undefined || this.lacks(this.next, untilMs, []);
  }

  private lacks(startMs: number, endMs: number, pictureGaps: Span[]) {
    let missing = endMs - startMs;
    for (const gap of pictureGaps)
      missing -= Math.max(
        0,
        Math.min(endMs, gap.endMs) - Math.max(startMs, gap.startMs),
      );
    return missing > allowedSilence;
  }
}

export function gapBox(gaps: { startMs: number; endMs: number }[]) {
  const data = Buffer.from("0000freeVOK1" + JSON.stringify(gaps));
  data.writeUInt32BE(data.length);
  return data;
}
