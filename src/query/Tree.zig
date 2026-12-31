//! A query as a tree of nodes, as the parser builds it and as a program
//! builds it in code. A node names its field by its place in the schema,
//! and its terms by their bytes, analyzed already and whole: a search cuts
//! each to the longest term its index holds, as the index cut its own.
//!
//! What a node matches, and how it scores (Lucene's):
//!
//! - `term`: the documents holding the term in the field, scored by BM25.
//! - `phrase`: the documents holding its terms in order, each at least its
//!   distance in the query past the one before, the whole at most `slop`
//!   positions longer than the phrase; scored by BM25 with the sum of its
//!   terms' idfs and a frequency of `1 / (1 + extra)` for each position of
//!   its first term that starts a match, `extra` the shortest match's
//!   length past the phrase's (so 1 per match when exact). One whose last
//!   term is a `prefix` takes any term that starts with it there, and scores
//!   by the idfs of the terms before it.
//! - `prefix`: the documents holding a term that starts with its bytes,
//!   scored 1.
//! - `fuzzy`: the documents holding a term within `edits` of its bytes, an
//!   edit a letter added, dropped, changed or swapped with the next
//!   (`fuzzy.zig`), scored `1 / (1 + edits)` by the nearest.
//! - `regex`: the documents holding a term its pattern matches whole, scored
//!   1; the pattern folded as a text field folds its terms (`pattern.zig`).
//! - `range`: the documents whose column value lies in its bounds, both
//!   included, scored 1; of several values, any of them.
//! - `between`: the documents holding a term of a keyword field that lies
//!   between its two in the order of their bytes, both included, scored 1.
//! - `one_of`: the documents holding any of its terms of a keyword field,
//!   scored 1.
//! - `has`: the documents that have a value in the field, scored 1.
//! - `all`: every document, scored 1; `none`: no document.
//! - `and`: the documents every child matches, a `not` child among them
//!   excluding what it names and adding nothing; scored by the sum of its
//!   other children's. An `and` of only `not` children is `all` less what
//!   they match, scored as `all`.
//! - `or`: the documents any child matches; scored by the sum of the
//!   matching children's.
//! - `at_least`: the documents that `n` of its children match or more;
//!   scored by the sum of the matching children's.
//! - `best`: the documents any child matches; scored by the greatest of the
//!   matching children's and `tie` times each of the others.
//! - `not` anywhere else: `all` less what its child matches, scored as
//!   `all`.
//! - `boost`: its child's documents, scored by its child's times `by`.
//! - `adjust`: its child's documents, scored by its child's times 1 and
//!   `weight` times the gain of a numeric field's value (`adjust.zig`), of
//!   several the greatest gain; by its child's alone where there is none.
//!
//! Sums are taken in the children's order, so a score's bits depend only
//! on the query and the snapshot.
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");
const Schema = @import("../Schema.zig");
const Limits = @import("../Limits.zig");
const Curve = @import("adjust.zig").Curve;

const Tree = @This();

pub const Node = union(enum) {
    term: Term,
    phrase: Phrase,
    prefix: Term,
    fuzzy: Fuzzy,
    regex: Regex,
    range: Range,
    between: Between,
    one_of: OneOf,
    /// The field's place in the schema.
    has: u32,
    all,
    none,
    @"and": []const Node,
    @"or": []const Node,
    at_least: AtLeast,
    best: Best,
    not: *const Node,
    boost: Boost,
    adjust: Adjust,
};

/// Bytes in a text or keyword field.
pub const Term = struct {
    field: u32,
    bytes: []const u8,
};

/// The terms within `edits`, two at most, of a term's bytes.
pub const Fuzzy = struct {
    field: u32,
    bytes: []const u8,
    edits: u2,
};

/// A regex term query: `pattern` as `pattern.prepare` made it, read
/// case-insensitive where `fold` (`Schema.Field.foldsPatterns`), and the `bytes` it found a
/// search of it takes.
pub const Regex = struct {
    field: u32,
    pattern: []const u8,
    fold: bool,
    bytes: u64 = 0,
};

/// Terms of a text field that keeps positions, each with its position in
/// the query, rising strictly from the first's.
pub const Phrase = struct {
    field: u32,
    terms: []const []const u8,
    positions: []const u32,
    slop: u32 = 0,
    /// Whether the last of the terms, after another at least, stands for
    /// every term that starts with it.
    prefix: bool = false,
};

/// Column values of a numeric field (`Schema.columnValue`), both included.
pub const Range = struct {
    field: u32,
    min: u64,
    max: u64,
};

/// Terms of a keyword field from `min` to `max` in the order of their bytes,
/// both included; null for no bound.
pub const Between = struct {
    field: u32,
    min: ?[]const u8,
    max: ?[]const u8,
};

/// Terms of a keyword field, any number of them.
pub const OneOf = struct {
    field: u32,
    terms: []const []const u8,
};

