//! Exact decimal printing of binary floats, for the exact mode's number columns.
//!
//! A number text is rebuilt from a binary value (f32 or f64, widened to f64), its count of
//! significant digits `n`, and a layout byte. The digits are the value's exact expansion rounded
//! half-even to `n` digits, so a float32 printed with all of its 15 or so exact digits and a
//! double printed to 12 places both come back. The encoder keeps a value only when `render`
//! reproduces its text byte for byte; anything else stays text.

const std = @import("std");

/// Layout byte: bits 0-1 notation (0 fixed, 1 'e', 2 'E'); bit 2 '+' on positive exponents;
/// bits 3-4 minimum exponent digits minus one; bit 7 the value is f64 (else f32).
pub const Layout = u8;
pub const f64_bit: u8 = 0x80;

const pow10_u256: [78]u256 = blk: {
    var t: [78]u256 = undefined;
    t[0] = 1;
    for (1..78) |i| t[i] = t[i - 1] * 10;
    break :blk t;
};

const pow10_u64: [20]u64 = blk: {
    var t: [20]u64 = undefined;
    t[0] = 1;
    for (1..20) |i| t[i] = t[i - 1] * 10;
    break :blk t;
};

pub const pairs: [100][2]u8 = blk: {
    var t: [100][2]u8 = undefined;
    for (0..100) |i| t[i] = .{ '0' + i / 10, '0' + i % 10 };
    break :blk t;
};

pub const Digits = struct { q: u64, exp10: i32 };

/// The `n` most significant decimal digits of |v|, rounded half-even, as an integer `q` with
/// 10^(n-1) <= q < 10^n, and the decimal exponent of its first digit. Null when out of the
/// supported range: v zero or not finite, n outside 1 to 19, or the exponent of v's lowest
/// mantissa bit outside -200 to 74.
pub fn digits(v: f64, n: u8) ?Digits {
    if (n == 0 or n > 19 or !std.math.isFinite(v) or v == 0) return null;
    const bits: u64 = @bitCast(v);
    const be: i32 = @intCast((bits >> 52) & 0x7ff);
    var m: u64 = bits & ((1 << 52) - 1);
    var e: i32 = undefined;
    if (be == 0) {
        e = -1074;
    } else {
        m |= 1 << 52;
        e = be - 1075;
    }
    // |v| = num / 2^k exactly.
    if (e > 74) return null;
    if (e < -200) return null;
    const num: u256 = if (e >= 0) @as(u256, m) << @intCast(e) else m;
    const k: u8 = if (e >= 0) 0 else @intCast(-e);
    // floor(log10 |v|) from the binary exponent (log10(2) ~ 78913 / 2^18), corrected below.
    const e2: i32 = @as(i32, 63 - @as(i32, @clz(m))) + e;
    var exp10: i32 = (e2 * 78913) >> 18;
    var tries: u8 = 0;
    while (tries < 4) : (tries += 1) {
        const s = @as(i32, n) - 1 - exp10;
        // Fast path: 10^s < 2^64 and the shift fits 128 bits.
        if (s >= 0 and s <= 19 and e < 0 and k < 128) {
            const p: u128 = @as(u128, m) * pow10_u64[@intCast(s)];
            var q: u128 = p >> @intCast(k);
            const floor_q = q;
            const rem = p & ((@as(u128, 1) << @intCast(k)) - 1);
            const half = @as(u128, 1) << @intCast(k - 1);
            if (rem > half or (rem == half and q & 1 == 1)) q += 1;
            if (q >= pow10_u64[n]) {
                if (q == pow10_u64[n] and floor_q == pow10_u64[n] - 1) return .{ .q = pow10_u64[n - 1], .exp10 = exp10 + 1 };
                exp10 += 1;
                continue;
            }
            if (q < pow10_u64[n - 1]) {
                exp10 -= 1;
                continue;
            }
            return .{ .q = @intCast(q), .exp10 = exp10 };
        }
        // q = round(|v| * 10^s) = round(p / den), half to even.
        var p: u256 = num;
        var den: u256 = @as(u256, 1) << k;
        if (s >= 0) {
            // num < 2^128 and 10^s <= 10^38 < 2^127 when it matters; bound s for the product.
            if (s > 60 or (e >= 0 and s > 30)) return null;
            p = num * pow10_u256[@intCast(s)];
        } else {
            if (-s > 38) return null;
            den = den * pow10_u256[@intCast(-s)];
        }
        var q: u256 = undefined;
        var rem: u256 = undefined;
        if (s >= 0) {
            q = p >> k;
            rem = p & (den - 1);
        } else {
            q = p / den;
            rem = p - q * den;
        }
        const floor_q = q;
        if (rem > den - rem or (rem == den - rem and q & 1 == 1)) q += 1;
        if (q >= pow10_u64[n]) {
            if (q == pow10_u64[n] and floor_q == pow10_u64[n] - 1) {
                // Rounding carried into a new digit: 999.96 -> 1000.0.
                return .{ .q = pow10_u64[n - 1], .exp10 = exp10 + 1 };
            }
            exp10 += 1;
            continue;
        }
        if (q < pow10_u64[n - 1]) {
            exp10 -= 1;
            continue;
        }
        return .{ .q = @intCast(q), .exp10 = exp10 };
    }
    return null;
}

