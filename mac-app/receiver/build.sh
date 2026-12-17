#!/usr/bin/env bash
# Universal (x86_64 + arm64) airmic-receiver -> build/airmic-receiver
set -euo pipefail
cd "$(dirname "$0")"
./build-opus.sh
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
echo "build/airmic-receiver ($(lipo -archs build/airmic-receiver))"
