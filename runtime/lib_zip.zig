//! java.util.zip's streams (clj/jdk.clj) on whole byte arrays: inflate with
//! Zig's flate decompressor; deflate with zlib (build.zig, addZlib), since
//! Zig 0.15 has no compressor, at Java's default level, so the bytes are
//! the ones Java's Deflater and GZIPOutputStream write.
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
const z = @cImport(@cInclude("zlib.h"));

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

/// Raw deflate of input (zlib framing too when zlib_frame), as Java's
/// Deflater at DEFAULT_COMPRESSION.
fn zdeflate(input: []const u8, zlib_frame: bool, out: *std.ArrayList(u8)) E!void {
    var s = std.mem.zeroes(z.z_stream);
    const bits: c_int = if (zlib_frame) 15 else -15;
    if (z.deflateInit2(&s, z.Z_DEFAULT_COMPRESSION, z.Z_DEFLATED, bits, 8, z.Z_DEFAULT_STRATEGY) != z.Z_OK)
        return err.throwf(.OutOfMemoryError, "deflate", .{});
    defer _ = z.deflateEnd(&s);
    const bound = z.deflateBound(&s, @intCast(input.len));
    const start = out.items.len;
    out.ensureUnusedCapacity(gpa, bound) catch return err.throwf(.OutOfMemoryError, "deflate", .{});
    s.next_in = @constCast(input.ptr);
    s.avail_in = @intCast(input.len);
    s.next_out = out.unusedCapacitySlice().ptr;
    s.avail_out = @intCast(bound);
    if (z.deflate(&s, z.Z_FINISH) != z.Z_STREAM_END) return err.throwf(.ZipException, "deflate did not finish", .{});
    out.items.len = start + s.total_out;
}

/// (zip-deflate* bytes container) -> the bytes deflated, framed as gzip,
/// zlib or raw.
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
        // GZIPOutputStream's header: no name, no mtime, OS 255 (unknown).
        .gzip => try put(a, &.{ 0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0xff }),
        .zlib, .raw => {},
    }
    try zdeflate(input, c == .zlib, a);
    switch (c) {
        .gzip => {
            var t: [8]u8 = undefined;
            std.mem.writeInt(u32, t[0..4], std.hash.Crc32.hash(input), .little);
            std.mem.writeInt(u32, t[4..8], @truncate(input.len), .little);
            try put(a, &t);
        },
        .zlib, .raw => {},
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
