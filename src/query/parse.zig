//! The query language for people, read into a query tree:
//!
//!     "segment merge" level:err path:src/* -test (alpha OR beta)^2 n:[10 TO *]
//!
//! - Clauses side by side must all match; `AND` between them says the
//!   same, `OR` joins alternatives and binds looser, `NOT x` or `-x`
//!   excludes `x`. Parentheses group.
//! - A word searches the default fields (`Options.fields`, every text field
//!   when null), any of them; `field:word` one field, `field:(...)` a group
//!   in one field. A word on a text field goes through the field's
//!   analysis, as its text did: one term, or when it splits into several (an
//!   identifier's parts, `parseSpan`; words joined by punctuation,
//!   `max-bytes`) the phrase of them on a field that keeps positions, all
//!   of them on one that does not. An identifier's whole word is left out
//!   beside its parts, which find it. A keyword field takes the word's bytes
//!   as they are. The tree holds each term whole, and a search cuts it as
//!   the index it reads cut its own.
//! - `"..."` is a phrase, `"..."~2` one with slop 2; on a keyword field the
//!   quoted bytes are one term. `"segment mer"*` is a phrase whose last word
//!   is a prefix, with a slop as `"segment mer"~2*`; of one word, or on a
//!   keyword field, it is that prefix. A last word with anything after it
//!   inside the quotes, a blank as well, is finished, and no prefix.
//! - `word*` is a prefix: on a text field one word, folded as the field's
//!   analysis folds; on a keyword field the bytes as they are.
//! - `word~1` and `word~2` are the terms within one and two edits of a word,
//!   an edit a letter added, dropped, changed or swapped with the next;
//!   `word~` allows none up to two letters, one up to five, and two past
//!   them. The word is folded as a prefix is. A `~` before a word's end, or
//!   alone, is a byte of it.
//! - `/pattern/` is a regex term query (Lucene's): the documents holding a
//!   term the pattern matches whole, in spectra's syntax (Rust regex's).
//!   On a text field the pattern's literals fold as the field folds its
//!   terms and it matches case-insensitive; on a keyword field, and one
//!   with an analysis of the caller's own, it reads the bytes as they are. `\/` is a slash in it. A pattern that does not
//!   compile is `invalid_pattern`.
//! - `field:[a TO b]` is a numeric range, both bounds included, either `*`
//!   for no bound; `field:5` the one value. A number is an integer, negative
//!   only on a signed field; on a field of floats a decimal, `-2.5e3`; on one
//!   of booleans `true` or `false`.
//! - `field:[a TO b]` on a keyword field is the values from `a` to `b` in the
//!   order of their bytes, both included, either `*` for no bound: a word up
//!   to a blank or a `]`, or a quoted text. `"*"` and `"TO"` in quotes are
//!   those bytes.
//! - `field:*` is the documents that have a value in the field: all of them
//!   where it has one always. An empty text is a value.
//! - `*` alone (or `*:*`) matches every document; `^2.5` after a clause boosts it.
//! - `\` takes the next byte as it is, so `\:`, `\*` and `\"` are plain.
//!
//! How a text is read is the program's to say, and nothing in the text
//! changes it (`Options`):
//!
//! - `words`: whether clauses side by side must all match, any of them, or
//!   some number. Under the last two `AND` binds its two sides alone, and
//!   what `-` or `NOT` excludes is excluded whatever the others do.
//! - `across`: whether a word sought in several default fields scores their
//!   sum or the best of them; `weights`: what each of the fields weighs.
//! - `lenient`: what does not read as a clause is read as words. A run of
//!   bytes up to a blank, a quote or a `)` that is no clause is the words in
//!   it, `http://a.example` or `10:30`; a quote or a group left open ends
//!   with the text; an operator with nothing beside it, an empty group and a
//!   `)` that closes nothing are passed over; a pattern ends where a word
//!   does, so `/usr/bin` is words. A phrase asked of a field without
//!   positions is all of its words. Only the limits refuse such a text.
//!   Each run read again counts against `Limits.clauses`.
//!
//! The text is `input.Untrusted`. What does not read is `error.Invalid`,
//! a query past `Limits.clauses` (its nodes, a phrase as many as its terms)
//! `error.TooManyClauses`, one whose patterns together pass
//! `Limits.pattern_bytes` `error.TooManyPatterns`, checked as each is
//! compiled, and past `Limits.depth` `error.TooDeep`, each with
//! `Diagnostics` at the byte it is found at; the reader nests no deeper than
//! `Limits.depth`. A query with no clause left (empty, or words that analyze
//! to nothing) matches nothing.
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");
const aegis = @import("aegis");
const Tree = @import("Tree.zig");
const Schema = @import("../Schema.zig");
const Limits = @import("../Limits.zig");
const fuzzy = @import("fuzzy.zig");
const Pipeline = @import("../analysis/Pipeline.zig");
const words = @import("../analysis/words.zig");
const Analyzer = @import("../Analyzer.zig");
const pattern = @import("pattern.zig");

const Allocator = std.mem.Allocator;
const Node = Tree.Node;

/// What reading a query can fail with. `Invalid`: it does not read, and its
/// `Problem` says why. `TooManyClauses`, `TooManyPatterns` and `TooDeep`: it
/// passes `Limits`.
pub const Error = error{ Invalid, TooManyClauses, TooManyPatterns, TooDeep, OutOfMemory };

