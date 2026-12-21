//! End-to-end reflow tests via Screen.resize. The reflow.zig
//! module has unit tests for build/trim/rechunk/positionInLogicals;
//! this file exercises the integration: Screen ingests bytes,
//! resize() is called with new cols, the result must preserve
//! soft-wrapped text correctly.

const std = @import("std");
const cell_mod = @import("cell.zig");
const Harness = @import("../parser/test_harness.zig").Harness;
const Screen = @import("screen.zig").Screen;

const wide_left: u8 = cell_mod.FLAG_WIDE_LEFT;
const wide_cont: u8 = cell_mod.FLAG_WIDE_CONT;

fn expectLineWidePairsValid(cells: []const @import("cell.zig").Cell) !void {
    for (cells, 0..) |cell, col| {
        const pair_flags = cell.flags & (wide_left | wide_cont);
        if (pair_flags == wide_left) {
            try std.testing.expect(cell.rune != 0);
            try std.testing.expect(col + 1 < cells.len);
            try std.testing.expectEqual(wide_cont, cells[col + 1].flags & (wide_left | wide_cont));
            try std.testing.expectEqual(@as(u32, 0), cells[col + 1].rune);
        } else if (pair_flags == wide_cont) {
            try std.testing.expect(col > 0);
            try std.testing.expectEqual(wide_left, cells[col - 1].flags & (wide_left | wide_cont));
            try std.testing.expect(cells[col - 1].rune != 0);
        } else {
            try std.testing.expectEqual(@as(u8, 0), pair_flags);
        }
    }
}

fn expectAllWidePairsValid(screen: *Screen) !void {
    for (screen.active) |line| try expectLineWidePairsValid(line.cells);
    var i: u32 = 0;
    while (i < screen.scrollbackCount()) : (i += 1) {
        try expectLineWidePairsValid(screen.scrollbackLine(i).cells);
    }
}

fn expectWidePair(screen: *Screen, row: u16, col: u16, rune: u32) !void {
    const cells = screen.line(row).cells;
    try std.testing.expect(col + 1 < cells.len);
    try std.testing.expectEqual(rune, cells[col].rune);
    try std.testing.expectEqual(wide_left, cells[col].flags & (wide_left | wide_cont));
    try std.testing.expectEqual(@as(u32, 0), cells[col + 1].rune);
    try std.testing.expectEqual(wide_cont, cells[col + 1].flags & (wide_left | wide_cont));
}

fn expectClusterForRune(screen: *Screen, rune: u32, expected: []const u32) !void {
    var found = false;
    for (screen.active, 0..) |line, row| {
        for (line.cells, 0..) |cell, col| {
            if (cell.rune != rune) continue;
            found = true;
            try std.testing.expectEqualSlices(u32, expected, screen.clusterAt(@intCast(row), @intCast(col)));
        }
    }
    try std.testing.expect(found);
}

test "reflow: widening rejoins soft-wrapped logical line" {
    var h = try Harness.init(std.testing.allocator, 5, 4);
    defer h.deinit();
    h.arm();
    // "hellowor" wraps in 5-col screen: row0="hello", row1="wor"
    h.feed("hellowor");
    try h.expectLine(0, "hello");
    try h.expectLine(1, "wor");
    // Widen to 10 cols — should rejoin into a single row.
    try h.screen.resize(10, 4);
    try h.expectLine(0, "hellowor");
}

test "reflow: narrowing splits a long line into multiple rows" {
    var h = try Harness.init(std.testing.allocator, 10, 4);
    defer h.deinit();
    h.arm();
    h.feed("hellowor");
    try h.screen.resize(5, 4);
    try h.expectLine(0, "hello");
    try h.expectLine(1, "wor");
}

test "reflow: trimming preserves a wide pair in the final old columns" {
    var h = try Harness.init(std.testing.allocator, 4, 6);
    defer h.deinit();
    h.arm();
    h.feed("ab\xe7\x95\x8c");

    try expectWidePair(h.screen, 0, 2, 0x754C);
    try h.screen.resize(6, 6);
    try expectWidePair(h.screen, 0, 2, 0x754C);
    try expectAllWidePairsValid(h.screen);

    try h.expectLine(0, "ab\xe7\x95\x8c");
}

