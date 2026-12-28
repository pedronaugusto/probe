//! An analysis of the caller's own: each part's tokens, a chain's name, a
//! field indexed and searched by one, an index opened with another refused,
//! and a part that breaks a token's rules refused with its document.
const std = @import("std");
const shakedown = @import("shakedown");
const probe = @import("probe.zig");
const Analyzer = @import("Analyzer.zig");
const Schema = @import("Schema.zig");
const Pipeline = @import("analysis/Pipeline.zig");

const testing = std.testing;
const expect = shakedown.expect;
const gen = shakedown.gen;
const io = testing.io;
const a = probe.analysis;
const Chain = a.Chain;
const Token = a.Token;

fn expectTokens(comptime C: type, text: []const u8, want: []const Token) !void {
    var buffer: [64]u8 = undefined;
    var direct: C.Iterator = .init(text, &buffer);
    const memory = try testing.allocator.alignedAlloc(u8, Analyzer.alignment, C.custom.bytes);
    defer testing.allocator.free(memory);
    var held: Analyzer.Tokens = .init(&C.custom, memory, text);
    for (want) |w| for ([_]?Token{ direct.next(), try held.next() }) |got| {
        const t = got orelse {
            std.debug.print("missing \"{s}\"\n", .{w.term});
            return error.TestExpectedEqual;
        };
        try testing.expectEqualStrings(w.term, t.term);
        try expect.equal(w.position, t.position);
        try expect.equal(w.start, t.start);
        try expect.equal(w.end, t.end);
    };
    try testing.expect(direct.next() == null);
    try testing.expect(try held.next() == null);
}

fn token(term: []const u8, position: u32, start: u32, end: u32) Token {
    return .{ .term = term, .position = position, .start = start, .end = end };
}

test "a tokenizer alone gives a text's words as they are" {
    try expectTokens(Chain(.{a.Words}), "Hello, World!", &.{ token("Hello", 0, 0, 5), token("World", 1, 7, 12) });
    // An ideographic space is white space too, of three bytes.
    try expectTokens(Chain(.{a.Whitespace}), " c++ \t foo.bar\u{3000}\u{e9}\xff ", &.{ token("c++", 0, 1, 4), token("foo.bar", 1, 7, 14), token("\u{e9}\xff", 2, 17, 20) });
    try expectTokens(Chain(.{a.Whitespace}), " \n", &.{});
    try expectTokens(Chain(.{a.Words}), "", &.{});
}

test "accents come off Latin and Greek letters, and off no other's" {
    const C = Chain(.{ a.Words, a.Casefold, a.Accents });
    try expectTokens(C, "Caf\u{e9} E\u{301}te\u{301}", &.{ token("cafe", 0, 0, 5), token("ete", 1, 6, 13) });
    // U+1EC7 is e, a circumflex and a dot below; U+03AE eta with tonos.
    try expectTokens(C, "Vi\u{1ec7}t \u{3ae}", &.{ token("viet", 0, 0, 6), token("\u{3b7}", 1, 7, 9) });
    // A stroke is part of the letter, in the UCD without a decomposition.
    try expectTokens(C, "\u{f8}l", &.{token("\u{f8}l", 0, 0, 3)});
    // Cyrillic short i is another letter than i, and a Hebrew point is kept.
    try expectTokens(C, "\u{439} \u{5d0}\u{5b7}", &.{ token("\u{439}", 0, 0, 2), token("\u{5d0}\u{5b7}", 1, 3, 7) });
}

test "a stop word leaves its place, and a synonym takes its word's" {
    const S = Chain(.{ a.Words, a.Casefold, a.Stop(&.{ "of", "the" }) });
    try expectTokens(S, "The lord of the rings", &.{ token("lord", 1, 4, 8), token("rings", 4, 16, 21) });
    const Y = Chain(.{ a.Words, a.Casefold, a.Synonyms(&.{ &.{ "car", "automobile", "auto" }, &.{ "tv", "television" } }) });
    try expectTokens(Y, "Auto on TV", &.{
        token("auto", 0, 0, 4),
        token("car", 0, 0, 4),
        token("automobile", 0, 0, 4),
        token("on", 1, 5, 7),
        token("tv", 2, 8, 10),
        token("television", 2, 8, 10),
    });
    try expectTokens(Chain(.{ a.Words, a.Stop(&.{}), a.Synonyms(&.{}) }), "x", &.{token("x", 0, 0, 1)});
}

