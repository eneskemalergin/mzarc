//! Block codec: column layouts, fidelity in both modes, and rejection of damaged blocks.

const std = @import("std");
const binary_reader = @import("binary_reader");
const block = @import("block");
const crc32 = @import("crc32");
const quantize = @import("quantize");

const Allocator = std.mem.Allocator;
const RawSpectrum = binary_reader.RawSpectrum;
const gpa = std.testing.allocator;

/// Where the spectra of every test block stand in their dump.
const places = blk: {
    @setEvalBranchQuota(2 * block.max_block_spectra + 100);
    var list: [block.max_block_spectra + 1]u32 = undefined;
    for (&list, 0..) |*place, i| place.* = @intCast(5 + 3 * i + i / 7);
    break :blk list;
};

/// Encodes one block with a fresh encoder. The caller frees the bytes.
fn encodeBlock(allocator: Allocator, spectra: []const RawSpectrum, options: block.EncodeOptions) ![]u8 {
    var encoder: block.Encoder = try .init(allocator);
    defer encoder.deinit();
    return allocator.dupe(u8, (try encoder.encode(spectra, places[0..spectra.len], options)).bytes);
}

fn expectBits(comptime T: type, expected: []const T, actual: []const T) !void {
    const Bits = std.meta.Int(.unsigned, @bitSizeOf(T));
    try std.testing.expectEqualSlices(Bits, @ptrCast(expected), @ptrCast(actual));
}

/// Compares a decoded block with what its header says it holds: the input's own bits, or the
/// documented lossy transform of them.
fn expectDecoded(spectra: []const RawSpectrum, decoded: block.DecodedBlock) !void {
    const header = decoded.header;
    const columns = decoded.columns;
    var log_max: f32 = 0;
    for (spectra) |s| log_max = @max(log_max, quantize.intensityLogMax(s.intensity));
    try std.testing.expectEqual(spectra.len, columns.peak_counts.len);
    var at: usize = 0;
    for (spectra, 0..) |s, i| {
        try std.testing.expectEqual(places[i], columns.indices[i]);
        try std.testing.expectEqual(s.scan_id, columns.scan_ids[i]);
        try expectBits(f32, &.{s.rt_seconds}, columns.rt_seconds[i..][0..1]);
        try expectBits(f64, &.{s.precursor_mz}, columns.precursor_mz[i..][0..1]);
        try std.testing.expectEqual(s.mz.len, columns.peak_counts[i]);
        const mz = columns.mz[at..][0..s.mz.len];
        const intensity = columns.intensity[at..][0..s.mz.len];
        at += s.mz.len;
        if (header.mz_values == .codes) {
            for (s.mz, mz) |before, after| {
                const code = try quantize.quantizeMzValue(before, header.mz_scale_factor);
                try expectBits(f64, &.{try quantize.dequantizeMzValue(code, header.mz_scale_factor)}, &.{after});
            }
        } else try expectBits(f64, s.mz, mz);
        if (header.intensity_values == .levels) {
            for (s.intensity, intensity) |before, after| {
                const level = try quantize.quantizeIntensityValueScaled(before, header.intensity_quant, log_max);
                try expectBits(f32, &.{try quantize.dequantizeIntensityValueScaled(level, header.intensity_quant, log_max)}, &.{after});
            }
        } else try expectBits(f32, s.intensity, intensity);
    }
    try std.testing.expectEqual(at, columns.mz.len);
    try std.testing.expectEqual(at, columns.intensity.len);
}

fn expectRoundTrip(spectra: []const RawSpectrum, options: block.EncodeOptions) !block.BlockHeader {
    const bytes = try encodeBlock(gpa, spectra, options);
    defer gpa.free(bytes);
    var decoder: block.Decoder = try .init(gpa);
    defer decoder.deinit();
    const decoded = try decoder.decode(bytes);
    try expectDecoded(spectra, decoded);
    return decoded.header;
}

/// Stores the payload length and the checksum an edited block needs.
fn reseal(bytes: []u8) void {
    std.mem.writeInt(u32, bytes[28..32], @intCast(bytes.len - block.header_len), .little);
    const checksum = crc32.update(crc32.hash(bytes[0..36]), bytes[block.header_len..]);
    std.mem.writeInt(u32, bytes[36..40], checksum, .little);
}

fn expectRefused(expected: anyerror, bytes: []const u8) !void {
    var decoder: block.Decoder = try .init(gpa);
    defer decoder.deinit();
    try std.testing.expectError(expected, decoder.decode(bytes));
}

// --- Spectra of every acquisition shape ---

const Shape = enum { frequency, time, shared_grid, centroid_f32, centroid_f64, unusual };

/// A calibrated instrument axis, computed the way a converter does, without the codec's help.
const Axis = struct {
    shape: Shape,
    b: f64,

    fn mz(self: Axis, bin: u32) f64 {
        const n: f64 = @floatFromInt(bin);
        if (self.shape == .frequency) {
            const t = 0.1 + self.b * n;
            const y = 1.0 / (t * t);
            return y - 2.3e-9 * y * y;
        }
        const t = 9.5 + self.b * n;
        const y = t * t;
        const v = y + 1.7e-8 * y * y;
        return if (self.shape == .shared_grid) @as(f64, @as(f32, @floatCast(v))) else v;
    }
};

fn appendProfile(a: Allocator, r: std.Random, axis: Axis, peaks: usize, mz: *std.ArrayList(f64), intensity: *std.ArrayList(f32)) !void {
    const padding: usize = if (axis.shape == .frequency) 4 else 1;
    const end: u32 = if (axis.shape == .frequency) 780_000 else 150_000;
    var bin = r.uintLessThan(u32, 400);
    while (mz.items.len < peaks and bin < end) {
        const inside = r.intRangeAtMost(usize, 1, 12);
        const top = @exp(r.float(f32) * 12.0);
        // Some instruments shift every run by an amount of its own.
        const shift: f64 = if (axis.shape == .frequency and r.boolean()) 1e-5 * r.float(f64) else 0;
        for (0..inside + 2 * padding) |i| {
            try mz.append(a, axis.mz(bin) + shift);
            bin += 1;
            const off = (@as(f32, @floatFromInt(i)) - @as(f32, @floatFromInt(padding)) - @as(f32, @floatFromInt(inside)) / 2.0) / 2.5;
            const height = top * @exp(-off * off) * (0.9 + 0.2 * r.float(f32)) + 1.0;
            const is_zero = i < padding or i >= padding + inside;
            try intensity.append(a, if (is_zero) 0 else if (axis.shape == .frequency) height else @round(height));
        }
        if (r.uintLessThan(u32, 8) != 0) bin += r.uintLessThan(u32, if (axis.shape == .frequency) 4000 else 60);
    }
}

