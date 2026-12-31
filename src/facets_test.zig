//! The documents a query matches counted by value and by range, through a
//! program's own index: documents of random values over segments merged,
//! updated and deleted, each count against one made of the documents as they
//! are. Few values, so that they meet in several segments and tie.
const std = @import("std");
const shakedown = @import("shakedown");
const probe = @import("probe.zig");

const testing = std.testing;
const expect = shakedown.expect;
const gen = shakedown.gen;
const io = testing.io;

const Entry = struct {
    seq: u64,
    level: []const u8 = "",
    host: ?[]const u8 = null,
    tags: []const []const u8 = &.{},
    marks: []const i64 = &.{},
    price: ?f64 = null,
    open: bool = false,

    pub const probe = .{ .id = .seq, .fields = .{
        .level = .{ .keyword = .{ .column = true } },
        .host = .{ .keyword = .{ .column = true } },
        .tags = .{ .keyword = .{ .column = true } },
        .marks = .{ .numeric = .{} },
        .price = .{ .numeric = .{} },
        .open = .{ .numeric = .{} },
    } };
};

const Index = probe.Index(Entry);

const names = [_][]const u8{ "", "a", "ab", "b", "red", "redder", "\xff" };
const prices = [_]f64{ -std.math.inf(f64), -1.5, -0.0, 0.0, 2.25, std.math.inf(f64), std.math.nan(f64), -std.math.nan(f64) };

fn nameOf(s: *shakedown.Source) []const u8 {
    return names[gen.intRange(s, usize, 0, names.len - 1)];
}

fn entryOf(arena: std.mem.Allocator, s: *shakedown.Source, seq: u64) !Entry {
    const tags = try arena.alloc([]const u8, gen.intRange(s, usize, 0, 4));
    for (tags) |*t| t.* = nameOf(s);
    const marks = try arena.alloc(i64, gen.intRange(s, usize, 0, 4));
    for (marks) |*m| m.* = gen.intRange(s, i64, -4, 4);
    return .{
        .seq = seq,
        .level = nameOf(s),
        .host = if (gen.boolean(s)) nameOf(s) else null,
        .tags = tags,
        .marks = marks,
        .price = if (gen.boolean(s)) prices[gen.intRange(s, usize, 0, prices.len - 1)] else null,
        .open = gen.boolean(s),
    };
}

/// The live documents, by id.
const Model = std.array_hash_map.Auto(u64, Entry);

fn same(comptime T: type, a: T, b: T) bool {
    if (T == []const u8) return std.mem.eql(u8, a, b);
    if (T == f64 and std.math.isNan(a)) return std.math.isNan(b);
    return a == b;
}

/// Whether `a` is given before `b` where as many documents have either. A NaN
/// is past every number.
fn before(comptime T: type, a: T, b: T) bool {
    if (T == []const u8) return std.mem.lessThan(u8, a, b);
    if (T == bool) return !a and b;
    if (T == f64 and std.math.isNan(a)) return false;
    if (T == f64 and std.math.isNan(b)) return true;
    return a < b;
}

/// Counts `field` of `docs` by hand and holds `got` to it.
fn expectCounts(comptime field: Index.Field, arena: std.mem.Allocator, docs: []const Entry, asked: Index.Facet(Index.ValueOf(field)), got: Index.FacetCounts(Index.ValueOf(field))) !void {
    const T = Index.ValueOf(field);
    const Valued = Index.FacetCounts(T).Valued;
    var values: std.ArrayList(Valued) = .empty;
    var with: u64 = 0;
    const ranges = try arena.alloc(u64, if (T == []const u8) 0 else asked.ranges.len);
    @memset(ranges, 0);
    for (docs) |d| {
        const held = @field(d, @tagName(field));
        const list: []const T = switch (@TypeOf(held)) {
            T => &.{held},
            ?T => if (held) |v| &.{v} else &.{},
            else => held,
        };
        with += @intFromBool(list.len > 0);
        for (list, 0..) |v, i| {
            const met = for (list[0..i]) |u| {
                if (same(T, u, v)) break true;
            } else false;
            if (met) continue;
            for (values.items) |*k| {
                if (!same(T, k.value, v)) continue;
                k.documents += 1;
                break;
            } else try values.append(arena, .{ .value = v, .documents = 1 });
        }
        if (T != []const u8 and T != bool) for (asked.ranges, ranges) |r, *n| {
            n.* += @intFromBool(for (list) |v| {
                if (v == v and (r.min == null or v >= r.min.?) and (r.max == null or v <= r.max.?)) break true;
            } else false);
        };
    }
    std.mem.sort(Valued, values.items, {}, struct {
        fn lessThan(_: void, a: Valued, b: Valued) bool {
            if (a.documents != b.documents) return a.documents > b.documents;
            return before(T, a.value, b.value);
        }
    }.lessThan);
    try expect.equal(with, got.documents);
    try expect.equalSlices(u64, ranges, got.ranges);
    if (asked.top.raw() == 0) {
        try expect.equal(@as(u64, 0), got.distinct);
        return expect.equal(@as(usize, 0), got.values.len);
    }
    try expect.equal(@as(u64, values.items.len), got.distinct);
    try expect.equal(@min(values.items.len, asked.top.raw()), got.values.len);
    for (values.items[0..got.values.len], got.values) |want, v| {
        errdefer std.debug.print("{t}: {any}, not {any}\n", .{ field, v, want });
        try testing.expect(same(T, want.value, v.value));
        try expect.equal(want.documents, v.documents);
    }
}

