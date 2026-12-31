//! The writer against a model of the documents it holds: any run of adds,
//! deletes, updates, refreshes, commits and reopens leaves the segments
//! holding exactly the model's live documents, a reopen exactly the last
//! commit's, and the directory no manifest past the retention nor a file
//! none of the kept manifests names; with ids of either kind. A commit that
//! runs out of memory keeps what was added for the next, and a document that
//! fills the segment being built is held once. No listing of the directory
//! is moved by another, and one that misses the last commit removes no file.
//! A commit or a merge canceled at any step is made again by the same writer.
//! A second writer is refused while the first holds the lock.
const std = @import("std");
const shakedown = @import("shakedown");
const Writer = @import("Writer.zig");
const Reader = @import("Reader.zig");
const snapshots = @import("reader_test.zig");
const Manifest = @import("Manifest.zig");
const Schema = @import("Schema.zig");
const segment = @import("segment.zig");
const Segments = @import("Segments.zig");
const IdKind = @import("ids.zig").Kind;
const IdKey = @import("ids.zig").Key;
const reference = @import("testing/reference.zig");
const query = @import("query.zig");

const testing = std.testing;
const expect = @import("shakedown").expect;
const gen = shakedown.gen;
const io = testing.io;

const schema = [_]Schema.Field{
    .{ .name = "body", .kind = .text, .positions = true },
    .{ .name = "serial", .kind = .keyword, .stored = true },
};

const words = [_][]const u8{ "alpha", "beta", "gamma delta", "parseSpan", "x" };

const Doc = snapshots.Doc;

/// The writer's segments hold exactly `model`, read through a snapshot of
/// them.
fn expectHolds(w: *Writer, model: []const Doc) !void {
    var r = try w.reader();
    defer r.deinit();
    try snapshots.expectHolds(&r, model);
}

/// A snapshot taken during the run, and what it held then.
const Taken = struct {
    reader: Reader,
    docs: []Doc,

    fn deinit(t: *Taken) void {
        t.reader.deinit();
        testing.allocator.free(t.docs);
    }
};

/// Every snapshot taken still holds what it held when it was taken.
fn expectUnchanged(taken: []const Taken) !void {
    for (taken) |*t| try snapshots.expectHolds(&t.reader, t.docs);
}

/// The directory holds at most `keep` manifests, and no segment file that
/// none of them names.
fn expectPruned(dir: std.Io.Dir, id_kind: IdKind, keep: u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var generations: std.ArrayList(u64) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (Manifest.generationOf(entry.name)) |g| try generations.append(a, g);
    }
    try testing.expect(generations.items.len <= keep);
    var numbers: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var deletions: std.AutoHashMapUnmanaged([2]u64, void) = .empty;
    for (generations.items) |g| {
        var name_buffer: [Manifest.name_bytes]u8 = undefined;
        const bytes = try dir.readFileAlloc(io, Manifest.name(&name_buffer, g), a, .unlimited);
        const m = try Manifest.parse(a, .init(bytes), .{ .generation = g, .id = id_kind, .fields = try Manifest.fieldsOf(a, &schema), .term_bytes = 255, .document_bytes = 16 * 1024 * 1024 });
        for (m.segments) |s| {
            try numbers.put(a, s.number, {});
            if (s.deletions) |d| try deletions.put(a, .{ s.number, d.generation }, {});
        }
    }
    it = dir.iterate();
    while (try it.next(io)) |entry| {
        const n = segment.files.parseName(entry.name) orelse continue;
        try testing.expect(numbers.contains(n.segment));
        if (n.kind == .deletions) try testing.expect(deletions.contains(.{ n.segment, n.generation }));
    }
}

const Op = enum { add, delete, delete_found, delete_all, update, refresh, commit, reopen, snapshot, open_reader, reopen_reader, merge, part_add, part_update, part_delete, take };

/// The most snapshots a run keeps open at once.
const max_taken = 4;

/// A part filled beside the writer: its documents, and the ids it deleted,
/// which are deleted of the writer's when it is taken and not before.
const Beside = struct {
    part: Segments,
    docs: std.ArrayList(Doc) = .empty,
    gone: [10]bool = @splat(false),

    fn deinit(b: *Beside) void {
        b.part.deinit();
        b.docs.deinit(testing.allocator);
    }

    fn taken(b: *Beside, w: *Writer, current: *std.ArrayList(Doc)) !void {
        try w.segments.take(io, &b.part);
        for (b.gone, 0..) |gone, i| if (gone) try deleteFrom(current, i);
        b.gone = @splat(false);
        try current.appendSlice(testing.allocator, b.docs.items);
        b.docs.clearRetainingCapacity();
    }
};

