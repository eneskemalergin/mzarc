//! Exercises `.mzarc` layout, version rejection, fidelity, and file orchestration.

const std = @import("std");
const binary_reader = @import("binary_reader");
const block = @import("block");
const codec = @import("codec");
const quantize = @import("quantize");

/// One MS1 spectrum with the peaks (100.0, 10.0), (100.5, 0.0), and (101.5, 20.5), written by
/// hand from the format's description.
const KNOWN_MZARC = [_]u8{
    // Magic, version 1.0, flags, block size, block layout, spectra, blocks, peaks.
    0x4d, 0x5a, 0x41, 0x52, 0x01, 0x00, 0x00, 0x00,
    0x03, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    // Block header: spectra, MS level, peaks, no scales, the two layouts, no log scale, the
    // retention time twice, payload and dump bytes, checksum.
    0x01, 0x00, 0x01, 0x00, 0x03, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xa0, 0x3f,
    0x00, 0x00, 0xa0, 0x3f, 0x48, 0x00, 0x00, 0x00,
    0x40, 0x00, 0x00, 0x00, 0xe9, 0x6a, 0x55, 0xa5,
    // The spectrum, a stored chunk: place, scan id, retention time, precursor, peak count.
    0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x03, 0x02,
    0x01, 0x00, 0x00, 0xa0, 0x3f, 0x9f, 0xc8, 0x93,
    0xa4, 0xeb, 0xd1, 0x7b, 0x40, 0x03, 0x00, 0x00,
    0x00,
    // Runs of zeros, 0 and 1 long, and of other values, both 1 long.
    0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01,
    0x02, 0x00, 0x00, 0x00, 0x01, 0x01,
    // Four planes of the bits of 10.0 and 20.5, three of one repeated byte.
    0x01, 0x00,
    0x01, 0x00, 0x00, 0x20, 0xa4, 0x01, 0x41,
    // Eight planes of the first m/z's bits, zigzag coded.
    0x01,
    0x00, 0x01, 0x00, 0x01, 0x90, 0x01, 0x85, 0x01,
    0x00, 0x01, 0x00, 0x01, 0x00, 0x01, 0x00,
    // Four planes of the differences 0x10000 and 0x20000.
    0x01,
    0x00, 0x01, 0x00, 0x00, 0x01, 0x02, 0x01, 0x00,
};

const KNOWN_MZARC_FUZZ_CORPUS = [_]u8{ @intCast(KNOWN_MZARC.len), 0x00, 0x00, 0x00 } ++ KNOWN_MZARC;

/// Stores the checksum an edited block needs: over the header before it, then the payload.
fn resealBlock(block_bytes: []u8) void {
    var checksum: std.hash.crc.Crc32 = .init();
    checksum.update(block_bytes[0..36]);
    checksum.update(block_bytes[block.header_len..]);
    std.mem.writeInt(u32, block_bytes[36..40], checksum.final(), .little);
}

fn tmpPath(allocator: std.mem.Allocator, tmp: *const std.testing.TmpDir, name: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], name });
}

fn expectFileContents(path: []const u8, expected: []const u8) !void {
    const actual = try codec.readFileAlloc(std.testing.io, path, std.testing.allocator);
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualSlices(u8, expected, actual);
}

fn expectMzBits(expected_mz: []const f64, actual_mz: []const f64) !void {
    try std.testing.expectEqual(expected_mz.len, actual_mz.len);
    for (expected_mz, actual_mz) |expected, actual| {
        try std.testing.expectEqual(@as(u64, @bitCast(expected)), @as(u64, @bitCast(actual)));
    }
}

fn expectLosslessRoundTrip(expected: []const binary_reader.RawSpectrum, actual: []const binary_reader.RawSpectrum) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |exp, act| {
        try std.testing.expectEqual(exp.scan_id, act.scan_id);
        try std.testing.expectEqual(
            @as(u32, @bitCast(exp.rt_seconds)),
            @as(u32, @bitCast(act.rt_seconds)),
        );
        try std.testing.expectEqual(exp.ms_level, act.ms_level);
        try std.testing.expectEqual(
            @as(u64, @bitCast(exp.precursor_mz)),
            @as(u64, @bitCast(act.precursor_mz)),
        );
        try expectMzBits(exp.mz, act.mz);
        try std.testing.expectEqual(exp.intensity.len, act.intensity.len);
        for (exp.intensity, act.intensity) |expected_intensity, actual_intensity| {
            try std.testing.expectEqual(
                @as(u32, @bitCast(expected_intensity)),
                @as(u32, @bitCast(actual_intensity)),
            );
        }
    }
}

fn fuzzInspectMzarc(_: void, smith: *std.testing.Smith) !void {
    var storage: [256]u8 = undefined;
    const len: usize = smith.slice(&storage);
    const inspection = codec.inspectAlloc(std.testing.allocator, storage[0..len]) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    codec.freeInspection(std.testing.allocator, inspection);
}

const SyntheticCorpus = struct {
    allocator: std.mem.Allocator,
    spectra: []binary_reader.RawSpectrum,

    fn deinit(self: SyntheticCorpus) void {
        binary_reader.freeSpectra(self.allocator, self.spectra);
    }
};

fn expectByteBreakdownSums(inspection: codec.Inspection, encoded_len: usize) !void {
    const bytes = inspection.byte_breakdown;
    const computed_total = bytes.file_header_bytes + bytes.block_header_bytes + bytes.spectrum_metadata_bytes + bytes.mz_bytes + bytes.intensity_bytes;

    try std.testing.expectEqual(encoded_len, bytes.total_bytes);
    try std.testing.expectEqual(encoded_len, computed_total);

    var summed_block_bytes: usize = 0;
    for (inspection.blocks) |block_info| {
        const parts = block_info.parts;
        try std.testing.expectEqual(@as(usize, block_info.header.payload_bytes), parts.spectra + parts.mz + parts.intensity);
        try std.testing.expectEqual(block_info.total_bytes, block.header_len + block_info.header.payload_bytes);
        summed_block_bytes += block_info.total_bytes;
    }

    try std.testing.expectEqual(encoded_len, bytes.file_header_bytes + summed_block_bytes);
}

fn makeSyntheticCorpus(allocator: std.mem.Allocator, spectrum_count: usize) !SyntheticCorpus {
    const spectra = try allocator.alloc(binary_reader.RawSpectrum, spectrum_count);

    var initialized: usize = 0;
    errdefer {
        for (spectra[0..initialized]) |spectrum| {
            allocator.free(spectrum.mz);
            allocator.free(spectrum.intensity);
        }
        allocator.free(spectra);
    }

    for (0..spectrum_count) |idx| {
        const peak_count: usize = if (idx % 5 == 0) 0 else (idx % 4) + 1;
        const mz = try allocator.alloc(f64, peak_count);
        errdefer allocator.free(mz);
        const intensity = try allocator.alloc(f32, peak_count);
        errdefer allocator.free(intensity);

        const base_mz = 100.0 + @as(f64, @floatFromInt(idx * 17));
        for (0..peak_count) |peak_idx| {
            mz[peak_idx] = base_mz + (@as(f64, @floatFromInt(peak_idx)) * 0.125) + (@as(f64, @floatFromInt((idx + peak_idx) % 7)) * 0.00000125);
            intensity[peak_idx] = @floatFromInt(((idx + 1) * (peak_idx + 1) * 11) % 1000);
            if (intensity[peak_idx] == 0.0) intensity[peak_idx] = 0.5;
        }

        spectra[idx] = .{
            .scan_id = @intCast(1000 + idx),
            .rt_seconds = 1.5 + @as(f32, @floatFromInt(idx)) * 0.2,
            .ms_level = if (idx % 2 == 0) 2 else 1,
            .precursor_mz = if (idx % 2 == 0) 400.0 + @as(f64, @floatFromInt(idx)) else 0.0,
            .mz = mz,
            .intensity = intensity,
        };
        initialized += 1;
    }

    return .{ .allocator = allocator, .spectra = spectra };
}

fn makePseudoRandomCorpus(allocator: std.mem.Allocator, seed: u64, spectrum_count: usize, max_peaks: usize) !SyntheticCorpus {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    const spectra = try allocator.alloc(binary_reader.RawSpectrum, spectrum_count);

    var initialized: usize = 0;
    errdefer {
        for (spectra[0..initialized]) |spectrum| {
            allocator.free(spectrum.mz);
            allocator.free(spectrum.intensity);
        }
        allocator.free(spectra);
    }

    for (0..spectrum_count) |idx| {
        const peak_count = random.uintAtMost(usize, max_peaks);
        const mz = try allocator.alloc(f64, peak_count);
        errdefer allocator.free(mz);
        const intensity = try allocator.alloc(f32, peak_count);
        errdefer allocator.free(intensity);

        var current_mz = 100.0 + (@as(f64, @floatFromInt(idx)) * 3.5) + (random.float(f64) * 0.25);
        for (0..peak_count) |peak_idx| {
            current_mz += 0.0000005 + (random.float(f64) * 0.35) + (@as(f64, @floatFromInt(peak_idx % 5)) * 0.000000125);
            mz[peak_idx] = current_mz;

            var value = @as(f32, @floatCast(random.float(f64) * 50000.0));
            if ((idx + peak_idx) % 11 == 0) value = 0.0;
            if ((idx + peak_idx) % 17 == 0) value += 0.25;
            intensity[peak_idx] = value;
        }

        const ms_level: u8 = if (idx % 3 == 0 or idx % 5 == 0) 2 else 1;
        spectra[idx] = .{
            .scan_id = @intCast(100_000 + idx),
            .rt_seconds = 0.25 + (@as(f32, @floatFromInt(idx)) * 0.1375),
            .ms_level = ms_level,
            .precursor_mz = if (ms_level == 2) 350.0 + (@as(f64, @floatFromInt(idx % 97)) * 1.75) else 0.0,
            .mz = mz,
            .intensity = intensity,
        };
        initialized += 1;
    }

    return .{ .allocator = allocator, .spectra = spectra };
}

