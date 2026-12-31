//! An exact reference for queries: every document of a snapshot held as
//! plain values (each text field's tokens, each keyword, each number), a
//! query evaluated on each document by its definition (`Tree.zig`), with
//! no postings, no skipping and no positions index. Its statistics are the
//! snapshot's, deleted documents counted, and its `f32` scores the same
//! expression in the same order as the search's, so a search's hits must
//! equal its hits bit for bit. `score64` computes BM25 apart, in `f64`
//! with the platform's logarithm, to bound the `f32` error.
//!
//! A phrase is matched by trying every chain of positions from each start,
//! where the search takes the first far enough each time.
//!
//! A model numbers its documents' ids, and `idOf` gives each number's id of
//! either kind, so every property holds a segment, a merge, a writer and a
//! query to the same model whichever the ids are.
const std = @import("std");
const query = @import("../query.zig");
const Tree = query.Tree;
const exec = query.exec;
const bm25 = @import("../bm25.zig");
const Schema = @import("../Schema.zig");
const external = @import("../ids.zig");
const spectra = @import("spectra");

const Allocator = std.mem.Allocator;
const Node = Tree.Node;

/// What half the text ids start with: longer than any term, so those ids
/// are alike in a term's bytes.
const long = "notes/" ++ @as([300]u8, @splat('d')) ++ "/";
const short = "notes/";

/// The longest id `idOf` gives, in bytes.
pub const id_bytes = long.len + 20;

/// The id of `kind` a model numbers `number`, a text written into `buffer`:
/// 0 is the empty text, an odd number a long one, and no two are the same.
pub fn idOf(buffer: *[id_bytes]u8, kind: external.Kind, number: u64) external.Key {
    return switch (kind) {
        .integer => .{ .integer = number },
        .text => .{
            .text = if (number == 0) "" else std.mem.print(buffer, "{s}{d}", .{ if (number % 2 == 1) long else short, number }) catch unreachable, // unreachable: a u64 is twenty digits at most
        },
    };
}

/// The number `idOf` gave `id` for.
pub fn numberOf(id: external.Key) std.fmt.ParseIntError!u64 {
    switch (id) {
        .integer => |number| return number,
        .text => |text| {
            if (text.len == 0) return 0;
            const digits = std.mem.cutPrefix(u8, text, long) orelse std.mem.cutPrefix(u8, text, short) orelse return error.InvalidCharacter;
            return std.fmt.parseInt(u64, digits, 10);
        },
    }
}

pub const Token = struct { term: []const u8, position: u32 };

/// A field's value in a document, as the index holds it: a text field's
/// tokens, a keyword cut to the term length, a column value.
pub const Value = union(enum) {
    text: []const Token,
    keyword: []const u8,
    numeric: u64,
    /// Of a field that is only stored: no query reads it.
    stored,
};

/// A document of the snapshot: where it is, its id's number, whether it is
/// deleted, and its values by place.
pub const Doc = struct {
    segment: u32,
    doc: u32,
    id: u64,
    deleted: bool,
    values: []const Value,
};

