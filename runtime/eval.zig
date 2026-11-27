//! The evaluator: analysed nodes run against a frame of slots on the
//! runtime's fixed value stack (eval.qnt: a CEK machine; here the
//! continuation is the native stack, bounded by limits.call_depth_max).
//! Calls evaluate their arguments straight into the callee's frame, so a
//! call to a fn of fixed arity copies nothing. Closures are flat: each fn
//! value holds the captured values it needs (eval.qnt: closures capture
//! environments that never change).
const std = @import("std");
const value = @import("value.zig");
const heap = @import("heap.zig");
const err = @import("err.zig");
const coll = @import("coll.zig");
const seq = @import("seq.zig");
const num = @import("num.zig");
const eq = @import("eq.zig");
const ns = @import("ns.zig");
const rt = @import("rt.zig");
const str = @import("str.zig");
const classes = @import("classes.zig");
const limits = @import("limits.zig");
const interop = @import("interop.zig");
const Value = value.Value;
const E = err.Error;

pub const Capture = union(enum) { local: u32, closed: u32 };

pub const Arity = struct {
    nparams: u32,
    variadic: bool,
    frame_size: u32,
    self_slot: ?u32,
    body: *Node,
};

pub const FnProto = struct {
    fixed: []Arity,
    variadic: ?*Arity,
    name: Value,
    ns: *value.Namespace,
};

pub const Catch = struct { class: Value, slot: u32, body: *Node };

pub const Node = union(enum) {
    constant: Value,
    local: u32,
    closed: u32,
    var_ref: *value.Var,
    the_var: *value.Var,
    if_: struct { c: *Node, t: *Node, f: *Node },
    do_: []*Node,
    let_: struct { slots: []u32, inits: []*Node, body: *Node },
    loop_: struct { slots: []u32, inits: []*Node, body: *Node },
    recur: struct { slots: []u32, args: []*Node },
    fn_: struct { proto: *FnProto, captures: []Capture, meta: ?*Node },
    invoke: struct { f: *Node, args: []*Node },
    def: struct { v: *value.Var, init: ?*Node, meta: Value },
    throw: *Node,
    try_: struct { body: *Node, catches: []Catch, finally: ?*Node },
    set_var: struct { v: *value.Var, val: *Node },
    vec_lit: []*Node,
    map_lit: []*Node,
    set_lit: []*Node,
    with_meta: struct { expr: *Node, meta: *Node },
    case_: struct { expr: *Node, keys: []Value, bodies: []*Node, default: ?*Node },
    host_call: struct { method: []const u8, target: *Node, args: []*Node },
    new_: struct { class: Value, args: []*Node },
    letfn: struct { slots: []u32, fns: []*Node, body: *Node },
};

// ---------------------------------------------------------------- stacks

var stack: [*]Value = undefined;
var stack_top: u32 = 0;
var depth: u32 = 0;

const Binding = struct { v: *value.Var, val: Value, frame: u32 };
var bindings: [limits.binding_stack_max]Binding = undefined;
var bindings_len: u32 = 0;
var binding_frame: u32 = 0;

pub fn init() !void {
    stack = @ptrCast(@alignCast(try heap.bytes(@as(usize, limits.value_stack_slots) * 8)));
}

pub fn makeLong(i: i64) E!Value {
    return num.makeLong(i);
}

// ---------------------------------------------------------------- vars

pub inline fn deref(v: *value.Var) E!Value {
    if (v.bound_count > 0) {
        var i = bindings_len;
        while (i > 0) {
            i -= 1;
            if (bindings[i].v == v) return bindings[i].val;
        }
    }
    if (v.root == .unbound) return unboundVar(v);
    return v.root;
}

fn unboundVar(v: *value.Var) E!Value {
    // bb returns the unbound var's placeholder object; a call fails later.
    // Here deref of an unbound var is the error Clojure gives on call.
    _ = v;
    return .unbound;
}

