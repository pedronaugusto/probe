//! Hits in the order of several keys, texts among them, and scores adjusted
//! by a field, through a program's own index: documents over segments merged,
//! updated and deleted, against the documents sorted as they are; the pages
//! joined are the whole list; and each curve against its value worked out by
//! hand.
const std = @import("std");
const shakedown = @import("shakedown");
const probe = @import("probe.zig");
const query = @import("query.zig");
const Schema = @import("Schema.zig");

const testing = std.testing;
const expect = shakedown.expect;
const gen = shakedown.gen;
const io = testing.io;

const File = struct {
    seq: u64,
    path: []const u8,
    owner: ?[]const u8 = null,
    tags: []const []const u8 = &.{},
    size: u64 = 0,
    changed: i64 = 0,
    rating: f64 = 0,
    pinned: ?bool = null,
    body: []const u8 = "word",

    pub const probe = .{ .id = .seq, .fields = .{
        .path = .{ .keyword = .{ .column = true } },
        .owner = .{ .keyword = .{ .column = true } },
        .tags = .{ .keyword = .{ .column = true } },
        .size = .{ .numeric = .{} },
        .changed = .{ .numeric = .{} },
        .rating = .{ .numeric = .{} },
        .pinned = .{ .numeric = .{} },
        .body = .{ .text = .{} },
    } };
};

const Index = probe.Index(File);

const names = [_][]const u8{ "", "a", "ab", "b", "ba", "z", "\u{e9}", "\xff" };

fn nameOf(s: *shakedown.Source) []const u8 {
    return names[gen.intRange(s, usize, 0, names.len - 1)];
}

fn fileOf(arena: std.mem.Allocator, s: *shakedown.Source, seq: u64) !File {
    const tags = try arena.alloc([]const u8, gen.intRange(s, usize, 0, 3));
    for (tags) |*t| t.* = nameOf(s);
    return .{
        .seq = seq,
        .path = nameOf(s),
        .owner = if (gen.boolean(s)) nameOf(s) else null,
        .tags = tags,
        .size = gen.intRange(s, u64, 0, 4),
    };
}

const Model = std.array_hash_map.Auto(u64, File);

/// What a document stands by, or null for no value.
fn standsBy(comptime field: Index.Field, file: File, descending: bool) ?if (field == .size) u64 else []const u8 {
    return switch (field) {
        .size => file.size,
        .path => file.path,
        .owner => file.owner,
        .tags => best: {
            if (file.tags.len == 0) break :best null;
            var best = file.tags[0];
            for (file.tags[1..]) |t| if ((std.mem.order(u8, t, best) == .gt) == descending) {
                best = t;
            };
            break :best best;
        },
        else => comptime unreachable,
    };
}

fn compare(comptime field: Index.Field, a: File, b: File, descending: bool) std.math.Order {
    const x = standsBy(field, a, descending) orelse return if (standsBy(field, b, descending) == null) .eq else .gt;
    const y = standsBy(field, b, descending) orelse return .lt;
    const order = if (field == .size) std.math.order(x, y) else std.mem.order(u8, x, y);
    return if (descending) order.invert() else order;
}

/// Whether `a` may stand before `b` by `sort`.
fn inOrder(sort: []const Index.Sort, a: File, b: File) bool {
    for (sort) |key| {
        const down = key.field.order == .descending;
        const order = switch (key.field.by) {
            inline .size, .path, .owner, .tags => |field| compare(field, a, b, down),
            else => unreachable, // unreachable: a sort here is by one of these
        };
        if (order != .eq) return order == .lt;
    }
    return true;
}

fn sortsAsHeld(_: void, case: *shakedown.Case) anyerror!void {
    const s = case.source;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try Index.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none, .merge = .{ .segments_per_tier = 2, .max_merge_at_once = 2, .floor_bytes = 1 } });
    defer w.deinit(io);
    var model: Model = .empty;
    for (0..gen.intRange(s, usize, 1, 5)) |_| {
        for (0..gen.intRange(s, usize, 1, 40)) |_| {
            const file = try fileOf(arena, s, gen.intRange(s, u64, 0, 150));
            try w.update(io, file);
            try model.put(arena, file.seq, file);
        }
        _ = try w.commit(io);
        if (gen.boolean(s)) _ = try w.mergeStep(io);
    }
    const r = try Index.openReader(testing.allocator, io, tmp.dir, .{});
    defer r.deinit();
    var q = try Index.Query.parse(testing.allocator, "*", .{});
    defer q.deinit();
    for (0..6) |_| {
        var keys: [3]Index.Sort = undefined;
        const sort = keys[0..gen.intRange(s, usize, 1, keys.len)];
        const by = [_]Index.Field{ .size, .path, .owner, .tags };
        for (sort) |*k| k.* = .{ .field = .{ .by = by[gen.intRange(s, usize, 0, by.len - 1)], .order = if (gen.boolean(s)) .descending else .ascending } };
        var whole = try r.search(io, &q, .{ .top = .literal(1000), .sort = sort });
        defer whole.deinit();
        try expect.equal(model.count(), whole.hits.len);
        for (whole.hits[1..], whole.hits[0 .. whole.hits.len - 1]) |after, before| {
            try testing.expect(inOrder(sort, model.get(before.id.raw()).?, model.get(after.id.raw()).?));
        }
        try expectPages(r, &q, sort, whole.hits);
    }
}

