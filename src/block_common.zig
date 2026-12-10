//! Shared block types, flag bits, and helpers for encode/decode.

const std = @import("std");
const binary_reader = @import("binary_reader");
const bitpack = @import("bitpack");
const rans = @import("rans");
const crc32 = @import("crc32");

pub const Allocator = std.mem.Allocator;

pub const Mode = enum {
    lossless,
    lossy,
};

pub const EncodeOptions = struct {
    mode: Mode = .lossless,
    mz_scale_factor: u32 = 500_000,
    intensity_quant: u16 = 16384,
    mz_rans_min_gain_percent: u8 = 5,
    intensity_rans_min_gain_percent: u8 = 12,
    verbose_blocks: bool = false,
};

/// How a block stores m/z: fixed-point codes (lossy) or the exact f32 or f64 bit patterns.
pub const MzDomain = enum {
    lossy_fixed,
    lossless_f32,
    lossless_f64,

    pub fn fromFlags(flags: u8) MzDomain {
        if ((flags & flag_lossless_mz_f32) != 0) return .lossless_f32;
        if ((flags & flag_lossless_mz_f64) != 0) return .lossless_f64;
        return .lossy_fixed;
    }
};

pub const IntensityEncodingMode = enum {
    raw_plain,
    split_plain,
    split_rans,
    lossy_plain,
    lossy_rans,
};

pub const BlockEncodeStats = struct {
    ms_level: u8,
    spectrum_count: usize,
    total_peaks: usize,
    mz_raw_bytes: usize,
    mz_stored_bytes: usize,
    mz_rans_used: bool,
    mz_estimated_rans_bytes: usize,
    intensity_raw_f32_bytes: usize,
    intensity_base_bytes: usize,
    intensity_stored_bytes: usize,
    intensity_rans_used: bool,
    intensity_estimated_rans_bytes: usize,
    intensity_mode: IntensityEncodingMode,
    payload_bytes: usize,
};

pub const EncodedBlock = struct {
    bytes: []u8,
    stats: BlockEncodeStats,

    pub fn deinit(self: EncodedBlock, allocator: Allocator) void {
        allocator.free(self.bytes);
    }
};

pub const RansCandidate = struct {
    encoded: ?[]u8,
    estimated_total_bytes: usize,
    raw_bytes: usize,

    pub fn storedBytes(self: RansCandidate) usize {
        if (self.encoded) |encoded| return encoded.len;
        return self.raw_bytes;
    }

    pub fn used(self: RansCandidate) bool {
        return self.encoded != null;
    }
};

pub const BlockHeader = struct {
    spectrum_count: u16,
    ms_level: u8,
    flags: u8,
    total_peaks: u32,
    mz_scale_factor: u32,
    intensity_quant: u16,
    /// Low 16 bits of lossy intensity `log_max` (f32 bitcast).
    intensity_log_scale_lo: u16,
    mz_bit_width: u8,
    intensity_bit_width: u8,
    /// High 16 bits of lossy intensity `log_max` (f32 bitcast).
    intensity_log_scale_hi: u16,
    rt_min: f32,
    rt_max: f32,
    payload_bytes: u32,
    decompressed_bytes: u32,
    checksum: u32,
};

pub const BlockByteBreakdown = struct {
    header_bytes: usize,
    scan_id_bytes: usize,
    rt_bytes: usize,
    precursor_bytes: usize,
    peak_count_bytes: usize,
    mz_metadata_bytes: usize,
    mz_payload_bytes: usize,
    intensity_metadata_bytes: usize,
    intensity_payload_bytes: usize,
    total_bytes: usize,
};

pub const flag_lossless_intensity_raw: u8 = 0b0000_0001;
pub const flag_lossless_mz_f64: u8 = 0b0000_0010;
pub const flag_split_exponent: u8 = 0b0000_0100;
pub const flag_lossless_mz_f32: u8 = 0b0000_1000;
pub const flag_delta_scan_id: u8 = 0b0001_0000;
pub const flag_delta_rt: u8 = 0b0010_0000;
pub const flag_rans_mz: u8 = 0b0100_0000;
pub const flag_rans_intensity: u8 = 0b1000_0000;
pub const header_len = 40;
/// Where the header keeps the block's checksum, its last field.
pub const checksum_offset = 36;
pub const MAX_BLOCK_SPECTRA: usize = 128;
pub const MAX_BLOCK_PEAKS: usize = 524_288;

