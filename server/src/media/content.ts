import { once } from "node:events";
import { createHash } from "node:crypto";
import type { FastifyReply, FastifyRequest } from "fastify";
import type { BigIntStats } from "node:fs";
import type { FileHandle } from "node:fs/promises";
import { HttpError } from "../errors.js";
/**
 * Serves a file's bytes from Node. Takes ownership of `handle`.
 * Range follows RFC 9110: one byte range is honoured; a header that does not parse,
 * uses another unit or asks for several ranges is ignored and the whole file is sent.
 */
export async function sendContent(
  request: FastifyRequest,
  reply: FastifyReply,
  handle: FileHandle,
  remote = false,
  contentType:
    string | ((stat: BigIntStats) => string) = "application/octet-stream",
) {
  let transferred = false;
  try {
    // A path id survives replacement. Bind resumes to the open file instead,
    // including changes in place, without hashing multi-GB recordings on each seek.
    const stat = await handle.stat({ bigint: true });
    const size = Number(stat.size);
    const tag = createHash("sha256")
      .update(
        [stat.dev, stat.ino, stat.size, stat.mtimeNs, stat.ctimeNs].join(":"),
      )
      .digest("hex");
    const etag = `"${tag}"`;
    reply.header("ETag", etag);
    const validator = request.headers["if-range"];
    reply
      .header("Accept-Ranges", "bytes")
      .type(typeof contentType === "string" ? contentType : contentType(stat));
    let start = 0,
      end = size - 1,
      status = 200;
    // RFC 9110: Range applies to GET; HEAD describes the full representation.
    const match =
      request.method === "GET" &&
      request.headers.range &&
      (validator === undefined || validator === etag)
        ? /^bytes=(\d*)-(\d*)$/i.exec(request.headers.range.trim())
        : null;
    const first = match?.[1],
      last = match?.[2];
    // "bytes=-" and "bytes=5-2" are not valid range-specs, so they are ignored too.
    if (
      match &&
      (first || last) &&
      !(first && last && Number(last) < Number(first))
    ) {
      if (!first) {
        const suffix = Number(last);
        start = suffix === 0 ? size : Math.max(0, size - suffix);
      } else {
        start = Number(first);
        end = last ? Math.min(Number(last), size - 1) : size - 1;
      }
      if (!Number.isSafeInteger(start) || start >= size) {
        reply.header("Content-Range", `bytes */${size}`);
        throw new HttpError(416, "invalid_range", "Range not satisfiable");
      }
      status = 206;
      reply.header("Content-Range", `bytes ${start}-${end}/${size}`);
    }
    const length = Math.max(0, end - start + 1);
    reply.code(status).header("Content-Length", String(length));
    if (request.method === "HEAD" || length === 0) {
      reply.send();
      return;
    }
    const stream = handle.createReadStream({ start, end, autoClose: true });
    if (remote) {
      // A FUSE mount may accept open and fail on its first actual read.
      // Leave the bytes buffered for Fastify and avoid committing a 206.
      try {
        await once(stream, "readable");
        if (!stream.readableLength) throw new Error("Empty response");
      } catch {
        stream.destroy();
        reply
          .removeHeader("Content-Range")
          .removeHeader("ETag")
          .removeHeader("Accept-Ranges");
        throw new HttpError(
          503,
          "recording_unavailable",
          "Recording temporarily unavailable",
        );
      }
      if (reply.raw.destroyed) {
        stream.destroy();
        return;
      }
    }
    // If the file shrinks after stat, the stream ends early. Ending the response
    // normally would leave the client waiting for the promised bytes on a
    // kept-alive socket, so drop the connection instead.
    let sent = 0;
    stream.on("data", (chunk) => (sent += chunk.length));
    stream.on("end", () => {
      if (sent < length) reply.raw.destroy();
    });
    transferred = true;
    reply.send(stream);
  } finally {
    if (!transferred) await handle.close();
  }
}
