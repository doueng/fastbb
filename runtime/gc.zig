//! The collector: a non-moving mark-region collector over heap.zig's
//! blocks and lines (docs/design.html, step 11), conservative throughout.
//! It needs no type layouts: any word that points into an object keeps it,
//! wherever the word is, and an object's words are scanned the same way.
//! So a Zig local, a Value in a raw buffer and an interior pointer into a
//! string are all roots without being declared.
//!
//! Roots: the evaluator thread's native stack and callee-saved registers,
//! the binary's writable segments (the runtime's static tables), the value
//! stack, the code arena, and the permanent region below heap.coll_lo. The
//! permanent region and the code arena come from the core image copy on
//! write, so only their pages written since start can point at new
//! objects; /proc/self/pagemap says which those are.
//!
//! Estimate: marking costs about 1 ns per word of live data and roots, and
//! a collection runs once per max(gc_budget_bytes_min, live bytes)
//! allocated, so collecting costs about one scanned word per allocated
//! word, plus sweeping the side tables (1/64 of the heap's bytes).
const std = @import("std");
const builtin = @import("builtin");
const heap = @import("heap.zig");
const limits = @import("limits.zig");
const eval = @import("eval.zig");

pub var collections: u32 = 0;
pub var collect_ns: u64 = 0;
var on = false;
/// limits.gc_budget_bytes_min, or FBB_GC_BUDGET_KB when set: a small
/// budget collects often, so a test run finds a missing root fast.
var budget_min: usize = limits.gc_budget_bytes_min;
/// The top of the evaluator thread's stack, set where that thread starts.
pub var stack_hi: usize = 0;

/// Objects marked and not yet scanned. Each is pushed once and is at least
/// one granule, so a heap's granule count bounds it.
var mark_stack: [*]usize = undefined;
var mark_cap: usize = 0;
var mark_len: usize = 0;

const Range = struct { lo: usize, hi: usize };
/// The binary's writable segments, found once.
var segments: [limits.gc_segments_max]Range = undefined;
var segments_len: u32 = 0;
var pagemap_fd: ?std.posix.fd_t = null;

pub fn init(heap_len: usize) !void {
    mark_cap = heap_len / 8;
    mark_stack = try heap.reserveTable(usize, mark_cap);
    std.debug.assert(mark_cap > 0 and mark_len == 0);
}

/// Collect from now on: after boot, with stack_hi set.
pub fn enable() void {
    std.debug.assert(stack_hi != 0 and !on);
    findSegments();
    if (std.c.getenv("FBB_GC_BUDGET_KB")) |s| {
        const kb = std.fmt.parseInt(usize, std.mem.span(s), 10) catch limits.gc_budget_bytes_min >> 10;
        budget_min = @max(kb, 1) << 10;
        heap.budget_bytes = budget_min;
    }
    pagemap_fd = std.posix.open("/proc/self/pagemap", .{ .ACCMODE = .RDONLY }, 0) catch null;
    on = true;
}

pub fn enabled() bool {
    return on;
}

pub fn due() bool {
    return on and heap.allocated_bytes >= heap.budget_bytes;
}

fn findSegments() void {
    segments_len = 0;
    std.posix.dl_iterate_phdr({}, error{SegmentsFull}, segmentFound) catch {};
    std.debug.assert(segments_len > 0);
}

fn segmentFound(info: *std.posix.dl_phdr_info, size: usize, _: void) error{SegmentsFull}!void {
    _ = size;
    const phdrs = info.phdr[0..info.phnum];
    for (phdrs) |ph| {
        if (ph.p_type != std.elf.PT_LOAD or ph.p_flags & std.elf.PF_W == 0) continue;
        if (segments_len == segments.len) return error.SegmentsFull;
        const lo = info.addr + ph.p_vaddr;
        segments[segments_len] = .{ .lo = lo, .hi = lo + ph.p_memsz };
        segments_len += 1;
    }
}

/// Collect the heap: mark from the roots, then sweep into holes.
pub noinline fn collect() void {
    std.debug.assert(on);
    const t0 = std.time.Instant.now() catch null;
    var regs: [16]usize = [_]usize{0} ** 16;
    spillRegisters(&regs);
    clearMarks();
    const sp = @intFromPtr(&regs);
    std.debug.assert(sp < stack_hi);
    scanRange(sp, stack_hi);
    scanRoots();
    drain();
    const live = sweep();
    heap.budget_bytes = @max(budget_min, live);
    collections += 1;
    if (t0) |t| if (std.time.Instant.now() catch null) |t1| {
        collect_ns += t1.since(t);
    };
    std.mem.doNotOptimizeAway(&regs);
}

