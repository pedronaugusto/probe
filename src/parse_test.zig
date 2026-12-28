//! The query language: what each form reads as, where and why a query does
//! not read, any bytes read without harm (a tree of the schema within the
//! limits, or an error at a byte inside the text), any tree printed in the
//! language read back as itself, and a query's words meeting the indexed
//! text through the same analysis.
const std = @import("std");
const shakedown = @import("shakedown");
const query = @import("query.zig");
const Schema = @import("Schema.zig");
const Limits = @import("Limits.zig");
const Writer = @import("Writer.zig");
const Reader = @import("Reader.zig");
const segment = @import("segment.zig");

const testing = std.testing;
const expect = @import("shakedown").expect;
const gen = shakedown.gen;
const io = testing.io;
const Tree = query.Tree;
const parse = query.parse;
const Node = Tree.Node;

const schema = [_]Schema.Field{
    .{ .name = "body", .kind = .text, .positions = true, .analysis = .words_and_identifiers },
    .{ .name = "title", .kind = .text },
    .{ .name = "level", .kind = .keyword },
    .{ .name = "n", .kind = .numeric, .value = .unsigned },
    .{ .name = "at", .kind = .numeric, .value = .signed },
    .{ .name = "path", .kind = .keyword },
    .{ .name = "price", .kind = .numeric, .value = .float },
    .{ .name = "open", .kind = .numeric, .value = .boolean },
    .{ .name = "url", .kind = .stored, .stored = true },
};
const body = 0;
const title = 1;
const level = 2;
const n_field = 3;
const at_field = 4;
const path = 5;
const price = 6;
const open = 7;

fn read(text: []const u8, options: parse.Options) parse.Error!Tree {
    return parse.parse(testing.allocator, &schema, .init(text), options);
}

fn equal(a: *const Node, b: *const Node) bool {
    if (std.meta.activeTag(a.*) != std.meta.activeTag(b.*)) return false;
    return switch (a.*) {
        .term => |t| t.field == b.term.field and std.mem.eql(u8, t.bytes, b.term.bytes),
        .prefix => |t| t.field == b.prefix.field and std.mem.eql(u8, t.bytes, b.prefix.bytes),
        .fuzzy => |z| z.field == b.fuzzy.field and z.edits == b.fuzzy.edits and std.mem.eql(u8, z.bytes, b.fuzzy.bytes),
        .regex => |x| x.field == b.regex.field and x.fold == b.regex.fold and std.mem.eql(u8, x.pattern, b.regex.pattern),
        .phrase => |p| p.field == b.phrase.field and p.slop == b.phrase.slop and p.prefix == b.phrase.prefix and std.mem.eql(u32, p.positions, b.phrase.positions) and p.terms.len == b.phrase.terms.len and for (p.terms, b.phrase.terms) |x, y| {
            if (!std.mem.eql(u8, x, y)) break false;
        } else true,
        .range => |r| std.meta.eql(r, b.range),
        .has => |place| place == b.has,
        .all, .none => true,
        .@"and", .@"or" => |children| {
            const other = if (a.* == .@"and") b.@"and" else b.@"or";
            if (children.len != other.len) return false;
            for (children, other) |*x, *y| if (!equal(x, y)) return false;
            return true;
        },
        .not => |child| equal(child, b.not),
        .boost => |x| x.by == b.boost.by and equal(x.node, b.boost.node),
        // The language has no word for one.
        .adjust => false,
    };
}

fn expectReads(text: []const u8, want: Node) !void {
    var t = try read(text, .{});
    defer t.deinit();
    if (!equal(&t.root, &want)) {
        std.debug.print("{s}: read as {any}\n", .{ text, t.root });
        return error.TestUnexpectedResult;
    }
}

fn term(field: u32, bytes: []const u8) Node {
    return .{ .term = .{ .field = field, .bytes = bytes } };
}

fn fuzzy(field: u32, bytes: []const u8, edits: u2) Node {
    return .{ .fuzzy = .{ .field = field, .bytes = bytes, .edits = edits } };
}

