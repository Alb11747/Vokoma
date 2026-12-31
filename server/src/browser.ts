import { timingSafeEqual } from "node:crypto";
import { readFile } from "node:fs/promises";
import type { Config } from "./config.js";
import type { FastifyRequest } from "fastify";
import { browserSeconds } from "./auth.js";
import { HttpError } from "./errors.js";

export const cookieName = "__Host-vokoma";
export function sessionCookie(token: string) {
  const seconds = token ? browserSeconds : 0;
  return `${cookieName}=${token}; Max-Age=${seconds}; Path=/; Secure; HttpOnly; SameSite=Strict`;
}

export function browserToken(request: FastifyRequest, key = cookieName) {
  let token: string | undefined;
  for (const field of request.headers.cookie?.split(";") ?? []) {
    const [name, ...parts] = field.trim().split("=");
    if (name?.trim() !== key) continue;
    const value = parts.join("=");
    if (token !== undefined || !/^[A-Za-z0-9_-]{43}$/.test(value))
      throw new HttpError(401, "invalid_token", "Invalid browser session");
    token = value;
  }
  if (token !== undefined && request.headers.authorization !== undefined)
    throw new HttpError(401, "unauthorized", "Multiple credentials");
  return token;
}

export function checkOrigin(request: FastifyRequest, expected?: string) {
  const { origin, "sec-fetch-site": site } = request.headers;
  const read = request.method === "GET" || request.method === "HEAD";
  if (
    !expected ||
    ((!read || origin !== undefined) && origin !== expected) ||
    (site !== undefined && site !== "same-origin" && !(read && site === "none"))
  )
    throw new HttpError(403, "forbidden", "Browser request refused");
}

export const sharedReads = new Set([
  "/api/server",
  "/api/auth/session",
  "/api/roots",
  "/api/roots/:rootId/entries",
  "/api/files/:fileId",
  "/api/files/:fileId/content",
]);
export const remuxRoute = "/api/files/:fileId/remux";
export const subtitlesRoute = "/api/files/:fileId/subtitles";
export const passkeyPrefix = "/api/auth/passkeys/";
const proofHeader = "x-vokoma-web-ingress";
const deny = (): never => {
  throw new HttpError(404, "not_found", "Not found");
};

// Decides for every request whether the website or an app sent it. Both use one
// address, so only the proof tells them apart. nginx adds it to website requests
// and leaves it out of app requests, replacing any copy the client sent. The
// container port is reachable from other containers, so neither the peer address
// nor Host shows that a request came through nginx.
export async function ingress(config: Config, packaged: boolean) {
  const origin = config.browserOrigin && new URL(config.browserOrigin);
  let proof: Buffer | undefined;
  if (config.browserEnabled) {
    if (!origin || !packaged || !config.browserIngressFile)
      throw new Error(
        "Browser access requires an origin, a web bundle and an ingress file",
      );
    const value = (await readFile(config.browserIngressFile, "utf8")).trim();
    if (
      !/^[\w-]{43}$/.test(value) ||
      Buffer.from(value, "base64url").toString("base64url") !== value
    )
      throw new Error("Invalid browser ingress file");
    proof = Buffer.from(value);
  }
  return (request: FastifyRequest) => {
    const { host, [proofHeader]: supplied } = request.headers;
    const route = request.routeOptions.url;
    const ceremony = route?.startsWith(passkeyPrefix);
    // Without a proof a request can only be an app's. This is also what closes
    // the website while the apps keep working: nginx stops sending the proof.
    if (supplied === undefined) {
      if (
        ceremony ||
        route === "/api/auth/session" ||
        browserToken(request) !== undefined ||
        request.headers["x-vokoma-enrollment"] !== undefined
      )
        deny();
      // These two hand out tokens without needing one, so a page must not
      // reach them. All other app routes need a token that no page has.
      if (
        (route === "/api/auth/login" || route === "/api/auth/refresh") &&
        (request.headers.origin !== undefined ||
          Object.keys(request.headers).some((name) =>
            name.startsWith("sec-fetch-"),
          ))
      )
        throw new HttpError(403, "forbidden", "Unavailable in a browser");
      return false;
    }
    // A request with the header is the website's or refused, never an app's,
    // even when the header is empty, wrong or repeated.
    if (
      !origin ||
      host !== origin.host ||
      !proof ||
      typeof supplied !== "string" ||
      !/^[\w-]{43}$/.test(supplied) ||
      !timingSafeEqual(proof, Buffer.from(supplied)) ||
      request.raw.rawHeaders.filter(
        (v, i) => i % 2 === 0 && v.toLowerCase() === "host",
      ).length !== 1
    )
      deny();
    if (request.headers.authorization !== undefined)
      throw new HttpError(401, "unauthorized", "Unexpected Authorization");
    if (
      request.headers["x-vokoma-enrollment"] !== undefined &&
      route !== passkeyPrefix + "register/options"
    )
      deny();
    const read = request.method === "GET" || request.method === "HEAD";
    if (!route) {
      if (!read || request.url.startsWith("/api/")) deny();
      return true;
    }
    if (
      !(read && sharedReads.has(route)) &&
      !(
        request.method === "GET" &&
        (route === remuxRoute || route === subtitlesRoute)
      ) &&
      !(
        request.method === "POST" &&
        (ceremony || route === "/api/auth/logout" || route === "/api/sync")
      )
    )
      deny();
    if (ceremony && request.url.includes("?")) deny();
    if (route !== "/api/server") checkOrigin(request, config.browserOrigin);
    return true;
  };
}
