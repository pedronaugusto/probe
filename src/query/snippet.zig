//! The pieces of a text that show why a query found it: the text analyzed
//! again as its field was, the tokens that the query's leaves match marked,
//! and the windows with the most of them chosen. Nothing of an index is
//! read, so a text need not be stored in it.
//!
//! What marks a token: a term, a prefix, a fuzzy term or a pattern of the
//! field, and a phrase's terms where the phrase matches. A clause under a
//! `not` marks nothing. Each distinct term of the text is put to the leaves
//! once.
//!
//! A window is as long as asked at most, begins and ends where a token does,
//! or at the text's own ends, and is chosen by how many of the query's terms
//! it holds, then by how many matches, then by which is first. What it has
//! room for past its matches is given before them and after.
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");
const aegis = @import("aegis");
const spectra = @import("spectra");
const Schema = @import("../Schema.zig");
const Limits = @import("../Limits.zig");
const Analyzer = @import("../Analyzer.zig");
const Pipeline = @import("../analysis/Pipeline.zig");
const words = @import("../analysis/words.zig");
const Tree = @import("Tree.zig");
const fuzzy = @import("fuzzy.zig");
const pattern = @import("pattern.zig");
const phrase = @import("phrase.zig");

const Allocator = std.mem.Allocator;

pub const Options = struct {
    /// The most bytes of a snippet.
    bytes: u32 = 200,
    /// The most snippets; there are fewer when the matches lie in fewer
    /// places.
    count: u32 = 1,
    /// The most bytes of the text that are analyzed, from its start: what the
    /// work is bounded by. Nothing past them is in a snippet.
    analyzed: u32 = 1024 * 1024,
    /// The index's `Limits.term_bytes`: a longer word is matched cut to it,
    /// as the index holds it.
    term_bytes: u16 = (Limits{}).term_bytes,
};

/// A piece of a text.
pub const Snippet = struct {
    /// Where it starts in the text, in bytes.
    start: usize,
    /// Its bytes, of the text given: as they are, with nothing escaped and
    /// nothing added. What it is put into may need either.
    text: []const u8,
    /// Its matches, in order and apart from each other: two that touch are
    /// one.
    matches: []const Match,

    /// A match's bytes in the snippet's `text`.
    pub const Match = struct { start: usize, end: usize };
};

/// `BadToken` is of the caller's own analysis (`Analyzer.Tokens`).
pub const Error = error{BadToken} || Allocator.Error;

/// The snippets of `text`, one text of the field at `place`, for the query
/// `root`, in the text's order: at least one unless the text is empty, the
/// text's beginning when nothing matches. They are on `arena`; what is not
/// kept is `gpa`'s, and freed.
pub fn of(gpa: Allocator, arena: Allocator, schema: []const Schema.Field, place: u32, root: *const Tree.Node, text: []const u8, options: Options) Error![]const Snippet {
    if (text.len == 0 or options.bytes == 0 or options.count == 0) return &.{};
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const read = words.cut(text, options.analyzed);
    var s: Search = .{ .a = scratch.allocator(), .place = place, .most = @max(options.term_bytes, 1), .read = read, .whole = read.len == text.len };
    try s.gatherLeaves(root);
    try s.gatherTokens(schema[place].analysis);
    try s.gatherPhrases();
    std.mem.sortUnstable(Found, s.found.items, {}, Found.before);
    const windows = try s.windowsOf(options);
    const out = try arena.alloc(Snippet, windows.len);
    for (windows, out) |w, *o| o.* = .{ .start = w.start, .text = text[w.start..w.end], .matches = try s.matchesIn(arena, w) };
    return out;
}

/// What a term of the text is put to.
const Leaf = struct {
    what: union(enum) {
        term: []const u8,
        prefix: []const u8,
        fuzzy: fuzzy.Word,
        regex: *Pattern,
    },
    /// The phrase it is a term of, and which.
    of: ?struct { phrase: usize, term: usize } = null,

    const Pattern = struct { regex: spectra.Regex, cache: spectra.Regex.Cache };

    fn matches(l: *const Leaf, term: []const u8) bool {
        return switch (l.what) {
            .term => |bytes| std.mem.eql(u8, term, bytes),
            .prefix => |bytes| std.mem.startsWith(u8, term, bytes),
            .fuzzy => |word| word.near(term) != null,
            .regex => |p| (p.regex.find(&p.cache, term, .{ .anchored = .both }) catch
                aegis.assert.never("only a lookaround bounds what a pattern searches, and Rust's syntax has none")) != null,
        };
    }
};

