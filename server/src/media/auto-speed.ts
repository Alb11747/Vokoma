type Window = { startMs: number; endMs: number };

/** The previous minute, excluding the candidate bin. Require some history
 * and a burst of several messages even when the baseline is zero. */
export function chatSpikes(bins: number[]): Window[] {
  const windows: Window[] = [];
  let sum = 0;
  for (const [i, count] of bins.entries()) {
    const history = Math.min(i, 12);
    if (history >= 3 && count >= 8 && count >= 3 * (sum / history)) {
      // Chat reacts late. Protect the lead-in and the entire five-second bin.
      const startMs = (i - 3) * 5000;
      const endMs = (i + 1) * 5000;
      const last = windows.at(-1);
      if (last && last.endMs >= startMs) last.endMs = endMs;
      else windows.push({ startMs, endMs });
    }
    sum += count;
    if (i >= 12) sum -= bins[i - 12]!;
  }
  return windows;
}

/** Consume stderr before the diagnostic tail rolls over. Never infer silence
 * from an unmatched start, including at EOF. ffmpeg emits an end there. */
export class SilenceParser {
  private pending = "";
  private starts = new Map<string, string>();
  private tracks: Window[][];
  private byStart = new Map<string, { track?: number; end?: string } | null>();

  constructor(
    count: number,
    private durationMs: number | null,
  ) {
    this.tracks = Array.from({ length: count }, () => []);
  }

  write(chunk: string) {
    const lines = (this.pending + chunk).split(/[\r\n]/);
    this.pending = lines.pop()!.slice(-1024);
    for (const line of lines) {
      const match =
        /\[(silencedetect(?:@track(\d+))? @ \S+)\]\s+silence_(start|end):\s+(\S+)/.exec(
          line,
        );
      if (match) {
        // Pair by detector instance even if multiple tracks log at once.
        const [, detector = "", track, event, time = ""] = match;
        const start = this.starts.get(detector);
        this.starts.delete(detector);
        if (event === "start") {
          if (track === undefined) {
            // FFmpeg 8.0 omits the track name. Join the frame label by
            // exact timestamp, rejecting collisions even across chunks.
            if (this.byStart.has(time)) {
              this.byStart.set(time, null);
              continue;
            }
            if (this.byStart.size >= 10000 * this.tracks.length) continue;
            this.byStart.set(time, {});
          }
          this.starts.set(detector, time);
        } else if (start !== undefined) {
          if (track !== undefined) this.add(Number(track), start, time);
          else {
            const pair = this.byStart.get(start);
            if (pair) pair.end = time;
          }
        }
      } else if (this.byStart.size) {
        const label =
          /\[ametadata@track(\d+) @ \S+\]\s+lavfi\.silence_start=(\S+)/.exec(
            line,
          );
        if (!label) continue;
        const pair = this.byStart.get(label[2]!);
        if (pair) pair.track = Number(label[1]);
      }
    }
  }

  private add(track: number, start: string, end: string) {
    const windows = this.tracks[track];
    const from = Math.round(Number(start) * 1000);
    const to = Math.round(Number(end) * 1000);
    if (!windows || !Number.isSafeInteger(from) || !Number.isSafeInteger(to))
      return;
    const startMs = Math.max(0, from);
    const endMs = Math.min(to, this.durationMs ?? to);
    if (
      startMs >= (windows.at(-1)?.endMs ?? 0) &&
      endMs > startMs &&
      // Bound cached output even on pathological inputs or broken clocks.
      windows.length < 10000
    )
      windows.push({ startMs, endMs });
  }

  finish() {
    this.write("\n");
    for (const [start, pair] of this.byStart) {
      if (pair?.track === undefined || pair.end === undefined) continue;
      this.add(pair.track, start, pair.end);
    }
    return this.tracks;
  }
}
