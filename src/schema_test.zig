//! A document type's declaration read as its schema, and numeric values as
//! their columns' integers, in order.
const std = @import("std");
const aegis = @import("aegis");
const probe = @import("probe.zig");

const testing = std.testing;
const expect = @import("shakedown").expect;
const Schema = probe.Schema;

const Entry = struct {
    seq: aegis.id.Id(Entry, u64),
    at: i64,
    level: []const u8,
    message: []const u8,
    note: []const u8 = "",
    host: []const u8 = "",

    pub const probe = .{
        .id = .seq,
        .fields = .{
            .at = .{ .numeric = .{} },
            .level = .{ .keyword = .{ .stored = true } },
            .message = .{ .text = .{ .positions = true, .offsets = true, .analysis = .words_and_identifiers, .bm25 = .{ .k1 = 0.9 } } },
            .note = .{ .text = .{} },
            .host = .{ .keyword = .{ .column = true } },
        },
    };
};

test "a document type's declaration is its schema, its fields in the order declared" {
    const S = Schema.Of(Entry);
    try testing.expectEqualStrings("seq", S.id_field);
    try expect.equal(@as(usize, 5), S.all.len);
    try testing.expectEqualStrings("at", S.all[0].name);
    try expect.equal(Schema.Kind.numeric, S.all[0].kind);
    try expect.equal(Schema.Kind.keyword, S.all[1].kind);
    try testing.expect(S.all[1].stored and !S.all[1].hasColumn());
    try testing.expect(S.all[S.indexOf("host")].hasColumn());
    const message = S.all[S.indexOf("message")];
    try expect.equal(Schema.Kind.text, message.kind);
    try testing.expect(message.positions and message.offsets);
    try expect.equal(Schema.Analysis.words_and_identifiers, message.analysis);
    try testing.expect(!message.stored);
    // BM25's parameters as declared, a missing one at its default.
    try expect.equal(Schema.Bm25{ .k1 = 0.9, .b = 0.75 }, message.bm25);
    try expect.equal(Schema.Bm25{}, S.all[S.indexOf("note")].bm25);
}

const Page = struct {
    path: []const u8,
    body: []const u8,

    pub const probe = .{ .id = .path, .fields = .{ .body = .{ .text = .{} } } };
};

test "an id is an integer, or a text where its field is one" {
    try expect.equal(aegis.id.Id(Entry, u64), probe.Id(Entry));
    try testing.expect(Schema.Of(Entry).id_kind == .integer);
    try expect.equal([]const u8, probe.Id(Page));
    try testing.expect(Schema.Of(Page).id_kind == .text);
}

test "numeric values keep their order as their columns' integers" {
    const values = [_]i64{ std.math.minInt(i64), -5, -1, 0, 1, 7, std.math.maxInt(i64) };
    for (values[0 .. values.len - 1], values[1..]) |a, b| {
        try testing.expect(Schema.columnValue(a) < Schema.columnValue(b));
    }
    try expect.equal(@as(u64, 42), Schema.columnValue(@as(u64, 42)));
    const Count = aegis.units.Count(enum { thing }, u64);
    try expect.equal(@as(u64, 9), Schema.columnValue(Count.fromRaw(9)));
    try expect.equal(u64, Schema.ColumnRepr(aegis.id.Id(Entry, u64)));
    try expect.equal(void, Schema.ColumnRepr(u32));
}

