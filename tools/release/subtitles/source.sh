#!/usr/bin/env bash
# Collects the source code of the WASM files that the web image contains:
#   bash source.sh <new folder>
# README.md beside it tells when and why. The result is always the same file.
set -euo pipefail
version=2.5.41
commit=ae525d4c82145532dfa131f83a88006a09215aeb
here=$(cd "$(dirname "$0")" && pwd)
out=${1:?name a new folder}
mkdir "$out"
cd "$out"
name=jassub-$version-source
git init --quiet "$name"
cd "$name"
git remote add origin https://github.com/ThaUnknown/jassub.git
git fetch --quiet --depth 1 origin "$commit"
git checkout --quiet FETCH_HEAD
[[ $(git rev-parse HEAD) == "$commit" ]]
# Not recursive: FreeType only needs its own submodule for debug logs.
git submodule --quiet update --init --depth 1
# These are the files in the npm package, so this is their source.
for file in jassub-worker jassub-worker-modern; do
  grep -q "$(sha256sum "src/wasm/$file.wasm" | cut -c1-64)" "$here/build.mjs"
done
{
  echo "JASSUB $commit"
  git submodule status | awk '{print $2, $1}'
} > SOURCES
# Media for JASSUB's own tests, which no build needs.
rm -rf test docs
find . -name .git -prune -exec rm -rf {} +
cp "$here/SOURCE.md" "$here/NOTICES" .
cd ..
tar --sort=name --owner=0 --group=0 --numeric-owner --mtime=2026-12-28T16:02:05Z -cf - "$name" | xz -T1 -9 > "$name.tar.xz"
rm -rf "$name"
sha256sum "$name.tar.xz" | tee "$name.tar.xz.sha256"
