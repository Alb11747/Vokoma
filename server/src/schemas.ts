import { z } from "zod";
import { rootSchema } from "./config.js";
export const errorSchema = z.object({
  error: z.object({ code: z.string(), message: z.string() }),
});
export const tokenSchema = z.object({
  accessToken: z.string(),
  expiresInSeconds: z.number().int(),
  refreshToken: z.string(),
  deviceId: z.string(),
});
export const loginSchema = z.object({
  username: z.string().min(1).max(256),
  password: z.string().min(1).max(4096),
  deviceName: z.string().min(1).max(256),
  platform: z.string().min(1).max(64),
});
export const trackSchema = z.object({
  index: z.number().int(),
  codec: z.string(),
  language: z.string().nullable(),
  title: z.string().nullable(),
  default: z.boolean(),
  forced: z.boolean(),
});
export const metadataSchema = z.object({
  fileId: z.string(),
  name: z.string(),
  sizeBytes: z.number(),
  durationMs: z.number().nullable(),
  container: z.string(),
  tsClock: z
    .object({ originMs: z.number(), leadMs: z.number() })
    .nullable()
    .optional(),
  /** Only for the server. Null if the picture cannot be copied for a browser. */
  copySource: z
    .object({
      startMs: z.number(),
      videoCodec: z.string(),
      firstPictureMs: z.number(),
      audio: z.array(
        z.object({
          index: z.number().int(),
          codec: z.string().nullable(),
          startMs: z.number().nullable(),
        }),
      ),
    })
    .nullable()
    .optional(),
  video: z
    .object({
      index: z.number().int(),
      codec: z.string(),
      width: z.number().nullable(),
      height: z.number().nullable(),
      pixelFormat: z.string().nullable(),
      frameRate: z.string().nullable(),
    })
    .nullable(),
  audioTracks: z.array(
    trackSchema.extend({
      channels: z.number().nullable(),
      sampleRate: z.number().nullable(),
    }),
  ),
  subtitleTracks: z.array(trackSchema),
  chapters: z.array(
    z.object({
      startMs: z.number(),
      endMs: z.number(),
      title: z.string().nullable(),
    }),
  ),
});
export type Metadata = z.infer<typeof metadataSchema>;
export const conversionSchema = z
  .object({
    revision: z.string().describe("Pass this on each remux request."),
    videoCodec: z.string().describe("For MediaSource. Estimated."),
    containerStartMs: z
      .number()
      .describe("Where playback position 0 is in the file's own timestamps."),
    firstPictureMs: z.number().describe("Playback position."),
    mediaOffsetMs: z
      .number()
      .describe("Added to the file's own timestamps in every transfer."),
    audioTracks: z.array(
      z.object({
        index: z.number().int(),
        codec: z
          .string()
          .nullable()
          .describe("For MediaSource. Null if it cannot be copied into MP4."),
        startMs: z.number().nullable().describe("Playback position."),
        copy: z.boolean().describe("Whether convert may ask for copy."),
      }),
    ),
  })
  .describe(
    "Eligible MKV or MP4 file. Only sent when asked for and enabled on the server.",
  );
export const fileSchema = metadataSchema.omit({ copySource: true }).extend({
  conversion: conversionSchema.optional(),
  remuxRevision: z
    .string()
    .optional()
    .describe(
      "Eligible MPEG-TS source. Pass this revision on each remux request.",
    ),
  subtitles: z
    .object({ revision: z.string(), tracks: z.array(z.number().int()) })
    .optional()
    .describe(
      "Only with `subtitles=1`: the stream indexes of the ASS tracks that the server can extract, and the revision to pass on each subtitles request.",
    ),
  itemId: z.string(),
  rootId: z.string(),
  folder: z.string(),
  smallerCopyBytes: z
    .number()
    .nullable()
    .describe("Estimated size of a smaller copy. Null if none can be made."),
});
export const copySchema = z.object({
  copyId: z.string(),
  state: z.enum(["queued", "running", "ready", "failed"]),
  ahead: z.number().int().describe("Copies made before this one starts."),
  waitingFor: z
    .enum(["recording", "copies", "disk", "encoder"])
    .nullable()
    .describe(
      "Why a queued copy cannot start: the recording is still being written, the space for copies is used up, the server's disk is too full, or the server cannot encode now.",
    ),
  progress: z.number().nullable().describe("From 0 to 1 while running."),
  remainingSeconds: z.number().int().nullable(),
  sizeBytes: z.number().nullable().describe("Known once ready."),
  error: z.string().nullable().describe("A sentence to show to the user."),
});
export type CopyStatus = z.infer<typeof copySchema>;
const windows = z.array(
  z.object({ startMs: z.int().nonnegative(), endMs: z.int().positive() }),
);
export const chatSpikesSchema = windows
  .optional()
  .describe(
    "Protected chat bursts including a 15-second lead, in half-open part-local milliseconds. Omitted without cached chat.",
  );