/// Adds a document that holds `word` and its serial, in the place of those
/// of its id where it `updates`, to `segments` and to `docs`.
fn putInto(segments: *Segments, docs: *std.ArrayList(Doc), key: IdKey, word: []const u8, doc: Doc, updates: bool) !void {
    if (updates) try deleteFrom(docs, doc.id);
    var serial_text: [10]u8 = undefined;
    const values = [_]segment.write.Value{
        .{ .text = word },
        .{ .keyword = try std.mem.print(&serial_text, "{d}", .{doc.serial}) },
    };
    const written: segment.write.Document = .{ .id = key, .values = &values };
    if (updates) try segments.update(io, written) else try segments.add(io, written);
    try docs.append(testing.allocator, doc);
}

fn againstModel(id_kind: IdKind, case: *shakedown.Case) anyerror!void {
    const s = case.source;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const keep = gen.intRange(s, u8, 1, 3);
    const options: Writer.Options = .{
        .id = id_kind,
        .keep_commits = keep,
        .buffer_bytes = gen.intRange(s, usize, 20, 400),
        .merge = .{ .max_merged_bytes = gen.intRange(s, u64, 2_000, 40_000), .segments_per_tier = 2, .max_merge_at_once = gen.intRange(s, u8, 2, 3), .floor_bytes = 1, .deletes_pct_allowed = 20 },
    };
    var w: Writer = try .open(gpa, io, tmp.dir, &schema, options);
    defer w.deinit(io);
    // The live documents now, and as of the last commit, if any.
    var current: std.ArrayList(Doc) = .empty;
    defer current.deinit(gpa);
    var committed: std.ArrayList(Doc) = .empty;
    defer committed.deinit(gpa);
    var any_commit = false;
    var beside: Beside = .{ .part = w.part() };
    defer beside.deinit();
    // Snapshots taken along the way, oldest first: none may change.
    var taken: std.ArrayList(Taken) = .empty;
    defer {
        for (taken.items) |*t| t.deinit();
        taken.deinit(gpa);
    }
    var serial: u32 = 0;
    for (0..gen.intRange(s, usize, 1, 60)) |_| {
        const id = gen.intRange(s, u64, 0, 9);
        // A text id's bytes are the caller's, and gone after the call that
        // takes them: what the writer keeps is its own.
        var id_buffer: [reference.id_bytes]u8 = undefined;
        defer @memset(&id_buffer, 0xaa);
        const key = reference.idOf(&id_buffer, id_kind, id);
        switch (gen.enumValue(s, Op)) {
            .add, .update, .part_add, .part_update => |op| {
                const parted = op == .part_add or op == .part_update;
                const updates = op == .update or op == .part_update;
                if (updates and parted) beside.gone[@intCast(id)] = true;
                const word = words[gen.intRange(s, usize, 0, words.len - 1)];
                const doc: Doc = .{ .id = id, .serial = serial };
                try putInto(if (parted) &beside.part else &w.segments, if (parted) &beside.docs else &current, key, word, doc, updates);
                serial += 1;
            },
            .delete => {
                try w.delete(key);
                try deleteFrom(&current, id);
            },
            .part_delete => {
                try beside.part.delete(key);
                try deleteFrom(&beside.docs, id);
                beside.gone[@intCast(id)] = true;
            },
            .take => {
                try beside.taken(&w, &current);
                try w.refresh(io);
                try expectHolds(&w, current.items);
                try expectUnchanged(taken.items);
            },
            // One document by what it holds, whatever others share its id.
            .delete_found => {
                if (current.items.len == 0) continue;
                const place = gen.intRange(s, usize, 0, current.items.len - 1);
                try deleteFound(&w, current.orderedRemove(place).serial);
                try expectHolds(&w, current.items);
            },
            .delete_all => {
                if (gen.intRange(s, u8, 0, 3) != 0) continue;
                try w.deleteAll();
                current.clearRetainingCapacity();
                try expectHolds(&w, &.{});
            },
            .refresh => {
                try w.refresh(io);
                try expectHolds(&w, current.items);
            },
            .commit => {
                _ = try w.commit(io);
                committed.clearRetainingCapacity();
                try committed.appendSlice(gpa, current.items);
                any_commit = true;
                try expectHolds(&w, current.items);
                try expectPruned(tmp.dir, id_kind, keep);
                try expectUnchanged(taken.items);
            },
            .reopen => {
                w.deinit(io);
                w = try .open(gpa, io, tmp.dir, &schema, options);
                current.clearRetainingCapacity();
                try current.appendSlice(gpa, committed.items);
                try expectHolds(&w, committed.items);
                try expectUnchanged(taken.items);
            },
            .snapshot => {
                try w.refresh(io);
                try take(&taken, try w.reader(), current.items);
            },
            .merge => {
                // A merge commits the last commit's documents again, in
                // fewer segments; what is not committed stays.
                _ = try w.mergeStep(io, null);
                try w.refresh(io);
                try expectHolds(&w, current.items);
                try expectPruned(tmp.dir, id_kind, keep);
                try expectUnchanged(taken.items);
            },
            .open_reader, .reopen_reader => |op| {
                if (!any_commit) {
                    try expect.failure(error.NotFound, Reader.open(gpa, io, tmp.dir, &schema, .{ .id = id_kind }));
                    continue;
                }
                const last = if (op == .reopen_reader and taken.items.len > 0) &taken.items[taken.items.len - 1].reader else null;
                try take(&taken, if (last) |r| try r.reopen(io) else try .open(gpa, io, tmp.dir, &schema, .{ .id = id_kind }), committed.items);
            },
        }
    }
    try expectUnchanged(taken.items);
}

