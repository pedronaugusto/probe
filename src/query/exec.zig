//! A query run over a snapshot: its statistics taken once, then each
//! segment's documents walked by iterators over its postings, positions
//! and columns, compiled from the tree. Every iterator moves forward only,
//! by `seek(target)`, to its first document at or past `target`.
//!
//! - A term walks its postings, passing blocks by their skip entries and
//!   galloping inside one.
//! - A conjunction leads with its cheapest child (the rarest term) and
//!   moves the others to the leader's document; a `not` child is checked
//!   last, on documents every other child matched.
//! - A phrase is a conjunction of its terms whose documents are then
//!   checked through their positions (`phrase.zig`).
//! - A phrase whose last word is a prefix expands it as a prefix, and reads
//!   those terms only at the documents that hold the words before it.
//! - A fuzzy term walks each segment's dictionary by the rows of its edit
//!   table (`fuzzy.zig`), at most `Limits.fuzzy_steps` steps in all, and
//!   makes a set of the documents of each distance.
//! - A prefix expands through each segment's dictionary, at most
//!   `Limits.expansions` terms in a segment (`error.TooManyTerms` past
//!   them, before any is read), into the set of their documents.
//! - A regex term walks each segment's dictionary by spectra's stepping
//!   automaton, passing over a branch no term below can match, into the
//!   set of its terms' documents, at most `Limits.expansions` of them.
//! - A range passes a column block whose least and greatest value lie
//!   outside it whole.
//! - Keywords between two are a stretch of places in a segment's dictionary.
//!   A field with a column has each document's places, so it is a range over
//!   them; one without makes the set of those terms' documents, at most
//!   `Limits.expansions` of them.
//! - Any of some keywords is the set of their documents.
//! - The documents that have a value in a field are the set the segment
//!   keeps of them.
//! - A disjunction at the root runs block-max WAND for the best hits:
//!   a block of postings whose bound from its impacts, with the bounds of
//!   the other clauses there, cannot pass the worst hit held is passed
//!   unscored (`wand.zig`; the bounds are never below a score, so the hits
//!   are the ones every document scored would give).
//!
//! Hits are ordered by score, highest first, or by the keys asked for
//! (`order.zig`), and equal ones by their place in the snapshot: segment,
//! then document. Deleted documents are
//! matched by the iterators and dropped as they are collected.
//!
//! The segments of a search may be walked by several tasks (`walkAll`), each with
//! iterators and hits of its own over one plan, joined at the end: the hits
//! are those one task finds, bit for bit. A task whose hits are all it may
//! hold tells the others the worst score among them, which none asked for is
//! below, so they pass what cannot reach it as they pass what cannot enter
//! their own.
//!
//! A search checks `io.checkCancel()` every 64 postings blocks it enters,
//! every 8192 documents it collects and every 4096 steps it takes through a
//! segment's terms for a prefix or a regex; its reads are canceled where
//! they wait.
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");
const aegis = @import("aegis");
const Tree = @import("Tree.zig");
const adjust = @import("adjust.zig");
const ordering = @import("order.zig");
const phrase = @import("phrase.zig");
const fuzzy = @import("fuzzy.zig");
const wand = @import("wand.zig");
const best_of = @import("best.zig");
const bm25 = @import("../bm25.zig");
const Schema = @import("../Schema.zig");
const Limits = @import("../Limits.zig");
const sorting = @import("../sorting.zig");
const Reader = @import("../Reader.zig");
const segment = @import("../segment.zig");
const encoding = @import("../encoding.zig");
const fst = encoding.fst;
const bitmap = encoding.bitmap;
const spectra = @import("spectra");
const pattern = @import("pattern.zig");
const words = @import("../analysis/words.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Node = Tree.Node;
const postings = segment.postings;
const positions = segment.positions;
const columns = segment.columns;
const block_len = 128;

pub const Error = error{ TooManyTerms, Canceled, ReadFailed, Corrupt, OutOfMemory };

pub const Hit = ordering.Hit;

pub const Options = struct {
    /// The most hits to give, at least 1.
    top: u32 = 10,
    /// What hits are ordered by, each key where those before it are equal,
    /// and equal hits by their place in the snapshot; by the score when there
    /// is none.
    order: []const ordering.Key = &.{},
    /// Only hits that rank after this one, a document of the snapshot, as
    /// `order` ranks: the last of a page, so the next page goes on from it.
    after: ?Hit = null,
    limits: Limits = .{},
    /// Whether a disjunction at the root runs block-max WAND; else every
    /// document it matches is scored.
    wand: bool = true,
    /// The most tasks that walk the segments, the caller's among them.
    tasks: u32 = 1,
    /// Told what the search did.
    report: ?*Report = null,
};

/// What a search did: the documents it scored, and the stretches of
/// documents block-max WAND passed without scoring.
pub const Report = struct {
    /// Live documents scored: every live match when `pruned` is false.
    scored: u64 = 0,
    skipped: u64 = 0,
    /// Whether WAND passed documents unscored in some segment.
    pruned: bool = false,

    fn add(r: *Report, other: Report) void {
        r.scored += other.scored;
        r.skipped += other.skipped;
        r.pruned = r.pruned or other.pruned;
    }
};

/// The `options.top` best hits of `root` in `snapshot`, best first, which
/// the caller frees with `gpa`. `root` is a query of the snapshot's schema
/// (`Tree.check`).
pub fn search(gpa: Allocator, io: Io, snapshot: *const Reader, root: *const Node, options: Options) Error![]Hit {
    aegis.assert.invariant(options.top > 0, "a search asks for a hit at least");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var run: Run = try .init(arena.allocator(), io, snapshot, root, options.limits);
    if (ordering.byScore(options.order)) {
        const all = try walkAll(Scored, arena.allocator(), gpa, &run, snapshot, options.tasks, &options);
        defer finished(Scored, all);
        const first = &all[0].work;
        for (all[1..]) |*w| {
            for (w.work.best.held.heap.items) |hit| try first.best.held.add(hit);
            first.report.add(w.work.report);
        }
        if (options.report) |r| r.* = first.report;
        return first.best.finish();
    }
    const all = try walkAll(Sorted, arena.allocator(), gpa, &run, snapshot, options.tasks, &options);
    defer finished(Sorted, all);
    const first = &all[0].work;
    for (all[1..]) |*w| {
        try first.sorter.absorb(&w.work.sorter);
        first.report.add(w.work.report);
    }
    if (options.report) |r| r.* = first.report;
    return first.sorter.finish(gpa);
}

/// What the tasks of one walk share.
const Shared = struct {
    snapshot: *const Reader,
    /// The segments in the order they are taken, and how many are.
    order: []const u32,
    taken: aegis.Atomic(Taken) = .init(.fromRaw(0)),
    /// Set once a task failed: the others stop at their next cancel check.
    going: aegis.Atomic(Going) = .init(.on),
    /// The steps fuzzy terms took in the segments walked so far, by all.
    fuzzy_steps: aegis.Atomic(Steps) = .init(.fromRaw(0)),
    /// The bits of the greatest score that the worst hit held by a task with
    /// all it may hold has: every hit asked for scores that at least. 0 until
    /// a task has one. Scores are not negative, so their bits rise with them.
    least: aegis.Atomic(Least) = .init(.none),
    /// The documents counted (`Counted`).
    documents: aegis.Atomic(Documents) = .init(.fromRaw(0)),

    const Taken = aegis.units.Count(enum { segments }, usize);
    const Steps = aegis.units.Count(enum { steps }, u64);
    const Documents = aegis.units.Count(enum { documents }, u64);
    const Going = enum(u8) { on, halted };
    const Least = enum(u32) { none = 0, _ };

    /// The score a hit must reach, once a task knows of one.
    fn reached(s: *const Shared) ?f32 {
        const least = s.least.load(.monotonic);
        return if (least == .none) null else @bitCast(@backingInt(least));
    }

    /// Counts `n` documents more, and gives how many that makes by all.
    fn counted(s: *Shared, n: Documents) Documents {
        return sum(s.documents.fetchAddWrapping(n, .monotonic), n);
    }

    fn sum(a: anytype, b: @TypeOf(a)) @TypeOf(a) {
        return a.add(b) catch aegis.assert.never("no snapshot has 2^64 of anything");
    }

    /// A task holds all it may, the worst of which scores `score`.
    fn raise(s: *Shared, score: f32) void {
        if (score > 0) _ = s.least.fetchMax(@fromBackingInt(@bitCast(score)), .monotonic);
    }
};

/// What a task failed with, and the segment it was at.
const Failure = struct {
    err: Error,
    place: u32,

    /// Whether `a` is the one to tell of rather than `b`: that of the first
    /// segment, as one task would meet it, and not a stop, which another's
    /// failure was the cause of.
    fn before(a: Failure, b: Failure) bool {
        const stopped = a.err == error.Canceled;
        if (stopped != (b.err == error.Canceled)) return !stopped;
        return a.place < b.place;
    }
};

/// One task of a walk: what it runs the query with, what it makes of the
/// segments it takes, and how it ended.
fn Worker(comptime Work: type) type {
    return struct {
        const Self = @This();

        /// Holds what the task allocates for itself.
        arena: std.heap.ArenaAllocator,
        run: Run,
        shared: *Shared,
        work: Work,
        failure: ?Failure = null,

        /// Takes segments until none is left.
        fn go(w: *Self) void {
            while (true) {
                const next = w.shared.taken.fetchAddWrapping(.fromRaw(1), .monotonic);
                if (next.compare(.fromRaw(w.shared.order.len)) != .lt) return;
                const place = w.shared.order[next.raw()];
                w.one(place) catch |err| {
                    w.failure = .{ .err = err, .place = place };
                    w.shared.going.store(.halted, .monotonic);
                    return;
                };
            }
        }

        fn one(w: *Self, place: u32) Error!void {
            const run = &w.run;
            const before: u32 = @intCast(@min(w.shared.fuzzy_steps.load(.monotonic).raw(), run.limits.fuzzy_steps));
            run.fuzzy_steps = before;
            const s = &w.shared.snapshot.segments[place];
            defer run.reset();
            var it = try run.compile(s);
            // Each segment's steps are its own whoever walks it, so the sum
            // passes the limit in any order or in none.
            const steps: Shared.Steps = .fromRaw(run.fuzzy_steps - before);
            if (!steps.eql(.fromRaw(0))) {
                const all = Shared.sum(w.shared.fuzzy_steps.fetchAddWrapping(steps, .monotonic), steps);
                if (all.compare(.fromRaw(run.limits.fuzzy_steps)) == .gt) return error.TooManyTerms;
            }
            try w.work.walk(run, place, s, &it);
        }
    };
}

/// Walks every segment of `snapshot` with `run`, on up to `most` tasks, the
/// caller's among them, each making a `Work` of the segments it takes. The
/// tasks are started so that the caller's runs them where `io` has no other,
/// and all have ended when this returns, however it does. `finished` frees
/// what they hold.
fn walkAll(comptime Work: type, arena: Allocator, gpa: Allocator, run: *const Run, snapshot: *const Reader, most: u32, given: Work.Given) Error![]Worker(Work) {
    const W = Worker(Work);
    const segments = snapshot.segments;
    const n = @max(1, @min(most, segments.len));
    const order = try arena.alloc(u32, segments.len);
    for (order, 0..) |*o, place| o.* = @intCast(place);
    // The longest first, so that no task is left with one when the others are
    // done. One task takes them as they come, which passes the most ties.
    if (n > 1) std.mem.sortUnstable(u32, order, segments, struct {
        fn before(all: []const Reader.Segment, a: u32, b: u32) bool {
            if (all[a].docs() != all[b].docs()) return all[a].docs() > all[b].docs();
            return a < b;
        }
    }.before);
    const shared = try arena.create(Shared);
    shared.* = .{ .snapshot = snapshot, .order = order };
    const all = try arena.alloc(W, n);
    var made: usize = 0;
    errdefer finished(Work, all[0..made]);
    for (all) |*w| {
        w.* = .{ .arena = .init(gpa), .run = undefined, .shared = shared, .work = undefined };
        made += 1;
        w.run = run.fork(w.arena.allocator(), if (n > 1) &shared.going else null);
        w.work = try .init(gpa, w.arena.allocator(), snapshot, shared, given);
    }
    var group: Io.Group = .init;
    for (all[1..]) |*w| group.async(run.io, W.go, .{w});
    all[0].go();
    // Where the caller's failed, the others have nothing left to do it for.
    if (all[0].failure != null) group.cancel(run.io) else try group.await(run.io);
    var failure: ?Failure = null;
    for (all) |*w| {
        const f = w.failure orelse continue;
        // The caller's own cancelation is not another task's stop.
        if (w == &all[0] and f.err == error.Canceled and !w.run.stopped) return error.Canceled;
        if (failure == null or f.before(failure.?)) failure = f;
    }
    if (failure) |f| return f.err;
    return all;
}

/// Frees what the tasks of a walk hold.
fn finished(comptime Work: type, all: []Worker(Work)) void {
    for (all) |*w| w.arena.deinit();
}

/// The best hits by score of the segments a task takes.
const Scored = struct {
    const Given = *const Options;

    options: *const Options,
    best: Best,
    report: Report = .{},

    fn init(gpa: Allocator, arena: Allocator, _: *const Reader, shared: *Shared, options: Given) Allocator.Error!Scored {
        return .{ .options = options, .best = .{ .gpa = gpa, .held = .{ .gpa = arena, .top = options.top }, .after = options.after, .shared = shared } };
    }

    fn walk(w: *Scored, run: *Run, place: u32, s: *const Reader.Segment, it: *Iter) Error!void {
        w.best.place = place;
        if (w.options.wand and it.kind == .@"or") {
            w.report.pruned = true;
            return wandSegment(run, &w.best, &w.report, place, s, it.kind.@"or");
        }
        if (w.options.wand and it.kind == .@"and" and it.kind.@"and".positive.len > 0) {
            w.report.pruned = true;
            return conjunctionSegment(run, &w.best, &w.report, place, s, it.kind.@"and");
        }
        var doc: u32 = 0;
        while (true) : (doc += 1) {
            doc = try it.seek(doc);
            if (doc == done) return;
            try run.collected();
            if (s.isDeleted(doc)) continue;
            w.report.scored += 1;
            try w.best.add(.{ .segment = place, .doc = doc, .score = try it.score() });
        }
    }
};

/// The best hits by the sorter's keys: every document that matches is scored.
const Sorted = struct {
    const Given = *const Options;

    sorter: ordering.Sorter,
    report: Report = .{},

    fn init(_: Allocator, arena: Allocator, snapshot: *const Reader, _: *Shared, options: Given) Error!Sorted {
        return .{ .sorter = try .init(arena, snapshot, options.order, options.top, options.after) };
    }

    fn walk(w: *Sorted, run: *Run, place: u32, s: *const Reader.Segment, it: *Iter) Error!void {
        try w.sorter.enter(place);
        var doc: u32 = 0;
        while (true) : (doc += 1) {
            doc = try it.seek(doc);
            if (doc == done) break;
            try run.collected();
            if (s.isDeleted(doc)) continue;
            w.report.scored += 1;
            try w.sorter.add(.{ .segment = place, .doc = doc, .score = try it.score() });
        }
        try w.sorter.leave();
    }
};

/// How many documents match, until they pass `most`.
const Counted = struct {
    const Given = u64;

    shared: *Shared,
    most: u64,

    fn init(_: Allocator, _: Allocator, _: *const Reader, shared: *Shared, most: Given) Error!Counted {
        return .{ .shared = shared, .most = most };
    }

    /// How many more are asked for once `all` are counted, null past it.
    fn leftOf(w: *const Counted, all: Shared.Documents) ?u64 {
        return if (Shared.Documents.fromRaw(w.most).sub(all)) |left| left.raw() else |_| null;
    }

    fn walk(w: *Counted, run: *Run, _: u32, s: *const Reader.Segment, it: *Iter) Error!void {
        var n: u64 = 0;
        var doc: u32 = 0;
        // What a task has counted is told every so often, for no one to count
        // much further than was asked.
        var left = w.leftOf(w.shared.documents.load(.monotonic)) orelse return;
        while (n <= left) : (doc += 1) {
            doc = try it.seek(doc);
            if (doc == done) break;
            try run.collected();
            if (s.isDeleted(doc)) continue;
            n += 1;
            if (n < 4096) continue;
            const all = w.shared.counted(.fromRaw(n));
            n = 0;
            left = w.leftOf(all) orelse break;
        }
        // Past what was asked, no segment is left to walk.
        if (w.leftOf(w.shared.counted(.fromRaw(n))) == null) w.shared.taken.store(.fromRaw(w.shared.order.len), .monotonic);
    }
};

/// A conjunction's best hits in one segment, its blocks skipped by their
/// bounds (Lucene's block-max conjunction). A window runs from a document
/// to the least last document of the blocks holding it, one per child that
/// must match: inside it each such child's documents lie in that block, so
/// a document there scores at most the sum of the blocks' bounds. Once
/// a hit has a score to pass (`Best.threshold`), a window whose sum does not
/// is passed unscored; otherwise the conjunction walks it as it would.
fn conjunctionSegment(run: *Run, best: *Best, report: *Report, place: u32, s: *const Reader.Segment, a: *And) Error!void {
    const n = a.positive.len;
    var doc: u32 = 0;
    // The last document of the window bounds were last taken for.
    var window: ?u32 = null;
    while (doc < done) {
        if (best.threshold()) |t| if (window == null or doc > window.?) {
            var bound: f64 = 0;
            var last: u32 = done - 1;
            for (a.positive) |*c| {
                const b = try c.blockBound(doc);
                bound += b.bound;
                last = @min(last, b.last);
            }
            if (wand.sum(bound, n) <= @as(f64, t)) {
                report.skipped += 1;
                window = null;
                doc = last + 1;
                continue;
            }
            window = last;
        };
        const d = try a.seek(doc);
        if (d == done) return;
        // Past the window: take the bounds again where the children stand.
        if (window != null and d > window.?) {
            doc = d;
            continue;
        }
        try run.collected();
        if (!s.isDeleted(d)) {
            report.scored += 1;
            try best.add(.{ .segment = place, .doc = d, .score = try a.score() });
        }
        doc = d + 1;
    }
}

/// A disjunction's best hits in one segment by block-max WAND (Ding and
/// Suel). Its children are kept in order of the document each stands on.
/// Once a hit has a score to pass (`Best.threshold`), the pivot is the first child at which
/// the children's bounds anywhere, summed in that order, pass that
/// threshold: no document before it can. Then the bounds of the blocks
/// holding the pivot's document, of every child on it or before it,
/// summed: when they do not pass the threshold, no document up to the
/// first block's end (or the next child's document) can, and those
/// children move past it unscored. Otherwise the children before the pivot
/// move to its document, and once all stand on it, it is scored.
fn wandSegment(run: *Run, best: *Best, report: *Report, place: u32, s: *const Reader.Segment, children: []Iter) Error!void {
    const n = children.len;
    const order = try run.segment_arena.allocator().alloc(usize, n);
    for (order, children, 0..) |*o, *c, i| {
        o.* = i;
        _ = try c.seek(0);
    }
    while (true) {
        // By document: few children, nearly in order each time.
        std.sort.insertion(usize, order, children, struct {
            fn lessThan(its: []Iter, a: usize, b: usize) bool {
                return its[a].doc.? < its[b].doc.?;
            }
        }.lessThan);
        const threshold = best.threshold();
        var anywhere: f64 = 0;
        const pivot: usize = for (order, 0..) |c, i| {
            if (children[c].doc.? == done) return;
            anywhere += children[c].bound();
            if (threshold == null or wand.sum(anywhere, n) > @as(f64, threshold.?)) break i;
        } else return;
        const doc = children[order[pivot]].doc.?;
        // Every child standing on the pivot's document is with it.
        var end = pivot + 1;
        while (end < n and children[order[end]].doc.? == doc) end += 1;
        if (threshold) |t| {
            var bound: f64 = 0;
            var next: u64 = if (end < n) children[order[end]].doc.? else done;
            for (order[0..end]) |c| {
                const b = try children[c].blockBound(doc);
                bound += b.bound;
                next = @min(next, @as(u64, b.last) + 1);
            }
            if (wand.sum(bound, n) <= @as(f64, t)) {
                report.skipped += 1;
                const target: u32 = @intCast(@min(next, done));
                for (order[0..end]) |c| _ = try children[c].seek(target);
                continue;
            }
        }
        if (children[order[0]].doc.? != doc) {
            for (order[0..pivot]) |c| _ = try children[c].seek(doc);
            continue;
        }
        try run.collected();
        if (!s.isDeleted(doc)) {
            report.scored += 1;
            // The sum in the query's order, as the disjunction scores it.
            var score: f32 = 0;
            for (children) |*c| if (c.doc.? == doc) {
                score += try c.score();
            };
            try best.add(.{ .segment = place, .doc = doc, .score = score });
        }
        for (order[0..end]) |c| _ = try children[c].seek(doc + 1);
    }
}

/// How many live documents of `snapshot` match `root`.
pub fn count(gpa: Allocator, io: Io, snapshot: *const Reader, root: *const Node, limits: Limits) Error!u64 {
    return countUpTo(gpa, io, snapshot, root, limits, std.math.maxInt(u64), 1);
}

/// How many live documents of `snapshot` match `root`, counted until
/// they pass `most`: at most `most + 1`. Documents are matched, never
/// scored.
pub fn countUpTo(gpa: Allocator, io: Io, snapshot: *const Reader, root: *const Node, limits: Limits, most: u64, tasks: u32) Error!u64 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var run: Run = try .init(arena.allocator(), io, snapshot, root, limits);
    const all = try walkAll(Counted, arena.allocator(), gpa, &run, snapshot, tasks, most);
    defer finished(Counted, all);
    return @min(all[0].shared.documents.load(.monotonic).raw(), most +| 1);
}

