import { readFile } from "node:fs/promises";
import { isIP } from "node:net";
import { z } from "zod";

export const rootSchema = z.object({
  id: z.string().min(1),
  name: z.string().min(1),
  kind: z.enum(["anime", "stream", "movie", "tv"]),
  path: z.string().min(1),
});
const absolutePath = z
  .string()
  .startsWith("/")
  .refine((value) => !value.includes("\0"));
const dnsName = (host: string) =>
  !isIP(host) &&
  host.length <= 253 &&
  host.includes(".") &&
  host
    .split(".")
    .every((label) => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label));
export const configSchema = z.object({
  listen: z
    .object({
      host: z.string().default("127.0.0.1"),
      port: z.number().int().min(1).max(65535).default(3000),
    })
    .default({ host: "127.0.0.1", port: 3000 }),
  // Passed to Fastify's trustProxy: the reverse proxy's address(es), so the login
  // limiter sees each client's address from X-Forwarded-For instead of the proxy's.
  trustProxy: z
    .union([z.boolean(), z.string(), z.array(z.string())])
    .default(false),
  // Compare Origin verbatim. Never infer it from proxy or request headers.
  browserOrigin: z
    .string()
    .refine(
      (value) =>
        value.startsWith("https://") &&
        URL.canParse(value) &&
        new URL(value).origin === value &&
        dnsName(new URL(value).hostname),
      "Expected a canonical HTTPS origin without a trailing slash",
    )
    .optional(),
  browserEnabled: z.boolean().optional(),
  browserIngressFile: absolutePath.optional(),
  dataDirectory: z.string().min(1),
  account: z.object({
    username: z.string().min(1),
    passwordHash: z.string().startsWith("$argon2id$"),
  }),
  tokenSecret: z.string().min(32),
  // The parts of a stream recording that may be missed without it counting as
  // unwatched: the waiting screen at the start and the goodbye at the end.
  watched: z
    .object({
      ignoreStartMinutes: z.number().min(0).default(15),
      ignoreEndMinutes: z.number().min(0).default(5),
    })
    .default({ ignoreStartMinutes: 15, ignoreEndMinutes: 5 }),
  // Smaller copies of streams, made for downloads on a phone.
  copies: z
    .object({
      // Without this device no copies are offered.
      device: z.string().min(1).default("/dev/dri/renderD128"),
      // The encoder's fixed quality. Lower is better and larger.
      quality: z.number().int().min(1).max(51).default(32),
      maxTotalGB: z.number().positive().default(60),
      minFreeGB: z.number().min(0).default(100),
      // After every phone that asked for a copy has saved it.
      keepHoursAfterDownload: z.number().min(0).default(24),
      // Otherwise.
      keepDays: z.number().positive().default(7),
    })
    .prefault({}),
  // What the server changes so that a browser can play more files.
  conversion: z
    .object({
      // Copy the picture of MKV and MP4 files and convert audio when needed.
      copy: z.boolean().default(false),
    })
    .prefault({}),
  chat: z
    .object({
      rustlogUrl: z
        .url({ protocol: /^https?$/ })
        .refine((value) => {
          const url = new URL(value);
          return !url.username && !url.password && !url.search && !url.hash;
        })
        .optional(),
      twitchCredentialsFile: z.string().min(1).optional(),
      maxTotalGB: z.number().positive().default(2),
      maxImagesMB: z.number().positive().default(250),
    })
    .optional(),
  // Asks Twitch, without an account, for the category changes of recorded
  // broadcasts.
  streamChapters: z.boolean().optional(),
  // Images for the seek bar.
  previews: z
    .object({
      maxTotalGB: z.number().positive().default(10),
      minFreeGB: z.number().min(0).default(20),
    })
    .prefault({}),
  // Styled subtitles with their fonts, for the web player.
  subtitles: z
    .object({
      enabled: z.boolean().default(false),
      maxTotalGB: z.number().positive().default(1),
    })
    .prefault({}),
  roots: z
    .array(
      rootSchema
        .extend({
          overflow: z
            .strictObject({
              mountPath: absolutePath,
              inventoryFile: absolutePath,
            })
            .optional(),
        })
        .refine(
          (root) => !root.overflow || root.kind === "stream",
          "Overflow requires a stream root",
        ),
    )
    .refine(
      (roots) => new Set(roots.map((r) => r.id)).size === roots.length,
      "Root IDs must be unique",
    ),
});
export type Config = z.infer<typeof configSchema>;
export async function loadConfig(file: string): Promise<Config> {
  const raw = JSON.parse(await readFile(file, "utf8"));
  // Only the overrides the container needs; everything else lives in the file.
  return configSchema.parse({
    ...raw,
    listen: {
      ...raw.listen,
      ...(process.env.VOKOMA_HOST && { host: process.env.VOKOMA_HOST }),
    },
    dataDirectory: process.env.VOKOMA_DATA_DIRECTORY ?? raw.dataDirectory,
    tokenSecret: raw.tokenSecretFile
      ? (await readFile(raw.tokenSecretFile, "utf8")).trim()
      : raw.tokenSecret,
  });
}