/// A token that a leaf matches, by its bytes in the text.
const Found = struct {
    start: usize,
    end: usize,
    leaf: usize,

    fn before(_: void, a: Found, b: Found) bool {
        if (a.start != b.start) return a.start < b.start;
        if (a.end != b.end) return a.end < b.end;
        return a.leaf < b.leaf;
    }
};

/// Bytes of the text.
const Window = struct {
    start: usize,
    end: usize,

    fn before(_: void, a: Window, b: Window) bool {
        return a.start < b.start;
    }
};

/// A phrase, and where its terms' tokens are.
const Phrase = struct {
    offsets: []const u32,
    slop: u32,
    terms: []Tokens,
    /// The leaf of its first term; the others' follow.
    leaf: usize,

    const Tokens = struct {
        positions: std.ArrayList(u32) = .empty,
        bytes: std.ArrayList(Window) = .empty,
    };
};

const Search = struct {
    /// Holds everything here.
    a: Allocator,
    place: u32,
    /// The longest term.
    most: usize,
    /// The text, as far as it is read, and whether that is all of it.
    read: []const u8,
    whole: bool,
    leaves: std.ArrayList(Leaf) = .empty,
    phrases: std.ArrayList(Phrase) = .empty,
    /// The leaves each distinct term of the text matches.
    seen: std.StringHashMapUnmanaged([]const usize) = .empty,
    /// The text's words, none lying over another: where a window may begin
    /// and end.
    edges: std.ArrayList(Window) = .empty,
    found: std.ArrayList(Found) = .empty,

    fn gatherLeaves(s: *Search, node: *const Tree.Node) Error!void {
        switch (node.*) {
            .term => |t| if (t.field == s.place) try s.leaves.append(s.a, .{ .what = .{ .term = words.cut(t.bytes, s.most) } }),
            .prefix => |t| if (t.field == s.place) try s.leaves.append(s.a, .{ .what = s.prefixOf(t.bytes) }),
            .fuzzy => |z| if (z.field == s.place) try s.leaves.append(s.a, .{ .what = .{ .fuzzy = try .of(s.a, words.cut(z.bytes, s.most), z.edits) } }),
            .regex => |x| if (x.field == s.place) {
                const p = try s.a.create(Leaf.Pattern);
                p.regex = spectra.Regex.compile(s.a, x.pattern, pattern.options(x.fold)) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Invalid, error.Unsupported, error.TooLarge => aegis.assert.never("the parser compiled the pattern"),
                };
                p.cache = try p.regex.cache(s.a);
                try s.leaves.append(s.a, .{ .what = .{ .regex = p } });
            },
            .phrase => |p| if (p.field == s.place) {
                const terms = try s.a.alloc(Phrase.Tokens, p.terms.len);
                @memset(terms, .{});
                try s.phrases.append(s.a, .{ .offsets = p.positions, .slop = p.slop, .terms = terms, .leaf = s.leaves.items.len });
                for (p.terms, 0..) |bytes, i| try s.leaves.append(s.a, .{
                    .what = if (p.prefix and i + 1 == p.terms.len) s.prefixOf(bytes) else .{ .term = words.cut(bytes, s.most) },
                    .of = .{ .phrase = s.phrases.items.len - 1, .term = i },
                });
            },
            .@"and", .@"or" => |children| for (children) |*c| try s.gatherLeaves(c),
            .at_least => |x| for (x.clauses) |*c| try s.gatherLeaves(c),
            .best => |x| for (x.clauses) |*c| try s.gatherLeaves(c),
            .boost => |b| try s.gatherLeaves(b.node),
            .adjust => |x| try s.gatherLeaves(x.node),
            .range, .has, .all, .none, .not => {},
        }
    }

    /// A prefix longer than any term is the one term it was cut to.
    fn prefixOf(s: *const Search, bytes: []const u8) @FieldType(Leaf, "what") {
        const held = words.cut(bytes, s.most);
        return if (held.len < bytes.len) .{ .term = held } else .{ .prefix = held };
    }

    fn gatherTokens(s: *Search, analysis: Schema.Analysis) Error!void {
        switch (analysis) {
            inline .words, .words_and_identifiers => |_, named| {
                var tokens: Pipeline.Of(named) = .init(s.read, try s.a.alloc(u8, s.most));
                while (tokens.next()) |t| try s.token(t);
            },
            .custom => |c| {
                var tokens: Analyzer.Tokens = .init(c, try s.a.alignedAlloc(u8, Analyzer.alignment, c.bytes), s.read);
                while (try tokens.next()) |t| try s.token(t);
            },
        }
    }

    fn token(s: *Search, given: Analyzer.Token) Allocator.Error!void {
        // The last word may be a part of one, where the text is not whole.
        if (!s.whole and given.end == s.read.len) return;
        const bytes: Window = .{ .start = given.start, .end = given.end };
        if (s.edges.last()) |last| {
            if (bytes.start >= last.end) try s.edges.append(s.a, bytes);
        } else try s.edges.append(s.a, bytes);
        for (try s.leavesOf(words.cut(given.term, s.most))) |i| {
            const in = s.leaves.items[i].of orelse {
                try s.found.append(s.a, .{ .start = bytes.start, .end = bytes.end, .leaf = i });
                continue;
            };
            const term = &s.phrases.items[in.phrase].terms[in.term];
            try term.positions.append(s.a, given.position);
            try term.bytes.append(s.a, bytes);
        }
    }

    fn leavesOf(s: *Search, term: []const u8) Allocator.Error![]const usize {
        if (s.seen.get(term)) |known| return known;
        var out: std.ArrayList(usize) = .empty;
        for (s.leaves.items, 0..) |*l, i| if (l.matches(term)) try out.append(s.a, i);
        try s.seen.put(s.a, try s.a.dupe(u8, term), out.items);
        return out.items;
    }

    /// Marks the tokens each phrase takes where it matches.
    fn gatherPhrases(s: *Search) Allocator.Error!void {
        for (s.phrases.items) |p| {
            const lists = try s.a.alloc([]const u32, p.terms.len);
            for (p.terms, lists) |t, *list| list.* = t.positions.items;
            const cursors = try s.a.alloc(usize, p.terms.len);
            var matches: phrase.Matches = .init(lists, p.offsets, p.slop, cursors);
            while (matches.next()) |_| {
                for (p.terms, cursors, p.leaf..) |t, i, leaf| {
                    const bytes = t.bytes.items[i];
                    try s.found.append(s.a, .{ .start = bytes.start, .end = bytes.end, .leaf = leaf });
                }
            }
        }
    }

    /// The windows, in the text's order.
    fn windowsOf(s: *Search, options: Options) Allocator.Error![]const Window {
        var out: std.ArrayList(Window) = .empty;
        const counts = try s.a.alloc(u32, s.leaves.items.len);
        while (out.items.len < options.count) {
            var best: ?Core = null;
            // Between the windows there are.
            var from: usize = 0;
            for (0..out.items.len + 1) |i| {
                const to = if (i < out.items.len) out.items[i].start else s.read.len;
                if (s.coreIn(.{ .start = from, .end = to }, options.bytes, counts)) |core| {
                    if (best == null or core.beats(best.?)) best = core;
                }
                if (i < out.items.len) from = out.items[i].end;
            }
            const core = best orelse break;
            try out.append(s.a, s.grown(core, options.bytes));
            std.mem.sortUnstable(Window, out.items, {}, Window.before);
        }
        if (out.items.len == 0) try out.append(s.a, s.beginning(options.bytes));
        return out.items;
    }

    /// Matches near enough for one window: the bytes from the first to the
    /// last, the terms among them and how many they are, and the stretch the
    /// window may grow in.
    const Core = struct {
        bytes: Window,
        terms: usize,
        matches: usize,
        within: Window,

        fn beats(c: Core, other: Core) bool {
            return if (c.terms != other.terms) c.terms > other.terms else c.matches > other.matches;
        }
    };

    /// The best core in the stretch `within`, the first of equals.
    fn coreIn(s: *const Search, within: Window, most: usize, counts: []u32) ?Core {
        @memset(counts, 0);
        const found = s.found.items;
        var best: ?Core = null;
        var best_first: usize = 0;
        var terms: usize = 0;
        var first: usize = 0;
        while (first < found.len and found[first].start < within.start) first += 1;
        // Those from `first` to `past` are counted.
        var past = first;
        while (first < found.len and found[first].start < within.end) : (first += 1) {
            past = @max(past, first);
            const limit = @min(within.end, found[first].start +| most);
            while (past < found.len and found[past].end <= limit) : (past += 1) {
                terms += @intFromBool(counts[found[past].leaf] == 0);
                counts[found[past].leaf] += 1;
            }
            if (past == first) continue;
            const core: Core = .{ .bytes = .{ .start = found[first].start, .end = 0 }, .terms = terms, .matches = past - first, .within = within };
            if (best == null or core.beats(best.?)) {
                best = core;
                best_first = first;
            }
            counts[found[first].leaf] -= 1;
            terms -= @intFromBool(counts[found[first].leaf] == 0);
        }
        if (best) |*b| for (found[best_first..][0..b.matches]) |f| {
            b.bytes.end = @max(b.bytes.end, f.end);
        };
        return best;
    }

    /// The window around `core`: half the room it leaves before it and the
    /// rest after, at whole words.
    fn grown(s: *const Search, core: Core, most: usize) Window {
        const room = most - (core.bytes.end - core.bytes.start);
        const earliest = @max(core.within.start, core.bytes.start -| room / 2);
        var out = core.bytes;
        const edges = s.edges.items;
        // The first word at or past the earliest start.
        var low: usize = 0;
        var high = edges.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (edges[middle].start < earliest) low = middle + 1 else high = middle;
        }
        if (low < edges.len) out.start = @min(out.start, edges[low].start);
        const latest = @min(core.within.end, out.start +| most);
        while (low < edges.len and edges[low].end <= latest) : (low += 1) out.end = @max(out.end, edges[low].end);
        return s.widened(out, core.within, most);
    }

    /// The first words of the text, or the first letters of one too long.
    fn beginning(s: *const Search, most: usize) Window {
        var end: usize = 0;
        for (s.edges.items) |edge| {
            if (edge.end > most) break;
            end = edge.end;
        }
        if (end == 0) end = words.cut(s.read, most).len;
        return s.widened(.{ .start = 0, .end = end }, .{ .start = 0, .end = s.read.len }, most);
    }

    /// `w` with what lies before the text's first word and after its last,
    /// where it reaches them and has the room.
    fn widened(s: *const Search, w: Window, within: Window, most: usize) Window {
        var out = w;
        const edges = s.edges.items;
        if (edges.len == 0) return out;
        if (within.start == 0 and out.start == edges[0].start and out.end <= most) out.start = 0;
        if (s.whole and within.end == s.read.len and out.end == edges[edges.len - 1].end and s.read.len - out.start <= most) out.end = s.read.len;
        return out;
    }

    /// The matches inside `w`, by their bytes in it, those that touch as one.
    fn matchesIn(s: *const Search, arena: Allocator, w: Window) Allocator.Error![]const Snippet.Match {
        var out: std.ArrayList(Snippet.Match) = .empty;
        for (s.found.items) |f| {
            if (f.start < w.start or f.end > w.end) continue;
            const m: Snippet.Match = .{ .start = f.start - w.start, .end = f.end - w.start };
            if (out.items.len > 0) {
                const last = &out.items[out.items.len - 1];
                if (m.start <= last.end) {
                    last.end = @max(last.end, m.end);
                    continue;
                }
            }
            try out.append(arena, m);
        }
        return out.toOwnedSlice(arena);
    }
};