pub const Snapshot = struct {
    schema: []const Schema.Field,
    docs: []const Doc,
    /// Per field, each term's documents and the documents' total length,
    /// counted once by `init` (deleted documents among them).
    dfs: []const std.StringHashMapUnmanaged(u64),
    totals: []const u64,
    /// Per regex leaf (field, fold, pattern), the field's terms it matches
    /// whole, found on first use by trying every term of the field.
    matches: *std.StringHashMapUnmanaged(std.StringHashMapUnmanaged(void)),
    arena: Allocator,

    /// The snapshot of `docs`, its counts on `arena`.
    pub fn init(arena: Allocator, schema: []const Schema.Field, docs: []const Doc) Allocator.Error!Snapshot {
        const dfs = try arena.alloc(std.StringHashMapUnmanaged(u64), schema.len);
        const totals = try arena.alloc(u64, schema.len);
        @memset(dfs, .empty);
        @memset(totals, 0);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (docs) |d| {
            for (d.values, dfs, totals) |v, *counts, *sum| {
                seen.clearRetainingCapacity();
                switch (v) {
                    .text => |tokens| {
                        sum.* += tokens.len;
                        for (tokens) |t| try seen.put(arena, t.term, {});
                    },
                    .keyword => |k| try seen.put(arena, k, {}),
                    .numeric, .stored => {},
                }
                var it = seen.keyIterator();
                while (it.next()) |term| {
                    const slot = try counts.getOrPut(arena, term.*);
                    if (!slot.found_existing) slot.value_ptr.* = 0;
                    slot.value_ptr.* += 1;
                }
            }
        }
        const matches = try arena.create(std.StringHashMapUnmanaged(std.StringHashMapUnmanaged(void)));
        matches.* = .empty;
        return .{ .schema = schema, .docs = docs, .dfs = dfs, .totals = totals, .matches = matches, .arena = arena };
    }

    /// The terms of `x.field` that `x` matches whole: every term searched,
    /// nothing pruned, what the walk's pruning must give. The pattern is
    /// compiled once per snapshot.
    fn matched(s: Snapshot, x: Tree.Regex) Allocator.Error!*const std.StringHashMapUnmanaged(void) {
        const key = try std.mem.concat(s.arena, u8, &.{ &std.mem.toBytes(x.field), &.{@intFromBool(x.fold)}, x.pattern });
        const slot = try s.matches.getOrPut(s.arena, key);
        if (slot.found_existing) return slot.value_ptr;
        slot.value_ptr.* = .empty;
        var re = spectra.Regex.compile(s.arena, x.pattern, query.pattern.options(x.fold)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable, // unreachable: the parser compiled it
        };
        defer re.deinit();
        var c = try re.cache(s.arena);
        defer c.deinit();
        var it = s.dfs[x.field].keyIterator();
        while (it.next()) |term| {
            const found = re.find(&c, term.*, .{ .anchored = .both }) catch unreachable; // unreachable: no lookaround in these patterns
            if (found != null) try slot.value_ptr.put(s.arena, term.*, {});
        }
        return slot.value_ptr;
    }

    fn total(s: Snapshot, place: u32) u64 {
        return s.totals[place];
    }

    fn holds(d: Doc, place: u32, bytes: []const u8) u32 {
        return switch (d.values[place]) {
            .text => |tokens| n: {
                var n: u32 = 0;
                for (tokens) |t| n += @intFromBool(std.mem.eql(u8, t.term, bytes));
                break :n n;
            },
            .keyword => |k| @intFromBool(std.mem.eql(u8, k, bytes)),
            .numeric, .stored => unreachable,
        };
    }

    fn df(s: Snapshot, place: u32, bytes: []const u8) u64 {
        return s.dfs[place].get(bytes) orelse 0;
    }

    fn length(s: Snapshot, d: Doc, place: u32) u32 {
        return if (s.schema[place].kind == .text) @intCast(d.values[place].text.len) else 1;
    }

    fn weight(s: Snapshot, place: u32, idf: f32) bm25.Weight {
        const f = s.schema[place];
        return .{ .idf = idf, .params = f.bm25, .average = if (f.kind == .text) bm25.average(s.docs.len, s.total(place)) else 1 };
    }

    /// `node`'s score of `d`, or null when it does not match.
    pub fn score(s: Snapshot, gpa: Allocator, node: *const Node, d: Doc) Allocator.Error!?f32 {
        switch (node.*) {
            .term => |t| {
                const freq = holds(d, t.field, t.bytes);
                if (freq == 0) return null;
                const w = s.weight(t.field, bm25.idf(s.docs.len, s.df(t.field, t.bytes)));
                return w.score(@floatFromInt(freq), s.length(d, t.field));
            },
            .phrase => |p| {
                const freq = try phraseFrequency(gpa, d.values[p.field].text, p);
                if (freq == 0) return null;
                var idf: f32 = 0;
                for (known(p)) |t| idf += bm25.idf(s.docs.len, s.df(p.field, t));
                return s.weight(p.field, idf).score(freq, s.length(d, p.field));
            },
            .prefix => |t| switch (d.values[t.field]) {
                .text => |tokens| {
                    for (tokens) |tk| if (std.mem.startsWith(u8, tk.term, t.bytes)) return 1;
                    return null;
                },
                .keyword => |k| return if (std.mem.startsWith(u8, k, t.bytes)) 1 else null,
                .numeric, .stored => unreachable,
            },
            .fuzzy => |z| {
                var least: ?u32 = null;
                switch (d.values[z.field]) {
                    .text => |tokens| for (tokens) |tk| {
                        const n = try editsBetween(gpa, tk.term, z.bytes);
                        if (n <= z.edits) least = @min(least orelse n, n);
                    },
                    .keyword => |k| {
                        const n = try editsBetween(gpa, k, z.bytes);
                        if (n <= z.edits) least = n;
                    },
                    .numeric, .stored => unreachable,
                }
                return if (least) |n| 1 / @as(f32, @floatFromInt(1 + n)) else null;
            },
            .regex => |x| {
                const terms = try s.matched(x);
                switch (d.values[x.field]) {
                    .text => |tokens| for (tokens) |tk| if (terms.contains(tk.term)) return 1,
                    .keyword => |k| if (terms.contains(k)) return 1,
                    .numeric, .stored => unreachable,
                }
                return null;
            },
            .range => |r| {
                const v = d.values[r.field].numeric;
                return if (v >= r.min and v <= r.max) 1 else null;
            },
            .between => |t| {
                const k = d.values[t.field].keyword;
                if (t.min) |min| if (std.mem.lessThan(u8, k, min)) return null;
                if (t.max) |max| if (std.mem.lessThan(u8, max, k)) return null;
                return 1;
            },
            .one_of => |t| {
                for (t.terms) |bytes| if (std.mem.eql(u8, d.values[t.field].keyword, bytes)) return 1;
                return null;
            },
            // Every field here has one value.
            .has, .all => return 1,
            .none => return null,
            .@"and" => |children| {
                var sum: f32 = 0;
                var positive = false;
                for (children) |*c| switch (c.*) {
                    .not => |child| if (try s.score(gpa, child, d) != null) return null,
                    else => {
                        sum += try s.score(gpa, c, d) orelse return null;
                        positive = true;
                    },
                };
                return if (positive) sum else 1;
            },
            .@"or" => |children| {
                var sum: f32 = 0;
                var any = false;
                for (children) |*c| if (try s.score(gpa, c, d)) |v| {
                    sum += v;
                    any = true;
                };
                return if (any) sum else null;
            },
            .at_least => |a| {
                var sum: f32 = 0;
                var n: usize = 0;
                for (a.clauses) |*c| if (try s.score(gpa, c, d)) |v| {
                    sum += v;
                    n += 1;
                };
                return if (n >= a.n) sum else null;
            },
            .best => |b| {
                var most: ?f32 = null;
                var rest: f32 = 0;
                for (b.clauses) |*c| if (try s.score(gpa, c, d)) |v| {
                    rest += @min(v, most orelse 0);
                    most = @max(v, most orelse 0);
                };
                return if (most) |m| m + b.tie * rest else null;
            },
            .not => |child| return if (try s.score(gpa, child, d) == null) 1 else null,
            .boost => |b| return if (try s.score(gpa, b.node, d)) |v| v * b.by else null,
            // Every document here has one value.
            .adjust => |a| {
                const v = try s.score(gpa, a.node, d) orelse return null;
                return v * query.adjust.factor(a.weight, a.curve.gain(s.schema[a.field].value, d.values[a.field].numeric));
            },
        }
    }

    /// `node`'s score of `d` in `f64`, BM25 computed apart with the
    /// platform's logarithm, or null when it does not match.
    pub fn score64(s: Snapshot, gpa: Allocator, node: *const Node, d: Doc) Allocator.Error!?f64 {
        switch (node.*) {
            .term => |t| {
                const freq = holds(d, t.field, t.bytes);
                if (freq == 0) return null;
                return s.bm25of(t.field, s.idf64(t.field, t.bytes), @floatFromInt(freq), d);
            },
            .phrase => |p| {
                const freq = try phraseFrequency(gpa, d.values[p.field].text, p);
                if (freq == 0) return null;
                var idf: f64 = 0;
                for (known(p)) |t| idf += s.idf64(p.field, t);
                return s.bm25of(p.field, idf, freq, d);
            },
            .@"and" => |children| {
                var sum: f64 = 0;
                var positive = false;
                for (children) |*c| switch (c.*) {
                    .not => |child| if (try s.score64(gpa, child, d) != null) return null,
                    else => {
                        sum += try s.score64(gpa, c, d) orelse return null;
                        positive = true;
                    },
                };
                return if (positive) sum else 1;
            },
            .@"or" => |children| {
                var sum: f64 = 0;
                var any = false;
                for (children) |*c| if (try s.score64(gpa, c, d)) |v| {
                    sum += v;
                    any = true;
                };
                return if (any) sum else null;
            },
            .at_least => |a| {
                var sum: f64 = 0;
                var n: usize = 0;
                for (a.clauses) |*c| if (try s.score64(gpa, c, d)) |v| {
                    sum += v;
                    n += 1;
                };
                return if (n >= a.n) sum else null;
            },
            .best => |b| {
                var most: ?f64 = null;
                var sum: f64 = 0;
                for (b.clauses) |*c| if (try s.score64(gpa, c, d)) |v| {
                    sum += v;
                    most = @max(v, most orelse 0);
                };
                return if (most) |m| m + b.tie * (sum - m) else null;
            },
            .not => |child| return if (try s.score64(gpa, child, d) == null) 1 else null,
            .boost => |b| return if (try s.score64(gpa, b.node, d)) |v| v * b.by else null,
            // The curves as they are defined, of an unsigned number.
            .adjust => |a| {
                const v = try s.score64(gpa, a.node, d) orelse return null;
                const x: f64 = @floatFromInt(d.values[a.field].numeric);
                const gain = switch (a.curve) {
                    .value => @min(x, 1.0),
                    .saturation => |pivot| x / (x + pivot),
                    .nearness => |n| n.scale / (n.scale + @abs(x - @as(f64, @floatFromInt(n.origin)))),
                };
                return v * (1 + a.weight * gain);
            },
            else => return if (try s.score(gpa, node, d)) |v| v else null,
        }
    }

    fn idf64(s: Snapshot, place: u32, bytes: []const u8) f64 {
        const n: f64 = @floatFromInt(s.docs.len);
        const f: f64 = @floatFromInt(s.df(place, bytes));
        return @log(1 + (n - f + 0.5) / (f + 0.5));
    }

    fn bm25of(s: Snapshot, place: u32, idf: f64, freq: f64, d: Doc) f64 {
        const field = s.schema[place];
        const average: f64 = if (field.kind == .text) @as(f64, @floatFromInt(s.total(place))) / @as(f64, @floatFromInt(s.docs.len)) else 1;
        const l: f64 = @floatFromInt(s.length(d, place));
        const k1: f64 = field.bm25.k1;
        const b: f64 = field.bm25.b;
        return idf * freq / (freq + k1 * (1 - b + b * l / average));
    }

    /// The `top` best live hits, best first, which the caller frees.
    pub fn search(s: Snapshot, gpa: Allocator, root: *const Node, top: u32) Allocator.Error![]exec.Hit {
        return s.searchBy(gpa, root, top, &.{.score});
    }

    /// As `search`, by `keys`, each where those before it are equal: the
    /// values compared as they are, whatever their segment.
    pub fn searchBy(s: Snapshot, gpa: Allocator, root: *const Node, top: u32, keys: []const query.order.Key) Allocator.Error![]exec.Hit {
        const Found = struct { hit: exec.Hit, values: []const Value };
        var found: std.ArrayList(Found) = .empty;
        defer found.deinit(gpa);
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        for (s.docs) |d| {
            if (d.deleted) continue;
            defer _ = scratch.reset(.retain_capacity);
            if (try s.score(scratch.allocator(), root, d)) |v| try found.append(gpa, .{ .hit = .{ .segment = d.segment, .doc = d.doc, .score = v }, .values = d.values });
        }
        std.mem.sortUnstable(Found, found.items, keys, struct {
            fn lessThan(by: []const query.order.Key, a: Found, b: Found) bool {
                for (by) |key| switch (key) {
                    .score => if (a.hit.score != b.hit.score) return a.hit.score > b.hit.score,
                    .column => |c| {
                        const order = switch (a.values[c.field]) {
                            .numeric => |v| std.math.order(v, b.values[c.field].numeric),
                            .keyword => |v| std.mem.order(u8, v, b.values[c.field].keyword),
                            .text, .stored => unreachable, // unreachable: neither has a column
                        };
                        if (order != .eq) return (order == .gt) == c.descending;
                    },
                };
                if (a.hit.segment != b.hit.segment) return a.hit.segment < b.hit.segment;
                return a.hit.doc < b.hit.doc;
            }
        }.lessThan);
        const out = try gpa.alloc(exec.Hit, @min(found.items.len, top));
        for (out, found.items[0..out.len]) |*o, one| o.* = one.hit;
        return out;
    }

    pub fn count(s: Snapshot, gpa: Allocator, root: *const Node) Allocator.Error!u64 {
        var n: u64 = 0;
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        for (s.docs) |d| {
            defer _ = scratch.reset(.retain_capacity);
            if (!d.deleted and try s.score(scratch.allocator(), root, d) != null) n += 1;
        }
        return n;
    }

    pub fn find(s: Snapshot, segment: u32, doc: u32) Doc {
        for (s.docs) |d| if (d.segment == segment and d.doc == doc) return d;
        unreachable;
    }
};

