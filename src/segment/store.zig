//! A segment's stored fields: for each document, the values of the fields
//! the schema stores, in blocks of about 16 KiB each compressed with LZ4
//! (warp), so a document is read by decompressing one block. The blocks
//! are written as they close, then their table; the table is held in
//! memory, and a block is read from the `Source` when a document of it is
//! asked for.
//!
//! A document's values, in the order of the stored fields: bytes as their
//! length and themselves, a number as its column value, each a varint. A
//! field that may have none or several has the count of its values first, a
//! varint. The store's section:
//!
//!     data         the blocks, each an LZ4 block
//!     table        per block: its first document and its length decoded,
//!                  u32 each, then where it starts in the data, u64, and
//!                  its length there, u32, little endian
//!     blocks       their count, u32 little endian
//!     check        the CRC-32C of the table and the count, u32 little
//!                  endian, so the table is checked whole when it is read
//!
//! What is read is checked: the table (its CRC-32C, first documents
//! rising from zero, the blocks contiguous in the data and filling it, each
//! no longer decoded than the caller's bound nor longer compressed than its
//! decoding allows), a block's decoded length, and each value inside it.
//! Bytes that break a rule are `error.Corrupt`.
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");
const aegis = @import("aegis");
const warp = @import("warp");
const Schema = @import("../Schema.zig");
const varint = @import("../encoding/varint.zig");
const source_mod = @import("source.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Source = source_mod.Source;

pub const Error = source_mod.Error;

/// A block is closed once it holds this much.
pub const block_bytes = 16 * 1024;

/// The most text a document may hold, whatever its limits say: a block is
/// what LZ4 takes as one, 2 GiB, and a document's values are in one block.
pub const max_document_bytes = 2 * 1024 * 1024 * 1024 - 1024 * 1024;

/// The most a block decodes to in a store of documents of `schema` that
/// hold at most `document_bytes` of text each: a block still short of
/// `block_bytes` and the document that closes it, each of its values with
/// the varint of its length, or as one, and the count of a field's that may
/// have none or several. A document of several counts `value_bytes` more
/// for each in what it holds.
pub fn maxBlock(schema: []const Schema.Field, document_bytes: u32) u32 {
    var values: u64 = 0;
    for (schema) |f| if (f.stored) {
        values += if (f.arity == .one) 1 else 2;
    };
    const most = (block_bytes - 1) + @as(u64, @min(document_bytes, max_document_bytes)) + values * varint.max_bytes;
    return @intCast(@min(most, std.math.maxInt(u32)));
}

/// What a value takes beside its bytes, at most.
pub const value_bytes = varint.max_bytes;

const entry_bytes = 20;

/// A stored value.
pub const Value = union(enum) {
    bytes: []const u8,
    numeric: u64,
    /// Those of a field that may have none or several.
    many: Many,
};

/// The values of a field that may have none or several, as the store holds
/// them.
pub const Many = struct {
    count: u64,
    /// The values, each as it is written.
    raw: []const u8,

    /// The values in turn, of a field whose values are `kind`.
    pub fn each(m: Many, kind: Schema.ValueKind) Each {
        return .{ .raw = m.raw, .kind = kind, .left = m.count };
    }

    pub const Each = struct {
        raw: []const u8,
        kind: Schema.ValueKind,
        left: u64,
        at: usize = 0,

        pub fn next(e: *Each) Error!?Value {
            if (e.left == 0) return null;
            e.left -= 1;
            return try readOne(e.raw, &e.at, e.kind);
        }
    };
};

/// Appends one value to `out` as the store holds it: bytes or a number.
pub fn append(gpa: Allocator, out: *std.ArrayList(u8), value: Value) Allocator.Error!void {
    switch (value) {
        .bytes => |b| {
            try varint.append(gpa, out, b.len);
            try out.appendSlice(gpa, b);
        },
        .numeric => |n| try varint.append(gpa, out, n),
        .many => |m| {
            try varint.append(gpa, out, m.count);
            try out.appendSlice(gpa, m.raw);
        },
    }
}

/// The store being written, a document at a time.
pub const Writer = struct {
    gpa: Allocator,
    compressor: warp.lz4.Compressor,
    /// The block being gathered, its first document, and the documents so far.
    raw: std.ArrayList(u8) = .empty,
    first: u32 = 0,
    docs: u32 = 0,
    table: std.ArrayList(u8) = .empty,
    /// The blocks closed and not yet taken, and the data's bytes before them.
    data: std.ArrayList(u8) = .empty,
    taken_bytes: u64 = 0,
    blocks: u32 = 0,

    pub fn init(gpa: Allocator) Allocator.Error!Writer {
        return .{ .gpa = gpa, .compressor = try .init(gpa, .{}) };
    }

    pub fn deinit(w: *Writer) void {
        w.raw.deinit(w.gpa);
        w.table.deinit(w.gpa);
        w.data.deinit(w.gpa);
        w.compressor.deinit();
    }

    /// The next document's stored values, in the order of the stored
    /// fields. One that fails leaves the store as it was.
    pub fn add(w: *Writer, values: []const Value) Allocator.Error!void {
        const before = w.raw.items.len;
        errdefer w.raw.shrinkRetainingCapacity(before);
        for (values) |v| try append(w.gpa, &w.raw, v);
        w.docs += 1;
        errdefer w.docs -= 1;
        if (w.raw.items.len >= block_bytes) try w.close();
    }

    /// Compresses the block gathered so far, if it holds a document. One
    /// that fails leaves the block to be gathered on.
    pub fn close(w: *Writer) Allocator.Error!void {
        if (w.docs == w.first) return;
        aegis.assert.invariant(w.raw.items.len <= std.math.maxInt(u32), "a block decodes to less than 4 GiB");
        const start = w.taken_bytes + w.data.items.len;
        try w.table.ensureUnusedCapacity(w.gpa, entry_bytes);
        try w.data.ensureUnusedCapacity(w.gpa, warp.lz4.blockBound(w.raw.items.len));
        const len = w.compressor.compressBlock(w.raw.items, w.data.unusedCapacitySlice(), .{}) catch aegis.assert.never("an output of blockBound bytes always holds the block");
        w.data.items.len += len;
        var entry: [entry_bytes]u8 = undefined;
        std.mem.writeInt(u32, entry[0..4], w.first, .little);
        std.mem.writeInt(u32, entry[4..8], @intCast(w.raw.items.len), .little);
        std.mem.writeInt(u64, entry[8..16], start, .little);
        std.mem.writeInt(u32, entry[16..20], @intCast(len), .little);
        w.table.appendSliceAssumeCapacity(&entry);
        w.blocks += 1;
        w.first = w.docs;
        w.raw.clearRetainingCapacity();
    }

    /// The blocks closed since the last `take`, in order, to write out
    /// before the next ones.
    pub fn ready(w: *const Writer) []const u8 {
        return w.data.items;
    }

    /// Lets the blocks `ready` gave go, written.
    pub fn take(w: *Writer) void {
        w.taken_bytes += w.data.items.len;
        w.data.clearRetainingCapacity();
    }

    /// Appends to `out` what is left of the store's section after the
    /// blocks `take` let go: the last blocks, the table, its count and its
    /// check.
    pub fn finish(w: *Writer, out: *std.ArrayList(u8)) Allocator.Error!void {
        try w.close();
        try out.appendSlice(w.gpa, w.data.items);
        try w.appendTable(out);
    }

    /// Appends to `out` what comes after the blocks, every one closed: the
    /// table, its count and its check.
    pub fn appendTable(w: *const Writer, out: *std.ArrayList(u8)) Allocator.Error!void {
        const start = out.items.len;
        try out.appendSlice(w.gpa, w.table.items);
        var tail: [8]u8 = undefined;
        std.mem.writeInt(u32, tail[0..4], w.blocks, .little);
        try out.appendSlice(w.gpa, tail[0..4]);
        std.mem.writeInt(u32, tail[4..8], warp.crc32c(0, out.items[start..]), .little);
        try out.appendSlice(w.gpa, tail[4..8]);
    }
};

/// The bytes after the table: the count of blocks and the check.
const trailer_bytes = 8;

/// One block's place in the table.
const Entry = struct {
    first: u32,
    raw: u32,
    start: u64,
    len: u32,
};

/// A store read back: its table held, its blocks read from the source a
/// block at a time.
pub const Store = struct {
    docs: u32,
    fields: []const Schema.Field,
    blocks: u32,
    /// The table, its count and its check, as read: the section's last
    /// bytes.
    table: []const u8,
    source: Source,
    /// The blocks' bytes, from the section's start.
    data_len: u64,

    /// The store in `source`, a store's section, for `docs` documents of
    /// `schema`, each block decoding to at most `max_block` bytes: its
    /// table read on `io` into memory from `gpa`, and checked whole.
    pub fn parse(gpa: Allocator, io: Io, source: Source, docs: u32, schema: []const Schema.Field, max_block: u32) (Error || Allocator.Error)!Store {
        const len = source.len();
        if (len < trailer_bytes) return error.Corrupt;
        var tail: [trailer_bytes]u8 = undefined;
        try source.read(io, len - trailer_bytes, &tail);
        const blocks = std.mem.readInt(u32, tail[0..4], .little);
        if (blocks > docs) return error.Corrupt;
        const table_len = @as(u64, blocks) * entry_bytes;
        if (table_len > len - trailer_bytes) return error.Corrupt;
        const data_len = len - trailer_bytes - table_len;
        const held = try source.alloc(io, gpa, data_len, table_len + trailer_bytes);
        errdefer gpa.free(held);
        const checked = held[0..@intCast(table_len + 4)];
        if (std.mem.readInt(u32, held[checked.len..][0..4], .little) != warp.crc32c(0, checked)) return error.Corrupt;
        const s: Store = .{ .docs = docs, .fields = schema, .blocks = blocks, .table = held, .source = source, .data_len = data_len };
        var expected: u64 = 0;
        var before: ?u32 = null;
        for (0..blocks) |b| {
            const e = s.entry(@intCast(b));
            if (if (before) |f| e.first <= f else e.first != 0) return error.Corrupt;
            if (e.first >= docs or e.raw > max_block or e.len > warp.lz4.blockBound(max_block)) return error.Corrupt;
            if (e.start != expected) return error.Corrupt;
            expected += e.len;
            if (expected > data_len) return error.Corrupt;
            before = e.first;
        }
        if (expected != data_len or (blocks == 0) != (docs == 0)) return error.Corrupt;
        return s;
    }

    pub fn deinit(s: *Store, gpa: Allocator) void {
        gpa.free(s.table);
        s.* = undefined;
    }

    fn entry(s: Store, block: u32) Entry {
        const e = s.table[@as(usize, block) * entry_bytes ..][0..entry_bytes];
        return .{
            .first = std.mem.readInt(u32, e[0..4], .little),
            .raw = std.mem.readInt(u32, e[4..8], .little),
            .start = std.mem.readInt(u64, e[8..16], .little),
            .len = std.mem.readInt(u32, e[16..20], .little),
        };
    }

    /// A block decoded: the documents it holds, from `first` to before
    /// `end`.
    pub const Block = struct { first: u32, end: u32 };

    /// Block `block` read on `io` into `compressed` as it is in the store,
    /// and decoded into `raw`, for reading a store in order (a merge). Its
    /// documents' values are read from `raw` by `values`, in turn.
    pub fn readBlock(s: Store, io: Io, gpa: Allocator, b: u32, compressed: *std.ArrayList(u8), raw: *std.ArrayList(u8)) (Error || Allocator.Error)!Block {
        aegis.assert.invariant(b < s.blocks, "a block of the store");
        const e = s.entry(b);
        try compressed.resize(gpa, e.len);
        try s.source.read(io, e.start, compressed.items);
        try raw.resize(gpa, e.raw);
        errdefer raw.clearRetainingCapacity();
        const decoded = warp.lz4.decompressBlock(compressed.items, raw.items, .{}) catch return error.Corrupt;
        if (decoded.out_len != e.raw) return error.Corrupt;
        return .{ .first = e.first, .end = if (b + 1 < s.blocks) s.entry(b + 1).first else s.docs };
    }

    /// The next document's values in a decoded block `raw`, from `at`, one
    /// per stored field, into `out`.
    pub fn values(s: Store, raw: []const u8, at: *usize, out: []Value) Error!void {
        var slot: usize = 0;
        for (s.fields) |f| {
            if (!f.stored) continue;
            out[slot] = try readValue(raw, at, f);
            slot += 1;
        }
    }

    /// `doc`'s stored values, one per stored field, in `out`, its block read
    /// on `io`; the bytes ones point into `buffer`, which holds the decoded
    /// block afterwards.
    pub fn read(s: Store, io: Io, gpa: Allocator, doc: u32, buffer: *std.ArrayList(u8), out: []Value) (Error || Allocator.Error)!void {
        aegis.assert.invariant(doc < s.docs, "a doc id is below the segment's documents");
        var slots: usize = 0;
        for (s.fields) |f| slots += @intFromBool(f.stored);
        aegis.assert.invariant(out.len == slots, "a value for each stored field");
        // The last block whose first document is at or before `doc`.
        var lo: u32 = 0;
        var hi: u32 = s.blocks;
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            if (s.entry(mid).first <= doc) lo = mid else hi = mid;
        }
        const e = s.entry(lo);
        const end_doc = if (lo + 1 < s.blocks) s.entry(lo + 1).first else s.docs;
        // The compressed block is read in after the room for its decoding,
        // then the buffer is cut to the decoded block.
        try buffer.resize(gpa, @as(usize, e.raw) + e.len);
        // A refused block leaves the buffer empty.
        errdefer buffer.clearRetainingCapacity();
        const compressed = buffer.items[e.raw..];
        try s.source.read(io, e.start, compressed);
        const decoded = warp.lz4.decompressBlock(compressed, buffer.items[0..e.raw], .{}) catch return error.Corrupt;
        if (decoded.out_len != e.raw) return error.Corrupt;
        buffer.shrinkRetainingCapacity(e.raw);
        var at: usize = 0;
        var d = e.first;
        while (d < end_doc) : (d += 1) {
            var slot: usize = 0;
            for (s.fields) |f| {
                if (!f.stored) continue;
                const value = try readValue(buffer.items, &at, f);
                if (d == doc) out[slot] = value;
                slot += 1;
            }
        }
        if (at != buffer.items.len) return error.Corrupt;
    }
};

/// What a document has in the field `f`: its value, or its values where it
/// may have none or several, each checked to lie in `raw`.
fn readValue(raw: []const u8, at: *usize, f: Schema.Field) Error!Value {
    if (f.arity == .one) return readOne(raw, at, f.value);
    // A value takes a byte at least.
    const count = try varint.readAtMost(raw, at, if (f.arity == .optional) 1 else raw.len);
    const start = at.*;
    for (0..@intCast(count)) |_| _ = try readOne(raw, at, f.value);
    return .{ .many = .{ .count = count, .raw = raw[start..at.*] } };
}

fn readOne(raw: []const u8, at: *usize, kind: Schema.ValueKind) Error!Value {
    return switch (kind) {
        .bytes => .{ .bytes = try varint.readBytes(raw, at) },
        .unsigned, .signed, .float, .boolean => .{ .numeric = try varint.read(raw, at) },
    };
}
