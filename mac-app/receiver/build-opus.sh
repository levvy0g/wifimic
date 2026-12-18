#!/usr/bin/env bash
# Builds a universal (x86_64 + arm64) static libopus into third_party/opus/{include,lib}.
# Source: official xiph release tarball, verified against xiph's published SHA-256.
set -euo pipefail
cd "$(dirname "$0")"

VER=1.5.2
SHA256=65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1
OUT=third_party/opus
[[ -f $OUT/lib/libopus.a && -f $OUT/COPYING ]] && { echo "libopus $VER already built"; exit 0; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
curl -fsSL -o "$WORK/opus.tgz" "https://downloads.xiph.org/releases/opus/opus-$VER.tar.gz"
echo "$SHA256  $WORK/opus.tgz" | shasum -a 256 -c - >/dev/null
tar -xzf "$WORK/opus.tgz" -C "$WORK"

for ARCH in x86_64 arm64; do
  HOST=$([[ $ARCH == arm64 ]] && echo aarch64-apple-darwin || echo x86_64-apple-darwin)
  B="$WORK/build-$ARCH"; mkdir -p "$B"
  (cd "$B" && "$WORK/opus-$VER/configure" --host="$HOST" --prefix="$B/install" \
      --disable-shared --enable-static --disable-doc --disable-extra-programs \
      CFLAGS="-arch $ARCH -O2 -mmacosx-version-min=11.0" >/dev/null && make -s -j8 install >/dev/null)
done

mkdir -p "$OUT/lib" "$OUT/include"
lipo -create "$WORK"/build-{x86_64,arm64}/install/lib/libopus.a -output "$OUT/lib/libopus.a"
cp -R "$WORK/build-x86_64/install/include/opus" "$OUT/include/"
cp "$WORK/opus-$VER/COPYING" "$OUT/COPYING"
echo "libopus $VER -> $OUT/lib/libopus.a ($(lipo -archs "$OUT/lib/libopus.a"))"
