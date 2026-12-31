//! Queries against the exact reference (`testing/reference.zig`): over
//! snapshots of several segments with skewed statistics (a segment of long
//! documents beside one of short ones, a term common in one segment and
//! rare in the rest, documents deleted, updated and merged away, segments
//! added and merged between queries on a snapshot reopened), every
//! query's best hits equal the reference's bit for bit in score and order,
//! its count equals the reference's, and every score is within 1e-5 of
//! BM25 computed apart in `f64`. A phrase's frequency equals the one found
//! by trying every chain of positions. The snapshots' ids are of either
//! kind, each hit's its document's. Over a segment whose sections are
//! damaged, every query answers within the segment or is `Corrupt`.
const std = @import("std");
const shakedown = @import("shakedown");
const Writer = @import("Writer.zig");
const Reader = @import("Reader.zig");
const Schema = @import("Schema.zig");
const Limits = @import("Limits.zig");
const query = @import("query.zig");
const Tree = query.Tree;
const exec = query.exec;
const phrase = query.phrase;
const Pipeline = @import("analysis/Pipeline.zig");
const segment = @import("segment.zig");
const IdKind = @import("ids.zig").Kind;
const Held = @import("Held.zig");
const reference = @import("testing/reference.zig");
/// Built for the fuzzer, `check` runs the fuzzer's inputs, not the seeded cases: what a
/// test asserts about how the cases went holds only outside it.
const fuzzing = @import("builtin").fuzz;

const testing = std.testing;
const expect = @import("shakedown").expect;
const gen = shakedown.gen;
const io = testing.io;
const Node = Tree.Node;

const schema = [_]Schema.Field{
    .{ .name = "body", .kind = .text, .positions = true, .analysis = .words_and_identifiers, .bm25 = .{ .k1 = 0.9, .b = 0.4 } },
    .{ .name = "title", .kind = .text },
    .{ .name = "tag", .kind = .keyword, .column = true },
    .{ .name = "n", .kind = .numeric, .value = .unsigned },
    .{ .name = "serial", .kind = .keyword, .stored = true },
};
const body = 0;
const title = 1;
const tag = 2;
const n_field = 3;
const serial_field = 4;

const words = [_][]const u8{ "alpha", "beta", "gamma", "delta", "parseSpan", "x", "HTTPServer", "e2e", "omega" };
/// Terms a query asks for: words as folded, identifier parts, and one no
/// document holds.
const terms = [_][]const u8{ "alpha", "beta", "gamma", "delta", "parsespan", "parse", "span", "x", "httpserver", "http", "server", "e2e", "omega", "absent" };
const tags = [_][]const u8{ "a", "ab", "b", "abc" };
/// Regex term patterns, folded already (lowercase ASCII folds to itself), of
/// body's terms and of tag's: some match many terms, some one, some none.
const body_patterns = [_][]const u8{ "al.*", "(parse|span)", ".*ta", "x|e2e", "h.*r", "[a-d].*", "omegas?", ".*", "zz.*", "p.r.*" };
const tag_patterns = [_][]const u8{ "a.*", "ab?", "b|abc", "c", ".*" };

/// A version of a document as added.
const Version = struct {
    /// As `reference.idOf` numbers it.
    id: u64,
    body: []const u8,
    title: []const u8,
    tag: []const u8,
    n: u64,
};

fn text(arena: std.mem.Allocator, s: *shakedown.Source, len: usize, common: ?[]const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..len) |_| {
        const w = if (common != null and gen.intRange(s, u8, 0, 2) == 0) common.? else words[gen.intRange(s, usize, 0, words.len - 1)];
        try out.appendSlice(arena, w);
        try out.append(arena, ' ');
    }
    return out.items;
}

fn add(w: *Writer, v: Version, serial: usize, update: bool) !void {
    var serial_buffer: [20]u8 = undefined;
    const serial_text = try std.mem.print(&serial_buffer, "{d}", .{serial});
    const values = [_]segment.write.Value{ .{ .text = v.body }, .{ .text = v.title }, .{ .keyword = v.tag }, .{ .numeric = v.n }, .{ .keyword = serial_text } };
    var id_buffer: [reference.id_bytes]u8 = undefined;
    const doc: segment.write.Document = .{ .id = reference.idOf(&id_buffer, w.options.id, v.id), .values = &values };
    if (update) try w.update(io, doc) else try w.add(io, doc);
}

fn tokensOf(arena: std.mem.Allocator, comptime analysis: Schema.Analysis, t: []const u8) ![]const reference.Token {
    var buffer: [255]u8 = undefined;
    var p: Pipeline.Of(analysis) = .init(t, &buffer);
    var out: std.ArrayList(reference.Token) = .empty;
    while (p.next()) |tk| try out.append(arena, .{ .term = try arena.dupe(u8, tk.term), .position = tk.position });
    return out.items;
}

/// The snapshot `r` holds as the reference holds it.
fn referenceOf(arena: std.mem.Allocator, r: *const Reader, versions: []const Version) !reference.Snapshot {
    var docs: std.ArrayList(reference.Doc) = .empty;
    var buffer: std.ArrayList(u8) = .empty;
    for (r.segments, 0..) |*s, place| {
        for (0..s.docs()) |d| {
            const doc: u32 = @intCast(d);
            var stored: [1]segment.store.Value = undefined;
            try s.read().storedOf(io, arena, doc, &buffer, &stored);
            const v = versions[try std.fmt.parseInt(usize, stored[0].bytes, 10)];
            const values = try arena.alloc(reference.Value, schema.len);
            values[body] = .{ .text = try tokensOf(arena, .words_and_identifiers, v.body) };
            values[title] = .{ .text = try tokensOf(arena, .words, v.title) };
            values[tag] = .{ .keyword = v.tag };
            values[n_field] = .{ .numeric = v.n };
            values[4] = .{ .keyword = try arena.dupe(u8, stored[0].bytes) };
            try docs.append(arena, .{ .segment = @intCast(place), .doc = doc, .id = v.id, .deleted = s.isDeleted(doc), .values = values });
        }
    }
    return .init(arena, &schema, docs.items);
}

fn termOf(s: *shakedown.Source) []const u8 {
    return terms[gen.intRange(s, usize, 0, terms.len - 1)];
}

/// `word` with a letter changed, two swapped, the last dropped, or as it is.
fn misspelt(word: []u8, s: *shakedown.Source) []const u8 {
    const at = gen.intRange(s, usize, 0, word.len - 1);
    switch (gen.intRange(s, u8, 0, 3)) {
        0 => word[at] = 'z',
        1 => if (at > 0) std.mem.swap(u8, &word[at], &word[at - 1]),
        2 => return word[0 .. word.len - 1],
        else => {},
    }
    return word;
}

