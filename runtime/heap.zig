//! The value heap: one reserved address range, bump allocated
//! (docs/design.html, step 11). Stage 2 never collects: a script's heap is
//! an arena freed by exit. Objects never move, so the mark-region collector
//! of stage 6 can scan the native stack conservatively.
//! Estimate: a bump allocation is an add and a compare, about 1 ns; the
//! budgeted workloads allocate under 400 MB, well inside heap_bytes_max.
//!
//! The heap and the code arena sit at fixed addresses, so the core image
//! (image.zig) maps back where it was saved with no pointer fix-ups.
const std = @import("std");
const limits = @import("limits.zig");
const value = @import("value.zig");
const err = @import("err.zig");

pub const heap_base: usize = 0x1000_0000_0000;
pub const code_base: usize = 0x1100_0000_0000;

pub var top: usize = 0;
var end: usize = 0;

/// Held back from the heap until it first runs out, so the
/// OutOfMemoryError's catch and the error report have room to run.
const reserve_bytes: usize = 8 << 20;
var reserve_spent = false;
const start: usize = heap_base;

/// Reserve len bytes of address space at addr: reserved, not committed.
fn reserveAt(addr: usize, len: usize) !void {
    const p = try std.posix.mmap(@ptrFromInt(addr), len, std.posix.PROT.READ | std.posix.PROT.WRITE, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true, .FIXED_NOREPLACE = true }, -1, 0);
    if (@intFromPtr(p.ptr) != addr) return error.AddressInUse;
    noHugePages(p.ptr, len);
}

/// No transparent huge pages: on a 16K-page kernel (Asahi) one huge page
/// is 32 MB, so the first touch of the heap or the code arena would cost
/// a short script 32 MB of memory each.
pub fn noHugePages(p: [*]align(std.heap.page_size_min) u8, len: usize) void {
    std.posix.madvise(p, len, std.posix.MADV.NOHUGEPAGE) catch {};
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

/// The heap past its first huge_from bytes may use transparent huge pages:
/// a script that allocates that much saves a page fault per 16K (about a
/// third of the maps benchmark's time) for at most one part-used 32 MB page.
const huge_from: usize = 32 << 20;

pub fn init() !void {
    const len = heapBytes();
    try reserveAt(heap_base, len);
    if (len > huge_from) {
        const p: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(heap_base + huge_from);
        std.posix.madvise(p, len - huge_from, std.posix.MADV.HUGEPAGE) catch {};
    }
    std.debug.assert(len > 2 * reserve_bytes);
    top = start;
    end = start + len - reserve_bytes;
    std.debug.assert(start % 8 == 0);
}

/// Map an image's heap (used bytes at file offset off of fd) over the start
/// of the reserved heap, copy on write; the rest stays fresh.
pub fn mapImage(fd: std.posix.fd_t, off: u64, heap_used: usize, code_off: u64, code_used: usize) !void {
    if (heap_used > end - start or code_used > limits.code_bytes_max) return error.ImageTooBig;
    if (heap_used > 0) _ = try std.posix.mmap(@ptrFromInt(heap_base), heap_used, std.posix.PROT.READ | std.posix.PROT.WRITE, .{ .TYPE = .PRIVATE, .FIXED = true }, fd, off);
    if (code_used > 0) _ = try std.posix.mmap(@ptrFromInt(code_base), code_used, std.posix.PROT.READ | std.posix.PROT.WRITE, .{ .TYPE = .PRIVATE, .FIXED = true }, fd, code_off);
}

pub fn used() usize {
    return top - start;
}

/// The heap's used bytes, for the image.
pub fn heapSlice() []const u8 {
    const p: [*]const u8 = @ptrFromInt(start);
    return p[0..used()];
}

/// Raw zeroed bytes, 8-aligned. Every allocation of the runtime's values
/// comes through here, so each call site shows that it allocates.
pub fn bytes(n: usize) err.Error![*]u8 {
    const size = std.mem.alignForward(usize, n, 8);
    if (size > end - top) return outOfMemory();
    const p: [*]u8 = @ptrFromInt(top);
    top += size;
    std.debug.assert(top <= end);
    return p;
}

/// The first time the heap runs out the reserve is released and an
/// OutOfMemoryError thrown; the second time nothing can report it, so the
/// process says so on stderr and exits, as the JVM does past its last
/// reserve.
fn outOfMemory() err.Error {
    if (!reserve_spent) {
        reserve_spent = true;
        end += reserve_bytes;
        return err.outOfMemory();
    }
    std.debug.print("fbb: out of memory: the heap's {d} MB are used (FBB_HEAP_MB sets its size)\n", .{(end - start) >> 20});
    std.posix.exit(1);
}

/// A new object of type T with extra trailing bytes, header set.
pub fn alloc(comptime T: type, extra: usize) err.Error!*T {
    const p: *T = @ptrCast(@alignCast(try bytes(@sizeOf(T) + extra)));
    p.h = .{ .tag = T.tag };
    return p;
}

/// Values that outlive a script's heap pressure: the code arena for nodes.
pub var code_top: usize = 0;
const code_end: usize = code_base + limits.code_bytes_max;

pub fn codeUsed() usize {
    return code_top - code_base;
}

pub fn codeSlice() []const u8 {
    const p: [*]const u8 = @ptrFromInt(code_base);
    return p[0..codeUsed()];
}

pub fn initCode() !void {
    try reserveAt(code_base, limits.code_bytes_max);
    code_top = code_base;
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
