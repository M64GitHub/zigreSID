const std = @import("std");
const ReSid = @import("resid");

const SidFile = ReSid.SidFile;
const SidPlayer = ReSid.SidPlayer;
const TimedDump = ReSid.TimedDump;
const SidRenderer = ReSid.SidRenderer;

pub const CsvFormat = enum { hex, decimal };

/// How much of the tune to dump.
pub const Length = union(enum) { frames: usize, seconds: f64 };

pub const ParsedArgs = struct {
    sid_filename: []const u8,
    output_filename: []const u8,
    length: Length,
    song: ?u16,
    dbg_enabled: bool,
    timed: bool,
    writes: bool,
    csv_enabled: bool,
    csv_format: CsvFormat,
    wav_output: ?[]const u8,
};

var stdout_buffer: [1024]u8 = undefined;
var stdout_writer = std.fs.File.stdout().writer(&stdout_buffer);
const stdout = &stdout_writer.interface;

fn printUsage() void {
    stdout.print(
        \\sid-dump - Convert SID music files to register dump format
        \\
        \\Usage: sid-dump <SID file> <output dump> <length> [options]
        \\
        \\Required arguments:
        \\  <SID file>      Path to input .sid file
        \\  <output dump>   Path for output dump file (.dmp or .csv)
        \\  <length>        A time, as in HVSC's Songlengths.md5: 3:35 or 0:06.500
        \\                  Or a number of frames, one per call of the play routine
        \\                  (50 frames ≈ 1 second at PAL rate, CIA timed tunes have their
        \\                  own rate, which is printed)
        \\
        \\Options:
        \\  --song <n>      Which song of the file, from 1 (default: its start song)
        \\  --debug         Print register values for each frame during capture
        \\  --timed         Store the time until the next frame with each frame, for tunes
        \\                  that change their tempo (.tdmp format, or a column in CSV)
        \\  --writes        Record every single SID write with its exact time (.wdmp format).
        \\                  For RSID files, samples, and everything else. Here, a number
        \\                  of frames always means video frames
        \\  --csv-dec       Output as CSV with decimal values
        \\  --csv-hex       Output as CSV with hexadecimal values
        \\  --wav <file>    Also generate a WAV audio file
        \\  --help, -h      Show this help message
        \\
        \\Examples:
        \\  sid-dump song.sid song.dmp 3000
        \\  sid-dump song.sid song.tdmp 3:35 --timed
        \\  sid-dump song.sid song2.tdmp 0:41 --timed --song 2
        \\  sid-dump song.sid song.wdmp 3000 --writes
        \\  sid-dump song.sid song.csv 1500 --csv-hex
        \\  sid-dump song.sid song.dmp 6000 --wav song.wav --debug
        \\
    , .{}) catch {};
    stdout.flush() catch {};
}

