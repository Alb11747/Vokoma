import { z } from "zod";
import type { Series } from "../schemas.js";

export interface EpisodeMapping {
  malId: number;
  seriesKey: string;
  season: number;
  first: number;
  last: number;
  offset: number;
  confirmed: boolean;
}

export interface ProgressInput {
  malId: number;
  // Include other cours so conflicting local destinations are visible.
  mappings: readonly EpisodeMapping[];
  items: readonly { series?: Series; watched: boolean }[];
  // Caller scopes both values to this account and entry, and clears approval
  // on remapping or removal. Serialize runs and save each result before
  // the next run. Preserve the saved count when a result omits lastCount.
  // After a decrease, preview with approved=false. Only on explicit renewed
  // approval replace lastCount with that preview's remote count.
  approved: boolean;
  lastCount?: number;
  failures?: number;
  token: string;
  request: (request: {
    method: "GET" | "PATCH";
    path: string;
    headers: Record<string, string>;
    body?: string;
  }) => Promise<{ status: number; data?: unknown; retryAfter?: string }>;
}

function positive(n: number) {
  return Number.isSafeInteger(n) && n > 0;
}

function localProgress({ mappings, malId, items }: ProgressInput) {
  if (!positive(malId)) return "invalid-mapping";
  if (!mappings.some((m) => m.malId === malId)) return "missing-mapping";
  const watched = new Set<number>();
  for (const [index, m] of mappings.entries()) {
    if (
      !m.seriesKey.trim() ||
      !positive(m.malId) ||
      !positive(m.season) ||
      !positive(m.first) ||
      !positive(m.last) ||
      m.first > m.last ||
      !Number.isSafeInteger(m.offset) ||
      !positive(m.first + m.offset) ||
      !positive(m.last + m.offset)
    )
      return "invalid-mapping";
    if (m.malId !== malId) continue;
    if (m.confirmed !== true) return "unconfirmed";
    if (
      mappings.some(
        (other, i) =>
          i !== index &&
          other.seriesKey === m.seriesKey &&
          ((other.season === m.season &&
            other.first <= m.last &&
            m.first <= other.last) ||
            (other.malId === malId &&
              other.first + other.offset <= m.last + m.offset &&
              m.first + m.offset <= other.last + other.offset)),
      )
    )
      return "overlap";
    for (const { series, watched: seen } of items) {
      if (
        !seen ||
        series?.key !== m.seriesKey ||
        series.season !== m.season ||
        series.special !== undefined
      )
        continue;
      const episode = series.episode;
      if (
        episode !== undefined &&
        positive(episode) &&
        episode >= m.first &&
        episode <= m.last
      )
        watched.add(episode + m.offset);
    }
  }
  // Neither duplicate editions nor remote progress can bridge a gap.
  let count = 0;
  while (watched.has(count + 1)) count++;
  return { count, watched };
}

// All MAL wire details below (paths, fields, statuses, bearer auth and form
// encoding) are unverified assumptions from the unofficial v2 description:
// https://github.com/SuperMarcus/myanimelist-api-specification
// Only an injected fake implements this contract. Verify before live use.
const anime = z.object({
  id: z.int().positive(),
  num_episodes: z.int().nonnegative(),
  my_list_status: z
    .object({
      num_episodes_watched: z.int().nonnegative(),
      status: z.enum([
        "watching",
        "completed",
        "on_hold",
        "dropped",
        "plan_to_watch",
      ]),
      is_rewatching: z.boolean(),
    })
    .nullish(),
});

function pause(header: string | undefined, failures: number) {
  if (header) {
    const ms = /^\d+$/.test(header)
      ? Number(header) * 1000
      : Date.parse(header) - Date.now();
    if (Number.isSafeInteger(ms) && ms >= 0) return ms;
  }
  return 1000 * 2 ** Math.min(6, failures);
}

