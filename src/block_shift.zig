//! What a value on a calibration curve is stored against.
//!
//! The peaks from the start of one run of zeros to the start of the next share a shift. It
//! counts units in the last place of f64 values, or eighths of a code.

const std = @import("std");
const common = @import("block_common.zig");

pub const Kind = enum { bits, codes };

/// Codes stay below this, where every whole f64 is exact.
pub const max_code = 1 << 52;

/// The whole number nearest to `v`, from 0 to below 2^52, as an integer. Halves go to the even
/// one. Unlike a conversion it has a vector form on every target.
pub inline fn toInt(comptime n: comptime_int, v: @Vector(n, f64)) @Vector(n, u64) {
    return @as(@Vector(n, u64), @bitCast(v + @as(@Vector(n, f64), @splat(0x1p52)))) & @as(@Vector(n, u64), @splat(max_code - 1));
}

/// An integer below 2^52 as an f64.
pub inline fn toFloat(comptime n: comptime_int, v: @Vector(n, u64)) @Vector(n, f64) {
    const bits = v | @as(@Vector(n, u64), @splat(0x4330000000000000));
    return @as(@Vector(n, f64), @bitCast(bits)) - @as(@Vector(n, f64), @splat(0x1p52));
}

/// A shift in the form `predict` takes.
pub inline fn amountOf(comptime kind: Kind, shift: i64) u64 {
    return switch (kind) {
        .bits => @bitCast(shift),
        .codes => @bitCast(0.125 * @as(f64, @floatFromInt(shift))),
    };
}

/// The values predicted for points of a curve with these m/z.
pub inline fn predict(comptime kind: Kind, comptime n: comptime_int, mz: @Vector(n, f64), amount: @Vector(n, u64), scale: f64) @Vector(n, u64) {
    switch (kind) {
        .bits => return @as(@Vector(n, u64), @bitCast(mz)) +% amount,
        .codes => {
            const code = mz * @as(@Vector(n, f64), @splat(scale)) + @as(@Vector(n, f64), @bitCast(amount));
            // A damaged curve may predict anything.
            const zero: @Vector(n, f64) = @splat(0);
            const possible = @select(f64, code >= zero, code, zero);
            const limit: @Vector(n, f64) = @splat(0x1p51);
            return toInt(n, @select(f64, possible < limit, possible, zero));
        },
    }
}

/// A rest whose zigzag form reaches this moves the shift of the peaks after it, because the
/// instrument changed it inside the run.
pub const moving = 16;

/// How far such a rest moves the shift.
pub inline fn move(comptime kind: Kind, rest: i64) i64 {
    return if (kind == .bits) rest else rest *% 8;
}

/// The shift that leaves little of `values`, or the one before when it does as well.
pub fn choose(comptime kind: Kind, values: []const u64, predicted: []const f64, scale: f64, before: i64) i64 {
    switch (kind) {
        .bits => {
            // The middle one of five tells the shift that most values share, and the mean of
            // those near it is the best estimate.
            const n = @min(values.len, 64);
            var five: [5]i64 = undefined;
            for (0..5) |i| {
                const v = difference(values, predicted, i * (n - 1) / 4);
                var k = i;
                while (k > 0 and five[k - 1] > v) : (k -= 1) five[k] = five[k - 1];
                five[k] = v;
            }
            const middle = five[2];
            var sum: i64 = 0;
            var near: i64 = 0;
            for (0..n) |i| {
                const off = difference(values, predicted, i) -% middle;
                const is_near = off <= 8 and off >= -8;
                sum += if (is_near) off else 0;
                near += @intFromBool(is_near);
            }
            const mean = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(near));
            const chosen = middle +% @as(i64, @intFromFloat(@floor(mean + 0.5)));
            return if (@abs(chosen -% before) <= 1) before else chosen;
        },
        .codes => {
            // Each code allows the shifts that round to it, and a shift that all of them allow
            // leaves nothing.
            var low = -std.math.inf(f64);
            var high = std.math.inf(f64);
            for (values, predicted) |v, p| {
                const rest = toFloat(1, .{v})[0] - p * scale;
                low = @max(low, rest - 0.5);
                high = @min(high, rest + 0.5);
            }
            const kept = 0.125 * @as(f64, @floatFromInt(before));
            if (kept >= low and kept <= high) return before;
            const middle = 0.5 * (low + high);
            return if (@abs(middle) < 0x1p48) @intFromFloat(@floor(middle * 8.0 + 0.5)) else 0;
        },
    }
}

