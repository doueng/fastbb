//! Flat values (docs/design.html, step 17): a value written to a file in
//! the heap's own object layout, so another fastbb process maps the file
//! and reads the value in place, with no parsing. The mapped core image
//! does this for the runtime; this does it for the script's data, for a
//! cache read many times or a value handed from one process to the next
//! through /dev/shm.
//!
//! File: header | data | relocations | symbols. The data starts with the
//! root's slot, then the objects, copied byte for byte from the heap. A
//! slot that points at an object holds that object's offset in the data;
//! one that holds a keyword or a symbol holds its index in the symbols.
//! Each such slot has a relocation: (word index << 2) | kind. Reading maps
//! the file private and writable, adds the data's address to each object
//! slot and puts each name's interned keyword or symbol in its slots, so
//! the strings, numbers and collections stay where the file put them and
//! only the pages holding pointers are copied. Hashes are of names, not
//! addresses (eq.zig), so a hash map's layout holds in any process.
//!
//! Plain data only: nil, booleans, numbers, characters, strings,
//! keywords, symbols without metadata, lists, vectors, maps, sets and
//! map entries, with metadata that is itself plain. Others (fns, atoms,
//! lazy seqs, records) are an IllegalArgumentException that names them.
//! Shared parts are written once, so structural sharing survives.
//!
//! A mapping is never unmapped: the collector does not see into it (its
//! objects are outside the heap, so they are not collected and need no
//! marks), and it points only at itself and at interned names, which live
//! as long as the process. A script maps a file once; a daemon that maps
//! many grows by each.
const std = @import("std");
const value = @import("value.zig");
const err = @import("err.zig");
const num = @import("num.zig");
const str = @import("str.zig");
const ns = @import("ns.zig");
const Entry = @import("builtins.zig").Entry;
const Value = value.Value;
const E = err.Error;
const posix = std.posix;
const gpa = std.heap.page_allocator;

const magic = "FBBFLAT1".*;
const header_bytes: usize = 64;

const Header = extern struct {
    magic: [8]u8,
    data_len: u64,
    relocs_n: u64,
    syms_len: u64,
    syms_n: u64,
};

const kind_obj: u64 = 0;
const kind_kw: u64 = 1;
const kind_sym: u64 = 2;

const Pending = struct { slot: usize, v: Value };