/// Deletes the document of that serial, which is there once.
fn deleteFound(w: *Writer, serial: u32) !void {
    try expect.equal(@as(u64, 1), try deleteSerial(w, serial));
    try expect.equal(@as(u64, 0), try deleteSerial(w, serial));
}

/// Deletes the document whose `serial` is the one given, found by a query.
fn deleteSerial(w: *Writer, serial: u32) !u64 {
    const gpa = testing.allocator;
    var text: [10]u8 = undefined;
    try w.refresh(io);
    var r = try w.reader();
    defer r.deinit();
    const root: query.Tree.Node = .{ .term = .{ .field = 1, .bytes = try std.mem.print(&text, "{d}", .{serial}) } };
    const found = try query.exec.matching(gpa, io, &r, &root, .{});
    defer query.exec.deinitSets(gpa, found);
    return w.deleteEach(found);
}

/// Keeps `r`, which holds `docs`, closing the oldest snapshot past
/// `max_taken`.
fn take(taken: *std.ArrayList(Taken), r: Reader, docs: []const Doc) !void {
    const gpa = testing.allocator;
    var t: Taken = .{ .reader = r, .docs = try gpa.dupe(Doc, docs) };
    errdefer t.deinit();
    try snapshots.expectHolds(&t.reader, t.docs);
    if (taken.items.len == max_taken) {
        var oldest = taken.orderedRemove(0);
        oldest.deinit();
    }
    try taken.append(gpa, t);
}

fn deleteFrom(docs: *std.ArrayList(Doc), id: u64) !void {
    var kept: usize = 0;
    for (docs.items) |d| {
        if (d.id == id) continue;
        docs.items[kept] = d;
        kept += 1;
    }
    docs.shrinkRetainingCapacity(kept);
}

test "a writer's segments hold its model's documents through adds, deletes, updates, refreshes, commits, reopens and parts taken" {
    for (std.enums.values(IdKind)) |id_kind| {
        try shakedown.check(testing.allocator, id_kind, againstModel, .{ .seed = 0x77726974, .cases = 150 });
    }
}

test "the bytes of the text ids added count toward the buffer, and a delete keeps nothing" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var w: Writer = try .open(testing.allocator, io, tmp.dir, &schema, .{ .id = .text, .buffer_bytes = 100 });
    defer w.deinit(io);
    const values = [_]segment.write.Value{ .{ .text = "" }, .{ .keyword = "" } };
    const path: [40]u8 = @splat('a');
    // 40 bytes of an id added twice, and a third 40 pass 100.
    for (0..2) |_| try w.add(io, .{ .id = .{ .text = &path }, .values = &values });
    try w.delete(.{ .text = &path });
    try expect.equal(@as(usize, 0), w.segments.live.items.len);
    try w.add(io, .{ .id = .{ .text = &path }, .values = &values });
    try expect.equal(@as(usize, 1), w.segments.live.items.len);
    try expect.equal(@as(u32, 2), w.segments.live.items[0].deleted_count);
}

