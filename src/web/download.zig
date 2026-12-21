//! Download presentation policy shared by browser clients. Values are CEF's
//! download interrupt reasons, carried as integers so this stays CEF-free.
const std = @import("std");
const c = @import("cbindings");
const pathz = @import("../util/pathz.zig");

pub fn failureReason(code: i32) []const u8 {
    return switch (code) {
        1 => "Could not write the file. Check the destination and retry.",
        2 => "Permission denied. Choose a writable destination.",
        3 => "The destination is out of disk space. Free space, then retry.",
        5 => "The file name is too long. Choose a shorter name.",
        6 => "The file is too large for the destination filesystem.",
        7, 11, 12 => "The browser blocked this download after a safety check.",
        10 => "A temporary file error interrupted the download. Retry to start again.",
        13, 14 => "The downloaded file is incomplete or failed verification. Retry to start again.",
        15 => "The download source and destination are the same file.",
        20, 21, 22, 23 => "The network connection was interrupted. Reconnect, then retry.",
        24 => "The browser could not make this request. Try the page's download link again.",
        30, 31, 33, 37 => "The server could not deliver the file. Retry or use the page's download link.",
        34, 36 => "The server refused access. Sign in on the page, then try its download link again.",
        35 => "The server's certificate could not be verified. Open the page to inspect the error.",
        38 => "The server content changed during download. Retry to start again.",
        40 => "The download was canceled.",
        41 => "The browser stopped before the download finished. Reload the page and retry.",
        else => "The download was interrupted. Retry to start again, or use the page's download link.",
    };
}

/// The leaf a page-suggested download name may become.
///
/// The suggestion reaching a client is engine-derived, hence
/// page-controlled, and the auto-accept path JOINS it to a directory —
/// so a separator in it picks the destination instead of the user.
/// Both separators are stripped: a name is never a path here, whichever
/// platform's shape it arrived in. "download" when nothing is left.
pub fn safeName(name: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, name, 0) != null) return "download";
    var s = name;
    while (s.len != 0 and (s[s.len - 1] == '/' or s[s.len - 1] == '\\')) s = s[0 .. s.len - 1];
    if (std.mem.lastIndexOfAny(u8, s, "/\\")) |i| s = s[i + 1 ..];
    if (s.len == 0 or std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return "download";
    return s;
}

/// Fill `buf` with `<dir>/<name>`, or with " (n)" before the extension for the first n below `tries` whose path is free, so a download never overwrites a file the user already has.
pub fn uniquePath(buf: []u8, dir: []const u8, name: []const u8, tries: u32) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, name, 0) != null) return null;
    const dot = blk: {
        const at = std.mem.lastIndexOfScalar(u8, name, '.') orelse break :blk name.len;
        break :blk if (at == 0) name.len else at;
    };
    var n: u32 = 0;
    while (n < tries) : (n += 1) {
        const candidate = if (n == 0)
            std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, name }) catch return null
        else
            std.fmt.bufPrint(buf, "{s}/{s} ({d}){s}", .{ dir, name[0..dot], n, name[dot..] }) catch return null;
        var z: [4096]u8 = undefined;
        const zp = pathz.pathZ(&z, candidate) catch return null;
        var st: c.struct_stat = undefined;
        const rc = c.lstat(zp, &st);
        if (rc != 0) return if (std.posix.errno(rc) == .NOENT) candidate else null;
    }
    return null;
}

/// A pre-created staging file alone is not evidence that the engine wrote the payload.
pub fn stageComplete(path: [*:0]const u8, received: u64) bool {
    var st: c.struct_stat = undefined;
    return c.lstat(path, &st) == 0 and st.st_mode & c.S_IFMT == c.S_IFREG and st.st_size == received;
}