pub fn logicalBlockBytes(spectrum_count: usize, total_peaks: usize) !usize {
    return std.math.add(
        usize,
        try std.math.mul(usize, spectrum_count, 28),
        try std.math.mul(usize, total_peaks, 12),
    );
}

pub fn maxBlockPayloadBytes(spectrum_count: usize, total_peaks: usize) !usize {
    const metadata_bytes = try std.math.add(
        usize,
        26,
        try std.math.mul(usize, spectrum_count, 28),
    );
    const max_for_bytes = try std.math.mul(usize, total_peaks, @sizeOf(u64));
    const max_rans_bytes = try rans.maxEncodedLen(max_for_bytes);
    const group_metadata_bytes = try std.math.add(
        usize,
        @sizeOf(u32),
        try std.math.mul(usize, spectrum_count, @sizeOf(u64) + @sizeOf(u8)),
    );
    const first_mz_bytes = try std.math.mul(usize, spectrum_count, @sizeOf(u64));
    const mz_bytes = try std.math.add(
        usize,
        try std.math.add(
            usize,
            try std.math.add(usize, 17, group_metadata_bytes),
            first_mz_bytes,
        ),
        max_rans_bytes,
    );
    const intensity_bytes = try std.math.add(
        usize,
        13,
        try std.math.add(
            usize,
            max_rans_bytes,
            try std.math.mul(usize, total_peaks, 3),
        ),
    );
    return std.math.add(
        usize,
        metadata_bytes,
        try std.math.add(usize, mz_bytes, intensity_bytes),
    );
}

pub fn validateBlockCounts(spectrum_count: usize, total_peaks: usize) !void {
    if (spectrum_count == 0) return error.EmptyBlock;
    if (spectrum_count > MAX_BLOCK_SPECTRA or total_peaks > MAX_BLOCK_PEAKS) {
        return error.BlockResourceLimit;
    }
}

pub fn validateBlockHeaderResources(header: BlockHeader) !void {
    try validateBlockCounts(header.spectrum_count, header.total_peaks);
    if (header.ms_level != 1 and header.ms_level != 2) return error.UnsupportedMsLevel;
    if (header.mz_bit_width > 64 or header.intensity_bit_width > 64) {
        return error.InvalidBitWidth;
    }

    const logical_bytes = try logicalBlockBytes(header.spectrum_count, header.total_peaks);
    if (logical_bytes > std.math.maxInt(u32)) return error.BlockResourceLimit;
    if (header.decompressed_bytes != @as(u32, @intCast(logical_bytes))) {
        return error.DecompressedBytesMismatch;
    }

    const payload_limit = try maxBlockPayloadBytes(header.spectrum_count, header.total_peaks);
    if (header.payload_bytes > payload_limit) return error.BlockResourceLimit;

    const mz_exact_flags = header.flags & (flag_lossless_mz_f32 | flag_lossless_mz_f64);
    if (mz_exact_flags == (flag_lossless_mz_f32 | flag_lossless_mz_f64)) {
        return error.InvalidBlockFlags;
    }
    const raw_intensity = (header.flags & flag_lossless_intensity_raw) != 0;
    const split_intensity = (header.flags & flag_split_exponent) != 0;
    if (raw_intensity and split_intensity) return error.InvalidBlockFlags;

    const lossless = mz_exact_flags != 0;
    if (lossless != (raw_intensity or split_intensity)) return error.InvalidBlockFlags;
    if (lossless != (header.mz_scale_factor == 0)) return error.InvalidBlockHeader;

    const intensity_log_scale_bits = combineU32(
        header.intensity_log_scale_lo,
        header.intensity_log_scale_hi,
    );
    if (lossless) {
        if (header.intensity_quant != 0 or intensity_log_scale_bits != 0) {
            return error.InvalidBlockHeader;
        }
        if (raw_intensity and header.intensity_bit_width != 0) {
            return error.InvalidBlockHeader;
        }
        if (split_intensity and (header.intensity_bit_width > 8 or header.total_peaks == 0)) {
            return error.InvalidBitWidth;
        }
        if ((header.flags & flag_lossless_mz_f32) != 0 and header.mz_bit_width > 32) {
            return error.InvalidBitWidth;
        }
        if ((header.flags & flag_lossless_mz_f64) != 0 and header.mz_bit_width != 0) {
            return error.InvalidBlockHeader;
        }
    } else {
        const intensity_log_scale: f32 = @bitCast(intensity_log_scale_bits);
        if (header.mz_scale_factor == 0 or header.intensity_quant == 0) {
            return error.InvalidBlockHeader;
        }
        if (!std.math.isFinite(intensity_log_scale) or intensity_log_scale < 0.0 or
            (intensity_log_scale == 0.0 and intensity_log_scale_bits != 0))
        {
            return error.InvalidBlockHeader;
        }
        if (header.intensity_bit_width > 16) return error.InvalidBitWidth;
        if (header.total_peaks == 0 and (intensity_log_scale_bits != 0 or header.intensity_bit_width != 0)) {
            return error.InvalidBlockHeader;
        }
    }

    if (header.total_peaks == 0 and (header.flags & flag_rans_intensity) != 0) {
        return error.InvalidBlockFlags;
    }
    if (!raw_intensity and header.intensity_bit_width == 0 and
        (header.flags & flag_rans_intensity) != 0)
    {
        return error.InvalidBlockFlags;
    }
}

