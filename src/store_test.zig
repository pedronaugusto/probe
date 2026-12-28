//! Stored fields against their values: every document's read back, from
//! blocks of any count, a document longer than a block included; and any
//! bytes, or a damaged store, refused or read without passing its bounds.
const std = @import("std");
const shakedown = @import("shakedown");
const store = @import("segment.zig").store;
const Files = @import("sources_test.zig").Files;
const warp = @import("warp");
const Schema = @import("Schema.zig");

const testing = std.testing;
const expect = @import("shakedown").expect;
const gen = shakedown.gen;
const io = testing.io;

const schema = [_]Schema.Field{
    .{ .name = "title", .kind = .text, .stored = true },
    .{ .name = "level", .kind = .keyword },
    .{ .name = "at", .kind = .numeric, .value = .unsigned, .stored = true },
    .{ .name = "tag", .kind = .keyword, .stored = true },
};
const stored_fields = 3;
const max_docs = 300;
const max_block = 1 << 20;

fn bytesOf(s: *shakedown.Source, pool: []const u8) []const u8 {
    const len: usize = switch (gen.intRange(s, u8, 0, 19)) {
        0 => gen.intRange(s, usize, 16 * 1024, pool.len),
        else => gen.intRange(s, usize, 0, 200),
    };
    const start = gen.intRange(s, usize, 0, pool.len - len);
    return pool[start..][0..len];
}

fn againstValues(files: *Files, case: *shakedown.Case) anyerror!void {
    defer files.close();
    const s = case.source;
    const gpa = testing.allocator;
    var pool: [40 * 1024]u8 = undefined;
    for (&pool, 0..) |*b, i| b.* = @truncate(i *% 31 +% (i >> 7));
    var values: [max_docs][stored_fields]store.Value = undefined;
    const docs = gen.intRange(s, u32, 0, max_docs);
    var w: store.Writer = try .init(gpa);
    defer w.deinit();
    for (values[0..docs]) |*v| {
        v.* = .{ .{ .bytes = bytesOf(s, &pool) }, .{ .numeric = gen.int(s, u64) }, .{ .bytes = bytesOf(s, &pool) } };
        try w.add(v);
    }
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try w.finish(&body);
    var st = try store.Store.parse(gpa, io, try files.source(body.items, gen.boolean(s)), docs, &schema, max_block);
    defer st.deinit(gpa);
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(gpa);
    var out: [stored_fields]store.Value = undefined;
    if (docs == 0) return;
    for (0..docs) |_| {
        const doc = gen.intRange(s, u32, 0, docs - 1);
        try st.read(io, gpa, doc, &buffer, &out);
        for (values[doc], out) |want, got| switch (want) {
            .bytes => |b| try expect.equalSlices(u8, b, got.bytes),
            .numeric => |n| try expect.equal(n, got.numeric),
            .many => unreachable, // unreachable: this schema's fields have one value
        };
    }
}

test "every document's stored values read back, from blocks of any count" {
    var files: Files = .init();
    defer files.deinit();
    try shakedown.check(testing.allocator, &files, againstValues, .{ .seed = 0x73746f72, .cases = 300 });
}

fn readsWithin(st: store.Store, s: *shakedown.Source) !void {
    const gpa = testing.allocator;
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(gpa);
    var out: [stored_fields]store.Value = undefined;
    if (st.docs == 0) return;
    for (0..4) |_| {
        const read = st.read(io, gpa, gen.intRange(s, u32, 0, st.docs - 1), &buffer, &out);
        // Refused or not, a read takes no more than a block's bound.
        try testing.expect(buffer.items.len <= max_block);
        read catch |err| switch (err) {
            error.Corrupt => return,
            else => return err,
        };
    }
}

fn anyBytes(files: *Files, case: *shakedown.Case) anyerror!void {
    defer files.close();
    const s = case.source;
    var bytes: [256]u8 = undefined;
    const source = try files.source(gen.bytesInto(s, &bytes), gen.boolean(s));
    var st = store.Store.parse(testing.allocator, io, source, gen.intRange(s, u32, 0, 50), &schema, max_block) catch return;
    defer st.deinit(testing.allocator);
    try readsWithin(st, s);
}

