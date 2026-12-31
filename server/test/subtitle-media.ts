import { writeFileSync } from "node:fs";
import {
  encoders,
  ffmpeg,
  filled,
  h264,
  holes,
  lavfi,
  picture,
  sound,
  tones,
  track,
  unmoved,
  type Make,
} from "./conversion-media.js";

// Generated files with styled subtitles for the browser gate
// (conversion-browser.ts). The pictures are those of the conversion gate.
//
// Every track shows a square for the whole video, at a place that tells the
// tracks apart, and beside it another one from 0.25 to 0.75 s of every second.
// The squares are letters of a font made for this test (fontTools: `A` fills
// the whole em, `B` is a triangle). In any other font they look different. The
// decoy has thin lines instead.

const fonts = {
  shapes:
    "AAEAAAAKAIAAAwAgT1MvMkUARMwAAAEoAAAAYGNtYXAAdQBcAAABmAAAADxnbHlmFET6GgAAAeAAAAA0aGVhZGL/QzgAAACsAAAANmhoZWEHCgMkAAAA5AAAACRobXR4B9AAAAAAAYgAAAAObG9jYQAaAA0AAAHUAAAACm1heHAABgAGAAABCAAAACBuYW1lBwIWqQAAAhQAAAB2cG9zdAADAAAAAAKMAAAAIAABAAAAAQAAACdjS18PPPUAAwPoAAAAAAAAAAAAAAAAAAAAAAAA/zgD6AMgAAAAAwACAAAAAAAAAAEAAAMg/zgAAAPoAAAAAAPoAAEAAAAAAAAAAAAAAAAAAAADAAEAAAAEAAQAAQAAAAAAAgAAAAAAAAAAAAAAAAAAAAAAAwLuAZAABQAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAPz8/PwAAACAAQgMg/zgAAAMgAMgAAAAAAAAAAAAAAAAAAAAgAAAB9AAAAfQAAAPoAAAAAAAAAAAAAgAAAAMAAAAUAAMAAQAAABQABAAoAAAABgAEAAEAAgAgAEL//wAAACAAQf///+H/wQABAAAAAAAAAAAAAAAAAA0AGgAAAAEAAP84A+gDIAADAAAVESERA+jIA+j8GAAAAQAA/zgD6AMgAAIAABUBAQH0AfTIA+j8GAAAAAQANgADAAEECQABABoAAAADAAEECQACAA4AGgADAAEECQAEABoAAAADAAEECQAGABgAKABWAG8AawBvAG0AYQAgAFMAaABhAHAAZQBzAFIAZQBnAHUAbABhAHIAVgBvAGsAbwBtAGEAUwBoAGEAcABlAHMAAAADAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
  decoy:
    "AAEAAAAKAIAAAwAgT1MvMkUARMwAAAEoAAAAYGNtYXAAdQBcAAABmAAAADxnbHlmEfz+dAAAAeAAAAAwaGVhZGL/QzgAAACsAAAANmhoZWEHCgMkAAAA5AAAACRobXR4B9AAAAAAAYgAAAAObG9jYQAYAAwAAAHUAAAACm1heHAABgAGAAABCAAAACBuYW1lBm0WVAAAAhAAAABycG9zdAADAAAAAAKEAAAAIAABAAAAAQAABeVbV18PPPUAAwPoAAAAAAAAAAAAAAAAAAAAAAAA/zgD6AMgAAAAAwACAAAAAAAAAAEAAAMg/zgAAAPoAAAAAAPoAAEAAAAAAAAAAAAAAAAAAAADAAEAAAAEAAQAAQAAAAAAAgAAAAAAAAAAAAAAAAAAAAAAAwLuAZAABQAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAPz8/PwAAACAAQgMg/zgAAAMgAMgAAAAAAAAAAAAAAAAAAAAgAAAB9AAAAfQAAAPoAAAAAAAAAAAAAgAAAAMAAAAUAAMAAQAAABQABAAoAAAABgAEAAEAAgAgAEL//wAAACAAQf///+H/wQABAAAAAAAAAAAAAAAAAAwAGAAAAAEAAP84A+j/nAADAAAVNSEVA+jIZGQAAAEAAAK8A+gDIAADAAARNSEVA+gCvGRkAAAABAA2AAMAAQQJAAEAGAAAAAMAAQQJAAIADgAYAAMAAQQJAAQAGAAAAAMAAQQJAAYAFgAmAFYAbwBrAG8AbQBhACAARABlAGMAbwB5AFIAZQBnAHUAbABhAHIAVgBvAGsAbwBtAGEARABlAGMAbwB5AAAAAwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA==",
};
/** Where the lines of a track are, on 1920x1080. */
export const places = { full: [200, 900], signs: [1600, 100] } as const;

