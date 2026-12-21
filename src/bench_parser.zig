//! Parser microbenchmark — measures bytes/sec through the VT500
//! state machine into the Screen. No GL, no PTY, no I/O cost.
//!
//! Run with:  zig build bench-parser
//!
//! Output is "throughput: NNN MB/s" + breakdown per workload.

const std = @import("std");
const Parser = @import("parser/vt.zig").Parser;
const Event = @import("parser/event.zig").Event;
const Screen = @import("grid/screen.zig").Screen;
const Pool = @import("grid/style_pool.zig").Pool;
const GridPass = @import("render/grid_pass.zig").GridPass;
const Atlas = @import("render/atlas.zig").Atlas;
const profile_mod = @import("util/profile.zig");

const Ctx = struct {
    screen: *Screen,
    allocator: std.mem.Allocator,
};

fn emit(user: ?*anyopaque, ev: Event) void {
    const ctx: *Ctx = @ptrCast(@alignCast(user.?));
    var mut_ev = ev;
    ctx.screen.apply(ev);
    mut_ev.deinit(ctx.allocator);
}

const Workload = struct {
    name: []const u8,
    sample: []const u8,
    repeats: usize,
    /// Fed once before the clock starts.
    prelude: []const u8 = "",
};

fn runOne(allocator: std.mem.Allocator, w: Workload) !void {
    var pool = try Pool.init(allocator);
    defer pool.deinit();
    const screen = try Screen.init(allocator, &pool, 80, 24);
    defer screen.deinit();
    var ctx = Ctx{ .screen = screen, .allocator = allocator };
    var parser = Parser.init(allocator);
    defer parser.deinit();

    parser.advance(w.prelude, emit, @ptrCast(&ctx));

    const total_bytes: usize = w.sample.len * w.repeats;
    const start = profile_mod.nanoTimestamp();
    var i: usize = 0;
    while (i < w.repeats) : (i += 1) {
        parser.advance(w.sample, emit, @ptrCast(&ctx));
    }
    const elapsed_ns: i128 = profile_mod.nanoTimestamp() - start;
    const elapsed_s: f64 = @as(f64, @floatFromInt(elapsed_ns)) / 1e9;
    const mb: f64 = @as(f64, @floatFromInt(total_bytes)) / (1024.0 * 1024.0);
    const mbps: f64 = mb / elapsed_s;
    std.debug.print(
        "{s:<28} {d:>10.2} MB in {d:>6.3}s = {d:>7.1} MB/s\n",
        .{ w.name, mb, elapsed_s, mbps },
    );
}

/// Time one overlay rebuild of a 200x60 pane with a full 10,000-line
/// ring. No GL: `buildVertices` only fills a CPU vertex list.
fn runOverlay(allocator: std.mem.Allocator, name: []const u8, line: []const u8, comptime setup: fn (*Screen) void) !void {
    var pool = try Pool.init(allocator);
    defer pool.deinit();
    const screen = try Screen.init(allocator, &pool, 200, 60);
    defer screen.deinit();
    var ctx = Ctx{ .screen = screen, .allocator = allocator };
    var parser = Parser.init(allocator);
    defer parser.deinit();
    for (0..12_000) |_| parser.advance(line, emit, @ptrCast(&ctx));
    setup(screen);

    var gp = GridPass.init(allocator);
    defer gp.deinit();
    gp.canvas_w = 1600;
    gp.canvas_h = 960;
    // Rows with no overlay glyphs only need metrics and page generations.
    var atlas: Atlas = undefined;
    atlas.cell_w = 8;
    atlas.cell_h = 16;
    atlas.ascent = 12;
    atlas.pages = @splat(.{});
    const clean: [60]bool = @splat(false);
    const frames: usize = 500;
    const start = profile_mod.nanoTimestamp();
    for (0..frames) |_| try gp.buildVertices(screen, &pool, &atlas, true, true, &clean);
    const elapsed_ns: i128 = profile_mod.nanoTimestamp() - start;
    const us = @as(f64, @floatFromInt(elapsed_ns)) / 1e3 / @as(f64, @floatFromInt(frames));
    std.debug.print("{s:<36} {d:>9.1} us/rebuild\n", .{ name, us });
}

fn failedZones(screen: *Screen) void {
    for (&screen.cmd_zones, 1..) |*z, id| z.* = .{ .start_id = id, .end_id = id + 1, .exit = 1 };
    screen.cmd_zones_len = screen.cmd_zones.len;
}

fn selectAll(screen: *Screen) void {
    screen.selection.start(0, 0, .normal);
    screen.selection.extend(59, 200);
}

