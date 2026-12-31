import Fastify, { LogController } from "fastify";
import swagger from "@fastify/swagger";
import {
  serializerCompiler,
  validatorCompiler,
  jsonSchemaTransform,
  type ZodTypeProvider,
} from "fastify-type-provider-zod";
import { z } from "zod";
import { readFileSync } from "node:fs";
import { mkdir, realpath } from "node:fs/promises";
import path from "node:path";
import type { Config } from "./config.js";
import { rootSchema } from "./config.js";
import { openDatabase } from "./db.js";
import { Chat } from "./chat/chat.js";
import { imageId, service } from "./chat/assets.js";
import { statusSchema, messageSchema } from "./chat/messages.js";
import { Passkeys } from "./passkeys.js";
import { Auth } from "./auth.js";
import {
  ingress,
  browserToken,
  passkeyPrefix,
  subtitlesRoute,
  cookieName,
  sessionCookie,
} from "./browser.js";
import { broadcast, broadcastSchema } from "./library/broadcast.js";
import {
  downloadCandidates,
  downloadCandidatesSchema,
} from "./library/download-candidates.js";
import { Files } from "./library/files.js";
import { Items, mediaType } from "./library/items.js";
import { Sync } from "./sync/sync.js";
import { probe } from "./media/probe.js";
import { Copies, settled, smallerCopyBytes } from "./media/copies.js";
import { Previews } from "./media/previews.js";
import { Archives } from "./streams/archives.js";
import type { Encoder } from "./media/ffmpeg.js";
import { Subtitles, styledTracks } from "./media/subtitles.js";
import { RemuxParts } from "./media/parts.js";
import { revision, remux, sourceRevision } from "./media/remux.js";
import { conversion, requestedAudio } from "./media/conversion.js";
import { sendContent } from "./media/content.js";
import { indexWeb } from "./web.js";
import { HttpError } from "./errors.js";
import { saveBenchmarkUpload } from "./diagnostics.js";
import {
  errorSchema,
  tokenSchema,
  loginSchema,
  fileSchema,
  copySchema,
  previewsSchema,
  streamChapterSchema,
  animeTitleSchema,
  listingSchema,
  benchmarkUploadSchema,
  syncRequestSchema,
  syncResponseSchema,
} from "./schemas.js";
// package.json sits one level above both src/ and dist/.
const { version } = JSON.parse(
  readFileSync(new URL("../package.json", import.meta.url), "utf8"),
) as { version: string };
declare module "fastify" {
  interface FastifyRequest {
    browser: boolean;
    deviceId: string;
    receivedAt: number;
  }
}
const statusCodes: Record<number, string> = {
  400: "invalid_request",
  401: "unauthorized",
  403: "forbidden",
  404: "not_found",
  413: "payload_too_large",
  415: "unsupported_media_type",
  416: "invalid_range",
  429: "rate_limited",
};
/** Real path of a location that may not exist yet: resolves the nearest existing ancestor. */
async function resolveDestination(target: string): Promise<string> {
  try {
    return await realpath(target);
  } catch (error) {
    const parent = path.dirname(target);
    if ((error as NodeJS.ErrnoException).code !== "ENOENT" || parent === target)
      throw error;
    return path.join(await resolveDestination(parent), path.basename(target));
  }
}
export async function buildApp(
  config: Config,
  options: {
    logger?: boolean;
    contractOnly?: boolean;
    webRoot?: string;
    /** Replaces the graphics chip in tests. */
    encoder?: Encoder;
    chatFetch?: typeof fetch;
  } = {},
) {
  const root =
    options.webRoot ??
    (process.env.VOKOMA_PACKAGED_WEB === "1" ? "/app/web" : undefined);
  const classify = await ingress(config, Boolean(root));
  const web =
    config.browserEnabled && root && !options.contractOnly
      ? await indexWeb(root)
      : undefined;
  const app = Fastify({
    logger: options.logger
      ? {
          redact: [
            "req.headers.authorization",
            "req.headers.cookie",
            'req.headers["x-vokoma-enrollment"]',
            'req.headers["x-vokoma-web-ingress"]',
            "req.rawHeaders",
            "req.body",
            "res.body",
            'res.headers["set-cookie"]',
            "res.headers.authorization",
          ],
        }
      : false,
    logController: new LogController({ disableRequestLogging: true }),
    trustProxy: config.trustProxy,
    bodyLimit: 16 * 1024,
  }).withTypeProvider<ZodTypeProvider>();
  app.setValidatorCompiler(validatorCompiler);
  app.setSerializerCompiler(serializerCompiler);
  await app.register(swagger, {
    openapi: {
      info: { title: "Vokoma M0 API", version },
      components: {
        securitySchemes: {
          bearerAuth: { type: "http", scheme: "bearer" },
          enrollmentCode: {
            type: "apiKey",
            in: "header",
            name: "X-Vokoma-Enrollment",
          },
          ceremony: {
            type: "apiKey",
            in: "cookie",
            name: "__Host-vokoma-ceremony",
          },
          browserSession: { type: "apiKey", in: "cookie", name: cookieName },
        },
      },
      security: [{ bearerAuth: [] }],
    },
    transform: jsonSchemaTransform,
  });
  if (!options.contractOnly) {
    // Media roots are read-only to this server. Refuse a data directory that
    // resolves inside one (directly or through a symlink) before creating
    // anything, since SQLite would write its files there.
    const data = await resolveDestination(path.resolve(config.dataDirectory));
    for (const root of config.roots) {
      const media = await realpath(root.path);
      if (data === media || data.startsWith(media + path.sep))
        throw new Error("Data directory must be outside media roots");
    }
    await mkdir(config.dataDirectory, { recursive: true });
  }
  const db = openDatabase(
    options.contractOnly
      ? ":memory:"
      : path.join(config.dataDirectory, "vokoma.sqlite"),
  );
  const auth = new Auth(db, config),
    items = new Items(db, config),
    files = new Files(config, db, items, app.log),
    sync = new Sync(db, items, files);
  /** Metadata of a file and the open file it was read from. */
  const readFile = async (
    fileId: string,
    localOnly = false,
    expected?: string,
    forBrowser = !!expected,
  ) => {
    const { row, handle, remote, stat } = await files.get(fileId, localOnly);
    try {
      const identityOf = (s: Awaited<ReturnType<typeof stat>>) =>
        "digest" in s
          ? s.digest
          : [s.dev, s.ino, s.size, s.mtimeNs, s.ctimeNs].join(":");
      const before = await stat();
      const identity = identityOf(before);
      const changed = () =>
        new HttpError(409, "source_changed", "Reload recording metadata");
      if (expected && sourceRevision(fileId, identity) !== expected)
        throw changed();
      // A new duration can change what counts as watched.
      const metadata = await probe(
        db,
        row,
        handle,
        () => items.publish(row.item_id),
        before,
        identity,
        forBrowser,
      );
      const after = await stat();
      // Growing recordings remain available to direct players. Metadata
      // carries the pre-probe identity, which a later remux must still match.
      if (expected && identityOf(after) !== identity) throw changed();
      const { size, mtimeNs } = after;
      return {
        metadata,
        identity,
        validate: async () => {
          // The verified overflow inventory is local. Never open the
          // mounted recording again merely to continue a transfer.
          if (remote) {
            const current = await files.source(fileId);
            if (!current.remote || current.identity !== identity)
              throw changed();
          } else if (identityOf(await stat()) !== identity) throw changed();
        },
        row,
        handle,
        remote,
        stat,
        source: `${size}:${mtimeNs}`,
        changedAt: Number(mtimeNs / 1_000_000n),
      };
    } catch (error) {
      await handle.close();
      throw error;
    }
  };
  // Even a job queued before a move must never scan a mounted recording.
  const readLocal = (id: string) => readFile(id, true);
  /** How a browser can play a file from `readFile`, if it needs help. */
  const conversionOf = (file: Awaited<ReturnType<typeof readFile>>) =>
    config.conversion.copy &&
    !file.remote &&
    Date.now() - file.changedAt >= settled
      ? conversion(file.metadata, sourceRevision(file.row.id, file.identity))
      : undefined;
  const copies = new Copies(
    config,
    db,
    files,
    readLocal,
    app.log,
    options.encoder,
  );
  const chat = new Chat(
    config,
    db,
    files,
    readFile,
    app.log,
    options.chatFetch ?? fetch,
  );
  const archives = new Archives(
    config,
    db,
    app.log,
    options.chatFetch ?? fetch,
  );
  const previews = new Previews(
    config,
    db,
    files,
    readLocal,
    app.log,
    chat,
    archives,
  );
  const parts = new RemuxParts();
  const subtitles = new Subtitles(
    config,
    // Any stored probe has the tracks, so none has to be made again.
    (id, revision) => readFile(id, true, revision, false),
    app.log,
  );
  // Before the server waits for open requests, which may wait for a whole file.
  app.addHook("preClose", () => subtitles.close());
  app.addHook("onClose", async () => {
    await parts.close();
    await Promise.all([
      copies.close(),
      previews.close(),
      chat.close(),
      archives.close(),
    ]);
    db.close();
  });
  app.setErrorHandler((error, request, reply) => {
    // Only HttpError and Fastify's own 4xx errors reach the client as such; any
    // other failure is a server fault, logged in full.
    const err = error as Error & { statusCode?: number; validation?: unknown };
    const status = err.validation
      ? 400
      : err instanceof HttpError
        ? err.statusCode
        : err.statusCode && err.statusCode >= 400 && err.statusCode < 500
          ? err.statusCode
          : 500;
    if (status >= 500) {
      if (request.routeOptions.url?.startsWith(passkeyPrefix))
        request.log.error("Passkey operation failed");
      else request.log.error({ err }, "Request failed");
    }
    reply.removeHeader("Content-Length");
    reply
      .code(status)
      .type("application/json")
      .send({
        error:
          err instanceof HttpError
            ? { code: err.code, message: err.message }
            : status >= 500
              ? { code: "internal_error", message: "Request failed" }
              : {
                  code: statusCodes[status] ?? "invalid_request",
                  message:
                    err.validation ||
                    request.routeOptions.url?.startsWith("/api/auth/")
                      ? "Invalid request"
                      : err.message,
                },
      });
  });
  app.decorateRequest("browser", false);
  app.addHook("onRequest", async (req, reply) => {
    reply.header("Cache-Control", "private, no-store");
    req.browser = classify(req);
    if (req.browser)
      reply
        .header("X-Content-Type-Options", "nosniff")
        .header("X-Frame-Options", "DENY")
        .header("Content-Security-Policy", "frame-ancestors 'none'");
  });
  app.setNotFoundHandler((req, reply) => {
    const asset = req.browser && web?.(req.method, req.url);
    if (asset)
      return reply
        .code(200)
        .header("Cache-Control", "private, no-store")
        .header("Content-Length", asset.size)
        .type(asset.type)
        .send(asset.body);
    return reply
      .code(404)
      .send({ error: { code: "not_found", message: "Not found" } });
  });
  const errors = {
    400: errorSchema,
    401: errorSchema,
    403: errorSchema,
    404: errorSchema,
    422: errorSchema,
    429: errorSchema,
    500: errorSchema,
  };
  app.decorateRequest("deviceId", "");
  app.decorateRequest("receivedAt", 0);
  const secured = async (request: import("fastify").FastifyRequest) => {
    const token = browserToken(request);
    if (token === undefined) {
      request.deviceId = await auth.authorize(request.headers.authorization);
      return;
    }
    if (!request.browser)
      throw new HttpError(401, "unauthorized", "Browser session required");
    const deviceId = auth.authorizeBrowser(token);
    // Cookies are shared across tabs. Bind the outbox and logout to the
    // device the tab opened, before even allowing renewal in onSend.
    const route = request.routeOptions.url;
    if (
      request.method === "POST" &&
      (route === "/api/sync" || route === "/api/auth/logout") &&
      request.headers["x-vokoma-device"] !== deviceId
    )
      throw new HttpError(401, "unauthorized", "Browser session changed");
    request.deviceId = deviceId;
  };
  app.addHook("onSend", async (request, reply, payload) => {
    if (request.deviceId && !reply.hasHeader("Set-Cookie")) {
      const token = browserToken(request);
      if (token && auth.renewBrowser(request.deviceId))
        reply.header("Set-Cookie", sessionCookie(token));
    }
    return payload;
  });
  app.get(
    "/api/server",
    {
      schema: {
        security: [],
        response: {
          200: z.object({
            name: z.string(),
            version: z.string(),
            apiVersion: z.number(),
          }),
        },
      },
    },
    async () => ({ name: "Vokoma", version, apiVersion: 1 }),
  );
  app.post(
    "/api/auth/login",
    {
      schema: {
        security: [],
        body: loginSchema,
        response: { 200: tokenSchema, ...errors },
      },
    },
    async (req) => auth.login(req.body, req.ip),
  );
  const keys =
    config.browserEnabled && config.browserOrigin
      ? new Passkeys(db, auth, config.browserOrigin)
      : undefined;
  const credential = z.looseObject({
    id: z.string().min(1).max(2048),
    rawId: z.string(),
    type: z.literal("public-key"),
    response: z.looseObject({ clientDataJSON: z.string() }),
  });
  const publicOptions = z.looseObject({ challenge: z.string() });
  app.post(
    passkeyPrefix + "register/options",
    {
      schema: {
        security: [{ enrollmentCode: [] }],
        body: z.strictObject({}),
        response: { 200: publicOptions, ...errors },
      },
    },
    async (req, reply) => ({ ...(await keys!.registerOptions(req, reply)) }),
  );
  app.post(
    passkeyPrefix + "register/verify",
    {
      schema: {
        security: [{ ceremony: [] }],
        body: credential,
        response: { 202: z.null(), ...errors },
      },
    },
    async (req, reply) => {
      await keys!.register(req, reply);
      reply.code(202).send(null);
    },
  );
  app.post(
    passkeyPrefix + "login/options",
    {
      schema: {
        security: [],
        body: z.strictObject({
          mode: z.enum(["signIn", "confirm", "cancelSetup"]),
        }),
        response: { 200: publicOptions, 204: z.null(), ...errors },
      },
    },
    async (req, reply) => {
      const result = await keys!.loginOptions(req, reply, req.body.mode);
      if (result) return { ...result };
      return reply.code(204).send(null);
    },
  );
  app.post(
    passkeyPrefix + "login/verify",
    {
      schema: {
        security: [{ ceremony: [] }],
        body: credential,
        response: { 204: z.null(), ...errors },
      },
    },
    async (req, reply) => {
      const replaced = await keys!.login(req, reply);
      if (replaced)
        await copies.sweep().catch((err) => {
          req.log.error({ err }, "Copy cleanup after browser login failed");
        });
      reply.code(204).send(null);
    },
  );
  app.get(
    "/api/auth/session",
    {
      preHandler: secured,
      schema: {
        security: [{ browserSession: [] }],
        response: { 200: z.object({ deviceId: z.string() }), ...errors },
      },
    },
    async (req) => {
      if (req.headers.authorization !== undefined)
        throw new HttpError(401, "unauthorized", "Browser session required");
      return { deviceId: req.deviceId };
    },
  );
  app.post(
    "/api/auth/refresh",
    {
      schema: {
        security: [],
        body: z.object({ refreshToken: z.string().min(1).max(512) }),
        response: { 200: tokenSchema, ...errors },
      },
    },
    async (req) => {
      if (browserToken(req) !== undefined)
        throw new HttpError(401, "unauthorized", "Multiple credentials");
      return auth.refresh(req.body.refreshToken);
    },
  );
  app.post(
    "/api/auth/logout",
    {
      preHandler: secured,
      schema: { response: { 204: z.null(), ...errors } },
      // Send cookie clearance before slow file cleanup can delay it past
      // a later sign-in. Once sent, report cleanup failures in the log.
      onResponse: async (req, reply) => {
        if (reply.statusCode !== 204 || req.headers.authorization !== undefined)
          return;
        try {
          await copies.sweep();
        } catch (err) {
          req.log.error({ err }, "Copy cleanup after browser logout failed");
        }
      },
    },
    async (req, reply) => {
      auth.revoke(req.deviceId);
      if (req.headers.authorization === undefined)
        reply.header("Set-Cookie", sessionCookie(""));
      else await copies.sweep();
      reply.code(204).send(null);
    },
  );
  app.get(
    "/api/roots",
    {
      preHandler: secured,
      schema: {
        response: {
          200: z.object({
            roots: z.array(rootSchema.omit({ path: true })),
            conversion: z
              .literal(true)
              .optional()
              .describe("A browser may ask for `conversion` of MKV and MP4."),
            subtitles: z
              .literal(true)
              .optional()
              .describe(
                "Present when file metadata can be asked for styled subtitles.",
              ),
          }),
          ...errors,
        },
      },
    },
    async () => ({
      roots: config.roots.map(({ id, name, kind }) => ({ id, name, kind })),
      ...(config.conversion.copy && { conversion: true as const }),
      ...(config.subtitles.enabled && { subtitles: true as const }),
    }),
  );
  app.get(
    "/api/roots/:rootId/entries",
    {
      preHandler: secured,
      schema: {
        params: z.object({ rootId: z.string() }),
        querystring: z.object({ path: z.string().default("") }),
        response: { 200: listingSchema, ...errors },
      },
    },
    async (req) => files.list(req.params.rootId, req.query.path),
  );
  app.put(
    "/api/anime-title",
    {
      preHandler: secured,
      schema: {
        description:
          "Apps only. Replace or clear the display title across folders for every current and future member of the parsed group and season, including specials. Returns 409 if the group or season changed.",
        body: animeTitleSchema,
        response: { 200: z.object({}), 409: errorSchema, ...errors },
      },
    },
    async (req) => {
      files.setAnimeTitle(req.body);
      return {};
    },
  );
  app.get(
    "/api/items/:itemId/download-candidates",
    {
      preHandler: secured,
      schema: {
        description:
          "Indexed episodes or recordings in this item's scope, including watched items for pending offline resets. Refresh file details before downloading.",
        params: z.object({ itemId: z.string() }),
        querystring: z.object({
          limit: z.coerce.number().int().min(1).max(100).default(50),
          cursor: z.string().min(1).max(256).optional(),
        }),
        response: { 200: downloadCandidatesSchema, ...errors },
      },
    },
    async (req) => {
      const result = downloadCandidates(
        db,
        config,
        items,
        files.offersCopies,
        req.params.itemId,
        req.query,
      );
      if (!result)
        throw new HttpError(404, "not_found", "No eligible download scope");
      return result;
    },
  );
  app.get(
    "/api/items/:itemId/broadcast",
    {
      preHandler: secured,
      schema: {
        params: z.object({ itemId: z.string() }),
        response: { 200: broadcastSchema, ...errors },
      },
    },
    async (req) => {
      const result = await broadcast(
        db,
        config,
        items,
        files,
        req.params.itemId,
      );
      if (!result)
        throw new HttpError(404, "not_found", "No verified broadcast");
      return result;
    },
  );
  app.get(
    "/api/files/:fileId",
    {
      preHandler: secured,
      schema: {
        params: z.object({ fileId: z.string() }),
        querystring: z.object({
          conversion: z
            .literal("1")
            .optional()
            .describe("Adds `conversion`. Only finds files on the local disk."),
          subtitles: z
            .literal("1")
            .optional()
            .describe(
              "Add the styled subtitles. Then only local files are read, and an archived one returns 404. Ignored unless `/api/roots` has `subtitles`.",
            ),
        }),
        response: { 200: fileSchema, ...errors },
      },
    },
    async (req, reply) => {
      reply.header("X-Vokoma-Parts", "1");
      const styled = config.subtitles.enabled && !!req.query.subtitles;
      const convert = !!req.query.conversion;
      const local =
        convert || styled
          ? await readFile(req.params.fileId, true, undefined, convert)
          : undefined;
      const file =
        local ??
        (await files.cachedOverflow(req.params.fileId)) ??
        (await readFile(req.params.fileId));
      if ("handle" in file) await file.handle.close();
      const { metadata, row, remote } = file;
      const item = items.get(row.item_id)!;
      const tracks = styled && local ? styledTracks(local) : undefined;
      return {
        ...metadata,
        ...(tracks && {
          subtitles: {
            revision: sourceRevision(req.params.fileId, file.identity),
            tracks,
          },
        }),
        remuxRevision: revision(metadata, file.identity),
        conversion: convert && local ? conversionOf(local) : undefined,
        itemId: item.id,
        rootId: item.root_id,
        folder: item.folder,
        smallerCopyBytes:
          files.offersCopies && !remote
            ? smallerCopyBytes(item.kind, metadata.sizeBytes, metadata)
            : null,
      };
    },
  );
  app.get(
    "/api/files/:fileId/chapters",
    {
      preHandler: secured,
      schema: {
        description:
          "Category changes of a recorded broadcast, in milliseconds of this file. Empty when Twitch has none, or when the recording does not fit its archive. Chapters inside a file are in its metadata.",
        params: z.object({ fileId: z.string() }),
        response: {
          200: z.object({ chapters: z.array(streamChapterSchema) }),
          ...errors,
          503: errorSchema,
        },
      },
    },
    async ({ params: { fileId } }) => ({
      chapters: await archives.chapters(fileId, async () => {
        const file =
          (await files.cachedOverflow(fileId)) ?? (await readFile(fileId));
        if ("handle" in file) await file.handle.close();
        return file.metadata;
      }),
    }),
  );
  app.get(
    "/api/files/:fileId/remux",
    {
      exposeHeadRoute: false,
      preHandler: secured,
      schema: {
        description:
          "Stream fragmented MP4 from an earlier keyframe. For bounded transfers prefix the millisecond start with p and pass part as UUID.index or UUID.close. Supply the revision from file metadata.",
        params: z.object({ fileId: z.string() }),
        querystring: z.object({
          startMs: z.string().regex(/^p?\d{1,12}$/),
          part: z
            .string()
            .regex(/^[a-f0-9-]{36}\.(0|[1-9]\d{0,9}|close)$/)
            .optional(),
          revision: z.string().regex(/^[a-f0-9]{64}$/),
          convert: z
            .string()
            .regex(/^copy\.\d{1,4}\.(copy|aac)$/)
            .optional()
            .describe(
              "For a file with `conversion`: copy.<audio stream index>.<copy or aac>. Needs part.",
            ),
        }),
        response: {
          ...errors,
          409: errorSchema,
          410: errorSchema,
          503: errorSchema,
        },
      },
    },
    async (req, reply) => {
      const { startMs, revision: pinned, part, convert } = req.query;
      if (startMs.startsWith("p") !== !!part || (convert && !part))
        throw new HttpError(400, "invalid_request", "Invalid part");
      if (part) {
        const [id, index] = part.split(".");
        const scope = JSON.stringify([
          req.params.fileId,
          pinned,
          startMs,
          ...(convert ? [convert] : []),
        ]);
        await parts.send(
          reply,
          req.deviceId,
          scope,
          id!,
          index!,
          async (signal) => {
            const file = await readFile(req.params.fileId, !!convert, pinned);
            try {
              const source = convert ? conversionOf(file) : undefined;
              const rev = convert
                ? source?.revision
                : revision(file.metadata, file.identity);
              if (!rev)
                throw new HttpError(
                  422,
                  "unsupported_remux",
                  "Unsupported recording",
                );
              const producer = await remux(
                reply,
                file.handle,
                file.metadata,
                rev,
                Number(startMs.slice(1)),
                file.remote,
                signal,
                source && {
                  source,
                  audio: requestedAudio(convert!, source),
                  stream: files.kindOf(file.row.id) === "stream",
                },
              );
              if (!producer) throw new Error("Missing remux producer");
              return {
                ...producer,
                validate: file.validate,
                close: () => file.handle.close(),
              };
            } catch (error) {
              await file.handle.close();
              throw error;
            }
          },
        );
        return reply;
      }
      const file = await readFile(req.params.fileId, false, req.query.revision);
      try {
        const rev = revision(file.metadata, file.identity);
        if (!rev)
          throw new HttpError(
            422,
            "unsupported_remux",
            "Expected H.264 8-bit MPEG-TS with AAC-LC audio and a usable clock",
          );
        await remux(
          reply,
          file.handle,
          file.metadata,
          rev,
          Number(req.query.startMs),
          file.remote,
        );
      } finally {
        await file.handle.close();
      }
      return reply;
    },
  );
  app.get(
    subtitlesRoute,
    {
      exposeHeadRoute: false,
      preHandler: secured,
      schema: {
        description:
          "One ASS track by its stream index, or `fonts`. The first request for a file makes the server read all of it and stays open until then; others join it, also after a dropped request. 409 means the file changed, 422 that this cannot be extracted, 503 to try again.",
        params: z.object({ fileId: z.string() }),
        querystring: z.object({
          revision: z.string().regex(/^[a-f0-9]{64}$/),
          part: z.string().regex(/^(fonts|0|[1-9]\d{0,4})$/),
        }),
        response: { ...errors, 409: errorSchema, 503: errorSchema },
      },
    },
    async (req, reply) => {
      if (!config.subtitles.enabled)
        throw new HttpError(404, "not_found", "Subtitles disabled");
      const { revision, part } = req.query;
      await subtitles.send(reply, req.params.fileId, revision, part);
      return reply;
    },
  );
  app.route({
    method: ["GET", "HEAD"],
    url: "/api/files/:fileId/content",
    preHandler: secured,
    schema: {
      params: z.object({ fileId: z.string() }),
      response: { ...errors, 416: errorSchema },
    },
    handler: async (req, reply) => {
      const file = await files.get(req.params.fileId);
      const { handle, remote, row } = file;
      await sendContent(req, reply, handle, remote, (stat) =>
        mediaType(
          row.path,
          row.size === Number(stat.size) &&
            row.mtime === (remote ? file.sourceMtime : stat.mtimeNs.toString())
            ? row.probe
            : null,
        ),
      );
      return reply;
    },
  });
  app.post(
    "/api/files/:fileId/copy",
    {
      preHandler: secured,
      schema: {
        description:
          "Asks for a smaller copy for this device, or joins one that is being made. Asking again is safe. 409 `copy_not_offered` if none can be made of this file, 503 `copies_unavailable` if the server cannot make any now.",
        params: z.object({ fileId: z.string() }),
        response: {
          200: copySchema,
          ...errors,
          409: errorSchema,
          503: errorSchema,
        },
      },
    },
    async (req) => copies.request(req.deviceId, req.params.fileId),
  );
  const copy = {
    params: z.object({ copyId: z.string() }),
    response: { 204: z.null(), ...errors },
  };
  app.get(
    "/api/copies/:copyId",
    {
      preHandler: secured,
      schema: {
        description:
          "404 if this device has not asked for the copy or it was deleted. Ask for it again then.",
        params: copy.params,
        response: { 200: copySchema, ...errors },
      },
    },
    async (req) => copies.status(req.deviceId, req.params.copyId),
  );
  app.route({
    method: ["GET", "HEAD"],
    url: "/api/copies/:copyId/content",
    preHandler: secured,
    schema: {
      params: copy.params,
      response: { ...errors, 416: errorSchema },
    },
    handler: async (req, reply) => {
      await sendContent(
        req,
        reply,
        await copies.content(req.deviceId, req.params.copyId),
      );
      return reply;
    },
  });
  app.post(
    "/api/copies/:copyId/saved",
    {
      preHandler: secured,
      schema: {
        description:
          "This device has the whole copy, so the server may delete it soon.",
        ...copy,
      },
    },
    async (req, reply) => {
      copies.saved(req.deviceId, req.params.copyId);
      reply.code(204).send(null);
    },
  );
  app.delete(
    "/api/copies/:copyId",
    {
      preHandler: secured,
      schema: {
        description:
          "This device does not want the copy any more. The server stops making it, or deletes it, unless another device wants it.",
        ...copy,
      },
    },
    async (req, reply) => {
      await copies.withdraw(req.deviceId, req.params.copyId);
      reply.code(204).send(null);
    },
  );
  const chatParams = z.object({ fileId: z.string() });
  app.get(
    "/api/files/:fileId/chat",
    {
      preHandler: secured,
      schema: {
        description:
          "Ask again while preparing. Retries start after five minutes and back off to once a day.",
        params: chatParams,
        response: { 200: statusSchema, ...errors },
      },
    },
    (req) => chat.status(req.params.fileId),
  );
  app.get(
    "/api/files/:fileId/chat/messages",
    {
      preHandler: secured,
      schema: {
        description:
          "Messages from fromMs inclusive to toMs exclusive (up to 300000 ms). Empty until ready.",
        params: chatParams,
        querystring: z.object({
          fromMs: z.coerce.number().int().nonnegative(),
          toMs: z.coerce.number().int().positive(),
        }),
        response: { 200: z.array(messageSchema), ...errors },
      },
    },
    (req) => chat.messages(req.params.fileId, req.query.fromMs, req.query.toMs),
  );
  app.get(
    "/api/chat/images/:service/:id",
    {
      preHandler: secured,
      schema: {
        params: z.object({ service, id: imageId }),
        response: { 200: z.unknown(), ...errors },
      },
    },
    async (req, reply) => {
      if (!config.chat?.rustlogUrl)
        throw new HttpError(404, "not_found", "Chat disabled");
      const image = await chat.images.get(req.params.service, req.params.id);
      return reply
        .header("X-Content-Type-Options", "nosniff")
        .type(image.type)
        .send(image.bytes);
    },
  );
  app.post(
    "/api/files/:fileId/previews",
    {
      preHandler: secured,
      schema: {
        description:
          "Images for the seek bar and the loudness of the audio tracks. The first request makes the server read the file, which takes minutes for a long recording and waits until it is finished. Ask again to see whether it is done. `failed` stays until the file changes or a week has passed.",
        params: z.object({ fileId: z.string() }),
        response: { 200: previewsSchema, ...errors },
      },
    },
    async (req) => previews.request(req.params.fileId),
  );
  app.route({
    method: ["GET", "HEAD"],
    url: "/api/previews/:previewId/content",
    preHandler: secured,
    schema: {
      description:
        "The sheets of images one after the other. Fetch single ones with a Range header. 404 when the server has made new ones or needed the space: ask for the file's previews again.",
      params: z.object({ previewId: z.string() }),
      response: { ...errors, 416: errorSchema },
    },
    handler: async (req, reply) => {
      await sendContent(
        req,
        reply,
        await previews.content(req.params.previewId),
      );
      return reply;
    },
  });
  app.post(
    "/api/diagnostics/benchmark",
    {
      // Authorize before the body is read, so only a signed-in device can
      // make the server buffer a large upload.
      onRequest: secured,
      // A results file from a long run; the default limit is for small JSON.
      bodyLimit: 16 * 1024 * 1024,
      schema: {
        body: benchmarkUploadSchema,
        response: {
          201: z.object({ name: z.string() }),
          ...errors,
          413: errorSchema,
        },
      },
    },
    async (req, reply) => {
      const name = await saveBenchmarkUpload(config.dataDirectory, req.body);
      req.log.info(
        { name, length: req.body.content.length },
        "Benchmark results uploaded",
      );
      reply.code(201);
      return { name };
    },
  );
  app.post(
    "/api/sync",
    {
      onRequest: [
        // Before the body: a slow upload must not make its changes look newer.
        async (request) => {
          request.receivedAt = Date.now();
        },
        // Also before the body, so only a signed-in device can send a large one.
        secured,
      ],
      bodyLimit: 1024 * 1024,
      schema: {
        description:
          "Sends this device's changes and returns every item and track preference that changed after `since`. Items are complete: replace the local copy, then apply unsent changes on top. Sending a change again is safe.",
        body: syncRequestSchema,
        response: { 200: syncResponseSchema, ...errors, 413: errorSchema },
      },
    },
    async (req) => {
      const token = browserToken(req);
      if (!token) return sync.run(req.deviceId, req.receivedAt, req.body);
      return sync.run(req.deviceId, req.receivedAt, req.body, () => {
        if (auth.authorizeBrowser(token) !== req.deviceId)
          throw new HttpError(401, "unauthorized", "Browser session changed");
      });
    },
  );
  await app.ready();
  if (!options.contractOnly)
    // Everything else must work without them.
    await Promise.all([
      copies
        .start()
        .catch((err) =>
          app.log.error({ err }, "Smaller copies are not offered"),
        ),
      chat.start().catch(() => app.log.error("Chat unavailable")),
      archives
        .start()
        .catch(() =>
          app.log.error("Stream chapters unavailable: unreadable archive file"),
        ),
      previews
        .start()
        .catch((err) => app.log.error({ err }, "Previews are not made")),
      subtitles
        .start()
        .catch((err) => app.log.error({ err }, "Subtitles are not extracted")),
    ]);
  return app;
}
