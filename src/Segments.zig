//! The segments a writer, or a part of one, holds: those closed and the one
//! being built. Documents are added to the one being built, which is closed
//! in memory once it is full or at `refresh`; a delete marks every document
//! of its id in those closed, and in the one being built those added before
//! it.
//!
//! A part is gathered beside the writer, by another task, and knows nothing
//! of it: it keeps the ids it deletes (`Asked`), and what it holds is
//! numbered, and those ids deleted of the writer's documents, when the writer
//! takes it (`take`). A segment in memory has no number of its own, so nothing
//! written has to be written again for one: its file gets it at the commit.
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");
const aegis = @import("aegis");
const Schema = @import("Schema.zig");
const IdKind = @import("ids.zig").Kind;
const IdKey = @import("ids.zig").Key;
const Held = @import("Held.zig");
const Opened = @import("Opened.zig");
const bitmap = @import("encoding.zig").bitmap;
const segment = @import("segment.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const files = segment.files;
const write = segment.write;
const read = segment.read;

const Segments = @This();

pub const AddError = error{ Corrupt, ReadFailed, Canceled, OutOfMemory };

/// What adding a document can fail with: `BadToken` is its analysis's.
pub const DocumentError = AddError || write.AddError;

/// The number a segment's bytes have in memory; its file's header has its own.
pub const unnumbered = 0;

/// What the segments are of.
pub const Options = struct {
    schema: []const Schema.Field,
    id: IdKind,
    term_bytes: u16,
    /// The most a stored block decodes to.
    max_block: u32,
    /// The segment being built is closed once its documents' bytes pass this.
    buffer_bytes: usize,
};

/// A segment of the index: committed, held open from its file, or new
/// since the last commit, held in memory; held with the writer's readers.
pub const Live = struct {
    number: u64,
    docs: u32,
    held: Held.Handle,
    /// Its deleted documents, once any is; their count; the generation of
    /// the deletions file that holds them, if committed; and whether they
    /// changed since.
    deleted: ?bitmap.Bitmap = null,
    deleted_count: u32 = 0,
    /// Its deleted documents as of the last commit.
    committed_count: u32 = 0,
    /// Whether its files are committed.
    committed: bool,
    deletions_generation: ?u64 = null,
    changed: bool = false,
    /// Whether a document of an id may be deleted while one added before it
    /// with the same id is not: a query deletes by what a document holds,
    /// where a delete by id takes every one before it. Not known of deletions
    /// read from a file.
    scattered: bool = false,

    pub fn segmentOf(l: *const Live) *const read.Segment {
        return l.held.get().read();
    }

    pub fn deinit(l: *Live, gpa: Allocator) void {
        l.held.release();
        if (l.deleted) |*d| d.deinit(gpa);
    }

    /// Makes room for deletions, so `delete` cannot fail.
    fn reserve(l: *Live, gpa: Allocator) Allocator.Error!void {
        if (l.deleted == null) l.deleted = try .init(gpa, l.docs);
    }

    /// Deletes `doc`, after `reserve`.
    fn delete(l: *Live, doc: u32) void {
        if (l.deleted.?.has(doc)) return;
        l.deleted.?.add(doc);
        l.deleted_count += 1;
        l.changed = true;
    }
};

/// The ids a part deletes, each once, for the writer that takes it.
const Asked = struct {
    /// Holds the texts.
    arena: std.heap.ArenaAllocator,
    ids: std.HashMapUnmanaged(IdKey, void, Context, std.hash_map.default_max_load_percentage) = .empty,

    const Context = struct {
        pub fn hash(_: Context, id: IdKey) u64 {
            var buffer: [8]u8 = undefined;
            return std.hash.Wyhash.hash(0, id.bytes(&buffer));
        }

        pub fn eql(_: Context, a: IdKey, b: IdKey) bool {
            return a.eql(b);
        }
    };

    /// `id` as `add` keeps it, and room for it, so `add` cannot fail.
    fn prepare(a: *Asked, gpa: Allocator, id: IdKey) Allocator.Error!IdKey {
        if (a.ids.getKey(id)) |kept| return kept;
        try a.ids.ensureUnusedCapacity(gpa, 1);
        return switch (id) {
            .integer => id,
            .text => |text| .{ .text = try a.arena.allocator().dupe(u8, text) },
        };
    }

    fn add(a: *Asked, id: IdKey) void {
        a.ids.putAssumeCapacity(id, {});
    }

    fn clear(a: *Asked) void {
        a.ids.clearRetainingCapacity();
        _ = a.arena.reset(.retain_capacity);
    }
};

/// A document to delete: its segment's place among the live ones, and its
/// place there.
const Doomed = struct { live: usize, doc: u32 };

gpa: Allocator,
options: Options,
/// Those closed, by number, rising.
live: std.ArrayList(Live) = .empty,
/// The number the next one closed takes.
next: u64 = 0,
building: ?write.Builder = null,
building_bytes: usize = 0,
/// What the delete under way found, kept for its memory.
doomed: std.ArrayList(Doomed) = .empty,
/// Documents looked at to delete an id's.
walked: u64 = 0,
/// Of a part, the ids it deletes; null of a writer's own.
asked: ?Asked = null,

/// A part: segments to be taken by others of the same `options`.
pub fn part(gpa: Allocator, options: Options) Segments {
    return .{ .gpa = gpa, .options = options, .asked = .{ .arena = .init(gpa) } };
}

pub fn deinit(s: *Segments) void {
    for (s.live.items) |*l| l.deinit(s.gpa);
    s.live.deinit(s.gpa);
    if (s.building) |*b| b.deinit();
    s.doomed.deinit(s.gpa);
    if (s.asked) |*a| {
        a.ids.deinit(s.gpa);
        a.arena.deinit();
    }
}

/// Adds `doc`, a value for each field of the schema. Its bytes, a text id's
/// among them, are copied. One that fails adds nothing.
pub fn add(s: *Segments, io: Io, doc: write.Document) DocumentError!void {
    try s.makeRoom(io);
    try s.hold(doc);
    s.closeFull(io);
}

/// Closes the segment being built if it is full, before it takes more.
fn makeRoom(s: *Segments, io: Io) AddError!void {
    if (s.building_bytes >= s.options.buffer_bytes) try s.refresh(io);
}

/// Closes the segment being built once it is full. The document that filled
/// it is held whatever happens, so a failure here is not its `add`'s: the
/// segment is closed by what comes next, or that says why not.
fn closeFull(s: *Segments, io: Io) void {
    s.makeRoom(io) catch |err| passOver(io, err);
}

/// Passes over `err`, met where the work asked for is done and the rest is
/// left to a later call. A cancel is still the task's: its next cancelation
/// point returns it.
pub fn passOver(io: Io, err: (AddError || Opened.OpenError)) void {
    if (err == error.Canceled) io.recancel();
}

/// Holds `doc` in the segment being built.
fn hold(s: *Segments, doc: write.Document) write.AddError!void {
    if (s.building == null) s.building = try .init(s.gpa, s.options.schema, s.options.id, s.options.term_bytes);
    _ = try s.building.?.add(doc);
    for (doc.values) |*value| {
        const values = value.each();
        // Where a document may have none or several, their count and their
        // places are held beside them.
        if (value.* == .none or value.* == .many) s.building_bytes += 8 * (values.len + 1);
        for (values) |v| s.building_bytes += if (v.bytes()) |bytes| bytes.len else 8;
    }
    s.building_bytes += switch (doc.id) {
        .integer => 0,
        .text => |text| text.len,
    };
}

/// Deletes every document of `id` added before it. Nothing of `id` is kept.
/// One that fails deletes nothing.
pub fn delete(s: *Segments, id: IdKey) AddError!void {
    const kept = if (s.asked) |*a| try a.prepare(s.gpa, id) else id;
    s.doomed.clearRetainingCapacity();
    try s.find(id);
    s.deleteFound(id, s.gathered());
    if (s.asked) |*a| a.add(kept);
}

/// Deletes every document of `doc`'s id, then adds `doc`. One that fails
/// does neither.
pub fn update(s: *Segments, io: Io, doc: write.Document) DocumentError!void {
    try s.makeRoom(io);
    const kept = if (s.asked) |*a| try a.prepare(s.gpa, doc.id) else doc.id;
    s.doomed.clearRetainingCapacity();
    try s.find(doc.id);
    const before = s.gathered();
    try s.hold(doc);
    s.deleteFound(doc.id, before);
    if (s.asked) |*a| a.add(kept);
    s.closeFull(io);
}

/// The documents the segment being built holds.
fn gathered(s: *const Segments) u32 {
    return if (s.building) |*b| b.docs else 0;
}

/// Finds every live document of `id` in the closed segments, added to
/// `doomed`, and makes room to delete them, so `deleteFound` cannot fail. A delete by id
/// takes every document added with the id before it, so where nothing else
/// deleted (`Live.scattered`), the first one met that is deleted, from the
/// last added back, ends a segment's.
fn find(s: *Segments, id: IdKey) AddError!void {
    for (s.live.items, 0..) |*l, live| {
        var docs = try l.segmentOf().docsOf(id);
        while (docs.next()) |doc| {
            s.walked += 1;
            if (l.deleted) |d| if (d.has(doc)) {
                if (l.scattered) continue;
                break;
            };
            try l.reserve(s.gpa);
            try s.doomed.append(s.gpa, .{ .live = live, .doc = doc });
        }
    }
}

/// Deletes what was found (`doomed`), and the documents of `id` below `docs` in
/// the segment being built.
fn deleteFound(s: *Segments, id: IdKey, docs: u32) void {
    for (s.doomed.items) |d| s.live.items[d.live].delete(d.doc);
    if (s.building) |*b| b.delete(id, docs);
}

/// Deletes the documents of `found`: a set for each segment of the writer's
/// `reader`, taken since the writer last changed, in order. How many were not
/// deleted before. One that fails deletes nothing.
pub fn deleteEach(s: *Segments, found: []const bitmap.Bitmap) Allocator.Error!u64 {
    aegis.assert.invariant(found.len == s.live.items.len and s.gathered() == 0, "what is deleted was found in the writer as it stands");
    for (s.live.items, found) |*l, set| if (set.count() > 0) try l.reserve(s.gpa);
    var n: u64 = 0;
    for (s.live.items, found) |*l, set| {
        const before = l.deleted_count;
        for (set.words, 0..) |bits, i| {
            var left = bits;
            while (left != 0) : (left &= left - 1) l.delete(@intCast(i * 64 + @ctz(left)));
        }
        if (l.deleted_count == before) continue;
        n += l.deleted_count - before;
        l.scattered = true;
    }
    return n;
}

/// Deletes every document, those of the segment being built among them. One
/// that fails deletes nothing.
pub fn deleteAll(s: *Segments) Allocator.Error!void {
    for (s.live.items) |*l| try l.reserve(s.gpa);
    for (s.live.items) |*l| for (0..l.docs) |doc| l.delete(@intCast(doc));
    if (s.building) |*b| b.deinit();
    s.building = null;
    s.building_bytes = 0;
}

/// Takes everything `from`, a part, holds: its documents as added after those
/// here, once those here of the ids it deleted or replaced are deleted. It is
/// left empty, to be filled again. One that fails takes nothing and deletes
/// nothing, and `from` holds what it held.
pub fn take(s: *Segments, io: Io, from: *Segments) AddError!void {
    aegis.assert.invariant(s.asked == null and from.asked != null, "a writer takes a part");
    aegis.assert.invariant(std.meta.eql(s.options, from.options), "a part is taken by the writer it was made for");
    try from.refresh(io);
    try s.live.ensureUnusedCapacity(s.gpa, from.live.items.len);
    const asked = &from.asked.?;
    s.doomed.clearRetainingCapacity();
    var ids = asked.ids.keyIterator();
    var walked: usize = 0;
    while (ids.next()) |id| : (walked += 1) {
        if (walked % 1024 == 0) try io.checkCancel();
        try s.find(id.*);
    }
    // Nothing fails from here on.
    const before = s.gathered();
    for (s.doomed.items) |d| s.live.items[d.live].delete(d.doc);
    if (s.building) |*b| {
        ids = asked.ids.keyIterator();
        while (ids.next()) |id| b.delete(id.*, before);
    }
    for (from.live.items) |*l| {
        l.number = s.next;
        s.next += 1;
        s.live.appendAssumeCapacity(l.*);
    }
    from.live.clearRetainingCapacity();
    from.next = 0;
    asked.clear();
}

/// Closes the segment being built, in memory, with its documents deleted
/// since they were added. One that fails leaves them in the segment being
/// built, for the next to close.
pub fn refresh(s: *Segments, io: Io) AddError!void {
    const b = if (s.building) |*b| b else return;
    if (b.docs == 0) return;
    const number = s.next;
    var held: Held.Handle = held: {
        var out = try b.finish(unnumbered);
        errdefer out.deinit(s.gpa);
        // The bytes were written here a moment ago: a refusal is a bug.
        const e: files.Expected = .{ .kind = .segment, .segment = unnumbered };
        const sections = e.checkSegment(.init(out.items)) catch aegis.assert.never("a segment just built reads back");
        var seg = read.Segment.parse(s.gpa, io, read.inMemory(sections), s.options.schema, s.options.max_block) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => aegis.assert.never("a segment just built reads back"),
        };
        errdefer seg.deinit(s.gpa);
        break :held try .create(s.gpa, .{ .gpa = s.gpa, .io = io, .docs = b.docs, .from = .{ .memory = .{ .file = out, .segment = seg } } });
    };
    errdefer held.release();
    const seg = held.get().read();
    var live: Live = .{ .number = number, .docs = b.docs, .held = held, .committed = false };
    errdefer if (live.deleted) |*d| d.deinit(s.gpa);
    var deletes = b.deletes();
    while (deletes.next()) |d| {
        var docs = try seg.docsOf(d.id);
        while (docs.next()) |doc| {
            s.walked += 1;
            if (doc >= d.docs) continue;
            try live.reserve(s.gpa);
            live.delete(doc);
        }
    }
    try s.live.append(s.gpa, live);
    // The writer holds the closed segment: what it was built from goes.
    s.next += 1;
    b.deinit();
    s.building = null;
    s.building_bytes = 0;
}
