//! Decimal numbers as binary floats that print back exactly.
//!
//! A number is kept as an f32 or f64, its count of significant digits, and a layout. Its digits are
//! those of the exact decimal expansion of the float, rounded half to even. So a 32-bit float that
//! was printed with all its digits comes back, and so does a 64-bit one printed to a few places. The
//! encoder takes a float only when it prints as the very same text.

const std = @import("std");

pub const MAX_TEXT = 40;
const MAX_DIGITS = 19;

pub const Layout = packed struct(u8) {
    notation: enum(u2) { fixed, small_e, large_e, _ } = .fixed,
    plus: bool = false,
    more_exponent_digits: u2 = 0,
    _: u2 = 0,
    is_wide: bool = false,
};

pub const Float = struct {
    bits: u64,
    digits: u8,
    layout: Layout,

    pub fn value(self: Float) f64 {
        return if (self.layout.is_wide) @bitCast(self.bits) else @as(f32, @bitCast(@as(u32, @truncate(self.bits))));
    }
};

pub const PAIRS: [100][2]u8 = blk: {
    var pairs: [100][2]u8 = undefined;
    for (&pairs, 0..) |*pair, i| pair.* = .{ '0' + i / 10, '0' + i % 10 };
    break :blk pairs;
};

fn powersOf10(comptime Int: type, comptime count: usize) [count]Int {
    var powers: [count]Int = undefined;
    powers[0] = 1;
    for (powers[1..], powers[0 .. count - 1]) |*power, last| power.* = 10 * last;
    return powers;
}

const POWERS = powersOf10(u64, 20);
const LARGE_POWERS = powersOf10(u256, 78);

const Digits = struct { all: u64, exponent: i32 };

fn roundScaled(comptime Int: type, mantissa: u64, exponent: i32, scale: i32) ?Int {
    if (scale > 60 or scale < -38 or (exponent >= 0 and scale > 30)) return null;
    const shift: std.math.Log2Int(Int) = @intCast(@max(0, -exponent));
    var numerator: Int = @as(Int, mantissa) << @intCast(@max(0, exponent));
    var denominator: Int = @as(Int, 1) << shift;
    var quotient: Int = undefined;
    var remainder: Int = undefined;
    if (scale >= 0) {
        numerator *= if (Int == u256) LARGE_POWERS[@intCast(scale)] else POWERS[@intCast(scale)];
        quotient = numerator >> shift;
        remainder = numerator & (denominator - 1);
    } else {
        denominator *= @intCast(LARGE_POWERS[@intCast(-scale)]);
        quotient = numerator / denominator;
        remainder = numerator - quotient * denominator;
    }
    const up = remainder > denominator - remainder or (remainder == denominator - remainder and quotient & 1 == 1);
    return quotient + @intFromBool(up);
}

fn digitsOf(value: f64, count: u8) ?Digits {
    if (count == 0 or count > MAX_DIGITS or !std.math.isFinite(value) or value == 0) return null;
    const bits: u64 = @bitCast(value);
    const biased: i32 = @intCast(bits >> 52 & 0x7ff);
    const fraction = bits & ((1 << 52) - 1);
    const mantissa = if (biased == 0) fraction else fraction | 1 << 52;
    const exponent = @as(i32, @max(biased, 1)) - 1075;
    if (exponent < -200 or exponent > 74) return null;
    const log2: i32 = 63 - @as(i32, @clz(mantissa)) + exponent;
    const lowest = log2 * 78913 >> 18;
    for ([_]i32{ lowest, lowest + 1 }) |first| {
        const scale = count - 1 - first;
        const small = exponent < 0 and exponent > -128 and scale >= 0 and scale < POWERS.len;
        const rounded: u256 = if (small)
            roundScaled(u128, mantissa, exponent, scale).?
        else
            roundScaled(u256, mantissa, exponent, scale) orelse return null;
        if (rounded < POWERS[count]) return .{ .all = @intCast(rounded), .exponent = first };
    }
    return null;
}

