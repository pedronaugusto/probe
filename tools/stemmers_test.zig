//! The sources that `snowball/parse.zig` refuses.
const std = @import("std");
const Tables = @import("snowball/Tables.zig");
const parse = @import("snowball/parse.zig").parse;

const testing = std.testing;

test "the cases of an among inside another's are their own" {
    const tables = try testing.allocator.create(Tables);
    defer testing.allocator.destroy(tables);
    tables.* = .{ .source = "externals ( stem ) define stem as ( among ( 'b' ( among ( 'b' 'a' ) ) 'a' ( next ) ) )" };
    try parse(tables);
    try testing.expectEqual(2, tables.table_count);
    try testing.expectEqual(4, tables.case_count);
    for (tables.tables[0..2], [_][2]u16{ .{ 2, 1 }, .{ 0, 0 } }) |table, actions| {
        const cases = tables.cases[table.cases.start..table.cases.end];
        try testing.expectEqual(2, cases.len);
        for (cases, "ab", actions) |case, letter, action| {
            try testing.expectEqualStrings(&.{letter}, tables.textOf(case.text));
            try testing.expectEqual(action, case.action);
        }
    }
}

fn expectRefused(wanted: anyerror, source: []const u8) !void {
    const tables = try testing.allocator.create(Tables);
    defer testing.allocator.destroy(tables);
    tables.* = .{ .source = source };
    try testing.expectError(wanted, parse(tables));
}

test "a stemmer's source that does not say one thing whole is refused" {
    const start = "externals ( stem ) integers ( n ) booleans ( b ) groupings ( g ) stringescapes {} define g 'a' ";
    try expectRefused(error.Syntax, "");
    try expectRefused(error.Syntax, start);
    for ([_][]const u8{
        "define stem as",
        "define stem as (",
        "define stem as ( 'a )",
        "define stem as ( 'a{' )",
        "define stem as ( 'a{\n b}' )",
        "define stem as ( '{U+zz}' )",
        "define stem as n",
        "define stem as 3",
        "define stem as ( $n + 1 )",
        "define stem as ( $(n < ) )",
        "define stem as ( n -> )",
        "define stem as ( among ( ) )",
        "define stem as ( among ( (next) 'a' ) )",
        "define stem as ( among ( 'a' 'a' ) )",
        "define stem as ( substring substring )",
        "define stem as ( substring )",
        "define stem as ( backwards ( backwards next ) )",
        "define stem as next define stem as next",
        "define stem as next /* and on",
        "define g g define stem as next",
        "define stem as next ;",
        "backwardmode ( define stem as next )",
    }) |rest| {
        const source = try std.mem.concat(testing.allocator, u8, &.{ start, rest });
        defer testing.allocator.free(source);
        try expectRefused(error.Syntax, source);
    }
    for ([_][]const u8{
        "define stem as other",
        "define stem as ( set n )",
        "define stem as non b",
        "define stem as ( '{x}' )",
        "routines ( r ) define stem as r",
    }) |rest| {
        const source = try std.mem.concat(testing.allocator, u8, &.{ start, rest });
        defer testing.allocator.free(source);
        try expectRefused(error.UnknownName, source);
    }
}