test "an n-gram is at its first letter's place, the longest last" {
    const N = Chain(.{ a.Words, a.Casefold, a.Ngrams(2, 3) });
    try expectTokens(N, "N\u{e9}on a", &.{
        token("n\u{e9}", 0, 0, 5),
        token("n\u{e9}o", 0, 0, 5),
        token("\u{e9}o", 1, 0, 5),
        token("\u{e9}on", 1, 0, 5),
        token("on", 2, 0, 5),
        token("a", 3, 6, 7),
    });
    // The parts of an identifier lie over it, and give none.
    try expectTokens(Chain(.{ a.Words, a.Identifiers, a.Casefold, a.Ngrams(4, 4) }), "aBcde f", &.{
        token("abcd", 0, 0, 5),
        token("bcde", 1, 0, 5),
        token("f", 3, 6, 7),
    });
    const E = Chain(.{ a.Words, a.Casefold, a.EdgeNgrams(2, 3) });
    try expectTokens(E, "a to one four", &.{
        token("a", 0, 0, 1),
        token("to", 1, 2, 4),
        token("on", 2, 5, 8),
        token("one", 2, 5, 8),
        token("fo", 3, 9, 13),
        token("fou", 3, 9, 13),
        token("four", 3, 9, 13),
    });
}

test "a part of an identifier has its own bytes, or its word's where the term is not the text's" {
    try expectTokens(Chain(.{ a.Words, a.Identifiers }), "a b_cd", &.{ token("a", 0, 0, 1), token("b_cd", 1, 2, 6), token("b", 1, 2, 3), token("cd", 2, 4, 6) });
    // U+0130 is two bytes, and folded an i and a dot above, three: the parts
    // of the folded word would end past the text.
    try expectTokens(Chain(.{ a.Words, a.Casefold, a.Identifiers }), "\u{130}\u{130}_x", &.{
        token("i\u{307}i\u{307}_x", 0, 0, 6),
        token("i\u{307}i\u{307}", 0, 0, 6),
        token("x", 1, 0, 6),
    });
}

test "a chain is named by its parts, a list by what is in it" {
    try testing.expectEqualStrings("chain(words, casefold, accents)", Chain(.{ a.Words, a.Casefold, a.Accents }).name);
    try testing.expectEqualStrings("chain(whitespace, ngrams 2 3)", Chain(.{ a.Whitespace, a.Ngrams(2, 3) }).name);
    try testing.expectEqualStrings("chain(words, edge ngrams 1 9)", Chain(.{ a.Words, a.EdgeNgrams(1, 9) }).name);
    // FNV-1a of the list's lengths and bytes, worked out here.
    var hash: std.hash.Fnv1a_64 = .init();
    hash.update(&.{ 1, 0, 0, 0, 0, 0, 0, 0 });
    hash.update(&.{ 3, 0, 0, 0, 0, 0, 0, 0 });
    hash.update("the");
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings(try std.mem.print(&buffer, "chain(words, stop {x:0>16})", .{hash.final()}), Chain(.{ a.Words, a.Stop(&.{"the"}) }).name);
    // The same letters cut elsewhere are another list.
    const names = [_][]const u8{
        a.Synonyms(&.{&.{ "ab", "c" }}).identity,
        a.Synonyms(&.{&.{ "a", "bc" }}).identity,
        a.Synonyms(&.{ &.{"ab"}, &.{"c"} }).identity,
    };
    for (names, 0..) |x, i| for (names[i + 1 ..]) |y| try testing.expect(!std.mem.eql(u8, x, y));
}

/// A stage that changes nothing, its identity as long as one may be beside
/// `words`.
const LongNamed = struct {
    pub const identity: []const u8 = &@as([Analyzer.max_name_bytes - "chain(words, )".len]u8, @splat('x'));

    pub fn map(term: []const u8, _: []u8) []const u8 {
        return term;
    }
};

