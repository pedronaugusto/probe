//! The index of a document type, as a program uses it: documents added and
//! committed, a snapshot searched by a query parsed or built, hits sorted
//! and paged, totals counted to a threshold, stored fields read back typed,
//! a hit of another snapshot refused, a document that ran out of memory left
//! out whole, an index that will not open saying why and where, documents
//! named by a text, terms and stored fields as long as the limits allow, and
//! an aegis instant as a numeric field.
const std = @import("std");
const aegis = @import("aegis");
const probe = @import("probe.zig");
const IdKind = @import("ids.zig").Kind;
const segment = @import("segment.zig");

const testing = std.testing;
const expect = @import("shakedown").expect;
const io = testing.io;

const Entry = struct {
    seq: aegis.id.Id(Entry, u64),
    at: i64,
    level: []const u8,
    message: []const u8,
    note: []const u8 = "",

    pub const probe = .{
        .id = .seq,
        .fields = .{
            .at = .{ .numeric = .{ .stored = true } },
            .level = .{ .keyword = .{ .stored = true } },
            .message = .{ .text = .{ .positions = true, .analysis = .words_and_identifiers, .stored = true } },
        },
    };
};

const Index = probe.Index(Entry);

fn entry(seq: u64, at: i64, level: []const u8, message: []const u8) Entry {
    return .{ .seq = .fromRaw(seq), .at = at, .level = level, .message = message };
}

const entries = [_]Entry{
    entry(1, -20, "INFO", "segment merge started"),
    entry(2, -10, "ERR", "segment merge failed in parseSpan"),
    entry(3, 0, "ERR", "merge of the segment failed"),
    entry(4, 10, "WARN", "parse span slow"),
    entry(5, 20, "ERR", "disk full"),
};

fn filled(dir: std.Io.Dir) !*Index.Writer {
    const w = try Index.openWriter(testing.allocator, io, dir, .{ .durability = .none });
    errdefer w.deinit(io);
    for (entries) |e| try w.add(io, e);
    _ = try w.commit(io);
    return w;
}

fn parsed(text: []const u8) !Index.Query {
    return Index.Query.parse(testing.allocator, text, .{});
}

fn seqs(hits: []const Index.Hit, out: []u64) []u64 {
    for (hits, out[0..hits.len]) |h, *o| o.* = h.id.raw();
    return out[0..hits.len];
}

test "a program adds, commits, searches and reads back its documents typed" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try filled(tmp.dir);
    defer w.deinit(io);
    const r = try Index.openReader(testing.allocator, io, tmp.dir, .{});
    defer r.deinit();
    var q = try parsed("level:ERR \"segment failed\"~3");
    defer q.deinit();
    var hits = try r.search(io, &q, .{});
    defer hits.deinit();
    var buffer: [8]u64 = undefined;
    // Exact in 3, one position longer in 2.
    try expect.equalSlices(u64, &.{ 3, 2 }, seqs(hits.hits, &buffer));
    try expect.equal(probe.Total{ .value = 2, .relation = .exact }, hits.total);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const s: Index.Stored = try r.stored(io, hits.hits[0], arena.allocator());
    try testing.expectEqualStrings("ERR", s.level);
    try testing.expectEqualStrings("merge of the segment failed", s.message);
    try expect.equal(@as(i64, 0), s.at);
    // Only the stored fields: `seq` and `note` are not among them.
    try testing.expect(!@hasField(Index.Stored, "note") and !@hasField(Index.Stored, "seq"));
}

test "a commit gives its generation, and a merge step its report, null when none is due" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try Index.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none, .merge = .{ .segments_per_tier = 2, .max_merge_at_once = 2 } });
    defer w.deinit(io);
    for (entries[0..3], 1..) |e, generation| {
        try expect.equal(null, try w.mergeStep(io));
        try w.add(io, e);
        try expect.equal(@as(u64, generation), try w.commit(io));
    }
    // Three segments where the policy allows two: two of them made one.
    const report = (try w.mergeStep(io)) orelse return error.NoMerge;
    try expect.equal(@as(u64, 4), report.generation);
    try expect.equal(@as(u32, 2), report.sources);
    try expect.equal(@as(u32, 2), report.docs);
    try expect.equal(null, try w.mergeStep(io));
}

test "a hit's score is explained by its clauses, one that does not match among them" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try filled(tmp.dir);
    defer w.deinit(io);
    const r = try w.reader();
    defer r.deinit();
    var q = try parsed("level:ERR (message:merge OR message:slow)");
    defer q.deinit();
    var hits = try r.search(io, &q, .{});
    defer hits.deinit();
    var e = try r.explain(io, &q, hits.hits[0]);
    defer e.deinit();
    try expect.equal(hits.hits[0].score, e.whole.score);
    const level = e.whole.parts[0];
    const words = e.whole.parts[1];
    try expect.equal(e.whole.score, level.score + words.score);
    try expect.equal(@as(f32, 1), level.clause.term.bm25.?.frequency);
    try testing.expectEqualStrings("message", words.parts[0].clause.term.field);
    try testing.expect(words.parts[0].matches and !words.parts[1].matches);
    try expect.equal(null, words.parts[1].clause.term.bm25);
    const text = try testing.allocator.print("{f}", .{e.whole});
    defer testing.allocator.free(text);
    try expect.equal(@as(usize, 4), std.mem.count(u8, text, "\n"));
    try testing.expect(std.mem.endsWith(u8, text, "\n    no match message:slow"));
    // A document the query does not find is explained as well.
    var other = try r.explain(io, &q, (try r.find(.fromRaw(1))).?);
    defer other.deinit();
    try testing.expect(!other.whole.matches and !other.whole.parts[0].matches and other.whole.parts[1].matches);
}

test "a text finds the documents that share the words that say most about it" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try Index.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none });
    defer w.deinit(io);
    const texts = [_][]const u8{
        "the writer closes the segment",
        "the reader opens the manifest",
        "the merge of the segment and the manifest",
        "the disk is full",
        "the Segment merge failed",
        "the log is empty",
    };
    for (texts, 1..) |t, seq| try w.add(io, entry(seq, 0, "INFO", t));
    try w.refresh(io);
    const r = try w.reader();
    defer r.deinit();
    var b: Index.Query.Builder = .init(testing.allocator);
    defer b.deinit();
    // `the` is in every text, and `disk` in one alone.
    const clause = try b.like(r, io, .message, "the merge of a SEGMENT on the disk", .{});
    try expect.equal(@as(usize, 2), clause.node.@"or".len);
    var q = try b.build(clause);
    defer q.deinit();
    var hits = try r.search(io, &q, .{});
    defer hits.deinit();
    var buffer: [8]u64 = undefined;
    try expect.equalSlices(u64, &.{ 5, 3, 1 }, seqs(hits.hits, &buffer));
    // The heaviest word alone, which the text repeats.
    const one = try b.like(r, io, .message, "manifest segment manifest", .{ .terms = 1 });
    try testing.expectEqualStrings("manifest", one.node.@"or"[0].term.bytes);
    const rare = try b.like(r, io, .message, "manifest segment manifest", .{ .in_text = 2 });
    try expect.equal(@as(usize, 1), rare.node.@"or".len);
    try testing.expect((try b.like(r, io, .message, "nothing shared", .{})).node == .none);
}

