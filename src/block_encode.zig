//! Block encoding. Every choice is made from the block's own values.

const std = @import("std");
const binary_reader = @import("binary_reader");
const quantize = @import("quantize");
const common = @import("block_common.zig");
const curves = @import("block_curve.zig");
const shifts = @import("block_shift.zig");
const streams = @import("block_streams.zig");

const Allocator = std.mem.Allocator;
const List = std.ArrayList(u8);
const RawSpectrum = binary_reader.RawSpectrum;
const fill = common.fill;
const sized = common.sized;
const zigzag = common.zigzag;

/// Encodes blocks one after another in buffers it keeps.
pub const Encoder = struct {
    gpa: Allocator,
    coder: streams.Encoder,
    fitter: curves.Fitter = .{},
    out: List = .empty,
    /// Where the bytes of the latest block went.
    parts: common.BlockParts = .{},

    /// The block's intensities, and then its m/z values, as the integers it stores.
    work: std.ArrayList(u64) = .empty,
    bytes: List = .empty,
    zero_runs: std.ArrayList(u32) = .empty,
    value_runs: std.ArrayList(u32) = .empty,
    /// The first and second values of runs.
    firsts: std.ArrayList(u32) = .empty,
    seconds: std.ArrayList(u32) = .empty,
    /// First m/z values of spectra, or shifts of runs.
    jumps: std.ArrayList(u64) = .empty,
    /// What curves leave of the values.
    rests: List = .empty,
    long_rests: std.ArrayList(u64) = .empty,
    steps: List = .empty,
    long_steps: std.ArrayList(u32) = .empty,
    /// Steps into the middle of a run of zeros.
    gaps: std.ArrayList(u32) = .empty,
    /// Bin numbers of a spectrum, or places of its values in the dictionary.
    places: std.ArrayList(u32) = .empty,
    predicted: std.ArrayList(f64) = .empty,
    merged: [2]std.ArrayList(u64) = .{ .empty, .empty },

    pub fn init(gpa: Allocator) !Encoder {
        return .{ .gpa = gpa, .coder = try .init(gpa) };
    }

    pub fn deinit(self: *Encoder) void {
        self.coder.deinit();
        inline for (.{ "out", "work", "bytes", "zero_runs", "value_runs", "firsts", "seconds", "jumps", "rests", "long_rests", "steps", "long_steps", "gaps", "places", "predicted" }) |name| {
            @field(self, name).deinit(self.gpa);
        }
        for (&self.merged) |*list| list.deinit(self.gpa);
    }

    /// Encodes one block, all but its checksum. `indices` says where each spectrum stands in the
    /// dump. The result is valid until the next call.
    pub fn encode(self: *Encoder, spectra: []const RawSpectrum, indices: []const u32, options: common.EncodeOptions) ![]u8 {
        var header = try startHeader(spectra, options);
        const out = &self.out;
        out.clearRetainingCapacity();
        try out.appendNTimes(self.gpa, 0, common.header_len);
        try self.encodeSpectra(spectra, indices, out);
        const intensity_at = out.items.len;
        const mz_shape = try MzShape.of(spectra, options);
        if (header.total_peaks != 0) try self.encodeIntensities(spectra, options, &header, out);
        const mz_at = out.items.len;
        if (header.total_peaks != 0) try self.encodeMz(spectra, options, mz_shape, &header, out);
        self.parts = .{ .spectra = intensity_at - common.header_len, .intensity = mz_at - intensity_at, .mz = out.items.len - mz_at };

        header.payload_bytes = @intCast(out.items.len - common.header_len);
        header.write(out.items[0..common.header_len]);
        return out.items;
    }

    fn startHeader(spectra: []const RawSpectrum, options: common.EncodeOptions) !common.BlockHeader {
        if (spectra.len == 0) return error.EmptyBlock;
        if (spectra.len > common.max_block_spectra) return error.BlockResourceLimit;
        if (options.mode == .lossy and options.mz_scale_factor == 0) return error.InvalidScaleFactor;
        if (options.mode == .lossy and options.intensity_quant == 0) return error.InvalidQuantFactor;
        const ms_level = spectra[0].ms_level;
        if (ms_level != 1 and ms_level != 2) return error.UnsupportedMsLevel;
        var rt_min = spectra[0].rt_seconds;
        var rt_max = rt_min;
        var peaks: usize = 0;
        for (spectra) |s| {
            if (s.ms_level != ms_level) return error.MixedMsLevel;
            if (s.mz.len != s.intensity.len) return error.MismatchedPeakArrays;
            if (s.rt_seconds < rt_min) rt_min = s.rt_seconds;
            if (s.rt_seconds > rt_max) rt_max = s.rt_seconds;
            peaks = try std.math.add(usize, peaks, s.mz.len);
        }
        try common.checkCounts(spectra.len, peaks);
        return .{
            .spectrum_count = @intCast(spectra.len),
            .ms_level = ms_level,
            .total_peaks = @intCast(peaks),
            .rt_min = rt_min,
            .rt_max = rt_max,
        };
    }

    /// The spectra's own values, as byte planes in one stream.
    fn encodeSpectra(self: *Encoder, spectra: []const RawSpectrum, indices: []const u32, out: *List) !void {
        const n = spectra.len;
        const bytes = try sized(u8, &self.bytes, self.gpa, 24 * n);
        var before: u32 = 0;
        var scan_id: u32 = 0;
        var rt: u32 = 0;
        for (spectra, indices, 0..) |s, index, i| {
            scatter(u32, bytes[i..], n, index -% before);
            scatter(u32, bytes[4 * n + i ..], n, s.scan_id -% scan_id);
            scatter(u32, bytes[8 * n + i ..], n, @as(u32, @bitCast(s.rt_seconds)) -% rt);
            scatter(u64, bytes[12 * n + i ..], n, @bitCast(s.precursor_mz));
            scatter(u32, bytes[20 * n + i ..], n, @intCast(s.mz.len));
            before = index;
            scan_id = s.scan_id;
            rt = @bitCast(s.rt_seconds);
        }
        try self.coder.write(out, bytes);
    }

    fn runs(self: *const Encoder) common.Runs {
        return .{ .zeros = self.zero_runs.items, .values = self.value_runs.items };
    }

    // --- Intensities ---

    fn encodeIntensities(self: *Encoder, spectra: []const RawSpectrum, options: common.EncodeOptions, header: *common.BlockHeader, out: *List) !void {
        const total: usize = header.total_peaks;
        header.intensity_values = for (spectra) |s| {
            if (!allWhole(s.intensity)) break if (options.mode == .lossy) .levels else .f32_bits;
        } else .integers;
        if (header.intensity_values == .levels) {
            header.intensity_quant = options.intensity_quant;
            for (spectra) |s| header.intensity_log_max = @max(header.intensity_log_max, quantize.intensityLogMax(s.intensity));
        }

        const work = try sized(u64, &self.work, self.gpa, total);
        const room = std.mem.bytesAsSlice(u32, std.mem.sliceAsBytes(work))[0..total];
        const values = room[0..switch (header.intensity_values) {
            inline else => |kind| try self.split(kind, spectra, header, room),
        }];

        // Runs of zeros and of other values, each in a stream of variable-length integers.
        if (values.len == total) {
            self.zero_runs.clearRetainingCapacity();
            self.value_runs.clearRetainingCapacity();
        }
        for ([_][]const u32{ self.zero_runs.items, self.value_runs.items }) |lengths| {
            self.bytes.clearRetainingCapacity();
            for (lengths) |length| try appendVarint(self.gpa, &self.bytes, length);
            try appendInt(self.gpa, out, u32, @intCast(self.bytes.items.len));
            try self.coder.write(out, self.bytes.items);
        }

        header.intensity_transform = self.chooseTransform(spectra, values);
        switch (header.intensity_transform) {
            .none => {},
            .differences => {
                var iterator = self.runs().iterator();
                var at: usize = 0;
                for (spectra) |s| {
                    const n = countValues(&iterator, s.mz.len);
                    var before: u32 = 0;
                    for (values[at..][0..n]) |*v| {
                        const now = v.*;
                        v.* = zigzag(u32, now -% before);
                        before = now;
                    }
                    at += n;
                }
            },
            .line => return self.encodeLine(spectra, values, out),
        }
        try self.coder.writePlanes(u32, out, values);
    }

    /// Writes the nonzero intensities to `values` as integers and the runs to their lists.
    /// Returns how many there are.
    fn split(self: *Encoder, comptime kind: common.IntensityValues, spectra: []const RawSpectrum, header: *const common.BlockHeader, values: []u32) !usize {
        const gpa = self.gpa;
        self.zero_runs.clearRetainingCapacity();
        self.value_runs.clearRetainingCapacity();
        var n: usize = 0;
        for (spectra) |s| {
            if (s.intensity.len == 0) continue;
            var zeros: u32 = 0;
            var run_start = n;
            for (s.intensity) |v| {
                const stored: u32 = switch (kind) {
                    .f32_bits => @bitCast(v),
                    .integers => @intCast(@as(i32, @intFromFloat(v))),
                    .levels => try quantize.quantizeIntensityValueScaled(v, header.intensity_quant, header.intensity_log_max),
                };
                if (stored != 0) {
                    values[n] = stored;
                    n += 1;
                    continue;
                }
                if (n != run_start) {
                    try self.zero_runs.append(gpa, zeros);
                    try self.value_runs.append(gpa, @intCast(n - run_start));
                    zeros = 0;
                    run_start = n;
                }
                zeros += 1;
            }
            try self.zero_runs.append(gpa, zeros);
            try self.value_runs.append(gpa, @intCast(n - run_start));
        }
        return n;
    }

    /// The transform that takes the fewest bits on a sample of the block's spectra.
    fn chooseTransform(self: *Encoder, spectra: []const RawSpectrum, values: []const u32) common.IntensityTransform {
        const sample = 8 << 10;
        const every = @max(1, @min(spectra.len / 4, values.len / sample));
        // Planes of the values, of the differences, and of the three columns of `line`.
        var counts: [5][4][256]u32 = undefined;
        for (&counts) |*planes| for (planes) |*plane| fill(u32, plane, 0);
        var iterator = self.runs().iterator();
        var at: usize = 0;
        for (spectra, 0..) |s, index| {
            var left = s.mz.len;
            var before: u32 = 0;
            while (left != 0) {
                const pair = iterator.next(left);
                left -= pair.len();
                const run = values[at..][0..pair.values];
                at += pair.values;
                if (index % every != 0) continue;
                for (run, 0..) |v, i| {
                    const difference = v -% before;
                    const line = if (i == 0) v else if (i == 1) zigzag(u32, difference) else zigzag(u32, difference -% (before -% run[i - 2]));
                    const column = @as(usize, 2) + @min(i, 2);
                    inline for (0..4) |k| {
                        counts[0][k][@as(u8, @truncate(v >> 8 * k))] += 1;
                        counts[1][k][@as(u8, @truncate(zigzag(u32, difference) >> 8 * k))] += 1;
                        counts[column][k][@as(u8, @truncate(line >> 8 * k))] += 1;
                    }
                    before = v;
                }
            }
        }
        var best: common.IntensityTransform = .none;
        var least: u64 = std.math.maxInt(u64);
        for ([_]common.IntensityTransform{ .none, .differences, .line }, [_][][4][256]u32{ counts[0..1], counts[1..2], counts[2..5] }) |transform, columns| {
            var size: u64 = 0;
            for (columns) |*planes| for (planes) |*plane| {
                size += streams.entropy(plane);
            };
            if (size < least) {
                least = size;
                best = transform;
            }
        }
        return best;
    }

    /// The first value of each run, the difference of the second from it, and the difference of
    /// each later one from the line through the two before, in columns of their own.
    fn encodeLine(self: *Encoder, spectra: []const RawSpectrum, values: []u32, out: *List) !void {
        const gpa = self.gpa;
        self.firsts.clearRetainingCapacity();
        self.seconds.clearRetainingCapacity();
        var iterator = self.runs().iterator();
        var from: usize = 0;
        var to: usize = 0;
        for (spectra) |s| {
            var left = s.mz.len;
            while (left != 0) {
                const pair = iterator.next(left);
                left -= pair.len();
                const run = values[from..][0..pair.values];
                from += pair.values;
                if (run.len == 0) continue;
                var before = run[0];
                try self.firsts.append(gpa, before);
                if (run.len == 1) continue;
                var slope = run[1] -% before;
                try self.seconds.append(gpa, zigzag(u32, slope));
                before = run[1];
                // The rest moves toward the front, never past what is still to be read.
                for (run[2..], values[to..][0 .. run.len - 2]) |v, *rest| {
                    const now = v -% before;
                    before = v;
                    rest.* = zigzag(u32, now -% slope);
                    slope = now;
                }
                to += run.len - 2;
            }
        }
        try self.coder.writePlanes(u32, out, self.firsts.items);
        try self.coder.writePlanes(u32, out, self.seconds.items);
        try self.coder.writePlanes(u32, out, values[0..to]);
    }

    // --- m/z ---

    /// What the m/z values of a block have in common.
    const MzShape = struct {
        /// Every value is an f32.
        single: bool = true,
        /// The values of each spectrum never decrease, and all are finite and not negative.
        ordered: bool = true,

        fn of(spectra: []const RawSpectrum, options: common.EncodeOptions) !MzShape {
            var shape: MzShape = .{};
            for (spectra) |s| {
                const mz = s.mz;
                if (mz.len == 0) continue;
                const V = @Vector(4, f64);
                var signs: @Vector(4, u64) = @splat(@as(u64, @bitCast(mz[0])));
                var single: u4 = if (isSingle(mz[0])) 0xf else 0;
                var rises: u4 = 0xf;
                var i: usize = 1;
                while (i + 4 <= mz.len) : (i += 4) {
                    const v: V = mz[i..][0..4].*;
                    const narrow: @Vector(4, f32) = @floatCast(v);
                    single &= @bitCast(@as(V, narrow) == v);
                    rises &= @bitCast(v >= @as(V, mz[i - 1 ..][0..4].*));
                    signs |= @bitCast(v);
                }
                while (i < mz.len) : (i += 1) {
                    if (!isSingle(mz[i])) single = 0;
                    if (!(mz[i] >= mz[i - 1])) rises = 0;
                    signs[0] |= @bitCast(mz[i]);
                }
                shape.single = shape.single and single == 0xf;
                // In order and finite at both ends, no value between them can be anything else.
                shape.ordered = shape.ordered and rises == 0xf and @reduce(.Or, signs) >> 63 == 0 and
                    std.math.isFinite(mz[0]) and std.math.isFinite(mz[mz.len - 1]);
            }
            if (!shape.ordered and options.mode == .lossless) return refuse(spectra);
            return shape;
        }

        fn isSingle(v: f64) bool {
            return @as(f64, @as(f32, @floatCast(v))) == v;
        }

        fn refuse(spectra: []const RawSpectrum) error{ InvalidMz, NonMonotonicInput } {
            for (spectra) |s| for (s.mz) |v| {
                if (!std.math.isFinite(v) or std.math.signbit(v)) return error.InvalidMz;
            };
            return error.NonMonotonicInput;
        }
    };

    fn encodeMz(self: *Encoder, spectra: []const RawSpectrum, options: common.EncodeOptions, shape: MzShape, header: *common.BlockHeader, out: *List) !void {
        header.mz_values = if (shape.single and shape.ordered) .f32_bits else if (options.mode == .lossy) .codes else .f64_bits;
        if (header.mz_values == .f32_bits) {
            const values = std.mem.bytesAsSlice(u32, std.mem.sliceAsBytes(self.work.items))[0..self.work.items.len];
            var at: usize = 0;
            for (spectra) |s| {
                const run = values[at..][0..s.mz.len];
                at += run.len;
                var i: usize = 0;
                while (i + 8 <= run.len) : (i += 8) {
                    const single: @Vector(8, f32) = @floatCast(@as(@Vector(8, f64), s.mz[i..][0..8].*));
                    run[i..][0..8].* = @as(@Vector(8, u32), @bitCast(single));
                }
                for (s.mz[i..], run[i..]) |mz, *v| v.* = @bitCast(@as(f32, @floatCast(mz)));
            }
            return self.encodeRepeatsOrDifferences(u32, spectra, values, header, out);
        }
        const values = self.work.items;
        if (header.mz_values == .codes and !try loadCodes(spectra, options.mz_scale_factor, values)) {
            // Values too large for codes are kept as they are.
            if (!shape.ordered) return error.Overflow;
            header.mz_values = .f64_bits;
        }
        const scale = options.mz_scale_factor;
        if (header.mz_values == .codes) header.mz_scale_factor = scale else loadBits(spectra, values);
        if (shape.ordered) if (try self.fitLongest(spectra)) |guess| {
            header.mz_transform = .curve;
            if (header.mz_values == .codes) {
                if (try self.encodeCurves(.codes, spectra, guess, values, @floatFromInt(scale), out)) return;
                _ = try loadCodes(spectra, scale, values);
            } else {
                if (try self.encodeCurves(.bits, spectra, guess, values, 0, out)) return;
                loadBits(spectra, values);
            }
        };
        return self.encodeRepeatsOrDifferences(u64, spectra, values, header, out);
    }

    fn loadBits(spectra: []const RawSpectrum, values: []u64) void {
        var at: usize = 0;
        for (spectra) |s| {
            @memcpy(values[at..][0..s.mz.len], @as([]const u64, @ptrCast(s.mz)));
            at += s.mz.len;
        }
    }

    /// The nearest multiples of 1 / `scale_factor`, halves away from zero. False when one is too
    /// large for a code.
    fn loadCodes(spectra: []const RawSpectrum, scale_factor: u32, values: []u64) !bool {
        const scale: f64 = @floatFromInt(scale_factor);
        var at: usize = 0;
        for (spectra) |s| {
            const run = values[at..][0..s.mz.len];
            at += run.len;
            const V = @Vector(4, f64);
            const end = shifts.max_code / 2;
            var possible: u4 = 0xf;
            var i: usize = 0;
            while (i + 4 <= run.len) : (i += 4) {
                const scaled = @as(V, s.mz[i..][0..4].*) * @as(V, @splat(scale));
                possible &= @bitCast(scaled >= @as(V, @splat(0)));
                possible &= @bitCast(scaled < @as(V, @splat(end)));
                run[i..][0..4].* = nearest(4, scaled);
            }
            while (i < run.len) : (i += 1) {
                const scaled = s.mz[i] * scale;
                if (!(scaled >= 0 and scaled < end)) possible = 0;
                run[i] = nearest(1, .{scaled})[0];
            }
            if (possible != 0xf) {
                for (s.mz) |mz| {
                    if (!std.math.isFinite(mz)) return error.InvalidMz;
                    if (mz < 0) return error.NegativeMz;
                }
                return false;
            }
            var ordered = true;
            if (run.len != 0) for (run[1..], run[0 .. run.len - 1]) |v, before| {
                ordered = ordered and v >= before;
            };
            if (!ordered) return error.NonMonotonicInput;
        }
        return true;
    }

    inline fn nearest(comptime n: comptime_int, scaled: @Vector(n, f64)) @Vector(n, u64) {
        const even = shifts.toInt(n, scaled);
        // A half that went down to the even number belongs one up.
        const half = scaled - shifts.toFloat(n, even) == @as(@Vector(n, f64), @splat(0.5));
        return even + @select(u64, half, @as(@Vector(n, u64), @splat(1)), @as(@Vector(n, u64), @splat(0)));
    }

    fn encodeRepeatsOrDifferences(self: *Encoder, comptime T: type, spectra: []const RawSpectrum, values: []T, header: *common.BlockHeader, out: *List) !void {
        if (spectra.len > 1 and repeats(T, values)) {
            header.mz_transform = .dictionary;
            return self.encodeDictionary(T, spectra, values, out);
        }
        header.mz_transform = .differences;
        self.jumps.clearRetainingCapacity();
        var from: usize = 0;
        var to: usize = 0;
        var start: T = 0;
        for (spectra) |s| {
            if (s.mz.len == 0) continue;
            const run = values[from..][0..s.mz.len];
            from += run.len;
            try self.jumps.append(self.gpa, zigzag(T, run[0] -% start));
            start = run[0];
            var before = start;
            for (run[1..], values[to..][0 .. run.len - 1]) |v, *difference| {
                const now = v;
                difference.* = now - before;
                before = now;
            }
            to += run.len - 1;
        }
        try self.coder.writePlanes(u64, out, self.jumps.items);
        try self.coder.writePlanes(T, out, values[0..to]);
    }

    /// Whether at most five in eight values are distinct, from a sample chosen by value, so that
    /// equal values are chosen together.
    fn repeats(comptime T: type, values: []const T) bool {
        const sample = 1024;
        var slots: [4 * sample]T = undefined;
        fill(T, &slots, 0);
        var seen: usize = 0;
        var distinct: usize = 0;
        // Values whose hash is at most this are about `sample` of all.
        const limit: u64 = std.math.maxInt(u64) / @max(sample, values.len) * sample;
        for (values) |v| {
            const hash = @as(u64, v) *% 0x9E3779B97F4A7C15;
            if (hash > limit or v == 0) continue;
            seen += 1;
            // The upper bits of the hash are small in all of the sample.
            var slot = (hash >> 20) % slots.len;
            while (slots[slot] != 0 and slots[slot] != v) slot = (slot + 1) % slots.len;
            distinct += @intFromBool(slots[slot] == 0);
            slots[slot] = v;
            if (seen == 2 * sample) break;
        }
        return seen >= 64 and distinct * 8 < seen * 5;
    }

    /// The block's distinct values, then each peak's step from the value before in that list.
    fn encodeDictionary(self: *Encoder, comptime T: type, spectra: []const RawSpectrum, values: []const T, out: *List) !void {
        const gpa = self.gpa;
        const distinct = try self.mergeDistinct(T, spectra, values);
        self.jumps.clearRetainingCapacity();
        self.clearSteps();
        var iterator = self.runs().iterator();
        var at: usize = 0;
        var start: u32 = 0;
        for (spectra) |s| {
            if (s.mz.len == 0) continue;
            const run = values[at..][0..s.mz.len];
            at += run.len;
            const places = try sized(u32, &self.places, gpa, run.len);
            var place: usize = std.sort.lowerBound(T, distinct, run[0], order(T));
            for (run, places) |v, *p| {
                // Mostly the next one, inside a run.
                place += if (place + 1 < distinct.len and distinct[place + 1] == v) 1 else below(T, distinct[place..], v);
                p.* = @intCast(place);
            }
            try self.jumps.append(gpa, zigzag(u32, places[0] -% start));
            start = places[0];
            try self.addSteps(&iterator, places);
        }

        try appendInt(gpa, out, u32, @intCast(distinct.len));
        try appendInt(gpa, out, u64, distinct[0]);
        var before = distinct[0];
        for (distinct[1..], distinct[0 .. distinct.len - 1]) |v, *difference| {
            const now = v;
            difference.* = now - before;
            before = now;
        }
        try self.coder.writePlanes(T, out, distinct[0 .. distinct.len - 1]);
        try self.coder.writePlanes(u64, out, self.jumps.items);
        try self.writeSteps(out);
    }

    fn order(comptime T: type) fn (T, T) std.math.Order {
        return struct {
            fn compare(wanted: T, item: T) std.math.Order {
                return std.math.order(wanted, item);
            }
        }.compare;
    }

    /// The distinct values of the block in order. The spectra are sorted already, so they are
    /// merged in pairs, dropping repeats on the way.
    fn mergeDistinct(self: *Encoder, comptime T: type, spectra: []const RawSpectrum, values: []const T) ![]T {
        for (&self.merged) |*list| _ = try sized(u64, list, self.gpa, values.len * @sizeOf(T) / 8 + 1);
        var from: []T = std.mem.bytesAsSlice(T, std.mem.sliceAsBytes(self.merged[0].items));
        var to: []T = std.mem.bytesAsSlice(T, std.mem.sliceAsBytes(self.merged[1].items));
        // Where each list ends.
        var ends: [common.max_block_spectra]usize = undefined;
        var lists: usize = 0;
        var at: usize = 0;
        var n: usize = 0;
        for (spectra) |s| {
            if (s.mz.len == 0) continue;
            const run = values[at..][0..s.mz.len];
            at += run.len;
            for (run, 0..) |v, i| {
                from[n] = v;
                n += @intFromBool(i == 0 or v != run[i - 1]);
            }
            ends[lists] = n;
            lists += 1;
        }
        while (lists > 1) {
            var merged: usize = 0;
            var start: usize = 0;
            n = 0;
            var list: usize = 0;
            while (list < lists) : (list += 2) {
                const a = from[start..ends[list]];
                const b = if (list + 1 < lists) from[ends[list]..ends[list + 1]] else a[a.len..];
                start = if (list + 1 < lists) ends[list + 1] else ends[list];
                var i: usize = 0;
                var j: usize = 0;
                while (i < a.len and j < b.len) {
                    const x = a[i];
                    const y = b[j];
                    to[n] = @min(x, y);
                    n += 1;
                    i += @intFromBool(x <= y);
                    j += @intFromBool(y <= x);
                }
                for ([_][]const T{ a[i..], b[j..] }) |rest| {
                    @memcpy(to[n..][0..rest.len], rest);
                    n += rest.len;
                }
                ends[merged] = n;
                merged += 1;
            }
            lists = merged;
            std.mem.swap([]T, &from, &to);
        }
        return from[0..ends[0]];
    }

    /// The curve of the block's longest spectrum, which decides whether the others are tried.
    fn fitLongest(self: *Encoder, spectra: []const RawSpectrum) !?curves.Curve {
        var longest: []const f64 = &.{};
        for (spectra) |s| if (s.mz.len > longest.len) {
            longest = s.mz;
        };
        return self.fitter.fit(longest, null, try sized(u32, &self.places, self.gpa, longest.len));
    }

    /// Stores spectra as calibration curves, bin numbers, and what is left of each value. False,
    /// with nothing written, when most of the block does not lie on curves. Uses up `values`.
    fn encodeCurves(self: *Encoder, comptime kind: shifts.Kind, spectra: []const RawSpectrum, first_guess: curves.Curve, values: []u64, scale: f64, out: *List) !bool {
        const gpa = self.gpa;
        var guess = first_guess;
        self.jumps.clearRetainingCapacity();
        self.clearSteps();
        self.long_rests.clearRetainingCapacity();
        const rests = try sized(u8, &self.rests, gpa, values.len);
        // The longest spectrum has given `places` its length.
        const predicted_room = try sized(f64, &self.predicted, gpa, self.places.items.len);
        // The axis of each spectrum, zero when it has no curve, then the curves.
        self.bytes.clearRetainingCapacity();
        try self.bytes.appendNTimes(gpa, 0, spectra.len);
        var iterator = self.runs().iterator();
        var on_curves: usize = 0;
        var at: usize = 0;
        for (spectra, 0..) |s, index| {
            if (s.mz.len == 0) continue;
            const run = values[at..][0..s.mz.len];
            const left = rests[at..][0..run.len];
            at += run.len;
            const places = self.places.items[0..run.len];
            const curve = self.fitter.fit(s.mz, guess, places) orelse {
                // A spectrum off the curves is stored as differences.
                var before: u64 = 0;
                for (run, left) |v, *rest| {
                    rest.* = try self.addRest(zigzag(u64, v -% before));
                    before = v;
                }
                _ = countValues(&iterator, run.len);
                continue;
            };
            guess = curve;
            on_curves += run.len;
            self.bytes.items[index] = @intFromEnum(curve.axis);
            for ([_]f64{ curve.a, curve.b, curve.c }) |v| try appendInt(gpa, &self.bytes, u64, @bitCast(v));

            const predicted = predicted_room[0..run.len];
            curve.evaluate(places, predicted);
            var pairs = iterator;
            try self.addSteps(&iterator, places);
            var shift: i64 = 0;
            var from: usize = 0;
            while (from < run.len) {
                const n = pairs.next(run.len - from).len();
                const chosen = shifts.choose(kind, run[from..][0..n], predicted[from..][0..n], scale, shift);
                try self.jumps.append(gpa, zigzag(u64, @bitCast(chosen -% shift)));
                shift = try self.addRests(kind, run[from..][0..n], predicted[from..][0..n], scale, chosen, left[from..][0..n]);
                from += n;
            }
        }
        if (on_curves * 2 < values.len) return false;
        try appendInt(gpa, out, u32, @intCast(self.bytes.items.len));
        try self.coder.write(out, self.bytes.items);
        try self.coder.writePlanes(u64, out, self.jumps.items);
        try self.coder.write(out, rests);
        try appendInt(gpa, out, u32, @intCast(self.long_rests.items.len));
        try self.coder.writePlanes(u64, out, self.long_rests.items);
        try self.writeSteps(out);
        return true;
    }

    /// Stores what the predictions leave of `values`, which share `first_shift` at the start.
    /// Returns the shift at the end.
    fn addRests(self: *Encoder, comptime kind: shifts.Kind, values: []const u64, predicted: []const f64, scale: f64, first_shift: i64, rests: []u8) !i64 {
        var shift = first_shift;
        var amount = shifts.amountOf(kind, shift);
        var i: usize = 0;
        while (i < values.len) {
            if (i + 4 <= values.len) {
                const v: @Vector(4, u64) = values[i..][0..4].*;
                const expected = shifts.predict(kind, 4, predicted[i..][0..4].*, @splat(amount), scale);
                const difference = v -% expected;
                const sign: @Vector(4, u64) = @bitCast(@as(@Vector(4, i64), @bitCast(difference)) >> @splat(63));
                const stored = (difference << @splat(1)) ^ sign;
                if (@reduce(.Or, stored) < shifts.moving) {
                    rests[i..][0..4].* = @as(@Vector(4, u8), @truncate(stored));
                    i += 4;
                    continue;
                }
            }
            const difference = values[i] -% shifts.predict(kind, 1, .{predicted[i]}, .{amount}, scale)[0];
            const stored = zigzag(u64, difference);
            rests[i] = try self.addRest(stored);
            i += 1;
            if (stored < shifts.moving) continue;
            shift +%= shifts.move(kind, @bitCast(difference));
            amount = shifts.amountOf(kind, shift);
        }
        return shift;
    }

    /// The byte that stands for a rest. One that does not fit goes to the list of its own.
    fn addRest(self: *Encoder, stored: u64) !u8 {
        if (stored < common.escape) return @intCast(stored);
        try self.long_rests.append(self.gpa, stored);
        return common.escape;
    }

    // --- Steps ---

    fn clearSteps(self: *Encoder) void {
        self.steps.clearRetainingCapacity();
        self.long_steps.clearRetainingCapacity();
        self.gaps.clearRetainingCapacity();
    }

    /// Adds the steps from each place of a spectrum to the next. In profile data a gap in m/z
    /// lies in the middle of a run of zeros, so the step there has a column of its own.
    fn addSteps(self: *Encoder, iterator: *common.Runs.Iterator, places: []const u32) !void {
        try self.steps.ensureUnusedCapacity(self.gpa, places.len);
        var from: usize = 1;
        var at: usize = 0;
        while (at < places.len) {
            const pair = iterator.next(places.len - at);
            if (pair.zeros >= 2) {
                const gap = at + pair.zeros / 2;
                try self.addStepsBetween(places[from - 1 .. gap]);
                try self.gaps.append(self.gpa, places[gap] - places[gap - 1]);
                from = gap + 1;
            }
            at += pair.len();
        }
        try self.addStepsBetween(places[from - 1 ..]);
    }

    fn addStepsBetween(self: *Encoder, places: []const u32) !void {
        var i: usize = 1;
        while (i < places.len) {
            if (i + 8 <= places.len) {
                const V = @Vector(8, u32);
                const steps = @as(V, places[i..][0..8].*) - @as(V, places[i - 1 ..][0..8].*);
                if (@reduce(.Max, steps) < common.escape) {
                    self.steps.appendSliceAssumeCapacity(&@as([8]u8, @as(@Vector(8, u8), @truncate(steps))));
                    i += 8;
                    continue;
                }
            }
            const step = places[i] - places[i - 1];
            self.steps.appendAssumeCapacity(@intCast(@min(step, common.escape)));
            if (step >= common.escape) try self.long_steps.append(self.gpa, step);
            i += 1;
        }
    }

    fn writeSteps(self: *Encoder, out: *List) !void {
        try self.coder.write(out, self.steps.items);
        try appendInt(self.gpa, out, u32, @intCast(self.long_steps.items.len));
        try self.coder.writePlanes(u32, out, self.long_steps.items);
        try self.coder.writePlanes(u32, out, self.gaps.items);
    }
};

