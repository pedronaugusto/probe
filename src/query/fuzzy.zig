//! The terms within a few edits of a word: a walk of a segment's dictionary
//! that keeps, for each byte of its path, a row of the edit table, and
//! leaves a branch once no term below it can be near enough.
//!
//! An edit is a letter added, dropped, changed, or swapped with the next,
//! and no part of a word is edited twice (optimal string alignment). A
//! letter is a code point; a byte that is part of none is one of its own.
//!
//! The cell at letter `i` of a term and letter `j` of the word is the fewest
//! edits between what comes before both. It is at least `|i - j|`, so within
//! `most_edits` a row has `2 * most_edits + 1` cells that matter, and only
//! those are kept: a row costs the same however long the word.
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");
const aegis = @import("aegis");

const Allocator = std.mem.Allocator;

/// The most edits a fuzzy term allows.
pub const most_edits = 2;

const width = 2 * most_edits + 1;
/// More edits than are ever allowed: a cell holds no more.
const far = most_edits + 1;

/// The edits `word~` allows a word: none for one or two letters, one for
/// three to five, two for more.
pub fn editsFor(word: []const u8) u2 {
    var letters: Letters = .{};
    var n: usize = 0;
    for (word) |byte| n += letters.take(byte).len;
    n += @intFromBool(letters.rest() != null);
    return if (n <= 2) 0 else if (n <= 5) 1 else 2;
}

/// A letter, as its bytes, the first the lowest: two are the same when their
/// bytes are.
const Letter = u32;

/// Bytes cut into letters as they come.
const Letters = struct {
    /// The bytes of a letter begun, and how many more it has.
    begun: Letter = 0,
    held: u3 = 0,
    more: u2 = 0,

    /// The letters that `byte` ends: the one begun, when `byte` is not of it,
    /// and its own.
    fn take(l: *Letters, byte: u8) Ended {
        var out: Ended = .{};
        if (l.more > 0) {
            if (byte & 0xC0 == 0x80) {
                l.begun |= @as(Letter, byte) << (@as(u5, l.held) * 8);
                l.held += 1;
                l.more -= 1;
                if (l.more == 0) out.add(l.end());
                return out;
            }
            out.add(l.end());
        }
        const more: u2 = switch (byte) {
            0xC2...0xDF => 1,
            0xE0...0xEF => 2,
            0xF0...0xF4 => 3,
            else => 0,
        };
        if (more == 0) {
            out.add(byte);
            return out;
        }
        l.* = .{ .begun = byte, .held = 1, .more = more };
        return out;
    }

    /// The letter begun and not ended, at the end of the bytes.
    fn rest(l: Letters) ?Letter {
        return if (l.more > 0) l.begun else null;
    }

    fn end(l: *Letters) Letter {
        const letter = l.begun;
        l.* = .{};
        return letter;
    }

    const Ended = struct {
        letters: [2]Letter = undefined,
        len: u2 = 0,

        fn add(e: *Ended, letter: Letter) void {
            e.letters[e.len] = letter;
            e.len += 1;
        }

        fn slice(e: *const Ended) []const Letter {
            return e.letters[0..e.len];
        }
    };
};

/// The rows that a path's bytes lead to: all that the next byte needs.
pub const Row = struct {
    /// The cells of the last letter ended, and of the one before it: the
    /// middle one is on the diagonal.
    cells: [width]u8,
    before: [width]u8,
    /// The last letter, and how many have ended.
    last: Letter = 0,
    count: usize = 0,
    letters: Letters = .{},
};

/// A word whose neighbours are sought.
pub const Word = struct {
    letters: []const Letter,
    edits: u8,

    /// `bytes`, its neighbours within `edits`, on `arena`.
    pub fn of(arena: Allocator, bytes: []const u8, edits: u8) Allocator.Error!Word {
        aegis.assert.invariant(edits <= most_edits, "a tree's fuzzy terms allow two edits at most");
        var out: std.ArrayList(Letter) = .empty;
        try out.ensureTotalCapacity(arena, bytes.len);
        var letters: Letters = .{};
        for (bytes) |byte| {
            const ended = letters.take(byte);
            out.appendSliceAssumeCapacity(ended.slice());
        }
        if (letters.rest()) |letter| out.appendAssumeCapacity(letter);
        return .{ .letters = out.items, .edits = edits };
    }

    /// The row of no letter: the word's first letters, each added.
    pub fn start(w: Word) Row {
        var row: Row = .{ .cells = @splat(far), .before = @splat(far) };
        for (row.cells[most_edits..], 0..) |*cell, j| {
            if (j <= w.letters.len) cell.* = @intCast(j);
        }
        return row;
    }

    /// The row after one more byte.
    pub fn step(w: Word, from: *const Row, byte: u8) Row {
        var row = from.*;
        const ended = row.letters.take(byte);
        for (ended.slice()) |letter| w.push(&row, letter);
        return row;
    }

    /// Whether a term that goes on from `row` may be within the edits. A
    /// row's least cell never falls as letters are added: one past the edits
    /// stays past them.
    pub fn reaches(w: Word, row: *const Row) bool {
        return std.mem.min(u8, &row.cells) <= w.edits;
    }

    /// The edits between the word and the term that ends at `row`, or null
    /// when they are more than it allows.
    pub fn distance(w: Word, row: *const Row) ?u8 {
        var at = row.*;
        if (at.letters.rest()) |letter| w.push(&at, letter);
        const least = at.count -| most_edits;
        if (w.letters.len < least or w.letters.len > at.count + most_edits) return null;
        const cell = at.cells[w.letters.len + most_edits - at.count];
        return if (cell <= w.edits) cell else null;
    }

    /// The edits between the word and `term`, or null when they are more than
    /// it allows.
    pub fn near(w: Word, term: []const u8) ?u8 {
        var row = w.start();
        for (term) |byte| {
            row = w.step(&row, byte);
            if (!w.reaches(&row)) return null;
        }
        return w.distance(&row);
    }

    fn push(w: Word, row: *Row, letter: Letter) void {
        const i = row.count + 1;
        var cells: [width]u8 = @splat(far);
        for (&cells, 0..) |*cell, c| {
            // The letter of the word this cell is at.
            if (i + c < most_edits) continue;
            const j = i + c - most_edits;
            if (j > w.letters.len) break;
            if (j == 0) {
                cell.* = @intCast(@min(i, far));
                continue;
            }
            const here = w.letters[j - 1];
            var least = row.cells[c] + @intFromBool(here != letter);
            if (c + 1 < width) least = @min(least, row.cells[c + 1] + 1);
            if (c > 0) least = @min(least, cells[c - 1] + 1);
            if (i > 1 and j > 1 and here == row.last and w.letters[j - 2] == letter) least = @min(least, row.before[c] + 1);
            cell.* = @min(least, far);
        }
        row.before = row.cells;
        row.cells = cells;
        row.last = letter;
        row.count = i;
    }
};