test "a commit keeps the caller's bytes, and a merge leaves them as they are" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const options: Index.Options = .{ .durability = .none, .limits = .{ .note_bytes = 4 }, .merge = .{ .segments_per_tier = 2, .max_merge_at_once = 2 } };
    {
        const w = try Index.openWriter(testing.allocator, io, tmp.dir, options);
        defer w.deinit(io);
        for (entries[0..3]) |e| {
            try w.add(io, e);
            _ = try w.commit(io);
        }
        const plain = try w.reader();
        defer plain.deinit();
        try testing.expectEqualStrings("", plain.note());
        try expect.failure(error.NoteTooLong, w.setNote("12345"));
        // Bytes alone are a change to commit, and the same again are none.
        try w.setNote("\x00\xffa");
        try expect.equal(@as(u64, 4), try w.commit(io));
        try w.setNote("\x00\xffa");
        try expect.equal(@as(u64, 4), try w.commit(io));
        // Not committed yet, so no merge takes them along.
        try w.setNote("late");
        try testing.expect(try w.mergeStep(io) != null);
        const own = try w.reader();
        defer own.deinit();
        try testing.expectEqualStrings("late", own.note());
    }
    const r = try Index.openReader(testing.allocator, io, tmp.dir, .{});
    defer r.deinit();
    try expect.equal(@as(u64, 5), r.generation());
    try testing.expectEqualStrings("\x00\xffa", r.note());
    const w = try Index.openWriter(testing.allocator, io, tmp.dir, options);
    defer w.deinit(io);
    try w.setNote("");
    _ = try w.commit(io);
    const after = try r.reopen(io);
    defer after.deinit();
    try testing.expectEqualStrings("", after.note());
}

test "a query built in code finds what its text finds" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try filled(tmp.dir);
    defer w.deinit(io);
    const r = try w.reader();
    defer r.deinit();
    var b: Index.Query.Builder = .init(testing.allocator);
    defer b.deinit();
    const clause = try b.@"and"(&.{
        try b.term(.message, "parseSpan"),
        try b.not(try b.term(.level, "WARN")),
        b.range(.at, -15, null),
    });
    var built = try b.build(clause);
    defer built.deinit();
    var text = try parsed("message:parseSpan -level:WARN at:[-15 TO *]");
    defer text.deinit();
    try expect.equal(@as(u64, 1), try r.count(io, &built));
    try expect.equal(try r.count(io, &text), try r.count(io, &built));
}

test "a query built in code keeps nothing of the texts it was given" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try filled(tmp.dir);
    defer w.deinit(io);
    const r = try w.reader();
    defer r.deinit();
    const Build = enum { term, prefix, phrase };
    for (std.enums.values(Build)) |how| {
        var b: Index.Query.Builder = .init(testing.allocator);
        defer b.deinit();
        var level = "ERR".*;
        var word = "segment".*;
        const clause = try b.@"and"(&.{
            switch (how) {
                .term => try b.term(.level, &level),
                .prefix => try b.prefix(.level, &level),
                .phrase => try b.phrase(.level, &level, 0),
            },
            switch (how) {
                .term => try b.term(.message, &word),
                .prefix => try b.prefix(.message, &word),
                .phrase => try b.phrase(.message, &word, 0),
            },
        });
        var q = try b.build(clause);
        defer q.deinit();
        @memset(&level, 'x');
        @memset(&word, 'x');
        try expect.equal(@as(u64, 2), try r.count(io, &q));
    }
}

test "a text a person typed is a clause beside the program's own, read as the program says" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try filled(tmp.dir);
    defer w.deinit(io);
    const r = try w.reader();
    defer r.deinit();
    const Ask = struct { text: []const u8, options: Index.Query.ParseOptions, want: []const u64 };
    const asks = [_]Ask{
        // `ERR` alone of the rest: 2 and 3 hold two of the words, 5 none.
        .{ .text = "segment merge disk", .options = .{ .words = .{ .at_least = 2 } }, .want = &.{ 2, 3 } },
        .{ .text = "segment disk", .options = .{ .words = .any }, .want = &.{ 2, 3, 5 } },
        .{ .text = "segment disk", .options = .{}, .want = &.{} },
        .{ .text = "disk) \"full", .options = .{ .lenient = true }, .want = &.{5} },
    };
    for (asks) |ask| {
        var b: Index.Query.Builder = .init(testing.allocator);
        defer b.deinit();
        var q = try b.build(try b.@"and"(&.{ try b.term(.level, "ERR"), try b.parsed(ask.text, ask.options) }));
        defer q.deinit();
        var hits = try r.search(io, &q, .{ .sort = &.{.{ .field = .{ .by = .at } }} });
        defer hits.deinit();
        var buffer: [8]u64 = undefined;
        try expect.equalSlices(u64, ask.want, seqs(hits.hits, &buffer));
    }
    // Weighed, a keyword's score is its weight times what it was.
    var plain = try Index.Query.parse(testing.allocator, "ERR", .{ .fields = &.{.level} });
    defer plain.deinit();
    var heavy = try Index.Query.parse(testing.allocator, "ERR", .{ .fields = &.{.level}, .weights = &.{.{ .field = .level, .by = 2 }} });
    defer heavy.deinit();
    var once = try r.search(io, &plain, .{});
    defer once.deinit();
    var twice = try r.search(io, &heavy, .{});
    defer twice.deinit();
    for (once.hits, twice.hits) |a, b| try expect.equal(2 * a.score, b.score);
}

