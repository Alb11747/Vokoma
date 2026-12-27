import { spawn } from "node:child_process";
import type { FileHandle } from "node:fs/promises";

export function recording(name: string) {
  const match =
    /^\[(\d{4}-\d\d-\d\dT\d\d)-(\d\d)-(\d\d\.\d{3}Z)\] ([a-zA-Z0-9_]{1,25}) - /.exec(
      name,
    );
  if (!match) return;
  const iso = match[1] + ":" + match[2] + ":" + match[3];
  const start = Date.parse(iso);
  if (Number.isFinite(start) && new Date(start).toISOString() === iso)
    return { channel: match[4]!.toLowerCase(), start };
}

export type Point = { at: number; offset: number; end?: number };
type Sample = Point & { byte: number };
const packet = 188;
const windowBytes = packet * 24000;

// Reassemble ID3 PES payloads across TS packet boundaries. Twitch can use a
// private stream, so identify the tag in the payload, independent of PID.
function samples(
  data: Buffer,
  base: number,
  start: number,
  duration: number,
  holes: Map<number, number>,
) {
  // Compare video timestamps only within a contiguous read. A seek itself
  // must never be mistaken for a missing stretch of video.
  let videoPid: number | undefined;
  const video: number[] = [];
  function position(pts: number) {
    const wrap = 2 ** 33 / 90;
    let at = pts / 90 - start;
    if (at < -wrap / 2) at += wrap;
    if (at > wrap / 2 && at > duration + 5000) at -= wrap;
    return Math.round(at);
  }
  const found: Sample[] = [];
  const pending = new Map<
    number,
    { pts: number; byte: number; body: Buffer }
  >();
  for (let i = 0; i + packet <= data.length; i += packet) {
    if (data[i] !== 0x47) continue;
    const pid = data.readUInt16BE(i + 1) & 0x1fff;
    const flags = data[i + 3]!;
    if (!(flags & 16)) continue;
    const pos = i + 4 + (flags & 32 ? 1 + data[i + 4]! : 0);
    if (pos >= i + packet) continue;
    let payload = data.subarray(pos, i + packet);
    if (data[i + 1]! & 64) {
      pending.delete(pid);
      if (
        payload.length < 14 ||
        payload.readUIntBE(0, 3) !== 1 ||
        !(payload[7]! & 128)
      )
        continue;
      const pts =
        (payload[9]! & 14) * 2 ** 29 +
        (payload.readUInt16BE(10) >> 1) * 32768 +
        (payload.readUInt16BE(12) >> 1);
      if ((payload[3]! & 0xf0) === 0xe0) {
        videoPid ??= pid;
        if (pid === videoPid) video.push(position(pts));
        continue;
      }
      payload = payload.subarray(9 + payload[8]!);
      // A metadata access unit can precede ID3 with a five-byte header.
      if (![0, 5].includes(payload.indexOf("ID3"))) continue;
      pending.set(pid, { pts, byte: base + i, body: Buffer.alloc(0) });
    }
    const tag = pending.get(pid);
    if (!tag) continue;
    tag.body = Buffer.concat([tag.body, payload]);
    const match = /"ingest_r"\s*:\s*"?(\d{13})(?!\d)/.exec(tag.body.toString());
    if (match || tag.body.length > 8192) pending.delete(pid);
    if (!match) continue;
    const at = position(tag.pts);
    if (at >= -5000 && at < duration + 5000)
      found.push({ at, byte: tag.byte, offset: Number(match[1]) - at });
  }
  video.sort((a, b) => a - b);
  for (let i = 1; i < video.length; i++) {
    const prev = video[i - 1]!,
      next = video[i]!;
    if (next - prev > 2000) {
      const frame = i > 1 ? prev - video[i - 2]! : 1;
      holes.set(next, prev + Math.max(1, Math.min(frame, 200)));
    }
  }
  return found;
}

// Use the same origin as playback and the duration probe, including audio lead-in.
async function startMs(handle: FileHandle) {
  const child = spawn(
    "ffprobe",
    [
      "-v",
      "error",
      "-f",
      "mpegts",
      "-protocol_whitelist",
      "file,pipe",
      "-show_entries",
      "format=start_time",
      "-of",
      "csv=p=0",
      "/proc/self/fd/3",
    ],
    { stdio: ["ignore", "pipe", "ignore", handle.fd], timeout: 30000 },
  );
  let value = "";
  child.stdout!.on("data", (chunk) => (value += chunk));
  const code = await new Promise((resolve) =>
    child.on("error", resolve).on("close", resolve),
  );
  if (code !== 0 || !value.trim() || !Number.isFinite(Number(value)))
    throw new Error("Missing transport stream origin");
  return Number(value) * 1000;
}

export async function timeline(
  handle: FileHandle,
  size: number,
  duration: number,
): Promise<Point[]> {
  const origin = await startMs(handle);
  const holes = new Map<number, number>();
  const read = async (byte: number) => {
    const base = Math.max(
      0,
      Math.floor(Math.min(size - windowBytes, byte) / packet) * packet,
    );
    const buffer = Buffer.allocUnsafe(Math.min(size, windowBytes));
    const { bytesRead } = await handle.read(buffer, 0, buffer.length, base);
    return samples(
      buffer.subarray(0, bytesRead),
      base,
      origin,
      duration,
      holes,
    );
  };
  // Metadata can be absent at a cut or in the tail of an interrupted recording.
  async function nearby(byte: number, direction: number) {
    for (let i = 0; i < 3; i++) {
      const group = await read(byte);
      if (group.length) return group;
      byte += direction * windowBytes;
      if (byte < 0 || byte >= size) break;
    }
    return [];
  }
  const first = await nearby(0, 1);
  const all = [...first];
  // Seek by byte, measure by PTS. A variable bit rate changes the number
  // of reads, never the position assigned to a message.
  async function between(a: Sample, b: Sample) {
    if (
      b.at - a.at <= 3000 ||
      (b.at - a.at <= 180000 && Math.abs(b.offset - a.offset) <= 2000)
    )
      return;
    const middle = (a.byte + b.byte) / 2;
    const group = (await nearby(middle - windowBytes / 2, 1)).filter(
      (p) => p.byte > a.byte && p.byte < b.byte,
    );
    if (!group.length) return;
    all.push(...group);
    await between(a, group[0]!);
    await between(group.at(-1)!, b);
  }
  if (size > windowBytes) {
    const last = await nearby(size - windowBytes, -1);
    all.push(...last);
    if (first.length && last.length) await between(first.at(-1)!, last[0]!);
  }
  const points: Point[] = [];
  for (const { at, offset } of all.sort((a, b) => a.at - b.at)) {
    const previous = points.at(-1);
    if (!previous || Math.abs(previous.offset - offset) > 2000)
      points.push({ at: previous ? Math.max(0, at) : 0, offset });
  }
  for (const [at, end] of [...holes].sort(([a], [b]) => a - b)) {
    if (at >= duration || end <= 0) continue;
    const current = points.findLast((p) => p.at <= end);
    if (!current) continue;
    current.end = end;
    if (!points.some((p) => p.at === at))
      points.push({ at, offset: current.offset });
    points.sort((a, b) => a.at - b.at);
  }
  return points;
}
