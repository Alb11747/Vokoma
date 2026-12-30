import { mkdir, open, readFile, rename, rm } from "node:fs/promises";
import path from "node:path";
import type { FastifyBaseLogger } from "fastify";
import { z } from "zod";
import { recording } from "../chat/clock.js";
import { json } from "../chat/request.js";
import type { Config } from "../config.js";
import type { Database } from "../db.js";
import { HttpError } from "../errors.js";
import type { Metadata, StreamChapter } from "../schemas.js";

const archiveSchema = z.object({
  id: z.string().regex(/^\d{1,20}$/),
  broadcastId: z.string().nullable(),
  channel: z.string().regex(/^[a-z0-9_]{1,25}$/),
  createdAt: z.iso.datetime(),
  lengthMs: z.int().positive(),
  chapters: z.array(
    z.object({
      startMs: z.int().nonnegative(),
      durationMs: z.int().nonnegative(),
      // Can be empty. One such chapter must not cost the whole archive.
      title: z.string(),
    }),
  ),
});
export type Archive = z.infer<typeof archiveSchema>;
const storeSchema = z.object({
  version: z.literal(1),
  archives: z.array(archiveSchema),
});

// Twitch's official API has no chapters. This is the interface of its website,
// used without an account, with the client ID that the website sends.
const endpoint = "https://gql.twitch.tv/gql";
const clientId = "kimne78kx3ncx6brgo4mv6wki5h1ko";
const query = `query($login:String!){user(login:$login){videos(first:100,type:ARCHIVE,sort:TIME){edges{node{
id createdAt lengthSeconds status broadcastIdentifier{id}
moments(first:50,momentRequestType:VIDEO_CHAPTER_MARKERS,types:[GAME_CHANGE]){edges{node{positionMilliseconds durationMilliseconds description}}}
}}}}}`;
const answerSchema = z.object({
  // Partial data can come with errors. Refuse all of it and keep what is saved.
  errors: z.array(z.unknown()).max(0).nullish(),
  data: z.object({
    user: z.object({
      videos: z.object({ edges: z.array(z.unknown()) }),
    }),
  }),
});
const nodeSchema = z.object({
  node: z.object({
    id: z.string(),
    createdAt: z.string(),
    lengthSeconds: z.int(),
    status: z.string(),
    broadcastIdentifier: z.object({ id: z.string() }).nullish(),
    // Required, so missing chapters are never mistaken for none.
    moments: z.object({
      edges: z.array(
        z.object({
          node: z.object({
            positionMilliseconds: z.int(),
            durationMilliseconds: z.int(),
            description: z.string().nullish(),
          }),
        }),
      ),
    }),
  }),
});

/** The finished archives in an answer, and how many entries made no sense. */
export function parseArchives(answer: unknown, channel: string) {
  const archives: Archive[] = [];
  let skipped = 0;
  for (const edge of answerSchema.parse(answer).data.user.videos.edges) {
    const entry = nodeSchema.safeParse(edge);
    if (!entry.success) {
      skipped++;
      continue;
    }
    const { node } = entry.data;
    // Of a broadcast that is still running, length and chapters can change.
    if (node.status !== "RECORDED") continue;
    const archive = archiveSchema.safeParse({
      id: node.id,
      broadcastId: node.broadcastIdentifier?.id ?? null,
      channel,
      createdAt: node.createdAt,
      lengthMs: node.lengthSeconds * 1000,
      chapters: node.moments.edges.map(({ node: chapter }) => ({
        startMs: chapter.positionMilliseconds,
        durationMs: chapter.durationMilliseconds,
        title: chapter.description ?? "",
      })),
    });
    if (archive.success) archives.push(archive.data);
    else skipped++;
  }
  return { archives, skipped };
}

/** A recording starts 2 to 9 s before Twitch's creation time of its archive. */
const early = 15_000;
/** The ends were at most 19 s apart. More means that something is missing. */
const tolerance = 30_000;
type Recording = { channel: string; start: number };

/** The only archive during which a recording started. */
export function archiveOf(archives: Iterable<Archive>, file: Recording) {
  const found = [...archives].filter((archive) => {
    const at = file.start - Date.parse(archive.createdAt);
    return (
      archive.channel === file.channel && at >= -early && at < archive.lengthMs
    );
  });
  return found.length === 1 ? found[0] : undefined;
}

/**
 * The chapters of an archive at their places in one recording of it. None
 * unless the recording ends with the archive, because footage that is missing
 * inside a file would move them. One that starts with the archive may also end
 * where the next recording starts. A later one may not: if Twitch left out an
 * interruption before it, the archive's clock is behind.
 */
export function placeChapters(
  archive: Archive,
  start: number,
  durationMs: number,
  next?: number,
): StreamChapter[] {
  const created = Date.parse(archive.createdAt);
  const close = (end: number) =>
    Math.abs(start + durationMs - end) <= tolerance;
  const shift = created - start;
  if (
    !close(created + archive.lengthMs) &&
    !(next !== undefined && close(next) && Math.abs(shift) <= early)
  )
    return [];
  return archive.chapters.flatMap(({ startMs, durationMs: length, title }) => {
    // The first one also covers the seconds before Twitch's creation time.
    const from = startMs === 0 ? 0 : Math.max(0, startMs + shift);
    const to = Math.min(durationMs, startMs + length + shift);
    return title.trim() && from < to
      ? [{ startMs: from, endMs: to, title }]
      : [];
  });
}

/**
 * Twitch deletes archives after about two months, so what it said about them
 * is kept here for good, in a file that belongs in backups. It is small and
 * never edited in place, and old servers ignore it.
 */
