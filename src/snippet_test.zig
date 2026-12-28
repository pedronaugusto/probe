//! Snippets: which bytes of a text a query marks, which windows are chosen
//! and how they are cut, held to a plain reading of the text's tokens; a
//! stranger's text comes back as it is.
const std = @import("std");
const shakedown = @import("shakedown");
const probe = @import("probe.zig");
const query = @import("query.zig");
const Schema = @import("Schema.zig");
const Pipeline = @import("analysis/Pipeline.zig");

const testing = std.testing;
const expect = shakedown.expect;
const gen = shakedown.gen;
const snippet = query.snippet;
const Snippet = snippet.Snippet;

const schema = [_]Schema.Field{
    .{ .name = "body", .kind = .text, .positions = true, .analysis = .words_and_identifiers },
    .{ .name = "title", .kind = .text },
};

/// The snippets of `text` for the query `q`, one a string: each match in
/// brackets.
fn shown(arena: std.mem.Allocator, q: []const u8, text: []const u8, options: snippet.Options) ![]const []const u8 {
    var tree = try query.parse.parse(testing.allocator, &schema, .init(q), .{});
    defer tree.deinit();
    const got = try snippet.of(testing.allocator, arena, &schema, 0, &tree.root, text, options);
    const out = try arena.alloc([]const u8, got.len);
    for (got, out) |s, *o| {
        try expect.equal(text[s.start..].ptr, s.text.ptr);
        try testing.expect(s.text.len <= options.bytes);
        var line: std.ArrayList(u8) = .empty;
        var at: usize = 0;
        for (s.matches) |m| {
            try line.print(arena, "{s}[{s}]", .{ s.text[at..m.start], s.text[m.start..m.end] });
            at = m.end;
        }
        try line.appendSlice(arena, s.text[at..]);
        o.* = line.items;
    }
    return out;
}

