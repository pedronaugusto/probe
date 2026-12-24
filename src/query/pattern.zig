//! A regex term query's pattern, made to read a text field's terms as the
//! field folds them, and compiled.
//!
//! A text field's terms are their NFKC_Casefold (`words.fold`). spectra's
//! case-insensitive mode matches by simple case-fold orbits, which agree
//! with NFKC_Casefold where a letter folds to one letter (`É` and `é`; `Σ`,
//! `σ` and `ς`; `Ж` and `ж`) and not where it folds to several or by a
//! compatibility mapping: `ß` folds to `ss`, `ﬁ` to `fi`, a fullwidth `Ａ`
//! to `a`. So the pattern's literal characters are folded as the field
//! folds its text, each written as the regex of what it folds to, and the
//! pattern is compiled case-insensitive on top, for what a literal fold does
//! not reach: classes, escapes and the ranges in them, where simple folding
//! is what a regex can say. Lucene folds a multi-term query through its
//! analyzer's normalization the same way.
//!
//! A keyword field's terms are its bytes as they are, and so is its pattern.
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");
const expect = @import("shakedown").expect;
const spectra = @import("spectra");
const xenoglyph = @import("xenoglyph");
const words = @import("../analysis/words.zig");

const Allocator = std.mem.Allocator;

/// How a pattern of a text field (`fold`) or a keyword field compiles.
pub fn options(fold: bool) spectra.Regex.Options {
    return .{ .syntax = .{ .case_insensitive = fold } };
}

/// A pattern a query holds: its source, and about how much memory a search
/// of it takes, every store it may use counted.
pub const Prepared = struct { source: []const u8, bytes: u64 };

/// `pattern` as a regex term query reads it, its source on `arena`: folded
/// for a text field (`fold`), as it is for a keyword field. `error.Invalid`
/// where it does not compile. It is compiled to know so, on memory of `gpa`
/// that is freed before this returns.
pub fn prepare(arena: Allocator, gpa: Allocator, pattern: []const u8, fold: bool) error{ Invalid, OutOfMemory }!Prepared {
    // An arena, as a search compiles on one: what it comes to is what the
    // compiled pattern takes there.
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const source = if (fold) try folded(scratch.allocator(), pattern) else pattern;
    const o = options(fold);
    const re = spectra.Regex.compile(scratch.allocator(), source, o) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Invalid, error.Unsupported, error.TooLarge => error.Invalid,
    };
    const compiled: u64 = scratch.queryCapacity();
    const steps: u64 = if (re.automaton() != null) o.limits.lazy_dfa.raw() else 0;
    return .{ .source = try arena.dupe(u8, source), .bytes = compiled + steps + re.cacheBytes() };
}

/// A unit this long takes no more characters, so a fold's buffer holds what
/// it writes.
const unit_bytes = 32;

/// What a unit folds to at most: 18 code points of 4 bytes for each it
/// reads.
const fold_bytes = unit_bytes * 18 * 4;

/// `pattern` with each literal character, and what composes with it after
/// it, written as the regex of its NFKC_Casefold; escapes, classes, group
/// heads and counted repetitions are copied as they are.
pub fn folded(arena: Allocator, pattern: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (at < pattern.len) {
        const c = pattern[at];
        const end = switch (c) {
            '\\' => escapeEnd(pattern, at),
            '[' => classEnd(pattern, at),
            '(' => if (at + 1 < pattern.len and pattern[at + 1] == '?') headEnd(pattern, at) else at + 1,
            '{' => if (std.mem.findScalarPos(u8, pattern, at, '}')) |close| close + 1 else pattern.len,
            else => if (c < 0x80 and !std.ascii.isAlphanumeric(c)) at + 1 else {
                at = try foldUnit(arena, &out, pattern, at);
                continue;
            },
        };
        try out.appendSlice(arena, pattern[at..end]);
        at = end;
    }
    return out.toOwnedSlice(arena);
}

/// Where the escape at `at` ends: `\p{..}`, `\x{..}` and `\u{..}` at their
/// brace, `\xHH` after its digits, any other after the byte it escapes.
fn escapeEnd(pattern: []const u8, at: usize) usize {
    if (at + 1 >= pattern.len) return pattern.len;
    const kind = pattern[at + 1];
    const braced = kind == 'p' or kind == 'P' or kind == 'x' or kind == 'u' or kind == 'U';
    if (braced and at + 2 < pattern.len and pattern[at + 2] == '{') return if (std.mem.findScalarPos(u8, pattern, at + 2, '}')) |close| close + 1 else pattern.len;
    if (kind == 'x') return @min(at + 4, pattern.len);
    if (kind == 'p' or kind == 'P') return @min(at + 3, pattern.len);
    // The escaped byte may begin a longer character: take it whole.
    const len = std.unicode.utf8ByteSequenceLength(kind) catch 1;
    return @min(at + 1 + len, pattern.len);
}

/// Where the class opened at `at` ends: after its `]`, nested classes and
/// escapes inside it read past, a `]` first in it (after any `^`) its own.
fn classEnd(pattern: []const u8, at: usize) usize {
    var i = at + 1;
    if (i < pattern.len and pattern[i] == '^') i += 1;
    if (i < pattern.len and pattern[i] == ']') i += 1;
    var depth: usize = 1;
    while (i < pattern.len) {
        switch (pattern[i]) {
            '\\' => {
                i = escapeEnd(pattern, i);
                continue;
            },
            '[' => depth += 1,
            ']' => {
                depth -= 1;
                if (depth == 0) return i + 1;
            },
            else => {},
        }
        i += 1;
    }
    return pattern.len;
}