/// A keyword that `field` may hold, or one between two that it does.
fn keywordOf(arena: std.mem.Allocator, s: *shakedown.Source, field: u32) ![]const u8 {
    if (field == serial_field) return arena.print("{d}", .{gen.intRange(s, u32, 0, 400)});
    return switch (gen.intRange(s, u8, 0, 5)) {
        4 => "",
        5 => "abb",
        else => |i| tags[i],
    };
}

fn queryOf(arena: std.mem.Allocator, s: *shakedown.Source, depth: u8) !Node {
    const leaf = depth == 0 or gen.intRange(s, u8, 0, 2) != 0;
    if (leaf) return switch (gen.intRange(s, u8, 0, 9)) {
        0, 1 => .{ .term = .{ .field = body, .bytes = termOf(s) } },
        2 => .{ .term = .{ .field = title, .bytes = termOf(s) } },
        3 => .{ .term = .{ .field = tag, .bytes = tags[gen.intRange(s, usize, 0, tags.len - 1)] } },
        4, 5 => p: {
            const len = gen.intRange(s, usize, 1, 3);
            const ts = try arena.alloc([]const u8, len);
            const ps = try arena.alloc(u32, len);
            var at: u32 = gen.intRange(s, u32, 0, 3);
            for (ts, ps) |*t, *p| {
                t.* = termOf(s);
                p.* = at;
                at += gen.intRange(s, u32, 1, 2);
            }
            const prefix = len > 1 and gen.intRange(s, u8, 0, 2) == 0;
            if (prefix) ts[len - 1] = ts[len - 1][0 .. gen.intRange(s, usize, 0, 2) % (ts[len - 1].len + 1)];
            break :p .{ .phrase = .{ .field = body, .terms = ts, .positions = ps, .slop = gen.intRange(s, u32, 0, 3), .prefix = prefix } };
        },
        6 => switch (gen.intRange(s, u8, 0, 7)) {
            4 => .{ .fuzzy = .{ .field = body, .bytes = misspelt(try arena.dupe(u8, termOf(s)), s), .edits = gen.intRange(s, u2, 0, 2) } },
            5 => .{ .fuzzy = .{ .field = tag, .bytes = tags[gen.intRange(s, usize, 0, tags.len - 1)], .edits = gen.intRange(s, u2, 0, 2) } },
            0 => p: {
                const t = termOf(s);
                break :p .{ .prefix = .{ .field = body, .bytes = t[0..gen.intRange(s, usize, 0, @min(t.len, 2))] } };
            },
            1 => .{ .prefix = .{ .field = tag, .bytes = "ab"[0..gen.intRange(s, usize, 0, 2)] } },
            // A regex term: the walk prunes by the automaton, the reference searches every term.
            2 => .{ .regex = .{ .field = body, .pattern = body_patterns[gen.intRange(s, usize, 0, body_patterns.len - 1)], .fold = true } },
            3 => .{ .regex = .{ .field = tag, .pattern = tag_patterns[gen.intRange(s, usize, 0, tag_patterns.len - 1)], .fold = false } },
            // Over a column, or, of the serials, over the terms alone.
            6 => p: {
                const field: u32 = if (gen.boolean(s)) tag else serial_field;
                break :p .{ .between = .{
                    .field = field,
                    .min = if (gen.intRange(s, u8, 0, 3) == 0) null else try keywordOf(arena, s, field),
                    .max = if (gen.intRange(s, u8, 0, 3) == 0) null else try keywordOf(arena, s, field),
                } };
            },
            else => p: {
                const field: u32 = if (gen.boolean(s)) tag else serial_field;
                const ts = try arena.alloc([]const u8, gen.intRange(s, usize, 0, 5));
                for (ts) |*t| t.* = try keywordOf(arena, s, field);
                break :p .{ .one_of = .{ .field = field, .terms = ts } };
            },
        },
        7 => r: {
            const a = gen.intRange(s, u64, 0, 1000);
            break :r .{ .range = .{ .field = n_field, .min = a, .max = a + gen.intRange(s, u64, 0, 400) } };
        },
        8 => .all,
        else => .none,
    };
    return switch (gen.intRange(s, u8, 0, 6)) {
        0, 1, 5, 6 => |kind| b: {
            const children = try arena.alloc(Node, gen.intRange(s, usize, 1, 4));
            for (children) |*c| c.* = try queryOf(arena, s, depth - 1);
            break :b switch (kind) {
                0 => .{ .@"and" = children },
                1 => .{ .@"or" = children },
                // One more than there are at times: no document.
                5 => .{ .at_least = .{ .clauses = children, .n = gen.intRange(s, u32, 1, @intCast(children.len + 1)) } },
                else => bestOf(children, s),
            };
        },
        2 => b: {
            const child = try arena.create(Node);
            child.* = try queryOf(arena, s, depth - 1);
            break :b .{ .not = child };
        },
        3 => b: {
            const child = try arena.create(Node);
            child.* = try queryOf(arena, s, depth - 1);
            break :b adjusted(child, s);
        },
        else => b: {
            const child = try arena.create(Node);
            child.* = try queryOf(arena, s, depth - 1);
            break :b .{ .boost = .{ .node = child, .by = ([_]f32{ 0, 0.5, 1.5, 2 })[gen.intRange(s, usize, 0, 3)] } };
        },
    };
}

fn bestOf(clauses: []const Node, s: *shakedown.Source) Node {
    return .{ .best = .{ .clauses = clauses, .tie = ([_]f32{ 0, 0.1, 0.7, 1 })[gen.intRange(s, usize, 0, 3)] } };
}

/// `child` adjusted by `n`, whose values are 0 to 1500.
fn adjusted(child: *const Node, s: *shakedown.Source) Node {
    return .{ .adjust = .{
        .node = child,
        .field = n_field,
        .curve = switch (gen.intRange(s, u8, 0, 2)) {
            0 => .value,
            1 => .{ .saturation = 100 },
            else => .{ .nearness = .{ .origin = 700, .scale = 30 } },
        },
        .weight = ([_]f32{ 0, 0.1, 1, 7 })[gen.intRange(s, usize, 0, 3)],
    } };
}