test "the documents that some of the clauses match, and the best of them" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try filled(tmp.dir);
    defer w.deinit(io);
    const r = try w.reader();
    defer r.deinit();
    var b: Index.Query.Builder = .init(testing.allocator);
    defer b.deinit();
    // Constant scores: 1, 2 and 4, from the least `at` up.
    const clauses = [_]Index.Query.Clause{
        b.range(.at, null, 0),
        try b.boost(b.range(.at, -10, 10), 2),
        try b.boost(b.range(.at, 0, null), 4),
    };
    const some = try b.atLeast(2, &clauses);
    const best = try b.best(&clauses, 0.5);
    for ([_]Index.Query.Clause{ some, best }, [_][5]f32{ .{ 0, 3, 7, 6, 0 }, .{ 1, 2.5, 5.5, 5, 4 } }) |clause, want| {
        var asked: Index.Query.Builder = .init(testing.allocator);
        defer asked.deinit();
        var q = try asked.build(try asked.@"or"(&.{ asked.none(), clause }));
        defer q.deinit();
        var hits = try r.search(io, &q, .{});
        defer hits.deinit();
        var got: [5]f32 = @splat(0);
        for (hits.hits) |h| got[@intCast(h.id.raw() - 1)] = h.score;
        try expect.equalSlices(f32, &want, &got);
    }
}

test "hits sort by a numeric field and page by cursor, the pages the whole list" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try filled(tmp.dir);
    defer w.deinit(io);
    const r = try w.reader();
    defer r.deinit();
    var q = try parsed("*:*");
    defer q.deinit();
    const sort: []const Index.Sort = &.{.{ .field = .{ .by = .at, .order = .descending } }};
    var whole = try r.search(io, &q, .{ .top = .literal(10), .sort = sort });
    defer whole.deinit();
    var buffer: [8]u64 = undefined;
    try expect.equalSlices(u64, &.{ 5, 4, 3, 2, 1 }, seqs(whole.hits, &buffer));
    var paged: std.ArrayList(u64) = .empty;
    defer paged.deinit(testing.allocator);
    var after: ?Index.Cursor = null;
    while (true) {
        var page = try r.search(io, &q, .{ .top = .literal(2), .sort = sort, .after = after });
        defer page.deinit();
        for (page.hits) |h| try paged.append(testing.allocator, h.id.raw());
        after = page.next orelse break;
    }
    try expect.equalSlices(u64, &.{ 5, 4, 3, 2, 1 }, paged.items);
    // By score, the pages are the best hits in order too.
    var words = try parsed("segment OR merge OR failed");
    defer words.deinit();
    var best = try r.search(io, &words, .{ .top = .literal(10) });
    defer best.deinit();
    paged.clearRetainingCapacity();
    after = null;
    while (true) {
        var page = try r.search(io, &words, .{ .top = .literal(1), .after = after });
        defer page.deinit();
        for (page.hits) |h| try paged.append(testing.allocator, h.id.raw());
        after = page.next orelse break;
    }
    try expect.equalSlices(u64, seqs(best.hits, &buffer), paged.items);
}

test "a total is exact up to the threshold and at least it past" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try Index.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none });
    defer w.deinit(io);
    for (0..300) |i| try w.add(io, entry(i + 1, @intCast(i), "INFO", if (i % 50 == 0) "rare common" else "common"));
    try w.refresh(io);
    const r = try w.reader();
    defer r.deinit();
    // A disjunction runs WAND: its total is counted by matching.
    var q = try parsed("rare OR common");
    defer q.deinit();
    var capped = try r.search(io, &q, .{ .top = .literal(3), .count_up_to = 100 });
    defer capped.deinit();
    try expect.equal(probe.Total{ .value = 100, .relation = .at_least }, capped.total);
    var exact = try r.search(io, &q, .{ .top = .literal(3), .count_up_to = std.math.maxInt(u64) });
    defer exact.deinit();
    try expect.equal(probe.Total{ .value = 300, .relation = .exact }, exact.total);
    try expect.equal(@as(u64, 300), try r.count(io, &q));
}

test "a hit is read only by the snapshot it came from" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try filled(tmp.dir);
    defer w.deinit(io);
    const old = try Index.openReader(testing.allocator, io, tmp.dir, .{});
    defer old.deinit();
    var q = try parsed("disk");
    defer q.deinit();
    var hits = try old.search(io, &q, .{});
    defer hits.deinit();
    try w.add(io, entry(6, 30, "INFO", "disk ok"));
    _ = try w.commit(io);
    const new = try old.reopen(io);
    defer new.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try expect.failure(error.StaleHit, new.stored(io, hits.hits[0], arena.allocator()));
    try expect.failure(error.StaleHit, new.search(io, &q, .{ .after = hits.next orelse Index.Cursor{ .segment = hits.hits[0].segment, .last = .{ .segment = 0, .doc = 0, .score = 0 } } }));
    _ = try old.stored(io, hits.hits[0], arena.allocator());
}

test "a hit or a cursor of one snapshot of a writer is stale on every other" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var q = try parsed("merge");
    defer q.deinit();
    const closed = closed: {
        const w = try filled(tmp.dir);
        defer w.deinit(io);
        try w.add(io, entry(6, 30, "INFO", "merge merge"));
        try w.refresh(io);
        const first = try w.reader();
        errdefer first.deinit();
        var page = try first.search(io, &q, .{ .top = .literal(1) });
        defer page.deinit();
        const after = page.next.?;
        // A refresh moves the scores the page was cut by.
        try w.add(io, entry(7, 40, "INFO", "merge"));
        try w.refresh(io);
        const second = try w.reader();
        defer second.deinit();
        try expect.failure(error.StaleHit, second.search(io, &q, .{ .top = .literal(1), .after = after }));
        try expect.failure(error.StaleHit, second.stored(io, page.hits[0], arena.allocator()));
        var next = try first.search(io, &q, .{ .top = .literal(1), .after = after });
        defer next.deinit();
        try expect.equal(@as(usize, 1), next.hits.len);
        break :closed first;
    };
    defer closed.deinit();
    // The next writer gives its first segment the number of the one the
    // last writer closed without committing.
    const w = try Index.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none });
    defer w.deinit(io);
    try w.add(io, entry(8, 50, "ERR", "merge merge"));
    try w.refresh(io);
    const r = try w.reader();
    defer r.deinit();
    var all = try closed.search(io, &q, .{});
    defer all.deinit();
    for (all.hits) |h| {
        try expect.failure(error.StaleHit, r.stored(io, h, arena.allocator()));
        _ = try closed.stored(io, h, arena.allocator());
    }
}

test "a cursor of a commit goes on in another snapshot of it" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try filled(tmp.dir);
    defer w.deinit(io);
    var q = try parsed("level:ERR");
    defer q.deinit();
    const sort: []const Index.Sort = &.{.{ .field = .{ .by = .at } }};
    var after: ?Index.Cursor = null;
    for ([_]u64{ 2, 3, 5 }) |seq| {
        const r = try Index.openReader(testing.allocator, io, tmp.dir, .{});
        defer r.deinit();
        var page = try r.search(io, &q, .{ .top = .literal(1), .sort = sort, .after = after });
        defer page.deinit();
        try expect.equal(seq, page.hits[0].id.raw());
        after = page.next;
    }
}

