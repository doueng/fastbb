//! Persistent collections, laid out as Clojure lays them out so that seq
//! order matches bb: PersistentList, the 32-way PersistentVector,
//! PersistentArrayMap up to 8 entries, PersistentHashMap as Clojure's HAMT
//! walked in bit order, hash sets on hash maps, and sorted maps as sorted
//! arrays (stage 2; a tree when a workload needs it).
const std = @import("std");
const value = @import("value.zig");
const heap = @import("heap.zig");
const err = @import("err.zig");
const eq = @import("eq.zig");
const Value = value.Value;
const E = err.Error;

pub var empty_list: Value = .nil;
pub var empty_vector: Value = .nil;
pub var empty_map: Value = .nil;
pub var empty_set: Value = .nil;
pub var empty_hash_map: Value = .nil;
pub var empty_vnode: *value.VNode = undefined;

pub fn init() !void {
    const l = try heap.alloc(value.List, 0);
    l.* = .{ .h = .{ .tag = .list }, .first = .nil, .rest = .nil, .count = 0, .meta = .nil };
    empty_list = Value.fromObj(l);
    empty_vnode = try vnode(0);
    const v = try heap.alloc(value.Vector, 0);
    v.* = .{ .h = .{ .tag = .vector }, .count = 0, .shift = 5, .root = empty_vnode, .tail = empty_vnode, .meta = .nil };
    empty_vector = Value.fromObj(v);
    empty_map = try arrayMap(&.{}, .nil);
    const hm = try heap.alloc(value.HashMap, 0);
    hm.* = .{ .h = .{ .tag = .hash_map }, .count = 0, .root = .nil, .has_nil = false, .nil_val = .nil, .meta = .nil };
    empty_hash_map = Value.fromObj(hm);
    empty_set = try setFromMap(empty_hash_map, .nil);
}

pub fn emptyMap() Value {
    return empty_map;
}

// ---------------------------------------------------------------- lists

pub fn cons(x: Value, rest: Value) E!Value {
    if (rest.is(.list)) {
        const r = rest.as(value.List);
        const l = try heap.alloc(value.List, 0);
        l.* = .{ .h = .{ .tag = .list }, .first = x, .rest = rest, .count = r.count + 1, .meta = .nil };
        return Value.fromObj(l);
    }
    const c = try heap.alloc(value.Cons, 0);
    c.* = .{ .h = .{ .tag = .cons }, .first = x, .more = rest, .meta = .nil };
    return Value.fromObj(c);
}

pub fn listFrom(items: []const Value) E!Value {
    var l = empty_list;
    var i = items.len;
    while (i > 0) {
        i -= 1;
        l = try cons(items[i], l);
    }
    return l;
}

pub fn listCount(v: Value) u64 {
    return v.as(value.List).count;
}

// ---------------------------------------------------------------- vectors

fn vnode(len: u32) E!*value.VNode {
    const n = try heap.alloc(value.VNode, @as(usize, len) * 8);
    n.len = len;
    return n;
}

fn vnodeCopy(src: *value.VNode, len: u32) E!*value.VNode {
    const n = try vnode(len);
    const k = @min(len, src.len);
    @memcpy(n.slots()[0..k], src.slots()[0..k]);
    return n;
}

inline fn asNode(v: Value) *value.VNode {
    return @ptrFromInt(v.bits());
}

fn newVector(count: u32, shift: u32, root: *value.VNode, tail: *value.VNode, meta: Value) E!Value {
    const v = try heap.alloc(value.Vector, 0);
    v.* = .{ .h = .{ .tag = .vector }, .count = count, .shift = shift, .root = root, .tail = tail, .meta = meta };
    return Value.fromObj(v);
}

inline fn tailoff(count: u32) u32 {
    if (count < 32) return 0;
    return ((count - 1) >> 5) << 5;
}

pub fn vecCount(v: Value) u32 {
    if (v.is(.map_entry)) return 2;
    return v.as(value.Vector).count;
}

/// The leaf array holding index i, and the offset of i in it.
pub fn vecLeaf(vec: *value.Vector, i: u32) []Value {
    std.debug.assert(i < vec.count);
    if (i >= tailoff(vec.count)) return vec.tail.slots();
    var node = vec.root;
    var level = vec.shift;
    while (level > 0) : (level -= 5) {
        node = asNode(node.slots()[(i >> @intCast(level)) & 31]);
    }
    return node.slots();
}

pub fn vecNth(v: Value, i: u32) Value {
    if (v.is(.map_entry)) {
        const e = v.as(value.MapEntry);
        return if (i == 0) e.key else e.val;
    }
    const vec = v.as(value.Vector);
    return vecLeaf(vec, i)[i & 31];
}