/// Pages of seven, one after the other, are `whole`.
fn expectPages(r: *const Index.Reader, q: *const Index.Query, sort: []const Index.Sort, whole: []const Index.Hit) !void {
    var after: ?Index.Cursor = null;
    var at: usize = 0;
    while (true) {
        var page = try r.search(io, q, .{ .top = .literal(7), .sort = sort, .after = after });
        defer page.deinit();
        for (page.hits, whole[at..][0..page.hits.len]) |got, want| try expect.equal(want.id.raw(), got.id.raw());
        at += page.hits.len;
        after = page.next orelse break;
    }
    try expect.equal(whole.len, at);
}

test "hits sorted by texts and numbers stand as their documents' values do, and their pages are the whole list" {
    try shakedown.check(testing.allocator, {}, sortsAsHeld, .{ .seed = 0x736f_7274, .cases = 120 });
}

/// Three documents over two segments, for a query that scores two of them
/// alike.
fn small(gpa: std.mem.Allocator, dir: std.Io.Dir) !*Index.Writer {
    const w = try Index.openWriter(gpa, io, dir, .{ .durability = .none });
    errdefer w.deinit(io);
    try w.add(io, .{ .seq = 1, .path = "m", .body = "word", .size = 3, .changed = -5, .rating = 0.25, .pinned = true });
    try w.add(io, .{ .seq = 2, .path = "c", .body = "word word", .size = 1, .changed = 10, .rating = 7 });
    _ = try w.commit(io);
    try w.add(io, .{ .seq = 3, .path = "d", .body = "word", .size = 0, .changed = 0, .rating = std.math.nan(f64), .pinned = false });
    _ = try w.commit(io);
    return w;
}

fn expectOrder(r: *const Index.Reader, q: *const Index.Query, sort: []const Index.Sort, want: []const u64) !void {
    var hits = try r.search(io, q, .{ .sort = sort });
    defer hits.deinit();
    try expect.equal(want.len, hits.hits.len);
    for (want, hits.hits) |seq, h| try expect.equal(seq, h.id.raw());
}

test "a score, then a text between those it leaves equal, across segments" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try small(testing.allocator, tmp.dir);
    defer w.deinit(io);
    const r = try w.reader();
    defer r.deinit();
    var q = try Index.Query.parse(testing.allocator, "word", .{});
    defer q.deinit();
    // Twice the word in two words weighs less by length than it gains:
    // 2 / (2 + 1.2 (0.25 + 0.75 * 2 / (4/3))) is above
    // 1 / (1 + 1.2 (0.25 + 0.75 * 1 / (4/3))).
    try expectOrder(r, &q, &.{.score}, &.{ 2, 1, 3 });
    try expectOrder(r, &q, &.{ .score, .{ .field = .{ .by = .path } } }, &.{ 2, 3, 1 });
    try expectOrder(r, &q, &.{.{ .field = .{ .by = .path } }}, &.{ 2, 3, 1 });
    try expectOrder(r, &q, &.{.{ .field = .{ .by = .path, .order = .descending } }}, &.{ 1, 3, 2 });
    try expectOrder(r, &q, &.{ .{ .field = .{ .by = .owner } }, .{ .field = .{ .by = .size } } }, &.{ 3, 2, 1 });
    // No key at all is the score.
    try expectOrder(r, &q, &.{}, &.{ 2, 1, 3 });
}

test "a cursor whose document its segment has not is stale" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try small(testing.allocator, tmp.dir);
    defer w.deinit(io);
    const r = try w.reader();
    defer r.deinit();
    var q = try Index.Query.parse(testing.allocator, "word", .{});
    defer q.deinit();
    var page = try r.search(io, &q, .{ .top = .literal(1) });
    defer page.deinit();
    var after = page.next.?;
    after.last.doc = 2;
    try expect.failure(error.StaleHit, r.search(io, &q, .{ .after = after, .sort = &.{.{ .field = .{ .by = .path } }} }));
    after = page.next.?;
    after.last.segment = 1;
    try expect.failure(error.StaleHit, r.search(io, &q, .{ .after = after }));
}

