//! A field's terms and their documents, and keywords by range and by set,
//! through a program's own index: random documents over segments merged,
//! updated and deleted, held to the documents as they are.
const std = @import("std");
const shakedown = @import("shakedown");
const probe = @import("probe.zig");

const testing = std.testing;
const expect = shakedown.expect;
const gen = shakedown.gen;
const io = testing.io;

const Note = struct {
    seq: u64,
    body: []const u8 = "",
    tags: []const []const u8 = &.{},
    host: ?[]const u8 = null,

    pub const probe = .{
        .id = .seq,
        .fields = .{
            .body = .{ .text = .{} },
            .tags = .{ .keyword = .{ .column = true } },
            // Without a column: a range is made of its terms.
            .host = .{ .keyword = .{} },
        },
    };
};

const Index = probe.Index(Note);
const Counted = Index.Terms.Counted;
const Model = std.array_hash_map.Auto(u64, Note);

const names = [_][]const u8{ "", "a", "ab", "abc", "b", "red", "redder", "\xff" };
const words = [_][]const u8{ "Red", "redder", "reed", "blue", "bluer", "a" };

fn nameOf(s: *shakedown.Source) []const u8 {
    return names[gen.intRange(s, usize, 0, names.len - 1)];
}

fn noteOf(arena: std.mem.Allocator, s: *shakedown.Source, seq: u64) !Note {
    const tags = try arena.alloc([]const u8, gen.intRange(s, usize, 0, 4));
    for (tags) |*t| t.* = nameOf(s);
    var body: std.ArrayList(u8) = .empty;
    for (0..gen.intRange(s, usize, 0, 5)) |_| {
        try body.appendSlice(arena, words[gen.intRange(s, usize, 0, words.len - 1)]);
        try body.append(arena, ' ');
    }
    return .{ .seq = seq, .body = body.items, .tags = tags, .host = if (gen.boolean(s)) nameOf(s) else null };
}

/// The terms of `field` in `note`, as the index holds them.
fn termsOf(comptime field: Index.Field, arena: std.mem.Allocator, note: Note) ![]const []const u8 {
    return switch (field) {
        .body => words: {
            var out: std.ArrayList([]const u8) = .empty;
            var each = std.mem.tokenizeScalar(u8, note.body, ' ');
            while (each.next()) |w| try out.append(arena, try std.ascii.allocLowerString(arena, w));
            break :words out.items;
        },
        .tags => note.tags,
        .host => if (note.host) |h| try arena.dupe([]const u8, &.{h}) else &.{},
        .seq => comptime unreachable, // unreachable: no test asks for the id's terms
    };
}

fn holds(list: []const []const u8, term: []const u8) bool {
    return for (list) |t| {
        if (std.mem.eql(u8, t, term)) break true;
    } else false;
}

fn expectTerms(comptime field: Index.Field, arena: std.mem.Allocator, r: *const Index.Reader, docs: []const Note, options: Index.TermOptions) !void {
    var counts: std.array_hash_map.String(u64) = .empty;
    for (docs) |note| {
        const list = try termsOf(field, arena, note);
        for (list, 0..) |t, i| {
            if (!std.mem.startsWith(u8, t, options.prefix) or holds(list[0..i], t)) continue;
            if (options.order == .after and !std.mem.lessThan(u8, options.order.after, t)) continue;
            const slot = try counts.getOrPutValue(arena, t, 0);
            slot.value_ptr.* += 1;
        }
    }
    var want: std.ArrayList(Counted) = .empty;
    for (counts.keys(), counts.values()) |t, n| try want.append(arena, .{ .term = t, .documents = n });
    std.mem.sort(Counted, want.items, options.order == .documents, struct {
        fn lessThan(by_documents: bool, a: Counted, b: Counted) bool {
            if (by_documents and a.documents != b.documents) return a.documents > b.documents;
            return std.mem.lessThan(u8, a.term, b.term);
        }
    }.lessThan);
    var got = try r.terms(io, field, options);
    defer got.deinit();
    try expect.equal(@min(want.items.len, options.top.raw()), got.items.len);
    for (want.items[0..got.items.len], got.items) |w, g| {
        errdefer std.debug.print("{t} by {t}: \"{s}\" in {d}, not \"{s}\" in {d}\n", .{ field, options.order, g.term, g.documents, w.term, w.documents });
        try testing.expectEqualStrings(w.term, g.term);
        try expect.equal(w.documents, g.documents);
    }
}

/// Whether one of `list` lies between the two.
fn anyBetween(list: []const []const u8, min: ?[]const u8, max: ?[]const u8) bool {
    return for (list) |t| {
        if (min) |m| if (std.mem.lessThan(u8, t, m)) continue;
        if (max) |m| if (std.mem.lessThan(u8, m, t)) continue;
        break true;
    } else false;
}