test "reflow: a wide glyph moves when only one column remains" {
    var h = try Harness.init(std.testing.allocator, 5, 6);
    defer h.deinit();
    h.arm();
    h.feed("abcd\xe7\x95\x8cx");

    try std.testing.expectEqual(@as(u32, 0), h.screen.line(0).cells[4].rune);
    try expectWidePair(h.screen, 1, 0, 0x754C);
    try std.testing.expect(h.screen.line(1).continues_above);

    try h.screen.resize(6, 6);
    try expectWidePair(h.screen, 0, 4, 0x754C);
    try std.testing.expectEqual(@as(u32, 'x'), h.screen.line(1).cells[0].rune);
    try std.testing.expect(h.screen.line(1).continues_above);

    try h.screen.resize(5, 6);
    try std.testing.expectEqual(@as(u32, 0), h.screen.line(0).cells[4].rune);
    try expectWidePair(h.screen, 1, 0, 0x754C);
    try std.testing.expectEqual(@as(u32, 'x'), h.screen.line(1).cells[2].rune);
    try expectAllWidePairsValid(h.screen);
}

test "reflow: wide pair honors exact and off-by-one boundaries" {
    var h = try Harness.init(std.testing.allocator, 8, 6);
    defer h.deinit();
    h.arm();
    h.feed("ab\xe7\x95\x8cc");

    try h.screen.resize(4, 6);
    try expectWidePair(h.screen, 0, 2, 0x754C);
    try std.testing.expectEqual(@as(u32, 'c'), h.screen.line(1).cells[0].rune);
    try std.testing.expect(h.screen.line(1).continues_above);
    try h.expectCursor(1, 1);

    try h.screen.resize(3, 6);
    try std.testing.expectEqual(@as(u32, 0), h.screen.line(0).cells[2].rune);
    try expectWidePair(h.screen, 1, 0, 0x754C);
    try std.testing.expectEqual(@as(u32, 'c'), h.screen.line(1).cells[2].rune);
    try h.expectCursor(1, 2);

    try h.screen.resize(5, 6);
    try expectWidePair(h.screen, 0, 2, 0x754C);
    try std.testing.expectEqual(@as(u32, 'c'), h.screen.line(0).cells[4].rune);
    try expectAllWidePairsValid(h.screen);
}

test "reflow: CJK emoji and combining clusters survive round trips" {
    const text = "a\xe7\x95\x8c\xcc\x81\xf0\x9f\x99\x82\xef\xb8\x8fb";
    var h = try Harness.init(std.testing.allocator, 8, 10);
    defer h.deinit();
    h.arm();
    h.feed(text);

    const widths = [_]u16{ 4, 6, 3, 5, 8, 4, 7, 3, 8 };
    for (widths) |width| {
        try h.screen.resize(width, 10);
        try expectAllWidePairsValid(h.screen);
        try expectClusterForRune(h.screen, 0x754C, &.{0x0301});
        try expectClusterForRune(h.screen, 0x1F642, &.{0xFE0F});

        const extracted = try h.screen.extractScrollback(std.testing.allocator);
        defer std.testing.allocator.free(extracted);
        try std.testing.expect(std.mem.startsWith(u8, extracted, text));
    }
}

test "reflow: separate logical lines stay separate" {
    var h = try Harness.init(std.testing.allocator, 10, 4);
    defer h.deinit();
    h.arm();
    h.feed("foo\r\nbar\r\nbaz");
    try h.screen.resize(20, 4);
    try h.expectLine(0, "foo");
    try h.expectLine(1, "bar");
    try h.expectLine(2, "baz");
}

test "reflow: widening rejoins scrollback content too" {
    var h = try Harness.init(std.testing.allocator, 5, 2);
    defer h.deinit();
    h.arm();
    // "abcdefghij" wraps to 2 rows, then '\n' pushes them to scrollback.
    h.feed("abcdefghij\r\n");
    try std.testing.expect(h.screen.scrollbackCount() > 0);
    try h.screen.resize(10, 2);
    // After widening, the wrapped pair rejoins into one logical line.
    // Where it ends up depends on scrollback pressure, but the joined
    // text should be retrievable.
    var found_abc = false;
    var i: u32 = 0;
    while (i < h.screen.scrollbackCount()) : (i += 1) {
        const sb = h.screen.scrollbackLine(i);
        var col: usize = 0;
        while (col < sb.cells.len) : (col += 1) {
            if (sb.cells[col].rune == 'a') {
                // Check the whole word follows.
                if (col + 9 < sb.cells.len and
                    sb.cells[col + 9].rune == 'j')
                {
                    found_abc = true;
                }
            }
        }
    }
    // It might also be on the active screen depending on row count.
    if (!found_abc) {
        const r = try h.line(std.testing.allocator, 0);
        defer std.testing.allocator.free(r);
        if (std.mem.indexOf(u8, r, "abcdefghij") != null) found_abc = true;
    }
    try std.testing.expect(found_abc);
}