/// A word in the default fields, the text ones. Built at compile time, so its clauses are static
/// memory: built at run time they were this call's stack, gone when it returned.
fn anyText(comptime bytes: []const u8) Node {
    return comptime .{ .@"or" = &.{ term(body, bytes), term(title, bytes) } };
}

test "each form of the language reads as its tree" {
    try expectReads("", .none);
    try expectReads("   ", .none);
    try expectReads("Alpha", anyText("alpha"));
    try expectReads("body:alpha", term(body, "alpha"));
    try expectReads("level:ERR", term(level, "ERR"));
    try expectReads("body:alpha body:beta", .{ .@"and" = &.{ term(body, "alpha"), term(body, "beta") } });
    try expectReads("body:alpha AND body:beta", .{ .@"and" = &.{ term(body, "alpha"), term(body, "beta") } });
    try expectReads("body:alpha OR body:beta level:x", .{ .@"or" = &.{ term(body, "alpha"), .{ .@"and" = &.{ term(body, "beta"), term(level, "x") } } } });
    try expectReads("-body:alpha", .{ .not = &term(body, "alpha") });
    try expectReads("NOT body:alpha", .{ .not = &term(body, "alpha") });
    try expectReads("body:(alpha OR beta)", .{ .@"or" = &.{ term(body, "alpha"), term(body, "beta") } });
    try expectReads("body:alpha^2.5", .{ .boost = .{ .node = &term(body, "alpha"), .by = 2.5 } });
    try expectReads("body:\"Segment merge\"~2", .{ .phrase = .{ .field = body, .terms = &.{ "segment", "merge" }, .positions = &.{ 0, 1 }, .slop = 2 } });
    // Its last word a prefix, unless something follows it.
    const typed: Node = .{ .phrase = .{ .field = body, .terms = &.{ "segment", "mer" }, .positions = &.{ 0, 1 }, .prefix = true } };
    try expectReads("body:\"Segment mer\"*", typed);
    try expectReads("\"Segment mer\"* body:x", .{ .@"and" = &.{ typed, term(body, "x") } });
    try expectReads("body:\"Segment mer\"~2*^2", .{ .boost = .{ .node = &.{ .phrase = .{ .field = body, .terms = &.{ "segment", "mer" }, .positions = &.{ 0, 1 }, .slop = 2, .prefix = true } }, .by = 2 } });
    try expectReads("body:\"Segment mer \"*", .{ .phrase = .{ .field = body, .terms = &.{ "segment", "mer" }, .positions = &.{ 0, 1 } } });
    try expectReads("body:\"Seg\"*", .{ .prefix = .{ .field = body, .bytes = "seg" } });
    try expectReads("body:\"Seg \"*", term(body, "seg"));
    try expectReads("level:\"two wo\"*", .{ .prefix = .{ .field = level, .bytes = "two wo" } });
    try expectReads("body:\"!!\"*", .none);
    // Within edits: by the word's length, or as said.
    try expectReads("body:Merge~1", fuzzy(body, "merge", 1));
    try expectReads("body:Merge~2^2", .{ .boost = .{ .node = &fuzzy(body, "merge", 2), .by = 2 } });
    try expectReads("(level:ab~0)", fuzzy(level, "ab", 0));
    for ([_][]const u8{ "ab", "\u{e9}\u{e9}", "abc", "\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}", "abcdef" }, [_]u2{ 0, 0, 1, 1, 2 }) |word, edits| {
        var buffer: [32]u8 = undefined;
        try expectReads(try std.mem.print(&buffer, "level:{s}~", .{word}), fuzzy(level, word, edits));
    }
    try expectReads("body:!~", .none);
    // Not at a word's end, alone or escaped, it is a byte.
    try expectReads("level:a~b", term(level, "a~b"));
    try expectReads("level:~", term(level, "~"));
    try expectReads("level:a\\~", term(level, "a~"));
    // An identifier is the phrase of its parts, which find it whole.
    try expectReads("body:parseSpan", .{ .phrase = .{ .field = body, .terms = &.{ "parse", "span" }, .positions = &.{ 0, 1 } } });
    // Without positions, all of the parts.
    try expectReads("title:max-bytes", .{ .@"and" = &.{ term(title, "max"), term(title, "bytes") } });
    try expectReads("body:Pars*", .{ .prefix = .{ .field = body, .bytes = "pars" } });
    try expectReads("level:src/*", .{ .prefix = .{ .field = level, .bytes = "src/" } });
    try expectReads("level:\"two words\"", term(level, "two words"));
    try expectReads("n:[10 TO *]", .{ .range = .{ .field = n_field, .min = 10, .max = std.math.maxInt(u64) } });
    try expectReads("n:7", .{ .range = .{ .field = n_field, .min = 7, .max = 7 } });
    try expectReads("at:[-5 TO 5]", .{ .range = .{ .field = at_field, .min = Schema.columnValue(@as(i64, -5)), .max = Schema.columnValue(@as(i64, 5)) } });
    for ([_]u32{ body, level, n_field }, [_][]const u8{ "body:*", "level:*", "n:(*)" }) |place, text| try expectReads(text, .{ .has = place });
    try expectReads("level:*^2", .{ .boost = .{ .node = &.{ .has = level }, .by = 2 } });
    try expectReads("level:\\*", term(level, "*"));
    try expectReads("*", .all);
    try expectReads("*:*", .all);
    try expectReads("level:a\\:b\\*", term(level, "a:b*"));
    // The design's example: a phrase in the default fields that keep
    // positions, a level, a path prefix, a word excluded.
    try expectReads("\"segment merge\" level:err path:src/* -test", .{ .@"and" = &.{
        .{ .phrase = .{ .field = body, .terms = &.{ "segment", "merge" }, .positions = &.{ 0, 1 } } },
        term(level, "err"),
        .{ .prefix = .{ .field = path, .bytes = "src/" } },
        .{ .not = &anyText("test") },
    } });
    // Words that analyze to nothing leave no clause.
    try expectReads("body:!!! body:alpha", term(body, "alpha"));
    // A letter that folds to nothing: a word of it alone, and its prefix.
    for ([_][]const u8{ "body:\u{3164}", "body:\u{3164}*", "body:\u{115F}*", "-body:\u{3164}*" }) |text| try expectReads(text, .none);
    try expectReads("body:\u{3164}* body:alpha", term(body, "alpha"));
}

