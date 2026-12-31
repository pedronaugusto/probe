//! An index's one writer: documents added, deleted and updated, gathered
//! into segments and committed.
//!
//! The writer holds the directory's lock, std's advisory lock on its
//! `.lock` file, for as long as it is open: a second writer is
//! `error.Locked` at once, and the kernel lets the lock go when the process
//! ends, so a crashed writer never leaves an index locked. Once it holds the
//! lock nobody else writes there, so the temporary files a dead writer left
//! are removed at open, however new.
//!
//! The directory is the caller's, made durably before the writer opens it
//! (`airlock.makePath`): a writer makes what it puts in the directory
//! durable, never the directory's own name in its parent.
//!
//! Documents are gathered in a segment being built until `refresh`, or
//! until their bytes pass `Options.buffer_bytes`, closes it in memory. A
//! delete marks every document of its id in the segments there are and,
//! in the segment being built, every document added before it; it keeps
//! nothing of an id no document there has. `commit`
//! writes each new segment's file and each changed deletion bitmap as
//! airlock pendings, then after a fence the new manifest, and commits them
//! in one batch at `Options.durability`: the files reach the disk before
//! the manifest that names them, so a crash leaves the commit before or
//! this one, whole. It then removes the manifests past the last
//! `Options.keep_commits` and every file none of those names, then syncs
//! the directory once; a removal that fails is left to the next commit.
//!
//! A commit or a merge that fails while its files get their names may have
//! left some of them, its manifest among them: the next one first asks the
//! directory (`settle`), takes a manifest that is there as the commit it
//! is, and writes over any other file.
//!
//! A segment whose every document is deleted leaves the next manifest. What
//! is not committed when the writer closes is dropped.
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");
const aegis = @import("aegis");
const airlock = @import("airlock");
const Schema = @import("Schema.zig");
const IdKind = @import("ids.zig").Kind;
const IdKey = @import("ids.zig").Key;
const Manifest = @import("Manifest.zig");
const Opened = @import("Opened.zig");
const Held = @import("Held.zig");
const merge = @import("merge.zig");
const sorting = @import("sorting.zig");
const Reader = @import("Reader.zig");
const committed = @import("committed.zig");
const bitmap = @import("encoding.zig").bitmap;
const segment = @import("segment.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const files = segment.files;
const write = segment.write;
const read = segment.read;

const Writer = @This();

/// The prefix of the temporary files the writer's pendings write.
pub const temp_prefix = ".probe-";

pub const Options = struct {
    /// What the documents' ids are.
    id: IdKind = .integer,
    /// The longest term the index holds, in bytes.
    term_bytes: u16 = 255,
    /// How far a commit's files reach before it returns.
    durability: airlock.Level = .data,
    /// A segment being built is closed once its documents' bytes pass this.
    buffer_bytes: usize = 64 * 1024 * 1024,
    /// The commits whose files stay for other processes' readers.
    keep_commits: u8 = 2,
    /// The most text a document holds, which its caller keeps to: what a
    /// stored block may decode to follows from it.
    document_bytes: u32 = 16 * 1024 * 1024,
    /// Told what differs when the index is `SchemaMismatch`.
    mismatch: ?*Manifest.Mismatch = null,
    /// Told the file an open failed on.
    failed: ?*committed.Failed = null,
    /// Which segments `mergeStep` merges.
    merge: merge.Policy = .{},
};

pub const OpenError = error{ Locked, NotFound, Corrupt, VersionTooOld, VersionTooNew, SchemaMismatch, ReadFailed, WriteFailed, Canceled, OutOfMemory };
pub const AddError = error{ Corrupt, ReadFailed, Canceled, OutOfMemory };

/// What adding a document can fail with: `BadToken` is its analysis's.
pub const DocumentError = AddError || write.AddError;
/// What `commit` can fail with. Whichever it is, what was added is kept for the
/// next one.
pub const CommitError = AddError || airlock.Batch.Error || error{WriteFailed};

/// A segment of the index: committed, held open from its file, or new
/// since the last commit, held in memory; held with the writer's readers.
const Live = struct {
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

    fn segmentOf(l: *const Live) *const read.Segment {
        return l.held.get().read();
    }

    fn deinit(l: *Live, gpa: Allocator) void {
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

/// A document to delete: its segment's place among the live ones, and its
/// place there.
const Doomed = struct { live: usize, doc: u32 };

const File = aegis.own.File;

gpa: Allocator,
dir: aegis.own.Unowned(Io.Dir),
schema: []const Schema.Field,
options: Options,
lock: File,
/// The last commit's generation, 0 before the first, and the next
/// segment's number.
generation: u64,
next_segment: u64,
live: std.ArrayList(Live) = .empty,
/// The caller's bytes: those the next commit keeps, those the last one kept,
/// and those of a commit that failed once its files began to get their names.
note: []const u8 = "",
note_committed: []const u8 = "",
note_unsettled: []const u8 = "",
building: ?write.Builder = null,
building_bytes: usize = 0,
/// What the delete under way found, kept for its memory.
doomed: std.ArrayList(Doomed) = .empty,
/// Documents looked at to delete an id's.
walked: u64 = 0,
/// Commits after which the removal of old files failed, left to a later one.
prunes_failed: u32 = 0,
/// Which batch failed after it began to give files their names, until
/// `settle` finds whether its manifest is there.
unsettled: ?enum { commit, merge } = null,
/// New segments a commit could not reopen from their files, held in memory.
reopens_failed: u32 = 0,

/// The writer of the index in `dir`, which the caller keeps open, for
/// documents of `schema`: its lock taken, a dead writer's temporary files
/// removed, and the newest manifest's segments opened. `dir` must be open
/// for iteration (`.iterate = true`), since the writer lists it.
pub fn open(gpa: Allocator, io: Io, dir: Io.Dir, schema: []const Schema.Field, options: Options) OpenError!Writer {
    aegis.assert.invariant(options.keep_commits >= 1, "a writer keeps its last commit at least");
    var lock: File = .init(dir.createFile(io, committed.lock_name, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
        error.WouldBlock => return error.Locked,
        error.Canceled => return error.Canceled,
        error.SystemResources => return error.OutOfMemory,
        else => return error.WriteFailed,
    });
    errdefer lock.deinit(io);
    _ = airlock.pruneTemps(io, dir, temp_prefix, .{ .older_than = aegis.units.Duration(.nanosecond, i96).fromRaw(0).toIoDuration() }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return error.WriteFailed,
    };
    var w: Writer = .{
        .gpa = gpa,
        .dir = .of(dir),
        .schema = schema,
        .options = options,
        .lock = undefined,
        .generation = 0,
        .next_segment = 0,
    };
    errdefer w.drop();
    const max_block = w.maxBlock();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const asked: committed.Asked = .{ .id = options.id, .fields = schema, .term_bytes = options.term_bytes, .document_bytes = options.document_bytes, .mismatch = options.mismatch };
    if ((try committed.newest(io, dir)).generation) |generation| {
        const m = committed.manifest(arena.allocator(), io, dir, generation, asked) catch |err| {
            committed.Failed.manifest(options.failed, generation);
            return err;
        };
        w.generation = m.generation;
        w.next_segment = m.next_segment;
        w.note = try gpa.dupe(u8, m.note orelse "");
        w.note_committed = try gpa.dupe(u8, w.note);
        try w.live.ensureTotalCapacity(gpa, m.segments.len);
        for (m.segments) |entry| {
            var held: Held.Handle = held: {
                var opened = Opened.open(gpa, io, dir, schema, options.id, entry, max_block) catch |err| {
                    committed.Failed.segmentOf(options.failed, entry);
                    return err;
                };
                errdefer opened.deinit(gpa, io);
                break :held try .create(gpa, .{ .gpa = gpa, .io = io, .number = entry.number, .docs = entry.docs, .from = .{ .file = opened } });
            };
            errdefer held.release();
            var live: Live = .{ .number = entry.number, .docs = entry.docs, .held = held, .committed = true };
            const deletions = committed.deletions(gpa, io, dir, entry) catch |err| {
                committed.Failed.deletionsOf(options.failed, entry);
                return err;
            };
            if (deletions) |deleted| {
                live.deleted = deleted;
                live.deleted_count = entry.deletions.?.count;
                live.committed_count = live.deleted_count;
                live.deletions_generation = entry.deletions.?.generation;
                live.scattered = true;
            }
            w.live.appendAssumeCapacity(live);
        }
    }
    w.lock = lock.move();
    return w;
}

/// The most a stored block of the index decodes to.
fn maxBlock(w: *const Writer) u32 {
    return segment.store.maxBlock(w.schema, w.options.document_bytes);
}

/// Closes the writer and lets its lock go; what is not committed is
/// dropped. Its snapshots stay open.
pub fn deinit(w: *Writer, io: Io) void {
    w.drop();
    w.lock.deinit(io);
    w.* = undefined;
}

/// Frees all but the lock.
fn drop(w: *Writer) void {
    w.gpa.free(w.note);
    w.gpa.free(w.note_committed);
    w.gpa.free(w.note_unsettled);
    for (w.live.items) |*l| l.deinit(w.gpa);
    w.live.deinit(w.gpa);
    if (w.building) |*b| b.deinit();
    w.doomed.deinit(w.gpa);
}

/// A snapshot of the writer's segments as they stand: its last commit and
/// what it closed since (`refresh`), not yet durable. What the writer does
/// next leaves the snapshot as it is; `reopen` on it reads the newest
/// commit.
pub fn reader(w: *const Writer) Allocator.Error!Reader {
    const note = try w.gpa.dupe(u8, w.note);
    errdefer w.gpa.free(note);
    const segments = try w.gpa.alloc(Reader.Segment, w.live.items.len);
    var made: usize = 0;
    errdefer {
        for (segments[0..made]) |*s| s.deinit(w.gpa);
        w.gpa.free(segments);
    }
    for (w.live.items, segments) |*l, *s| {
        const deleted: ?bitmap.Bitmap = if (l.deleted) |d| try d.clone(w.gpa) else null;
        s.* = .{
            .held = l.held.retain(),
            .deleted = deleted,
            .deleted_count = l.deleted_count,
            .deletions = if (l.deleted_count == 0) .none else if (l.changed) .unsaved else .{ .committed = l.deletions_generation.? },
        };
        made += 1;
    }
    return .{
        .gpa = w.gpa,
        .dir = w.dir,
        .schema = w.schema,
        .options = .{ .id = w.options.id, .term_bytes = w.options.term_bytes, .document_bytes = w.options.document_bytes },
        .generation = w.generation,
        .serial = Reader.takeSerial(),
        .segments = segments,
        .note = note,
    };
}

/// Keeps a copy of `bytes` in every commit from the next on, in place of
/// what was kept; none where empty.
pub fn setNote(w: *Writer, bytes: []const u8) Allocator.Error!void {
    const note = try w.gpa.dupe(u8, bytes);
    w.gpa.free(w.note);
    w.note = note;
}

/// Adds `doc`, a value for each field of the schema. Its bytes, a text id's
/// among them, are copied. One that fails adds nothing.
pub fn add(w: *Writer, io: Io, doc: write.Document) DocumentError!void {
    try w.makeRoom(io);
    try w.hold(doc);
    w.closeFull(io);
}

/// Closes the segment being built if it is full, before it takes more.
fn makeRoom(w: *Writer, io: Io) AddError!void {
    if (w.building_bytes >= w.options.buffer_bytes) try w.refresh(io);
}

/// Closes the segment being built once it is full. The document that filled
/// it is held whatever happens, so a failure here is not its `add`'s: the
/// segment is closed by what comes next, or that says why not.
fn closeFull(w: *Writer, io: Io) void {
    w.makeRoom(io) catch |err| passOver(io, err);
}

/// Passes over `err`, met where the work asked for is done and the rest is
/// left to a later call. A cancel is still the task's: its next cancelation
/// point returns it.
fn passOver(io: Io, err: (AddError || Opened.OpenError || PruneError)) void {
    if (err == error.Canceled) io.recancel();
}

/// Holds `doc` in the segment being built.
fn hold(w: *Writer, doc: write.Document) write.AddError!void {
    if (w.building == null) w.building = try .init(w.gpa, w.schema, w.options.id, w.options.term_bytes);
    _ = try w.building.?.add(doc);
    for (doc.values) |*value| {
        const values = value.each();
        // Where a document may have none or several, their count and their
        // places are held beside them.
        if (value.* == .none or value.* == .many) w.building_bytes += 8 * (values.len + 1);
        for (values) |v| w.building_bytes += if (v.bytes()) |bytes| bytes.len else 8;
    }
    w.building_bytes += switch (doc.id) {
        .integer => 0,
        .text => |text| text.len,
    };
}

/// Deletes every document of `id` added before it. Nothing of `id` is kept.
/// One that fails deletes nothing.
pub fn delete(w: *Writer, id: IdKey) AddError!void {
    try w.find(id);
    w.deleteFound(id, w.gathered());
}

/// Deletes every document of `doc`'s id, then adds `doc`. One that fails
/// does neither.
pub fn update(w: *Writer, io: Io, doc: write.Document) DocumentError!void {
    try w.makeRoom(io);
    try w.find(doc.id);
    const before = w.gathered();
    try w.hold(doc);
    w.deleteFound(doc.id, before);
    w.closeFull(io);
}

/// The documents the segment being built holds.
fn gathered(w: *const Writer) u32 {
    return if (w.building) |*b| b.docs else 0;
}

/// Finds every live document of `id` in the closed segments (`doomed`), and
/// makes room to delete them, so `deleteFound` cannot fail. A delete by id
/// takes every document added with the id before it, so where nothing else
/// deleted (`Live.scattered`), the first one met that is deleted, from the
/// last added back, ends a segment's.
fn find(w: *Writer, id: IdKey) AddError!void {
    w.doomed.clearRetainingCapacity();
    for (w.live.items, 0..) |*l, live| {
        var docs = try l.segmentOf().docsOf(id);
        while (docs.next()) |doc| {
            w.walked += 1;
            if (l.deleted) |d| if (d.has(doc)) {
                if (l.scattered) continue;
                break;
            };
            try l.reserve(w.gpa);
            try w.doomed.append(w.gpa, .{ .live = live, .doc = doc });
        }
    }
}

/// Deletes what `find` found last, and the documents of `id` below `docs` in
/// the segment being built.
fn deleteFound(w: *Writer, id: IdKey, docs: u32) void {
    for (w.doomed.items) |d| w.live.items[d.live].delete(d.doc);
    if (w.building) |*b| b.delete(id, docs);
}

/// Deletes the documents of `found`: a set for each segment of the writer's
/// `reader`, taken since the writer last changed, in order. How many were not
/// deleted before. One that fails deletes nothing.
pub fn deleteEach(w: *Writer, found: []const bitmap.Bitmap) Allocator.Error!u64 {
    aegis.assert.invariant(found.len == w.live.items.len and w.gathered() == 0, "what is deleted was found in the writer as it stands");
    for (w.live.items, found) |*l, set| if (set.count() > 0) try l.reserve(w.gpa);
    var n: u64 = 0;
    for (w.live.items, found) |*l, set| {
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
pub fn deleteAll(w: *Writer) Allocator.Error!void {
    for (w.live.items) |*l| try l.reserve(w.gpa);
    for (w.live.items) |*l| for (0..l.docs) |doc| l.delete(@intCast(doc));
    if (w.building) |*b| b.deinit();
    w.building = null;
    w.building_bytes = 0;
}

/// Closes the segment being built, in memory, with its documents deleted
/// since they were added. One that fails leaves them in the segment being
/// built, for the next to close.
pub fn refresh(w: *Writer, io: Io) AddError!void {
    const b = if (w.building) |*b| b else return;
    if (b.docs == 0) return;
    const number = w.next_segment;
    var held: Held.Handle = held: {
        var out = try b.finish(number);
        errdefer out.deinit(w.gpa);
        // The bytes were written here a moment ago: a refusal is a bug.
        const e: files.Expected = .{ .kind = .segment, .segment = number };
        const sections = e.checkSegment(.init(out.items)) catch aegis.assert.never("a segment just built reads back");
        var seg = read.Segment.parse(w.gpa, io, read.inMemory(sections), w.schema, w.maxBlock()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => aegis.assert.never("a segment just built reads back"),
        };
        errdefer seg.deinit(w.gpa);
        break :held try .create(w.gpa, .{ .gpa = w.gpa, .io = io, .number = number, .docs = b.docs, .from = .{ .memory = .{ .file = out, .segment = seg } } });
    };
    errdefer held.release();
    const seg = held.get().read();
    var live: Live = .{ .number = number, .docs = b.docs, .held = held, .committed = false };
    errdefer if (live.deleted) |*d| d.deinit(w.gpa);
    var deletes = b.deletes();
    while (deletes.next()) |d| {
        var docs = try seg.docsOf(d.id);
        while (docs.next()) |doc| {
            w.walked += 1;
            if (doc >= d.docs) continue;
            try live.reserve(w.gpa);
            live.delete(doc);
        }
    }
    try w.live.append(w.gpa, live);
    // The writer holds the closed segment: what it was built from goes.
    w.next_segment += 1;
    b.deinit();
    w.building = null;
    w.building_bytes = 0;
}

/// Makes what was added and deleted durable: the new segments' files and
/// changed deletions, then the manifest that names them, in one batch. The
/// commit's generation; the last one's when nothing changed since.
pub fn commit(w: *Writer, io: Io) CommitError!u64 {
    try w.settle(io);
    try w.refresh(io);
    var changed = w.generation == 0 or !std.mem.eql(u8, w.note, w.note_committed);
    for (w.live.items) |l| changed = changed or !l.committed or l.changed;
    if (!changed) return w.generation;
    const generation = w.generation + 1;
    const dir = w.dir.get();

    // Every file to publish, with the bytes it holds: owned by `held`.
    var arena: std.heap.ArenaAllocator = .init(w.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var names: std.ArrayList([]const u8) = .empty;
    var contents: std.ArrayList([]const u8) = .empty;
    var entries: std.ArrayList(Manifest.Segment) = .empty;
    for (w.live.items) |*l| {
        if (l.deleted_count == l.docs) continue;
        if (!l.committed) {
            try names.append(a, try fileName(a, l.number, .segment, 0));
            try contents.append(a, l.held.get().from.memory.file.items);
        }
        var entry: Manifest.Segment = .{ .number = l.number, .docs = l.docs };
        if (l.deleted_count > 0) {
            if (l.changed) {
                try names.append(a, try fileName(a, l.number, .deletions, generation));
                try contents.append(a, try deletionsFile(a, l.number, l.deleted.?));
            }
            entry.deletions = .{ .generation = if (l.changed) generation else l.deletions_generation.?, .count = l.deleted_count };
        }
        try entries.append(a, entry);
    }
    const manifest: Manifest = .{
        .generation = generation,
        .next_segment = w.next_segment,
        .term_bytes = w.options.term_bytes,
        .document_bytes = w.options.document_bytes,
        .id = w.options.id,
        .fields = try Manifest.fieldsOf(a, w.schema),
        .segments = entries.items,
        .format = Manifest.formatOf(w.note),
        .note = if (w.note.len == 0) null else w.note,
    };
    var manifest_bytes: std.Io.Writer.Allocating = .init(a);
    manifest.write(&manifest_bytes.writer) catch return error.OutOfMemory;
    var manifest_name: [Manifest.name_bytes]u8 = undefined;
    try names.append(a, Manifest.name(&manifest_name, generation));
    try contents.append(a, manifest_bytes.written());

    // What was kept of a commit that never got its manifest goes.
    const note = try w.gpa.dupe(u8, w.note);
    w.gpa.free(w.note_unsettled);
    w.note_unsettled = note;
    w.unsettled = .commit;
    try publish(a, io, dir, names.items, contents.items, w.options.durability);
    w.landed(io, &manifest);
    return generation;
}

/// Brings the writer in step with the directory after a commit or a merge
/// that failed once its files began to get their names: its manifest, if
/// it is there, is the last commit's, made durable as a commit makes it.
fn settle(w: *Writer, io: Io) error{ ReadFailed, WriteFailed, Canceled, OutOfMemory }!void {
    const failed = w.unsettled orelse return;
    var arena: std.heap.ArenaAllocator = .init(w.gpa);
    defer arena.deinit();
    const dir = w.dir.get();
    const asked: committed.Asked = .{ .id = w.options.id, .fields = w.schema, .term_bytes = w.options.term_bytes, .document_bytes = w.options.document_bytes };
    const manifest = committed.manifest(arena.allocator(), io, dir, w.generation + 1, asked) catch |err| switch (err) {
        error.NotFound => {
            w.unsettled = null;
            return;
        },
        error.Canceled => return error.Canceled,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ReadFailed,
    };
    _ = airlock.syncDir(io, dir, .{ .level = w.options.durability }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return error.WriteFailed,
    };
    switch (failed) {
        .commit => w.landed(io, &manifest),
        // The sources stay, holding the merged segment's documents: the
        // next commit names them again, and removes the merged file.
        .merge => {
            w.generation = manifest.generation;
            w.unsettled = null;
        },
    }
}

/// Takes `manifest`, a commit of this writer's that is in the directory, as
/// its last: the segments it names are committed as it names them, those
/// closed before it that it does not name were all deleted, and what the
/// writer closed or deleted since stays for the next.
fn landed(w: *Writer, io: Io, manifest: *const Manifest) void {
    // The writer's state says so before anything can fail.
    w.generation = manifest.generation;
    w.unsettled = null;
    w.gpa.free(w.note_committed);
    w.note_committed = w.note_unsettled;
    w.note_unsettled = "";
    var kept: usize = 0;
    var named: usize = 0;
    for (w.live.items) |*l| {
        if (l.number < manifest.next_segment) {
            // Both rise by number.
            while (named < manifest.segments.len and manifest.segments[named].number < l.number) named += 1;
            if (named == manifest.segments.len or manifest.segments[named].number != l.number) {
                l.deinit(w.gpa);
                continue;
            }
            const deletions = manifest.segments[named].deletions;
            l.committed = true;
            l.committed_count = if (deletions) |d| d.count else 0;
            l.deletions_generation = if (deletions) |d| d.generation else null;
            l.changed = l.deleted_count != l.committed_count;
        }
        w.live.items[kept] = l.*;
        kept += 1;
    }
    w.live.shrinkRetainingCapacity(kept);
    // New segments are read from their files from now on; a snapshot that
    // holds one in memory keeps it there until it closes.
    for (w.live.items) |*l| {
        if (!l.committed or l.held.get().from != .memory) continue;
        // One that cannot be reopened stays in memory, as committed as the
        // rest: its bytes are what its file holds.
        const held = w.reopened(io, l.number, l.docs) catch |err| {
            passOver(io, err);
            w.reopens_failed += 1;
            continue;
        };
        l.held.release();
        l.held = held;
    }
    w.prune(io) catch |err| {
        // What is left goes at the next commit.
        passOver(io, err);
        w.prunes_failed += 1;
    };
}

/// Segment `number`, of `docs` documents, held from its committed file.
fn reopened(w: *const Writer, io: Io, number: u64, docs: u32) Opened.OpenError!Held.Handle {
    const entry: Manifest.Segment = .{ .number = number, .docs = docs };
    var opened = try Opened.open(w.gpa, io, w.dir.get(), w.schema, w.options.id, entry, w.maxBlock());
    errdefer opened.deinit(w.gpa, io);
    return .create(w.gpa, .{ .gpa = w.gpa, .io = io, .number = number, .docs = docs, .from = .{ .file = opened } });
}

fn fileName(a: Allocator, number: u64, kind: files.Kind, generation: u64) Allocator.Error![]const u8 {
    var buffer: [files.max_name_bytes]u8 = undefined;
    return a.dupe(u8, files.name(&buffer, number, kind, generation));
}

/// A deletions file: its frame around the bitmap.
fn deletionsFile(a: Allocator, number: u64, deleted: bitmap.Bitmap) Allocator.Error![]const u8 {
    const body_len = bitmap.bytesFor(deleted.docs);
    const bytes = try a.alloc(u8, files.header_bytes + body_len + files.footer_bytes);
    bytes[0..files.header_bytes].* = files.header(.deletions, number);
    deleted.write(bytes[files.header_bytes..][0..body_len]);
    const end = files.header_bytes + body_len;
    bytes[end..][0..files.footer_bytes].* = files.footer(files.crc32c(0, bytes[0..end]));
    return bytes;
}

/// Publishes each of `names` with its `contents` in one batch, the last
/// after a fence: every file before it reaches the disk first.
fn publish(a: Allocator, io: Io, dir: Io.Dir, names: []const []const u8, contents: []const []const u8, level: airlock.Level) CommitError!void {
    const pendings = try a.alloc(airlock.Pending, names.len);
    var made: usize = 0;
    // Discarded at the end whatever happened: before its publish a pending
    // removes its temp, after it only closes what it still holds.
    defer for (pendings[0..made]) |*p| p.discard(io);
    for (names, contents, pendings) |name, bytes, *p| {
        p.* = airlock.create(io, dir, name, .{ .temp = .{ .random = temp_prefix } }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return error.WriteFailed,
        };
        made += 1;
        p.file().writePositionalAll(io, bytes, 0) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return error.WriteFailed,
        };
    }
    try commitPendings(a, io, pendings, level);
}

/// Commits `pendings` in one batch, the last, the manifest, after a fence:
/// every file before it reaches the disk first. Those take the place of what
/// is there under their names: no manifest names them yet, so it is what a
/// batch that did not reach its manifest left.
fn commitPendings(a: Allocator, io: Io, pendings: []airlock.Pending, level: airlock.Level) (Allocator.Error || airlock.Batch.Error)!void {
    const slots = try a.alloc(airlock.Batch.Slot, pendings.len + 1);
    var batch: airlock.Batch = .init(slots);
    for (pendings[0 .. pendings.len - 1]) |*p| batch.addPending(io, p, .replace);
    batch.fence();
    batch.addPending(io, &pendings[pendings.len - 1], .create_new);
    _ = batch.commit(io, .{ .level = level }) catch |err| {
        batch.reset(io);
        return err;
    };
}

/// What a merge can fail with: reading its segments, and publishing the one it writes.
pub const MergeError = error{ Corrupt, ReadFailed, WriteFailed, Canceled, OutOfMemory } || airlock.Batch.Error;

/// A merge done: the commit that holds it, the segment it wrote, how many
/// segments it took the place of, and its documents.
pub const MergeReport = struct {
    generation: u64,
    segment: u64,
    sources: u32,
    docs: u32,
};

/// One merge, if the policy (`Options.merge`) finds one due among the
/// committed segments read from their files whose deletions are committed:
/// their live documents written as one new segment, then committed with a
/// manifest that names it in their place and the rest of the last commit as
/// it was, in one batch, the segment before a fence. What the writer holds
/// and has not committed stays for the next commit. A merge that fails
/// leaves the index holding what it held; a source whose bytes are not what
/// its table says is `Corrupt`, `diagnostic` told which.
pub fn mergeStep(w: *Writer, io: Io, diagnostic: ?*merge.Diagnostic) MergeError!?MergeReport {
    try w.settle(io);
    var arena: std.heap.ArenaAllocator = .init(w.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var places: std.ArrayList(usize) = .empty;
    var sizes: std.ArrayList(merge.Policy.Size) = .empty;
    for (w.live.items, 0..) |*l, i| {
        if (!l.committed or l.changed or l.held.get().from != .file or l.deleted_count == l.docs) continue;
        try places.append(a, i);
        try sizes.append(a, .{ .bytes = l.held.get().bytes(), .docs = l.docs, .deleted = l.deleted_count });
    }
    const chosen = w.options.merge.choose(sizes.items, try a.alloc(usize, sizes.items.len));
    if (chosen.len == 0) return null;
    // The live segments the merge takes the place of.
    const taken = try a.alloc(bool, w.live.items.len);
    @memset(taken, false);
    const inputs = try a.alloc(merge.Input, chosen.len);
    for (chosen, inputs) |c, *in| {
        taken[places.items[c]] = true;
        const l = &w.live.items[places.items[c]];
        in.* = .{ .number = l.number, .segment = l.segmentOf(), .deleted = if (l.deleted) |*d| d else null, .table = l.held.get().from.file.table };
    }
    const number = w.next_segment;
    const generation = w.generation + 1;
    const dir = w.dir.get();

    var pendings: [2]airlock.Pending = undefined;
    var made: usize = 0;
    // Discarded whatever happened: before its publish a pending removes its
    // temp, after it only closes what it still holds.
    defer for (pendings[0..made]) |*p| p.discard(io);
    pendings[0] = airlock.create(io, dir, try fileName(a, number, .segment, 0), .{ .temp = .{ .random = temp_prefix } }) catch |err| return created(err);
    made += 1;
    var file_writer = pendings[0].file().writer(io, try a.alloc(u8, 64 * 1024));
    const docs = merge.merge(w.gpa, io, w.schema, w.options.term_bytes, inputs, &file_writer.interface, number, diagnostic) catch |err| return switch (err) {
        error.WriteFailed => if (file_writer.err) |e| switch (e) {
            error.Canceled => error.Canceled,
            else => error.WriteFailed,
        } else error.WriteFailed,
        else => |e| e,
    };

    // The last commit as it was, the sources out and the merged segment in.
    var entries: std.ArrayList(Manifest.Segment) = .empty;
    for (w.live.items, taken) |*l, gone| {
        if (!l.committed or gone) continue;
        var entry: Manifest.Segment = .{ .number = l.number, .docs = l.docs };
        if (l.committed_count > 0) entry.deletions = .{ .generation = l.deletions_generation.?, .count = l.committed_count };
        try entries.append(a, entry);
    }
    if (docs > 0) try entries.append(a, .{ .number = number, .docs = docs });
    const manifest: Manifest = .{
        .generation = generation,
        .next_segment = number + 1,
        .term_bytes = w.options.term_bytes,
        .document_bytes = w.options.document_bytes,
        .id = w.options.id,
        .fields = try Manifest.fieldsOf(a, w.schema),
        .segments = entries.items,
        .format = Manifest.formatOf(w.note_committed),
        .note = if (w.note_committed.len == 0) null else w.note_committed,
    };
    var manifest_bytes: std.Io.Writer.Allocating = .init(a);
    manifest.write(&manifest_bytes.writer) catch return error.OutOfMemory;
    var manifest_name: [Manifest.name_bytes]u8 = undefined;
    pendings[1] = airlock.create(io, dir, Manifest.name(&manifest_name, generation), .{ .temp = .{ .random = temp_prefix } }) catch |err| return created(err);
    made += 1;
    pendings[1].file().writePositionalAll(io, manifest_bytes.written(), 0) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        else => error.WriteFailed,
    };
    // Room for the merged segment, so nothing fails once it is committed.
    try w.live.ensureUnusedCapacity(w.gpa, 1);
    // The number is the merged segment's even if the batch fails: its
    // manifest may be there all the same.
    w.next_segment = number + 1;
    w.unsettled = .merge;
    // A merge of documents all deleted writes no segment: its file is left
    // to the pending's discard.
    try commitPendings(a, io, if (docs > 0) pendings[0..2] else pendings[1..2], w.options.durability);

    // Committed: the writer's state says so before anything can fail.
    w.generation = generation;
    w.unsettled = null;
    const merged: ?Held.Handle = if (docs == 0) null else w.reopened(io, number, docs) catch |err| blk: {
        // The sources stay, holding the same documents: the next commit
        // names them again, and the merged file goes with the next prune.
        passOver(io, err);
        w.reopens_failed += 1;
        break :blk null;
    };
    if (docs > 0 and merged == null) return .{ .generation = generation, .segment = number, .sources = @intCast(chosen.len), .docs = docs };
    var kept: usize = 0;
    for (w.live.items, taken) |*l, gone| {
        if (gone) {
            l.deinit(w.gpa);
            continue;
        }
        w.live.items[kept] = l.*;
        kept += 1;
    }
    w.live.shrinkRetainingCapacity(kept);
    if (merged) |held| w.live.appendAssumeCapacity(.{ .number = number, .docs = docs, .held = held, .committed = true });
    w.prune(io) catch |err| {
        passOver(io, err);
        w.prunes_failed += 1;
    };
    return .{ .generation = generation, .segment = number, .sources = @intCast(chosen.len), .docs = docs };
}

fn created(err: airlock.CreateError) MergeError {
    return switch (err) {
        error.Canceled => error.Canceled,
        else => error.WriteFailed,
    };
}

pub const PruneError = error{ Canceled, ReadFailed, WriteFailed, OutOfMemory };

/// Removes the manifests past the last `keep_commits`, and every segment
/// file none of the kept ones names. The directory is listed once, before
/// anything is removed, and a listing the writer's last commit is not in
/// removes nothing.
fn prune(w: *Writer, io: Io) PruneError!void {
    const dir = w.dir.get();
    var arena: std.heap.ArenaAllocator = .init(w.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var generations: std.ArrayList(u64) = .empty;
    var segment_files: std.ArrayList([]const u8) = .empty;
    {
        const listing = committed.listing(io, dir) catch |err| return switch (err) {
            error.Canceled => error.Canceled,
            error.OutOfMemory => error.OutOfMemory,
            else => error.ReadFailed,
        };
        defer listing.close(io);
        var it = listing.iterate();
        while (it.next(io) catch |err| return pruneListed(err)) |entry| {
            if (Manifest.generationOf(entry.name)) |g| {
                try generations.append(a, g);
            } else if (files.parseName(entry.name) != null) {
                try segment_files.append(a, try a.dupe(u8, entry.name));
            }
        }
    }
    // Newest first.
    const by_generation = try a.alloc(sorting.Key, generations.items.len);
    for (by_generation, generations.items) |*k, g| k.* = .{ g, 0 };
    sorting.rising(by_generation);
    for (generations.items, 0..) |*g, i| g.* = by_generation[by_generation.len - 1 - i][0];
    if (generations.items.len == 0 or generations.items[0] != w.generation) return error.ReadFailed;
    const keep = @min(generations.items.len, w.options.keep_commits);
    // What the kept manifests name: each segment, and its deletions file.
    var named: std.AutoHashMapUnmanaged(files.Named, void) = .empty;
    for (generations.items[0..keep]) |g| {
        const m = committed.manifest(a, io, dir, g, .{ .id = w.options.id, .fields = w.schema, .term_bytes = w.options.term_bytes, .document_bytes = w.options.document_bytes }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.OutOfMemory => return error.OutOfMemory,
            // A kept manifest that cannot be read keeps everything.
            else => return error.ReadFailed,
        };
        for (m.segments) |s| {
            try named.put(a, .{ .segment = s.number, .kind = .segment }, {});
            if (s.deletions) |d| try named.put(a, .{ .segment = s.number, .kind = .deletions, .generation = d.generation }, {});
        }
    }
    var name_buffer: [Manifest.name_bytes]u8 = undefined;
    for (generations.items[keep..]) |g| try removeFile(io, dir, Manifest.name(&name_buffer, g));
    var removed = generations.items.len > keep;
    for (segment_files.items) |name| {
        if (named.contains(files.parseName(name).?)) continue;
        try removeFile(io, dir, name);
        removed = true;
    }
    // The removals made durable together, at the writer's level: one sync
    // of the directory, not one per name.
    if (removed) {
        _ = airlock.syncDir(io, dir, .{ .level = w.options.durability }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return error.WriteFailed,
        };
    }
}

fn pruneListed(err: Io.Dir.Iterator.Error) PruneError {
    return switch (err) {
        error.Canceled => error.Canceled,
        error.SystemResources => error.OutOfMemory,
        else => error.ReadFailed,
    };
}

fn removeFile(io: Io, dir: Io.Dir, name: []const u8) PruneError!void {
    _ = airlock.remove(io, dir, name, .{ .sync = .{ .level = .none } }) catch |err| switch (err) {
        error.FileNotFound => {},
        error.Canceled => return error.Canceled,
        else => return error.WriteFailed,
    };
}