fn makeSpectrum(a: Allocator, r: std.Random, shape: Shape, index: usize, peaks: usize) !RawSpectrum {
    var mz: std.ArrayList(f64) = .empty;
    var intensity: std.ArrayList(f32) = .empty;
    switch (shape) {
        .frequency => try appendProfile(a, r, .{ .shape = shape, .b = -9.4425e-8 * (1.0 + 1e-6 * r.float(f64)) }, peaks, &mz, &intensity),
        .time, .shared_grid => try appendProfile(a, r, .{ .shape = shape, .b = 2.1e-4 }, peaks, &mz, &intensity),
        .centroid_f32, .centroid_f64 => {
            var v: f64 = 100.0;
            for (0..peaks) |_| {
                v -= @log(1.0 - r.float(f64)) * 1500.0 / @as(f64, @floatFromInt(peaks));
                try mz.append(a, if (shape == .centroid_f32) @as(f64, @as(f32, @floatCast(v))) else v);
                const height = @exp(r.floatNorm(f32) * 2.0 + 8.0);
                try intensity.append(a, if (shape == .centroid_f32) height else @round(height));
            }
        },
        .unusual => {
            const count = ([_]usize{ 0, 1, 2, 3, 7, 8, 9, 63, 64, 65, 200 })[r.uintLessThan(usize, 11)];
            const kind = r.uintLessThan(u32, 5);
            var v: f64 = if (r.boolean()) 0 else r.float(f64) * 1000.0;
            for (0..count) |_| {
                switch (kind) {
                    0 => {},
                    1 => v = v * (1.0 + 3.0 * r.float(f64)) + 1e-300,
                    2 => v = @bitCast(@as(u64, @bitCast(v)) + r.uintLessThan(u64, 3)),
                    3 => v += if (r.uintLessThan(u32, 20) == 0) 1e5 else 0.0001,
                    else => v += @floatFromInt(r.uintLessThan(u32, 3)),
                }
                try mz.append(a, @min(v, 1e308));
                try intensity.append(a, switch (r.uintLessThan(u32, 5)) {
                    0, 1 => 0,
                    2 => 1,
                    3 => 1000.0 * r.float(f32),
                    else => 1e30,
                });
            }
        },
    }
    return .{
        // Neither ids nor times need to rise.
        .scan_id = @intCast(index *% 3 +% r.uintLessThan(u32, 9)),
        .rt_seconds = 0.4 * @as(f32, @floatFromInt(index)) - r.float(f32),
        .ms_level = 1,
        .precursor_mz = if (r.boolean()) 0 else 400.0 + 800.0 * r.float(f64),
        .mz = mz.items,
        .intensity = intensity.items,
    };
}

fn makeBlock(a: Allocator, r: std.Random, shape: Shape) ![]RawSpectrum {
    const count = r.intRangeAtMost(usize, 1, 12);
    const peaks = r.intRangeAtMost(usize, 1, 3000 / count);
    const spectra = try a.alloc(RawSpectrum, count);
    for (spectra, 0..) |*s, i| {
        s.* = try makeSpectrum(a, r, if (r.uintLessThan(u32, 40) == 0) .unusual else shape, i, peaks);
    }
    return spectra;
}

test "[property] - [block codec]: gives back every shape of spectra in both modes" {
    var prng = std.Random.DefaultPrng.init(0x6d7a_6172_6330);
    const r = prng.random();
    var encoder: block.Encoder = try .init(gpa);
    defer encoder.deinit();
    var decoder: block.Decoder = try .init(gpa);
    defer decoder.deinit();
    var mz_layouts: std.EnumArray(block.MzValues, std.EnumSet(block.MzTransform)) = .initFill(.initEmpty());
    var intensity_layouts: std.EnumArray(block.IntensityValues, std.EnumSet(block.IntensityTransform)) = .initFill(.initEmpty());

    for (0..96) |round| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const spectra = try makeBlock(arena.allocator(), r, std.enums.values(Shape)[round % std.enums.values(Shape).len]);
        errdefer std.debug.print("round {d}\n", .{round});
        for ([_]block.Mode{ .lossless, .lossy }) |mode| {
            const encoded = try encoder.encode(spectra, places[0..spectra.len], .{ .mode = mode });
            const header = encoded.header;
            if (mode == .lossless) try std.testing.expect(header.isExact());
            const decoded = try decoder.decode(encoded.bytes);
            try expectDecoded(spectra, decoded);

            try std.testing.expectEqual(header, decoded.header);
            try std.testing.expectEqual(encoded.parts, decoded.parts);
            const parts = encoded.parts;
            try std.testing.expectEqual(encoded.bytes.len, block.header_len + parts.spectra + parts.intensity + parts.mz);
            const alone = try decoder.decodeSpectra(encoded.bytes);
            for (spectra, alone.peak_counts, alone.indices, 0..) |s, n, index, i| {
                try std.testing.expectEqual(s.mz.len, n);
                try std.testing.expectEqual(places[i], index);
            }
            mz_layouts.getPtr(header.mz_values).insert(header.mz_transform);
            intensity_layouts.getPtr(header.intensity_values).insert(header.intensity_transform);

            // What an encoder wrote before leaves no trace.
            if (round % 12 != 0) continue;
            const again = try encodeBlock(gpa, spectra, .{ .mode = mode });
            defer gpa.free(again);
            try std.testing.expectEqualSlices(u8, again, encoded.bytes);
        }
    }

    try std.testing.expectEqual(2, mz_layouts.get(.f32_bits).count());
    try std.testing.expectEqual(3, mz_layouts.get(.f64_bits).count());
    try std.testing.expectEqual(3, mz_layouts.get(.codes).count());
    try std.testing.expect(intensity_layouts.get(.f32_bits).contains(.line) and intensity_layouts.get(.f32_bits).contains(.none));
    try std.testing.expect(intensity_layouts.get(.integers).contains(.line));
    try std.testing.expect(intensity_layouts.get(.levels).contains(.line) and intensity_layouts.get(.levels).contains(.none));
}

test "[property] - [damaged block]: is refused or gives ordered peaks when its checksum is mended" {
    var prng = std.Random.DefaultPrng.init(0x6d7a_6172_6331);
    const r = prng.random();
    var decoder: block.Decoder = try .init(gpa);
    defer decoder.deinit();
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    var refused: usize = 0;

    for (0..36) |round| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const spectra = try makeBlock(arena.allocator(), r, std.enums.values(Shape)[round % std.enums.values(Shape).len]);
        const whole = try encodeBlock(gpa, spectra, .{ .mode = if (round % 2 == 0) .lossless else .lossy });
        defer gpa.free(whole);
        errdefer std.debug.print("round {d}\n", .{round});

        for (0..60) |_| {
            bytes.clearRetainingCapacity();
            try bytes.appendSlice(gpa, whole);
            const payload = whole.len - block.header_len;
            switch (r.uintLessThan(u32, 5)) {
                0 => bytes.items.len -= r.uintAtMost(usize, @min(payload, 40)),
                1 => try bytes.appendNTimes(gpa, r.int(u8), r.intRangeAtMost(usize, 1, 9)),
                2 => bytes.items[block.header_len + r.uintLessThan(usize, @min(payload, 600))] = r.int(u8),
                3 => bytes.items[block.header_len + r.uintLessThan(usize, payload)] ^= @as(u8, 1) << r.int(u3),
                else => {
                    // The spectrum and peak counts, the scales, and the layouts.
                    bytes.items[([_]usize{ 0, 4, 5, 8, 12, 13, 14, 15, 19 })[r.uintLessThan(usize, 9)]] = r.uintLessThan(u8, 40);
                    const count = std.mem.readInt(u16, bytes.items[0..2], .little);
                    const peaks = std.mem.readInt(u32, bytes.items[4..8], .little);
                    std.mem.writeInt(u32, bytes.items[32..36], 28 * @as(u32, count) +% 12 *% peaks, .little);
                },
            }
            reseal(bytes.items);
            const columns = (decoder.decode(bytes.items) catch {
                refused += 1;
                continue;
            }).columns;
            var at: usize = 0;
            for (columns.peak_counts) |n| {
                var before: f64 = 0;
                for (columns.mz[at..][0..n]) |v| {
                    try std.testing.expect(v >= before and std.math.isFinite(v));
                    before = v;
                }
                at += n;
            }
        }
    }
    try std.testing.expect(refused > 1000);
}