/// Why a query does not read.
pub const Problem = enum {
    /// A byte that cannot stand here, or a clause missing where one must.
    unexpected,
    unclosed_quote,
    unclosed_group,
    unclosed_range,
    /// A field the schema does not have.
    unknown_field,
    /// A clause the field does not take: a phrase on a text field without
    /// positions, a word or prefix on a numeric field, a range on a
    /// text field, anything on one that is only stored.
    wrong_kind,
    /// A number, or a `true` or `false`, that does not read, or does not
    /// fit the field.
    bad_number,
    /// A prefix or a fuzzy term of more than one word on a text field.
    prefix_words,
    /// The field's analysis, the caller's own, gave a token out of order or
    /// out of the text.
    bad_token,
    /// A `/pattern/` that is not closed or does not compile.
    invalid_pattern,
    too_many_clauses,
    /// A `/pattern/` whose search and those before it would take more than
    /// `Limits.pattern_bytes`.
    too_many_patterns,
    too_deep,
};

/// Where a query does not read, and why.
pub const Diagnostics = struct {
    offset: usize = 0,
    problem: Problem = .unexpected,
};

pub const Options = struct {
    /// The fields a word with no field searches, by name; every text field
    /// when null.
    fields: ?[]const []const u8 = null,
    /// What each of those fields weighs, 1 where it is not said.
    weights: []const Weight = &.{},
    words: Words = .all,
    across: Across = .sum,
    /// Whether what does not read is taken for words.
    lenient: bool = false,
    limits: Limits = .{},
    /// Told where and why the query does not read.
    diagnostics: ?*Diagnostics = null,
};

/// What a default field's score is multiplied by, finite and not below 0.
pub const Weight = struct { field: []const u8, by: f32 };

/// How clauses side by side are joined.
pub const Words = union(enum) {
    /// Every one must match.
    all,
    /// One must; the more do, the higher the score.
    any,
    /// This many must, or every one where there are fewer.
    at_least: u32,
};

/// How a word scores that is sought in several default fields.
pub const Across = union(enum) {
    /// By the sum of the fields it is in.
    sum,
    /// By the field it scores highest in, and `tie` times each other, from 0
    /// to 1: a word in a title and in a body is one word found.
    best: struct { tie: f32 = 0 },
};

/// The tree of `text`, a query of `schema`, its nodes and terms on an arena
/// of `gpa` the tree owns.
pub fn parse(gpa: Allocator, schema: []const Schema.Field, text: aegis.input.Untrusted([]const u8), options: Options) Error!Tree {
    return text.parse(Context{ .gpa = gpa, .schema = schema, .options = options }, read);
}

const Context = struct {
    gpa: Allocator,
    schema: []const Schema.Field,
    options: Options,
};

fn read(c: Context, text: []const u8) Error!Tree {
    var tree: Tree = .{ .arena = .init(c.gpa), .root = .none };
    errdefer tree.arena.deinit();
    tree.root = try readInto(tree.arena.allocator(), c, text);
    return tree;
}

fn readInto(arena: Allocator, c: Context, text: []const u8) Error!Node {
    const o = c.options;
    var p: Parser = .{
        .arena = arena,
        .gpa = c.gpa,
        .schema = c.schema,
        .limits = o.limits,
        .diagnostics = o.diagnostics,
        .words = o.words,
        .across = o.across,
        .lenient = o.lenient,
        .text = text,
        .term = undefined,
        .iterator = undefined,
        .defaults = undefined,
    };
    try p.makeRoom();
    p.defaults = try p.defaultsOf(o.fields, o.weights);
    switch (o.across) {
        .sum => {},
        .best => |b| if (!(b.tie >= 0 and b.tie <= 1)) return p.fail(0, .bad_number, error.Invalid),
    }
    const root: Node = try p.whole() orelse .none;
    Tree.check(&root, c.schema, o.limits) catch |err| return switch (err) {
        error.TooManyClauses => p.fail(0, .too_many_clauses, error.TooManyClauses),
        error.TooManyPatterns => p.fail(0, .too_many_patterns, error.TooManyPatterns),
        error.TooDeep => p.fail(0, .too_deep, error.TooDeep),
        error.Invalid => aegis.assert.never("the parser builds only trees of its schema"),
    };
    return root;
}

/// A field a word with no field searches, and what it weighs.
const Default = struct { place: u32, by: f32 = 1 };

