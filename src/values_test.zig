//! Fields that may have no value or several, through a program's own index:
//! documents of random values over segments merged, updated and deleted,
//! against the documents held as they are. A range or a word matches a
//! document any of whose values it does, `field:*` those that have one, a
//! phrase stays within one text, a sort takes the least or
//! the greatest and puts a document with none last, and what is stored comes
//! back as it was given. The limits count every value, and a document that
//! runs out of memory leaves nothing behind.
const std = @import("std");
const shakedown = @import("shakedown");
const probe = @import("probe.zig");

const testing = std.testing;
const expect = shakedown.expect;
const gen = shakedown.gen;
const io = testing.io;

const Paper = struct {
    seq: u64,
    /// Texts, a keyword each.
    labels: []const []const u8 = &.{},
    marks: []const i64 = &.{},
    grade: ?f64 = null,
    /// Texts whose words are searched, with their places.
    notes: []const []const u8 = &.{},
    author: ?[]const u8 = null,
    read: ?bool = null,
    sizes: []const u64 = &.{},

    pub const probe = .{ .id = .seq, .fields = .{
        .labels = .{ .keyword = .{ .stored = true } },
        .marks = .{ .numeric = .{ .stored = true } },
        .grade = .{ .numeric = .{ .stored = true } },
        .notes = .{ .text = .{ .positions = true, .offsets = true, .stored = true } },
        .author = .{ .keyword = .{} },
        .read = .{ .stored = .{} },
        .sizes = .{ .stored = .{} },
    } };
};

const Index = probe.Index(Paper);

const labels = [_][]const u8{ "red", "green", "blue", "" };
const words = [_][]const u8{ "alpha", "beta", "gamma" };

fn listOf(comptime T: type, arena: std.mem.Allocator, s: *shakedown.Source, comptime of: fn (std.mem.Allocator, *shakedown.Source) anyerror!T) ![]const T {
    const out = try arena.alloc(T, if (gen.boolean(s)) 0 else gen.intRange(s, usize, 1, 4));
    for (out) |*o| o.* = try of(arena, s);
    return out;
}

fn labelOf(_: std.mem.Allocator, s: *shakedown.Source) anyerror![]const u8 {
    return labels[gen.intRange(s, usize, 0, labels.len - 1)];
}

fn markOf(_: std.mem.Allocator, s: *shakedown.Source) anyerror!i64 {
    return gen.intRange(s, i64, -20, 20);
}

fn sizeOf(_: std.mem.Allocator, s: *shakedown.Source) anyerror!u64 {
    return gen.int(s, u64);
}

/// A few words, one space between.
fn noteOf(arena: std.mem.Allocator, s: *shakedown.Source) anyerror![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..gen.intRange(s, usize, 0, 3)) |i| {
        if (i > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, words[gen.intRange(s, usize, 0, words.len - 1)]);
    }
    return out.items;
}

fn paperOf(arena: std.mem.Allocator, s: *shakedown.Source, seq: u64) !Paper {
    return .{
        .seq = seq,
        .labels = try listOf([]const u8, arena, s, labelOf),
        .marks = try listOf(i64, arena, s, markOf),
        .grade = if (gen.boolean(s)) @as(f64, @floatFromInt(gen.intRange(s, i64, -8, 8))) / 4 else null,
        .notes = try listOf([]const u8, arena, s, noteOf),
        .author = if (gen.boolean(s)) try labelOf(arena, s) else null,
        .read = if (gen.boolean(s)) gen.boolean(s) else null,
        .sizes = try listOf(u64, arena, s, sizeOf),
    };
}

fn holds(list: []const []const u8, text: []const u8) bool {
    for (list) |one| if (std.mem.eql(u8, one, text)) return true;
    return false;
}

/// Whether `a b` stand side by side in one of `notes`.
fn pairs(notes: []const []const u8, a: []const u8, b: []const u8) bool {
    for (notes) |note| {
        var it = std.mem.tokenizeScalar(u8, note, ' ');
        var before: ?[]const u8 = null;
        while (it.next()) |word| {
            if (before) |w| if (std.mem.eql(u8, w, a) and std.mem.eql(u8, word, b)) return true;
            before = word;
        }
    }
    return false;
}