// --- Hand-written payloads ---

/// Writes a payload the way the format describes it, with every chunk stored.
const Payload = struct {
    bytes: std.ArrayList(u8) = .empty,

    fn deinit(self: *Payload) void {
        self.bytes.deinit(gpa);
    }

    fn int(self: *Payload, comptime T: type, v: T) !void {
        var buffer: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buffer, v, .little);
        try self.bytes.appendSlice(gpa, &buffer);
    }

    fn stream(self: *Payload, data: []const u8) !void {
        if (data.len == 0) return;
        try self.bytes.append(gpa, 0);
        try self.bytes.appendSlice(gpa, data);
    }

    fn planes(self: *Payload, comptime T: type, values: []const T) !void {
        if (values.len == 0) return;
        for (0..@sizeOf(T)) |k| {
            try self.bytes.append(gpa, 0);
            for (values) |v| try self.bytes.append(gpa, @truncate(v >> @intCast(8 * k)));
        }
    }

    /// One spectrum's place, id, time, precursor, and peak count.
    fn spectrum(self: *Payload, scan_id: u32, rt: f32, precursor: f64, peaks: u32) !void {
        try self.bytes.append(gpa, 0);
        try self.int(u32, 3);
        try self.int(u32, scan_id);
        try self.int(u32, @bitCast(rt));
        try self.int(u64, @bitCast(precursor));
        try self.int(u32, peaks);
    }

    fn runs(self: *Payload, zeros: []const u8, values: []const u8) !void {
        for ([_][]const u8{ zeros, values }) |lengths| {
            try self.int(u32, @intCast(lengths.len));
            try self.stream(lengths);
        }
    }

    /// The complete block. The caller frees the bytes.
    fn seal(self: *Payload, peaks: u32, layouts: [2]u8, scales: struct { mz: u32 = 0, quant: u16 = 0, log_max: f32 = 0 }) ![]u8 {
        const bytes = try gpa.alloc(u8, block.header_len + self.bytes.items.len);
        @memset(bytes[0..block.header_len], 0);
        @memcpy(bytes[block.header_len..], self.bytes.items);
        std.mem.writeInt(u16, bytes[0..2], 1, .little);
        bytes[2] = 2;
        std.mem.writeInt(u32, bytes[4..8], peaks, .little);
        std.mem.writeInt(u32, bytes[8..12], scales.mz, .little);
        std.mem.writeInt(u16, bytes[12..14], scales.quant, .little);
        bytes[14..16].* = layouts;
        std.mem.writeInt(u32, bytes[16..20], @bitCast(scales.log_max), .little);
        std.mem.writeInt(u32, bytes[20..24], @bitCast(@as(f32, 1.5)), .little);
        std.mem.writeInt(u32, bytes[24..28], @bitCast(@as(f32, 1.5)), .little);
        std.mem.writeInt(u32, bytes[32..36], 28 + 12 * peaks, .little);
        reseal(bytes);
        return bytes;
    }
};

const f32_differences = 0x00;
const f64_differences = 0x01;
const f32_dictionary = 0x10;
const f64_curve = 0x21;
const code_curve = 0x22;
const bits_plain = 0x00;
const integers_plain = 0x01;
const integer_differences = 0x11;
const integer_lines = 0x21;

fn bits32(v: f32) u32 {
    return @bitCast(v);
}

fn bits64(v: f64) u64 {
    return @bitCast(v);
}

fn expectHandWritten(payload: *Payload, layouts: [2]u8, scale: u32, mz: []const f64, intensity: []const f32) !void {
    const bytes = try payload.seal(@intCast(mz.len), layouts, .{ .mz = scale });
    defer gpa.free(bytes);
    var decoder: block.Decoder = try .init(gpa);
    defer decoder.deinit();
    const columns = (try decoder.decode(bytes)).columns;
    try std.testing.expectEqualSlices(u32, &.{3}, columns.indices);
    try std.testing.expectEqualSlices(u32, &.{7}, columns.scan_ids);
    try std.testing.expectEqualSlices(f32, &.{1.5}, columns.rt_seconds);
    try std.testing.expectEqualSlices(f64, &.{500.25}, columns.precursor_mz);
    try expectBits(f64, mz, columns.mz);
    try expectBits(f32, intensity, columns.intensity);
}

test "[integration] - [block payload]: reads hand-written differences" {
    var payload: Payload = .{};
    defer payload.deinit();
    try payload.spectrum(7, 1.5, 500.25, 4);
    // Two zeros, then 9 and 4: the zigzag forms of +9 and -5.
    try payload.runs(&.{2}, &.{2});
    try payload.planes(u32, &.{ 18, 9 });
    // The first m/z as a zigzag difference from zero, then plain differences.
    try payload.planes(u64, &.{2 * @as(u64, bits32(100.0))});
    try payload.planes(u32, &.{ bits32(100.5) - bits32(100.0), 0, bits32(300.0) - bits32(100.5) });

    try expectHandWritten(&payload, .{ f32_differences, integer_differences }, 0, &.{ 100.0, 100.5, 100.5, 300.0 }, &.{ 0, 0, 9, 4 });
}

test "[integration] - [block payload]: reads a hand-written dictionary and lines" {
    var payload: Payload = .{};
    defer payload.deinit();
    try payload.spectrum(7, 1.5, 500.25, 7);
    // 10, 14, 17, 21: a first, a second, and what the lines 18 and 20 leave.
    try payload.runs(&.{ 1, 2 }, &.{ 4, 0 });
    try payload.planes(u32, &.{10});
    try payload.planes(u32, &.{8});
    try payload.planes(u32, &.{ 1, 2 });
    // The values 100 to 106; the spectrum starts at the second. The step between the last two
    // peaks lies in the middle of a run of zeros.
    try payload.int(u32, 7);
    try payload.int(u64, bits32(100.0));
    var steps: [6]u32 = undefined;
    for (&steps, 0..) |*step, i| step.* = bits32(101.0 + @as(f32, @floatFromInt(i))) - bits32(100.0 + @as(f32, @floatFromInt(i)));
    try payload.planes(u32, &steps);
    try payload.planes(u64, &.{2});
    try payload.stream(&.{ 1, 1, 0, 1, 0 });
    try payload.int(u32, 0);
    try payload.planes(u32, &.{2});

    try expectHandWritten(&payload, .{ f32_dictionary, integer_lines }, 0, &.{ 101, 102, 103, 103, 104, 104, 106 }, &.{ 0, 10, 14, 17, 21, 0, 0 });
}

