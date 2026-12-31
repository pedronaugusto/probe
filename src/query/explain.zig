//! Why a document scores as it does: a query's tree again, each clause with
//! whether it matches the document, what it scores it, and, of a term or a
//! phrase, the numbers that score is made of.
//!
//! Each clause is compiled and sought on its own, by the iterator a search
//! runs, so the score told is the one a search gives, to the bit, and a
//! clause that does not match is there too: an explanation says as well why a
//! document is not found.
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");
const Tree = @import("Tree.zig");
const exec = @import("exec.zig");
const bm25 = @import("../bm25.zig");
const Schema = @import("../Schema.zig");
const Limits = @import("../Limits.zig");
const Reader = @import("../Reader.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// What one clause of a query makes of a document.
pub const Explanation = struct {
    /// Whether the clause matches the document. One that does not adds
    /// nothing to what it is part of.
    matches: bool,
    /// What it scores it; 0 where it does not match, and of a clause that an
    /// `and` excludes by.
    score: f32,
    clause: Clause,
    /// The clauses it is made of, in the query's order.
    parts: []const Explanation = &.{},

    pub const Clause = union(enum) {
        /// A term, scored by BM25.
        term: struct { field: []const u8, text: []const u8, bm25: ?Bm25 },
        /// A phrase: its frequency is less than 1 for a match with words in
        /// between.
        phrase: struct { field: []const u8, terms: []const []const u8, slop: u32, prefix: bool, bm25: ?Bm25 },
        /// Terms that start with a text: 1.
        prefix: struct { field: []const u8, text: []const u8 },
        /// Terms within some edits of a word: `1 / (1 + edits)` of the nearest.
        fuzzy: struct { field: []const u8, text: []const u8, edits: u2 },
        /// Terms a pattern matches: 1.
        regex: struct { field: []const u8, pattern: []const u8 },
        /// A number between two: 1. The two are as the field's column holds
        /// them (`Schema.fromColumn`).
        range: struct { field: []const u8, min: u64, max: u64 },
        /// A keyword between two: 1.
        between: struct { field: []const u8, min: ?[]const u8, max: ?[]const u8 },
        /// Any of some keywords: 1.
        one_of: struct { field: []const u8, texts: usize },
        /// A value in the field: 1.
        has: struct { field: []const u8 },
        /// Every document: 1.
        all,
        none,
        /// All of the parts: the sum of theirs, or 1 where each is a `not`.
        @"and",
        /// Any of the parts: the sum of theirs.
        @"or",
        /// Some number of the parts: the sum of theirs.
        at_least: struct { n: u32 },
        /// Any of the parts: the greatest of theirs, and `tie` times each
        /// other.
        best: struct { tie: f32 },
        /// What the part does not match: 1.
        not,
        /// The part's, times `by`.
        boost: struct { by: f32 },
        /// The part's, times what a field's value makes of it.
        adjust: struct { field: []const u8, weight: f32 },
    };

    /// What BM25 made a score of: `idf * f / (f + k1 * (1 - b + b * length /
    /// average))`, `f` the frequency.
    pub const Bm25 = struct {
        /// How rare the term is in the index; of a phrase, its terms' sum.
        idf: f32,
        /// How often the document's field holds it.
        frequency: f32,
        /// The field's terms in the document, and in a document on average.
        length: u32,
        average: f32,
        k1: f32,
        b: f32,
    };

    /// Writes it a clause to a line, its parts below it, two blanks in. The
    /// texts are written as they are.
    pub fn format(e: Explanation, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try e.line(w, 0);
    }

    fn line(e: Explanation, w: *std.Io.Writer, depth: usize) std.Io.Writer.Error!void {
        if (depth > 0) try w.writeByte('\n');
        try w.splatByteAll(' ', 2 * depth);
        if (e.matches) try w.print("{d:.4} ", .{e.score}) else try w.writeAll("no match ");
        switch (e.clause) {
            .term => |t| {
                try w.print("{s}:{s}", .{ t.field, t.text });
                try numbers(w, t.bm25);
            },
            .phrase => |p| {
                try w.print("{s}:\"", .{p.field});
                for (p.terms, 0..) |t, i| {
                    if (i > 0) try w.writeByte(' ');
                    try w.writeAll(t);
                }
                try w.writeByte('"');
                if (p.slop > 0) try w.print("~{d}", .{p.slop});
                if (p.prefix) try w.writeByte('*');
                try numbers(w, p.bm25);
            },
            .prefix => |t| try w.print("{s}:{s}*", .{ t.field, t.text }),
            .fuzzy => |z| try w.print("{s}:{s}~{d}", .{ z.field, z.text, z.edits }),
            .regex => |x| try w.print("{s}:/{s}/", .{ x.field, x.pattern }),
            .range => |r| try w.print("a range of {s}", .{r.field}),
            .between => |t| try w.print("{s}:[{s} TO {s}]", .{ t.field, t.min orelse "*", t.max orelse "*" }),
            .one_of => |t| try w.print("one of {d} texts of {s}", .{ t.texts, t.field }),
            .has => |f| try w.print("{s}:*", .{f.field}),
            .all => try w.writeAll("every document"),
            .none => try w.writeAll("no document"),
            .@"and" => try w.writeAll("all of"),
            .@"or" => try w.writeAll("any of, their sum"),
            .at_least => |a| try w.print("at least {d} of, their sum", .{a.n}),
            .best => |b| try w.print("any of, the best and {d} times the others", .{b.tie}),
            .not => try w.writeAll("not"),
            .boost => |b| try w.print("{d} times", .{b.by}),
            .adjust => |a| try w.print("raised by {s}, weight {d}", .{ a.field, a.weight }),
        }
        for (e.parts) |p| try p.line(w, depth + 1);
    }

    fn numbers(w: *std.Io.Writer, made: ?Bm25) std.Io.Writer.Error!void {
        const m = made orelse return;
        try w.print(", idf {d:.4}, {d} times in {d} terms, {d:.1} on average, k1 {d}, b {d}", .{ m.idf, m.frequency, m.length, m.average, m.k1, m.b });
    }
};

/// What `root` makes of the document `doc` of the segment at `place` in
/// `snapshot`, on `arena`. The texts are copied, the fields' names the
/// schema's.
pub fn explain(gpa: Allocator, arena: Allocator, io: Io, snapshot: *const Reader, root: *const Tree.Node, limits: Limits, place: u32, doc: u32) exec.Error!Explanation {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var run: exec.Run = try .init(scratch.allocator(), io, snapshot, root, limits);
    var e: Explainer = .{ .arena = arena, .run = &run, .schema = snapshot.schema, .segment = snapshot.segments[place].read(), .doc = doc };
    return e.of(root, &run.plan);
}

const Explainer = struct {
    arena: Allocator,
    run: *exec.Run,
    schema: []const Schema.Field,
    segment: *const @import("../segment.zig").read.Segment,
    doc: u32,

    /// `node`, whose plan is `plan`. A query nests no deeper than
    /// `Limits.depth`.
    fn of(e: *Explainer, node: *const Tree.Node, plan: *const exec.Plan) exec.Error!Explanation {
        // Each clause is held to the limits a search holds the whole to.
        e.run.reset();
        e.run.fuzzy_steps = 0;
        var it = try exec.compileNode(e.run, e.segment, plan);
        const matches = try it.seek(e.doc) == e.doc;
        const score = if (matches) try it.score() else 0;
        // What the iterator holds goes with the next clause's.
        const clause = try e.clauseOf(node, if (matches) &it else null);
        return .{ .matches = matches, .score = score, .clause = clause, .parts = try e.partsOf(node, plan) };
    }

    fn clauseOf(e: *Explainer, node: *const Tree.Node, it: ?*const exec.Iter) exec.Error!Explanation.Clause {
        const a = e.arena;
        return switch (node.*) {
            .term => |t| .{ .term = .{ .field = e.name(t.field), .text = try a.dupe(u8, t.bytes), .bm25 = if (it) |i| made(i.kind.term.weight, @floatFromInt(i.kind.term.freq), i.kind.term.length()) else null } },
            .phrase => |p| phrase: {
                const terms = try a.alloc([]const u8, p.terms.len);
                for (terms, p.terms) |*o, t| o.* = try a.dupe(u8, t);
                break :phrase .{ .phrase = .{
                    .field = e.name(p.field),
                    .terms = terms,
                    .slop = p.slop,
                    .prefix = p.prefix,
                    .bm25 = if (it) |i| made(i.kind.phrase.weight, i.kind.phrase.freq, i.kind.phrase.terms[0].length()) else null,
                } };
            },
            .prefix => |t| .{ .prefix = .{ .field = e.name(t.field), .text = try a.dupe(u8, t.bytes) } },
            .fuzzy => |z| .{ .fuzzy = .{ .field = e.name(z.field), .text = try a.dupe(u8, z.bytes), .edits = z.edits } },
            .regex => |x| .{ .regex = .{ .field = e.name(x.field), .pattern = try a.dupe(u8, x.pattern) } },
            .range => |r| .{ .range = .{ .field = e.name(r.field), .min = r.min, .max = r.max } },
            .between => |t| .{ .between = .{
                .field = e.name(t.field),
                .min = if (t.min) |text| try a.dupe(u8, text) else null,
                .max = if (t.max) |text| try a.dupe(u8, text) else null,
            } },
            .one_of => |t| .{ .one_of = .{ .field = e.name(t.field), .texts = t.terms.len } },
            .has => |place| .{ .has = .{ .field = e.name(place) } },
            .all => .all,
            .none => .none,
            .@"and" => .@"and",
            .@"or" => .@"or",
            .at_least => |x| .{ .at_least = .{ .n = x.n } },
            .best => |x| .{ .best = .{ .tie = x.tie } },
            .not => .not,
            .boost => |x| .{ .boost = .{ .by = x.by } },
            .adjust => |x| .{ .adjust = .{ .field = e.name(x.field), .weight = x.weight } },
        };
    }

    fn name(e: *const Explainer, place: u32) []const u8 {
        return e.schema[place].name;
    }

    fn made(w: bm25.Weight, frequency: f32, length: u32) Explanation.Bm25 {
        return .{ .idf = w.idf, .frequency = frequency, .length = length, .average = w.average, .k1 = w.params.k1, .b = w.params.b };
    }

    fn partsOf(e: *Explainer, node: *const Tree.Node, plan: *const exec.Plan) exec.Error![]const Explanation {
        return switch (node.*) {
            .@"and" => |children| {
                const parts = try e.each(children, plan.@"and");
                // What an `and` excludes by adds nothing to it.
                for (children, parts) |*c, *p| if (c.* == .not) {
                    p.score = 0;
                };
                return parts;
            },
            .@"or" => |children| e.each(children, plan.@"or"),
            .at_least => |x| e.each(x.clauses, plan.at_least.plans),
            .best => |x| e.each(x.clauses, plan.best.plans),
            .not => |child| e.one(child, plan.not),
            .boost => |x| e.one(x.node, plan.boost.plan),
            .adjust => |x| e.one(x.node, plan.adjust.plan),
            .term, .phrase, .prefix, .fuzzy, .regex, .range, .between, .one_of, .has, .all, .none => &.{},
        };
    }

    fn one(e: *Explainer, node: *const Tree.Node, plan: *const exec.Plan) exec.Error![]Explanation {
        const parts = try e.arena.alloc(Explanation, 1);
        parts[0] = try e.of(node, plan);
        return parts;
    }

    fn each(e: *Explainer, nodes: []const Tree.Node, plans: []const exec.Plan) exec.Error![]Explanation {
        const parts = try e.arena.alloc(Explanation, nodes.len);
        for (parts, nodes, plans) |*p, *n, *l| p.* = try e.of(n, l);
        return parts;
    }
};
