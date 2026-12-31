import { createReadStream } from "node:fs";
import { lstat, readdir } from "node:fs/promises";
import path from "node:path";

const types = new Map([
  [".html", "text/html; charset=utf-8"],
  [".js", "text/javascript; charset=utf-8"],
  [".wasm", "application/wasm"],
  [".json", "application/json"],
  [".otf", "font/otf"],
  [".ttf", "font/ttf"],
  [".woff2", "font/woff2"],
  [".bin", "application/octet-stream"],
  [".frag", "application/octet-stream"],
]);

// The image owns this tree. Never resolve a URL against the filesystem or
// search the writable data directory. Skip symlinks even inside the bundle.
export async function indexWeb(root: string) {
  const files = new Map<string, { file: string; type: string; size: number }>();
  async function visit(directory: string, prefix: string) {
    for (const entry of await readdir(directory, { withFileTypes: true })) {
      const name = entry.name;
      if (name.startsWith(".") || name === "api") continue;
      const file = path.join(directory, name);
      const url = prefix + encodeURIComponent(name);
      if (entry.isDirectory()) await visit(file, url + "/");
      if (!entry.isFile()) continue;
      const type =
        name === "NOTICES"
          ? "text/plain; charset=utf-8"
          : types.get(path.extname(name));
      if (type) files.set(url, { file, type, size: (await lstat(file)).size });
    }
  }
  if ((await lstat(root)).isDirectory()) await visit(root, "/");
  return (method: string, url: string) => {
    if (method !== "GET" && method !== "HEAD") return;
    const pathname = url.split("?", 1)[0]!;
    const asset = files.get(pathname === "/" ? "/index.html" : pathname);
    if (!asset) return;
    return {
      ...asset,
      body: method === "GET" ? createReadStream(asset.file) : undefined,
    };
  };
}
