# Zig + async VideoToolbox decoding spike (2026-12-02)

Test code that is not part of the app. The measurements are summarized in the
[design section of the main README](../../README.md#measurements).

- `spike.zig`: reads packets with FFmpeg and submits them to VideoToolbox asynchronously, measuring throughput and CPU.
  Modes: `d` (decoder downscales), `n` (original size), `t`/`p` (VTPixelTransfer downscale), `g` (Metal downscale)
- `gpuscale.m`: NV12 downscale with Metal (MPS Lanczos). Metal is an Objective-C API, so Zig can't call it directly
- `hello.zig`: link check

## Build (Zig 0.17.1)

Zig 0.17 has no `@cImport`, so headers are translated ahead of time. **Translating everything at once stalls for
more than 10 minutes**, so translate in pieces:

    S=/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk   # C linking fails with the 27 SDK
    F=../../vendor/ffmpeg
    printf '#include <VideoToolbox/VideoToolbox.h>\n' > vt.h && SDKROOT=$S zig translate-c vt.h -lc > vt.zig
    printf '#include <libavformat/avformat.h>\n#include <libavcodec/avcodec.h>\n#include <sys/resource.h>\n#include <time.h>\n' > ff.h \
      && SDKROOT=$S zig translate-c ff.h -lc -I$F/include > ff.zig
    SDKROOT=$S zig build-exe spike.zig -cflags -fobjc-arc -- gpuscale.m -O ReleaseFast -lc -lobjc -L$F/lib \
      -lavformat -lavcodec -lavutil -framework VideoToolbox -framework CoreMedia -framework CoreFoundation \
      -framework CoreVideo -framework Metal -framework MetalPerformanceShaders -framework Foundation -rpath $F/lib
    ./spike <file> 1600 g
