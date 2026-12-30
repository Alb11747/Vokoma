import { open, stat } from "node:fs/promises";
import { z } from "zod";
import { isMedia } from "./items.js";

const label = z
  .string()
  .min(1)
  .refine((value) => !value.includes("\0"));
const schema = z.strictObject({
  version: z.literal(1),
  recordings: z.array(
    z.strictObject({
      original_path: label,
      drive_path: label,
      relative_path: label.refine(
        (p) =>
          isMedia(p) &&
          !p.includes("\\") &&
          p.isWellFormed() &&
          p.split("/").every((segment) => segment && !segment.startsWith(".")),
      ),
      size_bytes: z.int().positive(),
      sha256: z.string().regex(/^[a-f0-9]{64}$/i),
      mtime_ns: z.string().regex(/^(0|[1-9]\d{0,18})$/),
    }),
  ),
});

export type Recording = {
  name: string;
  path: string;
  size: number;
  mtime: string;
  digest: string;
};
type Tree = Map<string, Map<string, Recording | "folder">>;
export type Inventory = { tree: Tree; current: () => Promise<boolean> };

// Only relative_path addresses bytes. The external verifier owns the digest and
// both provenance fields. Reject the entire snapshot on ambiguous names.
export async function inventory(file: string): Promise<Inventory> {
  await using handle = await open(file);
  const version = await handle.stat({ bigint: true });
  const bytes = await handle.readFile();
  const data = schema.parse(
    JSON.parse(new TextDecoder("utf8", { fatal: true }).decode(bytes)),
  );
  const tree: Tree = new Map();
  for (const row of data.recordings) {
    let folder = "";
    const parts = row.relative_path.split("/");
    for (const [index, name] of parts.entries()) {
      let entries = tree.get(folder);
      if (!entries) tree.set(folder, (entries = new Map()));
      const last = index === parts.length - 1;
      if (entries.has(name) && (last || entries.get(name) !== "folder"))
        throw new Error("Conflicting inventory entries");
      entries.set(
        name,
        last
          ? {
              name,
              path: row.relative_path,
              size: row.size_bytes,
              mtime: row.mtime_ns,
              digest: row.sha256.toLowerCase(),
            }
          : "folder",
      );
      folder = folder ? folder + "/" + name : name;
    }
  }
  // The verifier publishes by rename before removing the local file.
  // If that happened during enumeration, absence in this snapshot proves
  // nothing. Defer missing marks until the next consistent scan.
  return {
    tree,
    current: async () => {
      const now = await stat(file, { bigint: true });
      return (
        now.dev === version.dev &&
        now.ino === version.ino &&
        now.ctimeNs === version.ctimeNs
      );
    },
  };
}