test "[integration] - [format 1.0 bytes]: matches a hand-written archive" {
    var mz = [_]f64{ 100.0, 100.5, 101.5 };
    var intensity = [_]f32{ 10.0, 0.0, 20.5 };
    const spectra = [_]binary_reader.RawSpectrum{.{
        .scan_id = 0x01020304,
        .rt_seconds = 1.25,
        .ms_level = 1,
        .precursor_mz = 445.12003,
        .mz = &mz,
        .intensity = &intensity,
    }};

    const written = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, &spectra, .{ .block_size = 1 });
    defer std.testing.allocator.free(written);
    try std.testing.expectEqualSlices(u8, &KNOWN_MZARC, written);

    const inspection = try codec.inspectAlloc(std.testing.allocator, &KNOWN_MZARC);
    defer codec.freeInspection(std.testing.allocator, inspection);
    try std.testing.expectEqual(@as(u16, 1), inspection.header.version_major);
    try std.testing.expectEqual(@as(u16, 0), inspection.header.version_minor);
    try std.testing.expectEqual(@as(u32, 1), inspection.header.spectrum_count);
    try std.testing.expectEqual(@as(u32, 1), inspection.header.block_count);
    try std.testing.expectEqual(@as(u64, 3), inspection.header.total_peaks);

    const decoded = try codec.decodeFileAlloc(std.testing.io, std.testing.allocator, &KNOWN_MZARC, .{});
    defer binary_reader.freeSpectra(std.testing.allocator, decoded);
    try expectLosslessRoundTrip(&spectra, decoded);
}

test "[failure] - [format 1.0 truncation]: rejects every proper prefix" {
    for (0..KNOWN_MZARC.len) |len| {
        try std.testing.expectError(
            error.UnexpectedEndOfStream,
            codec.inspectAlloc(std.testing.allocator, KNOWN_MZARC[0..len]),
        );
    }
}

test "[fuzz] - [.mzarc inspector]: handles bounded arbitrary bytes without leaking" {
    try std.testing.fuzz({}, fuzzInspectMzarc, .{
        .corpus = &.{&KNOWN_MZARC_FUZZ_CORPUS},
    });
}

test "codec lossless round-trip preserves the order of the dump" {
    // All m/z values are f32-exact so the round-trip is bit-exact.
    var mz_ms2_a = [_]f64{ 400.0, 401.0 };
    var intensity_ms2_a = [_]f32{ 10.0, 11.0 };
    var mz_ms1 = [_]f64{ 100.0, 100.125, 101.0 };
    var intensity_ms1 = [_]f32{ 1.0, 2.0, 3.0 };
    var mz_ms2_b = [_]f64{500.0};
    var intensity_ms2_b = [_]f32{5.0};

    const input = [_]binary_reader.RawSpectrum{
        .{ .scan_id = 20, .rt_seconds = 2.0, .ms_level = 2, .precursor_mz = 600.1, .mz = mz_ms2_a[0..], .intensity = intensity_ms2_a[0..] },
        .{ .scan_id = 10, .rt_seconds = 1.0, .ms_level = 1, .precursor_mz = 0.0, .mz = mz_ms1[0..], .intensity = intensity_ms1[0..] },
        .{ .scan_id = 21, .rt_seconds = 2.2, .ms_level = 2, .precursor_mz = 600.2, .mz = mz_ms2_b[0..], .intensity = intensity_ms2_b[0..] },
    };

    const encoded = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, &input, .{ .block_options = .{ .mode = .lossless }, .block_size = 2 });
    defer std.testing.allocator.free(encoded);

    const inspection = try codec.inspectAlloc(std.testing.allocator, encoded);
    defer codec.freeInspection(std.testing.allocator, inspection);

    try std.testing.expectEqual(@as(u32, 3), inspection.header.spectrum_count);
    try std.testing.expectEqual(@as(u32, 2), inspection.header.block_count);
    try std.testing.expectEqual(@as(usize, 1), inspection.ms1_block_count);
    try std.testing.expectEqual(@as(usize, 1), inspection.ms2_block_count);

    const decoded = try codec.decodeFileAlloc(std.testing.io, std.testing.allocator, encoded, .{});
    defer binary_reader.freeSpectra(std.testing.allocator, decoded);

    try std.testing.expectEqual(@as(usize, 3), decoded.len);

    try std.testing.expectEqual(@as(u32, 20), decoded[0].scan_id);
    try std.testing.expectEqual(@as(u8, 2), decoded[0].ms_level);
    try std.testing.expectEqualSlices(f64, mz_ms2_a[0..], decoded[0].mz);

    try std.testing.expectEqual(@as(u32, 10), decoded[1].scan_id);
    try std.testing.expectEqual(@as(u8, 1), decoded[1].ms_level);
    try std.testing.expectEqualSlices(f64, mz_ms1[0..], decoded[1].mz);

    try std.testing.expectEqual(@as(u32, 21), decoded[2].scan_id);
    try std.testing.expectEqual(@as(u8, 2), decoded[2].ms_level);
    try std.testing.expectEqualSlices(f64, mz_ms2_b[0..], decoded[2].mz);

    try expectLosslessRoundTrip(&input, decoded);
}

test "codec lossless round-trip preserves order and spectra across many interleaved blocks" {
    const empty_mz = [_]f64{};
    const empty_intensity = [_]f32{};
    // All m/z values are f32-exact so the round-trip is bit-exact.
    var mz_a = [_]f64{ 400.0, 400.125 };
    var intensity_a = [_]f32{ 10.0, 11.0 };
    var mz_b = [_]f64{100.0};
    var intensity_b = [_]f32{1.0};
    var mz_c = [_]f64{ 500.125, 500.25, 500.375 };
    var intensity_c = [_]f32{ 3.0, 4.0, 5.0 };
    var mz_d = [_]f64{ 200.0, 200.25, 201.0 };
    var intensity_d = [_]f32{ 6.0, 7.0, 8.0 };
    var mz_e = [_]f64{ 600.0, 600.25, 601.0, 602.5 };
    var intensity_e = [_]f32{ 0.5, 2.5, 25.0, 250.0 };
    var mz_f = [_]f64{300.0};
    var intensity_f = [_]f32{9.0};

    const input = [_]binary_reader.RawSpectrum{
        .{ .scan_id = 20, .rt_seconds = 2.0, .ms_level = 2, .precursor_mz = 600.1, .mz = mz_a[0..], .intensity = intensity_a[0..] },
        .{ .scan_id = 10, .rt_seconds = 1.0, .ms_level = 1, .precursor_mz = 0.0, .mz = empty_mz[0..], .intensity = empty_intensity[0..] },
        .{ .scan_id = 21, .rt_seconds = 2.1, .ms_level = 2, .precursor_mz = 600.2, .mz = mz_c[0..], .intensity = intensity_c[0..] },
        .{ .scan_id = 11, .rt_seconds = 1.1, .ms_level = 1, .precursor_mz = 0.0, .mz = mz_b[0..], .intensity = intensity_b[0..] },
        .{ .scan_id = 22, .rt_seconds = 2.2, .ms_level = 2, .precursor_mz = 600.3, .mz = mz_e[0..], .intensity = intensity_e[0..] },
        .{ .scan_id = 12, .rt_seconds = 1.2, .ms_level = 1, .precursor_mz = 0.0, .mz = mz_d[0..], .intensity = intensity_d[0..] },
        .{ .scan_id = 23, .rt_seconds = 2.3, .ms_level = 2, .precursor_mz = 600.4, .mz = empty_mz[0..], .intensity = empty_intensity[0..] },
        .{ .scan_id = 13, .rt_seconds = 1.3, .ms_level = 1, .precursor_mz = 0.0, .mz = mz_f[0..], .intensity = intensity_f[0..] },
    };

    const encoded = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, &input, .{ .block_options = .{ .mode = .lossless }, .block_size = 2 });
    defer std.testing.allocator.free(encoded);

    const inspection = try codec.inspectAlloc(std.testing.allocator, encoded);
    defer codec.freeInspection(std.testing.allocator, inspection);

    try std.testing.expectEqual(@as(u32, 8), inspection.header.spectrum_count);
    try std.testing.expectEqual(@as(u32, 4), inspection.header.block_count);
    try std.testing.expectEqual(@as(usize, 2), inspection.ms1_block_count);
    try std.testing.expectEqual(@as(usize, 2), inspection.ms2_block_count);

    const decoded = try codec.decodeFileAlloc(std.testing.io, std.testing.allocator, encoded, .{});
    defer binary_reader.freeSpectra(std.testing.allocator, decoded);

    try std.testing.expectEqual(@as(usize, input.len), decoded.len);
    inline for (input, 0..) |expected, idx| {
        try std.testing.expectEqual(expected.scan_id, decoded[idx].scan_id);
        try std.testing.expectEqual(expected.ms_level, decoded[idx].ms_level);
    }
    try expectLosslessRoundTrip(&input, decoded);
}

