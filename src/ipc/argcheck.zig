//! Checks a tool call's arguments against the tool's own input schema before
//! its handler runs. The handlers read a mistyped argument as an absent one,
//! so without this a `size` sent as a string truncated the file to 0 bytes
//! and a `dry_run` sent as a string ran for real.
//!
//! Top level only: `required`, scalar types, `enum`, `minimum`, `maximum`.
//! Objects, arrays and `oneOf` belong to their handlers, whose refusals name
//! the bad element. An undeclared property passes, and null is "absent".

const std = @import("std");
const strz = @import("../util/strz.zig");

const Json = std.json.Value;

/// Longest piece of a refused value the refusal repeats.
const GOT_MAX = 60;

/// Why `args` does not fit `schema` (the tool's `input_schema`), or null when
/// it does. A whole number written as a float (`5000.0`) becomes the integer
/// it is, in place, where the schema says integer.
pub fn refusal(arena: std.mem.Allocator, schema: []const u8, args: Json) !?[]const u8 {
    if (args != .object and args != .null) return "the arguments must be a JSON object";
    const root = try std.json.parseFromSliceLeaky(Json, arena, schema, .{});
    const props = member(root, "properties") orelse return null;
    for (items(member(root, "required"))) |name| {
        if (member(args, name.string) orelse Json.null != .null) continue;
        return try std.fmt.allocPrint(arena, "'{s}' is required: {s}", .{ name.string, try expected(arena, member(props, name.string) orelse .null) });
    }
    if (args == .null) return null;
    var it = args.object.iterator();
    while (it.next()) |kv| {
        const prop = member(props, kv.key_ptr.*) orelse continue;
        if (accepts(prop, kv.value_ptr)) continue;
        return try std.fmt.allocPrint(arena, "'{s}' must be {s}, not {s}", .{ kv.key_ptr.*, try expected(arena, prop), try got(arena, kv.value_ptr.*) });
    }
    return null;
}

fn member(v: Json, key: []const u8) ?Json {
    return if (v == .object) v.object.get(key) else null;
}

fn items(v: ?Json) []const Json {
    const x = v orelse return &.{};
    return if (x == .array) x.array.items else &.{};
}

/// The property's `type` as a list; empty when it declares none.
fn typesOf(prop: Json, one: *[1]Json) []const Json {
    const t = member(prop, "type") orelse return &.{};
    if (t == .array) return t.array.items;
    one[0] = t;
    return one;
}

fn has(types: []const Json, name: []const u8) bool {
    for (types) |t| if (std.mem.eql(u8, t.string, name)) return true;
    return false;
}

fn accepts(prop: Json, value: *Json) bool {
    var one: [1]Json = undefined;
    const types = typesOf(prop, &one);
    if (types.len == 0 or has(types, "object") or has(types, "array")) return true;
    const number: ?f64 = switch (value.*) {
        .null => return true,
        .string => |s| {
            if (!has(types, "string")) return false;
            const allowed = items(member(prop, "enum"));
            for (allowed) |a| if (a == .string and std.mem.eql(u8, a.string, s)) return true;
            return allowed.len == 0;
        },
        .bool => return has(types, "boolean"),
        .integer => |n| if (has(types, "integer") or has(types, "number")) @floatFromInt(n) else null,
        .float => |f| blk: {
            if (has(types, "number")) break :blk f;
            if (!has(types, "integer") or @trunc(f) != f or !(@abs(f) < 0x1p63)) break :blk null;
            value.* = .{ .integer = @intFromFloat(f) };
            break :blk f;
        },
        // A number too large for either, or a value no scalar type takes.
        .number_string, .array, .object => null,
    };
    const n = number orelse return false;
    if (bound(prop, "minimum")) |min| if (n < min) return false;
    if (bound(prop, "maximum")) |max| if (n > max) return false;
    return true;
}

fn bound(prop: Json, key: []const u8) ?f64 {
    return switch (member(prop, key) orelse return null) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => null,
    };
}