/// Tells `visitor` of the live documents of `snapshot` that match `root`, in
/// order: `enter` with each segment's place, then `add` with each of its
/// documents. They are matched, never scored.
pub fn visit(gpa: Allocator, io: Io, snapshot: *const Reader, root: *const Node, limits: Limits, visitor: anytype) Error!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var run: Run = try .init(arena.allocator(), io, snapshot, root, limits);
    for (snapshot.segments, 0..) |*s, place| {
        try visitor.enter(@as(u32, @intCast(place)));
        var it = try run.compile(s);
        defer run.reset();
        var doc: u32 = 0;
        while (true) : (doc += 1) {
            doc = try it.seek(doc);
            if (doc == done) break;
            try run.collected();
            if (!s.isDeleted(doc)) try visitor.add(doc);
        }
    }
}

/// The live documents of `snapshot` that match `root`, a set for each of its
/// segments, in order; `deinitSets` frees them.
pub fn matching(gpa: Allocator, io: Io, snapshot: *const Reader, root: *const Node, limits: Limits) Error![]bitmap.Bitmap {
    const sets = try gpa.alloc(bitmap.Bitmap, snapshot.segments.len);
    var gathered: struct {
        gpa: Allocator,
        snapshot: *const Reader,
        sets: []bitmap.Bitmap,
        made: usize = 0,

        pub fn enter(g: *@This(), place: u32) Error!void {
            g.sets[place] = try .init(g.gpa, g.snapshot.segments[place].docs());
            g.made += 1;
        }

        pub fn add(g: *@This(), doc: u32) Error!void {
            g.sets[g.made - 1].add(doc);
        }
    } = .{ .gpa = gpa, .snapshot = snapshot, .sets = sets };
    errdefer {
        for (sets[0..gathered.made]) |*set| set.deinit(gpa);
        gpa.free(sets);
    }
    try visit(gpa, io, snapshot, root, limits, &gathered);
    return sets;
}