/// Keep the inode alive across retries so even unlink plus inode reuse cannot fool a path check.
pub const StagePin = struct {
    fd: c_int = -1,
    completed_size: ?u64 = null,

    pub fn create(self: *StagePin, template: [:0]u8) !void {
        const fd = c.mkstemp(template.ptr);
        if (fd < 0) return error.CreateFailed;
        if (c.fcntl(fd, c.F_SETFD, c.FD_CLOEXEC) < 0) {
            _ = c.unlink(template.ptr);
            _ = c.close(fd);
            return error.CreateFailed;
        }
        self.fd = fd;
    }

    pub fn close(self: *StagePin) void {
        if (self.fd >= 0) _ = c.close(self.fd);
        self.* = .{};
    }

    fn sameFile(self: *const StagePin, path: [*:0]const u8, size: ?u64) bool {
        var held: c.struct_stat = undefined;
        var named: c.struct_stat = undefined;
        return self.fd >= 0 and c.fstat(self.fd, &held) == 0 and c.lstat(path, &named) == 0 and
            named.st_mode & c.S_IFMT == c.S_IFREG and named.st_dev == held.st_dev and named.st_ino == held.st_ino and
            (size == null or named.st_size == size.?);
    }

    pub fn matches(self: *const StagePin, path: [*:0]const u8) bool {
        return self.sameFile(path, self.completed_size);
    }

    pub fn discard(self: *StagePin, path: [*:0]const u8) void {
        if (self.sameFile(path, null)) _ = c.unlink(path);
        self.close();
    }

    /// Chromium may rename its own file over the placeholder; bind once at completion, never again on retry.
    pub fn complete(self: *StagePin, path: [*:0]const u8, received: u64) bool {
        if (self.completed_size == null) {
            const fd = c.open(path, c.O_RDONLY | c.O_NOFOLLOW | c.O_NONBLOCK | c.O_CLOEXEC);
            if (fd < 0) return false;
            self.close();
            self.fd = fd;
            self.completed_size = received;
        }
        return self.completed_size == received and self.matches(path);
    }
};

/// The file the engine writes one download into, owned together with the proof that it is ours.
pub const Stage = struct {
    path: ?[:0]u8 = null,
    pin: StagePin = .{},

    /// Reserve a fresh `<prefix>-XXXXXX`.
    pub fn begin(self: *Stage, a: std.mem.Allocator, prefix: []const u8) !void {
        const tmp = try std.fmt.allocPrintSentinel(a, "{s}-XXXXXX", .{prefix}, 0);
        errdefer a.free(tmp);
        try self.pin.create(tmp);
        self.path = tmp;
    }

    /// `begin` in the directory of `destination`, so `publish` is a rename.
    pub fn beginBeside(self: *Stage, a: std.mem.Allocator, destination: []const u8) !void {
        const dir = std.fs.path.dirname(destination) orelse return error.BadDestination;
        const prefix = try std.fmt.allocPrint(a, "{s}/.sketerm-download", .{dir});
        defer a.free(prefix);
        try self.begin(a, prefix);
    }

    pub fn complete(self: *Stage, received: u64) bool {
        const p = self.path orelse return false;
        return self.pin.complete(p.ptr, received);
    }

    pub fn matches(self: *const Stage) bool {
        const p = self.path orelse return false;
        return self.pin.matches(p.ptr);
    }

    /// Let go of the file and leave it where it is.
    pub fn release(self: *Stage, a: std.mem.Allocator) void {
        self.pin.close();
        if (self.path) |p| a.free(p);
        self.path = null;
    }

    pub fn discard(self: *Stage, a: std.mem.Allocator) void {
        if (self.path) |p| self.pin.discard(p.ptr);
        self.release(a);
    }

    /// Move the completed file to the first free `name` beside it; the name chosen at offer time is not a reservation.
    pub fn publish(self: *Stage, a: std.mem.Allocator, name: []const u8, received: u64) ![]u8 {
        const tmp = self.path orelse return error.MissingStage;
        if (!self.complete(received)) return error.Incomplete;
        const dir = std.fs.path.dirname(tmp) orelse return error.BadDestination;
        var buf: [4096]u8 = undefined;
        var z: [4096]u8 = undefined;
        for (0..100) |_| {
            const target = uniquePath(&buf, dir, name, 100) orelse return error.NoDestination;
            const target_z = try pathz.pathZ(&z, target);
            const owned = try a.dupe(u8, target);
            if (!self.matches()) {
                a.free(owned);
                return error.Incomplete;
            }
            switch (@import("../util/platform.zig").renameNoReplace(tmp.ptr, target_z)) {
                .ok => {
                    self.release(a);
                    return owned;
                },
                .exists => a.free(owned),
                else => {
                    a.free(owned);
                    return error.PublishFailed;
                },
            }
        }
        return error.NoDestination;
    }
};

pub const Retry = enum { unavailable, download, delivery };

pub fn retryAction(downloaded: bool, has_url: bool, can_start: bool) Retry {
    if (downloaded) return .delivery;
    return if (has_url and can_start) .download else .unavailable;
}

