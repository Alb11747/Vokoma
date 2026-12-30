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
export const passkeyPrefix = "/api/auth/passkeys/";
const proofHeader = "x-vokoma-web-ingress";
const deny = (): never => {
  throw new HttpError(404, "not_found", "Not found");
};

// The container port is reachable from other containers. Neither its peer
// address nor the public Host alone establishes that nginx handled a request.
export async function ingress(config: Config, packaged: boolean) {
  const origin = config.browserOrigin && new URL(config.browserOrigin);
  let proof: Buffer | undefined;
  if (config.browserEnabled) {
    if (
      !origin ||
      !config.nativeHost ||
      origin.hostname === config.nativeHost ||
      !packaged ||
      !config.browserIngressFile
    )
      throw new Error(
        "Browser access requires separate DNS names, a web bundle and an ingress file",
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
    const host = request.headers.host ?? "";
    const supplied = request.headers[proofHeader];
    const route = request.routeOptions.url;
    const reserved =
      origin &&
      host.split(":")[0]!.toLowerCase().replace(/\.+$/, "") === origin.hostname;
    const ceremony = route?.startsWith(passkeyPrefix);
    if (!reserved && supplied === undefined) {
      if (
        ceremony ||
        route === "/api/auth/session" ||
        browserToken(request) !== undefined ||
        request.headers["x-vokoma-enrollment"] !== undefined
      )
        deny();
      return false;
    }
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
      !(request.method === "GET" && route === remuxRoute) &&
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