const time = (s: number) => {
  const cs = Math.round(s * 100);
  const two = (n: number) => String(Math.floor(n)).padStart(2, "0");
  return `${Math.floor(cs / 360000)}:${two((cs / 6000) % 60)}:${two((cs / 100) % 60)}.${two(cs % 100)}`;
};
type Line = [from: number, to: number, text: string];
const script = (lines: Line[], size = [1920, 1080]) =>
  `[Script Info]
ScriptType: v4.00+
PlayResX: ${size[0]}
PlayResY: ${size[1]}
ScaledBorderAndShadow: yes
WrapStyle: 2

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Default,Vokoma Shapes,100,&H00FFFFFF,&H0000FFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,7,0,0,0,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
` +
  lines
    .map(
      ([from, to, text]) =>
        `Dialogue: 0,${time(from)},${time(to)},Default,,0,0,0,,${text}\n`,
    )
    .join("");
const blink = ([x, y]: readonly [number, number], seconds: number): Line[] => [
  [0, seconds, `{\\pos(${x},${y})}A`],
  ...Array.from({ length: Math.floor(seconds) }, (_, n): Line => [
    n + 0.25,
    n + 0.75,
    `{\\pos(${x + 200},${y})}A`,
  ]),
];
const heavy: Line[] = [
  // Everything at once, over and over.
  ...Array.from({ length: 100 }, (_, n): Line => {
    const x = 60 + (n % 20) * 90;
    const y = 60 + Math.floor(n / 20) * 190;
    const effect = [
      `\\move(${x},${y},${x + 120},${y + 60})\\frz${n * 7}`,
      `\\pos(${x},${y})\\blur6\\t(\\frz360)`,
      `\\pos(${x},${y})\\bord6\\shad8\\clip(${x},${y},${x + 60},${y + 90})`,
      `\\pos(${x},${y})\\kf200`,
      `\\move(${x},${y},${x - 50},${y + 100})\\be3\\fscx60\\t(\\fscx140)`,
    ][n % 5]!;
    return [5, 15, `{${effect}\\3c&H${(n * 2000).toString(16)}&}AB`];
  }),
  [20, 21, "{\\pos(900,500)\\frz30\\fs200}AB"],
  [22, 23, "{\\pos(300,300)\\blur8\\fs200}AB"],
  [24, 25, "{\\pos(500,400)\\fs300\\clip(600,450,900,650)}AB"],
  [26, 27, "{\\pos(200,600)\\fs150\\bord10\\kf50}A{\\kf50}B"],
  [28, 29, "{\\move(100,100,1100,700)\\fs200\\frx40\\fry20}AB"],
];
/** Letters that also test the shape of pixels and the size of blur. */
const shapes = (width: number, height: number): Line[] => [
  [0, 60, `{\\pos(${width * 0.1},${height * 0.1})}AB`],
  [0, 60, `{\\pos(${width * 0.6},${height * 0.6})\\blur4\\bord6}AB`],
];

type Subtitle = {
  title: string;
  language: string;
  lines: string;
  codec?: string;
};
const english = (title: string, lines: string): Subtitle => ({
  title,
  language: "eng",
  lines,
});
const both = (seconds: number) => [
  english("Full", script(blink(places.full, seconds))),
  english("Signs & Songs", script(blink(places.signs, seconds))),
];
const srt = (title: string): Subtitle => ({
  title,
  language: "eng",
  lines: "1\n00:00:00,000 --> 00:01:00,000\nPlain text\n",
  codec: "srt",
});

const jpn = (n = 0) => track(n, "jpn", "", true);
const eng = (n = 1) => track(n, "eng", "");
/** Adds sound, subtitles and fonts to a picture without encoding it again. */
const with_ =
  (
    base: string,
    subtitles: Subtitle[],
    {
      seconds = 60,
      codec = "aac",
      audio = [jpn(), eng()],
      filter,
      input = [],
      output = [],
    }: {
      seconds?: number;
      codec?: string;
      audio?: string[][];
      filter?: string;
      input?: string[];
      output?: string[];
    } = {},
  ): Make =>
  (out, use) => {
    const files = subtitles.map(({ lines, codec }, i) => {
      const file = `${out}.${i}.${codec ?? "ass"}`;
      writeFileSync(file, lines);
      return file;
    });
    const attached = Object.entries(fonts).map(([name, data]) => {
      const file = `${out}.${name}.ttf`;
      writeFileSync(file, Buffer.from(data, "base64"));
      return file;
    });
    const tone = Object.values(tones);
    ffmpeg(
      ...[...input, "-i", use(base)],
      ...audio.flatMap((_, i) => lavfi(sound(tone[i]!, seconds))),
      ...files.flatMap((file) => ["-i", file]),
      ...["-map", "0:v", "-c", "copy"],
      ...audio.flatMap((_, i) => ["-map", `${i + 1}:a`]),
      ...files.flatMap((_, i) => ["-map", `${i + 1 + audio.length}:s`]),
      ...encoders[codec]!,
      ...(filter ? ["-af", filter] : []),
      ...audio.flat(),
      ...subtitles.flatMap(({ title, language }, i) => [
        ...[`-metadata:s:s:${i}`, `title=${title}`],
        ...[`-metadata:s:s:${i}`, `language=${language}`],
        ...[`-disposition:s:${i}`, "0"],
      ]),
      ...attached.flatMap((file, i) => [
        ...["-attach", file, `-metadata:s:t:${i}`, "mimetype=font/ttf"],
      ]),
      ...["-t", String(seconds), ...output, out],
    );
  };
