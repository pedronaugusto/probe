//! What an index's directory holds as committed: its newest manifest, a
//! manifest by its generation, and a segment's deletions as a manifest
//! names them.
//!
//! A file that is not there is `error.NotFound`: a writer removed it after
//! the manifest that named it was read, or the manifest after it was
//! listed. Every other refusal is the file's own (`Corrupt`,
//! `VersionTooOld`, `VersionTooNew`, `SchemaMismatch`) or the read's
//! (`ReadFailed`, `Canceled`).
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");
const Schema = @import("Schema.zig");
const IdKind = @import("ids.zig").Kind;
const Manifest = @import("Manifest.zig");
const bitmap = @import("encoding.zig").bitmap;
const segment = @import("segment.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const files = segment.files;

pub const Error = error{ NotFound, Corrupt, VersionTooOld, VersionTooNew, SchemaMismatch, ReadFailed, Canceled, OutOfMemory };

/// The file an open failed on: the manifest, a segment or a deletions
/// file, by name.
pub const Failed = struct {
    buffer: [max_name_bytes]u8 = undefined,
    len: usize = 0,

    pub const max_name_bytes = @max(files.max_name_bytes, Manifest.name_bytes);

    pub fn name(f: *const Failed) []const u8 {
        return f.buffer[0..f.len];
    }

    fn set(f: ?*Failed, bytes: []const u8) void {
        const out = f orelse return;
        @memcpy(out.buffer[0..bytes.len], bytes);
        out.len = bytes.len;
    }

    /// Names the manifest of `generation`.
    pub fn manifest(f: ?*Failed, generation: u64) void {
        var b: [Manifest.name_bytes]u8 = undefined;
        set(f, Manifest.name(&b, generation));
    }

    /// Names the segment file of `entry`.
    pub fn segmentOf(f: ?*Failed, entry: Manifest.Segment) void {
        var b: [files.max_name_bytes]u8 = undefined;
        set(f, files.name(&b, entry.number, .segment, 0));
    }

    /// Names the deletions file `entry` names.
    pub fn deletionsOf(f: ?*Failed, entry: Manifest.Segment) void {
        var b: [files.max_name_bytes]u8 = undefined;
        set(f, files.name(&b, entry.number, .deletions, entry.deletions.?.generation));
    }
};

/// What a manifest is read against: the ids' kind, the schema, the term
/// length and the document length the reader asks for, and where what
/// differs is told.
pub const Asked = struct {
    id: IdKind,
    fields: []const Schema.Field,
    term_bytes: u16,
    document_bytes: u32,
    mismatch: ?*Manifest.Mismatch = null,
};

/// `dir` opened again to be listed once, which the caller closes. How far a
/// listing has read is kept with the open directory, not with the iterator,
/// so two through one handle move each other: each has a handle of its own.
pub fn listing(io: Io, dir: Io.Dir) Error!Io.Dir {
    return dir.openDir(io, ".", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => error.NotFound,
        error.Canceled => error.Canceled,
        error.SystemResources => error.OutOfMemory,
        else => error.ReadFailed,
    };
}

/// The writer's lock file, there from its first open on.
pub const lock_name = ".lock";

/// What one listing of a directory saw.
pub const Newest = struct {
    /// The newest generation a manifest has, or null where none was seen.
    generation: ?u64 = null,
    /// Whether a writer has opened the directory. One that commits as it is
    /// listed names a manifest where the listing has passed and removes the
    /// one it was to come to, so a listing of such a directory may see none
    /// though there always was one.
    written: bool = false,
};

/// Lists `dir` for its newest manifest.
pub fn newest(io: Io, dir: Io.Dir) Error!Newest {
    const own = try listing(io, dir);
    defer own.close(io);
    var seen: Newest = .{};
    var it = own.iterate();
    while (it.next(io) catch |err| return listed(err)) |entry| {
        if (std.mem.eql(u8, entry.name, lock_name)) seen.written = true;
        const generation = Manifest.generationOf(entry.name) orelse continue;
        if (seen.generation == null or generation > seen.generation.?) seen.generation = generation;
    }
    return seen;
}

/// The manifest of `generation` in `dir`, read on `arena`.
pub fn manifest(arena: Allocator, io: Io, dir: Io.Dir, generation: u64, asked: Asked) Error!Manifest {
    var name_buffer: [Manifest.name_bytes]u8 = undefined;
    const file = dir.openFile(io, Manifest.name(&name_buffer, generation), .{}) catch |err| return opened(err);
    defer file.close(io);
    const bytes = try segment.source.readWhole(io, file, arena);
    return Manifest.parse(arena, .init(bytes), .{
        .generation = generation,
        .id = asked.id,
        .fields = try Manifest.fieldsOf(arena, asked.fields),
        .term_bytes = asked.term_bytes,
        .document_bytes = asked.document_bytes,
        .mismatch = asked.mismatch,
    });
}

/// The deletions `entry` names, read from their file and checked against
/// the count it records, or null when it names none.
pub fn deletions(gpa: Allocator, io: Io, dir: Io.Dir, entry: Manifest.Segment) Error!?bitmap.Bitmap {
    const d = entry.deletions orelse return null;
    var name_buffer: [files.max_name_bytes]u8 = undefined;
    const file = dir.openFile(io, files.name(&name_buffer, entry.number, .deletions, d.generation), .{}) catch |err| return opened(err);
    defer file.close(io);
    const bytes = try segment.source.readWhole(io, file, gpa);
    defer gpa.free(bytes);
    const e: files.Expected = .{ .kind = .deletions, .segment = entry.number };
    const view = bitmap.View.parse((try e.check(.init(bytes))).bytes, entry.docs) catch return error.Corrupt;
    if (view.count() != d.count) return error.Corrupt;
    return try .fromView(gpa, view);
}

fn opened(err: Io.File.OpenError) Error {
    return switch (err) {
        error.FileNotFound => error.NotFound,
        error.Canceled => error.Canceled,
        else => error.ReadFailed,
    };
}

fn listed(err: Io.Dir.Iterator.Error) Error {
    return switch (err) {
        error.Canceled => error.Canceled,
        error.SystemResources => error.OutOfMemory,
        else => error.ReadFailed,
    };
}
