//! java.io readers over strings and stdin: StringReader and the wrappers
//! scripts put around it (BufferedReader, PushbackReader,
//! LineNumberingPushbackReader, *in*), and read, read-line and the reader
//! methods line-seq uses. A source reader is a host record of two fields,
//! its text and a byte position; a wrapper's one field is the reader it
//! wraps, so every wrapper of a source shares its position. Stdin is read
//! whole on first use, into a string bounded by the heap.
const std = @import("std");
const value = @import("value.zig");
const heap = @import("heap.zig");
const err = @import("err.zig");
const coll = @import("coll.zig");
const ns = @import("ns.zig");
const str = @import("str.zig");
const rt = @import("rt.zig");
const eval = @import("eval.zig");
const reader = @import("reader.zig");
const classes = @import("classes.zig");
const lib_host = @import("lib_host.zig");
const Entry = @import("builtins.zig").Entry;
const Value = value.Value;
const E = err.Error;

pub var in_var: *value.Var = undefined;

const reader_ids = [_]classes.Id{ .StringReader, .BufferedReader, .PushbackReader, .LineNumberingPushbackReader, .InputStreamReader, .FileReader, .LineNumberReader };

pub fn isReader(v: Value) bool {
    if (!v.is(.record)) return false;
    const c = v.as(value.Record).class;
    for (reader_ids) |id| if (c == classes.get(id)) return true;
    return false;
}

fn alloc(id: classes.Id, nfields: u32) E!*value.Record {
    const c = try lib_host.hostClassOf(id);
    const r = try heap.alloc(value.Record, @as(usize, nfields) * 8);
    r.class = c;
    r.ext = .nil;
    r.meta = .nil;
    r.len = nfields;
    return r;
}

/// A source reader over text (a string), or over stdin when text is nil.
pub fn source(id: classes.Id, body: Value) E!Value {
    const r = try alloc(id, 2);
    r.fields()[0] = body;
    r.fields()[1] = Value.makeFix(0);
    return Value.fromObj(r);
}

/// A wrapper of class id around another reader.
pub fn wrap(id: classes.Id, inner: Value) E!Value {
    // An InputStream written in Clojure (clj/jdk.clj): read it all, as UTF-8.
    if (!isReader(inner)) if (try rt.objMethod(inner, "readAllBytes")) |f| {
        const bytes = try rt.callObjMethod(f, inner, &.{});
        var b = str.Builder{};
        for (bytes.as(value.Array).items()) |x| try b.append(&.{@as(u8, @bitCast(@as(i8, @truncate(@import("num.zig").longOf(x)))))});
        return source(id, try str.fromBytes(b.slice()));
    };
    if (!isReader(inner)) return err.throwf(.IllegalArgumentException, "No matching ctor found for class {s}", .{classes.get(id).name.as(value.Str).bytes()});
    const r = try alloc(id, 1);
    r.fields()[0] = inner;
    return Value.fromObj(r);
}

/// The source record under any wrappers, with its text read in.
fn src(v: Value) E!*value.Record {
    var x = v;
    var depth: u32 = 0;
    while (x.as(value.Record).len == 1) : (depth += 1) {
        if (depth > 64) return err.throwf(.IllegalStateException, "reader wrapped too deep", .{});
        x = x.as(value.Record).fields()[0];
    }
    const r = x.as(value.Record);
    if (r.fields()[0] == .nil) r.fields()[0] = try readStdin();
    return r;
}

fn readStdin() E!Value {
    var b = str.Builder{};
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = std.posix.read(0, &buf) catch break;
        if (n == 0) break;
        try b.append(buf[0..n]);
    }
    return b.toValue();
}

fn text(r: *value.Record) []const u8 {
    return str.bytesOf(r.fields()[0]);
}

fn pos(r: *value.Record) usize {
    return @intCast(r.fields()[1].fix());
}

fn setPos(r: *value.Record, p: usize) void {
    r.fields()[1] = Value.makeFix(@intCast(p));
}