fn againstDocuments(_: void, case: *shakedown.Case) anyerror!void {
    const s = case.source;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try Index.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none, .merge = .{ .segments_per_tier = 2, .max_merge_at_once = 2, .floor_bytes = 1 } });
    defer w.deinit(io);
    var model: Model = .empty;
    for (0..gen.intRange(s, usize, 0, 4)) |_| {
        for (0..gen.intRange(s, usize, 1, 60)) |_| {
            const e = try entryOf(arena, s, gen.intRange(s, u64, 0, 150));
            try w.update(io, e);
            try model.put(arena, e.seq, e);
        }
        const seq = model.keys()[gen.intRange(s, usize, 0, model.count() - 1)];
        try w.delete(.fromRaw(seq));
        _ = model.swapRemove(seq);
        _ = try w.commit(io);
        if (gen.boolean(s)) _ = try w.mergeStep(io);
    }
    const r = try w.reader();
    defer r.deinit();
    for (0..4) |_| {
        const top: @FieldType(Index.Facet(bool), "top") = try .init(gen.intRange(s, u32, 0, 9));
        const asked: Index.FacetOptions = .{
            .level = .{ .top = top },
            .host = .{ .top = .literal(2) },
            .tags = .{ .top = top },
            .marks = .{ .top = top, .ranges = &.{ .{ .min = -1, .max = 1 }, .{ .max = -3 }, .{ .min = 0 }, .{}, .{ .min = 3, .max = -3 } } },
            .price = .{ .top = .literal(5), .ranges = &.{ .{ .min = 0.0, .max = -0.0 }, .{ .min = -2 }, .{}, .{ .max = std.math.nan(f64) } } },
            .open = if (gen.boolean(s)) .{ .top = .literal(2) } else null,
        };
        const word: ?[]const u8 = if (gen.boolean(s)) nameOf(s) else null;
        var b: Index.Query.Builder = .init(testing.allocator);
        defer b.deinit();
        var q = try b.build(if (word) |text| try b.term(.level, text) else b.all());
        defer q.deinit();
        var docs: std.ArrayList(Entry) = .empty;
        for (model.values()) |e| if (word == null or std.mem.eql(u8, e.level, word.?)) try docs.append(arena, e);
        var found = try r.facets(io, &q, asked);
        defer found.deinit();
        try expect.equal(@as(u64, docs.items.len), found.matched);
        inline for (.{ .level, .host, .tags, .marks, .price }) |field| {
            try expectCounts(field, arena, docs.items, @field(asked, @tagName(field)).?, @field(found.by, @tagName(field)).?);
        }
        if (asked.open) |open| try expectCounts(.open, arena, docs.items, open, found.by.open.?) else try testing.expect(found.by.open == null);
    }
}

test "a query's documents are counted by value and by range as the documents hold them" {
    try shakedown.check(testing.allocator, {}, againstDocuments, .{ .seed = 0x6661_6365, .cases = 100 });
}

test "counts outlive their reader, and are given back where memory runs out" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try Index.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none });
    defer w.deinit(io);
    for (0..2) |segment| {
        for (0..20) |i| try w.add(io, .{ .seq = segment * 20 + i, .level = names[i % names.len], .marks = &.{@intCast(i % 3)} });
        try w.refresh(io);
    }
    var b: Index.Query.Builder = .init(testing.allocator);
    defer b.deinit();
    var q = try b.build(b.all());
    defer q.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn one(gpa: std.mem.Allocator, writer: *const Index.Writer, query: *const Index.Query) !void {
            const r = try writer.reader();
            var found = found: {
                defer r.deinit();
                r.gpa = gpa;
                defer r.gpa = writer.gpa;
                break :found try r.facets(io, query, .{ .level = .{ .top = .literal(3) }, .marks = .{ .top = .literal(1), .ranges = &.{.{ .min = 1 }} } });
            };
            defer found.deinit();
            const level = found.by.level.?;
            try expect.equal(@as(u64, 40), found.matched);
            try expect.equal(@as(u64, names.len), level.distinct);
            try testing.expectEqualStrings("", level.values[0].value);
            try expect.equal(@as(u64, 6), level.values[0].documents);
            try expect.equal(@as(i64, 0), found.by.marks.?.values[0].value);
            try expect.equal(@as(u64, 26), found.by.marks.?.ranges[0]);
        }
    }.one, .{ w, &q });
}
