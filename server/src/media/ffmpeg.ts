import { spawn, type ChildProcess } from "node:child_process";
import { readFileSync } from "node:fs";
import type { FileHandle } from "node:fs/promises";
import type { Config } from "../config.js";

export type Encoder = {
  /** Must be accessible; null for software. */
  device: string | null;
  /** Arguments that open the device. */
  init: string[];
  /** How the picture is decoded. */
  input: string[];
  output: string[];
};

/**
 * HEVC on Intel's graphics chip at a fixed quality, measured on real
 * recordings (docs/ARCHITECTURE.md, section 8).
 *
 * Never add `-low_power 1`: without the HuC firmware the driver then hangs and
 * resets the graphics chip, for every program that uses it.
 */
export function intelEncoder({ device, quality }: Config["copies"]): Encoder {
  const init = [
    ...["-init_hw_device", `vaapi=card:${device}`],
    ...["-init_hw_device", "qsv=chip@card"],
  ];
  const input = [
    ...["-hwaccel", "qsv", "-hwaccel_device", "chip"],
    ...["-hwaccel_output_format", "qsv", "-c:v", "h264_qsv"],
  ];
  const output = [
    ...["-c:v", "hevc_qsv", "-preset", "veryfast"],
    ...["-bf", "7", "-b_strategy", "1", "-g", "120"],
    ...["-global_quality", String(quality)],
  ];
  return { device, init, input, output };
}

/** How long to wait, in milliseconds. Changed only by tests. */
export const patience = {
  /** For the encoder to prove that it works. */
  trial: 20_000,
  /** For the next picture. */
  stalled: 10 * 60_000,
  /** For ffmpeg to end after it was killed. */
  killed: 10_000,
};

/** Arguments that copy file descriptor 3 to `target`, at most `limit` bytes. */
export const copyArguments = (
  encoder: Encoder,
  videoIndex: number,
  target: string,
  limit: number,
) => [
  ...["-hide_banner", "-nostdin", "-y"],
  // Reports the numbers of pictures at the end, which `pictures` reads.
  ...["-loglevel", "verbose", "-nostats", "-progress", "pipe:1"],
  // Keep the time line of the original. By default ffmpeg removes breaks in the
  // time stamps, and everything after one would be at another place.
  ...["-copyts", "-start_at_zero"],
  ...encoder.init,
  ...encoder.input,
  ...["-format_whitelist", "matroska,webm,mov,avi,mpegts"],
  ...["-protocol_whitelist", "file,pipe", "-i", "/proc/self/fd/3"],
  // The sound must be in the same run: with the picture alone, time would
  // start at the first picture instead of the start of the file.
  ...["-map", `0:${videoIndex}`, "-map", "0:a?", "-c:a", "copy"],
  // Exact times of the pictures, not rounded to the frame rate. Newer versions
  // of ffmpeg than the one pinned in the Dockerfile want `demux` for `-1`.
  ...["-fps_mode", "passthrough", "-enc_time_base", "-1"],
  ...encoder.output,
  // A copy larger than its original is no use, and must not fill the disk. One
  // that was cut off has the wrong end, so it does not pass the check.
  ...["-fs", String(limit), "-f", "matroska", target],
];

/**
 * Starts ffmpeg at the lowest priority. If this process dies, however hard, the
 * kernel ends ffmpeg too, so that a second one can never run beside it. `nice`
 * and `setpriv` replace themselves by the next program, so signals reach ffmpeg.
 */
export const spawnFfmpeg = (
  args: string[],
  source?: FileHandle,
  /** Let every other program read from the disk first. */
  idle = false,
) =>
  spawn(
    "nice",
    [
      ...["-n", "19"],
      ...(idle ? ["ionice", "-t", "-c", "3"] : []),
      ...["setpriv", "--pdeathsig", "KILL", "ffmpeg", ...args],
    ],
    { stdio: ["ignore", "pipe", "pipe", source?.fd ?? "ignore"] },
  );

/** Everything the process has read so far, to see that it still works. */
export function bytesRead(pid: number | undefined): string | null {
  try {
    return /rchar: (\d+)/.exec(readFileSync(`/proc/${pid}/io`, "utf8"))![1]!;
  } catch {
    return null; // It has just ended.
  }
}

/** A process that hangs in a driver or on a dead disk. */
export class Unkillable extends Error {}
/**
 * Ends ffmpeg when it hangs, or a dead disk or graphics chip would block a
 * queue forever. `sign` returns something that changes while it works.
 */
export function supervise(child: ChildProcess, sign: () => unknown) {
  let grace: NodeJS.Timeout | undefined;
  let give: (error: Error) => void;
  let last = sign();
  let moved = Date.now();
  let stuck = false;
  const kill = () => {
    child.kill("SIGKILL");
    grace ??= setTimeout(
      () => give(new Unkillable("ffmpeg cannot be ended")),
      patience.killed,
    );
  };
  const watch = setInterval(() => {
    const now = sign();
    if (now !== last) {
      last = now;
      moved = Date.now();
    }
    if (stuck || Date.now() - moved < patience.stalled) return;
    stuck = true;
    kill();
  }, patience.stalled / 10);
  /** Fails with [Unkillable] if the process does not even end when killed. */
  const done = new Promise<{ code: number | null; stuck: boolean }>(
    (resolve, reject) => {
      give = reject;
      child.on("error", reject);
      child.on("close", (code) => resolve({ code, stuck }));
    },
  ).finally(() => {
    clearInterval(watch);
    clearTimeout(grace);
  });
  return { kill, done };
}

