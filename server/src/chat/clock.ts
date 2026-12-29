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
    return {
      channel: match[4]!.toLowerCase(),
      start,
      title: name.slice(match[0].length),
    };
}

export type Point = { at: number; offset: number };
type Sample = Point & { byte: number };
const packet = 188;
const windowBytes = packet * 24000;

// Reassemble ID3 PES payloads across TS packet boundaries. Twitch can use a
// private stream, so identify the tag in the payload, independent of PID.
function samples(data: Buffer, base: number, start: number, duration: number) {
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
    if (data[i] !== 0x47) {
      pending.clear();
      // A damaged segment may change the alignment of every following packet.
      do {
        i = data.indexOf(0x47, i + 1);
        if (i < 0 || i + packet >= data.length) return found;
      } while (data[i + packet] !== 0x47);
    }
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
      payload = payload.subarray(9 + payload[8]!);
      // A metadata access unit can precede ID3 with a five-byte header.
      if (![0, 5].includes(payload.indexOf("ID3"))) continue;
      pending.set(pid, { pts, byte: base + i, body: Buffer.alloc(0) });
    }
    const tag = pending.get(pid);
    if (!tag) continue;
    tag.body = Buffer.concat([tag.body, payload]);
    const match = /"transc_r"\s*:\s*"?(\d{13})(?!\d)/.exec(tag.body.toString());
    if (match || tag.body.length > 8192) pending.delete(pid);
    if (!match) continue;
    const at = position(tag.pts);
    if (at >= -5000 && at < duration + 5000)
      found.push({ at, byte: tag.byte, offset: Number(match[1]) - at });
  }
  return found;
}

// Use the same origin as playback and the duration probe, including audio lead-in.
async function startMs(handle: FileHandle, signal?: AbortSignal) {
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
    { stdio: ["ignore", "pipe", "ignore", handle.fd], timeout: 30000, signal },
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
  signal?: AbortSignal,
): Promise<Point[]> {
  signal?.throwIfAborted();
  const origin = await startMs(handle, signal);
  const read = async (byte: number) => {
    signal?.throwIfAborted();
    const base = Math.max(
      0,
      Math.floor(Math.min(size - windowBytes, byte) / packet) * packet,
    );
    const buffer = Buffer.allocUnsafe(Math.min(size, windowBytes));
    const { bytesRead } = await handle.read(buffer, 0, buffer.length, base);
    return samples(buffer.subarray(0, bytesRead), base, origin, duration);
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
    // If a window lacks metadata, sample both halves. Keep searching toward
    // each known endpoint without scanning the whole missing stretch.
    async function seek(
      lo: number,
      hi: number,
      left: boolean,
    ): Promise<Sample[]> {
      let nearest: Sample[] = [];
      while (hi - lo > packet) {
        const middle = (lo + hi) / 2;
        const group = (await read(middle - windowBytes / 2)).filter(
          (p) => p.byte > lo && p.byte < hi,
        );
        if (group.length) {
          nearest = group;
          if (left) lo = middle + windowBytes / 2;
          else hi = middle - windowBytes / 2;
          continue;
        }
        if (left) hi = middle - windowBytes / 2;
        else lo = middle + windowBytes / 2;
      }
      return nearest;
    }
    const middle = (a.byte + b.byte) / 2;
    const group = (await read(middle - windowBytes / 2)).filter(
      (p) => p.byte > a.byte && p.byte < b.byte,
    );
    if (!group.length) {
      const left = await seek(a.byte, middle - windowBytes / 2, true);
      const right = await seek(middle + windowBytes / 2, b.byte, false);
      all.push(...left, ...right);
      if (left.length) await between(a, left[0]!);
      if (right.length) await between(right.at(-1)!, b);
      return;
    }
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
  return points;
}
