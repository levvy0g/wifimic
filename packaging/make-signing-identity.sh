#!/usr/bin/env bash
# Creates a self-signed code signing identity for AirMic builds, once per build machine.
#
# Why: macOS ties Accessibility and Speech Recognition permissions to an app's code signature. An ad-hoc
# signature changes with every build, so each update loses those permissions. A fixed identity keeps the
# app's designated requirement ("this bundle id, signed by this certificate") the same across builds, so
# users grant the permissions once. It does not replace a Developer ID: Gatekeeper still treats the
# installer as unidentified.
#
# The key lives in its own keychain under ~/Library/Application Support/AirMic-Build (not in the repo,
# not in the login keychain). Keep a backup of that folder: a new key means one more permission reset.
set -euo pipefail
DIR="$HOME/Library/Application Support/AirMic-Build"
KC="$DIR/signing.keychain-db"
NAME="AirMic Self-Signed"
if [[ -f "$DIR/identity" ]]; then echo "already set up: $(cat "$DIR/identity")"; exit 0; fi

mkdir -p "$DIR" && chmod 700 "$DIR"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
openssl rand -hex 24 > "$DIR/keychain-password" && chmod 600 "$DIR/keychain-password"
PW=$(cat "$DIR/keychain-password")
P12PW=$(openssl rand -hex 16)

openssl req -x509 -newkey rsa:2048 -nodes -days 7300 -subj "/CN=$NAME" \
  -addext "keyUsage=critical,digitalSignature" -addext "extendedKeyUsage=critical,codeSigning" \
  -addext "basicConstraints=critical,CA:false" \
  -keyout "$WORK/key.pem" -out "$WORK/cert.pem" 2>/dev/null
openssl pkcs12 -export -legacy -inkey "$WORK/key.pem" -in "$WORK/cert.pem" -name "$NAME" \
  -passout "pass:$P12PW" -out "$WORK/id.p12"

security create-keychain -p "$PW" "$KC"
security set-keychain-settings "$KC"          # no auto-lock
security unlock-keychain -p "$PW" "$KC"
security import "$WORK/id.p12" -k "$KC" -P "$P12PW" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple: -s -k "$PW" "$KC" >/dev/null

HASH=$(openssl x509 -in "$WORK/cert.pem" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g')
echo "$HASH" > "$DIR/identity"
echo "created $NAME ($HASH) in $KC"
