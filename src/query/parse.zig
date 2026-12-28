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
//! - `field:*` is the documents that have a value in the field: all of them
//!   where it has one always. An empty text is a value.
//! - `*` alone (or `*:*`) matches every document; `^2.5` after a clause boosts it.
//! - `\` takes the next byte as it is, so `\:`, `\*` and `\"` are plain.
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
    /// positions, a word or prefix on a numeric field, a range on one that
    /// is not numeric, anything on one that is only stored.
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
    limits: Limits = .{},
    /// Told where and why the query does not read.
    diagnostics: ?*Diagnostics = null,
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
    const arena = tree.arena.allocator();
    var p: Parser = .{
        .arena = arena,
        .gpa = c.gpa,
        .schema = c.schema,
        .limits = c.options.limits,
        .diagnostics = c.options.diagnostics,
        .text = text,
        .term = undefined,
        .iterator = undefined,
        .defaults = undefined,
    };
    try p.makeRoom();
    p.defaults = try p.defaultsOf(c.options.fields);
    p.skipSpace();
    if (p.at < text.len) {
        tree.root = try p.orExpr() orelse .none;
        p.skipSpace();
        if (p.at < text.len) return p.fail(p.at, .unexpected, error.Invalid);
    }
    Tree.check(&tree.root, c.schema, c.options.limits) catch |err| return switch (err) {
        error.TooManyClauses => p.fail(0, .too_many_clauses, error.TooManyClauses),
        error.TooManyPatterns => p.fail(0, .too_many_patterns, error.TooManyPatterns),
        error.TooDeep => p.fail(0, .too_deep, error.TooDeep),
        error.Invalid => aegis.assert.never("the parser builds only trees of its schema"),
    };
    return tree;
}

