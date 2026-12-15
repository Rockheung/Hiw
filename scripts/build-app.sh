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
# FFmpeg 라이브러리와 라이선스를 번들에 넣는다
mkdir -p "$APP/Contents/Frameworks" "$APP/Contents/Resources/licenses"
cp packaging/AppIcon.icns "$APP/Contents/Resources/"
cp -R packaging/ko.lproj "$APP/Contents/Resources/"     # 시스템 메뉴(파일·편집·보기…)를 한국어로
for lib in avformat avcodec avutil swscale swresample; do
  src=$(ls vendor/ffmpeg/lib/lib$lib.[0-9]*.dylib | grep -E "lib$lib\.[0-9]+\.dylib$")
  cp -L "$src" "$APP/Contents/Frameworks/"
done
cp vendor/ffmpeg/COPYING.LGPLv2.1 vendor/ffmpeg/COPYING.dav1d scripts/build-ffmpeg.sh packaging/THIRD-PARTY.txt "$APP/Contents/Resources/licenses/"
install_name_tool -delete_rpath "$PWD/vendor/ffmpeg/lib" "$APP/Contents/MacOS/Hiw"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD/" packaging/Info.plist > "$APP/Contents/Info.plist"
for f in "$APP"/Contents/Frameworks/*.dylib; do codesign --force --sign - "$f"; done
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
# 빌드 산출물은 '다음으로 열기' 목록에 올리지 않는다 (설치본 /Applications/Hiw.app 하나만 보이게)
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$PWD/$APP" 2>/dev/null || true
echo "$APP  v$VERSION ($BUILD)"
