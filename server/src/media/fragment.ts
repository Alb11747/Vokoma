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

function child(parent: Buffer, type: string) {
  for (let i = 8; i + 8 <= parent.length;) {
    const size = parent.readUInt32BE(i);
    if (size < 8 || size > parent.length - i) throw invalid();
    if (parent.toString("ascii", i + 4, i + 8) === type)
      return parent.subarray(i, i + size);
    i += size;
  }
  throw invalid();
}

// Movie and video clocks are both explicitly set to 90 kHz. The first edit
// delays the track, the second removes the B-frame composition lead. Chrome
// applies both even though the first fragment's raw decode time is zero.
export function init(data: Buffer) {
  const track = child(data, "trak");
  const edits = child(child(track, "edts"), "elst");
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
  const avc = track.indexOf("avcC");
  if (avc < 0 || track[avc + 4] !== 1 || delay < 0 || trim < 0) throw invalid();
  return {
    base: delay - trim,
    codec: "avc1." + track.toString("hex", avc + 5, avc + 8) + ", mp4a.40.2",
  };
}

// A gap can be encoded as a single extended sample duration, so MSE reports
// it as buffered. Reconstruct presentation order before locating missing time.
// With B frames the extended decode duration can belong to a *later* picture.
export class Timeline {
  private next: number | undefined;
  constructor(
    private base: number,
    private originMs: number,
  ) {}
  fragment(data: Buffer) {
    const traf = child(data, "traf"),
      header = child(traf, "tfhd");
    if (header.readUInt32BE(12) !== 1) return; // audio-only fragment
    const tfdt = child(traf, "tfdt");
    let decode =
      this.base +
      (tfdt[8] === 1
        ? Number(tfdt.readBigUInt64BE(12))
        : tfdt.readUInt32BE(12));
    const flags = header.readUInt32BE(8);
    if (!(flags & 8) || flags & 3) throw invalid();
    const fallback = header.readUInt32BE(16);
    const run = child(traf, "trun"),
      fields = run.readUInt32BE(8);
    const count = run.readUInt32BE(12);
    if (!count || count > 30000) throw invalid();
    let pos = 16 + (fields & 1 ? 4 : 0) + (fields & 4 ? 4 : 0);
    const times: number[] = [];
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
      times.push((decode + composition) / 90 - this.originMs);
      decode += duration;
    }
    times.sort((a, b) => a - b);
    const steps = times
      .slice(1)
      .map((t, i) => t - times[i]!)
      .filter((n) => n > 0 && n < 1000)
      .sort((a, b) => a - b);
    const cadence =
      steps[Math.floor(steps.length / 2)] ?? Math.min(fallback / 90, 100);
    const gaps = [];
    for (const t of times) {
      if (this.next !== undefined && t - this.next >= 1000)
        gaps.push({ startMs: Math.round(this.next), endMs: Math.round(t) });
      this.next = t + cadence;
    }
    return {
      firstMs: Math.round(times[0]!),
      endMs: Math.round(this.next!),
      gaps,
    };
  }
}

export function gapBox(gaps: { startMs: number; endMs: number }[]) {
  const data = Buffer.from("0000freeVOK1" + JSON.stringify(gaps));
  data.writeUInt32BE(data.length);
  return data;
}