/** Whether this encoder works here, tried on a few generated pictures. */
export async function works(encoder: Encoder): Promise<string | null> {
  const child = spawnFfmpeg([
    ...["-hide_banner", "-nostdin", "-loglevel", "error"],
    ...encoder.init,
    ...["-f", "lavfi", "-i", "color=size=640x360:rate=30:duration=0.2"],
    ...["-vf", "format=nv12", ...encoder.output, "-f", "null", "-"],
  ]);
  let timer: NodeJS.Timeout | undefined;
  let text = "";
  child.stdout!.resume();
  child.stderr!.on("data", (chunk) => (text += chunk));
  return new Promise<string | null>((resolve) => {
    // A process that hangs in the driver of the chip cannot be killed, and the
    // server must start without it.
    timer = setTimeout(() => {
      child.kill("SIGKILL");
      resolve("The encoder did not answer");
    }, patience.trial);
    child.on("error", (error) => resolve(error.message));
    child.on("close", (code) =>
      resolve(code === 0 ? null : text.slice(-2000) || `Exit code ${code}`),
    );
  }).finally(() => clearTimeout(timer));
}

/**
 * What ffmpeg logs for every packet whose time is before that of the last one.
 * Matroska cannot store that, so a part of the recording is squeezed into
 * nothing, while the number of pictures and both ends stay right.
 */
export const squeezed = /Non-monoton(ic|ous) DTS/;
/**
 * About 3 s of picture and sound at 60 fps. Good copies are not at 0, because
 * pictures at a damaged place can share a time: two real recordings with breaks
 * had 28 and 55.
 */
const allowedSqueezed = 300;

/** Pictures in the original and in the copy, from ffmpeg's closing report. */
export function pictures(log: string) {
  const read = /Input stream #0:\d+ \(video\): (\d+) packets read/.exec(log);
  const written = /Output stream #0:0 \(video\): (\d+) frames encoded/.exec(
    log,
  );
  return read && written
    ? { original: Number(read[1]), copy: Number(written[1]) }
    : null;
}

export type Edges = {
  /** Where the time line begins, in the file's own time stamps. */
  origin: number;
  first: number;
  last: number;
};
/** First and last picture, in seconds. */
export async function edges(
  source: FileHandle,
  videoIndex: number,
): Promise<Edges> {
  const read = async (interval: string) => {
    const child = spawn(
      "ffprobe",
      [
        ...["-v", "error", "-of", "json"],
        ...["-format_whitelist", "matroska,webm,mov,avi,mpegts"],
        ...["-protocol_whitelist", "file,pipe"],
        ...["-select_streams", String(videoIndex)],
        ...["-read_intervals", interval],
        ...["-show_entries", "packet=pts_time:format=start_time,duration"],
        "/proc/self/fd/3",
      ],
      { stdio: ["ignore", "pipe", "ignore", source.fd] },
    );
    const timer = setTimeout(() => child.kill("SIGKILL"), 60_000);
    let text = "";
    child.stdout!.on("data", (chunk) => (text += chunk));
    const code = await new Promise((resolve) => {
      child.on("error", resolve);
      child.on("close", resolve);
    });
    clearTimeout(timer);
    if (code !== 0) throw new Error("ffprobe could not read the pictures");
    const { packets = [], format } = JSON.parse(text) as {
      packets?: { pts_time?: string }[];
      format: { start_time?: string; duration?: string };
    };
    return {
      times: packets.map((p) => Number(p.pts_time)).filter(Number.isFinite),
      origin: Number(format.start_time ?? 0),
      duration: Number(format.duration),
    };
  };
  // Pictures are stored in decoding order, so the first is among the first few.
  const start = await read("%+#30");
  // Usually the last seconds are enough. Sound can go on after the picture.
  for (const window of [20, 600]) {
    const from = Math.max(0, start.duration - window) + start.origin;
    // With no limit, ffprobe 8.0 returned nothing or everything, depending on
    // unrelated options. This one is never reached.
    const end = await read(`${from}%+#1000000`);
    if (start.times.length && end.times.length)
      return {
        origin: start.origin,
        first: Math.min(...start.times),
        last: end.times.reduce((a, b) => Math.max(a, b)),
      };
  }
  throw new Error("No pictures found at the start or the end");
}

