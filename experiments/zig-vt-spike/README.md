# Zig + VideoToolbox 비동기 디코딩 시험 (2026-12-02)

앱에는 들어가지 않는 시험 코드. 측정 결과는 [README 설계 문서](../../README.md#측정-기록)에 정리.

- `spike.zig`: FFmpeg 로 패킷만 읽고 VideoToolbox 에 비동기로 넣어 처리량·CPU 측정. 모드 `d`(디코더가 축소) `n`(원본) `t`/`p`(VTPixelTransfer 축소) `g`(Metal 축소)
- `gpuscale.m`: Metal(MPS Lanczos) NV12 축소. Metal 은 Objective-C API 라 Zig 에서 직접 못 부른다
- `hello.zig`: 링크 확인용

## 빌드 (Zig 0.17.1)

Zig 0.17 은 `@cImport` 가 없다. 헤더를 미리 변환한다. **한꺼번에 변환하면 10분 넘게 멈추므로** 나눠서:

    S=/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk   # 27 SDK 는 C 링크가 실패
    F=../../vendor/ffmpeg
    printf '#include <VideoToolbox/VideoToolbox.h>\n' > vt.h && SDKROOT=$S zig translate-c vt.h -lc > vt.zig
    printf '#include <libavformat/avformat.h>\n#include <libavcodec/avcodec.h>\n#include <sys/resource.h>\n#include <time.h>\n' > ff.h \
      && SDKROOT=$S zig translate-c ff.h -lc -I$F/include > ff.zig
    SDKROOT=$S zig build-exe spike.zig -cflags -fobjc-arc -- gpuscale.m -O ReleaseFast -lc -lobjc -L$F/lib \
      -lavformat -lavcodec -lavutil -framework VideoToolbox -framework CoreMedia -framework CoreFoundation \
      -framework CoreVideo -framework Metal -framework MetalPerformanceShaders -framework Foundation -rpath $F/lib
    ./spike <파일> 1600 g
