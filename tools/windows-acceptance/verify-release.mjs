// Verifies a published release as the app's updater does: the signature of
// update.json with the public key in this repo, then the signed size and hash.
import {createHash, createPublicKey, verify} from 'node:crypto';
import {readFileSync} from 'node:fs';
import {join} from 'node:path';

const [dir, version] = process.argv.slice(2);
const key = createPublicKey(readFileSync(new URL('../release/update-public.pem', import.meta.url)));
const bytes = readFileSync(join(dir, 'update.json'));
if (!verify(null, bytes, key, readFileSync(join(dir, 'update.json.sig')))) throw Error('Invalid update signature');

const manifest = JSON.parse(bytes);
if (manifest.schema !== 1 || manifest.channel !== 'nightly' || manifest.version !== version) {
  throw Error('The signed manifest is for another release');
}
const {name, size, sha256} = manifest.assets.windows;
if (name !== `Vokoma-${version}-full.nupkg`) throw Error('Unexpected package name');
const file = readFileSync(join(dir, name));
if (file.length !== size || createHash('sha256').update(file).digest('hex') !== sha256) {
  throw Error('The package does not match the signed manifest');
}
console.log(`Signature valid, ${name} matches the signed SHA-256 ${sha256}`);
