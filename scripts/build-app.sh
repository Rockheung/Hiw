#!/bin/bash
# 사용: scripts/build-app.sh [버전]  →  build/Hiw.app (Apple Silicon, ad-hoc 서명)
# 버전을 생략하면 가장 최근 git 태그를 쓴다.
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="${1:-$(git describe --tags --abbrev=0 2>/dev/null || echo v0.0.0)}"
VERSION="${VERSION#v}"
BUILD="$(git rev-list --count HEAD)"
[[ -d vendor/ffmpeg/lib ]] || scripts/build-ffmpeg.sh
swift build -c release --arch arm64
BIN="$(swift build -c release --arch arm64 --show-bin-path)/Hiw"
APP=build/Hiw.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN" "$APP/Contents/MacOS/Hiw"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD/" packaging/Info.plist > "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
echo "$APP  v$VERSION ($BUILD)"
