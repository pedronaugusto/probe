//! A segment written from documents and read back, against a model built
//! from the same analysis: every term's postings, positions and offsets,
//! every document's lengths and id, the last document of each id, and terms
//! the segment does not hold; with ids of either kind.
const std = @import("std");
const shakedown = @import("shakedown");
const segment = @import("segment.zig");
const Schema = @import("Schema.zig");
const Pipeline = @import("analysis.zig").Pipeline;
const Files = @import("sources_test.zig").Files;
const Opened = @import("Opened.zig");
const varint = @import("encoding/varint.zig");
const IdKind = @import("ids.zig").Kind;
const reference = @import("testing/reference.zig");

const testing = std.testing;
const expect = @import("shakedown").expect;
const gen = shakedown.gen;
const io = testing.io;
const write = segment.write;
const segment_files = segment.files;
const positions = segment.positions;
const Posting = segment.postings.Posting;

const max_fields = 4;
const max_docs = 300;

const words = [_][]const u8{ "alpha", "Beta", "gamma_delta", "x", "parseSpan", "\u{e9}t\u{e9}", "Stra\u{df}e", "a", "HTTPServer", "std.mem" };
const between = [_][]const u8{ " ", ", ", ". ", "\n", "-" };

fn textOf(s: *shakedown.Source, buffer: []u8) []const u8 {
    var len: usize = 0;
    for (0..gen.intRange(s, usize, 0, 12)) |_| {
        const word = words[gen.intRange(s, usize, 0, words.len - 1)];
        const gap = between[gen.intRange(s, usize, 0, between.len - 1)];
        if (len + word.len + gap.len > buffer.len) break;
        @memcpy(buffer[len..][0..word.len], word);
        len += word.len;
        @memcpy(buffer[len..][0..gap.len], gap);
        len += gap.len;
    }
    return buffer[0..len];
}

/// One posting of the model: its doc, and its tokens.
const ModelPosting = struct { doc: u32, tokens: std.ArrayList(positions.Token) = .empty };

/// A field's terms in the model.
const ModelField = std.array_hash_map.String(std.ArrayList(ModelPosting));

const Model = struct {
    arena: std.heap.ArenaAllocator,
    fields: [max_fields]ModelField = @splat(.empty),
    lengths: [max_fields][max_docs]u32 = undefined,
    /// Each document's id, as `reference.idOf` numbers it.
    ids: [max_docs]u64 = undefined,
    numbers: [max_fields][max_docs]u64 = undefined,
    /// Each document's stored values, in order of the stored fields.
    kept: [max_docs][max_fields]segment.store.Value = undefined,

    fn note(m: *Model, place: usize, term: []const u8, doc: u32, token: positions.Token) !void {
        const a = m.arena.allocator();
        const slot = try m.fields[place].getOrPut(a, term);
        if (!slot.found_existing) {
            slot.key_ptr.* = try a.dupe(u8, term);
            slot.value_ptr.* = .empty;
        }
        const list = slot.value_ptr;
        if (list.items.len == 0 or list.items[list.items.len - 1].doc != doc) try list.append(a, .{ .doc = doc });
        try list.items[list.items.len - 1].tokens.append(a, token);
    }
};

fn schemaOf(s: *shakedown.Source, out: *[max_fields]Schema.Field) []Schema.Field {
    const n = gen.intRange(s, usize, 1, max_fields);
    for (out[0..n]) |*f| {
        const kind = gen.enumValue(s, Schema.Kind);
        const keeps = kind == .text and gen.boolean(s);
        f.* = .{
            .name = "f",
            .kind = kind,
            .positions = keeps,
            .offsets = keeps and gen.boolean(s),
            .analysis = if (gen.boolean(s)) .words else .words_and_identifiers,
            .stored = kind == .stored or gen.boolean(s),
            .value = switch (kind) {
                .text, .keyword => .bytes,
                .numeric => .unsigned,
                .stored => if (gen.boolean(s)) .bytes else .unsigned,
            },
        };
    }
    return out[0..n];
}