pub fn print(buffer: *[MAX_TEXT]u8, float: Float) ?[]const u8 {
    const value = float.value();
    const count = float.digits;
    const found = digitsOf(value, count) orelse return null;
    var digits: [MAX_DIGITS + 1]u8 = undefined;
    var rest = found.all;
    var i: usize = count;
    while (i >= 2) : (rest /= 100) {
        i -= 2;
        digits[i..][0..2].* = PAIRS[@intCast(rest % 100)];
    }
    if (i == 1) digits[0] = @intCast('0' + rest);

    var out: std.ArrayList(u8) = .initBuffer(buffer);
    if (value < 0) out.appendAssumeCapacity('-');
    if (float.layout.notation == .fixed) {
        if (found.exponent >= count) return null;
        if (found.exponent < 0) {
            const zeros: usize = @intCast(-found.exponent - 1);
            if (out.items.len + "0.".len + zeros + count > MAX_TEXT) return null;
            out.appendSliceAssumeCapacity("0.");
            out.appendNTimesAssumeCapacity('0', zeros);
            out.appendSliceAssumeCapacity(digits[0..count]);
            return out.items;
        }
        const whole: usize = @intCast(found.exponent + 1);
        out.appendSliceAssumeCapacity(digits[0..whole]);
        if (whole < count) out.appendAssumeCapacity('.');
        out.appendSliceAssumeCapacity(digits[whole..count]);
        return out.items;
    }
    out.appendAssumeCapacity(digits[0]);
    if (count > 1) out.appendAssumeCapacity('.');
    out.appendSliceAssumeCapacity(digits[1..count]);
    out.appendAssumeCapacity(if (float.layout.notation == .small_e) 'e' else 'E');
    if (found.exponent < 0) out.appendAssumeCapacity('-') else if (float.layout.plus) out.appendAssumeCapacity('+');
    const size = @abs(found.exponent);
    var place: usize = if (size < 10) 1 else if (size < 100) 2 else 3;
    place = @max(place, @as(usize, float.layout.more_exponent_digits) + 1);
    while (place > 0) {
        place -= 1;
        out.appendAssumeCapacity(@intCast('0' + size / POWERS[place] % 10));
    }
    return out.items;
}

pub fn parse(text: []const u8) ?Float {
    if (text.len == 0 or text.len > MAX_TEXT) return null;
    var layout: Layout = .{};
    const mantissa = if (std.mem.indexOfAny(u8, text, "eE")) |at| blk: {
        var exponent = text[at + 1 ..];
        layout.notation = if (text[at] == 'e') .small_e else .large_e;
        layout.plus = std.mem.startsWith(u8, exponent, "+");
        if (layout.plus or std.mem.startsWith(u8, exponent, "-")) exponent = exponent[1..];
        if (exponent.len == 0 or exponent.len > 4) return null;
        layout.more_exponent_digits = @intCast(exponent.len - 1);
        break :blk text[0..at];
    } else text;
    const first = std.mem.indexOfNone(u8, mantissa, "-0.") orelse return null;
    const digits = mantissa.len - first - std.mem.count(u8, mantissa[first..], ".");
    if (digits > MAX_DIGITS) return null;
    return parseAs(f32, text, @intCast(digits), layout) orelse parseAs(f64, text, @intCast(digits), layout);
}

fn parseAs(comptime T: type, text: []const u8, digits: u8, layout: Layout) ?Float {
    const Bits = std.meta.Int(.unsigned, @bitSizeOf(T));
    const value = std.fmt.parseFloat(T, text) catch return null;
    var float: Float = .{ .bits = @as(Bits, @bitCast(value)), .digits = digits, .layout = layout };
    float.layout.is_wide = T == f64;
    var buffer: [MAX_TEXT]u8 = undefined;
    const printed = print(&buffer, float) orelse return null;
    return if (std.mem.eql(u8, printed, text)) float else null;
}

// --- Tests ---