/// The start of a payload with six whole intensities and a curve of flight times: `a` is 10 and
/// `b` is 1/1024, so every prediction `(10 + n / 1024)^2` is exact.
fn curvePayload(axis: u8) !Payload {
    var payload: Payload = .{};
    errdefer payload.deinit();
    try payload.spectrum(7, 1.5, 500.25, 6);
    try payload.runs(&.{ 0, 2 }, &.{ 2, 2 });
    try payload.planes(u32, &.{ 5, 6, 7, 8 });
    var curve: [25]u8 = undefined;
    curve[0] = axis;
    for ([_]f64{ 10.0, 1.0 / 1024.0, 0.0 }, 0..) |v, i| std.mem.writeInt(u64, curve[1 + 8 * i ..][0..8], bits64(v), .little);
    try payload.int(u32, curve.len);
    try payload.stream(&curve);
    return payload;
}

fn flightTime(n: f64) f64 {
    const t = 10.0 + n / 1024.0;
    return t * t;
}

test "[integration] - [block payload]: reads hand-written curves, shifts, and escapes" {
    var payload = try curvePayload(2);
    defer payload.deinit();
    // The first run is 3 units up. The second starts 2 lower; its second peak is left at +300,
    // which moves the shift of the two after it.
    try payload.planes(u64, &.{ 6, 3 });
    try payload.stream(&.{ 0, 1, 2, 255, 0, 1 });
    try payload.int(u32, 1);
    try payload.planes(u64, &.{600});
    // Bins 0, 1, 2, 402, 403, 1403: one step in the middle of the zeros, one too long for a byte.
    try payload.stream(&.{ 1, 1, 1, 255 });
    try payload.int(u32, 1);
    try payload.planes(u32, &.{1000});
    try payload.planes(u32, &.{400});

    var expected = [_]u64{ bits64(flightTime(0)) + 3, bits64(flightTime(1)) + 2, bits64(flightTime(2)) + 2, bits64(flightTime(402)) + 301, bits64(flightTime(403)) + 301, bits64(flightTime(1403)) + 300 };
    try expectHandWritten(&payload, .{ f64_curve, integers_plain }, 0, @ptrCast(&expected), &.{ 5, 6, 0, 0, 7, 8 });
}

test "[integration] - [block payload]: reads hand-written codes on a curve" {
    var payload = try curvePayload(2);
    defer payload.deinit();
    // Shifts count eighths of a code. The first 4 leave the first prediction halfway between two
    // codes, and halves go to the even one; 4 more make a whole code.
    try payload.planes(u64, &.{ 8, 8 });
    try payload.stream(&.{ 0, 0, 0, 0, 0, 3 });
    try payload.int(u32, 0);
    try payload.stream(&.{ 1, 1, 1, 1 });
    try payload.int(u32, 0);
    try payload.planes(u32, &.{1});

    var expected: [6]f64 = undefined;
    for (&expected, 0..) |*mz, i| {
        const scaled = flightTime(@floatFromInt(i)) * 100_000.0 + @as(f64, if (i < 2) 0.5 else 1.0);
        var code = @floor(scaled);
        const rest = scaled - code;
        if (rest > 0.5 or (rest == 0.5 and @mod(code, 2.0) == 1.0)) code += 1;
        mz.* = (if (i == 5) code - 2 else code) / 100_000.0;
    }
    try std.testing.expectEqual(100.0, expected[0]);
    try expectHandWritten(&payload, .{ code_curve, integers_plain }, 100_000, &expected, &.{ 5, 6, 0, 0, 7, 8 });
}

test "[failure] - [block payload]: names what is wrong with a column" {
    const Case = struct {
        expected: anyerror,
        layouts: [2]u8 = .{ f32_differences, integers_plain },
        /// The runs, the bytes after them, and whether they stand for the whole rest.
        zeros: []const u8 = &.{1},
        values: []const u8 = &.{2},
        intensities: []const u32 = &.{ 5, 6 },
        firsts: []const u64 = &.{2 * @as(u64, @as(u32, @bitCast(@as(f32, 100.0))))},
        differences: []const u32 = &.{ 1, 1 },
        extra: []const u8 = &.{},
    };
    const cases = [_]Case{
        .{ .expected = error.InvalidIntensityPayload, .zeros = &.{ 1, 1 } },
        .{ .expected = error.InvalidIntensityPayload, .zeros = &.{2} },
        .{ .expected = error.InvalidIntensityPayload, .values = &.{1}, .intensities = &.{5} },
        // Empty runs in the middle of a spectrum.
        .{ .expected = error.InvalidIntensityPayload, .zeros = &.{ 1, 0 }, .values = &.{ 1, 1 } },
        .{ .expected = error.InvalidIntensityPayload, .zeros = &.{ 1, 1 }, .values = &.{ 0, 1 }, .intensities = &.{5} },
        .{ .expected = error.InvalidIntensityPayload, .zeros = &.{ 0, 1 }, .values = &.{ 0, 2 } },
        // Runs past the spectrum, too many, and longer than they need to be.
        .{ .expected = error.InvalidIntensityPayload, .zeros = &.{ 1, 1 }, .values = &.{ 2, 1 } },
        .{ .expected = error.InvalidIntensityPayload, .zeros = &.{ 1, 1, 1, 1, 1 }, .values = &.{2} },
        .{ .expected = error.InvalidIntensityPayload, .zeros = &.{ 0x81, 0x00 }, .values = &.{ 0x82, 0x00 } },
        // A zero among the other values, and integers past f32's whole range.
        .{ .expected = error.InvalidIntensityPayload, .intensities = &.{ 5, 0 } },
        .{ .expected = error.InvalidIntensityPayload, .layouts = .{ f32_differences, bits_plain }, .intensities = &.{ 0, 5 } },
        .{ .expected = error.InvalidIntensityPayload, .intensities = &.{ 5, 1 << 31 } },
        // m/z that fall, are infinite, or do not fit their type.
        .{ .expected = error.InvalidMz, .differences = &.{ 1, 0xffff_ffff } },
        .{ .expected = error.InvalidMz, .firsts = &.{2 * @as(u64, 0x7f7f_ffff)} },
        .{ .expected = error.InvalidMz, .firsts = &.{1} },
        .{ .expected = error.InvalidMzPayload, .firsts = &.{1 << 32} },
        .{ .expected = error.TrailingBlockPayload, .extra = &.{0} },
        .{ .expected = error.UnexpectedEndOfStream, .differences = &.{} },
    };
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var payload: Payload = .{};
        defer payload.deinit();
        try payload.spectrum(7, 1.5, 0, 3);
        try payload.runs(case.zeros, case.values);
        try payload.planes(u32, case.intensities);
        try payload.planes(u64, case.firsts);
        try payload.planes(u32, case.differences);
        try payload.bytes.appendSlice(gpa, case.extra);
        const bytes = try payload.seal(3, case.layouts, .{});
        defer gpa.free(bytes);
        try expectRefused(case.expected, bytes);
    }
}