test "fuzz: any bytes are refused as a store, or read within its bounds" {
    var files: Files = .init();
    defer files.deinit();
    try shakedown.check(testing.allocator, &files, anyBytes, .{ .seed = 0x66757a7a, .cases = 3000 });
}

fn damaged(files: *Files, case: *shakedown.Case) anyerror!void {
    defer files.close();
    const s = case.source;
    const gpa = testing.allocator;
    var pool: [40 * 1024]u8 = undefined;
    for (&pool, 0..) |*b, i| b.* = @truncate(i *% 7);
    const docs = gen.intRange(s, u32, 1, 60);
    var w: store.Writer = try .init(gpa);
    defer w.deinit();
    for (0..docs) |_| try w.add(&.{ .{ .bytes = bytesOf(s, &pool) }, .{ .numeric = gen.int(s, u64) }, .{ .bytes = bytesOf(s, &pool) } });
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try w.finish(&body);
    for (0..gen.intRange(s, usize, 1, 4)) |_| {
        body.items[gen.intRange(s, usize, 0, body.items.len - 1)] = gen.int(s, u8);
    }
    // The table's check made whole again, mostly, so the checks behind it
    // are what is tested.
    if (gen.intRange(s, u8, 0, 3) != 0) fixCheck(body.items);
    var st = store.Store.parse(gpa, io, try files.source(body.items, gen.boolean(s)), docs, &schema, max_block) catch return;
    defer st.deinit(gpa);
    try readsWithin(st, s);
}

/// Rewrites the CRC-32C of the table and block count `body` ends with,
/// where they fit.
fn fixCheck(body: []u8) void {
    if (body.len < 8) return;
    const blocks: usize = std.mem.readInt(u32, body[body.len - 8 ..][0..4], .little);
    if (blocks > (body.len - 8) / 20) return;
    const start = body.len - 8 - blocks * 20;
    std.mem.writeInt(u32, body[body.len - 4 ..][0..4], warp.crc32c(0, body[start .. body.len - 4]), .little);
}

test "fuzz: a damaged store is refused, or read within its bounds" {
    var files: Files = .init();
    defer files.deinit();
    try shakedown.check(testing.allocator, &files, damaged, .{ .seed = 0x64616d67, .cases = 1000 });
}

test "a block refused leaves the buffer within the bound" {
    const gpa = testing.allocator;
    var w: store.Writer = try .init(gpa);
    defer w.deinit();
    var text: [3000]u8 = undefined;
    for (&text, 0..) |*b, i| b.* = @truncate(i *% 13);
    try w.add(&.{ .{ .bytes = &text }, .{ .numeric = 1 }, .{ .bytes = "x" } });
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try w.finish(&body);
    // One block: the bound is its decoded length exactly; its compressed
    // bytes, before the table's one entry, are spoiled.
    const table_start = body.items.len - 8 - 20;
    const raw = std.mem.readInt(u32, body.items[table_start + 4 ..][0..4], .little);
    @memset(body.items[0..table_start], 0xff);
    var st = try store.Store.parse(gpa, io, .{ .memory = body.items }, 1, &schema, raw);
    defer st.deinit(gpa);
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(gpa);
    var out: [stored_fields]store.Value = undefined;
    try expect.failure(error.Corrupt, st.read(io, gpa, 0, &buffer, &out));
    try testing.expect(buffer.items.len <= raw);
}

