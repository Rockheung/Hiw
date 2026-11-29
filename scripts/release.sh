#!/bin/bash
# 사용: scripts/release.sh vX.Y.Z  →  빌드, zip, 태그, GitHub 릴리즈
set -euo pipefail
cd "$(dirname "$0")/.."
TAG="${1:?사용: scripts/release.sh vX.Y.Z}"
[[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "버전 형식은 vX.Y.Z"; exit 1; }
[[ "$(git branch --show-current)" == main ]] || { echo "main 에서 실행"; exit 1; }
[[ -z "$(git status --porcelain)" ]] || { echo "커밋하지 않은 변경이 있음"; exit 1; }
git fetch -q --tags origin
[[ "$(git rev-parse HEAD)" == "$(git rev-parse origin/main)" ]] || { echo "origin/main 과 다름"; exit 1; }
! git rev-parse -q --verify "refs/tags/$TAG" >/dev/null || { echo "태그 $TAG 가 이미 있음"; exit 1; }

scripts/build-app.sh "$TAG"
mkdir -p dist
ZIP="dist/Hiw-${TAG}-arm64.zip"
rm -f "$ZIP"
ditto -c -k --sequesterRsrc --keepParent build/Hiw.app "$ZIP"

git tag -a "$TAG" -m "Hiw $TAG"
git push -q origin "$TAG"
gh release create "$TAG" "$ZIP" --verify-tag --title "Hiw $TAG" --generate-notes --notes "$(cat <<'NOTES'
## 설치
Apple Silicon, macOS 14 이상. zip 을 풀어 Hiw.app 을 /Applications 로 옮기세요.
ad-hoc 서명이라 처음 실행이 차단됩니다: `xattr -dr com.apple.quarantine /Applications/Hiw.app`

FFmpeg 은 앱에 포함되어 있어 따로 설치할 필요가 없습니다 (LGPL, 라이선스는 Hiw.app/Contents/Resources/licenses).
NOTES
)"
