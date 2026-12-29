import { createHash } from "node:crypto";
import type { LibraryKind } from "../sync/watched.js";
import type { Series } from "../schemas.js";

type Special = NonNullable<Series["special"]>;

const specialNames: Record<string, Special> = {
  ova: "ova",
  oad: "ova",
  ona: "ona",
  sp: "special",
  special: "special",
  extra: "extra",
  bonus: "extra",
  op: "opening",
  ncop: "opening",
  opening: "opening",
  ed: "ending",
  nced: "ending",
  ending: "ending",
};
const specialPattern = new RegExp(
  `(?:^|[ -])(${Object.keys(specialNames).join("|")})s?(?:[ -]*(\\d{1,3})(?:v\\d+)?)?(?=$| - )`,
  "i",
);
const seasonOnly = /^(?:season|s)[ ._-]*(\d{1,2})$/i;
const seasonEnd = /(?:^|[ -])(?:season|s) *(\d{1,2})$/i;
const numbered =
  /(?:^|[ -])(?:(?:s(\d{1,2}) *)?e(?:p(?:isode)?)? *|(\d{1,2})x)(\d{1,4}(?:\.\d+)?)(?:v\d+)?(?=$|[ -])/i;
// Try a delimited number before a leading one ("86 - 03" vs "03 - Fog").
const delimited = / +[-–—] +(\d{1,4}(?:\.\d+)?)(?:v\d+)?(?=$| - )/i;
const leading = /^(\d{1,4}(?:\.\d+)?)(?:v\d+)?(?=$| - )/i;

// Unmarked years and resolutions are ambiguous.
function isEpisode(value: string) {
  return !/^(?:19\d\d|20\d\d|480|576|720|1080|2160|4320)$/.test(value);
}

function clean(name: string) {
  return name
    .normalize("NFC")
    .replace(/\[(\d{1,3}(?:v\d+)?)\](?= *[[(]|$)/i, " - $1")
    .replace(/\[((?:19|20)\d{2})\]/g, "($1)")
    .replace(
      /\[((?:S\d{1,2})?E\d{1,4}|(?:OVA|ONA|SP|NCOP|NCED)\d*)\]/gi,
      " $1 ",
    )
    .replace(/\[[^\]]*\]/g, " ")
    .replace(
      /\((?:BD|Blu-?ray|WEB|DVD|Dual Audio|\d{3,4}p|[xh]\.?26[45]|HEVC|AV1|[a-f\d]{8})[^)]*\)/gi,
      " ",
    )
    .replace(/_/g, " ")
    .replace(/(?<!\d)\.|\.(?!\d)|\.(?=\d{3,4}[pi]\b)/gi, " ")
    .replace(
      / +(?:\d{3,4}[pi]|\d{3,4}x\d{3,4}|[xh]26[45]|HEVC|Blu-?ray|WEB-DL|[a-f\d]{8})\b.*/i,
      "",
    )
    .replace(/ +/g, " ")
    .replace(/ [-–—] *$/, "")
    .trim();
}

function titleBefore(name: string, index?: number) {
  return name.slice(0, index).replace(/[ –—-]+$/, "");
}

// Tags anywhere in the stem may identify an edition. Ignore a metadata
// block only when all its tokens are technical, so "[One 1080p]" still
// distinguishes a release from "[Two 1080p]".
const technicalToken =
  /^(?:\d{3,4}[pi]|\d{3,4}x\d{3,4}|[a-f\d]{8}|BD(?:Rip)?|Blu-?ray|WEB(?:-?(?:DL|Rip))?|DVD|(?:Dual|Multi)-Audio|[xh]\.?26[45]|HEVC|AV[1C]|Hi10P|(?:8|10|12)-?bit|HDR(?:10)?\+?|SDR|AAC|FLAC|Opus|DTS|AC3|EAC3|[257]\.1)$/i;

function releaseTags(name: string) {
  const tags: string[] = [];
  for (const match of name.matchAll(/\[([^\]]+)\]/g)) {
    const tag = match[1]!.trim();
    if (
      !tag ||
      seasonOnly.test(tag) ||
      numbered.exec(tag)?.[0] === tag ||
      specialPattern.exec(tag)?.[0] === tag ||
      /^\d{1,4}(?:\.\d+)?(?:v\d+)?$/i.test(tag) ||
      tag
        .replace(/\b(Dual|Multi) Audio\b/gi, "$1-Audio")
        .split(/[\s_+,/]+/)
        .filter(Boolean)
        .every((part) => technicalToken.test(part))
    )
      continue;
    tags.push(tag);
  }
  return tags;
}

