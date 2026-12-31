#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../../apps/client"
flutter pub get --enforce-lockfile
flutter build web --release --no-pub --no-web-resources-cdn

# Keep the browser database engine matched to the locked Dart bindings.
version=3.9.4
locked=$(awk '/^  sqlite3:$/ {found=1} found && /^    version:/ {print $2; exit}' pubspec.lock)
[[ "$locked" == "\"$version\"" ]] || { echo 'Update the SQLite WASM pin for pubspec.lock' >&2; exit 1; }
curl --fail --silent --show-error --location --proto '=https' \
  "https://github.com/simolus3/sqlite3.dart/releases/download/sqlite3-$version/sqlite3.wasm" \
  -o build/sqlite3.wasm
echo 'fec1762150ee9d59a31c164b3b045fdf03f21e11420cb23c6ab174170e7918ca  build/sqlite3.wasm' | sha256sum --check
cp build/sqlite3.wasm build/web/
cp build/sqlite3.wasm test/

# The renderer for styled subtitles, which the page loads only when it needs it.
npm ci --prefix ../../tools/release/subtitles --ignore-scripts --no-audit --no-fund
node ../../tools/release/subtitles/build.mjs build/web/subtitles
