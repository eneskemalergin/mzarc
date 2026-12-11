//! The calibration curve of profile spectra.
//!
//! An instrument samples a profile spectrum at equal steps of a frequency or a flight time, so
//! its points are bins `n` of one curve: `m/z = y + c * y^2`, where `y` is the inverse square of
//! `a + b * n` for a frequency and the square of it for a time. A spectrum stored as its curve,
//! its bin numbers, and what is left of each value needs far fewer bits than the values.
//!
//! Every result is a sequence of IEEE 754 additions, multiplications, divisions, square roots,
//! and roundings in a fixed order, so all targets fit the same curves and compute the same
//! predictions.

const std = @import("std");
const fill = @import("block_common.zig").fill;

pub const Axis = enum(u8) {
    frequency = 1,
    time = 2,
};

/// Bin numbers stay below this, so a bin times the upper half of `b` is exact.
pub const max_bin = 1 << 26;

pub const Curve = struct {
    axis: Axis,
    a: f64,
    b: f64,
    c: f64,

    /// The m/z of each bin.
    pub fn evaluate(self: Curve, bins: []const u32, out: []f64) void {
        switch (self.axis) {
            inline else => |axis| {
                const terms = self.split();
                var i: usize = 0;
                while (i + 4 <= bins.len) : (i += 4) out[i..][0..4].* = terms.at(axis, 4, bins[i..][0..4].*);
                while (i < bins.len) : (i += 1) out[i] = terms.at(axis, 1, .{bins[i]})[0];
            },
        }
    }

    pub fn split(self: Curve) Terms {
        const b_high: f64 = @bitCast(@as(u64, @bitCast(self.b)) & ~@as(u64, (1 << 26) - 1));
        return .{ .a = self.a, .b_high = b_high, .b_low = self.b - b_high, .c = self.c };
    }

    pub const Terms = struct {
        a: f64,
        b_high: f64,
        b_low: f64,
        c: f64,

        /// The m/z of `n` bins. `a + b * bin` is carried with its rounding error, which would be
        /// most of the result's.
        pub inline fn at(self: Terms, comptime axis: Axis, comptime n: comptime_int, bins: @Vector(n, u32)) @Vector(n, f64) {
            const V = @Vector(n, f64);
            const bin: V = @floatFromInt(@as(@Vector(n, i32), @bitCast(bins)));
            const a: V = @splat(self.a);
            const two: V = @splat(2.0);
            const product = @as(V, @splat(self.b_high)) * bin;
            const rough = a + product;
            const added = rough - a;
            const rest = ((a - (rough - added)) + (product - added)) + @as(V, @splat(self.b_low)) * bin;
            const sum = rough + rest;
            const low = rest - (sum - rough);
            const y = switch (axis) {
                .frequency => blk: {
                    const inverse = @as(V, @splat(1.0)) / (sum * sum);
                    break :blk inverse - two * inverse * (low * (inverse * sum));
                },
                .time => sum * sum + two * sum * low,
            };
            return y + @as(V, @splat(self.c)) * y * y;
        }
    };

    /// `a + b * n` of an m/z.
    fn position(self: Curve, mz: f64) f64 {
        // Two rounds reach the last digit: `c * y` is about a millionth.
        const first = mz - self.c * mz * mz;
        const y = mz - self.c * first * first;
        return switch (self.axis) {
            .frequency => 1.0 / @sqrt(y),
            .time => @sqrt(y),
        };
    }
};

/// Spectra with fewer points are not worth a curve.
const min_points = 64;

/// A fit looks at windows of consecutive points, spread evenly over the spectrum.
const window = 16;
const windows = 128;
const sample_points = window * windows;