const Parser = struct {
    arena: Allocator,
    /// What is not kept is taken from it and freed.
    gpa: Allocator,
    schema: []const Schema.Field,
    limits: Limits,
    diagnostics: ?*Diagnostics,
    words: Words = .all,
    across: Across = .sum,
    lenient: bool = false,
    text: []const u8,
    at: usize = 0,
    /// Where analysis writes a term, and what one of the caller's own runs
    /// in.
    term: []u8,
    iterator: Analyzer.Memory,
    /// The places a word with no field searches.
    defaults: []const Default,
    /// The field a group is scoped to, if any.
    scope: ?u32 = null,
    clauses: u32 = 0,
    pattern_bytes: u64 = 0,
    depth: u32 = 0,
    /// Why the last clause that did not read did not.
    problem: Problem = .unexpected,
    /// The clauses read again as words.
    again: u32 = 0,

    fn fail(p: *Parser, offset: usize, problem: Problem, err: Error) Error {
        p.problem = problem;
        if (p.diagnostics) |d| d.* = .{ .offset = offset, .problem = problem };
        return err;
    }

    /// Makes room for what analysis writes of any part of the text.
    fn makeRoom(p: *Parser) Allocator.Error!void {
        const own = Schema.iteratorBytes(p.schema);
        p.iterator = try p.arena.alignedAlloc(u8, Analyzer.alignment, own);
        p.term = try p.arena.alloc(u8, @max(words.foldBytes(p.text.len), if (own > 0) @as(usize, Analyzer.token_bytes) else 0));
    }

    fn defaultsOf(p: *Parser, names: ?[]const []const u8, weights: []const Weight) Error![]const Default {
        var out: std.ArrayList(Default) = .empty;
        if (names) |list| {
            for (list) |name| {
                const place = p.placeOf(name) orelse return p.fail(0, .unknown_field, error.Invalid);
                if (!p.schema[place].hasTerms()) return p.fail(0, .wrong_kind, error.Invalid);
                try out.append(p.arena, .{ .place = place });
            }
        } else for (p.schema, 0..) |f, place| {
            if (f.kind == .text) try out.append(p.arena, .{ .place = @intCast(place) });
        }
        for (weights) |w| {
            const place = p.placeOf(w.field) orelse return p.fail(0, .unknown_field, error.Invalid);
            if (!std.math.isFinite(w.by) or w.by < 0) return p.fail(0, .bad_number, error.Invalid);
            const d = for (out.items) |*d| {
                if (d.place == place) break d;
            } else return p.fail(0, .wrong_kind, error.Invalid);
            d.by = w.by;
        }
        return out.items;
    }

    fn placeOf(p: *const Parser, name: []const u8) ?u32 {
        for (p.schema, 0..) |f, place| if (std.mem.eql(u8, f.name, name)) return @intCast(place);
        return null;
    }

    /// One more node, within the clauses allowed.
    fn node(p: *Parser, n: Node) Error!Node {
        try p.clause();
        return n;
    }

    /// One more clause, within those allowed.
    fn clause(p: *Parser) Error!void {
        p.clauses += 1;
        if (p.clauses > p.limits.clauses) return p.fail(p.at, .too_many_clauses, error.TooManyClauses);
    }

    fn skipSpace(p: *Parser) void {
        while (p.at < p.text.len and std.ascii.isWhitespace(p.text[p.at])) p.at += 1;
    }

    /// Whether `operator` stands at the cursor, a whole word.
    fn keyword(p: *const Parser, operator: []const u8) bool {
        if (!std.mem.startsWith(u8, p.text[p.at..], operator)) return false;
        const after = p.at + operator.len;
        return after == p.text.len or std.ascii.isWhitespace(p.text[after]) or p.text[after] == '(' or p.text[after] == ')';
    }

    /// One level deeper, within the depth allowed.
    fn enter(p: *Parser) Error!void {
        p.depth += 1;
        if (p.depth > p.limits.depth) return p.fail(p.at, .too_deep, error.TooDeep);
    }

    /// The whole text's clause; null when none is left.
    fn whole(p: *Parser) Error!?Node {
        var parts: std.ArrayList(Node) = .empty;
        while (true) {
            p.skipSpace();
            if (p.at == p.text.len) break;
            if (try p.orExpr()) |n| try parts.append(p.arena, n);
            p.skipSpace();
            if (p.at == p.text.len) break;
            // A `)` that closes nothing.
            if (!p.lenient) return p.fail(p.at, .unexpected, error.Invalid);
            p.at += 1;
        }
        return p.beside(parts.items);
    }

    fn orExpr(p: *Parser) Error!?Node {
        var children: std.ArrayList(Node) = .empty;
        if (try p.andExpr()) |n| try children.append(p.arena, n);
        while (true) {
            p.skipSpace();
            if (!p.keyword("OR")) break;
            p.at += 2;
            p.skipSpace();
            if (!p.lenient and (p.ended() or p.keyword("OR"))) return p.fail(p.at, .unexpected, error.Invalid);
            if (try p.andExpr()) |n| try children.append(p.arena, n);
        }
        return try p.joined(.@"or", children.items);
    }

    /// Whether the text ends at the cursor, or a group does.
    fn ended(p: *const Parser) bool {
        return p.at == p.text.len or p.text[p.at] == ')';
    }

    fn andExpr(p: *Parser) Error!?Node {
        var children: std.ArrayList(Node) = .empty;
        // The clauses `AND` joins, which it joins to all where all must match.
        var run: std.ArrayList(Node) = .empty;
        var any = false;
        var binds = false;
        while (true) {
            p.skipSpace();
            if (p.ended() or p.keyword("OR")) break;
            if (p.keyword("AND")) {
                if (!any and !p.lenient) return p.fail(p.at, .unexpected, error.Invalid);
                p.at += 3;
                p.skipSpace();
                if (!p.lenient and (p.ended() or p.keyword("OR") or p.keyword("AND"))) return p.fail(p.at, .unexpected, error.Invalid);
                binds = true;
                continue;
            }
            any = true;
            if (!binds and p.words != .all) {
                if (try p.joined(.@"and", run.items)) |n| try children.append(p.arena, n);
                run = .empty;
            }
            binds = false;
            if (try p.unary()) |n| try run.append(p.arena, n);
        }
        if (!any and !p.lenient) return p.fail(p.at, .unexpected, error.Invalid);
        if (try p.joined(.@"and", run.items)) |n| try children.append(p.arena, n);
        return p.beside(children.items);
    }

    /// Clauses side by side joined as `words` says. Those that exclude are
    /// not among the ones that may match.
    fn beside(p: *Parser, children: []const Node) Error!?Node {
        const least: u32 = switch (p.words) {
            .all => return p.joined(.@"and", children),
            .any => 1,
            .at_least => |n| n,
        };
        if (children.len <= 1) return p.joined(.@"or", children);
        var all: std.ArrayList(Node) = .empty;
        var wanted: std.ArrayList(Node) = .empty;
        for (children) |c| if (c != .not) try wanted.append(p.arena, c);
        if (try p.atLeast(least, wanted.items)) |n| try all.append(p.arena, n);
        for (children) |c| if (c == .not) try all.append(p.arena, c);
        return p.joined(.@"and", all.items);
    }

    fn atLeast(p: *Parser, n: u32, clauses: []const Node) Error!?Node {
        if (n >= clauses.len) return p.joined(.@"and", clauses);
        if (n <= 1) return p.joined(.@"or", clauses);
        return try p.node(.{ .at_least = .{ .clauses = clauses, .n = n } });
    }

    /// `children` joined by `tag`: null for none, the one for one.
    fn joined(p: *Parser, comptime tag: std.meta.Tag(Node), children: []const Node) Error!?Node {
        return switch (children.len) {
            0 => null,
            1 => children[0],
            else => try p.node(@unionInit(Node, @tagName(tag), children)),
        };
    }

    /// One clause, what excludes it before it and its boost after; null when
    /// it leaves none. Read leniently, one that does not read is words.
    fn unary(p: *Parser) Error!?Node {
        if (!p.lenient) return p.strict();
        if (p.ended()) return null;
        const start = p.at;
        const clauses = p.clauses;
        const told = if (p.diagnostics) |d| d.* else undefined;
        return p.strict() catch |err| {
            // The analysis that broke would read the words as well.
            if (err != error.Invalid or p.problem == .bad_token) return err;
            if (p.diagnostics) |d| d.* = told;
            p.clauses = clauses;
            p.again += 1;
            if (p.again > p.limits.clauses) return p.fail(start, .too_many_clauses, error.TooManyClauses);
            p.at = start;
            return p.plain();
        };
    }

    /// The bytes at the cursor up to a blank, a quote or a `)`, one at least,
    /// as words.
    fn plain(p: *Parser) Error!?Node {
        const start = p.at;
        p.at += 1;
        while (p.at < p.text.len and !std.ascii.isWhitespace(p.text[p.at]) and p.text[p.at] != '"' and p.text[p.at] != ')') p.at += 1;
        const w: Word = .{ .bytes = try p.arena.dupe(u8, p.text[start..p.at]) };
        return if (p.worded(p.scope)) |place| p.valueIn(place, w, start) else p.anyDefault(w, start, null);
    }

    /// The field at `scope`, if words are sought in it.
    fn worded(p: *const Parser, scope: ?u32) ?u32 {
        const place = scope orelse return null;
        return if (p.schema[place].hasTerms()) place else null;
    }

    fn strict(p: *Parser) Error!?Node {
        const negated = if (p.at + 1 < p.text.len and p.text[p.at] == '-' and !std.ascii.isWhitespace(p.text[p.at + 1])) w: {
            p.at += 1;
            break :w true;
        } else if (p.keyword("NOT")) w: {
            p.at += 3;
            p.skipSpace();
            if (!p.lenient and p.ended()) return p.fail(p.at, .unexpected, error.Invalid);
            break :w true;
        } else false;
        if (negated) {
            try p.enter();
            defer p.depth -= 1;
            const child = try p.unary() orelse return null;
            const boxed = try p.arena.create(Node);
            boxed.* = child;
            return try p.node(.{ .not = boxed });
        }
        const n = try p.primary() orelse {
            // A clause that analyzed to nothing takes no boost either.
            _ = try p.boost();
            return null;
        };
        const by = try p.boost() orelse return n;
        const boxed = try p.arena.create(Node);
        boxed.* = n;
        return try p.node(.{ .boost = .{ .node = boxed, .by = by } });
    }

    /// A `^` and its factor after a clause, if one stands there.
    fn boost(p: *Parser) Error!?f32 {
        if (p.at == p.text.len or p.text[p.at] != '^') return null;
        p.at += 1;
        const start = p.at;
        while (p.at < p.text.len and (std.ascii.isDigit(p.text[p.at]) or p.text[p.at] == '.')) p.at += 1;
        // One that is no number is refused as one that is not finite is.
        const by: ?f32 = std.fmt.parseFloat(f32, p.text[start..p.at]) catch |err| switch (err) {
            error.InvalidCharacter => null,
        };
        if (by) |factor| if (std.math.isFinite(factor)) return factor;
        if (!p.lenient) return p.fail(start, .bad_number, error.Invalid);
        // The clause stands without it, and what follows is words.
        p.at = start - 1;
        return null;
    }

    fn primary(p: *Parser) Error!?Node {
        if (p.at == p.text.len) return p.fail(p.at, .unexpected, error.Invalid);
        switch (p.text[p.at]) {
            '(' => return p.group(),
            '"' => return p.phraseIn(p.scope),
            '/' => return p.patternIn(p.scope),
            ')', '^', '~', ':' => return p.fail(p.at, .unexpected, error.Invalid),
            else => {},
        }
        if (std.mem.startsWith(u8, p.text[p.at..], "*:*") and p.endsWord(p.at + 3)) {
            p.at += 3;
            return try p.node(.all);
        }
        if (p.text[p.at] == '*' and p.endsWord(p.at + 1)) {
            const place = p.scope orelse {
                p.at += 1;
                return try p.node(.all);
            };
            return p.hasIn(place);
        }
        const start = p.at;
        const w = try p.word(p.scope == null);
        if (p.scope == null and p.at < p.text.len and p.text[p.at] == ':') {
            // A field, then its value.
            if (w.form != .whole or w.escaped) return p.fail(start, .unknown_field, error.Invalid);
            const place = p.placeOf(w.bytes) orelse return p.fail(start, .unknown_field, error.Invalid);
            p.at += 1;
            if (p.at == p.text.len) return p.fail(p.at, .unexpected, error.Invalid);
            p.scope = place;
            defer p.scope = null;
            return switch (p.text[p.at]) {
                '(' => p.group(),
                '"' => p.phraseIn(place),
                '[' => p.range(place),
                '/' => p.patternIn(place),
                else => v: {
                    if (p.text[p.at] == '*' and p.endsWord(p.at + 1)) break :v p.hasIn(place);
                    const at = p.at;
                    const value = try p.word(false);
                    break :v p.valueIn(place, value, at);
                },
            };
        }
        if (p.scope) |place| return p.valueIn(place, w, start);
        return p.anyDefault(w, start, null);
    }

    /// The `*` at the cursor: the documents that have a value in the field at
    /// `place`.
    fn hasIn(p: *Parser, place: u32) Error!?Node {
        if (p.schema[place].kind == .stored) return p.fail(p.at, .wrong_kind, error.Invalid);
        p.at += 1;
        return try p.node(.{ .has = place });
    }

    fn group(p: *Parser) Error!?Node {
        const open = p.at;
        try p.enter();
        p.at += 1;
        defer p.depth -= 1;
        p.skipSpace();
        if (!p.lenient) {
            if (p.at == p.text.len) return p.fail(open, .unclosed_group, error.Invalid);
            if (p.text[p.at] == ')') return p.fail(p.at, .unexpected, error.Invalid);
        }
        const n = try p.orExpr();
        p.skipSpace();
        if (p.at == p.text.len) return if (p.lenient) n else p.fail(open, .unclosed_group, error.Invalid);
        // An expression ends at the text's end or at a `)`.
        p.at += 1;
        return n;
    }

    /// Whether a word ends at `i`: the text's end, a space or a group's.
    fn endsWord(p: *const Parser, i: usize) bool {
        return i == p.text.len or std.ascii.isWhitespace(p.text[i]) or p.text[i] == ')' or p.text[i] == '^';
    }

    const Word = struct { bytes: []const u8, form: Form = .whole, escaped: bool = false };

    /// A word, its escapes taken: up to a space, a group's end, a quote, a
    /// boost, or when `field` may follow a colon. A last unescaped `*`
    /// makes it a prefix, and a last `~`, a digit after it or none, fuzzy.
    fn word(p: *Parser, field: bool) Error!Word {
        var out: std.ArrayList(u8) = .empty;
        var escaped = false;
        var form: Form = .whole;
        const start = p.at;
        while (p.at < p.text.len) {
            const c = p.text[p.at];
            if (std.ascii.isWhitespace(c) or c == '(' or c == ')' or c == '"' or c == '^' or (field and c == ':')) break;
            if (c == '\\') {
                if (p.at + 1 == p.text.len) {
                    if (!p.lenient) return p.fail(p.at, .unexpected, error.Invalid);
                    try out.append(p.arena, c);
                    p.at += 1;
                    break;
                }
                try out.append(p.arena, p.text[p.at + 1]);
                p.at += 2;
                escaped = true;
                continue;
            }
            if (c == '*' and p.endsWord(p.at + 1)) {
                p.at += 1;
                form = .prefix;
                break;
            }
            if (c == '~' and p.at > start) if (try p.edits()) |allowed| {
                form = .{ .fuzzy = allowed.edits };
                break;
            };
            try out.append(p.arena, c);
            p.at += 1;
        }
        if (p.at == start) return p.fail(p.at, .unexpected, error.Invalid);
        return .{ .bytes = out.items, .form = form, .escaped = escaped };
    }

    /// The edits the `~` at the cursor allows, null for as many as suit the
    /// word, passed over; or null when it does not end the word.
    fn edits(p: *Parser) Error!?struct { edits: ?u2 } {
        const start = p.at + 1;
        var end = start;
        while (end < p.text.len and std.ascii.isDigit(p.text[end])) end += 1;
        if (!p.endsWord(end)) return null;
        p.at = end;
        if (end == start) return .{ .edits = null };
        const n = std.fmt.parseInt(u2, p.text[start..end], 10) catch (fuzzy.most_edits + 1);
        if (n > fuzzy.most_edits) return p.fail(start, .bad_number, error.Invalid);
        return .{ .edits = n };
    }

    /// A word with no field: in any default field.
    fn anyDefault(p: *Parser, w: Word, at: usize, phrase: ?As) Error!?Node {
        // A phrase searches the default fields that can hold one; where none
        // can, and that is no error, each has its words.
        const holds = for (p.defaults) |d| {
            if (p.holdsPhrase(d.place)) break true;
        } else false;
        if (phrase != null and !holds and !p.lenient and p.defaults.len > 0) return p.fail(at, .wrong_kind, error.Invalid);
        var children: std.ArrayList(Node) = .empty;
        for (p.defaults) |d| {
            if (phrase != null and holds and !p.holdsPhrase(d.place)) continue;
            const n = if (phrase) |as| try p.phraseOf(d.place, w.bytes, as, at) else try p.valueIn(d.place, w, at);
            if (n) |one| try children.append(p.arena, try p.weighed(one, d.by));
        }
        return p.acrossFields(children.items);
    }

    /// Whether a quoted phrase is one in the field at `place`: a keyword's
    /// is its bytes.
    fn holdsPhrase(p: *const Parser, place: u32) bool {
        const f = p.schema[place];
        return f.kind != .text or f.positions;
    }

    fn weighed(p: *Parser, n: Node, by: f32) Error!Node {
        if (by == 1) return n;
        const boxed = try p.arena.create(Node);
        boxed.* = n;
        return p.node(.{ .boost = .{ .node = boxed, .by = by } });
    }

    /// A word's clauses in the default fields, joined as `across` says.
    fn acrossFields(p: *Parser, children: []const Node) Error!?Node {
        const tie = switch (p.across) {
            .sum => return p.joined(.@"or", children),
            .best => |b| b.tie,
        };
        if (children.len <= 1) return p.joined(.@"or", children);
        return try p.node(.{ .best = .{ .clauses = children, .tie = tie } });
    }

    /// A word's clause in the field at `place`.
    fn valueIn(p: *Parser, place: u32, w: Word, at: usize) Error!?Node {
        const f = p.schema[place];
        switch (f.kind) {
            .numeric => {
                if (w.form != .whole) return p.fail(at, .wrong_kind, error.Invalid);
                const one = try p.number(place, w.bytes, at);
                return try p.node(.{ .range = .{ .field = place, .min = one.min, .max = one.max } });
            },
            .stored => return p.fail(at, .wrong_kind, error.Invalid),
            .keyword => {
                const t: Tree.Term = .{ .field = place, .bytes = w.bytes };
                return try p.node(formed(t, w.form));
            },
            .text => {
                if (w.form != .whole) return switch (Pipeline.piece(f.analysis, w.bytes, p.term)) {
                    // Every term starts with nothing.
                    .none => null,
                    .several => p.fail(at, .prefix_words, error.Invalid),
                    .term => |term| try p.node(formed(.{ .field = place, .bytes = try p.arena.dupe(u8, term) }, w.form)),
                };
                return p.analyzed(place, w.bytes, at, if (f.positions) .{} else null);
            },
        }
    }

    /// The clause of one term, sought as `form` says.
    fn formed(t: Tree.Term, form: Form) Node {
        return switch (form) {
            .whole => .{ .term = t },
            .prefix => .{ .prefix = t },
            .fuzzy => |allowed| .{ .fuzzy = .{ .field = t.field, .bytes = t.bytes, .edits = allowed orelse fuzzy.editsFor(t.bytes) } },
        };
    }

    /// How a phrase is read: its slop, and whether its last word is a prefix.
    const As = struct { slop: u32 = 0, prefix: bool = false };

    /// The terms of a text, by position, and where its last word ends in it.
    const Analyzed = struct {
        terms: std.ArrayList([]const u8) = .empty,
        positions: std.ArrayList(u32) = .empty,
        end: usize = 0,
    };

    /// Gathers what `tokens` gives of the text at `at`. Each term is a clause,
    /// counted before it is kept.
    fn gather(p: *Parser, tokens: anytype, at: usize, out: *Analyzed) Error!void {
        const custom = @TypeOf(tokens) == *Analyzer.Tokens;
        while (if (custom) tokens.next() catch return p.fail(at, .bad_token, error.Invalid) else tokens.next()) |t| {
            out.end = @max(out.end, t.end);
            const n = out.terms.items.len;
            // Of several at one position the last stands for them: a whole
            // word kept beside its parts is found by the parts.
            if (n > 0 and out.positions.items[n - 1] == t.position) {
                out.terms.items[n - 1] = try p.arena.dupe(u8, t.term);
                continue;
            }
            try p.clause();
            try out.terms.append(p.arena, try p.arena.dupe(u8, t.term));
            try out.positions.append(p.arena, t.position);
        }
    }

    /// The clause of `text`, at `at`, analyzed as the field at `place`
    /// analyzes: one term, or the phrase of several as `phrase` says, or all
    /// of them when it is null.
    fn analyzed(p: *Parser, place: u32, text: []const u8, at: usize, phrase: ?As) Error!?Node {
        var got: Analyzed = .{};
        switch (p.schema[place].analysis) {
            inline .words, .words_and_identifiers => |_, analysis| {
                var tokens: Pipeline.Of(analysis) = .init(text, p.term);
                try p.gather(&tokens, at, &got);
            },
            .custom => |c| {
                var tokens: Analyzer.Tokens = .init(c, p.iterator, text);
                try p.gather(&tokens, at, &got);
            },
        }
        const terms = got.terms.items;
        const prefix = phrase != null and phrase.?.prefix and got.end == text.len;
        switch (terms.len) {
            0 => return null,
            1 => {
                const one: Tree.Term = .{ .field = place, .bytes = terms[0] };
                return if (prefix) .{ .prefix = one } else .{ .term = one };
            },
            else => {},
        }
        if (phrase) |as| return .{ .phrase = .{ .field = place, .terms = terms, .positions = got.positions.items, .slop = as.slop, .prefix = prefix } };
        const children = try p.arena.alloc(Node, terms.len);
        for (children, terms) |*c, t| c.* = .{ .term = .{ .field = place, .bytes = t } };
        return try p.node(.{ .@"and" = children });
    }

    /// A quoted phrase and its slop, in the field at `place` or the
    /// default fields.
    fn phraseIn(p: *Parser, within: ?u32) Error!?Node {
        const scope = if (p.lenient) p.worded(within) else within;
        const open = p.at;
        p.at += 1;
        var out: std.ArrayList(u8) = .empty;
        while (true) {
            if (p.at == p.text.len) {
                if (p.lenient) break;
                return p.fail(open, .unclosed_quote, error.Invalid);
            }
            const c = p.text[p.at];
            if (c == '"') break;
            if (c == '\\' and p.at + 1 < p.text.len) {
                try out.append(p.arena, p.text[p.at + 1]);
                p.at += 2;
                continue;
            }
            try out.append(p.arena, c);
            p.at += 1;
        }
        // Past the quote, if there is one.
        p.at = @min(p.at + 1, p.text.len);
        var as: As = .{};
        if (p.at < p.text.len and p.text[p.at] == '~') {
            p.at += 1;
            const start = p.at;
            while (p.at < p.text.len and std.ascii.isDigit(p.text[p.at])) p.at += 1;
            as.slop = std.fmt.parseInt(u32, p.text[start..p.at], 10) catch slop: {
                if (!p.lenient) return p.fail(start, .bad_number, error.Invalid);
                // The phrase stands without it, and what follows is words.
                p.at = start - 1;
                break :slop 0;
            };
        }
        if (p.at < p.text.len and p.text[p.at] == '*' and p.endsWord(p.at + 1)) {
            p.at += 1;
            as.prefix = true;
        }
        const w: Word = .{ .bytes = out.items };
        if (scope) |place| return p.phraseOf(place, w.bytes, as, open);
        return p.anyDefault(w, open, as);
    }

    fn phraseOf(p: *Parser, place: u32, text: []const u8, as: As, at: usize) Error!?Node {
        const f = p.schema[place];
        return switch (f.kind) {
            .numeric, .stored => p.fail(at, .wrong_kind, error.Invalid),
            .keyword => k: {
                const t: Tree.Term = .{ .field = place, .bytes = text };
                break :k try p.node(if (as.prefix) .{ .prefix = t } else .{ .term = t });
            },
            .text => if (f.positions) p.analyzed(place, text, at, as) else if (p.lenient) p.analyzed(place, text, at, null) else p.fail(at, .wrong_kind, error.Invalid),
        };
    }

    /// `/pattern/`, a regex term query in the field at `scope` or in each
    /// default field that holds terms; `\/` is a slash in the pattern.
    fn patternIn(p: *Parser, scope: ?u32) Error!?Node {
        const open = p.at;
        p.at += 1;
        var out: std.ArrayList(u8) = .empty;
        while (true) {
            if (p.at == p.text.len) return p.fail(open, .invalid_pattern, error.Invalid);
            const c = p.text[p.at];
            if (c == '/') break;
            if (c == '\\' and p.at + 1 < p.text.len) {
                // The delimiter's escape is the query's; every other is the pattern's.
                if (p.text[p.at + 1] != '/') try out.append(p.arena, c);
                try out.append(p.arena, p.text[p.at + 1]);
                p.at += 2;
                continue;
            }
            try out.append(p.arena, c);
            p.at += 1;
        }
        p.at += 1;
        if (p.lenient and !p.endsWord(p.at)) return p.fail(open, .invalid_pattern, error.Invalid);
        if (scope) |place| return p.patternOf(place, out.items, open);
        var children: std.ArrayList(Node) = .empty;
        for (p.defaults) |d| {
            if (try p.patternOf(d.place, out.items, open)) |n| try children.append(p.arena, try p.weighed(n, d.by));
        }
        return p.acrossFields(children.items);
    }

    /// `pattern`'s regex term query in the field at `place`.
    fn patternOf(p: *Parser, place: u32, text: []const u8, at: usize) Error!?Node {
        const f = p.schema[place];
        if (!f.hasTerms()) return p.fail(at, .wrong_kind, error.Invalid);
        const fold = f.foldsPatterns();
        const prepared = pattern.prepare(p.arena, p.gpa, text, fold) catch |err| switch (err) {
            error.Invalid => return p.fail(at, .invalid_pattern, error.Invalid),
            error.OutOfMemory => return error.OutOfMemory,
        };
        p.pattern_bytes += prepared.bytes;
        if (p.pattern_bytes > p.limits.pattern_bytes) return p.fail(at, .too_many_patterns, error.TooManyPatterns);
        return try p.node(.{ .regex = .{ .field = place, .pattern = prepared.source, .fold = fold, .bytes = prepared.bytes } });
    }

    /// `[a TO b]` in the numeric or keyword field at `place`.
    fn range(p: *Parser, place: u32) Error!?Node {
        const open = p.at;
        const texts = switch (p.schema[place].kind) {
            .numeric => false,
            .keyword => true,
            .text, .stored => return p.fail(open, .wrong_kind, error.Invalid),
        };
        p.at += 1;
        p.skipSpace();
        const min: Bound = if (texts) .{ .text = try p.textBound() } else .{ .number = try p.bound(place) };
        p.skipSpace();
        if (!p.keyword("TO")) return p.fail(p.at, if (p.at == p.text.len) .unclosed_range else .unexpected, error.Invalid);
        p.at += 2;
        p.skipSpace();
        const max: Bound = if (texts) .{ .text = try p.textBound() } else .{ .number = try p.bound(place) };
        p.skipSpace();
        if (p.at == p.text.len) return p.fail(open, .unclosed_range, error.Invalid);
        if (p.text[p.at] != ']') return p.fail(p.at, .unexpected, error.Invalid);
        p.at += 1;
        if (texts) return try p.node(.{ .between = .{ .field = place, .min = min.text, .max = max.text } });
        return try p.node(.{ .range = .{ .field = place, .min = min.number.min, .max = max.number.max } });
    }

    const Bound = union { number: Schema.Bounds, text: ?[]const u8 };

    /// A keyword range's bound: null for `*`, else a quoted text, or a word up
    /// to a blank or a `]`; a `\` takes the next byte as it is.
    fn textBound(p: *Parser) Error!?[]const u8 {
        if (p.at == p.text.len) return p.fail(p.at, .unclosed_range, error.Invalid);
        const start = p.at;
        const quoted = p.text[start] == '"';
        if (quoted) p.at += 1;
        var out: std.ArrayList(u8) = .empty;
        while (p.at < p.text.len) : (p.at += 1) {
            const c = p.text[p.at];
            if (quoted) {
                if (c == '"') {
                    p.at += 1;
                    return out.items;
                }
            } else if (std.ascii.isWhitespace(c) or c == ']') break;
            if (c == '\\') {
                p.at += 1;
                if (p.at == p.text.len) return p.fail(p.at - 1, .unexpected, error.Invalid);
            }
            try out.append(p.arena, p.text[p.at]);
        }
        if (quoted) return p.fail(start, .unclosed_quote, error.Invalid);
        if (p.at == start) return p.fail(start, .unexpected, error.Invalid);
        if (std.mem.eql(u8, p.text[start..p.at], "*")) return null;
        return out.items;
    }

    /// A range's bound: `*` for none, else a number.
    fn bound(p: *Parser, place: u32) Error!Schema.Bounds {
        if (p.at == p.text.len) return p.fail(p.at, .unclosed_range, error.Invalid);
        const kind = p.schema[place].value;
        if (p.text[p.at] == '*') {
            p.at += 1;
            return .open(kind);
        }
        const start = p.at;
        while (p.at < p.text.len and inNumber(kind, p.text[p.at], p.at == start)) p.at += 1;
        return p.number(place, p.text[start..p.at], start);
    }

    /// Whether `c` may stand in a number of `kind`, at its start if `first`.
    fn inNumber(kind: Schema.ValueKind, c: u8, first: bool) bool {
        return switch (kind) {
            .unsigned, .signed => std.ascii.isDigit(c) or (first and c == '-'),
            .float => std.ascii.isDigit(c) or std.mem.findScalar(u8, "+-.eE", c) != null,
            .boolean => std.ascii.isAlphabetic(c),
            .bytes => false,
        };
    }

    /// The column values of the numeric field at `place` that `text` says:
    /// one, or a float zero's two.
    fn number(p: *Parser, place: u32, text: []const u8, at: usize) Error!Schema.Bounds {
        switch (p.schema[place].value) {
            .unsigned => {
                const v = std.fmt.parseInt(u64, text, 10) catch return p.fail(at, .bad_number, error.Invalid);
                return .{ .min = v, .max = v };
            },
            .signed => {
                const v = std.fmt.parseInt(i64, text, 10) catch return p.fail(at, .bad_number, error.Invalid);
                return .{ .min = Schema.columnValue(v), .max = Schema.columnValue(v) };
            },
            .float => {
                // A decimal only: no name of an infinity or a NaN.
                for (text, 0..) |c, i| if (!inNumber(.float, c, i == 0)) return p.fail(at, .bad_number, error.Invalid);
                const v = std.fmt.parseFloat(f64, text) catch return p.fail(at, .bad_number, error.Invalid);
                if (!std.math.isFinite(v)) return p.fail(at, .bad_number, error.Invalid);
                return Schema.Bounds.of(f64, v, v) orelse p.fail(at, .bad_number, error.Invalid);
            },
            .boolean => {
                const v = if (std.mem.eql(u8, text, "true")) true else if (std.mem.eql(u8, text, "false")) false else return p.fail(at, .bad_number, error.Invalid);
                return .{ .min = Schema.columnValue(v), .max = Schema.columnValue(v) };
            },
            .bytes => aegis.assert.never("a numeric field's values are numbers"),
        }
    }
};

