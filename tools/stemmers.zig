//! Writes src/analysis/snowball/programs.zig: each of Snowball's stemmers in
//! the folder given, read into its tables, under the name of its file. With
//! `--check` it writes nothing, and fails where that file is another.
const std = @import("std");
const aegis = @import("aegis");
const Program = @import("Program");
const Tables = @import("snowball/Tables.zig");
const parse = @import("snowball/parse.zig").parse;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = std.Io.Writer;
const none = Program.none;

const extension = ".sbl";
const max_source: aegis.units.Bytes(u64) = .literal("1MiB");
const max_written: aegis.units.Bytes(u64) = .literal("32MiB");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const check = args.len == 4 and std.mem.eql(u8, args[3], "--check");
    if (args.len != 3 and !check) {
        std.log.err("usage: stemmers <algorithms> <programs.zig> [--check]", .{});
        return error.Usage;
    }
    const cwd = std.Io.Dir.cwd();
    const written = try generate(arena, init.io, args[1]);
    if (!check) return cwd.writeFile(init.io, .{ .sub_path = args[2], .data = written });
    const have = aegis.own.readFile(init.io, cwd, args[2], arena, max_written) catch |err| switch (err) {
        error.FileNotFound => "",
        else => |e| return e,
    };
    if (std.mem.eql(u8, have, written)) return;
    std.log.err("{s} is not what the sources in {s} make; `bay stemmers` writes it", .{ args[2], args[1] });
    return error.StemmersDiffer;
}

