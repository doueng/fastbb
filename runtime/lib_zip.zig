//! java.util.zip's streams (clj/jdk.clj) on whole byte arrays: inflate with
//! Zig's flate decompressor; deflate as stored blocks, since Zig 0.15 has
//! no compressor yet, so the output is valid gzip, zlib or raw deflate that
//! any reader inflates, only not smaller.
const std = @import("std");
const value = @import("value.zig");
const err = @import("err.zig");
const lib_str = @import("lib_str.zig");
const limits = @import("limits.zig");
const ns = @import("ns.zig");
const Entry = @import("builtins.zig").Entry;
const Value = value.Value;
const E = err.Error;
const flate = std.compress.flate;

const gpa = std.heap.page_allocator;

fn arity(args: []Value, n: usize, name: []const u8) E!void {
    if (args.len != n) return err.throwf(.ArityException, "Wrong number of args ({d}) passed to: fastbb.impl/{s}", .{ args.len, name });
}

fn container(v: Value) E!flate.Container {
    if (v.is(.keyword)) {
        const n = ns.symName(Value.fromObj(v.as(value.Keyword).sym));
        if (std.mem.eql(u8, n, "gzip")) return .gzip;
        if (std.mem.eql(u8, n, "zlib")) return .zlib;
        if (std.mem.eql(u8, n, "raw")) return .raw;
    }
    return err.throwf(.IllegalArgumentException, "container must be :gzip, :zlib or :raw", .{});
}

/// (zip-inflate* bytes container) -> the inflated bytes; ZipException on
/// bad data, EOFException when it ends early.
fn inflate(args: []Value) E!Value {
    try arity(args, 2, "zip-inflate*");
    const input = try lib_str.bytesArg(args[0]);
    const c = try container(args[1]);
    var in: std.Io.Reader = .fixed(input);
    const window = gpa.alloc(u8, flate.max_window_len) catch return err.throwf(.OutOfMemoryError, "inflate window", .{});
    defer gpa.free(window);
    var d: flate.Decompress = .init(&in, c, window);
    const out = d.reader.allocRemaining(gpa, .limited(limits.http_body_max)) catch |e| switch (e) {
        error.ReadFailed => return switch (d.err orelse error.ReadFailed) {
            error.EndOfStream => err.throwf(.EOFException, "Unexpected end of ZLIB input stream", .{}),
            error.BadGzipHeader => err.throwf(.ZipException, "Not in GZIP format", .{}),
            error.BadZlibHeader => err.throwf(.ZipException, "incorrect header check", .{}),
            else => |x| err.throwf(.ZipException, "{s}", .{@errorName(x)}),
        },
        error.StreamTooLong => return err.throwf(.ZipException, "inflated data over limits.http_body_max", .{}),
        error.OutOfMemory => return err.throwf(.OutOfMemoryError, "inflate", .{}),
    };
    defer gpa.free(out);
    return lib_str.byteArray(out);
}

/// (zip-deflate* bytes container) -> the bytes in stored deflate blocks,
/// framed as gzip, zlib or raw.
fn deflate(args: []Value) E!Value {
    try arity(args, 2, "zip-deflate*");
    const input = try lib_str.bytesArg(args[0]);
    const c = try container(args[1]);
    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    const a = &out;
    const put = struct {
        fn f(l: *std.ArrayList(u8), b: []const u8) E!void {
            l.appendSlice(gpa, b) catch return err.throwf(.OutOfMemoryError, "deflate", .{});
        }
    }.f;
    switch (c) {
        .gzip => try put(a, &.{ 0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0xff }),
        .zlib => try put(a, &.{ 0x78, 0x01 }),
        .raw => {},
    }
    var off: usize = 0;
    var blocks: usize = 0;
    while (blocks == 0 or off < input.len) : (blocks += 1) {
        const n: u16 = @intCast(@min(input.len - off, 65535));
        const last: u8 = if (off + n == input.len) 1 else 0;
        try put(a, &.{ last, @truncate(n), @truncate(n >> 8), @truncate(~n), @truncate(~n >> 8) });
        try put(a, input[off .. off + n]);
        off += n;
    }
    switch (c) {
        .gzip => {
            var t: [8]u8 = undefined;
            std.mem.writeInt(u32, t[0..4], std.hash.Crc32.hash(input), .little);
            std.mem.writeInt(u32, t[4..8], @truncate(input.len), .little);
            try put(a, &t);
        },
        .zlib => {
            var t: [4]u8 = undefined;
            std.mem.writeInt(u32, &t, std.hash.Adler32.hash(input), .big);
            try put(a, &t);
        },
        .raw => {},
    }
    return lib_str.byteArray(out.items);
}

/// (zip-crc32* crc bytes off len) -> crc, a CRC-32 value as
/// java.util.zip.CRC32's getValue, continued over len bytes of bytes from off.
fn crc32(args: []Value) E!Value {
    try arity(args, 4, "zip-crc32*");
    const seed = try @import("num.zig").toLong(args[0]);
    const bs = try lib_str.bytesArg(args[1]);
    const off = try @import("num.zig").toLong(args[2]);
    const len = try @import("num.zig").toLong(args[3]);
    if (off < 0 or len < 0 or off + len > bs.len) return err.throwf(.IndexOutOfBoundsException, "off {d} len {d} of {d}", .{ off, len, bs.len });
    var c = std.hash.Crc32{ .crc = ~@as(u32, @truncate(@as(u64, @bitCast(seed)))) };
    c.update(bs[@intCast(off)..@intCast(off + len)]);
    return @import("num.zig").makeLong(c.final());
}

pub const entries = [_]Entry{
    .{ .name = "zip-inflate*", .f = inflate, .internal = true },
    .{ .name = "zip-deflate*", .f = deflate, .internal = true },
    .{ .name = "zip-crc32*", .f = crc32, .internal = true },
};