/// Where a case puts its files, and what its documents' ids are.
const Setting = struct { files: *Files, id_kind: IdKind };

fn againstModel(setting: Setting, case: *shakedown.Case) anyerror!void {
    const files = setting.files;
    defer files.close();
    const s = case.source;
    const gpa = testing.allocator;
    var schema_buffer: [max_fields]Schema.Field = undefined;
    const schema = schemaOf(s, &schema_buffer);
    const term_bytes: u16 = if (gen.intRange(s, u8, 0, 4) == 0) gen.intRange(s, u16, 1, 4) else 255;
    var model: Model = .{ .arena = .init(gpa) };
    defer model.arena.deinit();
    var builder: write.Builder = try .init(gpa, schema, setting.id_kind, term_bytes);
    defer builder.deinit();

    const docs = if (gen.boolean(s)) gen.intRange(s, u32, 120, max_docs) else gen.intRange(s, u32, 0, 20);
    var term_buffer: [255]u8 = undefined;
    for (0..docs) |d| {
        const doc: u32 = @intCast(d);
        var texts: [max_fields][96]u8 = undefined;
        var values: [max_fields]write.Value = undefined;
        for (schema, 0..) |f, place| {
            switch (f.kind) {
                .text => {
                    const text = textOf(s, &texts[place]);
                    values[place] = .{ .text = text };
                    var count: u32 = 0;
                    switch (f.analysis) {
                        inline .words, .words_and_identifiers => |_, analysis| {
                            var tokens: Pipeline.Of(analysis) = .init(text, term_buffer[0..term_bytes]);
                            while (tokens.next()) |t| {
                                count += 1;
                                try model.note(place, t.term, doc, .{ .position = t.position, .start = if (f.offsets) t.start else 0, .end = if (f.offsets) t.end else 0 });
                            }
                        },
                        .custom => unreachable, // unreachable: these fields name theirs
                    }
                    model.lengths[place][doc] = count;
                },
                .keyword => {
                    const word = words[gen.intRange(s, usize, 0, words.len - 1)];
                    values[place] = .{ .keyword = word };
                    try model.note(place, word[0..@min(word.len, term_bytes)], doc, .{ .position = 0 });
                },
                .numeric => {
                    model.numbers[place][doc] = if (gen.boolean(s)) gen.int(s, u64) else gen.intRange(s, u64, 0, 50);
                    values[place] = .{ .numeric = model.numbers[place][doc] };
                },
                .stored => values[place] = .{ .stored = if (f.value == .bytes) .{ .bytes = textOf(s, &texts[place]) } else .{ .numeric = gen.int(s, u64) } },
            }
        }
        var kept: usize = 0;
        for (schema, values[0..schema.len]) |f, v| {
            if (!f.stored) continue;
            model.kept[doc][kept] = switch (v) {
                .text, .keyword => |bytes| .{ .bytes = try model.arena.allocator().dupe(u8, bytes) },
                .numeric => |number| .{ .numeric = number },
                .stored => |v2| switch (v2) {
                    .bytes => |bytes| .{ .bytes = try model.arena.allocator().dupe(u8, bytes) },
                    .numeric, .many => v2,
                },
                .none, .many => unreachable, // unreachable: these fields have one value
            };
            kept += 1;
        }
        model.ids[doc] = gen.intRange(s, u64, 0, 2 * docs);
        var id_buffer: [reference.id_bytes]u8 = undefined;
        try expect.equal(doc, try builder.add(.{ .id = reference.idOf(&id_buffer, setting.id_kind, model.ids[doc]), .values = values[0..schema.len] }));
    }

    const segment_number = gen.int(s, u64);
    var out = try builder.finish(segment_number);
    defer out.deinit(gpa);
    var held = try Held.open(setting, s, out.items, segment_number, schema, docs);
    defer held.deinit();
    const seg = held.segmentOf();
    try expect.equal(docs, seg.docs);

    for (schema, 0..) |f, p| {
        const place: u32 = @intCast(p);
        var it = model.fields[p].iterator();
        while (it.next()) |entry| {
            var r = (try seg.term(io, place, entry.key_ptr.*)) orelse return error.TestExpectedEqual;
            try expectPostings(&r, entry.value_ptr.items, f);
        }
        // A term the field does not hold.
        if (!model.fields[p].contains("zz")) try expect.equal(null, try seg.term(io, place, "zz"));
        if (f.kind == .text) {
            var total: u64 = 0;
            for (0..docs) |d| {
                try expect.equal(model.lengths[p][d], seg.length(place, @intCast(d)));
                total += model.lengths[p][d];
            }
            try expect.equal(total, seg.total(place));
        }
        if (f.kind == .numeric) {
            var cursor: segment.columns.Cursor = .init(seg.column(place));
            for (0..docs) |d| try expect.equal(model.numbers[p][d], try cursor.get(@intCast(d)));
        }
    }
    try expectIds(seg, setting.id_kind, model.ids[0..docs]);

    // Each document's stored values.
    var stored: usize = 0;
    for (schema) |f| stored += @intFromBool(f.stored);
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(gpa);
    var got: [max_fields]segment.store.Value = undefined;
    for (0..docs) |d| {
        try seg.storedOf(io, gpa, @intCast(d), &buffer, got[0..stored]);
        for (model.kept[d][0..stored], got[0..stored]) |want, value| switch (want) {
            .bytes => |b| try expect.equalSlices(u8, b, value.bytes),
            .numeric => |n| try expect.equal(n, value.numeric),
            .many => unreachable, // unreachable: these fields have one value
        };
    }
}