/// Writes the text for value `v` with `n` digits in `layout`; null when `digits` cannot.
pub fn render(buf: *[48]u8, v: f64, n: u8, layout: Layout) ?[]const u8 {
    const d = digits(v, n) orelse return null;
    var dg: [20]u8 = undefined;
    var q = d.q;
    var i: usize = n;
    while (i >= 2) {
        i -= 2;
        dg[i..][0..2].* = pairs[@intCast(q % 100)];
        q /= 100;
    }
    if (i == 1) dg[0] = @intCast('0' + q);
    var o: usize = 0;
    if (v < 0) {
        buf[o] = '-';
        o += 1;
    }
    const notation = layout & 3;
    if (notation == 0) {
        if (d.exp10 >= 0) {
            const int_len: usize = @intCast(d.exp10 + 1);
            // A value this large would need zeros past its digits.
            if (int_len > n) return null;
            @memcpy(buf[o..][0..int_len], dg[0..int_len]);
            o += int_len;
            if (int_len < n) {
                buf[o] = '.';
                o += 1;
                @memcpy(buf[o..][0 .. n - int_len], dg[int_len..n]);
                o += n - int_len;
            }
        } else {
            const zeros: usize = @intCast(-d.exp10 - 1);
            if (zeros + n + 2 > 46) return null;
            buf[o] = '0';
            buf[o + 1] = '.';
            o += 2;
            @memset(buf[o..][0..zeros], '0');
            o += zeros;
            @memcpy(buf[o..][0..n], dg[0..n]);
            o += n;
        }
        return buf[0..o];
    }
    buf[o] = dg[0];
    o += 1;
    if (n > 1) {
        buf[o] = '.';
        o += 1;
        @memcpy(buf[o..][0 .. n - 1], dg[1..n]);
        o += n - 1;
    }
    buf[o] = if (notation == 1) 'e' else 'E';
    o += 1;
    var x = d.exp10;
    if (x < 0) {
        buf[o] = '-';
        o += 1;
        x = -x;
    } else if (layout & 4 != 0) {
        buf[o] = '+';
        o += 1;
    }
    const min_digits: usize = ((layout >> 3) & 3) + 1;
    var eb: [4]u8 = undefined;
    var el: usize = 0;
    var ux: u32 = @intCast(x);
    while (true) {
        eb[3 - el] = @intCast('0' + ux % 10);
        el += 1;
        ux /= 10;
        if (ux == 0) break;
    }
    while (el < min_digits) {
        eb[3 - el] = '0';
        el += 1;
    }
    @memcpy(buf[o..][0..el], eb[4 - el ..]);
    o += el;
    return buf[0..o];
}

pub const Coded = struct { bits: u64, n: u8, layout: Layout };

