import { execFileSync } from "node:child_process";
import {
  existsSync,
  rmSync,
  statSync,
  truncateSync,
  writeFileSync,
} from "node:fs";
import path from "node:path";

// Generated files for browser conversion. The browser gate uses them too
// (conversion-browser.ts).
//
// The picture counts its frames in 16 cells at the top, black for 0 and white
// for 1, lowest bit first. The rest is light for the first 0.1 s of a second.
// The sound beeps at that time, over a tone that tells the tracks apart.

export const ffmpeg = (...args: string[]) =>
  execFileSync("ffmpeg", ["-nostdin", "-v", "error", "-y", ...args], {
    maxBuffer: 1e8,
  });
export const lavfi = (graph: string) => ["-f", "lavfi", "-i", graph];

export const picture = (
  seconds: number,
  format = "yuv420p",
  size = "320:180",
) =>
  "color=black:size=16x9:rate=24000/1001:duration=" +
  seconds +
  ",geq=lum='if(lt(Y,2),if(mod(floor(N/pow(2,X)),2),235,16)," +
  "if(lt(mod(T,1),0.1),200,40+4*mod(X+Y+N,7)))':cb=128:cr=128," +
  `scale=${size}:flags=neighbor,format=` +
  format;
export const tones = { main: 440, second: 660, commentary: 880 };
export const sound = (tone: number, seconds: number) =>
  `aevalsrc='0.15*sin(2*PI*${tone}*t)+0.5*lt(mod(t,1),0.1)*sin(2*PI*3000*t)'` +
  `:sample_rate=48000:duration=${seconds}`;

/**
 * Groups of 10 s that refer across their keyframes. With pictures that refer to
 * each other in several layers too, Chrome cannot start at some keyframes, also
 * in the file itself (H.264 "mmco: unref short failure", about 1 in 16). See
 * `pyramid.mkv`.
 */
export const h264 = [
  ...["-c:v", "libx264", "-preset", "veryfast", "-threads", "2"],
  ...["-g", "240", "-keyint_min", "240", "-bf", "3"],
  ...["-x264-params", "open-gop=1:scenecut=0:b-pyramid=none"],
];
const copy = ["-c:v", "copy"];
export const encoders: Record<string, string[]> = {
  aac: ["-c:a", "aac"],
  flac: ["-c:a", "flac"],
  opus: ["-c:a", "libopus"],
  mp3: ["-c:a", "libmp3lame"],
  vorbis: ["-c:a", "libvorbis"],
  ac3: ["-c:a", "ac3"],
  eac3: ["-c:a", "eac3"],
  dts: ["-c:a", "dca", "-strict", "-2"],
};
export const track = (
  n: number,
  language: string,
  title: string,
  main = false,
) => [
  ...[`-metadata:s:a:${n}`, `language=${language}`],
  ...[`-metadata:s:a:${n}`, `title=${title}`],
  ...[`-disposition:a:${n}`, main ? "default" : "0"],
];

export type Make = (out: string, use: (name: string) => string) => void;
/** One audio track beside the shared picture. */
const single =
  (codec: string, seconds = 90, filter?: string, ...more: string[]): Make =>
  (out, use) =>
    ffmpeg(
      ...["-i", use("picture.mkv"), ...lavfi(sound(tones.main, seconds))],
      ...["-map", "0:v", "-map", "1:a", ...copy],
      ...(filter ? ["-af", filter] : []),
      ...[...encoders[codec]!, ...more, out],
    );
/**
 * Nothing between these times. Not with `aselect`: it keeps everything in the
 * ffmpeg 8.0.1 of Ubuntu 26.04.
 */