fn expectPrints(text: []const u8) !void {
    var buffer: [MAX_TEXT]u8 = undefined;
    const float = parse(text) orelse {
        std.debug.print("no float: {s}\n", .{text});
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqualStrings(text, print(&buffer, float).?);
}

test "[property] - [numbers]: a float prints as the text it was taken for" {
    for ([_][]const u8{
        "767.998291015625", "157.110610961914",    "175.02197265625",                       "200.0",              "10.332522748267",
        "1.164361303e09",   "9.4803075e05",        "594.7115478515625",                     "2.7278823852539062", "126.0",
        "0.5",              "0.000123",            "-3.5e-07",                              "1E+10",              "1.0E7",
        "6822.0",           "1.0586726665496826",  "717.6914875738624",                     "0.0012",             "-12.75",
        "999.96",           "1e09",                "0.00000000000000000000000000000001234", "2.5e-38",            "1.7976931e+30",
        "0.1",              "4611686018427387904", "1.5e0030",                              "1e-0001",
    }) |text| try expectPrints(text);
    for ([_][]const u8{
        "05.5", "1.", "0", "0.0", "1e", "1e+", "1e00001", "12345678901234567890", "9007199254740993", "1e300", "1e-300",
    }) |text| {
        try std.testing.expectEqual(null, parse(text));
    }
}

test "[property] - [numbers]: random floats print as they were written" {
    var prng = std.Random.DefaultPrng.init(std.testing.random_seed);
    const random = prng.random();
    var buffer: [64]u8 = undefined;
    for (0..5000) |_| {
        const value = (random.float(f64) - 0.5) * std.math.pow(f64, 10, @floatFromInt(random.intRangeAtMost(i32, -4, 12)));
        try expectPrints(try std.fmt.bufPrint(&buffer, "{e}", .{value}));
        try expectPrints(try std.fmt.bufPrint(&buffer, "{e}", .{@as(f32, @floatCast(value))}));
        if (@abs(value) > 0.001 and @abs(value) < 1e9) try expectPrints(try std.fmt.bufPrint(&buffer, "{d:.6}", .{value}));
    }
}

test "[edge] - [numbers]: digits round half to even, and refuse what the text has no room for" {
    const Case = struct { value: f64, digits: u8, text: ?[]const u8 };
    for ([_]Case{
        .{ .value = 2.5, .digits = 1, .text = "2" },
        .{ .value = 3.5, .digits = 1, .text = "4" },
        .{ .value = 0.125, .digits = 2, .text = "0.12" },
        .{ .value = 999.96, .digits = 4, .text = "1000" },
        .{ .value = 25, .digits = 1, .text = null },
        .{ .value = 45e20, .digits = 1, .text = null },
        .{ .value = 1e-38, .digits = 1, .text = "0.00000000000000000000000000000000000001" },
        .{ .value = 1e-38, .digits = 2, .text = null },
        .{ .value = -1e-38, .digits = 1, .text = null },
        .{ .value = 0, .digits = 1, .text = null },
        .{ .value = std.math.inf(f64), .digits = 1, .text = null },
        .{ .value = 1, .digits = 0, .text = null },
        .{ .value = 1, .digits = 20, .text = null },
    }) |case| {
        var buffer: [MAX_TEXT]u8 = undefined;
        const got = print(&buffer, .{ .bits = @bitCast(case.value), .digits = case.digits, .layout = .{ .is_wide = true } });
        if (case.text) |text| try std.testing.expectEqualStrings(text, got.?) else try std.testing.expectEqual(null, got);
    }
    for ([_]Case{
        .{ .value = 25, .digits = 1, .text = "2e1" },
        .{ .value = 35, .digits = 1, .text = "4e1" },
        .{ .value = 0x1p67 * 5, .digits = 2, .text = "7.4e20" },
        .{ .value = 0x1p126, .digits = 2, .text = "8.5e37" },
        .{ .value = 0x1p127, .digits = 2, .text = null },
        .{ .value = 0x1p-148, .digits = 2, .text = "2.8e-45" },
        .{ .value = 0x1p-149, .digits = 2, .text = null },
    }) |case| {
        var buffer: [MAX_TEXT]u8 = undefined;
        const layout: Layout = .{ .is_wide = true, .notation = .small_e };
        const got = print(&buffer, .{ .bits = @bitCast(case.value), .digits = case.digits, .layout = layout });
        if (case.text) |text| try std.testing.expectEqualStrings(text, got.?) else try std.testing.expectEqual(null, got);
    }
}
