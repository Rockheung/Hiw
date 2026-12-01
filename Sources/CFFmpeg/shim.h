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

/* Swift 로 가져오지 못하는 매크로들 */
static const int hiw_AVERROR_EOF = AVERROR_EOF;
static const int hiw_AVERROR_EAGAIN = AVERROR(EAGAIN);
static const int64_t hiw_NOPTS = AV_NOPTS_VALUE;