const Ask = union(enum) {
    label: []const u8,
    marks: struct { min: i64, max: i64 },
    grade: struct { min: f64, max: f64 },
    phrase: [2][]const u8,
    has: enum { labels, marks, grade, notes, author },

    fn of(s: *shakedown.Source) Ask {
        return switch (gen.intRange(s, u8, 0, 5)) {
            0 => .{ .label = labels[gen.intRange(s, usize, 0, labels.len - 2)] },
            1 => .{ .marks = .{ .min = gen.intRange(s, i64, -22, 5), .max = gen.intRange(s, i64, -5, 22) } },
            2 => .{ .grade = .{ .min = @floatFromInt(gen.intRange(s, i64, -3, 0)), .max = @floatFromInt(gen.intRange(s, i64, 0, 3)) } },
            3 => .{ .phrase = .{ words[gen.intRange(s, usize, 0, words.len - 1)], words[gen.intRange(s, usize, 0, words.len - 1)] } },
            else => .{ .has = gen.enumValue(s, @FieldType(Ask, "has")) },
        };
    }

    fn matches(a: Ask, p: Paper) bool {
        return switch (a) {
            .label => |text| holds(p.labels, text),
            .marks => |r| for (p.marks) |m| {
                if (m >= r.min and m <= r.max) break true;
            } else false,
            .grade => |r| if (p.grade) |g| g >= r.min and g <= r.max else false,
            .phrase => |two| pairs(p.notes, two[0], two[1]),
            .has => |field| switch (field) {
                .labels => p.labels.len > 0,
                .marks => p.marks.len > 0,
                .grade => p.grade != null,
                .notes => p.notes.len > 0,
                .author => p.author != null,
            },
        };
    }

    fn query(a: Ask) !Index.Query {
        var buffer: [128]u8 = undefined;
        const text = switch (a) {
            .label => |t| try std.mem.print(&buffer, "labels:{s}", .{t}),
            .marks => |r| try std.mem.print(&buffer, "marks:[{d} TO {d}]", .{ r.min, r.max }),
            .grade => |r| try std.mem.print(&buffer, "grade:[{d} TO {d}]", .{ r.min, r.max }),
            .phrase => |two| try std.mem.print(&buffer, "notes:\"{s} {s}\"", .{ two[0], two[1] }),
            .has => |field| try std.mem.print(&buffer, "{t}:*", .{field}),
        };
        return Index.Query.parse(testing.allocator, text, .{});
    }
};

/// The live documents, by id.
const Model = std.array_hash_map.Auto(u64, Paper);

fn expectAsk(r: *Index.Reader, model: Model, ask: Ask) !void {
    var q = try ask.query();
    defer q.deinit();
    var hits = try r.search(io, &q, .{ .top = .literal(1000) });
    defer hits.deinit();
    var want: usize = 0;
    for (model.values()) |p| want += @intFromBool(ask.matches(p));
    try expect.equal(want, hits.hits.len);
    for (hits.hits) |h| try testing.expect(ask.matches(model.get(h.id.raw()).?));
    try expect.equal(@as(u64, want), try r.count(io, &q));
}

fn expectSame(want: Paper, got: Index.Stored) !void {
    try expect.equal(want.labels.len, got.labels.len);
    for (want.labels, got.labels) |a, b| try testing.expectEqualStrings(a, b);
    try expect.equalSlices(i64, want.marks, got.marks);
    try expect.equal(want.grade, got.grade);
    try expect.equal(want.notes.len, got.notes.len);
    for (want.notes, got.notes) |a, b| try testing.expectEqualStrings(a, b);
    try expect.equal(want.read, got.read);
    try expect.equalSlices(u64, want.sizes, got.sizes);
}

/// Every document, sorted by its marks: by the least rising or the greatest
/// falling, those with none last.
fn expectSorted(r: *Index.Reader, model: Model, descending: bool, arena: std.mem.Allocator) !void {
    var q = try Index.Query.parse(testing.allocator, "*", .{});
    defer q.deinit();
    var hits = try r.search(io, &q, .{ .top = .literal(1000), .sort = &.{.{ .field = .{ .by = .marks, .order = if (descending) .descending else .ascending } }} });
    defer hits.deinit();
    try expect.equal(model.count(), hits.hits.len);
    var before: ?i64 = null;
    var none = false;
    for (hits.hits) |h| {
        const p = model.get(h.id.raw()).?;
        try expectSame(p, try r.stored(io, h, arena));
        if (p.marks.len == 0) {
            none = true;
            continue;
        }
        try testing.expect(!none);
        const key = if (descending) std.mem.max(i64, p.marks) else std.mem.min(i64, p.marks);
        if (before) |b| try testing.expect(if (descending) key <= b else key >= b);
        before = key;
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
    for (0..gen.intRange(s, usize, 1, 4)) |_| {
        for (0..gen.intRange(s, usize, 1, 90)) |_| {
            const p = try paperOf(arena, s, gen.intRange(s, u64, 0, 200));
            try w.update(io, p);
            try model.put(arena, p.seq, p);
        }
        if (gen.boolean(s)) {
            const seq = model.keys()[gen.intRange(s, usize, 0, model.count() - 1)];
            try w.delete(.fromRaw(seq));
            _ = model.swapRemove(seq);
        }
        _ = try w.commit(io);
        if (gen.boolean(s)) _ = try w.mergeStep(io);
    }
    const r = try Index.openReader(testing.allocator, io, tmp.dir, .{});
    defer r.deinit();
    for (0..12) |_| try expectAsk(r, model, .of(s));
    for ([_]bool{ false, true }) |descending| try expectSorted(r, model, descending, arena);
}

test "fields of none or several values are searched, sorted and given back as the documents hold them" {
    try shakedown.check(testing.allocator, {}, againstDocuments, .{ .seed = 0x7661_6c73, .cases = 120 });
}

test "a query built in code asks for the documents that have a value, and a range is of one value" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try Index.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none });
    defer w.deinit(io);
    try w.add(io, .{ .seq = 1, .marks = &.{ 3, -9 } });
    try w.add(io, .{ .seq = 2, .grade = -0.0, .author = "" });
    try w.refresh(io);
    const r = try w.reader();
    defer r.deinit();
    var b: Index.Query.Builder = .init(testing.allocator);
    defer b.deinit();
    const clause = try b.@"or"(&.{
        try b.@"and"(&.{ b.has(.marks), b.range(.marks, -10, -5) }),
        // An empty text is a value, and either zero is zero.
        try b.@"and"(&.{ b.has(.author), b.range(.grade, 0, 0) }),
        b.range(.marks, -8, 2),
    });
    var q = try b.build(clause);
    defer q.deinit();
    try expect.equal(@as(u64, 2), try r.count(io, &q));
}

