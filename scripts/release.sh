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

# 고지 정합성 (#39): 빌드 스크립트의 의존성 버전이 README·THIRD-PARTY 에 그대로 적혀 있어야 한다
eval "$(grep -E '^FFMPEG=' scripts/build-ffmpeg.sh)"
for f in README.md packaging/THIRD-PARTY.txt; do
  grep -q "FFmpeg $FFMPEG " "$f" || { echo "$f 에 FFmpeg $FFMPEG 고지가 없음"; exit 1; }
  grep -q "dav1d $DAV1D" "$f" || { echo "$f 에 dav1d $DAV1D 고지가 없음"; exit 1; }
done
# 시험 (#37): 개인 파일이 필요한 시험은 건너뛴다. 실패가 하나라도 있으면 멈춘다
mkdir -p dist; swift test >dist/test.log 2>&1 || { grep -E "\.swift:[0-9]+: error" dist/test.log; echo "시험 실패 (dist/test.log)"; exit 1; }
grep -E "Executed [0-9]+ tests" dist/test.log | tail -1; rm -f dist/test.log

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
