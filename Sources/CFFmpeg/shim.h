#pragma once
#include <errno.h>
#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libswscale/swscale.h>
#include <libswresample/swresample.h>
#include <libavutil/avutil.h>
#include <libavutil/opt.h>
#include <libavutil/display.h>
#include <libavutil/audio_fifo.h>
#include <libavutil/channel_layout.h>
#include <libavutil/samplefmt.h>
#include <libavutil/pixdesc.h>
#include <libavutil/hwcontext.h>
#include <libavcodec/videotoolbox.h>

/* Swift 로 가져오지 못하는 매크로들 */
static const int hiw_AVERROR_EOF = AVERROR_EOF;
static const int hiw_AVERROR_EAGAIN = AVERROR(EAGAIN);
static const int64_t hiw_NOPTS = AV_NOPTS_VALUE;

/* 하드웨어 디코딩: 후보에 VideoToolbox 가 있으면 그것을, 없으면(초기화 실패 후 재시도 포함) 소프트웨어 형식을 고른다 */
static inline enum AVPixelFormat hiw_get_format(AVCodecContext *ctx, const enum AVPixelFormat *fmts) {
    for (const enum AVPixelFormat *p = fmts; *p != AV_PIX_FMT_NONE; p++)
        if (*p == AV_PIX_FMT_VIDEOTOOLBOX) return *p;
    for (const enum AVPixelFormat *p = fmts; *p != AV_PIX_FMT_NONE; p++) {
        const AVPixFmtDescriptor *d = av_pix_fmt_desc_get(*p);
        if (d && !(d->flags & AV_PIX_FMT_FLAG_HWACCEL)) return *p;
    }
    return fmts[0];
}
static inline void hiw_use_hw(AVCodecContext *ctx, AVBufferRef *dev) {
    ctx->hw_device_ctx = av_buffer_ref(dev);
    ctx->get_format = hiw_get_format;
}
/* VideoToolbox 프레임의 CVPixelBuffer (data[3]) */
static inline void *hiw_hw_buffer(const AVFrame *f) { return f->format == AV_PIX_FMT_VIDEOTOOLBOX ? f->data[3] : NULL; }