pub fn deinitSets(gpa: Allocator, sets: []bitmap.Bitmap) void {
    for (sets) |*set| set.deinit(gpa);
    gpa.free(sets);
}

/// Past every document of a segment.
const done = std.math.maxInt(u32);

/// The best hits a task holds.
const Best = struct {
    /// The caller's, for what `finish` gives.
    gpa: Allocator,
    held: best_of.Of(Hit, ranksBefore),
    after: ?Hit = null,
    shared: *Shared,
    /// The segment being walked.
    place: u32 = 0,

    /// The score a hit of the segment being walked must pass to be of use,
    /// once it must pass any.
    ///
    /// One that only ties the worst hit held ranks after it if it comes later
    /// in the snapshot, as every document of a later segment does and, where
    /// they are walked in order, of the same one. Of an earlier segment it
    /// ranks before. What another task holds may be of any segment, so a hit
    /// need only reach that: it must pass the score below it.
    fn threshold(b: *const Best) ?f32 {
        const items = b.held.heap.items;
        const own: ?f32 = if (items.len < b.held.top) null else if (items[0].segment <= b.place) items[0].score else below(items[0].score);
        const others = below(b.shared.reached() orelse return own);
        return if (own) |o| @max(o, others) else others;
    }

    /// The greatest score less than `score`.
    fn below(score: f32) f32 {
        return std.math.nextAfter(f32, score, -std.math.inf(f32));
    }

    fn add(b: *Best, hit: Hit) Allocator.Error!void {
        // A page goes on from the hit that ended the one before.
        if (b.after) |after| if (!after.before(hit)) return;
        if (!b.held.takes(hit)) return;
        try b.held.add(hit);
        const items = b.held.heap.items;
        if (items.len == b.held.top) b.shared.raise(items[0].score);
    }

    fn finish(b: *Best) Allocator.Error![]Hit {
        return b.gpa.dupe(Hit, b.held.finish());
    }
};

fn ranksBefore(_: void, a: Hit, b: Hit) bool {
    return a.before(b);
}

