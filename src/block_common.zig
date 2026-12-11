//! The header, layouts, and limits of a block of a Dump V1 archive.
//!
//! A block holds up to 1024 spectra of one MS level by column: the spectra's own values, then
//! their intensities, then their m/z values. `block_streams.zig` stores the columns' bytes.

const std = @import("std");

pub const Mode = enum { lossless, lossy };

pub const EncodeOptions = struct {
    mode: Mode = .lossless,
    mz_scale_factor: u32 = 500_000,
    intensity_quant: u16 = 16_384,
};

pub const header_len = 40;
/// Where the header keeps the block's checksum, its last field.
pub const checksum_offset = 36;
pub const max_block_spectra = 1024;
pub const max_block_peaks = 524_288;

/// How a block stores its m/z values: as integers that never decrease within a spectrum.
pub const MzValues = enum(u4) {
    /// The bits of f32 values, when every value of the block is one.
    f32_bits = 0,
    f64_bits = 1,
    /// Multiples of 1 / `mz_scale_factor`, in lossy archives.
    codes = 2,
};

pub const MzTransform = enum(u4) {
    /// Differences from the value before.
    differences = 0,
    /// The block's distinct values, and a step through that list for each peak.
    dictionary = 1,
    /// A calibration curve for each spectrum, bin numbers, and what is left of each value.
    curve = 2,
};

/// How a block stores its intensities. Zeros are stored as runs, so these are the others.
pub const IntensityValues = enum(u4) {
    f32_bits = 0,
    /// Whole numbers, when every value of the block is one.
    integers = 1,
    /// Levels of the block's logarithmic scale, in lossy archives.
    levels = 2,
};

pub const IntensityTransform = enum(u4) {
    none = 0,
    /// Differences from the value before in the spectrum.
    differences = 1,
    /// Differences from the line through the two values before in the same run.
    line = 2,
};

