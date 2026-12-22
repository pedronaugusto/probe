//! What names a document: its place in its segment, which probe gives it,
//! and the id the program gives it.
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");
const aegis = @import("aegis");

/// The domain of `DocId`: places in one segment.
pub const SegmentDocs = struct {};

/// A document's place in its segment, from 0. Which segment it is of is
/// checked where it is used: a doc id never indexes another segment's
/// columns.
pub const DocId = aegis.handle.Index(SegmentDocs, u32);

/// The id documents of type `Doc` are named by, which `delete` takes and a
/// hit carries: `aegis.id.Id(Doc, u64)`, or `[]const u8` where the id field
/// is one. It reads the type of that field, so the field itself is declared
/// as `u64` or `aegis.id.Id(Doc, u64)`, never as this.
pub fn Id(comptime Doc: type) type {
    return if (@FieldType(Doc, @tagName(Doc.probe.id)) == []const u8) []const u8 else aegis.id.Id(Doc, u64);
}

/// What an index's ids are, as its manifest and each segment's ids section
/// record it. Its values are the files'.
pub const Kind = enum(u8) {
    /// A `u64` each.
    integer = 0,
    /// A text each, any bytes.
    text = 1,
};

/// A document's id as its segment holds it.
pub const Key = union(Kind) {
    integer: u64,
    text: []const u8,

    pub fn eql(a: Key, b: Key) bool {
        return switch (a) {
            .integer => |n| b == .integer and b.integer == n,
            .text => |t| b == .text and std.mem.eql(u8, b.text, t),
        };
    }

    /// The bytes a segment's map of ids knows `k` by, which order as the
    /// ids do: an integer's eight, big endian, written into `buffer`, or
    /// the text itself.
    pub fn bytes(k: Key, buffer: *[8]u8) []const u8 {
        switch (k) {
            .integer => |n| {
                std.mem.writeInt(u64, buffer, n, .big);
                return buffer;
            },
            .text => |t| return t,
        }
    }
};