const video =
  (size: string, seconds = 60, ...filter: string[]): Make =>
  (out) =>
    ffmpeg(
      ...lavfi(picture(seconds, "yuv420p", size)),
      ...filter,
      ...h264,
      out,
    );

export const subtitleMedia: Record<string, Make> = {
  "video.mkv": video("1920:1080"),
  // (a) and (b)
  "both.mkv": with_("video.mkv", both(60)),
  "japanese.mkv": with_("video.mkv", both(60), { audio: [jpn()] }),
  // (c), (c2) and one that starts 500 ms below zero. The browser opens the ones
  // with AAC itself. The others are copied.
  ...Object.fromEntries(
    ["aac", "ac3"].flatMap((codec) => [
      [
        `later-${codec}.mkv`,
        with_("video.mkv", both(60), {
          ...{ codec, audio: [jpn()] },
          output: ["-output_ts_offset", "5.3"],
        }),
      ],
      [
        `earlier-${codec}.mkv`,
        with_("video.mkv", both(60), {
          ...{ codec, audio: [jpn()] },
          output: [...unmoved, "-output_ts_offset", "-0.5"],
        }),
      ],
    ]),
  ),
  "opus.mkv": with_("video.mkv", both(60), {
    ...{ codec: "opus", audio: [jpn()] },
    output: unmoved,
  }),
  // (d) A picture stays from 10.5 to 13.5 s.
  "held-video.mkv": video(
    "1920:1080",
    30,
    ...["-vf", "select='not(between(t,10.5,13.5))'"],
    ...["-fps_mode", "passthrough"],
  ),
  "held.mkv": with_("held-video.mkv", both(30), { seconds: 30 }),
  // (e)
  "heavy.mkv": with_("video.mkv", [english("Full", script(heavy))], {
    audio: [jpn()],
  }),
  // (f) with SRT for the formats that cannot be drawn
  "plain-full.mkv": with_("video.mkv", [srt("Full"), ...both(60).slice(1)], {
    audio: [jpn()],
  }),
  "plain.mkv": with_("video.mkv", [srt("Full")], { audio: [jpn()] }),
  // The sound stops for a while, so the copy goes on with converted sound. Large
  // enough for that to come during playback.
  "holes-video.mkv": (out) =>
    ffmpeg(...lavfi(picture(60, "yuv420p", "1920:1080")), ...filled(6), out),
  "holes.mkv": with_("holes-video.mkv", both(60), { filter: holes }),
  // (h)
  "long.mkv": with_("video.mkv", both(1260), {
    seconds: 1260,
    input: ["-stream_loop", "20"],
  }),
  // (i) About 1.5 GB
  "large.mkv": with_("holes-video.mkv", both(2040), {
    seconds: 2040,
    input: ["-stream_loop", "33"],
  }),
  // (j)
  "narrow-video.mkv": video("960:720", 20, "-vf", "setsar=1"),
  "narrow.mkv": with_(
    "narrow-video.mkv",
    [english("Full", script(shapes(960, 720), [960, 720]))],
    { seconds: 20, audio: [jpn()] },
  ),
  "wide-video.mkv": video("720:480", 20, "-aspect", "16:9"),
  "wide.mkv": with_(
    "wide-video.mkv",
    [english("Full", script(shapes(1280, 720), [1280, 720]))],
    { seconds: 20, audio: [jpn()] },
  ),
  // (k) and (l)
  "commentary.mkv": with_("video.mkv", both(60), {
    audio: [eng(0), track(1, "eng", "Commentary")],
  }),
  "untagged.mkv": with_("video.mkv", both(60), {
    audio: [["-map_metadata", "-1"]],
  }),
};
