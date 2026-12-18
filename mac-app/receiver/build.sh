#!/usr/bin/env bash
# Universal (x86_64 + arm64) airmic-receiver -> build/airmic-receiver
set -euo pipefail
cd "$(dirname "$0")"
./build-opus.sh
./build-rnnoise.sh
command -v go >/dev/null || { echo "Go not found (https://go.dev/dl/)"; exit 1; }

# cgo's ${SRCDIR} breaks on paths with spaces: build through a space-free symlink.
LINK="$(mktemp -d)/receiver"; ln -s "$PWD" "$LINK"; trap 'rm -rf "$(dirname "$LINK")"' EXIT
cd "$LINK"
mkdir -p build
for ARCH in x86_64 arm64; do
  GOARCH=$([[ $ARCH == arm64 ]] && echo arm64 || echo amd64)
  CGO_ENABLED=1 GOOS=darwin GOARCH=$GOARCH CC="clang -arch $ARCH" \
  CGO_CFLAGS="-O2 -mmacosx-version-min=13.0" CGO_LDFLAGS="-mmacosx-version-min=13.0" \
    go build -trimpath -ldflags="-s -w" -o "build/airmic-receiver-$ARCH" .
done
lipo -create build/airmic-receiver-{x86_64,arm64} -output build/airmic-receiver
rm build/airmic-receiver-{x86_64,arm64}

# Licenses of everything linked into the binary -> build/licenses (bundled into the app).
rm -rf build/licenses && mkdir -p build/licenses
cp third_party/opus/COPYING build/licenses/libopus.txt
cp third_party/rnnoise/COPYING build/licenses/rnnoise.txt
GOOS=darwin CGO_ENABLED=1 go list -deps -f '{{with .Module}}{{if not .Main}}{{.Path}} {{.Dir}}{{end}}{{end}}' . | sort -u |
while read -r MOD DIR; do
  F=$(ls "$DIR" | grep -m1 -iE '^(LICENSE|COPYING)') || { echo "no license file in $MOD"; exit 1; }
  cp "$DIR/$F" "build/licenses/$(echo "$MOD" | tr / _).txt"
done
echo "build/airmic-receiver ($(lipo -archs build/airmic-receiver))"