test "a suggested download name cannot escape the directory it is joined to" {
    const t = std.testing;
    // The engine's suggested name is derived from page-controlled data
    // (Content-Disposition, the url tail). Auto-accept joins it to the
    // XDG download directory, so a separator in it would write anywhere
    // the user can write.
    try t.expectEqualStrings("passwd", safeName("../../../etc/passwd"));
    try t.expectEqualStrings("x", safeName("/tmp/x"));
    try t.expectEqualStrings("evil.desktop", safeName("..\\..\\evil.desktop"));
    // Nothing usable is left: the caller still needs a name.
    try t.expectEqualStrings("download", safeName(""));
    try t.expectEqualStrings("download", safeName(".."));
    try t.expectEqualStrings("download", safeName("."));
    try t.expectEqualStrings("download", safeName("/"));
    try t.expectEqualStrings("download", safeName("../"));
    // An ordinary name is handed back untouched, dots and all.
    try t.expectEqualStrings("report.final.pdf", safeName("report.final.pdf"));
    try t.expectEqualStrings(".bashrc", safeName(".bashrc"));
}

test "completed downloads retry delivery without reissuing the web request" {
    try std.testing.expectEqual(Retry.delivery, retryAction(true, false, false));
    try std.testing.expectEqual(Retry.download, retryAction(false, true, true));
    try std.testing.expectEqual(Retry.unavailable, retryAction(false, true, false));
    try std.testing.expectEqual(Retry.unavailable, retryAction(false, false, true));
    try std.testing.expect(std.mem.indexOf(u8, failureReason(3), "disk space") != null);
    try std.testing.expect(std.mem.indexOf(u8, failureReason(34), "Sign in") != null);
    try std.testing.expect(failureReason(9999).len != 0);
}

test "uniquePath never hands back an existing file" {
    const td = pathz.TempDir.make("dl-uniq") orelse return error.SkipZigTest;
    defer td.remove();
    var buf: [512]u8 = undefined;
    const first = uniquePath(&buf, td.path(), "f.bin", 100).?;
    try std.testing.expect(std.mem.endsWith(u8, first, "/f.bin"));
    var fz: [512:0]u8 = undefined;
    const fzp = std.fmt.bufPrintSentinel(&fz, "{s}", .{first}, 0) catch unreachable;
    const f = c.fopen(fzp.ptr, "wb") orelse return error.SkipZigTest;
    _ = c.fclose(f);
    const second = uniquePath(&buf, td.path(), "f.bin", 100).?;
    try std.testing.expect(std.mem.endsWith(u8, second, "/f (1).bin"));
    // A leading-dot name has no extension to keep apart.
    try std.testing.expect(std.mem.endsWith(u8, uniquePath(&buf, td.path(), ".rc", 100).?, "/.rc"));
}

test "competing auto-saves keep both files and skip a dangling link" {
    const t = std.testing;
    const td = pathz.TempDir.make("dl-publish") orelse return error.SkipZigTest;
    defer td.remove();
    var buf: [512]u8 = undefined;
    const target = try std.fmt.bufPrintSentinel(&buf, "{s}/a.bin", .{td.path()}, 0);
    var first: Stage = .{};
    var second: Stage = .{};
    try first.beginBeside(t.allocator, target);
    defer first.discard(t.allocator);
    try second.beginBeside(t.allocator, target);
    defer second.discard(t.allocator);
    try t.expect(c.symlink("missing", target.ptr) == 0);
    const one = try first.publish(t.allocator, "a.bin", 0);
    defer t.allocator.free(one);
    const two = try second.publish(t.allocator, "a.bin", 0);
    defer t.allocator.free(two);
    try t.expect(std.mem.endsWith(u8, one, "/a (1).bin"));
    try t.expect(std.mem.endsWith(u8, two, "/a (2).bin"));
    try t.expectEqualStrings("download", safeName("a\x00.bin"));
}

fn expectBytes(path: [*:0]const u8, expected: *const [4]u8) !void {
    const fd = c.open(path, c.O_RDONLY | c.O_NOFOLLOW | c.O_CLOEXEC);
    try std.testing.expect(fd >= 0);
    defer _ = c.close(fd);
    var bytes: [5]u8 = undefined;
    try std.testing.expect(c.read(fd, &bytes, bytes.len) == 4);
    try std.testing.expectEqualStrings(expected, bytes[0..4]);
}

