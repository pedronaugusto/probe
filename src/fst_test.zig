//! The FST against a sorted map: any set of keys with any values reads
//! back each key's value and no other key, walks every key with a prefix in
//! order, shares the nodes keys have in common, and any bytes are refused or
//! walked within their bounds.
const std = @import("std");
const shakedown = @import("shakedown");
const fst = @import("probe.zig").fst;

const testing = std.testing;
const expect = @import("shakedown").expect;
const gen = shakedown.gen;

const max_key = 8;

/// A key over a small alphabet, so keys share prefixes and suffixes.
fn drawKey(s: *shakedown.Source, buffer: *[max_key]u8) []const u8 {
    const len = gen.intRange(s, usize, 0, max_key);
    for (buffer[0..len]) |*c| c.* = "abcz"[gen.intRange(s, usize, 0, 3)];
    return buffer[0..len];
}

const Pair = struct { key: []const u8, value: u64 };

fn lessThan(_: void, a: Pair, b: Pair) bool {
    return std.mem.order(u8, a.key, b.key) == .lt;
}

fn build(gpa: std.mem.Allocator, pairs: []const Pair) ![]u8 {
    var b: fst.Builder = .init(gpa);
    defer b.deinit();
    for (pairs) |p| try b.add(p.key, p.value);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try b.finish(&out);
    return out.toOwnedSlice(gpa);
}

fn againstMap(_: void, case: *shakedown.Case) anyerror!void {
    const s = case.source;
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var pairs: std.ArrayList(Pair) = .empty;
    const n = gen.intRange(s, usize, 0, 40);
    for (0..n) |_| {
        var buffer: [max_key]u8 = undefined;
        const key = try arena.allocator().dupe(u8, drawKey(s, &buffer));
        // Small values mostly, so outputs are shared and pushed down; huge ones too.
        const value = if (gen.boolean(s)) gen.intRange(s, u64, 0, 9) else gen.int(s, u64);
        try pairs.append(arena.allocator(), .{ .key = key, .value = value });
    }
    std.sort.pdq(Pair, pairs.items, {}, lessThan);
    // Keys once each: the first of equal ones kept.
    var kept: std.ArrayList(Pair) = .empty;
    for (pairs.items) |p| {
        if (kept.items.len != 0 and std.mem.eql(u8, kept.items[kept.items.len - 1].key, p.key)) continue;
        try kept.append(arena.allocator(), p);
    }
    const bytes = try build(gpa, kept.items);
    defer gpa.free(bytes);
    const f = try fst.Fst.parse(bytes);
    try expect.equal(@as(u64, kept.items.len), f.keys);
    for (kept.items) |p| try expect.equal(@as(?u64, p.value), try f.get(p.key));
    // A key not held reads as none.
    for (0..10) |_| {
        var buffer: [max_key]u8 = undefined;
        const key = drawKey(s, &buffer);
        const held = for (kept.items) |p| {
            if (std.mem.eql(u8, p.key, key)) break p.value;
        } else null;
        try expect.equal(held, try f.get(key));
    }
    // Every key with a prefix, in order.
    var prefix_buffer: [max_key]u8 = undefined;
    const drawn = drawKey(s, &prefix_buffer);
    const prefix = drawn[0..@min(drawn.len, gen.intRange(s, usize, 0, 3))];
    var key: [max_key]u8 = undefined;
    var frames: [max_key + 1]fst.Fst.Frame = undefined;
    var walk = try f.walk(prefix, &key, &frames);
    for (kept.items) |p| {
        if (!std.mem.startsWith(u8, p.key, prefix)) continue;
        const entry = (try walk.next()).?;
        try testing.expectEqualStrings(p.key, entry.key);
        try expect.equal(p.value, entry.value);
    }
    try expect.equal(@as(?fst.Fst.Walk.Entry, null), try walk.next());
}