/// Each document's id, each id's last document, and every document of an
/// id, the last first.
fn expectIds(seg: *const segment.read.Segment, id_kind: IdKind, ids: []const u64) !void {
    const docs = ids.len;
    try expect.equal(id_kind, seg.idKind());
    var id_buffer: [reference.id_bytes]u8 = undefined;
    for (0..docs) |d| {
        const id = reference.idOf(&id_buffer, id_kind, ids[d]);
        try testing.expect(id.eql(seg.idOf(@intCast(d))));
        var last: u32 = @intCast(d);
        for (d + 1..docs) |later| if (ids[later] == ids[d]) {
            last = @intCast(later);
        };
        try expect.equal(last, (try seg.docOf(id)).?);
        var walk = try seg.docsOf(id);
        var want = docs;
        while (want > 0) {
            want -= 1;
            if (ids[want] == ids[d]) try expect.equal(@as(u32, @intCast(want)), walk.next().?);
        }
        try expect.equal(null, walk.next());
    }
    // An id no document has: past every number drawn, and a text that is
    // the start of others.
    try expect.equal(null, try seg.docOf(reference.idOf(&id_buffer, id_kind, 2 * max_docs + 1)));
    if (id_kind == .text) try expect.equal(null, try seg.docOf(.{ .text = "notes/" }));
}

/// The bodies of the files `out` holds: those held in memory checked whole;
/// those read as they are asked for from memory, or from files on disk, read
/// positionally and verified whole.
/// A segment read back: checked from memory, or written to a directory
/// and opened from its file as an index opens it.
const Held = union(enum) {
    memory: segment.read.Segment,
    disk: Opened,

    fn open(setting: Setting, s: *shakedown.Source, file: []const u8, number: u64, schema: []const Schema.Field, docs: u32) !Held {
        const gpa = testing.allocator;
        if (gen.boolean(s)) {
            var name_buffer: [segment_files.max_name_bytes]u8 = undefined;
            const name = segment_files.name(&name_buffer, number, .segment, 0);
            try setting.files.tmp.dir.writeFile(io, .{ .sub_path = name, .data = file });
            return .{ .disk = try Opened.open(gpa, io, setting.files.tmp.dir, schema, setting.id_kind, .{ .number = number, .docs = docs }, 1 << 20) };
        }
        const e: segment_files.Expected = .{ .kind = .segment, .segment = number };
        return .{ .memory = try segment.read.Segment.parse(gpa, io, segment.read.inMemory(try e.checkSegment(.init(file))), schema, 1 << 20) };
    }

    fn segmentOf(h: *const Held) *const segment.read.Segment {
        return switch (h.*) {
            .memory => |*m| m,
            .disk => |*d| &d.segment,
        };
    }

    fn deinit(h: *Held) void {
        switch (h.*) {
            .memory => |*m| m.deinit(testing.allocator),
            .disk => |*d| d.deinit(testing.allocator, io),
        }
    }
};

