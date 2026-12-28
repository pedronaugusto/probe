//! A numeric field's column in a segment: every document's value, as its
//! column's `u64` (`Schema.columnValue`), in blocks of 128, each with its
//! least and greatest value so a range can pass a block whole. A field of
//! several values has two (`Values`): where each document's values start,
//! and the values end to end.
//!
//! The bytes of one column:
//!
//!     headers     per block: its least value, its greatest, and where its
//!                 data starts in the data, u64 each, little endian
//!     data        per block: a bits byte; for 0 to 32, each value's
//!                 distance from the least packed to that many bits
//!                 (`bitpack`), the short last block padded with zeros; for
//!                 64, the 128 values themselves, u64 little endian
//!
//! A column is read through a cursor that holds one block decoded. What it
//! reads is checked: a block's data inside the bytes, its values inside its
//! least and greatest. Bytes that break a rule are `error.Corrupt`.
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");
const aegis = @import("aegis");
const bitpack = @import("../encoding/bitpack.zig");

const Allocator = std.mem.Allocator;
const block_len = bitpack.block_len;

pub const Error = error{Corrupt};

const header_bytes = 24;
const raw_bits = 64;

fn blocksOf(values: usize) usize {
    return values / block_len + @intFromBool(values % block_len != 0);
}

/// A block's least and greatest value.
pub const Bounds = struct {
    min: u64,
    max: u64,
};

/// Appends the column of `values` to `out`.
pub fn write(gpa: Allocator, out: *std.ArrayList(u8), values: []const u64) Allocator.Error!void {
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    var at: usize = 0;
    while (at < values.len) : (at += block_len) {
        const block = values[at..@min(at + block_len, values.len)];
        const min = std.mem.min(u64, block);
        const max = std.mem.max(u64, block);
        var header: [header_bytes]u8 = undefined;
        std.mem.writeInt(u64, header[0..8], min, .little);
        std.mem.writeInt(u64, header[8..16], max, .little);
        std.mem.writeInt(u64, header[16..24], data.items.len, .little);
        try out.appendSlice(gpa, &header);
        if (max - min <= std.math.maxInt(u32)) {
            var deltas: [block_len]u32 = @splat(0);
            for (block, deltas[0..block.len]) |v, *d| d.* = @intCast(v - min);
            var packed_bytes: [bitpack.max_block_bytes]u8 = undefined;
            const bits = bitpack.bitsFor(&deltas);
            bitpack.pack(&deltas, bits, &packed_bytes);
            try data.append(gpa, bits);
            try data.appendSlice(gpa, packed_bytes[0..bitpack.packedBytes(bits)]);
        } else {
            try data.append(gpa, raw_bits);
            for (0..block_len) |i| {
                var raw: [8]u8 = undefined;
                std.mem.writeInt(u64, &raw, if (i < block.len) block[i] else min, .little);
                try data.appendSlice(gpa, &raw);
            }
        }
    }
    try out.appendSlice(gpa, data.items);
}

/// A column read back, borrowing its bytes.
pub const Column = struct {
    /// Its values.
    len: usize,
    headers: []const u8,
    data: []const u8,

    /// The column of `len` values that `bytes` hold, exactly.
    pub fn parse(bytes: []const u8, len: u64) Error!Column {
        // A block takes a header at least, so a length no bytes could hold
        // is refused before it is multiplied.
        const most = (bytes.len / header_bytes) * @as(u64, block_len);
        if (len > most) return error.Corrupt;
        const count: usize = @intCast(len);
        const header_len = blocksOf(count) * header_bytes;
        const c: Column = .{ .len = count, .headers = bytes[0..header_len], .data = bytes[header_len..] };
        // Each block's data starts where the one before ends.
        var expected: u64 = 0;
        for (0..blocksOf(count)) |b| {
            const h = c.headers[b * header_bytes ..][0..header_bytes];
            if (std.mem.readInt(u64, h[0..8], .little) > std.mem.readInt(u64, h[8..16], .little)) return error.Corrupt;
            if (std.mem.readInt(u64, h[16..24], .little) != expected) return error.Corrupt;
            if (expected >= c.data.len) return error.Corrupt;
            const bits = c.data[@intCast(expected)];
            const packed_len: usize = if (bits == raw_bits) block_len * 8 else if (bits <= bitpack.max_bits) bitpack.packedBytes(@intCast(bits)) else return error.Corrupt;
            expected += 1 + packed_len;
            if (expected > c.data.len) return error.Corrupt;
        }
        if (expected != c.data.len) return error.Corrupt;
        return c;
    }

    /// The bounds of block `block`: of values `block * 128` on.
    pub fn bounds(c: Column, block: usize) Bounds {
        const h = c.headers[block * header_bytes ..][0..header_bytes];
        return .{ .min = std.mem.readInt(u64, h[0..8], .little), .max = std.mem.readInt(u64, h[8..16], .little) };
    }

    /// The column's blocks.
    pub fn blocks(c: Column) usize {
        return blocksOf(c.len);
    }
};

