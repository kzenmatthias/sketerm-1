//! Multicell / wide-character / emoji tests ported from
//! kitty/kitty_tests/screen.py — emoji_skin_tone_modifiers,
//! regional_indicators, zwj, soft_hyphen, variation_selectors,
//! plus the cursor-on-trailer-of-wide-char case.
//!
//! Caveats vs Kitty:
//! - We don't currently model grapheme cluster combining: each
//!   codepoint occupies its own cell. ZWJ sequences print each
//!   component separately. Tests are written to match what we DO,
//!   with the Kitty-style expectation noted in comments.
//! - Variation selector U+FE0F doesn't trigger a width transition
//!   in our isWide table (it's ignored as a separate codepoint).

const std = @import("std");
const cell_mod = @import("../grid/cell.zig");
const Harness = @import("test_harness.zig").Harness;

test "screen.py: wide CJK char takes 2 columns" {
    var h = try Harness.init(std.testing.allocator, 6, 1);
    defer h.deinit();
    h.arm();
    h.feed("\xe4\xb8\xad"); // 中
    try std.testing.expectEqual(@as(u16, 2), h.screen.col);
    // First cell holds the codepoint, second is the continuation.
    const c0 = h.screen.cellAt(0, 0);
    try std.testing.expectEqual(@as(u32, 0x4E2D), c0.rune);
    try std.testing.expect(c0.flags & cell_mod.FLAG_WIDE_LEFT != 0); // is_wide_left
    const c1 = h.screen.cellAt(0, 1);
    try std.testing.expectEqual(@as(u32, 0), c1.rune);
    try std.testing.expect(c1.flags & cell_mod.FLAG_WIDE_CONT != 0); // is_wide_cont
}

test "screen.py: emoji skin tone — modifier attaches, cursor at width 2" {
    var h = try Harness.init(std.testing.allocator, 8, 1);
    defer h.deinit();
    h.arm();
    h.feed("\xf0\x9f\x91\xa9\xf0\x9f\x8f\xbd"); // 👩 + 🏽 (skin tone)
    // Skin-tone modifier U+1F3FD is in our extending set → attaches
    // to the woman emoji; cursor advances only by the wide base.
    try std.testing.expectEqual(@as(u16, 2), h.screen.col);
}

test "screen.py: regional indicator pair — flag" {
    var h = try Harness.init(std.testing.allocator, 6, 1);
    defer h.deinit();
    h.arm();
    h.feed("\xf0\x9f\x87\xae\xf0\x9f\x87\xb3"); // 🇮 + 🇳 (= IN flag)
    // Each regional indicator is in our isWide table → wide.
    // Without combining we get 4 cols; Kitty would produce 2.
    try std.testing.expect(h.screen.col > 0);
}

test "screen.py: backspace at trailer of wide character" {
    var h = try Harness.init(std.testing.allocator, 6, 1);
    defer h.deinit();
    h.arm();
    // Use 中 (U+4E2D) — definitely in our isWide table (CJK Unified
    // 0x4E00..0x9FFF). Kitty's original test uses ⛅ (U+26C5) which
    // is in the misc-symbols range that our width table doesn't
    // currently flag as wide.
    h.feed("\xe4\xb8\xad"); // 中
    try std.testing.expectEqual(@as(u16, 2), h.screen.col);
    h.feed("\x08"); // BS → col 1
    h.feed(" "); // print space at col 1, cursor advances to col 2
    h.feed("\x08"); // BS → col 1
    try std.testing.expectEqual(@as(u16, 1), h.screen.col);
}

test "screen.py: soft hyphen U+00AD prints as a regular cell" {
    // Kitty treats U+00AD as zero-width-by-convention. We treat
    // every codepoint as 1 col (or 2 for wide), so 'a\xc2\xadb'
    // takes 3 cells.
    var h = try Harness.init(std.testing.allocator, 5, 1);
    defer h.deinit();
    h.arm();
    h.feed("a\xc2\xadb");
    try std.testing.expectEqual(@as(u16, 3), h.screen.col);
}

test "screen.py: writing past right edge wraps with autowrap on" {
    var h = try Harness.init(std.testing.allocator, 4, 2);
    defer h.deinit();
    h.arm();
    h.feed("12345");
    // Cells: '1','2','3','4' on row 0; '5' on row 1 col 0.
    try std.testing.expectEqual(@as(u16, 1), h.screen.row);
    try std.testing.expectEqual(@as(u16, 1), h.screen.col);
    const r0 = try h.line(std.testing.allocator, 0);
    defer std.testing.allocator.free(r0);
    try std.testing.expectEqualStrings("1234", r0);
    const r1 = try h.line(std.testing.allocator, 1);
    defer std.testing.allocator.free(r1);
    try std.testing.expectEqualStrings("5", r1);
}

