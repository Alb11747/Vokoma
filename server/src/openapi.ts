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
  // The byte response bypasses JSON serialization; describe it explicitly for code generation.
  const image = doc.paths?.["/api/chat/images/{service}/{id}"]?.get;
  if (image)
    image.responses["200"] = {
      description: "Chat image",
      content: { "image/*": { schema: { type: "string", format: "binary" } } },
    };
  const contents = [
    doc.paths?.["/api/files/{fileId}/content"],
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
      route.responses = {
        ...route.responses,
        200: {
          description: "Full file",
          content: {
            "application/octet-stream": {
              schema: { type: "string", format: "binary" },
            },
          },
        },
        206: {
          description: "Partial file",
          content: {
            "application/octet-stream": {
              schema: { type: "string", format: "binary" },
            },
          },
        },
      };
    }
  }
  for (const [route, description] of [
    [doc.paths?.["/api/auth/logout"]?.post, "Device revoked"],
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