/// A query over a snapshot: its weights, from the snapshot's statistics,
/// and the iterators of the segment being walked.
pub const Run = struct {
    arena: Allocator,
    io: Io,
    schema: []const Schema.Field,
    limits: Limits,
    /// The longest term the index holds: a prefix walk's key buffer.
    term_bytes: u16,
    plan: Plan,
    /// The iterators of one segment, released when it is walked.
    segment_arena: std.heap.ArenaAllocator,
    /// Postings blocks entered, documents collected and steps taken through
    /// terms since the last cancel check of each.
    blocks: u32 = 0,
    documents: u32 = 0,
    steps: u32 = 0,
    /// The terms the last words of the query's phrases expanded to in the
    /// segment. Each is read by an iterator of its own, all held at once.
    tails: usize = 0,
    /// The steps fuzzy terms took through every segment's terms so far.
    fuzzy_steps: u32 = 0,
    /// The stores of the query's patterns, made as each is first walked.
    stores: std.array_hash_map.Auto(*const Compiled, *Stores) = .empty,
    /// Another task's word that this one has no more to do.
    going: ?*const aegis.Atomic(Shared.Going) = null,
    /// Whether it stopped at that word.
    stopped: bool = false,

    pub fn init(arena: Allocator, io: Io, snapshot: *const Reader, root: *const Node, limits: Limits) Error!Run {
        const stats: Stats = try .of(arena, snapshot);
        return .{
            .arena = arena,
            .io = io,
            .schema = snapshot.schema,
            .limits = limits,
            .term_bytes = snapshot.options.term_bytes,
            .plan = try planOf(arena, io, snapshot, &stats, root),
            .segment_arena = .init(arena),
        };
    }

    /// The same query for another task, on an arena of its own; `r` outlives
    /// it. It holds nothing `r` has made since `init`.
    fn fork(r: *const Run, arena: Allocator, going: ?*const aegis.Atomic(Shared.Going)) Run {
        return .{
            .arena = arena,
            .io = r.io,
            .schema = r.schema,
            .limits = r.limits,
            .term_bytes = r.term_bytes,
            .plan = r.plan,
            .segment_arena = .init(arena),
            .going = going,
        };
    }

    /// Whether the search goes on.
    fn check(r: *Run) Io.Cancelable!void {
        if (r.going) |g| if (g.load(.monotonic) == .halted) {
            r.stopped = true;
            return error.Canceled;
        };
        try r.io.checkCancel();
    }

    /// The stores `compiled` is walked and searched with here.
    fn storesOf(r: *Run, compiled: *const Compiled) Allocator.Error!*Stores {
        if (r.stores.get(compiled)) |stores| return stores;
        const stores = try r.arena.create(Stores);
        stores.* = .{ .steps = if (compiled.automaton) |a| try a.cache(r.arena) else null };
        try r.stores.put(r.arena, compiled, stores);
        return stores;
    }

    pub fn reset(r: *Run) void {
        _ = r.segment_arena.reset(.retain_capacity);
        r.tails = 0;
    }

    /// One more document collected.
    fn collected(r: *Run) Io.Cancelable!void {
        r.documents += 1;
        if (r.documents < 64 * block_len) return;
        r.documents = 0;
        try r.check();
    }

    /// One more step of a walk of a segment's terms.
    fn walked(r: *Run) Io.Cancelable!void {
        r.steps += 1;
        if (r.steps < 4096) return;
        r.steps = 0;
        try r.check();
    }

    /// `n` more postings blocks entered.
    fn entered(r: *Run, n: u32) Io.Cancelable!void {
        r.blocks += n;
        if (r.blocks < 64) return;
        r.blocks = 0;
        try r.check();
    }

    fn compile(r: *Run, s: *const Reader.Segment) Error!Iter {
        return compileNode(r, s.read(), &r.plan);
    }
};

/// The snapshot's documents, and each text field's total length, deleted
/// documents counted.
pub const Stats = struct {
    docs: u64,
    totals: []u64,

    pub fn of(arena: Allocator, snapshot: *const Reader) Allocator.Error!Stats {
        const totals = try arena.alloc(u64, snapshot.schema.len);
        @memset(totals, 0);
        var docs: u64 = 0;
        for (snapshot.segments) |*s| {
            docs += s.docs();
            for (snapshot.schema, totals, 0..) |f, *t, place| {
                if (f.kind == .text) t.* += s.read().total(@intCast(place));
            }
        }
        return .{ .docs = docs, .totals = totals };
    }

    /// What scores a term or phrase of `idf` in the field at `place`.
    fn weight(s: *const Stats, schema: []const Schema.Field, place: u32, term_idf: f32) bm25.Weight {
        const f = schema[place];
        return .{ .idf = term_idf, .params = f.bm25, .average = if (f.kind == .text) bm25.average(s.docs, s.totals[place]) else 1 };
    }

    /// The idf of `bytes` in the field at `place`.
    fn idf(s: *const Stats, io: Io, snapshot: *const Reader, place: u32, bytes: []const u8) Error!f32 {
        return bm25.idf(s.docs, try s.docFreq(io, snapshot, place, bytes));
    }

    /// The documents, deleted ones counted, that hold `bytes` in the field at
    /// `place`: read from each segment's dictionary and postings head.
    pub fn docFreq(s: *const Stats, io: Io, snapshot: *const Reader, place: u32, bytes: []const u8) Error!u64 {
        var df: u64 = 0;
        for (snapshot.segments) |*seg| {
            const t = try seg.read().term(io, place, bytes) orelse continue;
            df += t.postings.docFreq();
        }
        if (df > s.docs) return error.Corrupt;
        return df;
    }
};

/// The tree with each term's and phrase's weight in the snapshot.
pub const Plan = union(enum) {
    term: struct { term: Tree.Term, weight: bm25.Weight },
    /// Its last term, when a prefix, as `prefix` has it `cut`.
    phrase: struct { phrase: Tree.Phrase, weight: bm25.Weight, cut: bool },
    /// The terms that start with `term`, or `term` alone when it is a longer
    /// prefix `cut` to the longest term.
    prefix: struct { term: Tree.Term, cut: bool },
    fuzzy: struct { field: u32, word: fuzzy.Word },
    regex: struct { field: u32, compiled: *const Compiled },
    range: Tree.Range,
    /// Their terms as the index holds them.
    between: Tree.Between,
    one_of: Tree.OneOf,
    has: u32,
    all,
    none,
    @"and": []const Plan,
    @"or": []const Plan,
    at_least: struct { plans: []const Plan, n: u32 },
    best: struct { plans: []const Plan, tie: f32 },
    not: *const Plan,
    boost: struct { plan: *const Plan, by: f32 },
    adjust: struct { plan: *const Plan, by: Tree.Adjust },
};

/// `bytes` as the index holds them in the field at `place`: cut to its
/// longest term, as the field's terms were when they were indexed.
pub fn heldAs(snapshot: *const Reader, place: u32, bytes: []const u8) []const u8 {
    const most = snapshot.options.term_bytes;
    return if (snapshot.schema[place].kind == .text) words.cut(bytes, most) else bytes[0..@min(bytes.len, most)];
}

fn planOf(arena: Allocator, io: Io, snapshot: *const Reader, stats: *const Stats, node: *const Node) Error!Plan {
    const schema = snapshot.schema;
    return switch (node.*) {
        .term => |t| {
            const held: Tree.Term = .{ .field = t.field, .bytes = heldAs(snapshot, t.field, t.bytes) };
            return .{ .term = .{ .term = held, .weight = stats.weight(schema, t.field, try stats.idf(io, snapshot, t.field, held.bytes)) } };
        },
        .phrase => |p| {
            const terms = try arena.alloc([]const u8, p.terms.len);
            // The sum of its terms' idfs, in the phrase's order, but for a
            // prefix, which is no term.
            var sum: f32 = 0;
            for (terms, p.terms, 1..) |*h, t, n| {
                h.* = heldAs(snapshot, p.field, t);
                if (p.prefix and n == terms.len) break;
                sum += try stats.idf(io, snapshot, p.field, h.*);
            }
            var held = p;
            held.terms = terms;
            return .{ .phrase = .{ .phrase = held, .weight = stats.weight(schema, p.field, sum), .cut = terms[terms.len - 1].len < p.terms[p.terms.len - 1].len } };
        },
        .prefix => |t| {
            const held = heldAs(snapshot, t.field, t.bytes);
            return .{ .prefix = .{ .term = .{ .field = t.field, .bytes = held }, .cut = held.len < t.bytes.len } };
        },
        .fuzzy => |z| .{ .fuzzy = .{ .field = z.field, .word = try .of(arena, heldAs(snapshot, z.field, z.bytes), z.edits) } },
        .regex => |x| .{ .regex = .{ .field = x.field, .compiled = try Compiled.of(arena, x) } },
        .range => |r| .{ .range = r },
        .between => |t| .{ .between = .{
            .field = t.field,
            .min = if (t.min) |bytes| heldAs(snapshot, t.field, bytes) else null,
            .max = if (t.max) |bytes| heldAs(snapshot, t.field, bytes) else null,
        } },
        .one_of => |t| {
            const terms = try arena.alloc([]const u8, t.terms.len);
            for (terms, t.terms) |*h, bytes| h.* = heldAs(snapshot, t.field, bytes);
            return .{ .one_of = .{ .field = t.field, .terms = terms } };
        },
        .has => |place| if (schema[place].keepsPresence()) .{ .has = place } else .all,
        .all => .all,
        .none => .none,
        .@"and" => |children| .{ .@"and" = try plansOf(arena, io, snapshot, stats, children) },
        .@"or" => |children| .{ .@"or" = try plansOf(arena, io, snapshot, stats, children) },
        .at_least => |a| .{ .at_least = .{ .plans = try plansOf(arena, io, snapshot, stats, a.clauses), .n = a.n } },
        .best => |b| .{ .best = .{ .plans = try plansOf(arena, io, snapshot, stats, b.clauses), .tie = b.tie } },
        .not => |child| {
            const p = try arena.create(Plan);
            p.* = try planOf(arena, io, snapshot, stats, child);
            return .{ .not = p };
        },
        .boost => |b| {
            const p = try arena.create(Plan);
            p.* = try planOf(arena, io, snapshot, stats, b.node);
            return .{ .boost = .{ .plan = p, .by = b.by } };
        },
        .adjust => |x| {
            const p = try arena.create(Plan);
            p.* = try planOf(arena, io, snapshot, stats, x.node);
            return .{ .adjust = .{ .plan = p, .by = x } };
        },
    };
}

