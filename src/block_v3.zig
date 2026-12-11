//! The C boundary between the block codec and its x86-64-v3 instance: the types that cross it and
//! the callers. `v3_object.zig` implements the entry points with the same types.

const std = @import("std");
const RawSpectrum = @import("binary_reader").RawSpectrum;
const v3 = @import("v3");
const common = @import("block_common.zig");
const encoding = @import("block_encode.zig");
const decoding = @import("block_decode.zig");

/// A spectrum of a block to encode.
pub const Spectrum = extern struct {
    mz: [*]f64,
    mz_len: usize,
    intensity: [*]f32,
    intensity_len: usize,
    precursor_mz: f64,
    index: u32,
    scan_id: u32,
    rt_seconds: f32,
    ms_level: u8,

    fn pack(s: RawSpectrum, index: u32) Spectrum {
        return .{
            .mz = s.mz.ptr,
            .mz_len = s.mz.len,
            .intensity = s.intensity.ptr,
            .intensity_len = s.intensity.len,
            .precursor_mz = s.precursor_mz,
            .index = index,
            .scan_id = s.scan_id,
            .rt_seconds = s.rt_seconds,
            .ms_level = s.ms_level,
        };
    }

    pub fn unpack(self: Spectrum) RawSpectrum {
        return .{
            .scan_id = self.scan_id,
            .rt_seconds = self.rt_seconds,
            .ms_level = self.ms_level,
            .precursor_mz = self.precursor_mz,
            .mz = self.mz[0..self.mz_len],
            .intensity = self.intensity[0..self.intensity_len],
        };
    }
};

pub const Options = extern struct {
    mz_scale_factor: u32,
    intensity_quant: u16,
    lossy: bool,
};

/// The name of a call's error, empty when it had none. The two sides are compiled apart, so an
/// error's number differs between them.
pub const Failure = extern struct {
    name: [*]const u8 = "",
    len: usize = 0,

    pub fn of(err: anyerror) Failure {
        const name = @errorName(err);
        return .{ .name = name.ptr, .len = name.len };
    }

    /// Returns the error as one of `E`, the set the same function has on this side.
    fn check(self: Failure, comptime E: type) E!void {
        if (self.len == 0) return;
        inline for (@typeInfo(E).error_set.?) |known| {
            if (std.mem.eql(u8, self.name[0..self.len], known.name)) return @field(E, known.name);
        }
        unreachable;
    }
};

pub const Parts = extern struct {
    spectra: usize = 0,
    intensity: usize = 0,
    mz: usize = 0,

    pub fn pack(parts: common.BlockParts) Parts {
        return .{ .spectra = parts.spectra, .intensity = parts.intensity, .mz = parts.mz };
    }

    fn unpack(self: Parts) common.BlockParts {
        return .{ .spectra = self.spectra, .intensity = self.intensity, .mz = self.mz };
    }
};

pub const Encoded = extern struct {
    failure: Failure = .{},
    parts: Parts = .{},
    bytes: [*]u8 = undefined,
    len: usize = 0,
};

/// The columns of a decoded block, whose lengths the block's header gives.
pub const Decoded = extern struct {
    failure: Failure = .{},
    parts: Parts = .{},
    indices: [*]const u32 = undefined,
    scan_ids: [*]const u32 = undefined,
    rt_seconds: [*]const f32 = undefined,
    precursor_mz: [*]const f64 = undefined,
    peak_counts: [*]const u32 = undefined,
    mz: [*]f64 = undefined,
    intensity: [*]f32 = undefined,

    pub fn of(decoded: common.Columns, parts: common.BlockParts) Decoded {
        return .{
            .parts = .pack(parts),
            .indices = decoded.indices.ptr,
            .scan_ids = decoded.scan_ids.ptr,
            .rt_seconds = decoded.rt_seconds.ptr,
            .precursor_mz = decoded.precursor_mz.ptr,
            .peak_counts = decoded.peak_counts.ptr,
            .mz = decoded.mz.ptr,
            .intensity = decoded.intensity.ptr,
        };
    }

    fn columns(self: Decoded, spectra: usize, peaks: usize) common.Columns {
        return .{
            .indices = self.indices[0..spectra],
            .scan_ids = self.scan_ids[0..spectra],
            .rt_seconds = self.rt_seconds[0..spectra],
            .precursor_mz = self.precursor_mz[0..spectra],
            .peak_counts = self.peak_counts[0..spectra],
            .mz = self.mz[0..peaks],
            .intensity = self.intensity[0..peaks],
        };
    }
};