fn range(field: u32, bounds: Schema.Bounds) Node {
    return .{ .range = .{ .field = field, .min = bounds.min, .max = bounds.max } };
}

test "a float field takes decimals, and a boolean one true or false" {
    const of = Schema.Bounds.of;
    try expectReads("price:1.5", range(price, of(f64, 1.5, 1.5).?));
    try expectReads("price:-2.5e3", range(price, of(f64, -2500, -2500).?));
    try expectReads("price:[-1.25 TO 1e+2]", range(price, of(f64, -1.25, 100).?));
    try expectReads("price:[* TO .5]", range(price, of(f64, null, 0.5).?));
    try expectReads("price:[* TO *]", range(price, .open(.float)));
    try expectReads("open:true", range(open, of(bool, true, true).?));
    try expectReads("open:[false TO true]", range(open, of(bool, false, true).?));
    for ([_][]const u8{ "price:nan", "price:inf", "price:-inf", "price:1e999", "price:1_000", "price:0x10", "price:1.2.3", "price:." }) |text| {
        try expectFails(text, error.Invalid, 6, .bad_number);
    }
    for ([_][]const u8{ "open:yes", "open:TRUE", "open:1" }) |text| try expectFails(text, error.Invalid, 5, .bad_number);
}

test "a field that is only stored takes no clause" {
    for ([_][]const u8{ "url:a", "url:a*", "url:\"a\"", "url:/a/", "url:[1 TO 2]", "url:*" }) |text| try expectFails(text, error.Invalid, 4, .wrong_kind);
    try expect.failure(error.Invalid, read("a", .{ .fields = &.{"url"} }));
    const limits: Limits = .{};
    for ([_]Node{ term(8, "a"), .{ .prefix = .{ .field = 8, .bytes = "a" } }, range(8, .{ .min = 0, .max = 1 }), .{ .has = 8 } }) |node| {
        try expect.failure(error.Invalid, Tree.check(&node, &schema, limits));
    }
}