const without = (...breaks: [from: number, to: number][]) => {
  const edges = [0, ...breaks.flat(), 1e6];
  const kept = edges.flatMap((from, i) =>
    i % 2 ? [] : [[from, edges[i + 1]]],
  );
  const names = kept.map((_, i) => `[k${i}]`).join("");
  return [
    // `ainterleave` writes microseconds, but keeps the time base.
    `asettb=1/1000000,asplit=${kept.length}${names.replaceAll("k", "s")}`,
    ...kept.map(([from, to], i) => `[s${i}]atrim=${from}:${to}[k${i}]`),
    `${names}ainterleave=${kept.length}`,
  ].join(";");
};
/** 12 s without sound at 20.5 s, and 30 s at 45.5 s. */
export const holes = without([20.5, 32.5], [45.5, 75.5]);
const remuxed =
  (from: string, ...args: string[]): Make =>
  (out, use) =>
    ffmpeg("-i", use(from), "-map", "0", "-c", "copy", ...args, out);

export const unmoved = ["-avoid_negative_ts", "disabled"];
/** The sound starts 0.25 s below zero. */
const early =
  (codec: string): Make =>
  (out, use) =>
    ffmpeg(
      ...["-i", use("picture.mkv"), "-itsoffset", "-0.25"],
      ...[...lavfi(sound(tones.main, 91)), "-map", "0:v", "-map", "1:a"],
      ...[...copy, ...encoders[codec]!, ...unmoved, out],
    );

