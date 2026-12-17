//! The package's sorts of keys, compiled once: pairs of u64 rising, the first then the
//! second. A sort of places by some value is one of keys (the value, the place), which keeps
//! equal values in their places' order as a stable sort does. std's stable sort, compiled
//! again for each element type and comparator, was about a tenth of the test build's LLVM IR:
//! 18 instances of some 5,000 instructions each.
const std = @import("std");

/// A value and what decides between equal values.
pub const Key = [2]u64;

/// Sorts `keys` rising: by their first, then by their second.
pub fn rising(keys: []Key) void {
    std.mem.sort(Key, keys, {}, before);
}

fn before(_: void, a: Key, b: Key) bool {
    return a[0] < b[0] or (a[0] == b[0] and a[1] < b[1]);
}

test "keys rise by their first, then by their second" {
    var keys = [_]Key{ .{ 3, 1 }, .{ 1, 4 }, .{ 3, 0 }, .{ 0, std.math.maxInt(u64) }, .{ 1, 4 } };
    rising(&keys);
    try std.testing.expectEqualSlices(Key, &.{ .{ 0, std.math.maxInt(u64) }, .{ 1, 4 }, .{ 1, 4 }, .{ 3, 0 }, .{ 3, 1 } }, &keys);
}
