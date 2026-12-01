// GPU 축소: NV12 CVPixelBuffer → 더 작은 NV12 CVPixelBuffer. Metal(MPS 쌍선형) 로 Y·CbCr 평면을 각각 줄인다.
// Zig 코어에서 C 함수로 부른다. Metal 은 Objective-C API 라 이 파일만 Objective-C 다.
#import <Metal/Metal.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>
#import <CoreVideo/CoreVideo.h>

typedef struct HiwScaler {
    void *device, *queue, *cache, *kernel;
} HiwScaler;

HiwScaler *hiw_scaler_create(void) {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) return NULL;
    HiwScaler *s = calloc(1, sizeof *s);
    s->device = (__bridge_retained void *)dev;
    s->queue = (__bridge_retained void *)[dev newCommandQueue];
    CVMetalTextureCacheRef cache = NULL;
    CVMetalTextureCacheCreate(NULL, NULL, dev, NULL, &cache);
    s->cache = cache;
    s->kernel = (__bridge_retained void *)[[MPSImageLanczosScale alloc] initWithDevice:dev];
    return s;
}

static id<MTLTexture> plane(HiwScaler *s, CVPixelBufferRef pb, size_t i, MTLPixelFormat f, CVMetalTextureRef *keep) {
    size_t w = CVPixelBufferGetWidthOfPlane(pb, i), h = CVPixelBufferGetHeightOfPlane(pb, i);
    if (CVMetalTextureCacheCreateTextureFromImage(NULL, (CVMetalTextureCacheRef)s->cache, pb, NULL, f, w, h, i, keep) != kCVReturnSuccess) return nil;
    return CVMetalTextureGetTexture(*keep);
}

/// 동기 실행 (끝날 때까지 기다림). 성공하면 0. 여러 스레드에서 동시에 불러도 된다 (명령 버퍼는 호출마다 새로).
int hiw_scaler_scale(HiwScaler *s, CVPixelBufferRef src, CVPixelBufferRef dst) {
    @autoreleasepool {
        OSType sf = CVPixelBufferGetPixelFormatType(src);
        BOOL ten = sf == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || sf == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange;
        CVMetalTextureRef k[4] = {0};
        id<MTLTexture> sy = plane(s, src, 0, ten ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm, &k[0]);
        id<MTLTexture> sc = plane(s, src, 1, ten ? MTLPixelFormatRG16Unorm : MTLPixelFormatRG8Unorm, &k[1]);
        id<MTLTexture> dy = plane(s, dst, 0, MTLPixelFormatR8Unorm, &k[2]);
        id<MTLTexture> dc = plane(s, dst, 1, MTLPixelFormatRG8Unorm, &k[3]);
        int rc = -1;
        if (sy && sc && dy && dc) {
            id<MTLCommandBuffer> cb = [(__bridge id<MTLCommandQueue>)s->queue commandBuffer];
            MPSImageLanczosScale *kern = (__bridge MPSImageLanczosScale *)s->kernel;
            [kern encodeToCommandBuffer:cb sourceTexture:sy destinationTexture:dy];
            [kern encodeToCommandBuffer:cb sourceTexture:sc destinationTexture:dc];
            [cb commit];
            [cb waitUntilCompleted];
            rc = cb.status == MTLCommandBufferStatusCompleted ? 0 : -2;
        }
        for (int i = 0; i < 4; i++) if (k[i]) CFRelease(k[i]);
        return rc;
    }
}