fn plansOf(arena: Allocator, io: Io, snapshot: *const Reader, stats: *const Stats, nodes: []const Node) Error![]const Plan {
    const plans = try arena.alloc(Plan, nodes.len);
    for (nodes, plans) |*n, *p| p.* = try planOf(arena, io, snapshot, stats, n);
    return plans;
}

/// A plan's iterator over one segment.
pub const Iter = struct {
    /// The document it stands on, `done` past the last, null before the
    /// first.
    doc: ?u32 = null,
    kind: Kind,

    const Kind = union(enum) {
        term: *Term,
        phrase: *Phrase,
        set: *Set,
        range: *Range,
        all: u32,
        none,
        @"and": *And,
        @"or": []Iter,
        at_least: *AtLeast,
        best: *Highest,
        not: *Not,
        boost: *Boost,
        adjust: *Adjust,
    };

    /// Its first document at or past `target`; where it stands when that
    /// is there already.
    pub fn seek(it: *Iter, target: u32) Error!u32 {
        if (it.doc) |d| if (d >= target) return d;
        const d: u32 = switch (it.kind) {
            .term => |t| try t.seek(target),
            .phrase => |p| try p.seek(target),
            .set => |s| s.seek(target),
            .range => |r| try r.seek(target),
            .all => |docs| if (target < docs) target else done,
            .none => done,
            .@"and" => |a| try a.seek(target),
            .@"or" => |children| try seekAny(children, target),
            .at_least => |a| try a.seek(target),
            .best => |b| try seekAny(b.children, target),
            .not => |n| try n.seek(target),
            .boost => |b| try b.child.seek(target),
            .adjust => |a| try a.child.seek(target),
        };
        it.doc = d;
        return d;
    }

    /// The score of the document it stands on.
    pub fn score(it: *const Iter) Error!f32 {
        return switch (it.kind) {
            .term => |t| t.score(),
            .phrase => |p| p.score(),
            .set, .range, .all, .not => 1,
            // Never stands on a document.
            .none => 0,
            .@"and" => |a| a.score(),
            .@"or" => |children| sumAt(children, it.doc),
            .at_least => |a| sumAt(a.children, it.doc),
            .best => |b| b.score(it.doc),
            .boost => |b| (try b.child.score()) * b.by,
            .adjust => |a| (try a.child.score()) * try a.factorOf(it.doc.?),
        };
    }

    /// The most it scores any document, raised past rounding (`wand.zig`).
    fn bound(it: *const Iter) f64 {
        return switch (it.kind) {
            .term => |t| wand.anywhere(t.weight),
            .phrase => |p| wand.anywhere(p.weight),
            // Exactly 1 in `f32`.
            .set, .range, .all, .not => 1,
            .none => 0,
            .@"and" => |a| if (a.positive.len == 0) 1 else boundOf(a.positive),
            .@"or" => |children| boundOf(children),
            .at_least => |a| boundOf(a.children),
            .best => |b| b.bound(),
            .boost => |b| wand.boost(b.child.bound(), b.by),
            .adjust => |a| wand.boost(a.child.bound(), a.most()),
        };
    }

    /// The most it scores a document from `target` to the returned `last`,
    /// raised past rounding: a term's from the impacts of its block holding
    /// `target`, any other's its bound anywhere.
    fn blockBound(it: *Iter, target: u32) Error!Block {
        return switch (it.kind) {
            .term => |t| t.blockBound(target),
            .boost => |b| {
                const c = try b.child.blockBound(target);
                return .{ .bound = wand.boost(c.bound, b.by), .last = c.last };
            },
            .adjust => |a| {
                const c = try a.child.blockBound(target);
                return .{ .bound = wand.boost(c.bound, a.most()), .last = c.last };
            },
            else => .{ .bound = it.bound(), .last = done - 1 },
        };
    }

    /// About how many documents it matches: what a conjunction leads by.
    fn cost(it: *const Iter) u64 {
        return switch (it.kind) {
            .term => |t| t.reader.docFreq(),
            .phrase => |p| p.leadCost(),
            .set => |s| s.count,
            .range => |r| r.segment.docs,
            .all => |docs| docs,
            .none => 0,
            .@"and" => |a| if (a.positive.len == 0) a.lead_all else a.positive[a.order[0]].cost(),
            .@"or" => |children| costOf(children),
            .at_least => |a| costOf(a.children),
            .best => |b| costOf(b.children),
            .not => |n| n.docs,
            .boost => |b| b.child.cost(),
            .adjust => |a| a.child.cost(),
        };
    }
};

/// A bound on the scores of the documents up to `last`.
const Block = struct {
    bound: f64,
    last: u32,
};

/// The first document at or past `target` that any of `children` matches.
fn seekAny(children: []Iter, target: u32) Error!u32 {
    var least: u32 = done;
    for (children) |*c| least = @min(least, try c.seek(target));
    return least;
}

/// The sum, in their order, of what those of `children` that stand on `doc`
/// score it.
fn sumAt(children: []const Iter, doc: ?u32) Error!f32 {
    var sum: f32 = 0;
    for (children) |*c| if (c.doc == doc) {
        sum += try c.score();
    };
    return sum;
}

/// The most documents any of `children` match.
fn costOf(children: []const Iter) u64 {
    var sum: u64 = 0;
    for (children) |*c| sum += c.cost();
    return sum;
}

/// The bound of a sum of `children`, in any order.
fn boundOf(children: []const Iter) f64 {
    var sum: f64 = 0;
    for (children) |*c| sum += c.bound();
    return wand.sum(sum, children.len);
}

/// A term's postings in a segment, and its positions when a phrase reads
/// them.
const Term = struct {
    run: *Run,
    segment: *const segment.read.Segment,
    place: u32,
    keyword: bool,
    weight: bm25.Weight,
    reader: postings.Reader,
    positions: ?positions.Reader,
    /// Blocks entered, as counted for the cancel check.
    counted: u32 = 0,
    /// The posting it stands on, null before the first.
    doc: ?u32 = null,
    freq: u32 = 0,
    /// The positions' chunk entered, and the place in it of the document
    /// whose positions are read next.
    chunk: ?u32 = null,
    next_place: u32 = 0,

    /// Its first posting's doc at or past `target`, or `done`: where it
    /// stands when that is there already, since the postings reader moves
    /// on from the posting it gave.
    fn seek(t: *Term, target: u32) Error!u32 {
        if (t.doc) |d| if (d >= target) return d;
        const p = try t.reader.advance(target);
        try t.run.entered(t.reader.entered - t.counted);
        t.counted = t.reader.entered;
        const posting = p orelse {
            t.doc = done;
            return done;
        };
        t.doc = posting.doc;
        t.freq = posting.freq;
        return posting.doc;
    }

    fn score(t: *const Term) f32 {
        return t.weight.score(@floatFromInt(t.freq), t.length());
    }

    /// The bound of its block holding the first doc at or past `target`,
    /// reached by skip entries alone; 0 when no doc is there.
    fn blockBound(t: *Term, target: u32) Error!Block {
        const found = try t.reader.shallow(target);
        try t.run.entered(t.reader.entered - t.counted);
        t.counted = t.reader.entered;
        if (!found) return .{ .bound = 0, .last = done - 1 };
        return .{ .bound = wand.block(t.weight, t.reader.impacts()), .last = t.reader.blockLast() };
    }

    pub fn length(t: *const Term) u32 {
        return if (t.keyword) 1 else t.segment.length(t.place, t.doc.?);
    }

    /// The positions of the document the term stands on, added to `out`.
    fn positionsOf(t: *Term, gpa: Allocator, out: *std.ArrayList(u32)) Error!void {
        const r = &t.positions.?;
        const freqs = t.reader.blockFreqs();
        const block = t.reader.block();
        if (t.chunk != block) {
            var tokens: u64 = 0;
            for (freqs) |f| tokens += f;
            try r.enter(block, tokens);
            t.chunk = block;
            t.next_place = 0;
        }
        const at = t.reader.place();
        while (t.next_place < at) : (t.next_place += 1) try r.document(freqs[t.next_place]);
        try r.document(freqs[at]);
        t.next_place = at + 1;
        while (try r.next()) |token| try out.append(gpa, token.position);
    }
};

