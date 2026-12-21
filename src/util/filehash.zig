//! SHA-256 of files and byte strings, shared by deployment, daemon
//! diagnostics and the MCP transfer tools.

const std = @import("std");
const c = @import("../c.zig").c;
const clock = @import("clock.zig");
const pathZ = @import("pathz.zig").pathZ;

pub const Sha256 = struct {
    hex: [64]u8,
    size: u64,
};

/// Hash a regular file without loading it into memory; null for anything
/// that is not a readable regular file.
pub fn sha256File(path: []const u8) ?Sha256 {
    return sha256FileUntil(path, std.math.maxInt(i64));
}

/// `sha256File`, giving up (null) once `clock.nowMs` reaches `deadline_ms`.
pub fn sha256FileUntil(path: []const u8, deadline_ms: i64) ?Sha256 {
    var path_buf: [4096]u8 = undefined;
    const fd = c.open(pathZ(&path_buf, path) catch return null, c.O_RDONLY | c.O_CLOEXEC | c.O_NONBLOCK);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    var st: c.struct_stat = undefined;
    if (c.fstat(fd, &st) != 0 or (st.st_mode & c.S_IFMT) != c.S_IFREG) return null;

    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var size: u64 = 0;
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        if (clock.nowMs() >= deadline_ms) return null;
        const n = c.read(fd, &buf, buf.len);
        if (n > 0) {
            hash.update(buf[0..@intCast(n)]);
            size +|= @intCast(n);
            continue;
        }
        if (n == 0) break;
        if (std.posix.errno(n) == .INTR) continue;
        return null;
    }

    return .{ .hex = std.fmt.bytesToHex(hash.finalResult(), .lower), .size = size };
}

/// Lowercase hex SHA-256 of `bytes`.
pub fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

test "sha256Hex is the standard digest" {
    try std.testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", &sha256Hex("abc"));
}

test "sha256File hashes bytes and reports size" {
    var name = "/tmp/sketerm-filehash-XXXXXX".*;
    const fd = c.mkstemp(&name);
    if (fd < 0) return error.SkipZigTest;
    defer {
        _ = c.close(fd);
        _ = c.unlink(&name);
    }
    const bytes = "portable mux\n";
    try std.testing.expectEqual(@as(isize, bytes.len), c.write(fd, bytes.ptr, bytes.len));
    const result = sha256File(std.mem.span(@as([*:0]const u8, @ptrCast(&name)))).?;
    try std.testing.expectEqual(@as(u64, bytes.len), result.size);
    try std.testing.expectEqualStrings(
        "aa01138087672177e199f5dd371bead0f60fafdf89597e6af0c33b6c68d732f3",
        &result.hex,
    );
    try std.testing.expect(sha256FileUntil(std.mem.span(@as([*:0]const u8, @ptrCast(&name))), clock.nowMs()) == null);
    try std.testing.expect(sha256File("/tmp") == null);
}