fn newPath(level: u32, node: *value.VNode) E!*value.VNode {
    if (level == 0) return node;
    const r = try vnode(1);
    r.slots()[0] = Value.fromObj(try newPath(level - 5, node));
    return r;
}

fn pushTail(count: u32, level: u32, parent: *value.VNode, tail: *value.VNode) E!*value.VNode {
    const sub = ((count - 1) >> @intCast(level)) & 31;
    const r = try vnodeCopy(parent, @max(parent.len, sub + 1));
    var insert: *value.VNode = undefined;
    if (level == 5) {
        insert = tail;
    } else if (sub < parent.len) {
        insert = try pushTail(count, level - 5, asNode(parent.slots()[sub]), tail);
    } else {
        insert = try newPath(level - 5, tail);
    }
    r.slots()[sub] = Value.fromObj(insert);
    return r;
}

pub fn vecConj(v: Value, x: Value) E!Value {
    if (v.is(.map_entry)) {
        const e = v.as(value.MapEntry);
        return vectorFrom(&.{ e.key, e.val, x });
    }
    const vec = v.as(value.Vector);
    const n = vec.count;
    if (n - tailoff(n) < 32) {
        const t = try vnodeCopy(vec.tail, vec.tail.len + 1);
        t.slots()[vec.tail.len] = x;
        return newVector(n + 1, vec.shift, vec.root, t, vec.meta);
    }
    var root: *value.VNode = undefined;
    var shift = vec.shift;
    if ((n >> 5) > (@as(u32, 1) << @intCast(shift))) {
        root = try vnode(2);
        root.slots()[0] = Value.fromObj(vec.root);
        root.slots()[1] = Value.fromObj(try newPath(shift, vec.tail));
        shift += 5;
    } else {
        root = try pushTail(n, shift, vec.root, vec.tail);
    }
    const t = try vnode(1);
    t.slots()[0] = x;
    return newVector(n + 1, shift, root, t, vec.meta);
}

fn doAssoc(level: u32, node: *value.VNode, i: u32, x: Value) E!*value.VNode {
    const r = try vnodeCopy(node, node.len);
    if (level == 0) {
        r.slots()[i & 31] = x;
    } else {
        const sub = (i >> @intCast(level)) & 31;
        r.slots()[sub] = Value.fromObj(try doAssoc(level - 5, asNode(node.slots()[sub]), i, x));
    }
    return r;
}

/// assoc at i < count, or conj at i == count; the caller checks bounds.
pub fn vecAssoc(v: Value, i: u32, x: Value) E!Value {
    if (v.is(.map_entry)) {
        const e = v.as(value.MapEntry);
        var a = [_]Value{ e.key, e.val };
        if (i == 2) return vectorFrom(&.{ e.key, e.val, x });
        a[i] = x;
        return vectorFrom(&a);
    }
    const vec = v.as(value.Vector);
    std.debug.assert(i <= vec.count);
    if (i == vec.count) return vecConj(v, x);
    if (i >= tailoff(vec.count)) {
        const t = try vnodeCopy(vec.tail, vec.tail.len);
        t.slots()[i & 31] = x;
        return newVector(vec.count, vec.shift, vec.root, t, vec.meta);
    }
    return newVector(vec.count, vec.shift, try doAssoc(vec.shift, vec.root, i, x), vec.tail, vec.meta);
}

fn popTail(count: u32, level: u32, node: *value.VNode) E!?*value.VNode {
    const sub = ((count - 2) >> @intCast(level)) & 31;
    if (level > 5) {
        const child = try popTail(count, level - 5, asNode(node.slots()[sub]));
        if (child == null and sub == 0) return null;
        const r = try vnodeCopy(node, if (child == null) sub else node.len);
        if (child) |c| r.slots()[sub] = Value.fromObj(c);
        return r;
    }
    if (sub == 0) return null;
    return try vnodeCopy(node, sub);
}

pub fn vecPop(v: Value) E!Value {
    const vec = v.as(value.Vector);
    std.debug.assert(vec.count > 0);
    if (vec.count == 1) return withMetaVec(empty_vector, vec.meta);
    if (vec.count - tailoff(vec.count) > 1) {
        return newVector(vec.count - 1, vec.shift, vec.root, try vnodeCopy(vec.tail, vec.tail.len - 1), vec.meta);
    }
    const leaf = vecLeaf(vec, vec.count - 2);
    const newtail = try vnode(@intCast(leaf.len));
    @memcpy(newtail.slots(), leaf);
    var root = (try popTail(vec.count, vec.shift, vec.root)) orelse empty_vnode;
    var shift = vec.shift;
    if (shift > 5 and root.len == 1) {
        root = asNode(root.slots()[0]);
        shift -= 5;
    } else if (shift > 5 and root.len > 1 and root.slots()[1] == .nil) {
        root = asNode(root.slots()[0]);
        shift -= 5;
    }
    return newVector(vec.count - 1, shift, root, newtail, vec.meta);
}

