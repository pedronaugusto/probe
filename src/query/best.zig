//! The first `top` of any number of things in an order, held in a heap with
//! the last of them on top.
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// The first of the `T`s given, as `before` orders them.
pub fn Of(comptime T: type, comptime before: fn (void, T, T) bool) type {
    return struct {
        const Best = @This();

        gpa: Allocator,
        /// At least one.
        top: u32,
        heap: std.ArrayList(T) = .empty,

        pub fn deinit(b: *Best) void {
            b.heap.deinit(b.gpa);
        }

        /// Whether `v` would be held.
        pub fn takes(b: *const Best, v: T) bool {
            return b.heap.items.len < b.top or before({}, v, b.heap.items[0]);
        }

        pub fn add(b: *Best, v: T) Allocator.Error!void {
            if (!b.takes(v)) return;
            const items = b.heap.items;
            if (items.len == b.top) {
                items[0] = v;
                return b.down();
            }
            try b.heap.append(b.gpa, v);
            var i = b.heap.items.len - 1;
            while (i > 0) {
                const parent = (i - 1) / 2;
                if (!before({}, b.heap.items[parent], b.heap.items[i])) break;
                std.mem.swap(T, &b.heap.items[parent], &b.heap.items[i]);
                i = parent;
            }
        }

        /// Moves the one on top down to its place, once it is another: a
        /// parent is after its children.
        pub fn down(b: *Best) void {
            const items = b.heap.items;
            var i: usize = 0;
            while (true) {
                var last = i;
                for ([_]usize{ 2 * i + 1, 2 * i + 2 }) |child| {
                    if (child < items.len and before({}, items[last], items[child])) last = child;
                }
                if (last == i) return;
                std.mem.swap(T, &items[i], &items[last]);
                i = last;
            }
        }

        /// Those held, in order.
        pub fn finish(b: *Best) []T {
            std.mem.sortUnstable(T, b.heap.items, {}, before);
            return b.heap.items;
        }
    };
}