export const streamChapterSchema = z.object({
  startMs: z.int().nonnegative(),
  endMs: z.int().positive(),
  title: z.string(),
});
export type StreamChapter = z.infer<typeof streamChapterSchema>;
export const previewsSchema = z.object({
  previewId: z.string(),
  state: z.enum(["queued", "running", "ready", "failed"]),
  images: z
    .object({
      intervalMs: z.number().int(),
      count: z.number().int(),
      width: z.number().int(),
      height: z.number().int(),
      columns: z.number().int(),
      rows: z.number().int(),
      sizeBytes: z.number().int(),
      offsets: z.array(z.number().int()),
    })
    .nullable()
    .describe(
      "Image n shows the time from n times `intervalMs`, counted like positions. Later times show the last one. The images are in JPEG sheets of `columns` times `rows`, row by row, which start at `offsets` in the content. Every image is stretched to `width` times `height`, whatever the shape of the video. Null until ready, and for a file without video.",
    ),
  chatSpikes: chatSpikesSchema,
  streamChapters: z
    .array(streamChapterSchema)
    .optional()
    .describe(
      "The same as from the file's `chapters`, to keep with a download. Omitted when none are known.",
    ),
  silenceByTrack: z
    .array(windows)
    .optional()
    .describe(
      "Silent intervals in half-open part-local milliseconds, in loudness track order. Omitted for older previews and when unavailable.",
    ),
  loudness: z
    .array(z.number().nullable())
    .nullable()
    .describe(
      "Integrated loudness in LUFS of each audio track, in the order of the file. Null for a silent track. The whole list is null until ready.",
    ),
});
export type PreviewsStatus = z.infer<typeof previewsSchema>;
const seriesSchema = z.object({
  key: z
    .string()
    .describe(
      "Opaque grouping key scoped to the library root and release path.",
    ),
  title: z.string(),
  season: z.number().int().nonnegative().optional(),
  episode: z.number().nonnegative().optional(),
  special: z
    .enum(["ova", "ona", "special", "extra", "opening", "ending"])
    .optional(),
});
export type Series = z.infer<typeof seriesSchema>;
const seriesKey = z
  .string()
  .regex(/^[A-Za-z0-9_-]{43}$/)
  .describe(
    "Opaque series.key from a listing or sync item. The indexed itemId must belong to that series.",
  );
export const animeTitleSchema = z.strictObject({
  itemId: z.string().min(1).max(64),
  seriesKey,
  season: z
    .int()
    .nonnegative()
    .nullable()
    .describe("Null for an unknown season, distinct from zero."),
  title: z
    .string()
    .max(200)
    .regex(/^[^\p{Cc}\p{Cs}\p{Zl}\p{Zp}]+$/u)
    .trim()
    .min(1)
    .nullable()
    .describe("Single line, trimmed on save. Null clears the display title."),
});
export type AnimeTitle = z.infer<typeof animeTitleSchema>;
export const listingSchema = z.object({
  path: z.string(),
  entries: z.array(
    z.union([
      z.object({ name: z.string(), type: z.literal("folder") }),
      z.object({
        name: z.string(),
        type: z.literal("file"),
        fileId: z.string(),
        itemId: z.string(),
        sizeBytes: z.number(),
        durationMs: z.number().optional(),
        series: seriesSchema.optional(),
        displayTitle: z
          .string()
          .nullable()
          .optional()
          .describe(
            "Manual anime title for this parsed group and season. Null if unset, absent if editing is unsupported.",
          ),
        smallerCopyBytes: z
          .number()
          .optional()
          .describe(
            "Estimated size of a smaller copy, if the server can make one. The server may not have read the file yet; its metadata is certain.",
          ),
      }),
    ]),
  ),
});
export const benchmarkUploadSchema = z.object({
  /** Short label of the device that ran the benchmark, used in the file name. */
  device: z.string().min(1).max(128),
  appVersion: z.string().min(1).max(64),
  /** The results file (JSON Lines) as text. */
  content: z.string().regex(/\S/, "Results are empty"),
});

// Sync. Times are milliseconds since 1970 UTC. Positions and ranges are
// milliseconds from the first picture, because the time stamps inside a
// transport stream start anywhere.
const time = z.int().min(0).max(8_640_000_000_000_000);
const offset = z.int().min(0);
const rangeKind = z.enum(["played", "skimmed"]);
export const trackChoiceSchema = z.object({
  audioLanguage: z.string().max(64).nullable(),
  subtitles: z
    .record(
      z.string().max(64),
      z.object({
        kind: z.enum(["full", "signs", "commentary", "off"]),
        language: z.string().max(64).nullable(),
      }),
    )
    .describe("The subtitle choice for each audio language."),
});
const itemChange = { itemId: z.string().max(64), at: time };
// SQLite text must round-trip exactly for the final conflict tie-break.
const bookmarkText = z
  .string()
  .refine((s) => s.isWellFormed() && !s.includes("\0"));