test "deletes of ids the segment being built does not hold take no memory" {
    for (std.enums.values(IdKind)) |id_kind| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var counted: shakedown.alloc.Counting = .init(testing.allocator);
        var w: Writer = try .open(counted.allocator(), io, tmp.dir, &schema, .{ .id = id_kind, .durability = .none });
        defer w.deinit(io);
        try put(&w, id_kind, .{ .id = 1, .serial = 0 }, false);
        const held = counted.live_bytes;
        for (2..2000) |id| {
            var id_buffer: [reference.id_bytes]u8 = undefined;
            try w.delete(reference.idOf(&id_buffer, id_kind, id));
        }
        try expect.equal(held, counted.live_bytes);
        try w.refresh(io);
        try expectHolds(&w, &.{.{ .id = 1, .serial = 0 }});
    }
}

test "an id updated again and again is deleted in steps as many as its documents, and its dead ones are not walked again" {
    const updates = 500;
    for (std.enums.values(IdKind)) |id_kind| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var w: Writer = try .open(testing.allocator, io, tmp.dir, &schema, .{ .id = id_kind, .durability = .none });
        defer w.deinit(io);
        for (0..updates) |n| try put(&w, id_kind, .{ .id = 7, .serial = @intCast(n) }, true);
        _ = try w.commit(io);
        try expect.equal(@as(u64, updates), w.segments.walked);
        try expectHolds(&w, &.{.{ .id = 7, .serial = updates - 1 }});
        // Its live document and the first dead one, whatever lies below.
        w.segments.walked = 0;
        try put(&w, id_kind, .{ .id = 7, .serial = updates }, true);
        try expect.equal(@as(u64, 2), w.segments.walked);
        // And now the first dead one alone.
        w.segments.walked = 0;
        try put(&w, id_kind, .{ .id = 7, .serial = updates + 1 }, true);
        try expect.equal(@as(u64, 1), w.segments.walked);
        _ = try w.commit(io);
        try expectHolds(&w, &.{.{ .id = 7, .serial = updates + 1 }});
    }
}

test "a document deleted by what it holds leaves one added before it with its id, which a delete by the id takes" {
    for ([_]bool{ false, true }) |reopened| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var w: Writer = try .open(testing.allocator, io, tmp.dir, &schema, .{ .durability = .none });
        defer w.deinit(io);
        for (0..3) |n| try put(&w, .integer, .{ .id = 7, .serial = @intCast(n) }, false);
        try expect.equal(@as(u64, 1), try deleteSerial(&w, 2));
        try expectHolds(&w, &.{ .{ .id = 7, .serial = 0 }, .{ .id = 7, .serial = 1 } });
        _ = try w.commit(io);
        if (reopened) {
            w.deinit(io);
            w = try .open(testing.allocator, io, tmp.dir, &schema, .{ .durability = .none });
        }
        try w.delete(.{ .integer = 7 });
        try expectHolds(&w, &.{});
    }
}

/// Adds, or with `update` updates, the document `d` of an index whose ids
/// are `id_kind`.
fn put(w: *Writer, id_kind: IdKind, d: Doc, update: bool) !void {
    var id_buffer: [reference.id_bytes]u8 = undefined;
    var serial_text: [10]u8 = undefined;
    const values = [_]segment.write.Value{ .{ .text = "alpha beta" }, .{ .keyword = try std.mem.print(&serial_text, "{d}", .{d.serial}) } };
    const doc: segment.write.Document = .{ .id = reference.idOf(&id_buffer, id_kind, d.id), .values = &values };
    if (update) try w.update(io, doc) else try w.add(io, doc);
}