test "a phrase of 100 slop runs from one text into the next, and one of less does not" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try Index.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none });
    defer w.deinit(io);
    try w.add(io, .{ .seq = 1, .notes = &.{ "alpha", "beta" } });
    try w.refresh(io);
    const r = try w.reader();
    defer r.deinit();
    for ([_][]const u8{ "notes:\"alpha beta\"~99", "notes:\"alpha beta\"~100" }, [_]u64{ 0, 1 }) |text, want| {
        var q = try Index.Query.parse(testing.allocator, text, .{});
        defer q.deinit();
        try expect.equal(want, try r.count(io, &q));
    }
}

test "each value of a field of several counts in what a document holds" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // Two texts of 5 bytes, and 10 for each of three values.
    const w = try Index.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none, .limits = .{ .document_bytes = 40 } });
    defer w.deinit(io);
    try w.add(io, .{ .seq = 1, .notes = &.{ "alpha", "gamma" }, .marks = &.{1} });
    try expect.failure(error.FieldTooLong, w.add(io, .{ .seq = 2, .notes = &.{ "alpha", "gamma!" }, .marks = &.{1} }));
    try expect.failure(error.FieldTooLong, w.add(io, .{ .seq = 2, .notes = &.{ "alpha", "gamma" }, .marks = &.{ 1, 2 } }));
}

/// Adds a document as `failing` allows, then again with nothing failing: the
/// first try left nothing behind.
fn addTwice(failing: *testing.FailingAllocator, dir: std.Io.Dir) !void {
    const w = try Index.openWriter(failing.allocator(), io, dir, .{ .durability = .none });
    defer w.deinit(io);
    try w.add(io, .{ .seq = 1, .labels = &.{"red"}, .marks = &.{4}, .notes = &.{"alpha"} });
    const p: Paper = .{ .seq = 2, .labels = &.{ "red", "blue" }, .marks = &.{ 1, 2, 3 }, .grade = 0.5, .notes = &.{ "alpha beta", "gamma" }, .read = true, .sizes = &.{7} };
    w.add(io, p) catch |err| {
        try expect.equal(error.OutOfMemory, err);
        failing.fail_index = std.math.maxInt(usize);
        try w.add(io, p);
    };
    try w.refresh(io);
    const r = try w.reader();
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var q = try Index.Query.parse(testing.allocator, "marks:[1 TO 3]", .{});
    defer q.deinit();
    var hits = try r.search(io, &q, .{});
    defer hits.deinit();
    try expect.equal(@as(usize, 1), hits.hits.len);
    try expectSame(p, try r.stored(io, hits.hits[0], arena.allocator()));
    for ([_][]const u8{ "labels:red", "notes:*", "labels:*", "notes:alpha" }) |text| {
        var both = try Index.Query.parse(testing.allocator, text, .{});
        defer both.deinit();
        try expect.equal(@as(u64, 2), try r.count(io, &both));
    }
}

test "a document of several values that runs out of memory leaves nothing behind" {
    var limit: usize = 0;
    while (true) : (limit += 1) {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = limit });
        addTwice(&failing, tmp.dir) catch |err| if (err != error.OutOfMemory) return err;
        if (!failing.has_induced_failure) break;
    }
}