fn withMetaVec(v: Value, meta: Value) E!Value {
    if (meta == .nil) return v;
    const vec = v.as(value.Vector);
    return newVector(vec.count, vec.shift, vec.root, vec.tail, meta);
}

/// A vector of items, built leaf by leaf without intermediate vectors.
pub fn vectorFrom(items: []const Value) E!Value {
    if (items.len == 0) return empty_vector;
    if (items.len <= 32) {
        const t = try vnode(@intCast(items.len));
        @memcpy(t.slots(), items);
        return newVector(@intCast(items.len), 5, empty_vnode, t, .nil);
    }
    // Full leaves of 32 into the trie, the rest in the tail, then each
    // level's nodes grouped 32 to a parent until one root holds them: the
    // shape conj builds one element at a time (left-packed, the root at the
    // lowest shift that fits), in one pass instead of a tail copy per item.
    const count: u32 = @intCast(items.len);
    const off = tailoff(count);
    const tail = try vnode(count - off);
    @memcpy(tail.slots(), items[off..]);
    if (off == 0) return newVector(count, 5, empty_vnode, tail, .nil);
    var n: usize = off / 32;
    const nodes: [*]Value = @ptrCast(@alignCast(try heap.bytes(n * 8)));
    for (0..n) |i| {
        const leaf = try vnode(32);
        @memcpy(leaf.slots(), items[i * 32 ..][0..32]);
        nodes[i] = Value.fromObj(leaf);
    }
    var shift: u32 = 5;
    var levels: u32 = 0;
    while (n > 32) : (levels += 1) {
        std.debug.assert(levels < 6);
        const parents = std.math.divCeil(usize, n, 32) catch unreachable;
        for (0..parents) |p| {
            const k = @min(32, n - p * 32);
            const node = try vnode(@intCast(k));
            @memcpy(node.slots(), nodes[p * 32 ..][0..k]);
            nodes[p] = Value.fromObj(node);
        }
        n = parents;
        shift += 5;
    }
    const root = try vnode(@intCast(n));
    @memcpy(root.slots(), nodes[0..n]);
    return newVector(count, shift, root, tail, .nil);
}

pub fn mapEntry(k: Value, v: Value) E!Value {
    const e = try heap.alloc(value.MapEntry, 0);
    e.key = k;
    e.val = v;
    return Value.fromObj(e);
}

// ---------------------------------------------------------------- array maps

pub const array_map_entries_max = 8;

pub fn arrayMap(kvs: []const Value, meta: Value) E!Value {
    std.debug.assert(kvs.len % 2 == 0);
    const m = try heap.alloc(value.ArrayMap, kvs.len * 8);
    m.len = @intCast(kvs.len);
    m.meta = meta;
    @memcpy(m.kvs(), kvs);
    return Value.fromObj(m);
}

fn amIndex(m: *value.ArrayMap, k: Value) E!?usize {
    const kvs = m.kvs();
    var i: usize = 0;
    while (i < kvs.len) : (i += 2) {
        if (kvs[i] == k) return i;
    }
    if (k.is(.keyword)) return null;
    i = 0;
    while (i < kvs.len) : (i += 2) {
        if (try eq.equiv(kvs[i], k)) return i;
    }
    return null;
}

fn amAssoc(v: Value, k: Value, x: Value) E!Value {
    const m = v.as(value.ArrayMap);
    if (try amIndex(m, k)) |i| {
        if (m.kvs()[i + 1] == x) return v;
        const r = try arrayMap(m.kvs(), m.meta);
        r.as(value.ArrayMap).kvs()[i + 1] = x;
        return r;
    }
    if (m.len >= 2 * array_map_entries_max) {
        var h = try withMetaMap(empty_hash_map, m.meta);
        const kvs = m.kvs();
        var i: usize = 0;
        while (i < kvs.len) : (i += 2) h = try hmAssoc(h, kvs[i], kvs[i + 1]);
        return hmAssoc(h, k, x);
    }
    const r = try heap.alloc(value.ArrayMap, (m.len + 2) * 8);
    r.len = m.len + 2;
    r.meta = m.meta;
    @memcpy(r.kvs()[0..m.len], m.kvs());
    r.kvs()[m.len] = k;
    r.kvs()[m.len + 1] = x;
    return Value.fromObj(r);
}

