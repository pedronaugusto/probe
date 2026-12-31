//! Stemmers: each language's on words of Snowball's own lists, what a word may
//! not be stemmed, a field indexed and searched by stems, and sources that are
//! refused.
const std = @import("std");
const shakedown = @import("shakedown");
const probe = @import("probe.zig");
const machine = @import("analysis/snowball/machine.zig");
const Program = @import("analysis/snowball/Program.zig");
const parse = @import("analysis/snowball/parse.zig").parse;

const testing = std.testing;
const expect = shakedown.expect;
const gen = shakedown.gen;
const io = testing.io;
const a = probe.analysis;

fn expectStem(comptime language: a.Language, word: []const u8, stem: []const u8) !void {
    var out: [a.token_bytes]u8 = undefined;
    try testing.expectEqualStrings(stem, a.Stem(language).map(word, &out));
}

/// Words and their stems, of github.com/snowballstem/snowball-data.
fn wordsOf(comptime language: a.Language) []const [2][]const u8 {
    return switch (language) {
        .arabic => &.{ .{ "فتذرفان", "تذرف" }, .{ "وتأثرهم", "تاثر" } },
        .armenian => &.{ .{ "վերստեղծվեց", "վերստեղծ" }, .{ "ձիթենու", "ձիթեն" } },
        .basque => &.{ .{ "flotatzen", "flo" }, .{ "kalitate", "kali" } },
        .catalan => &.{ .{ "cafeïna", "cafein" }, .{ "elimina", "elim" } },
        .czech => &.{ .{ "samicím", "samik" }, .{ "dekorace", "dekorak" } },
        .danish => &.{ .{ "udfundet", "udfund" }, .{ "opstillet", "opstil" } },
        .dutch => &.{ .{ "inslagen", "inslaag" }, .{ "arrestaties", "arresteer" } },
        .earlymodernenglish => &.{ .{ "hartie", "harti" }, .{ "peggy's", "peggi" } },
        .english => &.{ .{ "reposes", "repos" }, .{ "paucity", "pauciti" }, .{ "thirty", "thirti" } },
        .esperanto => &.{ .{ "ekmilitis", "ekmilit" }, .{ "instrumenta", "instrument" } },
        .estonian => &.{ .{ "ettenähtud", "ettenäh" }, .{ "rikkuda", "riku" } },
        .finnish => &.{ .{ "hyödyntäviä", "hyödyntäv" }, .{ "maapallo", "maapalo" } },
        .french => &.{ .{ "prolonger", "prolong" }, .{ "réfléchir", "réflech" }, .{ "d'autres", "autr" } },
        .german => &.{ .{ "hämmerten", "hammert" }, .{ "selbsttätige", "selbsttat" } },
        .greek => &.{ .{ "μισούσαν", "μισ" }, .{ "κινήσεών", "κινησ" } },
        .hindi => &.{ .{ "राजगुरू", "राजगुर" }, .{ "गुंजा", "गुंज" } },
        .hungarian => &.{ .{ "megrendelést", "megrendelés" }, .{ "almáknak", "alma" } },
        .indonesian => &.{ .{ "penyisiran", "sisir" }, .{ "kesetiaan", "setia" } },
        .irish => &.{ .{ "mbaisleach", "baisleach" }, .{ "ghruagach", "gruagach" } },
        .italian => &.{ .{ "disarmate", "disarm" }, .{ "un'amicizia", "amiciz" } },
        .lithuanian => &.{ .{ "žemina", "žemin" }, .{ "pačių", "pat" } },
        .nepali => &.{ .{ "आउछेस्", "आउ" }, .{ "मोड्छिन्", "मोड्" } },
        .norwegian => &.{ .{ "første", "først" }, .{ "vinner", "vinn" } },
        .persian => &.{ .{ "امان‌نامه", "اماننامه" }, .{ "پئوریا", "پیوریا" } },
        .polish => &.{ .{ "przekroczyć", "przekroczyc" }, .{ "powiecie", "powi" } },
        .portuguese => &.{ .{ "comparar", "compar" }, .{ "existência", "existent" } },
        .romanian => &.{ .{ "schimbând", "schimb" }, .{ "pesimiști", "pesimist" } },
        .russian => &.{ .{ "медленно", "медлен" }, .{ "жёсткость", "жесткост" } },
        .serbian => &.{ .{ "glupavi", "glupav" }, .{ "inženjerstva", "inženerstv" } },
        .sesotho => &.{ .{ "lehlakore", "hlakore" }, .{ "albania", "albani" } },
        .spanish => &.{ .{ "recuperar", "recuper" }, .{ "cándida", "cand" } },
        .swedish => &.{ .{ "strömmen", "strömm" }, .{ "värdslig", "värds" } },
        .tamil => &.{ .{ "செலுத்தாமல்", "செலும்" }, .{ "செல்லின்", "செல்" } },
        .turkish => &.{ .{ "ayırmasını", "ayırma" }, .{ "açıldığını", "açıldık" } },
        .ukrainian => &.{ .{ "вікіпедій", "вікіпед" }, .{ "авіаносець", "авіаносц" } },
        .yiddish => &.{ .{ "באַצעטלט", "באצעט" }, .{ "אַרומגערײדט", "ארומרײד" } },
    };
}