pub fn main() !void {
    const gpa = std.heap.page_allocator;

    // parse commandline
    const args = try parseCommandLine(gpa);

    // the dump, 25 registers per frame
    var sid_dump = std.ArrayList(u8){};
    // C64 cycles from each frame to the next one
    var frame_cycles = std.ArrayList(u32){};

    // init sidfile
    var sid_file = SidFile.init();
    defer sid_file.deinit(gpa);

    try stdout.print("[EXE] loading Sid file '{s}'\n", .{args.sid_filename});
    if (sid_file.load(gpa, args.sid_filename)) {
        try stdout.print("[EXE] Loaded SID file successfully!\n", .{});
    } else |err| {
        try stdout.print("[ERROR] Failed to load SID file: {}\n", .{err});
        return err;
    }

    // print file info
    try sid_file.printHeader();

    const song = args.song orelse sid_file.header.start_song;
    if (song < 1 or song > sid_file.header.num_songs) {
        try stdout.print("[ERROR] There is no song {d}, the file has {d}\n", .{
            song, sid_file.header.num_songs,
        });
        try stdout.flush();
        return error.NoSuchSong;
    }
    try stdout.print("[EXE] song {d} of {d}\n", .{
        song, sid_file.header.num_songs,
    });

    if (args.writes) return dumpWrites(gpa, sid_file, song - 1, args);
    if (sid_file.isRsid()) try stdout.print(
        "[EXE] This is an RSID file, use --writes to record it exactly\n",
        .{},
    );

    // init sidplayer
    var player = try SidPlayer.init(gpa, sid_file);

    // call sid init
    try player.sidInit(song - 1);

    // loop call sid play, fill the dump
    try stdout.print("[EXE] looping sid play()\n", .{});
    var cycles_total: u64 = 0;
    var cycles_min: u32 = std.math.maxInt(u32);
    var cycles_max: u32 = 0;
    var frame: usize = 0;
    while (switch (args.length) {
        .frames => |frames| frame < frames,
        .seconds => |seconds| @as(f64, @floatFromInt(cycles_total)) <
            seconds * player.clockRate(),
    }) : (frame += 1) {
        try player.sidPlay();
        const cycles = player.cyclesToNextPlay();
        cycles_total += cycles;
        try frame_cycles.append(gpa, cycles);
        // the first call may still set up the timer
        if (frame > 0) {
            cycles_min = @min(cycles_min, cycles);
            cycles_max = @max(cycles_max, cycles);
        }
        const sid_registers = player.c64.sid.getRegisters();
        try sid_dump.appendSlice(gpa, &sid_registers);
        if (args.dbg_enabled)
            hexDumpRegisters(frame, &sid_registers);
    }

    // a dump has no timing information: tell the rate it has to be played at
    if (cycles_total > 0) {
        const frames: f64 = @floatFromInt(frame);
        const seconds = @as(f64, @floatFromInt(cycles_total)) /
            player.clockRate();
        if (cycles_min >= cycles_max) {
            try stdout.print(
                "[EXE] Play rate: {d:.3} Hz ({d} C64 cycles per frame)\n",
                .{ player.playRate(), player.cyclesToNextPlay() },
            );
        } else {
            try stdout.print(
                "[EXE] Play rate: {d:.3} Hz on average. This tune changes it " ++
                    "while playing ({d} to {d} C64 cycles per frame)\n",
                .{ frames / seconds, cycles_min, cycles_max },
            );
            if (!args.timed) try stdout.print(
                "[EXE] Use --timed to store the time of each frame\n",
                .{},
            );
        }
        try stdout.print(
            "[EXE] Length: {d:.1} seconds, {d} frames\n",
            .{ seconds, frame },
        );
    }

    if (args.csv_enabled) {
        // convert to csv file, and save
        try writeCsvDump(
            args.output_filename,
            sid_dump.items,
            if (args.timed) frame_cycles.items else null,
            frame,
            args.csv_format,
        );
    } else {

        // write dump to output file
        var file = try std.fs.cwd().createFile(args.output_filename, .{});
        defer file.close();
        if (args.timed) {
            var write_buf: [4096]u8 = undefined;
            var file_writer = file.writer(&write_buf);
            const writer = &file_writer.interface;
            try writer.writeAll(&TimedDump.header(
                @intFromFloat(player.clockRate()),
                @intCast(frame),
                sid_file.isNtsc(),
            ));
            for (frame_cycles.items, 0..) |cycles, i| {
                const registers = sid_dump.items[i * 25 ..][0..25].*;
                try writer.writeAll(&TimedDump.frame(registers, cycles));
            }
            try writer.flush();
        } else try file.writeAll(sid_dump.items);
        try stdout.print(
            "[EXE] SID binary dump saved to {s}!\n",
            .{args.output_filename},
        );
    }

    // convert to wave file, and save
    if (args.wav_output) |filename| {
        try stdout.print("[EXE] converting SID to WAV: {s}\n", .{filename});
        try stdout.flush();
        // TODO: Implement WAV conversion logic here
    }
    try stdout.flush();
}

/// Records all SID writes, and saves them as a write dump.
fn dumpWrites(
    allocator: std.mem.Allocator,
    sid_file: SidFile,
    song: u16,
    args: ParsedArgs,
) !void {
    var sid = try ReSid.Sid.init("sid-dump");
    defer sid.deinit();
    _ = sid.setChipModel(sid_file.chipModel());

    try stdout.print("[EXE] recording all SID writes\n", .{});
    try stdout.flush();
    const cycles: u64 = switch (args.length) {
        .frames => |frames| @as(u64, frames) * sid_file.frameCycles(),
        .seconds => |seconds| @intFromFloat(seconds * sid_file.clockRate()),
    };
    var dump = SidRenderer.record(
        allocator,
        sid_file,
        sid,
        song,
        cycles,
    ) catch |err| {
        try stdout.print("[ERROR] Cannot record this tune: {}\n", .{err});
        try stdout.flush();
        return err;
    };
    defer dump.deinit();

    var file = try std.fs.cwd().createFile(args.output_filename, .{});
    defer file.close();
    try file.writeAll(dump.bytes.items);
    try stdout.print(
        "[EXE] Length: {d:.1} seconds, {d} entries\n" ++
            "[EXE] SID write dump saved to {s}!\n",
        .{
            @as(f64, @floatFromInt(cycles)) / sid_file.clockRate(),
            dump.entries(),
            args.output_filename,
        },
    );
    try stdout.flush();
}