test "reflow: cursor follows its logical position on widen" {
    var h = try Harness.init(std.testing.allocator, 5, 4);
    defer h.deinit();
    h.arm();
    h.feed("hellowor"); // cursor at row 1 col 3 (after 'r')
    try h.expectCursor(1, 3);
    try h.screen.resize(10, 4);
    // After widening, cursor should be at row 0 col 8 (after the 'r'
    // in "hellowor").
    try h.expectCursor(0, 8);
}

test "reflow: cursor follows its logical position on narrow" {
    var h = try Harness.init(std.testing.allocator, 10, 4);
    defer h.deinit();
    h.arm();
    h.feed("hellowor"); // cursor at row 0 col 8
    try h.screen.resize(5, 4);
    // After narrowing, cursor should be at row 1 col 3.
    try h.expectCursor(1, 3);
}

test "resize: the next print stays after a full line through height and width changes" {
    var h = try Harness.init(std.testing.allocator, 4, 3);
    defer h.deinit();
    h.arm();
    h.feed("abcd");
    try h.screen.resize(4, 4);
    h.feed("e");
    try h.expectLine(0, "abcd");
    try h.expectLine(1, "e");
    try h.screen.resize(5, 4);
    h.feed("f");
    try h.expectLine(0, "abcde");
    try h.expectLine(1, "f");
    try h.screen.resize(3, 4);
    try h.screen.resize(8, 4);
    h.feed("g");
    try h.expectLine(0, "abcdefg");
}

test "resize: pending wrap stays after the last printed cell before a soft-wrapped suffix" {
    var h = try Harness.init(std.testing.allocator, 4, 4);
    defer h.deinit();
    h.arm();
    h.feed("abcdef\x1b[1;4HD");
    try std.testing.expect(h.screen.pending_wrap);
    try h.screen.resize(2, 4);
    h.feed("\rX");
    try h.expectLine(0, "ab");
    try h.expectLine(1, "XD");
    try h.expectLine(2, "ef");
}

test "resize: pending wrap follows a wide glyph even when collapsed to one column" {
    var h = try Harness.init(std.testing.allocator, 4, 4);
    defer h.deinit();
    h.arm();
    h.feed("abcdef\x1b[1;3H\u{754c}");
    try h.screen.resize(2, 4);
    try h.expectCursor(1, 1);
    try std.testing.expect(h.screen.pending_wrap);
    try h.screen.resize(1, 6);
    try h.expectCursor(2, 0);
    try std.testing.expect(h.screen.pending_wrap);
    h.feed("!");
    try h.expectLine(2, "\u{754c}");
    try h.expectLine(3, "!");
    try h.expectLine(4, "f");
}

test "resize: widening exposes space before a wide soft-wrapped suffix" {
    var h = try Harness.init(std.testing.allocator, 4, 4);
    defer h.deinit();
    h.arm();
    h.feed("abcd\u{754c}\x1b[1;4HD");
    try h.screen.resize(5, 4);
    try h.expectCursor(0, 4);
    try std.testing.expect(!h.screen.pending_wrap);
    h.feed("X");
    try h.expectLine(0, "abcDX");
    try h.expectLine(1, "\u{754c}");
    try h.expectWidePairsWellFormed();
}

test "resize: widening a full alternate screen row exposes its insertion point" {
    var h = try Harness.init(std.testing.allocator, 4, 3);
    defer h.deinit();
    h.arm();
    h.feed("\x1b[?1049hab\u{754c}");
    try h.screen.resize(7, 3);
    h.feed("!");
    try h.expectLine(0, "ab\u{754c}!");
    try h.expectWidePairsWellFormed();
}

test "resize: widening a full line ending in a wide character preserves its trailing half" {
    var h = try Harness.init(std.testing.allocator, 4, 3);
    defer h.deinit();
    h.arm();
    h.feed("ab\u{754c}");
    try h.screen.resize(7, 3);
    h.feed("!");
    try h.expectLine(0, "ab\u{754c}!");
    try h.expectWidePairsWellFormed();
}

