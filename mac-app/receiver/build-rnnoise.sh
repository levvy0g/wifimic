#!/usr/bin/env bash
# Builds a universal (x86_64 + arm64) static librnnoise into third_party/rnnoise/{include,lib}.
# Source: xiph/rnnoise v0.2 release tarball (BSD-3-Clause), which includes the trained model.
# xiph publishes no checksum for it, so the SHA-256 is pinned here. It was checked once against
# the v0.2 git tag (all sources identical) and against https://media.xiph.org/rnnoise/models/
# (all 43 weight arrays identical).
set -euo pipefail
cd "$(dirname "$0")"

VER=0.2
SHA256=90fce4b00b9ff24c08dbfe31b82ffd43bae383d85c5535676d28b0a2b11c0d37
OUT=third_party/rnnoise
[[ -f $OUT/lib/librnnoise.a ]] && { echo "rnnoise $VER already built"; exit 0; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
curl -fsSL -o "$WORK/rnnoise.tgz" "https://github.com/xiph/rnnoise/releases/download/v$VER/rnnoise-$VER.tar.gz"
echo "$SHA256  $WORK/rnnoise.tgz" | shasum -a 256 -c - >/dev/null
tar -xzf "$WORK/rnnoise.tgz" -C "$WORK"
mkdir -p "$WORK/compat" && cp rnnoise-compat/os_support.h "$WORK/compat/"   # temp path: no spaces in CFLAGS

for ARCH in x86_64 arm64; do
  HOST=$([[ $ARCH == arm64 ]] && echo aarch64-apple-darwin || echo x86_64-apple-darwin)
  # v0.2's vec.h / vec_neon.h include os_support.h, which neither the release nor the git tag contain:
  # rnnoise-compat/ supplies it. arm64 uses the portable C path, the same code the x86_64 build runs,
  # so the tests on an Intel Mac cover both.
  EXTRA="-I$WORK/compat"
  if [[ $ARCH == arm64 ]]; then EXTRA+=" -DDISABLE_NEON"; fi
  B="$WORK/build-$ARCH"; mkdir -p "$B"
  (cd "$B" && "$WORK/rnnoise-$VER/configure" --host="$HOST" --prefix="$B/install" \
      --disable-shared --enable-static --disable-examples --disable-doc \
      CFLAGS="-arch $ARCH -O2 -mmacosx-version-min=11.0 $EXTRA" >"$B/build.log" 2>&1 \
   && make -s -j8 install >>"$B/build.log" 2>&1) || { echo "rnnoise $ARCH build failed:"; grep -E "error" "$B/build.log" | head; tail -5 "$B/build.log"; exit 1; }
done

mkdir -p "$OUT/lib" "$OUT/include"
lipo -create "$WORK"/build-{x86_64,arm64}/install/lib/librnnoise.a -output "$OUT/lib/librnnoise.a"
cp "$WORK/build-x86_64/install/include/rnnoise.h" "$OUT/include/"
cp "$WORK/rnnoise-$VER/COPYING" "$OUT/COPYING"
echo "rnnoise $VER -> $OUT/lib/librnnoise.a ($(lipo -archs "$OUT/lib/librnnoise.a"))"