test "a float's column value keeps the order of IEEE 754's total order, and gives the float back" {
    const inf = std.math.inf(f64);
    const least = std.math.floatTrueMin(f64);
    const nan = std.math.nan(f64);
    const values = [_]f64{ -nan, -inf, -std.math.floatMax(f64), -1.5, -1, -least, -0.0, 0.0, least, 1, 1.5, std.math.floatMax(f64), inf, nan };
    for (values[0 .. values.len - 1], values[1..]) |a, b| try testing.expect(Schema.columnValue(a) < Schema.columnValue(b));
    for (values) |v| try expect.equal(@as(u64, @bitCast(v)), @as(u64, @bitCast(try Schema.fromColumn(f64, Schema.columnValue(v)))));
    // By the definition: 1.0 is 0x3ff0..., its sign bit set; -1.0 is
    // 0xbff0..., every bit flipped.
    try expect.equal(@as(u64, 0xbff0_0000_0000_0000), Schema.columnValue(@as(f64, 1)));
    try expect.equal(@as(u64, 0x400f_ffff_ffff_ffff), Schema.columnValue(@as(f64, -1)));
}

test "a boolean is 0 or 1 in its column, and no other number is one" {
    try expect.equal(@as(u64, 0), Schema.columnValue(false));
    try expect.equal(@as(u64, 1), Schema.columnValue(true));
    try expect.equal(true, try Schema.fromColumn(bool, 1));
    try expect.failure(error.Corrupt, Schema.fromColumn(bool, 2));
}

test "a range's bounds take both zeros, and none beside a NaN" {
    const zero = Schema.Bounds.of(f64, 0, 0).?;
    try expect.equal(Schema.columnValue(@as(f64, -0.0)), zero.min);
    try expect.equal(Schema.columnValue(@as(f64, 0.0)), zero.max);
    try expect.equal(null, Schema.Bounds.of(f64, std.math.nan(f64), null));
    try expect.equal(null, Schema.Bounds.of(f64, null, std.math.nan(f64)));
    const open = Schema.Bounds.of(f64, null, null).?;
    try testing.expect(Schema.columnValue(std.math.nan(f64)) > open.max and Schema.columnValue(-std.math.nan(f64)) < open.min);
    try expect.equal(Schema.Bounds{ .min = 0, .max = std.math.maxInt(u64) }, Schema.Bounds.of(i64, null, null).?);
}

const Kept = struct {
    seq: u64,
    price: f64,
    open: bool,
    url: []const u8,
    seen: i64,

    pub const probe = .{ .id = .seq, .fields = .{
        .price = .{ .numeric = .{} },
        .open = .{ .numeric = .{ .stored = true } },
        .url = .{ .stored = .{} },
        .seen = .{ .stored = .{} },
    } };
};

test "a field's values are what its type is, and one only stored has no terms" {
    const S = Schema.Of(Kept);
    const values = [_]Schema.ValueKind{ .float, .boolean, .bytes, .signed };
    for (S.all, values) |f, value| try expect.equal(value, f.value);
    for (S.all[2..]) |f| try testing.expect(f.kind == .stored and f.stored and !f.hasTerms());
    try testing.expect(!S.all[0].stored and S.all[1].stored);
}

const Several = struct {
    seq: u64,
    labels: []const []const u8,
    marks: []const i64,
    grade: ?f64,
    title: ?[]const u8,
    raw: []const u8,

    pub const probe = .{ .id = .seq, .fields = .{
        .labels = .{ .keyword = .{} },
        .marks = .{ .numeric = .{} },
        .grade = .{ .numeric = .{} },
        .title = .{ .text = .{} },
        .raw = .{ .stored = .{} },
    } };
};

test "a field's type says how many values a document has in it" {
    const S = Schema.Of(Several);
    const arities = [_]Schema.Arity{ .many, .many, .optional, .optional, .one };
    const values = [_]Schema.ValueKind{ .bytes, .signed, .float, .bytes, .bytes };
    for (S.all, arities, values) |f, arity, value| {
        try expect.equal(arity, f.arity);
        try expect.equal(value, f.value);
        try expect.equal(arity != .one, f.keepsPresence());
    }
    try expect.equal([]const u8, Schema.ElementOf([]const u8));
    try expect.equal([]const u8, Schema.ElementOf([]const []const u8));
    try expect.equal(f64, Schema.ElementOf(?f64));
}
