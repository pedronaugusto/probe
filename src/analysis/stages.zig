//! The parts of an analysis probe has (`chain.zig`): two tokenizers and the
//! stages after them. What a language or a program decides, a list of words
//! or a length, is the caller's to give.
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");
const aegis = @import("aegis");
const xenoglyph = @import("xenoglyph");
const Analyzer = @import("../Analyzer.zig");
const words = @import("words.zig");
const identifier = @import("identifier.zig");
const snowball = @import("snowball.zig");

const Token = Analyzer.Token;

/// A tokenizer: Unicode words (UAX #29), a run of space and punctuation
/// between them none.
pub const Words = struct {
    pub const identity = "words";

    inner: words.Words,
    position: u32 = 0,

    pub fn init(text: []const u8) Words {
        return .{ .inner = .init(text) };
    }

    pub fn next(w: *Words) ?Token {
        const word = w.inner.next() orelse return null;
        const position = w.position;
        w.position += 1;
        return .{ .term = word.bytes, .position = position, .start = word.start, .end = word.end };
    }
};

/// A tokenizer: what stands between white space (Unicode's White_Space),
/// punctuation and all.
pub const Whitespace = struct {
    pub const identity = "whitespace";

    text: []const u8,
    at: usize = 0,
    position: u32 = 0,

    pub fn init(text: []const u8) Whitespace {
        return .{ .text = text };
    }

    pub fn next(w: *Whitespace) ?Token {
        while (w.at < w.text.len) {
            const d = xenoglyph.utf8.decode(w.text[w.at..]);
            if (!isSpace(d.code_point)) break;
            w.at += d.len;
        }
        if (w.at == w.text.len) return null;
        const start = w.at;
        while (w.at < w.text.len) {
            const d = xenoglyph.utf8.decode(w.text[w.at..]);
            if (isSpace(d.code_point)) break;
            w.at += d.len;
        }
        const position = w.position;
        w.position += 1;
        return .{ .term = w.text[start..w.at], .position = position, .start = @intCast(start), .end = @intCast(w.at) };
    }

    fn isSpace(cp: u21) bool {
        if (cp < 0x80) return std.ascii.isWhitespace(@intCast(cp));
        for (xenoglyph.properties.whiteSpaceRanges()) |range| if (cp >= range[0] and cp <= range[1]) return true;
        return false;
    }
};

/// A stage: each term's NFKC_Casefold, so `Straße` and `STRASSE` are one.
pub const Casefold = struct {
    pub const identity = "casefold";

    pub fn map(term: []const u8, out: []u8) []const u8 {
        return words.fold(term, out);
    }
};

/// A stage: Latin and Greek letters without their accents, so `café` is
/// `cafe`. Only what Unicode decomposes to a letter and its marks changes:
/// `ø` and `đ` are letters of their own and stay. In other scripts a mark is
/// part of the letter, and is kept.
pub const Accents = struct {
    pub const identity = "accents";

    pub fn map(term: []const u8, out: []u8) []const u8 {
        if (words.ascii(term)) return term;
        var len: usize = 0;
        var at: usize = 0;
        // Whether the last letter was of a script that loses its marks.
        var bare = false;
        while (at < term.len) {
            const d = xenoglyph.utf8.decode(term[at..]);
            const bytes = term[at..][0..d.len];
            at += d.len;
            if (xenoglyph.generalCategory(d.code_point) == .nonspacing_mark) {
                if (bare) continue;
            } else bare = switch (xenoglyph.script(d.code_point)) {
                .latin, .greek => true,
                else => false,
            };
            if (!bare or bytes.len == 1) {
                if (len + bytes.len > out.len) return out[0..len];
                @memcpy(out[len..][0..bytes.len], bytes);
                len += bytes.len;
                continue;
            }
            var parts: [18]u21 = undefined;
            for (xenoglyph.normalize.decompose(d.code_point, .nfd, &parts)) |cp| {
                if (xenoglyph.generalCategory(cp) == .nonspacing_mark) continue;
                var encoded: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &encoded) catch aegis.assert.never("a decomposition holds only scalar values");
                if (len + n > out.len) return out[0..len];
                @memcpy(out[len..][0..n], encoded[0..n]);
                len += n;
            }
        }
        return out[0..len];
    }
};