test "documents of no value, or of empty ones, fill a segment too" {
    const sparse = [_]Schema.Field{
        .{ .name = "grade", .kind = .numeric, .value = .unsigned, .arity = .optional },
        .{ .name = "labels", .kind = .keyword, .arity = .many },
    };
    const empty: segment.write.Value = .{ .keyword = "" };
    for ([_]segment.write.Value{ .{ .many = &.{} }, .{ .many = &.{ empty, empty } } }) |labels| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var w: Writer = try .open(testing.allocator, io, tmp.dir, &sparse, .{ .durability = .none, .buffer_bytes = 64 });
        defer w.deinit(io);
        for (0..8) |n| try w.add(io, .{ .id = .{ .integer = n }, .values = &.{ .none, labels } });
        try testing.expect(w.segments.live.items.len > 0);
    }
}

/// Every growth is an allocation of its own, so `fail_index` reaches each.
const every_growth: testing.FailingAllocator.Config = .{ .resize_fail_index = 0 };

test "a commit that runs out of memory keeps what was added and deleted for the next one" {
    for (std.enums.values(IdKind)) |id_kind| {
        var n: usize = 0;
        while (true) : (n += 1) {
            var tmp = testing.tmpDir(.{ .iterate = true });
            defer tmp.cleanup();
            var failing: testing.FailingAllocator = .init(testing.allocator, every_growth);
            var w: Writer = try .open(failing.allocator(), io, tmp.dir, &schema, .{ .id = id_kind, .durability = .none });
            defer w.deinit(io);
            try put(&w, id_kind, .{ .id = 1, .serial = 0 }, false);
            _ = try w.commit(io);
            try put(&w, id_kind, .{ .id = 1, .serial = 1 }, true);
            try put(&w, id_kind, .{ .id = 2, .serial = 2 }, false);
            try put(&w, id_kind, .{ .id = 2, .serial = 3 }, true);
            try w.setNote("read to 3");
            failing.fail_index = failing.alloc_index + n;
            if (w.commit(io)) |_| {} else |err| try expect.equal(error.OutOfMemory, err);
            failing.fail_index = std.math.maxInt(usize);
            _ = try w.commit(io);
            const want = [_]Doc{ .{ .id = 1, .serial = 1 }, .{ .id = 2, .serial = 3 } };
            try expectHolds(&w, &want);
            var r = try Reader.open(testing.allocator, io, tmp.dir, &schema, .{ .id = id_kind });
            defer r.deinit();
            try testing.expectEqualStrings("read to 3", r.note);
            try snapshots.expectHolds(&r, &want);
            if (!failing.has_induced_failure) break;
        }
        // Each allocation of the commit was refused once.
        try testing.expect(n > 10);
    }
}

test "a commit or a merge canceled at any step leaves the same writer to commit all it holds" {
    const options: Writer.Options = .{ .keep_commits = 1, .merge = .{ .segments_per_tier = 2, .max_merge_at_once = 2 } };
    for ([_]bool{ false, true }) |merges| {
        var n: u32 = 1;
        while (true) : (n += 1) {
            var tmp = testing.tmpDir(.{ .iterate = true });
            defer tmp.cleanup();
            const fio = try shakedown.FaultIo.init(testing.allocator, io, .{});
            defer fio.deinit();
            const faulted = fio.io();
            var w: Writer = try .open(testing.allocator, faulted, tmp.dir, &schema, options);
            defer w.deinit(faulted);
            // Four segments: one is deleted below, and three are one more
            // than the policy allows.
            for ([_]Doc{ .{ .id = 1, .serial = 0 }, .{ .id = 2, .serial = 1 }, .{ .id = 3, .serial = 2 }, .{ .id = 4, .serial = 3 } }) |d| {
                try put(&w, .integer, d, false);
                _ = try w.commit(faulted);
            }
            // A new segment and a changed one, which the commit publishes
            // and the merge leaves for the next.
            try put(&w, .integer, .{ .id = 5, .serial = 4 }, false);
            try w.delete(.{ .integer = 1 });
            // airlock asks for a cancel before each of its calls.
            try fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .checkCancel, .n = n } }, .fault = .cancel }});
            const failed = if (step(&w, faulted, merges)) |_| false else |_| true;
            const fired = fio.fired().len > 0;
            try fio.setPlan(&.{});
            const generation = w.generation;
            // One that came once the step was made is the task's still.
            faulted.checkCancel() catch |err| try expect.equal(error.Canceled, err);
            // What is added and deleted since goes with the next commit too.
            try w.refresh(faulted);
            try put(&w, .integer, .{ .id = 6, .serial = 5 }, false);
            try w.delete(.{ .integer = 2 });
            const want = [_]Doc{ .{ .id = 3, .serial = 2 }, .{ .id = 4, .serial = 3 }, .{ .id = 5, .serial = 4 }, .{ .id = 6, .serial = 5 } };
            _ = try w.commit(faulted);
            try expectHolds(&w, &want);
            try expectCommitted(tmp.dir, &want);
            try expectPruned(tmp.dir, .integer, 1);
            try step(&w, faulted, true);
            try expectHolds(&w, &want);
            try expectCommitted(tmp.dir, &want);
            if (!fired) {
                // Every cancel was tried: this one was committed, or merged.
                try testing.expect(!failed);
                try expect.equal(@as(u64, 5), generation);
                break;
            }
        }
        try testing.expect(n > 5);
    }
}