/// The hits of `text` in `r`, their ids rising, are of the documents `want`,
/// each with its stored fields.
fn expectFound(r: *const Index.Reader, text: []const u8, want: []const Entry) !void {
    var q = try parsed(text);
    defer q.deinit();
    var hits = try r.search(io, &q, .{ .top = .literal(10), .sort = &.{.{ .field = .{ .by = .at } }} });
    defer hits.deinit();
    try expect.equal(want.len, hits.hits.len);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (want, hits.hits) |e, h| {
        try expect.equal(e.seq.raw(), h.id.raw());
        const s = try r.stored(io, h, arena.allocator());
        try expect.equal(e.at, s.at);
        try testing.expectEqualStrings(e.level, s.level);
        try testing.expectEqualStrings(e.message, s.message);
    }
}

test "an add or an update that runs out of memory holds nothing of its document" {
    // Long enough that its stored fields close a block of their own.
    const message = "zebra disk zebra" ++ @as([17 * 1024]u8, @splat(' ')) ++ "quagga";
    const one = entry(1, 1, "INFO", "disk ok");
    const two = entry(2, 2, "ERR", "disk full");
    const last = entry(4, 4, "INFO", "disk ok again");
    // Added, or taking the place of the first or of the second.
    for ([_]u64{ 3, 1, 2 }) |seq| {
        const third = entry(seq, 3, "FATAL", message);
        var n: usize = 0;
        while (true) : (n += 1) {
            var tmp = testing.tmpDir(.{ .iterate = true });
            defer tmp.cleanup();
            // Every growth is an allocation of its own, so each is refused once.
            var failing: testing.FailingAllocator = .init(testing.allocator, .{ .resize_fail_index = 0 });
            const w = try Index.openWriter(failing.allocator(), io, tmp.dir, .{ .durability = .none });
            defer w.deinit(io);
            // The first in a committed segment, the second in the one being built.
            try w.add(io, one);
            _ = try w.commit(io);
            try w.add(io, two);
            failing.fail_index = failing.alloc_index + n;
            const result = if (seq == 3) w.add(io, third) else w.update(io, third);
            failing.fail_index = std.math.maxInt(usize);
            const held = if (result) |_| true else |err| held: {
                try expect.equal(error.OutOfMemory, err);
                break :held false;
            };
            try w.add(io, last);
            _ = try w.commit(io);
            const r = try Index.openReader(testing.allocator, io, tmp.dir, .{});
            defer r.deinit();
            const all: []const Entry = if (!held) &.{ one, two, last } else switch (seq) {
                1 => &.{ two, third, last },
                2 => &.{ one, third, last },
                else => &.{ one, two, third, last },
            };
            try expectFound(r, "*", all);
            try expectFound(r, "disk", all);
            for ([_][]const u8{ "zebra", "quagga", "level:FATAL", "\"zebra disk zebra\"" }) |text| {
                try expectFound(r, text, if (held) &.{third} else &.{});
            }
            try expectFound(r, "level:ERR", if (held and seq == 2) &.{} else &.{two});
            if (!failing.has_induced_failure) break;
        }
        try testing.expect(n > 5);
    }
}

const Other = struct {
    seq: u64,
    level: []const u8,
    pub const probe = .{ .id = .seq, .fields = .{ .level = .{ .keyword = .{} } } };
};

test "an index that does not open says why, and on which file" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    {
        const w = try filled(tmp.dir);
        defer w.deinit(io);
        try expect.failure(error.Locked, Index.openWriter(testing.allocator, io, tmp.dir, .{}));
    }
    var d: probe.OpenDiagnostics = .{};
    try expect.failure(error.SchemaMismatch, probe.Index(Other).openReader(testing.allocator, io, tmp.dir, .{ .diagnostics = &d }));
    try testing.expectEqualStrings("at", d.mismatch.what.field.recorded.?.name);
    // A segment file cut short: refused, and named.
    var it = tmp.dir.iterate();
    const name = while (try it.next(io)) |e| {
        if (std.mem.endsWith(u8, e.name, ".seg")) break try testing.allocator.dupe(u8, e.name);
    } else return error.NoSegment;
    defer testing.allocator.free(name);
    const file = try tmp.dir.openFile(io, name, .{ .mode = .read_write });
    try file.setLength(io, 40);
    file.close(io);
    d = .{};
    try expect.failure(error.Corrupt, Index.openReader(testing.allocator, io, tmp.dir, .{ .diagnostics = &d }));
    try testing.expectEqualStrings(name, d.file().?);
}

/// The manifests of an index of `Other` as the formats before this one wrote
/// them, before format 2 and in it.
const older = [_][]const u8{
    \\{
    \\  "format": 1,
    \\  "generation": 1,
    \\  "next_segment": 0,
    \\  "term_bytes": 255,
    \\  "fields": [
    \\    {
    \\      "name": "level",
    \\      "kind": "keyword",
    \\      "positions": false,
    \\      "offsets": false,
    \\      "analysis": "words",
    \\      "stored": false,
    \\      "column": false,
    \\      "signed": false
    \\    }
    \\  ],
    \\  "segments": []
    \\}
    \\
    ,
    \\{
    \\  "format": 2,
    \\  "generation": 1,
    \\  "next_segment": 0,
    \\  "term_bytes": 255,
    \\  "document_bytes": 16777216,
    \\  "id": "integer",
    \\  "fields": [
    \\    {
    \\      "name": "level",
    \\      "kind": "keyword",
    \\      "positions": false,
    \\      "offsets": false,
    \\      "analysis": "words",
    \\      "stored": false,
    \\      "column": false,
    \\      "signed": false
    \\    }
    \\  ],
    \\  "segments": []
    \\}
    \\
    ,
};

test "an index of a format before this one is VersionTooOld" {
    for (older) |manifest| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const name = "manifest.0000000000000001";
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = manifest });
        const Others = probe.Index(Other);
        var d: probe.OpenDiagnostics = .{};
        try expect.failure(error.VersionTooOld, Others.openReader(testing.allocator, io, tmp.dir, .{ .diagnostics = &d }));
        try testing.expectEqualStrings(name, d.file().?);
        d = .{};
        try expect.failure(error.VersionTooOld, Others.openWriter(testing.allocator, io, tmp.dir, .{ .diagnostics = &d }));
        try testing.expectEqualStrings(name, d.file().?);
    }
}

