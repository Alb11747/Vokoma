import { HttpError } from "../errors.js";
import type { Metadata } from "../schemas.js";

// Browser playback of Matroska and MP4 files that a browser cannot open as they
// are: the picture is copied and one audio track is copied or converted
// (server/README.md, "Browser playback of MKV and MP4 files").

/** What a stream looks like in ffprobe's report. */
type Stream = {
  index: number;
  codec_type: string;
  codec_name: string;
  profile?: string;
  level?: number;
  pix_fmt?: string;
  start_time?: string;
};

const ms = (seconds: string | undefined) => {
  const value = Math.round(Number(seconds) * 1e6) / 1e3;
  return Number.isFinite(value) ? value : null;
};

const h264: Record<string, string> = {
  "Constrained Baseline": "42e0",
  Baseline: "4200",
  Main: "4d40",
  High: "6400",
};
/**
 * The codec as a browser wants to be asked about it. Only an estimate, from the
 * profile and the level: the transfer names the exact one. Null if copying it
 * is not supported.
 */
function videoCodec({ codec_name, profile = "", level = -1, pix_fmt }: Stream) {
  const eight = pix_fmt === "yuv420p" || pix_fmt === "yuvj420p";
  const ten = pix_fmt === "yuv420p10le";
  if (level < 0) return null;
  if (codec_name === "h264" && h264[profile] && eight)
    return `avc1.${h264[profile]}${level.toString(16).padStart(2, "0")}`;
  if (codec_name === "hevc" && profile === "Main" && eight)
    return `hvc1.1.6.L${level}.90`;
  if (codec_name === "hevc" && profile === "Main 10" && ten)
    return `hvc1.2.4.L${level}.90`;
  if (codec_name === "av1" && profile === "Main" && (eight || ten))
    return `av01.0.${String(level).padStart(2, "0")}M.${ten ? "10" : "08"}`;
  return null;
}

function audioCodec({ codec_name, profile }: Stream) {
  if (codec_name === "aac") return profile === "LC" ? "mp4a.40.2" : null;
  return codec_name === "opus" || codec_name === "flac" ? codec_name : null;
}

/** What `conversion` needs beside the other metadata. Stored with it. */
export function copySource(
  startTime: string | undefined,
  video: Stream | undefined,
  streams: Stream[],
): Metadata["copySource"] {
  const startMs = ms(startTime);
  const codec = video && videoCodec(video);
  const firstMs = ms(video?.start_time);
  if (!codec || startMs === null || firstMs === null) return null;
  return {
    startMs,
    videoCodec: codec,
    firstPictureMs: firstMs - startMs,
    audio: streams
      .filter((s) => s.codec_type === "audio")
      .map((s) => {
        const at = ms(s.start_time);
        return {
          index: s.index,
          codec: audioCodec(s),
          startMs: at === null ? null : at - startMs,
        };
      }),
  };
}

/** How late a track may start and still count as being there. */
export const tolerance = 40;

/**
 * How a browser can play this file with a copied picture. Undefined if it is
 * not eligible. The caller checks that the file is local and no longer changes.
 */
export function conversion(m: Metadata, revision: string) {
  const source = m.copySource;
  if (
    !source?.audio.length ||
    !m.durationMs ||
    m.durationMs <= 0 ||
    !/\b(matroska|mp4)\b/.test(m.container)
  )
    return;
  const { startMs, firstPictureMs } = source;
  return {
    revision,
    videoCodec: source.videoCodec,
    containerStartMs: startMs,
    firstPictureMs,
    // A negative clock cannot be sent to a browser.
    mediaOffsetMs: Math.max(0, -startMs),
    audioTracks: source.audio.map((track) => ({
      ...track,
      copy:
        track.codec !== null &&
        track.startMs !== null &&
        track.startMs <= firstPictureMs + tolerance,
    })),
  };
}

export type Conversion = NonNullable<ReturnType<typeof conversion>>;
export type Audio = { index: number; mode: "copy" | "aac" };

/** Reads `convert=copy.<audio stream index>.<copy|aac>`. */
export function requestedAudio(value: string, source: Conversion): Audio {
  const [, index, mode] = value.split(".");
  const track = source.audioTracks.find((t) => t.index === Number(index));
  if (!track || (mode === "copy" && !track.copy))
    throw new HttpError(422, "unsupported_remux", "Unsupported audio track");
  return { index: track.index, mode: mode === "copy" ? "copy" : "aac" };
}