/// push-thread-bindings: a map of var to value, one frame.
pub fn pushBindings(m: Value) E!void {
    binding_frame += 1;
    if (m == .nil) return;
    const kvs = try coll.mapKvs(m);
    var i: usize = 0;
    while (i < kvs.len) : (i += 2) {
        if (!kvs[i].is(.var_)) return err.throwf(.ClassCastException, "binding target is not a var", .{});
        const v = kvs[i].as(value.Var);
        if (!v.dynamic) {
            var b = str.Builder{};
            try @import("printer.zig").prStr(&b, kvs[i], true);
            return err.throwf(.IllegalStateException, "Can't dynamically bind non-dynamic var: {s}", .{b.slice()[2..]});
        }
        if (bindings_len == limits.binding_stack_max) return err.throwf(.StackOverflowError, "too many dynamic bindings (limits.binding_stack_max)", .{});
        bindings[bindings_len] = .{ .v = v, .val = kvs[i + 1], .frame = binding_frame };
        bindings_len += 1;
        v.bound_count += 1;
    }
}

pub fn popBindings() void {
    std.debug.assert(binding_frame > 0);
    while (bindings_len > 0 and bindings[bindings_len - 1].frame == binding_frame) {
        bindings_len -= 1;
        bindings[bindings_len].v.bound_count -= 1;
    }
    binding_frame -= 1;
}

/// set! of a dynamic var: the innermost binding, else an error.
pub fn setVar(v: *value.Var, x: Value) E!Value {
    var i = bindings_len;
    while (i > 0) {
        i -= 1;
        if (bindings[i].v == v) {
            bindings[i].val = x;
            return x;
        }
    }
    var b = str.Builder{};
    try @import("printer.zig").prStr(&b, Value.fromObj(v), true);
    return err.throwf(.IllegalStateException, "Can't change/establish root binding of: {s} with set", .{b.slice()[2..]});
}

/// The bindings in effect, as a map (get-thread-bindings, bound-fn).
pub fn currentBindings() E!Value {
    var m = coll.empty_map;
    var i: u32 = 0;
    while (i < bindings_len) : (i += 1) m = try coll.mapAssoc(m, Value.fromObj(bindings[i].v), bindings[i].val);
    return m;
}

const Saved = struct { top: u32, depth: u32, blen: u32, bframe: u32 };

fn save() Saved {
    return .{ .top = stack_top, .depth = depth, .blen = bindings_len, .bframe = binding_frame };
}

/// Unwind to a saved point (unwind.qnt: catchRestoresBindings).
fn restore(s: Saved) void {
    stack_top = s.top;
    depth = s.depth;
    while (bindings_len > s.blen) {
        bindings_len -= 1;
        bindings[bindings_len].v.bound_count -= 1;
    }
    binding_frame = s.bframe;
    std.debug.assert(bindings_len == s.blen);
}

// ---------------------------------------------------------------- eval