test "[failure] - [spectrum order]: every reader refuses a place used twice or outside the dump" {
    var mz = [_]f64{400.0};
    var intensity = [_]f32{10.5};
    const input = [_]binary_reader.RawSpectrum{
        .{ .scan_id = 20, .rt_seconds = 2.0, .ms_level = 2, .precursor_mz = 600.1, .mz = &mz, .intensity = &intensity },
        .{ .scan_id = 10, .rt_seconds = 1.0, .ms_level = 1, .precursor_mz = 0.0, .mz = &mz, .intensity = &intensity },
    };
    const encoded = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, &input, .{});
    defer std.testing.allocator.free(encoded);
    const inspection = try codec.inspectAlloc(std.testing.allocator, encoded);
    defer codec.freeInspection(std.testing.allocator, inspection);
    const second = encoded[inspection.blocks[1].offset..];

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const input_path = try tmpPath(std.testing.allocator, &tmp, "input.mzarc");
    defer std.testing.allocator.free(input_path);
    const output_path = try tmpPath(std.testing.allocator, &tmp, "output.bin");
    defer std.testing.allocator.free(output_path);
    // The MS1 spectrum comes first and stands at 1, the MS2 spectrum at 0.
    for ([_]u32{ 0, 1, 2, std.math.maxInt(u32) }) |place| {
        // The place follows the tag of a stored chunk, the payload's first.
        std.mem.writeInt(u32, second[block.header_len + 1 ..][0..4], place, .little);
        resealBlock(second);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input.mzarc", .data = encoded });
        if (place == 0) {
            const decoded = try codec.decodeFileAlloc(std.testing.io, std.testing.allocator, encoded, .{});
            defer binary_reader.freeSpectra(std.testing.allocator, decoded);
            try expectLosslessRoundTrip(&input, decoded);
            continue;
        }
        try std.testing.expectError(error.InvalidSpectrumIndex, codec.inspectAlloc(std.testing.allocator, encoded));
        try std.testing.expectError(error.InvalidSpectrumIndex, codec.decodeFileAlloc(std.testing.io, std.testing.allocator, encoded, .{}));
        try std.testing.expectError(error.InvalidSpectrumIndex, codec.decodeToDumpFile(std.testing.io, std.testing.allocator, input_path, output_path, .{}));
    }
}

test "[failure] - [.mzarc totals]: rejects spectrum counts that disagree with blocks" {
    var mz_a = [_]f64{100.00000125};
    var intensity_a = [_]f32{1.0};
    var mz_b = [_]f64{200.00000125};
    var intensity_b = [_]f32{2.0};
    const input = [_]binary_reader.RawSpectrum{
        .{ .scan_id = 10, .rt_seconds = 1.0, .ms_level = 1, .precursor_mz = 0.0, .mz = mz_a[0..], .intensity = intensity_a[0..] },
        .{ .scan_id = 11, .rt_seconds = 2.0, .ms_level = 1, .precursor_mz = 0.0, .mz = mz_b[0..], .intensity = intensity_b[0..] },
    };

    const encoded = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, &input, .{ .block_options = .{ .mode = .lossless }, .block_size = 4 });
    defer std.testing.allocator.free(encoded);

    const blocks = encoded[codec.header_len..];

    var inflated: std.ArrayList(u8) = .empty;
    defer inflated.deinit(std.testing.allocator);
    try inflated.appendSlice(std.testing.allocator, encoded[0..codec.header_len]);
    std.mem.writeInt(u32, inflated.items[16..20], 3, .little);
    try inflated.appendSlice(std.testing.allocator, blocks);
    try std.testing.expectError(error.FileCountMismatch, codec.decodeFileAlloc(std.testing.io, std.testing.allocator, inflated.items, .{}));

    var deflated: std.ArrayList(u8) = .empty;
    defer deflated.deinit(std.testing.allocator);
    try deflated.appendSlice(std.testing.allocator, encoded[0..codec.header_len]);
    std.mem.writeInt(u32, deflated.items[16..20], 1, .little);
    try deflated.appendSlice(std.testing.allocator, blocks);
    try std.testing.expectError(error.FileCountMismatch, codec.decodeFileAlloc(std.testing.io, std.testing.allocator, deflated.items, .{}));
}

test "[failure] - [.mzarc reader]: rejects invalid metadata and trailing data" {
    var mz = [_]f64{ 400.00000125, 401.00000375 };
    var intensity = [_]f32{ 10.0, 11.0 };
    const input = [_]binary_reader.RawSpectrum{
        .{ .scan_id = 20, .rt_seconds = 2.0, .ms_level = 2, .precursor_mz = 600.1, .mz = mz[0..], .intensity = intensity[0..] },
    };

    const encoded = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, &input, .{ .block_options = .{ .mode = .lossless }, .block_size = 1 });
    defer std.testing.allocator.free(encoded);

    const bad_magic = try std.testing.allocator.dupe(u8, encoded);
    defer std.testing.allocator.free(bad_magic);
    bad_magic[0] = 'B';
    try std.testing.expectError(error.InvalidMagic, codec.inspectAlloc(std.testing.allocator, bad_magic));

    const bad_version = try std.testing.allocator.dupe(u8, encoded);
    defer std.testing.allocator.free(bad_version);
    std.mem.writeInt(u16, bad_version[4..6], codec.version_major + 1, .little);
    try std.testing.expectError(error.UnsupportedVersion, codec.inspectAlloc(std.testing.allocator, bad_version));

    const future_minor = try std.testing.allocator.dupe(u8, encoded);
    defer std.testing.allocator.free(future_minor);
    std.mem.writeInt(u16, future_minor[6..8], codec.version_minor + 1, .little);
    try std.testing.expectError(error.UnsupportedVersion, codec.inspectAlloc(std.testing.allocator, future_minor));

    const with_trailing = try std.testing.allocator.alloc(u8, encoded.len + 1);
    defer std.testing.allocator.free(with_trailing);
    @memcpy(with_trailing[0..encoded.len], encoded);
    with_trailing[encoded.len] = 0;
    try std.testing.expectError(error.TrailingFileData, codec.inspectAlloc(std.testing.allocator, with_trailing));

    const bad_ms_level = try std.testing.allocator.dupe(u8, encoded);
    defer std.testing.allocator.free(bad_ms_level);
    bad_ms_level[codec.header_len + 2] = 3;
    try std.testing.expectError(error.UnsupportedMsLevel, codec.inspectAlloc(std.testing.allocator, bad_ms_level));
}

test "[failure] - [.mzarc header fields]: rejects reserved and inconsistent values" {
    var mz = [_]f64{100.0};
    var intensity = [_]f32{1.0};
    const input = [_]binary_reader.RawSpectrum{
        .{ .scan_id = 1, .rt_seconds = 1.0, .ms_level = 2, .precursor_mz = 500.0, .mz = &mz, .intensity = &intensity },
        .{ .scan_id = 2, .rt_seconds = 2.0, .ms_level = 2, .precursor_mz = 501.0, .mz = &mz, .intensity = &intensity },
    };
    const encoded = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, &input, .{
        .block_size = 2,
    });
    defer std.testing.allocator.free(encoded);

    const unknown_flags = try std.testing.allocator.dupe(u8, encoded);
    defer std.testing.allocator.free(unknown_flags);
    const flags = std.mem.readInt(u32, unknown_flags[8..12], .little);
    std.mem.writeInt(u32, unknown_flags[8..12], flags | (@as(u32, 1) << 31), .little);
    try std.testing.expectError(
        error.UnsupportedFileFlags,
        codec.inspectAlloc(std.testing.allocator, unknown_flags),
    );

    const other_layout = try std.testing.allocator.dupe(u8, encoded);
    defer std.testing.allocator.free(other_layout);
    std.mem.writeInt(u16, other_layout[14..16], codec.block_layout + 1, .little);
    try std.testing.expectError(
        error.UnsupportedBlockLayout,
        codec.inspectAlloc(std.testing.allocator, other_layout),
    );
    // Releases up to 0.5.0 left the field at zero.
    std.mem.writeInt(u16, other_layout[14..16], 0, .little);
    try std.testing.expectError(
        error.ArchiveFromEarlierVersion,
        codec.inspectAlloc(std.testing.allocator, other_layout),
    );

    const wrong_contents = try std.testing.allocator.dupe(u8, encoded);
    defer std.testing.allocator.free(wrong_contents);
    std.mem.writeInt(u32, wrong_contents[8..12], flags & ~codec.flag_contains_ms2, .little);
    try std.testing.expectError(
        error.FileFlagsMismatch,
        codec.inspectAlloc(std.testing.allocator, wrong_contents),
    );

    intensity[0] = 1.5;
    const wrong_mode = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, &input, .{
        .block_options = .{ .mode = .lossy },
    });
    defer std.testing.allocator.free(wrong_mode);
    std.mem.writeInt(u32, wrong_mode[8..12], flags, .little);
    try std.testing.expectError(
        error.FileFlagsMismatch,
        codec.inspectAlloc(std.testing.allocator, wrong_mode),
    );

    // Blocks of three spectra and of one, in a file that allows two or one.
    const four = [_]binary_reader.RawSpectrum{ input[0], input[1], input[0], input[1] };
    const too_small_block_size = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, &four, .{ .block_size = 3 });
    defer std.testing.allocator.free(too_small_block_size);
    std.mem.writeInt(u16, too_small_block_size[12..14], 2, .little);
    try std.testing.expectError(
        error.InvalidBlockSize,
        codec.inspectAlloc(std.testing.allocator, too_small_block_size),
    );
    std.mem.writeInt(u16, too_small_block_size[12..14], 1, .little);
    try std.testing.expectError(
        error.BlockCountMismatch,
        codec.inspectAlloc(std.testing.allocator, too_small_block_size),
    );
}

