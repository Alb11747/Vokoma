import { readFile, writeFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { buildApp } from "./app.js";
const app = await buildApp(
  {
    listen: { host: "127.0.0.1", port: 3000 },
    trustProxy: false,
    dataDirectory: ".",
    account: { username: "placeholder", passwordHash: "$argon2id$placeholder" },
    tokenSecret: "placeholder-secret-for-contract-generation",
    watched: { ignoreStartMinutes: 15, ignoreEndMinutes: 5 },
    copies: {
      device: "/dev/dri/renderD128",
      quality: 32,
      maxTotalGB: 60,
      minFreeGB: 100,
      keepHoursAfterDownload: 24,
      keepDays: 7,
    },
    previews: { maxTotalGB: 10, minFreeGB: 20 },
    roots: [],
  },
  { contractOnly: true },
);
try {
  const doc = app.swagger() as import("openapi-types").OpenAPIV3.Document;
  // Fastify validates the parsed form against the native login schema.
  // Document the two wire formats separately, reusing the credential limits.
  const login = doc.paths?.["/api/auth/login"]?.post;
  const body = login?.requestBody;
  const content = body && "content" in body ? body.content : undefined;
  const schema = content?.["application/json"]?.schema;
  const fields =
    schema && "properties" in schema ? schema.properties : undefined;
  if (!login || !content || !fields?.username || !fields.password)
    throw new Error("Expected inline native login credentials");
  content["application/x-www-form-urlencoded"] = {
    schema: {
      type: "object",
      additionalProperties: false,
      required: ["username", "password"],
      properties: { username: fields.username, password: fields.password },
    },
  };
  login.description =
    "Native JSON login returns tokens with 200 and rejects Origin and Fetch Metadata headers. Browser forms require Origin matching the configured HTTPS browserOrigin exactly. Successful forms replace any presented browser session and return 303 without tokens in the body.";
  login.responses["303"] = {
    description:
      "Browser forms only. Invalid credentials and rate limits redirect only when Accept explicitly permits text/html. Otherwise they return JSON with 401 or 429. Origin failures remain 403.",
    headers: {
      Location: {
        required: true,
        description:
          "Success redirects to /. Invalid credentials redirect to /login.html#invalid and rate limits to /login.html#limited.",
        schema: {
          type: "string",
          enum: ["/", "/login.html#invalid", "/login.html#limited"],
        },
      },
      "Set-Cookie": {
        description:
          "Success only. Sets the host-only __Host-vokoma cookie with Secure, HttpOnly, SameSite=Strict, Path=/ and a rolling 365-day lifetime. Error redirects leave the cookie unchanged.",
        schema: { type: "string" },
      },
    },
  };

  const schemes = doc.components?.securitySchemes;
  const session = doc.paths?.["/api/auth/session"]?.get;
  const sync = doc.paths?.["/api/sync"]?.post;
  const logout = doc.paths?.["/api/auth/logout"]?.post;
  const cookie = schemes?.browserSession;
  if (!schemes || !cookie || !("type" in cookie))
    throw new Error("Expected an inline browser cookie scheme");
  if (!session || !sync || !logout)
    throw new Error("Expected browser session and device-bound operations");
  cookie.description =
    "Use the session cookie without Authorization. Cookie-authenticated writes require an Origin matching the configured HTTPS browserOrigin exactly. GET and HEAD may omit Origin.";
  schemes.browserDevice = {
    type: "apiKey",
    in: "header",
    name: "X-Vokoma-Device",
    description:
      "The deviceId returned by GET /api/auth/session for this tab. A missing or mismatched ID returns 401 without applying changes or clearing the cookie.",
  };
  session.security = [{ browserSession: [] }];
  session.description =
    "Returns the current browser deviceId using the session cookie alone. Origin may be omitted on GET and HEAD. When present it must match browserOrigin exactly.";
  for (const operation of [sync, logout]) {
    // Schemes in one object are required together. Separate objects are alternatives.
    operation.security = [
      { bearerAuth: [] },
      { browserSession: [], browserDevice: [] },
    ];
    operation.description = [
      operation.description,
      operation === sync &&
        "Retry changes only for the same device. Never replay an old tab's changes under a replacement device ID.",
      "Native clients use bearer authentication. Browser clients must send the session cookie, X-Vokoma-Device and an Origin matching the configured HTTPS browserOrigin exactly.",
    ]
      .filter(Boolean)
      .join(" ");
  }
  // The byte response bypasses JSON serialization; describe it explicitly for code generation.
  const image = doc.paths?.["/api/chat/images/{service}/{id}"]?.get;
  if (image)
    image.responses["200"] = {
      description: "Chat image",
      content: { "image/*": { schema: { type: "string", format: "binary" } } },
    };
  const remux = doc.paths?.["/api/files/{fileId}/remux"]?.get;
  if (!remux) throw new Error("Missing browser remux operation");
  remux.responses["200"] = {
    description:
      "Fragmented MP4. Apply the first picture origin to part-local positions. A top-level free box prefixed VOK1 contains a JSON array of gaps {startMs,endMs} before the affected fragment.",
    headers: Object.fromEntries(
      Object.entries({
        "X-Vokoma-Revision": "Effective source revision",
        "X-Vokoma-Origin-Ms":
          "Original first picture presentation timestamp in MP4 milliseconds",
        "X-Vokoma-First-Ms":
          "Part-local first video presentation time in this response",
        "X-Vokoma-Duration-Ms": "Duration from original first picture",
        "X-Vokoma-Codecs": "MSE codecs parameter for video/mp4",
      }).map(([name, description]) => [
        name,
        { description, schema: { type: "string" as const } },
      ]),
    ),
    content: { "video/mp4": { schema: { type: "string", format: "binary" } } },
  };
  const direct = doc.paths?.["/api/files/{fileId}/content"];
  const contents = [
    direct,
    doc.paths?.["/api/copies/{copyId}/content"],
    doc.paths?.["/api/previews/{previewId}/content"],
  ];
  // GET and HEAD share one operation object; patch it once.
  for (const route of new Set(contents.flatMap((c) => [c?.get, c?.head]))) {
    if (route) {
      route.parameters = [
        ...(route.parameters ?? []),
        {
          in: "header",
          name: "Range",
          schema: { type: "string" },
          description:
            "One byte range. A header that does not parse or asks for several ranges is ignored. HEAD ignores Range.",
        },
      ];
      const binary = { schema: { type: "string", format: "binary" } } as const;
      const content: Record<string, typeof binary> = {
        "application/octet-stream": binary,
      };
      if (route === direct?.get || route === direct?.head)
        content["video/*"] = binary;
      route.responses = {
        ...route.responses,
        200: { description: "Full file", content },
        206: { description: "Partial file", content },
      };
    }
  }
  for (const [route, description] of [
    [logout, "Device revoked and browser cookie expired for cookie requests"],
    [doc.paths?.["/api/copies/{copyId}/saved"]?.post, "Noted"],
    [doc.paths?.["/api/copies/{copyId}"]?.delete, "Withdrawn"],
  ] as const)
    if (route)
      route.responses["204"] = {
        description: `${description}; no response body`,
      };
  const text = JSON.stringify(doc, null, 2) + "\n";
  const file = fileURLToPath(
    new URL("../../contracts/openapi.json", import.meta.url),
  );
  if (process.argv.includes("--check")) {
    if ((await readFile(file, "utf8")) !== text)
      throw new Error("contracts/openapi.json is stale. Run pnpm openapi.");
  } else await writeFile(file, text);
} finally {
  await app.close();
}
