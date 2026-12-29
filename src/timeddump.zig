const std = @import("std");

/// The timed dump format (.tdmp): SID registers plus the time until the next
/// frame, for tunes that are not played at a constant rate.
/// Header and frames have 32 bytes each, all numbers are little-endian.
///
/// Header:                         Frame:
///    0  "SIDT"                       0  25 SID registers, $D400-$D418
///    4  version, 1                  25  3 bytes, 0
///    5  flags, bit 0: NTSC tune     28  u32 C64 cycles until the next frame
///    6  2 bytes, 0
///    8  u32 C64 clock in Hz
///   12  u32 number of frames
///   16  16 bytes, 0
pub const TimedDump = struct {
    pub const magic = "SIDT";
    pub const version = 1;
    pub const header_size = 32;
    pub const frame_size = 32;

    pub fn header(clock_hz: u32, frames: u32, ntsc: bool) [header_size]u8 {
        var bytes = [_]u8{0} ** header_size;
        bytes[0..4].* = magic.*;
        bytes[4] = version;
        bytes[5] = @intFromBool(ntsc);
        std.mem.writeInt(u32, bytes[8..12], clock_hz, .little);
        std.mem.writeInt(u32, bytes[12..16], frames, .little);
        return bytes;
    }

    pub fn frame(registers: [25]u8, cycles_to_next: u32) [frame_size]u8 {
        var bytes = [_]u8{0} ** frame_size;
        bytes[0..25].* = registers;
        std.mem.writeInt(u32, bytes[28..32], cycles_to_next, .little);
        return bytes;
    }
};