fn amDissoc(v: Value, k: Value) E!Value {
    const m = v.as(value.ArrayMap);
    const i = (try amIndex(m, k)) orelse return v;
    const r = try heap.alloc(value.ArrayMap, (m.len - 2) * 8);
    r.len = m.len - 2;
    r.meta = m.meta;
    @memcpy(r.kvs()[0..i], m.kvs()[0..i]);
    @memcpy(r.kvs()[i..], m.kvs()[i + 2 ..]);
    return Value.fromObj(r);
}

// ---------------------------------------------------------------- hash maps

inline fn mask(h: u32, shift: u32) u5 {
    return @intCast((h >> @intCast(shift)) & 31);
}
inline fn bitpos(h: u32, shift: u32) u32 {
    return @as(u32, 1) << mask(h, shift);
}
inline fn bitIndex(bitmap: u32, bit: u32) u32 {
    return @popCount(bitmap & (bit - 1));
}

fn hnode(bitmap: u32, len: u32) E!*value.HNode {
    std.debug.assert(len == 2 * @as(u32, @popCount(bitmap)));
    const n = try heap.alloc(value.HNode, @as(usize, len) * 8);
    n.bitmap = bitmap;
    n.len = len;
    return n;
}

fn cnode(hash: u32, kvs: []const Value) E!*value.CNode {
    const n = try heap.alloc(value.CNode, kvs.len * 8);
    n.hash = hash;
    n.len = @intCast(kvs.len);
    @memcpy(n.slots(), kvs);
    return n;
}

fn createNode(shift: u32, k1: Value, v1: Value, h2: u32, k2: Value, v2: Value) E!Value {
    const h1 = try eq.hasheq(k1);
    if (h1 == h2) return Value.fromObj(try cnode(h1, &.{ k1, v1, k2, v2 }));
    var added = false;
    const e = Value.fromObj(try hnode(0, 0));
    const a = try nodeAssoc(e, shift, h1, k1, v1, &added);
    return nodeAssoc(a, shift, h2, k2, v2, &added);
}

/// The node for one entry one level down, as an array node's child.
fn single(shift: u32, h: u32, k: Value, x: Value) E!Value {
    var added = false;
    return nodeAssoc(Value.fromObj(try hnode(0, 0)), shift, h, k, x, &added);
}

fn anodeCopy(node: *value.ANode, count: u32) E!*value.ANode {
    std.debug.assert(count <= 32);
    const r = try heap.alloc(value.ANode, 0);
    r.count = count;
    r.nodes = node.nodes;
    return r;
}

fn anodeAssoc(nv: Value, shift: u32, h: u32, k: Value, x: Value, added: *bool) E!Value {
    const node = nv.as(value.ANode);
    const i = mask(h, shift);
    const child = node.nodes[i];
    if (child == .nil) {
        added.* = true;
        const r = try anodeCopy(node, node.count + 1);
        r.nodes[i] = try single(shift + 5, h, k, x);
        return Value.fromObj(r);
    }
    const n = try nodeAssoc(child, shift + 5, h, k, x, added);
    if (n == child) return nv;
    const r = try anodeCopy(node, node.count);
    r.nodes[i] = n;
    return Value.fromObj(r);
}

/// A bitmap node of 16 entries taking a 17th: every entry one level down,
/// in an array node, as Clojure's BitmapIndexedNode.assoc does.
fn toArrayNode(node: *value.HNode, shift: u32, h: u32, k: Value, x: Value) E!Value {
    std.debug.assert(@popCount(node.bitmap) >= 16);
    const r = try heap.alloc(value.ANode, 0);
    r.nodes = [_]Value{.nil} ** 32;
    const s = node.slots();
    var j: usize = 0;
    for (0..32) |b| {
        if (node.bitmap & (@as(u32, 1) << @intCast(b)) == 0) continue;
        r.nodes[b] = if (s[j] == .unbound) s[j + 1] else try single(shift + 5, try eq.hasheq(s[j]), s[j], s[j + 1]);
        j += 2;
    }
    std.debug.assert(j == s.len);
    r.nodes[mask(h, shift)] = try single(shift + 5, h, k, x);
    r.count = @popCount(node.bitmap) + 1;
    return Value.fromObj(r);
}