fn tableFlip(_: void, case: *shakedown.Case) anyerror!void {
    const s = case.source;
    const gpa = testing.allocator;
    var pool: [40 * 1024]u8 = undefined;
    for (&pool, 0..) |*b, i| b.* = @truncate(i *% 31);
    const docs = gen.intRange(s, u32, 1, 60);
    var w: store.Writer = try .init(gpa);
    defer w.deinit();
    for (0..docs) |_| try w.add(&.{ .{ .bytes = bytesOf(s, &pool) }, .{ .numeric = gen.int(s, u64) }, .{ .bytes = bytesOf(s, &pool) } });
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try w.finish(&body);
    const blocks: usize = std.mem.readInt(u32, body.items[body.items.len - 8 ..][0..4], .little);
    // Any one bit of the table, the block count or its check.
    const flip = gen.intRange(s, usize, body.items.len - 8 - blocks * 20, body.items.len - 1);
    body.items[flip] ^= @as(u8, 1) << gen.intRange(s, u3, 0, 7);
    try expect.failure(error.Corrupt, store.Store.parse(gpa, io, .{ .memory = body.items }, docs, &schema, max_block));
}

test "a store whose table has any one bit changed is refused when parsed" {
    try shakedown.check(testing.allocator, {}, tableFlip, .{ .seed = 0x7461626c, .cases = 1000 });
}

const several = [_]Schema.Field{
    .{ .name = "labels", .kind = .stored, .arity = .many, .stored = true },
    .{ .name = "marks", .kind = .stored, .value = .unsigned, .arity = .many, .stored = true },
    .{ .name = "grade", .kind = .stored, .value = .unsigned, .arity = .optional, .stored = true },
};

/// The section of a store whose blocks hold `raw` as one document.
fn sectionOf(raw: []const u8) !std.ArrayList(u8) {
    const gpa = testing.allocator;
    var w: store.Writer = try .init(gpa);
    defer w.deinit();
    // Bytes as they are: the count of no value, and what follows it.
    try w.add(&.{.{ .many = .{ .count = raw[0], .raw = raw[1..] } }});
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(gpa);
    try w.finish(&body);
    return body;
}

test "none or several stored values read back by their count, and a count that lies is refused" {
    const gpa = testing.allocator;
    const Case = struct { raw: []const u8, reads: bool };
    for ([_]Case{
        // Two texts, one number of two bytes, none.
        .{ .raw = &.{ 2, 1, 'a', 0, 1, 0x80, 1, 0 }, .reads = true },
        .{ .raw = &.{ 0, 0, 1, 5 }, .reads = true },
        // Three texts where two follow and the rest are numbers.
        .{ .raw = &.{ 0x7f, 1, 'a', 0, 0, 0 }, .reads = false },
        // Two values of an optional field.
        .{ .raw = &.{ 0, 0, 2, 5, 5 }, .reads = false },
        // A text longer than the block.
        .{ .raw = &.{ 1, 9, 'a', 0, 0 }, .reads = false },
        // Bytes after the last value.
        .{ .raw = &.{ 0, 0, 0, 0 }, .reads = false },
    }) |case| {
        var body = try sectionOf(case.raw);
        defer body.deinit(gpa);
        var st = try store.Store.parse(gpa, io, .{ .memory = body.items }, 1, &several, max_block);
        defer st.deinit(gpa);
        var buffer: std.ArrayList(u8) = .empty;
        defer buffer.deinit(gpa);
        var out: [several.len]store.Value = undefined;
        if (!case.reads) {
            try expect.failure(error.Corrupt, st.read(io, gpa, 0, &buffer, &out));
            continue;
        }
        try st.read(io, gpa, 0, &buffer, &out);
        if (case.raw[0] == 0) {
            try expect.equal(@as(u64, 0), out[0].many.count);
            var one = out[2].many.each(.unsigned);
            try expect.equal(@as(u64, 5), (try one.next()).?.numeric);
            try expect.equal(null, try one.next());
            continue;
        }
        var texts = out[0].many.each(.bytes);
        try testing.expectEqualStrings("a", (try texts.next()).?.bytes);
        try testing.expectEqualStrings("", (try texts.next()).?.bytes);
        try expect.equal(null, try texts.next());
        var marks = out[1].many.each(.unsigned);
        try expect.equal(@as(u64, 128), (try marks.next()).?.numeric);
        try expect.equal(@as(u64, 0), out[2].many.count);
    }
}
