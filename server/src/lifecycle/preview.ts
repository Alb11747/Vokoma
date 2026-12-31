import { z } from "zod";

const dayMs = 86_400_000;
// Preview assumption: a reading from the same scan, at most five minutes old.
const maxAgeMs = 5 * 60_000;
const timestamp = z
  .int()
  .nonnegative()
  .max(8_640_000_000_000_000 - 60 * dayMs);
const id = z.string().trim().min(1);
const file = z.strictObject({
  id,
  watched: z.boolean().nullish(),
  revision: z.string().nullish(),
  watchedRevision: z.string().nullish(),
  finalized: z.boolean().nullish(),
  playing: z.boolean().nullish(),
  downloading: z.boolean().nullish(),
});

const group = z.strictObject({
  id,
  kind: z.string().nullish(),
  watched: z.boolean().nullish(),
  complete: z.boolean().nullish(),
  location: z.string().nullish(),
  enteredBinMs: timestamp.nullish(),
  files: z.array(file),
});

const snapshot = z.strictObject({
  nowMs: timestamp,
  clockTrusted: z.boolean().nullish(),
  disk: z
    .strictObject({
      mounted: z.boolean().nullish(),
      measuredMs: timestamp.nullish(),
      freePercent: z.number().nullish(),
    })
    .nullish(),
  groups: z.array(group),
});

type Snapshot = z.infer<typeof snapshot>;

function freeSpace({ nowMs, clockTrusted, disk }: Snapshot) {
  if (!clockTrusted) return "The clock may have changed.";
  if (!disk?.mounted) return "The media disk mount is unconfirmed.";
  if (
    disk.measuredMs == null ||
    disk.measuredMs > nowMs ||
    nowMs - disk.measuredMs > maxAgeMs
  )
    return "No recent free-space reading at or before the preview time.";
  if (
    disk.freePercent == null ||
    disk.freePercent < 0 ||
    disk.freePercent > 100
  )
    return "Free space is unknown or out of range.";
  return disk.freePercent;
}

function duplicates(ids: string[]) {
  const seen = new Set<string>();
  const repeated = new Set<string>();
  for (const key of ids) {
    if (seen.has(key)) repeated.add(key);
    seen.add(key);
  }
  return repeated;
}

function fileHold(part: z.infer<typeof file>) {
  if (!part.finalized) return "A file may still be written.";
  if (part.playing !== false) return "Playback may be active.";
  if (part.downloading !== false) return "A download may be active.";
  if (!part.watched) return "A file is unwatched or has unknown watch status.";
  if (!part.revision?.trim() || part.watchedRevision !== part.revision)
    return "A file changed since viewing or lacks a confirmed watched revision.";
}

// The caller supplies a single point-in-time view. Never infer completeness
// from the number of indexed files, or watch status from a bookmark.
export function preview(input: unknown) {
  const state = snapshot.parse(input);
  const percent = freeSpace(state);
  const repeatedGroups = duplicates(state.groups.map((g) => g.id));
  const repeatedFiles = duplicates(
    state.groups.flatMap((g) => g.files.map((f) => f.id)),
  );

  return state.groups.map((g) => {
    const keep = (reason: string) => ({
      id: g.id,
      decision: "keep" as const,
      reason,
    });
    if (typeof percent === "string") return keep(percent);
    if (
      repeatedGroups.has(g.id) ||
      g.files.some((f) => repeatedFiles.has(f.id))
    )
      return keep("A group or file appears more than once.");
    if (!g.complete || !g.files.length)
      return keep("The full set of files is unconfirmed.");
    if (!g.watched)
      return keep("The group is unwatched or has unknown watch status.");
    for (const part of g.files) {
      const reason = fileHold(part);
      if (reason) return keep(reason);
    }
    if (g.location !== "library" && g.location !== "bin")
      return keep("File locations are mixed or unknown.");
    const inBin = g.location === "bin";
    if (
      inBin
        ? g.enteredBinMs == null || g.enteredBinMs > state.nowMs
        : g.enteredBinMs != null
    )
      return keep(
        "Bin entry time is missing or inconsistent with location or clock.",
      );

    if (g.kind === "anime" && !inBin)
      return {
        id: g.id,
        decision: "recommend" as const,
        reason: "The whole season is watched. Removal requires approval.",
      };
    if (g.kind !== "stream")
      return keep("Only streams qualify for automatic cleanup.");

    // Re-evaluate the tier, always anchored to first entry, never to playback.
    const days = percent >= 15 ? 60 : percent >= 5 ? 7 : 1;
    const enteredBinMs = g.enteredBinMs ?? state.nowMs;
    const expiresMs = enteredBinMs + days * dayMs;
    return {
      id: g.id,
      decision: inBin ? ("in-bin" as const) : ("recycle" as const),
      enteredBinMs,
      expiresMs,
      due: expiresMs <= state.nowMs,
      reason: `All parts are watched. At ${percent}% free, retention is ${days} day${days === 1 ? "" : "s"} from bin entry.`,
    };
  });
}