fn nodeAssoc(nv: Value, shift: u32, h: u32, k: Value, x: Value, added: *bool) E!Value {
    if (nv.is(.cnode)) return cnodeAssoc(nv, shift, h, k, x, added);
    if (nv.is(.anode)) return anodeAssoc(nv, shift, h, k, x, added);
    const node = nv.as(value.HNode);
    const bit = bitpos(h, shift);
    const idx = 2 * bitIndex(node.bitmap, bit);
    const s = node.slots();
    if (node.bitmap & bit != 0) {
        const key = s[idx];
        const val = s[idx + 1];
        if (key == .unbound) {
            const n = try nodeAssoc(val, shift + 5, h, k, x, added);
            if (n == val) return nv;
            return hnodeSet(node, idx + 1, n);
        }
        if (try eq.equiv(k, key)) {
            if (x == val) return nv;
            return hnodeSet(node, idx + 1, x);
        }
        added.* = true;
        const r = try hnodeSet(node, idx, .unbound);
        r.as(value.HNode).slots()[idx + 1] = try createNode(shift + 5, key, val, h, k, x);
        return r;
    }
    if (@popCount(node.bitmap) >= 16) {
        added.* = true;
        return toArrayNode(node, shift, h, k, x);
    }
    const r = try hnode(node.bitmap | bit, node.len + 2);
    const rs = r.slots();
    @memcpy(rs[0..idx], s[0..idx]);
    rs[idx] = k;
    rs[idx + 1] = x;
    @memcpy(rs[idx + 2 ..], s[idx..]);
    added.* = true;
    return Value.fromObj(r);
}

fn hnodeSet(node: *value.HNode, i: usize, x: Value) E!Value {
    const r = try hnode(node.bitmap, node.len);
    @memcpy(r.slots(), node.slots());
    r.slots()[i] = x;
    return Value.fromObj(r);
}

fn cnodeAssoc(nv: Value, shift: u32, h: u32, k: Value, x: Value, added: *bool) E!Value {
    const node = nv.as(value.CNode);
    if (h == node.hash) {
        const s = node.slots();
        var i: usize = 0;
        while (i < s.len) : (i += 2) {
            if (try eq.equiv(s[i], k)) {
                if (s[i + 1] == x) return nv;
                const r = try cnode(node.hash, s);
                r.slots()[i + 1] = x;
                return Value.fromObj(r);
            }
        }
        const r = try heap.alloc(value.CNode, (s.len + 2) * 8);
        r.hash = node.hash;
        r.len = @intCast(s.len + 2);
        @memcpy(r.slots()[0..s.len], s);
        r.slots()[s.len] = k;
        r.slots()[s.len + 1] = x;
        added.* = true;
        return Value.fromObj(r);
    }
    const wrap = try hnode(bitpos(node.hash, shift), 2);
    wrap.slots()[0] = .unbound;
    wrap.slots()[1] = nv;
    return nodeAssoc(Value.fromObj(wrap), shift, h, k, x, added);
}

/// The slot index of k's value in a leaf node, as node and index.
const Found = struct { slots: []Value, i: usize };

fn nodeFind(root: Value, h: u32, k: Value) E!?Found {
    var nv = root;
    var shift: u32 = 0;
    while (true) : (shift += 5) {
        std.debug.assert(shift <= 35);
        if (nv.is(.cnode)) {
            const node = nv.as(value.CNode);
            if (node.hash != h) return null;
            const s = node.slots();
            var i: usize = 0;
            while (i < s.len) : (i += 2) {
                if (try eq.equiv(s[i], k)) return .{ .slots = s, .i = i + 1 };
            }
            return null;
        }
        if (nv.is(.anode)) {
            nv = nv.as(value.ANode).nodes[mask(h, shift)];
            if (nv == .nil) return null;
            continue;
        }
        const node = nv.as(value.HNode);
        const bit = bitpos(h, shift);
        if (node.bitmap & bit == 0) return null;
        const idx = 2 * bitIndex(node.bitmap, bit);
        const s = node.slots();
        if (s[idx] == .unbound) {
            nv = s[idx + 1];
            continue;
        }
        if (s[idx] == k or try eq.equiv(k, s[idx])) return .{ .slots = s, .i = idx + 1 };
        return null;
    }
}