test "[failure] - [.mzarc inspector]: verifies block checksums" {
    var mz = [_]f64{100.0};
    var intensity = [_]f32{1.0};
    const input = [_]binary_reader.RawSpectrum{.{
        .scan_id = 1,
        .rt_seconds = 1.0,
        .ms_level = 1,
        .precursor_mz = 0.0,
        .mz = &mz,
        .intensity = &intensity,
    }};
    const encoded = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, &input, .{});
    defer std.testing.allocator.free(encoded);
    const corrupted = try std.testing.allocator.dupe(u8, encoded);
    defer std.testing.allocator.free(corrupted);
    corrupted[corrupted.len - 1] ^= 1;

    try std.testing.expectError(
        error.ChecksumMismatch,
        codec.inspectAlloc(std.testing.allocator, corrupted),
    );
}

test "[failure] - [.mzarc inspector]: rejects malformed encoded values" {
    var archive = KNOWN_MZARC;
    const known_block = archive[codec.header_len..];
    // The upper two planes of the first m/z, as the zigzag form of an infinite f32.
    known_block[block.header_len + 52] = 0x00;
    known_block[block.header_len + 54] = 0xff;
    resealBlock(known_block);
    try std.testing.expectError(error.InvalidMz, codec.inspectAlloc(std.testing.allocator, &archive));
}

test "[failure] - [.mzarc reader]: rejects file counts before allocation" {
    var mz = [_]f64{100.0};
    var intensity = [_]f32{1.0};
    const input = [_]binary_reader.RawSpectrum{.{
        .scan_id = 1,
        .rt_seconds = 1.0,
        .ms_level = 2,
        .precursor_mz = 500.0,
        .mz = &mz,
        .intensity = &intensity,
    }};
    const encoded = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, &input, .{});
    defer std.testing.allocator.free(encoded);

    const too_many_spectra = try std.testing.allocator.dupe(u8, encoded);
    defer std.testing.allocator.free(too_many_spectra);
    std.mem.writeInt(u32, too_many_spectra[16..20], codec.MAX_FILE_SPECTRA + 1, .little);
    try std.testing.expectError(
        error.FileResourceLimit,
        codec.inspectAlloc(std.testing.failing_allocator, too_many_spectra),
    );

    const too_many_blocks = try std.testing.allocator.dupe(u8, encoded);
    defer std.testing.allocator.free(too_many_blocks);
    std.mem.writeInt(u32, too_many_blocks[20..24], codec.MAX_FILE_BLOCKS + 1, .little);
    try std.testing.expectError(
        error.FileResourceLimit,
        codec.inspectAlloc(std.testing.failing_allocator, too_many_blocks),
    );

    const more_blocks_than_spectra = try std.testing.allocator.dupe(u8, encoded);
    defer std.testing.allocator.free(more_blocks_than_spectra);
    std.mem.writeInt(u32, more_blocks_than_spectra[20..24], 2, .little);
    try std.testing.expectError(
        error.BlockCountMismatch,
        codec.inspectAlloc(std.testing.failing_allocator, more_blocks_than_spectra),
    );

    const no_blocks = try std.testing.allocator.dupe(u8, encoded);
    defer std.testing.allocator.free(no_blocks);
    std.mem.writeInt(u32, no_blocks[20..24], 0, .little);
    try std.testing.expectError(
        error.BlockCountMismatch,
        codec.inspectAlloc(std.testing.failing_allocator, no_blocks),
    );

    const impossible_peaks = try std.testing.allocator.dupe(u8, encoded);
    defer std.testing.allocator.free(impossible_peaks);
    std.mem.writeInt(u64, impossible_peaks[24..32], block.max_block_peaks + 1, .little);
    try std.testing.expectError(
        error.FileResourceLimit,
        codec.inspectAlloc(std.testing.failing_allocator, impossible_peaks),
    );
}

test "[failure] - [.mzarc reader]: rejects declared totals that disagree with blocks" {
    var mz = [_]f64{100.0};
    var intensity = [_]f32{1.0};
    const input = [_]binary_reader.RawSpectrum{.{
        .scan_id = 1,
        .rt_seconds = 1.0,
        .ms_level = 2,
        .precursor_mz = 500.0,
        .mz = &mz,
        .intensity = &intensity,
    }};
    const encoded = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, &input, .{});
    defer std.testing.allocator.free(encoded);

    const wrong_peaks = try std.testing.allocator.dupe(u8, encoded);
    defer std.testing.allocator.free(wrong_peaks);
    std.mem.writeInt(u64, wrong_peaks[24..32], 2, .little);
    try std.testing.expectError(
        error.FileCountMismatch,
        codec.inspectAlloc(std.testing.allocator, wrong_peaks),
    );
}

test "[integration] - [.mzarc writer]: writes format 1.0 in both modes" {
    var mz = [_]f64{ 123.0, 124.0 };
    var intensity = [_]f32{ 10.0, 11.0 };
    const input = [_]binary_reader.RawSpectrum{
        .{ .scan_id = 1, .rt_seconds = 1.0, .ms_level = 2, .precursor_mz = 600.0, .mz = mz[0..], .intensity = intensity[0..] },
    };

    const lossless = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, &input, .{ .block_options = .{ .mode = .lossless }, .block_size = 1 });
    defer std.testing.allocator.free(lossless);
    const lossy = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, &input, .{ .block_options = .{ .mode = .lossy }, .block_size = 1 });
    defer std.testing.allocator.free(lossy);

    const lossless_insp = try codec.inspectAlloc(std.testing.allocator, lossless);
    defer codec.freeInspection(std.testing.allocator, lossless_insp);
    const lossy_insp = try codec.inspectAlloc(std.testing.allocator, lossy);
    defer codec.freeInspection(std.testing.allocator, lossy_insp);

    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, lossless[4..6], .little));
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, lossless[6..8], .little));
    try std.testing.expectEqual(@as(u16, 1), lossless_insp.header.version_major);
    try std.testing.expectEqual(@as(u16, 0), lossless_insp.header.version_minor);
    try std.testing.expectEqual(@as(u16, 1), lossy_insp.header.version_major);
    try std.testing.expectEqual(@as(u16, 0), lossy_insp.header.version_minor);
    try std.testing.expect((lossless_insp.header.flags & codec.flag_lossless) != 0);
    try std.testing.expect((lossy_insp.header.flags & codec.flag_lossless) == 0);
}

test "codec inspect rejects a missing block and a truncated one" {
    var mz_ms2 = [_]f64{ 400.00000125, 401.00000375 };
    var intensity_ms2 = [_]f32{ 10.0, 11.0 };
    var mz_ms1 = [_]f64{100.00000125};
    var intensity_ms1 = [_]f32{1.0};
    const input = [_]binary_reader.RawSpectrum{
        .{ .scan_id = 20, .rt_seconds = 2.0, .ms_level = 2, .precursor_mz = 600.1, .mz = mz_ms2[0..], .intensity = intensity_ms2[0..] },
        .{ .scan_id = 10, .rt_seconds = 1.0, .ms_level = 1, .precursor_mz = 0.0, .mz = mz_ms1[0..], .intensity = intensity_ms1[0..] },
    };

    const encoded = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, &input, .{ .block_options = .{ .mode = .lossless }, .block_size = 1 });
    defer std.testing.allocator.free(encoded);

    try std.testing.expectError(
        error.UnexpectedEndOfStream,
        codec.inspectAlloc(std.testing.allocator, encoded[0..codec.header_len]),
    );

    try std.testing.expectError(
        error.UnexpectedEndOfStream,
        codec.inspectAlloc(std.testing.allocator, encoded[0 .. encoded.len - 1]),
    );
}