/// Whether every value is a whole number from 0 to below 2^31, and none a negative zero.
fn allWhole(values: []const f32) bool {
    const V = @Vector(8, f32);
    // Patterns from here on have the sign bit, are not numbers, or are 2^31 or more.
    const end: u32 = @bitCast(@as(f32, 0x1p31));
    var i: usize = 0;
    while (i + 8 <= values.len) : (i += 8) {
        const v: V = values[i..][0..8].*;
        if (@reduce(.Max, @as(@Vector(8, u32), @bitCast(v))) >= end) return false;
        const whole: V = @floatFromInt(@as(@Vector(8, i32), @intFromFloat(v)));
        if (!@reduce(.And, whole == v)) return false;
    }
    for (values[i..]) |v| {
        if (@as(u32, @bitCast(v)) >= end or @as(f32, @floatFromInt(@as(i32, @intFromFloat(v)))) != v) return false;
    }
    return true;
}

/// Moves past the runs of a spectrum of `peaks` peaks and counts its nonzero values.
fn countValues(iterator: *common.Runs.Iterator, peaks: usize) usize {
    var left = peaks;
    var values: usize = 0;
    while (left != 0) {
        const pair = iterator.next(left);
        left -= pair.len();
        values += pair.values;
    }
    return values;
}

/// How many of `values`, which are in order, come before `v`. Looks from the front.
fn below(comptime T: type, values: []const T, v: T) usize {
    const lanes = 8;
    const V = @Vector(lanes, T);
    var n: usize = 0;
    while (values.len - n >= lanes) : (n += lanes) {
        const smaller: u8 = @bitCast(@as(V, values[n..][0..lanes].*) < @as(V, @splat(v)));
        if (smaller != 0xff) return n + @popCount(smaller);
    }
    while (n < values.len and values[n] < v) n += 1;
    return n;
}

fn scatter(comptime T: type, bytes: []u8, stride: usize, v: T) void {
    for (0..@sizeOf(T)) |k| bytes[k * stride] = @truncate(v >> @intCast(8 * k));
}

fn appendVarint(gpa: Allocator, out: *List, value: u32) !void {
    var v = value;
    while (v >= 0x80) : (v >>= 7) try out.append(gpa, @as(u8, @truncate(v)) | 0x80);
    try out.append(gpa, @intCast(v));
}

fn appendInt(gpa: Allocator, out: *List, comptime T: type, v: T) !void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, v, .little);
    try out.appendSlice(gpa, &bytes);
}
