//! The digests, MACs and key derivation scripts reach through
//! java.security and javax.crypto (clj/jdk.clj): MessageDigest, Mac with
//! an HMAC, and SecretKeyFactory's PBKDF2, on std.crypto.
const std = @import("std");
const value = @import("value.zig");
const heap = @import("heap.zig");
const err = @import("err.zig");
const num = @import("num.zig");
const str = @import("str.zig");
const lib_str = @import("lib_str.zig");
const builtins = @import("builtins.zig");
const Entry = builtins.Entry;
const arity = builtins.arity;
const Value = value.Value;
const E = err.Error;
const h = std.crypto.hash;
const auth = std.crypto.auth.hmac;

const Alg = enum { md5, sha1, sha224, sha256, sha384, sha512 };

/// A digest name as Java takes it: MD5, SHA-1, SHA1, SHA-256, SHA256 ...,
/// in any case; HMAC names drop their Hmac prefix first.
fn algOf(v: Value, hmac: bool) E!Alg {
    var name = str.bytesOf(v);
    if (hmac) {
        if (name.len <= 4 or !std.ascii.eqlIgnoreCase(name[0..4], "hmac")) return unknown(name, hmac);
        name = name[4..];
    }
    var buf: [16]u8 = undefined;
    var n: usize = 0;
    for (name) |c| {
        if (c == '-' or c == '_') continue;
        if (n == buf.len) return unknown(str.bytesOf(v), hmac);
        buf[n] = std.ascii.toUpper(c);
        n += 1;
    }
    const t = buf[0..n];
    const names = [_]struct { n: []const u8, a: Alg }{
        .{ .n = "MD5", .a = .md5 },       .{ .n = "SHA1", .a = .sha1 },     .{ .n = "SHA", .a = .sha1 },
        .{ .n = "SHA224", .a = .sha224 }, .{ .n = "SHA256", .a = .sha256 }, .{ .n = "SHA384", .a = .sha384 },
        .{ .n = "SHA512", .a = .sha512 },
    };
    for (names) |x| if (std.mem.eql(u8, t, x.n)) return x.a;
    return unknown(str.bytesOf(v), hmac);
}

fn unknown(name: []const u8, hmac: bool) E {
    if (hmac) return err.throwf(.NoSuchAlgorithmException, "Algorithm {s} not available", .{name});
    return err.throwf(.NoSuchAlgorithmException, "{s} MessageDigest not available", .{name});
}

fn digestBytes(comptime H: type, data: []const u8) E!Value {
    var out: [H.digest_length]u8 = undefined;
    H.hash(data, &out, .{});
    return lib_str.byteArray(&out);
}

/// (digest* alg bytes): the digest of bytes.
fn digestF(args: []Value) E!Value {
    try arity(args, 2, 2, "digest*");
    const data = try lib_str.bytesArg(args[1]);
    return switch (try algOf(args[0], false)) {
        .md5 => digestBytes(h.Md5, data),
        .sha1 => digestBytes(h.Sha1, data),
        .sha224 => digestBytes(h.sha2.Sha224, data),
        .sha256 => digestBytes(h.sha2.Sha256, data),
        .sha384 => digestBytes(h.sha2.Sha384, data),
        .sha512 => digestBytes(h.sha2.Sha512, data),
    };
}

fn digestLen(args: []Value) E!Value {
    try arity(args, 1, 1, "digest-length*");
    const n: i64 = switch (try algOf(args[0], false)) {
        .md5 => 16,
        .sha1 => 20,
        .sha224 => 28,
        .sha256 => 32,
        .sha384 => 48,
        .sha512 => 64,
    };
    return Value.makeFix(n);
}

fn hmacBytes(comptime M: type, key: []const u8, data: []const u8) E!Value {
    var out: [M.mac_length]u8 = undefined;
    M.create(&out, data, key);
    return lib_str.byteArray(&out);
}

/// (hmac* alg key bytes): the HMAC of bytes under key.
fn hmacF(args: []Value) E!Value {
    try arity(args, 3, 3, "hmac*");
    const key = try lib_str.bytesArg(args[1]);
    const data = try lib_str.bytesArg(args[2]);
    return switch (try algOf(args[0], true)) {
        .md5 => hmacBytes(auth.HmacMd5, key, data),
        .sha1 => hmacBytes(auth.HmacSha1, key, data),
        .sha224 => hmacBytes(auth.sha2.HmacSha224, key, data),
        .sha256 => hmacBytes(auth.sha2.HmacSha256, key, data),
        .sha384 => hmacBytes(auth.sha2.HmacSha384, key, data),
        .sha512 => hmacBytes(auth.sha2.HmacSha512, key, data),
    };
}

/// (pbkdf2* alg password salt iterations key-bits): PBKDF2 with the HMAC
/// alg names (PBKDF2WithHmacSHA256 ...), the password as UTF-8.
fn pbkdf2F(args: []Value) E!Value {
    try arity(args, 5, 5, "pbkdf2*");
    const pw = try lib_str.bytesArg(args[1]);
    const salt = try lib_str.bytesArg(args[2]);
    const rounds: u32 = @intCast(try num.toLong(args[3]));
    const bits: usize = @intCast(try num.toLong(args[4]));
    const out = (try heap.bytes(bits / 8 + 1))[0 .. bits / 8];
    const pb = std.crypto.pwhash.pbkdf2;
    (switch (try algOf(args[0], true)) {
        .md5 => pb(out, pw, salt, rounds, auth.HmacMd5),
        .sha1 => pb(out, pw, salt, rounds, auth.HmacSha1),
        .sha224 => pb(out, pw, salt, rounds, auth.sha2.HmacSha224),
        .sha256 => pb(out, pw, salt, rounds, auth.sha2.HmacSha256),
        .sha384 => pb(out, pw, salt, rounds, auth.sha2.HmacSha384),
        .sha512 => pb(out, pw, salt, rounds, auth.sha2.HmacSha512),
    }) catch return err.throwf(.IllegalArgumentException, "Invalid PBKDF2 parameters", .{});
    return lib_str.byteArray(out);
}

pub const entries = [_]Entry{
    .{ .name = "digest*", .f = digestF, .internal = true },
    .{ .name = "digest-length*", .f = digestLen, .internal = true },
    .{ .name = "hmac*", .f = hmacF, .internal = true },
    .{ .name = "pbkdf2*", .f = pbkdf2F, .internal = true },
};