/// Callee-saved registers into r, which is on the stack scanned: a pointer
/// held only in one of them is a root too. Caller-saved ones are already in
/// their callers' frames.
fn spillRegisters(r: *[16]usize) void {
    switch (builtin.cpu.arch) {
        .aarch64 => asm volatile (
            \\stp x19, x20, [%[r], #0]
            \\stp x21, x22, [%[r], #16]
            \\stp x23, x24, [%[r], #32]
            \\stp x25, x26, [%[r], #48]
            \\stp x27, x28, [%[r], #64]
            \\stp x29, x30, [%[r], #80]
            :
            : [r] "r" (r),
            : .{ .memory = true }),
        .x86_64 => asm volatile (
            \\movq %%rbx, 0(%[r])
            \\movq %%rbp, 8(%[r])
            \\movq %%r12, 16(%[r])
            \\movq %%r13, 24(%[r])
            \\movq %%r14, 32(%[r])
            \\movq %%r15, 40(%[r])
            :
            : [r] "r" (r),
            : .{ .memory = true }),
        else => @compileError("the collector spills callee-saved registers on aarch64 and x86_64"),
    }
}

fn clearMarks() void {
    const lo = (heap.coll_lo - heap.heap_base) / heap.line_bytes;
    const hi = (heap.frontier - heap.heap_base) / heap.line_bytes;
    @memset(heap.line_marks[lo..hi], 0);
    std.debug.assert(mark_len == 0);
}

fn scanRoots() void {
    for (segments[0..segments_len]) |s| scanRange(s.lo, s.hi);
    const slots = eval.liveSlots();
    scanRange(@intFromPtr(slots.ptr), @intFromPtr(slots.ptr + slots.len));
    @import("lib_fiber.zig").scanParked(&scanRange);
    scanWritten(heap.code_base, heap.code_image_end);
    scanRange(heap.code_image_end, heap.code_top);
    scanWritten(heap.heap_base, heap.image_end);
    scanRange(heap.image_end, heap.coll_lo);
}

/// The pages of [lo, hi), mapped from the image, written since start: a
/// private file page becomes anonymous when written.
fn scanWritten(lo: usize, hi: usize) void {
    if (hi <= lo) return;
    const fd = pagemap_fd orelse return scanRange(lo, hi);
    const page = std.heap.pageSize();
    var entries: [512]u64 = undefined;
    var p = std.mem.alignBackward(usize, lo, page);
    while (p < hi) {
        const n: usize = @min(entries.len, (hi - p + page - 1) / page);
        const got = std.posix.pread(fd, std.mem.sliceAsBytes(entries[0..n]), (p / page) * 8) catch return scanRange(p, hi);
        if (got != n * 8) return scanRange(p, hi);
        for (entries[0..n], 0..) |e, i| {
            const present = e >> 63 & 1 == 1;
            const swapped = e >> 62 & 1 == 1;
            const file = e >> 61 & 1 == 1;
            if (swapped or (present and !file)) {
                const a = p + i * page;
                scanRange(@max(a, lo), @min(a + page, hi));
            }
        }
        p += n * page;
    }
}

fn scanRange(lo: usize, hi: usize) void {
    if (hi <= lo) return;
    const a = std.mem.alignForward(usize, lo, 8);
    const words: [*]const usize = @ptrFromInt(a);
    const n = (hi - a) / 8;
    const clo = heap.coll_lo;
    const span = heap.frontier - clo;
    for (words[0..n]) |w| {
        if (w -% clo < span) markWord(w);
    }
}

const Found = struct { start: usize, last: usize };

/// The object w points into: its first byte and its last granule's address.
fn find(w: usize) ?Found {
    const b = (w - heap.heap_base) / heap.block_bytes;
    switch (heap.block_kinds[b]) {
        .fresh, .free => return null,
        .large_head, .large_tail => {
            const head = heap.block_heads[b];
            const s = heap.heap_base + @as(usize, head) * heap.block_bytes;
            const size = heap.large_sizes[head];
            std.debug.assert(size >= heap.large_bytes_min);
            if (w >= s + size) return null;
            return .{ .start = s, .last = s + std.mem.alignForward(usize, size, 8) - 8 };
        },
        .small => {
            const g = heap.granuleOf(w);
            const block_g = b * (heap.block_bytes / 8);
            const sg = prevSet(heap.start_bits, g, block_g) orelse return null;
            const eg = nextSet(heap.end_bits, sg, block_g + heap.block_bytes / 8) orelse unreachable;
            if (g > eg) return null;
            return .{ .start = heap.heap_base + sg * 8, .last = heap.heap_base + eg * 8 };
        },
    }
}

/// The highest set bit at or below g, not below lo (a multiple of 64).
fn prevSet(bits: [*]const u64, g: usize, lo: usize) ?usize {
    std.debug.assert(lo % 64 == 0 and g >= lo);
    var wi = g / 64;
    const sh: u6 = @intCast(63 - g % 64);
    var m = (bits[wi] << sh) >> sh;
    var steps: usize = 0;
    while (steps <= heap.block_bytes / 8 / 64) : (steps += 1) {
        if (m != 0) return wi * 64 + 63 - @clz(m);
        if (wi == lo / 64) return null;
        wi -= 1;
        m = bits[wi];
    }
    unreachable;
}

/// The lowest set bit at or above g, below hi (a multiple of 64).
fn nextSet(bits: [*]const u64, g: usize, hi: usize) ?usize {
    std.debug.assert(hi % 64 == 0 and g < hi);
    var wi = g / 64;
    const sh: u6 = @intCast(g % 64);
    var m = (bits[wi] >> sh) << sh;
    var steps: usize = 0;
    while (steps <= heap.block_bytes / 8 / 64) : (steps += 1) {
        if (m != 0) return wi * 64 + @ctz(m);
        wi += 1;
        if (wi == hi / 64) return null;
        m = bits[wi];
    }
    unreachable;
}

fn markWord(w: usize) void {
    const f = find(w) orelse return;
    const g = heap.granuleOf(f.start);
    if (heap.testBit(heap.mark_bits, g)) return;
    heap.setBit(heap.mark_bits, g);
    heap.setBit(heap.mark_end_bits, heap.granuleOf(f.last));
    const b = (f.start - heap.heap_base) / heap.block_bytes;
    if (heap.block_kinds[b] == .small) {
        const l0 = (f.start - heap.heap_base) / heap.line_bytes;
        const l1 = (f.last - heap.heap_base) / heap.line_bytes;
        std.debug.assert(l1 - l0 < heap.lines_per_block);
        @memset(heap.line_marks[l0 .. l1 + 1], 1);
    }
    std.debug.assert(mark_len < mark_cap);
    mark_stack[mark_len] = f.start;
    mark_len += 1;
}

/// Scan marked objects until none is left; each is scanned once.
fn drain() void {
    var scanned: usize = 0;
    while (mark_len > 0) : (scanned += 1) {
        std.debug.assert(scanned < mark_cap);
        mark_len -= 1;
        const s = mark_stack[mark_len];
        const f = find(s) orelse unreachable;
        std.debug.assert(f.start == s);
        scanRange(s, f.last + 8);
    }
}

/// Keep what was marked: the start and end bits become the marks', blocks
/// with free lines are queued for allocation, and a dead large object's
/// pages go back to the kernel. Returns the live bytes.
fn sweep() usize {
    const wlo = heap.granuleOf(heap.coll_lo) / 64;
    const whi = heap.granuleOf(heap.frontier) / 64;
    for (wlo..whi) |i| {
        heap.start_bits[i] = heap.mark_bits[i];
        heap.end_bits[i] = heap.mark_end_bits[i];
        heap.mark_bits[i] = 0;
        heap.mark_end_bits[i] = 0;
    }
    var live: usize = 0;
    var queued: u32 = 0;
    var b = (heap.coll_lo - heap.heap_base) / heap.block_bytes;
    const hi = (heap.frontier - heap.heap_base) / heap.block_bytes;
    while (b < hi) {
        switch (heap.block_kinds[b]) {
            .fresh, .free => {
                heap.reuse[queued] = @intCast(b);
                queued += 1;
                b += 1;
            },
            .small => {
                const marks = heap.line_marks[b * heap.lines_per_block ..][0..heap.lines_per_block];
                var lines: usize = 0;
                for (marks) |m| lines += m;
                if (lines == 0) heap.block_kinds[b] = .free;
                if (lines < heap.lines_per_block) {
                    heap.reuse[queued] = @intCast(b);
                    queued += 1;
                }
                live += lines * heap.line_bytes;
                b += 1;
            },
            .large_head => {
                const size = heap.large_sizes[b];
                const n = std.math.divCeil(usize, size, heap.block_bytes) catch unreachable;
                const base = heap.heap_base + b * heap.block_bytes;
                if (heap.testBit(heap.start_bits, heap.granuleOf(base))) {
                    live += size;
                } else {
                    const p: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(base);
                    std.posix.madvise(p, n * heap.block_bytes, std.posix.MADV.DONTNEED) catch @memset(p[0 .. n * heap.block_bytes], 0);
                    for (b..b + n) |x| {
                        heap.block_kinds[x] = .fresh;
                        heap.reuse[queued] = @intCast(x);
                        queued += 1;
                    }
                }
                b += n;
            },
            .large_tail => unreachable,
        }
    }
    std.debug.assert(queued <= hi);
    heap.resetHoles(queued);
    return live;
}