fn expectFails(text: []const u8, err: parse.Error, offset: usize, problem: parse.Problem) !void {
    var d: parse.Diagnostics = .{};
    try expect.failure(err, read(text, .{ .diagnostics = &d, .limits = .{ .clauses = 8, .depth = 4 } }));
    try expect.equal(offset, d.offset);
    try expect.equal(problem, d.problem);
}

test "a query that does not read says where and why" {
    try expectFails("body:\"open", error.Invalid, 5, .unclosed_quote);
    try expectFails("(alpha", error.Invalid, 0, .unclosed_group);
    try expectFails("alpha)", error.Invalid, 5, .unexpected);
    try expectFails("nope:alpha", error.Invalid, 0, .unknown_field);
    try expectFails("title:\"a b\"", error.Invalid, 6, .wrong_kind);
    try expectFails("level:[1 TO 2]", error.Invalid, 6, .wrong_kind);
    try expectFails("level:abc~3", error.Invalid, 10, .bad_number);
    try expectFails("n:5~1", error.Invalid, 2, .wrong_kind);
    try expectFails("body:a-b~", error.Invalid, 5, .prefix_words);
    try expectFails("n:abc", error.Invalid, 2, .bad_number);
    try expectFails("n:-1", error.Invalid, 2, .bad_number);
    try expectFails("n:[1 TO 2", error.Invalid, 2, .unclosed_range);
    try expectFails("body:alpha^x", error.Invalid, 11, .bad_number);
    try expectFails("OR alpha", error.Invalid, 0, .unexpected);
    try expectFails("alpha OR", error.Invalid, 8, .unexpected);
    try expectFails("((((((alpha))))))", error.TooDeep, 4, .too_deep);
    const many = "level:a level:b level:c level:d level:e level:f level:g level:h level:i";
    try expectFails(many, error.TooManyClauses, many.len, .too_many_clauses);
}

test "each term of a phrase is a clause of the query" {
    const limits: Limits = .{ .clauses = 8, .depth = 4 };
    var longest = try read("body:\"a b c d e f g h\"", .{ .limits = limits });
    defer longest.deinit();
    try expect.equal(@as(usize, 8), longest.root.phrase.terms.len);
    // Quoted, split out of one word, and the words of a field with no
    // positions with the node that joins them.
    for ([_][]const u8{ "body:\"a b c d e f g h i\"", "body:a-b-c-d-e-f-g-h-i", "title:a-b-c-d-e-f-g-h", "body:x body:\"a b c d e f g\"" }) |text|
        try expectFails(text, error.TooManyClauses, text.len, .too_many_clauses);
    const terms: [9][]const u8 = @splat("a");
    const positions = [_]u32{ 0, 1, 2, 3, 4, 5, 6, 7, 8 };
    try Tree.check(&.{ .phrase = .{ .field = body, .terms = terms[0..8], .positions = positions[0..8] } }, &schema, limits);
    try expect.failure(error.TooManyClauses, Tree.check(&.{ .phrase = .{ .field = body, .terms = &terms, .positions = &positions } }, &schema, limits));
}