/// A phrase: its terms in a segment, met by a conjunction, each document
/// then checked through their positions.
const Phrase = struct {
    gpa: Allocator,
    phrase: Tree.Phrase,
    weight: bm25.Weight,
    /// Its terms, but for a last one that is a prefix: that stands for any
    /// of `tail`.
    terms: []Term,
    tail: []Term,
    /// The terms by cost, cheapest first.
    order: []usize,
    lists: []std.ArrayList(u32),
    views: [][]const u32,
    cursors: []usize,
    freq: f32 = 0,

    fn leadCost(p: *const Phrase) u64 {
        return p.terms[p.order[0]].reader.docFreq();
    }

    fn seek(p: *Phrase, target: u32) Error!u32 {
        var doc = target;
        while (true) {
            doc = try p.meet(doc);
            if (doc == done) return done;
            for (p.terms, p.lists[0..p.terms.len]) |*t, *list| {
                list.clearRetainingCapacity();
                try t.positionsOf(p.gpa, list);
            }
            if (p.phrase.prefix) try p.tailOf(doc, &p.lists[p.terms.len]);
            for (p.lists, p.views) |list, *view| view.* = list.items;
            p.freq = phrase.frequency(p.views, p.phrase.positions, p.phrase.slop, p.cursors);
            if (p.freq > 0) return doc;
            doc += 1;
        }
    }

    /// The positions in `doc` of every term of the tail, rising, into `out`.
    fn tailOf(p: *Phrase, doc: u32, out: *std.ArrayList(u32)) Error!void {
        out.clearRetainingCapacity();
        for (p.tail) |*t| if (try t.seek(doc) == doc) try t.positionsOf(p.gpa, out);
        std.mem.sortUnstable(u32, out.items, {}, std.sort.asc(u32));
    }

    /// The first document at or past `target` holding every term.
    fn meet(p: *Phrase, target: u32) Error!u32 {
        const lead = &p.terms[p.order[0]];
        var doc = try lead.seek(target);
        again: while (doc != done) {
            for (p.order[1..]) |i| {
                const d = try p.terms[i].seek(doc);
                if (d != doc) {
                    doc = try lead.seek(d);
                    continue :again;
                }
            }
            return doc;
        }
        return done;
    }

    fn score(p: *const Phrase) f32 {
        return p.weight.score(p.freq, p.terms[0].length());
    }
};

/// Documents of a segment: those of a prefix's terms, or those that have a
/// value in a field.
const Set = struct {
    words: []u64,
    count: u64,

    fn seek(s: *const Set, target: u32) u32 {
        var word = target / 64;
        if (word >= s.words.len) return done;
        var bits = s.words[word] & (~@as(u64, 0) << @intCast(target % 64));
        while (bits == 0) {
            word += 1;
            if (word == s.words.len) return done;
            bits = s.words[word];
        }
        return @intCast(word * 64 + @ctz(bits));
    }
};

/// A range over a segment's column.
const Range = struct {
    segment: *const segment.read.Segment,
    range: Tree.Range,
    cursor: columns.ValuesCursor,

    fn seek(r: *Range, target: u32) Error!u32 {
        if (r.cursor.starts != null) return r.seekAny(target);
        var doc = target;
        while (doc < r.segment.docs) {
            const block = doc / block_len;
            if (r.passes(block)) {
                doc = std.math.mul(u32, block + 1, block_len) catch return done;
                continue;
            }
            // A document without a value has one in the column all the same.
            if (try r.holds(doc) and r.segment.has(r.range.field, doc)) return doc;
            doc += 1;
        }
        return done;
    }

    /// As `seek`, where a document has several values: one in the range is
    /// enough.
    fn seekAny(r: *Range, target: u32) Error!u32 {
        var doc = target;
        while (doc < r.segment.docs) : (doc += 1) {
            const span = try r.cursor.span(doc);
            var at = span.from;
            while (at < span.to) {
                const block = at / block_len;
                if (r.passes(block)) {
                    at = @min(span.to, (block * block_len) +| block_len);
                    continue;
                }
                if (try r.holds(at)) return doc;
                at += 1;
            }
        }
        return done;
    }

    /// Whether no value of the column's block `block` is in the range.
    fn passes(r: *const Range, block: usize) bool {
        const b = r.cursor.column.column.bounds(block);
        return b.max < r.range.min or b.min > r.range.max;
    }

    /// Whether value `at` of the column is in the range.
    fn holds(r: *Range, at: usize) Error!bool {
        const v = try r.cursor.column.get(at);
        return v >= r.range.min and v <= r.range.max;
    }
};

const And = struct {
    /// The children that match, in the query's order, and the order they
    /// are met in, cheapest first.
    positive: []Iter,
    order: []usize,
    negative: []Iter,
    /// With no child that matches, every document of the segment leads.
    lead_all: u32,

    fn seek(a: *And, target: u32) Error!u32 {
        var doc = target;
        again: while (true) {
            if (a.positive.len == 0) {
                if (doc >= a.lead_all) return done;
            } else {
                doc = try a.positive[a.order[0]].seek(doc);
                if (doc == done) return done;
                for (a.order[1..]) |i| {
                    const d = try a.positive[i].seek(doc);
                    if (d != doc) {
                        doc = d;
                        continue :again;
                    }
                }
            }
            for (a.negative) |*n| {
                if (try n.seek(doc) == doc) {
                    doc += 1;
                    continue :again;
                }
            }
            return doc;
        }
    }

    fn score(a: *const And) Error!f32 {
        if (a.positive.len == 0) return 1;
        var sum: f32 = 0;
        for (a.positive) |*c| sum += try c.score();
        return sum;
    }
};

/// The documents that `n` of the children match, or more.
const AtLeast = struct {
    children: []Iter,
    n: u32,
    /// Where the children stand, to be sorted.
    docs: []u32,

    fn seek(a: *AtLeast, target: u32) Error!u32 {
        if (a.n > a.children.len) return done;
        var doc = target;
        while (true) {
            for (a.children, a.docs) |*c, *d| d.* = try c.seek(doc);
            std.mem.sortUnstable(u32, a.docs, {}, std.sort.asc(u32));
            // Before the nth of them, fewer than n are left to match.
            const nth = a.docs[a.n - 1];
            if (nth == doc or nth == done) return nth;
            doc = nth;
        }
    }
};

/// The documents any child matches, each scored by the child that scores it
/// most, and `tie` times the others.
const Highest = struct {
    children: []Iter,
    tie: f32,

    fn score(h: *const Highest, doc: ?u32) Error!f32 {
        var most: f32 = 0;
        var rest: f32 = 0;
        for (h.children) |*c| if (c.doc == doc) {
            const v = try c.score();
            rest += @min(v, most);
            most = @max(v, most);
        };
        return if (h.tie == 0) most else most + h.tie * rest;
    }

    fn bound(h: *const Highest) f64 {
        var most: f64 = 0;
        var sum: f64 = 0;
        for (h.children) |*c| {
            const b = c.bound();
            sum += b;
            most = @max(most, b);
        }
        return wand.best(most, sum, h.tie, h.children.len);
    }
};

/// Every document of a segment its child does not match.
const Not = struct {
    child: Iter,
    docs: u32,

    fn seek(n: *Not, target: u32) Error!u32 {
        var doc = target;
        while (doc < n.docs) : (doc += 1) {
            if (try n.child.seek(doc) != doc) return doc;
        }
        return done;
    }
};

const Boost = struct {
    child: Iter,
    by: f32,
};

/// A clause whose score a field's value raises.
const Adjust = struct {
    child: Iter,
    segment: *const segment.read.Segment,
    by: Tree.Adjust,
    kind: Schema.ValueKind,
    cursor: columns.ValuesCursor,

    /// What the score of `doc` is multiplied by: of several values, by the
    /// one that raises it most; 1 with none.
    fn factorOf(a: *Adjust, doc: u32) Error!f32 {
        if (!a.segment.has(a.by.field, doc)) return 1;
        const span = try a.cursor.span(doc);
        var gain: f64 = 0;
        for (span.from..span.to) |at| gain = @max(gain, a.by.curve.gain(a.kind, try a.cursor.column.get(at)));
        return adjust.factor(a.by.weight, gain);
    }

    /// The most `factorOf` gives.
    fn most(a: *const Adjust) f32 {
        return adjust.factor(a.by.weight, 1);
    }
};

pub fn compileNode(r: *Run, seg: *const segment.read.Segment, plan: *const Plan) Error!Iter {
    const arena = r.segment_arena.allocator();
    return switch (plan.*) {
        .term => |t| {
            const term = try arena.create(Term);
            if (!try termOf(r, term, seg, t.term.field, t.term.bytes, t.weight, false)) return .{ .kind = .none };
            return .{ .kind = .{ .term = term } };
        },
        .phrase => |p| try phraseOf(r, seg, p.phrase, p.weight, p.cut),
        .prefix => |p| try prefixOf(r, seg, p.term, p.cut),
        .fuzzy => |z| try fuzzyOf(r, seg, z.field, z.word),
        .regex => |x| try regexOf(r, seg, x.field, x.compiled),
        .range => |range| try rangeOf(r, seg, range),
        .between => |t| try betweenOf(r, seg, t),
        .one_of => |t| try oneOf(r, seg, t),
        .has => |place| {
            const present = try bitmap.Bitmap.fromView(arena, seg.present[place].?);
            const set = try arena.create(Set);
            set.* = .{ .words = present.words, .count = present.count() };
            return .{ .kind = .{ .set = set } };
        },
        .all => .{ .kind = .{ .all = seg.docs } },
        .none => .{ .kind = .none },
        .@"and" => |children| {
            var negatives: usize = 0;
            for (children) |c| negatives += @intFromBool(c == .not);
            const a = try arena.create(And);
            a.* = .{
                .positive = try arena.alloc(Iter, children.len - negatives),
                .order = try arena.alloc(usize, children.len - negatives),
                .negative = try arena.alloc(Iter, negatives),
                .lead_all = seg.docs,
            };
            var p: usize = 0;
            var n: usize = 0;
            for (children) |*c| switch (c.*) {
                .not => |child| {
                    a.negative[n] = try compileNode(r, seg, child);
                    n += 1;
                },
                else => {
                    a.positive[p] = try compileNode(r, seg, c);
                    p += 1;
                },
            };
            // The cheapest first; equals by their place.
            const by_cost = try arena.alloc(sorting.Key, a.positive.len);
            for (by_cost, a.positive, 0..) |*k, *it, i| k.* = .{ it.cost(), i };
            sorting.rising(by_cost);
            for (a.order, by_cost) |*o, k| o.* = @intCast(k[1]);
            return .{ .kind = .{ .@"and" = a } };
        },
        .@"or" => |children| .{ .kind = .{ .@"or" = try compileAll(r, seg, children) } },
        .at_least => |a| {
            const it = try arena.create(AtLeast);
            it.* = .{ .children = try compileAll(r, seg, a.plans), .n = a.n, .docs = try arena.alloc(u32, a.plans.len) };
            return .{ .kind = .{ .at_least = it } };
        },
        .best => |b| {
            const it = try arena.create(Highest);
            it.* = .{ .children = try compileAll(r, seg, b.plans), .tie = b.tie };
            return .{ .kind = .{ .best = it } };
        },
        .not => |child| {
            const n = try arena.create(Not);
            n.* = .{ .child = try compileNode(r, seg, child), .docs = seg.docs };
            return .{ .kind = .{ .not = n } };
        },
        .boost => |b| {
            const it = try arena.create(Boost);
            it.* = .{ .child = try compileNode(r, seg, b.plan), .by = b.by };
            return .{ .kind = .{ .boost = it } };
        },
        .adjust => |x| {
            const it = try arena.create(Adjust);
            it.* = .{
                .child = try compileNode(r, seg, x.plan),
                .segment = seg,
                .by = x.by,
                .kind = r.schema[x.by.field].value,
                .cursor = .init(seg.valuesOf(x.by.field)),
            };
            return .{ .kind = .{ .adjust = it } };
        },
    };
}