/// The languages probe has a stemmer for.
pub const Language = enum {
    arabic,
    armenian,
    basque,
    catalan,
    czech,
    danish,
    dutch,
    /// English as it was written from about 1500 to 1700.
    earlymodernenglish,
    english,
    esperanto,
    estonian,
    finnish,
    french,
    german,
    greek,
    hindi,
    hungarian,
    indonesian,
    irish,
    italian,
    lithuanian,
    nepali,
    norwegian,
    persian,
    polish,
    portuguese,
    romanian,
    russian,
    serbian,
    sesotho,
    spanish,
    swedish,
    tamil,
    turkish,
    ukrainian,
    yiddish,
};

/// A stage: each term's stem, so `houses`, `housing` and `house` are one
/// term, `hous`. A stem is no word, and is not to be shown. The stemmers are
/// Snowball's, version 3.2.1 (snowballstem.org), one for a language.
///
/// They read words as they are written in lower case, so this comes after
/// `Casefold`; they know a language's accents, so it comes before `Accents`.
/// A `Stop` before it has the words as they are, one after it their stems.
/// A typographic apostrophe (U+2019) is read as the plain one.
///
/// A prefix in a query is stemmed too: what `hous*` and `houses*` find are
/// stems, and `housi*` is no stem and finds nothing. A word of more than 255
/// bytes, and one the stemmer would leave nothing of, stays as it is.
pub fn Stem(comptime language: Language) type {
    const program = @field(snowball.programs, @tagName(language));
    return struct {
        pub const identity = "stem " ++ @tagName(language) ++ " " ++ program.source;

        const Stemmer = snowball.Stemmer(program);

        pub fn map(term: []const u8, out: []u8) []const u8 {
            var plain: [snowball.max_word]u8 = undefined;
            var stem: [snowball.room]u8 = undefined;
            const word = withPlainApostrophes(term, &plain) orelse return term;
            const cut = words.cut(Stemmer.stem(word, &stem) orelse return term, out.len);
            @memcpy(out[0..cut.len], cut);
            return out[0..cut.len];
        }
    };
}

/// `term` with each U+2019 as `'`, in `out` where there is one; null where it
/// is longer than any word that is stemmed.
fn withPlainApostrophes(term: []const u8, out: *[snowball.max_word]u8) ?[]const u8 {
    if (term.len > out.len) return null;
    const typographic = "\u{2019}";
    if (std.mem.find(u8, term, typographic) == null) return term;
    const len = std.mem.replacementSize(u8, term, typographic, "'");
    _ = std.mem.replace(u8, term, typographic, "'", out);
    return out[0..len];
}

/// A stage: a word with parts is also each part, `parseSpan` also `parse` and
/// `span`. The parts take consecutive positions from the word's own, which
/// the whole word shares with its first part, so a phrase of parts finds the
/// identifier, and the next word's position follows the last part's. It reads
/// the case of the letters, so it comes before `Casefold`, straight after the
/// tokenizer. A part's bytes in the text are its own; after a stage that made
/// a term longer or shorter than its word, they are its word's.
///
/// This is Lucene's shape for an original kept beside its parts, with no
/// token graph: a query's text goes through the same analysis, so its
/// phrases meet the field's through the parts.
pub const Identifiers = struct {
    pub const identity = "identifiers";

    pub fn Over(comptime Inner: type) type {
        return struct {
            const Self = @This();

            inner: Inner,
            /// The positions the parts have taken past their words'.
            shift: u32 = 0,
            /// The word whose parts are being given, the parts left and the
            /// position the next part takes.
            within: ?Within = null,

            /// A word whose parts are being given.
            pub const Within = struct {
                word: Token,
                parts: identifier.Parts,
                position: u32,
            };

            pub fn init(inner: Inner) Self {
                return .{ .inner = inner };
            }

            pub fn next(s: *Self) ?Token {
                if (s.within) |*w| {
                    if (w.parts.next()) |part| {
                        const position = w.position;
                        w.position +|= 1;
                        var token = w.word;
                        token.term = w.word.term[part.start..part.end];
                        token.position = position;
                        // A term of another length is not the text's bytes.
                        if (w.word.term.len == w.word.end -| w.word.start) {
                            token.start = w.word.start + part.start;
                            token.end = w.word.start + part.end;
                        }
                        return token;
                    }
                    s.within = null;
                }
                var word = s.inner.next() orelse return null;
                word.position +|= s.shift;
                const parts = identifier.count(word.term);
                if (parts > 0) {
                    s.within = .{ .word = word, .parts = .init(word.term), .position = word.position };
                    s.shift +|= parts - 1;
                }
                return word;
            }
        };
    }
};