pub fn blockNeedsFlush(
    spectrum_count: usize,
    total_peaks: usize,
    next_peaks: usize,
    block_size: usize,
) !bool {
    if (block_size == 0 or block_size > MAX_BLOCK_SPECTRA) return error.InvalidBlockSize;
    if (next_peaks > MAX_BLOCK_PEAKS) return error.BlockResourceLimit;
    const candidate_peaks = try std.math.add(usize, total_peaks, next_peaks);
    return spectrum_count == block_size or
        (spectrum_count != 0 and candidate_peaks > MAX_BLOCK_PEAKS);
}

fn combineU32(low: u16, high: u16) u32 {
    return @as(u32, low) | (@as(u32, high) << 16);
}

pub fn encodeIntensityLogScale(value: f32) struct { low: u16, high: u16 } {
    const bits: u32 = @bitCast(value);
    return .{
        .low = @intCast(bits & 0xffff),
        .high = @intCast((bits >> 16) & 0xffff),
    };
}

pub fn decodeIntensityLogScale(header: BlockHeader) f32 {
    return @bitCast(combineU32(header.intensity_log_scale_lo, header.intensity_log_scale_hi));
}

pub fn appendIntLe(list: *std.ArrayList(u8), allocator: Allocator, comptime T: type, value: T) !void {
    var buffer: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buffer, value, .little);
    try list.appendSlice(allocator, &buffer);
}

pub fn appendF32Le(list: *std.ArrayList(u8), allocator: Allocator, value: f32) !void {
    try appendIntLe(list, allocator, u32, @bitCast(value));
}

pub fn appendF64Le(list: *std.ArrayList(u8), allocator: Allocator, value: f64) !void {
    try appendIntLe(list, allocator, u64, @bitCast(value));
}

pub fn readIntLe(comptime T: type, bytes: []const u8) T {
    return std.mem.readInt(T, bytes[0..@sizeOf(T)], .little);
}

pub fn readF32Le(bytes: []const u8) f32 {
    return @bitCast(readIntLe(u32, bytes));
}

pub fn readF64Le(bytes: []const u8) f64 {
    return @bitCast(readIntLe(u64, bytes));
}

pub const packedByteLen = bitpack.packedByteLen;

/// Bytes of a delta-coded u32 column header: bit width, FOR base, packed length.
pub const column_header_len = 1 + 8 + 4;

/// The stored length of a scan-id or retention-time column at `offset`, checked against `payload`.
/// A delta column is FOR-packed deltas behind a 13-byte header; a raw column is `count` u32 values.
pub fn u32ColumnLen(payload: []const u8, offset: usize, count: usize, delta: bool) !usize {
    if (!delta) {
        const len = try std.math.mul(usize, count, @sizeOf(u32));
        if (payload.len - offset < len) return error.UnexpectedEndOfStream;
        return len;
    }
    if (payload.len - offset < column_header_len) return error.UnexpectedEndOfStream;
    const bit_width = payload[offset];
    if (bit_width > 64) return error.InvalidBitWidth;
    const pack_len = readIntLe(u32, payload[offset + 9 ..][0..4]);
    const expected_len = try packedByteLen(bit_width, count);
    if (pack_len < expected_len) return error.UnexpectedEndOfStream;
    if (pack_len != expected_len) return error.InvalidMetadataPayload;
    const len = column_header_len + @as(usize, pack_len);
    if (payload.len - offset < len) return error.UnexpectedEndOfStream;
    return len;
}