export const bookmarkInput = {
  positionMs: offset,
  name: bookmarkText.max(256),
};
const bookmarkFields = {
  ...itemChange,
  bookmarkId: z.uuid().toLowerCase(),
  ...bookmarkInput,
  subfolder: bookmarkText.min(1).max(128).nullable(),
  deleted: z.boolean(),
};
export const changeSchema = z
  .discriminatedUnion("type", [
    z.object({
      type: z.literal("position"),
      ...itemChange,
      positionMs: offset,
      durationMs: z.int().min(1).nullable(),
    }),
    z
      .object({
        type: z.literal("range"),
        ...itemChange,
        kind: rangeKind,
        startMs: offset,
        endMs: offset,
      })
      .refine((r) => r.startMs < r.endMs, "Range is empty"),
    z.object({ type: z.literal("markWatched"), ...itemChange }),
    z.object({ type: z.literal("markUnwatched"), ...itemChange }),
    z.object({ type: z.literal("bookmark"), ...bookmarkFields }),
    z.object({
      type: z.literal("seriesTrackPref"),
      ...itemChange,
      seriesKey,
      choice: trackChoiceSchema,
    }),
    z.object({
      type: z.literal("trackPref"),
      rootId: z.string().max(256),
      folder: z.string().max(4096),
      at: time,
      choice: trackChoiceSchema,
    }),
  ])
  .describe(
    "One change. `at` is the time of the change on the device's own clock.",
  );
export type Change = z.infer<typeof changeSchema>;
export const syncRequestSchema = z.object({
  titleRevision: z
    .string()
    .nullable()
    .optional()
    .describe(
      "Omit to skip anime titles. Send null initially, then the last committed title revision.",
    ),
  since: z
    .int()
    .min(0)
    .describe("The `cursor` of the last answer; 0 for everything."),
  deviceTime: time.describe(
    "The device's clock when this request is sent. Set it again for every retry.",
  ),
  // Validated one by one in Sync, so a change this server does not understand
  // cannot block the others. The contract still documents the real shape.
  changes: z
    .array(
      z.unknown().meta(
        z.toJSONSchema(changeSchema, {
          target: "openapi-3.0",
          io: "input",
        }) as Record<string, unknown>,
      ),
    )
    .max(10_000),
});
export const syncItemSchema = z.object({
  series: seriesSchema.optional(),
  itemId: z.string(),
  name: z.string().describe("File name without its extension."),
  rootId: z.string(),
  folder: z.string(),
  kind: rootSchema.shape.kind,
  file: z
    .object({ fileId: z.string(), name: z.string(), sizeBytes: z.number() })
    .nullable()
    .describe("The file to play now. Null when none exists any more."),
  durationMs: z.number().nullable(),
  // Items published before device attribution can still be in the sync log.
  position: z
    .object({
      positionMs: z.number(),
      at: z.number(),
      deviceId: z.string().optional(),
    })
    .nullable(),
  watched: z.boolean().describe("Marked by hand, or enough of it was seen."),
  markedWatchedAt: z.number().nullable(),
  markedUnwatchedAt: z.number().nullable(),
  ranges: z
    .array(
      z.object({
        startMs: z.number(),
        endMs: z.number(),
        kind: rangeKind,
        at: z.number(),
      }),
    )
    .describe("Sorted, without overlaps."),
});
export type SyncItem = z.infer<typeof syncItemSchema>;
export const syncResponseSchema = z.object({
  titleRevision: z
    .string()
    .optional()
    .describe("Current revision on every opted-in page."),
  animeTitles: z
    .array(
      z.object({
        seriesKey: z.string(),
        season: z.number().nullable(),
        title: z.string(),
      }),
    )
    .optional()
    .describe(
      "Complete replacement on revision mismatch, including an empty list after the last clear. Null season means unknown.",
    ),
  serverTime: z
    .number()
    .describe("The server's clock. All times in the answer are in this clock."),
  cursor: z.number().describe("Send this as `since` in the next request."),
  more: z.boolean().describe("Ask again at once with the new `cursor`."),
  items: z.array(syncItemSchema),
  bookmarks: z
    .array(z.object({ ...bookmarkFields, deviceId: z.string() }))
    .describe(
      "Present even on empty pages. Use the item's kind for the top-level folder: Streams for stream, Anime otherwise.",
    ),
  seriesTrackPrefs: z
    .array(
      z.object({
        seriesKey,
        at: z.number(),
        choice: trackChoiceSchema,
      }),
    )
    .describe(
      "Always present. Series choices take precedence over folder choices.",
    ),
  trackPrefs: z.array(
    z.object({
      rootId: z.string(),
      folder: z.string(),
      at: z.number(),
      choice: trackChoiceSchema,
    }),
  ),
  ignored: z
    .array(
      z.object({
        index: z.number().int(),
        reason: z.enum(["invalid", "unknown_item", "unknown_folder"]),
      }),
    )
    .describe(
      "Changes that were not used, by their place in the request. Do not send them again.",
    ),
});