/// A stage: drops the terms of `list`, each written as the stage meets it,
/// folded where a `Casefold` comes before. Its place stays empty, so a phrase
/// still knows the distance across it.
pub fn Stop(comptime list: []const []const u8) type {
    const dropped: std.StaticStringMap(void) = .initComptime(keys: {
        @setEvalBranchQuota(quotaOf(list.len));
        var keys: [list.len]struct { []const u8 } = undefined;
        for (&keys, list) |*key, term| key.* = .{term};
        break :keys keys;
    });
    return struct {
        pub const identity = "stop " ++ hashOf(&.{list});

        pub fn Over(comptime Inner: type) type {
            return struct {
                inner: Inner,

                pub fn init(inner: Inner) @This() {
                    return .{ .inner = inner };
                }

                pub fn next(s: *@This()) ?Token {
                    while (s.inner.next()) |token| if (!dropped.has(token.term)) return token;
                    return null;
                }
            };
        }
    };
}

/// A stage: a term of one of `groups` is also every other of its group, at
/// its place: `Synonyms(&.{&.{ "car", "automobile" }})`. Each is one term,
/// written as the stage meets it, and of one group.
pub fn Synonyms(comptime groups: []const []const []const u8) type {
    const Place = struct { group: u32, member: u32 };
    const Key = struct { []const u8, Place };
    const places: std.StaticStringMap(Place) = .initComptime(keys: {
        var n: usize = 0;
        for (groups) |group| n += group.len;
        @setEvalBranchQuota(quotaOf(n));
        var keys: [n]Key = undefined;
        var at: usize = 0;
        for (groups, 0..) |group, g| for (group, 0..) |term, m| {
            keys[at] = .{ term, .{ .group = g, .member = m } };
            at += 1;
        };
        std.mem.sortUnstable(Key, &keys, {}, struct {
            fn lessThan(_: void, a: Key, b: Key) bool {
                return std.mem.lessThan(u8, a[0], b[0]);
            }
        }.lessThan);
        for (keys[@min(n, 1)..], 0..) |key, i| if (std.mem.eql(u8, key[0], keys[i][0])) @compileError("probe: the synonym \"" ++ key[0] ++ "\" is given twice");
        break :keys keys;
    });
    return struct {
        pub const identity = "synonyms " ++ hashOf(groups);

        pub fn Over(comptime Inner: type) type {
            return struct {
                inner: Inner,
                /// The token whose group is being given, and the member next.
                within: ?struct { token: Token, place: Place, next: u32 = 0 } = null,

                pub fn init(inner: Inner) @This() {
                    return .{ .inner = inner };
                }

                pub fn next(s: *@This()) ?Token {
                    if (comptime groups.len == 0) return s.inner.next();
                    if (s.within) |*w| {
                        const group = groups[w.place.group];
                        if (w.next == w.place.member) w.next += 1;
                        if (w.next < group.len) {
                            var token = w.token;
                            token.term = group[w.next];
                            w.next += 1;
                            return token;
                        }
                        s.within = null;
                    }
                    const token = s.inner.next() orelse return null;
                    if (places.get(token.term)) |place| s.within = .{ .token = token, .place = place };
                    return token;
                }
            };
        }
    };
}

/// A stage: every run of `min` to `max` letters (code points) of a term, in
/// its place, so that a piece from the middle of a word finds it. A run is
/// at the position of its first letter, the longest last; a term shorter
/// than `min` is given whole. The words after follow. A token that lies over
/// the one before it, as a part of an identifier or a synonym does, gives
/// none. Each run's bytes in the text are its word's.
pub fn Ngrams(comptime min: usize, comptime max: usize) type {
    return Runs(min, max, false);
}