/// A column's values read a block at a time.
pub const Cursor = struct {
    column: Column,
    block: ?usize = null,
    values: [block_len]u64 = undefined,

    pub fn init(column: Column) Cursor {
        return .{ .column = column };
    }

    /// Value `i`, a document's in a column of one each; `i` is below the
    /// column's values.
    pub fn get(c: *Cursor, i: usize) Error!u64 {
        aegis.assert.invariant(i < c.column.len, "a value is one of its column's");
        const block = i / block_len;
        if (c.block != block) try c.load(block);
        return c.values[i % block_len];
    }

    fn load(c: *Cursor, block: usize) Error!void {
        c.block = null;
        const b = c.column.bounds(block);
        const h = c.column.headers[block * header_bytes ..][0..header_bytes];
        const at: usize = @intCast(std.mem.readInt(u64, h[16..24], .little));
        const bits = c.column.data[at];
        if (bits == raw_bits) {
            for (&c.values, 0..) |*v, i| v.* = std.mem.readInt(u64, c.column.data[at + 1 + i * 8 ..][0..8], .little);
            for (c.values[0..lenOf(c.column.len, block)]) |v| if (v < b.min or v > b.max) return error.Corrupt;
        } else {
            var deltas: [block_len]u32 = undefined;
            bitpack.unpack(c.column.data[at + 1 ..][0..bitpack.packedBytes(@intCast(bits))], @intCast(bits), &deltas);
            for (&c.values, deltas) |*v, d| {
                v.* = std.math.add(u64, b.min, d) catch return error.Corrupt;
            }
            for (c.values[0..lenOf(c.column.len, block)]) |v| if (v > b.max) return error.Corrupt;
        }
        c.block = block;
    }
};

fn lenOf(values: usize, block: usize) usize {
    return @min(block_len, values - block * block_len);
}

/// Where a document's values are in its field's column: from `from` to
/// before `to`.
pub const Span = struct { from: usize, to: usize };

/// A field's values by document, read back.
pub const Values = struct {
    column: Column,
    /// Of a field of several values: where each document's start in
    /// `column`, and after them where the last's end.
    starts: ?Column = null,

    /// The values of `docs` documents of a field of several, whose starts
    /// `starts` holds and values `values`: the starts rise from 0, checked
    /// here, so every span lies in the column.
    pub fn parse(starts: []const u8, values: []const u8, docs: u32) Error!Values {
        const s: Column = try .parse(starts, @as(u64, docs) + 1);
        var cursor: Cursor = .init(s);
        var before = try cursor.get(0);
        if (before != 0) return error.Corrupt;
        for (1..s.len) |i| {
            const start = try cursor.get(i);
            if (start < before) return error.Corrupt;
            before = start;
        }
        return .{ .column = try .parse(values, before), .starts = s };
    }
};

/// A field's values read a document at a time.
pub const ValuesCursor = struct {
    column: Cursor,
    starts: ?Cursor,

    pub fn init(values: Values) ValuesCursor {
        return .{ .column = .init(values.column), .starts = if (values.starts) |s| .init(s) else null };
    }

    /// Where `doc`'s values are; `doc` is below the segment's documents. A
    /// field that may lack a value has one here that stands for none.
    pub fn span(c: *ValuesCursor, doc: u32) Error!Span {
        const i: usize = doc;
        const s = if (c.starts) |*s| s else return .{ .from = i, .to = i + 1 };
        // The starts were checked whole when the segment was opened.
        const from: usize = @intCast(try s.get(i));
        return .{ .from = from, .to = @intCast(try s.get(i + 1)) };
    }

    /// `doc`'s least value, or its greatest; null when it has none.
    pub fn extreme(c: *ValuesCursor, doc: u32, which: enum { least, greatest }) Error!?u64 {
        const at = try c.span(doc);
        if (at.from == at.to) return null;
        var out = try c.column.get(at.from);
        for (at.from + 1..at.to) |i| {
            const v = try c.column.get(i);
            out = if (which == .least) @min(out, v) else @max(out, v);
        }
        return out;
    }
};