test "[failure] - [block dictionary]: refuses places and values it does not have" {
    const Case = struct {
        expected: anyerror,
        size: u32 = 3,
        first: u64 = 1000,
        differences: []const u32 = &.{ 5, 5 },
        start: u64 = 0,
        steps: []const u8 = &.{ 1, 1 },
        long: []const u32 = &.{},
    };
    const cases = [_]Case{
        .{ .expected = error.InvalidMzPayload, .size = 0 },
        .{ .expected = error.InvalidMzPayload, .size = 4 },
        .{ .expected = error.InvalidMzPayload, .first = 1 << 32 },
        .{ .expected = error.InvalidMz, .differences = &.{ 5, 0 } },
        .{ .expected = error.InvalidMz, .first = 0x7f7f_fffe },
        .{ .expected = error.InvalidMzPayload, .start = 2 },
        .{ .expected = error.InvalidMzPayload, .start = 1 << 32 },
        .{ .expected = error.InvalidMzPayload, .steps = &.{ 1, 2 } },
        // An escape without its step, one that needed none, and one step too many.
        .{ .expected = error.InvalidMzPayload, .steps = &.{ 1, 255 } },
        .{ .expected = error.InvalidMzPayload, .steps = &.{ 0, 255 }, .long = &.{1} },
        .{ .expected = error.InvalidMzPayload, .long = &.{300} },
        .{ .expected = error.InvalidMzPayload, .long = &.{ 300, 300, 300 } },
    };
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var payload: Payload = .{};
        defer payload.deinit();
        try payload.spectrum(7, 1.5, 0, 3);
        try payload.runs(&.{}, &.{});
        try payload.planes(u32, &.{ 5, 6, 7 });
        try payload.int(u32, case.size);
        try payload.int(u64, case.first);
        try payload.planes(u32, case.differences);
        try payload.planes(u64, &.{case.start});
        try payload.stream(case.steps);
        try payload.int(u32, @intCast(case.long.len));
        try payload.planes(u32, case.long);
        const bytes = try payload.seal(3, .{ f32_dictionary, integers_plain }, .{});
        defer gpa.free(bytes);
        try expectRefused(case.expected, bytes);
    }
}

test "[failure] - [block curve]: refuses impossible curves, bins, and rests" {
    const Case = struct {
        expected: anyerror,
        axis: u8 = 2,
        jumps: []const u64 = &.{ 0, 0 },
        rests: []const u8 = &.{ 0, 0, 0, 0, 0, 0 },
        long_rests: []const u64 = &.{},
        steps: []const u8 = &.{ 1, 1, 1, 1 },
        long_steps: []const u32 = &.{},
        gap: u32 = 1,
    };
    const cases = [_]Case{
        .{ .expected = error.InvalidMzPayload, .axis = 3 },
        // Without a curve its parameters are left over.
        .{ .expected = error.InvalidMzPayload, .axis = 0, .jumps = &.{}, .rests = &.{ 0, 0, 0, 0, 0, 0 }, .steps = &.{} },
        .{ .expected = error.InvalidMzPayload, .gap = 1 << 26 },
        .{ .expected = error.InvalidMzPayload, .rests = &.{ 0, 255, 0, 0, 0, 0 } },
        .{ .expected = error.InvalidMzPayload, .rests = &.{ 0, 255, 0, 0, 0, 0 }, .long_rests = &.{7} },
        .{ .expected = error.InvalidMzPayload, .long_rests = &.{900} },
        .{ .expected = error.InvalidMzPayload, .long_steps = &.{ 300, 300, 300, 300, 300 } },
        // Shifts that turn the values around or out of the finite range.
        .{ .expected = error.InvalidMz, .jumps = &.{ 0, (1 << 60) - 1 } },
        .{ .expected = error.InvalidMz, .jumps = &.{ 0, 1 << 63 } },
        .{ .expected = error.InvalidMz, .jumps = &.{ 1, 0 }, .rests = &.{ 0, 0, 0, 0, 0, 255 }, .long_rests = &.{(1 << 62) - 1} },
    };
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var payload = try curvePayload(case.axis);
        defer payload.deinit();
        try payload.planes(u64, case.jumps);
        try payload.stream(case.rests);
        try payload.int(u32, @intCast(case.long_rests.len));
        try payload.planes(u64, case.long_rests);
        try payload.stream(case.steps);
        try payload.int(u32, @intCast(case.long_steps.len));
        try payload.planes(u32, case.long_steps);
        if (case.axis != 0) try payload.planes(u32, &.{case.gap});
        const bytes = try payload.seal(6, .{ f64_curve, integers_plain }, .{});
        defer gpa.free(bytes);
        try expectRefused(case.expected, bytes);
    }
}

// --- Header ---

test "[unit] - [block admission]: ends a block at either limit" {
    const spectra = block.max_block_spectra;
    const peaks = block.max_block_peaks;
    try std.testing.expect(!try block.blockNeedsFlush(1, peaks - 1, 1, spectra));
    try std.testing.expect(try block.blockNeedsFlush(1, peaks, 1, spectra));
    try std.testing.expect(try block.blockNeedsFlush(spectra, 0, 0, spectra));
    try std.testing.expect(!try block.blockNeedsFlush(0, 0, peaks, spectra));
    // Small spectra fill a block past 128 of them, until it has 65,536 peaks.
    try std.testing.expect(!try block.blockNeedsFlush(128, 65535, 1, spectra));
    try std.testing.expect(!try block.blockNeedsFlush(127, 65536, 1, spectra));
    try std.testing.expect(try block.blockNeedsFlush(128, 65536, 1, spectra));
    try std.testing.expect(try block.blockNeedsFlush(16, 0, 0, 16));
    try std.testing.expectError(error.BlockResourceLimit, block.blockNeedsFlush(0, 0, peaks + 1, spectra));
    try std.testing.expectError(error.InvalidBlockSize, block.blockNeedsFlush(0, 0, 0, 0));
    try std.testing.expectError(error.InvalidBlockSize, block.blockNeedsFlush(0, 0, 0, spectra + 1));
}

test "[integration] - [block header]: states values, layouts, and scales" {
    var mz_a = [_]f64{ 100.0, 100.125, 101.5 };
    var intensity_a = [_]f32{ 10.5, 20.0, 30.0 };
    var mz_b = [_]f64{ 200.0, 200.2 };
    var intensity_b = [_]f32{ 5.0, 1.5 };
    const spectra = [_]RawSpectrum{
        .{ .scan_id = 1, .rt_seconds = 10.5, .ms_level = 2, .precursor_mz = 500.25, .mz = &mz_a, .intensity = &intensity_a },
        .{ .scan_id = 2, .rt_seconds = 10.0, .ms_level = 2, .precursor_mz = 500.75, .mz = &mz_b, .intensity = &intensity_b },
    };

    const lossless = try expectRoundTrip(&spectra, .{});
    try std.testing.expectEqual(block.BlockHeader{
        .spectrum_count = 2,
        .ms_level = 2,
        .total_peaks = 5,
        .mz_values = .f64_bits,
        .intensity_transform = lossless.intensity_transform,
        .rt_min = 10.0,
        .rt_max = 10.5,
        .payload_bytes = lossless.payload_bytes,
        .checksum = lossless.checksum,
    }, lossless);

    const lossy = try expectRoundTrip(&spectra, .{ .mode = .lossy, .intensity_quant = 4096 });
    try std.testing.expectEqual(block.BlockHeader{
        .spectrum_count = 2,
        .ms_level = 2,
        .total_peaks = 5,
        .mz_scale_factor = 500_000,
        .intensity_quant = 4096,
        .mz_values = .codes,
        .intensity_values = .levels,
        .intensity_transform = lossy.intensity_transform,
        .intensity_log_max = @floatCast(std.math.log1p(@as(f64, 30.0))),
        .rt_min = 10.0,
        .rt_max = 10.5,
        .payload_bytes = lossy.payload_bytes,
        .checksum = lossy.checksum,
    }, lossy);
}