/// Fills `w` with up to `segments` commits of up to `docs` documents each,
/// each segment of its own lengths and its own common word, with updates,
/// deletes and merges among them; every version added is in `versions`.
fn fill(w: *Writer, arena: std.mem.Allocator, s: *shakedown.Source, versions: *std.ArrayList(Version), segments: usize, docs: usize) !void {
    for (0..gen.intRange(s, usize, 1, segments)) |i| {
        // The first segment short, the second long: their average lengths
        // differ tenfold at least.
        const long = switch (i) {
            0 => gen.intRange(s, usize, 1, 3),
            1 => gen.intRange(s, usize, 30, 40),
            else => gen.intRange(s, usize, 1, 40),
        };
        const common: ?[]const u8 = if (gen.boolean(s)) words[gen.intRange(s, usize, 0, words.len - 1)] else null;
        for (0..gen.intRange(s, usize, 1, docs)) |_| {
            const update = versions.items.len > 0 and gen.intRange(s, u8, 0, 5) == 0;
            const v: Version = .{
                .id = if (update) versions.items[gen.intRange(s, usize, 0, versions.items.len - 1)].id else versions.items.len + 1000,
                .body = try text(arena, s, gen.intRange(s, usize, 0, long), common),
                .title = try text(arena, s, gen.intRange(s, usize, 0, 3), null),
                .tag = tags[gen.intRange(s, usize, 0, tags.len - 1)],
                .n = gen.intRange(s, u64, 0, 1500),
            };
            try add(w, v, versions.items.len, update);
            try versions.append(arena, v);
        }
        if (gen.intRange(s, u8, 0, 2) == 0) {
            var id_buffer: [reference.id_bytes]u8 = undefined;
            try w.delete(reference.idOf(&id_buffer, w.options.id, versions.items[gen.intRange(s, usize, 0, versions.items.len - 1)].id));
        }
        _ = try w.commit(io);
        if (gen.intRange(s, u8, 0, 3) == 0) _ = try w.mergeStep(io, null);
    }
}

fn merging(id_kind: IdKind) Writer.Options {
    return .{ .id = id_kind, .durability = .none, .merge = .{ .segments_per_tier = 2, .max_merge_at_once = 2, .floor_bytes = 1 } };
}

/// The search's best `top` hits of `root` equal the reference's bit for
/// bit, each within 1e-5 of BM25 in `f64`; what the search did.
fn expectHits(r: *const Reader, ref: reference.Snapshot, root: *const Node, top: u32, wand: bool) !exec.Report {
    const gpa = testing.allocator;
    var report: exec.Report = .{};
    const got = try exec.search(gpa, io, r, root, .{ .top = top, .wand = wand, .report = &report });
    defer gpa.free(got);
    const want = try ref.search(gpa, root, top);
    defer gpa.free(want);
    try expect.equal(want.len, got.len);
    for (want, got) |a, b| {
        try expect.equal(a.segment, b.segment);
        try expect.equal(a.doc, b.doc);
        try expect.equal(@as(u32, @bitCast(a.score)), @as(u32, @bitCast(b.score)));
        const doc = ref.find(b.segment, b.doc);
        try expect.equal(doc.id, try reference.numberOf(r.segments[b.segment].read().idOf(b.doc)));
        const exact = (try ref.score64(gpa, root, doc)).?;
        try testing.expect(@abs(@as(f64, b.score) - exact) <= 1e-5 * @abs(exact));
    }
    try expectOnTasks(r, root, .{ .top = top, .wand = wand }, got);
    return report;
}

/// Three tasks give the hits one gives, bit for bit: side by side, and in
/// turn, the caller's running each of them, where one meets the segments
/// longest first with the hits of a later one held.
fn expectOnTasks(r: *const Reader, root: *const Node, options: exec.Options, want: []const exec.Hit) !void {
    const gpa = testing.allocator;
    var alone: std.Io.Threaded = .init_single_threaded;
    for ([_]std.Io{ io, alone.io() }) |on| {
        var o = options;
        o.tasks = 3;
        const got = try exec.search(gpa, on, r, root, o);
        defer gpa.free(got);
        try expect.equal(want.len, got.len);
        for (want, got) |a, b| {
            try expect.equal(a.segment, b.segment);
            try expect.equal(a.doc, b.doc);
            try expect.equal(@as(u32, @bitCast(a.score)), @as(u32, @bitCast(b.score)));
        }
    }
}

/// The page after the reference's hit `k` is the reference's hits from
/// `k + 1` on.
fn expectPage(r: *const Reader, ref: reference.Snapshot, root: *const Node, top: u32, wand: bool, k: u32) !void {
    const gpa = testing.allocator;
    const want = try ref.search(gpa, root, k + 1 + top);
    defer gpa.free(want);
    if (want.len <= k) return;
    const got = try exec.search(gpa, io, r, root, .{ .top = top, .wand = wand, .after = want[k] });
    defer gpa.free(got);
    const rest = want[k + 1 ..];
    try expect.equal(rest.len, got.len);
    for (rest, got) |a, b| {
        try expect.equal(a.segment, b.segment);
        try expect.equal(a.doc, b.doc);
        try expect.equal(@as(u32, @bitCast(a.score)), @as(u32, @bitCast(b.score)));
    }
    try expectOnTasks(r, root, .{ .top = top, .wand = wand, .after = want[k] }, got);
}

fn matchesReference(id_kind: IdKind, case: *shakedown.Case) anyerror!void {
    const s = case.source;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var w: Writer = try .open(gpa, io, tmp.dir, &schema, merging(id_kind));
    defer w.deinit(io);
    var versions: std.ArrayList(Version) = .empty;
    try fill(&w, arena, s, &versions, 4, 60);
    var r = try Reader.open(gpa, io, tmp.dir, &schema, .{ .id = id_kind });
    defer r.deinit();
    const before = try referenceOf(arena, &r, versions.items);
    try expectQueries(arena, s, &r, before);
    // Segments added and merged between queries: the snapshot reopened
    // answers by its own statistics, none older, and the one before by
    // its own still.
    try fill(&w, arena, s, &versions, 3, 60);
    var reopened = try r.reopen(io);
    defer reopened.deinit();
    try expectQueries(arena, s, &reopened, try referenceOf(arena, &reopened, versions.items));
    try expectQueries(arena, s, &r, before);
}

/// The hits by one to three keys, and the page after one of them, are the
/// reference's.
fn expectSorted(s: *shakedown.Source, r: *const Reader, ref: reference.Snapshot, root: *const Node, top: u32) !void {
    const gpa = testing.allocator;
    var keys: [3]query.order.Key = undefined;
    const by = keys[0..gen.intRange(s, usize, 1, keys.len)];
    for (by) |*k| k.* = switch (gen.intRange(s, u8, 0, 2)) {
        0 => .score,
        1 => .{ .column = .{ .field = tag, .descending = gen.boolean(s) } },
        else => .{ .column = .{ .field = n_field, .descending = gen.boolean(s) } },
    };
    const want = try ref.searchBy(gpa, root, 2 * top, by);
    defer gpa.free(want);
    const first = try exec.search(gpa, io, r, root, .{ .top = top, .order = by });
    defer gpa.free(first);
    try expect.equalSlices(exec.Hit, want[0..@min(want.len, top)], first);
    try expectOnTasks(r, root, .{ .top = top, .order = by }, first);
    if (want.len == 0) return;
    const at = gen.intRange(s, usize, 0, @min(want.len, top) - 1);
    const page = try exec.search(gpa, io, r, root, .{ .top = top, .order = by, .after = want[at] });
    defer gpa.free(page);
    try expect.equalSlices(exec.Hit, want[at + 1 ..][0..@min(want.len - at - 1, top)], page);
    try expectOnTasks(r, root, .{ .top = top, .order = by, .after = want[at] }, page);
}