const Parser = struct {
    arena: Allocator,
    /// What is not kept is taken from it and freed.
    gpa: Allocator,
    schema: []const Schema.Field,
    limits: Limits,
    diagnostics: ?*Diagnostics,
    text: []const u8,
    at: usize = 0,
    /// Where analysis writes a term, and what one of the caller's own runs
    /// in.
    term: []u8,
    iterator: Analyzer.Memory,
    /// The places a word with no field searches.
    defaults: []const u32,
    /// The field a group is scoped to, if any.
    scope: ?u32 = null,
    clauses: u32 = 0,
    pattern_bytes: u64 = 0,
    depth: u32 = 0,

    fn fail(p: *Parser, offset: usize, problem: Problem, err: Error) Error {
        if (p.diagnostics) |d| d.* = .{ .offset = offset, .problem = problem };
        return err;
    }

    /// Makes room for what analysis writes of any part of the text.
    fn makeRoom(p: *Parser) Allocator.Error!void {
        const own = Schema.iteratorBytes(p.schema);
        p.iterator = try p.arena.alignedAlloc(u8, Analyzer.alignment, own);
        p.term = try p.arena.alloc(u8, @max(words.foldBytes(p.text.len), if (own > 0) Analyzer.token_bytes else 0));
    }

    fn defaultsOf(p: *Parser, names: ?[]const []const u8) Error![]const u32 {
        var out: std.ArrayList(u32) = .empty;
        if (names) |list| {
            for (list) |name| {
                const place = p.placeOf(name) orelse return p.fail(0, .unknown_field, error.Invalid);
                if (!p.schema[place].hasTerms()) return p.fail(0, .wrong_kind, error.Invalid);
                try out.append(p.arena, place);
            }
        } else for (p.schema, 0..) |f, place| {
            if (f.kind == .text) try out.append(p.arena, @intCast(place));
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

    fn orExpr(p: *Parser) Error!?Node {
        var children: std.ArrayList(Node) = .empty;
        if (try p.andExpr()) |n| try children.append(p.arena, n);
        while (true) {
            p.skipSpace();
            if (!p.keyword("OR")) break;
            p.at += 2;
            p.skipSpace();
            if (p.at == p.text.len or p.text[p.at] == ')' or p.keyword("OR")) return p.fail(p.at, .unexpected, error.Invalid);
            if (try p.andExpr()) |n| try children.append(p.arena, n);
        }
        return try p.joined(.@"or", children.items);
    }

    fn andExpr(p: *Parser) Error!?Node {
        var children: std.ArrayList(Node) = .empty;
        var any = false;
        while (true) {
            p.skipSpace();
            if (p.at == p.text.len or p.text[p.at] == ')' or p.keyword("OR")) break;
            if (p.keyword("AND")) {
                if (!any) return p.fail(p.at, .unexpected, error.Invalid);
                p.at += 3;
                p.skipSpace();
                if (p.at == p.text.len or p.text[p.at] == ')' or p.keyword("OR") or p.keyword("AND")) return p.fail(p.at, .unexpected, error.Invalid);
                continue;
            }
            any = true;
            if (try p.unary()) |n| try children.append(p.arena, n);
        }
        if (!any) return p.fail(p.at, .unexpected, error.Invalid);
        return try p.joined(.@"and", children.items);
    }

    /// `children` joined by `tag`: null for none, the one for one.
    fn joined(p: *Parser, comptime tag: std.meta.Tag(Node), children: []const Node) Error!?Node {
        return switch (children.len) {
            0 => null,
            1 => children[0],
            else => try p.node(@unionInit(Node, @tagName(tag), children)),
        };
    }

    fn unary(p: *Parser) Error!?Node {
        const negated = if (p.at + 1 < p.text.len and p.text[p.at] == '-' and !std.ascii.isWhitespace(p.text[p.at + 1])) w: {
            p.at += 1;
            break :w true;
        } else if (p.keyword("NOT")) w: {
            p.at += 3;
            p.skipSpace();
            if (p.at == p.text.len or p.text[p.at] == ')') return p.fail(p.at, .unexpected, error.Invalid);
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
        const by = std.fmt.parseFloat(f32, p.text[start..p.at]) catch return p.fail(start, .bad_number, error.Invalid);
        if (!std.math.isFinite(by)) return p.fail(start, .bad_number, error.Invalid);
        return by;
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
        if (p.at < p.text.len and p.text[p.at] == ')') return p.fail(p.at, .unexpected, error.Invalid);
        if (p.at == p.text.len) return p.fail(open, .unclosed_group, error.Invalid);
        const n = try p.orExpr();
        p.skipSpace();
        if (p.at == p.text.len or p.text[p.at] != ')') return p.fail(open, .unclosed_group, error.Invalid);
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
                if (p.at + 1 == p.text.len) return p.fail(p.at, .unexpected, error.Invalid);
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
        const n = std.fmt.parseInt(u2, p.text[start..end], 10) catch fuzzy.most_edits + 1;
        if (n > fuzzy.most_edits) return p.fail(start, .bad_number, error.Invalid);
        return .{ .edits = n };
    }

    /// A word with no field: in any default field.
    fn anyDefault(p: *Parser, w: Word, at: usize, phrase: ?As) Error!?Node {
        var children: std.ArrayList(Node) = .empty;
        var took: usize = 0;
        for (p.defaults) |place| {
            const f = p.schema[place];
            // A phrase searches the default fields that can hold one.
            if (phrase != null and f.kind == .text and !f.positions) continue;
            took += 1;
            const n = if (phrase) |as| try p.phraseOf(place, w.bytes, as, at) else try p.valueIn(place, w, at);
            if (n) |one| try children.append(p.arena, one);
        }
        if (phrase != null and took == 0 and p.defaults.len > 0) return p.fail(at, .wrong_kind, error.Invalid);
        return p.joined(.@"or", children.items);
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
    fn phraseIn(p: *Parser, scope: ?u32) Error!?Node {
        const open = p.at;
        p.at += 1;
        var out: std.ArrayList(u8) = .empty;
        while (true) {
            if (p.at == p.text.len) return p.fail(open, .unclosed_quote, error.Invalid);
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
        p.at += 1;
        var as: As = .{};
        if (p.at < p.text.len and p.text[p.at] == '~') {
            p.at += 1;
            const start = p.at;
            while (p.at < p.text.len and std.ascii.isDigit(p.text[p.at])) p.at += 1;
            as.slop = std.fmt.parseInt(u32, p.text[start..p.at], 10) catch return p.fail(start, .bad_number, error.Invalid);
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
            .text => if (!f.positions) p.fail(at, .wrong_kind, error.Invalid) else p.analyzed(place, text, at, as),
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
        if (scope) |place| return p.patternOf(place, out.items, open);
        var children: std.ArrayList(Node) = .empty;
        for (p.defaults) |place| {
            if (try p.patternOf(place, out.items, open)) |n| try children.append(p.arena, n);
        }
        return p.joined(.@"or", children.items);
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

    /// `[a TO b]` in the numeric field at `place`.
    fn range(p: *Parser, place: u32) Error!?Node {
        const open = p.at;
        if (p.schema[place].kind != .numeric) return p.fail(open, .wrong_kind, error.Invalid);
        p.at += 1;
        p.skipSpace();
        const min = (try p.bound(place)).min;
        p.skipSpace();
        if (!p.keyword("TO")) return p.fail(p.at, if (p.at == p.text.len) .unclosed_range else .unexpected, error.Invalid);
        p.at += 2;
        p.skipSpace();
        const max = (try p.bound(place)).max;
        p.skipSpace();
        if (p.at == p.text.len) return p.fail(open, .unclosed_range, error.Invalid);
        if (p.text[p.at] != ']') return p.fail(p.at, .unexpected, error.Invalid);
        p.at += 1;
        return try p.node(.{ .range = .{ .field = place, .min = min, .max = max } });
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

/// A parser that builds clauses of a copy of `text` on `arena`, as `parse`
/// builds them of bytes it gathered there: a clause may hold them.
fn builder(arena: *std.heap.ArenaAllocator, schema: []const Schema.Field, limits: Limits, text: []const u8) Allocator.Error!Parser {
    const a = arena.allocator();
    var p: Parser = .{ .arena = a, .gpa = arena.child_allocator, .schema = schema, .limits = limits, .diagnostics = null, .text = try a.dupe(u8, text), .term = undefined, .iterator = undefined, .defaults = &.{} };
    try p.makeRoom();
    return p;
}
