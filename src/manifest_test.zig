//! The manifest against its rules: any manifest that keeps them reads back
//! as written, each rule broken is refused with its error, names and
//! generations map one to one, and any bytes are refused or read as a
//! manifest that keeps every rule.
const std = @import("std");
const shakedown = @import("shakedown");
const Manifest = @import("Manifest.zig");
const IdKind = @import("ids.zig").Kind;

const testing = std.testing;
const expect = @import("shakedown").expect;
const gen = shakedown.gen;

const schema = [_]Manifest.Field{
    .{ .name = "message", .kind = .text, .positions = true, .offsets = true, .analysis = "words_and_identifiers" },
    .{ .name = "level", .kind = .keyword, .stored = true },
    .{ .name = "at", .kind = .numeric, .value = .signed, .stored = true },
};

fn expectedOf(m: Manifest) Manifest.Expected {
    return .{ .generation = m.generation, .id = m.id, .fields = m.fields, .term_bytes = m.term_bytes, .document_bytes = m.document_bytes };
}

/// A manifest that keeps every rule, its segments in `buffer`.
fn manifestOf(s: *shakedown.Source, buffer: []Manifest.Segment) Manifest {
    const generation = if (gen.boolean(s)) gen.intRange(s, u64, 0, Manifest.last_number) else gen.intRange(s, u64, 0, 9);
    const count = gen.intRange(s, usize, 0, buffer.len);
    var number: u64 = gen.intRange(s, u64, 0, 3);
    for (buffer[0..count]) |*segment| {
        const docs = if (gen.boolean(s)) gen.int(s, u32) else gen.intRange(s, u32, 1, 5);
        segment.* = .{ .number = number, .docs = @max(docs, 1) };
        if (segment.docs > 1 and gen.boolean(s)) segment.deletions = .{
            .generation = gen.intRange(s, u64, 0, generation),
            .count = gen.intRange(s, u32, 1, segment.docs - 1),
        };
        number += gen.intRange(s, u64, 1, 1000);
    }
    const note = ([_]?[]const u8{ null, "\x00\xff", "offset 12", null })[gen.intRange(s, usize, 0, 3)];
    return .{
        .format = Manifest.formatOf(note orelse ""),
        .note = note,
        .generation = generation,
        .next_segment = number + gen.intRange(s, u64, 0, 3),
        .term_bytes = gen.intRange(s, u16, 1, 255),
        .document_bytes = gen.int(s, u32),
        .id = gen.enumValue(s, IdKind),
        .fields = schema[0..gen.intRange(s, usize, 0, schema.len)],
        .segments = buffer[0..count],
    };
}

fn written(gpa: std.mem.Allocator, m: Manifest) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try m.write(&out.writer);
    return out.toOwnedSlice();
}

fn expectSame(want: Manifest, got: Manifest) !void {
    try expect.equal(want.format, got.format);
    try expect.equal(want.generation, got.generation);
    try expect.equal(want.next_segment, got.next_segment);
    try expect.equal(want.term_bytes, got.term_bytes);
    try expect.equal(want.document_bytes, got.document_bytes);
    try expect.equal(want.id, got.id);
    try expect.equal(want.note == null, got.note == null);
    if (want.note) |note| try testing.expectEqualStrings(note, got.note.?);
    try expect.equal(want.fields.len, got.fields.len);
    for (want.fields, got.fields) |w, g| {
        try testing.expectEqualStrings(w.name, g.name);
        try testing.expectEqualStrings(w.analysis, g.analysis);
        try expect.equal(withoutNames(w), withoutNames(g));
    }
    try expect.equalSlices(Manifest.Segment, want.segments, got.segments);
}

fn roundTrip(_: void, case: *shakedown.Case) anyerror!void {
    var segments: [12]Manifest.Segment = undefined;
    const m = manifestOf(case.source, &segments);
    const bytes = try written(testing.allocator, m);
    defer testing.allocator.free(bytes);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try expectSame(m, try Manifest.parse(arena.allocator(), .init(bytes), expectedOf(m)));
}

test "a manifest that keeps every rule reads back as written" {
    try shakedown.check(testing.allocator, {}, roundTrip, .{ .seed = 0x6d616e69, .cases = 500 });
}

