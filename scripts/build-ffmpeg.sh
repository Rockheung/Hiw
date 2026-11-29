#!/bin/bash
# LGPL FFmpeg(공유 라이브러리) + dav1d(정적, BSD) 를 vendor/ffmpeg 에 빌드한다. Apple Silicon 전용.
# --enable-gpl / --enable-nonfree 를 쓰지 않는다.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"; SRC="$ROOT/vendor/src"; OUT="$ROOT/vendor/ffmpeg"; DEPS="$ROOT/vendor/deps"
FFMPEG=7.1.1; DAV1D=1.5.1
export MACOSX_DEPLOYMENT_TARGET=14.0
# 일부 Command Line Tools 는 최신 SDK 로 C 링크가 실패한다 → 26 SDK 가 있으면 사용
SDK26=$(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk 2>/dev/null || true)
[[ -n "$SDK26" ]] && export SDKROOT="$SDK26"
mkdir -p "$SRC"; cd "$SRC"
[[ -f ffmpeg-$FFMPEG.tar.xz ]] || curl -fLO https://ffmpeg.org/releases/ffmpeg-$FFMPEG.tar.xz
[[ -f dav1d-$DAV1D.tar.gz ]] || curl -fL -o dav1d-$DAV1D.tar.gz https://code.videolan.org/videolan/dav1d/-/archive/$DAV1D/dav1d-$DAV1D.tar.gz
shasum -a 256 -c "$ROOT/scripts/ffmpeg.sha256"
rm -rf dav1d-$DAV1D ffmpeg-$FFMPEG "$OUT" "$DEPS"
tar xf dav1d-$DAV1D.tar.gz; tar xf ffmpeg-$FFMPEG.tar.xz
[[ -x "$ROOT/vendor/venv/bin/meson" ]] || { python3 -m venv "$ROOT/vendor/venv"; "$ROOT/vendor/venv/bin/pip" -q install meson ninja; }
export PATH="$ROOT/vendor/venv/bin:$PATH"
(cd dav1d-$DAV1D && meson setup build --prefix="$DEPS" --libdir=lib --buildtype=release --default-library=static \
   -Denable_tools=false -Denable_tests=false >/dev/null && ninja -C build install >/dev/null)
(cd ffmpeg-$FFMPEG && PKG_CONFIG_LIBDIR="$DEPS/lib/pkgconfig" ./configure --prefix="$OUT" --install-name-dir=@rpath \
   --arch=arm64 --cc="xcrun clang" --enable-shared --disable-static --disable-programs --disable-doc \
   --disable-autodetect --disable-avdevice --disable-postproc --disable-network \
   --enable-videotoolbox --enable-audiotoolbox --enable-zlib --enable-bzlib --disable-iconv \
   --enable-libdav1d --pkg-config-flags=--static >configure.log && make -j"$(sysctl -n hw.ncpu)" >make.log && make install >/dev/null)
grep -E "^License:" ffmpeg-$FFMPEG/configure.log
cp ffmpeg-$FFMPEG/COPYING.LGPLv2.1 "$OUT/"; cp dav1d-$DAV1D/COPYING "$OUT/COPYING.dav1d"
echo "완료: $OUT"