/// Each clause explained as the reference has it: whether it matches the
/// document, and what it scores it, to the bit.
fn expectExplained(ref: reference.Snapshot, node: *const Node, doc: reference.Doc, excludes: bool, got: query.explain.Explanation) !void {
    const want = try ref.score(testing.allocator, node, doc);
    try expect.equal(want != null, got.matches);
    try expect.equal(@as(u32, @bitCast(if (excludes) 0 else want orelse 0)), @as(u32, @bitCast(got.score)));
    try testing.expectEqualStrings(@tagName(node.*), @tagName(got.clause));
    const children: []const Node = switch (node.*) {
        .@"and", .@"or" => |children| children,
        .at_least => |x| x.clauses,
        .best => |x| x.clauses,
        .not => |child| child[0..1],
        .boost => |x| x.node[0..1],
        .adjust => |x| x.node[0..1],
        else => &.{},
    };
    try expect.equal(children.len, got.parts.len);
    for (children, got.parts) |*c, p| try expectExplained(ref, c, doc, node.* == .@"and" and c.* == .not, p);
}

/// Queries of every shape over `r`, each equal to the reference's: its
/// best hits, top 1000 among them, a page after one of them, its count.
fn expectQueries(arena: std.mem.Allocator, s: *shakedown.Source, r: *const Reader, ref: reference.Snapshot) !void {
    const gpa = testing.allocator;
    for (0..8) |_| {
        const root = try queryOf(arena, s, 3);
        try Tree.check(&root, &schema, .{});
        const top = if (gen.intRange(s, u8, 0, 3) == 0) 1000 else gen.intRange(s, u32, 1, 50);
        const wand = gen.boolean(s);
        _ = try expectHits(r, ref, &root, top, wand);
        try expectPage(r, ref, &root, top, wand, gen.intRange(s, u32, 0, 20));
        try expectSorted(s, r, ref, &root, gen.intRange(s, u32, 1, 50));
        const matched = try ref.count(gpa, &root);
        try expect.equal(matched, try exec.count(gpa, io, r, &root, .{}));
        const most = gen.intRange(s, u64, 0, matched + 1);
        for ([_]u32{ 1, 3 }) |tasks| try expect.equal(@min(matched, most + 1), try exec.countUpTo(gpa, io, r, &root, .{}, most, tasks));
        const segments = r.segments.len;
        if (segments == 0) continue;
        const place = gen.intRange(s, u32, 0, @intCast(segments - 1));
        const doc = gen.intRange(s, u32, 0, r.segments[place].docs() - 1);
        try expectExplained(ref, &root, ref.find(place, doc), false, try query.explain.explain(gpa, arena, io, r, &root, .{}, place, doc));
    }
}

test "every query's best hits equal the exact reference's bit for bit, over snapshots of skewed segments" {
    for (std.enums.values(IdKind)) |id_kind| {
        try shakedown.check(testing.allocator, id_kind, matchesReference, .{ .seed = 0x7175_6572, .cases = 150 });
    }
}

/// What every block-max WAND run of the property passed unscored, and
/// scored.
var wand_skipped: u64 = 0;
var wand_scored: u64 = 0;
var exhaustive_scored: u64 = 0;

/// A disjunction of clauses WAND bounds: terms of each field, boosted at
/// times, a phrase, a prefix.
fn disjunctionOf(arena: std.mem.Allocator, s: *shakedown.Source) !Node {
    const children = try arena.alloc(Node, gen.intRange(s, usize, 2, 5));
    for (children) |*c| {
        c.* = switch (gen.intRange(s, u8, 0, 7)) {
            // A word in two fields, the better of them.
            7 => b: {
                const two = try arena.alloc(Node, 2);
                const word = termOf(s);
                for (two, [_]u32{ body, title }) |*one, field| one.* = .{ .term = .{ .field = field, .bytes = word } };
                break :b bestOf(two, s);
            },
            0, 1 => .{ .term = .{ .field = body, .bytes = termOf(s) } },
            6 => b: {
                const child = try arena.create(Node);
                child.* = .{ .term = .{ .field = body, .bytes = termOf(s) } };
                break :b adjusted(child, s);
            },
            2 => .{ .term = .{ .field = title, .bytes = termOf(s) } },
            3 => b: {
                const child = try arena.create(Node);
                child.* = .{ .term = .{ .field = body, .bytes = termOf(s) } };
                break :b .{ .boost = .{ .node = child, .by = ([_]f32{ 0.5, 1.5, 3 })[gen.intRange(s, usize, 0, 2)] } };
            },
            4 => .{ .term = .{ .field = tag, .bytes = tags[gen.intRange(s, usize, 0, tags.len - 1)] } },
            else => try queryOf(arena, s, 0),
        };
    }
    return .{ .@"or" = children };
}

fn wandMatches(id_kind: IdKind, case: *shakedown.Case) anyerror!void {
    const s = case.source;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var w: Writer = try .open(gpa, io, tmp.dir, &schema, merging(id_kind));
    defer w.deinit(io);
    var versions: std.ArrayList(Version) = .empty;
    // Segments long enough that a term's postings pass several blocks.
    try fill(&w, arena, s, &versions, 3, 500);
    var r = try Reader.open(gpa, io, tmp.dir, &schema, .{ .id = id_kind });
    defer r.deinit();
    const ref = try referenceOf(arena, &r, versions.items);
    for (0..6) |_| {
        const root = try disjunctionOf(arena, s);
        try Tree.check(&root, &schema, .{});
        const top = gen.intRange(s, u32, 1, 10);
        const pruned = try expectHits(&r, ref, &root, top, true);
        const every = try expectHits(&r, ref, &root, top, false);
        wand_skipped += pruned.skipped;
        wand_scored += pruned.scored;
        exhaustive_scored += every.scored;
    }
}

test "block-max WAND gives the hits of every document scored, bit for bit, and passes blocks unscored" {
    for (std.enums.values(IdKind)) |id_kind| {
        wand_skipped = 0;
        wand_scored = 0;
        exhaustive_scored = 0;
        try shakedown.check(testing.allocator, id_kind, wandMatches, .{ .seed = 0x7761_6e64, .cases = 30 });
        if (fuzzing) continue;
        // The bounds pruned: stretches were passed, and fewer documents
        // scored. Measured with integer ids: 4,789 stretches passed, 13,098
        // documents scored of 38,894 (14 s in Debug on macOS).
        try testing.expect(wand_skipped > 0);
        try testing.expect(wand_scored < exhaustive_scored);
    }
}

