import {
  mkdir,
  readFile,
  readdir,
  rename,
  rm,
  stat,
  utimes,
  writeFile,
} from "node:fs/promises";
import path from "node:path";
import { concurrencyLimit } from "../concurrency.js";
import { HttpError } from "../errors.js";
import { imageUrl } from "./assets.js";
import { request } from "./request.js";

function mime(bytes: Buffer) {
  if (bytes.subarray(0, 8).equals(Buffer.from("89504e470d0a1a0a", "hex")))
    return "image/png";
  if (/^GIF8[79]a/.test(bytes.toString("latin1", 0, 6))) return "image/gif";
  if (
    bytes.toString("latin1", 0, 4) === "RIFF" &&
    bytes.toString("latin1", 8, 12) === "WEBP"
  )
    return "image/webp";
  if (bytes.subarray(0, 3).equals(Buffer.from("ffd8ff", "hex")))
    return "image/jpeg";
}

export class Images {
  private downloads = concurrencyLimit(6);
  private disk = concurrencyLimit(1);
  private files = new Map<string, number>();
  private used = 0;
  constructor(
    private folder: string,
    private limit: number,
    private fetcher: typeof fetch,
    private warn: () => void,
  ) {}
  async start() {
    await mkdir(this.folder, { recursive: true });
    const entries = [];
    for (const name of await readdir(this.folder)) {
      if (!/^(twitch|badge|7tv|bttv|ffz)-[\w-]{1,80}\.(img|part)$/.test(name))
        continue;
      const file = path.join(this.folder, name);
      if (name.endsWith(".part")) await rm(file);
      else entries.push({ file, ...(await stat(file)) });
    }
    for (const { file, size } of entries.sort(
      (a, b) => a.mtimeMs - b.mtimeMs,
    )) {
      this.files.set(file, size);
      this.used += size;
    }
    await this.trim(0);
  }
  private async trim(extra: number) {
    for (const [file, size] of this.files) {
      if (this.used + extra <= this.limit) break;
      await rm(file, { force: true });
      this.files.delete(file);
      this.used -= size;
    }
  }
  async get(service: Parameters<typeof imageUrl>[0], id: string) {
    const url = imageUrl(service, id);
    const file = path.join(this.folder, service + "-" + id + ".img");
    const cached = await this.disk(async () => {
      const size = this.files.get(file);
      if (!size) return;
      try {
        const bytes = await readFile(file);
        const type = mime(bytes);
        if (!type || bytes.length !== size) {
          this.files.delete(file);
          this.used -= size;
          await rm(file, { force: true }).catch(this.warn);
          return;
        }
        const now = new Date();
        await utimes(file, now, now).catch(this.warn);
        this.files.delete(file);
        this.files.set(file, size);
        return { bytes, type };
      } catch (err) {
        if ((err as NodeJS.ErrnoException).code !== "ENOENT") throw err;
        this.files.delete(file);
        this.used -= size;
      }
    });
    if (cached) return cached;
    const result = await this.downloads(async () => {
      const image = await request(this.fetcher, url, {}, 2 * 1024 * 1024);
      if (!image?.type || image.type !== mime(image.bytes))
        throw new Error("Invalid image");
      return { type: image.type, bytes: image.bytes };
    }).catch(() => {
      throw new HttpError(404, "not_found", "Chat image unavailable");
    });
    await this.disk(async () => {
      const size = result.bytes.length;
      if (this.files.has(file) || size > this.limit) return;
      await this.trim(size);
      const part = file.replace(/\.img$/, ".part");
      await writeFile(part, result.bytes);
      await rename(part, file);
      this.files.set(file, size);
      this.used += size;
    }).catch(this.warn);
    return result;
  }
}
