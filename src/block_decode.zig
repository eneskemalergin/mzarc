//! Block decoding. Every length, index, and value read from a payload is checked before use.

const std = @import("std");
const quantize = @import("quantize");
const common = @import("block_common.zig");
const curves = @import("block_curve.zig");
const shifts = @import("block_shift.zig");
const streams = @import("block_streams.zig");

const Allocator = std.mem.Allocator;
const Reader = streams.Reader;
const sized = common.sized;
const unzigzag = common.unzigzag;

/// Decodes blocks one after another in buffers it keeps.
pub const Decoder = struct {
    gpa: Allocator,
    coder: streams.Decoder,
    /// Where the bytes of the latest block went.
    parts: common.BlockParts = .{},

    indices: [common.max_block_spectra]u32 = undefined,
    scan_ids: [common.max_block_spectra]u32 = undefined,
    rt_seconds: [common.max_block_spectra]f32 = undefined,
    precursor_mz: [common.max_block_spectra]f64 = undefined,
    peak_counts: [common.max_block_spectra]u32 = undefined,
    /// The columns, which are read as stored into the place of the result and rebuilt there.
    mz: std.ArrayList(f64) = .empty,
    intensity: std.ArrayList(f32) = .empty,

    bytes: std.ArrayList(u8) = .empty,
    zero_runs: std.ArrayList(u32) = .empty,
    value_runs: std.ArrayList(u32) = .empty,
    firsts: std.ArrayList(u32) = .empty,
    seconds: std.ArrayList(u32) = .empty,
    levels: std.ArrayList(f32) = .empty,
    jumps: std.ArrayList(u64) = .empty,
    rests: std.ArrayList(u8) = .empty,
    long_rests: std.ArrayList(u64) = .empty,
    steps: std.ArrayList(u8) = .empty,
    long_steps: std.ArrayList(u32) = .empty,
    gaps: std.ArrayList(u32) = .empty,
    distinct: std.ArrayList(f64) = .empty,

    // The part of a spectrum that is being rebuilt from places.
    places: [window + slack]u32 = undefined,
    amounts: [window + slack]u64 = undefined,
    /// The integer before the part, then the part's own.
    values: [1 + window + slack]u64 = undefined,
    patches: [window]Patch = undefined,

    const window = 1024;
    const slack = common.slack;

    pub fn init(gpa: Allocator) !Decoder {
        return .{ .gpa = gpa, .coder = try .init(gpa) };
    }

    pub fn deinit(self: *Decoder) void {
        self.coder.deinit();
        inline for (.{ "mz", "intensity", "bytes", "zero_runs", "value_runs", "firsts", "seconds", "levels", "jumps", "rests", "long_rests", "steps", "long_steps", "gaps", "distinct" }) |name| {
            @field(self, name).deinit(self.gpa);
        }
    }

    /// Decodes a complete block with a checked header. The result is valid until the next call.
    pub fn decode(self: *Decoder, header: common.BlockHeader, block: []const u8) !common.Columns {
        var reader: Reader = .{ .bytes = block[common.header_len..] };
        try self.readSpectra(&reader, header);
        const intensity_at = reader.at;
        _ = try sized(f64, &self.mz, self.gpa, header.total_peaks);
        _ = try sized(f32, &self.intensity, self.gpa, header.total_peaks);
        if (header.total_peaks != 0) try self.decodeIntensities(&reader, header);
        const mz_at = reader.at;
        if (header.total_peaks != 0) try self.decodeMz(&reader, header);
        if (reader.at != reader.bytes.len) return error.TrailingBlockPayload;
        self.parts = .{ .spectra = intensity_at, .intensity = mz_at - intensity_at, .mz = reader.at - mz_at };
        return self.columns(header, self.mz.items, self.intensity.items);
    }

    /// Reads a complete block with a checked header, but none of its peaks.
    pub fn decodeSpectra(self: *Decoder, header: common.BlockHeader, block: []const u8) !common.Columns {
        var reader: Reader = .{ .bytes = block[common.header_len..] };
        try self.readSpectra(&reader, header);
        return self.columns(header, &.{}, &.{});
    }

    fn columns(self: *const Decoder, header: common.BlockHeader, mz: []f64, intensity: []f32) common.Columns {
        const n = header.spectrum_count;
        return .{
            .indices = self.indices[0..n],
            .scan_ids = self.scan_ids[0..n],
            .rt_seconds = self.rt_seconds[0..n],
            .precursor_mz = self.precursor_mz[0..n],
            .peak_counts = self.peak_counts[0..n],
            .mz = mz,
            .intensity = intensity,
        };
    }

    fn readSpectra(self: *Decoder, reader: *Reader, header: common.BlockHeader) !void {
        const n: usize = header.spectrum_count;
        const bytes = try sized(u8, &self.bytes, self.gpa, 24 * n);
        try self.coder.read(reader, bytes);
        var index: u32 = 0;
        var scan_id: u32 = 0;
        var rt: u32 = 0;
        var peaks: u64 = 0;
        for (0..n) |i| {
            index +%= gather(u32, bytes[i..], n);
            scan_id +%= gather(u32, bytes[4 * n + i ..], n);
            rt +%= gather(u32, bytes[8 * n + i ..], n);
            self.indices[i] = index;
            self.scan_ids[i] = scan_id;
            self.rt_seconds[i] = @bitCast(rt);
            self.precursor_mz[i] = @bitCast(gather(u64, bytes[12 * n + i ..], n));
            self.peak_counts[i] = gather(u32, bytes[20 * n + i ..], n);
            peaks += self.peak_counts[i];
        }
        if (peaks != header.total_peaks) return error.InvalidPeakCount;
        var rt_min = self.rt_seconds[0];
        var rt_max = rt_min;
        for (self.rt_seconds[0..n]) |v| {
            if (v < rt_min) rt_min = v;
            if (v > rt_max) rt_max = v;
        }
        if (@as(u32, @bitCast(rt_min)) != @as(u32, @bitCast(header.rt_min)) or
            @as(u32, @bitCast(rt_max)) != @as(u32, @bitCast(header.rt_max))) return error.RtBoundsMismatch;
    }

    fn runs(self: *const Decoder) common.Runs {
        return .{ .zeros = self.zero_runs.items, .values = self.value_runs.items };
    }

    // --- Intensities ---

    fn decodeIntensities(self: *Decoder, reader: *Reader, header: common.BlockHeader) !void {
        const gpa = self.gpa;
        for ([_]*std.ArrayList(u32){ &self.zero_runs, &self.value_runs }) |list| {
            const len = try reader.int(u32);
            // No run takes more bytes than it has peaks, but for one empty run a spectrum.
            if (len > header.total_peaks + header.spectrum_count) return error.InvalidIntensityPayload;
            const bytes = try sized(u8, &self.bytes, gpa, len);
            try self.coder.read(reader, bytes);
            const lengths = try sized(u32, list, gpa, len);
            var varints: Reader = .{ .bytes = bytes };
            var n: usize = 0;
            while (varints.at < len) : (n += 1) {
                const byte = bytes[varints.at];
                if (byte < 0x80) {
                    lengths[n] = byte;
                    varints.at += 1;
                } else lengths[n] = try readVarint(&varints);
            }
            list.items.len = n;
        }
        const counts = try self.checkRuns(header);

        const total: usize = header.total_peaks;
        // The stored values go to the end of the result, which is rebuilt from the front and
        // never passes what is still to be read.
        const raw: []u32 = @ptrCast(self.intensity.items);
        var stored = raw[total - counts.values ..];
        if (header.intensity_transform == .line) {
            try self.coder.readPlanes(u32, reader, try sized(u32, &self.firsts, gpa, counts.runs));
            try self.coder.readPlanes(u32, reader, try sized(u32, &self.seconds, gpa, counts.long_runs));
            stored = stored[counts.runs + counts.long_runs ..];
        }
        try self.coder.readPlanes(u32, reader, stored);

        if (header.intensity_values == .levels) {
            if (header.intensity_log_max == 0 and counts.values != 0) return error.InvalidIntensityPayload;
            // A level decodes to the same value all through a block, so each is computed once.
            common.fill(f32, try sized(f32, &self.levels, gpa, @as(usize, header.intensity_quant) + 1), 0);
        }
        switch (header.intensity_values) {
            inline else => |values| switch (header.intensity_transform) {
                inline else => |transform| try self.rebuildIntensities(values, transform, header, stored),
            },
        }
    }

    const RunCounts = struct {
        /// Values other than zero.
        values: usize = 0,
        /// Runs of at least one value and of at least two.
        runs: usize = 0,
        long_runs: usize = 0,
    };

    /// Checks that the runs cover each spectrum, and counts what they hold.
    fn checkRuns(self: *const Decoder, header: common.BlockHeader) !RunCounts {
        const zeros = self.zero_runs.items;
        const values = self.value_runs.items;
        const peak_counts = self.peak_counts[0..header.spectrum_count];
        var counts: RunCounts = .{};
        if (zeros.len != values.len) return error.InvalidIntensityPayload;
        if (zeros.len == 0) {
            counts.values = header.total_peaks;
            for (peak_counts) |n| {
                counts.runs += @intFromBool(n >= 1);
                counts.long_runs += @intFromBool(n >= 2);
            }
            return counts;
        }
        var at: usize = 0;
        for (peak_counts) |n| {
            var left = n;
            while (left != 0) {
                if (at == zeros.len) return error.InvalidIntensityPayload;
                const z = zeros[at];
                const v = values[at];
                at += 1;
                if (z > left or v > left - z) return error.InvalidIntensityPayload;
                // Only a spectrum's first run of zeros and last run of values may be empty.
                if ((z == 0 and left != n) or (v == 0 and left != z)) return error.InvalidIntensityPayload;
                left -= z + v;
                counts.values += v;
                counts.runs += @intFromBool(v >= 1);
                counts.long_runs += @intFromBool(v >= 2);
            }
        }
        if (at != zeros.len) return error.InvalidIntensityPayload;
        return counts;
    }

    fn rebuildIntensities(self: *Decoder, comptime values: common.IntensityValues, comptime transform: common.IntensityTransform, header: common.BlockHeader, stored: []const u32) !void {
        const out = self.intensity.items;
        var iterator = self.runs().iterator();
        var at: usize = 0;
        var from: usize = 0;
        var run_at: usize = 0;
        var long_run_at: usize = 0;
        var valid = true;
        for (self.peak_counts[0..header.spectrum_count]) |n| {
            var left: usize = n;
            var before: u32 = 0;
            while (left != 0) {
                const pair = iterator.next(left);
                left -= pair.len();
                common.fill(f32, out[at..][0..pair.zeros], 0);
                at += pair.zeros;
                var run = out[at..][0..pair.values];
                at += pair.values;
                switch (transform) {
                    .none => for (run, stored[from..][0..run.len]) |*v, s| {
                        v.* = self.intensityOf(values, header, s, &valid);
                    },
                    .differences => for (run, stored[from..][0..run.len]) |*v, s| {
                        before +%= unzigzag(u32, s);
                        v.* = self.intensityOf(values, header, before, &valid);
                    },
                    .line => {
                        if (run.len == 0) continue;
                        before = self.firsts.items[run_at];
                        run_at += 1;
                        run[0] = self.intensityOf(values, header, before, &valid);
                        if (run.len == 1) continue;
                        var slope = unzigzag(u32, self.seconds.items[long_run_at]);
                        long_run_at += 1;
                        before +%= slope;
                        run[1] = self.intensityOf(values, header, before, &valid);
                        run = run[2..];
                        for (run, stored[from..][0..run.len]) |*v, s| {
                            slope +%= unzigzag(u32, s);
                            before +%= slope;
                            v.* = self.intensityOf(values, header, before, &valid);
                        }
                    },
                }
                from += run.len;
            }
        }
        if (!valid) return error.InvalidIntensityPayload;
    }

    /// The intensity stored as `v`, which is not valid when it is zero or out of range.
    inline fn intensityOf(self: *Decoder, comptime values: common.IntensityValues, header: common.BlockHeader, v: u32, valid: *bool) f32 {
        switch (values) {
            .f32_bits => {
                valid.* = valid.* and v != 0;
                return @bitCast(v);
            },
            .integers => {
                valid.* = valid.* and v != 0 and v < 1 << 31;
                return @floatFromInt(@as(i32, @bitCast(v)));
            },
            .levels => {
                if (v == 0 or v > header.intensity_quant) {
                    valid.* = false;
                    return 0;
                }
                const known = self.levels.items[v];
                if (known != 0) return known;
                const intensity = quantize.dequantizeIntensityValueScaled(@intCast(v), header.intensity_quant, header.intensity_log_max) catch 0;
                self.levels.items[v] = intensity;
                return intensity;
            },
        }
    }

    // --- m/z ---

    fn decodeMz(self: *Decoder, reader: *Reader, header: common.BlockHeader) !void {
        switch (header.mz_values) {
            inline else => |values| switch (header.mz_transform) {
                .differences => try self.decodeDifferences(values, reader, header),
                .dictionary => try self.decodeDictionary(values, reader, header),
                .curve => switch (values) {
                    .f32_bits => return error.InvalidBlockLayout,
                    .f64_bits => try self.decodeCurves(.bits, reader, header),
                    .codes => try self.decodeCurves(.codes, reader, header),
                },
            },
        }
    }

    /// The integers a kind of m/z values is stored as, and how far they may go.
    fn Stored(comptime values: common.MzValues) type {
        return struct {
            const T = if (values == .f32_bits) u32 else u64;
            /// The first integer that is not the bits of a finite value, or not a code.
            const end: T = switch (values) {
                .f32_bits => 0x7f80_0000,
                .f64_bits => 0x7ff0_0000_0000_0000,
                .codes => shifts.max_code,
            };

            inline fn mz(v: T, scale: f64) f64 {
                return switch (values) {
                    .f32_bits => @as(f32, @bitCast(v)),
                    .f64_bits => @bitCast(v),
                    .codes => shifts.toFloat(1, .{v})[0] / scale,
                };
            }

            /// Turns a part's integers, which follow the one before the part, into m/z values.
            /// Returns whether none is less than the one before it.
            fn finishPart(integers: []const T, out: []f64, scale: f64) bool {
                const V = @Vector(4, T);
                var rises: u4 = 0xf;
                var i: usize = 0;
                while (i + 4 <= out.len) : (i += 4) {
                    const v: V = integers[1 + i ..][0..4].*;
                    rises &= @bitCast(v >= @as(V, integers[i..][0..4].*));
                    out[i..][0..4].* = switch (values) {
                        .f32_bits => comptime unreachable,
                        .f64_bits => @as(@Vector(4, f64), @bitCast(v)),
                        .codes => shifts.toFloat(4, v) / @as(@Vector(4, f64), @splat(scale)),
                    };
                }
                var ordered = rises == 0xf;
                while (i < out.len) : (i += 1) {
                    ordered = ordered and integers[1 + i] >= integers[i];
                    out[i] = mz(integers[1 + i], scale);
                }
                return ordered;
            }
        };
    }

    fn decodeDifferences(self: *Decoder, comptime values: common.MzValues, reader: *Reader, header: common.BlockHeader) !void {
        const S = Stored(values);
        const T = S.T;
        const scale: f64 = @floatFromInt(header.mz_scale_factor);
        const out = self.mz.items;
        const peak_counts = self.peak_counts[0..header.spectrum_count];
        var used: usize = 0;
        for (peak_counts) |n| used += @intFromBool(n != 0);
        const jumps = try sized(u64, &self.jumps, self.gpa, used);
        try self.coder.readPlanes(u64, reader, jumps);
        // As for the intensities, the stored values go to the end of the result.
        const raw: []T = @ptrCast(out);
        const stored = raw[raw.len - (out.len - used) ..];
        try self.coder.readPlanes(T, reader, stored);

        var start: T = 0;
        var at: usize = 0;
        var from: usize = 0;
        var spectrum: usize = 0;
        for (peak_counts) |n| {
            if (n == 0) continue;
            start +%= unzigzag(T, std.math.cast(T, jumps[spectrum]) orelse return error.InvalidMzPayload);
            spectrum += 1;
            var v = start;
            var ordered = true;
            out[at] = S.mz(v, scale);
            for (out[at + 1 ..][0 .. n - 1], stored[from..][0 .. n - 1]) |*mz, difference| {
                const before = v;
                v +%= difference;
                ordered = ordered and v >= before;
                mz.* = S.mz(v, scale);
            }
            if (!ordered or v >= S.end) return error.InvalidMz;
            at += n;
            from += n - 1;
        }
    }

    fn decodeDictionary(self: *Decoder, comptime values: common.MzValues, reader: *Reader, header: common.BlockHeader) !void {
        const S = Stored(values);
        const T = S.T;
        const scale: f64 = @floatFromInt(header.mz_scale_factor);
        const size: usize = try reader.int(u32);
        if (size == 0 or size > header.total_peaks) return error.InvalidMzPayload;
        var v = std.math.cast(T, try reader.int(u64)) orelse return error.InvalidMzPayload;
        const distinct = try sized(f64, &self.distinct, self.gpa, size);
        const raw: []T = @ptrCast(distinct);
        const stored = raw[raw.len - (size - 1) ..];
        try self.coder.readPlanes(T, reader, stored);
        var ordered = true;
        distinct[0] = S.mz(v, scale);
        for (distinct[1..], stored) |*mz, difference| {
            const before = v;
            v +%= difference;
            ordered = ordered and v > before;
            mz.* = S.mz(v, scale);
        }
        if (!ordered or v >= S.end) return error.InvalidMz;

        const peak_counts = self.peak_counts[0..header.spectrum_count];
        var used: usize = 0;
        for (peak_counts) |n| used += @intFromBool(n != 0);
        const jumps = try sized(u64, &self.jumps, self.gpa, used);
        try self.coder.readPlanes(u64, reader, jumps);
        var steps = try self.readSteps(reader, header, null);
        var start: u32 = 0;
        var spectrum: usize = 0;
        var at: usize = 0;
        for (peak_counts) |n| {
            if (n == 0) continue;
            start +%= unzigzag(u32, std.math.cast(u32, jumps[spectrum]) orelse return error.InvalidMzPayload);
            spectrum += 1;
            steps.begin(n, start);
            var left = self.mz.items[at..][0..n];
            at += n;
            while (left.len != 0) {
                const part = left[0..@min(left.len, window)];
                left = left[part.len..];
                // Places never fall, so the last one bounds them all.
                if (try steps.fill(&self.places, part.len) >= size) return error.InvalidMzPayload;
                for (part, self.places[0..part.len]) |*mz, place| mz.* = distinct[place];
            }
        }
        try steps.finish();
    }

    fn decodeCurves(self: *Decoder, comptime kind: shifts.Kind, reader: *Reader, header: common.BlockHeader) !void {
        const S = Stored(if (kind == .bits) .f64_bits else .codes);
        const gpa = self.gpa;
        const scale: f64 = @floatFromInt(header.mz_scale_factor);
        const peak_counts = self.peak_counts[0..header.spectrum_count];
        const len = try reader.int(u32);
        if (len < peak_counts.len or len > 25 * peak_counts.len) return error.InvalidMzPayload;
        const bytes = try sized(u8, &self.bytes, gpa, len);
        try self.coder.read(reader, bytes);
        const axes = bytes[0..peak_counts.len];
        var parameters: Reader = .{ .bytes = bytes[peak_counts.len..] };
        for (axes, peak_counts) |axis, n| if (axis > 2 or (axis != 0 and n == 0)) return error.InvalidMzPayload;

        var jumps: usize = 0;
        var iterator = self.runs().iterator();
        for (axes, peak_counts) |axis, n| {
            var left: usize = n;
            while (left != 0) {
                left -= iterator.next(left).len();
                jumps += @intFromBool(axis != 0);
            }
        }
        try self.coder.readPlanes(u64, reader, try sized(u64, &self.jumps, gpa, jumps));
        const all_rests = try sized(u8, &self.rests, gpa, header.total_peaks + slack);
        try self.coder.read(reader, all_rests[0..header.total_peaks]);
        const long = try reader.int(u32);
        if (long > header.total_peaks) return error.InvalidMzPayload;
        try self.coder.readPlanes(u64, reader, try sized(u64, &self.long_rests, gpa, long));

        var rests: Rests(kind) = .{ .jumps = self.jumps.items, .long = self.long_rests.items, .iterator = self.runs().iterator() };
        var steps = try self.readSteps(reader, header, axes);
        var at: usize = 0;
        for (peak_counts, axes) |n, axis| {
            if (n == 0) continue;
            const out = self.mz.items[at..][0..n];
            const stored = all_rests[at..][0..n];
            at += n;
            var last: u64 = 0;
            var ordered = true;
            if (axis == 0) {
                for (out, stored) |*mz, rest| {
                    const before = last;
                    last +%= try rests.whole(rest);
                    ordered = ordered and last >= before;
                    mz.* = S.mz(last, scale);
                }
                rests.skip(n);
                if (!ordered or last >= S.end) return error.InvalidMz;
                continue;
            }
            const curve: curves.Curve = .{
                .axis = @enumFromInt(axis),
                .a = @bitCast(try parameters.int(u64)),
                .b = @bitCast(try parameters.int(u64)),
                .c = @bitCast(try parameters.int(u64)),
            };
            steps.begin(n, 0);
            rests.begin(n);
            var done: usize = 0;
            while (done < n) {
                const part = stored[done..][0..@min(n - done, window)];
                if (try steps.fill(&self.places, part.len) >= curves.max_bin) return error.InvalidMzPayload;
                const patches = try rests.fill(part, &self.amounts, &self.patches);
                self.values[0] = last;
                switch (curve.axis) {
                    inline else => |a| self.predictPart(kind, a, curve, scale, part.ptr, part.len),
                }
                for (self.patches[0..patches]) |patch| self.values[1 + patch.peak] +%= patch.rest;
                ordered = S.finishPart(&self.values, out[done..][0..part.len], scale) and ordered;
                last = self.values[part.len];
                done += part.len;
            }
            if (!ordered or last >= S.end) return error.InvalidMz;
        }
        if (parameters.at != parameters.bytes.len) return error.InvalidMzPayload;
        try rests.finish();
        try steps.finish();
    }

    /// Writes a part's predictions with their small rests to `values`, in whole vectors.
    fn predictPart(self: *Decoder, comptime kind: shifts.Kind, comptime axis: curves.Axis, curve: curves.Curve, scale: f64, rests: [*]const u8, len: usize) void {
        const terms = curve.split();
        var i: usize = 0;
        while (i < len) : (i += 4) {
            const mz = terms.at(axis, 4, self.places[i..][0..4].*);
            const expected = shifts.predict(kind, 4, mz, self.amounts[i..][0..4].*, scale);
            const stored: @Vector(4, u64) = @as(@Vector(4, u8), rests[i..][0..4].*);
            const rest = (stored >> @splat(1)) ^ (@as(@Vector(4, u64), @splat(0)) -% (stored & @as(@Vector(4, u64), @splat(1))));
            self.values[1 + i ..][0..4].* = expected +% rest;
        }
    }

    // --- Steps ---

    /// Reads the step columns. With `axes`, a spectrum whose entry is zero has no steps.
    fn readSteps(self: *Decoder, reader: *Reader, header: common.BlockHeader, axes: ?[]const u8) !Steps {
        const peak_counts = self.peak_counts[0..header.spectrum_count];
        var steps: usize = 0;
        var gaps: usize = 0;
        var iterator = self.runs().iterator();
        for (peak_counts, 0..) |n, i| {
            const stepped = if (axes) |a| a[i] != 0 else true;
            var left: usize = n;
            while (left != 0) {
                const pair = iterator.next(left);
                left -= pair.len();
                if (stepped and pair.zeros >= 2) gaps += 1;
            }
            if (stepped and n != 0) steps += n - 1;
        }
        const short = steps - gaps;
        const bytes = try sized(u8, &self.steps, self.gpa, short + slack);
        try self.coder.read(reader, bytes[0..short]);
        const long = try reader.int(u32);
        if (long > short) return error.InvalidMzPayload;
        try self.coder.readPlanes(u32, reader, try sized(u32, &self.long_steps, self.gpa, long));
        try self.coder.readPlanes(u32, reader, try sized(u32, &self.gaps, self.gpa, gaps));
        return .{
            .steps = bytes.ptr,
            .gaps = self.gaps.items,
            .long = self.long_steps.items,
            .iterator = self.runs().iterator(),
            .axes = axes,
            .peak_counts = peak_counts,
        };
    }
};

