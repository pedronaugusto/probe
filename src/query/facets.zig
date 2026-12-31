//! How many of the documents a query matches have each value of a field, and
//! how many a value in each range: what a page lists beside its hits.
//!
//! The documents are walked once for all that is asked, and never scored.
//! Every count is exact. A field's numbers are counted in a map of the
//! numbers met. A keyword's column holds the places of its terms in the
//! segment's dictionary, so a segment's count is an array by place. Between
//! segments places say nothing: the segments' terms are met in the order of
//! their bytes and those alike summed, each term that was counted read back
//! once. In one segment only the terms given are read back.
//!
//! A document counts once for a value or a range however many of its values
//! are that one or lie in it: each count keeps the last document it took.
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");
const aegis = @import("aegis");
const Tree = @import("Tree.zig");
const exec = @import("exec.zig");
const Schema = @import("../Schema.zig");
const Limits = @import("../Limits.zig");
const Reader = @import("../Reader.zig");
const segment = @import("../segment.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const columns = segment.columns;

/// What is counted of one field, one with a column.
pub const Ask = struct {
    /// The field's place in the schema.
    field: u32,
    /// The most values to give.
    top: u32,
    /// Null for a range that nothing lies in.
    ranges: []const ?Schema.Bounds,
};

/// A value of a field: a keyword's text, or a number as its column has it.
pub const Value = union(enum) {
    text: []const u8,
    number: u64,

    fn before(a: Value, b: Value) bool {
        return switch (a) {
            .text => |t| std.mem.lessThan(u8, t, b.text),
            .number => |n| n < b.number,
        };
    }
};

pub const Valued = struct {
    value: Value,
    documents: u64,

    /// Whether `a` is given before `b`: more documents, or as many and the
    /// lesser value.
    fn before(_: void, a: Valued, b: Valued) bool {
        if (a.documents != b.documents) return a.documents > b.documents;
        return a.value.before(b.value);
    }
};

/// What was counted of one field.
pub const Found = struct {
    /// The documents that have a value in it.
    documents: u64 = 0,
    /// How many values they have between them; 0 where none were asked for.
    distinct: u64 = 0,
    values: []Valued = &.{},
    /// By range, as asked.
    ranges: []u64 = &.{},
};

/// The live documents of `snapshot` that match `root`, and into `out` what
/// `asks` asks of them, on `arena`.
pub fn count(gpa: Allocator, arena: Allocator, io: Io, snapshot: *const Reader, root: *const Tree.Node, limits: Limits, asks: []const Ask, out: []Found) exec.Error!u64 {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const counters = try a.alloc(Counter, asks.len);
    for (asks, counters, out) |ask, *c, *found| {
        found.* = .{ .ranges = try arena.alloc(u64, ask.ranges.len) };
        @memset(found.ranges, 0);
        c.* = .{
            .ask = ask,
            .kind = snapshot.schema[ask.field].value,
            .found = found,
            .met = try a.alloc(u64, ask.ranges.len),
        };
        @memset(c.met, 0);
    }
    var tally: Tally = .{ .a = a, .snapshot = snapshot, .counters = counters };
    try exec.visit(gpa, io, snapshot, root, limits, &tally);
    for (counters) |*c| {
        if (c.ask.top == 0) continue;
        if (c.kind == .bytes) try c.nameTerms(a, arena, io, snapshot) else try c.nameNumbers(a, arena);
    }
    return tally.documents;
}

/// The documents walked, each told to every counter.
const Tally = struct {
    a: Allocator,
    snapshot: *const Reader,
    counters: []Counter,
    documents: u64 = 0,

    pub fn enter(t: *Tally, place: u32) exec.Error!void {
        for (t.counters) |*c| try c.enter(t.a, t.snapshot, place);
    }

    pub fn add(t: *Tally, doc: u32) exec.Error!void {
        t.documents += 1;
        for (t.counters) |*c| try c.add(t.a, doc, t.documents);
    }
};

/// How many documents, and the number of the last of them in the walk, from 1.
const Tallied = struct {
    documents: u64 = 0,
    last: u64 = 0,

    fn add(t: *Tallied, document: u64) void {
        if (t.last == document) return;
        t.* = .{ .documents = t.documents + 1, .last = document };
    }
};

/// The terms of a keyword in one segment, by place, that were counted.
const Terms = struct { place: u32, counts: []Tallied };

const Counter = struct {
    ask: Ask,
    kind: Schema.ValueKind,
    found: *Found,
    /// By range, the last document counted in it.
    met: []u64,
    numbers: std.AutoHashMapUnmanaged(u64, Tallied) = .empty,
    /// By segment, where the field is a keyword.
    terms: std.ArrayList(Terms) = .empty,
    // Of the segment entered:
    read: *const segment.read.Segment = undefined,
    cursor: columns.ValuesCursor = undefined,

    fn enter(c: *Counter, a: Allocator, snapshot: *const Reader, place: u32) exec.Error!void {
        c.read = snapshot.segments[place].read();
        c.cursor = .init(c.read.valuesOf(c.ask.field));
        if (c.kind != .bytes or c.ask.top == 0) return;
        const field = try c.read.dictionary.field(c.ask.field);
        // No more terms than the dictionary has bytes.
        const counts = try a.alloc(Tallied, if (field) |f| @intCast(f.terms) else 0);
        @memset(counts, .{});
        try c.terms.append(a, .{ .place = place, .counts = counts });
    }

    fn add(c: *Counter, a: Allocator, doc: u32, document: u64) exec.Error!void {
        if (!c.read.has(c.ask.field, doc)) return;
        const at = try c.cursor.span(doc);
        if (at.from == at.to) return;
        c.found.documents += 1;
        for (at.from..at.to) |i| {
            const v = try c.cursor.column.get(i);
            for (c.ask.ranges, c.met, c.found.ranges) |range, *met, *n| {
                const r = range orelse continue;
                if (v < r.min or v > r.max or met.* == document) continue;
                met.* = document;
                n.* += 1;
            }
            if (c.ask.top == 0) continue;
            if (c.kind == .bytes) {
                const counts = c.terms.items[c.terms.items.len - 1].counts;
                if (v >= counts.len) return error.Corrupt;
                counts[@intCast(v)].add(document);
            } else {
                const slot = try c.numbers.getOrPut(a, Schema.sameNumber(c.kind, v));
                if (!slot.found_existing) slot.value_ptr.* = .{};
                slot.value_ptr.add(document);
            }
        }
    }

    fn nameNumbers(c: *Counter, a: Allocator, arena: Allocator) exec.Error!void {
        var best: Best = .{ .a = a, .top = c.ask.top };
        var it = c.numbers.iterator();
        while (it.next()) |e| try best.add(.{ .value = .{ .number = e.key_ptr.* }, .documents = e.value_ptr.documents });
        c.found.distinct = c.numbers.count();
        c.found.values = try arena.dupe(Valued, best.finish());
    }

    fn nameTerms(c: *Counter, a: Allocator, arena: Allocator, io: Io, snapshot: *const Reader) exec.Error!void {
        var best: Best = .{ .a = a, .top = c.ask.top };
        if (c.terms.items.len == 1) {
            // Places rise with the terms, so they order as the terms do.
            for (c.terms.items[0].counts, 0..) |t, place| {
                if (t.documents == 0) continue;
                c.found.distinct += 1;
                try best.add(.{ .value = .{ .number = place }, .documents = t.documents });
            }
            const values = try arena.dupe(Valued, best.finish());
            const buffer = try a.alloc(u8, snapshot.options.term_bytes);
            for (values) |*v| {
                v.value = .{ .text = try arena.dupe(u8, try termOf(snapshot, c.ask.field, c.terms.items[0].place, v.value.number, buffer)) };
            }
            c.found.values = values;
            return;
        }
        const lists = try a.alloc(List, c.terms.items.len);
        for (lists, c.terms.items) |*l, terms| {
            l.* = .{ .terms = terms, .buffer = try a.alloc(u8, snapshot.options.term_bytes) };
            try l.next(snapshot, c.ask.field);
        }
        var steps: u32 = 0;
        while (true) {
            var least: ?[]const u8 = null;
            for (lists) |l| if (l.text) |t| {
                if (least == null or std.mem.lessThan(u8, t, least.?)) least = t;
            };
            const text = least orelse break;
            var sum: u64 = 0;
            for (lists) |*l| {
                const t = l.text orelse continue;
                l.taken = std.mem.eql(u8, t, text);
                if (l.taken) sum += l.terms.counts[l.at].documents;
            }
            c.found.distinct += 1;
            const valued: Valued = .{ .value = .{ .text = text }, .documents = sum };
            // The text is a list's, until that one moves on.
            if (best.takes(valued)) try best.add(.{ .value = .{ .text = try a.dupe(u8, text) }, .documents = sum });
            for (lists) |*l| if (l.text != null and l.taken) {
                l.at += 1;
                try l.next(snapshot, c.ask.field);
            };
            steps += 1;
            if (steps % 4096 == 0) try io.checkCancel();
        }
        const values = try arena.dupe(Valued, best.finish());
        for (values) |*v| v.value = .{ .text = try arena.dupe(u8, v.value.text) };
        c.found.values = values;
    }
};

/// The terms of one segment that were counted, in the order of their bytes.
const List = struct {
    terms: Terms,
    buffer: []u8,
    at: usize = 0,
    /// The term at `at`; null past the last.
    text: ?[]const u8 = null,
    /// Whether it is the least of all the lists'.
    taken: bool = false,

    /// Goes to the first term counted at `at` or after it.
    fn next(l: *List, snapshot: *const Reader, field: u32) exec.Error!void {
        while (l.at < l.terms.counts.len and l.terms.counts[l.at].documents == 0) l.at += 1;
        l.text = if (l.at == l.terms.counts.len) null else try termOf(snapshot, field, l.terms.place, l.at, l.buffer);
    }
};

/// The term at `ordinal` of the field at `field` in the segment at `place`.
fn termOf(snapshot: *const Reader, field: u32, place: u32, ordinal: u64, buffer: []u8) exec.Error![]const u8 {
    const f = try snapshot.segments[place].read().dictionary.field(field) orelse return error.Corrupt;
    return f.keys.keyOf(ordinal, buffer);
}

/// The values of the most documents: a heap, the least of them on top.
const Best = struct {
    a: Allocator,
    top: u32,
    heap: std.ArrayList(Valued) = .empty,

    fn takes(b: *const Best, v: Valued) bool {
        return b.heap.items.len < b.top or Valued.before({}, v, b.heap.items[0]);
    }

    fn add(b: *Best, v: Valued) Allocator.Error!void {
        if (!b.takes(v)) return;
        const items = b.heap.items;
        if (items.len == b.top) {
            items[0] = v;
            var i: usize = 0;
            while (true) {
                var last = i;
                for ([_]usize{ 2 * i + 1, 2 * i + 2 }) |child| {
                    if (child < items.len and Valued.before({}, items[last], items[child])) last = child;
                }
                if (last == i) return;
                std.mem.swap(Valued, &items[i], &items[last]);
                i = last;
            }
        }
        try b.heap.append(b.a, v);
        var i = b.heap.items.len - 1;
        while (i > 0) {
            const parent = (i - 1) / 2;
            if (!Valued.before({}, b.heap.items[parent], b.heap.items[i])) break;
            std.mem.swap(Valued, &b.heap.items[parent], &b.heap.items[i]);
            i = parent;
        }
    }

    fn finish(b: *Best) []Valued {
        std.mem.sortUnstable(Valued, b.heap.items, {}, Valued.before);
        return b.heap.items;
    }
};
