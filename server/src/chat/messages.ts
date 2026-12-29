import { z } from "zod";
import { chatSpikesSchema } from "../schemas.js";
import { imagePath, type Sets } from "./assets.js";
import { json } from "./request.js";

export const statusSchema = z.object({
  state: z.enum(["ready", "preparing", "none", "failed"]),
  chatSpikes: chatSpikesSchema,
  heatmap: z
    .array(z.int().nonnegative())
    .describe(
      "Counts in consecutive five-second bins starting at zero. Empty unless ready.",
    ),
});
const piece = z.object({
  text: z.string(),
  image: z
    .string()
    .nullable()
    .describe("Authenticated image path for an emote, otherwise null"),
});
export const messageSchema = z.object({
  id: z.string(),
  positionMs: z.int(),
  login: z.string(),
  displayName: z.string(),
  colour: z.string().nullable(),
  badges: z.array(z.object({ name: z.string(), image: z.string().nullable() })),
  pieces: z.array(piece),
  replyParent: z
    .object({
      id: z.string(),
      login: z.string(),
      displayName: z.string(),
      text: z.string(),
    })
    .nullable(),
  deleted: z.boolean(),
});
export type Status = z.infer<typeof statusSchema>;
export type Line = {
  id: string;
  positionMs: number;
  login: string;
  text: string;
  notice: string;
  tags: Record<string, string>;
  deleted: boolean;
};
const response = z.object({ messages: z.array(z.unknown()) });
const message = z.object({
  raw: z.string(),
  timestamp: z.string(),
  id: z.string().nullish(),
  username: z.string().nullish(),
  text: z.string().nullish(),
  displayName: z.string().nullish(),
  deleted: z.boolean().optional(),
});

const escapes: Record<string, string> = { s: " ", ":": ";", n: "\n", r: "\r" };
function parse(raw: string) {
  const tags: Record<string, string> = Object.create(null);
  if (raw.startsWith("@")) {
    const space = raw.indexOf(" ");
    for (const pair of raw.slice(1, space).split(";")) {
      const split = pair.indexOf("=");
      if (split > 0)
        tags[pair.slice(0, split)] = pair
          .slice(split + 1)
          .replace(/\\(.)/g, (_, c) => escapes[c] ?? c);
    }
    raw = raw.slice(space + 1);
  }
  const [, prefix, command, body] =
    /^(?::(\S+) +)?(\w+) [^:]*?(?: :(.*))?$/s.exec(
      raw.replace(/[\r\n]+$/, ""),
    ) ?? [];
  return { tags, command, body, prefix: prefix?.split("!")[0] };
}

export async function range(
  fetcher: typeof fetch,
  base: string,
  channel: string,
  from: number,
  to: number,
  offset: number,
  signal: AbortSignal,
) {
  const url = new URL(base.replace(/\/+$/, "") + "/channel/" + channel);
  url.searchParams.set("json", "true");
  url.searchParams.set("from", new Date(from).toISOString());
  url.searchParams.set("to", new Date(to).toISOString());
  const data = await json(fetcher, url, { signal }, true);
  const lines: Line[] = [],
    deleted: string[] = [];
  let skipped = 0;
  if (data !== undefined)
    for (const value of response.parse(data).messages) {
      const parsed = message.safeParse(value);
      if (!parsed.success) {
        skipped++;
        continue;
      }
      const row = parsed.data;
      const { tags, command, body, prefix } = parse(row.raw);
      const time = Date.parse(row.timestamp);
      if (!Number.isFinite(time) || !command) {
        skipped++;
        continue;
      }
      if (time < from || time >= to) continue;
      if (command === "CLEARMSG" && tags["target-msg-id"])
        deleted.push(tags["target-msg-id"]);
      if (!["PRIVMSG", "USERNOTICE", "NOTICE"].includes(command)) continue;
      const login =
        tags.login ||
        row.username ||
        (prefix?.includes(".") ? "" : prefix) ||
        "";
      const notice = tags["system-msg"] || "";
      const content = body ?? row.text ?? "";
      const text =
        content.startsWith("\x01ACTION ") && content.endsWith("\x01")
          ? content.slice(8, -1)
          : content;
      if (!notice && !text) continue;
      tags["display-name"] ||= row.displayName || login;
      lines.push({
        id: tags.id || row.id || String(time) + "-" + lines.length,
        positionMs: time - offset,
        login,
        notice,
        text,
        tags,
        deleted: !!row.deleted,
      });
    }
  return {
    skipped,
    lines: lines.sort((a, b) => a.positionMs - b.positionMs),
    deleted,
  };
}

export function render(line: Line, sets: Sets) {
  const { id, positionMs, login, text, tags, notice, deleted } = line;
  const pieces: z.infer<typeof piece>[] = [];
  const append = (text: string, image: string | null = null) => {
    if (!text) return;
    const last = pieces.at(-1);
    if (!image && last && !last.image) last.text += text;
    else pieces.push({ text, image });
  };
  if (notice) append(notice + (text ? " " : ""));
  // IRC offsets count Unicode code points, not UTF-16 code units.
  const chars = Array.from(text);
  const native = new Map<number, { end: number; image: string }>();
  for (const group of (tags.emotes ?? "").split("/")) {
    const [id, positions] = group.split(":");
    const image = imagePath("twitch", id ?? "");
    if (image && positions)
      for (const pos of positions.split(",")) {
        const [start, end] = pos.split("-").map(Number);
        if (
          start !== undefined &&
          end !== undefined &&
          end >= start &&
          end < chars.length
        )
          native.set(start, { end, image });
      }
  }
  const words = (value: string) => {
    for (const word of value.split(/(\s+)/))
      append(word, sets.emotes.get(word) ?? null);
  };
  let next = 0;
  for (const [start, { end, image }] of [...native].sort(([a], [b]) => a - b)) {
    if (start < next) continue;
    words(chars.slice(next, start).join(""));
    append(chars.slice(start, end + 1).join(""), image);
    next = end + 1;
  }
  words(chars.slice(next).join(""));
  const parent = tags["reply-parent-msg-id"];
  return {
    id,
    positionMs,
    login,
    displayName: tags["display-name"] || login,
    colour: tags.color || null,
    badges: (tags.badges || "")
      .split(",")
      .filter(Boolean)
      .map((name) => ({ name, image: sets.badges.get(name) ?? null })),
    pieces,
    replyParent: parent
      ? {
          id: parent,
          login: tags["reply-parent-user-login"] || "",
          displayName: tags["reply-parent-display-name"] || "",
          text: tags["reply-parent-msg-body"] || "",
        }
      : null,
    deleted,
  };
}