test "[property] - [lossless codec]: preserves exact m/z across many spectra" {
    var corpus = try makeSyntheticCorpus(std.testing.allocator, 24);
    defer corpus.deinit();

    const encoded = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, corpus.spectra, .{ .block_options = .{ .mode = .lossless }, .block_size = 3 });
    defer std.testing.allocator.free(encoded);

    const decoded = try codec.decodeFileAlloc(std.testing.io, std.testing.allocator, encoded, .{});
    defer binary_reader.freeSpectra(std.testing.allocator, decoded);

    try std.testing.expectEqual(corpus.spectra.len, decoded.len);
    try expectLosslessRoundTrip(corpus.spectra, decoded);
}

test "[property] - [lossless codec]: preserves exact m/z and byte accounting" {
    var corpus = try makePseudoRandomCorpus(std.testing.allocator, 0x5eed_c0de, 257, 33);
    defer corpus.deinit();

    const encoded = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, corpus.spectra, .{ .block_options = .{ .mode = .lossless }, .block_size = 7 });
    defer std.testing.allocator.free(encoded);

    const inspection = try codec.inspectAlloc(std.testing.allocator, encoded);
    defer codec.freeInspection(std.testing.allocator, inspection);
    try expectByteBreakdownSums(inspection, encoded.len);

    const decoded = try codec.decodeFileAlloc(std.testing.io, std.testing.allocator, encoded, .{});
    defer binary_reader.freeSpectra(std.testing.allocator, decoded);

    try std.testing.expectEqual(corpus.spectra.len, decoded.len);
    try expectLosslessRoundTrip(corpus.spectra, decoded);
}

test "codec lossy synthetic corpus preserves order while bounding m/z and intensity error" {
    var corpus = try makeSyntheticCorpus(std.testing.allocator, 18);
    defer corpus.deinit();

    const encoded = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, corpus.spectra, .{ .block_options = .{ .mode = .lossy, .intensity_quant = 4096 }, .block_size = 4 });
    defer std.testing.allocator.free(encoded);

    const decoded = try codec.decodeFileAlloc(std.testing.io, std.testing.allocator, encoded, .{});
    defer binary_reader.freeSpectra(std.testing.allocator, decoded);

    try std.testing.expectEqual(corpus.spectra.len, decoded.len);
    const mz_tolerance = 1.1 / 500_000.0;
    for (corpus.spectra, decoded) |expected, actual| {
        try std.testing.expectEqual(expected.scan_id, actual.scan_id);
        try std.testing.expectEqual(expected.ms_level, actual.ms_level);
        try std.testing.expectEqual(expected.rt_seconds, actual.rt_seconds);
        try std.testing.expectEqual(expected.precursor_mz, actual.precursor_mz);
        try std.testing.expectEqual(expected.mz.len, actual.mz.len);
        for (expected.mz, actual.mz) |expected_mz, actual_mz| {
            try std.testing.expectApproxEqAbs(expected_mz, actual_mz, mz_tolerance);
        }
        try std.testing.expectEqual(expected.intensity.len, actual.intensity.len);
        for (expected.intensity, actual.intensity) |expected_i, actual_i| {
            if (expected_i == 0.0) {
                try std.testing.expectEqual(@as(f32, 0.0), actual_i);
            } else {
                try std.testing.expectApproxEqRel(expected_i, actual_i, 0.02);
            }
        }
    }
}

test "codec lossy pseudo-random corpus keeps order, bounds error, and accounts for every byte" {
    var corpus = try makePseudoRandomCorpus(std.testing.allocator, 0x0dd_cafe, 193, 29);
    defer corpus.deinit();

    const encoded = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, corpus.spectra, .{ .block_options = .{ .mode = .lossy, .intensity_quant = 4096 }, .block_size = 9 });
    defer std.testing.allocator.free(encoded);

    const inspection = try codec.inspectAlloc(std.testing.allocator, encoded);
    defer codec.freeInspection(std.testing.allocator, inspection);
    try expectByteBreakdownSums(inspection, encoded.len);

    const decoded = try codec.decodeFileAlloc(std.testing.io, std.testing.allocator, encoded, .{});
    defer binary_reader.freeSpectra(std.testing.allocator, decoded);

    const mz_tolerance = 1.1 / 500_000.0;
    for (corpus.spectra, decoded) |expected, actual| {
        try std.testing.expectEqual(expected.scan_id, actual.scan_id);
        try std.testing.expectEqual(expected.ms_level, actual.ms_level);
        try std.testing.expectEqual(expected.rt_seconds, actual.rt_seconds);
        try std.testing.expectEqual(expected.precursor_mz, actual.precursor_mz);
        try std.testing.expectEqual(expected.mz.len, actual.mz.len);
        try std.testing.expectEqual(expected.intensity.len, actual.intensity.len);

        for (expected.mz, actual.mz) |expected_mz, actual_mz| {
            try std.testing.expectApproxEqAbs(expected_mz, actual_mz, mz_tolerance);
        }
        for (expected.intensity, actual.intensity) |expected_i, actual_i| {
            if (expected_i == 0.0) {
                try std.testing.expectEqual(@as(f32, 0.0), actual_i);
            } else {
                try std.testing.expectApproxEqRel(expected_i, actual_i, 0.02);
            }
        }
    }
}

test "codec lossy round-trip keeps counts and flags consistent" {
    var mz_ms1 = [_]f64{ 100.0, 100.5, 101.25 };
    var intensity_ms1 = [_]f32{ 0.5, 10.0, 100.0 };
    var mz_ms2 = [_]f64{ 400.0, 401.0 };
    var intensity_ms2 = [_]f32{ 5.0, 25.0 };

    const input = [_]binary_reader.RawSpectrum{
        .{ .scan_id = 1, .rt_seconds = 1.0, .ms_level = 1, .precursor_mz = 0.0, .mz = mz_ms1[0..], .intensity = intensity_ms1[0..] },
        .{ .scan_id = 2, .rt_seconds = 2.0, .ms_level = 2, .precursor_mz = 500.0, .mz = mz_ms2[0..], .intensity = intensity_ms2[0..] },
    };

    const encoded = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, &input, .{ .block_options = .{ .mode = .lossy, .intensity_quant = 4096 }, .block_size = 128 });
    defer std.testing.allocator.free(encoded);

    const inspection = try codec.inspectAlloc(std.testing.allocator, encoded);
    defer codec.freeInspection(std.testing.allocator, inspection);

    try std.testing.expectEqual(@as(u16, 128), inspection.header.block_size);
    try std.testing.expect((inspection.header.flags & codec.flag_lossless) == 0);
    try std.testing.expect((inspection.header.flags & codec.flag_contains_ms1) != 0);
    try std.testing.expect((inspection.header.flags & codec.flag_contains_ms2) != 0);
    try std.testing.expectEqual(@as(u64, 5), inspection.header.total_peaks);
}

test "[failure] - [codec block size]: rejects zero and values above the fixed limit" {
    var mz = [_]f64{100.0};
    var intensity = [_]f32{1.0};
    const input = [_]binary_reader.RawSpectrum{
        .{ .scan_id = 1, .rt_seconds = 1.0, .ms_level = 1, .precursor_mz = 0.0, .mz = mz[0..], .intensity = intensity[0..] },
    };

    try std.testing.expectError(error.InvalidBlockSize, codec.encodeFileAlloc(std.testing.io, std.testing.allocator, &input, .{ .block_size = 0 }));
    try std.testing.expectError(
        error.InvalidBlockSize,
        codec.encodeFileAlloc(std.testing.io, std.testing.allocator, &input, .{ .block_size = block.max_block_spectra + 1 }),
    );
}

test "[integration] - [codec file path]: matches allocating path for format 1.0" {
    var corpus = try makeSyntheticCorpus(std.testing.allocator, 24);
    defer corpus.deinit();
    const dump = try binary_reader.writeDumpAlloc(std.testing.allocator, corpus.spectra);
    defer std.testing.allocator.free(dump);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input.bin", .data = dump });
    const input_path = try tmpPath(std.testing.allocator, &tmp, "input.bin");
    defer std.testing.allocator.free(input_path);
    const archive_path = try tmpPath(std.testing.allocator, &tmp, "output.mzarc");
    defer std.testing.allocator.free(archive_path);
    const dump_path = try tmpPath(std.testing.allocator, &tmp, "decoded.bin");
    defer std.testing.allocator.free(dump_path);

    const options: codec.EncodeOptions = .{ .block_options = .{ .mode = .lossless }, .block_size = 3 };
    const expected_archive = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, corpus.spectra, options);
    defer std.testing.allocator.free(expected_archive);
    try codec.encodeDumpFile(std.testing.io, std.testing.allocator, input_path, archive_path, options);
    const actual_archive = try codec.readFileAlloc(std.testing.io, archive_path, std.testing.allocator);
    defer std.testing.allocator.free(actual_archive);
    try std.testing.expectEqualSlices(u8, expected_archive, actual_archive);

    const expected_spectra = try codec.decodeFileAlloc(std.testing.io, std.testing.allocator, expected_archive, .{});
    defer binary_reader.freeSpectra(std.testing.allocator, expected_spectra);
    const expected_dump = try binary_reader.writeDumpAlloc(std.testing.allocator, expected_spectra);
    defer std.testing.allocator.free(expected_dump);
    try codec.decodeToDumpFile(std.testing.io, std.testing.allocator, archive_path, dump_path, .{});
    const actual_dump = try codec.readFileAlloc(std.testing.io, dump_path, std.testing.allocator);
    defer std.testing.allocator.free(actual_dump);
    try std.testing.expectEqualSlices(u8, expected_dump, actual_dump);
}