pub const BlockHeader = struct {
    spectrum_count: u16,
    ms_level: u8,
    total_peaks: u32,
    /// Zero unless the m/z values are codes.
    mz_scale_factor: u32 = 0,
    /// Zero unless the intensities are levels.
    intensity_quant: u16 = 0,
    mz_values: MzValues = .f32_bits,
    mz_transform: MzTransform = .differences,
    intensity_values: IntensityValues = .f32_bits,
    intensity_transform: IntensityTransform = .none,
    /// The largest `log1p` of the block's intensities, which its levels divide.
    intensity_log_max: f32 = 0,
    rt_min: f32,
    rt_max: f32,
    payload_bytes: u32 = 0,
    checksum: u32 = 0,

    /// Reads a header and checks that its fields are possible and agree with each other.
    pub fn read(bytes: []const u8) !BlockHeader {
        if (bytes.len < header_len) return error.UnexpectedEndOfStream;
        const header: BlockHeader = .{
            .spectrum_count = std.mem.readInt(u16, bytes[0..2], .little),
            .ms_level = bytes[2],
            .total_peaks = std.mem.readInt(u32, bytes[4..8], .little),
            .mz_scale_factor = std.mem.readInt(u32, bytes[8..12], .little),
            .intensity_quant = std.mem.readInt(u16, bytes[12..14], .little),
            .mz_values = std.enums.fromInt(MzValues, bytes[14] & 0xf) orelse return error.InvalidBlockLayout,
            .mz_transform = std.enums.fromInt(MzTransform, bytes[14] >> 4) orelse return error.InvalidBlockLayout,
            .intensity_values = std.enums.fromInt(IntensityValues, bytes[15] & 0xf) orelse return error.InvalidBlockLayout,
            .intensity_transform = std.enums.fromInt(IntensityTransform, bytes[15] >> 4) orelse return error.InvalidBlockLayout,
            .intensity_log_max = @bitCast(std.mem.readInt(u32, bytes[16..20], .little)),
            .rt_min = @bitCast(std.mem.readInt(u32, bytes[20..24], .little)),
            .rt_max = @bitCast(std.mem.readInt(u32, bytes[24..28], .little)),
            .payload_bytes = std.mem.readInt(u32, bytes[28..32], .little),
            .checksum = std.mem.readInt(u32, bytes[checksum_offset..][0..4], .little),
        };
        if (bytes[3] != 0) return error.NonzeroReserved;
        try checkCounts(header.spectrum_count, header.total_peaks);
        if (header.ms_level != 1 and header.ms_level != 2) return error.UnsupportedMsLevel;
        if (std.mem.readInt(u32, bytes[32..36], .little) != header.dumpBytes()) return error.DecompressedBytesMismatch;
        if (header.payload_bytes > maxPayloadBytes(header.spectrum_count, header.total_peaks)) return error.BlockResourceLimit;

        // A curve predicts f64 values.
        if (header.mz_values == .f32_bits and header.mz_transform == .curve) return error.InvalidBlockLayout;
        if (header.total_peaks == 0 and (bytes[14] != 0 or bytes[15] != 0)) return error.InvalidBlockLayout;
        if ((header.mz_values == .codes) != (header.mz_scale_factor != 0)) return error.InvalidBlockHeader;
        if ((header.intensity_values == .levels) != (header.intensity_quant != 0)) return error.InvalidBlockHeader;
        const log_max = header.intensity_log_max;
        if (!std.math.isFinite(log_max) or std.math.signbit(log_max)) return error.InvalidBlockHeader;
        if (header.intensity_values != .levels and log_max != 0) return error.InvalidBlockHeader;
        return header;
    }

    /// Writes every field but the checksum, which covers the finished block.
    pub fn write(self: BlockHeader, bytes: *[header_len]u8) void {
        std.mem.writeInt(u16, bytes[0..2], self.spectrum_count, .little);
        bytes[2] = self.ms_level;
        bytes[3] = 0;
        std.mem.writeInt(u32, bytes[4..8], self.total_peaks, .little);
        std.mem.writeInt(u32, bytes[8..12], self.mz_scale_factor, .little);
        std.mem.writeInt(u16, bytes[12..14], self.intensity_quant, .little);
        bytes[14] = @as(u8, @intFromEnum(self.mz_values)) | @as(u8, @intFromEnum(self.mz_transform)) << 4;
        bytes[15] = @as(u8, @intFromEnum(self.intensity_values)) | @as(u8, @intFromEnum(self.intensity_transform)) << 4;
        std.mem.writeInt(u32, bytes[16..20], @bitCast(self.intensity_log_max), .little);
        std.mem.writeInt(u32, bytes[20..24], @bitCast(self.rt_min), .little);
        std.mem.writeInt(u32, bytes[24..28], @bitCast(self.rt_max), .little);
        std.mem.writeInt(u32, bytes[28..32], self.payload_bytes, .little);
        std.mem.writeInt(u32, bytes[32..36], self.dumpBytes(), .little);
    }

    /// Bytes of the block's spectra as Dump V1 records.
    fn dumpBytes(self: BlockHeader) u32 {
        return 28 * @as(u32, self.spectrum_count) + 12 * self.total_peaks;
    }

    /// Whether the block gives back every value bit for bit.
    pub fn isExact(self: BlockHeader) bool {
        return self.mz_values != .codes and self.intensity_values != .levels;
    }
};

/// The spectra of a block. The peaks of all spectra lie in a row.
pub const Columns = struct {
    /// Where each spectrum stands in the dump, from 0.
    indices: []const u32,
    scan_ids: []const u32,
    rt_seconds: []const f32,
    precursor_mz: []const f64,
    peak_counts: []const u32,
    mz: []f64,
    intensity: []f32,
};

/// Where a block's bytes went.
pub const BlockParts = struct {
    /// Indices, scan ids, retention times, precursors, and peak counts.
    spectra: usize = 0,
    intensity: usize = 0,
    mz: usize = 0,
};