const allowedDifference = 0.5;
/** Why a finished copy cannot stand in for its original, or null if it can. */
export function difference(
  original: Edges,
  copy: Edges,
  counted: ReturnType<typeof pictures>,
  /** Lines that match `squeezed`. */
  backward: number,
): string | null {
  if (backward > allowedSqueezed)
    return `The time stamps jump back; ${backward} packets lost their place`;
  if (!counted) return "ffmpeg did not report the number of pictures";
  // Damaged places in a recording hold packets that give no picture.
  const allowed = 60 + counted.original / 1000;
  if (counted.original - counted.copy > allowed)
    return `${counted.copy} of ${counted.original} pictures are left`;
  const start = copy.first - copy.origin - (original.first - original.origin);
  if (!(Math.abs(start) < allowedDifference))
    return `The first picture is ${start.toFixed(3)} s off`;
  const end = copy.last - copy.first - (original.last - original.first);
  if (!(Math.abs(end) < allowedDifference))
    return `The last picture is ${end.toFixed(3)} s off`;
  return null;
}

/** Preview images are stored in JPEG sheets of this many. */
export const sheet = { width: 320, height: 180, columns: 5, rows: 5 };
/** 69 hours of a stream. Only broken time stamps lead beyond it. */
const maxSheets = 1000;

/**
 * What the decoder may leave out. Recordings and AV1 have regular keyframes,
 * which are enough. Other H.264 and HEVC often has open groups of pictures, and
 * from their keyframes alone ffmpeg gets the order wrong and loses some. There
 * only pictures are left out that no others need, which costs about the same,
 * because such files are mostly made of them.
 */
export const neededPictures = (codec: string, stream: boolean) =>
  !stream && ["h264", "hevc"].includes(codec) ? "bidir" : "nokey";

/**
 * Arguments that read file descriptor 3 once and write preview images to
 * `target`, one every `interval` seconds, and the loudness of the audio tracks
 * to the log. One pass costs less than a seek for every image, and measuring
 * the loudness has to read the whole file anyway (docs/milestones/PHONE.md).
 */
export const previewArguments = (
  videoIndex: number | null,
  /** `nokey` or `bidir`, see `neededPictures`. */
  skip: string,
  audioIndexes: number[],
  interval: number,
  target: string,
  stream = false,
) => [
  ...["-hide_banner", "-nostdin", "-y", "-loglevel", "verbose", "-nostats"],
  // The time line of the app and of smaller copies; see `copyArguments`.
  ...["-copyts", "-start_at_zero"],
  // A recording that changes its picture size must not start the filters
  // again, which would count the images from 0.
  ...(videoIndex === null
    ? []
    : ["-skip_frame:v", skip, "-reinit_filter:v", "0"]),
  ...["-threads", "1"],
  ...["-format_whitelist", "matroska,webm,mov,avi,mpegts"],
  ...["-protocol_whitelist", "file,pipe", "-i", "/proc/self/fd/3"],
  ...(videoIndex === null
    ? []
    : [
        ...["-map", `0:${videoIndex}`, "-vf"],
        // Image n is the last picture before the middle of its interval. A
        // break in the time stamps repeats the image before it. Every picture
        // is stretched to one size; the app knows the real shape.
        [
          `fps=1/${interval}:start_time=0:eof_action=pass`,
          `scale=${sheet.width}:${sheet.height}`,
          `tile=${sheet.columns}x${sheet.rows}`,
        ].join(","),
        ...["-frames:v", String(maxSheets), "-fps_mode", "passthrough"],
        ...["-c:v", "mjpeg", "-q:v", "8", "-f", "image2pipe", target],
      ]),
  ...audioIndexes.flatMap((index, n) => [
    ...["-map", `0:${index}`, "-af"],
    // Require sustained quiet on all channels before suggesting a speedup.
    // FFmpeg 8.0 logs silence from an unnamed private context. Label the
    // start on its audio frame too. At EOF there is no frame for the end.
    (stream
      ? `silencedetect@track${n}=noise=-45dB:duration=3,` +
        `ametadata@track${n}=mode=print:key=lavfi.silence_start,`
      : "") + `ebur128@track${n}=framelog=quiet`,
    ...["-f", "null", "-"],
  ]),
];

/** Decoded pictures and images made of them, from ffmpeg's log. */
export function imageCount(log: string) {
  // A trial run without pictures is reported first.
  const last = [...log.matchAll(/(\d+) frames in, (\d+) frames out/g)].at(-1);
  return { pictures: Number(last?.[1] ?? 0), images: Number(last?.[2] ?? 0) };
}

/** Integrated loudness of an audio track in LUFS, null for silence. */
export function loudness(log: string, track: number): number | null {
  // A track that changes its format is measured in parts. The loudest one
  // decides, so that no part is made too loud.
  const parts = log.matchAll(
    new RegExp(
      `ebur128@track${track} @[^\\n]*Summary:\\s+Integrated loudness:\\s+I:\\s+(-?[\\d.]+) LUFS`,
      "g",
    ),
  );
  const loudest = Math.max(...[...parts].map((part) => Number(part[1])));
  return loudest > -60 ? loudest : null;
}

/** Where each JPEG starts in a file of JPEGs one after the other. */
export function jpegOffsets(data: Buffer): number[] {
  const offsets = data.length ? [0] : [];
  // The end of one image and the start of the next. JPEG data cannot contain it.
  const border = Buffer.from([0xff, 0xd9, 0xff, 0xd8]);
  for (let at = 0; (at = data.indexOf(border, at)) >= 0; at += 2)
    offsets.push(at + 2);
  return offsets;
}
