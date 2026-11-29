# Hiw

Mac 네이티브 미디어 탐색기 (Apple Silicon, macOS 14+).

## 빌드

    scripts/build-ffmpeg.sh        # 처음 한 번: LGPL FFmpeg + dav1d → vendor/
    swift build -c release         # 개발 빌드
    scripts/build-app.sh           # build/Hiw.app (라이브러리 포함)
    scripts/release.sh vX.Y.Z      # zip + 태그 + GitHub 릴리즈 (main 에서)