const Broken = enum { generation, term_bytes, document_bytes, id, fields, field, format, older, newer, order, number, last, empty, none_deleted, all_deleted, later_deletions };

fn breaks(_: void, case: *shakedown.Case) anyerror!void {
    const s = case.source;
    var segments: [12]Manifest.Segment = undefined;
    var m = manifestOf(s, &segments);
    var mismatch: Manifest.Mismatch = .{};
    var expected = expectedOf(m);
    expected.mismatch = &mismatch;
    var other_fields: [schema.len]Manifest.Field = undefined;
    const broken = gen.enumValue(s, Broken);
    const want: Manifest.ParseError = switch (broken) {
        .generation => blk: {
            m.generation +%= gen.intRange(s, u64, 1, 5);
            break :blk error.Corrupt;
        },
        .term_bytes => blk: {
            m.term_bytes = if (m.term_bytes == 255) 1 else m.term_bytes + 1;
            break :blk error.SchemaMismatch;
        },
        .document_bytes => blk: {
            m.document_bytes +%= gen.intRange(s, u32, 1, 5);
            break :blk error.SchemaMismatch;
        },
        .id => blk: {
            m.id = if (m.id == .integer) .text else .integer;
            break :blk error.SchemaMismatch;
        },
        .fields => blk: {
            // Any other count of the same fields.
            const other = (m.fields.len + gen.intRange(s, usize, 1, schema.len)) % (schema.len + 1);
            m.fields = schema[0..other];
            break :blk error.SchemaMismatch;
        },
        .field => blk: {
            if (m.fields.len == 0) return;
            @memcpy(other_fields[0..m.fields.len], m.fields);
            const f = &other_fields[gen.intRange(s, usize, 0, m.fields.len - 1)];
            switch (gen.intRange(s, u8, 0, 7)) {
                0 => f.name = "renamed",
                1 => f.kind = if (f.kind == .text) .keyword else .text,
                2 => f.stored = !f.stored,
                3 => f.positions = !f.positions,
                4 => f.arity = if (f.arity == .many) .one else .many,
                6 => f.column = !f.column,
                5 => f.value = if (f.value == .signed) .float else .signed,
                else => f.analysis = if (std.mem.eql(u8, f.analysis, "words")) "chain(words, casefold)" else "words",
            }
            m.fields = other_fields[0..m.fields.len];
            break :blk error.SchemaMismatch;
        },
        .format => blk: {
            m.format = 0;
            break :blk error.Corrupt;
        },
        .older => blk: {
            m.format = gen.intRange(s, u16, 1, Manifest.plain_format - 1);
            break :blk error.VersionTooOld;
        },
        .newer => blk: {
            m.format = gen.intRange(s, u16, Manifest.noted_format + 1, std.math.maxInt(u16));
            break :blk error.VersionTooNew;
        },
        .order => blk: {
            if (m.segments.len < 2) return;
            const i = gen.intRange(s, usize, 1, m.segments.len - 1);
            segments[i].number = segments[i - 1].number - gen.intRange(s, u64, 0, @min(segments[i - 1].number, 3));
            break :blk error.Corrupt;
        },
        .number => blk: {
            if (m.segments.len == 0) return;
            m.next_segment = segments[m.segments.len - 1].number - gen.intRange(s, u64, 0, @min(segments[m.segments.len - 1].number, 2));
            break :blk error.Corrupt;
        },
        .last => blk: {
            // Too near the end of a u64 for a writer to count on from.
            const past = gen.intRange(s, u64, Manifest.last_number + 1, std.math.maxInt(u64));
            if (gen.boolean(s)) {
                m.generation = past;
                expected.generation = past;
            } else m.next_segment = past;
            break :blk error.Corrupt;
        },
        .empty => blk: {
            if (m.segments.len == 0) return;
            const i = gen.intRange(s, usize, 0, m.segments.len - 1);
            segments[i] = .{ .number = segments[i].number, .docs = 0 };
            break :blk error.Corrupt;
        },
        .none_deleted, .all_deleted, .later_deletions => blk: {
            if (m.segments.len == 0) return;
            const segment = &segments[gen.intRange(s, usize, 0, m.segments.len - 1)];
            segment.deletions = switch (broken) {
                .none_deleted => .{ .generation = 0, .count = 0 },
                .all_deleted => .{ .generation = 0, .count = segment.docs + gen.intRange(s, u32, 0, @min(std.math.maxInt(u32) - segment.docs, 2)) },
                else => .{ .generation = m.generation + 1, .count = 1 },
            };
            if (broken == .later_deletions and segment.docs == 1) return;
            break :blk error.Corrupt;
        },
    };
    const bytes = try written(testing.allocator, m);
    defer testing.allocator.free(bytes);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try expect.failure(want, Manifest.parse(arena.allocator(), .init(bytes), expected));
    if (want == error.SchemaMismatch) try expectMismatch(mismatch, m, expected);
}

