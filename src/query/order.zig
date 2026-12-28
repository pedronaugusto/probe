//! Hits in the order of several keys: the score, a numeric field's value, a
//! keyword's text.
//!
//! Inside a segment every key is a number. A keyword's column holds the
//! places of its terms in the segment's dictionary, which rise with their
//! bytes. Between segments places say nothing, so where a key is a text each
//! segment gives its own best, and the lists are joined by the texts of the
//! two hits compared, read back from the dictionaries: one text a hit given,
//! not one a hit matched.
//!
//! A key is held so that the least ranks first: as it is going up, and its
//! complement going down. A place `p` is held as `2p + 1`, so a text that a
//! segment does not hold, the one a page ended at, has the even number
//! between its neighbours.
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");
const aegis = @import("aegis");
const Schema = @import("../Schema.zig");
const Reader = @import("../Reader.zig");
const segment = @import("../segment.zig");

const Allocator = std.mem.Allocator;
const columns = segment.columns;

pub const Error = error{ Corrupt, OutOfMemory };

/// A document a query matched: its segment's place in the snapshot, its
/// doc id there and its score.
pub const Hit = struct {
    segment: u32,
    doc: u32,
    score: f32,

    /// Whether `a` ranks before `b`: a higher score, or an equal one
    /// earlier in the snapshot.
    pub fn before(a: Hit, b: Hit) bool {
        if (a.score != b.score) return a.score > b.score;
        return a.earlier(b);
    }

    fn earlier(a: Hit, b: Hit) bool {
        if (a.segment != b.segment) return a.segment < b.segment;
        return a.doc < b.doc;
    }
};

/// What hits are ordered by.
pub const Key = union(enum) {
    /// Highest first.
    score,
    /// By the column of the field at `field`, lowest first or highest, a
    /// document with no value last either way. One with several stands by its
    /// lowest, or its highest when that is first.
    column: struct { field: u32, descending: bool = false },
};

/// Whether `keys` say no more than the score.
pub fn byScore(keys: []const Key) bool {
    return keys.len == 0 or (keys.len == 1 and keys[0] == .score);
}

/// A hit's value of a key, the least first.
const Value = struct {
    absent: bool,
    value: u64,

    fn of(v: u64, descending: bool) Value {
        return .{ .absent = false, .value = if (descending) ~v else v };
    }

    const none: Value = .{ .absent = true, .value = 0 };

    fn order(a: Value, b: Value) std.math.Order {
        if (a.absent != b.absent) return if (b.absent) .lt else .gt;
        return std.math.order(a.value, b.value);
    }
};

const Row = struct {
    hit: Hit,
    values: []Value,

    /// Whether `a` ranks before `b`, a row of its segment, or of any where no
    /// key is a text.
    fn before(_: void, a: Row, b: Row) bool {
        for (a.values, b.values) |x, y| switch (x.order(y)) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        };
        return a.hit.earlier(b.hit);
    }
};

/// A key's column in the segment entered.
const Column = struct {
    cursor: columns.ValuesCursor,
    /// The terms of a keyword there: every place is below it.
    terms: u64,
};

