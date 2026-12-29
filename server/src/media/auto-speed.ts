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
  private starts = new Map<number, number>();
  private tracks: Window[][];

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
        /silencedetect@track(\d+) @ \S+\]\s+silence_(start|end):\s+(\S+)/.exec(
          line,
        );
      if (!match) continue;
      const track = Number(match[1]);
      const windows = this.tracks[track];
      if (!windows) continue;
      const startMs = this.starts.get(track);
      this.starts.delete(track);
      const ms = Math.round(Number(match[3]) * 1000);
      if (!Number.isSafeInteger(ms)) continue;
      if (match[2] === "start") {
        this.starts.set(track, Math.max(0, ms));
        continue;
      }
      const endMs = Math.min(ms, this.durationMs ?? ms);
      if (
        startMs !== undefined &&
        startMs >= (windows.at(-1)?.endMs ?? 0) &&
        endMs > startMs &&
        // Bound cached output even on pathological inputs or broken clocks.
        windows.length < 10000
      )
        windows.push({ startMs, endMs });
    }
  }

  finish() {
    this.write("\n");
    return this.tracks;
  }
}