/// Where the head of the group opened at `at` (a `(?`) ends: after its
/// flags and name, at the first `)`, `:` or `>`.
fn headEnd(pattern: []const u8, at: usize) usize {
    const close = std.mem.findAnyPos(u8, pattern, at + 2, "):>") orelse return pattern.len;
    return close + 1;
}

/// The unit at `at`, as the regex of its fold: a single character as
/// itself, anything else (several, or none) as a group, every ASCII byte
/// that is not a letter or a digit escaped. Returns where the unit ends.
fn foldUnit(arena: Allocator, out: *std.ArrayList(u8), pattern: []const u8, at: usize) Allocator.Error!usize {
    const end = unitEnd(pattern, at);
    const unit = pattern[at..end];
    // Bytes that are not UTF-8 are the compiler's to refuse.
    if (!std.unicode.utf8ValidateSlice(unit)) {
        try out.appendSlice(arena, unit);
        return end;
    }
    var buffer: [fold_bytes]u8 = undefined;
    const fold = words.fold(unit, &buffer);
    const one = fold.len > 0 and (std.unicode.utf8ByteSequenceLength(fold[0]) catch fold.len) == fold.len;
    if (!one) try out.appendSlice(arena, "(?:");
    for (fold) |b| {
        if (b < 0x80 and !std.ascii.isAlphanumeric(b)) try out.append(arena, '\\');
        try out.append(arena, b);
    }
    if (!one) try out.append(arena, ')');
    return end;
}

/// Where the unit at `at` ends: the literal character there and those after
/// it that fold together with it, the marks on it and each character that
/// composes with what comes before it, as a Hangul vowel does with its
/// consonant. A character that folds to nothing is passed over where one of
/// those follows it, and is a unit of its own where none does.
fn unitEnd(pattern: []const u8, at: usize) usize {
    var end = nextCodePoint(pattern, at);
    var next = end;
    while (next < pattern.len and next - at < unit_bytes) {
        // An ill-formed byte reads as U+FFFD, which composes with nothing.
        const d = xenoglyph.utf8.decode(pattern[next..]);
        next += d.len;
        if (xenoglyph.normalize.combiningClass(d.code_point) == 0) {
            var buffer: [18]u21 = undefined;
            const parts = xenoglyph.normalize.decompose(d.code_point, .nfkc_casefold, &buffer);
            if (parts.len == 0) continue;
            if (xenoglyph.normalize.combiningClass(parts[0]) == 0 and !composes(pattern[at..end], parts[0])) break;
        }
        end = next;
    }
    return end;
}

/// Whether `next` composes with the last character `unit` folds to.
fn composes(unit: []const u8, next: u21) bool {
    var buffer: [fold_bytes]u8 = undefined;
    const fold = words.fold(unit, &buffer);
    var last = fold.len;
    while (last > 0) {
        last -= 1;
        if (fold[last] & 0xC0 == 0x80) continue;
        return xenoglyph.normalize.compose(xenoglyph.utf8.decode(fold[last..]).code_point, next) != null;
    }
    return false;
}

/// Where the code point at `at` ends; an ill-formed subpart, after it.
fn nextCodePoint(pattern: []const u8, at: usize) usize {
    return at + xenoglyph.utf8.decode(pattern[at..]).len;
}

test "a pattern's literals fold as a text field's terms do, and its syntax stays" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        .{ "ÉCOLE", "école" },
        .{ "straße", "stra(?:ss)e" },
        .{ "ＡＢ+", "ab+" },
        .{ "e\u{301}cole", "école" },
        .{ "\\W[ÀÉ]\\p{Lu}(?i:Σ){2,3}", "\\W[ÀÉ]\\p{Lu}(?i:σ){2,3}" },
        .{ "a\u{AD}+", "a(?:)+" },
        .{ "e\u{AD}\u{301}+", "\u{E9}+" },
        // Characters of combining class 0 that compose: a Hangul vowel and
        // the consonant after it, a Bengali vowel sign.
        .{ "\u{1100}\u{1161}\u{11A8}+", "\u{AC01}+" },
        .{ "\u{AC00}\u{11A8}\u{1100}\u{1161}", "\u{AC01}\u{AC00}" },
        .{ "\u{FFA1}\u{FFC2}", "\u{AC00}" },
        .{ "\u{995}\u{9C7}\u{9BE}", "\u{995}\u{9CB}" },
        .{ "x\u{A0}y", "x\\ y" },
        .{ "\\xC9\\x{C9}", "\\xC9\\x{C9}" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case[1], try folded(a, case[0]));
}

test "a folded pattern compiles; one that does not read is refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "straße", "x\u{A0}y", "a\u{AD}+", "ＡＢ+", "ΣΟΦΙΑ.*" }) |p| _ = try prepare(a, std.testing.allocator, p, true);
    try expect.failure(error.Invalid, prepare(a, std.testing.allocator, "a(b", true));
    try expect.failure(error.Invalid, prepare(a, std.testing.allocator, "[z-a]", false));
}