/// The fewest edits that make one of two words the other, a letter added,
/// dropped, changed or swapped with the next and none edited twice: the whole
/// table, a letter each code point of well-formed bytes.
pub fn editsBetween(gpa: Allocator, a: []const u8, b: []const u8) Allocator.Error!u32 {
    const x = try lettersOf(gpa, a);
    defer gpa.free(x);
    const y = try lettersOf(gpa, b);
    defer gpa.free(y);
    const wide = y.len + 1;
    const table = try gpa.alloc(u32, (x.len + 1) * wide);
    defer gpa.free(table);
    for (0..x.len + 1) |i| for (0..wide) |j| {
        table[i * wide + j] = if (i == 0) @intCast(j) else if (j == 0) @intCast(i) else least: {
            const changed = table[(i - 1) * wide + j - 1] + @intFromBool(x[i - 1] != y[j - 1]);
            const one = @min(table[(i - 1) * wide + j], table[i * wide + j - 1]) + 1;
            const swapped = if (i > 1 and j > 1 and x[i - 1] == y[j - 2] and x[i - 2] == y[j - 1]) table[(i - 2) * wide + j - 2] + 1 else one;
            break :least @min(changed, one, swapped);
        };
    };
    return table[table.len - 1];
}

fn lettersOf(gpa: Allocator, word: []const u8) Allocator.Error![]u21 {
    const out = try gpa.alloc(u21, std.unicode.utf8CountCodepoints(word) catch unreachable); // unreachable: a model's words are well-formed
    var it = std.unicode.Utf8View.initUnchecked(word).iterator();
    for (out) |*letter| letter.* = it.nextCodepoint().?;
    return out;
}

