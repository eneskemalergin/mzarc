//! Tests the rounding of the lossy mode at its edges. `test_source_document.zig` checks its limits
//! on random values through whole archives.

const std = @import("std");
const quantize = @import("quantize");

test "[edge] - [m/z rounding]: goes to the nearest step up to the last code, and refuses what has none" {
    try std.testing.expectEqual(50_061_728, quantize.quantizeMz(100.1234567));
    try std.testing.expectEqual(100.123456, quantize.dequantizeMz(50_061_728));
    try std.testing.expectEqual(0, quantize.quantizeMz(-0.0));
    const limit: f64 = 0x1p64 / 500_000.0;
    try std.testing.expectEqual(1 << 63, quantize.quantizeMz(limit / 2));
    for ([_]f64{ limit, -1e-9, std.math.floatMax(f64), std.math.inf(f64), -std.math.inf(f64), std.math.nan(f64) }) |value| {
        try std.testing.expectEqual(null, quantize.quantizeMz(value));
    }
}

test "[edge] - [intensity rounding]: the largest value takes the last level, the smallest positive one never level 0" {
    const smallest = std.math.floatTrueMin(f32);
    for ([_]f32{ smallest, std.math.floatMin(f32), 1, 1.4e9, std.math.floatMax(f32) }) |largest| {
        const log_max = quantize.intensityLogMax(&.{ 0, largest, smallest });
        const level = quantize.quantizeIntensity(largest, log_max);
        try std.testing.expectEqual(quantize.INTENSITY_LEVELS, level);
        try std.testing.expectApproxEqRel(largest, quantize.dequantizeIntensity(level, log_max), 1e-5);
        if (largest != smallest) try std.testing.expectEqual(1, quantize.quantizeIntensity(smallest, log_max));
    }
    try std.testing.expectEqual(0, quantize.intensityLogMax(&.{ 0, -0.0 }));
    try std.testing.expectEqual(0, quantize.quantizeIntensity(-0.0, 0));
}

test "[property] - [intensity rounding]: no value of an array has a larger log1p than its largest value" {
    var prng = std.Random.DefaultPrng.init(std.testing.random_seed);
    const random = prng.random();
    var values: [512]f32 = undefined;
    for (0..200) |_| {
        var largest: f64 = 0;
        for (&values) |*value| {
            value.* = @bitCast(random.uintLessThan(u32, @bitCast(std.math.inf(f32))));
            largest = @max(largest, std.math.log1p(@as(f64, value.*)));
        }
        try std.testing.expectEqual(@as(f32, @floatCast(largest)), quantize.intensityLogMax(&values));
    }
}
