const std = @import("std");
const c = @import("c.zig");
pub fn main() void {
    const ok = c.VTIsHardwareDecodeSupported(c.kCMVideoCodecType_HEVC);
    std.debug.print("hevc hw: {} avformat {d}\n", .{ ok != 0, c.avformat_version() });
}