const conversionMedia: Record<string, Make> = {
  "picture.mkv": (out) => ffmpeg(...lavfi(picture(90)), ...h264, out),
  // (a) As anime usually is. The clock starts at 5.3 s, the picture 0.2 s later.
  "anime.mkv": tracks(
    "yuv420p10le",
    ...["-c:v", "libx265", "-preset", "ultrafast", "-x265-params"],
    "keyint=240:min-keyint=240:open-gop=1:bframes=3:scenecut=0:pools=2:log-level=error",
  ),
  // The same in H.264, which every browser can decode.
  "tracks.mkv": tracks("yuv420p", ...h264),
  // (b)
  ...Object.fromEntries(
    Object.keys(encoders).map((codec) => [`${codec}.mkv`, single(codec)]),
  ),
  // Chrome cannot start at 60 s.
  "pyramid.mkv": (out) =>
    ffmpeg(
      ...[...lavfi(picture(90)), ...lavfi(sound(tones.main, 90)), ...h264],
      ...["-x264-params", "open-gop=1:scenecut=0", ...encoders.aac!, out],
    ),
  // (c)
  "commentary.mkv": (out, use) =>
    ffmpeg(
      ...["-i", use("picture.mkv")],
      ...lavfi(sound(tones.commentary, 90)),
      ...lavfi(sound(tones.main, 90)),
      ...["-map", "0:v", "-map", "1:a", "-map", "2:a", ...copy],
      ...encoders.aac!,
      ...track(0, "eng", "Commentary", true),
      ...[...track(1, "eng", "Stereo"), out],
    ),
  // (d)
  "mixed.mkv": (out, use) =>
    ffmpeg(
      ...["-i", use("picture.mkv")],
      ...lavfi(sound(tones.second, 90)),
      ...lavfi(sound(tones.main, 90)),
      ...["-map", "0:v", "-map", "1:a", "-map", "2:a", ...copy],
      ...["-c:a:0", "aac", "-c:a:1", "ac3"],
      ...track(0, "jpn", "Stereo", true),
      ...[...track(1, "eng", "Surround"), out],
    ),
  // (e), (e2) and (e3)
  "holes-aac.mkv": single("aac", 90, holes),
  "holes-ac3.mkv": single("ac3", 90, holes),
  // Large enough for the hole to come during playback.
  "holes-rate.mkv": rate(6, 0, 90, holes),
  "late-aac.mkv": single("aac", 90, "atrim=start=1.8"),
  "late-ac3.mkv": single("ac3", 90, "atrim=start=1.8"),
  "short-aac.mkv": single("aac", 70),
  "short-ac3.mkv": single("ac3", 70),
  "end-0.5.mkv": single("aac", 89.5),
  "end-5.mkv": single("aac", 85),
  // Silence for longer than ffmpeg can keep the pictures of.
  "quiet-hole.mkv": quiet("ac3", [20.5, 170.5]),
  "quiet-end.mkv": quiet("aac", [20.5, 1000]),
  // The same with more picture than a browser or ffmpeg may keep.
  "quiet-rate.mkv": rate(25, 0, 90, without([10.5, 75.5])),
  // Quickly made, from one group of pictures with 31 MB.
  "quiet-large.mkv": (out) => {
    const group = out.replace(".mkv", ".group.mkv");
    ffmpeg(...lavfi(picture(10)), ...filled(25), group);
    ffmpeg(
      ...["-stream_loop", "8", "-i", group, ...lavfi(sound(tones.main, 15))],
      ...["-map", "0:v", "-map", "1:a", ...copy, ...encoders.aac!, out],
    );
    rmSync(group);
  },
  // An hour without sound, from pictures that repeat.
  "quiet-hour.mkv": (out, use) =>
    ffmpeg(
      ...["-stream_loop", "39", "-i", use("picture.mkv")],
      ...[...lavfi(sound(tones.main, 10)), "-itsoffset", "3590"],
      ...[...lavfi(sound(tones.main, 10)), "-filter_complex"],
      ...[
        "[1:a]asettb=1/1000000[1];[1][2:a]ainterleave[a]",
        "-map",
        "0:v",
        "-map",
        "[a]",
      ],
      ...[...copy, ...encoders.ac3!, out],
    ),
  // (f) 12 s are missing from an archived recording.
  "archive.mkv": (out) =>
    ffmpeg(
      ...[...lavfi(picture(60)), ...lavfi(sound(tones.main, 60))],
      ...["-vf", "setpts='PTS+12/TB*gte(T,30)'", "-fps_mode", "passthrough"],
      ...["-af", "asetpts='PTS+12/TB*gte(T,30)'"],
      ...["-c:v", "libsvtav1", "-preset", "12", "-g", "120"],
      ...["-svtav1-params", "lp=2", ...encoders.aac!, out],
    ),
  // (g) One picture stays for 3 s.
  "still.mkv": (out) =>
    ffmpeg(
      ...[...lavfi(picture(60)), ...lavfi(sound(tones.main, 60))],
      ...["-vf", "select='not(between(t,35.5,38.5))'"],
      ...["-fps_mode", "passthrough", ...h264, ...encoders.aac!, out],
    ),
  // (h) Filled up with bits that carry nothing.
  "rate.mkv": rate(40),
  "rate-6.mkv": rate(6),
  "rate-10.mkv": rate(10),
  "rate-50.mkv": rate(50),
  "burst.mkv": rate(28, 30, 40),
  // (i)
  "sparse.mkv": (out) =>
    ffmpeg(
      ...[...lavfi(picture(90)), ...lavfi(sound(tones.main, 90))],
      ...[...h264, "-g", "500", "-keyint_min", "500"],
      ...[...encoders.aac!, out],
    ),
  // (j) and (k)
  "vp9.mkv": (out) =>
    ffmpeg(
      ...lavfi(picture(20)),
      ...[tones.main, tones.second].flatMap((tone) => lavfi(sound(tone, 20))),
      ...["-map", "0:v", "-map", "1:a", "-map", "2:a"],
      ...["-c:v", "libvpx-vp9", "-cpu-used", "8", "-deadline", "realtime"],
      ...[...encoders.opus!, ...track(0, "jpn", "", true)],
      ...[...track(1, "eng", ""), out],
    ),
  "high10.mkv": (out) =>
    ffmpeg(
      ...lavfi(picture(20, "yuv420p10le")),
      ...[...lavfi(sound(tones.main, 20)), ...h264, ...encoders.aac!, out],
    ),
  // (l)
  "cut.mkv": (out, use) => {
    remuxed("aac.mkv")(out, use);
    truncateSync(out, Math.floor(statSync(out).size / 2));
  },
  // (m) and (m2)
  "single.mp4": remuxed("aac.mkv"),
  "opus.mp4": remuxed("opus.mkv"),
  "flac.mp4": remuxed("flac.mkv"),
  "mp3.mp4": remuxed("mp3.mkv"),
  "early-aac.mkv": early("aac"),
  "early-opus.mkv": early("opus"),
  // An edit list hides the first 0.25 s, with the keyframe.
  "edited.mp4": remuxed("aac.mkv", ...unmoved, "-output_ts_offset", "-0.25"),
  // For drift
  "long.mkv": (out) =>
    ffmpeg(
      ...[...lavfi(picture(1260)), ...lavfi(sound(tones.main, 1260))],
      ...[...h264, ...encoders.aac!, out],
    ),
};
function tracks(format: string, ...encoder: string[]): Make {
  return (out) =>
    ffmpeg(
      ...["-itsoffset", "0.2", ...lavfi(picture(90, format))],
      ...Object.values(tones).flatMap((tone) => lavfi(sound(tone, 91))),
      ...["-map", "0:v", "-map", "1:a", "-map", "2:a", "-map", "3:a"],
      ...[...encoder, ...encoders.aac!],
      ...track(0, "jpn", "Stereo", true),
      ...track(1, "eng", "Stereo"),
      ...track(2, "eng", "Commentary"),
      ...["-output_ts_offset", "5.3", out],
    );
}
/** 200 s, with one break in the sound. */
function quiet(codec: string, hole: [from: number, to: number]): Make {
  return (out) =>
    ffmpeg(
      ...[...lavfi(picture(200)), ...lavfi(sound(tones.main, 200)), ...h264],
      ...["-af", without(hole), ...encoders[codec]!, out],
    );
}
/** Always that bit rate, or little. */
export function filled(megabits?: number) {
  const bits = `${megabits}M`;
  return [
    ...["-c:v", "libx264", "-preset", "veryfast", "-threads", "2"],
    ...["-g", "240", "-keyint_min", "240", "-bf", "3", "-x264-params"],
    `scenecut=0${megabits ? ":nal-hrd=cbr" : ""}`,
    ...(megabits
      ? ["-b:v", bits, "-minrate", bits, "-maxrate", bits, "-bufsize", bits]
      : ["-b:v", "2M"]),
  ];
}
/** 90 s, with that bit rate between `from` and `to` and little outside. */
function rate(megabits: number, from = 0, to = 90, filter = "anull"): Make {
  const name = (part: string, out: string) => out.replace(".mkv", part);
  const piece = (out: string, start: number, seconds: number, full: boolean) =>
    ffmpeg(
      ...[...lavfi(picture(90)), "-ss", String(start), "-t", String(seconds)],
      ...filled(full ? megabits : undefined),
      ...["-f", "mpegts", out],
    );
  return (out) => {
    const parts = [
      { start: 0, seconds: from, full: false },
      { start: from, seconds: to - from, full: true },
      { start: to, seconds: 90 - to, full: false },
    ].filter((p) => p.seconds > 0);
    for (const [i, p] of parts.entries())
      piece(name(`.${i}.ts`, out), p.start, p.seconds, p.full);
    const list = name(".txt", out);
    writeFileSync(
      list,
      parts.map((p, i) => `file '${name(`.${i}.ts`, out)}'\n`).join(""),
    );
    ffmpeg(
      ...["-f", "concat", "-safe", "0", "-i", list],
      ...[...lavfi(sound(tones.main, 90)), "-map", "0:v", "-map", "1:a"],
      ...[...copy, ...encoders.aac!, "-af", filter, out],
    );
    for (const file of [list, ...parts.map((_, i) => name(`.${i}.ts`, out))])
      rmSync(file);
  };
}

/** Creates the files in `folder` that are not there yet. */
export function generate(
  folder: string,
  names: string[],
  make: Record<string, Make> = conversionMedia,
) {
  const use = (name: string) => {
    const file = path.join(folder, name);
    if (!existsSync(file)) make[name]!(file, use);
    return file;
  };
  return names.map(use);
}