test "[failure] - [block header]: refuses impossible fields before reading the payload" {
    var mz = [_]f64{ 100.1, 200.2 };
    var intensity = [_]f32{ 1.5, 2.5 };
    const spectra = [_]RawSpectrum{
        .{ .scan_id = 1, .rt_seconds = 1.0, .ms_level = 2, .precursor_mz = 300.0, .mz = &mz, .intensity = &intensity },
    };
    const lossless = try encodeBlock(gpa, &spectra, .{});
    defer gpa.free(lossless);
    const lossy = try encodeBlock(gpa, &spectra, .{ .mode = .lossy });
    defer gpa.free(lossy);

    const Case = struct { expected: anyerror, lossy: bool = false, at: usize, value: u8 };
    for ([_]Case{
        .{ .expected = error.EmptyBlock, .at = 0, .value = 0 },
        .{ .expected = error.BlockResourceLimit, .at = 1, .value = block.max_block_spectra >> 8 },
        .{ .expected = error.UnsupportedMsLevel, .at = 2, .value = 3 },
        .{ .expected = error.NonzeroReserved, .at = 3, .value = 1 },
        .{ .expected = error.BlockResourceLimit, .at = 6, .value = 9 },
        .{ .expected = error.DecompressedBytesMismatch, .at = 4, .value = 1 },
        .{ .expected = error.DecompressedBytesMismatch, .at = 32, .value = 0 },
        .{ .expected = error.InvalidBlockHeader, .at = 8, .value = 1 },
        .{ .expected = error.InvalidBlockHeader, .at = 12, .value = 1 },
        .{ .expected = error.InvalidBlockHeader, .at = 19, .value = 1 },
        .{ .expected = error.InvalidBlockLayout, .at = 14, .value = 0x03 },
        .{ .expected = error.InvalidBlockLayout, .at = 14, .value = 0x31 },
        // A curve of f32 values.
        .{ .expected = error.InvalidBlockLayout, .at = 14, .value = 0x20 },
        .{ .expected = error.InvalidBlockLayout, .at = 15, .value = 0x03 },
        .{ .expected = error.InvalidBlockLayout, .at = 15, .value = 0x30 },
        .{ .expected = error.BlockResourceLimit, .at = 30, .value = 1 },
        // Codes and levels without their scales.
        .{ .expected = error.InvalidBlockHeader, .lossy = true, .at = 14, .value = 0x01 },
        .{ .expected = error.InvalidBlockHeader, .lossy = true, .at = 15, .value = 0x00 },
    }) |case| {
        errdefer std.debug.print("byte {d} as {x}\n", .{ case.at, case.value });
        const bytes = if (case.lossy) lossy else lossless;
        const before = bytes[case.at];
        bytes[case.at] = case.value;
        defer bytes[case.at] = before;
        try std.testing.expectError(case.expected, block.BlockHeader.read(bytes));
        try expectRefused(case.expected, bytes);
    }
    // Scales that no logarithm of an intensity gives.
    for ([_]f32{ -1.0, -0.0, std.math.inf(f32), std.math.nan(f32) }) |log_max| {
        std.mem.writeInt(u32, lossy[16..20], bits32(log_max), .little);
        try expectRefused(error.InvalidBlockHeader, lossy);
    }
    try std.testing.expectError(error.UnexpectedEndOfStream, block.BlockHeader.read(lossless[0 .. block.header_len - 1]));
}

test "[failure] - [block without peaks]: refuses layouts it has no use for" {
    const spectra = [_]RawSpectrum{
        .{ .scan_id = 1, .rt_seconds = 1.0, .ms_level = 1, .precursor_mz = 0.0, .mz = &.{}, .intensity = &.{} },
        .{ .scan_id = 2, .rt_seconds = -0.0, .ms_level = 1, .precursor_mz = -0.0, .mz = &.{}, .intensity = &.{} },
    };
    for ([_]block.Mode{ .lossless, .lossy }) |mode| {
        const header = try expectRoundTrip(&spectra, .{ .mode = mode });
        try std.testing.expect(header.isExact());
    }

    const bytes = try encodeBlock(gpa, &spectra, .{});
    defer gpa.free(bytes);
    for ([_]usize{ 14, 15 }) |at| {
        bytes[at] = 1;
        defer bytes[at] = 0;
        reseal(bytes);
        try expectRefused(error.InvalidBlockLayout, bytes);
    }
}

test "[property] - [block header]: refuses every flipped bit in both modes" {
    var mz = [_]f64{ 100.25, 101.51, 103.0 };
    var intensity = [_]f32{ 1.5, 250.0, 9000.0 };
    const spectra = [_]RawSpectrum{
        .{ .scan_id = 5, .rt_seconds = 1.5, .ms_level = 1, .precursor_mz = 0.0, .mz = &mz, .intensity = &intensity },
        .{ .scan_id = 7, .rt_seconds = 2.5, .ms_level = 1, .precursor_mz = 0.0, .mz = mz[0..2], .intensity = intensity[0..2] },
    };
    var decoder: block.Decoder = try .init(gpa);
    defer decoder.deinit();
    for ([_]block.Mode{ .lossless, .lossy }) |mode| {
        const bytes = try encodeBlock(gpa, &spectra, .{ .mode = mode });
        defer gpa.free(bytes);
        for (0..8 * block.header_len) |bit| {
            const mask = @as(u8, 1) << @intCast(bit % 8);
            bytes[bit / 8] ^= mask;
            defer bytes[bit / 8] ^= mask;
            _ = decoder.decode(bytes) catch continue;
            std.debug.print("a {t} block decodes with header bit {d} flipped\n", .{ mode, bit });
            return error.TestUnexpectedResult;
        }
    }
}

test "[failure] - [block frame]: refuses damage, lost and added bytes, and wrong totals" {
    var mz = [_]f64{ 700.00000125, 700.00000375 };
    var intensity = [_]f32{ 8.5, 9.5 };
    const spectra = [_]RawSpectrum{
        .{ .scan_id = 77, .rt_seconds = 7.7, .ms_level = 2, .precursor_mz = 777.7, .mz = &mz, .intensity = &intensity },
    };
    const whole = try encodeBlock(gpa, &spectra, .{});
    defer gpa.free(whole);
    const bytes = try std.mem.concat(gpa, u8, &.{ whole, &.{0} });
    defer gpa.free(bytes);
    var decoder: block.Decoder = try .init(gpa);
    defer decoder.deinit();

    for (block.header_len..whole.len) |at| {
        bytes[at] ^= 0x01;
        defer bytes[at] ^= 0x01;
        try std.testing.expectError(error.ChecksumMismatch, decoder.decode(bytes[0..whole.len]));
        try std.testing.expectError(error.ChecksumMismatch, decoder.decodeSpectra(bytes[0..whole.len]));
    }
    for (0..whole.len) |len| try std.testing.expectError(error.UnexpectedEndOfStream, decoder.decode(bytes[0..len]));
    try std.testing.expectError(error.TrailingBlockData, decoder.decode(bytes));

    reseal(bytes);
    try std.testing.expectError(error.TrailingBlockPayload, decoder.decode(bytes));

    @memcpy(bytes[0..whole.len], whole);
    std.mem.writeInt(u32, bytes[4..8], 3, .little);
    std.mem.writeInt(u32, bytes[32..36], 28 + 3 * 12, .little);
    reseal(bytes[0..whole.len]);
    try std.testing.expectError(error.InvalidPeakCount, decoder.decode(bytes[0..whole.len]));

    @memcpy(bytes[0..whole.len], whole);
    std.mem.writeInt(u32, bytes[24..28], bits32(8.0), .little);
    reseal(bytes[0..whole.len]);
    try std.testing.expectError(error.RtBoundsMismatch, decoder.decode(bytes[0..whole.len]));

    // The decoder still works after everything it refused.
    try expectDecoded(&spectra, try decoder.decode(whole));
}