/// Any bytes read as a tree of the schema within the limits, or as an
/// error whose diagnostics lie inside the text.
fn readsAnyBytes(_: void, case: *shakedown.Case) anyerror!void {
    var buffer: [96]u8 = undefined;
    // Bytes of the language's alphabet often, any bytes at times.
    const alphabet = "abAB:\"()*^~-\\[]TO ORANDNOT 0129.,bodytitlelevelnat";
    const len = gen.intRange(case.source, usize, 0, buffer.len);
    for (buffer[0..len]) |*b| b.* = if (gen.intRange(case.source, u8, 0, 7) == 0) gen.int(case.source, u8) else alphabet[gen.intRange(case.source, usize, 0, alphabet.len - 1)];
    const limits: Limits = .{ .clauses = 12, .depth = 5 };
    var d: parse.Diagnostics = .{ .offset = std.math.maxInt(usize) };
    if (read(buffer[0..len], .{ .limits = limits, .diagnostics = &d })) |t| {
        var tree = t;
        defer tree.deinit();
        try Tree.check(&tree.root, &schema, limits);
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => try testing.expect(d.offset <= len),
    }
}

test "any bytes read as a tree of the schema within the limits, or fail at a byte inside them" {
    try shakedown.check(testing.allocator, {}, readsAnyBytes, .{ .seed = 0x7061_7273, .cases = 20_000 });
}

const vocabulary = [_][]const u8{ "alpha", "beta", "gamma", "x" };

/// A tree the language prints: terms, phrases, prefixes and ranges in
/// their fields, joined by `and`, `or`, `not` and boosts, no join of one.
fn treeOf(arena: std.mem.Allocator, s: *shakedown.Source, depth: u8) !Node {
    if (depth == 0 or gen.intRange(s, u8, 0, 2) == 0) return switch (gen.intRange(s, u8, 0, 7)) {
        7 => fuzzy(([_]u32{ body, level })[gen.intRange(s, usize, 0, 1)], vocabulary[gen.intRange(s, usize, 0, vocabulary.len - 1)], gen.intRange(s, u2, 0, 2)),
        0 => term(([_]u32{ body, title })[gen.intRange(s, usize, 0, 1)], vocabulary[gen.intRange(s, usize, 0, vocabulary.len - 1)]),
        1 => term(level, ([_][]const u8{ "ERR", "a:b", "x y", "q*" })[gen.intRange(s, usize, 0, 3)]),
        2 => p: {
            const len = gen.intRange(s, usize, 2, 3);
            const ts = try arena.alloc([]const u8, len);
            const ps = try arena.alloc(u32, len);
            for (ts, ps, 0..) |*t, *p, i| {
                t.* = vocabulary[gen.intRange(s, usize, 0, vocabulary.len - 1)];
                p.* = @intCast(i);
            }
            break :p .{ .phrase = .{ .field = body, .terms = ts, .positions = ps, .slop = gen.intRange(s, u32, 0, 3), .prefix = gen.boolean(s) } };
        },
        3 => .{ .prefix = .{ .field = ([_]u32{ body, level })[gen.intRange(s, usize, 0, 1)], .bytes = vocabulary[gen.intRange(s, usize, 0, vocabulary.len - 1)] } },
        4 => .{ .range = .{ .field = n_field, .min = gen.intRange(s, u64, 0, 9), .max = gen.intRange(s, u64, 10, 99) } },
        5 => .{ .has = ([_]u32{ body, level, n_field })[gen.intRange(s, usize, 0, 2)] },
        else => .all,
    };
    return switch (gen.intRange(s, u8, 0, 3)) {
        0, 1 => |kind| j: {
            const children = try arena.alloc(Node, gen.intRange(s, usize, 2, 3));
            for (children) |*c| c.* = try treeOf(arena, s, depth - 1);
            break :j if (kind == 0) .{ .@"and" = children } else .{ .@"or" = children };
        },
        2 => n: {
            const child = try arena.create(Node);
            child.* = try treeOf(arena, s, depth - 1);
            break :n .{ .not = child };
        },
        else => b: {
            const child = try arena.create(Node);
            child.* = try treeOf(arena, s, depth - 1);
            break :b .{ .boost = .{ .node = child, .by = ([_]f32{ 0.5, 1.5, 2 })[gen.intRange(s, usize, 0, 2)] } };
        },
    };
}