/// Walks the step columns of a block, spectrum by spectrum.
const Steps = struct {
    /// Goes on for `slack` bytes after the last step.
    steps: [*]const u8,
    gaps: []const u32,
    long: []const u32,
    iterator: common.Runs.Iterator,
    axes: ?[]const u8,
    peak_counts: []const u32,
    spectrum: usize = 0,

    // The spectrum being read: its place so far, its peaks, the next peak, the next peak with a
    // gap before it, and where the runs after that one start.
    place: u64 = 0,
    peaks: usize = 0,
    peak: usize = 0,
    gap: usize = 0,
    pair_end: usize = 0,

    /// Starts the next spectrum that has steps, whose first peak is at `place`.
    fn begin(self: *Steps, peaks: usize, place: u32) void {
        while (true) : (self.spectrum += 1) {
            const n = self.peak_counts[self.spectrum];
            const stepped = if (self.axes) |a| a[self.spectrum] != 0 else n != 0;
            if (stepped) break;
            var left: usize = n;
            while (left != 0) left -= self.iterator.next(left).len();
        }
        self.spectrum += 1;
        self.place = place;
        self.peaks = peaks;
        self.peak = 0;
        self.pair_end = 0;
        self.findGap();
    }

    fn findGap(self: *Steps) void {
        while (self.pair_end < self.peaks) {
            const start = self.pair_end;
            const pair = self.iterator.next(self.peaks - start);
            self.pair_end += pair.len();
            if (pair.zeros >= 2) {
                self.gap = start + pair.zeros / 2;
                return;
            }
        }
        self.gap = self.peaks;
    }

    /// Writes the places of the next `n` peaks, and maybe a few more of no meaning, to `places`.
    /// Returns the last one in full.
    fn fill(self: *Steps, places: []u32, n: usize) !u64 {
        var done: usize = 0;
        if (self.peak == 0) {
            places[0] = @truncate(self.place);
            self.peak = 1;
            done = 1;
        }
        while (done < n) {
            if (self.peak == self.gap) {
                self.place += self.gaps[0];
                self.gaps = self.gaps[1..];
                places[done] = @truncate(self.place);
                self.peak += 1;
                done += 1;
                self.findGap();
                continue;
            }
            const count = @min(n - done, self.gap - self.peak);
            try self.add(places[done..], count);
            self.steps += count;
            self.peak += count;
            done += count;
        }
        return self.place;
    }

    /// Adds up the next `n` steps, all of them single bytes.
    inline fn add(self: *Steps, places: []u32, n: usize) !void {
        var i: usize = 0;
        while (i < n) {
            // Eight steps at once, when no sum of them passes a byte.
            const word = std.mem.readInt(u64, self.steps[i..][0..8], .little);
            if (word & 0xe0e0e0e0e0e0e0e0 == 0) {
                const sums: [8]u8 = @bitCast(std.mem.nativeToLittle(u64, word *% 0x0101010101010101));
                places[i..][0..8].* = @as(@Vector(8, u32), @as(@Vector(8, u8), sums)) +% @as(@Vector(8, u32), @splat(@truncate(self.place)));
                self.place += sums[@min(8, n - i) - 1];
                i += 8;
                continue;
            }
            for (i..@min(i + 8, n)) |k| {
                const step = self.steps[k];
                if (step == common.escape) {
                    if (self.long.len == 0 or self.long[0] < common.escape) return error.InvalidMzPayload;
                    self.place += self.long[0];
                    self.long = self.long[1..];
                } else self.place += step;
                places[k] = @truncate(self.place);
            }
            i += 8;
        }
    }

    /// Checks that nothing is left once every spectrum is read.
    fn finish(self: Steps) !void {
        if (self.long.len != 0) return error.InvalidMzPayload;
    }
};