export function parseSeries(
  rootId: string,
  kind: LibraryKind,
  path: string,
): Series | undefined {
  const slash = path.lastIndexOf("/");
  return seriesForItem({
    root_id: rootId,
    kind,
    folder: path.substring(0, slash),
    name: path.slice(slash + 1).replace(/\.[^.]+$/, ""),
  });
}

/** Indexed stems survive both missing files and archive extension changes. */
export function seriesForItem({
  root_id: rootId,
  kind,
  folder,
  name,
}: {
  root_id: string;
  kind: LibraryKind;
  folder: string;
  name: string;
}): Series | undefined {
  if (kind === "stream") return;
  const parents = folder ? folder.split("/") : [];
  const file = clean(name);
  if (!file) return;
  let season: number | undefined;
  let special: Special | undefined;

  // Only peel complete season/bonus components. The original spelling of
  // every other directory (including release tags) distinguishes editions.
  while (parents.length) {
    const folder = parents.at(-1)!;
    const match = seasonOnly.exec(folder);
    const bonus = specialPattern.exec(folder);
    if (match) season ??= Number(match[1]);
    else if (bonus?.[0] === folder)
      special ??= specialNames[bonus[1]!.toLowerCase()];
    else break;
    parents.pop();
  }
  const release = clean(parents.at(-1) ?? "");
  const suffix = seasonEnd.exec(release);
  if (suffix) season ??= Number(suffix[1]);
  const fallback = titleBefore(release, suffix?.index);

  // Once a delimited episode starts, later markers can be part of its
  // title ("03 - The Ending"). Keep leading numbers behind explicit
  // markers so numeric series titles like "86 S01E03" survive.
  let title = file;
  let episode: number | undefined;
  const explicit = numbered.exec(file);
  const bonus = specialPattern.exec(file);
  const separated = kind === "movie" ? null : delimited.exec(file);
  const first = !separated && kind !== "movie" ? leading.exec(file) : null;
  // A parent series folder supplies the title for "03 - The Ending".
  // Preserve numeric titles before explicit episode or special numbers.
  const episodeTitle =
    first &&
    fallback &&
    fallback !== first[1] &&
    !explicit &&
    !bonus?.[2] &&
    isEpisode(first[1]!);
  const marker = Math.min(
    explicit?.index ?? Infinity,
    bonus?.index ?? Infinity,
  );
  if (separated && separated.index < marker && isEpisode(separated[1]!)) {
    episode = Number(separated[1]);
    title = titleBefore(file, separated.index);
  } else if (bonus && bonus.index === marker && !episodeTitle) {
    special = specialNames[bonus[1]!.toLowerCase()];
    title = titleBefore(file, bonus.index);
    if (bonus[2]) episode = Number(bonus[2]);
  } else if (explicit) {
    if (explicit[1] || explicit[2]) season = Number(explicit[1] ?? explicit[2]);
    episode = Number(explicit[3]);
    title = titleBefore(file, explicit.index);
  } else if (first && isEpisode(first[1]!)) {
    episode = Number(first[1]);
    title = "";
  }
  const titleSeason = seasonEnd.exec(title);
  if (titleSeason) {
    season ??= Number(titleSeason[1]);
    title = titleBefore(title, titleSeason.index);
  }
  title ||= fallback;
  if (!title || /^(?:\d{3,4}[pi]|\d{3,4}x\d{3,4}|[a-f\d]{8})$/i.test(title))
    return;

  // A shared folder can contain multiple shows or movies. Include the
  // parsed title even below a release directory. JSON frames the parts.
  const tags = releaseTags(name);
  const parentTags = releaseTags(parents.at(-1) ?? "");
  const distinct =
    tags.every((tag, i) => tag === parentTags[i]) &&
    tags.length === parentTags.length
      ? []
      : tags;
  const key = createHash("sha256")
    .update(JSON.stringify([rootId, parents, title.toLowerCase(), ...distinct]))
    .digest("base64url");
  return {
    key,
    title,
    ...(season !== undefined && { season }),
    ...(episode !== undefined && { episode }),
    ...(special && { special }),
  };
}
