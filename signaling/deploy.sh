#!/usr/bin/env bash
# Deploys AirMic signaling to Cloudflare (free plan):
#   1. Worker "airmic": hosts the Room Durable Object, no public address of its own
#   2. Pages project (pages/wrangler.toml name): phone page + /room proxy, at https://<name>.pages.dev
set -euo pipefail
cd "$(dirname "$0")"
WR=(npx --yes wrangler@4)
PROJECT=$(sed -n 's/^name *= *"\(.*\)"/\1/p' pages/wrangler.toml | head -1)

"${WR[@]}" deploy
rm -rf pages/dist && mkdir -p pages/dist
cp -R ../web/. pages/dist/ && cp pages/_worker.js pages/dist/
# Stamp the page's build id: open phone pages compare it with the live one and reload when it changed.
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' ../mac-app/Info.plist)-$(git rev-parse --short HEAD)$(git diff --quiet HEAD -- ../web || echo "-dirty")"
sed -i '' "s/__BUILD__/$BUILD/" pages/dist/index.html
cd pages
"${WR[@]}" pages project list 2>/dev/null | grep -qw "$PROJECT" \
  || "${WR[@]}" pages project create "$PROJECT" --production-branch main
"${WR[@]}" pages deploy --branch main --commit-dirty=true
echo "Phone page and signaling: https://$PROJECT.pages.dev"