fn phraseMatchesReference(_: void, case: *shakedown.Case) anyerror!void {
    const s = case.source;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vocabulary = [_][]const u8{ "a", "b", "c" };
    var tokens: std.ArrayList(reference.Token) = .empty;
    var position: u32 = 0;
    for (0..gen.intRange(s, usize, 0, 30)) |_| {
        // At times two tokens share a position, as an identifier's whole
        // word and its first part do.
        if (gen.intRange(s, u8, 0, 4) != 0) position += 1;
        try tokens.append(arena, .{ .term = vocabulary[gen.intRange(s, usize, 0, 2)], .position = position });
    }
    const len = gen.intRange(s, usize, 1, 4);
    const ts = try arena.alloc([]const u8, len);
    const ps = try arena.alloc(u32, len);
    var at: u32 = 0;
    for (ts, ps) |*t, *p| {
        t.* = vocabulary[gen.intRange(s, usize, 0, 2)];
        p.* = at;
        at += gen.intRange(s, u32, 1, 3);
    }
    const p: Tree.Phrase = .{ .field = 0, .terms = ts, .positions = ps, .slop = gen.intRange(s, u32, 0, 6) };
    const lists = try arena.alloc([]const u32, len);
    for (ts, lists) |t, *list| {
        var l: std.ArrayList(u32) = .empty;
        for (tokens.items) |tk| if (std.mem.eql(u8, tk.term, t)) try l.append(arena, tk.position);
        list.* = l.items;
    }
    const cursors = try arena.alloc(usize, len);
    const got = phrase.frequency(lists, ps, p.slop, cursors);
    const want = try reference.phraseFrequency(gpa, tokens.items, p);
    try expect.equal(@as(u32, @bitCast(want)), @as(u32, @bitCast(got)));
}

test "a phrase's frequency takes each start's shortest match, as trying every chain finds it" {
    try shakedown.check(testing.allocator, {}, phraseMatchesReference, .{ .seed = 0x7068_7261, .cases = 2000 });
}

test "a phrase counts each exact occurrence once and a looser one by its extra length" {
    const lists = [_][]const u32{ &.{ 0, 4, 9 }, &.{ 1, 6, 10 } };
    var cursors: [2]usize = undefined;
    // "a b" at 0 and at 9 exactly, at 4 two positions longer.
    try expect.equal(@as(f32, 2), phrase.frequency(&lists, &.{ 0, 1 }, 0, &cursors));
    try expect.equal(@as(f32, 2 + 1.0 / 2.0), phrase.frequency(&lists, &.{ 0, 1 }, 1, &cursors));
}

test "a prefix past the expansions is TooManyTerms before any postings are read" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var w: Writer = try .open(gpa, io, tmp.dir, &schema, .{ .durability = .none });
    defer w.deinit(io);
    try add(&w, .{ .id = 1, .body = "pa pb pc pd", .title = "", .tag = "a", .n = 0 }, 0, false);
    _ = try w.commit(io);
    var r = try Reader.open(gpa, io, tmp.dir, &schema, .{});
    defer r.deinit();
    const root: Node = .{ .prefix = .{ .field = body, .bytes = "p" } };
    try expect.failure(error.TooManyTerms, exec.count(gpa, io, &r, &root, .{ .expansions = 3 }));
    try expect.equal(@as(u64, 1), try exec.count(gpa, io, &r, &root, .{ .expansions = 4 }));
}

test "a phrase whose last word is a prefix takes any word that starts with it there, and scores by the words before" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var w: Writer = try .open(gpa, io, tmp.dir, &schema, .{ .durability = .none });
    defer w.deinit(io);
    const texts = [_][]const u8{ "segment merge", "segment merging segment mesh", "merge segment", "segment of merges", "segment" };
    for (texts, 0..) |t, d| try add(&w, .{ .id = d, .body = t, .title = "", .tag = "a", .n = 0 }, d, false);
    _ = try w.commit(io);
    var r = try Reader.open(gpa, io, tmp.dir, &schema, .{});
    defer r.deinit();
    const p: Tree.Phrase = .{ .field = body, .terms = &.{ "segment", "me" }, .positions = &.{ 0, 1 }, .prefix = true };
    const root: Node = .{ .phrase = p };
    const hits = try exec.search(gpa, io, &r, &root, .{});
    defer gpa.free(hits);
    // Twice in the second document, once in the first.
    try expect.equal(@as(usize, 2), hits.len);
    // BM25 by its formula: "segment" is in all 5 documents, 12 words long
    // together, and body's k1 is 0.9 and its b 0.4.
    const idf = @log(1.0 + 0.5 / 5.5);
    for (hits, [_]u32{ 1, 0 }, [_]f64{ 2, 1 }, [_]f64{ 4, 2 }) |h, doc, freq, length| {
        try expect.equal(doc, h.doc);
        const want = idf * freq / (freq + 0.9 * (1 - 0.4 + 0.4 * length / (12.0 / 5.0)));
        try testing.expect(@abs(want - h.score) <= 1e-5 * want);
    }
    // One word between them, and the prefix takes it within a slop of 1.
    var loose = p;
    loose.slop = 1;
    try expect.equal(@as(u64, 3), try exec.count(gpa, io, &r, &.{ .phrase = loose }, .{}));
    // merge, merges, merging, mesh: one phrase's, and two phrases' together.
    try expect.equal(@as(u64, 2), try exec.count(gpa, io, &r, &root, .{ .expansions = 4 }));
    try expect.failure(error.TooManyTerms, exec.count(gpa, io, &r, &root, .{ .expansions = 3 }));
    try expect.equal(@as(u64, 2), try exec.count(gpa, io, &r, &.{ .@"or" = &.{ root, root } }, .{ .expansions = 8 }));
    try expect.failure(error.TooManyTerms, exec.count(gpa, io, &r, &.{ .@"or" = &.{ root, root } }, .{ .expansions = 7 }));
}

test "a fuzzy term scores by its nearest term, and is held to its steps and its terms" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var w: Writer = try .open(gpa, io, tmp.dir, &schema, .{ .durability = .none });
    defer w.deinit(io);
    // Of "merge": two edits, none, one twice, one, three.
    const texts = [_][]const u8{ "merit", "verger merge", "merg marge", "emrge", "mirror" };
    for (texts, 0..) |t, d| try add(&w, .{ .id = d, .body = t, .title = "", .tag = "a", .n = 0 }, d, false);
    _ = try w.commit(io);
    var r = try Reader.open(gpa, io, tmp.dir, &schema, .{});
    defer r.deinit();
    const root: Node = .{ .fuzzy = .{ .field = body, .bytes = "merge", .edits = 2 } };
    const hits = try exec.search(gpa, io, &r, &root, .{});
    defer gpa.free(hits);
    try expect.equal(@as(usize, 4), hits.len);
    for (hits, [_]u32{ 1, 2, 3, 0 }, [_]f32{ 1, 0.5, 0.5, 1.0 / 3.0 }) |h, doc, score| {
        try expect.equal(doc, h.doc);
        try expect.equal(score, h.score);
    }
    // merit, verger, merge, merg, marge, emrge.
    try expect.equal(@as(u64, 4), try exec.count(gpa, io, &r, &root, .{ .expansions = 6 }));
    try expect.failure(error.TooManyTerms, exec.count(gpa, io, &r, &root, .{ .expansions = 5 }));
    // The steps are a search's, not a word's: a count that holds for one is
    // too few for two.
    var steps: u32 = 1;
    while (steps < 200) : (steps += 1) {
        if (exec.count(gpa, io, &r, &root, .{ .fuzzy_steps = steps })) |_| break else |err| try expect.equal(error.TooManyTerms, err);
    }
    try expect.failure(error.TooManyTerms, exec.count(gpa, io, &r, &.{ .@"or" = &.{ root, root } }, .{ .fuzzy_steps = 2 * steps - 1 }));
    try expect.equal(@as(u64, 4), try exec.count(gpa, io, &r, &.{ .@"or" = &.{ root, root } }, .{ .fuzzy_steps = 2 * steps }));
}