pub fn ev(n: *Node, fr: [*]Value, cl: ?*value.Fn) E!Value {
    switch (n.*) {
        .constant => |v| return v,
        .local => |i| return fr[i],
        .closed => |i| return cl.?.closed()[i],
        .var_ref => |v| {
            const x = try deref(v);
            if (x == .unbound) return unboundValue(v);
            return x;
        },
        .the_var => |v| return Value.fromObj(v),
        .if_ => |x| {
            if ((try ev(x.c, fr, cl)).truthy()) return ev(x.t, fr, cl);
            return ev(x.f, fr, cl);
        },
        .do_ => |body| {
            std.debug.assert(body.len > 0);
            for (body[0 .. body.len - 1]) |b| _ = try ev(b, fr, cl);
            return ev(body[body.len - 1], fr, cl);
        },
        .let_ => |x| {
            for (x.slots, x.inits) |s, i| fr[s] = try ev(i, fr, cl);
            return ev(x.body, fr, cl);
        },
        .loop_ => |x| {
            for (x.slots, x.inits) |s, i| fr[s] = try ev(i, fr, cl);
            var iterations: u64 = 0;
            while (true) : (iterations += 1) {
                const r = try ev(x.body, fr, cl);
                if (r != .recur) return r;
            }
        },
        .recur => |x| {
            var tmp: [64]Value = undefined;
            std.debug.assert(x.args.len <= tmp.len);
            for (x.args, 0..) |a, i| tmp[i] = try ev(a, fr, cl);
            for (x.slots, 0..) |s, i| fr[s] = tmp[i];
            return .recur;
        },
        .fn_ => |x| return makeClosure(x.proto, x.captures, x.meta, fr, cl),
        .invoke => |x| return invokeNode(x.f, x.args, fr, cl),
        .def => |x| return evDef(x.v, x.init, x.meta, fr, cl),
        .throw => |x| {
            const v = try ev(x, fr, cl);
            if (!v.is(.exception)) {
                if (v == .nil) return err.throwf(.NullPointerException, "", .{});
                var b = str.Builder{};
                try @import("printer.zig").className(&b, v);
                return err.throwf(.ClassCastException, "class {s} cannot be cast to class java.lang.Throwable", .{b.slice()});
            }
            return err.throwValue(v);
        },
        .try_ => |x| return evTry(x.body, x.catches, x.finally, fr, cl),
        .set_var => |x| return setVar(x.v, try ev(x.val, fr, cl)),
        .vec_lit => |items| {
            var tmp: [32]Value = undefined;
            if (items.len <= tmp.len) {
                for (items, 0..) |a, i| tmp[i] = try ev(a, fr, cl);
                return coll.vectorFrom(tmp[0..items.len]);
            }
            var v = coll.empty_vector;
            for (items) |a| v = try coll.vecConj(v, try ev(a, fr, cl));
            return v;
        },
        .map_lit => |items| {
            var m = if (items.len > 16) coll.empty_hash_map else coll.empty_map;
            var i: usize = 0;
            while (i < items.len) : (i += 2) {
                const k = try ev(items[i], fr, cl);
                const v = try ev(items[i + 1], fr, cl);
                if (try coll.mapFind(m, k) != null) return dupKey(k);
                m = try coll.mapAssoc(m, k, v);
            }
            return m;
        },
        .set_lit => |items| {
            var s = coll.empty_set;
            for (items) |a| {
                const k = try ev(a, fr, cl);
                const before = s;
                s = try coll.setConj(s, k);
                if (s == before) return dupKey(k);
            }
            return s;
        },
        .with_meta => |x| return rt.withMeta(try ev(x.expr, fr, cl), try ev(x.meta, fr, cl)),
        .case_ => |x| {
            const v = try ev(x.expr, fr, cl);
            for (x.keys, x.bodies) |k, b| {
                if (try eq.equiv(k, v)) return ev(b, fr, cl);
            }
            if (x.default) |d| return ev(d, fr, cl);
            var b = str.Builder{};
            try @import("printer.zig").prStr(&b, v, true);
            return err.throwf(.IllegalArgumentException, "No matching clause: {s}", .{b.slice()});
        },
        .host_call => |x| {
            const target = try ev(x.target, fr, cl);
            var tmp: [16]Value = undefined;
            std.debug.assert(x.args.len <= tmp.len);
            for (x.args, 0..) |a, i| tmp[i] = try ev(a, fr, cl);
            return interop.callMethod(target, x.method, tmp[0..x.args.len]);
        },
        .new_ => |x| {
            var tmp: [16]Value = undefined;
            std.debug.assert(x.args.len <= tmp.len);
            for (x.args, 0..) |a, i| tmp[i] = try ev(a, fr, cl);
            return interop.construct(x.class, tmp[0..x.args.len]);
        },
        .letfn => |x| {
            for (x.slots) |s| fr[s] = .nil;
            for (x.slots, x.fns) |s, f| fr[s] = try ev(f, fr, cl);
            // Refill captures now every name is bound, so the fns see each other.
            for (x.slots, x.fns) |s, f| {
                const fnv = fr[s].as(value.Fn);
                for (f.fn_.captures, 0..) |c, i| fnv.closed()[i] = switch (c) {
                    .local => |k| fr[k],
                    .closed => |k| cl.?.closed()[k],
                };
            }
            return ev(x.body, fr, cl);
        },
    }
}

fn dupKey(k: Value) E!Value {
    var b = str.Builder{};
    try @import("printer.zig").prStr(&b, k, true);
    return err.throwf(.IllegalArgumentException, "Duplicate key: {s}", .{b.slice()});
}

/// The value of an unbound var, which prints as Unbound and fails on call.
fn unboundValue(v: *value.Var) E!Value {
    return rt.unboundMarker(v);
}