/// The terms of a phrase that are whole.
fn known(p: Tree.Phrase) []const []const u8 {
    return p.terms[0 .. p.terms.len - @intFromBool(p.prefix)];
}

/// A phrase's frequency in a field's tokens by its definition: for each
/// distinct position of its first term, rising, every chain of positions
/// tried, the shortest kept.
pub fn phraseFrequency(gpa: Allocator, tokens: []const Token, p: Tree.Phrase) Allocator.Error!f32 {
    const lists = try gpa.alloc(std.ArrayList(u32), p.terms.len);
    defer {
        for (lists) |*l| l.deinit(gpa);
        gpa.free(lists);
    }
    @memset(lists, .empty);
    for (p.terms, lists, 1..) |term, *list, n| {
        const start = p.prefix and n == lists.len;
        for (tokens) |t| if (if (start) std.mem.startsWith(u8, t.term, term) else std.mem.eql(u8, t.term, term)) try list.append(gpa, t.position);
        std.mem.sortUnstable(u32, list.items, {}, std.sort.asc(u32));
    }
    const span = p.positions[p.positions.len - 1] - p.positions[0];
    var freq: f32 = 0;
    var before: ?u32 = null;
    for (lists[0].items) |x| {
        if (before == x) continue;
        before = x;
        const end = shortest(lists, p.positions, 1, x) orelse continue;
        const extra = end - x - span;
        if (extra <= p.slop) freq += 1 / @as(f32, @floatFromInt(1 + extra));
    }
    return freq;
}

/// The least last position of any chain from term `i` on, the one before
/// at `at`, or null when none is.
fn shortest(lists: []const std.ArrayList(u32), offsets: []const u32, i: usize, at: u32) ?u32 {
    if (i == lists.len) return at;
    var best: ?u32 = null;
    for (lists[i].items) |p| {
        if (p < at + (offsets[i] - offsets[i - 1])) continue;
        const end = shortest(lists, offsets, i + 1, p) orelse continue;
        best = if (best) |b| @min(b, end) else end;
    }
    return best;
}