/// What the property takes, in words: "an integer from 0 to 4095".
fn expected(arena: std.mem.Allocator, prop: Json) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const allowed = items(member(prop, "enum"));
    if (allowed.len > 0) {
        try out.appendSlice(arena, "one of");
        var sep: []const u8 = " ";
        for (allowed) |a| if (a == .string) {
            try out.print(arena, "{s}{s}", .{ sep, a.string });
            sep = ", ";
        };
        return out.items;
    }
    var one: [1]Json = undefined;
    for (typesOf(prop, &one)) |t| {
        const words = .{
            .{ "integer", "an integer" },    .{ "number", "a number" },  .{ "string", "a string" },
            .{ "boolean", "true or false" }, .{ "object", "an object" }, .{ "array", "an array" },
        };
        inline for (words) |w| if (std.mem.eql(u8, t.string, w[0])) {
            if (out.items.len > 0) try out.appendSlice(arena, " or ");
            try out.appendSlice(arena, w[1]);
        };
    }
    if (out.items.len == 0) return "see the tool's input schema";
    const min = bound(prop, "minimum");
    const max = bound(prop, "maximum");
    if (min != null and max != null)
        try out.print(arena, " from {d} to {d}", .{ min.?, max.? })
    else if (min) |m|
        try out.print(arena, " of at least {d}", .{m})
    else if (max) |m| try out.print(arena, " of at most {d}", .{m});
    return out.items;
}

/// The refused value, short: a string shows its quotes, which is the point
/// when `"5"` was sent for `5`.
fn got(arena: std.mem.Allocator, v: Json) ![]const u8 {
    return switch (v) {
        .string => |s| std.fmt.allocPrint(arena, "the string {f}{s}", .{ std.json.fmt(strz.clipUtf8(s, GOT_MAX), .{}), if (s.len > GOT_MAX) "..." else "" }),
        .number_string => |s| strz.clipUtf8(s, GOT_MAX),
        .object => "an object",
        .array => "an array",
        else => std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(v, .{})}),
    };
}

// ── tests ─────────────────────────────────────────────────────────

const testing = std.testing;

const SCHEMA =
    \\{"type":"object","properties":{"path":{"type":"string"},"size":{"type":"integer","minimum":0},"rate":{"type":"number","minimum":1,"maximum":20},"dry_run":{"type":"boolean"},"mode":{"type":"string","enum":["full","none"]},"term":{"type":["integer","string"]},"off":{"type":["integer","null"],"maximum":9},"region":{"type":"object"},"command":{"oneOf":[{"type":"string"}]}},"required":["path","size"]}
;

fn check(arena: std.mem.Allocator, args: []const u8) !?[]const u8 {
    return refusal(arena, SCHEMA, try std.json.parseFromSliceLeaky(Json, arena, args, .{}));
}

test "arguments that fit the schema pass, whatever a handler must judge itself included" {
    var as = std.heap.ArenaAllocator.init(testing.allocator);
    defer as.deinit();
    for ([_][]const u8{
        "{\"path\":\"/x\",\"size\":0}",
        "{\"path\":\"/x\",\"size\":5,\"rate\":1,\"dry_run\":true,\"mode\":\"none\",\"term\":3}",
        "{\"path\":\"/x\",\"size\":5,\"rate\":2.5,\"term\":\"build\"}",
        // Null is absent; an undeclared property is nobody's business here.
        "{\"path\":\"/x\",\"size\":5,\"rate\":null,\"dry_run\":null,\"mode\":null,\"off\":null,\"extra\":[1]}",
        // Structured and oneOf properties are their handler's to refuse.
        "{\"path\":\"/x\",\"size\":5,\"region\":[0,0,1,1],\"command\":7}",
    }) |args| try testing.expectEqual(@as(?[]const u8, null), try check(as.allocator(), args));
}