fn compileAll(r: *Run, seg: *const segment.read.Segment, plans: []const Plan) Error![]Iter {
    const its = try r.segment_arena.allocator().alloc(Iter, plans.len);
    for (plans, its) |*p, *it| it.* = try compileNode(r, seg, p);
    return its;
}

/// The documents of `seg` that hold `p`, each scored by `weight`; its last
/// term, when a prefix, as `prefixOf` takes it `cut`.
fn phraseOf(r: *Run, seg: *const segment.read.Segment, p: Tree.Phrase, weight: bm25.Weight, cut: bool) Error!Iter {
    const arena = r.segment_arena.allocator();
    const terms = try arena.alloc(Term, p.terms.len - @intFromBool(p.prefix));
    for (p.terms[0..terms.len], terms) |bytes, *t| {
        if (!try termOf(r, t, seg, p.field, bytes, weight, true)) return .{ .kind = .none };
    }
    const addresses: []const segment.terms.Address = if (p.prefix) try prefixAddresses(r, seg, .{ .field = p.field, .bytes = p.terms[terms.len] }, cut) else &.{};
    if (p.prefix and addresses.len == 0) return .{ .kind = .none };
    r.tails += addresses.len;
    if (r.tails > r.limits.expansions) return error.TooManyTerms;
    const tail = try arena.alloc(Term, addresses.len);
    for (addresses, tail) |address, *t| t.* = termAt(r, seg, p.field, try seg.readerAt(r.io, p.field, address), weight, true);
    // The rarest term first; equals by their place.
    const by_freq = try arena.alloc(sorting.Key, terms.len);
    for (by_freq, terms, 0..) |*k, *t, i| k.* = .{ t.reader.docFreq(), i };
    sorting.rising(by_freq);
    const order = try arena.alloc(usize, terms.len);
    for (order, by_freq) |*o, k| o.* = @intCast(k[1]);
    const lists = try arena.alloc(std.ArrayList(u32), p.terms.len);
    @memset(lists, .empty);
    const ph = try arena.create(Phrase);
    ph.* = .{
        .gpa = arena,
        .phrase = p,
        .weight = weight,
        .terms = terms,
        .tail = tail,
        .order = order,
        .lists = lists,
        .views = try arena.alloc([]const u32, p.terms.len),
        .cursors = try arena.alloc(usize, p.terms.len),
    };
    return .{ .kind = .{ .phrase = ph } };
}

/// Fills `t` with the term `bytes` of the field at `place` in `seg`, with
/// its positions when `positioned`; false when the segment holds no such
/// term there.
fn termOf(r: *Run, t: *Term, seg: *const segment.read.Segment, place: u32, bytes: []const u8, weight: bm25.Weight, positioned: bool) Error!bool {
    const reader = try seg.term(r.io, place, bytes) orelse return false;
    t.* = termAt(r, seg, place, reader, weight, positioned);
    return true;
}

/// The term of the field at `place` in `seg` that `reader` reads.
fn termAt(r: *Run, seg: *const segment.read.Segment, place: u32, reader: segment.read.TermReader, weight: bm25.Weight, positioned: bool) Term {
    return .{
        .run = r,
        .segment = seg,
        .place = place,
        .keyword = r.schema[place].kind == .keyword,
        .weight = weight,
        .reader = reader.postings,
        .positions = if (positioned) reader.positions else null,
    };
}

/// The documents of every term `prefixAddresses` gives.
fn prefixOf(r: *Run, seg: *const segment.read.Segment, t: Tree.Term, cut: bool) Error!Iter {
    return setOf(r, seg, try prefixAddresses(r, seg, t, cut));
}

/// Every term of the field at `t.field` in `seg` that starts with
/// `t.bytes`, or is them when they are a `cut` prefix's: at most
/// `Limits.expansions` terms.
fn prefixAddresses(r: *Run, seg: *const segment.read.Segment, t: Tree.Term, cut: bool) Error![]const segment.terms.Address {
    const arena = r.segment_arena.allocator();
    const field = try seg.dictionary.field(t.field) orelse return &.{};
    const key = try arena.alloc(u8, r.term_bytes);
    const frames = try arena.alloc(fst.Fst.Frame, key.len + 1);
    // Counted first, so a prefix past the limit reads no postings.
    var addresses: std.ArrayList(segment.terms.Address) = .empty;
    var walk = try field.keys.walk(t.bytes, key, frames);
    while (walk.next() catch return error.Corrupt) |entry| {
        try r.walked();
        // A term comes before those it starts.
        if (cut and entry.key.len > t.bytes.len) break;
        if (addresses.items.len == r.limits.expansions) return error.TooManyTerms;
        try addresses.append(arena, try field.address(entry.value));
    }
    return addresses.items;
}

fn rangeOf(r: *Run, seg: *const segment.read.Segment, range: Tree.Range) Error!Iter {
    const it = try r.segment_arena.allocator().create(Range);
    it.* = .{ .segment = seg, .range = range, .cursor = .init(seg.valuesOf(range.field)) };
    return .{ .kind = .{ .range = it } };
}

/// The documents of the terms between `t`'s two: their places in the
/// segment's dictionary are side by side.
fn betweenOf(r: *Run, seg: *const segment.read.Segment, t: Tree.Between) Error!Iter {
    const field = try seg.dictionary.field(t.field) orelse return .{ .kind = .none };
    const from = if (t.min) |bytes| (try field.keys.rank(bytes)).before else 0;
    const end = if (t.max) |bytes| end: {
        const place = try field.keys.rank(bytes);
        break :end place.before +| @intFromBool(place.held);
    } else field.terms;
    if (from >= end) return .{ .kind = .none };
    if (r.schema[t.field].column) return rangeOf(r, seg, .{ .field = t.field, .min = from, .max = end - 1 });
    if (end - from > r.limits.expansions) return error.TooManyTerms;
    const addresses = try r.segment_arena.allocator().alloc(segment.terms.Address, @intCast(end - from));
    for (addresses, from..) |*address, place| address.* = try field.address(place);
    return setOf(r, seg, addresses);
}

/// The documents of any of `t`'s terms.
fn oneOf(r: *Run, seg: *const segment.read.Segment, t: Tree.OneOf) Error!Iter {
    const field = try seg.dictionary.field(t.field) orelse return .{ .kind = .none };
    var addresses: std.ArrayList(segment.terms.Address) = .empty;
    for (t.terms) |bytes| {
        try r.walked();
        if (try field.lookup(bytes)) |address| try addresses.append(r.segment_arena.allocator(), address);
    }
    return setOf(r, seg, addresses.items);
}

/// The documents of the terms at `addresses` in `seg`, as one set.
fn setOf(r: *Run, seg: *const segment.read.Segment, addresses: []const segment.terms.Address) Error!Iter {
    const arena = r.segment_arena.allocator();
    if (addresses.len == 0) return .{ .kind = .none };
    const set = try arena.create(Set);
    set.* = .{ .words = try arena.alloc(u64, (@as(usize, seg.docs) + 63) / 64), .count = 0 };
    @memset(set.words, 0);
    for (addresses) |address| {
        var p = try postings.Reader.init(seg.postings, r.io, address.postings, seg.docs);
        while (try p.next()) |posting| {
            const bit = @as(u64, 1) << @intCast(posting.doc % 64);
            const word = &set.words[posting.doc / 64];
            if (word.* & bit == 0) set.count += 1;
            word.* |= bit;
        }
        try r.entered(p.entered);
    }
    return .{ .kind = .{ .set = set } };
}