/// The node without k, or nil when it is left empty.
fn nodeDissoc(nv: Value, shift: u32, h: u32, k: Value) E!Value {
    if (nv.is(.cnode)) {
        const node = nv.as(value.CNode);
        const s = node.slots();
        var i: usize = 0;
        while (i < s.len) : (i += 2) {
            if (try eq.equiv(s[i], k)) {
                if (s.len == 2) return .nil;
                const r = try heap.alloc(value.CNode, (s.len - 2) * 8);
                r.hash = node.hash;
                r.len = @intCast(s.len - 2);
                @memcpy(r.slots()[0..i], s[0..i]);
                @memcpy(r.slots()[i..], s[i + 2 ..]);
                return Value.fromObj(r);
            }
        }
        return nv;
    }
    if (nv.is(.anode)) return anodeDissoc(nv, shift, h, k);
    const node = nv.as(value.HNode);
    const bit = bitpos(h, shift);
    if (node.bitmap & bit == 0) return nv;
    const idx = 2 * bitIndex(node.bitmap, bit);
    const s = node.slots();
    if (s[idx] == .unbound) {
        const n = try nodeDissoc(s[idx + 1], shift + 5, h, k);
        if (n == s[idx + 1]) return nv;
        if (n != .nil) return hnodeSet(node, idx + 1, n);
        if (node.bitmap == bit) return .nil;
        return removePair(node, bit, idx);
    }
    if (try eq.equiv(k, s[idx])) {
        if (node.bitmap == bit) return .nil;
        return removePair(node, bit, idx);
    }
    return nv;
}

fn anodeDissoc(nv: Value, shift: u32, h: u32, k: Value) E!Value {
    const node = nv.as(value.ANode);
    const i = mask(h, shift);
    const child = node.nodes[i];
    if (child == .nil) return nv;
    const n = try nodeDissoc(child, shift + 5, h, k);
    if (n == child) return nv;
    if (n != .nil) {
        const r = try anodeCopy(node, node.count);
        r.nodes[i] = n;
        return Value.fromObj(r);
    }
    if (node.count <= 8) return pack(node, i);
    const r = try anodeCopy(node, node.count - 1);
    r.nodes[i] = .nil;
    return Value.fromObj(r);
}

/// An array node down to 8 children without the one at gone: a bitmap
/// node holding the rest as children, as Clojure's ArrayNode.pack does.
fn pack(node: *value.ANode, gone: usize) E!Value {
    var bitmap: u32 = 0;
    for (node.nodes, 0..) |c, b| {
        if (b != gone and c != .nil) bitmap |= @as(u32, 1) << @intCast(b);
    }
    const r = try hnode(bitmap, 2 * @popCount(bitmap));
    var j: usize = 0;
    for (node.nodes, 0..) |c, b| {
        if (b == gone or c == .nil) continue;
        r.slots()[j] = .unbound;
        r.slots()[j + 1] = c;
        j += 2;
    }
    std.debug.assert(j == r.len and node.count - 1 == @popCount(bitmap));
    return Value.fromObj(r);
}

fn removePair(node: *value.HNode, bit: u32, idx: usize) E!Value {
    const r = try hnode(node.bitmap ^ bit, node.len - 2);
    const s = node.slots();
    @memcpy(r.slots()[0..idx], s[0..idx]);
    @memcpy(r.slots()[idx..], s[idx + 2 ..]);
    return Value.fromObj(r);
}

fn newHashMap(count: u64, root: Value, has_nil: bool, nil_val: Value, meta: Value) E!Value {
    const m = try heap.alloc(value.HashMap, 0);
    m.* = .{ .h = .{ .tag = .hash_map }, .count = count, .root = root, .has_nil = has_nil, .nil_val = nil_val, .meta = meta };
    return Value.fromObj(m);
}

pub fn hmAssoc(v: Value, k: Value, x: Value) E!Value {
    const m = v.as(value.HashMap);
    if (k == .nil) {
        if (m.has_nil and m.nil_val == x) return v;
        return newHashMap(if (m.has_nil) m.count else m.count + 1, m.root, true, x, m.meta);
    }
    var added = false;
    const root = if (m.root == .nil) Value.fromObj(try hnode(0, 0)) else m.root;
    const h = try eq.hasheq(k);
    const r = try nodeAssoc(root, 0, h, k, x, &added);
    if (r == m.root) return v;
    return newHashMap(if (added) m.count + 1 else m.count, r, m.has_nil, m.nil_val, m.meta);
}

pub fn hmDissoc(v: Value, k: Value) E!Value {
    const m = v.as(value.HashMap);
    if (k == .nil) {
        if (!m.has_nil) return v;
        return newHashMap(m.count - 1, m.root, false, .nil, m.meta);
    }
    if (m.root == .nil) return v;
    const r = try nodeDissoc(m.root, 0, try eq.hasheq(k), k);
    if (r == m.root) return v;
    return newHashMap(m.count - 1, r, m.has_nil, m.nil_val, m.meta);
}

fn hmFind(m: *value.HashMap, k: Value) E!?*Value {
    if (k == .nil) {
        if (m.has_nil) return &m.nil_val;
        return null;
    }
    if (m.root == .nil) return null;
    const f = (try nodeFind(m.root, try eq.hasheq(k), k)) orelse return null;
    return &f.slots[f.i];
}

