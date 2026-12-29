const std = @import("std");
const C64 = @import("zig64");
const Sid = @import("resid_cpp").Sid;
const SidFile = @import("sidfile").SidFile;
const SidPlayer = @import("sidplayer").SidPlayer;
const WriteDump = @import("writedump").WriteDump;

/// Plays a .sid file into audio buffers, in any size you like.
///
/// Tunes with a play address are called at their own rate by a `SidPlayer`.
/// All others (RSID files, and PSID files that install an interrupt handler)
/// run on a C64 with real interrupts, and every write reaches reSID in its
/// exact cycle: that is what makes samples audible.
pub const SidRenderer = struct {
    allocator: std.mem.Allocator,
    sid_file: SidFile,
    sid: Sid,
    source: Source,
    recording: ?*Recording = null,

    const Source = union(enum) { none, calls: Calls, machine: Machine };

    /// Plays with `sid`, which stays yours. Its chip model is not changed,
    /// see `SidFile.chipModel()`.
    pub fn init(
        allocator: std.mem.Allocator,
        sid_file: SidFile,
        sid: Sid,
    ) !*SidRenderer {
        if (!sid_file.loaded) return error.SidFileNotLoaded;
        const self = try allocator.create(SidRenderer);
        self.* = .{
            .allocator = allocator,
            .sid_file = sid_file,
            .sid = sid,
            .source = .none,
        };
        return self;
    }

    pub fn deinit(self: *SidRenderer) void {
        self.stop();
        self.allocator.destroy(self);
    }

    /// Starts a song (0-based) from its beginning.
    pub fn start(self: *SidRenderer, song: u16) !void {
        // it is a BASIC program, and there is no BASIC ROM
        if (self.sid_file.isBasic()) return error.BasicNotSupported;

        self.stop();
        self.sid.reset();
        self.sid.setClockRate(self.sid_file.clockRate());

        if (self.sid_file.header.play_address != 0) {
            const player = try SidPlayer.init(self.allocator, self.sid_file);
            self.source = .{ .calls = .{ .player = player } };
            if (self.recording) |recording| player.on_write = .{
                .ctx = recording,
                .write = Recording.onCallWrite,
            };
            try player.sidInit(song);
        } else {
            const model: C64.Vic.Model =
                if (self.sid_file.isNtsc()) .ntsc else .pal;
            const c64 = try C64.init(self.allocator, model, 0);
            self.source = .{ .machine = .{ .c64 = c64 } };
            self.source.machine.start(self, song);
        }
    }

    /// Fills `buffer` with the next samples of the song (mono, at the sampling
    /// rate of the Sid).
    pub fn render(self: *SidRenderer, buffer: []i16) !void {
        switch (self.source) {
            .none => return error.NotStarted,
            .calls => |*calls| try calls.render(self, buffer),
            .machine => |*machine| try machine.render(self, buffer),
        }
    }

    /// Records every SID write of a song (0-based) for `cycles` C64 cycles,
    /// without making sound. `sid` answers when the tune reads from the SID.
    pub fn record(
        allocator: std.mem.Allocator,
        sid_file: SidFile,
        sid: Sid,
        song: u16,
        cycles: u64,
    ) !WriteDump {
        var recording = Recording{
            .sid_file = &sid_file,
            .end = cycles,
            .dump = try WriteDump.init(allocator, .{
                .clock_hz = @intFromFloat(sid_file.clockRate()),
                .ntsc = sid_file.isNtsc(),
                .sids = sid_file.sidCount(),
                .chip = switch (sid_file.chip()) {
                    .mos6581 => .mos6581,
                    .mos8580 => .mos8580,
                    .any => .any,
                },
            }),
        };
        errdefer recording.dump.deinit();

        const self = try init(allocator, sid_file, sid);
        defer self.deinit();
        self.recording = &recording;
        try self.start(song);

        switch (self.source) {
            .none => unreachable,
            .calls => |calls| {
                // the first call comes right after init
                recording.base = calls.player.c64.cpu.cycles_executed;
                while (recording.base < cycles) {
                    try calls.player.sidPlay();
                    recording.base += calls.player.cyclesToNextPlay();
                }
            },
            .machine => |*machine| while (machine.sid_cycle < cycles)
                try machine.step(self),
        }
        if (recording.failed) |err| return err;
        _ = try recording.dump.finish(cycles);
        return recording.dump;
    }

    const Recording = struct {
        sid_file: *const SidFile,
        dump: WriteDump,
        end: u64,
        // when the current call has started
        base: u64 = 0,
        // a hook can't return errors
        failed: ?std.mem.Allocator.Error = null,

        fn onCallWrite(ctx: *anyopaque, cycle: u32, addr: u16, value: u8) void {
            const self: *Recording = @ptrCast(@alignCast(ctx));
            self.add(self.base + cycle, addr, value);
        }

        fn add(self: *Recording, cycle: u64, addr: u16, value: u8) void {
            const chip = self.sid_file.sidOf(addr) orelse return;
            const register = addr & 0x1F;
            if (register > 24 or cycle >= self.end) return;
            self.dump.add(
                cycle,
                @intCast(@as(u16, chip) * 32 + register),
                value,
            ) catch |err| {
                self.failed = err;
            };
        }
    };

    fn stop(self: *SidRenderer) void {
        switch (self.source) {
            .none => {},
            .calls => |calls| {
                calls.player.c64.deinit(self.allocator);
                self.allocator.destroy(calls.player);
            },
            .machine => |machine| machine.c64.deinit(self.allocator),
        }
        self.source = .none;
    }

    /// The play routine is called whenever it is due.
    const Calls = struct {
        player: *SidPlayer,
        // samples to generate until the next play call is due
        samples_left: f64 = 0,

        fn render(calls: *Calls, self: *SidRenderer, buffer: []i16) !void {
            const rate: f64 = @floatFromInt(self.sid.getSamplingRate());
            const samples_per_cycle = rate / calls.player.clockRate();
            var pos: usize = 0;

            while (pos < buffer.len) {
                if (calls.samples_left < 1) {
                    try calls.player.sidPlay();
                    var registers = calls.player.c64.sid.getRegisters();
                    self.sid.writeRegs(&registers);

                    const cycles: f64 =
                        @floatFromInt(calls.player.cyclesToNextPlay());
                    calls.samples_left += cycles * samples_per_cycle;
                    continue;
                }

                const due: usize = @intFromFloat(calls.samples_left);
                const samples = @min(due, buffer.len - pos);
                self.sid.clockSamples(buffer[pos..][0..samples]);
                pos += samples;
                calls.samples_left -= @floatFromInt(samples);
            }
        }
    };

    /// The tune runs by itself, reSID follows its accesses.
    const Machine = struct {
        c64: *C64,
        // reSID has been clocked up to here
        sid_cycle: u64 = 0,
        // samples that nobody has fetched yet
        fifo: [step_samples]i16 = undefined,
        fifo_len: usize = 0,

        // The machine runs in steps of this many cycles. A step makes far less
        // than `step_samples` samples, at any sampling rate up to 192 kHz.
        const step_cycles = 1000;
        const step_samples = 512;

        fn start(machine: *Machine, self: *SidRenderer, song: u16) void {
            const c64 = machine.c64;
            const file = &self.sid_file;

            // PSIDs without a play address start like RSIDs, as in VICE
            c64.powerOn(.{ .sid = .{
                .ctx = self,
                .write = onWrite,
                .read = onRead,
            } });
            const program = file.getProgram();
            const room = c64.mem.data[program.address..];
            const len = @min(program.data.len, room.len);
            @memcpy(room[0..len], program.data[0..len]);
            c64.start(file.header.init_address, @truncate(song));
        }

        fn render(machine: *Machine, self: *SidRenderer, buffer: []i16) !void {
            var pos: usize = 0;
            while (true) {
                const samples = @min(machine.fifo_len, buffer.len - pos);
                @memcpy(buffer[pos..][0..samples], machine.fifo[0..samples]);
                pos += samples;
                machine.fifo_len -= samples;
                std.mem.copyForwards(
                    i16,
                    machine.fifo[0..machine.fifo_len],
                    machine.fifo[samples..][0..machine.fifo_len],
                );
                if (pos == buffer.len) return;

                try machine.step(self);
            }
        }

        fn step(machine: *Machine, self: *SidRenderer) !void {
            const target = machine.c64.machine.?.clock + step_cycles;
            if (machine.c64.runUntil(target) != .cycle)
                return error.TuneCrashed;
            machine.catchUp(self, target);
        }

        /// Clocks reSID up to `cycle`, and keeps the samples.
        fn catchUp(machine: *Machine, self: *SidRenderer, cycle: u64) void {
            // the last instruction of a step can go some cycles further
            if (cycle <= machine.sid_cycle) return;
            const cycles: u32 = @intCast(cycle - machine.sid_cycle);
            machine.sid_cycle = cycle;
            if (self.recording != null) return self.sid.clockSilent(cycles);
            machine.fifo_len += @intCast(
                self.sid.clock(cycles, machine.fifo[machine.fifo_len..]),
            );
        }

        fn onWrite(ctx: ?*anyopaque, cycle: u64, addr: u16, value: u8) void {
            const self: *SidRenderer = @ptrCast(@alignCast(ctx.?));
            if (self.recording) |recording| recording.add(cycle, addr, value);
            if (self.sid_file.sidOf(addr) != 0) return;
            self.source.machine.catchUp(self, cycle);
            self.sid.writeReg(@truncate(addr), value);
        }

        fn onRead(ctx: ?*anyopaque, cycle: u64, addr: u16) u8 {
            const self: *SidRenderer = @ptrCast(@alignCast(ctx.?));
            if (self.sid_file.sidOf(addr) != 0) return 0;
            self.source.machine.catchUp(self, cycle);
            return self.sid.readReg(@truncate(addr));
        }
    };
};
