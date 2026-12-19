//! The package's sorts of keys, compiled once: pairs of u64 rising, the first then the
//! second. A sort of places by some value is one of keys (the value, the place), which keeps
//! equal values in their places' order as a stable sort does; keys that compare equal are
//! the same key, so the sort need not be stable. std's sorts are compiled again for each
//! element type and comparator, its stable one at about 6,400 LLVM instructions an instance
//! and its unstable one (pdq) at about 1,800, so probe's sorts are unstable wherever equal
//! elements cannot be told apart or a comparator orders every pair.
const std = @import("std");
const expect = @import("shakedown").expect;

/// A value and what decides between equal values.
pub const Key = [2]u64;

/// Sorts `keys` rising: by their first, then by their second.
pub fn rising(keys: []Key) void {
    std.mem.sortUnstable(Key, keys, {}, before);
}

fn before(_: void, a: Key, b: Key) bool {
    return a[0] < b[0] or (a[0] == b[0] and a[1] < b[1]);
}

test "keys rise by their first, then by their second" {
    var keys = [_]Key{ .{ 3, 1 }, .{ 1, 4 }, .{ 3, 0 }, .{ 0, std.math.maxInt(u64) }, .{ 1, 4 } };
    rising(&keys);
    try expect.equalSlices(Key, &.{ .{ 0, std.math.maxInt(u64) }, .{ 1, 4 }, .{ 1, 4 }, .{ 3, 0 }, .{ 3, 1 } }, &keys);
}