pub fn main() !void {
    // What the shipped binaries run on, so the numbers are theirs.
    var gpa: @import("util/gpa.zig").Process = .{};
    defer gpa.deinit();
    const allocator = gpa.allocator();

    // Pre-compose a few workloads. Each `sample` represents one
    // "burst" the parser sees; `repeats` controls total bytes.

    // 1. Plain ASCII text + newlines (fast path, no escape sequences).
    const plain =
        "The quick brown fox jumps over the lazy dog. " ++
        "Pack my box with five dozen liquor jugs.\n" ++
        "Sphinx of black quartz, judge my vow.\n";

    // 2. Heavy SGR usage — every char wrapped in a colour change.
    var sgr_buf: [1024]u8 = undefined;
    var sgr_writer = std.Io.Writer.fixed(&sgr_buf);
    var k: u8 = 30;
    while (k <= 37) : (k += 1) {
        try sgr_writer.print("\x1b[{d}m{c}{c}", .{ k, 'A' + k - 30, 'a' + k - 30 });
    }
    try sgr_writer.writeAll("\x1b[0m\n");
    const sgr = sgr_writer.buffered();

    // 3. Truecolor SGR (most expensive parameter parsing path).
    const truecolor =
        "\x1b[38;2;255;128;0;48;2;0;0;0mhello\x1b[0m\n" ++
        "\x1b[38;2;0;255;128;48;2;32;32;32mworld\x1b[0m\n";

    // 4. CSI cursor moves — typical TUI traffic.
    const csi_moves =
        "\x1b[2J\x1b[H\x1b[5;10HX\x1b[1;1H\x1b[K" ++
        "\x1b[10;20HY\x1b[5A\x1b[3B\x1b[2C\x1b[1D\x1b[10;1H";

    // 4b. Truecolor gradient — every cell a UNIQUE color, the style
    // pool's worst case (image-as-halfblocks, gradient prompts).
    const grad_buf = try allocator.alloc(u8, 256 * 1024);
    defer allocator.free(grad_buf);
    var grad_writer = std.Io.Writer.fixed(grad_buf);
    var gi: u32 = 0;
    while (gi < 4096) : (gi += 1) {
        try grad_writer.print("\x1b[38;2;{d};{d};{d}m█", .{ gi & 0xFF, (gi >> 4) & 0xFF, (gi * 7) & 0xFF });
        if (gi % 64 == 63) try grad_writer.writeAll("\n");
    }
    try grad_writer.writeAll("\x1b[0m\n");
    const gradient = grad_writer.buffered();

    // 5. UTF-8 mixed (CJK + emoji).
    const utf8_mix =
        "Hello 中国 こんにちは 한국 🚀🎉🔥\n";

    // 7. A combining mark somewhere on screen while plain text scrolls
    // past it, and one on every line.
    const status_mark = "\x1b[1;1H\u{26A0}\u{FE0F} building\x1b[2;24r\x1b[2;1H";
    const marked_lines =
        "\u{26A0}\u{FE0F} warning: unused variable `tmp` in src/main.zig:120:14\r\n";

    // 8. A 4 KiB string body, the chunk size kitty graphics uses. The
    // Screen ignores this APC, so only the parser is timed.
    var apc_buf: [4096 + 5]u8 = @splat('A');
    @memcpy(apc_buf[0..3], "\x1b_X");
    @memcpy(apc_buf[apc_buf.len - 2 ..], "\x1b\\");

    const workloads = [_]Workload{
        .{ .name = "plain ASCII", .sample = plain, .repeats = 50_000 },
        .{ .name = "SGR colour churn", .sample = sgr, .repeats = 50_000 },
        .{ .name = "truecolor SGR", .sample = truecolor, .repeats = 50_000 },
        .{ .name = "CSI cursor moves", .sample = csi_moves, .repeats = 100_000 },
        .{ .name = "truecolor gradient", .sample = gradient, .repeats = 2_000 },
        .{ .name = "UTF-8 mix (CJK+emoji)", .sample = utf8_mix, .repeats = 50_000 },
        .{ .name = "ASCII beside a VS16 mark", .sample = plain, .repeats = 50_000, .prelude = status_mark },
        .{ .name = "a VS16 mark per line", .sample = marked_lines, .repeats = 100_000 },
        .{ .name = "4 KiB APC bodies", .sample = &apc_buf, .repeats = 50_000 },
    };

    std.debug.print("=== sketerm parser microbench ===\n", .{});
    std.debug.print("{s:<28} {s:>10}    {s:>6}   {s:>7}\n", .{ "workload", "bytes", "time", "MB/s" });
    std.debug.print("---------------------------------------------------------------\n", .{});
    for (workloads) |wkld| {
        try runOne(allocator, wkld);
    }

    std.debug.print("\n=== overlay rebuild, 200x60, 10k scrollback ===\n", .{});
    try runOverlay(allocator, "idle", "ok\r\n", struct {
        fn f(_: *Screen) void {}
    }.f);
    try runOverlay(allocator, "64 evicted failed commands", "ok\r\n", failedZones);
    try runOverlay(allocator, "CJK screen selected", "\u{65E5}\u{672C}\u{8A9E}\r\n", selectAll);
}
