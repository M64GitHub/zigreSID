const std = @import("std");
const SDL = @cImport({
    @cInclude("SDL2/SDL.h");
});
const ReSid = @import("resid");

const Sid = ReSid.Sid;
const SidFile = ReSid.SidFile;
const SidRenderer = ReSid.SidRenderer;

const sampling_rate = 44100;

// Context for audio generation
const AudioContext = struct {
    renderer: *SidRenderer,
    mutex: std.Thread.Mutex,

    // Single buffer for audio
    buffer: [4096]i16,
    buf_ready: bool,

    buffer_counter: u64,
    playing: bool,
};

var stdout_buffer: [1024]u8 = undefined;
var stdout_writer = std.fs.File.stdout().writer(&stdout_buffer);
const stdout = &stdout_writer.interface;

fn playerThreadFunc(ctx: *AudioContext) !void {
    while (ctx.playing) {
        {
            ctx.mutex.lock();
            defer ctx.mutex.unlock();
            if (!ctx.buf_ready) {
                ctx.renderer.render(&ctx.buffer) catch |err| {
                    try stdout.print("[PLAYER] error: {}\n", .{err});
                    try stdout.flush();
                    ctx.playing = false;
                    return;
                };
                ctx.buf_ready = true;
                ctx.buffer_counter += 1;
            }
        }
        // wait until SDL consumes the buffer
        std.Thread.sleep(1 * std.time.ns_per_ms);
    }
}

fn audioCallback(
    userdata: ?*anyopaque,
    stream: [*c]u8,
    len: c_int,
) callconv(.c) void {
    const ctx: *AudioContext = @ptrCast(@alignCast(userdata));

    ctx.mutex.lock();
    defer ctx.mutex.unlock();

    const buffer: [*]i16 = @ptrCast(@alignCast(stream));
    const samples: usize = @intCast(@divExact(len, 2)); // 16-bit samples

    if (ctx.buf_ready) {
        // Copy from the filled buffer
        @memcpy(buffer[0..samples], ctx.buffer[0..samples]);
        ctx.buf_ready = false;
    } else {
        // Buffer not ready - output silence
        @memset(buffer[0..samples], 0);
    }
}

pub fn main() !void {
    const gpa = std.heap.page_allocator;

    // Parse command-line arguments
    const args = try std.process.argsAlloc(gpa);
    defer std.process.argsFree(gpa, args);

    if (args.len < 2) {
        try stdout.print("Usage: {s} <sidfile.sid>\n", .{args[0]});
        return error.InvalidArguments;
    }

    const sid_filename = args[1];

    // Load SID file
    try stdout.print("[SID PLAYER] Loading: {s}\n", .{sid_filename});
    var sid_file = SidFile.init();
    defer sid_file.deinit(gpa);

    try sid_file.load(gpa, sid_filename);
    try sid_file.printHeader();

    // Create audio Sid for rendering, with the chip the tune is made for
    var audio_sid = try Sid.init("audio_sid");
    defer audio_sid.deinit();
    _ = audio_sid.setChipModel(sid_file.chipModel());
    audio_sid.setSamplingRate(sampling_rate);

    // The renderer runs the tune on an emulated C64
    var renderer = try SidRenderer.init(gpa, sid_file, audio_sid);
    defer renderer.deinit();

    // Start the song (use start_song from header, 0-indexed)
    const song_number = sid_file.header.start_song - 1;
    try stdout.print("[SID PLAYER] Starting song #{d}, chip: {s}\n", .{
        song_number,
        sid_file.chipModel(),
    });
    renderer.start(song_number) catch |err| {
        try stdout.print("[ERROR] Cannot play this tune: {}\n", .{err});
        try stdout.flush();
        return err;
    };

    // Create audio context with single buffer
    var audio_ctx = AudioContext{
        .renderer = renderer,
        .mutex = std.Thread.Mutex{},
        .buffer = [_]i16{0} ** 4096,
        .buf_ready = false,
        .buffer_counter = 0,
        .playing = true,
    };

    // Initialize SDL audio
    if (SDL.SDL_Init(SDL.SDL_INIT_AUDIO) < 0) {
        try stdout.print(
            "[ERROR] Failed to initialize SDL: {s}\n",
            .{SDL.SDL_GetError()},
        );
        return error.SDLInitFailed;
    }
    defer SDL.SDL_Quit();

    var spec = SDL.SDL_AudioSpec{
        .freq = sampling_rate,
        .format = SDL.AUDIO_S16SYS,
        .channels = 1,
        .samples = 4096,
        .callback = audioCallback,
        .userdata = @ptrCast(&audio_ctx),
    };

    const dev = SDL.SDL_OpenAudioDevice(null, 0, &spec, null, 0);
    if (dev == 0) {
        try stdout.print(
            "[ERROR] Failed to open SDL audio device: {s}\n",
            .{SDL.SDL_GetError()},
        );
        return error.SDLAudioFailed;
    }
    defer SDL.SDL_CloseAudioDevice(dev);

    // Start audio
    SDL.SDL_PauseAudioDevice(dev, 0);
    try stdout.print("[SID PLAYER] Audio started at {d} Hz\n", .{sampling_rate});

    // Spawn playback thread
    const player_thread = try std.Thread.spawn(
        .{},
        playerThreadFunc,
        .{&audio_ctx},
    );
    defer player_thread.join();

    // Main loop - wait for user input
    try stdout.print("[SID PLAYER] Playing... Press Enter to stop.\n", .{});
    try stdout.flush();
    var read_buf: [1]u8 = undefined;
    var stdin_reader = std.fs.File.stdin().reader(&read_buf);
    const reader: *std.io.Reader = &stdin_reader.interface;
    // takeByte waits for input (a single readVec can return 0 bytes at once)
    _ = reader.takeByte() catch 0;

    // Stop playback
    audio_ctx.playing = false;
    SDL.SDL_PauseAudioDevice(dev, 1);
    try stdout.print(
        "[SID PLAYER] Stopped. Audio buffers played: {d}\n",
        .{audio_ctx.buffer_counter},
    );
    try stdout.flush();
}
