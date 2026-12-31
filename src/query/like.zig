//! A query for the documents most like a text: any of the text's words that
//! say most about it, the ones it repeats and few documents hold.
//!
//! The text goes through its field's analysis. Of its terms, those that too
//! few or too many documents hold are left out, the rest are weighed by how
//! often the text has them times their idf in the snapshot, and the heaviest
//! are the query, any of them matching.
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");
const Tree = @import("Tree.zig");
const exec = @import("exec.zig");
const best = @import("best.zig");
const bm25 = @import("../bm25.zig");
const Schema = @import("../Schema.zig");
const Analyzer = @import("../Analyzer.zig");
const Pipeline = @import("../analysis/Pipeline.zig");
const words = @import("../analysis/words.zig");
const Reader = @import("../Reader.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Error = exec.Error || error{BadToken};

pub const Options = struct {
    /// The most terms the query has.
    terms: u32 = 25,
    /// How often the text has a term, at least.
    in_text: u32 = 1,
    /// The fewest documents that hold a term. One that only one holds finds
    /// that one alone, which is the text's own where it is indexed.
    documents: u32 = 2,
    /// The most documents that hold a term, of 1000: the words of every
    /// text say nothing about one.
    per_mille: u32 = 500,
};

const Weighed = struct {
    term: []const u8,
    weight: f32,

    fn before(_: void, a: Weighed, b: Weighed) bool {
        if (a.weight != b.weight) return a.weight > b.weight;
        return std.mem.lessThan(u8, a.term, b.term);
    }
};

/// The query for documents of `snapshot` like `text` in the field at `place`,
/// on `arena`; `none` where no term of it is left.
pub fn like(gpa: Allocator, arena: Allocator, io: Io, snapshot: *const Reader, place: u32, text: []const u8, options: Options) Error!Tree.Node {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var counts: std.array_hash_map.String(u32) = .empty;
    try gather(a, snapshot, place, text, &counts);
    const stats: exec.Stats = try .of(a, snapshot);
    var heaviest: best.Of(Weighed, Weighed.before) = .{ .gpa = a, .top = @max(options.terms, 1) };
    for (counts.keys(), counts.values(), 1..) |term, n, step| {
        if (step % 1024 == 0) try io.checkCancel();
        if (n < options.in_text) continue;
        const df = try stats.docFreq(io, snapshot, place, term);
        // In `u128`, no count overflows.
        if (df < @max(options.documents, 1) or @as(u128, df) * 1000 > @as(u128, stats.docs) * options.per_mille) continue;
        const weight = @as(f32, @floatFromInt(n)) * bm25.idf(stats.docs, df);
        try heaviest.add(.{ .term = term, .weight = weight });
    }
    const terms = heaviest.finish();
    if (terms.len == 0) return .none;
    const clauses = try arena.alloc(Tree.Node, terms.len);
    for (clauses, terms) |*c, t| c.* = .{ .term = .{ .field = place, .bytes = try arena.dupe(u8, t.term) } };
    return .{ .@"or" = clauses };
}

/// How often `text` has each term, as the index holds it.
fn gather(a: Allocator, snapshot: *const Reader, place: u32, text: []const u8, counts: *std.array_hash_map.String(u32)) Error!void {
    switch (snapshot.schema[place].analysis) {
        inline .words, .words_and_identifiers => |_, analysis| {
            var tokens: Pipeline.Of(analysis) = .init(text, try a.alloc(u8, snapshot.options.term_bytes));
            while (tokens.next()) |token| try counted(a, counts, token.term);
        },
        .custom => |c| {
            var tokens: Analyzer.Tokens = .init(c, try a.alignedAlloc(u8, Analyzer.alignment, c.bytes), text);
            while (try tokens.next()) |token| try counted(a, counts, words.cut(token.term, snapshot.options.term_bytes));
        },
    }
}

fn counted(a: Allocator, counts: *std.array_hash_map.String(u32), term: []const u8) Allocator.Error!void {
    const slot = try counts.getOrPut(a, term);
    if (!slot.found_existing) {
        slot.key_ptr.* = try a.dupe(u8, term);
        slot.value_ptr.* = 0;
    }
    slot.value_ptr.* +|= 1;
}
