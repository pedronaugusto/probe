//! The rows of a fuzzy term against the whole edit table: for any two words
//! the same distance, and no branch left that leads to a word near enough.
const std = @import("std");
const shakedown = @import("shakedown");
const fuzzy = @import("query/fuzzy.zig");
const reference = @import("testing/reference.zig");

const testing = std.testing;
const expect = shakedown.expect;
const gen = shakedown.gen;

/// The edits from `word` to `term` by the rows, every row on the way within
/// reach when they are few enough.
fn distance(word: []const u8, term: []const u8, edits: u8) !?u8 {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const w: fuzzy.Word = try .of(arena.allocator(), word, edits);
    var row = w.start();
    var reached = w.reaches(&row);
    for (term) |byte| {
        row = w.step(&row, byte);
        reached = reached and w.reaches(&row);
    }
    const found = w.distance(&row);
    if (found != null) try testing.expect(reached);
    return found;
}

test "an edit is a letter added, dropped, changed or swapped with the next" {
    for ([_]struct { []const u8, []const u8, ?u8 }{
        .{ "merge", "merge", 0 },
        .{ "merge", "merges", 1 },
        .{ "merge", "mege", 1 },
        .{ "merge", "marge", 1 },
        .{ "merge", "emrge", 1 },
        .{ "merge", "emrg", 2 },
        .{ "merge", "mrg", 2 },
        .{ "merge", "mirror", null },
        // No part is edited twice: "ca" to "abc" is three edits, not a swap
        // and an addition between.
        .{ "ca", "abc", null },
        // A letter of two or three bytes is one edit.
        .{ "caf\u{e9}", "cafe", 1 },
        .{ "\u{65e5}\u{672c}", "\u{672c}\u{65e5}", 1 },
        .{ "", "ab", 2 },
        .{ "ab", "", 2 },
        .{ "", "abc", null },
        // Bytes of no letter are each their own.
        .{ "a\xff", "a\xfe", 1 },
        .{ "a\xc3", "a", 1 },
        .{ "a\xc3b", "a\xc3\xa9b", 1 },
    }) |c| try expect.equal(c[2], try distance(c[0], c[1], 2));
}

fn againstTable(_: void, case: *shakedown.Case) anyerror!void {
    const letters = [_][]const u8{ "a", "b", "\u{e9}", "\u{65e5}", "\u{1f600}" };
    var buffers: [2][64]u8 = undefined;
    var words: [2][]const u8 = undefined;
    const most = gen.intRange(case.source, usize, 1, 9);
    for (&buffers, &words) |*buffer, *word| {
        var len: usize = 0;
        for (0..gen.intRange(case.source, usize, 0, most)) |_| {
            const letter = letters[gen.intRange(case.source, usize, 0, letters.len - 1)];
            @memcpy(buffer[len..][0..letter.len], letter);
            len += letter.len;
        }
        word.* = buffer[0..len];
    }
    const edits = gen.intRange(case.source, u8, 0, fuzzy.most_edits);
    const want = try reference.editsBetween(testing.allocator, words[0], words[1]);
    try expect.equal(if (want <= edits) @as(?u8, @intCast(want)) else null, try distance(words[0], words[1], edits));
}

test "the rows give the distance the whole edit table gives, and reach every word within it" {
    try shakedown.check(testing.allocator, {}, againstTable, .{ .seed = 0x6675_7a7a, .cases = 20_000 });
}

fn anyBytes(_: void, case: *shakedown.Case) anyerror!void {
    var buffers: [2][12]u8 = undefined;
    const word = gen.bytesInto(case.source, &buffers[0]);
    const term = gen.bytesInto(case.source, &buffers[1]);
    // The same both ways, and none only between equal bytes.
    const found = try distance(word, term, 2);
    try expect.equal(found, try distance(term, word, 2));
    try expect.equal(found == 0, std.mem.eql(u8, word, term));
    try expect.equal(@as(?u8, 0), try distance(word, word, 0));
}

test "any bytes have a distance, the same both ways" {
    try shakedown.check(testing.allocator, {}, anyBytes, .{ .seed = 0x6279_7465, .cases = 5000 });
}
