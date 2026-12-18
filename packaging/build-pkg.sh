#!/usr/bin/env bash
# Builds packaging/build/AirMic-v<version>.pkg: /Applications/AirMic.app + /Library/Audio/Plug-Ins/HAL/AirMic.driver.
# The version comes from mac-app/Info.plist (CFBundleShortVersionString).
#
#   AIRMIC_SERVER=https://<your-pages-project>.pages.dev packaging/build-pkg.sh
#
# Signing (packaging/signing.sh): a Developer ID if given, else the fixed self-signed identity from
# packaging/make-signing-identity.sh if this Mac has one, else ad-hoc. The installer itself is signed only
# with a Developer ID Installer certificate:
#   AIRMIC_SIGN_ID="Developer ID Application: Name (TEAMID)"
#   AIRMIC_INSTALLER_ID="Developer ID Installer: Name (TEAMID)"
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" mac-app/Info.plist)
OUT=packaging/build
source packaging/signing.sh

# The driver needs no stable identity (no permissions attach to it): Developer ID or ad-hoc.
make -C driver clean all SIGN="${AIRMIC_SIGN_ID:--}"
mac-app/build-app.sh
cp packaging/uninstall.sh mac-app/build/AirMic.app/Contents/Resources/
# The bundle changed: re-seal it.
airmic_codesign mac-app/build/AirMic.app

rm -rf "$OUT" && mkdir -p "$OUT/root-app/Applications" "$OUT/root-driver/Library/Audio/Plug-Ins/HAL"
ditto mac-app/build/AirMic.app "$OUT/root-app/Applications/AirMic.app"
ditto driver/build/AirMic.driver "$OUT/root-driver/Library/Audio/Plug-Ins/HAL/AirMic.driver"

# Not relocatable: Installer must not "upgrade" some other copy of AirMic.app found elsewhere on disk.
pkgbuild --analyze --root "$OUT/root-app" "$OUT/app.plist" >/dev/null
plutil -replace 0.BundleIsRelocatable -bool NO "$OUT/app.plist"

pkgbuild --root "$OUT/root-app" --component-plist "$OUT/app.plist" --install-location / \
  --scripts packaging/scripts-app --identifier io.github.levvy0g.airmic.app --version "$VERSION" \
  "$OUT/AirMic-app.pkg"
pkgbuild --root "$OUT/root-driver" --install-location / --scripts packaging/scripts \
  --identifier io.github.levvy0g.airmic.driver --version "$VERSION" "$OUT/AirMic-driver.pkg"

cat > "$OUT/distribution.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
  <title>AirMic</title>
  <options customize="never" require-scripts="true" hostArchitectures="x86_64,arm64"/>
  <domains enable_localSystem="true"/>
  <volume-check><allowed-os-versions><os-version min="13.0"/></allowed-os-versions></volume-check>
  <welcome file="welcome.html" mime-type="text/html"/>
  <choices-outline><line choice="default"><line choice="app"/><line choice="driver"/></line></choices-outline>
  <choice id="default"/>
  <choice id="app" visible="false"><pkg-ref id="io.github.levvy0g.airmic.app"/></choice>
  <choice id="driver" visible="false"><pkg-ref id="io.github.levvy0g.airmic.driver"/></choice>
  <pkg-ref id="io.github.levvy0g.airmic.app" version="$VERSION" onConclusion="none">AirMic-app.pkg</pkg-ref>
  <pkg-ref id="io.github.levvy0g.airmic.driver" version="$VERSION" onConclusion="none">AirMic-driver.pkg</pkg-ref>
</installer-gui-script>
XML
mkdir -p "$OUT/resources"
cat > "$OUT/resources/welcome.html" <<'HTML'
<html><body style="font-family:-apple-system;font-size:13px">
<h3>AirMic</h3>
<p>Use your phone as a wireless microphone for this Mac.</p>
<p>This installs the AirMic menu bar app and the AirMic audio device. Sound on this Mac
stops for about a second near the end, while the audio system restarts to load the device.</p>
<p>After installing, click the waveform icon in the menu bar and scan the QR code with your phone.
You only scan once: the phone remembers this Mac.</p>
</body></html>
HTML

PKG="$OUT/AirMic-v$VERSION.pkg"
productbuild --distribution "$OUT/distribution.xml" --resources "$OUT/resources" --package-path "$OUT" "$OUT/unsigned.pkg"
if [[ -n "${AIRMIC_INSTALLER_ID:-}" ]]; then
  productsign --sign "$AIRMIC_INSTALLER_ID" --timestamp "$OUT/unsigned.pkg" "$PKG" && rm "$OUT/unsigned.pkg"
else
  mv "$OUT/unsigned.pkg" "$PKG"
fi
echo "$PKG ($(du -h "$PKG" | cut -f1))"