// --- Fidelity ---

test "[integration] - [lossy block]: keeps f32 m/z and whole intensities exact" {
    var mz: [64]f64 = undefined;
    var intensity: [64]f32 = undefined;
    for (&mz, &intensity, 0..) |*m, *v, i| {
        m.* = @as(f32, @floatCast(300.1 + 0.37 * @as(f64, @floatFromInt(i))));
        v.* = @floatFromInt(i * i);
    }
    const spectra = [_]RawSpectrum{
        .{ .scan_id = 1, .rt_seconds = 1.0, .ms_level = 1, .precursor_mz = 0.0, .mz = &mz, .intensity = &intensity },
    };
    const exact = try expectRoundTrip(&spectra, .{ .mode = .lossy });
    try std.testing.expect(exact.isExact());
    try std.testing.expectEqual(block.MzValues.f32_bits, exact.mz_values);
    try std.testing.expectEqual(block.IntensityValues.integers, exact.intensity_values);

    // One value of either kind that is neither makes its column lossy.
    mz[63] += 1e-9;
    intensity[5] = 25.5;
    const lossy = try expectRoundTrip(&spectra, .{ .mode = .lossy });
    try std.testing.expectEqual(block.MzValues.codes, lossy.mz_values);
    try std.testing.expectEqual(block.IntensityValues.levels, lossy.intensity_values);
}

test "[property] - [lossless intensity]: preserves every pattern of the top byte" {
    const low_bits = [_]u32{ 0x000000, 0x000001, 0x7fffff, 0x800000, 0x800001, 0xffffff, 0x001234, 0x400000 };
    var mz: [20]f64 = undefined;
    for (&mz, 0..) |*value, i| value.* = @floatFromInt(100 + i);
    for (0..256) |top_byte| {
        var intensity: [20]f32 = undefined;
        for (&intensity, 0..) |*value, i| value.* = @bitCast(@as(u32, @intCast(top_byte)) << 24 | low_bits[i % low_bits.len]);
        const spectra = [_]RawSpectrum{
            .{ .scan_id = 1, .rt_seconds = 1.0, .ms_level = 2, .precursor_mz = 500.0, .mz = &mz, .intensity = &intensity },
        };
        _ = try expectRoundTrip(&spectra, .{});
    }
}

test "[property] - [lossy intensity reference range]: stays below 0.1%" {
    // From 1.0 to about 1e7. The format-wide bound is larger, for f32 extremes.
    const n = 128;
    var mz: [n]f64 = undefined;
    var intensity: [n]f32 = undefined;
    for (&mz, &intensity, 0..) |*m, *v, i| {
        m.* = 100.0 + @as(f64, @floatFromInt(i)) * 0.125;
        v.* = @floatCast(@exp(@as(f64, @floatFromInt(i)) * (16.0 / @as(f64, n))));
    }
    const spectra = [_]RawSpectrum{
        .{ .scan_id = 1, .rt_seconds = 0.0, .ms_level = 1, .precursor_mz = 0.0, .mz = &mz, .intensity = &intensity },
    };
    const bytes = try encodeBlock(gpa, &spectra, .{ .mode = .lossy });
    defer gpa.free(bytes);
    var decoder: block.Decoder = try .init(gpa);
    defer decoder.deinit();
    const decoded = try decoder.decode(bytes);
    for (intensity, decoded.columns.intensity) |before, after| {
        const relative = @abs(@as(f64, after) - before) / before;
        try std.testing.expect(relative < 0.001);
    }
}

test "[edge] - [block spectra]: keeps falling ids and times, and signed zeros" {
    var mz = [_]f64{ 100.0, 101.0 };
    var intensity = [_]f32{ 1.0, 2.0 };
    const spectra = [_]RawSpectrum{
        .{ .scan_id = 200, .rt_seconds = 3.0, .ms_level = 2, .precursor_mz = -0.0, .mz = &mz, .intensity = &intensity },
        .{ .scan_id = 0, .rt_seconds = -0.0, .ms_level = 2, .precursor_mz = 0.0, .mz = &mz, .intensity = &intensity },
        .{ .scan_id = 0xffff_ffff, .rt_seconds = 0.0, .ms_level = 2, .precursor_mz = std.math.nan(f64), .mz = &mz, .intensity = &intensity },
    };
    _ = try expectRoundTrip(&spectra, .{});
    _ = try expectRoundTrip(&spectra, .{ .mode = .lossy });

    // Places are the file's to judge, so a block keeps any.
    var encoder: block.Encoder = try .init(gpa);
    defer encoder.deinit();
    var decoder: block.Decoder = try .init(gpa);
    defer decoder.deinit();
    const any = [_]u32{ 7, 0, 0xffff_ffff };
    const encoded = try encoder.encode(&spectra, &any, .{});
    try std.testing.expectEqualSlices(u32, &any, (try decoder.decode(encoded.bytes)).columns.indices);
}

test "[edge] - [block limits]: holds a full block of spectra and a spectrum of every peak" {
    const spectra = try gpa.alloc(RawSpectrum, block.max_block_spectra + 1);
    defer gpa.free(spectra);
    for (spectra, 0..) |*s, i| s.* = .{ .scan_id = @intCast(i), .rt_seconds = 1.0, .ms_level = 2, .precursor_mz = 0.0, .mz = &.{}, .intensity = &.{} };
    _ = try expectRoundTrip(spectra[0..block.max_block_spectra], .{});
    try std.testing.expectError(error.BlockResourceLimit, encodeBlock(gpa, spectra, .{}));

    const mz = try gpa.alloc(f64, block.max_block_peaks + 1);
    defer gpa.free(mz);
    const intensity = try gpa.alloc(f32, block.max_block_peaks + 1);
    defer gpa.free(intensity);
    for (mz, intensity, 0..) |*m, *v, i| {
        m.* = 100.0 + 0.001 * @as(f64, @floatFromInt(i));
        v.* = @floatFromInt(i % 3);
    }
    spectra[0].mz = mz[0..block.max_block_peaks];
    spectra[0].intensity = intensity[0..block.max_block_peaks];
    _ = try expectRoundTrip(spectra[0..1], .{ .mode = .lossy });
    spectra[0].mz = mz;
    spectra[0].intensity = intensity;
    try std.testing.expectError(error.BlockResourceLimit, encodeBlock(gpa, spectra[0..1], .{}));
}

// --- Rejected input ---