/// How a word is sought: as it is, as what a term starts with, or within some
/// edits, null for as many as suit its length.
pub const Form = union(enum) { whole, prefix, fuzzy: ?u2 };

/// What `parse` builds for a word in the field at `place`, on `arena`: a
/// term, a phrase of its parts or all of them, a prefix or a fuzzy term, a
/// keyword's bytes, a numeric field's one value; null when it analyzes to
/// nothing. The query builders build words with it. Nothing of `text` is
/// kept, here and in the two below.
pub fn wordClause(arena: *std.heap.ArenaAllocator, schema: []const Schema.Field, limits: Limits, place: u32, text: []const u8, form: Form) Error!?Node {
    var p = try builder(arena, schema, limits, text);
    return p.valueIn(place, .{ .bytes = p.text, .form = form }, 0);
}

/// What `parse` builds for `/pattern/` in the field at `place`.
pub fn patternClause(arena: *std.heap.ArenaAllocator, schema: []const Schema.Field, limits: Limits, place: u32, text: []const u8) Error!?Node {
    var p = try builder(arena, schema, limits, text);
    return p.patternOf(place, p.text, 0);
}

/// What `parse` builds for a quoted phrase in the field at `place`, its last
/// word a prefix when `prefix`.
pub fn phraseClause(arena: *std.heap.ArenaAllocator, schema: []const Schema.Field, limits: Limits, place: u32, text: []const u8, slop: u32, prefix: bool) Error!?Node {
    var p = try builder(arena, schema, limits, text);
    return p.phraseOf(place, p.text, .{ .slop = slop, .prefix = prefix }, 0);
}

/// What `parse` reads `text` as, on `arena`: a clause for a query built in
/// code.
pub fn textClause(arena: *std.heap.ArenaAllocator, schema: []const Schema.Field, text: aegis.input.Untrusted([]const u8), options: Options) Error!Node {
    return text.parse(Into{ .arena = arena.allocator(), .context = .{ .gpa = arena.child_allocator, .schema = schema, .options = options } }, readFor);
}

const Into = struct { arena: Allocator, context: Context };

fn readFor(into: Into, text: []const u8) Error!Node {
    return readInto(into.arena, into.context, text);
}

/// A parser that builds clauses of a copy of `text` on `arena`, as `parse`
/// builds them of bytes it gathered there: a clause may hold them.
fn builder(arena: *std.heap.ArenaAllocator, schema: []const Schema.Field, limits: Limits, text: []const u8) Allocator.Error!Parser {
    const a = arena.allocator();
    var p: Parser = .{ .arena = a, .gpa = arena.child_allocator, .schema = schema, .limits = limits, .diagnostics = null, .text = try a.dupe(u8, text), .term = undefined, .iterator = undefined, .defaults = &.{} };
    try p.makeRoom();
    return p;
}