test "a cancel that comes once a commit or a merge is made is returned at the task's next cancelation point" {
    const Late = struct { call: shakedown.IoCall, merges: bool };
    // A new segment read back from its file, and the directory listed.
    for ([_]Late{
        .{ .call = .dirOpenFile, .merges = false },
        .{ .call = .dirRead, .merges = false },
        .{ .call = .dirOpenFile, .merges = true },
        .{ .call = .dirRead, .merges = true },
    }) |late| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const fio = try shakedown.FaultIo.init(testing.allocator, io, .{});
        defer fio.deinit();
        const faulted = fio.io();
        var w: Writer = try .open(testing.allocator, faulted, tmp.dir, &schema, .{ .durability = .none, .merge = .{ .segments_per_tier = 2, .max_merge_at_once = 2 } });
        defer w.deinit(faulted);
        const docs = [_]Doc{ .{ .id = 1, .serial = 0 }, .{ .id = 2, .serial = 1 }, .{ .id = 3, .serial = 2 }, .{ .id = 4, .serial = 3 } };
        for (docs[0..3]) |d| {
            try put(&w, .integer, d, false);
            _ = try w.commit(faulted);
        }
        if (!late.merges) try put(&w, .integer, docs[3], false);
        try fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = late.call, .n = 1 } }, .fault = .cancel }});
        try step(&w, faulted, late.merges);
        try expect.equal(@as(u64, 4), w.generation);
        try expect.equal(@as(usize, 1), fio.fired().len);
        try expect.failure(error.Canceled, faulted.checkCancel());
        try fio.setPlan(&.{});
        if (late.merges) try put(&w, .integer, docs[3], false);
        _ = try w.commit(faulted);
        try expectCommitted(tmp.dir, &docs);
    }
}

/// A merge step of `w`, or a commit.
fn step(w: *Writer, step_io: std.Io, merges: bool) !void {
    if (merges) {
        _ = try w.mergeStep(step_io, null);
    } else {
        _ = try w.commit(step_io);
    }
}

test "a segment file no commit names, left by a writer that died, is written over" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var name_buffer: [segment.files.max_name_bytes]u8 = undefined;
    try tmp.dir.writeFile(io, .{ .sub_path = segment.files.name(&name_buffer, 0, .segment, 0), .data = "cut short" });
    var w: Writer = try .open(testing.allocator, io, tmp.dir, &schema, .{ .durability = .none });
    defer w.deinit(io);
    const doc: Doc = .{ .id = 1, .serial = 0 };
    try put(&w, .integer, doc, false);
    _ = try w.commit(io);
    try expectCommitted(tmp.dir, &.{doc});
}

/// `testing.io`, but for listings that end before they read a name: what a
/// listing through a handle gives when another through it has read on to the
/// directory's end.
const Listings = struct {
    /// The handle whose listings end, or null for every handle.
    var through: ?std.Io.Dir.Handle = null;
    /// How many more listings end.
    var ending: u32 = 0;

    var vtable: std.Io.VTable = undefined;

    fn start() std.Io {
        vtable = testing.io.vtable.*;
        vtable.dirRead = read;
        return .{ .userdata = testing.io.userdata, .vtable = &vtable };
    }

    fn read(userdata: ?*anyopaque, r: *std.Io.Dir.Reader, out: []std.Io.Dir.Entry) std.Io.Dir.Reader.Error!usize {
        if (ending > 0 and r.state == .reset and (through == null or through.? == r.dir.handle)) {
            ending -= 1;
            r.state = .finished;
            return 0;
        }
        return testing.io.vtable.dirRead(userdata, r, out);
    }
};