/// A stage: the first `min` to `max` letters (code points) of a term, in its
/// place and at its position, the longest last, so that the start of a word
/// finds it as any term does. A term shorter than `min`, and one longer than
/// `max` after its runs, is given whole. Each run's bytes in the text are its
/// word's.
pub fn EdgeNgrams(comptime min: usize, comptime max: usize) type {
    return Runs(min, max, true);
}

fn Runs(comptime min: usize, comptime max: usize, comptime edge: bool) type {
    if (min == 0 or min > max) @compileError("probe: an n-gram has at least one letter, and `min` is at most `max`");
    return struct {
        pub const identity = std.fmt.comptimePrint("{s} {d} {d}", .{ if (edge) "edge ngrams" else "ngrams", min, max });

        pub fn Over(comptime Inner: type) type {
            return struct {
                const Self = @This();

                inner: Inner,
                within: ?Within = null,
                /// The positions the runs have taken past their words'.
                shift: u32 = 0,
                /// Where the last word that gave runs ends in the text.
                covered: u32 = 0,

                pub fn init(inner: Inner) Self {
                    return .{ .inner = inner };
                }

                pub fn next(s: *Self) ?Token {
                    while (true) {
                        if (s.within) |*w| {
                            if (w.next()) |token| return token;
                            s.shift +|= w.steps;
                            s.within = null;
                        }
                        var word = s.inner.next() orelse return null;
                        if (!edge) {
                            if (word.start < s.covered) continue;
                            s.covered = word.end;
                        }
                        word.position +|= s.shift;
                        const to = after(word.term, 0, min) orelse return word;
                        s.within = .{ .word = word, .to = to };
                    }
                }
            };
        }

        /// The runs of a word at least `min` letters long.
        const Within = struct {
            word: Token,
            /// The next run, in bytes of the term, and its letters.
            from: usize = 0,
            to: usize,
            letters: usize = min,
            /// The letters before its first.
            steps: u32 = 0,
            done: bool = false,

            fn next(w: *Within) ?Token {
                if (w.done) return null;
                const term = w.word.term;
                var token = w.word;
                token.term = term[w.from..w.to];
                token.position +|= w.steps;
                const longer = if (w.letters < max) after(term, w.to, 1) else null;
                if (longer) |to| {
                    w.to = to;
                    w.letters += 1;
                } else if (edge) {
                    // The whole of a word longer than its longest run.
                    w.done = w.to == term.len;
                    w.to = term.len;
                } else {
                    w.from += xenoglyph.utf8.decode(term[w.from..]).len;
                    if (after(term, w.from, min)) |to| {
                        w.to = to;
                        w.letters = min;
                        w.steps +|= 1;
                    } else w.done = true;
                }
                return token;
            }
        };

        /// Where the `n` letters of `term` from `from` on end, or null when
        /// it has fewer.
        fn after(term: []const u8, from: usize, n: usize) ?usize {
            var at = from;
            for (0..n) |_| {
                if (at == term.len) return null;
                at += xenoglyph.utf8.decode(term[at..]).len;
            }
            return at;
        }
    };
}

/// The branches that sorting `n` words at compile time may take.
fn quotaOf(n: usize) u32 {
    return @intCast(1000 + 200 * n * (std.math.log2_int(usize, n + 1) + 1));
}

/// Sixteen hex digits that stand for `groups` in a stage's identity: FNV-1a
/// of each group's length and each term's length and bytes.
fn hashOf(comptime groups: []const []const []const u8) []const u8 {
    var bytes: usize = 0;
    for (groups) |group| {
        for (group) |term| bytes += term.len + 8;
    }
    @setEvalBranchQuota(1000 + 100 * (bytes + 8 * groups.len));
    var hash: std.hash.Fnv1a_64 = .init();
    for (groups) |group| {
        hash.update(&lengthOf(group.len));
        for (group) |term| {
            hash.update(&lengthOf(term.len));
            hash.update(term);
        }
    }
    return std.fmt.comptimePrint("{x:0>16}", .{hash.final()});
}

fn lengthOf(n: usize) [8]u8 {
    var out: [8]u8 = undefined;
    std.mem.writeInt(u64, &out, n, .little);
    return out;
}
