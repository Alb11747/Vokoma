import { readFile } from "node:fs/promises";
import { z } from "zod";
import { json } from "./request.js";

const hosts = {
  twitch: (id: string) =>
    `https://static-cdn.jtvnw.net/emoticons/v2/${id}/default/dark/2.0`,
  badge: (id: string) => `https://static-cdn.jtvnw.net/badges/v1/${id}/2`,
  "7tv": (id: string) => `https://cdn.7tv.app/emote/${id}/2x.webp`,
  bttv: (id: string) => `https://cdn.betterttv.net/emote/${id}/2x`,
  ffz: (id: string) => `https://cdn.frankerfacez.com/emote/${id}/1`,
};
export const service = z.enum(Object.keys(hosts) as (keyof typeof hosts)[]);
export const imageId = z.string().regex(/^[a-zA-Z0-9_-]{1,80}$/);
type Service = keyof typeof hosts;
export function imagePath(service: Service, id: string) {
  return imageId.safeParse(id).success
    ? `/api/chat/images/${service}/${id}`
    : null;
}
export function imageUrl(name: Service, id: string) {
  return hosts[name](imageId.parse(id));
}
export type Sets = { emotes: Map<string, string>; badges: Map<string, string> };
const empty = (): Sets => ({ emotes: new Map(), badges: new Map() });
const emote = z.object({
  id: z.union([z.string(), z.number()]),
  name: z.string(),
});
const channelEmotes = z.object({ emotes: z.array(emote) });
const better = emote.extend({ code: z.string() }).omit({ name: true });
const ffz = z.object({
  sets: z.record(z.string(), z.object({ emoticons: z.array(emote) })),
  default_sets: z.array(z.number()).optional(),
});
const helixBadges = z.object({
  data: z.array(
    z.object({
      set_id: z.string(),
      versions: z.array(z.object({ id: z.string(), image_url_1x: z.string() })),
    }),
  ),
});

// Each set ages independently. Keep a good result across service outages.
export class Assets {
  private cache = new Map<string, { expires: number; value: Promise<Sets> }>();
  constructor(
    private fetcher: typeof fetch,
    private credentials: string | undefined,
    private warn: (service: string) => void,
  ) {}
  private cached(key: string, load: () => Promise<Sets>) {
    const old = this.cache.get(key);
    if (old && old.expires > Date.now()) return old.value;
    const entry = {
      expires: Date.now() + 6 * 3600000,
      value: old?.value ?? Promise.resolve(empty()),
    };
    const fresh = load()
      .then((sets) => {
        entry.value = Promise.resolve(sets);
        return sets;
      })
      .catch(() => {
        this.warn(key.split("/")[0]!);
        entry.expires = Date.now() + 300000;
        return old?.value ?? empty();
      });
    // Serve stale sets throughout a refresh. A slow first load continues
    // in the background after the initial wait expires.
    if (!old)
      entry.value = new Promise((resolve) => {
        const timer = setTimeout(() => resolve(empty()), 2000);
        void fresh.then((value) => {
          clearTimeout(timer);
          resolve(value);
        });
      });
    this.cache.set(key, entry);
    return entry.value;
  }
  async sets(channel: string, room: string) {
    const loads: Promise<Sets>[] = [];
    function add(
      target: Map<string, string>,
      service: Service,
      name: string,
      id: string | number,
    ) {
      const path = imagePath(service, String(id));
      if (path) target.set(name, path);
    }
    for (const local of [false, true]) {
      const get = (url: string) => json(this.fetcher, url, {}, local);
      const suffix = local ? "/" + channel : "";
      if (!local || room) {
        loads.push(
          this.cached("bttv" + suffix, async () => {
            const data = await get(
              "https://api.betterttv.net/3/cached/" +
                (local ? "users/twitch/" + room : "emotes/global"),
            );
            if (data === undefined) return empty();
            const sets = empty();
            const items = local
              ? z
                  .object({
                    channelEmotes: z.array(better),
                    sharedEmotes: z.array(better),
                  })
                  .parse(data)
              : null;
            for (const item of items
              ? [...items.sharedEmotes, ...items.channelEmotes]
              : z.array(better).parse(data))
              add(sets.emotes, "bttv", item.code, item.id);
            return sets;
          }),
        );
        loads.push(
          this.cached("7tv" + suffix, async () => {
            const data = await get(
              "https://7tv.io/v3/" +
                (local ? "users/twitch/" + room : "emote-sets/global"),
            );
            if (data === undefined) return empty();
            const sets = empty();
            const items = local
              ? z.object({ emote_set: channelEmotes }).parse(data).emote_set
              : channelEmotes.parse(data);
            for (const item of items.emotes)
              add(sets.emotes, "7tv", item.name, item.id);
            return sets;
          }),
        );
      }
      loads.push(
        this.cached("ffz" + suffix, async () => {
          const raw = await get(
            "https://api.frankerfacez.com/v1/" +
              (local ? "room/" + channel : "set/global"),
          );
          if (raw === undefined) return empty();
          const data = ffz.parse(raw);
          const sets = empty();
          for (const [id, set] of Object.entries(data.sets)) {
            if (
              !local &&
              data.default_sets &&
              !data.default_sets.includes(Number(id))
            )
              continue;
            for (const item of set.emoticons)
              add(sets.emotes, "ffz", item.name, item.id);
          }
          return sets;
        }),
      );
    }
    if (this.credentials)
      loads.push(
        this.cached("twitch/" + channel, () => this.twitch(channel, room)),
      );
    const result = empty();
    for (const set of await Promise.all(loads)) {
      for (const [name, url] of set.emotes) result.emotes.set(name, url);
      for (const [name, url] of set.badges) result.badges.set(name, url);
    }
    return result;
  }
  private async twitch(channel: string, room: string) {
    const { clientId, clientSecret } = z
      .object({ clientId: z.string().min(1), clientSecret: z.string().min(1) })
      .parse(JSON.parse(await readFile(this.credentials!, "utf8")));
    const token = z.object({ access_token: z.string() }).parse(
      await json(this.fetcher, "https://id.twitch.tv/oauth2/token", {
        method: "POST",
        body: new URLSearchParams({
          client_id: clientId,
          client_secret: clientSecret,
          grant_type: "client_credentials",
        }),
      }),
    );
    const get = (path: string) =>
      json(this.fetcher, "https://api.twitch.tv/helix/" + path, {
        headers: {
          "Client-Id": clientId,
          Authorization: "Bearer " + token.access_token,
        },
      });
    const id =
      room ||
      z
        .object({ data: z.array(z.object({ id: z.string().regex(/^\d+$/) })) })
        .parse(await get("users?login=" + channel)).data[0]?.id;
    const sets = empty();
    for (const suffix of id
      ? ["/global", "?broadcaster_id=" + id]
      : ["/global"]) {
      const [badges, emotes] = await Promise.all([
        get("chat/badges" + suffix),
        get("chat/emotes" + suffix),
      ]);
      for (const set of helixBadges.parse(badges).data)
        for (const v of set.versions) {
          const badge = /\/badges\/v1\/([\w-]+)\//.exec(v.image_url_1x)?.[1];
          const path = badge && imagePath("badge", badge);
          if (path) sets.badges.set(set.set_id + "/" + v.id, path);
        }
      for (const item of z.object({ data: z.array(emote) }).parse(emotes)
        .data) {
        const path = imagePath("twitch", String(item.id));
        if (path) sets.emotes.set(item.name, path);
      }
    }
    return sets;
  }
}