test "a listing another moves through the caller's handle hides no commit from a writer or a reader" {
    const listed = Listings.start();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var w: Writer = try .open(testing.allocator, listed, tmp.dir, &schema, .{ .durability = .none, .keep_commits = 1 });
    defer w.deinit(listed);
    const docs = [_]Doc{ .{ .id = 1, .serial = 0 }, .{ .id = 2, .serial = 1 }, .{ .id = 3, .serial = 2 } };
    Listings.through = tmp.dir.handle;
    defer Listings.ending = 0;
    for (docs, 1..) |d, n| {
        try put(&w, .integer, d, false);
        Listings.ending = 1;
        _ = try w.commit(listed);
        Listings.ending = 1;
        var r = try Reader.open(testing.allocator, listed, tmp.dir, &schema, .{});
        defer r.deinit();
        try snapshots.expectHolds(&r, docs[0..n]);
        Listings.ending = 0;
        try expectPruned(tmp.dir, .integer, 1);
    }
    try expect.equal(@as(u32, 0), w.prunes_failed);
}

test "a listing without the last commit removes nothing" {
    const listed = Listings.start();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var w: Writer = try .open(testing.allocator, listed, tmp.dir, &schema, .{ .durability = .none, .keep_commits = 1 });
    defer w.deinit(listed);
    const docs = [_]Doc{ .{ .id = 1, .serial = 0 }, .{ .id = 2, .serial = 1 } };
    Listings.through = null;
    defer Listings.ending = 0;
    try put(&w, .integer, docs[0], false);
    Listings.ending = 1;
    _ = try w.commit(listed);
    try expect.equal(@as(u32, 1), w.prunes_failed);
    try expectCommitted(tmp.dir, docs[0..1]);
    // The next commit's removes what is left.
    try put(&w, .integer, docs[1], false);
    _ = try w.commit(listed);
    try expect.equal(@as(u32, 1), w.prunes_failed);
    try expectCommitted(tmp.dir, &docs);
    try expectPruned(tmp.dir, .integer, 1);
}

/// The newest commit in `dir`, of integer ids, holds exactly `want`.
fn expectCommitted(dir: std.Io.Dir, want: []const Doc) !void {
    var r = try Reader.open(testing.allocator, io, dir, &schema, .{});
    defer r.deinit();
    try snapshots.expectHolds(&r, want);
}

test "a document that fills the segment being built is held once, whether the segment can be closed or not" {
    var n: usize = 0;
    while (true) : (n += 1) {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var failing: testing.FailingAllocator = .init(testing.allocator, every_growth);
        // Every document fills it.
        var w: Writer = try .open(failing.allocator(), io, tmp.dir, &schema, .{ .durability = .none, .buffer_bytes = 1 });
        defer w.deinit(io);
        const first: Doc = .{ .id = 1, .serial = 0 };
        const second: Doc = .{ .id = 2, .serial = 1 };
        try put(&w, .integer, first, false);
        try expect.equal(@as(usize, 1), w.segments.live.items.len);
        failing.fail_index = failing.alloc_index + n;
        // Added again only where the add says it was not.
        const added = put(&w, .integer, second, false);
        failing.fail_index = std.math.maxInt(usize);
        added catch |err| {
            try expect.equal(error.OutOfMemory, err);
            try put(&w, .integer, second, false);
        };
        try w.refresh(io);
        try expectHolds(&w, &.{ first, second });
        if (!failing.has_induced_failure) break;
    }
    try testing.expect(n > 10);
}

test "a second writer of a directory is refused while the first holds its lock" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var w: Writer = try .open(testing.allocator, io, tmp.dir, &schema, .{});
    try expect.failure(error.Locked, Writer.open(testing.allocator, io, tmp.dir, &schema, .{}));
    w.deinit(io);
    var again: Writer = try .open(testing.allocator, io, tmp.dir, &schema, .{});
    again.deinit(io);
}

test "an index opened with another schema is refused" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var w: Writer = try .open(testing.allocator, io, tmp.dir, &schema, .{});
    _ = try w.commit(io);
    w.deinit(io);
    var mismatch: Manifest.Mismatch = .{};
    try expect.failure(error.SchemaMismatch, Writer.open(testing.allocator, io, tmp.dir, schema[0..1], .{ .mismatch = &mismatch }));
    // The first field that differs: one the index recorded and was not asked for.
    const f = mismatch.what.field;
    try expect.equal(@as(usize, 1), f.place);
    try testing.expectEqualStrings("serial", f.recorded.?.name);
    try expect.equal(null, f.asked);
}