fn sortsOrFails(gpa: std.mem.Allocator, dir: std.Io.Dir) !void {
    const r = try Index.openReader(gpa, io, dir, .{});
    defer r.deinit();
    var q = try Index.Query.parse(gpa, "word", .{});
    defer q.deinit();
    const sort: []const Index.Sort = &.{ .{ .field = .{ .by = .path } }, .score };
    var page = try r.search(io, &q, .{ .top = .literal(1), .sort = sort });
    defer page.deinit();
    var rest = try r.search(io, &q, .{ .top = .literal(2), .sort = sort, .after = page.next });
    defer rest.deinit();
    try expect.equal(@as(u64, 3), rest.hits[0].id.raw());
}

test "a sorted search that runs out of memory leaves nothing behind" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try small(testing.allocator, tmp.dir);
    w.deinit(io);
    try testing.checkAllAllocationFailures(testing.allocator, sortsOrFails, .{tmp.dir});
}

const Builder = Index.Query.Builder;

/// The scores, by `seq`, of every document adjusted by `field`.
fn expectScores(r: *const Index.Reader, comptime field: Index.Field, curve: Builder.Curve(field), weight: f32, want: [3]f32) !void {
    var b: Builder = .init(testing.allocator);
    defer b.deinit();
    var q = try b.build(try b.adjust(b.all(), field, curve, weight));
    defer q.deinit();
    var hits = try r.search(io, &q, .{});
    defer hits.deinit();
    try expect.equal(want.len, hits.hits.len);
    for (hits.hits) |h| try expect.equal(want[@intCast(h.id.raw() - 1)], h.score);
}

test "a score is adjusted by a field's value, and stays where there is none" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try small(testing.allocator, tmp.dir);
    defer w.deinit(io);
    const r = try w.reader();
    defer r.deinit();
    // Every document scores 1 before. 3 / (3 + 1), 1 / (1 + 1) and 0.
    try expectScores(r, .size, .{ .saturation = 1 }, 2, .{ 2.5, 2, 1 });
    // 5 / (5 + distance) from 5: 10, 5 and 5 away.
    try expectScores(r, .changed, .{ .nearness = .{ .origin = 5, .scale = 5 } }, 1, .{ 1 + 1.0 / 3.0, 1.5, 1.5 });
    // Held to 1, and a NaN adds nothing.
    try expectScores(r, .rating, .value, 4, .{ 2, 5, 1 });
    // No value in the second, false in the third.
    try expectScores(r, .pinned, .value, 0.5, .{ 1.5, 1, 1 });
    var b: Builder = .init(testing.allocator);
    defer b.deinit();
    try expect.failure(error.Invalid, b.build(try b.adjust(b.all(), .size, .{ .saturation = 0 }, 1)));
    try expect.failure(error.Invalid, b.build(try b.adjust(b.all(), .rating, .{ .nearness = .{ .origin = std.math.nan(f64), .scale = 1 } }, 1)));
    try expect.failure(error.Invalid, b.build(try b.adjust(b.all(), .size, .value, -1)));
}

test "each curve is from 0 to 1 at the ends of what a field holds" {
    const Curve = query.adjust.Curve;
    const inf = std.math.inf(f64);
    const steep: Curve = .{ .saturation = 1e-300 };
    const flat: Curve = .{ .saturation = 1e300 };
    const near: Curve = .{ .nearness = .{ .origin = Schema.columnValue(@as(f64, 0)), .scale = 1e-300 } };
    for ([_]f64{ -inf, -1, -0.0, 0, 5e-324, 1, 1.7e308, inf, std.math.nan(f64) }) |x| {
        for ([_]Curve{ .value, steep, flat, near }) |c| {
            const gain = c.gain(.float, Schema.columnValue(x));
            try testing.expect(gain >= 0 and gain <= 1);
        }
    }
    try expect.equal(@as(f64, 1), steep.gain(.float, Schema.columnValue(inf)));
    try expect.equal(@as(f64, 0), near.gain(.float, Schema.columnValue(-inf)));
    try expect.equal(@as(f64, 0.5), flat.gain(.float, Schema.columnValue(@as(f64, 1e300))));
    // Integers past what an `f64` tells apart are a distance of 1 apart.
    const now: i64 = std.math.maxInt(i64);
    const one: Curve = .{ .nearness = .{ .origin = Schema.columnValue(now), .scale = 1 } };
    try expect.equal(@as(f64, 0.5), one.gain(.signed, Schema.columnValue(now - 1)));
    // And the ends of an `i64` are a finite distance apart.
    try testing.expect(one.gain(.signed, Schema.columnValue(@as(i64, std.math.minInt(i64)))) > 0);
}