fn expectPostings(r: *segment.read.TermReader, want: []const ModelPosting, f: Schema.Field) !void {
    var block: u32 = 0;
    var at: usize = 0;
    while (at < want.len) : (block += 1) {
        const docs = want[at..@min(at + 128, want.len)];
        if (r.positions) |*pos| {
            var tokens: u64 = 0;
            for (docs) |d| tokens += d.tokens.items.len;
            try pos.enter(block, tokens);
        }
        for (docs) |d| {
            const got = (try r.postings.next()) orelse return error.TestExpectedEqual;
            try expect.equal(Posting{ .doc = d.doc, .freq = @intCast(d.tokens.items.len) }, got);
            if (r.positions) |*pos| {
                try pos.document(got.freq);
                for (d.tokens.items) |t| try expect.equal(t, (try pos.next()).?);
                try expect.equal(null, try pos.next());
            }
        }
        at += docs.len;
    }
    try expect.equal(null, try r.postings.next());
    try expect.equal(f.positions, r.positions != null);
}

test "a segment reads back as its documents: postings, positions, offsets, lengths and ids" {
    var files: Files = .init();
    defer files.deinit();
    for (std.enums.values(IdKind)) |id_kind| {
        try shakedown.check(testing.allocator, Setting{ .files = &files, .id_kind = id_kind }, againstModel, .{ .seed = 0x7365676d, .cases = 200 });
    }
}

fn anyBodies(files: *Files, case: *shakedown.Case) anyerror!void {
    defer files.close();
    const s = case.source;
    const gpa = testing.allocator;
    var schema_buffer: [max_fields]Schema.Field = undefined;
    const schema = schemaOf(s, &schema_buffer);
    var buffers: [7][128]u8 = undefined;
    const bodies: segment.read.Bodies = .{
        .terms = gen.bytesInto(s, &buffers[0]),
        .postings = try files.source(gen.bytesInto(s, &buffers[1]), gen.boolean(s)),
        .lengths = gen.bytesInto(s, &buffers[3]),
        .ids = gen.bytesInto(s, &buffers[4]),
        .columns = gen.bytesInto(s, &buffers[5]),
        .store = try files.source(gen.bytesInto(s, &buffers[6]), gen.boolean(s)),
    };
    var seg = segment.read.Segment.parse(gpa, io, bodies, schema, 1 << 20) catch return;
    defer seg.deinit(gpa);
    for (schema, 0..) |f, p| {
        const place: u32 = @intCast(p);
        const found = seg.term(io, place, words[gen.intRange(s, usize, 0, words.len - 1)]) catch null;
        if (found) |r| {
            var reader = r;
            while (reader.postings.next() catch null) |_| {}
        }
        if (f.kind == .text) for (0..seg.docs) |d| {
            _ = seg.length(place, @intCast(d));
        };
        if (f.kind == .numeric) {
            var cursor: segment.columns.Cursor = .init(seg.column(place));
            for (0..seg.docs) |d| _ = cursor.get(@intCast(d)) catch break;
        }
    }
    for (0..seg.docs) |d| _ = seg.docOf(seg.idOf(@intCast(d))) catch {};
}

test "fuzz: any bodies are refused as a segment, or read within it" {
    var files: Files = .init();
    defer files.deinit();
    try shakedown.check(testing.allocator, &files, anyBodies, .{ .seed = 0x66757a7a, .cases = 3000 });
}