export class Archives {
  private file: string;
  private archives = new Map<string, Archive>();
  private working: Promise<void> | undefined;
  private timer: NodeJS.Timeout | undefined;
  private stop = new AbortController();
  /** What the last warning was about, to log a lasting failure once. */
  private warned = "";

  constructor(
    private config: Config,
    private db: Database,
    private log: FastifyBaseLogger,
    private fetcher: typeof fetch,
  ) {
    this.file = path.join(config.dataDirectory, "stream-archives.json");
  }

  /** Must fail on an unreadable file: an update would replace it. */
  async start() {
    if (!this.config.streamChapters) return;
    const saved = await readFile(this.file, "utf8").catch((error) => {
      if (error.code !== "ENOENT") throw error;
    });
    if (saved !== undefined)
      for (const archive of storeSchema.parse(JSON.parse(saved)).archives)
        this.archives.set(archive.id, archive);
    this.timer = setInterval(() => this.update(), 3600_000).unref();
    this.update();
  }
  async close() {
    clearInterval(this.timer);
    this.stop.abort();
    await this.working;
  }

  /** Asks Twitch now, unless it is being asked already. */
  update() {
    this.working ??= this.fetchAll().finally(() => {
      this.working = undefined;
    });
    return this.working;
  }
  private channels() {
    const rows = this.db
      .prepare("SELECT name FROM item WHERE kind='stream'")
      .all();
    return new Set(
      rows.flatMap((row) => recording(String(row.name))?.channel ?? []),
    );
  }
  private async fetchAll() {
    let failed = 0,
      skipped = 0;
    try {
      const archives = new Map(this.archives);
      for (const channel of this.channels()) {
        try {
          const answer = await json(this.fetcher, endpoint, {
            method: "POST",
            headers: {
              "Client-Id": clientId,
              "Content-Type": "application/json",
            },
            body: JSON.stringify({ query, variables: { login: channel } }),
            signal: this.stop.signal,
          });
          const parsed = parseArchives(answer, channel);
          skipped += parsed.skipped;
          for (const archive of parsed.archives) {
            const known = archives.get(archive.id);
            if (known) {
              // Recordings keep the name that the channel had then.
              archive.channel = known.channel;
              // Chapters do not go away again. An empty list is a fault.
              if (!archive.chapters.length) archive.chapters = known.chapters;
            }
            archives.set(archive.id, archive);
          }
        } catch {
          if (this.stop.signal.aborted) return;
          failed++;
        }
      }
      await this.save(archives);
    } catch {
      failed++;
    }
    // Neither the channel nor the answer belongs in the log. Other counts are
    // news: a small fault that lasts must not hide a complete failure.
    const problem = failed || skipped ? `${failed} ${skipped}` : "";
    if (problem && problem !== this.warned)
      this.log.warn(
        { failed, skipped },
        "Could not update all stream chapters, trying again every hour",
      );
    this.warned = problem;
  }
  private async save(archives: Map<string, Archive>) {
    const store = (of: Map<string, Archive>) =>
      JSON.stringify({ version: 1, archives: [...of.values()] });
    const content = store(archives);
    if (content === store(this.archives)) return;
    await mkdir(path.dirname(this.file), { recursive: true });
    const part = this.file + ".part";
    try {
      const handle = await open(part, "w", 0o600);
      try {
        await handle.writeFile(content);
        await handle.sync();
      } finally {
        await handle.close();
      }
      await rename(part, this.file);
    } catch (error) {
      await rm(part, { force: true });
      throw error;
    }
    this.archives = archives;
  }

  /** Undefined without an archive, null if none could have chapters. */
  private find(fileId: string) {
    const row = this.db
      .prepare(
        `SELECT item.name,item.kind,size,mtime,probe FROM media_file
         JOIN item ON item.id=item_id WHERE media_file.id=?`,
      )
      .get(fileId);
    if (!row) throw new HttpError(404, "not_found", "File not found");
    const info =
      row.kind === "stream" ? recording(String(row.name)) : undefined;
    if (!info) return null;
    const archive = archiveOf(this.archives.values(), info);
    if (!archive) return;
    if (!archive.chapters.length) return null;
    return {
      source: `${row.size}:${row.mtime}`,
      probe: row.probe === null ? null : String(row.probe),
      place: (durationMs: number | null) =>
        durationMs === null
          ? []
          : placeChapters(archive, info.start, durationMs, this.next(info)),
    };
  }
  /** When the next recording started. Its file can be gone by now. */
  private next({ channel, start }: Recording) {
    let next: number | undefined;
    for (const row of this.db
      .prepare("SELECT name FROM item WHERE kind='stream'")
      .iterate()) {
      const other = recording(String(row.name));
      if (
        other?.channel === channel &&
        other.start > start &&
        (next === undefined || other.start < next)
      )
        next = other.start;
    }
    return next;
  }

  /**
   * Usually nothing has asked for the duration of a recording before its first
   * play, so `metadata` may have to read the file. It is only called for a
   * recording that has an archive with chapters.
   */
  async chapters(
    fileId: string,
    metadata: () => Promise<Metadata>,
  ): Promise<StreamChapter[]> {
    let found = this.find(fileId);
    // Players ask once, so an empty answer must not come too early. An update
    // always ends: it has a time limit, never throws, and stops at shutdown.
    if (found === undefined && this.working) {
      await this.working;
      found = this.find(fileId);
    }
    if (!found) return [];
    const { durationMs } = await metadata();
    return found.place(durationMs);
  }
  /** Without reading the file, for a state of it that was read before. */
  cached(fileId: string, source: string): StreamChapter[] | undefined {
    const found = this.find(fileId);
    if (!found?.probe || found.source !== source) return;
    const chapters = found.place(
      (JSON.parse(found.probe) as Metadata).durationMs,
    );
    return chapters.length ? chapters : undefined;
  }
}
