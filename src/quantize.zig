//! The rounding of the lossy mode. An m/z goes to the nearest multiple of 1 / `MZ_SCALE`. An
//! intensity goes to the nearest of `INTENSITY_LEVELS` levels, equal steps of `log1p` from zero to
//! the largest value of its array, but a positive one never to zero. A value that is negative or no
//! finite number has no code.
//!
//! The largest value has to have the largest `log1p`. That of Zig 0.16.0 never decreases over all
//! positive f32 values, which another compiler version has to show again.

const std = @import("std");

const MZ_SCALE = 500_000;
pub const INTENSITY_LEVELS = 16_384;

pub fn quantizeMz(value: f64) ?u64 {
    const code = @round(value * MZ_SCALE);
    if (!(value >= 0 and code < 0x1p64)) return null;
    return @intFromFloat(code);
}

pub fn dequantizeMz(code: u64) f64 {
    return @as(f64, @floatFromInt(code)) / MZ_SCALE;
}

pub fn intensityLogMax(values: []const f32) f32 {
    var largest: f32 = 0;
    for (values) |value| largest = if (value > largest) value else largest;
    return @floatCast(std.math.log1p(@as(f64, largest)));
}

pub fn quantizeIntensity(value: f32, log_max: f32) u16 {
    if (value == 0) return 0;
    const level = @round(std.math.log1p(@as(f64, value)) / @as(f64, log_max) * INTENSITY_LEVELS);
    return @intFromFloat(std.math.clamp(level, 1, INTENSITY_LEVELS));
}

pub fn dequantizeIntensity(level: u16, log_max: f32) f32 {
    const value = std.math.expm1(@as(f64, @floatFromInt(level)) / INTENSITY_LEVELS * @as(f64, log_max));
    return @floatCast(@min(value, std.math.floatMax(f32)));
}
