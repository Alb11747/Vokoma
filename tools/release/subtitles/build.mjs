// Makes the subtitle renderer of the web player: node build.mjs <folder>
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { cpSync, mkdirSync, readFileSync, rmSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { build } from 'esbuild';

const here = path.dirname(fileURLToPath(import.meta.url));
const out = path.resolve(process.argv[2]);
const jassub = path.join(here, 'node_modules/jassub/dist');

// Neither may be in the image. JASSUB always imports `rvfc-polyfill`, which is
// under the GPL and which supported browsers do not need. `lfa-ponyfill` gets
// fonts from Google.
const replaced = {
  'rvfc-polyfill': '',
  'lfa-ponyfill': 'export const queryRemoteFonts = async () => [];',
};

rmSync(out, { recursive: true, force: true });
mkdirSync(out, { recursive: true });
const { metafile } = await build({
  absWorkingDir: here,
  entryPoints: { subtitles: 'player.js', worker: path.join(jassub, 'worker/worker.js') },
  outdir: out,
  bundle: true,
  format: 'esm',
  target: 'es2022',
  legalComments: 'inline',
  metafile: true,
  logLevel: 'warning',
  plugins: [
    {
      name: 'replaced',
      setup({ onResolve, onLoad }) {
        onResolve({ filter: /^(rvfc-polyfill|lfa-ponyfill)$/ }, ({ path }) => ({ path, namespace: 'replaced' }));
        onLoad({ filter: /.*/, namespace: 'replaced' }, ({ path }) => ({ contents: replaced[path] }));
      },
    },
  ],
});
const used = Object.keys(metafile.inputs);
assert.deepEqual(
  [...new Set(used.map((file) => /node_modules\/([^/]+)/.exec(file)?.[1]).filter(Boolean))].sort(),
  ['abslink', 'jassub', 'throughput'],
  'NOTICES must list every package in the bundle',
);

// Unchanged and in files of their own, so that anyone can replace them
// (LGPL-2.1, section 6). They belong to the published source archive: a new
// version needs a new one (README.md).
const sums = {
  'jassub-worker.wasm': '23652dc65e7d2e840362d83159a57aaec46693a58aed18d381dd8211d694b0b9',
  'jassub-worker-modern.wasm': '1f166680f96f894cda7968192e0c9cabf272b56c3711610b725de0bda299adb6',
};
for (const name of ['jassub-worker', 'jassub-worker-modern']) {
  for (const type of ['js', 'wasm']) cpSync(path.join(jassub, 'wasm', `${name}.${type}`), path.join(out, `${name}.${type}`));
}
for (const [name, sum] of Object.entries(sums)) {
  assert.equal(createHash('sha256').update(readFileSync(path.join(out, name))).digest('hex'), sum, name);
}
cpSync(path.join(jassub, 'default.woff2'), path.join(out, 'default.woff2'));
cpSync(path.join(here, 'NOTICES'), path.join(out, 'NOTICES'));
