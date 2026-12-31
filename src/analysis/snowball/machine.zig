//! Runs a stemmer written in Snowball (`Program.zig`). Each of its commands
//! becomes a function at compile time, so nothing of the program is read
//! while a word is stemmed but the tables of its texts.
//!
//! A command goes through or fails. One that fails may leave the cursor
//! anywhere: whoever goes on after it puts it back. Backwards, a place is
//! kept as its distance from the word's end, since what is deleted there
//! moves the rest.
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");
const Program = @import("Program.zig");
const parse = @import("parse.zig").parse;

const Index = Program.Index;
const none = Program.none;

/// The longest word that is stemmed, in bytes. A longer one stays as it is.
pub const max_word = 255;
/// The room a word has to grow in.
pub const room = 512;

/// The stemmer whose source is `source`.
pub fn Stemmer(comptime source: []const u8) type {
    const program = comptime read: {
        @setEvalBranchQuota(1_000_000_000);
        var program: Program = .{ .source = source };
        parse(&program) catch |err| @compileError("probe: a stemmer's source does not read: " ++ @errorName(err));
        break :read program;
    };
    return struct {
        /// The stem of `word`, in `out`, or null where there is none: the word
        /// is too long, it outgrew its room, or nothing is left of it.
        pub fn stem(word: []const u8, out: *[room]u8) ?[]const u8 {
            if (word.len > max_word) return null;
            var m: Machine = .{ .text = out, .len = word.len, .limit = word.len, .ket = word.len };
            @memcpy(out[0..word.len], word);
            _ = run(&m, comptime program.routines[program.main]) catch |err| switch (err) {
                error.Stopped => return null,
            };
            return if (m.len == 0) null else out[0..m.len];
        }

        /// A slice that is none, or a word with no room left: the word is
        /// given up.
        const Stopped = error{Stopped};

        const Machine = struct {
            text: *[room]u8,
            /// Of the whole word.
            len: usize,
            cursor: usize = 0,
            /// Where it ends forwards, and backwards.
            limit: usize,
            low: usize = 0,
            /// The slice.
            bra: usize = 0,
            ket: usize,
            integers: [program.integer_count]i32 = @splat(0),
            flags: [program.flag_count]bool = @splat(false),
            strings: [program.string_count]String = @splat(.{}),
            /// What the last look into each table found.
            found: [program.table_count]u16 = undefined,

            const String = struct {
                bytes: [room]u8 = undefined,
                len: usize = 0,
            };

            fn save(m: *const Machine, comptime back: bool) usize {
                return if (back) m.limit - m.cursor else m.cursor;
            }

            /// Never past either end, whatever was deleted since.
            fn restore(m: *Machine, comptime back: bool, saved: usize) void {
                m.cursor = if (back) m.limit -| saved else @min(saved, m.limit);
            }

            /// The bytes from the cursor to the limit it goes to.
            fn rest(m: *const Machine, comptime back: bool) []const u8 {
                return if (back) m.text[@min(m.low, m.cursor)..m.cursor] else m.text[m.cursor..m.limit];
            }

            fn move(m: *Machine, comptime back: bool, by: usize) void {
                if (back) m.cursor -= by else m.cursor += by;
            }

            /// Goes past `text` where it is next.
            fn past(m: *Machine, comptime back: bool, text: []const u8) bool {
                const ahead = m.rest(back);
                const there = if (back) std.mem.endsWith(u8, ahead, text) else std.mem.startsWith(u8, ahead, text);
                if (there) m.move(back, text.len);
                return there;
            }

            /// Puts `with` in the place of what is from `start` to `end`.
            fn replace(m: *Machine, start: usize, end: usize, with: []const u8) Stopped!void {
                const left = m.len - (end - start);
                if (left + with.len > room) return error.Stopped;
                const to = start + with.len;
                if (to != end) {
                    @memmove(m.text[to .. left + with.len], m.text[end..m.len]);
                    m.limit = m.limit - (end - start) + with.len;
                    if (m.cursor >= end) {
                        m.cursor = m.cursor - (end - start) + with.len;
                    } else if (m.cursor > start) m.cursor = start;
                    m.len = left + with.len;
                }
                @memcpy(m.text[start..to], with);
            }

            fn replaceSlice(m: *Machine, with: []const u8) Stopped!void {
                if (m.bra > m.ket or m.ket > m.limit) return error.Stopped;
                try m.replace(m.bra, m.ket, with);
                m.ket = m.bra + with.len;
            }

            /// Puts `text` in at the cursor, which goes past it or stays
            /// before it.
            fn insert(m: *Machine, text: []const u8, goes_after: bool) Stopped!void {
                const at = m.cursor;
                try m.replace(at, at, text);
                if (!goes_after) m.cursor = at;
                if (at <= m.ket) {
                    m.ket += text.len;
                    if (at <= m.bra) m.bra += text.len;
                }
            }
        };

        fn run(m: *Machine, comptime at: Index) Stopped!bool {
            const node = comptime program.nodes[at];
            const back = node.back;
            const saved = m.save(back);
            switch (comptime node.does) {
                .all => {
                    comptime var child = node.first;
                    inline while (child != none) : (child = comptime program.nodes[child].next) if (!try run(m, child)) return false;
                },
                .either => {
                    comptime var child = node.first;
                    inline while (child != none) : (child = comptime program.nodes[child].next) {
                        if (try run(m, child)) return true;
                        m.restore(back, saved);
                    }
                    return false;
                },
                .both => {
                    comptime var child = node.first;
                    inline while (child != none) : (child = comptime program.nodes[child].next) {
                        if (child != node.first) m.restore(back, saved);
                        if (!try run(m, child)) return false;
                    }
                },
                .not => {
                    if (try run(m, node.first)) return false;
                    m.restore(back, saved);
                },
                .would => {
                    if (!try run(m, node.first)) return false;
                    m.restore(back, saved);
                },
                .do => {
                    _ = try run(m, node.first);
                    m.restore(back, saved);
                },
                .attempt => if (!try run(m, node.first)) m.restore(back, saved),
                .fail => {
                    _ = try run(m, node.first);
                    return false;
                },
                .repeat => _ = try again(m, node.first, back),
                .times => {
                    var left = valueOf(m, node.left, back);
                    while (left > 0) : (left -= 1) if (!try run(m, node.first)) return false;
                },
                .at_least => {
                    const least = valueOf(m, node.left, back);
                    return try again(m, node.first, back) >= least;
                },
                .go_to, .go_past => while (true) {
                    const here = m.save(back);
                    const there = try run(m, node.first);
                    if (!there or node.does == .go_to) m.restore(back, here);
                    if (there) return true;
                    if (!hop(m, back, 1)) return false;
                },
                .backwards => {
                    m.low = m.cursor;
                    m.cursor = m.limit;
                    if (!try run(m, node.first)) return false;
                    m.cursor = @min(m.low, m.limit);
                },
                .within => {
                    if (!try run(m, node.first)) return false;
                    // Forwards the end may move, and the limit with it.
                    const past_it = if (back) m.low else m.limit - m.cursor;
                    if (back) m.low = m.cursor else m.limit = m.cursor;
                    m.restore(back, saved);
                    const through = try run(m, comptime program.nodes[node.first].next);
                    if (back) m.low = past_it else m.limit += past_it;
                    return through;
                },

                .text => return m.past(back, comptime constant(node.text)),
                .string => {
                    const string = &m.strings[node.named];
                    return m.past(back, string.bytes[0..string.len]);
                },
                .letter, .other_letter => {
                    const next = letterAt(m.rest(back), back) orelse return false;
                    if (Group(node.named).has(next.cp) != (node.does == .letter)) return false;
                    m.move(back, next.len);
                },
                .call => return run(m, comptime program.routines[node.named]),
                .hop => return hop(m, back, valueOf(m, node.left, back)),
                .to_mark => {
                    const mark = std.math.cast(usize, valueOf(m, node.left, back)) orelse return error.Stopped;
                    if (if (back) m.cursor < mark else m.cursor > mark) return false;
                    if (mark > m.limit or (back and mark < m.low)) return error.Stopped;
                    m.cursor = mark;
                },
                .to_limit => m.cursor = if (back) m.low else m.limit,
                .slice_from => if (back) {
                    m.ket = m.cursor;
                } else {
                    m.bra = m.cursor;
                },
                .slice_to => if (back) {
                    m.bra = m.cursor;
                } else {
                    m.ket = m.cursor;
                },

                .replace => try m.replaceSlice(comptime constant(node.text)),
                .replace_string => {
                    const string = &m.strings[node.named];
                    try m.replaceSlice(string.bytes[0..string.len]);
                },
                .keep => {
                    if (m.bra > m.ket or m.ket > m.limit) return error.Stopped;
                    const string = &m.strings[node.named];
                    string.len = m.ket - m.bra;
                    @memcpy(string.bytes[0..string.len], m.text[m.bra..m.ket]);
                },
                .insert, .attach => try m.insert(comptime constant(node.text), (node.does == .insert) != back),
                .insert_string, .attach_string => {
                    const string = &m.strings[node.named];
                    try m.insert(string.bytes[0..string.len], (node.does == .insert_string) != back);
                },

                .pass => {},
                .refuse => return false,
                .set => m.flags[node.named] = true,
                .unset => m.flags[node.named] = false,
                .is_set => return m.flags[node.named],
                .assign => m.integers[node.named] = valueOf(m, node.left, back),
                .add => m.integers[node.named] +|= valueOf(m, node.left, back),
                .subtract => m.integers[node.named] -|= valueOf(m, node.left, back),
                .equal => return valueOf(m, node.left, back) == valueOf(m, node.right, back),
                .unequal => return valueOf(m, node.left, back) != valueOf(m, node.right, back),
                .less => return valueOf(m, node.left, back) < valueOf(m, node.right, back),
                .at_most => return valueOf(m, node.left, back) <= valueOf(m, node.right, back),

                .look => m.found[node.named] = try look(m, node.named) orelse return false,
                .among => {
                    const action = if (node.left != none) m.found[node.named] else try look(m, node.named) orelse return false;
                    comptime var child = node.first;
                    comptime var number: u16 = 1;
                    inline while (child != none) : ({
                        child = comptime program.nodes[child].next;
                        number += 1;
                    }) if (action == number) return run(m, child);
                },
            }
            return true;
        }

        /// Runs a command until it fails, and says how often it went through.
        fn again(m: *Machine, comptime at: Index, comptime back: bool) Stopped!i32 {
            var times: i32 = 0;
            while (true) : (times += 1) {
                const saved = m.save(back);
                if (try run(m, at)) continue;
                m.restore(back, saved);
                return times;
            }
        }

        fn hop(m: *Machine, comptime back: bool, letters: i32) bool {
            if (letters < 0) return false;
            for (0..@intCast(letters)) |_| m.move(back, (letterAt(m.rest(back), back) orelse return false).len);
            return true;
        }

        fn valueOf(m: *const Machine, comptime at: Index, comptime back: bool) i32 {
            const sum = comptime program.sums[at];
            return switch (comptime sum.is) {
                .number => sum.number,
                .integer => m.integers[sum.named],
                .cursor => @intCast(m.cursor),
                .limit => @intCast(if (back) m.low else m.limit),
                .letters => {
                    var count: i32 = 0;
                    for (m.text[0..m.len]) |byte| count += @intFromBool(!isWithin(byte));
                    return count;
                },
                .negated => 0 -| valueOf(m, sum.left, back),
                .sum => valueOf(m, sum.left, back) +| valueOf(m, sum.right, back),
                .difference => valueOf(m, sum.left, back) -| valueOf(m, sum.right, back),
            };
        }

        /// The number of the command that goes with the longest text of `table`
        /// that is next, 0 where it has none, and past that text; null where
        /// none is next.
        fn look(m: *Machine, comptime table: Index) Stopped!?u16 {
            const T = Cases(table);
            const saved = m.save(T.back);
            const ahead = m.rest(T.back);
            var low: usize = 0;
            var high: usize = T.cases.len;
            // The first that comes after what is ahead. Any that is next is one
            // the last before it begins with, or is that one.
            while (low < high) {
                const middle = low + (high - low) / 2;
                if (T.isAfter(T.cases[middle], ahead)) high = middle else low = middle + 1;
            }
            var at: u16 = if (low == 0) none else @intCast(low - 1);
            while (at != none) {
                const case = T.cases[at];
                if (T.isNext(case, ahead)) {
                    m.move(T.back, case.len);
                    if (case.gate == 0) return case.action;
                    const after = m.save(T.back);
                    inline for (T.gates, 1..) |gate, number| if (case.gate == number) {
                        if (try run(m, comptime program.routines[gate])) {
                            m.restore(T.back, after);
                            return case.action;
                        }
                    };
                    m.restore(T.back, saved);
                }
                at = case.shorter;
            }
            return null;
        }

        /// The texts of one table as they are looked through.
        fn Cases(comptime table: Index) type {
            const from = program.tables[table];
            const all = program.cases[from.cases.start..from.cases.end];
            return struct {
                const back = from.back;

                const Case = struct { start: u16, len: u8, gate: u8, action: u16, shorter: u16 };

                /// The routines that a text may ask for too.
                const gates: []const Index = found: {
                    var found: []const Index = &.{};
                    for (all) |case| {
                        if (case.gate != none and std.mem.findScalar(Index, found, case.gate) == null) found = found ++ .{case.gate};
                    }
                    break :found found;
                };

                const texts = joined: {
                    @setEvalBranchQuota(1_000_000);
                    var len: usize = 0;
                    for (all) |case| len += case.text.len;
                    var joined: [len]u8 = undefined;
                    var at: usize = 0;
                    for (all) |case| {
                        @memcpy(joined[at..][0..case.text.len], program.textOf(case.text));
                        at += case.text.len;
                    }
                    break :joined joined;
                };

                const cases = made: {
                    @setEvalBranchQuota(1_000_000);
                    var made: [all.len]Case = undefined;
                    var at: usize = 0;
                    for (&made, all) |*to, case| {
                        const gate = if (case.gate == none) 0 else 1 + std.mem.findScalar(Index, gates, case.gate).?;
                        to.* = .{ .start = at, .len = case.text.len, .gate = gate, .action = case.action, .shorter = case.shorter };
                        at += case.text.len;
                    }
                    break :made made;
                };

                /// Whether the text comes after `ahead`, both as they are read.
                fn isAfter(case: Case, ahead: []const u8) bool {
                    const text = texts[case.start..][0..case.len];
                    for (0..@min(text.len, ahead.len)) |i| {
                        const one = if (back) text[text.len - 1 - i] else text[i];
                        const other = if (back) ahead[ahead.len - 1 - i] else ahead[i];
                        if (one != other) return one > other;
                    }
                    return text.len > ahead.len;
                }

                fn isNext(case: Case, ahead: []const u8) bool {
                    const text = texts[case.start..][0..case.len];
                    return if (back) std.mem.endsWith(u8, ahead, text) else std.mem.startsWith(u8, ahead, text);
                }
            };
        }

        /// The letters of one grouping, a bit each from the first to the last.
        fn Group(comptime group: Index) type {
            const range = program.groups[group];
            const letters = program.letters[range.start..range.end];
            const least = letters[0];
            const span = letters[letters.len - 1] - least + 1;
            return struct {
                const bits = made: {
                    var made: [(span + 7) / 8]u8 = @splat(0);
                    for (letters) |cp| made[(cp - least) / 8] |= 1 << ((cp - least) % 8);
                    break :made made;
                };

                fn has(cp: u21) bool {
                    if (cp < least or cp - least >= span) return false;
                    const at = cp - least;
                    return bits[at / 8] >> @intCast(at % 8) & 1 != 0;
                }
            };
        }

        /// The bytes of a text of the program, on their own.
        fn constant(comptime text: Program.Text) []const u8 {
            const bytes = program.textOf(text)[0..text.len].*;
            return &bytes;
        }
    };
}

const Letter = struct { cp: u21, len: usize };

/// The letter that `text` begins with, or backwards ends with. A byte that is
/// no part of one is a letter of its own.
fn letterAt(text: []const u8, comptime back: bool) ?Letter {
    if (text.len == 0) return null;
    const first = if (back) text[text.len - 1] else text[0];
    if (first < 0x80) return .{ .cp = first, .len = 1 };
    var len: usize = 1;
    if (back) {
        while (len < @min(4, text.len) and isWithin(text[text.len - len])) len += 1;
    } else len = std.unicode.utf8ByteSequenceLength(first) catch 1;
    const cp = if (len > text.len) null else std.unicode.utf8Decode(if (back) text[text.len - len ..] else text[0..len]) catch null;
    return if (cp) |found| .{ .cp = found, .len = len } else .{ .cp = first, .len = 1 };
}

/// Whether a byte is inside a letter, after its first.
fn isWithin(byte: u8) bool {
    return byte & 0xc0 == 0x80;
}