test "[integration] - [.mzarc writer]: emits deterministic bytes" {
    var corpus = try makeSyntheticCorpus(std.testing.allocator, 24);
    defer corpus.deinit();
    const dump = try binary_reader.writeDumpAlloc(std.testing.allocator, corpus.spectra);
    defer std.testing.allocator.free(dump);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input.bin", .data = dump });
    const input_path = try tmpPath(std.testing.allocator, &tmp, "input.bin");
    defer std.testing.allocator.free(input_path);
    const first_path = try tmpPath(std.testing.allocator, &tmp, "first.mzarc");
    defer std.testing.allocator.free(first_path);
    const second_path = try tmpPath(std.testing.allocator, &tmp, "second.mzarc");
    defer std.testing.allocator.free(second_path);

    const options: codec.EncodeOptions = .{
        .block_options = .{ .mode = .lossless },
        .block_size = 3,
    };
    try codec.encodeDumpFile(std.testing.io, std.testing.allocator, input_path, first_path, options);
    try codec.encodeDumpFile(std.testing.io, std.testing.allocator, input_path, second_path, options);
    const first = try codec.readFileAlloc(std.testing.io, first_path, std.testing.allocator);
    defer std.testing.allocator.free(first);
    const second = try codec.readFileAlloc(std.testing.io, second_path, std.testing.allocator);
    defer std.testing.allocator.free(second);

    try std.testing.expectEqualSlices(u8, first, second);
}

test "[integration] - [codec file path]: preserves payloads across reader refill boundaries" {
    const peak_count = 2049;
    const mz = try std.testing.allocator.alloc(f64, peak_count);
    defer std.testing.allocator.free(mz);
    const intensity = try std.testing.allocator.alloc(f32, peak_count);
    defer std.testing.allocator.free(intensity);
    for (mz, intensity, 0..) |*mz_value, *intensity_value, idx| {
        mz_value.* = 100.0 + @as(f64, @floatFromInt(idx)) * 0.125;
        intensity_value.* = @floatFromInt(idx % 1024);
    }
    const spectra = [_]binary_reader.RawSpectrum{.{
        .scan_id = 1,
        .rt_seconds = 1.0,
        .ms_level = 2,
        .precursor_mz = 500.0,
        .mz = mz,
        .intensity = intensity,
    }};
    const dump = try binary_reader.writeDumpAlloc(std.testing.allocator, &spectra);
    defer std.testing.allocator.free(dump);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input.bin", .data = dump });
    const input_path = try tmpPath(std.testing.allocator, &tmp, "input.bin");
    defer std.testing.allocator.free(input_path);
    const archive_path = try tmpPath(std.testing.allocator, &tmp, "output.mzarc");
    defer std.testing.allocator.free(archive_path);
    const dump_path = try tmpPath(std.testing.allocator, &tmp, "decoded.bin");
    defer std.testing.allocator.free(dump_path);

    const options: codec.EncodeOptions = .{
        .block_options = .{ .mode = .lossless },
        .block_size = 1,
    };
    const expected_archive = try codec.encodeFileAlloc(
        std.testing.io,
        std.testing.allocator,
        &spectra,
        options,
    );
    defer std.testing.allocator.free(expected_archive);
    try codec.encodeDumpFile(std.testing.io, std.testing.allocator, input_path, archive_path, options);
    const actual_archive = try codec.readFileAlloc(std.testing.io, archive_path, std.testing.allocator);
    defer std.testing.allocator.free(actual_archive);
    try std.testing.expectEqualSlices(u8, expected_archive, actual_archive);

    try codec.decodeToDumpFile(std.testing.io, std.testing.allocator, archive_path, dump_path, .{});
    const actual_dump = try codec.readFileAlloc(std.testing.io, dump_path, std.testing.allocator);
    defer std.testing.allocator.free(actual_dump);
    try std.testing.expectEqualSlices(u8, dump, actual_dump);
}

test "[integration] - [lossless Dump V1]: preserves every accepted record byte" {
    var mz_a = [_]f64{ 100.0, 101.0 };
    var intensity_a = [_]f32{
        @bitCast(@as(u32, 0x8000_0000)),
        @bitCast(@as(u32, 0x7fc0_1234)),
    };
    var mz_b = [_]f64{200.0000000001};
    var intensity_b = [_]f32{@bitCast(@as(u32, 0xff80_0000))};
    const spectra = [_]binary_reader.RawSpectrum{
        .{
            .scan_id = 1,
            .rt_seconds = -0.0,
            .ms_level = 2,
            .precursor_mz = @bitCast(@as(u64, 0x7ff8_0000_0000_1234)),
            .mz = &mz_a,
            .intensity = &intensity_a,
        },
        .{
            .scan_id = std.math.maxInt(u32),
            .rt_seconds = 0.0,
            .ms_level = 2,
            .precursor_mz = @bitCast(@as(u64, 0x8000_0000_0000_0000)),
            .mz = &mz_b,
            .intensity = &intensity_b,
        },
    };
    const dump = try binary_reader.writeDumpAlloc(std.testing.allocator, &spectra);
    defer std.testing.allocator.free(dump);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input.bin", .data = dump });
    const input_path = try tmpPath(std.testing.allocator, &tmp, "input.bin");
    defer std.testing.allocator.free(input_path);
    const archive_path = try tmpPath(std.testing.allocator, &tmp, "output.mzarc");
    defer std.testing.allocator.free(archive_path);
    const output_path = try tmpPath(std.testing.allocator, &tmp, "output.bin");
    defer std.testing.allocator.free(output_path);

    try codec.encodeDumpFile(std.testing.io, std.testing.allocator, input_path, archive_path, .{});
    try codec.decodeToDumpFile(std.testing.io, std.testing.allocator, archive_path, output_path, .{});
    try expectFileContents(output_path, dump);
}

test "[integration] - [codec file path]: puts each spectrum where its block says" {
    var corpus = try makeSyntheticCorpus(std.testing.allocator, 200);
    defer corpus.deinit();
    const ordered = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, corpus.spectra, .{});
    defer std.testing.allocator.free(ordered);

    // An archive of the same spectra in blocks of 30, at places in no order. 77 and 200 share no
    // factor, so each place is used once.
    var archive: std.ArrayList(u8) = .empty;
    defer archive.deinit(std.testing.allocator);
    try archive.appendSlice(std.testing.allocator, ordered[0..codec.header_len]);
    var encoder: block.Encoder = try .init(std.testing.allocator);
    defer encoder.deinit();
    const moved = try std.testing.allocator.alloc(binary_reader.RawSpectrum, corpus.spectra.len);
    defer std.testing.allocator.free(moved);
    var block_count: u32 = 0;
    for ([_]u8{ 2, 1 }) |level| {
        var spectra: [30]binary_reader.RawSpectrum = undefined;
        var indices: [30]u32 = undefined;
        var used: usize = 0;
        for (corpus.spectra, 0..) |spectrum, i| {
            if (spectrum.ms_level == level) {
                indices[used] = @intCast((i * 77 + 5) % corpus.spectra.len);
                spectra[used] = spectrum;
                moved[indices[used]] = spectrum;
                used += 1;
            }
            if (used == spectra.len or (used != 0 and i + 1 == corpus.spectra.len)) {
                const encoded = try encoder.encode(spectra[0..used], indices[0..used], .{});
                try archive.appendSlice(std.testing.allocator, encoded.bytes);
                block_count += 1;
                used = 0;
            }
        }
    }
    std.mem.writeInt(u32, archive.items[20..24], block_count, .little);

    const decoded = try codec.decodeFileAlloc(std.testing.io, std.testing.allocator, archive.items, .{});
    defer binary_reader.freeSpectra(std.testing.allocator, decoded);
    try expectLosslessRoundTrip(moved, decoded);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input.mzarc", .data = archive.items });
    const input_path = try tmpPath(std.testing.allocator, &tmp, "input.mzarc");
    defer std.testing.allocator.free(input_path);
    const output_path = try tmpPath(std.testing.allocator, &tmp, "output.bin");
    defer std.testing.allocator.free(output_path);
    try codec.decodeToDumpFile(std.testing.io, std.testing.allocator, input_path, output_path, .{});
    const expected = try binary_reader.writeDumpAlloc(std.testing.allocator, moved);
    defer std.testing.allocator.free(expected);
    try expectFileContents(output_path, expected);
}

