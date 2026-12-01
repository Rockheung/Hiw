// 시험: FFmpeg 로 패킷만 읽고, VideoToolbox 에 비동기로 넣어 디코딩한다. 처리량과 CPU 를 잰다.
// 사용: spike <파일> [최대폭]
const std = @import("std");
const vt = @import("vt.zig");
const ff = @import("ff.zig");
extern fn hiw_scaler_create() ?*anyopaque;
extern fn hiw_scaler_scale(s: ?*anyopaque, src: vt.CVPixelBufferRef, dst: vt.CVPixelBufferRef) c_int;
var gpu: ?*anyopaque = null;

var decoded = std.atomic.Value(u32).init(0);
var mode: u8 = 'd';            // d: 디코더가 축소, n: 원본 형식, t: 원본 디코딩 후 VTPixelTransfer 로 축소
const NX = 6;
var xfer_lock: [NX]std.atomic.Value(bool) = @splat(.init(false));
var xfer: [NX]vt.VTPixelTransferSessionRef = @splat(null);
var pool: vt.CVPixelBufferPoolRef = null;
var failed = std.atomic.Value(u32).init(0);

fn onFrame(_: ?*anyopaque, _: ?*anyopaque, status: vt.OSStatus, _: vt.VTDecodeInfoFlags, image: ?*vt.struct___CVBuffer, pts: vt.CMTime, _: vt.CMTime) callconv(.c) void {
    if (mode == 'g' and status == 0 and pts.value == 0) {
        var o: vt.CVPixelBufferRef = null;
        _ = vt.CVPixelBufferPoolCreatePixelBuffer(null, pool, &o);
        _ = hiw_scaler_scale(gpu, image, o);
        dumpY(o);
        vt.CVPixelBufferRelease(o);
    }
    if (status != 0 or image == null) {
        _ = failed.fetchAdd(1, .monotonic);
        return;
    }
    if (mode == 'p' or mode == 'g') {      // 콜백에서는 넘기기만 하고, 축소는 동시 실행 큐에서
        _ = vt.CVPixelBufferRetain(image);
        vt.dispatch_group_async_f(group, vt.dispatch_get_global_queue(vt.QOS_CLASS_USER_INITIATED, 0), image, scaleJob);
        return;
    }
    if (mode == 't') {
        var k: usize = 0;
        while (xfer_lock[k].swap(true, .acquire)) k = (k + 1) % NX;
        defer xfer_lock[k].store(false, .release);
        var out: vt.CVPixelBufferRef = null;
        _ = vt.CVPixelBufferPoolCreatePixelBuffer(null, pool, &out);
        if (vt.VTPixelTransferSessionTransferImage(xfer[k], image, out) != 0) _ = failed.fetchAdd(1, .monotonic);
        vt.CVPixelBufferRelease(out);
    }
    _ = decoded.fetchAdd(1, .monotonic);
}

var group: vt.dispatch_group_t = null;
var dump = std.atomic.Value(bool).init(false);
fn dumpY(pb: vt.CVPixelBufferRef) void {
    _ = vt.CVPixelBufferLockBaseAddress(pb, vt.kCVPixelBufferLock_ReadOnly);
    defer _ = vt.CVPixelBufferUnlockBaseAddress(pb, vt.kCVPixelBufferLock_ReadOnly);
    const w = vt.CVPixelBufferGetWidthOfPlane(pb, 0);
    const h = vt.CVPixelBufferGetHeightOfPlane(pb, 0);
    const st = vt.CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
    const base: [*]const u8 = @ptrCast(vt.CVPixelBufferGetBaseAddressOfPlane(pb, 0).?);
    const f = ff.fopen("gpu_y.raw", "wb");
    var y: usize = 0;
    while (y < h) : (y += 1) _ = ff.fwrite(base + y * st, 1, w, f);
    _ = ff.fclose(f);
}
fn scaleJob(ctx: ?*anyopaque) callconv(.c) void {
    const image: vt.CVPixelBufferRef = @ptrCast(ctx);
    var out: vt.CVPixelBufferRef = null;
    _ = vt.CVPixelBufferPoolCreatePixelBuffer(null, pool, &out);
    if (mode == 'g') {
        if (hiw_scaler_scale(gpu, image, out) != 0) _ = failed.fetchAdd(1, .monotonic);
    } else {
        var k: usize = 0;
        while (xfer_lock[k].swap(true, .acquire)) k = (k + 1) % NX;
        defer xfer_lock[k].store(false, .release);
        if (vt.VTPixelTransferSessionTransferImage(xfer[k], image, out) != 0) _ = failed.fetchAdd(1, .monotonic);
    }
    vt.CVPixelBufferRelease(out);
    vt.CVPixelBufferRelease(image);
    _ = decoded.fetchAdd(1, .monotonic);
}

