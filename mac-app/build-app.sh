#!/usr/bin/env bash
# Builds build/AirMic.app (universal x86_64 + arm64) with the Go receiver bundled in Contents/Resources.
#   AIRMIC_SERVER=https://<your-pages-project>.pages.dev ./build-app.sh
set -euo pipefail
cd "$(dirname "$0")"
SERVER="${AIRMIC_SERVER:-http://localhost:8787}"
SDK="$(xcrun --show-sdk-path)"
APP=build/AirMic.app

./receiver/build.sh
rm -rf build/swift "$APP" && mkdir -p build/swift "$APP/Contents/MacOS" "$APP/Contents/Resources"
for ARCH in x86_64 arm64; do
  swiftc -O -parse-as-library -sdk "$SDK" -target "$ARCH-apple-macos13.0" \
    -module-name AirMic -o "build/swift/AirMic-$ARCH" AirMic/*.swift
done
lipo -create build/swift/AirMic-{x86_64,arm64} -output "$APP/Contents/MacOS/AirMic"
cp receiver/build/airmic-receiver "$APP/Contents/Resources/"
cp AppIcon.icns "$APP/Contents/Resources/"
cp -R receiver/build/licenses "$APP/Contents/Resources/Licenses"
sed "s|__AIRMIC_SERVER__|$SERVER|" Info.plist > "$APP/Contents/Info.plist"

# Ad-hoc signature (inner binary first). For distribution use a Developer ID: see docs/DEPLOY.md.
SIGN="${AIRMIC_SIGN_ID:--}"
OPTS=(--force --sign "$SIGN"); [[ $SIGN != - ]] && OPTS+=(--options runtime --timestamp)
codesign "${OPTS[@]}" "$APP/Contents/Resources/airmic-receiver"
codesign "${OPTS[@]}" "$APP"
echo "$APP  ($(lipo -archs "$APP/Contents/MacOS/AirMic"); server $SERVER)"