/// Visit every entry in Clojure's seq order: the nil key first, then the
/// trie depth first in bit order.
pub fn hmEach(v: Value, ctx: anytype, comptime f: fn (@TypeOf(ctx), Value, Value) E!void) E!void {
    const m = v.as(value.HashMap);
    if (m.has_nil) try f(ctx, .nil, m.nil_val);
    if (m.root != .nil) try nodeEach(m.root, ctx, f, 0);
}

fn nodeEach(nv: Value, ctx: anytype, comptime f: fn (@TypeOf(ctx), Value, Value) E!void, depth: u32) E!void {
    std.debug.assert(depth <= 8);
    if (nv.is(.anode)) {
        for (nv.as(value.ANode).nodes) |c| {
            if (c != .nil) try nodeEach(c, ctx, f, depth + 1);
        }
        return;
    }
    const s = if (nv.is(.cnode)) nv.as(value.CNode).slots() else nv.as(value.HNode).slots();
    var i: usize = 0;
    while (i < s.len) : (i += 2) {
        if (s[i] == .unbound and !nv.is(.cnode)) {
            try nodeEach(s[i + 1], ctx, f, depth + 1);
        } else {
            try f(ctx, s[i], s[i + 1]);
        }
    }
}

// ---------------------------------------------------------------- maps, generic

pub fn isMap(v: Value) bool {
    const t = v.tag() orelse return false;
    return t == .array_map or t == .hash_map or t == .sorted_map;
}

pub fn mapCount(v: Value) u64 {
    return switch (v.obj().tag) {
        .array_map => v.as(value.ArrayMap).len / 2,
        .hash_map => v.as(value.HashMap).count,
        .sorted_map => v.as(value.SortedMap).len / 2,
        else => unreachable,
    };
}

/// The value slot for k in map v, or null.
pub fn mapFind(v: Value, k: Value) E!?*Value {
    switch (v.obj().tag) {
        .array_map => {
            const m = v.as(value.ArrayMap);
            const i = (try amIndex(m, k)) orelse return null;
            return &m.kvs()[i + 1];
        },
        .hash_map => return hmFind(v.as(value.HashMap), k),
        .sorted_map => {
            const m = v.as(value.SortedMap);
            const i = (try smIndex(m, k)).found orelse return null;
            return &m.kvs()[i + 1];
        },
        else => unreachable,
    }
}

pub fn mapGet(v: Value, k: Value, nf: Value) E!Value {
    if (try mapFind(v, k)) |p| return p.*;
    return nf;
}

pub fn mapAssoc(v: Value, k: Value, x: Value) E!Value {
    return switch (v.obj().tag) {
        .array_map => amAssoc(v, k, x),
        .hash_map => hmAssoc(v, k, x),
        .sorted_map => smAssoc(v, k, x),
        else => unreachable,
    };
}

pub fn mapDissoc(v: Value, k: Value) E!Value {
    return switch (v.obj().tag) {
        .array_map => amDissoc(v, k),
        .hash_map => hmDissoc(v, k),
        .sorted_map => smDissoc(v, k),
        else => unreachable,
    };
}

pub fn mapMeta(v: Value) Value {
    return switch (v.obj().tag) {
        .array_map => v.as(value.ArrayMap).meta,
        .hash_map => v.as(value.HashMap).meta,
        .sorted_map => v.as(value.SortedMap).meta,
        else => unreachable,
    };
}

pub fn withMetaMap(v: Value, meta: Value) E!Value {
    switch (v.obj().tag) {
        .array_map => return arrayMap(v.as(value.ArrayMap).kvs(), meta),
        .hash_map => {
            const m = v.as(value.HashMap);
            return newHashMap(m.count, m.root, m.has_nil, m.nil_val, meta);
        },
        .sorted_map => {
            const m = v.as(value.SortedMap);
            const r = try newSorted(m.len, m.cmp, meta);
            @memcpy(r.kvs(), m.kvs());
            return Value.fromObj(r);
        },
        else => unreachable,
    }
}

/// Entries of a map as key,val slots in seq order, into a new array.
pub fn mapKvs(v: Value) E![]Value {
    switch (v.obj().tag) {
        .array_map => return v.as(value.ArrayMap).kvs(),
        .sorted_map => return v.as(value.SortedMap).kvs(),
        .hash_map => {
            const n = v.as(value.HashMap).count;
            const p: [*]Value = @ptrCast(@alignCast(try heap.bytes(n * 16)));
            var st = Fill{ .out = p[0 .. 2 * n], .i = 0 };
            try hmEach(v, &st, Fill.add);
            std.debug.assert(st.i == 2 * n);
            return st.out;
        },
        else => unreachable,
    }
}