test "the identities of a chain take all the bytes they may, and one declaration holds several chains" {
    const chains = .{
        Chain(.{ a.Words, LongNamed }),
        Chain(.{ a.Words, a.Casefold, a.Accents, a.Stop(&.{"the"}), a.Ngrams(2, 3) }),
        Chain(.{ a.Words, a.Casefold, a.Accents, a.Stop(&.{"of"}), a.EdgeNgrams(2, 9) }),
    };
    try expect.equal(@as(usize, Analyzer.max_name_bytes), chains[0].name.len);
    try expectTokens(chains[0], "tea", &.{token("tea", 0, 0, 3)});
    try expectTokens(chains[2], "Tea", &.{ token("te", 0, 0, 3), token("tea", 0, 0, 3), token("ea", 1, 0, 3) });
    try expectTokens(chains[3], "Tea", &.{ token("te", 0, 0, 3), token("tea", 0, 0, 3) });
}

test "a term longer than a chain's longest is cut to it on a code point" {
    const long: [Analyzer.token_bytes + 1]u8 = @splat('x');
    const memory = try testing.allocator.alignedAlloc(u8, Analyzer.alignment, Chain(.{ a.Whitespace, a.Accents, a.Casefold }).custom.bytes);
    defer testing.allocator.free(memory);
    var held: Analyzer.Tokens = .init(&Chain(.{ a.Whitespace, a.Accents, a.Casefold }).custom, memory, &long);
    try testing.expectEqualStrings(long[0..Analyzer.token_bytes], (try held.next()).?.term);
    var accented = long;
    // Two bytes over the end: neither is kept.
    accented[Analyzer.token_bytes - 1 ..][0..2].* = "\u{f8}".*;
    held = .init(&Chain(.{ a.Whitespace, a.Accents, a.Casefold }).custom, memory, &accented);
    try testing.expectEqualStrings(accented[0 .. Analyzer.token_bytes - 1], (try held.next()).?.term);
}

test "a piece of a word goes through every map and no other stage" {
    var out: [Analyzer.token_bytes]u8 = undefined;
    const C = Chain(.{ a.Words, a.Casefold, a.Accents, a.Stop(&.{"caf"}), a.EdgeNgrams(1, 2) });
    try testing.expectEqualStrings("caf", C.piece("CAF", &out).term);
    try testing.expectEqualStrings("ete", C.piece("\u{c9}t\u{e9}", &out).term);
    try expect.equal(Analyzer.Piece.several, C.piece("a b", &out));
    try expect.equal(Analyzer.Piece.none, C.piece("!", &out));
    try testing.expectEqualStrings("A", Chain(.{a.Words}).piece("A", &out).term);
    try testing.expectEqualStrings("a", Pipeline.piece(.words, "A", &out).term);
    try testing.expectEqualStrings("a", Pipeline.piece(.{ .custom = &C.custom }, "\u{c1}", &out).term);
}

/// Any text through chains of every part: tokens in order, inside the text,
/// their terms no longer than asked, and the same behind pointers.
fn keepsOrder(_: void, case: *shakedown.Case) anyerror!void {
    var buffer: [80]u8 = undefined;
    const pieces = [_][]const u8{ "a", "Z", "the", " ", "_", "\u{e9}", "e\u{301}", "\u{df}", "\u{3164}", "\u{65e5}", "\xff", "\xc3", ".", "9" };
    var len: usize = 0;
    for (0..gen.intRange(case.source, usize, 0, 24)) |_| {
        const p = pieces[gen.intRange(case.source, usize, 0, pieces.len - 1)];
        @memcpy(buffer[len..][0..p.len], p);
        len += p.len;
    }
    const text = buffer[0..len];
    inline for (.{
        Chain(.{ a.Words, a.Identifiers, a.Casefold, a.Accents, a.Stop(&.{"the"}), a.Synonyms(&.{&.{ "a", "z" }}) }),
        Chain(.{ a.Whitespace, a.Accents, a.Ngrams(1, 3), a.Casefold }),
        Chain(.{ a.Words, a.Identifiers, a.Synonyms(&.{&.{ "a", "Z" }}), a.Ngrams(2, 2) }),
        Chain(.{ a.Words, a.Identifiers, a.Casefold, a.EdgeNgrams(1, 2) }),
    }) |C| try inOrder(C, text, gen.intRange(case.source, usize, 1, 8));
}