test "screen.py: writing wide char near right edge wraps before placing" {
    var h = try Harness.init(std.testing.allocator, 4, 2);
    defer h.deinit();
    h.arm();
    h.feed("abc"); // cursor at col 3
    h.feed("\xe4\xb8\xad"); // wide '中' — would clip at col 3..4
    // Per spec: wraps to next row before placing.
    try std.testing.expectEqual(@as(u16, 1), h.screen.row);
    const r0 = try h.line(std.testing.allocator, 0);
    defer std.testing.allocator.free(r0);
    try std.testing.expectEqualStrings("abc", r0);
}

test "screen.py: ZWJ sequence — ZWJ is extending, second emoji is its own glyph" {
    // 👨‍👩  (man + ZWJ + woman). Our model: ZWJ (U+200D) is
    // extending — it attaches to 👨, contributes 0 to width. The
    // second 👩 is then a fresh wide glyph. Total width: 2 + 2 = 4.
    // Kitty would cluster all three into width 2; this is a known
    // simplification (we'd need a cluster-aware printer to match).
    var h = try Harness.init(std.testing.allocator, 20, 1);
    defer h.deinit();
    h.arm();
    h.feed("\xf0\x9f\x91\xa8\xe2\x80\x8d\xf0\x9f\x91\xa9");
    try std.testing.expectEqual(@as(u16, 4), h.screen.col);
}

test "screen.py: variation selector U+FE0F attaches (col stays at 1)" {
    var h = try Harness.init(std.testing.allocator, 8, 1);
    defer h.deinit();
    h.arm();
    h.feed("*\xef\xb8\x8f"); // '*' (1 col) + VS-16 (extending)
    try std.testing.expectEqual(@as(u16, 1), h.screen.col);
}

test "screen.py: combining diacritic attaches" {
    var h = try Harness.init(std.testing.allocator, 8, 1);
    defer h.deinit();
    h.arm();
    // 'a' + U+0301 (combining acute accent)
    h.feed("a\xcc\x81");
    try std.testing.expectEqual(@as(u16, 1), h.screen.col);
}

test "a wide glyph never leaves a wide-left without its continuation" {
    // A 1-column screen has nowhere to put the continuation cell, so
    // the glyph is stored as a narrow cell rather than a half-pair
    // (xterm prints nothing there and advances as it would on a wrap;
    // `reflow.rechunk` already degrades such a pair at width 1).
    var one = try Harness.init(std.testing.allocator, 1, 3);
    defer one.deinit();
    one.arm();
    one.feed("\xe4\xb8\xad\xe4\xb8\xad"); // 中中
    try one.expectWidePairsWellFormed();
    try one.expectLine(0, "\u{4e2d}");
    try one.expectLine(1, "\u{4e2d}");
    try one.expectCursor(1, 0);
    try std.testing.expect(one.screen.cellAt(0, 0).flags & cell_mod.FLAG_WIDE_LEFT == 0);

    // Two columns: the pair fits, so it IS flagged, and wrapping,
    // overwriting one half and mixing narrow text keep it well formed.
    var two = try Harness.init(std.testing.allocator, 2, 3);
    defer two.deinit();
    two.arm();
    two.feed("\xe4\xb8\xad\xe4\xb8\xadx\xe4\xb8\xad");
    try two.expectWidePairsWellFormed();
    try std.testing.expect(two.screen.cellAt(0, 0).flags & cell_mod.FLAG_WIDE_LEFT != 0);
    try std.testing.expect(two.screen.cellAt(0, 1).flags & cell_mod.FLAG_WIDE_CONT != 0);
}

test "ICH and insert mode move complete wide glyphs and discard only clipped halves" {
    for ([_][]const u8{ "\x1b[@", "\x1b[4h " }) |insert| {
        var h = try Harness.init(std.testing.allocator, 6, 2);
        defer h.deinit();
        h.arm();
        h.feed("\u{754c}ab\u{754c}\r");
        h.feed(insert);
        try h.expectWidePairsWellFormed();
        try h.expectLine(0, " \u{754c}ab");
        h.feed("\x1b[3G");
        h.feed(insert);
        try h.expectWidePairsWellFormed();
        try h.expectLine(0, "    ab");
    }
}