pub const AtLeast = struct {
    clauses: []const Node,
    /// At least 1. More than there are clauses match nothing.
    n: u32,
};

pub const Best = struct {
    clauses: []const Node,
    /// From 0, for the best alone, to 1, for the sum.
    tie: f32,
};

pub const Boost = struct {
    node: *const Node,
    /// Finite and not below 0.
    by: f32,
};

pub const Adjust = struct {
    node: *const Node,
    /// A numeric field.
    field: u32,
    curve: Curve,
    /// Finite and not below 0.
    weight: f32,
};

/// A tree its nodes are allocated in.
arena: std.heap.ArenaAllocator,
root: Node,

pub fn deinit(t: *Tree) void {
    t.arena.deinit();
    t.* = undefined;
}

pub const CheckError = error{ Invalid, TooManyClauses, TooManyPatterns, TooDeep };

/// Whether `node` is a query of `schema` within `limits`: each node of a
/// field of its kind (a phrase's field keeping positions), a phrase's
/// positions rising, a boost finite and not below 0, an adjustment a curve
/// of a numeric field, an `at_least` of one at least, a tie from 0 to 1, its
/// clauses (every
/// node, a phrase as many as its terms) at most `limits.clauses`, its
/// patterns' bytes together at most `limits.pattern_bytes` and its depth at
/// most `limits.depth`.
pub fn check(node: *const Node, schema: []const Schema.Field, limits: Limits) CheckError!void {
    var held: Held = .{};
    try checkAt(node, schema, limits, &held, 1);
}

/// What the nodes checked so far come to.
const Held = struct {
    clauses: u32 = 0,
    pattern_bytes: u64 = 0,
};

fn checkAt(node: *const Node, schema: []const Schema.Field, limits: Limits, held: *Held, depth: u32) CheckError!void {
    if (depth > limits.depth) return error.TooDeep;
    const own: usize = switch (node.*) {
        .phrase => |p| @max(p.terms.len, 1),
        else => 1,
    };
    if (own > limits.clauses - held.clauses) return error.TooManyClauses;
    held.clauses += @intCast(own);
    switch (node.*) {
        .term, .prefix => |t| {
            if (!(try fieldOf(schema, t.field)).hasTerms()) return error.Invalid;
        },
        .fuzzy => |z| {
            if (!(try fieldOf(schema, z.field)).hasTerms() or z.edits > 2) return error.Invalid;
        },
        .phrase => |p| {
            const f = try fieldOf(schema, p.field);
            if (f.kind != .text or !f.positions) return error.Invalid;
            if (p.terms.len == 0 or p.terms.len != p.positions.len) return error.Invalid;
            if (p.prefix and p.terms.len == 1) return error.Invalid;
            for (p.positions[1..], p.positions[0 .. p.positions.len - 1]) |after, before| {
                if (after <= before) return error.Invalid;
            }
        },
        .regex => |r| {
            const f = try fieldOf(schema, r.field);
            if (!f.hasTerms() or r.fold != f.foldsPatterns()) return error.Invalid;
            if (r.bytes > limits.pattern_bytes - held.pattern_bytes) return error.TooManyPatterns;
            held.pattern_bytes += r.bytes;
        },
        .range => |r| if ((try fieldOf(schema, r.field)).kind != .numeric) return error.Invalid,
        .between => |t| if ((try fieldOf(schema, t.field)).kind != .keyword) return error.Invalid,
        .one_of => |t| if ((try fieldOf(schema, t.field)).kind != .keyword) return error.Invalid,
        .has => |place| if ((try fieldOf(schema, place)).kind == .stored) return error.Invalid,
        .all, .none => {},
        .@"and", .@"or" => |children| for (children) |*c| try checkAt(c, schema, limits, held, depth + 1),
        .at_least => |a| {
            if (a.n == 0) return error.Invalid;
            for (a.clauses) |*c| try checkAt(c, schema, limits, held, depth + 1);
        },
        .best => |b| {
            if (!(b.tie >= 0 and b.tie <= 1)) return error.Invalid;
            for (b.clauses) |*c| try checkAt(c, schema, limits, held, depth + 1);
        },
        .not => |child| try checkAt(child, schema, limits, held, depth + 1),
        .boost => |b| {
            if (!std.math.isFinite(b.by) or b.by < 0) return error.Invalid;
            try checkAt(b.node, schema, limits, held, depth + 1);
        },
        .adjust => |a| {
            const f = try fieldOf(schema, a.field);
            if (f.kind != .numeric or !a.curve.valid(f.value)) return error.Invalid;
            if (!std.math.isFinite(a.weight) or a.weight < 0) return error.Invalid;
            try checkAt(a.node, schema, limits, held, depth + 1);
        },
    }
}

fn fieldOf(schema: []const Schema.Field, place: u32) CheckError!Schema.Field {
    if (place >= schema.len) return error.Invalid;
    return schema[place];
}