test "[integration] - [.mzarc writer]: fills blocks with small spectra up to the limit" {
    var corpus = try makePseudoRandomCorpus(std.testing.allocator, 0x5eed_b10c, 3000, 4);
    defer corpus.deinit();
    const encoded = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, corpus.spectra, .{});
    defer std.testing.allocator.free(encoded);
    const inspection = try codec.inspectAlloc(std.testing.allocator, encoded);
    defer codec.freeInspection(std.testing.allocator, inspection);
    // 1600 MS1 spectra, then 1400 MS2 spectra.
    const sizes = [_]u16{ 1024, 576, 1024, 376 };
    try std.testing.expectEqual(sizes.len, inspection.blocks.len);
    for (sizes, inspection.blocks) |size, info| try std.testing.expectEqual(size, info.header.spectrum_count);

    const decoded = try codec.decodeFileAlloc(std.testing.io, std.testing.allocator, encoded, .{});
    defer binary_reader.freeSpectra(std.testing.allocator, decoded);
    try expectLosslessRoundTrip(corpus.spectra, decoded);
}

test "[integration] - [codec file path]: rejects hostile input and preserves destinations" {
    var corpus = try makeSyntheticCorpus(std.testing.allocator, 8);
    defer corpus.deinit();
    const dump = try binary_reader.writeDumpAlloc(std.testing.allocator, corpus.spectra);
    defer std.testing.allocator.free(dump);
    const encoded = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, corpus.spectra, .{
        .block_options = .{ .mode = .lossless },
        .block_size = 3,
    });
    defer std.testing.allocator.free(encoded);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const input_path = try tmpPath(std.testing.allocator, &tmp, "input.bin");
    defer std.testing.allocator.free(input_path);
    const output_path = try tmpPath(std.testing.allocator, &tmp, "output.bin");
    defer std.testing.allocator.free(output_path);
    const sentinel = "existing destination";

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input.bin", .data = dump[0 .. dump.len - 1] });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "output.bin", .data = sentinel });
    try std.testing.expectError(error.UnexpectedEndOfStream, codec.encodeDumpFile(std.testing.io, std.testing.allocator, input_path, output_path, .{}));
    try expectFileContents(output_path, sentinel);

    var invalid_mz = [_]f64{-0.0};
    var invalid_intensity = [_]f32{1.0};
    const invalid_spectra = [_]binary_reader.RawSpectrum{.{
        .scan_id = 1,
        .rt_seconds = 1.0,
        .ms_level = 1,
        .precursor_mz = 0.0,
        .mz = &invalid_mz,
        .intensity = &invalid_intensity,
    }};
    const invalid_dump = try binary_reader.writeDumpAlloc(std.testing.allocator, &invalid_spectra);
    defer std.testing.allocator.free(invalid_dump);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input.bin", .data = invalid_dump });
    try std.testing.expectError(
        error.InvalidMz,
        codec.encodeDumpFile(std.testing.io, std.testing.allocator, input_path, output_path, .{}),
    );
    try expectFileContents(output_path, sentinel);

    const corrupt = try std.testing.allocator.dupe(u8, encoded);
    defer std.testing.allocator.free(corrupt);
    corrupt[corrupt.len - 1] ^= 1;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input.bin", .data = corrupt });
    try std.testing.expectError(error.ChecksumMismatch, codec.decodeToDumpFile(std.testing.io, std.testing.allocator, input_path, output_path, .{}));
    try expectFileContents(output_path, sentinel);

    var wrong_place = KNOWN_MZARC;
    wrong_place[codec.header_len + block.header_len + 1] = 1;
    resealBlock(wrong_place[codec.header_len..]);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input.bin", .data = &wrong_place });
    try std.testing.expectError(error.InvalidSpectrumIndex, codec.decodeToDumpFile(std.testing.io, std.testing.allocator, input_path, output_path, .{}));
    try expectFileContents(output_path, sentinel);

    const bad_block = try std.testing.allocator.dupe(u8, encoded);
    defer std.testing.allocator.free(bad_block);
    bad_block[codec.header_len + 2] = 3;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input.bin", .data = bad_block });
    try std.testing.expectError(error.UnsupportedMsLevel, codec.decodeToDumpFile(std.testing.io, std.testing.allocator, input_path, output_path, .{}));
    try expectFileContents(output_path, sentinel);

    const with_trailing = try std.testing.allocator.alloc(u8, encoded.len + 1);
    defer std.testing.allocator.free(with_trailing);
    @memcpy(with_trailing[0..encoded.len], encoded);
    with_trailing[encoded.len] = 0;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input.bin", .data = with_trailing });
    try std.testing.expectError(error.TrailingFileData, codec.decodeToDumpFile(std.testing.io, std.testing.allocator, input_path, output_path, .{}));
    try expectFileContents(output_path, sentinel);

    var max_count_header = encoded[0..codec.header_len].*;
    std.mem.writeInt(u32, max_count_header[16..20], codec.MAX_FILE_SPECTRA, .little);
    std.mem.writeInt(u32, max_count_header[20..24], codec.MAX_FILE_BLOCKS, .little);
    std.mem.writeInt(u64, max_count_header[24..32], 0, .little);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input.bin", .data = &max_count_header });
    try std.testing.expectError(
        error.UnexpectedEndOfStream,
        codec.decodeToDumpFile(std.testing.io, std.testing.failing_allocator, input_path, output_path, .{}),
    );
    try expectFileContents(output_path, sentinel);

    var hostile_header: [codec.header_len]u8 = undefined;
    @memcpy(&hostile_header, encoded[0..codec.header_len]);
    std.mem.writeInt(u32, hostile_header[16..20], std.math.maxInt(u32), .little);
    std.mem.writeInt(u32, hostile_header[20..24], 0, .little);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input.bin", .data = &hostile_header });
    try std.testing.expectError(error.FileResourceLimit, codec.decodeToDumpFile(std.testing.io, std.testing.allocator, input_path, output_path, .{}));
    try expectFileContents(output_path, sentinel);

    const oversized_archive = try std.testing.allocator.dupe(u8, encoded);
    defer std.testing.allocator.free(oversized_archive);
    std.mem.writeInt(u32, oversized_archive[codec.header_len + 4 ..][0..4], @intCast(block.max_block_peaks + 1), .little);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input.bin", .data = oversized_archive });
    try std.testing.expectError(
        error.BlockResourceLimit,
        codec.decodeToDumpFile(std.testing.io, std.testing.allocator, input_path, output_path, .{}),
    );
    try expectFileContents(output_path, sentinel);

    var oversized_dump_header: [28]u8 = @splat(0);
    oversized_dump_header[8] = 1;
    std.mem.writeInt(u32, oversized_dump_header[20..24], @intCast(block.max_block_peaks + 1), .little);
    {
        const oversized_dump = try tmp.dir.createFile(std.testing.io, "input.bin", .{});
        defer oversized_dump.close(std.testing.io);
        try oversized_dump.writePositionalAll(std.testing.io, &oversized_dump_header, 0);
        const dump_bytes = 28 + 12 * @as(u64, block.max_block_peaks + 1);
        try oversized_dump.setLength(std.testing.io, dump_bytes);
    }
    try std.testing.expectError(
        error.BlockResourceLimit,
        codec.encodeDumpFile(std.testing.io, std.testing.allocator, input_path, output_path, .{}),
    );
    try expectFileContents(output_path, sentinel);

    const late_failure = try std.testing.allocator.dupe(u8, &KNOWN_MZARC);
    defer std.testing.allocator.free(late_failure);
    const known_block = late_failure[codec.header_len..];
    // The four planes of the first m/z, as the zigzag form of a negative zero.
    for ([_]usize{ 48, 50, 52, 54 }) |at| known_block[block.header_len + at] = 0xff;
    resealBlock(known_block);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input.bin", .data = late_failure });
    try std.testing.expectError(
        error.InvalidMz,
        codec.decodeToDumpFile(std.testing.io, std.testing.allocator, input_path, output_path, .{}),
    );
    try expectFileContents(output_path, sentinel);
}