/// `node` in the language, each join in parentheses.
fn print(out: *std.Io.Writer, node: *const Node) !void {
    switch (node.*) {
        .term => |t| {
            try out.print("{s}:", .{schema[t.field].name});
            for (t.bytes) |c| {
                if (c == ':' or c == '*' or c == ' ') try out.writeByte('\\');
                try out.writeByte(c);
            }
        },
        .prefix => |t| try out.print("{s}:{s}*", .{ schema[t.field].name, t.bytes }),
        .fuzzy => |z| try out.print("{s}:{s}~{d}", .{ schema[z.field].name, z.bytes, z.edits }),
        .regex => |x| {
            try out.print("{s}:/", .{schema[x.field].name});
            for (x.pattern) |c| {
                if (c == '/') try out.writeByte('\\');
                try out.writeByte(c);
            }
            try out.writeByte('/');
        },
        .phrase => |p| {
            try out.print("{s}:\"", .{schema[p.field].name});
            for (p.terms, 0..) |t, i| try out.print("{s}{s}", .{ if (i > 0) " " else "", t });
            try out.print("\"~{d}{s}", .{ p.slop, if (p.prefix) "*" else "" });
        },
        .range => |r| try out.print("n:[{d} TO {d}]", .{ r.min, r.max }),
        .has => |place| try out.print("{s}:*", .{schema[place].name}),
        .all => try out.writeAll("*"),
        .none, .adjust => unreachable, // unreachable: `treeOf` makes neither
        .@"and", .@"or" => |children| {
            try out.writeByte('(');
            for (children, 0..) |*c, i| {
                if (i > 0) try out.writeAll(if (node.* == .@"and") " AND " else " OR ");
                try print(out, c);
            }
            try out.writeByte(')');
        },
        .not => |child| {
            try out.writeAll("-");
            try print(out, child);
        },
        .boost => |b| {
            try out.writeByte('(');
            try print(out, b.node);
            try out.print(")^{d}", .{b.by});
        },
    }
}

fn readsBack(_: void, case: *shakedown.Case) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const want = try treeOf(arena_state.allocator(), case.source, 3);
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try print(&text.writer, &want);
    var got = try read(text.written(), .{});
    defer got.deinit();
    // A boost of a join reads as the join boosted; one of a leaf likewise.
    if (!equal(&got.root, &want)) {
        std.debug.print("{s}\n", .{text.written()});
        return error.TestUnexpectedResult;
    }
}

test "any tree printed in the language reads back as itself" {
    try shakedown.check(testing.allocator, {}, readsBack, .{ .seed = 0x6261_636b, .cases = 3000 });
}

test "a query's words meet the indexed text through the same analysis" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var w: Writer = try .open(gpa, io, tmp.dir, &schema, .{ .durability = .none });
    defer w.deinit(io);
    const texts = [_][]const u8{ "we call parseSpan here", "parse the span", "a parse span" };
    for (texts, 0..) |t, id| {
        const values = [_]segment.write.Value{ .{ .text = t }, .{ .text = "" }, .{ .keyword = "INFO" }, .{ .numeric = @intCast(id) }, .{ .numeric = 0 }, .{ .keyword = "src/a.zig" } };
        try w.add(io, .{ .id = .{ .integer = @intCast(id) }, .values = &values });
    }
    _ = try w.commit(io);
    var r = try Reader.open(gpa, io, tmp.dir, &schema, .{});
    defer r.deinit();
    const cases = [_]struct { text: []const u8, count: u64 }{
        // The identifier and the two words side by side, not apart.
        .{ .text = "parseSpan", .count = 2 },
        .{ .text = "\"parse span\"", .count = 2 },
        .{ .text = "\"parse span\"~1", .count = 3 },
        .{ .text = "parse span", .count = 3 },
        .{ .text = "pars* -level:INFO", .count = 0 },
        .{ .text = "n:[1 TO 2]", .count = 2 },
    };
    for (cases) |c| {
        var t = try read(c.text, .{});
        defer t.deinit();
        try expect.equal(c.count, try query.exec.count(gpa, io, &r, &t.root, .{}));
    }
}