fn damagedIds(id_kind: IdKind, case: *shakedown.Case) anyerror!void {
    const s = case.source;
    const gpa = testing.allocator;
    const schema = [_]Schema.Field{.{ .name = "k", .kind = .keyword }};
    var builder: write.Builder = try .init(gpa, &schema, id_kind, 255);
    defer builder.deinit();
    const docs = gen.intRange(s, u32, 1, 12);
    for (0..docs) |_| {
        var id_buffer: [reference.id_bytes]u8 = undefined;
        _ = try builder.add(.{ .id = reference.idOf(&id_buffer, id_kind, gen.intRange(s, u64, 0, 9)), .values = &.{.{ .keyword = "a" }} });
    }
    var out = try builder.finish(1);
    defer out.deinit(gpa);
    const e: segment_files.Expected = .{ .kind = .segment, .segment = 1 };
    var bodies = segment.read.inMemory(try e.checkSegment(.init(out.items)));
    const ids = try gpa.dupe(u8, bodies.ids);
    defer gpa.free(ids);
    // The first bytes hold the count, the kind and the ids or where each
    // text starts; the last, the map of the ids.
    const last = if (gen.boolean(s)) @min(ids.len, 2 + 13 * 8) - 1 else ids.len - 1;
    for (0..gen.intRange(s, usize, 1, 3)) |_| ids[gen.intRange(s, usize, 0, last)] ^= gen.intRange(s, u8, 1, 255);
    bodies.ids = ids[0..if (gen.intRange(s, u8, 0, 3) == 0) gen.intRange(s, usize, 0, ids.len) else ids.len];
    var seg = segment.read.Segment.parse(gpa, io, bodies, &schema, 1 << 20) catch |err| {
        try expect.equal(error.Corrupt, err);
        return;
    };
    defer seg.deinit(gpa);
    for (0..seg.docs) |d| {
        const id = seg.idOf(@intCast(d));
        // A text lies in the section, whatever its offsets were made.
        if (id == .text and id.text.len > 0) {
            const at = @intFromPtr(id.text.ptr) - @intFromPtr(ids.ptr);
            try testing.expect(at + id.text.len <= bodies.ids.len);
        }
        var walk = seg.docsOf(id) catch continue;
        var before: ?u32 = null;
        while (walk.next()) |doc| {
            try testing.expect(doc < seg.docs and (before == null or doc < before.?));
            try testing.expect(seg.idOf(doc).eql(id));
            before = doc;
        }
    }
}

test "fuzz: a segment whose ids are damaged is refused, or gives ids and their documents within it" {
    for (std.enums.values(IdKind)) |id_kind| {
        try shakedown.check(testing.allocator, id_kind, damagedIds, .{ .seed = 0x6964_6964, .cases = 2000 });
    }
}

test "text ids whose offsets start past 0, fall, or pass the bytes are refused" {
    const gpa = testing.allocator;
    const schema = [_]Schema.Field{.{ .name = "k", .kind = .keyword }};
    var builder: write.Builder = try .init(gpa, &schema, .text, 255);
    defer builder.deinit();
    for ([_][]const u8{ "ab", "", "cde" }) |id| _ = try builder.add(.{ .id = .{ .text = id }, .values = &.{.{ .keyword = "a" }} });
    var out = try builder.finish(1);
    defer out.deinit(gpa);
    const e: segment_files.Expected = .{ .kind = .segment, .segment = 1 };
    var bodies = segment.read.inMemory(try e.checkSegment(.init(out.items)));
    // The ids body: 3, their kind, the offsets 0, 2, 2 and 5, "abcde".
    const ids = try gpa.dupe(u8, bodies.ids);
    defer gpa.free(ids);
    bodies.ids = ids;
    const offsets = 2;
    try testing.expectEqualStrings("abcde", ids[offsets + 4 * 8 ..][0..5]);
    var seg = try segment.read.Segment.parse(gpa, io, bodies, &schema, 1 << 20);
    for ([_][]const u8{ "ab", "", "cde" }, 0..) |id, doc| {
        try testing.expectEqualStrings(id, seg.idOf(@intCast(doc)).text);
        try expect.equal(@as(u32, @intCast(doc)), (try seg.docOf(.{ .text = id })).?);
    }
    seg.deinit(gpa);
    const Lie = struct { offset: usize, value: u64 };
    for ([_]Lie{
        .{ .offset = 0, .value = 1 },
        // Falling, at the second or at the last.
        .{ .offset = 1, .value = 3 },
        .{ .offset = 3, .value = 1 },
        // Past the bytes.
        .{ .offset = 3, .value = ids.len },
        .{ .offset = 3, .value = std.math.maxInt(u64) },
    }) |lie| {
        const at = ids[offsets + lie.offset * 8 ..][0..8];
        const kept = at.*;
        std.mem.writeInt(u64, at, lie.value, .little);
        try expect.failure(error.Corrupt, segment.read.Segment.parse(gpa, io, bodies, &schema, 1 << 20));
        at.* = kept;
    }
}

