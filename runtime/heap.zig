//! The value heap: one reserved address range, bump allocated
//! (docs/design.html, step 11). Stage 2 never collects: a script's heap is
//! an arena freed by exit. Objects never move, so the mark-region collector
//! of stage 6 can scan the native stack conservatively.
//! Estimate: a bump allocation is an add and a compare, about 1 ns; the
//! budgeted workloads allocate under 400 MB, well inside heap_bytes_max.
const std = @import("std");
const limits = @import("limits.zig");
const value = @import("value.zig");
const err = @import("err.zig");

var top: usize = 0;
var end: usize = 0;
var start: usize = 0;

fn reserve(len: usize) !usize {
    const p = try std.posix.mmap(null, len, std.posix.PROT.READ | std.posix.PROT.WRITE, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0);
    return @intFromPtr(p.ptr);
}

pub fn init() !void {
    start = try reserve(limits.heap_bytes_max);
    top = start;
    end = start + limits.heap_bytes_max;
    std.debug.assert(start % 8 == 0);
}

pub fn used() usize {
    return top - start;
}

/// Raw zeroed bytes, 8-aligned. Every allocation of the runtime's values
/// comes through here, so each call site shows that it allocates.
pub fn bytes(n: usize) err.Error![*]u8 {
    const size = std.mem.alignForward(usize, n, 8);
    if (size > end - top) return err.outOfMemory();
    const p: [*]u8 = @ptrFromInt(top);
    top += size;
    std.debug.assert(top <= end);
    return p;
}

/// A new object of type T with extra trailing bytes, header set.
pub fn alloc(comptime T: type, extra: usize) err.Error!*T {
    const p: *T = @ptrCast(@alignCast(try bytes(@sizeOf(T) + extra)));
    p.h = .{ .tag = T.tag };
    return p;
}

/// Values that outlive a script's heap pressure: the code arena for nodes.
var code_top: usize = 0;
var code_end: usize = 0;

pub fn initCode() !void {
    code_top = try reserve(limits.code_bytes_max);
    code_end = code_top + limits.code_bytes_max;
}

pub fn code(comptime T: type, n: usize) err.Error![]T {
    const size = std.mem.alignForward(usize, @sizeOf(T) * n, 16);
    if (size > code_end - code_top) return err.outOfMemory();
    const p: [*]T = @ptrFromInt(code_top);
    code_top += size;
    return p[0..n];
}

pub fn codeOne(comptime T: type) err.Error!*T {
    return &(try code(T, 1))[0];
}