/// An FST that gives each key its place among them: a place gives its key
/// back, and any key its place among those held.
fn placesRead(_: void, case: *shakedown.Case) anyerror!void {
    const s = case.source;
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var keys: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (0..gen.intRange(s, usize, 0, 40)) |_| {
        var buffer: [max_key]u8 = undefined;
        try keys.put(arena.allocator(), try arena.allocator().dupe(u8, drawKey(s, &buffer)), {});
    }
    const pairs = try arena.allocator().alloc(Pair, keys.count());
    for (pairs, keys.keys()) |*p, k| p.* = .{ .key = k, .value = 0 };
    std.sort.pdq(Pair, pairs, {}, lessThan);
    for (pairs, 0..) |*p, place| p.value = place;
    const bytes = try build(gpa, pairs);
    defer gpa.free(bytes);
    const f = try fst.Fst.parse(bytes);
    var out: [max_key]u8 = undefined;
    for (pairs) |p| {
        try testing.expectEqualStrings(p.key, try f.keyOf(p.value, &out));
        if (p.key.len > 0) try expect.failure(error.Corrupt, f.keyOf(p.value, out[0 .. p.key.len - 1]));
    }
    try expect.failure(error.Corrupt, f.keyOf(pairs.len, &out));
    for (0..20) |_| {
        var buffer: [max_key]u8 = undefined;
        const key = drawKey(s, &buffer);
        var before: u64 = 0;
        for (pairs) |p| before += @intFromBool(std.mem.order(u8, p.key, key) == .lt);
        try expect.equal(fst.Fst.Rank{ .before = before, .held = keys.contains(key) }, try f.rank(key));
    }
}

test "a key's place gives the key back, and any key has its place among those held" {
    try shakedown.check(testing.allocator, {}, placesRead, .{ .seed = 0x706c_6163, .cases = 2000 });
}

test "any keys with any values read back, and walk in order by prefix" {
    try shakedown.check(testing.allocator, {}, againstMap, .{ .seed = 0x66737431, .cases = 3000 });
}