fn inOrder(comptime C: type, text: []const u8, most: usize) !void {
    var term: [8]u8 = undefined;
    var direct: C.Iterator = .init(text, term[0..most]);
    const memory = try testing.allocator.alignedAlloc(u8, Analyzer.alignment, C.custom.bytes);
    defer testing.allocator.free(memory);
    var held: Analyzer.Tokens = .init(&C.custom, memory, text);
    while (direct.next()) |t| {
        try testing.expect(t.term.len > 0 and t.term.len <= most);
        while (try held.next()) |h| {
            // One whose first letter is longer than `most` is cut to nothing.
            if (!std.mem.startsWith(u8, h.term, t.term) or h.position != t.position) continue;
            try expect.equal(t.start, h.start);
            try expect.equal(t.end, h.end);
            break;
        } else return error.TestUnexpectedResult;
    }
}

test "any text through any chain gives tokens in order, inside it" {
    try shakedown.check(testing.allocator, {}, keepsOrder, .{ .seed = 0x6368_6169, .cases = 2000 });
}

const Page = struct {
    number: u64,
    body: []const u8,
    pub const probe = .{ .id = .number, .fields = .{ .body = .{ .text = .{
        .positions = true,
        .offsets = true,
        .stored = true,
        .analysis = Chain(.{ a.Words, a.Casefold, a.Accents, a.Stop(&.{"of"}), a.Synonyms(&.{&.{ "car", "automobile" }}) }),
    } } } };
};
const Pages = probe.Index(Page);

fn countOf(r: *const Pages.Reader, text: []const u8) !u64 {
    var q = try Pages.Query.parse(testing.allocator, text, .{});
    defer q.deinit();
    return r.count(io, &q);
}

test "a field of the caller's analysis is searched through it, merged and reopened" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    {
        const w = try Pages.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none, .merge = .{ .segments_per_tier = 2, .max_merge_at_once = 2, .floor_bytes = 1 } });
        defer w.deinit(io);
        for ([_][]const u8{ "The caf\u{e9} of cars", "Cafe car", "an AUTOMOBILE", "of of" }, 0..) |body, n| {
            try w.add(io, .{ .number = n, .body = body });
            _ = try w.commit(io);
        }
        while (try w.mergeStep(io)) |_| {}
    }
    const r = try Pages.openReader(testing.allocator, io, tmp.dir, .{});
    defer r.deinit();
    for ([_]struct { []const u8, u64 }{
        .{ "caf\u{e9}", 2 },
        .{ "CAFE", 2 },
        // A synonym, in a phrase as well.
        .{ "car", 2 },
        .{ "automobile", 2 },
        .{ "\"cafe automobile\"", 1 },
        // A stop word is a gap in a phrase, and alone is nothing.
        .{ "\"cafe of cars\"", 1 },
        .{ "\"cafe cars\"", 0 },
        .{ "of", 0 },
        // A prefix goes through the maps: accents, not synonyms.
        .{ "CAF\u{c9}*", 2 },
        .{ "\"cafe aut\"*", 1 },
        .{ "auto*", 2 },
        // A pattern reads the terms as they are.
        .{ "/caf./", 2 },
        .{ "/CAF./", 0 },
    }) |c| try expect.equal(c[1], try countOf(r, c[0]));
}

test "an index is not opened with another analysis than it was written with, and both are told" {
    const Other = struct {
        number: u64,
        body: []const u8,
        pub const probe = .{ .id = .number, .fields = .{ .body = .{ .text = .{
            .positions = true,
            .offsets = true,
            .stored = true,
            .analysis = Chain(.{ a.Words, a.Casefold }),
        } } } };
    };
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    {
        const w = try Pages.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none });
        defer w.deinit(io);
        _ = try w.commit(io);
    }
    var d: probe.OpenDiagnostics = .{};
    try expect.failure(error.SchemaMismatch, probe.Index(Other).openReader(testing.allocator, io, tmp.dir, .{ .diagnostics = &d }));
    try testing.expectEqualStrings(Schema.Of(Page).all[0].analysis.name(), d.mismatch.what.field.recorded.?.analysis);
    try testing.expectEqualStrings("chain(words, casefold)", d.mismatch.what.field.asked.?.analysis);
}