test "a field's scoring parameters are not recorded: an index opens with any" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var w: Writer = try .open(testing.allocator, io, tmp.dir, &schema, .{});
    _ = try w.commit(io);
    w.deinit(io);
    var other = schema;
    other[0].bm25 = .{ .k1 = 0.9, .b = 0.4 };
    var again: Writer = try .open(testing.allocator, io, tmp.dir, &other, .{});
    again.deinit(io);
    var r = try Reader.open(testing.allocator, io, tmp.dir, &other, .{});
    r.deinit();
}

fn document(values: *[2]segment.write.Value, id: u64, serial: []const u8) segment.write.Document {
    values.* = .{ .{ .text = "alpha beta" }, .{ .keyword = serial } };
    return .{ .id = .{ .integer = id }, .values = values };
}

test "a take that runs out of memory takes nothing and deletes nothing, and the next one takes all" {
    var nth: usize = 0;
    var failed: usize = 0;
    while (true) : (nth += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{});
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var w: Writer = try .open(failing.allocator(), io, tmp.dir, &schema, .{ .durability = .none, .buffer_bytes = 30 });
        defer w.deinit(io);
        var values: [2]segment.write.Value = undefined;
        for ([_]u64{ 1, 2, 3, 4 }, 0..) |id, serial| try w.add(io, document(&values, id, &.{'0' + @as(u8, @intCast(serial))}));
        var part = w.part();
        defer part.deinit();
        // A segment closed in the part, and one being built.
        for ([_]u64{ 1, 5, 6, 7 }, 4..) |id, serial| try part.update(io, document(&values, id, &.{'0' + @as(u8, @intCast(serial))}));
        try part.delete(.{ .integer = 4 });
        failing.fail_index = failing.alloc_index + nth;
        const done = w.segments.take(io, &part);
        const ran_out = failing.has_induced_failure;
        failing.fail_index = std.math.maxInt(usize);
        if (done) |_| {} else |err| {
            try expect.equal(error.OutOfMemory, err);
            failed += 1;
            // The writer holds what it held; a snapshot of it says so.
            try w.refresh(io);
            try expectHolds(&w, &.{ .{ .id = 1, .serial = 0 }, .{ .id = 2, .serial = 1 }, .{ .id = 3, .serial = 2 }, .{ .id = 4, .serial = 3 } });
            try w.segments.take(io, &part);
        }
        try w.refresh(io);
        try expectHolds(&w, &.{ .{ .id = 1, .serial = 4 }, .{ .id = 2, .serial = 1 }, .{ .id = 3, .serial = 2 }, .{ .id = 5, .serial = 5 }, .{ .id = 6, .serial = 6 }, .{ .id = 7, .serial = 7 } });
        try expect.equal(@as(usize, 0), part.live.items.len);
        if (!ran_out) break;
    }
    try testing.expect(failed > 0);
}

test "a part's update that runs out of memory leaves its document out, and what the writer has of that id in" {
    var nth: usize = 0;
    var failed: usize = 0;
    while (true) : (nth += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{});
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var w: Writer = try .open(failing.allocator(), io, tmp.dir, &schema, .{ .durability = .none });
        defer w.deinit(io);
        var values: [2]segment.write.Value = undefined;
        try w.add(io, document(&values, 1, "0"));
        var part = w.part();
        defer part.deinit();
        try part.add(io, document(&values, 2, "1"));
        failing.fail_index = failing.alloc_index + nth;
        const done = part.update(io, document(&values, 1, "2"));
        const ran_out = failing.has_induced_failure;
        failing.fail_index = std.math.maxInt(usize);
        const added = if (done) |_| true else |_| false;
        failed += @intFromBool(!added);
        // The part goes on.
        try part.add(io, document(&values, 3, "3"));
        try w.segments.take(io, &part);
        try w.refresh(io);
        try expectHolds(&w, &.{ .{ .id = 1, .serial = if (added) 2 else 0 }, .{ .id = 2, .serial = 1 }, .{ .id = 3, .serial = 3 } });
        if (!ran_out) break;
    }
    try testing.expect(failed > 0);
}