test "resize: a cursor on a blank line after output never overwrites that output" {
    var h = try Harness.init(std.testing.allocator, 6, 5);
    defer h.deinit();
    h.arm();
    h.feed("hello\r\n\r\n  \r\x1b[3G");
    try h.screen.resize(4, 5);
    try h.expectCursor(3, 2);
    h.feed("ok\r\n");
    try h.screen.resize(10, 5);
    h.feed("next");
    try h.expectLine(0, "hello");
    try h.expectLine(1, "");
    try h.expectLine(2, "  ok");
    try h.expectLine(3, "next");
}

test "1049 restores the main insertion point after widening and dropping rows" {
    var h = try Harness.init(std.testing.allocator, 4, 4);
    defer h.deinit();
    h.arm();
    h.feed("\x1b[3;1Hab\u{754c}\x1b[?1049hfoo");
    try h.screen.resize(7, 2);
    h.feed("\x1b[?1049l!");
    try h.expectLine(1, "ab\u{754c}!");
    try h.expectWidePairsWellFormed();
}

test "DECRC follows a saved insertion point through main reflow" {
    var h = try Harness.init(std.testing.allocator, 8, 5);
    defer h.deinit();
    h.arm();
    h.feed("abcdef\x1b7\r\nnext");
    try h.screen.resize(3, 5);
    h.feed("\x1b8!");
    try h.expectLine(0, "abc");
    try h.expectLine(1, "def");
    try h.expectLine(2, "!ex");
    try h.expectLine(3, "t");
}

test "DECRC follows a save through the viewport origin, but an unsaved cursor stays home" {
    for ([_]bool{ true, false }) |save| {
        var h = try Harness.init(std.testing.allocator, 8, 2);
        defer h.deinit();
        h.arm();
        h.feed("abcdefghi\x1b[1;5H");
        if (save) h.feed("\x1b7");
        try h.screen.resize(4, 2);
        try h.expectLine(0, "efgh");
        try h.screen.resize(8, 2);
        h.feed("\x1b8X");
        try h.expectLine(0, if (save) "abcdXfgh" else "Xbcdefgh");
        try h.expectLine(1, "i");
    }
}

test "a saved cursor in trailing padding cannot push live text into history" {
    var h = try Harness.init(std.testing.allocator, 8, 4);
    defer h.deinit();
    h.arm();
    h.feed("\x1b[4;2H\x1b7\x1b[Habcdef");
    try h.screen.resize(3, 4);
    try h.expectLine(0, "abc");
    try h.expectLine(1, "def");
    h.feed("\x1b8");
    try h.expectCursor(3, 1);
}

test "reflow: rows-only resize doesn't reflow content" {
    var h = try Harness.init(std.testing.allocator, 5, 4);
    defer h.deinit();
    h.arm();
    h.feed("hellowor");
    try h.screen.resize(5, 6);
    // Same content, just more rows now.
    try h.expectLine(0, "hello");
    try h.expectLine(1, "wor");
}

test "reflow: alt screen does NOT reflow" {
    var h = try Harness.init(std.testing.allocator, 5, 4);
    defer h.deinit();
    h.arm();
    h.feed("\x1b[?1049h"); // → alt
    h.feed("hellowor");
    try h.screen.resize(10, 4);
    // Alt screen truncates/pads — content stays at original width
    // (each row is just widened to 10 cols with trailing blanks),
    // soft-wrap is NOT rejoined.
    try h.expectLine(0, "hello");
    try h.expectLine(1, "wor");
}

test "reflow: scrollback past 65535 rows keeps cursor and clusters placed" {
    // Regression: reflowMain used to hand `positionInLogicals` a u16 row
    // index. `scrollback` is a u32 config key, so once scrollback + rows
    // exceeds 65535 the index truncated (illegal behaviour under
    // ReleaseFast) and both the cursor and every cluster key were
    // remapped against the wrong logical line.
    const Cell = @import("cell.zig").Cell;
    var h = try Harness.init(std.testing.allocator, 5, 4);
    defer h.deinit();
    h.arm();

    const sb_lines: usize = 65_600;
    h.screen.scrollback_capacity = sb_lines;
    try h.screen.reserveScrollbackPushes(sb_lines);
    var pushed: usize = 0;
    while (pushed < sb_lines) : (pushed += 1) {
        const cells = try std.testing.allocator.alloc(Cell, h.screen.cols);
        @memset(cells, .{});
        switch (h.screen.pushScrollbackTakeOld(cells, h.screen.nextLineId(), false)) {
            .retained => {},
            .caller_owned => |old| std.testing.allocator.free(old),
        }
    }
    try std.testing.expectEqual(@as(u32, sb_lines), h.screen.scrollbackCount());

    // "hellowor" wraps to rows 0-1; the combining acute attaches to 'r'.
    h.feed("hellowor\xcc\x81");
    try h.expectCursor(1, 3);
    try std.testing.expectEqual(@as(usize, 1), h.screen.clusterAt(1, 2).len);

    try h.screen.resize(10, 4);

    // The blanks stay their own logical lines, so the rejoined
    // "hellowor" is the last of sb_lines + 1 rows: active row 3.
    try h.expectCursor(3, 8);
    try std.testing.expectEqual(@as(u32, 'r'), h.screen.cellAt(3, 7).rune);
    try std.testing.expectEqual(@as(usize, 1), h.screen.clusterAt(3, 7).len);
}

