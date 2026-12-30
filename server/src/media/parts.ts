import type { FastifyReply } from "fastify";
import { HttpError } from "../errors.js";
import { audioGap, type remux } from "./remux.js";

// Firefox can drain an entire unread Fetch. Bound the HTTP response itself,
// including MP4 metadata, rather than relying on TCP or MSE backpressure.
const bytes = 2 * 1024 * 1024;
type Source = NonNullable<Awaited<ReturnType<typeof remux>>> & {
  validate: () => Promise<void>;
  close: () => Promise<void>;
};
type Lease = {
  device: string;
  scope: string;
  abort: AbortController;
  source: Promise<Source>;
  busy: boolean;
  closing?: Promise<void>;
  timer?: NodeJS.Timeout;
  index: number;
  last?: Buffer;
  done: boolean;
  rest?: Buffer;
};
const conflict = () =>
  new HttpError(409, "transfer_changed", "Unexpected recording transfer");

const expired = () =>
  new HttpError(410, "transfer_expired", "Recording transfer expired");

async function advance(entry: Lease) {
  const source = await entry.source;
  const part = Buffer.allocUnsafe(bytes);
  let used = 0;
  while (used < bytes) {
    if (entry.abort.signal.aborted) throw expired();
    if (!entry.rest?.length) {
      const next = await source.stream.next();
      if (next.done) {
        entry.done = true;
        break;
      }
      entry.rest = next.value;
    }
    const n = entry.rest.copy(part, used);
    used += n;
    entry.rest = entry.rest.subarray(n);
  }
  entry.last = part.subarray(0, used);
  entry.index++;
}

export class RemuxParts {
  private entries = new Map<string, Lease>();

  constructor(private readonly idleMs = 120000) {}

  private release(id: string, entry: Lease) {
    return (entry.closing ??= this.dispose(id, entry));
  }

  private async dispose(id: string, entry: Lease) {
    clearTimeout(entry.timer);
    entry.abort.abort();
    try {
      // The opening request reports startup errors and closes failed opens.
      const source = await entry.source.catch(() => undefined);
      if (source) {
        try {
          await source.stream.return(undefined);
        } finally {
          await source.close();
        }
      }
    } finally {
      this.entries.delete(id);
    }
  }

  async close() {
    await Promise.all(
      Array.from(this.entries, ([id, entry]) => this.release(id, entry)),
    );
  }

  async send(
    reply: FastifyReply,
    device: string,
    scope: string,
    id: string,
    part: string,
    open: (signal: AbortSignal) => Promise<Source>,
  ) {
    let entry = this.entries.get(id);
    if (entry && (entry.device !== device || entry.scope !== scope))
      throw conflict();
    if (entry?.abort.signal.aborted) throw expired();
    if (part === "close") {
      if (entry) await this.release(id, entry);
      reply.code(204).send();
      return;
    }
    const index = Number(part);
    if (!entry) {
      if (index !== 0) throw expired();
      if (
        this.entries.size >= 16 ||
        Array.from(this.entries.values()).filter((e) => e.device === device)
          .length >= 4
      )
        throw new HttpError(
          429,
          "transfer_limit",
          "Too many recording transfers",
        );
      const abort = new AbortController();
      entry = {
        device,
        scope,
        abort,
        source: open(abort.signal),
        index: -1,
        done: false,
        busy: false,
      };
      this.entries.set(id, entry);
    }
    if (entry.busy)
      throw new HttpError(503, "transfer_busy", "Recording part in progress");
    if (index !== entry.index && (index !== entry.index + 1 || entry.done))
      throw conflict();
    const current = entry;
    current.busy = true;
    const serve = async () => {
      const source = await current.source;
      if (index === 0 && current.index === -1) current.rest = source.prefix;
      if (index !== current.index) {
        // Keep initial format errors terminal. Once playback has started,
        // leave room under the 30 s client deadline for shutdown (up to
        // 10 s) and a new producer. Never time a paused or replayed part.
        const deadline =
          index > 0
            ? setTimeout(() => current.abort.abort(), 12000)
            : undefined;
        try {
          await advance(current);
        } catch (error) {
          if (index === 0) throw error;
          // A changed file may itself have interrupted FFmpeg. Do not
          // translate the source validation error into a retry.
          if (!current.closing) await source.validate();
          // Not a lost producer: the client must ask for something else.
          if (error instanceof HttpError && error.code === audioGap)
            throw error;
          throw expired();
        } finally {
          clearTimeout(deadline);
        }
      }
      if (current.abort.signal.aborted) throw expired();
      await source.validate();
      if (current.abort.signal.aborted) throw expired();
      reply
        .headers(source.headers)
        .header("Cache-Control", "private, no-store")
        .header("X-Vokoma-Part", index + (current.done ? "/end" : "/more"))
        .send(current.last);
    };
    // The lease also bounds abandoned opens. Never advance on a duplicate.
    clearTimeout(entry.timer);
    entry.timer = setTimeout(
      () =>
        void this.release(id, current).catch((err) =>
          reply.log.error({ err }, "Remux cleanup failed"),
        ),
      this.idleMs,
    );
    try {
      await serve();
    } catch (error) {
      await this.release(id, entry);
      throw error;
    } finally {
      entry.busy = false;
    }
  }
}