test "a segment whose ids are of another kind than asked is refused when opened" {
    const gpa = testing.allocator;
    var files: Files = .init();
    defer files.deinit();
    const schema = [_]Schema.Field{.{ .name = "k", .kind = .keyword }};
    var builder: write.Builder = try .init(gpa, &schema, .text, 255);
    defer builder.deinit();
    _ = try builder.add(.{ .id = .{ .text = "a" }, .values = &.{.{ .keyword = "a" }} });
    var out = try builder.finish(3);
    defer out.deinit(gpa);
    var name_buffer: [segment_files.max_name_bytes]u8 = undefined;
    try files.tmp.dir.writeFile(io, .{ .sub_path = segment_files.name(&name_buffer, 3, .segment, 0), .data = out.items });
    try expect.failure(error.Corrupt, Opened.open(gpa, io, files.tmp.dir, &schema, .integer, .{ .number = 3, .docs = 1 }, 1 << 20));
    var opened = try Opened.open(gpa, io, files.tmp.dir, &schema, .text, .{ .number = 3, .docs = 1 }, 1 << 20);
    opened.deinit(gpa, io);
}

test "a length is bounded by the bytes after it, not by those before it is read" {
    // A length that the bytes after it hold exactly.
    const bytes = [_]u8{ 2, 0xaa, 0xbb, 3, 0xcc, 0xdd };
    var at: usize = 0;
    try expect.equalSlices(u8, &.{ 0xaa, 0xbb }, try varint.readBytes(&bytes, &at));
    try expect.equal(@as(usize, 3), at);
    // Three follow the length at 3 before it is read, two after.
    try expect.failure(error.Corrupt, varint.readBytes(&bytes, &at));
}

