#!/bin/sh
# Bundles the landing page's 3D hero into docs/hero-scene.js.
#
# The site is served as static files straight from docs/, with no build step
# on the server, so the bundle is committed. Only the parts of three.js the
# scene uses end up in it. Versions are pinned so a rebuild is reproducible.
set -eu

THREE_VERSION=0.187.0
ESBUILD_VERSION=0.25.10

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cd "$work"
npm init -y >/dev/null
npm install --silent --no-audit --no-fund "three@$THREE_VERSION" "esbuild@$ESBUILD_VERSION"
cp "$root/scripts/site/hero-scene.js" .

./node_modules/.bin/esbuild hero-scene.js \
  --bundle --format=esm --minify --target=es2020 \
  --legal-comments=eof \
  --outfile="$root/docs/hero-scene.js"

echo "Built docs/hero-scene.js ($(wc -c < "$root/docs/hero-scene.js" | tr -d ' ') bytes)"