/// Gathers the best hits, a segment at a time. Everything it holds is on its
/// arena, and grows with `top` and the segments, not with what matches.
pub const Sorter = struct {
    a: Allocator,
    snapshot: *const Reader,
    keys: []const Key,
    /// Whether a key is a text.
    texts: bool,
    top: usize,
    /// The hit that ended the page before, with its keys as the segment
    /// entered holds them, and by key its text.
    after: ?Row = null,
    after_texts: [][]const u8 = &.{},
    /// By key; of the score, nothing.
    columns: []Column,
    candidate: []Value,
    /// The best of the segment entered, or of every one where no key is a
    /// text: a heap, the worst on top.
    heap: std.ArrayList(Row) = .empty,
    /// The best of the segments left, in order.
    best: []Row = &.{},
    /// Room for keys that a hit no longer held left.
    spare: std.ArrayList([]Value) = .empty,

    /// For the `top` best hits of `snapshot` by `keys`, those after `after`,
    /// a document of the snapshot.
    pub fn init(a: Allocator, snapshot: *const Reader, keys: []const Key, top: usize, after: ?Hit) Error!Sorter {
        aegis.assert.invariant(top > 0, "a search asks for a hit at least");
        var s: Sorter = .{
            .a = a,
            .snapshot = snapshot,
            .keys = keys,
            .texts = for (keys) |k| {
                if (isText(snapshot, k)) break true;
            } else false,
            .top = top,
            .columns = try a.alloc(Column, keys.len),
            .candidate = try a.alloc(Value, keys.len),
        };
        const hit = after orelse return s;
        try s.enterColumns(hit.segment);
        const row: Row = .{ .hit = hit, .values = try a.alloc(Value, keys.len) };
        try s.valuesOf(hit, row.values);
        s.after_texts = try a.alloc([]const u8, keys.len);
        for (keys, row.values, s.after_texts) |k, v, *text| {
            text.* = if (isText(snapshot, k) and !v.absent) try s.textOf(k, hit.segment, v, try a.alloc(u8, snapshot.options.term_bytes)) else "";
        }
        s.after = row;
        return s;
    }

    fn isText(snapshot: *const Reader, key: Key) bool {
        return switch (key) {
            .score => false,
            .column => |c| snapshot.schema[c.field].kind == .keyword,
        };
    }

    /// Goes to the segment at `place`, whose hits are added next.
    pub fn enter(s: *Sorter, place: u32) Error!void {
        try s.enterColumns(place);
        const after = s.after orelse return;
        if (after.hit.segment == place) return s.valuesOf(after.hit, after.values);
        for (s.keys, s.after_texts, after.values) |k, text, *v| {
            if (!isText(s.snapshot, k) or v.absent) continue;
            const field = try s.snapshot.segments[place].read().dictionary.field(k.column.field);
            const rank = if (field) |f| try f.keys.rank(text) else null;
            // No more keys than bytes, so the double is a `u64`.
            v.* = .of(if (rank) |r| (std.math.mul(u64, r.before, 2) catch return error.Corrupt) | @intFromBool(r.held) else 0, k.column.descending);
        }
    }

    fn enterColumns(s: *Sorter, place: u32) Error!void {
        const read = s.snapshot.segments[place].read();
        for (s.keys, s.columns) |k, *c| switch (k) {
            .score => {},
            .column => |by| c.* = .{
                .cursor = .init(read.valuesOf(by.field)),
                .terms = if (!isText(s.snapshot, k)) 0 else if (try read.dictionary.field(by.field)) |f| f.terms else 0,
            },
        };
    }

    /// The keys of `hit`, of the segment entered, into `out`.
    fn valuesOf(s: *Sorter, hit: Hit, out: []Value) Error!void {
        const read = s.snapshot.segments[hit.segment].read();
        for (s.keys, s.columns, out) |k, *c, *o| o.* = switch (k) {
            .score => .of(Schema.columnValue(@as(f64, hit.score)), true),
            .column => |by| value: {
                if (!read.has(by.field, hit.doc)) break :value .none;
                const v = try c.cursor.extreme(hit.doc, if (by.descending) .greatest else .least) orelse break :value .none;
                if (!isText(s.snapshot, k)) break :value .of(v, by.descending);
                if (v >= c.terms) return error.Corrupt;
                break :value .of(2 * v + 1, by.descending);
            },
        };
    }

    /// The text that `v`, a key `k` of the segment at `place`, stands for, in
    /// `buffer`.
    fn textOf(s: *const Sorter, k: Key, place: u32, v: Value, buffer: []u8) Error![]const u8 {
        const held = if (k.column.descending) ~v.value else v.value;
        const field = try s.snapshot.segments[place].read().dictionary.field(k.column.field) orelse return error.Corrupt;
        return field.keys.keyOf(held >> 1, buffer);
    }

    /// A hit of the segment entered.
    pub fn add(s: *Sorter, hit: Hit) Error!void {
        try s.valuesOf(hit, s.candidate);
        const row: Row = .{ .hit = hit, .values = s.candidate };
        if (s.after) |after| if (!Row.before({}, after, row)) return;
        const items = s.heap.items;
        if (items.len == s.top) {
            if (!Row.before({}, row, items[0])) return;
            items[0].hit = hit;
            @memcpy(items[0].values, s.candidate);
            s.down();
            return;
        }
        const values = s.spare.pop() orelse try s.a.alloc(Value, s.keys.len);
        @memcpy(values, s.candidate);
        try s.heap.append(s.a, .{ .hit = hit, .values = values });
        var i = s.heap.items.len - 1;
        while (i > 0) {
            const parent = (i - 1) / 2;
            if (!Row.before({}, s.heap.items[parent], s.heap.items[i])) break;
            std.mem.swap(Row, &s.heap.items[parent], &s.heap.items[i]);
            i = parent;
        }
    }

    /// Moves the hit on top down to its place: a parent ranks after its
    /// children.
    fn down(s: *Sorter) void {
        const items = s.heap.items;
        var i: usize = 0;
        while (true) {
            var worst = i;
            for ([_]usize{ 2 * i + 1, 2 * i + 2 }) |child| {
                if (child < items.len and Row.before({}, items[worst], items[child])) worst = child;
            }
            if (worst == i) return;
            std.mem.swap(Row, &items[i], &items[worst]);
            i = worst;
        }
    }

    /// Ends the segment entered.
    pub fn leave(s: *Sorter) Error!void {
        if (!s.texts or s.heap.items.len == 0) return;
        std.mem.sortUnstable(Row, s.heap.items, {}, Row.before);
        var one: Side = try .init(s, s.best);
        var two: Side = try .init(s, s.heap.items);
        const out = try s.a.alloc(Row, @min(s.top, s.best.len + s.heap.items.len));
        for (out) |*o| {
            const side = if (one.ended() or (!two.ended() and two.before(&one))) &two else &one;
            o.* = side.rows[side.at];
            side.at += 1;
            try side.load();
        }
        // What was not taken leaves its keys to the hits after it.
        for ([_]*const Side{ &one, &two }) |side| for (side.rows[side.at..]) |row| try s.spare.append(s.a, row.values);
        s.best = out;
        s.heap.clearRetainingCapacity();
    }

    /// The best hits, in order, which the caller frees with `gpa`; the
    /// sorter is then spent.
    pub fn finish(s: *Sorter, gpa: Allocator) Allocator.Error![]Hit {
        if (!s.texts) std.mem.sortUnstable(Row, s.heap.items, {}, Row.before);
        const rows = if (s.texts) s.best else s.heap.items;
        const out = try gpa.alloc(Hit, rows.len);
        for (rows, out) |row, *o| o.* = row.hit;
        return out;
    }
};