/// "3:35" and "3:35.500" are a time, "3000" is a number of frames.
fn parseLength(text: []const u8) !Length {
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse
        return .{ .frames = try std.fmt.parseInt(usize, text, 10) };
    const minutes = try std.fmt.parseInt(u16, text[0..colon], 10);
    const seconds = try std.fmt.parseFloat(f64, text[colon + 1 ..]);
    if (!(seconds >= 0 and seconds < 60)) return error.InvalidLength;
    return .{ .seconds = @as(f64, @floatFromInt(minutes)) * 60 + seconds };
}

fn parseCommandLine(allocator: std.mem.Allocator) !ParsedArgs {
    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    // Check for --help or -h flag first
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            printUsage();
            std.process.exit(0);
        }
    }

    if (args.len < 4) {
        printUsage();
        return error.InvalidArguments;
    }

    var parsed = ParsedArgs{
        .sid_filename = try allocator.dupe(u8, args[1]),
        .output_filename = try allocator.dupe(u8, args[2]),
        .length = parseLength(args[3]) catch {
            try stdout.print("Error: '{s}' is not a length\n\n", .{args[3]});
            printUsage();
            return error.InvalidArguments;
        },
        .song = null,
        .dbg_enabled = false,
        .timed = false,
        .writes = false,
        .csv_enabled = false,
        .wav_output = null,
        .csv_format = .decimal,
    };

    var i: usize = 4; // Start checking optional args
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--debug")) {
            parsed.dbg_enabled = true;
        } else if (std.mem.eql(u8, args[i], "--song")) {
            i += 1;
            parsed.song = if (i < args.len)
                std.fmt.parseInt(u16, args[i], 10) catch null
            else
                null;
            if (parsed.song == null) {
                try stdout.print("Error: --song requires a number\n\n", .{});
                printUsage();
                return error.InvalidArguments;
            }
        } else if (std.mem.eql(u8, args[i], "--timed")) {
            parsed.timed = true;
        } else if (std.mem.eql(u8, args[i], "--writes")) {
            parsed.writes = true;
        } else if (std.mem.eql(u8, args[i], "--csv-hex")) {
            parsed.csv_enabled = true;
            parsed.csv_format = .hex;
        } else if (std.mem.eql(u8, args[i], "--csv-dec")) {
            parsed.csv_enabled = true;
            parsed.csv_format = .decimal;
        } else if (std.mem.eql(u8, args[i], "--wav")) {
            if (i + 1 >= args.len) {
                try stdout.print("Error: --wav requires an output filename.\n\n", .{});
                printUsage();
                return error.InvalidArguments;
            }
            parsed.wav_output = args[i + 1]; // Store WAV filename
            i += 1; // Skip next argument
        } else {
            try stdout.print("Error: Unknown option '{s}'\n\n", .{args[i]});
            printUsage();
            return error.InvalidArguments;
        }
    }

    if (parsed.writes and (parsed.timed or parsed.csv_enabled)) {
        try stdout.print("Error: --writes has its own format, it can't be " ++
            "combined with --timed or CSV\n\n", .{});
        printUsage();
        return error.InvalidArguments;
    }
    return parsed;
}

fn hexDumpRegisters(frame: usize, registers: []const u8) void {
    stdout.print("[{X:06}] ", .{frame}) catch return;
    for (registers) |reg| {
        stdout.print("{X:02} ", .{reg}) catch return;
    }

    stdout.print("\n", .{}) catch return;
}

fn writeCsvDump(output_filename: []const u8, sid_dump: []const u8, frame_cycles: ?[]const u32, max_frames: usize, format: CsvFormat) !void {
    var file = try std.fs.cwd().createFile(output_filename, .{});
    defer file.close();

    // Create writer with buffer
    var write_buf: [4096]u8 = undefined;
    var file_writer = file.writer(&write_buf);
    const writer: *std.io.Writer = &file_writer.interface;

    // Write CSV header
    try writer.writeAll("Frame, ");
    if (frame_cycles != null) try writer.writeAll("Cycles, ");
    try writer.writeAll("R00, R01, R02, ..., R24\n");

    // Write each frame's registers in CSV format
    for (0..max_frames) |frame| {
        try writer.print("{d}, ", .{frame});
        if (frame_cycles) |cycles| try writer.print("{d}, ", .{cycles[frame]});
        for (0..25) |r| {
            switch (format) {
                .hex => try writer.print("{X:02}", .{sid_dump[frame * 25 + r]}),
                .decimal => try writer.print("{d}", .{sid_dump[frame * 25 + r]}),
            }
            if (r < 24) try writer.writeAll(", ");
        }
        try writer.writeAll("\n");
    }
    try writer.flush();

    try stdout.print("[EXE] CSV dump saved to {s}!\n", .{output_filename});
}
