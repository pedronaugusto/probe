//! The pieces of a text that show why a query found it: the text analyzed
//! again as its field was, the tokens that the query's leaves match marked,
//! and the windows with the most of them chosen. Nothing of an index is
//! read, so a text need not be stored in it.
//!
//! What marks a token: a term, a prefix, a fuzzy term or a pattern of the
//! field, and a phrase's terms where the phrase matches. A clause under a
//! `not` marks nothing. A leaf that a query repeats is one leaf, and each
//! distinct term of the text is put to the leaves once: the work is at most
//! the text's, for each of them, and what is held of a token does not grow
//! with the leaves that match it.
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
    /// The most bytes of the text that are analyzed, from its start: the work
    /// is bounded by them, times the query's clauses. Nothing past them is in
    /// a snippet.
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

/// What a term of the text is put to: each term, prefix, fuzzy term and
/// pattern of the query once, however many clauses and phrases have it.
const Leaf = struct {
    what: union(Kind) {
        term: []const u8,
        prefix: []const u8,
        fuzzy: fuzzy.Word,
        regex: *Pattern,
    },
    /// Whether a clause is it alone, and marks every token it matches.
    alone: bool = false,
    /// Whether a phrase has it, and the tokens it matches are kept.
    placed: bool = false,
    positions: std.ArrayList(u32) = .empty,
    /// Beside each of `positions`, the token's bytes in the text.
    bytes: std.ArrayList(Window) = .empty,

    const Kind = enum(u8) { term, prefix, fuzzy, regex };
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

/// The leaves a term matches, by their places: those that mark it, and those
/// a phrase has.
const Matched = struct { alone: []const u32, placed: []const u32 };

/// A token that is marked, by its bytes in the text, and the leaves it is
/// marked for.
const Found = struct {
    start: usize,
    end: usize,
    leaves: []const u32,

    fn before(_: void, a: Found, b: Found) bool {
        return if (a.start != b.start) a.start < b.start else a.end < b.end;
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

/// A phrase, its terms by their leaves.
const Phrase = struct {
    offsets: []const u32,
    slop: u32,
    leaves: []const u32,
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
    /// Each leaf's place, by its kind and what it is.
    known: std.StringHashMapUnmanaged(u32) = .empty,
    /// The leaves each distinct term of the text matches, and each distinct
    /// list of them, by its bytes.
    seen: std.StringHashMapUnmanaged(Matched) = .empty,
    lists: std.StringHashMapUnmanaged([]const u32) = .empty,
    /// The text's words, none lying over another: where a window may begin
    /// and end.
    edges: std.ArrayList(Window) = .empty,
    found: std.ArrayList(Found) = .empty,
    /// The leaves one term matches, as they are gathered.
    marking: std.ArrayList(u32) = .empty,
    placing: std.ArrayList(u32) = .empty,

    fn gatherLeaves(s: *Search, node: *const Tree.Node) Error!void {
        switch (node.*) {
            .term => |t| if (t.field == s.place) s.alone(try s.termOf(t.bytes)),
            .prefix => |t| if (t.field == s.place) s.alone(try s.prefixOf(t.bytes)),
            .fuzzy => |z| if (z.field == s.place) s.alone(try s.leafOf(.fuzzy, z.edits, words.cut(z.bytes, s.most))),
            .regex => |x| if (x.field == s.place) s.alone(try s.leafOf(.regex, @intFromBool(x.fold), x.pattern)),
            .phrase => |p| if (p.field == s.place) {
                const leaves = try s.a.alloc(u32, p.terms.len);
                for (leaves, p.terms, 1..) |*leaf, bytes, n| {
                    leaf.* = if (p.prefix and n == p.terms.len) try s.prefixOf(bytes) else try s.termOf(bytes);
                    s.leaves.items[leaf.*].placed = true;
                }
                try s.phrases.append(s.a, .{ .offsets = p.positions, .slop = p.slop, .leaves = leaves });
            },
            .@"and", .@"or" => |children| for (children) |*c| try s.gatherLeaves(c),
            .at_least => |x| for (x.clauses) |*c| try s.gatherLeaves(c),
            .best => |x| for (x.clauses) |*c| try s.gatherLeaves(c),
            .boost => |b| try s.gatherLeaves(b.node),
            .adjust => |x| try s.gatherLeaves(x.node),
            .range, .between, .one_of, .has, .all, .none, .not => {},
        }
    }

    fn alone(s: *Search, leaf: u32) void {
        s.leaves.items[leaf].alone = true;
    }

    fn termOf(s: *Search, bytes: []const u8) Error!u32 {
        return s.leafOf(.term, 0, words.cut(bytes, s.most));
    }

    /// A prefix longer than any term is the one term it was cut to.
    fn prefixOf(s: *Search, bytes: []const u8) Error!u32 {
        const held = words.cut(bytes, s.most);
        return s.leafOf(if (held.len < bytes.len) .term else .prefix, 0, held);
    }

    /// The place of the leaf that is `bytes`, made if no clause had it yet.
    /// `more` is what else tells it from others: a fuzzy term's edits, and
    /// whether a pattern folds case.
    fn leafOf(s: *Search, kind: Leaf.Kind, more: u8, bytes: []const u8) Error!u32 {
        const slot = try s.known.getOrPut(s.a, try std.mem.concat(s.a, u8, &.{ &.{ @backingInt(kind), more }, bytes }));
        if (slot.found_existing) return slot.value_ptr.*;
        const place: u32 = @intCast(s.leaves.items.len);
        slot.value_ptr.* = place;
        try s.leaves.append(s.a, .{ .what = switch (kind) {
            .term => .{ .term = bytes },
            .prefix => .{ .prefix = bytes },
            .fuzzy => .{ .fuzzy = try .of(s.a, bytes, more) },
            .regex => .{ .regex = try s.compiled(bytes, more != 0) },
        } });
        return place;
    }

    fn compiled(s: *Search, bytes: []const u8, fold: bool) Error!*Leaf.Pattern {
        const p = try s.a.create(Leaf.Pattern);
        p.regex = spectra.Regex.compile(s.a, bytes, pattern.options(fold)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid, error.Unsupported, error.TooLarge => aegis.assert.never("the parser compiled the pattern"),
        };
        p.cache = try p.regex.cache(s.a);
        return p;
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
        const matched = try s.leavesOf(words.cut(given.term, s.most));
        try s.mark(bytes, matched.alone);
        for (matched.placed) |i| {
            const leaf = &s.leaves.items[i];
            try leaf.positions.append(s.a, given.position);
            try leaf.bytes.append(s.a, bytes);
        }
    }

    /// Marks a token for `leaves`. One of no bytes has nothing to mark.
    fn mark(s: *Search, bytes: Window, leaves: []const u32) Allocator.Error!void {
        if (leaves.len == 0 or bytes.start == bytes.end) return;
        try s.found.append(s.a, .{ .start = bytes.start, .end = bytes.end, .leaves = leaves });
    }

    fn leavesOf(s: *Search, term: []const u8) Allocator.Error!Matched {
        if (s.seen.get(term)) |known| return known;
        s.marking.clearRetainingCapacity();
        s.placing.clearRetainingCapacity();
        for (s.leaves.items, 0..) |*l, i| if (l.matches(term)) {
            if (l.alone) try s.marking.append(s.a, @intCast(i));
            if (l.placed) try s.placing.append(s.a, @intCast(i));
        };
        const matched: Matched = .{ .alone = try s.listOf(s.marking.items), .placed = try s.listOf(s.placing.items) };
        try s.seen.put(s.a, try s.a.dupe(u8, term), matched);
        return matched;
    }

    /// `list`, kept once.
    fn listOf(s: *Search, list: []const u32) Allocator.Error![]const u32 {
        if (s.lists.get(std.mem.sliceAsBytes(list))) |held| return held;
        const held = try s.a.dupe(u32, list);
        try s.lists.put(s.a, std.mem.sliceAsBytes(held), held);
        return held;
    }

    /// Marks the tokens each phrase takes where it matches, each once for a
    /// leaf however many matches and phrases take it.
    fn gatherPhrases(s: *Search) Allocator.Error!void {
        const taken = try s.a.alloc([]bool, s.leaves.items.len);
        for (taken, s.leaves.items) |*own, *leaf| {
            own.* = try s.a.alloc(bool, leaf.bytes.items.len);
            @memset(own.*, false);
        }
        for (s.phrases.items) |p| {
            const lists = try s.a.alloc([]const u32, p.leaves.len);
            for (p.leaves, lists) |leaf, *list| list.* = s.leaves.items[leaf].positions.items;
            const cursors = try s.a.alloc(usize, p.leaves.len);
            var matches: phrase.Matches = .init(lists, p.offsets, p.slop, cursors);
            while (matches.next()) |_| {
                for (p.leaves, cursors) |leaf, i| taken[leaf][i] = true;
            }
        }
        for (taken, s.leaves.items, 0..) |own, *leaf, place| {
            const alone_here = try s.listOf(&.{@intCast(place)});
            for (own, leaf.bytes.items) |is, bytes| if (is) try s.mark(bytes, alone_here);
        }
    }

    /// The windows, in the text's order.
    fn windowsOf(s: *Search, options: Options) Allocator.Error![]const Window {
        const counts = try s.a.alloc(u32, s.leaves.items.len);
        @memset(counts, 0);
        // The stretches between the windows there are, each with its best
        // core: a window is put in one, and leaves two.
        var stretches: std.ArrayList(?Core) = .empty;
        try stretches.append(s.a, s.coreIn(.{ .start = 0, .end = s.read.len }, options.bytes, counts));
        var out: std.ArrayList(Window) = .empty;
        while (out.items.len < options.count) {
            var best: ?usize = null;
            for (stretches.items, 0..) |stretch, i| {
                const core = stretch orelse continue;
                if (best == null or core.beats(stretches.items[best.?].?)) best = i;
            }
            const at = best orelse break;
            const core = stretches.items[at].?;
            const window = s.grown(core, options.bytes);
            try out.append(s.a, window);
            stretches.items[at] = s.coreIn(.{ .start = core.within.start, .end = window.start }, options.bytes, counts);
            try stretches.insert(s.a, at + 1, s.coreIn(.{ .start = window.end, .end = core.within.end }, options.bytes, counts));
        }
        if (out.items.len == 0) try out.append(s.a, s.beginning(options.bytes));
        std.mem.sortUnstable(Window, out.items, {}, Window.before);
        return out.items;
    }

    /// The first of `found` that starts at `start` or past it.
    fn foundFrom(s: *const Search, start: usize) usize {
        var low: usize = 0;
        var high = s.found.items.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (s.found.items[middle].start < start) low = middle + 1 else high = middle;
        }
        return low;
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

    /// The best core in the stretch `within`, the first of equals. `counts`,
    /// one for each leaf, is given and left 0.
    fn coreIn(s: *const Search, within: Window, most: usize, counts: []u32) ?Core {
        const found = s.found.items;
        var best: ?Core = null;
        var best_first: usize = 0;
        var terms: usize = 0;
        var first = s.foundFrom(within.start);
        // Those from `first` to `past` are counted.
        var past = first;
        while (first < found.len and found[first].start < within.end) : (first += 1) {
            past = @max(past, first);
            const limit = @min(within.end, found[first].start +| most);
            while (past < found.len and found[past].end <= limit) : (past += 1) {
                for (found[past].leaves) |leaf| {
                    terms += @intFromBool(counts[leaf] == 0);
                    counts[leaf] += 1;
                }
            }
            if (past == first) continue;
            const core: Core = .{ .bytes = .{ .start = found[first].start, .end = 0 }, .terms = terms, .matches = past - first, .within = within };
            if (best == null or core.beats(best.?)) {
                best = core;
                best_first = first;
            }
            for (found[first].leaves) |leaf| {
                counts[leaf] -= 1;
                terms -= @intFromBool(counts[leaf] == 0);
            }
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
        for (s.found.items[s.foundFrom(w.start)..]) |f| {
            if (f.start >= w.end) break;
            if (f.end > w.end) continue;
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