// The first preview covers all prior watches. Only the caller can approve that
// series. Every later run still reads immediately before advancing. A manual
// edit between GET and PATCH can race us, even with the verification read.
export async function animeProgress(options: {
  enabled?: boolean;
  load: () => ProgressInput;
}) {
  if (options.enabled !== true) return { kind: "disabled" } as const;
  let input: ProgressInput;
  try {
    input = options.load();
  } catch {
    return { kind: "blocked", reason: "load-failed" } as const;
  }
  const { malId, approved, token, request, failures = 0 } = input;
  let { lastCount } = input;
  const stop = (reason: string) =>
    ({ kind: "blocked", reason, lastCount }) as const;
  const local = localProgress(input);
  if (typeof local === "string") return stop(local);
  const { count, watched } = local;
  if (
    lastCount !== undefined &&
    (!Number.isSafeInteger(lastCount) || lastCount < 0)
  )
    return stop("invalid-count");
  if (!token || /[^!-~]/.test(token)) return stop("authorization");
  const path = `/v2/anime/${malId}`;
  const headers = { Authorization: `Bearer ${token}` };
  async function send(
    req: Parameters<typeof request>[0],
  ): ReturnType<typeof request> {
    try {
      return await request(req);
    } catch {
      // Exceptions may include credentials or follow a successful write.
      // Treat them as unavailable and always start the next run with GET.
      return { status: 503 };
    }
  }
  const read = () =>
    send({
      method: "GET",
      path: path + "?fields=num_episodes,my_list_status",
      headers,
    });
  function failure(status: number, retryAfter?: string) {
    if (status === 401 || status === 403) return stop("authorization");
    if (status === 429 || status === 408 || status >= 500)
      return {
        kind: "retry",
        retryMs: pause(retryAfter, failures),
        lastCount,
      } as const;
    return stop("request-failed");
  }
  const before = await read();
  if (before.status !== 200) return failure(before.status, before.retryAfter);
  const data = anime.safeParse(before.data).data;
  if (!data || data.id !== malId) return stop("invalid-response");
  const entry = data.my_list_status;
  if (!entry) return stop(lastCount === undefined ? "not-listed" : "removed");
  const remote = entry.num_episodes_watched;
  const total = data.num_episodes;
  if (lastCount !== undefined && remote < lastCount) {
    if (approved !== false) return stop("decreased");
  } else lastCount = remote;
  if (entry.status === "plan_to_watch" && remote > 0)
    return stop("plan_to_watch");
  if (entry.is_rewatching) return stop("rewatching");
  if (entry.status !== "watching" && entry.status !== "plan_to_watch")
    return stop(entry.status);
  if (total && (count > total || remote > total)) return stop("invalid-count");
  const preview = () =>
    ({
      kind: "preview",
      malId,
      lastCount,
      remote,
      priorWatches: [...watched].sort((a, b) => a - b),
    }) as const;
  if (count <= remote)
    return approved === true
      ? ({ kind: "unchanged", lastCount } as const)
      : { ...preview(), change: null };

  const status = count === total ? "completed" : "watching";
  const form = new URLSearchParams({ num_watched_episodes: String(count) });
  if (status !== entry.status) form.set("status", status);
  const change = {
    malId,
    remote,
    total,
    count,
    from: entry.status,
    status,
    body: form.toString(),
  };
  if (approved !== true) return { ...preview(), change };

  const write = await send({
    method: "PATCH",
    path: path + "/my_list_status",
    headers: {
      ...headers,
      "Content-Type": "application/x-www-form-urlencoded",
    },
    body: change.body,
  });
  // A timeout or server failure may follow a committed update. Remember
  // the attempt so a later manual reduction cannot look like new progress.
  if (write.status === 408 || write.status >= 500) lastCount = count;
  if (write.status < 200 || write.status >= 300)
    return failure(write.status, write.retryAfter);
  lastCount = count;
  const after = await read();
  if (after.status !== 200) return failure(after.status, after.retryAfter);
  const verified = anime.safeParse(after.data).data;
  if (!verified || verified.id !== malId) return stop("invalid-response");
  const result = verified.my_list_status;
  if (!result) return stop("removed");
  lastCount = Math.max(count, result.num_episodes_watched);
  if (result.num_episodes_watched < count) return stop("decreased");
  if (
    result.num_episodes_watched !== count ||
    result.status !== status ||
    result.is_rewatching ||
    verified.num_episodes !== total
  )
    return stop("changed");
  return { kind: "sent", lastCount, change } as const;
}