fn expectCount(r: *const Index.Reader, b: *Index.Query.Builder, clause: Index.Query.Clause, want: u64) !void {
    var q = try b.build(clause);
    defer q.deinit();
    try expect.equal(want, try r.count(io, &q));
}

fn expectClauses(comptime field: Index.Field, arena: std.mem.Allocator, s: *shakedown.Source, r: *const Index.Reader, docs: []const Note) !void {
    const min: ?[]const u8 = if (gen.intRange(s, u8, 0, 3) == 0) null else nameOf(s);
    const max: ?[]const u8 = if (gen.intRange(s, u8, 0, 3) == 0) null else nameOf(s);
    const set = try arena.alloc([]const u8, gen.intRange(s, usize, 0, 4));
    for (set) |*t| t.* = nameOf(s);
    var between: u64 = 0;
    var any: u64 = 0;
    for (docs) |note| {
        const list = try termsOf(field, arena, note);
        between += @intFromBool(anyBetween(list, min, max));
        any += @intFromBool(for (list) |t| {
            if (holds(set, t)) break true;
        } else false);
    }
    var b: Index.Query.Builder = .init(testing.allocator);
    defer b.deinit();
    try expectCount(r, &b, try b.between(field, min, max), between);
    try expectCount(r, &b, try b.oneOf(field, set), any);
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
        for (0..gen.intRange(s, usize, 1, 40)) |_| {
            const note = try noteOf(arena, s, gen.intRange(s, u64, 0, 100));
            try w.update(io, note);
            try model.put(arena, note.seq, note);
        }
        const seq = model.keys()[gen.intRange(s, usize, 0, model.count() - 1)];
        try w.delete(.fromRaw(seq));
        _ = model.swapRemove(seq);
        _ = try w.commit(io);
        if (gen.boolean(s)) _ = try w.mergeStep(io);
    }
    const r = try w.reader();
    defer r.deinit();
    const docs = model.values();
    for (0..6) |_| {
        const top: @FieldType(Index.TermOptions, "top") = try .init(gen.intRange(s, u32, 1, 9));
        const order: Index.TermOptions.Order = switch (gen.intRange(s, u8, 0, 2)) {
            0 => .term,
            1 => .{ .after = nameOf(s) },
            else => .documents,
        };
        try expectTerms(.body, arena, r, docs, .{ .prefix = ([_][]const u8{ "", "r", "red", "b", "z" })[gen.intRange(s, usize, 0, 4)], .top = top, .order = order });
        const prefix = nameOf(s);
        try expectTerms(.tags, arena, r, docs, .{ .prefix = prefix, .top = top, .order = order });
        try expectTerms(.host, arena, r, docs, .{ .prefix = prefix, .top = top, .order = order });
        try expectClauses(.tags, arena, s, r, docs);
        try expectClauses(.host, arena, s, r, docs);
    }
}

test "a field's terms, and keywords by range and by set, are the documents'" {
    try shakedown.check(testing.allocator, {}, againstDocuments, .{ .seed = 0x7465_726d, .cases = 100 });
}

test "a prefix is folded as the field's terms are, and is one word" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try Index.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none });
    defer w.deinit(io);
    try w.add(io, .{ .seq = 1, .body = "Redder reeds" });
    try w.refresh(io);
    const r = try w.reader();
    defer r.deinit();
    var t = try r.terms(io, .body, .{ .prefix = "RED" });
    defer t.deinit();
    try expect.equal(@as(usize, 1), t.items.len);
    try testing.expectEqualStrings("redder", t.items[0].term);
    try expect.failure(error.Invalid, r.terms(io, .body, .{ .prefix = "red reed" }));
}

test "a range of a keyword without a column takes no more terms than the limit" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try Index.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none, .limits = .{ .expansions = 2 } });
    defer w.deinit(io);
    try w.add(io, .{ .seq = 1, .host = "a", .tags = &.{ "a", "b", "c" } });
    try w.add(io, .{ .seq = 2, .host = "b" });
    try w.add(io, .{ .seq = 3, .host = "c" });
    try w.refresh(io);
    const r = try w.reader();
    defer r.deinit();
    var b: Index.Query.Builder = .init(testing.allocator);
    defer b.deinit();
    try expectCount(r, &b, try b.between(.host, "a", "b"), 2);
    try expectCount(r, &b, try b.between(.tags, null, null), 1);
    var q = try b.build(try b.between(.host, null, null));
    defer q.deinit();
    try expect.failure(error.TooManyTerms, r.count(io, &q));
}
