//! Public surface of the block codec, which stores the spectra of a Dump V1 archive.

const std = @import("std");
const crc32 = @import("crc32");
const RawSpectrum = @import("binary_reader").RawSpectrum;
const common = @import("block_common.zig");
const encoding = @import("block_encode.zig");
const decoding = @import("block_decode.zig");

const Allocator = std.mem.Allocator;

pub const Mode = common.Mode;
pub const EncodeOptions = common.EncodeOptions;
pub const BlockHeader = common.BlockHeader;
pub const BlockParts = common.BlockParts;
pub const Columns = common.Columns;
pub const MzValues = common.MzValues;
pub const MzTransform = common.MzTransform;
pub const IntensityValues = common.IntensityValues;
pub const IntensityTransform = common.IntensityTransform;
pub const header_len = common.header_len;
pub const max_block_spectra = common.max_block_spectra;
pub const max_block_peaks = common.max_block_peaks;
pub const blockNeedsFlush = common.blockNeedsFlush;

pub const EncodedBlock = struct {
    header: BlockHeader,
    parts: BlockParts,
    /// The header and the payload.
    bytes: []const u8,
};

/// Encodes blocks one after another in buffers it keeps. A block's bytes do not depend on the
/// blocks before it.
pub const Encoder = struct {
    own: encoding.Encoder,

    pub fn init(gpa: Allocator) !Encoder {
        return .{ .own = try .init(gpa) };
    }

    pub fn deinit(self: *Encoder) void {
        self.own.deinit();
    }

    /// Encodes one block. `indices` says where each spectrum stands in the dump. The result is
    /// valid until the next call.
    pub fn encode(self: *Encoder, spectra: []const RawSpectrum, indices: []const u32, options: EncodeOptions) !EncodedBlock {
        std.debug.assert(spectra.len == indices.len);
        const bytes = try self.own.encode(spectra, indices, options);
        std.mem.writeInt(u32, bytes[common.checksum_offset..][0..4], checksum(bytes), .little);
        return .{ .header = try .read(bytes), .parts = self.own.parts, .bytes = bytes };
    }
};

pub const DecodedBlock = struct {
    header: BlockHeader,
    parts: BlockParts,
    columns: Columns,
};

/// Decodes blocks one after another in buffers it keeps. An error leaves it ready for the next.
pub const Decoder = struct {
    own: decoding.Decoder,

    pub fn init(gpa: Allocator) !Decoder {
        return .{ .own = try .init(gpa) };
    }

    pub fn deinit(self: *Decoder) void {
        self.own.deinit();
    }

    /// Checks and decodes a complete block. The result is valid until the next call.
    pub fn decode(self: *Decoder, bytes: []const u8) !DecodedBlock {
        const header = try check(bytes);
        const columns = try self.own.decode(header, bytes);
        return .{ .header = header, .parts = self.own.parts, .columns = columns };
    }

    /// Checks a complete block's header and checksum, and reads its spectra without their peaks.
    /// The result is valid until the next call.
    pub fn decodeSpectra(self: *Decoder, bytes: []const u8) !Columns {
        return self.own.decodeSpectra(try check(bytes), bytes);
    }
};

/// Reads the header of a complete block and compares its length and checksum with the bytes.
fn check(bytes: []const u8) !BlockHeader {
    const header: BlockHeader = try .read(bytes);
    const payload_bytes = bytes.len - header_len;
    if (payload_bytes < header.payload_bytes) return error.UnexpectedEndOfStream;
    if (payload_bytes > header.payload_bytes) return error.TrailingBlockData;
    if (checksum(bytes) != header.checksum) return error.ChecksumMismatch;
    return header;
}

/// Covers the header up to the checksum, its last field, and then the payload.
fn checksum(bytes: []const u8) u32 {
    return crc32.update(crc32.hash(bytes[0..common.checksum_offset]), bytes[header_len..]);
}

// --- Tests ---

test {
    _ = @import("block_streams.zig");
    _ = @import("block_curve.zig");
    _ = @import("block_shift.zig");
}
