#!/usr/bin/env bash
set -euo pipefail
image=${1:?supply the image under test}
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
# Use the hosted runner's Chrome. Keep test dependencies outside the checkout.
npm install --prefix "$scratch" --ignore-scripts --no-audit --no-fund playwright-core@1.56.1
cp "$(dirname "$0")/smoke-web.mjs" "$scratch/"
cd "$scratch"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=player.test -addext subjectAltName=DNS:player.test -keyout key.pem -out cert.pem
mkdir media
ffmpeg -nostdin -loglevel error -f lavfi -i testsrc2=size=320x180:rate=24 \
  -t 20 -c:v libvpx -g 24 media/fixture-日本語.webm
node smoke-web.mjs "$image"