test "a height shrink gives up blank rows before it scrolls text away" {
    // The width does not change in the first pass and does in the second:
    // the reflow path and the height-only path must agree.
    for ([_]u16{ 10, 12 }) |cols| {
        var h = try Harness.init(std.testing.allocator, 10, 24);
        defer h.deinit();
        h.arm();
        h.feed("one\r\ntwo\r\nthree\r\n$ ");
        try h.screen.resize(cols, 12);
        try h.expectLine(0, "one");
        try h.expectLine(2, "three");
        try h.expectCursor(3, 2);
        try std.testing.expectEqual(@as(u32, 0), h.screen.scrollbackCount());

        // Two rows more than fit: exactly those two scroll out.
        h.feed("x\r\nfour\r\nfive");
        try h.screen.resize(if (cols == 10) 10 else 14, 4);
        try std.testing.expectEqual(@as(u32, 2), h.screen.scrollbackCount());
        try h.expectLine(0, "three");
        try h.expectLine(3, "five");
        try h.expectCursor(3, 4);
    }
}

test "a height shrink keeps the cursor's row when text sits below it" {
    for ([_]u16{ 10, 12 }) |cols| {
        var h = try Harness.init(std.testing.allocator, 10, 6);
        defer h.deinit();
        h.arm();
        h.feed("a\r\nb\r\nc\r\nd\r\ne\r\nf\x1b[2;2H");
        try h.screen.resize(cols, 3);
        try h.expectLine(0, "b");
        try h.expectLine(2, "d");
        try h.expectCursor(0, 1);
        try std.testing.expectEqual(@as(u32, 1), h.screen.scrollbackCount());
    }
}

test "a height shrink under an alt-screen app keeps the shell's text in place" {
    var h = try Harness.init(std.testing.allocator, 10, 24);
    defer h.deinit();
    h.arm();
    h.feed("one\r\ntwo\r\n$ \x1b[?1049hvim");
    try h.screen.resize(10, 12);
    h.feed("\x1b[?1049l");
    try h.expectLine(0, "one");
    try h.expectLine(2, "$");
    try h.expectCursor(2, 2);
    try std.testing.expectEqual(@as(u32, 0), h.screen.scrollbackCount());
}

test "a width change keeps the command zones on their output" {
    var h = try Harness.init(std.testing.allocator, 12, 8);
    defer h.deinit();
    h.arm();
    h.feed("\x1b]133;A\x07$ one\r\n\x1b]133;C\x07first output line\r\n\x1b]133;D;3\x07");
    h.feed("\x1b]133;A\x07$ two\r\n\x1b]133;C\x07second\r\n");
    try h.screen.resize(30, 8);
    // The zone completed before the resize still covers its one row.
    const zone = h.screen.cmdZone(0).?;
    try std.testing.expectEqual(@as(?i32, 1), h.screen.rowForLineId(zone.start_id));
    try std.testing.expectEqual(@as(?i32, 2), h.screen.rowForLineId(zone.end_id));
    try std.testing.expect(h.screen.lastCommandOutputAvailable());

    // The one open across the resize closes around its output.
    h.feed("third\r\n\x1b]133;D;0\x07");
    const out = (try h.screen.extractLastCommandOutput(std.testing.allocator)) orelse return error.NoZone;
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("second\nthird\n", out);

    // Prompt marks follow too.
    try std.testing.expectEqual(@as(?i32, 0), h.screen.rowForLineId(h.screen.prompt_marks[0]));
    try std.testing.expectEqual(@as(?i32, 2), h.screen.rowForLineId(h.screen.prompt_marks[1]));
}