test "a document whose text passes the limit is refused before it is analyzed" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try Index.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none, .limits = .{ .document_bytes = 8 } });
    defer w.deinit(io);
    try expect.failure(error.FieldTooLong, w.add(io, entry(1, 0, "ERR", "too long a message")));
    try w.add(io, entry(2, 0, "ERR", "short"));
}

const Blob = struct {
    seq: u64,
    body: []const u8,
    n: u64 = 0,
    pub const probe = .{ .id = .seq, .fields = .{ .body = .{ .keyword = .{ .stored = true } }, .n = .{ .numeric = .{ .stored = true } } } };
};

/// Commits `blobs`, one after another in one segment, under `limits`, and
/// reads each back.
fn expectStored(limits: probe.Limits, blobs: []const Blob) !void {
    const Blobs = probe.Index(Blob);
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try Blobs.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none, .limits = limits });
    defer w.deinit(io);
    for (blobs) |b| try w.add(io, b);
    _ = try w.commit(io);
    const r = try Blobs.openReader(testing.allocator, io, tmp.dir, .{ .limits = limits });
    defer r.deinit();
    var q = try Blobs.Query.parse(testing.allocator, "*", .{});
    defer q.deinit();
    var hits = try r.search(io, &q, .{});
    defer hits.deinit();
    try expect.equal(blobs.len, hits.hits.len);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (blobs, hits.hits) |b, h| {
        try expect.equal(b.seq, h.id.raw());
        const s = try r.stored(io, h, arena.allocator());
        try testing.expect(std.mem.eql(u8, b.body, s.body));
        try expect.equal(b.n, s.n);
    }
}

test "a stored document as long as the limits allow is read back" {
    const mib = 1024 * 1024;
    const body = try testing.allocator.alloc(u8, 17 * mib);
    defer testing.allocator.free(body);
    for (body, 0..) |*b, i| b.* = @truncate(i *% 31 +% (i >> 9));
    try expectStored(.{ .document_bytes = 32 * mib }, &.{.{ .seq = 1, .body = body }});
    // The longest by default, its varints the longest too, in a block one
    // byte short of closed.
    const first = segment.store.block_bytes - 1 - 3;
    try expectStored(.{}, &.{ .{ .seq = 1, .body = body[0..first] }, .{ .seq = 2, .body = body[0 .. 16 * mib], .n = std.math.maxInt(u64) } });
}

test "an index is opened with the document length it was written with" {
    const Blobs = probe.Index(Blob);
    const written: probe.Limits = .{ .document_bytes = 1024 };
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    {
        const w = try Blobs.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none, .limits = written });
        defer w.deinit(io);
        try w.add(io, .{ .seq = 1, .body = "blob" });
        _ = try w.commit(io);
    }
    for ([_]u32{ 1023, 1025 }) |document_bytes| {
        const limits: probe.Limits = .{ .document_bytes = document_bytes };
        var d: probe.OpenDiagnostics = .{};
        try expect.failure(error.SchemaMismatch, Blobs.openReader(testing.allocator, io, tmp.dir, .{ .limits = limits, .diagnostics = &d }));
        try expect.equal(@as(u32, 1024), d.mismatch.what.document_bytes.recorded);
        try expect.equal(document_bytes, d.mismatch.what.document_bytes.asked);
        d = .{};
        try expect.failure(error.SchemaMismatch, Blobs.openWriter(testing.allocator, io, tmp.dir, .{ .limits = limits, .diagnostics = &d }));
        try expect.equal(@as(u32, 1024), d.mismatch.what.document_bytes.recorded);
    }
    const w = try Blobs.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none, .limits = written });
    defer w.deinit(io);
    const r = try Blobs.openReader(testing.allocator, io, tmp.dir, .{ .limits = written });
    defer r.deinit();
}

const Named = struct {
    seq: u64,
    path: []const u8,
    body: []const u8,
    pub const probe = .{ .id = .seq, .fields = .{ .path = .{ .keyword = .{} }, .body = .{ .text = .{ .positions = true } } } };
};

test "a query finds a long term in an index of any term length" {
    const Names = probe.Index(Named);
    const k = &@as([290]u8, @splat('k'));
    const a = &@as([31]u8, @splat('a'));
    // The third body's word ends inside a letter at 32 bytes, so that index
    // holds it as its first 31.
    const docs = [_]Named{
        .{ .seq = 1, .path = k ++ "xxxxxxxxxx", .body = "one " ++ k },
        .{ .seq = 2, .path = k ++ "yyyyyyyyyy", .body = "two " ++ a ++ "b" },
        .{ .seq = 3, .path = "short", .body = "three " ++ a ++ "éb" },
    };
    const Case = struct { text: []const u8, whole: u64, cut: u64 };
    const cases = [_]Case{
        .{ .text = "path:" ++ k ++ "xxxxxxxxxx", .whole = 1, .cut = 2 },
        .{ .text = "path:" ++ k ++ "z", .whole = 0, .cut = 2 },
        .{ .text = "path:" ++ k ++ "*", .whole = 2, .cut = 2 },
        .{ .text = "path:kk*", .whole = 2, .cut = 2 },
        .{ .text = "body:" ++ k, .whole = 1, .cut = 1 },
        .{ .text = "body:\"one " ++ k ++ "\"", .whole = 1, .cut = 1 },
        .{ .text = "body:" ++ a ++ "éb", .whole = 1, .cut = 1 },
        .{ .text = "body:" ++ a ++ "é*", .whole = 1, .cut = 1 },
        .{ .text = "body:" ++ a ++ "*", .whole = 2, .cut = 2 },
    };
    for ([_]u16{ 1024, 32 }) |term_bytes| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const w = try Names.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none, .limits = .{ .term_bytes = term_bytes } });
        defer w.deinit(io);
        for (docs) |d| try w.add(io, d);
        try w.refresh(io);
        const r = try w.reader();
        defer r.deinit();
        for (cases) |c| {
            var q = try Names.Query.parse(testing.allocator, c.text, .{});
            defer q.deinit();
            try expect.equal(if (term_bytes == 32) c.cut else c.whole, try r.count(io, &q));
        }
        // Built in code, as read.
        var b: Names.Query.Builder = .init(testing.allocator);
        defer b.deinit();
        var q = try b.build(try b.term(.path, docs[0].path));
        defer q.deinit();
        try expect.equal(@as(u64, if (term_bytes == 32) 2 else 1), try r.count(io, &q));
    }
}

const Note = struct {
    path: []const u8,
    body: []const u8,
    pub const probe = .{ .id = .path, .fields = .{ .path = .{ .keyword = .{} }, .body = .{ .text = .{} } } };
};