/// Fits the curves of spectra.
///
/// An instrument may shift each run of points by an amount of its own, which it adds to the m/z.
/// The shift says nothing about the curve, so a fit only compares points that share one.
pub const Fitter = struct {
    mz: [sample_points]f64 = undefined,
    bins: [sample_points]u32 = undefined,
    predicted: [sample_points]f64 = undefined,
    len: usize = 0,

    /// Fits the curve of one spectrum and numbers its points in `bins`, the first one 0. `guess`
    /// is the curve of a similar spectrum. Null when the points do not lie on a curve.
    pub fn fit(self: *Fitter, mz: []const f64, guess: ?Curve, bins: []u32) ?Curve {
        if (mz.len < min_points or !(mz[0] > 0)) return null;
        // Consecutive points around the middle of the spectrum tell whether a curve can fit.
        const n = @min(mz.len, 512);
        const middle = mz[(mz.len - n) / 2 ..][0..n];
        if (guess) |g| if (onGrid(middle, g)) if (self.settle(mz, g, bins)) |curve| return curve;
        // Over a short range both axes can look right, so the second is tried when the first fails.
        for ([_]Axis{ .frequency, .time }) |axis| {
            const plain = plainCurve(middle, axis);
            if (onGrid(middle, plain)) if (self.settle(mz, plain, bins)) |curve| return curve;
        }
        return null;
    }

    /// Improves a first curve until it fits the spectrum. Null when it does not.
    fn settle(self: *Fitter, mz: []const f64, first: Curve, bins: []u32) ?Curve {
        var curve = first;
        curve.a = curve.position(mz[0]);
        for (0..3) |_| {
            const doubt = number(curve, mz, bins) orelse return null;
            self.sample(mz, bins);
            curve = self.refine(curve) orelse return null;
            // Gaps that are clearly a whole number of steps long are counted right.
            if (doubt < 0.3) break;
        }
        return if (self.fits(curve)) curve else null;
    }

    fn sample(self: *Fitter, mz: []const f64, bins: []const u32) void {
        self.len = @min(mz.len, sample_points);
        if (mz.len <= sample_points) {
            @memcpy(self.mz[0..mz.len], mz);
            @memcpy(self.bins[0..mz.len], bins);
            return;
        }
        for (0..windows) |w| {
            const at = w * (mz.len - window) / (windows - 1);
            @memcpy(self.mz[w * window ..][0..window], mz[at..][0..window]);
            @memcpy(self.bins[w * window ..][0..window], bins[at..][0..window]);
        }
    }

    /// Corrects a curve until the sample no longer improves it.
    fn refine(self: *Fitter, first: Curve) ?Curve {
        // The middle step of each window comes first, because no change of shift can reach it.
        // Then groups of points give the last digits.
        const middle_rounds = 2;
        const group_rounds = 2;
        var curve = first;
        var best = first;
        var best_miss = std.math.inf(f64);
        for (0..10) |round| {
            curve.evaluate(self.bins[0..self.len], self.predicted[0..self.len]);
            const typical = self.typicalMiss();
            const last = round >= middle_rounds + group_rounds and !(typical * 4 < best_miss);
            // Rounds near the end differ by chance only, and the later one saw more points.
            if (typical < best_miss * 1.1) {
                best = curve;
                best_miss = typical;
            }
            if (last) break;
            var sums: Sums = .{ .curve = curve, .middle = self.bins[self.len / 2] };
            if (round < middle_rounds) {
                self.addMiddles(&sums);
            } else {
                self.addGroups(&sums, 12.0 * typical + 4.0 * std.math.floatEps(f64));
            }
            curve = sums.solve() orelse return null;
            if (!(curve.a > 0) or !(@abs(curve.c) * self.mz[self.len - 1] < 0.01)) return null;
        }
        return best;
    }

    /// How much the prediction misses the step to point `i` of the sample.
    fn miss(self: *const Fitter, i: usize) f64 {
        return (self.mz[i] - self.predicted[i]) - (self.mz[i - 1] - self.predicted[i - 1]);
    }

    /// Whether point `i` of the sample lies one bin after its predecessor.
    fn follows(self: *const Fitter, i: usize) bool {
        return self.bins[i] == self.bins[i - 1] + 1;
    }

    /// About the median miss of single steps, as a share of the m/z: the upper end of the eighth
    /// of an octave that holds it.
    fn typicalMiss(self: *const Fitter) f64 {
        // An f64 without its lower 49 bits is its exponent and three bits. Counts start at 2^-64.
        const lowest = (1023 - 64) << 3;
        var counts: [65 * 8]u16 = undefined;
        fill(u16, &counts, 0);
        var n: usize = 0;
        var i: usize = 1;
        while (i < self.len) : (i += 3) {
            if (!self.follows(i)) continue;
            const place = @as(u64, @bitCast(@abs(self.miss(i)) / self.mz[i])) >> 49;
            counts[@min(place -| lowest, counts.len - 1)] += 1;
            n += 1;
        }
        var seen: usize = 0;
        for (counts, 0..) |count, place| {
            seen += count;
            if (seen * 2 > n) return @bitCast(@as(u64, lowest + place + 1) << 49);
        }
        return 0;
    }

    /// Whether most of the sample's points follow each other in single steps that the curve
    /// predicts to about 16 units in the last place.
    fn fits(self: *Fitter, curve: Curve) bool {
        curve.evaluate(self.bins[0..self.len], self.predicted[0..self.len]);
        var single: usize = 0;
        var close: usize = 0;
        for (1..self.len) |i| {
            if (!self.follows(i)) continue;
            single += 1;
            close += @intFromBool(@abs(self.miss(i)) <= 12.0 * std.math.floatEps(f64) * self.mz[i]);
        }
        return single * 2 >= self.len and close * 10 >= single * 8;
    }

    /// Adds the step with the middle miss of each window.
    fn addMiddles(self: *Fitter, sums: *Sums) void {
        var from: usize = 0;
        while (from < self.len) : (from += window) {
            var misses: [window]f64 = undefined;
            var places: [window]usize = undefined;
            var n: usize = 0;
            for (from + 1..@min(from + window, self.len)) |i| {
                if (!self.follows(i)) continue;
                const missed = self.miss(i);
                var k = n;
                while (k > 0 and misses[k - 1] > missed) : (k -= 1) {
                    misses[k] = misses[k - 1];
                    places[k] = places[k - 1];
                }
                misses[k] = missed;
                places[k] = i;
                n += 1;
            }
            if (n != 0) self.addGroup(sums, places[n / 2] - 1, places[n / 2] + 1);
        }
    }

    /// Adds each group of points that follow each other without a miss above `limit`.
    fn addGroups(self: *Fitter, sums: *Sums, limit: f64) void {
        var from: usize = 0;
        for (1..self.len) |i| {
            if (@abs(self.miss(i)) <= limit * self.mz[i]) continue;
            self.addGroup(sums, from, i);
            from = i;
        }
        self.addGroup(sums, from, self.len);
    }

    fn addGroup(self: *Fitter, sums: *Sums, from: usize, to: usize) void {
        sums.add(self.mz[from..to], self.predicted[from..to], self.bins[from..to]);
    }
};