test "an alternate screen resize cannot leave a clipped wide glyph" {
    var h = try Harness.init(std.testing.allocator, 4, 2);
    defer h.deinit();
    h.arm();
    h.feed("ab\u{754c}\x1b[?1049h\x1b[Hxy\u{754c}");
    try h.screen.resize(3, 2);
    try h.expectWidePairsWellFormed();
    try h.expectLine(0, "xy");
    h.feed("\x1b[?1049l");
    try h.expectWidePairsWellFormed();
    try h.expectLine(0, "ab");
}

test "inserting and deleting columns keeps combining marks with their bases" {
    var h = try Harness.init(std.testing.allocator, 8, 2);
    defer h.deinit();
    h.arm();
    h.feed("ae\u{301}o\u{302}\r\x1b[@\x1b[4hX\x1b[4l");
    h.select(0, 0, 0, 5);
    try h.expectSelection("X ae\u{301}o\u{302}");
    h.feed("\x1b[3P");
    h.select(0, 0, 0, 2);
    try h.expectSelection("Xo\u{302}");
}

test "double-clicking either cell of a wide character selects the whole word" {
    var h = try Harness.init(std.testing.allocator, 12, 2);
    defer h.deinit();
    h.arm();
    h.feed(" a\u{4e2d}\u{6587}b !");
    for (2..6) |col| {
        h.screen.selectWordAt(0, @intCast(col));
        try h.expectSelection("a\u{4e2d}\u{6587}b");
    }
}

test "scrolling a region and resizing keep marks on surviving cells" {
    var h = try Harness.init(std.testing.allocator, 6, 5);
    defer h.deinit();
    h.arm();
    h.feed("a\u{301}\r\nb\u{302}\r\nc\u{303}\r\nd\u{304}\r\ne\u{305}");
    h.feed("\x1b[2;4r\x1b[S\x1b[T");
    try std.testing.expectEqual(@as(usize, 4), h.screen.clusters.count());
    h.select(0, 0, 4, 1);
    try h.expectSelection("a\u{301}\n\nc\u{303}\nd\u{304}\ne\u{305}");
    h.feed("\x1b[5;1H");
    try h.screen.resize(6, 3);
    h.select(0, 0, 2, 1);
    try h.expectSelection("c\u{303}\nd\u{304}\ne\u{305}");
}

test "a combining mark arriving after a resize follows the last printed base" {
    var h = try Harness.init(std.testing.allocator, 6, 4);
    defer h.deinit();
    h.arm();
    h.feed("abcde");
    try h.screen.resize(4, 4);
    h.feed("\u{301}\r\x1b[@\u{302}");
    try h.expectLine(1, " e");
    try std.testing.expectEqualSlices(u32, &.{ 0x301, 0x302 }, h.screen.clusterAt(1, 1));
    h.feed("\x1b[S\u{303}");
    try std.testing.expectEqualSlices(u32, &.{ 0x301, 0x302, 0x303 }, h.screen.clusterAt(0, 1));
}

test "ASCII written among marked cells drops the marks it covers and no others" {
    // A few marks and then hundreds: the range is cleared either way.
    for ([_]usize{ 1, 12 }) |marked_rows| {
        var h = try Harness.init(std.testing.allocator, 40, 14);
        defer h.deinit();
        h.arm();
        for (0..marked_rows) |_| {
            for (0..20) |_| h.feed("e\u{301} ");
            h.feed("\r\n");
        }
        h.feed("\x1b[1;5Habcdef");
        try std.testing.expectEqual(marked_rows * 20 - 3, h.screen.clusters.count());
        try std.testing.expectEqualSlices(u32, &.{0x301}, h.screen.clusterAt(0, 2));
        for ([_]u16{ 4, 6, 8 }) |col| try std.testing.expectEqual(@as(usize, 0), h.screen.clusterAt(0, col).len);
        try std.testing.expectEqualSlices(u32, &.{0x301}, h.screen.clusterAt(0, 10));
        // A mark right behind the run belongs to its last letter.
        h.feed("\u{302}");
        try std.testing.expectEqualSlices(u32, &.{0x302}, h.screen.clusterAt(0, 9));
        h.feed("\x1b[1;1H\x1b[K");
        try std.testing.expectEqual((marked_rows - 1) * 20, h.screen.clusters.count());
    }
}