fn makeClosure(proto: *FnProto, caps: []Capture, meta: ?*Node, fr: [*]Value, cl: ?*value.Fn) E!Value {
    const f = try heap.alloc(value.Fn, caps.len * 8);
    f.proto = proto;
    f.meta = .nil;
    f.len = @intCast(caps.len);
    const out = f.closed();
    for (caps, 0..) |c, i| out[i] = switch (c) {
        .local => |k| fr[k],
        .closed => |k| cl.?.closed()[k],
    };
    if (meta) |m| f.meta = try ev(m, fr, cl);
    return Value.fromObj(f);
}

fn evDef(v: *value.Var, init_: ?*Node, meta: Value, fr: [*]Value, cl: ?*value.Fn) E!Value {
    if (meta != .nil) {
        v.meta = meta;
        if (try coll.mapFind(meta, try ns.kw("dynamic"))) |p| v.dynamic = p.*.truthy();
        if (try coll.mapFind(meta, try ns.kw("private"))) |p| v.private = p.*.truthy();
        if (try coll.mapFind(meta, try ns.kw("macro"))) |p| v.macro = p.*.truthy();
    }
    if (init_) |i| {
        const x = try ev(i, fr, cl);
        v.root = x;
        if (x.is(.fn_)) {
            const p: *FnProto = @ptrCast(@alignCast(x.as(value.Fn).proto));
            if (p.name == .nil) p.name = v.sym.name;
        }
    }
    return Value.fromObj(v);
}

fn classMatches(c: Value, ex: Value) bool {
    if (c == .nil) return true; // catch :default and Throwable
    const cls = c.as(value.Class);
    const exc = if (ex.is(.exception)) ex.as(value.Exception).class else return cls == classes.get(.Throwable) or cls == classes.get(.Object);
    return classes.isa(exc, cls);
}

fn evTry(body: *Node, catches: []Catch, finally: ?*Node, fr: [*]Value, cl: ?*value.Fn) E!Value {
    const saved = save();
    var result: E!Value = undefined;
    if (ev(body, fr, cl)) |v| {
        result = v;
    } else |e| {
        result = e;
        const ex = err.thrown;
        restore(saved);
        for (catches) |c| {
            if (classMatches(c.class, ex)) {
                fr[c.slot] = ex;
                result = ev(c.body, fr, cl);
                break;
            }
        }
    }
    if (finally) |f| {
        const pending = err.thrown;
        const fsaved = save();
        _ = ev(f, fr, cl) catch |e| {
            restore(fsaved);
            return e;
        };
        err.thrown = pending;
    }
    return result;
}

// ---------------------------------------------------------------- calls

fn overflow() E {
    return err.throwf(.StackOverflowError, "", .{});
}

fn invokeNode(fnode: *Node, args: []*Node, fr: [*]Value, cl: ?*value.Fn) E!Value {
    const f = try ev(fnode, fr, cl);
    const base = stack_top;
    defer stack_top = base;
    if (base + args.len + 1 >= limits.value_stack_slots) return overflow();
    for (args, 0..) |a, i| {
        stack_top = base + @as(u32, @intCast(i));
        const x = try ev(a, fr, cl);
        stack[base + i] = x;
    }
    stack_top = base + @as(u32, @intCast(args.len));
    return callAt(f, base, @intCast(args.len));
}

/// Call f with the n arguments at stack[base..]; stack_top is base + n.
fn callAt(f: Value, base: u32, n: u32) E!Value {
    if (f.is(.fn_)) return invokeFn(f.as(value.Fn), base, n);
    if (f.is(.native)) {
        const nf = f.as(value.Native);
        return nf.f()(stack[base .. base + n]);
    }
    return rt.invokeOther(f, stack[base .. base + n]);
}

pub fn arityError(f: *value.Fn, n: u32) E {
    const p: *FnProto = @ptrCast(@alignCast(f.proto));
    if (p.name != .nil) {
        const nsn = ns.nsName(p.ns);
        return err.throwf(.ArityException, "Wrong number of args ({d}) passed to: {s}/{s}", .{ n, nsn, p.name.as(value.Str).bytes() });
    }
    return err.throwf(.ArityException, "Wrong number of args ({d}) passed to: sci.impl.fns/fun/arity-{d}--N", .{ n, n });
}