/// The next line without its terminator, or nil at the end.
pub fn readLine(v: Value) E!Value {
    const r = try src(v);
    const t = text(r);
    const p = pos(r);
    if (p >= t.len) return .nil;
    const nl = std.mem.indexOfScalarPos(u8, t, p, '\n') orelse t.len;
    var end = nl;
    if (end > p and t[end - 1] == '\r') end -= 1;
    setPos(r, if (nl < t.len) nl + 1 else t.len);
    return str.fromBytes(t[p..end]);
}

/// The next character's code, or -1 at the end.
fn readChar(v: Value) E!Value {
    const r = try src(v);
    const t = text(r);
    const p = pos(r);
    if (p >= t.len) return Value.makeFix(-1);
    const n = std.unicode.utf8ByteSequenceLength(t[p]) catch 1;
    const end = @min(t.len, p + n);
    const cp = std.unicode.utf8Decode(t[p..end]) catch t[p];
    setPos(r, end);
    return Value.makeFix(cp);
}

fn unread(v: Value) E!void {
    const r = try src(v);
    const t = text(r);
    var p = pos(r);
    if (p == 0) return;
    p -= 1;
    while (p > 0 and (t[p] & 0xC0) == 0x80) p -= 1;
    setPos(r, p);
}

/// One form from the reader; eof (or an error when eof is unbound) at the end.
fn readForm(v: Value, eof: Value, features: Value, preserve: bool) E!Value {
    return readFormWith(v, eof, .{ .src = "", .extra_features = features, .preserve_cond = preserve });
}

/// One form from the reader with cfg's options (its src is replaced).
fn readFormWith(v: Value, eof: Value, cfg: reader.Reader) E!Value {
    if (!isReader(v)) return err.throwf(.ClassCastException, "{s} cannot be cast to java.io.PushbackReader", .{"value"});
    const r = try src(v);
    const t = text(r);
    const p = pos(r);
    var rd = cfg;
    rd.src = t[p..];
    const form = try rd.read();
    setPos(r, p + rd.pos);
    if (form) |f| return f;
    if (eof == .unbound) return err.exInfo("EOF while reading", .{}, .nil);
    return eof;
}

/// (.method reader args), or null when the method is not a reader's.
pub fn method(target: Value, name: []const u8, args: []Value) E!?Value {
    if (!isReader(target)) return null;
    const eqs = std.mem.eql;
    if (eqs(u8, name, "readLine") and args.len == 0) return try readLine(target);
    if (eqs(u8, name, "read") and args.len == 0) return try readChar(target);
    if (eqs(u8, name, "unread") and args.len == 1) {
        try unread(target);
        return .nil;
    }
    if (eqs(u8, name, "close") and args.len == 0) return .nil;
    if (eqs(u8, name, "getLineNumber") and args.len == 0) {
        // Lines read so far: the newlines before the shared position.
        const r = try src(target);
        const t = text(r);
        const p = pos(r);
        // readLine also counts a last line that ends the text.
        const tail: usize = if (p > 0 and p == t.len and t[p - 1] != '\n') 1 else 0;
        return Value.makeFix(@intCast(std.mem.count(u8, t[0..p], "\n") + tail));
    }
    if (eqs(u8, name, "ready") and args.len == 0) {
        const r = try src(target);
        return Value.bool_(pos(r) < text(r).len);
    }
    return null;
}

// ---------------------------------------------------------------- natives

fn arity(args: []Value, min: usize, max: usize, name: []const u8) E!void {
    if (args.len < min or args.len > max) return err.throwf(.ArityException, "Wrong number of args ({d}) passed to: clojure.core/{s}", .{ args.len, name });
}

fn in() E!Value {
    const v = try eval.deref(in_var);
    if (!isReader(v)) return err.throwf(.ClassCastException, "*in* is not a reader", .{});
    return v;
}

fn readLineF(args: []Value) E!Value {
    try arity(args, 0, 0, "read-line");
    return readLine(try in());
}

/// The :eof, :features and :read-cond of a reader options map.
const Opts = struct { eof: Value = .unbound, features: Value = .nil, preserve: bool = false };

