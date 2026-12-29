const std = @import("std");
const SidFile = @import("sidfile").SidFile;
const C64 = @import("zig64");

// addresses of the C64 hardware that can trigger the play routine
const d019 = 0xD019; // VIC interrupt flags
const d01a = 0xD01A; // VIC interrupt enable
const dc04 = 0xDC04; // CIA 1 timer A latch, lo/hi
const dc06 = 0xDC06; // CIA 1 timer B latch, lo/hi
const dc0d = 0xDC0D; // CIA 1 interrupt control
const dc0e = 0xDC0E; // CIA 1 timer A control
const dc0f = 0xDC0F; // CIA 1 timer B control

pub const SidPlayer = struct {
    sid_file: SidFile,
    // we must allocate c64 later, when we know the VIC type from the sid_file
    c64: *C64,
    dbg_enabled: bool,
    song: u16 = 0,
    // cycles from the last play call to the next one
    cycles_to_next: u32 = 0,
    // state for tunes that install their own interrupt handler:
    cia_irq_mask: u8 = 0, // bit 0: timer A, bit 1: timer B
    countdown: [3]u32 = .{ 0, 0, 0 }, // per IrqSource, 0 = off
    /// Gets every SID write of tunes with a play address, null: nobody does.
    on_write: ?WriteHook = null,

    /// `cycle` counts from the start of the init or play call. `addr` is in
    /// $D400-$D418, or the same place in the second or third SID of the tune.
    pub const WriteHook = struct {
        ctx: *anyopaque,
        write: *const fn (
            ctx: *anyopaque,
            cycle: u32,
            addr: u16,
            value: u8,
        ) void,
    };

    const IrqSource = enum { raster, timer_a, timer_b };

    pub const clock_pal = 985248;
    pub const clock_ntsc = 1022727;

    // a routine that takes longer than this never returns (~10 s, ~1 s)
    const max_init_cycles = 10_000_000;
    const max_play_cycles = 1_000_000;

    pub fn init(allocator: std.mem.Allocator, sid_file: SidFile) !*SidPlayer {
        var sid_player =
            try allocator.create(SidPlayer);

        sid_player.* = SidPlayer{
            .sid_file = sid_file,
            .c64 = undefined,
            .dbg_enabled = false,
        };

        try sid_player.load(allocator);
        return sid_player;
    }

    pub fn loadFile(
        self: *SidPlayer,
        allocator: std.mem.Allocator,
        file_name: []const u8,
    ) !void {
        try self.sid_file.load(allocator, file_name);
        try self.load(self.sid_file);
    }

    pub fn load(
        self: *SidPlayer,
        allocator: std.mem.Allocator,
    ) !void {
        if (!self.sid_file.loaded) return error.SidFileNotLoaded;
        const sid_rawmem: []const u8 = self.sid_file.getSidDataSlice();

        var mem_address: u16 = 0;
        var is_prg: bool = false;

        if (self.sid_file.header.load_address == 0) {
            mem_address = @as(u16, sid_rawmem[1]) * 256 +
                @as(u16, sid_rawmem[0]);
            if (self.dbg_enabled) {
                std.debug.print(
                    "[sidplayer] '.prg' format! load arress: {X:0>4}\n",
                    .{
                        mem_address,
                    },
                );
            }
            is_prg = true;
        } else {
            mem_address = self.sid_file.header.load_address;
        }

        const vic_model: C64.Vic.Model =
            if (self.sid_file.isNtsc()) .ntsc else .pal;
        self.c64 = try C64.init(allocator, vic_model, 0x0000);
        var local_c64 = self.c64;

        // write the sid player routine and data into the emulator memory
        if (is_prg) {
            const loaded_addr = try local_c64.setPrg(sid_rawmem, false);
            if (self.dbg_enabled) {
                std.debug.print(
                    "[sidplayer] sid file loaded to address : {X:0>4}\n",
                    .{loaded_addr},
                );
            }
        } else {
            self.c64.cpu.writeMem(sid_rawmem, mem_address);
            if (self.dbg_enabled) {
                std.debug.print(
                    "[sidplayer] sid file loaded to address : {X:0>4} via memcpy\n",
                    .{mem_address},
                );
            }
        }
    }

    /// Initializes a song (0-based).
    pub fn sidInit(self: *SidPlayer, tune: u16) !void {
        if (!self.sid_file.loaded) return error.SidFileNotLoaded;

        self.song = tune;
        self.powerOnIrqs();
        self.setBank(self.sid_file.header.init_address);

        self.c64.cpu.a = @as(u8, @truncate(tune));
        self.c64.cpu.x = 0;
        self.c64.cpu.y = 0;

        if (self.sid_file.header.play_address != 0) {
            if (!self.callRoutine(
                self.sid_file.header.init_address,
                max_init_cycles,
            )) return error.SidInitDoesNotReturn;
            self.cycles_to_next = if (self.sid_file.isCiaTimed(tune))
                self.timerCycles(dc04)
            else
                self.frameCycles();
            return;
        }

        // no play address: init installs an interrupt handler
        self.enterRoutine(self.sid_file.header.init_address);
        if (!self.runWatched(max_init_cycles, false))
            return error.SidInitDoesNotReturn;
        self.countdown = .{ 0, 0, 0 };
        self.scheduleIrq(0);
        if (self.irqHandler() == null) return error.NoPlayRoutine;
    }

    /// Executes one play call.
    /// The next one is due `cyclesToNextPlay()` cycles later.
    pub fn sidPlay(self: *SidPlayer) !void {
        if (!self.sid_file.loaded) return error.SidFileNotLoaded;

        self.c64.cpu.a = 0;
        self.c64.cpu.x = 0;
        self.c64.cpu.y = 0;

        if (self.sid_file.header.play_address == 0) return self.playIrq();

        const cia = self.sid_file.isCiaTimed(self.song);
        // the timer has just reloaded: a new latch counts from the next time on
        const reloaded = self.timerCycles(dc04);
        const started = self.c64.cpu.cycles_executed;
        if (cia) self.clearForceLoad();

        self.setBank(self.sid_file.header.play_address);
        if (!self.callRoutine(
            self.sid_file.header.play_address,
            max_play_cycles,
        )) return error.SidPlayDoesNotReturn;

        self.cycles_to_next = if (cia)
            nextTick(
                if (self.forceLoaded(dc0e)) self.timerCycles(dc04) else reloaded,
                self.timerCycles(dc04),
                self.c64.cpu.cycles_executed -% started,
            )
        else
            self.frameCycles();
    }

    /// C64 clock cycles from the last play call (or init) to the next one.
    /// Tunes can change their tempo while they play, so read it after each
    /// `sidPlay()`.
    pub fn cyclesToNextPlay(self: *const SidPlayer) u32 {
        return self.cycles_to_next;
    }

    /// Current play calls per second: ~50 for PAL raster timing, anything for
    /// CIA timing.
    pub fn playRate(self: *const SidPlayer) f64 {
        return self.clockRate() / @as(f64, @floatFromInt(self.cycles_to_next));
    }

    /// C64 clock in Hz.
    pub fn clockRate(self: *const SidPlayer) f64 {
        return if (self.sid_file.isNtsc()) clock_ntsc else clock_pal;
    }

    fn frameCycles(self: *const SidPlayer) u32 {
        return self.sid_file.frameCycles();
    }

    /// A CIA timer counts from its latch down to 0, and one more to reload.
    fn timerCycles(self: *const SidPlayer, latch_address: u16) u32 {
        const mem = &self.c64.mem.data;
        return (@as(u32, mem[latch_address + 1]) << 8 | mem[latch_address]) + 1;
    }

    /// Calls a routine that ends with RTS. false: still running after
    /// `max_cycles`.
    fn callRoutine(self: *SidPlayer, address: u16, max_cycles: u32) bool {
        const hook = self.on_write orelse
            return self.c64.callWithLimit(address, max_cycles);

        const cpu = &self.c64.cpu;
        const sid = &self.c64.sid;
        const started = cpu.cycles_executed;
        defer {
            sid.reg_written = sid.ext_reg_written;
            sid.reg_changed = sid.ext_reg_changed;
        }

        // zig64 only watches the first SID, the others are plain memory here
        var extra: [2]?ExtraSid = .{ null, null };
        for (&extra, 0..) |*chip, i| {
            const address_of = self.sid_file.extraSidAddress(@intCast(i));
            if (address_of) |base| chip.* = .init(self.c64, base);
        }

        self.enterRoutine(address);
        while (cpu.cycles_executed -% started < max_cycles) {
            const step = cpu.runStep();
            if (sid.reg_written) hook.write(
                hook.ctx,
                @truncate(sid.last_write_cycle -% started),
                sid.base_address + @as(u16, @intCast(sid.reg_written_idx)),
                sid.reg_written_val,
            );
            for (&extra) |*chip| if (chip.*) |*c|
                c.report(self.c64, hook, cpu.cycles_executed -% started);
            if (step == 0) return true;
        }
        return false;
    }

    /// Finds the writes to a second or third SID by their changes.
    const ExtraSid = struct {
        base: u16,
        seen: [25]u8,

        fn init(c64: *const C64, base: u16) ExtraSid {
            return .{ .base = base, .seen = c64.mem.data[base..][0..25].* };
        }

        fn report(
            self: *ExtraSid,
            c64: *const C64,
            hook: WriteHook,
            cycle: u32,
        ) void {
            const now: [25]u8 = c64.mem.data[self.base..][0..25].*;
            if (std.mem.eql(u8, &now, &self.seen)) return;
            for (now, self.seen, 0..) |value, old, i| {
                if (value != old) hook.write(
                    hook.ctx,
                    cycle,
                    self.base + @as(u16, @intCast(i)),
                    value,
                );
            }
            self.seen = now;
        }
    };

    /// When a timer triggers the next call: `first` cycles after the last one,
    /// then every `period`. Ticks while the routine is `busy` are lost.
    fn nextTick(first: u32, period: u32, busy: u32) u32 {
        if (first > busy) return first;
        return first + ((busy - first) / period + 1) * period;
    }

    // Bit 4 in a timer's control register restarts it from the latch at once.
    // The C64 forgets the bit after that, zig64 keeps what was written.
    fn clearForceLoad(self: *SidPlayer) void {
        if (self.loadsTo(dc0e)) return; // that is program code
        self.c64.mem.data[dc0e] &= ~@as(u8, 0x10);
        self.c64.mem.data[dc0f] &= ~@as(u8, 0x10);
    }

    fn forceLoaded(self: *const SidPlayer, control_address: u16) bool {
        return self.c64.mem.data[control_address] & 0x10 != 0;
    }

    /// The interrupt setup a tune finds when its init routine is called.
    /// See "The SID file environment" in HVSC's SID_file_format.txt
    fn powerOnIrqs(self: *SidPlayer) void {
        const mem = &self.c64.mem.data;
        const cia = self.sid_file.isRsid() or
            self.sid_file.isCiaTimed(self.song);

        self.cia_irq_mask = if (cia) 1 else 0;

        // zig64 has no extra RAM under the I/O area: do not overwrite a tune
        // that loads there
        if (self.loadsTo(dc04)) return;

        // the KERNAL sets timer A to 60 Hz
        const latch: u16 = if (self.sid_file.isNtsc()) 0x4295 else 0x4025;
        mem[dc04] = @truncate(latch);
        mem[dc04 + 1] = @truncate(latch >> 8);
        mem[dc06] = 0xFF;
        mem[dc06 + 1] = 0xFF;
        mem[dc0d] = 0;
        mem[dc0e] = 1; // timer A runs
        mem[dc0f] = 0;
        mem[d01a] = if (cia) 0 else 1;
    }

    fn loadsTo(self: *const SidPlayer, address: u16) bool {
        const data = self.sid_file.getSidDataSlice();
        var start: usize = self.sid_file.header.load_address;
        var len = data.len;
        if (start == 0) {
            start = @as(usize, data[1]) << 8 | data[0];
            len -= 2;
        }
        return address >= start and address < start + len;
    }

    /// Which ROMs are visible depends on where the called routine is.
    fn setBank(self: *SidPlayer, address: u16) void {
        self.c64.mem.data[0x01] = switch (address) {
            0x0000...0x9FFF => 0x37,
            0xA000...0xCFFF => 0x36,
            0xD000...0xDFFF => 0x34,
            0xE000...0xFFFF => 0x35,
        };
    }

    // -- tunes with their own interrupt handler

    fn kernalVisible(self: *const SidPlayer) bool {
        return self.c64.mem.data[0x01] & 2 != 0;
    }

    /// The handler the tune has installed, null if there is none.
    fn irqHandler(self: *const SidPlayer) ?u16 {
        const mem = &self.c64.mem.data;
        const vector: u16 = if (self.kernalVisible()) 0x0314 else 0xFFFE;
        const address = @as(u16, mem[vector + 1]) << 8 | mem[vector];
        return if (address == 0) null else address;
    }

    /// Calls the interrupt handler, then finds out what triggers it next.
    fn playIrq(self: *SidPlayer) !void {
        const mem = &self.c64.mem.data;
        const cpu = &self.c64.cpu;

        // let the due sources fire, and show the handler which ones they are
        const elapsed = self.cycles_to_next;
        var fired = [_]bool{false} ** 3;
        for (&self.countdown, &fired, self.irqPeriods()) |*left, *f, reload| {
            if (left.* == 0) continue;
            f.* = left.* <= elapsed;
            left.* = if (f.*) reload else left.* - elapsed;
        }
        self.clearForceLoad();
        const timer_a = fired[@intFromEnum(IrqSource.timer_a)];
        const timer_b = fired[@intFromEnum(IrqSource.timer_b)];
        mem[d019] = if (fired[@intFromEnum(IrqSource.raster)]) 0x81 else 0;
        mem[dc0d] = @as(u8, @intFromBool(timer_a)) |
            @as(u8, @intFromBool(timer_b)) << 1;
        if (mem[dc0d] != 0) mem[dc0d] |= 0x80;

        // the tune has turned all its interrupts off
        if (std.mem.allEqual(bool, &fired, false)) return self.scheduleIrq(0);

        const handler = self.irqHandler() orelse return error.NoPlayRoutine;
        self.enterRoutine(handler);
        cpu.pushW(0); // the interrupted program: RTI ends the call
        self.push(0);
        // the KERNAL saves A, X, Y before it jumps through $0314
        if (self.kernalVisible()) for (0..3) |_| self.push(0);

        const started = cpu.cycles_executed;
        if (!self.runWatched(max_play_cycles, true))
            return error.SidPlayDoesNotReturn;
        self.scheduleIrq(cpu.cycles_executed -% started);
    }

    fn push(self: *SidPlayer, value: u8) void {
        const cpu = &self.c64.cpu;
        self.c64.mem.data[0x100 | @as(u16, cpu.sp)] = value;
        cpu.sp -%= 1;
    }

    fn enterRoutine(self: *SidPlayer, address: u16) void {
        const cpu = &self.c64.cpu;
        cpu.status = 0x00;
        cpu.psToFlags();
        cpu.sp = 0xFF;
        cpu.pc = address;
        cpu.rti_exited = false;
        self.c64.sid.ext_reg_written = false;
        self.c64.sid.ext_reg_changed = false;
    }

    /// Runs until the routine returns, and keeps track of the CIA interrupt
    /// mask. false: still running after max_cycles.
    fn runWatched(self: *SidPlayer, max_cycles: u32, is_irq: bool) bool {
        const mem = &self.c64.mem.data;
        const cpu = &self.c64.cpu;
        const sid = &self.c64.sid;
        defer {
            sid.reg_written = sid.ext_reg_written;
            sid.reg_changed = sid.ext_reg_changed;
        }

        // What reads as "these timers fired" is a mask when written: bit 7
        // set enables the other bits, clear disables them. (Writing the value
        // it already has goes unseen, but would not change the mask.)
        const icr = mem[dc0d];
        var cycles: u32 = 0;
        while (cycles < max_cycles) {
            if (is_irq and self.atKernalIrqExit()) return true;
            const step = cpu.runStep();
            if (mem[dc0d] != icr) {
                const bits = mem[dc0d] & 0x1F;
                if (mem[dc0d] & 0x80 != 0)
                    self.cia_irq_mask |= bits
                else
                    self.cia_irq_mask &= ~bits;
                mem[dc0d] = icr;
            }
            if (step == 0) return true;
            // RTI with nothing left on the stack
            if (is_irq and cpu.opcode_last == 0x40 and cpu.sp == 0xFF)
                return true;
            cycles += step;
        }
        return false;
    }

    /// At a JMP to one of the ends of the KERNAL's interrupt routine.
    fn atKernalIrqExit(self: *const SidPlayer) bool {
        const mem = &self.c64.mem.data;
        const pc = self.c64.cpu.pc;
        if (!self.kernalVisible() or mem[pc] != 0x4C) return false;
        return switch (@as(u16, mem[pc +% 2]) << 8 | mem[pc +% 1]) {
            0xEA31, 0xEA7E, 0xEA81 => true,
            else => false,
        };
    }

    fn irqPeriods(self: *const SidPlayer) [3]u32 {
        return .{
            self.frameCycles(),
            self.timerCycles(dc04),
            self.timerCycles(dc06),
        };
    }

    /// Finds the source that is due next, after a call that took `busy` cycles.
    fn scheduleIrq(self: *SidPlayer, busy: u32) void {
        const mem = &self.c64.mem.data;
        const enabled = [3]bool{
            mem[d01a] & 1 != 0,
            self.cia_irq_mask & 1 != 0 and mem[dc0e] & 1 != 0,
            self.cia_irq_mask & 2 != 0 and mem[dc0f] & 1 != 0,
        };
        const restarted = [3]bool{
            false,
            self.forceLoaded(dc0e),
            self.forceLoaded(dc0f),
        };

        var next: u32 = 0;
        for (
            &self.countdown,
            enabled,
            restarted,
            self.irqPeriods(),
        ) |*left, on, restart, period| {
            if (!on) {
                left.* = 0;
                continue;
            }
            if (left.* == 0 or restart) left.* = period;
            left.* = nextTick(left.*, period, busy);
            if (next == 0 or left.* < next) next = left.*;
        }
        // all off: nothing to call any more, go on at frame rate
        self.cycles_to_next = if (next == 0) self.frameCycles() else next;
    }
};