/// One of two lists being joined: hits in order, the next one's texts held.
const Side = struct {
    sorter: *const Sorter,
    rows: []const Row,
    at: usize = 0,
    /// By key, the next hit's text in the buffer; of one that is no text,
    /// nothing.
    texts: [][]const u8,
    buffers: [][]u8,

    fn init(s: *const Sorter, rows: []const Row) Error!Side {
        const side: Side = .{ .sorter = s, .rows = rows, .texts = try s.a.alloc([]const u8, s.keys.len), .buffers = try s.a.alloc([]u8, s.keys.len) };
        for (s.keys, side.buffers) |k, *buffer| buffer.* = try s.a.alloc(u8, if (Sorter.isText(s.snapshot, k)) s.snapshot.options.term_bytes else 0);
        try side.load();
        return side;
    }

    fn ended(side: *const Side) bool {
        return side.at == side.rows.len;
    }

    fn load(side: *const Side) Error!void {
        if (side.ended()) return;
        const row = side.rows[side.at];
        for (side.sorter.keys, row.values, side.texts, side.buffers) |k, v, *text, buffer| {
            text.* = if (buffer.len > 0 and !v.absent) try side.sorter.textOf(k, row.hit.segment, v, buffer) else "";
        }
    }

    /// Whether this list's next hit ranks before the other's.
    fn before(side: *const Side, other: *const Side) bool {
        const a = side.rows[side.at];
        const b = other.rows[other.at];
        for (side.sorter.keys, a.values, b.values, side.texts, other.texts) |k, x, y, s, t| {
            const order = if (!Sorter.isText(side.sorter.snapshot, k) or x.absent or y.absent)
                x.order(y)
            else if (k.column.descending) std.mem.order(u8, t, s) else std.mem.order(u8, s, t);
            switch (order) {
                .lt => return true,
                .gt => return false,
                .eq => {},
            }
        }
        return a.hit.earlier(b.hit);
    }
};
