import type { FastifyRequest } from "fastify";
import { browserSeconds } from "./auth.js";
import { HttpError } from "./errors.js";

export const cookieName = "__Host-vokoma";
export function sessionCookie(token: string) {
  const seconds = token ? browserSeconds : 0;
  return `${cookieName}=${token}; Max-Age=${seconds}; Path=/; Secure; HttpOnly; SameSite=Strict`;
}

export function browserToken(request: FastifyRequest) {
  let token: string | undefined;
  for (const field of request.headers.cookie?.split(";") ?? []) {
    const [name, ...parts] = field.trim().split("=");
    if (name?.trim() !== cookieName) continue;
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

// A navigation normally offers HTML alongside several other types. A
// wildcard alone (the fetch default) must keep the JSON error contract.
export function acceptsHtml(accept?: string) {
  return accept?.split(",").some((entry) => {
    const [type, ...parameters] = entry.split(";");
    if (type?.trim().toLowerCase() !== "text/html") return false;
    const weight = parameters.find((part) => /^\s*q\s*=/i.test(part));
    if (!weight) return true;
    const quality = Number(weight.split("=")[1]);
    return quality > 0 && quality <= 1;
  });
}

// The parser, never a user-supplied JSON field, selects cookie issuance.
// A server predating browser support rejects this media type with 415.
export function parseLoginForm(request: FastifyRequest, body: string) {
  if (request.routeOptions.url !== "/api/auth/login")
    throw new HttpError(415, "unsupported_media_type", "Expected JSON");
  if (request.headers.authorization !== undefined)
    throw new HttpError(401, "unauthorized", "Multiple credentials");
  const fields = new URLSearchParams(body);
  if (fields.size !== 2 || !fields.has("username") || !fields.has("password"))
    throw new HttpError(400, "invalid_request", "Invalid login form");
  request.browserLogin = true;
  return {
    username: fields.get("username"),
    password: fields.get("password"),
    deviceName: "Browser",
    platform: "web",
  };
}