fn invokeFn(f: *value.Fn, base: u32, n: u32) E!Value {
    const p: *FnProto = @ptrCast(@alignCast(f.proto));
    var ar: *Arity = undefined;
    found: {
        for (p.fixed) |*a| if (a.nparams == n) {
            ar = a;
            break :found;
        };
        if (p.variadic) |v| if (n >= v.nparams) {
            ar = v;
            break :found;
        };
        return arityError(f, n);
    }
    if (ar.variadic) {
        // Pack the rest into a seq in the rest slot.
        const rest_items = stack[base + ar.nparams .. base + n];
        stack[base + ar.nparams] = try seq.arrSeqCopy(rest_items);
    }
    return runArity(f, ar, base);
}

fn runArity(f: *value.Fn, ar: *Arity, base: u32) E!Value {
    if (base + ar.frame_size >= limits.value_stack_slots) return overflow();
    depth += 1;
    defer depth -= 1;
    if (depth > limits.call_depth_max) return overflow();
    stack_top = base + ar.frame_size;
    const fr = stack + base;
    if (ar.self_slot) |s| fr[s] = Value.fromObj(f);
    var iterations: u64 = 0;
    while (true) : (iterations += 1) {
        const r = try ev(ar.body, fr, f);
        if (r != .recur) return r;
    }
}

/// Call any invokable with args (from Zig: natives, the seq library).
pub fn call(f: Value, args: []const Value) E!Value {
    const base = stack_top;
    defer stack_top = base;
    if (base + args.len + 1 >= limits.value_stack_slots) return overflow();
    @memcpy(stack[base .. base + args.len], args);
    stack_top = base + @as(u32, @intCast(args.len));
    return callAt(f, base, @intCast(args.len));
}

/// apply: fixed args then a seq of the rest. A variadic fn gets the seq
/// itself as its rest, so (apply f (range)) stays lazy.
pub fn apply(f: Value, fixed: []const Value, more: Value) E!Value {
    if (f.is(.fn_)) {
        const fnv = f.as(value.Fn);
        const p: *FnProto = @ptrCast(@alignCast(fnv.proto));
        if (p.variadic) |v| {
            // Take only as many as the fixed arities could use.
            var max_fixed: u32 = 0;
            for (p.fixed) |a| max_fixed = @max(max_fixed, a.nparams);
            const need = @max(v.nparams, max_fixed + 1);
            const base = stack_top;
            defer stack_top = base;
            if (base + need + fixed.len + 2 >= limits.value_stack_slots) return overflow();
            @memcpy(stack[base .. base + fixed.len], fixed);
            var n: u32 = @intCast(fixed.len);
            var s = try seq.seq(more);
            while (n < need and s != .nil) : (n += 1) {
                stack[base + n] = try seq.first(s);
                s = try seq.next(s);
            }
            stack_top = base + n;
            if (s == .nil or n < v.nparams) return callAt(f, base, n);
            // More than any fixed arity: the variadic arity, rest unrealised.
            const ar = v;
            const rest_start = ar.nparams;
            const extra = try seq.arrSeqCopy(stack[base + rest_start .. base + n]);
            stack[base + rest_start] = if (extra == .nil) s else try rt.concatLazy(extra, s);
            return runArity(fnv, ar, base);
        }
    }
    const items = try seq.toSlice(more);
    const base = stack_top;
    defer stack_top = base;
    const total = fixed.len + items.len;
    if (total > limits.call_args_max or base + total + 1 >= limits.value_stack_slots) return overflow();
    @memcpy(stack[base .. base + fixed.len], fixed);
    @memcpy(stack[base + fixed.len .. base + total], items);
    stack_top = base + @as(u32, @intCast(total));
    return callAt(f, base, @intCast(total));
}

/// Evaluate a node at top level, in a fresh frame.
pub fn evalTop(n: *Node, frame_size: u32) E!Value {
    const base = stack_top;
    defer stack_top = base;
    if (base + frame_size + 1 >= limits.value_stack_slots) return overflow();
    stack_top = base + frame_size;
    const r = try ev(n, stack + base, null);
    std.debug.assert(r != .recur);
    return r;
}

pub fn callDepth() u32 {
    return depth;
}