const Notes = probe.Index(Note);

/// The documents of `r` that hold `word` have the ids `want`, in the order
/// they were added.
fn expectPaths(r: *const Notes.Reader, word: []const u8, want: []const []const u8) !void {
    var q = try Notes.Query.parse(testing.allocator, word, .{});
    defer q.deinit();
    var hits = try r.search(io, &q, .{});
    defer hits.deinit();
    try expect.equal(want.len, hits.hits.len);
    for (want, hits.hits) |path, h| try testing.expectEqualStrings(path, h.id);
}

/// As `expectPaths`, of the newest commit in `dir`.
fn expectCommitted(dir: std.Io.Dir, word: []const u8, want: []const []const u8) !void {
    const r = try Notes.openReader(testing.allocator, io, dir, .{});
    defer r.deinit();
    try expectPaths(r, word, want);
}

test "ids longer than a term and alike in its first bytes stay two documents" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try Notes.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none });
    defer w.deinit(io);
    const folder = "notes/" ++ @as([300]u8, @splat('d'));
    const a = folder ++ "/a.md";
    const b = folder ++ "/b.md";
    try w.add(io, .{ .path = a, .body = "alpha" });
    try w.add(io, .{ .path = b, .body = "alpha" });
    _ = try w.commit(io);
    try expectCommitted(tmp.dir, "alpha", &.{ a, b });
    // Their keyword is one term, cut alike; their ids are not.
    try w.update(io, .{ .path = b, .body = "alpha" });
    try w.delete(a);
    _ = try w.commit(io);
    try expectCommitted(tmp.dir, "alpha", &.{b});
}

test "a text id deletes every document added with it, in every segment" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try Notes.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none, .merge = .{ .segments_per_tier = 2, .max_merge_at_once = 2 } });
    defer w.deinit(io);
    // Twice in a committed segment, once in one closed since, twice in the
    // one being built.
    try w.add(io, .{ .path = "a", .body = "alpha" });
    try w.add(io, .{ .path = "gone", .body = "alpha" });
    try w.add(io, .{ .path = "gone", .body = "alpha" });
    _ = try w.commit(io);
    try w.add(io, .{ .path = "gone", .body = "alpha" });
    try w.add(io, .{ .path = "b", .body = "alpha" });
    try w.refresh(io);
    try w.add(io, .{ .path = "gone", .body = "alpha" });
    try w.add(io, .{ .path = "gone2", .body = "alpha" });
    try w.add(io, .{ .path = "gone", .body = "alpha" });
    // The id is copied: its bytes may go before the segment closes.
    var id = "gone".*;
    try w.delete(&id);
    @memset(&id, 'b');
    _ = try w.commit(io);
    try expectCommitted(tmp.dir, "alpha", &.{ "a", "b", "gone2" });
    // And merged, each keeps its id, and one added again is its own.
    try w.add(io, .{ .path = "gone", .body = "alpha" });
    _ = try w.commit(io);
    try testing.expect(try w.mergeStep(io) != null);
    while (try w.mergeStep(io)) |_| {}
    const r = try Notes.openReader(testing.allocator, io, tmp.dir, .{});
    defer r.deinit();
    var q = try Notes.Query.parse(testing.allocator, "alpha", .{});
    defer q.deinit();
    var hits = try r.search(io, &q, .{});
    defer hits.deinit();
    try expect.equal(@as(usize, 4), hits.hits.len);
    for ([_][]const u8{ "a", "b", "gone2", "gone" }) |path| {
        var found: usize = 0;
        for (hits.hits) |h| found += @intFromBool(std.mem.eql(u8, h.id, path));
        try expect.equal(@as(usize, 1), found);
    }
}

fn expectNamed(r: *const Notes.Reader, id: []const u8, held: bool) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const hit = try r.find(id) orelse return try testing.expect(!held);
    try testing.expect(held);
    try testing.expectEqualStrings(id, hit.id);
    try expect.equal(id.ptr, hit.id.ptr);
    _ = try r.stored(io, hit, arena.allocator());
}

test "a document is found by its id, in any segment, while it is not deleted" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try Notes.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none });
    defer w.deinit(io);
    try w.add(io, .{ .path = "a", .body = "alpha" });
    try w.add(io, .{ .path = "gone", .body = "beta" });
    _ = try w.commit(io);
    try w.update(io, .{ .path = "a", .body = "gamma" });
    try w.delete("gone");
    try w.refresh(io);
    const r = try w.reader();
    defer r.deinit();
    try expectNamed(r, "a", true);
    for ([_][]const u8{ "gone", "", "b", "aa" }) |id| try expectNamed(r, id, false);
    // A hit of one snapshot is not another's.
    const other = try w.reader();
    defer other.deinit();
    try expect.failure(error.StaleHit, other.stored(io, (try r.find("a")).?, testing.allocator));

    const typed = probe.Index(Entry);
    const entries_dir = try tmp.dir.createDirPathOpen(io, "entries", .{ .open_options = .{ .iterate = true } });
    defer entries_dir.close(io);
    const e = try filled(entries_dir);
    defer e.deinit(io);
    const er: *typed.Reader = try e.reader();
    defer er.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (entries) |entry_| {
        const stored = try er.stored(io, (try er.find(entry_.seq)).?, arena.allocator());
        try testing.expectEqualStrings(entry_.message, stored.message);
    }
}

test "deleting by a query takes what it matches, what was not refreshed too, and says how many" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try filled(tmp.dir);
    defer w.deinit(io);
    try w.add(io, entry(6, 30, "ERR", "disk full again"));
    var full = try parsed("level:ERR disk");
    defer full.deinit();
    try expect.equal(@as(u64, 2), try w.deleteMatching(io, &full));
    try expect.equal(@as(u64, 0), try w.deleteMatching(io, &full));
    _ = try w.commit(io);
    var every = try parsed("*:*");
    defer every.deinit();
    {
        const r = try Index.openReader(testing.allocator, io, tmp.dir, .{});
        defer r.deinit();
        try expect.equal(@as(u64, 4), try r.count(io, &every));
    }
    try w.add(io, entry(7, 40, "INFO", "added and dropped"));
    try w.deleteAll();
    try w.add(io, entry(8, 50, "INFO", "added after"));
    _ = try w.commit(io);
    const r = try Index.openReader(testing.allocator, io, tmp.dir, .{});
    defer r.deinit();
    try expect.equal(@as(u64, 1), try r.count(io, &every));
    try testing.expect(try r.find(.fromRaw(8)) != null);
}