const Handle = *anyopaque;

const entries = if (v3.linked) struct {
    const createEncoder = @extern(*const fn () callconv(.c) ?Handle, .{ .name = "mzarc_v3_block_encoder_create" });
    const destroyEncoder = @extern(*const fn (Handle) callconv(.c) void, .{ .name = "mzarc_v3_block_encoder_destroy" });
    const encode = @extern(*const fn (Handle, [*]const Spectrum, usize, *const Options, *Encoded) callconv(.c) void, .{ .name = "mzarc_v3_block_encode" });
    const createDecoder = @extern(*const fn () callconv(.c) ?Handle, .{ .name = "mzarc_v3_block_decoder_create" });
    const destroyDecoder = @extern(*const fn (Handle) callconv(.c) void, .{ .name = "mzarc_v3_block_decoder_destroy" });
    const Decode = *const fn (Handle, [*]const u8, usize, *Decoded) callconv(.c) void;
    const decode = @extern(Decode, .{ .name = "mzarc_v3_block_decode" });
    const decodeSpectra = @extern(Decode, .{ .name = "mzarc_v3_block_decode_spectra" });
} else struct {};

fn ErrorsOf(comptime function: anytype) type {
    return @typeInfo(@typeInfo(@TypeOf(function)).@"fn".return_type.?).error_union.error_set;
}

/// `block_encode.Encoder` in the instance, which allocates by itself.
pub const Encoder = struct {
    handle: Handle,
    parts: common.BlockParts = .{},

    pub fn init() error{OutOfMemory}!Encoder {
        if (!v3.linked) unreachable;
        return .{ .handle = entries.createEncoder() orelse return error.OutOfMemory };
    }

    pub fn deinit(self: *Encoder) void {
        if (!v3.linked) unreachable;
        entries.destroyEncoder(self.handle);
    }

    pub fn encode(self: *Encoder, spectra: []const RawSpectrum, indices: []const u32, options: common.EncodeOptions) ErrorsOf(encoding.Encoder.encode)![]u8 {
        if (!v3.linked) unreachable;
        if (spectra.len > common.max_block_spectra) return error.BlockResourceLimit;
        var list: [common.max_block_spectra]Spectrum = undefined;
        for (spectra, indices, list[0..spectra.len]) |s, index, *out| out.* = .pack(s, index);
        var result: Encoded = .{};
        entries.encode(self.handle, &list, spectra.len, &.{
            .mz_scale_factor = options.mz_scale_factor,
            .intensity_quant = options.intensity_quant,
            .lossy = options.mode == .lossy,
        }, &result);
        try result.failure.check(ErrorsOf(encoding.Encoder.encode));
        self.parts = result.parts.unpack();
        return result.bytes[0..result.len];
    }
};

/// `block_decode.Decoder` in the instance, which allocates by itself.
pub const Decoder = struct {
    handle: Handle,
    parts: common.BlockParts = .{},

    pub fn init() error{OutOfMemory}!Decoder {
        if (!v3.linked) unreachable;
        return .{ .handle = entries.createDecoder() orelse return error.OutOfMemory };
    }

    pub fn deinit(self: *Decoder) void {
        if (!v3.linked) unreachable;
        entries.destroyDecoder(self.handle);
    }

    /// Takes the header with the payload, as they lie in a block.
    pub fn decode(self: *Decoder, header: common.BlockHeader, bytes: []const u8) ErrorsOf(decoding.Decoder.decode)!common.Columns {
        if (!v3.linked) unreachable;
        var result: Decoded = .{};
        entries.decode(self.handle, bytes.ptr, bytes.len, &result);
        try result.failure.check(ErrorsOf(decoding.Decoder.decode));
        self.parts = result.parts.unpack();
        return result.columns(header.spectrum_count, header.total_peaks);
    }

    pub fn decodeSpectra(self: *Decoder, header: common.BlockHeader, bytes: []const u8) ErrorsOf(decoding.Decoder.decodeSpectra)!common.Columns {
        if (!v3.linked) unreachable;
        var result: Decoded = .{};
        entries.decodeSpectra(self.handle, bytes.ptr, bytes.len, &result);
        try result.failure.check(ErrorsOf(decoding.Decoder.decodeSpectra));
        return result.columns(header.spectrum_count, 0);
    }
};