test "the tasks of a search share its fuzzy steps, and one that fails or is canceled ends them all" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var w: Writer = try .open(gpa, io, tmp.dir, &schema, .{ .durability = .none });
    defer w.deinit(io);
    for ([_][]const u8{ "merit", "verger merge", "merg marge", "emrge", "mirror" }, 0..) |t, d| {
        try add(&w, .{ .id = d, .body = t, .title = "", .tag = "a", .n = 0 }, d, false);
        try w.refresh(io);
    }
    var r = try w.reader();
    defer r.deinit();
    const root: Node = .{ .fuzzy = .{ .field = body, .bytes = "merge", .edits = 2 } };
    var steps: u32 = 1;
    while (steps < 1000) : (steps += 1) {
        if (exec.count(gpa, io, &r, &root, .{ .fuzzy_steps = steps })) |_| break else |err| try expect.equal(error.TooManyTerms, err);
    }
    var alone: std.Io.Threaded = .init_single_threaded;
    for ([_]std.Io{ io, alone.io() }) |on| for ([_]u32{ 2, 5, 9 }) |tasks| {
        // As many as one task takes, and one too few.
        const hits = try exec.search(gpa, on, &r, &root, .{ .tasks = tasks, .limits = .{ .fuzzy_steps = steps } });
        defer gpa.free(hits);
        try expect.equal(@as(usize, 4), hits.len);
        try expect.failure(error.TooManyTerms, exec.search(gpa, on, &r, &root, .{ .tasks = tasks, .limits = .{ .fuzzy_steps = steps - 1 } }));
    };
    // Memory that runs out at each allocation in turn, whichever task's it is.
    var nth: usize = 0;
    while (true) : (nth += 1) {
        var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = nth });
        const hits = exec.search(failing.allocator(), alone.io(), &r, &root, .{ .tasks = 3 }) catch |err| {
            try expect.equal(error.OutOfMemory, err);
            continue;
        };
        failing.allocator().free(hits);
        break;
    }
    try testing.expect(nth > 3);
}

test "a search canceled as it walks a segment's terms for a pattern stops there" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var w: Writer = try .open(gpa, io, tmp.dir, &schema, .{ .durability = .none });
    defer w.deinit(io);
    // Ten thousand terms, a hundred a document.
    for (0..100) |d| {
        var buffer: [100 * 6]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buffer);
        for (0..100) |i| try out.print("{d} ", .{10_000 + d * 100 + i});
        try add(&w, .{ .id = d, .body = out.buffered(), .title = "", .tag = "a", .n = 0 }, d, false);
    }
    _ = try w.commit(io);
    var r = try Reader.open(gpa, io, tmp.dir, &schema, .{});
    defer r.deinit();
    const fio = try shakedown.FaultIo.init(gpa, io, .{});
    defer fio.deinit();
    // The first walks by its automaton; the second, whose word boundary reads
    // more than a byte, has none, and searches each term. Neither matches
    // one, so no posting is read.
    for ([_][]const u8{ ".*z", ".*\\bzz" }) |pattern| {
        const root: Node = .{ .regex = .{ .field = body, .pattern = pattern, .fold = true } };
        try expect.equal(@as(u64, 0), try exec.count(gpa, io, &r, &root, .{}));
        try fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .checkCancel, .n = 1 } }, .fault = .cancel }});
        try expect.failure(error.Canceled, exec.count(gpa, fio.io(), &r, &root, .{}));
        try fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .checkCancel, .n = 1 } }, .fault = .cancel }});
        try expect.failure(error.Canceled, exec.search(gpa, fio.io(), &r, &root, .{ .tasks = 2 }));
        try fio.setPlan(&.{});
    }
}

test "a query outside its schema or limits is refused" {
    const limits: Limits = .{ .clauses = 3, .depth = 2 };
    const ok: Node = .{ .term = .{ .field = body, .bytes = "a" } };
    try Tree.check(&ok, &schema, limits);
    try expect.failure(error.Invalid, Tree.check(&.{ .term = .{ .field = n_field, .bytes = "a" } }, &schema, limits));
    try expect.failure(error.Invalid, Tree.check(&.{ .term = .{ .field = 9, .bytes = "a" } }, &schema, limits));
    try expect.failure(error.Invalid, Tree.check(&.{ .phrase = .{ .field = title, .terms = &.{"a"}, .positions = &.{0} } }, &schema, limits));
    try expect.failure(error.Invalid, Tree.check(&.{ .phrase = .{ .field = body, .terms = &.{ "a", "b" }, .positions = &.{ 1, 1 } } }, &schema, limits));
    try expect.failure(error.Invalid, Tree.check(&.{ .phrase = .{ .field = body, .terms = &.{"a"}, .positions = &.{0}, .prefix = true } }, &schema, limits));
    try expect.failure(error.Invalid, Tree.check(&.{ .fuzzy = .{ .field = body, .bytes = "a", .edits = 3 } }, &schema, limits));
    try expect.failure(error.Invalid, Tree.check(&.{ .fuzzy = .{ .field = n_field, .bytes = "a", .edits = 1 } }, &schema, limits));
    try expect.failure(error.Invalid, Tree.check(&.{ .range = .{ .field = tag, .min = 0, .max = 1 } }, &schema, limits));
    for ([_]u32{ body, n_field, schema.len }) |field| {
        try expect.failure(error.Invalid, Tree.check(&.{ .between = .{ .field = field, .min = null, .max = null } }, &schema, limits));
        try expect.failure(error.Invalid, Tree.check(&.{ .one_of = .{ .field = field, .terms = &.{} } }, &schema, limits));
    }
    try expect.failure(error.Invalid, Tree.check(&.{ .boost = .{ .node = &ok, .by = std.math.nan(f32) } }, &schema, limits));
    try expect.failure(error.Invalid, Tree.check(&.{ .at_least = .{ .clauses = &.{ok}, .n = 0 } }, &schema, limits));
    for ([_]f32{ -0.1, 1.1, std.math.nan(f32) }) |tie| {
        try expect.failure(error.Invalid, Tree.check(&.{ .best = .{ .clauses = &.{ok}, .tie = tie } }, &schema, limits));
    }
    const steep: Tree.Adjust = .{ .node = &ok, .field = n_field, .curve = .{ .saturation = 1 }, .weight = 1 };
    try Tree.check(&.{ .adjust = steep }, &schema, limits);
    var wrong: [5]Tree.Adjust = @splat(steep);
    wrong[0].field = tag;
    wrong[1].weight = -1;
    wrong[2].weight = std.math.inf(f32);
    wrong[3].curve = .{ .saturation = 0 };
    wrong[4].curve = .{ .nearness = .{ .origin = 1, .scale = std.math.nan(f64) } };
    for (wrong) |a| try expect.failure(error.Invalid, Tree.check(&.{ .adjust = a }, &schema, limits));
    try expect.failure(error.TooManyClauses, Tree.check(&.{ .@"or" = &.{ ok, ok, ok } }, &schema, limits));
    const inner: Node = .{ .not = &ok };
    try expect.failure(error.TooDeep, Tree.check(&.{ .not = &inner }, &schema, limits));
}