test "a delete by a query past its limits, or out of memory, deletes nothing" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    {
        const w = try filled(tmp.dir);
        w.deinit(io);
    }
    var some = try parsed("message:(s* OR p*)");
    defer some.deinit();
    var every = try parsed("*:*");
    defer every.deinit();
    {
        const w = try Index.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none, .limits = .{ .expansions = 1 } });
        defer w.deinit(io);
        try expect.failure(error.TooManyTerms, w.deleteMatching(io, &some));
        try expect.equal(@as(u64, entries.len), try w.deleteMatching(io, &every));
    }
    var n: usize = 0;
    while (true) : (n += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .resize_fail_index = 0 });
        const w = try Index.openWriter(failing.allocator(), io, tmp.dir, .{ .durability = .none });
        defer w.deinit(io);
        failing.fail_index = failing.alloc_index + n;
        const deleted = w.deleteMatching(io, &some) catch |err| {
            try expect.equal(error.OutOfMemory, err);
            failing.fail_index = std.math.maxInt(usize);
            try expect.equal(@as(u64, entries.len), try w.deleteMatching(io, &every));
            continue;
        };
        try expect.equal(@as(u64, 4), deleted);
        break;
    }
}

test "a hit's id outlives its reader" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try Notes.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none });
    var hits = hits: {
        defer w.deinit(io);
        try w.add(io, .{ .path = "notes/a.md", .body = "alpha" });
        try w.add(io, .{ .path = "notes/b.md", .body = "alpha" });
        _ = try w.commit(io);
        const r = try Notes.openReader(testing.allocator, io, tmp.dir, .{});
        defer r.deinit();
        var q = try Notes.Query.parse(testing.allocator, "alpha", .{});
        defer q.deinit();
        break :hits try r.search(io, &q, .{});
    };
    defer hits.deinit();
    try expect.equal(@as(usize, 2), hits.hits.len);
    try testing.expectEqualStrings("notes/a.md", hits.hits[0].id);
    try testing.expectEqualStrings("notes/b.md", hits.hits[1].id);
}

test "an empty id is an id" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try Notes.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none });
    defer w.deinit(io);
    try w.add(io, .{ .path = "a", .body = "alpha" });
    try w.add(io, .{ .path = "", .body = "alpha" });
    _ = try w.commit(io);
    try expectCommitted(tmp.dir, "alpha", &.{ "a", "" });
    try w.delete("");
    _ = try w.commit(io);
    try expectCommitted(tmp.dir, "alpha", &.{"a"});
}

/// `Note`'s fields, its documents named by a number.
const Numbered = struct {
    number: u64,
    path: []const u8,
    body: []const u8,
    pub const probe = .{ .id = .number, .fields = .{ .path = .{ .keyword = .{} }, .body = .{ .text = .{} } } };
};

test "an index of integer ids is not opened with text ids" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    {
        const w = try probe.Index(Numbered).openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none });
        defer w.deinit(io);
        try w.add(io, .{ .number = 1, .path = "a", .body = "alpha" });
        _ = try w.commit(io);
    }
    var d: probe.OpenDiagnostics = .{};
    try expect.failure(error.SchemaMismatch, Notes.openReader(testing.allocator, io, tmp.dir, .{ .diagnostics = &d }));
    try expect.equal(IdKind.integer, d.mismatch.what.id.recorded);
    try expect.equal(IdKind.text, d.mismatch.what.id.asked);
    d = .{};
    try expect.failure(error.SchemaMismatch, Notes.openWriter(testing.allocator, io, tmp.dir, .{ .diagnostics = &d }));
    try expect.equal(IdKind.integer, d.mismatch.what.id.recorded);
}

test "a text id past the limit is refused before anything is deleted, and deletes nothing" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // Added under a longer limit, so an update that deleted first would
    // take it.
    {
        const w = try Notes.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none, .limits = .{ .id_bytes = 5 } });
        defer w.deinit(io);
        try w.add(io, .{ .path = "fives", .body = "alpha" });
        _ = try w.commit(io);
    }
    const w = try Notes.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none, .limits = .{ .id_bytes = 4 } });
    defer w.deinit(io);
    try w.add(io, .{ .path = "four", .body = "alpha" });
    try expect.failure(error.FieldTooLong, w.add(io, .{ .path = "fives", .body = "alpha" }));
    try expect.failure(error.FieldTooLong, w.update(io, .{ .path = "fives", .body = "alpha" }));
    // An id longer than any added is no document's.
    try w.delete("four and more");
    _ = try w.commit(io);
    try expectCommitted(tmp.dir, "alpha", &.{ "fives", "four" });
}

const Event = struct {
    seq: u64,
    at: aegis.units.Instant(.real, .millisecond, i64),
    what: []const u8,
    pub const probe = .{ .id = .seq, .fields = .{ .at = .{ .numeric = .{ .stored = true } }, .what = .{ .text = .{} } } };
};

test "an aegis instant is a numeric field: ranged in its own type, sorted by, read back typed" {
    const Events = probe.Index(Event);
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try Events.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none });
    defer w.deinit(io);
    for ([_]i64{ 1500, -2000, 0, -1 }, 1..) |ms, seq| try w.add(io, .{ .seq = seq, .at = .fromRaw(ms), .what = "tick" });
    _ = try w.commit(io);
    const r = try w.reader();
    defer r.deinit();
    var b: Events.Query.Builder = .init(testing.allocator);
    defer b.deinit();
    // From a millisecond before the epoch on: the signed order holds.
    var q = try b.build(b.range(.at, .fromRaw(-1), null));
    defer q.deinit();
    var hits = try r.search(io, &q, .{ .sort = &.{.{ .field = .{ .by = .at, .order = .ascending } }} });
    defer hits.deinit();
    var buffer: [4]u64 = undefined;
    for (hits.hits, buffer[0..hits.hits.len]) |h, *o| o.* = h.id.raw();
    try expect.equalSlices(u64, &.{ 4, 3, 1 }, buffer[0..hits.hits.len]);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const stored = try r.stored(io, hits.hits[0], arena.allocator());
    try expect.equal(@as(i64, -1), stored.at.raw());
}

/// A document with a number of each kind, and fields that only come back.
const Offer = struct {
    seq: u64,
    price: f64,
    open: bool,
    title: []const u8,
    url: []const u8,
    seen: i64,
    weight: f64,
    checked: bool,

    pub const probe = .{ .id = .seq, .fields = .{
        .price = .{ .numeric = .{ .stored = true } },
        .open = .{ .numeric = .{} },
        .title = .{ .text = .{} },
        .url = .{ .stored = .{} },
        .seen = .{ .stored = .{} },
        .weight = .{ .stored = .{} },
        .checked = .{ .stored = .{} },
    } };
};