/**
 * Silence is added this long before the seek point at most. It has to reach
 * back to the keyframe there, or the first fragment would have no audio.
 */
const silenceMs = 40_000;
const rate = 48_000;
/** Samples in a mark of silence. No codec has frames of this size. */
const mark = 125;

/** Arguments that read file descriptor 3 from the last keyframe before `seekMs`. */
export function conversionArgs(
  m: Metadata,
  source: Conversion,
  audio: Audio,
  seekMs: number,
) {
  const { containerStartMs, mediaOffsetMs } = source;
  const from = Math.max(0, seekMs - silenceMs);
  const first = Math.round(((containerStartMs + from) * rate) / 1000);
  const seconds = (m.durationMs! - from) / 1000;
  const input = [
    // AC-3 and DTS need more than the limits for recordings.
    ...["-probesize", "5M", "-analyzeduration", "5M"],
    ...["-format_whitelist", "matroska,webm,mov"],
    ...["-protocol_whitelist", "file,pipe"],
    // Counted from the start of the file. The picture can only start at a
    // keyframe, and the sound must start there too.
    ...(seekMs > 0 ? ["-noaccurate_seek", "-ss", String(seekMs / 1000)] : []),
    ...["-i", "/proc/self/fd/3"],
  ];
  return [
    ...["-nostdin", "-hide_banner", "-loglevel", "error", "-copyts"],
    // The second one only reads the sound. ffmpeg stops reading an input that
    // is ahead of the other. With one input it would have to keep every picture
    // in memory until it finds the next sound.
    ...[...input, ...input],
    ...(audio.mode === "copy"
      ? ["-map", `0:${m.video!.index}`, "-map", `1:${audio.index}`]
      : [
          "-filter_complex",
          [
            `[1:${audio.index}]aresample=${rate}:ochl=stereo,` +
              // Timestamps can be uneven by some milliseconds in sound that
              // goes on. Below 20 ms, a frame follows the last one directly.
              "asetpts='st(1,if(gt(ld(0),0)*lt(abs(PTS-ld(0)),960),ld(0),PTS));" +
              "st(0,ld(1)+NB_SAMPLES);ld(1)'," +
              // `ainterleave` writes microseconds, but announces the time base
              // of its first input.
              "asettb=1/1000000[sound]",
            // A mark of silence for every second.
            `anullsrc=r=${rate}:cl=stereo:n=${mark},` +
              `atrim=end_sample=${Math.ceil(seconds) * mark},` +
              `asetpts=PTS*${rate / mark}+${first}[marks]`,
            "[sound][marks]ainterleave," +
              // Moves a mark out of the way if there was anything in the last 2 s.
              // (`aselect` could drop it, but does nothing in Ubuntu's 8.0.1.)
              `asetpts='if(eq(NB_SAMPLES,${mark})*lt(T-ld(0),2),-1e15,st(0,T)*0+PTS)',` +
              // Drops these marks, and sound from before the start.
              `atrim=start=${(containerStartMs + from) / 1000},` +
              // Fills a late start and gaps with silence, and moves nothing
              // else. It creates a gap in memory at once, hence the marks.
              `aresample=${rate}:async=1:min_hard_comp=0.001:first_pts=${first},` +
              // The same after the last sound.
              `apad=whole_dur=${seconds},` +
              // The sound is continuous now. With nothing but silence it would
              // start at 0 instead.
              `asetpts=N+${first}[audio]`,
          ].join(";"),
          ...["-map", `0:${m.video!.index}`, "-map", "[audio]"],
        ]),
    ...["-map_metadata", "-1", "-map_chapters", "-1"],
    ...["-c:v", "copy", "-copypriorss", "1"],
    ...(m.video!.codec === "hevc" ? ["-tag:v", "hvc1"] : []),
    ...(audio.mode === "copy"
      ? ["-c:a", "copy"]
      : ["-c:a", "aac", "-b:a", "192k"]),
    // Never move the clock except by the offset that the client knows.
    ...["-avoid_negative_ts", "disabled"],
    ...["-output_ts_offset", String(mediaOffsetMs / 1000)],
    ...["-video_track_timescale", "90000", "-movie_timescale", "90000"],
    "-movflags",
    "+frag_keyframe+default_base_moof+delay_moov+skip_trailer",
    ...["-f", "mp4", "pipe:1"],
  ];
}
