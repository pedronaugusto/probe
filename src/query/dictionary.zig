//! A field's terms in the order of their bytes, or the ones the most
//! documents hold, each with how many live documents hold it: what completes
//! a word as it is typed, and what lists the values of a field.
//!
//! Each segment's dictionary is walked from the prefix on, and the walks are
//! met in the order of their terms, those alike summed. A term's documents
//! are counted at the head of its postings where its segment has none
//! deleted, and by reading them where it has, so every count is exact and a
//! term only deleted documents hold is not given.
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");
const aegis = @import("aegis");
const heldAs = @import("exec.zig").heldAs;
const best = @import("best.zig");
const Reader = @import("../Reader.zig");
const segment = @import("../segment.zig");
const fst = @import("../encoding.zig").fst;

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Error = error{ Canceled, ReadFailed, Corrupt, OutOfMemory };

pub const Options = struct {
    /// What a term starts with; longer than the index's longest term, what
    /// that term is cut to.
    prefix: []const u8,
    /// The terms past this one alone; null for all.
    after: ?[]const u8,
    /// The most terms to give, at least one.
    top: u32,
    order: Order,
};

pub const Order = enum {
    /// The order of their bytes.
    term,
    /// Those of the most documents first, and of as many the lesser first.
    documents,
};

/// A term, and the live documents that hold it.
pub const Counted = struct {
    term: []const u8,
    documents: u64,

    /// Whether `a` is given before `b` by the documents.
    pub fn before(_: void, a: Counted, b: Counted) bool {
        if (a.documents != b.documents) return a.documents > b.documents;
        return std.mem.lessThan(u8, a.term, b.term);
    }
};

/// The terms of the field at `place` in `snapshot` that `options` asks for,
/// on `arena`.
pub fn terms(gpa: Allocator, arena: Allocator, io: Io, snapshot: *const Reader, place: u32, options: Options) Error![]const Counted {
    aegis.assert.invariant(options.top > 0, "a list of terms asks for one at least");
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const prefix = heldAs(snapshot, place, options.prefix);
    const longest = if (prefix.len < options.prefix.len) prefix.len else snapshot.options.term_bytes;
    var lists: std.ArrayList(List) = try .initCapacity(a, snapshot.segments.len);
    for (snapshot.segments) |*s| {
        const field = try s.read().dictionary.field(place) orelse continue;
        const key = try a.alloc(u8, snapshot.options.term_bytes);
        const frames = try a.alloc(fst.Fst.Frame, key.len + 1);
        const list = lists.addOneAssumeCapacity();
        list.* = .{ .segment = s, .field = field, .longest = longest, .walk = try field.keys.walk(prefix, key, frames) };
        try list.next();
    }
    var steps: Steps = .{ .io = io };
    var out: std.ArrayList(Counted) = .empty;
    var most: best.Of(Counted, Counted.before) = .{ .gpa = a, .top = options.top };
    while (true) {
        var least: ?[]const u8 = null;
        for (lists.items) |l| if (l.term) |t| {
            if (least == null or std.mem.lessThan(u8, t.key, least.?)) least = t.key;
        };
        const term = least orelse break;
        try steps.taken(1);
        const passed = if (options.after) |after| !std.mem.lessThan(u8, after, term) else false;
        var documents: u64 = 0;
        for (lists.items) |*l| {
            const t = l.term orelse continue;
            l.taken = std.mem.eql(u8, t.key, term);
            if (l.taken and !passed) documents += try l.documents(&steps);
        }
        if (documents > 0) switch (options.order) {
            .term => try out.append(arena, .{ .term = try arena.dupe(u8, term), .documents = documents }),
            // The term is a list's, until that one moves on.
            .documents => {
                const counted: Counted = .{ .term = term, .documents = documents };
                if (most.takes(counted)) try most.add(.{ .term = try a.dupe(u8, term), .documents = documents });
            },
        };
        if (out.items.len == options.top) return out.items;
        for (lists.items) |*l| if (l.term != null and l.taken) try l.next();
    }
    if (options.order == .term) return out.items;
    const given = try arena.dupe(Counted, most.finish());
    for (given) |*g| g.term = try arena.dupe(u8, g.term);
    return given;
}

/// Asks for a cancel every 4096 terms or documents.
const Steps = struct {
    io: Io,
    n: u32 = 0,

    fn taken(s: *Steps, n: u32) Io.Cancelable!void {
        s.n +|= n;
        if (s.n < 4096) return;
        s.n = 0;
        try s.io.checkCancel();
    }
};

/// One segment's terms, in order.
const List = struct {
    segment: *const Reader.Segment,
    field: segment.terms.Field,
    walk: fst.Fst.Walk,
    /// The length of the longest term to give.
    longest: usize,
    /// The term it stands at, its bytes the walk's; null past the last.
    term: ?fst.Fst.Walk.Entry = null,
    /// Whether it is the least of all the lists'.
    taken: bool = false,

    fn next(l: *List) error{Corrupt}!void {
        l.term = l.walk.next() catch return error.Corrupt;
        // A term comes before those it starts.
        if (l.term) |t| if (t.key.len > l.longest) {
            l.term = null;
        };
    }

    /// The live documents that hold the term it stands at.
    fn documents(l: *const List, steps: *Steps) Error!u64 {
        const read = l.segment.read();
        const address = try l.field.address(l.term.?.value);
        var p: segment.postings.Reader = try .init(read.postings, steps.io, address.postings, read.docs);
        if (l.segment.deleted_count == 0) return p.docFreq();
        var n: u64 = 0;
        while (try p.next()) |posting| {
            try steps.taken(1);
            n += @intFromBool(!l.segment.isDeleted(posting.doc));
        }
        return n;
    }
};