test "a word is its stem in each language" {
    inline for (comptime std.enums.values(a.Language)) |language| {
        for (wordsOf(language)) |pair| try expectStem(language, pair[0], pair[1]);
    }
}

test "a word stays as it is where it has no stem, and is cut between two letters" {
    // A typographic apostrophe is the plain one, of what is left too.
    try expectStem(.english, "anna\u{2019}s", "anna");
    // Nothing would be left of this one.
    try expectStem(.english, "\u{2019}", "\u{2019}");
    try expectStem(.english, "sky", "sky");
    const many: [252]u8 = @splat('a');
    const long = many ++ "ing";
    try expectStem(.english, long, &many);
    try expectStem(.english, "a" ++ long, "a" ++ long);
    var out: [2]u8 = undefined;
    try testing.expectEqualStrings("h", a.Stem(.swedish).map("h\u{e4}star", &out));
}

fn anyWord(_: void, case: *shakedown.Case) anyerror!void {
    const alphabets = [_][]const []const u8{
        &.{ "a", "e", "i", "n", "r", "s", "t", "g", "d", "l", "u", "y", "m", "'" },
        &.{ "\u{430}", "\u{435}", "\u{438}", "\u{43e}", "\u{43d}", "\u{442}", "\u{44c}", "\u{44f}", "\u{451}" },
        &.{ "\u{627}", "\u{644}", "\u{62a}", "\u{645}", "\u{648}", "\u{646}", "\u{64a}", "\u{647}" },
        &.{ "\x80", "\xc3", "\xff", "\xe0", "a", "\u{3b1}", "\u{3c2}" },
    };
    const letters = alphabets[gen.intRange(case.source, usize, 0, alphabets.len - 1)];
    var buffer: [machine.max_word + 8]u8 = undefined;
    var len: usize = 0;
    for (0..gen.intRange(case.source, usize, 0, 140)) |_| {
        const letter = letters[gen.intRange(case.source, usize, 0, letters.len - 1)];
        if (len + letter.len > buffer.len) break;
        @memcpy(buffer[len..][0..letter.len], letter);
        len += letter.len;
    }
    const word = buffer[0..len];
    const ill = !std.unicode.utf8ValidateSlice(word);
    inline for (.{ .arabic, .english, .german, .greek, .indonesian, .russian, .serbian, .turkish }) |language| {
        var out: [a.token_bytes]u8 = undefined;
        const stem = a.Stem(language).map(word, &out);
        try testing.expect(stem.len <= machine.room and (stem.len == 0) == (word.len == 0));
        try testing.expect(ill or std.unicode.utf8ValidateSlice(stem));
    }
}

