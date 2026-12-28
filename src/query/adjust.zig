//! What a field's value adds to a score: a number from 0 to 1, by one of
//! three curves. A clause adjusted by it scores `1 + weight * gain` times
//! what it scored, so it scores `1 + weight` times at most.
//!
//! The curves are made of IEEE basic operations, whose bits are the same on
//! every target. An exponential's would not be.
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");
const aegis = @import("aegis");
const Schema = @import("../Schema.zig");

pub const Curve = union(enum) {
    /// The value itself, held to 0 to 1; of a `bool`, 1 when true.
    value,
    /// `value / (value + pivot)`: nothing at 0 or below it, a half at the
    /// pivot, near 1 far past it.
    saturation: f64,
    /// `scale / (scale + distance)`: 1 at the origin, a half `scale` away
    /// from it on either side. The origin is a column value.
    nearness: struct { origin: u64, scale: f64 },

    /// Whether the curve is one, of a field of `kind`: a pivot and a scale
    /// finite and above 0, an origin finite.
    pub fn valid(c: Curve, kind: Schema.ValueKind) bool {
        return switch (c) {
            .value => true,
            .saturation => |pivot| std.math.isFinite(pivot) and pivot > 0,
            .nearness => |n| std.math.isFinite(n.scale) and n.scale > 0 and std.math.isFinite(number(kind, n.origin)),
        };
    }

    /// The gain of a column value of a field of `kind`; of a NaN, 0.
    pub fn gain(c: Curve, kind: Schema.ValueKind, v: u64) f64 {
        switch (c) {
            .value => {
                const x = number(kind, v);
                return if (x > 0) @min(x, 1.0) else 0;
            },
            // Each divided through by what may be infinite.
            .saturation => |pivot| {
                const x = number(kind, v);
                return if (x > 0) 1 / (1 + pivot / x) else 0;
            },
            .nearness => |n| {
                const far = distance(kind, v, n.origin);
                return if (std.math.isNan(far)) 0 else 1 / (1 + far / n.scale);
            },
        }
    }
};

/// What a clause's score is multiplied by where the value's gain is `gain`:
/// rises with it, so it is most where the gain is 1.
pub fn factor(weight: f32, gain: f64) f32 {
    return @floatCast(1 + @as(f64, weight) * gain);
}

fn number(kind: Schema.ValueKind, v: u64) f64 {
    return switch (kind) {
        .unsigned => @floatFromInt(v),
        .signed => @floatFromInt(held(i64, v)),
        .float => held(f64, v),
        .boolean => if (v == 0) 0 else 1,
        .bytes => aegis.assert.never("a number adjusts a score"),
    };
}

fn held(comptime T: type, v: u64) T {
    return Schema.fromColumn(T, v) catch aegis.assert.never("every u64 is some i64's column value, and some f64's");
}

/// How far apart two column values are. Of integers it is taken before it
/// is rounded, so two instants near each other are told apart.
fn distance(kind: Schema.ValueKind, a: u64, b: u64) f64 {
    return switch (kind) {
        .float => @abs(number(kind, a) - number(kind, b)),
        else => @floatFromInt(@max(a, b) - @min(a, b)),
    };
}