test "block-max WAND passes a block that cannot beat the best held, and scores the first document past it" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var w: Writer = try .open(gpa, io, tmp.dir, &schema, .{ .durability = .none });
    defer w.deinit(io);
    // "alpha" once in each document, three times in doc 5 of the first
    // block, four times in doc 256, the first of the third: the second
    // block's bound is below doc 5's score, and the block ends at 255.
    for (0..400) |d| {
        const body_text = switch (d) {
            5 => "alpha alpha alpha",
            256 => "alpha alpha alpha alpha",
            else => "alpha",
        };
        try add(&w, .{ .id = d, .body = body_text, .title = "", .tag = "a", .n = 0 }, d, false);
    }
    _ = try w.commit(io);
    var r = try Reader.open(gpa, io, tmp.dir, &schema, .{});
    defer r.deinit();
    const root: Node = .{ .@"or" = &.{ .{ .term = .{ .field = body, .bytes = "alpha" } }, .{ .term = .{ .field = body, .bytes = "absent" } } } };
    var report: exec.Report = .{};
    const hits = try exec.search(gpa, io, &r, &root, .{ .top = 1, .report = &report });
    defer gpa.free(hits);
    try expect.equal(@as(usize, 1), hits.len);
    try expect.equal(@as(u32, 256), hits[0].doc);
    try testing.expect(report.skipped > 0);
    try testing.expect(report.scored < 400);
}

/// What every block-max conjunction run of the property passed unscored,
/// and scored.
var conjunction_skipped: u64 = 0;
var conjunction_scored: u64 = 0;
var conjunction_exhaustive: u64 = 0;

/// A conjunction of required clauses, terms of each field boosted at
/// times, with an excluded one at times.
fn conjunctionOf(arena: std.mem.Allocator, s: *shakedown.Source) !Node {
    const children = try arena.alloc(Node, gen.intRange(s, usize, 2, 4));
    for (children) |*c| {
        c.* = switch (gen.intRange(s, u8, 0, 5)) {
            0, 1, 2 => .{ .term = .{ .field = body, .bytes = termOf(s) } },
            3 => b: {
                const child = try arena.create(Node);
                child.* = .{ .term = .{ .field = body, .bytes = termOf(s) } };
                break :b .{ .boost = .{ .node = child, .by = ([_]f32{ 0.5, 1.5, 3 })[gen.intRange(s, usize, 0, 2)] } };
            },
            4 => .{ .term = .{ .field = title, .bytes = termOf(s) } },
            else => n: {
                const child = try arena.create(Node);
                child.* = .{ .term = .{ .field = tag, .bytes = tags[gen.intRange(s, usize, 0, tags.len - 1)] } };
                break :n .{ .not = child };
            },
        };
    }
    return .{ .@"and" = children };
}

fn conjunctionMatches(id_kind: IdKind, case: *shakedown.Case) anyerror!void {
    const s = case.source;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var w: Writer = try .open(gpa, io, tmp.dir, &schema, merging(id_kind));
    defer w.deinit(io);
    var versions: std.ArrayList(Version) = .empty;
    try fill(&w, arena, s, &versions, 3, 500);
    var r = try Reader.open(gpa, io, tmp.dir, &schema, .{ .id = id_kind });
    defer r.deinit();
    const ref = try referenceOf(arena, &r, versions.items);
    for (0..6) |_| {
        const root = try conjunctionOf(arena, s);
        try Tree.check(&root, &schema, .{});
        const top = gen.intRange(s, u32, 1, 10);
        const pruned = try expectHits(&r, ref, &root, top, true);
        const every = try expectHits(&r, ref, &root, top, false);
        try expectPage(&r, ref, &root, top, true, gen.intRange(s, u32, 0, 5));
        conjunction_skipped += pruned.skipped;
        conjunction_scored += pruned.scored;
        conjunction_exhaustive += every.scored;
    }
}

test "the block-max conjunction gives the hits of every match scored, bit for bit, and passes blocks unscored" {
    for (std.enums.values(IdKind)) |id_kind| {
        conjunction_skipped = 0;
        conjunction_scored = 0;
        conjunction_exhaustive = 0;
        try shakedown.check(testing.allocator, id_kind, conjunctionMatches, .{ .seed = 0x636f_6e6a, .cases = 30 });
        if (fuzzing) continue;
        // Measured with integer ids: 230 windows passed, 9,781 matches
        // scored of 10,273 (8 s in Debug on macOS): random terms rarely
        // leave a block below the bar.
        try testing.expect(conjunction_skipped > 0);
        try testing.expect(conjunction_scored < conjunction_exhaustive);
    }
}

test "the block-max conjunction passes a window that cannot beat the best held, and scores the first document past it" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var w: Writer = try .open(gpa, io, tmp.dir, &schema, .{ .durability = .none });
    defer w.deinit(io);
    // "alpha beta" in every document, more of each in doc 5 and still more
    // in doc 256, the first of the third block: the second block's bound
    // is below doc 5's score, and the window ends at 255.
    for (0..400) |d| {
        const body_text = switch (d) {
            5 => "alpha alpha alpha beta",
            256 => "alpha alpha alpha beta beta",
            else => "alpha beta",
        };
        try add(&w, .{ .id = d, .body = body_text, .title = "", .tag = "a", .n = 0 }, d, false);
    }
    _ = try w.commit(io);
    var r = try Reader.open(gpa, io, tmp.dir, &schema, .{});
    defer r.deinit();
    const root: Node = .{ .@"and" = &.{ .{ .term = .{ .field = body, .bytes = "alpha" } }, .{ .term = .{ .field = body, .bytes = "beta" } } } };
    var report: exec.Report = .{};
    const hits = try exec.search(gpa, io, &r, &root, .{ .top = 1, .report = &report });
    defer gpa.free(hits);
    try expect.equal(@as(usize, 1), hits.len);
    try expect.equal(@as(u32, 256), hits[0].doc);
    const every = try exec.search(gpa, io, &r, &root, .{ .top = 1, .wand = false });
    defer gpa.free(every);
    try expect.equal(every[0].doc, hits[0].doc);
    try testing.expect(report.skipped > 0);
    try testing.expect(report.scored < 400);
}