/// The checksum of a complete block: over the header up to the checksum field, then the payload.
pub fn blockChecksum(block_bytes: []const u8) u32 {
    return crc32.update(crc32.hash(block_bytes[0..checksum_offset]), block_bytes[header_len..]);
}

/// A block whose header passed the resource checks and whose length matches its header.
pub const ParsedBlock = struct {
    header: BlockHeader,
    payload: []const u8,
};

pub fn parseHeader(bytes: []const u8) !BlockHeader {
    if (bytes.len < header_len) return error.UnexpectedEndOfStream;
    return .{
        .spectrum_count = readIntLe(u16, bytes[0..2]),
        .ms_level = bytes[2],
        .flags = bytes[3],
        .total_peaks = readIntLe(u32, bytes[4..8]),
        .mz_scale_factor = readIntLe(u32, bytes[8..12]),
        .intensity_quant = readIntLe(u16, bytes[12..14]),
        .intensity_log_scale_lo = readIntLe(u16, bytes[14..16]),
        .mz_bit_width = bytes[16],
        .intensity_bit_width = bytes[17],
        .intensity_log_scale_hi = readIntLe(u16, bytes[18..20]),
        .rt_min = readF32Le(bytes[20..24]),
        .rt_max = readF32Le(bytes[24..28]),
        .payload_bytes = readIntLe(u32, bytes[28..32]),
        .decompressed_bytes = readIntLe(u32, bytes[32..36]),
        .checksum = readIntLe(u32, bytes[36..40]),
    };
}

pub fn parseBlock(block_bytes: []const u8) !ParsedBlock {
    const header = try parseHeader(block_bytes);
    try validateBlockHeaderResources(header);
    const block_end = try std.math.add(usize, header_len, header.payload_bytes);
    if (block_bytes.len < block_end) return error.UnexpectedEndOfStream;
    if (block_bytes.len != block_end) return error.TrailingBlockData;
    return .{ .header = header, .payload = block_bytes[header_len..block_end] };
}

pub fn totalPeakCount(spectra: []const binary_reader.RawSpectrum) !usize {
    var total: usize = 0;
    for (spectra) |spectrum| {
        if (spectrum.mz.len != spectrum.intensity.len) return error.MismatchedPeakArrays;
        total = try std.math.add(usize, total, spectrum.mz.len);
    }
    return total;
}

pub fn allMzExactlyF32(spectra: []const binary_reader.RawSpectrum) bool {
    for (spectra) |spectrum| {
        for (spectrum.mz) |value| {
            if (@as(f64, @as(f32, @floatCast(value))) != value) return false;
        }
    }
    return true;
}

fn shouldUseRans(encoded_len: usize, raw_len: usize, min_gain_percent: u8) bool {
    if (raw_len == 0 or encoded_len >= raw_len) return false;
    const required = 100 - @min(@as(usize, min_gain_percent), 99);
    const left = std.math.mul(u64, encoded_len, 100) catch return false;
    const right = std.math.mul(u64, raw_len, required) catch return false;
    return left < right;
}

pub fn maybeEncodeRansAlloc(allocator: Allocator, raw: []const u8, min_gain_percent: u8) !RansCandidate {
    if (raw.len == 0) {
        return .{
            .encoded = null,
            .estimated_total_bytes = 0,
            .raw_bytes = 0,
        };
    }

    const analysis = rans.analyze(raw);
    if (!shouldUseRans(analysis.estimated_total_bytes, raw.len, min_gain_percent)) {
        return .{
            .encoded = null,
            .estimated_total_bytes = analysis.estimated_total_bytes,
            .raw_bytes = raw.len,
        };
    }

    const encoded = try rans.encodeAnalyzedAlloc(allocator, raw, analysis);
    errdefer allocator.free(encoded);
    if (!shouldUseRans(encoded.len, raw.len, min_gain_percent)) {
        allocator.free(encoded);
        return .{
            .encoded = null,
            .estimated_total_bytes = analysis.estimated_total_bytes,
            .raw_bytes = raw.len,
        };
    }

    return .{
        .encoded = encoded,
        .estimated_total_bytes = analysis.estimated_total_bytes,
        .raw_bytes = raw.len,
    };
}