const Writer = struct {
    data: std.ArrayListUnmanaged(u8) = .{},
    relocs: std.ArrayListUnmanaged(u64) = .{},
    syms: std.ArrayListUnmanaged(u8) = .{},
    syms_n: u32 = 0,
    sym_index: std.AutoHashMapUnmanaged(usize, u32) = .{},
    copied: std.AutoHashMapUnmanaged(usize, u64) = .{},
    work: std.ArrayListUnmanaged(Pending) = .{},

    fn deinit(w: *Writer) void {
        w.data.deinit(gpa);
        w.relocs.deinit(gpa);
        w.syms.deinit(gpa);
        w.sym_index.deinit(gpa);
        w.copied.deinit(gpa);
        w.work.deinit(gpa);
    }

    fn put(w: *Writer, at: usize, word: u64, kind: u64) E!void {
        std.debug.assert(at % 8 == 0 and at + 8 <= w.data.items.len);
        std.mem.writeInt(u64, w.data.items[at..][0..8], word, .little);
        w.relocs.append(gpa, (@as(u64, at / 8) << 2) | kind) catch return oom();
    }

    fn symIndex(w: *Writer, s: *value.Symbol) E!u32 {
        const key = @intFromPtr(s.base);
        if (w.sym_index.get(key)) |i| return i;
        const nsb: ?[]const u8 = if (s.ns == .nil) null else s.ns.as(value.Str).bytes();
        const name = s.name.as(value.Str).bytes();
        var lens: [8]u8 = undefined;
        std.mem.writeInt(u32, lens[0..4], if (nsb) |b| @intCast(b.len) else std.math.maxInt(u32), .little);
        std.mem.writeInt(u32, lens[4..8], @intCast(name.len), .little);
        w.syms.appendSlice(gpa, &lens) catch return oom();
        if (nsb) |b| w.syms.appendSlice(gpa, b) catch return oom();
        w.syms.appendSlice(gpa, name) catch return oom();
        const i = w.syms_n;
        w.syms_n += 1;
        w.sym_index.put(gpa, key, i) catch return oom();
        return i;
    }

    /// Fill one slot of the data with v.
    fn slot(w: *Writer, at: usize, v: Value) E!void {
        if (!v.isObj()) {
            std.mem.writeInt(u64, w.data.items[at..][0..8], v.bits(), .little);
            return;
        }
        switch (v.obj().tag) {
            .keyword => return w.put(at, try w.symIndex(v.as(value.Keyword).sym), kind_kw),
            .symbol => {
                const s = v.as(value.Symbol);
                if (s.meta != .nil or s.base != s) return err.throwf(.IllegalArgumentException, "fastbb.flat/write: a symbol with metadata is not plain data", .{});
                return w.put(at, try w.symIndex(s), kind_sym);
            },
            else => {},
        }
        const off = w.copied.get(v.bits()) orelse try w.copy(v);
        try w.put(at, off, kind_obj);
    }

    /// Copy v's object to the end of the data and queue its slots.
    fn copy(w: *Writer, v: Value) E!u64 {
        const o = v.obj();
        const base: [*]const u8 = @ptrCast(o);
        var size: usize = 0;
        // Slots: fixed fields (byte offsets) and a trailing run of Values.
        var fields: [4]usize = undefined;
        var nf: usize = 0;
        var trail_at: usize = 0;
        var trail_n: usize = 0;
        switch (o.tag) {
            .long => size = @sizeOf(value.Long),
            .double => size = @sizeOf(value.Double),
            .ratio => size = @sizeOf(value.Ratio),
            .bigint => size = @sizeOf(value.BigInt),
            .string => size = @sizeOf(value.Str) + v.as(value.Str).len,
            .list => {
                size = @sizeOf(value.List);
                fields[0..3].* = .{ @offsetOf(value.List, "first"), @offsetOf(value.List, "rest"), @offsetOf(value.List, "meta") };
                nf = 3;
            },
            .vector => {
                size = @sizeOf(value.Vector);
                fields[0..3].* = .{ @offsetOf(value.Vector, "root"), @offsetOf(value.Vector, "tail"), @offsetOf(value.Vector, "meta") };
                nf = 3;
            },
            .vnode => {
                size = @sizeOf(value.VNode) + 8 * v.as(value.VNode).len;
                trail_at = @sizeOf(value.VNode);
                trail_n = v.as(value.VNode).len;
            },
            .map_entry => {
                size = @sizeOf(value.MapEntry);
                fields[0..2].* = .{ @offsetOf(value.MapEntry, "key"), @offsetOf(value.MapEntry, "val") };
                nf = 2;
            },
            .array_map => {
                size = @sizeOf(value.ArrayMap) + 8 * v.as(value.ArrayMap).len;
                fields[0] = @offsetOf(value.ArrayMap, "meta");
                nf = 1;
                trail_at = @sizeOf(value.ArrayMap);
                trail_n = v.as(value.ArrayMap).len;
            },
            .hash_map => {
                size = @sizeOf(value.HashMap);
                fields[0..3].* = .{ @offsetOf(value.HashMap, "root"), @offsetOf(value.HashMap, "nil_val"), @offsetOf(value.HashMap, "meta") };
                nf = 3;
            },
            .hnode => {
                size = @sizeOf(value.HNode) + 8 * v.as(value.HNode).len;
                trail_at = @sizeOf(value.HNode);
                trail_n = v.as(value.HNode).len;
            },
            .cnode => {
                size = @sizeOf(value.CNode) + 8 * v.as(value.CNode).len;
                trail_at = @sizeOf(value.CNode);
                trail_n = v.as(value.CNode).len;
            },
            .anode => {
                size = @sizeOf(value.ANode);
                trail_at = @offsetOf(value.ANode, "nodes");
                trail_n = 32;
            },
            .hash_set => {
                size = @sizeOf(value.HashSet);
                fields[0..2].* = .{ @offsetOf(value.HashSet, "map"), @offsetOf(value.HashSet, "meta") };
                nf = 2;
            },
            else => return err.throwf(.IllegalArgumentException, "fastbb.flat/write: a {s} is not plain data", .{@tagName(o.tag)}),
        }
        const at = std.mem.alignForward(usize, w.data.items.len, 8);
        const padded = std.mem.alignForward(usize, size, 8);
        w.data.appendNTimes(gpa, 0, at + padded - w.data.items.len) catch return oom();
        @memcpy(w.data.items[at..][0..size], base[0..size]);
        w.copied.put(gpa, v.bits(), at) catch return oom();
        for (fields[0..nf]) |f| try w.queue(at + f, base + f);
        for (0..trail_n) |i| try w.queue(at + trail_at + 8 * i, base + trail_at + 8 * i);
        return at;
    }

    fn queue(w: *Writer, at: usize, src: [*]const u8) E!void {
        const v = Value.from(std.mem.readInt(u64, src[0..8], .little));
        w.work.append(gpa, .{ .slot = at, .v = v }) catch return oom();
    }
};

fn oom() E {
    return err.throwf(.OutOfMemoryError, "fastbb.flat: out of memory", .{});
}