test "[property] - [lossy codec]: keeps m/z within half a step and intensities within one level" {
    // Intensities sweep more than seven decades from 1.0, then alternate between extremes.
    const quant_factor: u16 = 16384;
    var mz: [1024]f64 = undefined;
    var intensity: [1024]f32 = undefined;
    for (&mz, &intensity, 0..) |*m, *v, i| {
        const x: f64 = @floatFromInt(i);
        m.* = 50.0 + x * (5950.0 / 1023.0) + 0.0000001 * @as(f64, @floatFromInt(i % 7));
        v.* = if (i < 512) @floatCast(@exp(x * (16.0 / 512.0))) else if (i % 2 == 0) 2.0 else @floatCast(@exp(@as(f64, @floatFromInt(14 + i % 5))));
    }
    const spectra = [_]binary_reader.RawSpectrum{
        .{ .scan_id = 1, .rt_seconds = 1.0, .ms_level = 2, .precursor_mz = 500.0, .mz = &mz, .intensity = &intensity },
        .{ .scan_id = 2, .rt_seconds = 2.0, .ms_level = 1, .precursor_mz = 0.0, .mz = mz[0..1], .intensity = intensity[0..1] },
    };
    const encoded = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, &spectra, .{ .block_options = .{ .mode = .lossy, .intensity_quant = quant_factor } });
    defer std.testing.allocator.free(encoded);
    const decoded = try codec.decodeFileAlloc(std.testing.io, std.testing.allocator, encoded, .{});
    defer binary_reader.freeSpectra(std.testing.allocator, decoded);

    for (spectra, decoded) |before, after| {
        for (before.mz, after.mz) |x, y| try std.testing.expect(@abs(x - y) <= 0.5 / 500_000.0);
        // A level is this far from the next in log1p, so half of it bounds the error.
        const step = @as(f64, quantize.intensityLogMax(before.intensity)) / @as(f64, quant_factor);
        for (before.intensity, after.intensity) |x, y| {
            const relative = @abs(@as(f64, y) - x) / x;
            try std.testing.expect(relative <= 1.01 * (std.math.exp(step) - 1.0));
        }
    }
}

test "[edge] - [.mzarc writer]: emits a valid empty archive" {
    const empty: []const binary_reader.RawSpectrum = &.{};

    const encoded = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, empty, .{ .block_options = .{ .mode = .lossless }, .block_size = 16 });
    defer std.testing.allocator.free(encoded);

    const inspection = try codec.inspectAlloc(std.testing.allocator, encoded);
    defer codec.freeInspection(std.testing.allocator, inspection);

    try std.testing.expectEqual(@as(u32, 0), inspection.header.spectrum_count);
    try std.testing.expectEqual(@as(u32, 0), inspection.header.block_count);

    const decoded = try codec.decodeFileAlloc(std.testing.io, std.testing.allocator, encoded, .{});
    defer binary_reader.freeSpectra(std.testing.allocator, decoded);

    try std.testing.expectEqual(@as(usize, 0), decoded.len);
}

/// Inspects `bytes` from memory and from a file and requires the same result or the same error.
fn expectFileInspectionMatches(tmp: *std.testing.TmpDir, bytes: []const u8) !void {
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "inspect.mzarc", .data = bytes });
    const path = try tmpPath(std.testing.allocator, tmp, "inspect.mzarc");
    defer std.testing.allocator.free(path);
    var rows: std.ArrayList(codec.BlockRow) = .empty;
    defer rows.deinit(std.testing.allocator);
    const from_file = codec.inspectFile(std.testing.io, std.testing.allocator, path, &rows);

    const from_memory = codec.inspectAlloc(std.testing.allocator, bytes) catch |err| {
        try std.testing.expectError(err, from_file);
        return;
    };
    defer codec.freeInspection(std.testing.allocator, from_memory);
    const summary = try from_file;
    try std.testing.expectEqualDeep(from_memory.header, summary.header);
    try std.testing.expectEqual(from_memory.ms1_block_count, summary.ms1_block_count);
    try std.testing.expectEqual(from_memory.ms2_block_count, summary.ms2_block_count);
    try std.testing.expectEqual(from_memory.ms1_spectra, summary.ms1_spectra);
    try std.testing.expectEqual(from_memory.ms2_spectra, summary.ms2_spectra);
    try std.testing.expectEqualDeep(from_memory.byte_breakdown, summary.byte_breakdown);
    try std.testing.expectEqual(from_memory.blocks.len, rows.items.len);
    for (from_memory.blocks, rows.items) |info, row| {
        try std.testing.expectEqual(info.header.ms_level, row.ms_level);
        try std.testing.expectEqual(info.header.spectrum_count, row.spectrum_count);
        try std.testing.expectEqual(info.header.total_peaks, row.total_peaks);
        try std.testing.expectEqual(info.header.mz_values, row.mz_values);
        try std.testing.expectEqual(info.header.mz_transform, row.mz_transform);
        try std.testing.expectEqual(info.header.intensity_values, row.intensity_values);
        try std.testing.expectEqual(info.header.intensity_transform, row.intensity_transform);
        try std.testing.expectEqual(info.parts.mz, row.mz_bytes);
        try std.testing.expectEqual(info.parts.intensity, row.intensity_bytes);
    }
}

test "[property] - [.mzarc inspector]: file inspection agrees with memory inspection on damaged archives" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    for (0..KNOWN_MZARC.len + 1) |len| try expectFileInspectionMatches(&tmp, KNOWN_MZARC[0..len]);
    var flipped = KNOWN_MZARC;
    for (0..flipped.len) |index| {
        flipped[index] ^= 0x41;
        try expectFileInspectionMatches(&tmp, &flipped);
        flipped[index] ^= 0x41;
    }

    var corpus = try makePseudoRandomCorpus(std.testing.allocator, 0x1d5e_c7ed, 97, 33);
    defer corpus.deinit();
    for ([_]block.EncodeOptions{ .{ .mode = .lossless }, .{ .mode = .lossy } }) |block_options| {
        const encoded = try codec.encodeFileAlloc(std.testing.io, std.testing.allocator, corpus.spectra, .{
            .block_options = block_options,
            .block_size = 7,
        });
        defer std.testing.allocator.free(encoded);
        try expectFileInspectionMatches(&tmp, encoded);
    }
}

fn refuseRenamePreserve(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: std.Io.Dir, _: []const u8) std.Io.Dir.RenamePreserveError!void {
    return error.Unexpected;
}

/// `std.testing.io` on a filesystem such as sshfs or NFS, whose rename takes no flags.
fn ioWithoutRenameFlags(vtable: *std.Io.VTable) std.Io {
    vtable.* = std.testing.io.vtable.*;
    vtable.dirRenamePreserve = refuseRenamePreserve;
    return .{ .userdata = std.testing.io.userdata, .vtable = vtable };
}

test "[regression] - [output files]: publishing leaves only the new file, with or without rename flags" {
    var vtable: std.Io.VTable = undefined;
    for ([_]std.Io{ std.testing.io, ioWithoutRenameFlags(&vtable) }) |io| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();

        for ([_][]const u8{ "first", "second" }) |content| {
            var atomic = try tmp.dir.createFileAtomic(io, "out", .{ .replace = true });
            defer atomic.deinit(io);
            try atomic.file.writePositionalAll(io, content, 0);
            try codec.publish(io, &atomic);

            const got = try tmp.dir.readFileAlloc(io, "out", std.testing.allocator, .unlimited);
            defer std.testing.allocator.free(got);
            try std.testing.expectEqualStrings(content, got);
        }
        var it = tmp.dir.iterate();
        var names: usize = 0;
        while (try it.next(io)) |_| names += 1;
        try std.testing.expectEqual(@as(usize, 1), names);
    }
}

/// `std.testing.io` whose second rename fails: the one that places the new file.
const FailingPlacement = struct {
    var renames: usize = 0;

    fn rename(userdata: ?*anyopaque, old_dir: std.Io.Dir, old_path: []const u8, new_dir: std.Io.Dir, new_path: []const u8) std.Io.Dir.RenameError!void {
        renames += 1;
        if (renames == 2) return error.NoSpaceLeft;
        return std.testing.io.vtable.dirRename(userdata, old_dir, old_path, new_dir, new_path);
    }

    fn io(vtable: *std.Io.VTable) std.Io {
        renames = 0;
        vtable.* = std.testing.io.vtable.*;
        vtable.dirRename = rename;
        return .{ .userdata = std.testing.io.userdata, .vtable = vtable };
    }
};

test "[failure] - [output files]: a new file that cannot be placed leaves the old one" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var vtable: std.Io.VTable = undefined;
    const io = FailingPlacement.io(&vtable);
    try tmp.dir.writeFile(io, .{ .sub_path = "out", .data = "old" });

    var atomic = try tmp.dir.createFileAtomic(io, "out", .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writePositionalAll(io, "new", 0);
    try std.testing.expectError(error.NoSpaceLeft, codec.publish(io, &atomic));

    const kept = try tmp.dir.readFileAlloc(io, "out", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("old", kept);
}

test "[edge] - [output files]: publishing replaces a symbolic link and keeps its target" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "target", .data = "old" });
    try tmp.dir.symLink(io, "target", "out", .{});

    var atomic = try tmp.dir.createFileAtomic(io, "out", .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writePositionalAll(io, "new", 0);
    try codec.publish(io, &atomic);

    try std.testing.expectEqual(.file, (try tmp.dir.statFile(io, "out", .{ .follow_symlinks = false })).kind);
    const target = try tmp.dir.readFileAlloc(io, "target", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(target);
    try std.testing.expectEqualStrings("old", target);
}

test "[failure] - [output files]: publishing refuses a directory at the destination and keeps it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDir(io, "out", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "out/inner", .data = "kept" });
    var atomic = try tmp.dir.createFileAtomic(io, "out", .{ .replace = true });
    defer atomic.deinit(io);
    try std.testing.expect(std.meta.isError(codec.publish(io, &atomic)));
    const kept = try tmp.dir.readFileAlloc(io, "out/inner", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("kept", kept);
}