/// Normal equations of the corrections to a curve: to `b`, `a`, and `c`.
const Sums = struct {
    curve: Curve,
    /// Steps are counted from here, which keeps `b` and `a` apart.
    middle: u32,
    m: [3][4]f64 = @splat(@splat(0)),

    /// Adds points that share one unknown shift.
    fn add(self: *Sums, mz: []const f64, predicted: []const f64, bins: []const u32) void {
        if (mz.len < 2) return;
        const curve = self.curve;
        var first: [4]f64 = undefined;
        var sums: [4]f64 = @splat(0);
        var products: [3][4]f64 = @splat(@splat(0));
        for (mz, predicted, bins, 0..) |m, p, bin, i| {
            const n: f64 = @floatFromInt(@as(i32, @intCast(bin)));
            const t = curve.a + curve.b * n;
            const y = if (curve.axis == .frequency) 1.0 / (t * t) else t * t;
            const slope = (1.0 + 2.0 * curve.c * y) * (if (curve.axis == .frequency) -2.0 * y / t else 2.0 * t);
            const from_middle: f64 = @floatFromInt(@as(i32, @intCast(bin)) - @as(i32, @intCast(self.middle)));
            const row = [4]f64{ slope * from_middle, slope, y * y, m - p };
            if (i == 0) {
                first = row;
                continue;
            }
            for (0..4) |k| sums[k] += row[k] - first[k];
            for (0..3) |j| for (j..4) |k| {
                products[j][k] += (row[j] - first[j]) * (row[k] - first[k]);
            };
        }
        // The mean of the group, which holds its shift, is taken out.
        const count: f64 = @floatFromInt(mz.len);
        const weight = 1.0 / (mz[0] * mz[0]);
        for (0..3) |j| for (j..4) |k| {
            self.m[j][k] += weight * (products[j][k] - sums[j] * sums[k] / count);
        };
    }

    /// The corrected curve. What the points cannot tell keeps its value.
    fn solve(self: Sums) ?Curve {
        var m = self.m;
        var used: [3]bool = @splat(false);
        for (0..3) |k| {
            if (!(m[k][k] > 1e-11 * self.m[k][k])) continue;
            used[k] = true;
            for (k + 1..3) |i| {
                const f = m[k][i] / m[k][k];
                for (i..4) |j| m[i][j] -= f * m[k][j];
            }
        }
        if (!used[0]) return null;
        var x: [3]f64 = @splat(0);
        var k: usize = 3;
        while (k > 0) {
            k -= 1;
            if (!used[k]) continue;
            var v = m[k][3];
            for (k + 1..3) |j| v -= m[k][j] * x[j];
            x[k] = v / m[k][k];
        }
        const middle: f64 = @floatFromInt(@as(i32, @intCast(self.middle)));
        return .{
            .axis = self.curve.axis,
            .a = self.curve.a + (x[1] - x[0] * middle),
            .b = self.curve.b + x[0],
            .c = self.curve.c + x[2],
        };
    }
};