test "keys sharing a suffix share its nodes" {
    const gpa = testing.allocator;
    var b: fst.Builder = .init(gpa);
    defer b.deinit();
    var key: [7]u8 = "_suffix".*;
    for ("abcdefghijklmnopqrstuvwxyz") |c| {
        key[0] = c;
        try b.add(&key, 0);
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try b.finish(&out);
    // The root, then one chain of "suffix" for all 26: seven nodes after it.
    try expect.equal(@as(u64, 8), b.nodes);
}

test "keys out of order, or twice, are refused" {
    var b: fst.Builder = .init(testing.allocator);
    defer b.deinit();
    try b.add("b", 1);
    try expect.failure(error.NotRising, b.add("a", 2));
    try expect.failure(error.NotRising, b.add("b", 2));
    try b.add("ba", 3);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try b.finish(&out);
    const f = try fst.Fst.parse(out.items);
    try expect.equal(@as(?u64, 1), try f.get("b"));
    try expect.equal(@as(?u64, 3), try f.get("ba"));
    try expect.equal(@as(?u64, null), try f.get("a"));
}

test "the empty key and an empty FST" {
    const gpa = testing.allocator;
    const none = try build(gpa, &.{});
    defer gpa.free(none);
    const empty = try fst.Fst.parse(none);
    try expect.equal(@as(?u64, null), try empty.get(""));
    const one = try build(gpa, &.{ .{ .key = "", .value = 7 }, .{ .key = "a", .value = 9 } });
    defer gpa.free(one);
    const f = try fst.Fst.parse(one);
    try expect.equal(@as(?u64, 7), try f.get(""));
    try expect.equal(@as(?u64, 9), try f.get("a"));
}

test "a walk past its key buffer says so" {
    const gpa = testing.allocator;
    const bytes = try build(gpa, &.{.{ .key = "abcd", .value = 1 }});
    defer gpa.free(bytes);
    const f = try fst.Fst.parse(bytes);
    var key: [2]u8 = undefined;
    var frames: [3]fst.Fst.Frame = undefined;
    var walk = try f.walk("", &key, &frames);
    try expect.failure(error.KeyTooLong, walk.next());
}

/// An FST of `levels` nodes above `leaf`, a node's bytes, each node with two
/// transitions, both to the one below: two to the `levels` paths in a few
/// bytes, said to hold `keys` keys.
fn doubled(buffer: *[256]u8, leaf: []const u8, levels: usize, keys: u64) ![]const u8 {
    var out: std.Io.Writer = .fixed(buffer);
    try out.writeAll(leaf);
    var root: usize = 0;
    for (0..levels) |_| {
        const address = out.end;
        const back: u8 = @intCast(address - root);
        try out.writeAll(&.{ 0, 2, 'a', 'b', 0, back, 0, back });
        root = address;
    }
    try out.writeInt(u64, root, .little);
    try out.writeInt(u64, keys, .little);
    return out.buffered();
}

test "a node below the root that no key passes is refused" {
    var buffer: [256]u8 = undefined;
    // Not final, and leading nowhere.
    const f = try fst.Fst.parse(try doubled(&buffer, &.{ 0, 0 }, 12, 1));
    try expect.failure(error.Corrupt, f.get("abababababab"));
    var key: [12]u8 = undefined;
    var frames: [13]fst.Fst.Frame = undefined;
    var walk = try f.walk("", &key, &frames);
    try expect.failure(error.Corrupt, walk.next());
    try expect.failure(error.Corrupt, f.walk("abababababab", &key, &frames));
}

/// Passes over every key of three bytes, at its last.
const Short = struct {
    pub const Error = error{};
    pub fn descend(_: Short, key: []const u8) error{}!bool {
        return key.len < 3;
    }
};

test "a walk gives and passes over no more keys than the FST says it holds" {
    var buffer: [256]u8 = undefined;
    // Final, its output 0.
    const leaf = [_]u8{ 1, 0, 0 };
    var key: [3]u8 = undefined;
    var frames: [4]fst.Fst.Frame = undefined;
    const whole = try fst.Fst.parse(try doubled(&buffer, &leaf, 3, 8));
    var walk = try whole.walk("", &key, &frames);
    for (0..8) |_| try testing.expect(try walk.next() != null);
    try expect.equal(@as(?fst.Fst.Walk.Entry, null), try walk.next());
    walk = try whole.walk("", &key, &frames);
    try expect.equal(@as(?fst.Fst.Walk.Entry, null), try walk.nextWith(Short{}));
    const short = try fst.Fst.parse(try doubled(&buffer, &leaf, 3, 5));
    walk = try short.walk("", &key, &frames);
    for (0..5) |_| try testing.expect(try walk.next() != null);
    try expect.failure(error.Corrupt, walk.next());
    walk = try short.walk("", &key, &frames);
    try expect.failure(error.Corrupt, walk.nextWith(Short{}));
}

/// Any bytes, or a good FST with some bytes changed: refused, or every
/// read and walk ends within its bounds.
fn anyBytes(_: void, case: *shakedown.Case) anyerror!void {
    const s = case.source;
    const gpa = testing.allocator;
    var buffer: [256]u8 = undefined;
    const bytes = if (gen.boolean(s)) gen.bytesInto(s, &buffer) else good: {
        const file = try build(gpa, &.{ .{ .key = "ab", .value = 3 }, .{ .key = "abc", .value = 1 }, .{ .key = "b", .value = 900 }, .{ .key = "zz", .value = 2 } });
        defer gpa.free(file);
        @memcpy(buffer[0..file.len], file);
        for (0..gen.intRange(s, usize, 1, 3)) |_| buffer[gen.intRange(s, usize, 0, file.len - 1)] = gen.int(s, u8);
        break :good buffer[0..file.len];
    };
    const f = fst.Fst.parse(bytes) catch return;
    for ([_][]const u8{ "", "ab", "abc", "b", "zz", "q" }) |key| {
        _ = f.get(key) catch {};
        _ = f.rank(key) catch {};
    }
    var held: [max_key]u8 = undefined;
    for ([_]u64{ 0, 1, 3, 900, std.math.maxInt(u64) }) |value| _ = f.keyOf(value, &held) catch {};
    var key: [max_key]u8 = undefined;
    var frames: [max_key + 1]fst.Fst.Frame = undefined;
    var walk = f.walk("", &key, &frames) catch return;
    while (walk.next() catch return) |_| {}
}

test "fuzz: any bytes are refused as an FST, or read and walked within their bounds" {
    try shakedown.check(testing.allocator, {}, anyBytes, .{ .seed = 0x66757a7a, .cases = 4000 });
}