const Fill = struct {
    out: []Value,
    i: usize,
    fn add(self: *Fill, k: Value, x: Value) E!void {
        self.out[self.i] = k;
        self.out[self.i + 1] = x;
        self.i += 2;
    }
};

/// A map from key,val slots, as {} and hash-map build them: an array map
/// up to 8 entries unless hash is set. Later duplicates win.
pub fn mapFromKvs(kvs: []const Value, hash: bool) E!Value {
    var m = if (hash) empty_hash_map else empty_map;
    var i: usize = 0;
    while (i < kvs.len) : (i += 2) m = try mapAssoc(m, kvs[i], kvs[i + 1]);
    return m;
}

// ---------------------------------------------------------------- sets

pub fn setFromMap(map: Value, meta: Value) E!Value {
    const s = try heap.alloc(value.HashSet, 0);
    s.map = map;
    s.meta = meta;
    return Value.fromObj(s);
}

pub fn setConj(v: Value, x: Value) E!Value {
    const s = v.as(value.HashSet);
    if (try mapFind(s.map, x) != null) return v;
    return setFromMap(try mapAssoc(s.map, x, x), s.meta);
}

pub fn setDisj(v: Value, x: Value) E!Value {
    const s = v.as(value.HashSet);
    const m = try mapDissoc(s.map, x);
    if (m == s.map) return v;
    return setFromMap(m, s.meta);
}

pub fn setFrom(items: []const Value) E!Value {
    var s = empty_set;
    for (items) |x| s = try setConj(s, x);
    return s;
}

// ---------------------------------------------------------------- sorted maps

fn newSorted(len: u32, cmp: Value, meta: Value) E!*value.SortedMap {
    const m = try heap.alloc(value.SortedMap, @as(usize, len) * 8);
    m.len = len;
    m.cmp = cmp;
    m.meta = meta;
    return m;
}

pub fn sortedMap(cmp: Value) E!Value {
    return Value.fromObj(try newSorted(0, cmp, .nil));
}

const SmPos = struct { found: ?usize, at: usize };

fn smIndex(m: *value.SortedMap, k: Value) E!SmPos {
    const kvs = m.kvs();
    var lo: usize = 0;
    var hi: usize = kvs.len / 2;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const c = try eq.compareWith(m.cmp, kvs[2 * mid], k);
        if (c == 0) return .{ .found = 2 * mid, .at = 2 * mid };
        if (c < 0) lo = mid + 1 else hi = mid;
    }
    return .{ .found = null, .at = 2 * lo };
}

fn smAssoc(v: Value, k: Value, x: Value) E!Value {
    const m = v.as(value.SortedMap);
    const pos = try smIndex(m, k);
    if (pos.found) |i| {
        const r = try newSorted(m.len, m.cmp, m.meta);
        @memcpy(r.kvs(), m.kvs());
        r.kvs()[i + 1] = x;
        return Value.fromObj(r);
    }
    const r = try newSorted(m.len + 2, m.cmp, m.meta);
    const i = pos.at;
    @memcpy(r.kvs()[0..i], m.kvs()[0..i]);
    r.kvs()[i] = k;
    r.kvs()[i + 1] = x;
    @memcpy(r.kvs()[i + 2 ..], m.kvs()[i..]);
    return Value.fromObj(r);
}

fn smDissoc(v: Value, k: Value) E!Value {
    const m = v.as(value.SortedMap);
    const i = (try smIndex(m, k)).found orelse return v;
    const r = try newSorted(m.len - 2, m.cmp, m.meta);
    @memcpy(r.kvs()[0..i], m.kvs()[0..i]);
    @memcpy(r.kvs()[i..], m.kvs()[i + 2 ..]);
    return Value.fromObj(r);
}

pub fn sortedSet(map: Value, meta: Value) E!Value {
    const s = try heap.alloc(value.SortedSet, 0);
    s.map = map;
    s.meta = meta;
    return Value.fromObj(s);
}

pub fn sortedSetConj(v: Value, x: Value) E!Value {
    const s = v.as(value.SortedSet);
    if (try mapFind(s.map, x) != null) return v;
    return sortedSet(try mapAssoc(s.map, x, x), s.meta);
}

pub fn sortedSetDisj(v: Value, x: Value) E!Value {
    const s = v.as(value.SortedSet);
    const m = try mapDissoc(s.map, x);
    if (m == s.map) return v;
    return sortedSet(m, s.meta);
}