fn expectShown(q: []const u8, text: []const u8, options: snippet.Options, want: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try shown(arena.allocator(), q, text, options);
    try expect.equal(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

test "each kind of clause marks the tokens it matches, and what is excluded none" {
    const text = "The Segments merge, then a merged segment is read.";
    try expectShown("body:merge", text, .{}, &.{"The Segments [merge], then a merged segment is read."});
    try expectShown("body:merg*", text, .{}, &.{"The Segments [merge], then a [merged] segment is read."});
    try expectShown("body:segmnt~", text, .{}, &.{"The [Segments] merge, then a merged [segment] is read."});
    try expectShown("body:/segments?/", text, .{}, &.{"The [Segments] merge, then a merged [segment] is read."});
    try expectShown("body:(merge OR read^2) -body:segment", text, .{}, &.{"The Segments [merge], then a merged segment is [read]."});
    // Another field's clause, a match of everything, and nothing at all.
    for ([_][]const u8{ "title:merge", "*", "", "-body:merge" }) |q| try expectShown(q, text, .{}, &.{text});
}

test "a phrase marks its words only where it matches, and words that touch are one match" {
    const text = "merge a segment; segment merge; segment, then merge";
    try expectShown("body:\"segment merge\"", text, .{}, &.{"merge a segment; [segment] [merge]; segment, then merge"});
    try expectShown("body:\"segment merge\"~1", text, .{}, &.{"merge a [segment]; [segment] [merge]; [segment], then [merge]"});
    try expectShown("body:\"a seg\"*", text, .{}, &.{"merge [a] [segment]; segment merge; segment, then merge"});
    try expectShown("body:parseSpan", "call parseSpan or parse a span", .{}, &.{"call [parseSpan] or parse a span"});
    try expectShown("body:span", "call parseSpan here", .{}, &.{"call parse[Span] here"});
}

test "the window with the most of the query's terms is chosen, then the most matches, then the first" {
    // Two terms at the end beat three of one before them.
    try expectShown("body:(aa OR bb)", "aa aa aa x x x x x x aa bb", .{ .bytes = 8 }, &.{"[aa] [bb]"});
    try expectShown("body:aa", "aa x x x x x x aa aa x x", .{ .bytes = 5 }, &.{"[aa] [aa]"});
    try expectShown("body:aa", "x aa x x x x aa x", .{ .bytes = 4 }, &.{"[aa] x"});
}

test "a window is cut where words are, its matches in its middle, and takes the text's own ends" {
    try expectShown("body:mm", "one two three four mm five six seven eight", .{ .bytes = 20 }, &.{"four [mm] five six"});
    try expectShown("body:mm", "(mm) one two three", .{ .bytes = 8 }, &.{"([mm]) one"});
    try expectShown("body:mm", "one two three (mm)!", .{ .bytes = 12 }, &.{"[mm])!"});
}

test "several windows do not overlap, come in the text's order, and end with the matches" {
    const text = "aa x x x x x bb aa x x x x x aa";
    try expectShown("body:(aa OR bb)", text, .{ .bytes = 6, .count = 5 }, &.{ "[aa] x x", "[bb] [aa]", "x [aa]" });
    try expectShown("body:(aa OR bb)", text, .{ .bytes = 6, .count = 1 }, &.{"[bb] [aa]"});
}

test "what nothing matches is shown from its beginning, in whole words while they fit" {
    try expectShown("body:zz", "one two three", .{ .bytes = 9 }, &.{"one two"});
    try expectShown("body:zz", "\u{e9}\u{e9}\u{e9}\u{e9}", .{ .bytes = 5 }, &.{"\u{e9}\u{e9}"});
    try expectShown("body:zz", "... !", .{ .bytes = 3 }, &.{"..."});
    try expectShown("body:zz", "", .{}, &.{});
    try expectShown("body:aa", "aa", .{ .bytes = 0 }, &.{});
    try expectShown("body:aa", "aa", .{ .count = 0 }, &.{});
    // A match longer than the window is in none.
    try expectShown("body:abcdef", "abcdef", .{ .bytes = 3 }, &.{"abc"});
}

test "a text is analyzed as far as asked, and a word cut there is not matched" {
    try expectShown("body:aa", "x aa aaa aa", .{ .analyzed = 7 }, &.{"x [aa]"});
    try expectShown("body:aa", "x aa aaa aa", .{ .analyzed = 11 }, &.{"x [aa] aaa [aa]"});
}

test "a long word is matched cut as the index holds it" {
    try expectShown("body:abcdefgh", "abcdxyz abc", .{ .term_bytes = 4 }, &.{"[abcdxyz] abc"});
    try expectShown("body:abcdefgh*", "abcdxyz abc", .{ .term_bytes = 4 }, &.{"[abcdxyz] abc"});
}

test "a word that a query repeats is one of its terms" {
    try expectShown("body:(aa OR aa OR aa OR bb OR cc)", "aa x x x x bb cc", .{ .bytes = 5 }, &.{"[bb] [cc]"});
    try expectShown("body:(aa OR \"aa bb\" OR \"aa bb\" OR cc OR dd)", "aa bb x x x x aa cc dd", .{ .bytes = 8 }, &.{"[aa] [cc] [dd]"});
}

test "what a snippet takes is the text's, not the text's for each clause of the query" {
    const text = try testing.allocator.alloc(u8, 40_000);
    defer testing.allocator.free(text);
    for (text, 0..) |*b, i| b.* = if (i % 2 == 0) 'a' else ' ';
    // Every clause matches every word, as every term of the phrase does.
    var nodes: [1024]query.Tree.Node = @splat(.{ .term = .{ .field = 0, .bytes = "a" } });
    const terms: [256][]const u8 = @splat("a");
    var positions: [terms.len]u32 = undefined;
    for (&positions, 0..) |*p, i| p.* = @intCast(i);
    nodes[0] = .{ .phrase = .{ .field = 0, .terms = &terms, .positions = &positions } };
    const root: query.Tree.Node = .{ .@"or" = &nodes };
    const memory = try testing.allocator.alloc(u8, 32 * 1024 * 1024);
    defer testing.allocator.free(memory);
    var fixed: std.heap.FixedBufferAllocator = .init(memory);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try snippet.of(fixed.allocator(), arena.allocator(), &schema, 0, &root, text, .{ .bytes = 9 });
    try expect.equal(@as(usize, 1), got.len);
    try expect.equal(@as(usize, 5), got[0].matches.len);
}

/// A tokenizer whose one token is at the text's start and of none of its
/// bytes.
const Begins = struct {
    pub const identity = "begins";
    given: bool = false,

    pub fn init(_: []const u8) Begins {
        return .{};
    }

    pub fn next(b: *Begins) ?probe.analysis.Token {
        if (b.given) return null;
        b.given = true;
        return .{ .term = "begin", .position = 0, .start = 0, .end = 0 };
    }
};

test "a token of no bytes marks nothing" {
    const begins = [_]Schema.Field{.{ .name = "body", .kind = .text, .analysis = .{ .custom = &probe.analysis.Chain(.{Begins}).custom } }};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const root: query.Tree.Node = .{ .term = .{ .field = 0, .bytes = "begin" } };
    const got = try snippet.of(testing.allocator, arena.allocator(), &begins, 0, &root, "abcdef", .{ .bytes = 3, .count = 3 });
    try expect.equal(@as(usize, 1), got.len);
    try testing.expectEqualStrings("abc", got[0].text);
    try expect.equal(@as(usize, 0), got[0].matches.len);
}

test "a stranger's text is given back as it is, markup and all" {
    const text = "<script>alert(1)</script> & <b>";
    try expectShown("body:alert", text, .{}, &.{"<script>[alert](1)</script> & <b>"});
}

const words = [_][]const u8{ "aa", "bb", "parseSpan", "x", "\u{e9}t\u{e9}", "!", "\xff" };

/// Any text for a query of terms: each window within its bytes, apart from
/// the others and in order, and its marks exactly the tokens of those terms
/// that lie whole in it.
fn marksTokens(_: void, case: *shakedown.Case) anyerror!void {
    const s = case.source;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var text: std.ArrayList(u8) = .empty;
    for (0..gen.intRange(s, usize, 1, 40)) |_| {
        try text.appendSlice(arena, words[gen.intRange(s, usize, 0, words.len - 1)]);
        if (gen.intRange(s, u8, 0, 5) != 0) try text.append(arena, ' ');
    }
    const terms = [_][]const u8{ "aa", "span", "\u{e9}t\u{e9}" };
    var nodes: [terms.len]query.Tree.Node = undefined;
    for (&nodes, terms) |*n, t| n.* = .{ .term = .{ .field = 0, .bytes = t } };
    const root: query.Tree.Node = .{ .@"or" = &nodes };
    const options: snippet.Options = .{ .bytes = gen.intRange(s, u32, 1, 60), .count = gen.intRange(s, u32, 1, 4) };
    const got = try snippet.of(testing.allocator, arena, &schema, 0, &root, text.items, options);
    try testing.expect(got.len >= 1 and got.len <= options.count);
    var end: usize = 0;
    for (got) |w| {
        try testing.expect(w.start >= end and w.text.len <= options.bytes);
        end = w.start + w.text.len;
        // Which bytes are marked, byte by byte.
        const marked = try arena.alloc(bool, w.text.len);
        @memset(marked, false);
        var buffer: [255]u8 = undefined;
        var tokens: Pipeline.Of(.words_and_identifiers) = .init(text.items, &buffer);
        while (tokens.next()) |t| {
            if (t.start < w.start or t.end > end) continue;
            for (terms) |term| if (std.mem.eql(u8, term, t.term)) @memset(marked[t.start - w.start .. t.end - w.start], true);
        }
        var at: usize = 0;
        for (w.matches) |m| {
            try testing.expect(m.start >= at and m.start < m.end);
            if (at > 0) try testing.expect(m.start > at);
            for (marked[at..m.start]) |b| try testing.expect(!b);
            for (marked[m.start..m.end]) |b| try testing.expect(b);
            at = m.end;
        }
        for (marked[at..]) |b| try testing.expect(!b);
    }
}

test "a snippet's marks are the tokens of the query's terms, whatever the text" {
    try shakedown.check(testing.allocator, {}, marksTokens, .{ .seed = 0x736e_6970, .cases = 3000 });
}

fn failsClean(gpa: std.mem.Allocator, tree: *const query.Tree) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const got = try snippet.of(gpa, arena.allocator(), &schema, 0, &tree.root, "a segment merges, and one more merge", .{ .count = 2, .bytes = 10 });
    try testing.expect(got.len > 0);
}

test "memory running out leaves nothing behind" {
    var tree = try query.parse.parse(testing.allocator, &schema, .init("body:(\"segment merges\" OR mor~ OR /an?/ OR mer*)"), .{});
    defer tree.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, failsClean, .{&tree});
}

test "a hit's stored text is shown from the query that found it" {
    const Note = struct {
        number: u64,
        body: []const u8,
        pub const probe = .{ .id = .number, .fields = .{ .body = .{ .text = .{ .stored = true } } } };
    };
    const Notes = probe.Index(Note);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const w = try Notes.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none });
    defer w.deinit(io);
    try w.add(io, .{ .number = 1, .body = "Merged segments" });
    try w.refresh(io);
    const r = try w.reader();
    defer r.deinit();
    var q = try Notes.Query.parse(testing.allocator, "segments", .{});
    defer q.deinit();
    var hits = try r.search(io, &q, .{});
    defer hits.deinit();
    const stored = try r.stored(io, hits.hits[0], arena.allocator());
    const got: []const probe.Snippet = try q.snippets(arena.allocator(), .body, stored.body, .{});
    try expect.equal(@as(usize, 1), got.len);
    try expect.equalSlices(Snippet.Match, &.{.{ .start = 7, .end = 15 }}, got[0].matches);
}