/// A curve without curvature whose step is the median one between neighbours.
fn plainCurve(mz: []const f64, axis: Axis) Curve {
    var curve: Curve = .{ .axis = axis, .a = 0, .b = 0, .c = 0 };
    var steps: [511]f64 = undefined;
    for (mz[1..], mz[0 .. mz.len - 1], steps[0 .. mz.len - 1]) |v, p, *s| s.* = curve.position(v) - curve.position(p);
    std.sort.pdq(f64, steps[0 .. mz.len - 1], {}, std.sort.asc(f64));
    curve.b = steps[(mz.len - 1) / 2];
    return curve;
}

/// Whether nine in ten neighbours lie a whole number of steps apart, within a fiftieth of a step.
fn onGrid(mz: []const f64, curve: Curve) bool {
    var hits: usize = 0;
    for (mz[1..], mz[0 .. mz.len - 1]) |v, p| {
        const steps = (curve.position(v) - curve.position(p)) / curve.b;
        if (!(steps > 0.5 and steps < max_bin)) continue;
        const whole: f64 = @floatFromInt(@as(i32, @intFromFloat(steps + 0.5)));
        // A long gap adds up the error of a first estimate, so it counts as a hit.
        hits += @intFromBool(whole > 50 or @abs(steps - whole) < 0.02);
    }
    return hits * 10 >= (mz.len - 1) * 9;
}

/// Numbers the points by the steps between them, and returns how far the worst gap is from a
/// whole number of steps. Null when the numbers grow too large.
fn number(curve: Curve, mz: []const f64, bins: []u32) ?f64 {
    const per_step = 1.0 / curve.b;
    var bin: u64 = 0;
    var doubt: f64 = 0;
    // The distance of the latest single step. The next one is almost the same.
    var single: f64 = 0;
    bins[0] = 0;
    for (mz[1..], mz[0 .. mz.len - 1], bins[1..]) |v, p, *out| {
        const distance = v - p;
        if (@abs(distance - single) < 0.25 * single) {
            single = distance;
            bin += 1;
        } else {
            const steps = (curve.position(v) - curve.position(p)) * per_step;
            if (!(steps < max_bin)) return null;
            const whole: u32 = if (steps >= 1.5) @intFromFloat(steps + 0.5) else 1;
            doubt = @max(doubt, @abs(steps - @as(f64, @floatFromInt(@as(i32, @intCast(whole))))));
            single = if (whole == 1) distance else 0;
            bin += whole;
        }
        if (bin >= max_bin) return null;
        out.* = @intCast(bin);
    }
    return doubt;
}

// --- Tests ---

/// Profile points of a curve: runs of 6 to 20 bins with gaps between them. Each run has a shift
/// of its own when `shifted`.
fn testPoints(r: std.Random, curve: Curve, shifted: bool, last_bin: u32, mz: []f64, bins: []u32) usize {
    var n: usize = 0;
    var bin: u32 = 0;
    while (n + 20 <= mz.len) {
        const run = r.intRangeAtMost(u32, 6, 20);
        if (bin + run > last_bin) break;
        const shift = if (shifted and r.boolean()) 2e-5 * r.float(f64) else 0;
        for (0..run) |_| {
            bins[n] = bin;
            const t = curve.a + curve.b * @as(f64, @floatFromInt(bin));
            const y = if (curve.axis == .frequency) 1.0 / (t * t) else t * t;
            mz[n] = y + curve.c * y * y + shift;
            n += 1;
            bin += 1;
        }
        // Mostly short gaps, and some of thousands of bins.
        bin += if (r.uintLessThan(u32, 30) == 0) r.uintLessThan(u32, last_bin / 40) else r.uintLessThan(u32, 40);
    }
    return n;
}