/// The documents of every term of the field at `field_place` in `seg` within
/// `word`'s edits, each scored by its nearest: a set for each distance, less
/// the documents of the nearer ones, so that a sum of them counts one.
fn fuzzyOf(r: *Run, seg: *const segment.read.Segment, field_place: u32, word: fuzzy.Word) Error!Iter {
    const arena = r.segment_arena.allocator();
    const field = try seg.dictionary.field(field_place) orelse return .{ .kind = .none };
    const key = try arena.alloc(u8, r.term_bytes);
    const frames = try arena.alloc(fst.Fst.Frame, key.len + 1);
    var near: Near = .{ .run = r, .word = word, .rows = try arena.alloc(fuzzy.Row, key.len + 1) };
    near.rows[0] = word.start();
    var found: [fuzzy.most_edits + 1]std.ArrayList(segment.terms.Address) = @splat(.empty);
    var terms: usize = 0;
    var walk = try field.keys.walk("", key, frames);
    while (walk.nextWith(&near) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        error.TooManyTerms => error.TooManyTerms,
        else => error.Corrupt,
    }) |entry| {
        const distance = word.distance(&near.rows[entry.key.len]) orelse continue;
        if (terms == r.limits.expansions) return error.TooManyTerms;
        terms += 1;
        try found[distance].append(arena, try field.address(entry.value));
    }
    var sets: std.ArrayList(Iter) = .empty;
    var nearer: std.ArrayList(*const Set) = .empty;
    for (&found, 0..) |*addresses, distance| {
        const it = try setOf(r, seg, addresses.items);
        const set = switch (it.kind) {
            .set => |set| set,
            else => continue,
        };
        for (nearer.items) |other| for (set.words, other.words) |*own, taken| {
            set.count -= @popCount(own.* & taken);
            own.* &= ~taken;
        };
        try nearer.append(arena, set);
        if (distance == 0) {
            try sets.append(arena, it);
            continue;
        }
        const boosted = try arena.create(Boost);
        boosted.* = .{ .child = it, .by = 1 / @as(f32, @floatFromInt(1 + distance)) };
        try sets.append(arena, .{ .kind = .{ .boost = boosted } });
    }
    return switch (sets.items.len) {
        0 => .{ .kind = .none },
        1 => sets.items[0],
        else => .{ .kind = .{ .@"or" = sets.items } },
    };
}

/// A walk of a segment's terms by a fuzzy term's rows.
const Near = struct {
    run: *Run,
    word: fuzzy.Word,
    /// The row after each byte of the path, the empty path's first.
    rows: []fuzzy.Row,

    pub const Error = error{TooManyTerms} || Io.Cancelable;

    /// Whether a term near enough may lie below `key`.
    pub fn descend(n: *Near, key: []const u8) Near.Error!bool {
        try n.run.walked();
        if (n.run.fuzzy_steps == n.run.limits.fuzzy_steps) return error.TooManyTerms;
        n.run.fuzzy_steps += 1;
        n.rows[key.len] = n.word.step(&n.rows[key.len - 1], key[key.len - 1]);
        return n.word.reaches(&n.rows[key.len]);
    }
};

/// A regex term query's pattern compiled once for a search, whatever tasks
/// run it, kept where it is while they do.
const Compiled = struct {
    regex: spectra.Regex,
    /// The stepping automaton: null where the pattern has none
    /// (no lazy DFA, or a Unicode word boundary), and the walks prune nothing.
    automaton: ?spectra.Automaton = null,

    fn of(arena: Allocator, r: Tree.Regex) Error!*const Compiled {
        const c = try arena.create(Compiled);
        c.* = .{ .regex = spectra.Regex.compile(arena, r.pattern, pattern.options(r.fold)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid, error.Unsupported, error.TooLarge => aegis.assert.never("the parser compiled the pattern"),
        } };
        c.automaton = c.regex.automaton();
        return c;
    }
};

/// What a task walks and searches a pattern with.
const Stores = struct {
    /// The stepping automaton's, where there is one.
    steps: ?spectra.Automaton.Cache,
    /// The whole-term searches', made the first time one is needed.
    search: ?spectra.Regex.Cache = null,
};

/// The documents of every term of the field at `field` in `seg` that the
/// pattern matches whole: at most `Limits.expansions` terms.
fn regexOf(r: *Run, seg: *const segment.read.Segment, field_place: u32, compiled: *const Compiled) Error!Iter {
    const arena = r.segment_arena.allocator();
    const field = try seg.dictionary.field(field_place) orelse return .{ .kind = .none };
    const key = try arena.alloc(u8, r.term_bytes);
    const frames = try arena.alloc(fst.Fst.Frame, key.len + 1);
    var matcher: Matcher = .{ .run = r, .compiled = compiled, .stores = try r.storesOf(compiled), .states = try arena.alloc(spectra.Automaton.State, key.len + 1) };
    matcher.begin();
    var addresses: std.ArrayList(segment.terms.Address) = .empty;
    var walk = try field.keys.walk("", key, frames);
    while (walk.nextWith(&matcher) catch |err| return if (err == error.Canceled) error.Canceled else error.Corrupt) |entry| {
        if (!try matcher.accepts(entry.key)) continue;
        if (addresses.items.len == r.limits.expansions) return error.TooManyTerms;
        try addresses.append(arena, try field.address(entry.value));
    }
    return setOf(r, seg, addresses.items);
}

/// A walk of a segment's terms by the stepping automaton: a branch whose
/// state is dead is passed over, and a term is taken where the state after
/// it, at the end, is a match. On `Stale` the path is walked again into the
/// same store, and on `GaveUp` (or re-walks past ten times the bytes the
/// walk stepped) the walk prunes nothing more and takes each term by a
/// whole-term search: Automaton.zig's recipe, so the terms are the ones an
/// unbounded store would give.
const Matcher = struct {
    run: *Run,
    compiled: *const Compiled,
    stores: *Stores,
    /// The state after each byte of the path, the start's first.
    states: []spectra.Automaton.State,
    pruning: bool = false,
    stepped: u64 = 0,
    rewalked: u64 = 0,

    pub const Error = Io.Cancelable;

    fn begin(m: *Matcher) void {
        const a = m.compiled.automaton orelse return;
        // A start state the store cannot give leaves pruning off: every
        // term is then taken by a whole-term search.
        m.pruning = if (a.start(&m.stores.steps.?, .{})) |state| p: {
            m.states[0] = state;
            break :p true;
        } else |err| switch (err) {
            error.GaveUp, error.Stale => false,
        };
    }

    /// Whether a term may lie below `key`, its last byte the one stepped.
    pub fn descend(m: *Matcher, key: []const u8) Io.Cancelable!bool {
        try m.run.walked();
        if (!m.pruning) return true;
        const a = m.compiled.automaton.?;
        const steps = &m.stores.steps.?;
        m.stepped += 1;
        const state = a.step(steps, m.states[key.len - 1], key[key.len - 1]) catch |err| switch (err) {
            error.GaveUp => return m.giveUp(),
            error.Stale => if (m.rewalk(key[0 .. key.len - 1])) (a.step(steps, m.states[key.len - 1], key[key.len - 1]) catch return m.giveUp()) else return m.giveUp(),
        };
        m.states[key.len] = state;
        return !spectra.Automaton.isDead(state);
    }

    /// Whether `key`, which the walk descended to, matches whole.
    fn accepts(m: *Matcher, key: []const u8) Allocator.Error!bool {
        if (m.pruning) {
            if (m.endState(key)) |end| return spectra.Automaton.isMatch(end);
            _ = m.giveUp();
        }
        const c = m.compiled;
        if (m.stores.search == null) m.stores.search = try c.regex.cache(m.run.arena);
        const found = c.regex.find(&m.stores.search.?, key, .{ .anchored = .both }) catch
            aegis.assert.never("only a lookaround bounds what a pattern searches, and Rust's syntax has none");
        return found != null;
    }

    /// The state after `key` at its end, re-walking it once where its
    /// states are stale; null where the store gives up.
    fn endState(m: *Matcher, key: []const u8) ?spectra.Automaton.State {
        const a = m.compiled.automaton.?;
        const steps = &m.stores.steps.?;
        return a.stepEnd(steps, m.states[key.len]) catch |err| switch (err) {
            error.GaveUp => null,
            error.Stale => if (m.rewalk(key)) a.stepEnd(steps, m.states[key.len]) catch null else null,
        };
    }

    /// The states of `path` again, from the start, into the store; false
    /// where a re-walk is stale too or the re-walks pass ten times the
    /// bytes the walk stepped.
    fn rewalk(m: *Matcher, path: []const u8) bool {
        const a = m.compiled.automaton.?;
        const steps = &m.stores.steps.?;
        m.states[0] = a.start(steps, .{}) catch return false;
        for (path, 1..) |byte, i| {
            m.rewalked += 1;
            if (m.rewalked > 10 * m.stepped) return false;
            m.states[i] = a.step(steps, m.states[i - 1], byte) catch return false;
        }
        return true;
    }

    /// No more pruning: every branch is walked, every term searched.
    fn giveUp(m: *Matcher) bool {
        m.pruning = false;
        return true;
    }
};