pub fn readOpts(m: Value) E!Opts {
    var o = Opts{};
    if (m == .nil) return o;
    if (try coll.mapFind(m, try ns.kw("eof"))) |e| o.eof = e.*;
    if (try coll.mapFind(m, try ns.kw("features"))) |f| o.features = f.*;
    if (try coll.mapFind(m, try ns.kw("read-cond"))) |c| o.preserve = c.* == try ns.kw("preserve");
    return o;
}

/// (read), (read stream), (read stream eof-error? eof-value [recursive?])
/// and (read opts stream).
fn readF(args: []Value) E!Value {
    try arity(args, 0, 4, "read");
    if (args.len == 0) return readForm(try in(), .unbound, .nil, false);
    if (args.len == 1) return readForm(args[0], .unbound, .nil, false);
    if (args.len == 2) {
        const o = try readOpts(args[0]);
        return readForm(args[1], o.eof, o.features, o.preserve);
    }
    const eof: Value = if (args[1].truthy()) .unbound else args[2];
    return readForm(args[0], eof, .nil, false);
}

/// (read+string ...): read's arguments, returns [form text-read].
fn readPlusString(args: []Value) E!Value {
    try arity(args, 0, 4, "read+string");
    const rv = if (args.len == 0) try in() else if (args.len == 2) args[1] else args[0];
    if (!isReader(rv)) return err.throwf(.ClassCastException, "{s} cannot be cast to java.io.PushbackReader", .{"value"});
    const r = try src(rv);
    const p0 = pos(r);
    const form = try readF(args);
    const t = text(r);
    const s = std.mem.trim(u8, t[p0..pos(r)], " \t\r\n,");
    return coll.vectorFrom(&.{ form, try str.fromBytes(s) });
}

fn stringReaderF(args: []Value) E!Value {
    try arity(args, 1, 1, "string-reader*");
    return wrap(.LineNumberingPushbackReader, try source(.StringReader, args[0]));
}

/// The reader options of clojure.edn: :eof, :readers and :default.
fn ednCfg(opts: Value) E!struct { cfg: reader.Reader, eof: Value } {
    var cfg = reader.Reader{ .src = "", .edn = true };
    var eof: Value = .unbound;
    if (opts != .nil) {
        if (try coll.mapFind(opts, try ns.kw("eof"))) |e| eof = e.*;
        if (try coll.mapFind(opts, try ns.kw("readers"))) |x| cfg.tag_readers = x.*;
        if (try coll.mapFind(opts, try ns.kw("default"))) |x| cfg.default_reader = x.*;
    }
    return .{ .cfg = cfg, .eof = eof };
}

/// (edn-read-string* opts s): nil at the end unless :eof says otherwise.
fn ednReadString(args: []Value) E!Value {
    try arity(args, 2, 2, "edn-read-string*");
    if (args[1] == .nil) return .nil;
    const o = try ednCfg(args[0]);
    var rd = o.cfg;
    rd.src = str.bytesOf(args[1]);
    if (try rd.read()) |f| return f;
    return if (o.eof == .unbound) .nil else o.eof;
}

fn ednRead(args: []Value) E!Value {
    try arity(args, 2, 2, "edn-read*");
    const o = try ednCfg(args[0]);
    return readFormWith(args[1], o.eof, o.cfg);
}

/// (reader-rest* r): the text left in reader r, which is then at its end.
fn readerRest(args: []Value) E!Value {
    try arity(args, 1, 1, "reader-rest*");
    if (!isReader(args[0])) return err.throwf(.IllegalArgumentException, "Cannot open <{s}> as a Reader.", .{"value"});
    const r = try src(args[0]);
    const t = text(r);
    const p = pos(r);
    setPos(r, t.len);
    return str.fromBytes(t[p..]);
}

pub const entries = [_]Entry{
    .{ .name = "reader-rest*", .f = readerRest, .internal = true },
    .{ .name = "edn-read-string*", .f = ednReadString, .internal = true },
    .{ .name = "edn-read*", .f = ednRead, .internal = true },
    .{ .name = "read-line", .f = readLineF },
    .{ .name = "read", .f = readF },
    .{ .name = "read+string", .f = readPlusString },
    .{ .name = "string-reader*", .f = stringReaderF, .internal = true },
};