test "[property] - [curve fit]: numbers every bin and predicts each step to a few units" {
    const gpa = std.testing.allocator;
    const fitter = try gpa.create(Fitter);
    defer gpa.destroy(fitter);
    const room: usize = 12_000;
    const mz = try gpa.alloc(f64, room);
    defer gpa.free(mz);
    const predicted = try gpa.alloc(f64, room);
    defer gpa.free(predicted);
    const bins = try gpa.alloc(u32, room);
    defer gpa.free(bins);
    const found = try gpa.alloc(u32, room);
    defer gpa.free(found);
    var prng = std.Random.DefaultPrng.init(64);
    const r = prng.random();

    var guess: ?Curve = null;
    for (0..60) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        const orbitrap = round % 2 == 0;
        const true_curve: Curve = if (orbitrap)
            .{ .axis = .frequency, .a = 0.1, .b = -9.4425e-8 * (1.0 + 1e-6 * r.float(f64)), .c = -3e-9 * r.float(f64) }
        else
            .{ .axis = .time, .a = 5.0 + r.float(f64), .b = 1.8e-4, .c = 2e-8 * r.float(f64) };
        const n = testPoints(r, true_curve, orbitrap, if (orbitrap) 780_000 else 200_000, mz[0 .. room >> @intCast(round % 6)], bins);
        const curve = fitter.fit(mz[0..n], guess, found[0..n]) orelse return error.TestUnexpectedResult;
        guess = if (round % 3 == 0) null else curve;

        try std.testing.expectEqual(true_curve.axis, curve.axis);
        for (found[0..n], bins[0..n]) |got, want| try std.testing.expectEqual(want - bins[0], got);
        curve.evaluate(found[0..n], predicted[0..n]);
        var single: usize = 0;
        var close: usize = 0;
        for (1..n) |i| {
            if (bins[i] != bins[i - 1] + 1) continue;
            single += 1;
            const miss = (mz[i] - predicted[i]) - (mz[i - 1] - predicted[i - 1]);
            close += @intFromBool(@abs(miss) <= 8.0 * std.math.floatEps(f64) * mz[i]);
        }
        try std.testing.expect(close * 100 >= single * 98);
    }
}

test "[edge] - [curve fit]: gives up on points that lie on no curve" {
    const gpa = std.testing.allocator;
    const fitter = try gpa.create(Fitter);
    defer gpa.destroy(fitter);
    var prng = std.Random.DefaultPrng.init(65);
    const r = prng.random();
    var mz: [3000]f64 = undefined;
    var bins: [3000]u32 = undefined;

    var v: f64 = 100.0;
    for (&mz) |*m| {
        v += r.float(f64);
        m.* = v;
    }
    try std.testing.expectEqual(null, fitter.fit(&mz, null, &bins));
    try std.testing.expectEqual(null, fitter.fit(mz[0..min_points], null, bins[0..min_points]));
    // A grid that stops being one halfway.
    for (mz[0..1500], 0..) |*m, i| m.* = (10.0 + 1e-3 * @as(f64, @floatFromInt(i))) * (10.0 + 1e-3 * @as(f64, @floatFromInt(i)));
    for (mz[1500..]) |*m| m.* += 200.0;
    try std.testing.expectEqual(null, fitter.fit(&mz, null, &bins));
    // Equal, zero, and endless values.
    for ([_]f64{ 0.0, 5.0, std.math.floatMin(f64), std.math.floatMax(f64) }) |value| {
        @memset(&mz, value);
        try std.testing.expectEqual(null, fitter.fit(&mz, null, &bins));
        // A guess does not change that.
        try std.testing.expectEqual(null, fitter.fit(&mz, .{ .axis = .time, .a = 10, .b = 1e-3, .c = 0 }, &bins));
    }
}

test "[property] - [curve]: predictions are right to two units and do not depend on the vector" {
    var prng = std.Random.DefaultPrng.init(66);
    const r = prng.random();
    for ([_]Curve{
        .{ .axis = .frequency, .a = 0.1, .b = -9.4425123456789e-8, .c = -2.316275e-9 },
        .{ .axis = .time, .a = 5.123456789, .b = 1.8765432109e-4, .c = 1.7654321e-8 },
    }) |curve| {
        var bins: [403]u32 = undefined;
        for (&bins) |*bin| bin.* = r.uintLessThan(u32, 780_000);
        var together: [403]f64 = undefined;
        curve.evaluate(&bins, &together);
        for (bins, together) |bin, mz| {
            var alone: [1]f64 = undefined;
            curve.evaluate(&.{bin}, &alone);
            try std.testing.expectEqual(alone[0], mz);

            const t = @as(f128, curve.a) + @as(f128, curve.b) * @as(f128, @floatFromInt(bin));
            const y = if (curve.axis == .frequency) 1.0 / (t * t) else t * t;
            const exact = y + @as(f128, curve.c) * y * y;
            try std.testing.expect(@abs(@as(f128, mz) - exact) <= 2.0 * std.math.floatEps(f64) * exact);
        }
    }
}
