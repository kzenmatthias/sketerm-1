//! Selection-extraction conformance tests inspired by
//! kitty/kitty_tests/screen.py::test_selection_as_text. We don't
//! support Kitty's word-/line-select-with-modifiers semantics yet,
//! so this focuses on the primitive: select a rectangle of cells
//! and extract the text.

const std = @import("std");
const Harness = @import("../parser/test_harness.zig").Harness;

test "selection_as_text: linear forward selection" {
    var h = try Harness.init(std.testing.allocator, 5, 3);
    defer h.deinit();
    h.arm();
    h.feed("01234\r\n56789\r\nabcde");
    h.select(0, 0, 2, 5);
    try h.expectSelection("01234\n56789\nabcde");
}

test "selection_as_text: backward selection (start > end) normalizes" {
    var h = try Harness.init(std.testing.allocator, 5, 3);
    defer h.deinit();
    h.arm();
    h.feed("01234\r\n56789\r\nabcde");
    h.select(2, 5, 0, 0);
    try h.expectSelection("01234\n56789\nabcde");
}

test "selection_as_text: partial first row + partial last row" {
    var h = try Harness.init(std.testing.allocator, 10, 2);
    defer h.deinit();
    h.arm();
    h.feed("0123456789\r\nabcdefghij");
    h.select(0, 5, 1, 5);
    // Cols [5..end] from row 0 = "56789", cols [0..5) from row 1 = "abcde".
    try h.expectSelection("56789\nabcde");
}

test "selection_as_text: empty selection returns empty string" {
    var h = try Harness.init(std.testing.allocator, 5, 1);
    defer h.deinit();
    h.arm();
    h.feed("hello");
    try h.expectSelection("");
}

test "selection_as_text: spans wrapped (soft-wrap) row, no spurious newline" {
    var h = try Harness.init(std.testing.allocator, 5, 2);
    defer h.deinit();
    h.arm();
    h.feed("hellowor"); // wraps: row0='hello', row1='wor'
    h.select(0, 0, 1, 4);
    try h.expectSelection("hellowor");
}

test "selection_as_text: skips wide-char continuation cells" {
    var h = try Harness.init(std.testing.allocator, 6, 1);
    defer h.deinit();
    h.arm();
    // 'a' + '中' (wide, takes 2 cols) + 'b'
    h.feed("a\xe4\xb8\xadb");
    h.select(0, 0, 0, 4);
    try h.expectSelection("a\xe4\xb8\xadb");
}

test "selection_as_text: trailing blanks trimmed within row" {
    var h = try Harness.init(std.testing.allocator, 10, 1);
    defer h.deinit();
    h.arm();
    h.feed("abc"); // remaining 7 cells empty
    h.select(0, 0, 0, 10);
    try h.expectSelection("abc");
}

test "selection rect single cell" {
    var h = try Harness.init(std.testing.allocator, 5, 1);
    defer h.deinit();
    h.arm();
    h.feed("hello");
    h.select(0, 2, 0, 3);
    try h.expectSelection("l");
}

test "selection: combining mark stays attached to base" {
    var h = try Harness.init(std.testing.allocator, 5, 1);
    defer h.deinit();
    h.arm();
    // 'a' + U+0301 (combining acute accent)
    h.feed("a\xcc\x81b");
    h.select(0, 0, 0, 2);
    try h.expectSelection("a\xcc\x81b");
}

test "selection: variation selector + emoji round-trips" {
    var h = try Harness.init(std.testing.allocator, 5, 1);
    defer h.deinit();
    h.arm();
    // '*' + VS-16 (U+FE0F)
    h.feed("*\xef\xb8\x8f");
    h.select(0, 0, 0, 1);
    try h.expectSelection("*\xef\xb8\x8f");
}

test "selection: ZWJ sequence preserved (man + ZWJ)" {
    var h = try Harness.init(std.testing.allocator, 8, 1);
    defer h.deinit();
    h.arm();
    // 👨 (U+1F468, wide) + ZWJ (U+200D — extending, attaches)
    h.feed("\xf0\x9f\x91\xa8\xe2\x80\x8d");
    h.select(0, 0, 0, 2);
    // Cluster contains the man emoji plus the ZWJ as an extension.
    try h.expectSelection("\xf0\x9f\x91\xa8\xe2\x80\x8d");
}

test "selection follows its text into scrollback" {
    var h = try Harness.init(std.testing.allocator, 5, 3);
    defer h.deinit();
    h.arm();
    h.feed("one\r\ntwo\r\nthree");
    h.select(1, 0, 2, 5);
    h.feed("\r\nfour\r\nfive");
    try h.expectSelection("two\nthree");
}