test "an id's earlier documents that lie are refused: one not before its later, of another id, or out of order" {
    const gpa = testing.allocator;
    const schema = [_]Schema.Field{.{ .name = "k", .kind = .keyword }};
    var builder: write.Builder = try .init(gpa, &schema, .integer, 255);
    defer builder.deinit();
    for ([_]u64{ 5, 5, 9, 5 }) |id| _ = try builder.add(.{ .id = .{ .integer = id }, .values = &.{.{ .keyword = "a" }} });
    var out = try builder.finish(1);
    defer out.deinit(gpa);
    const e: segment_files.Expected = .{ .kind = .segment, .segment = 1 };
    var bodies = segment.read.inMemory(try e.checkSegment(.init(out.items)));
    // The ids body: 4, their kind, four ids, 2, then the pairs (1, 0) and
    // (3, 1).
    const ids = try gpa.dupe(u8, bodies.ids);
    defer gpa.free(ids);
    const pairs = 1 + 1 + 4 * 8 + 1;
    try expect.equal(@as(u8, 2), ids[pairs - 1]);
    bodies.ids = ids;
    var seg = try segment.read.Segment.parse(gpa, io, bodies, &schema, 1 << 20);
    var walk = try seg.docsOf(.{ .integer = 5 });
    for ([_]u32{ 3, 1, 0 }) |want| try expect.equal(want, walk.next().?);
    try expect.equal(null, walk.next());
    seg.deinit(gpa);
    const Lie = struct { at: usize, value: u32 };
    for ([_]Lie{
        // Its earlier one at itself, or after it.
        .{ .at = pairs + 4, .value = 1 },
        .{ .at = pairs + 12, .value = 3 },
        // Of another id.
        .{ .at = pairs + 12, .value = 2 },
        // Out of order, or past the documents.
        .{ .at = pairs + 8, .value = 1 },
        .{ .at = pairs + 8, .value = 4 },
    }) |lie| {
        const kept = ids[lie.at..][0..4].*;
        std.mem.writeInt(u32, ids[lie.at..][0..4], lie.value, .little);
        try expect.failure(error.Corrupt, segment.read.Segment.parse(gpa, io, bodies, &schema, 1 << 20));
        ids[lie.at..][0..4].* = kept;
    }
    // The pairs out of order, each true.
    const first = ids[pairs..][0..8].*;
    @memcpy(ids[pairs..][0..8], ids[pairs + 8 ..][0..8]);
    ids[pairs + 8 ..][0..8].* = first;
    try expect.failure(error.Corrupt, segment.read.Segment.parse(gpa, io, bodies, &schema, 1 << 20));
}

test "an ids section whose kind is none there is, or cut before it, is refused" {
    const gpa = testing.allocator;
    const schema = [_]Schema.Field{.{ .name = "k", .kind = .keyword }};
    var builder: write.Builder = try .init(gpa, &schema, .integer, 255);
    defer builder.deinit();
    _ = try builder.add(.{ .id = .{ .integer = 5 }, .values = &.{.{ .keyword = "a" }} });
    var out = try builder.finish(1);
    defer out.deinit(gpa);
    const e: segment_files.Expected = .{ .kind = .segment, .segment = 1 };
    var bodies = segment.read.inMemory(try e.checkSegment(.init(out.items)));
    // The ids body: 1, their kind, the id.
    const ids = try gpa.dupe(u8, bodies.ids);
    defer gpa.free(ids);
    try expect.equal(@as(u8, 0), ids[1]);
    for ([_]u8{ 2, 0xff }) |kind| {
        ids[1] = kind;
        bodies.ids = ids;
        try expect.failure(error.Corrupt, segment.read.Segment.parse(gpa, io, bodies, &schema, 1 << 20));
    }
    bodies.ids = ids[0..1];
    try expect.failure(error.Corrupt, segment.read.Segment.parse(gpa, io, bodies, &schema, 1 << 20));
}

test "a segment whose ids are damaged on disk is refused when opened, by their checksum alone" {
    const gpa = testing.allocator;
    var files: Files = .init();
    defer files.deinit();
    const schema = [_]Schema.Field{.{ .name = "k", .kind = .keyword }};
    var builder: write.Builder = try .init(gpa, &schema, .integer, 255);
    defer builder.deinit();
    _ = try builder.add(.{ .id = .{ .integer = 1 }, .values = &.{.{ .keyword = "a" }} });
    var out = try builder.finish(3);
    defer out.deinit(gpa);
    // A byte of the one document's id, past the count and the kind: its
    // section parses as well as before.
    const e: segment_files.Expected = .{ .kind = .segment, .segment = 3 };
    const ids = (try e.checkSegment(.init(out.items)))[@backingInt(segment_files.Section.ids)];
    out.items[@intFromPtr(ids.ptr) - @intFromPtr(out.items.ptr) + 2] ^= 0xff;
    var name_buffer: [segment_files.max_name_bytes]u8 = undefined;
    try files.tmp.dir.writeFile(io, .{ .sub_path = segment_files.name(&name_buffer, 3, .segment, 0), .data = out.items });
    try expect.failure(error.Corrupt, Opened.open(gpa, io, files.tmp.dir, &schema, .integer, .{ .number = 3, .docs = 1 }, 1 << 20));
}