inline fn difference(values: []const u64, predicted: []const f64, i: usize) i64 {
    return @bitCast(values[i] -% @as(u64, @bitCast(predicted[i])));
}

// --- Tests ---

test "[property] - [code numbers]: convert exactly and round halves to even" {
    for ([_]struct { f64, u64 }{
        .{ 0.0, 0 },                      .{ -0.0, 0 },                    .{ 0.5, 0 },
        .{ 1.5, 2 },                      .{ 2.5, 2 },                     .{ 2.5000000001, 3 },
        .{ 0x1p51 - 1.0, (1 << 51) - 1 }, .{ 0x1p52 - 1.0, max_code - 1 },
    }) |pair| {
        try std.testing.expectEqual(pair[1], toInt(1, .{pair[0]})[0]);
        try std.testing.expectEqual(@as(@Vector(4, u64), @splat(pair[1])), toInt(4, @splat(pair[0])));
    }
    var prng = std.Random.DefaultPrng.init(67);
    for (0..1000) |i| {
        const v = prng.random().int(u64) >> @intCast(12 + i % 52);
        try std.testing.expectEqual(@as(f64, @floatFromInt(v)), toFloat(1, .{v})[0]);
        try std.testing.expectEqual(v, toInt(1, toFloat(1, .{v}))[0]);
    }
}

test "[edge] - [prediction]: gives code zero where no code can be" {
    const half = amountOf(.codes, 4);
    for ([_]f64{ -1.0, std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64), 0x1p51, 1e300 }) |mz| {
        try std.testing.expectEqual(0, predict(.codes, 1, .{mz}, .{half}, 1.0)[0]);
    }
    try std.testing.expectEqual(100, predict(.codes, 1, .{99.5}, .{half}, 1.0)[0]);
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 99.5))) - 3, predict(.bits, 1, .{99.5}, .{amountOf(.bits, -3)}, 1.0)[0]);
}

test "[property] - [shift]: is the one most values share, or the one before" {
    var prng = std.Random.DefaultPrng.init(68);
    const r = prng.random();
    for (0..500) |round| {
        const n = 1 + round % 90;
        var predicted: [90]f64 = undefined;
        var values: [90]u64 = undefined;
        const units = r.intRangeAtMost(i64, -100_000, 100_000);
        for (predicted[0..n], values[0..n], 0..) |*p, *v, i| {
            p.* = 100.0 + r.float(f64) * 1000.0;
            // One value in ten lies far off.
            const off: i64 = if (n > 10 and i % 10 == 7) 1000 else r.intRangeAtMost(i64, -2, 2);
            v.* = @bitCast(@as(i64, @bitCast(p.*)) + units + off);
        }
        const chosen = choose(.bits, values[0..n], predicted[0..n], 0, 0);
        try std.testing.expect(@abs(chosen - units) <= 2);
        try std.testing.expectEqual(chosen + 1, choose(.bits, values[0..n], predicted[0..n], 0, chosen + 1));

        // Codes of shifted values leave nothing once the shift is known to an eighth.
        const shift = r.intRangeAtMost(i64, -80, 80);
        const scale = 500_000.0;
        for (predicted[0..n], values[0..n]) |p, *v| v.* = predict(.codes, 1, .{p}, .{amountOf(.codes, shift)}, scale)[0];
        const eighths = choose(.codes, values[0..n], predicted[0..n], scale, 0);
        for (predicted[0..n], values[0..n]) |p, v| {
            const rest: i64 = @bitCast(v -% predict(.codes, 1, .{p}, .{amountOf(.codes, eighths)}, scale)[0]);
            try std.testing.expect(@abs(rest) <= 1);
        }
        try std.testing.expectEqual(eighths, choose(.codes, values[0..n], predicted[0..n], scale, eighths));
    }
}