test "auto-save retry and dismissal leave a same-size replacement alone" {
    const t = std.testing;
    const td = pathz.TempDir.make("dl-replaced") orelse return error.SkipZigTest;
    defer td.remove();
    var buf: [512]u8 = undefined;
    const dest = try std.fmt.bufPrintSentinel(&buf, "{s}/save.bin", .{td.path()}, 0);
    for ([_]bool{ false, true }) |retry| {
        var save: Stage = .{};
        try save.beginBeside(t.allocator, dest);
        defer save.discard(t.allocator);
        const tmp = try t.allocator.dupeSentinel(u8, save.path.?, 0);
        defer t.allocator.free(tmp);
        // Simulate Chromium replacing the empty reservation before the first publish.
        try t.expect(c.unlink(tmp.ptr) == 0);
        const data = c.fopen(tmp.ptr, "wb") orelse return error.CreateFailed;
        try t.expect(c.fwrite("DATA", 1, 4, data) == 4);
        try t.expect(c.fclose(data) == 0);
        var failing = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
        try t.expectError(error.OutOfMemory, save.publish(failing.allocator(), "save.bin", 4));
        try t.expect(c.unlink(tmp.ptr) == 0);
        const other = c.fopen(tmp.ptr, "wb") orelse return error.CreateFailed;
        try t.expect(c.fwrite("KEEP", 1, 4, other) == 4);
        try t.expect(c.fclose(other) == 0);
        if (retry) try t.expectError(error.Incomplete, save.publish(t.allocator, "save.bin", 4));
        save.discard(t.allocator);
        try t.expect(save.pin.fd < 0 and save.path == null);
        try t.expect(c.access(dest.ptr, c.F_OK) != 0);
        try expectBytes(tmp.ptr, "KEEP");
    }
}

test "auto-save retry publishes the original completed file and releases its pin" {
    const t = std.testing;
    const td = pathz.TempDir.make("dl-retry") orelse return error.SkipZigTest;
    defer td.remove();
    var buf: [512]u8 = undefined;
    const dest = try std.fmt.bufPrintSentinel(&buf, "{s}/save.bin", .{td.path()}, 0);
    var save: Stage = .{};
    try save.beginBeside(t.allocator, dest);
    defer save.discard(t.allocator);
    try t.expect(c.write(save.pin.fd, "DATA", 4) == 4);
    var failing = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    try t.expectError(error.OutOfMemory, save.publish(failing.allocator(), "save.bin", 4));
    const path = try save.publish(t.allocator, "save.bin", 4);
    defer t.allocator.free(path);
    try t.expectEqualStrings(dest, path);
    try t.expect(save.pin.fd < 0 and save.path == null);
    try expectBytes(dest.ptr, "DATA");
}

test "unfinished and completed auto-save cleanup removes only the owned file" {
    const t = std.testing;
    const td = pathz.TempDir.make("dl-cleanup") orelse return error.SkipZigTest;
    defer td.remove();
    var buf: [512]u8 = undefined;
    const dest = try std.fmt.bufPrintSentinel(&buf, "{s}/save.bin", .{td.path()}, 0);
    for ([_]bool{ false, true }) |completed| {
        var save: Stage = .{};
        try save.beginBeside(t.allocator, dest);
        defer save.discard(t.allocator);
        const tmp = try t.allocator.dupeSentinel(u8, save.path.?, 0);
        defer t.allocator.free(tmp);
        try t.expect(c.write(save.pin.fd, "DATA", 4) == 4);
        if (completed) {
            var failing = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
            try t.expectError(error.OutOfMemory, save.publish(failing.allocator(), "save.bin", 4));
        } else try t.expectError(error.Incomplete, save.publish(t.allocator, "save.bin", 5));
        const fd = save.pin.fd;
        save.discard(t.allocator);
        try t.expect(c.fcntl(fd, c.F_GETFD) < 0);
        try t.expect(c.access(tmp.ptr, c.F_OK) != 0 and c.access(dest.ptr, c.F_OK) != 0);
    }
}

test "a canceled auto-save the engine finished anyway is removed once its pin is rebound" {
    const t = std.testing;
    const td = pathz.TempDir.make("dl-cancel-race") orelse return error.SkipZigTest;
    defer td.remove();
    var buf: [512]u8 = undefined;
    const dest = try std.fmt.bufPrintSentinel(&buf, "{s}/save.bin", .{td.path()}, 0);
    var save: Stage = .{};
    try save.beginBeside(t.allocator, dest);
    defer save.discard(t.allocator);
    const tmp = try t.allocator.dupeSentinel(u8, save.path.?, 0);
    defer t.allocator.free(tmp);
    // Chromium renames its finished file over the empty reservation.
    var engine_buf: [512]u8 = undefined;
    const engine = try std.fmt.bufPrintSentinel(&engine_buf, "{s}/save.bin.crdownload", .{td.path()}, 0);
    const data = c.fopen(engine.ptr, "wb") orelse return error.CreateFailed;
    try t.expect(c.fwrite("DATA", 1, 4, data) == 4);
    try t.expect(c.fclose(data) == 0);
    try t.expect(c.rename(engine.ptr, tmp.ptr) == 0);
    try t.expect(save.complete(4));
    save.discard(t.allocator);
    try t.expect(c.access(tmp.ptr, c.F_OK) != 0 and c.access(dest.ptr, c.F_OK) != 0);
}