test "[failure] - [block writer]: refuses spectra and options outside its domain" {
    var mz = [_]f64{ 100.0, 200.0 };
    var intensity = [_]f32{ 1.0, 2.0 };
    var spectra = [_]RawSpectrum{
        .{ .scan_id = 1, .rt_seconds = 1.0, .ms_level = 2, .precursor_mz = 500.0, .mz = &mz, .intensity = &intensity },
        .{ .scan_id = 2, .rt_seconds = 2.0, .ms_level = 2, .precursor_mz = 500.0, .mz = &mz, .intensity = &intensity },
    };
    try std.testing.expectError(error.EmptyBlock, encodeBlock(gpa, &.{}, .{}));
    try std.testing.expectError(error.InvalidScaleFactor, encodeBlock(gpa, &spectra, .{ .mode = .lossy, .mz_scale_factor = 0 }));
    try std.testing.expectError(error.InvalidQuantFactor, encodeBlock(gpa, &spectra, .{ .mode = .lossy, .intensity_quant = 0 }));
    spectra[1].ms_level = 1;
    try std.testing.expectError(error.MixedMsLevel, encodeBlock(gpa, &spectra, .{}));
    spectra[1].ms_level = 3;
    try std.testing.expectError(error.UnsupportedMsLevel, encodeBlock(gpa, spectra[1..], .{}));
    spectra[1].ms_level = 2;
    spectra[1].intensity = intensity[0..1];
    try std.testing.expectError(error.MismatchedPeakArrays, encodeBlock(gpa, &spectra, .{}));
}

test "[failure] - [m/z input]: refuses what a mode cannot represent, at every place" {
    const Case = struct { value: f64, lossless: ?anyerror, lossy: ?anyerror };
    const cases = [_]Case{
        .{ .value = -0.0, .lossless = error.InvalidMz, .lossy = null },
        .{ .value = -1.0, .lossless = error.InvalidMz, .lossy = error.NegativeMz },
        .{ .value = std.math.nan(f64), .lossless = error.InvalidMz, .lossy = error.InvalidMz },
        .{ .value = std.math.inf(f64), .lossless = error.InvalidMz, .lossy = error.InvalidMz },
        .{ .value = 0.0, .lossless = null, .lossy = null },
        // Falls, but within one lossy code.
        .{ .value = 99.9999999, .lossless = error.NonMonotonicInput, .lossy = null },
        .{ .value = 99.9, .lossless = error.NonMonotonicInput, .lossy = error.NonMonotonicInput },
    };
    var intensity: [11]f32 = @splat(1.0);
    for (cases) |case| for (0..11) |place| {
        // Zeros up to a small value, and equal values up to one that falls.
        const small = @abs(case.value) <= 1.0 or !std.math.isFinite(case.value);
        if (!small and place == 0) continue;
        var mz: [11]f64 = @splat(100.0);
        if (small) @memset(mz[0..place], 0.0);
        mz[place] = case.value;
        if (case.value < 100.0 and !small) @memset(mz[place..], case.value);
        const spectra = [_]RawSpectrum{
            .{ .scan_id = 1, .rt_seconds = 1.0, .ms_level = 2, .precursor_mz = 500.0, .mz = &mz, .intensity = &intensity },
        };
        errdefer std.debug.print("{d} at {d}\n", .{ case.value, place });
        for ([_]?anyerror{ case.lossless, case.lossy }, [_]block.Mode{ .lossless, .lossy }) |refusal, mode| {
            if (refusal) |expected| {
                try std.testing.expectError(expected, encodeBlock(gpa, &spectra, .{ .mode = mode }));
            } else _ = try expectRoundTrip(&spectra, .{ .mode = mode });
        }
    };
}

test "[edge] - [lossy m/z]: keeps values too large for a code as they are" {
    var intensity = [_]f32{ 1.5, 2.5, 3.5 };
    var large = [_]f64{ 100.1, 200.2, 1e10 };
    var spectrum: RawSpectrum = .{ .scan_id = 1, .rt_seconds = 1.0, .ms_level = 2, .precursor_mz = 0.0, .mz = &large, .intensity = &intensity };
    const header = try expectRoundTrip(&.{spectrum}, .{ .mode = .lossy });
    try std.testing.expectEqual(block.MzValues.f64_bits, header.mz_values);

    // Out of order they cannot be kept.
    var falling = [_]f64{ 100.1, 1e10, 200.2 };
    spectrum.mz = &falling;
    try std.testing.expectError(error.Overflow, encodeBlock(gpa, &.{spectrum}, .{ .mode = .lossy }));
}

test "[failure] - [lossy intensity]: refuses values that are not finite" {
    var mz = [_]f64{ 100.0, 200.0 };
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }) |value| {
        var intensity = [_]f32{ 1.5, value };
        const spectra = [_]RawSpectrum{
            .{ .scan_id = 1, .rt_seconds = 1.0, .ms_level = 2, .precursor_mz = 0.0, .mz = &mz, .intensity = &intensity },
        };
        try std.testing.expectError(error.InvalidIntensity, encodeBlock(gpa, &spectra, .{ .mode = .lossy }));
        _ = try expectRoundTrip(&spectra, .{});
    }
}

fn roundTripWith(allocator: Allocator, spectra: []const RawSpectrum, mode: block.Mode) !void {
    const bytes = try encodeBlock(allocator, spectra, .{ .mode = mode });
    defer allocator.free(bytes);
    var decoder: block.Decoder = try .init(allocator);
    defer decoder.deinit();
    try expectDecoded(spectra, try decoder.decode(bytes));
}

test "[failure] - [block codec]: cleans up after every failed allocation" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var prng = std.Random.DefaultPrng.init(3);
    for ([_]Shape{ .frequency, .shared_grid, .centroid_f64 }) |shape| {
        const spectra = try arena.allocator().alloc(RawSpectrum, 3);
        for (spectra, 0..) |*s, i| s.* = try makeSpectrum(arena.allocator(), prng.random(), shape, i, 150);
        for ([_]block.Mode{ .lossless, .lossy }) |mode| {
            try std.testing.checkAllAllocationFailures(gpa, roundTripWith, .{ spectra, mode });
        }
    }
}

// --- Checksum ---

/// Bit-at-a-time CRC-32/ISO-HDLC, independent of every table and instruction path.
fn crc32Reference(bytes: []const u8) u32 {
    var value: u32 = 0xffff_ffff;
    for (bytes) |byte| {
        value ^= byte;
        for (0..8) |_| value = (value >> 1) ^ (0xedb8_8320 & (0 -% (value & 1)));
    }
    return ~value;
}

test "[property] - [block checksum]: matches a bit-by-bit CRC-32 at every length and offset" {
    var storage: [320]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(0x6d7a_6172_6332);
    prng.random().bytes(&storage);

    // Lengths cross the 8-byte instruction step and the 64-byte wide-kernel threshold.
    for (0..16) |offset| {
        for (0..301) |len| {
            const bytes = storage[offset..][0..len];
            const expected = crc32Reference(bytes);
            try std.testing.expectEqual(expected, crc32.hash(bytes));

            const split = len / 3;
            try std.testing.expectEqual(expected, crc32.update(crc32.hash(bytes[0..split]), bytes[split..]));

            var stream: crc32.Stream = .{};
            var cursor: usize = 0;
            var step: usize = 1;
            while (cursor < len) : (step = step % 13 + 1) {
                const end = @min(len, cursor + step);
                stream.update(bytes[cursor..end]);
                cursor = end;
            }
            try std.testing.expectEqual(expected, stream.final());
        }
    }
}
