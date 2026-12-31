// Compares what the browser gate drew with the libass of ffmpeg:
// tsx test/subtitle-reference.ts <media folder> <folder with reference-*.png>
// Writes both pictures beside each other, for a person to look at.
import { execFileSync } from "node:child_process";
import { mkdtempSync, copyFileSync, readdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";

const [media, shots] = process.argv.slice(2) as [string, string];
const ffmpeg = (...args: string[]) =>
  execFileSync("ffmpeg", ["-nostdin", "-v", "error", "-y", ...args], {
    maxBuffer: 1e9,
  });
const fonts = mkdtempSync(path.join(tmpdir(), "vokoma-fonts-"));
let failed = false;
for (const shot of readdirSync(shots).sort()) {
  const [, name, at] = /^reference-(\w+)-([\d.]+)\.png$/.exec(shot) ?? [];
  if (!name || !at) continue;
  const file = path.join(shots, shot);
  const [width, height] = execFileSync("ffprobe", [
    ...["-v", "error", "-show_entries", "stream=width,height"],
    ...["-of", "csv=p=0", file],
  ])
    .toString()
    .trim()
    .split(",")
    .map(Number) as [number, number];
  for (const font of ["shapes", "decoy"])
    copyFileSync(
      path.join(media, `${name}.mkv.${font}.ttf`),
      path.join(fonts, `${font}.ttf`),
    );
  // Of the coded picture, as other players do. It matters for blur, and for
  // pixels that are not square.
  const video = { narrow: "960x720", wide: "720x480" }[name] ?? "1920x1080";
  const picture = `color=black@0:size=${width}x${height}:rate=1:duration=1,format=rgba,settb=1/1000,setpts=${Math.round(Number(at) * 1000)}`;
  const alpha = (...input: string[]) =>
    ffmpeg(...input, ...["-frames:v", "1", "-f", "rawvideo", "-"]);
  const drawn = alpha(
    "-i",
    file,
    "-vf",
    "format=rgba,alphaextract,format=gray",
  );
  const wanted = alpha(
    ...["-f", "lavfi", "-copyts", "-i", picture, "-vf"],
    `ass=${path.join(media, `${name}.mkv.0.ass`)}:fontsdir=${fonts}` +
      `:original_size=${video}:alpha=1,alphaextract,format=gray`,
  );
  let both = 0;
  let either = 0;
  const box = [0, 1].map(() => [Infinity, Infinity, -1, -1]);
  for (let i = 0; i < width * height; i++) {
    const on = [drawn[i]! > 127, wanted[i]! > 127];
    if (on[0] && on[1]) both++;
    if (on[0] || on[1]) either++;
    const [x, y] = [i % width, Math.floor(i / width)];
    for (const [n, b] of box.entries())
      if (on[n])
        b.splice(
          ...([0, 4, Math.min(b[0]!, x), Math.min(b[1]!, y)] as const),
          ...([Math.max(b[2]!, x), Math.max(b[3]!, y)] as const),
        );
  }
  const off = Math.max(...box[0]!.map((n, i) => Math.abs(n - box[1]![i]!)));
  const overlap = both / either;
  const ok = overlap >= 0.9 && off <= 3;
  failed ||= !ok;
  console.log(
    `${ok ? "  " : "FAILED "}${name} ${at} s, ${width}x${height}: ${(overlap * 100).toFixed(1)}% overlap, edges off by ${off} px`,
  );
  ffmpeg(
    ...["-copyts", "-i", file, "-f", "lavfi", "-i", picture],
    "-filter_complex",
    `[0:v]format=rgba[a];[1:v]ass=${path.join(media, `${name}.mkv.0.ass`)}:fontsdir=${fonts}:original_size=${video}:alpha=1,setpts=0[b];` +
      `color=0x406080:size=${width}x${height}[c];[c][a]overlay=format=auto[d];color=0x406080:size=${width}x${height}[e];[e][b]overlay=format=auto:eof_action=repeat[f];[d][f]hstack,format=rgb24`,
    ...["-frames:v", "1", path.join(shots, `pair-${name}-${at}.png`)],
  );
}
rmSync(fonts, { recursive: true });
process.exit(failed ? 1 : 0);