/// The mismatch names the ids' kind, or else the first field, by place, that
/// `recorded` and `asked` hold otherwise or one of them alone, or else the
/// term length, or else the document length.
fn expectMismatch(got: Manifest.Mismatch, recorded: Manifest, asked: Manifest.Expected) !void {
    if (recorded.id != asked.id) return expect.equal(Manifest.Mismatch.What{ .id = .{ .recorded = recorded.id, .asked = asked.id } }, got.what);
    const fields = @min(recorded.fields.len, asked.fields.len);
    for (0..fields + 1) |place| {
        const r: ?Manifest.Field = if (place < recorded.fields.len) recorded.fields[place] else null;
        const a: ?Manifest.Field = if (place < asked.fields.len) asked.fields[place] else null;
        if (r == null and a == null) break;
        if (r != null and a != null and std.mem.eql(u8, r.?.name, a.?.name) and std.mem.eql(u8, r.?.analysis, a.?.analysis) and std.meta.eql(withoutNames(r.?), withoutNames(a.?))) continue;
        const f = got.what.field;
        try expect.equal(place, f.place);
        try expect.equal(r == null, f.recorded == null);
        try expect.equal(a == null, f.asked == null);
        if (r) |field| {
            try testing.expectEqualStrings(field.name, f.recorded.?.name);
            try testing.expectEqualStrings(field.analysis, f.recorded.?.analysis);
            try expect.equal(withoutNames(field), withoutNames(f.recorded.?));
        }
        if (a) |field| try testing.expectEqualStrings(field.name, f.asked.?.name);
        return;
    }
    if (recorded.term_bytes != asked.term_bytes) return expect.equal(Manifest.Mismatch.What{ .term_bytes = .{ .recorded = recorded.term_bytes, .asked = asked.term_bytes } }, got.what);
    try expect.equal(Manifest.Mismatch.What{ .document_bytes = .{ .recorded = recorded.document_bytes, .asked = asked.document_bytes } }, got.what);
}

/// `f` but for its texts, which are compared by their bytes.
fn withoutNames(f: Manifest.Field) Manifest.Field {
    var copy = f;
    copy.name = "";
    copy.analysis = "";
    return copy;
}

test "each rule a manifest breaks is refused with its error" {
    try shakedown.check(testing.allocator, {}, breaks, .{ .seed = 0x62726b6e, .cases = 2000 });
}

test "a manifest is written to be read by a person" {
    const segments = [_]Manifest.Segment{ .{ .number = 3, .docs = 1000, .deletions = .{ .generation = 6, .count = 10 } }, .{ .number = 5, .docs = 20 } };
    const m: Manifest = .{ .generation = 7, .next_segment = 6, .term_bytes = 255, .document_bytes = 16777216, .id = .integer, .fields = schema[1..2], .segments = &segments };
    const bytes = try written(testing.allocator, m);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(
        \\{
        \\  "format": 3,
        \\  "generation": 7,
        \\  "next_segment": 6,
        \\  "term_bytes": 255,
        \\  "document_bytes": 16777216,
        \\  "id": "integer",
        \\  "fields": [
        \\    {
        \\      "name": "level",
        \\      "kind": "keyword",
        \\      "positions": false,
        \\      "offsets": false,
        \\      "analysis": "words",
        \\      "stored": true,
        \\      "column": false,
        \\      "value": "bytes",
        \\      "arity": "one"
        \\    }
        \\  ],
        \\  "segments": [
        \\    {
        \\      "number": 3,
        \\      "docs": 1000,
        \\      "deletions": {
        \\        "generation": 6,
        \\        "count": 10
        \\      }
        \\    },
        \\    {
        \\      "number": 5,
        \\      "docs": 20,
        \\      "deletions": null
        \\    }
        \\  ]
        \\}
        \\
    , bytes);
}