/// What the damaged segment fuzz saw: segments refused when read, and
/// queries answered or refused over the ones that read.
var damaged_refused: u64 = 0;
var damaged_answered: u64 = 0;
var damaged_corrupt: u64 = 0;

/// A segment's sections with 1 to 4 bytes changed, most often in the
/// postings, which a reader reads as they are asked for and checks only
/// as it reads them.
fn damage(s: *shakedown.Source, file: []u8, sections: segment.files.Sections) void {
    const section: segment.files.Section = switch (gen.intRange(s, u8, 0, 9)) {
        0...5 => .postings,
        6 => .terms,
        7 => .lengths,
        8 => .columns,
        else => .store,
    };
    const body_bytes = sections[@backingInt(section)];
    if (body_bytes.len == 0) return;
    const start = @intFromPtr(body_bytes.ptr) - @intFromPtr(file.ptr);
    for (0..gen.intRange(s, usize, 1, 4)) |_| {
        const at = start + gen.intRange(s, usize, 0, body_bytes.len - 1);
        file[at] ^= gen.intRange(s, u8, 1, 255);
    }
}

/// A phrase of two to four terms of the body, which reads their
/// positions.
fn phraseOf(arena: std.mem.Allocator, s: *shakedown.Source) !Node {
    const len = gen.intRange(s, usize, 2, 4);
    const ts = try arena.alloc([]const u8, len);
    const ps = try arena.alloc(u32, len);
    for (ts, ps, 0..) |*t, *p, i| {
        t.* = termOf(s);
        p.* = @intCast(i);
    }
    return .{ .phrase = .{ .field = body, .terms = ts, .positions = ps, .slop = gen.intRange(s, u32, 0, 12), .prefix = gen.boolean(s) } };
}

fn damagedSegment(_: void, case: *shakedown.Case) anyerror!void {
    const s = case.source;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var builder: segment.write.Builder = try .init(gpa, &schema, .integer, 255);
    defer builder.deinit();
    const common = words[gen.intRange(s, usize, 0, words.len - 1)];
    for (0..gen.intRange(s, usize, 1, 500)) |d| {
        var serial_buffer: [20]u8 = undefined;
        const values = [_]segment.write.Value{
            .{ .text = try text(arena, s, gen.intRange(s, usize, 0, 12), common) },
            .{ .text = try text(arena, s, gen.intRange(s, usize, 0, 3), null) },
            .{ .keyword = tags[gen.intRange(s, usize, 0, tags.len - 1)] },
            .{ .numeric = gen.intRange(s, u64, 0, 1500) },
            .{ .keyword = try std.mem.print(&serial_buffer, "{d}", .{d}) },
        };
        _ = try builder.add(.{ .id = .{ .integer = d }, .values = &values });
    }
    var clean = try builder.finish(1);
    defer clean.deinit(gpa);
    for (0..16) |_| try queryDamaged(s, arena, try clean.clone(gpa), builder.docs);
}

/// Queries over the segment `owned` holds, damaged first; `owned` is freed
/// here.
fn queryDamaged(s: *shakedown.Source, arena: std.mem.Allocator, owned: std.ArrayList(u8), docs: u32) !void {
    const gpa = testing.allocator;
    var file = owned;
    var file_owned = true;
    defer if (file_owned) file.deinit(gpa);
    const e: segment.files.Expected = .{ .kind = .segment, .segment = 1 };
    const sections = try e.checkSegment(.init(file.items));
    damage(s, file.items, sections);
    var seg = segment.read.Segment.parse(gpa, io, segment.read.inMemory(sections), &schema, 1 << 20) catch |err| switch (err) {
        error.Corrupt => {
            damaged_refused += 1;
            return;
        },
        else => |other| return other,
    };
    var seg_owned = true;
    defer if (seg_owned) seg.deinit(gpa);
    var held: Held.Handle = try .create(gpa, .{ .gpa = gpa, .io = io, .docs = docs, .from = .{ .memory = .{ .file = file, .segment = seg } } });
    file_owned = false;
    seg_owned = false;
    defer held.release();
    var segments = [_]Reader.Segment{.{ .number = 1, .held = held, .deleted = null, .deleted_count = 0, .deletions = .none }};
    const r: Reader = .{ .gpa = gpa, .dir = .of(std.Io.Dir.cwd()), .schema = &schema, .options = .{}, .generation = 1, .segments = &segments };
    for (0..4) |_| {
        const root = switch (gen.intRange(s, u8, 0, 3)) {
            0 => try queryOf(arena, s, 3),
            1 => try disjunctionOf(arena, s),
            2 => try conjunctionOf(arena, s),
            else => try phraseOf(arena, s),
        };
        const keys = [_]query.order.Key{
            .{ .column = .{ .field = if (gen.boolean(s)) n_field else tag, .descending = gen.boolean(s) } },
            .score,
            .{ .column = .{ .field = n_field } },
        };
        const order = keys[0..if (gen.intRange(s, u8, 0, 3) == 0) gen.intRange(s, usize, 1, keys.len) else 0];
        const options: exec.Options = .{ .top = gen.intRange(s, u32, 1, 50), .order = order, .wand = gen.boolean(s) };
        if (exec.search(gpa, io, &r, &root, options)) |hits| {
            defer gpa.free(hits);
            damaged_answered += 1;
            for (hits) |h| try testing.expect(h.segment == 0 and h.doc < docs);
        } else |err| switch (err) {
            error.Corrupt => damaged_corrupt += 1,
            error.TooManyTerms => {},
            else => |other| return other,
        }
        if (exec.count(gpa, io, &r, &root, .{})) |n| {
            try testing.expect(n <= docs);
        } else |err| switch (err) {
            error.Corrupt, error.TooManyTerms => {},
            else => |other| return other,
        }
    }
}

test "fuzz: queries over a damaged segment answer within it or are Corrupt, never more" {
    damaged_refused = 0;
    damaged_answered = 0;
    damaged_corrupt = 0;
    try shakedown.check(testing.allocator, {}, damagedSegment, .{ .seed = 0x6461_6d67, .cases = 150 });
    if (fuzzing) return;
    // Every outcome was reached: a segment refused, a query refused, one answered.
    try testing.expect(damaged_refused > 0 and damaged_corrupt > 0 and damaged_answered > 0);
}