fn cfnum(v: i32) vt.CFNumberRef {
    var x = v;
    return vt.CFNumberCreate(null, vt.kCFNumberSInt32Type, &x);
}

fn now() f64 {
    var ts: ff.struct_timespec = undefined;
    _ = ff.clock_gettime(ff.CLOCK_MONOTONIC, &ts);
    return @as(f64, @floatFromInt(ts.tv_sec)) + @as(f64, @floatFromInt(ts.tv_nsec)) / 1e9;
}
fn cpu() f64 {
    var u: ff.struct_rusage = undefined;
    _ = ff.getrusage(ff.RUSAGE_SELF, &u);
    const s = u.ru_utime.tv_sec + u.ru_stime.tv_sec;
    const us = u.ru_utime.tv_usec + u.ru_stime.tv_usec;
    return @as(f64, @floatFromInt(s)) + @as(f64, @floatFromInt(us)) / 1e6;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const path = args[1];
    const max_w: i32 = if (args.len > 2) try std.fmt.parseInt(i32, args[2], 10) else 1600;
    if (args.len > 3) mode = args[3][0];

    var fmt: ?*ff.AVFormatContext = null;
    if (ff.avformat_open_input(&fmt, path.ptr, null, null) < 0) return error.Open;
    _ = ff.avformat_find_stream_info(fmt, null);
    const vi = ff.av_find_best_stream(fmt, ff.AVMEDIA_TYPE_VIDEO, -1, -1, null, 0);
    const st = fmt.?.streams[@intCast(vi)];
    const par = st.*.codecpar;
    const w = par.*.width;
    const h = par.*.height;

    // 코덱별 설정 정보(avcC/hvcC)를 VideoToolbox 형식 설명으로
    const codec: vt.CMVideoCodecType = switch (par.*.codec_id) {
        ff.AV_CODEC_ID_H264 => vt.kCMVideoCodecType_H264,
        ff.AV_CODEC_ID_HEVC => vt.kCMVideoCodecType_HEVC,
        else => return error.Unsupported,
    };
    const atom_name = if (codec == vt.kCMVideoCodecType_H264) "avcC" else "hvcC";
    const atom_key = vt.CFStringCreateWithCString(null, atom_name, vt.kCFStringEncodingUTF8);
    const atom_val = vt.CFDataCreate(null, par.*.extradata, par.*.extradata_size);
    var ak = [_]?*const anyopaque{atom_key};
    var av = [_]?*const anyopaque{atom_val};
    const atoms = vt.CFDictionaryCreate(null, &ak, &av, 1, &vt.kCFTypeDictionaryKeyCallBacks, &vt.kCFTypeDictionaryValueCallBacks);
    var ek = [_]?*const anyopaque{vt.kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms};
    var ev = [_]?*const anyopaque{atoms};
    const ext = vt.CFDictionaryCreate(null, &ek, &ev, 1, &vt.kCFTypeDictionaryKeyCallBacks, &vt.kCFTypeDictionaryValueCallBacks);
    var desc: vt.CMVideoFormatDescriptionRef = null;
    if (vt.CMVideoFormatDescriptionCreate(null, codec, w, h, ext, &desc) != 0) return error.FormatDesc;

    // 출력: NV12, 하드웨어에서 바로 최대폭으로 축소
    const ow: i32 = @min(max_w, w) & ~@as(i32, 1);
    const oh: i32 = @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(h)) * @as(f64, @floatFromInt(ow)) / @as(f64, @floatFromInt(w))))) & ~@as(i32, 1);
    const empty = vt.CFDictionaryCreate(null, null, null, 0, &vt.kCFTypeDictionaryKeyCallBacks, &vt.kCFTypeDictionaryValueCallBacks);
    var dk = [_]?*const anyopaque{ vt.kCVPixelBufferPixelFormatTypeKey, vt.kCVPixelBufferWidthKey, vt.kCVPixelBufferHeightKey, vt.kCVPixelBufferIOSurfacePropertiesKey };
    var dv = [_]?*const anyopaque{ cfnum(@bitCast(vt.kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)), cfnum(ow), cfnum(oh), empty };
    const dest = if (mode == 'd')
        vt.CFDictionaryCreate(null, &dk, &dv, 4, &vt.kCFTypeDictionaryKeyCallBacks, &vt.kCFTypeDictionaryValueCallBacks)
    else blk: {
        var nk = [_]?*const anyopaque{vt.kCVPixelBufferIOSurfacePropertiesKey};
        var nv = [_]?*const anyopaque{empty};
        break :blk vt.CFDictionaryCreate(null, &nk, &nv, 1, &vt.kCFTypeDictionaryKeyCallBacks, &vt.kCFTypeDictionaryValueCallBacks);
    };
    group = vt.dispatch_group_create();
    gpu = hiw_scaler_create();
    if (mode == 't' or mode == 'p' or mode == 'g') {
        for (&xfer) |*x| _ = vt.VTPixelTransferSessionCreate(null, x);
        const pattrs = vt.CFDictionaryCreate(null, &dk, &dv, 4, &vt.kCFTypeDictionaryKeyCallBacks, &vt.kCFTypeDictionaryValueCallBacks);
        _ = vt.CVPixelBufferPoolCreate(null, null, pattrs, &pool);
    }
    var rec = vt.VTDecompressionOutputCallbackRecord{ .decompressionOutputCallback = onFrame, .decompressionOutputRefCon = null };
    var session: vt.VTDecompressionSessionRef = null;
    const rc = vt.VTDecompressionSessionCreate(null, desc, null, dest, &rec, &session);
    if (rc != 0) {
        std.debug.print("session 실패 {d}\n", .{rc});
        return error.Session;
    }

    const tb = @as(f64, @floatFromInt(st.*.time_base.num)) / @as(f64, @floatFromInt(st.*.time_base.den));
    const pkt = ff.av_packet_alloc();
    const t0 = now();
    const c0 = cpu();
    var sent: u32 = 0;
    while (ff.av_read_frame(fmt, pkt) >= 0) : (ff.av_packet_unref(pkt)) {
        if (pkt.*.stream_index != vi) continue;
        const size: usize = @intCast(pkt.*.size);
        var bb: vt.CMBlockBufferRef = null;
        _ = vt.CMBlockBufferCreateWithMemoryBlock(null, null, size, null, null, 0, size, vt.kCMBlockBufferAssureMemoryNowFlag, &bb);
        _ = vt.CMBlockBufferReplaceDataBytes(pkt.*.data, bb, 0, size);
        var timing = vt.CMSampleTimingInfo{
            .duration = vt.kCMTimeInvalid,
            .presentationTimeStamp = vt.CMTimeMakeWithSeconds(@as(f64, @floatFromInt(pkt.*.pts)) * tb, 90000),
            .decodeTimeStamp = vt.kCMTimeInvalid,
        };
        var sizes = [_]usize{size};
        var sb: vt.CMSampleBufferRef = null;
        _ = vt.CMSampleBufferCreateReady(null, bb, desc, 1, 1, &timing, 1, &sizes, &sb);
        var info: vt.VTDecodeInfoFlags = 0;
        _ = vt.VTDecompressionSessionDecodeFrame(session, sb, vt.kVTDecodeFrame_EnableAsynchronousDecompression, null, &info);
        vt.CFRelease(sb);
        vt.CFRelease(bb);
        sent += 1;
    }
    _ = vt.VTDecompressionSessionFinishDelayedFrames(session);
    _ = vt.VTDecompressionSessionWaitForAsynchronousFrames(session);
    _ = vt.dispatch_group_wait(group, vt.DISPATCH_TIME_FOREVER);
    const wall = now() - t0;
    const used = cpu() - c0;
    const n = decoded.load(.monotonic);
    std.debug.print("{s}: {d}x{d} -> {d}x{d}, 보냄 {d}, 디코딩 {d}, 실패 {d}, {d:.2}s = {d:.0} fps, CPU {d:.0}% 코어\n", .{
        std.fs.path.basename(path), w, h, ow, oh, sent, n, failed.load(.monotonic), wall, @as(f64, @floatFromInt(n)) / wall, used / wall * 100,
    });
}