/// A rest too large for its byte in the prediction, and its peak in the part.
const Patch = struct { peak: u32, rest: u64 };

/// Walks the shifts and rests of a block's curves, spectrum by spectrum.
fn Rests(comptime kind: shifts.Kind) type {
    return struct {
        const Self = @This();

        jumps: []const u64,
        long: []const u64,
        iterator: common.Runs.Iterator,

        // The spectrum being read: its shift, its peaks to go, and those of its current pair of
        // runs.
        shift: i64 = 0,
        left: usize = 0,
        in_pair: usize = 0,

        fn begin(self: *Self, peaks: usize) void {
            self.shift = 0;
            self.left = peaks;
            self.in_pair = 0;
        }

        /// Moves past the runs of a spectrum without a curve.
        fn skip(self: *Self, peaks: usize) void {
            var left = peaks;
            while (left != 0) left -= self.iterator.next(left).len();
        }

        /// The rest a byte stands for.
        fn whole(self: *Self, byte: u8) !u64 {
            if (byte != common.escape) return unzigzag(u64, byte);
            if (self.long.len == 0 or self.long[0] < common.escape) return error.InvalidMzPayload;
            defer self.long = self.long[1..];
            return unzigzag(u64, self.long[0]);
        }

        /// Writes the amount of each of the next peaks to `amounts`, and maybe a few more of no
        /// meaning. Clears the rests that move the shift and returns how many it put in
        /// `patches`. Both `part` and `amounts` go on for `slack` entries.
        fn fill(self: *Self, part: []u8, amounts: []u64, patches: []Patch) !usize {
            var n: usize = 0;
            var peak: usize = 0;
            while (peak < part.len) {
                if (self.in_pair == 0) {
                    self.in_pair = self.iterator.next(self.left).len();
                    self.shift +%= @bitCast(unzigzag(u64, self.jumps[0]));
                    self.jumps = self.jumps[1..];
                }
                const end = peak + @min(self.in_pair, part.len - peak);
                self.in_pair -= end - peak;
                self.left -= end - peak;
                while (peak < end) {
                    const still = @min(stillLen(part.ptr + peak, end - peak), end - peak);
                    const amount = shifts.amountOf(kind, self.shift);
                    // One more for the peak whose rest moves the shift, if there is one.
                    var i: usize = 0;
                    while (i <= still) : (i += 4) amounts[peak + i ..][0..4].* = @splat(amount);
                    peak += still;
                    if (peak == end) break;
                    const rest = try self.whole(part[peak]);
                    part[peak] = 0;
                    patches[n] = .{ .peak = @intCast(peak), .rest = rest };
                    n += 1;
                    self.shift +%= shifts.move(kind, @bitCast(rest));
                    peak += 1;
                }
            }
            return n;
        }

        /// How many of the first `len` rests come before one that moves the shift. May count on
        /// past `len`.
        inline fn stillLen(rests: [*]const u8, len: usize) usize {
            const V = @Vector(common.slack, u8);
            var n: usize = 0;
            while (n < len) : (n += common.slack) {
                const moving: u16 = @bitCast(@as(V, rests[n..][0..common.slack].*) >= @as(V, @splat(shifts.moving)));
                if (moving != 0) return n + @ctz(moving);
            }
            return n;
        }

        /// Checks that nothing is left once every spectrum is read.
        fn finish(self: Self) !void {
            if (self.jumps.len != 0 or self.long.len != 0) return error.InvalidMzPayload;
        }
    };
}

fn gather(comptime T: type, bytes: []const u8, stride: usize) T {
    var v: T = 0;
    for (0..@sizeOf(T)) |k| v |= @as(T, bytes[k * stride]) << @intCast(8 * k);
    return v;
}

fn readVarint(reader: *Reader) !u32 {
    var v: u32 = 0;
    for (0..3) |k| {
        const byte = try reader.int(u8);
        v |= @as(u32, byte & 0x7f) << @intCast(7 * k);
        if (byte < 0x80) return if (byte == 0 and k != 0) error.InvalidIntensityPayload else v;
    }
    return error.InvalidIntensityPayload;
}