const Offers = probe.Index(Offer);

/// Each price beside its id; two zeros and a NaN among them.
const prices = [_]f64{ -2.5, -0.0, 0.0, 1e-300, 19.99, std.math.inf(f64), std.math.nan(f64), -std.math.inf(f64) };

fn offered(dir: std.Io.Dir) !*Offers.Writer {
    const w = try Offers.openWriter(testing.allocator, io, dir, .{ .durability = .none });
    errdefer w.deinit(io);
    for (prices, 0..) |price, i| try w.add(io, .{ .seq = i, .price = price, .open = i % 2 == 0, .title = "offer", .url = "https://a.example/?q=1", .seen = -7, .weight = -price, .checked = i % 3 == 0 });
    _ = try w.commit(io);
    return w;
}

fn offersOf(r: *Offers.Reader, clause_text: []const u8, options: Offers.SearchOptions, out: *[prices.len]u64) ![]const u64 {
    var q = try Offers.Query.parse(testing.allocator, clause_text, .{});
    defer q.deinit();
    var hits = try r.search(io, &q, options);
    defer hits.deinit();
    for (hits.hits, out[0..hits.hits.len]) |h, *o| o.* = h.id.raw();
    return out[0..hits.hits.len];
}

test "floats and booleans are searched by range and sorted, a NaN in no range" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try offered(tmp.dir);
    defer w.deinit(io);
    const r = try w.reader();
    defer r.deinit();
    var out: [prices.len]u64 = undefined;
    // Either zero is at a bound of zero, whichever was written.
    try expect.equalSlices(u64, &.{ 1, 2 }, try offersOf(r, "price:0", .{}, &out));
    try expect.equalSlices(u64, &.{ 1, 2 }, try offersOf(r, "price:-0.0", .{}, &out));
    try expect.equalSlices(u64, &.{ 1, 2, 3, 4, 5 }, try offersOf(r, "price:[-0 TO *]", .{}, &out));
    try expect.equalSlices(u64, &.{ 0, 1, 2, 7 }, try offersOf(r, "price:[* TO 0]", .{}, &out));
    try expect.equalSlices(u64, &.{ 0, 1, 2, 3, 4, 5, 7 }, try offersOf(r, "price:[* TO *]", .{}, &out));
    try expect.equalSlices(u64, &.{ 0, 2, 4, 6 }, try offersOf(r, "open:true", .{}, &out));
    try expect.equalSlices(u64, &.{ 7, 0, 1, 2, 3, 4, 5, 6 }, try offersOf(r, "*", .{ .sort = &.{.{ .field = .{ .by = .price } }} }, &out));
    // Built in code, a range beside a NaN matches nothing.
    for ([_][2]?f64{ .{ std.math.nan(f64), null }, .{ null, std.math.nan(f64) } }) |bounds| {
        var b: Offers.Query.Builder = .init(testing.allocator);
        defer b.deinit();
        var q = try b.build(b.range(.price, bounds[0], bounds[1]));
        defer q.deinit();
        try expect.equal(@as(u64, 0), try r.count(io, &q));
    }
}

test "a field only stored comes back as it was given, to the bit" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try offered(tmp.dir);
    defer w.deinit(io);
    const r = try w.reader();
    defer r.deinit();
    var q = try Offers.Query.parse(testing.allocator, "*", .{});
    defer q.deinit();
    var hits = try r.search(io, &q, .{});
    defer hits.deinit();
    try expect.equal(prices.len, hits.hits.len);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (hits.hits, prices, 0..) |hit, price, i| {
        const s = try r.stored(io, hit, arena.allocator());
        try expect.equal(@as(u64, @bitCast(price)), @as(u64, @bitCast(s.price)));
        try expect.equal(@as(u64, @bitCast(-price)), @as(u64, @bitCast(s.weight)));
        try testing.expectEqualStrings("https://a.example/?q=1", s.url);
        try expect.equal(@as(i64, -7), s.seen);
        try expect.equal(i % 3 == 0, s.checked);
        try testing.expect(!@hasField(Offers.Stored, "open"));
    }
}

test "the bytes of a field only stored count in what a document holds" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try Offers.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none, .limits = .{ .document_bytes = 8 } });
    defer w.deinit(io);
    var offer: Offer = .{ .seq = 1, .price = 1, .open = true, .title = "four", .url = "12345", .seen = 0, .weight = 0, .checked = false };
    try expect.failure(error.FieldTooLong, w.add(io, offer));
    offer.url = "1234";
    try w.add(io, offer);
}

/// Fills `part` with every document of `ids`, each in the place of any before.
fn fillPart(part: *Index.Part, ids: [2]u64, failed: *std.atomic.Value(bool)) void {
    for (ids[0]..ids[1]) |id| part.update(io, entry(id, @intCast(id), if (id % 3 == 0) "ERR" else "INFO", "segment merge")) catch failed.store(true, .monotonic);
}

test "several tasks each fill a part, which the writer takes, and several search what it holds" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try filled(tmp.dir);
    defer w.deinit(io);
    var parts: [4]Index.Part = undefined;
    for (&parts) |*p| p.* = w.part();
    defer for (&parts) |*p| p.deinit();
    var failed: std.atomic.Value(bool) = .init(false);
    var group: std.Io.Group = .init;
    for (&parts, 0..) |*p, i| group.async(io, fillPart, .{ p, .{ 4 + i * 100, 4 + (i + 1) * 100 }, &failed });
    try group.await(io);
    try testing.expect(!failed.load(.monotonic));
    for (&parts) |*p| try w.take(io, p);
    _ = try w.commit(io);
    // One that was taken is filled again.
    try parts[0].delete(.fromRaw(1));
    try parts[0].add(io, entry(500, 0, "WARN", "disk"));
    try w.take(io, &parts[0]);
    _ = try w.commit(io);
    const r = try Index.openReader(testing.allocator, io, tmp.dir, .{});
    defer r.deinit();
    // 4 and 5 were replaced, and 1 deleted.
    var q = try parsed("*:*");
    defer q.deinit();
    try expect.equal(@as(u64, 2 + 400 + 1), try r.count(io, &q));
    var errors = try parsed("level:ERR message:segment");
    defer errors.deinit();
    var one = try r.search(io, &errors, .{ .top = .literal(50) });
    defer one.deinit();
    var several = try r.search(io, &errors, .{ .top = .literal(50), .tasks = .literal(4) });
    defer several.deinit();
    try expect.equal(one.total, several.total);
    try expect.equal(one.hits.len, several.hits.len);
    for (one.hits, several.hits) |a, b| try expect.equal(a, b);
}