test "a missing, mistyped or out-of-range argument is refused by name with what was expected" {
    var as = std.heap.ArenaAllocator.init(testing.allocator);
    defer as.deinit();
    const a = as.allocator();
    for ([_][2][]const u8{
        .{ "{\"size\":1}", "'path' is required: a string" },
        .{ "null", "'path' is required: a string" },
        .{ "{\"path\":\"/x\",\"size\":null}", "'size' is required: an integer of at least 0" },
        .{ "{\"path\":\"/x\",\"size\":\"1000\"}", "'size' must be an integer of at least 0, not the string \"1000\"" },
        .{ "{\"path\":\"/x\",\"size\":-1}", "'size' must be an integer of at least 0, not -1" },
        .{ "{\"path\":\"/x\",\"size\":99999999999999999999}", "'size' must be an integer of at least 0, not 99999999999999999999" },
        .{ "{\"path\":\"/x\",\"size\":1.5}", "'size' must be an integer of at least 0, not 1.5" },
        .{ "{\"path\":\"/x\",\"size\":1,\"rate\":21}", "'rate' must be a number from 1 to 20, not 21" },
        .{ "{\"path\":\"/x\",\"size\":1,\"dry_run\":\"true\"}", "'dry_run' must be true or false, not the string \"true\"" },
        .{ "{\"path\":\"/x\",\"size\":1,\"mode\":\"fulll\"}", "'mode' must be one of full, none, not the string \"fulll\"" },
        .{ "{\"path\":\"/x\",\"size\":1,\"term\":true}", "'term' must be an integer or a string, not true" },
        .{ "{\"path\":[],\"size\":1}", "'path' must be a string, not an array" },
        .{ "[]", "the arguments must be a JSON object" },
    }) |case| try testing.expectEqualStrings(case[1], (try check(a, case[0])) orelse return error.NotRefused);
}

test "a whole number written as a float reaches the handler as the integer it is" {
    var as = std.heap.ArenaAllocator.init(testing.allocator);
    defer as.deinit();
    const args = try std.json.parseFromSliceLeaky(Json, as.allocator(), "{\"path\":\"/x\",\"size\":5000.0,\"rate\":3.0}", .{});
    try testing.expectEqual(@as(?[]const u8, null), try refusal(as.allocator(), SCHEMA, args));
    try testing.expectEqual(@as(i64, 5000), args.object.get("size").?.integer);
    try testing.expectEqual(@as(f64, 3), args.object.get("rate").?.float);
}

test "every tool's input schema is one this check understands" {
    var as = std.heap.ArenaAllocator.init(testing.allocator);
    defer as.deinit();
    for (@import("mcp_tools.zig").TOOLS) |tool| {
        const root = try std.json.parseFromSliceLeaky(Json, as.allocator(), tool.input_schema, .{});
        const props = member(root, "properties") orelse return error.MissingProperties;
        for (items(member(root, "required"))) |name| try testing.expect(member(props, name.string) != null);
        var it = props.object.iterator();
        while (it.next()) |kv| {
            var one: [1]Json = undefined;
            for (typesOf(kv.value_ptr.*, &one)) |ty| try testing.expect(ty == .string);
        }
    }
}

test "arguments a handler takes today are what its schema says" {
    var as = std.heap.ArenaAllocator.init(testing.allocator);
    defer as.deinit();
    const a = as.allocator();
    for ([_][2][]const u8{
        // Without a GUI a pane tool addresses a headless terminal, by name too.
        .{ "read_screen", "{\"pane\":\"build\"}" },
        .{ "send_text", "{\"pane\":\"build\",\"text\":\"x\"}" },
        .{ "run_command", "{\"pane\":\"build\",\"command\":\"x\"}" },
        .{ "record_pane_start", "{\"pane\":\"build\",\"path\":\"/x.cast\"}" },
        // `grep` is an alias, and the only open forward needs no naming.
        .{ "app_wait_log", "{\"grep\":\"ready\"}" },
        .{ "port_forward_close", "{}" },
        .{ "read_screen", "{\"scrollback\":200}" },
        .{ "web_scroll", "{\"to\":\"bottom\"}" },
        .{ "web_scroll", "{\"to\":12}" },
        .{ "agent_set", "{\"stall_after_min\":null}" },
    }) |case| {
        const tool = @import("mcp_tools.zig").find(case[0]).?;
        const args = try std.json.parseFromSliceLeaky(Json, a, case[1], .{});
        if (try refusal(a, tool.input_schema, args)) |why| {
            std.debug.print("{s} {s}: {s}\n", .{ case[0], case[1], why });
            return error.WorkingCallRefused;
        }
    }
}