pub fn checkCounts(spectrum_count: usize, total_peaks: usize) !void {
    if (spectrum_count == 0) return error.EmptyBlock;
    if (spectrum_count > max_block_spectra or total_peaks > max_block_peaks) return error.BlockResourceLimit;
}

/// A block with this many spectra and this many peaks is long enough. One of small spectra goes
/// on, because every block pays for its own frequency tables.
const enough_spectra = 128;
const enough_peaks = 64 << 10;

/// Whether a block of `spectrum_count` spectra and `total_peaks` peaks ends before a spectrum of
/// `next_peaks` peaks.
pub fn blockNeedsFlush(spectrum_count: usize, total_peaks: usize, next_peaks: usize, block_size: usize) !bool {
    if (block_size == 0 or block_size > max_block_spectra) return error.InvalidBlockSize;
    if (next_peaks > max_block_peaks) return error.BlockResourceLimit;
    return spectrum_count == block_size or
        (spectrum_count >= enough_spectra and total_peaks >= enough_peaks) or
        (spectrum_count != 0 and total_peaks > max_block_peaks - next_peaks);
}

/// No block has a longer payload. Even when nothing gets shorter, a peak takes at most 27 bytes
/// over all columns, a spectrum 51, and the chunks' own bytes stay below the rest.
pub fn maxPayloadBytes(spectrum_count: usize, total_peaks: usize) usize {
    return 32 * total_peaks + 64 * spectrum_count + 1024;
}

/// Zeros and other intensities of a block, as runs in turn.
///
/// A spectrum is a sequence of pairs: a run of zeros, then a run of other values. Only the first
/// run of zeros and the last run of values may be empty. A block without zeros has no pairs
/// stored; each of its spectra is one run of values.
pub const Runs = struct {
    zeros: []const u32,
    values: []const u32,

    pub const Pair = struct {
        zeros: usize,
        values: usize,

        pub fn len(self: Pair) usize {
            return self.zeros + self.values;
        }
    };

    pub const Iterator = struct {
        runs: Runs,
        at: usize = 0,

        /// The next pair of a spectrum that has `left` peaks to go.
        pub inline fn next(self: *Iterator, left: usize) Pair {
            if (self.runs.zeros.len == 0) return .{ .zeros = 0, .values = left };
            defer self.at += 1;
            return .{ .zeros = self.runs.zeros[self.at], .values = self.runs.values[self.at] };
        }
    };

    pub fn iterator(self: Runs) Iterator {
        return .{ .runs = self };
    }
};

/// Gives `list` the length `n` with contents of no meaning, and returns them. Takes no more
/// memory than that, since the lists of a block are its largest.
pub fn sized(comptime T: type, list: *std.ArrayList(T), gpa: std.mem.Allocator, n: usize) ![]T {
    list.clearRetainingCapacity();
    try list.ensureTotalCapacityPrecise(gpa, n);
    list.items.len = n;
    return list.items;
}

/// Sets every item to `value`, whole vectors at a time. The writes are volatile because LLVM
/// turns any other loop like this into a call of `memset`, and Zig's own goes byte by byte.
pub fn fill(comptime T: type, items: []T, value: T) void {
    const lanes = 32 / @sizeOf(T);
    var i: usize = 0;
    while (i + lanes <= items.len) : (i += lanes) {
        const part: *align(@alignOf(T)) volatile @Vector(lanes, T) = @ptrCast(items[i..][0..lanes]);
        part.* = @splat(value);
    }
    for (items[i..]) |*item| @as(*volatile T, item).* = value;
}

/// Steps and rests take one byte each. This byte says that the value is in a list of its own,
/// which holds those that are this large or larger.
pub const escape = 0xff;

/// Room past the end of some lists, so that whole vectors can be read and written there.
pub const slack = 16;

pub fn zigzag(comptime T: type, difference: T) T {
    return (difference << 1) ^ (0 -% (difference >> (@bitSizeOf(T) - 1)));
}

pub fn unzigzag(comptime T: type, stored: T) T {
    return (stored >> 1) ^ (0 -% (stored & 1));
}