fn generate(arena: Allocator, io: Io, path: []const u8) ![]const u8 {
    var folder = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer folder.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var entries = folder.iterate();
    while (try entries.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, extension)) try names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sortUnstable([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll(
        \\//! Snowball's stemmers, version 3.2.1 (snowballstem.org), as tables:
        \\//! written by tools/stemmers.zig from their sources in
        \\//! tools/snowball/algorithms, and not by hand.
        \\//!
        \\//! This file is internal. `probe.zig` is the package.
        \\const Program = @import("Program.zig");
        \\
    );
    const tables = try arena.create(Tables);
    var refused = false;
    for (names.items) |name| {
        const source = try aegis.own.readFile(io, folder, name, arena, max_source);
        tables.* = .{ .source = source };
        parse(tables) catch |err| {
            std.log.err("{s}/{s}:{d}: {t}", .{ path, name, 1 + std.mem.countScalar(u8, source[0..tables.read], '\n'), err });
            refused = true;
            continue;
        };
        var one: One = .{ .arena = arena, .tables = tables, .w = w };
        try one.write(name[0 .. name.len - extension.len]);
    }
    if (refused) return error.SourceRefused;
    const tree = try std.zig.Ast.parse(arena, try out.toOwnedSliceSentinel(0), .{});
    if (tree.errors.len != 0) return error.WroteNoZig;
    return tree.renderAlloc(arena);
}

/// One stemmer as it is written.
const One = struct {
    arena: Allocator,
    tables: *const Tables,
    w: *Writer,
    texts: std.ArrayList(u8) = .empty,

    fn write(one: *One, name: []const u8) !void {
        const t = one.tables;
        const w = one.w;
        try w.print("\npub const {s}: Program = .{{\n.source = \"{x:0>16}\",\n.nodes = &.{{\n", .{ name, std.hash.Fnv1a_64.hash(t.source) });
        for (t.nodes[0..t.node_count]) |node| {
            try w.print(".{{ .does = .{t}, .back = {}", .{ node.does, node.back });
            try one.number("first", if (node.does == .call) t.routines[node.named] else node.first);
            try one.number("next", node.next);
            try one.number("left", node.left);
            try one.number("right", node.right);
            if (node.does != .call) try one.number("named", node.named);
            if (node.text.len != 0) try w.print(", .text = .{{ .start = {d}, .len = {d} }}", .{ try one.placeOf(node.text), node.text.len });
            try w.writeAll(" },\n");
        }
        try w.writeAll("},\n.sums = &.{\n");
        for (t.sums[0..t.sum_count]) |sum| {
            try w.print(".{{ .is = .{t}", .{sum.is});
            if (sum.number != 0) try w.print(", .number = {d}", .{sum.number});
            try one.number("named", sum.named);
            try one.number("left", sum.left);
            try one.number("right", sum.right);
            try w.writeAll(" },\n");
        }
        try one.writeCases();
        try w.writeAll("},\n.groups = &.{\n");
        for (t.groups[0..t.group_count]) |range| try one.writeGroup(t.letters[range.start..range.end]);
        try w.writeAll("},\n.texts = \"");
        try writeText(w, one.texts.items);
        try w.print("\",\n.integer_count = {d},\n.flag_count = {d},\n.string_count = {d},\n.main = {d},\n}};\n", .{ t.integer_count, t.flag_count, t.string_count, t.routines[t.main] });
    }

    fn number(one: *One, name: []const u8, index: Program.Index) Writer.Error!void {
        if (index != none) try one.w.print(", .{s} = {d}", .{ name, index });
    }

    /// The cases and then their tables, whose routines are numbered on the way.
    /// Each table's cases are where the table comes, not where they were read:
    /// an `among` inside another's ends before that one.
    fn writeCases(one: *One) !void {
        const t = one.tables;
        const w = one.w;
        const gates = try one.arena.alloc(std.ArrayList(Program.Index), t.table_count);
        try w.writeAll("},\n.cases = &.{\n");
        for (t.tables[0..t.table_count], gates) |table, *asked| {
            asked.* = .empty;
            for (t.cases[table.cases.start..table.cases.end]) |case| {
                // The machine keeps a length and a gate in a byte each.
                const len = std.math.cast(u8, case.text.len) orelse return error.TooLarge;
                try w.print(".{{ .start = {d}, .len = {d}", .{ try one.placeOf(case.text), len });
                if (case.gate != none) {
                    const command = t.routines[case.gate];
                    const at = std.mem.findScalar(Program.Index, asked.items, command) orelse new: {
                        try asked.append(one.arena, command);
                        break :new asked.items.len - 1;
                    };
                    try w.print(", .gate = {d}", .{std.math.cast(u8, at + 1) orelse return error.TooLarge});
                }
                if (case.action != 0) try w.print(", .action = {d}", .{case.action});
                try one.number("shorter", case.shorter);
                try w.writeAll(" },\n");
            }
        }
        try w.writeAll("},\n.tables = &.{\n");
        var start: Program.Index = 0;
        for (t.tables[0..t.table_count], gates) |table, asked| {
            const end = start + table.cases.end - table.cases.start;
            try w.print(".{{ .start = {d}, .end = {d}, .back = {}", .{ start, end, table.back });
            start = end;
            if (asked.items.len != 0) {
                try w.writeAll(", .gates = &.{");
                for (asked.items, 0..) |command, i| try w.print("{s}{d}", .{ if (i == 0) "" else ", ", command });
                try w.writeAll("}");
            }
            try w.writeAll(" },\n");
        }
    }

    /// A grouping that is declared and never defined has no letters, and no
    /// source uses one.
    fn writeGroup(one: *One, letters: []const u21) !void {
        const w = one.w;
        if (letters.len == 0) return w.writeAll(".{ .least = 0, .bits = &.{} },\n");
        const least = letters[0];
        const bits = try one.arena.alloc(u8, (letters[letters.len - 1] - least) / 8 + 1);
        @memset(bits, 0);
        for (letters) |cp| bits[(cp - least) / 8] |= @as(u8, 1) << @intCast((cp - least) % 8);
        try w.print(".{{ .least = 0x{x}, .bits = &.{{", .{least});
        for (bits, 0..) |byte, i| try w.print("{s}0x{x:0>2}", .{ if (i == 0) "" else ", ", byte });
        try w.writeAll("} },\n");
    }

    /// Where the text is among those written, put there if it is not.
    fn placeOf(one: *One, text: Program.Text) !usize {
        const bytes = one.tables.textOf(text);
        if (std.mem.find(u8, one.texts.items, bytes)) |at| return at;
        try one.texts.appendSlice(one.arena, bytes);
        return one.texts.items.len - bytes.len;
    }
};

/// Letters as they are, and by their number the ones that show nothing on
/// their own.
fn writeText(w: *Writer, text: []const u8) !void {
    var letters = (try std.unicode.Utf8View.init(text)).iterator();
    while (letters.nextCodepoint()) |letter| switch (letter) {
        '"', '\\' => try w.print("\\{u}", .{letter}),
        0...0x1f, 0x7f...0xa0, 0xad, 0x300...0x36f, 0x200b...0x200f, 0x2028...0x202f, 0x2060...0x206f, 0xfeff => |cp| try w.print("\\u{{{x}}}", .{cp}),
        else => try w.print("{u}", .{letter}),
    };
}