test "fuzz: any bytes have a stem, well-formed where they are" {
    try shakedown.check(testing.allocator, {}, anyWord, .{ .seed = 0x7374656d, .cases = 3000 });
}

const Letter = struct {
    number: u64,
    body: []const u8,
    pub const probe = .{ .id = .number, .fields = .{ .body = .{ .text = .{
        .positions = true,
        .analysis = a.Chain(.{ a.Words, a.Casefold, a.Stop(&.{"the"}), a.Stem(.english), a.Accents }),
    } } } };
};

test "a word finds the documents that have another form of it, by its start and in a phrase too" {
    const Letters = probe.Index(Letter);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const w = try Letters.openWriter(testing.allocator, io, tmp.dir, .{ .durability = .none });
        defer w.deinit(io);
        for ([_][]const u8{ "The houses were flying", "Housing the caf\u{e9}s", "A fly on the wall" }, 0..) |body, n| try w.add(io, .{ .number = n, .body = body });
        _ = try w.commit(io);
    }
    const r = try Letters.openReader(testing.allocator, io, tmp.dir, .{});
    defer r.deinit();
    for ([_]struct { []const u8, u64 }{
        .{ "house", 2 },
        .{ "HOUSES", 2 },
        .{ "flies", 2 },
        .{ "flying", 2 },
        .{ "cafe", 1 },
        .{ "\"house were flies\"", 1 },
        .{ "\"house flies\"", 0 },
        // The start of a word is stemmed as a word is.
        .{ "houses*", 2 },
        .{ "hou*", 2 },
        // Only a pattern reads the stems themselves.
        .{ "housi*", 0 },
        .{ "/hous/", 2 },
        .{ "/house/", 0 },
    }) |c| {
        var q = try Letters.Query.parse(testing.allocator, c[0], .{});
        defer q.deinit();
        try expect.equal(c[1], try r.count(io, &q));
    }
}

fn expectRefused(wanted: anyerror, source: []const u8) !void {
    const program = try testing.allocator.create(Program);
    defer testing.allocator.destroy(program);
    program.* = .{ .source = source };
    try expect.failure(wanted, parse(program));
}

test "a stemmer's source that does not say one thing whole is refused" {
    const start = "externals ( stem ) integers ( n ) booleans ( b ) groupings ( g ) stringescapes {} define g 'a' ";
    try expectRefused(error.Syntax, "");
    try expectRefused(error.Syntax, start);
    for ([_][]const u8{
        "define stem as",
        "define stem as (",
        "define stem as ( 'a )",
        "define stem as ( 'a{' )",
        "define stem as ( 'a{\n b}' )",
        "define stem as ( '{U+zz}' )",
        "define stem as n",
        "define stem as 3",
        "define stem as ( $n + 1 )",
        "define stem as ( $(n < ) )",
        "define stem as ( n -> )",
        "define stem as ( among ( ) )",
        "define stem as ( among ( (next) 'a' ) )",
        "define stem as ( among ( 'a' 'a' ) )",
        "define stem as ( substring substring )",
        "define stem as ( substring )",
        "define stem as ( backwards ( backwards next ) )",
        "define stem as next define stem as next",
        "define stem as next /* and on",
        "define g g define stem as next",
        "define stem as next ;",
        "backwardmode ( define stem as next )",
    }) |rest| {
        const source = try std.mem.concat(testing.allocator, u8, &.{ start, rest });
        defer testing.allocator.free(source);
        try expectRefused(error.Syntax, source);
    }
    for ([_][]const u8{
        "define stem as other",
        "define stem as ( set n )",
        "define stem as non b",
        "define stem as ( '{x}' )",
        "routines ( r ) define stem as r",
    }) |rest| {
        const source = try std.mem.concat(testing.allocator, u8, &.{ start, rest });
        defer testing.allocator.free(source);
        try expectRefused(error.UnknownName, source);
    }
}
