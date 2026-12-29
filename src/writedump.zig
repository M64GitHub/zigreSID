const std = @import("std");

/// The write dump format (.wdmp): every write to the SID with its time in C64
/// cycles, for tunes that play samples or write in between frames.
/// All numbers are little-endian.
///
/// Header, 32 bytes:               One write, 4 bytes:
///    0  "SIDW"                       0  u16 C64 cycles since the last write
///    4  version, 1                   2  register, see below
///    5  flags, bit 0: NTSC tune      3  value
///    6  number of SIDs, 1 to 3
///    7  chip: 0 any, 1 6581, 2 8580
///    8  u32 C64 clock in Hz
///   12  u32 number of 4 byte entries
///   16  16 bytes, 0
///
/// Register: 0-24 are $D400-$D418, 32-56 the same of the second SID, 64-88 of
/// the third. 255 is no write, only a wait: for gaps that need more than 16
/// bits, and for the time after the last write.
pub const WriteDump = struct {
    pub const magic = "SIDW";
    pub const version = 1;
    pub const header_size = 32;
    pub const entry_size = 4;
    pub const wait = 255;

    pub const Info = struct {
        clock_hz: u32,
        ntsc: bool,
        sids: u8,
        chip: Chip,
    };
    pub const Chip = enum(u8) { any, mos6581, mos8580 };

    allocator: std.mem.Allocator,
    bytes: std.ArrayList(u8),
    last_cycle: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, info: Info) !WriteDump {
        var bytes = std.ArrayList(u8){};
        try bytes.appendNTimes(allocator, 0, header_size);
        const header = bytes.items;
        header[0..4].* = magic.*;
        header[4] = version;
        header[5] = @intFromBool(info.ntsc);
        header[6] = info.sids;
        header[7] = @intFromEnum(info.chip);
        std.mem.writeInt(u32, header[8..12], info.clock_hz, .little);
        return .{ .allocator = allocator, .bytes = bytes };
    }

    pub fn deinit(self: *WriteDump) void {
        self.bytes.deinit(self.allocator);
    }

    /// Adds a write at `cycle`, counted from the start of the dump.
    pub fn add(self: *WriteDump, cycle: u64, register: u8, value: u8) !void {
        var gap = cycle -| self.last_cycle;
        while (gap > 0xFFFF) : (gap -= 0xFFFF)
            try self.append(0xFFFF, wait, 0);
        try self.append(@intCast(gap), register, value);
        self.last_cycle = @max(self.last_cycle, cycle);
    }

    /// Ends the dump at `cycle`, and returns the whole file.
    pub fn finish(self: *WriteDump, cycle: u64) ![]const u8 {
        if (cycle > self.last_cycle) try self.add(cycle, wait, 0);
        const count = self.entries();
        std.mem.writeInt(u32, self.bytes.items[12..16], count, .little);
        return self.bytes.items;
    }

    pub fn entries(self: *const WriteDump) u32 {
        return @intCast((self.bytes.items.len - header_size) / entry_size);
    }

    fn append(self: *WriteDump, gap: u16, register: u8, value: u8) !void {
        var entry = [entry_size]u8{ 0, 0, register, value };
        std.mem.writeInt(u16, entry[0..2], gap, .little);
        try self.bytes.appendSlice(self.allocator, &entry);
    }
};