fn cpath(v: Value, buf: *[posix.PATH_MAX + 1]u8) E![:0]const u8 {
    if (!v.is(.string)) return err.throwf(.IllegalArgumentException, "fastbb.flat: path must be a string", .{});
    const s = str.bytesOf(v);
    if (s.len > posix.PATH_MAX) return err.throwf(.IOException, "path too long", .{});
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

/// (fastbb.flat/write path v): v written flat to path; its size in bytes.
fn writeF(args: []Value) E!Value {
    if (args.len != 2) return err.throwf(.ArityException, "Wrong number of args ({d}) passed to: fastbb.flat/write", .{args.len});
    var pbuf: [posix.PATH_MAX + 1]u8 = undefined;
    const p = try cpath(args[0], &pbuf);
    var w: Writer = .{};
    defer w.deinit();
    w.data.appendNTimes(gpa, 0, 8) catch return oom();
    try w.slot(0, args[1]);
    while (w.work.pop()) |job| try w.slot(job.slot, job.v);
    const h = Header{ .magic = magic, .data_len = w.data.items.len, .relocs_n = w.relocs.items.len, .syms_len = w.syms.items.len, .syms_n = w.syms_n };
    var head: [header_bytes]u8 = [_]u8{0} ** header_bytes;
    @memcpy(head[0..@sizeOf(Header)], std.mem.asBytes(&h));
    const fd = posix.openZ(p, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644) catch |e| return err.throwf(.IOException, "{s}: {s}", .{ p, @errorName(e) });
    defer posix.close(fd);
    const parts = [_][]const u8{ &head, w.data.items, std.mem.sliceAsBytes(w.relocs.items), w.syms.items };
    var total: usize = 0;
    for (parts) |part| {
        var done: usize = 0;
        while (done < part.len) done += posix.write(fd, part[done..]) catch |e| return err.throwf(.IOException, "{s}: {s}", .{ p, @errorName(e) });
        total += part.len;
    }
    return num.makeLong(@intCast(total));
}

/// (fastbb.flat/read path): the value written there, mapped in place.
fn readF(args: []Value) E!Value {
    if (args.len != 1) return err.throwf(.ArityException, "Wrong number of args ({d}) passed to: fastbb.flat/read", .{args.len});
    var pbuf: [posix.PATH_MAX + 1]u8 = undefined;
    const p = try cpath(args[0], &pbuf);
    const fd = posix.openZ(p, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch |e| switch (e) {
        error.FileNotFound => return err.throwf(.FileNotFoundException, "{s} (No such file or directory)", .{p}),
        else => return err.throwf(.IOException, "{s}: {s}", .{ p, @errorName(e) }),
    };
    defer posix.close(fd);
    const st = posix.fstat(fd) catch |e| return err.throwf(.IOException, "{s}: {s}", .{ p, @errorName(e) });
    const len: usize = @intCast(st.size);
    if (len < header_bytes + 8) return bad(p);
    const mem = posix.mmap(null, len, posix.PROT.READ | posix.PROT.WRITE, .{ .TYPE = .PRIVATE }, fd, 0) catch |e| return err.throwf(.IOException, "{s}: {s}", .{ p, @errorName(e) });
    errdefer posix.munmap(mem);
    const h = std.mem.bytesToValue(Header, mem[0..@sizeOf(Header)]);
    if (!std.mem.eql(u8, &h.magic, &magic)) return bad(p);
    const relocs_at = header_bytes + h.data_len;
    const syms_at = relocs_at + 8 * h.relocs_n;
    if (h.data_len % 8 != 0 or syms_at + h.syms_len != len) return bad(p);
    const data = mem[header_bytes..][0..h.data_len];
    const words: [*]u64 = @ptrCast(@alignCast(data.ptr));
    // The names first: interning may allocate, and each one it makes is
    // held by the intern tables, so a collection keeps them.
    const names = gpa.alloc(*value.Symbol, h.syms_n) catch return oom();
    defer gpa.free(names);
    var s = mem[syms_at..][0..h.syms_len];
    for (names) |*n| {
        if (s.len < 8) return bad(p);
        const nl = std.mem.readInt(u32, s[0..4], .little);
        const ml = std.mem.readInt(u32, s[4..8], .little);
        s = s[8..];
        const nsl: usize = if (nl == std.math.maxInt(u32)) 0 else nl;
        if (s.len < nsl + ml) return bad(p);
        n.* = try ns.intern(if (nl == std.math.maxInt(u32)) null else s[0..nsl], s[nsl..][0..ml]);
        s = s[nsl + ml ..];
    }
    const relocs: [*]align(1) const u64 = @ptrCast(mem[relocs_at..].ptr);
    const base = @intFromPtr(data.ptr);
    for (relocs[0..h.relocs_n]) |r| {
        const wi: usize = @intCast(r >> 2);
        if (wi >= h.data_len / 8) return bad(p);
        const x = words[wi];
        words[wi] = switch (r & 3) {
            kind_obj => if (x < h.data_len) base + x else return bad(p),
            kind_kw => if (x < names.len) (try ns.keywordSym(names[@intCast(x)])).bits() else return bad(p),
            kind_sym => if (x < names.len) Value.fromObj(names[@intCast(x)]).bits() else return bad(p),
            else => return bad(p),
        };
    }
    return Value.from(words[0]);
}

fn bad(p: []const u8) E {
    return err.throwf(.IOException, "{s}: not a fastbb.flat file", .{p});
}

pub const entries = [_]Entry{
    .{ .name = "fastbb.flat/write", .f = writeF },
    .{ .name = "fastbb.flat/read", .f = readF },
};