test "a note is written under a format of its own, and one without the other is refused" {
    var m: Manifest = .{ .generation = 1, .next_segment = 0, .term_bytes = 255, .document_bytes = 1, .id = .integer, .fields = &.{}, .segments = &.{}, .note = "offset 12", .format = Manifest.noted_format };
    const bytes = try written(testing.allocator, m);
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.find(u8, bytes, "\"note\": \"b2Zmc2V0IDEy\"") != null);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { u16, ?[]const u8 }{ .{ Manifest.plain_format, "a" }, .{ Manifest.noted_format, null }, .{ Manifest.noted_format, "" }, .{ Manifest.plain_format, "" } }) |case| {
        m.format, m.note = case;
        try expect.failure(error.Corrupt, Manifest.parse(arena.allocator(), .init(try written(arena.allocator(), m)), expectedOf(m)));
    }
}

fn names(_: void, case: *shakedown.Case) anyerror!void {
    const s = case.source;
    var buffer: [Manifest.name_bytes]u8 = undefined;
    const generation = gen.int(s, u64);
    try expect.equal(generation, Manifest.generationOf(Manifest.name(&buffer, generation)).?);
    // Any entry that reads as a generation is that generation's name exactly.
    var entry: [Manifest.name_bytes + 2]u8 = undefined;
    const len = gen.intRange(s, usize, Manifest.name_bytes - 1, entry.len);
    const named = Manifest.name(&buffer, gen.int(s, u64));
    for (entry[0..len], 0..) |*c, i| c.* = if (i < named.len and gen.intRange(s, u8, 0, 9) != 0) named[i] else "0aF.mx"[gen.intRange(s, usize, 0, 5)];
    if (Manifest.generationOf(entry[0..len])) |g| try testing.expectEqualStrings(entry[0..len], Manifest.name(&buffer, g));
}

test "names and generations map one to one" {
    try shakedown.check(testing.allocator, {}, names, .{ .seed = 0x6e616d65, .cases = 3000 });
}

fn keepsRules(m: Manifest) !void {
    try testing.expect(m.format == Manifest.formatOf(m.note orelse "") and (m.note == null or m.note.?.len > 0));
    var before: ?u64 = null;
    for (m.segments) |segment| {
        if (before) |b| try testing.expect(segment.number > b);
        try testing.expect(segment.number < m.next_segment and segment.docs > 0);
        if (segment.deletions) |d| try testing.expect(d.count > 0 and d.count < segment.docs and d.generation <= m.generation);
        before = segment.number;
    }
}

fn readAny(bytes: []const u8, expected: Manifest.Expected) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const m = Manifest.parse(arena.allocator(), .init(bytes), expected) catch |err| switch (err) {
        error.Corrupt, error.VersionTooOld, error.VersionTooNew, error.SchemaMismatch => return,
        error.OutOfMemory => return err,
    };
    try keepsRules(m);
}

fn anyBytes(_: void, case: *shakedown.Case) anyerror!void {
    var bytes: [256]u8 = undefined;
    try readAny(gen.bytesInto(case.source, &bytes), .{ .generation = 0, .id = .integer, .fields = &.{}, .term_bytes = 255, .document_bytes = 0 });
}

test "fuzz: any bytes are refused as a manifest, or read as one that keeps every rule" {
    try shakedown.check(testing.allocator, {}, anyBytes, .{ .seed = 0x66757a7a, .cases = 3000 });
}

fn damaged(_: void, case: *shakedown.Case) anyerror!void {
    const s = case.source;
    var segments: [12]Manifest.Segment = undefined;
    const m = manifestOf(s, &segments);
    const bytes = try written(testing.allocator, m);
    defer testing.allocator.free(bytes);
    for (0..gen.intRange(s, usize, 1, 4)) |_| {
        bytes[gen.intRange(s, usize, 0, bytes.len - 1)] = "0123456789-,:{}[]\" en"[gen.intRange(s, usize, 0, 20)];
    }
    try readAny(bytes, expectedOf(m));
}

test "fuzz: a damaged manifest is refused, or read as one that keeps every rule" {
    try shakedown.check(testing.allocator, {}, damaged, .{ .seed = 0x64616d67, .cases = 3000 });
}