/// Finds a binary value, digit count, and layout that `render` turns back into `text`.
pub fn code(text: []const u8) ?Coded {
    if (text.len == 0 or text.len > 40) return null;
    var i: usize = @intFromBool(text[0] == '-');
    // Significant digits: every digit of the mantissa after leading zeros.
    var n: usize = 0;
    var leading = true;
    var notation: u8 = 0;
    var exp_plus = false;
    var exp_digits: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c >= '0' and c <= '9') {
            if (leading and c == '0') continue;
            leading = false;
            n += 1;
        } else if (c == '.') {
            continue;
        } else if (c == 'e' or c == 'E') {
            notation = if (c == 'e') 1 else 2;
            i += 1;
            if (i < text.len and (text[i] == '+' or text[i] == '-')) {
                exp_plus = text[i] == '+';
                i += 1;
            }
            exp_digits = text.len - i;
            break;
        } else return null;
    }
    if (n == 0 or n > 19 or exp_digits > 4) return null;
    if (notation != 0 and exp_digits == 0) return null;
    var layout: u8 = notation | (if (exp_plus) @as(u8, 4) else 0);
    if (notation != 0) layout |= @as(u8, @intCast(@min(exp_digits, 4) - 1)) << 3;
    var buf: [48]u8 = undefined;
    if (std.fmt.parseFloat(f32, text)) |v32| {
        const v: f64 = v32;
        if (render(&buf, v, @intCast(n), layout)) |t| if (std.mem.eql(u8, t, text))
            return .{ .bits = @as(u32, @bitCast(v32)), .n = @intCast(n), .layout = layout };
    } else |_| {}
    if (std.fmt.parseFloat(f64, text)) |v| {
        if (render(&buf, v, @intCast(n), layout | f64_bit)) |t| if (std.mem.eql(u8, t, text))
            return .{ .bits = @bitCast(v), .n = @intCast(n), .layout = layout | f64_bit };
    } else |_| {}
    return null;
}

/// The value a coded number carries.
pub fn value(bits: u64, layout: Layout) f64 {
    return if (layout & f64_bit != 0) @bitCast(bits) else @as(f32, @bitCast(@as(u32, @truncate(bits))));
}

// --- Tests ---

test "[property] - [exact number columns]: coded numbers render back to their text" {
    const cases = [_][]const u8{
        "767.998291015625", "157.110610961914",   "175.02197265625",   "200.0",              "10.332522748267",
        "1.164361303e09",   "9.4803075e05",       "594.7115478515625", "2.7278823852539062", "126.0",
        "0.5",              "0.000123",           "-3.5e-07",          "1E+10",              "1.0E7",
        "6822.0",           "1.0586726665496826", "717.6914875738624", "0.0012",             "-12.75",
        "999.96",           "1e09",
    };
    var buf: [48]u8 = undefined;
    for (cases) |t| {
        const c = code(t) orelse return error.NotCoded;
        const back = render(&buf, value(c.bits, c.layout), c.n, c.layout).?;
        try std.testing.expectEqualStrings(t, back);
    }
    // Texts no layout reproduces stay text.
    for ([_][]const u8{ "05.5", "1.", "0", "1e", "0.0" }) |t| {
        if (code(t)) |c| {
            const back = render(&buf, value(c.bits, c.layout), c.n, c.layout).?;
            try std.testing.expectEqualStrings(t, back);
        }
    }
}

test "[property] - [exact number columns]: random doubles printed to fixed places or in exponent form come back" {
    var prng = std.Random.DefaultPrng.init(54);
    const r = prng.random();
    var tb: [64]u8 = undefined;
    var buf: [48]u8 = undefined;
    var coded: usize = 0;
    for (0..20000) |k| {
        const v = (r.float(f64) * 2000.0 - 1000.0) * std.math.pow(f64, 10, @floatFromInt(r.intRangeAtMost(i32, -4, 6)));
        const t = if (k % 2 == 0)
            std.fmt.bufPrint(&tb, "{d:.6}", .{v}) catch unreachable
        else
            std.fmt.bufPrint(&tb, "{e}", .{v}) catch unreachable;
        if (code(t)) |c| {
            coded += 1;
            const back = render(&buf, value(c.bits, c.layout), c.n, c.layout).?;
            try std.testing.expectEqualStrings(t, back);
        }
    }
    try std.testing.expect(coded > 15000);
}
