//! The process allocator, created once in each binary's `main`.
//!
//! Safe builds (the dev profile every smoke rig runs) get Zig's
//! `DebugAllocator` for its leak and double-free checks. Release builds
//! get libc malloc: with those checks compiled out `DebugAllocator` still
//! never reuses a slot and maps and unmaps whole buckets, which measured
//! 3.3 us per small allocation or free against 6 ns, and 530 MB resident
//! for 6.6 MB of live data when one allocation in 64 outlived its
//! neighbours. malloc is also safe in the daemon's forked children that
//! never exec, which `std.heap.smp_allocator` is not.

const std = @import("std");

/// Whether this build pays for allocation checking.
pub const checked = std.debug.runtime_safety;

pub const Process = struct {
    debug: if (checked) std.heap.DebugAllocator(.{}) else void = if (checked) .{} else {},

    pub fn allocator(self: *Process) std.mem.Allocator {
        return if (checked) self.debug.allocator() else std.heap.c_allocator;
    }

    /// Reports leaks in a checked build; nothing to do otherwise.
    pub fn deinit(self: *Process) void {
        if (checked) _ = self.debug.deinit();
    }
};

test "the process allocator is libc malloc unless the build checks allocations" {
    var gpa: Process = .{};
    defer gpa.deinit();
    const a = gpa.allocator();
    const buf = try a.alloc(u8, 100);
    defer a.free(buf);
    try std.testing.expectEqual(!checked, a.vtable == std.heap.c_allocator.vtable);
}