test "selection evicted from a full ring is dropped, a partly evicted one is cut" {
    var h = try Harness.init(std.testing.allocator, 5, 2);
    defer h.deinit();
    h.arm();
    try h.screen.setScrollbackCapacity(2);
    h.feed("one\r\ntwo");
    h.select(0, 1, 1, 3);
    h.feed("\r\n3\r\n4\r\n5");
    try h.expectSelection("two");
    h.feed("\r\n6");
    try std.testing.expect(!h.screen.selection.isActive());
}

test "a scroll region keeps a selection below it and drops one across its edge" {
    var h = try Harness.init(std.testing.allocator, 5, 4);
    defer h.deinit();
    h.arm();
    h.feed("a\r\nb\r\nc\r\nstat\x1b[1;3r\x1b[3;1H");
    h.select(3, 0, 3, 4);
    h.feed("\n");
    try h.expectSelection("stat");
    h.select(2, 0, 3, 4);
    h.feed("\n");
    try std.testing.expect(!h.screen.selection.isActive());
}

test "a scrolled-back view stays on its text while output arrives" {
    var h = try Harness.init(std.testing.allocator, 5, 2);
    defer h.deinit();
    h.arm();
    try h.screen.setScrollbackCapacity(4);
    h.feed("1\r\n2\r\n3\r\n4");
    h.screen.view_offset = 1;
    try std.testing.expectEqual(@as(u32, '2'), h.screen.visibleCells(0)[0].rune);
    h.feed("\r\n5\r\n6");
    try std.testing.expectEqual(@as(u32, '2'), h.screen.visibleCells(0)[0].rune);
    // The ring is full: the view rests on its oldest line.
    h.feed("\r\n7\r\n8\r\n9");
    try std.testing.expectEqual(@as(u32, 4), h.screen.view_offset);
    try std.testing.expectEqual(@as(u32, '4'), h.screen.visibleCells(0)[0].rune);
    // The live view keeps following output, and so does scroll_on_output.
    h.screen.view_offset = 0;
    h.feed("\r\na");
    try std.testing.expectEqual(@as(u32, 0), h.screen.view_offset);
    h.screen.view_offset = 2;
    h.screen.scroll_on_output = true;
    h.feed("\r\nb");
    try std.testing.expectEqual(@as(u32, 0), h.screen.view_offset);
}

test "the copy-mode cursor follows its text and holds the view" {
    var h = try Harness.init(std.testing.allocator, 5, 2);
    defer h.deinit();
    h.arm();
    // Copy mode outranks scroll_on_output: the cursor must stay in view.
    h.screen.scroll_on_output = true;
    try h.screen.setScrollbackCapacity(3);
    h.feed("1\r\n2");
    h.screen.copy_cursor = .{ .row = 1, .col = 0 };
    h.feed("\r\n3");
    try std.testing.expectEqual(@as(i32, 0), h.screen.copy_cursor.?.row);
    try std.testing.expectEqual(@as(u32, 0), h.screen.view_offset);
    h.feed("\r\n4\r\n5");
    try std.testing.expectEqual(@as(i32, -2), h.screen.copy_cursor.?.row);
    try std.testing.expectEqual(@as(u32, 2), h.screen.view_offset);
    // Evicted: it rests on the oldest line there is.
    h.feed("\r\n6\r\n7\r\n8");
    try std.testing.expectEqual(@as(i32, -3), h.screen.copy_cursor.?.row);
    try std.testing.expectEqual(@as(u32, 3), h.screen.view_offset);
}

test "search highlights follow their text" {
    var h = try Harness.init(std.testing.allocator, 5, 4);
    defer h.deinit();
    h.arm();
    h.feed("hit\r\nb\r\nhit\r\nhit\x1b[1;3r\x1b[3;1H");
    const matches = try h.screen.search(std.testing.allocator, "hit");
    defer std.testing.allocator.free(matches);
    try std.testing.expectEqual(@as(usize, 3), matches.len);
    h.screen.setSearchHighlights(matches);
    // The last match sits below the region and does not move.
    h.feed("\n\n");
    h.screen.settleSearchRows();
    for (h.screen.search_highlights) |m| {
        const cells = h.screen.lineCellsAt(m.row).?;
        try std.testing.expectEqual(@as(u32, 'h'), cells[m.col].rune);
    }
}
