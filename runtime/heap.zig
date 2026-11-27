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
    // No transparent huge pages: on a 16K-page kernel (Asahi) one huge page
    // is 32 MB, so the first touch of the heap or the code arena would cost
    // a short script 32 MB of memory each.
    std.posix.madvise(p.ptr, len, std.posix.MADV.NOHUGEPAGE) catch {};
    return @intFromPtr(p.ptr);
}

/// The heap's size: limits.heap_bytes_max, or FBB_HEAP_MB when set (as
/// bb takes -Xmx), so a runaway script ends in OutOfMemoryError, not swap.
fn heapBytes() usize {
    const cs = std.c.getenv("FBB_HEAP_MB") orelse return limits.heap_bytes_max;
    const s = std.mem.span(cs);
    const mb = std.fmt.parseInt(usize, s, 10) catch return limits.heap_bytes_max;
    const capped: usize = @min(@max(mb, 16), 1 << 20);
    return capped << 20;
}

pub fn init() !void {
    const len = heapBytes();
    start = try reserve(len);
    top = start;
    end = start + len;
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

var code_start: usize = 0;

pub fn codeUsed() usize {
    return code_top - code_start;
}

pub fn initCode() !void {
    code_top = try reserve(limits.code_bytes_max);
    code_start = code_top;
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
