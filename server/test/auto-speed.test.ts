import { test } from "node:test";
import assert from "node:assert/strict";
import { chatSpikes, SilenceParser } from "../src/media/auto-speed.js";
import { previewArguments } from "../src/media/ffmpeg.js";

test("only stream filters add silence detection to the same loudness pass", () => {
  const args = (stream: boolean) =>
    previewArguments(0, "nokey", [2, 5], 10, "sheet", stream);
  assert.ok(!args(false).join(" ").includes("silencedetect"));
  const stream = args(true);
  assert.equal(stream.filter((arg) => arg === "-i").length, 1);
  assert.ok(stream.includes("-copyts") && stream.includes("-start_at_zero"));
  for (const n of [0, 1])
    assert.ok(
      stream.some(
        (arg) =>
          arg.startsWith(`silencedetect@track${n}=`) &&
          arg.includes(
            `,ametadata@track${n}=mode=print:key=lavfi.silence_start,`,
          ) &&
          arg.includes(`,ebur128@track${n}=`),
      ),
    );
});

test("silence survives split lines, interleaved tracks and a lost log tail", () => {
  const parser = new SilenceParser(3, 90000);
  parser.write("[silencedetect@track2 @ 0xff] silence_start: -0.02\r\n");
  parser.write("[silencedetect@track0 @ 0xaa] silence_sta");
  parser.write("rt: 1.2346\n[silencedetect@track2 @ 0xff] silence_end: 4\n");
  parser.write("diagnostic\n".repeat(30000));
  parser.write(
    "[silencedetect@track0 @ 0xaa] silence_end: 8 | silence_duration: 6.7654\n",
  );
  parser.write("[silencedetect@track1 @ 0xbb] silence_end: 9\n");
  parser.write("[silencedetect@track1 @ 0xbb] silence_start: 12\n");
  parser.write("[silencedetect@track2 @ 0xff] silence_start: 8.1e1\n");
  parser.write("[silencedetect@track2 @ 0xff] silence_end: 91");
  assert.deepEqual(parser.finish(), [
    [{ startMs: 1235, endMs: 8000 }],
    [],
    [
      { startMs: 0, endMs: 4000 },
      { startMs: 81000, endMs: 90000 },
    ],
  ]);
});

test("FFmpeg 8.0 names the metadata but only the detector reports EOF", () => {
  const parser = new SilenceParser(3, 8000);
  parser.write("[silencedetect @ 0xaa] silence_start: 0\n");
  parser.write("[silencedetect @ 0xbb] silence_start: 1\n");
  parser.write("[ametadata@track2 @ 0xcc] lavfi.silence_sta");
  parser.write("rt=0\n[ametadata@track1 @ 0xdd] lavfi.silence_start=1\n");
  parser.write("[silencedetect @ 0xee] silence_end: 5\n");
  parser.write("[silencedetect @ 0xaa] silence_end: 8 | silence_duration: 8");
  assert.deepEqual(parser.finish(), [[], [], [{ startMs: 0, endMs: 8000 }]]);
});

test("anonymous detectors with identical starts cannot be assigned by log order", () => {
  const parser = new SilenceParser(2, 8000);
  for (const n of [0, 1]) {
    parser.write(`[silencedetect @ 0xa${n}] silence_start: 0\n`);
    parser.write(`[ametadata@track${n} @ 0xb${n}] lavfi.silence_start=0\n`);
  }
  parser.write("[silencedetect @ 0xa1] silence_end: 5\n");
  parser.write("[silencedetect @ 0xa0] silence_end: 8\n");
  assert.deepEqual(parser.finish(), [[], []]);
});

test("chat ignores sparse and steady activity, protects overlapping bursts", () => {
  assert.deepEqual(chatSpikes([]), []);
  assert.deepEqual(chatSpikes([0, 0, 0, 1, 0, 2, 0, 0, 1]), []);
  assert.deepEqual(chatSpikes(Array(30).fill(30)), []);
  assert.deepEqual(chatSpikes([1, 1, 1, 1, 8, 0, 12]), [
    { startMs: 5000, endMs: 35000 },
  ]);
  // The first burst falls out of the trailing minute before the second.
  assert.deepEqual(chatSpikes([0, 0, 0, 100, ...Array(12).fill(0), 8]), [
    { startMs: 0, endMs: 20000 },
    { startMs: 65000, endMs: 85000 },
  ]);
});