/// A tokenizer that reads its tokens out of the text: a position, a start and
/// an end, a byte each.
const Scripted = struct {
    pub const identity = "scripted";
    text: []const u8,
    at: usize = 0,

    pub fn init(text: []const u8) Scripted {
        return .{ .text = text };
    }

    pub fn next(s: *Scripted) ?Token {
        if (s.at + 3 > s.text.len) return null;
        defer s.at += 3;
        // 255 is the last position there is.
        const position: u32 = if (s.text[s.at] == 255) std.math.maxInt(u32) else s.text[s.at];
        return token("t", position, s.text[s.at + 1], s.text[s.at + 2]);
    }
};

const Script = struct {
    number: u64,
    body: []const []const u8,
    pub const probe = .{ .id = .number, .fields = .{ .body = .{ .text = .{ .positions = true, .offsets = true, .analysis = Chain(.{Scripted}) } } } };
};

test "a token out of order or out of the text is BadToken, and its document is not added" {
    const Scripts = probe.Index(Script);
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const w = try Scripts.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none });
    defer w.deinit(io);
    try w.add(io, .{ .number = 1, .body = &.{ &.{ 0, 0, 1, 0, 0, 1, 3, 2, 6 }, &.{ 0, 0, 3 } } });
    for ([_][]const []const u8{
        // A position, then a start, that goes back.
        &.{&.{ 1, 0, 1, 0, 0, 1 }},
        &.{&.{ 0, 1, 2, 1, 0, 1 }},
        // An end before its start, and one past the text.
        &.{&.{ 0, 2, 1 }},
        &.{&.{ 0, 0, 4 }},
        // A position with none after it, and in a second text.
        &.{&.{ 255, 0, 1 }},
        &.{ &.{ 0, 0, 1 }, &.{ 255, 0, 1 } },
    }) |body| {
        try expect.failure(error.BadToken, w.add(io, .{ .number = 2, .body = body }));
        try expect.failure(error.BadToken, w.update(io, .{ .number = 1, .body = body }));
    }
    try w.refresh(io);
    const r = try w.reader();
    defer r.deinit();
    var b: Scripts.Query.Builder = .init(testing.allocator);
    defer b.deinit();
    try testing.expect(try r.find(.fromRaw(1)) != null);
    try testing.expect(try r.find(.fromRaw(2)) == null);
    // A query's text goes through the same check.
    try expect.failure(error.Invalid, b.term(.body, &.{ 0, 0, 4 }));
    var d: probe.QueryDiagnostics = .{};
    try expect.failure(error.Invalid, Scripts.Query.parse(testing.allocator, "body:\"\x01\x02\x01\"", .{ .diagnostics = &d }));
    try expect.equal(probe.QueryProblem.bad_token, d.problem);
    try expect.equal(@as(usize, 5), d.offset);
}

test "a document whose analysis runs out of memory is not added" {
    var n: usize = 0;
    while (true) : (n += 1) {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .resize_fail_index = 0 });
        const w = try Pages.openWriter(failing.allocator(), io, tmp.dir, .{ .durability = .none });
        defer w.deinit(io);
        failing.fail_index = failing.alloc_index + n;
        const added = w.add(io, .{ .number = 1, .body = "a car of caf\u{e9}s" });
        failing.fail_index = std.math.maxInt(usize);
        if (added) |_| {} else |err| try expect.equal(error.OutOfMemory, err);
        try w.refresh(io);
        const r = try w.reader();
        defer r.deinit();
        try expect.equal(@as(u64, @intFromBool(!std.meta.isError(added))), try countOf(r, "automobile"));
        if (!std.meta.isError(added)) break;
    }
    try testing.expect(n > 5);
}
