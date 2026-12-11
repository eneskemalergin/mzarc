//! The x86-64-v3 instance of both codecs: `exact_archive.zig` and the block codec built again for
//! x86-64-v3 (with AVX2) as a separate object. It exports C-callable entry points that
//! `exact_dispatch.zig` and `block_v3.zig` call on CPUs that have the features.
//!
//! The object allocates from its own allocator, the same kind the CLI uses.

const std = @import("std");
const RawSpectrum = @import("binary_reader").RawSpectrum;
const archive = @import("exact_archive.zig");
const block = @import("block_common.zig");
const boundary = @import("block_v3.zig");
const BlockEncoder = @import("block_encode.zig").Encoder;
const BlockDecoder = @import("block_decode.zig").Decoder;

var allocator: std.heap.DebugAllocator(.{}) = .init;

fn encodeExact(source: *const archive.Source, sink: *const archive.Sink) callconv(.c) u8 {
    return @intFromEnum(archive.Status.of(archive.encode(allocator.allocator(), source.*, sink.*)));
}

fn decodeExact(source: *const archive.Source, sink: *const archive.Sink) callconv(.c) u8 {
    return @intFromEnum(archive.Status.of(archive.decode(allocator.allocator(), source.*, sink.*)));
}

fn Handles(comptime T: type) type {
    return struct {
        fn create() callconv(.c) ?*T {
            const gpa = allocator.allocator();
            const handle = gpa.create(T) catch return null;
            handle.* = T.init(gpa) catch {
                gpa.destroy(handle);
                return null;
            };
            return handle;
        }

        fn destroy(handle: *T) callconv(.c) void {
            handle.deinit();
            allocator.allocator().destroy(handle);
        }
    };
}

fn encodeBlock(encoder: *BlockEncoder, spectra: [*]const boundary.Spectrum, count: usize, options: *const boundary.Options, result: *boundary.Encoded) callconv(.c) void {
    var list: [block.max_block_spectra]RawSpectrum = undefined;
    var indices: [block.max_block_spectra]u32 = undefined;
    for (spectra[0..count], list[0..count], indices[0..count]) |s, *out, *index| {
        out.* = s.unpack();
        index.* = s.index;
    }
    const bytes = encoder.encode(list[0..count], indices[0..count], .{
        .mode = if (options.lossy) .lossy else .lossless,
        .mz_scale_factor = options.mz_scale_factor,
        .intensity_quant = options.intensity_quant,
    }) catch |err| {
        result.failure = .of(err);
        return;
    };
    result.* = .{ .parts = .pack(encoder.parts), .bytes = bytes.ptr, .len = bytes.len };
}

fn decodeBlock(decoder: *BlockDecoder, bytes: [*]const u8, len: usize, result: *boundary.Decoded) callconv(.c) void {
    const columns = decodeColumns(decoder, bytes[0..len]) catch |err| {
        result.failure = .of(err);
        return;
    };
    result.* = .of(columns, decoder.parts);
}

fn decodeColumns(decoder: *BlockDecoder, bytes: []const u8) !block.Columns {
    return decoder.decode(try .read(bytes), bytes);
}

fn decodeBlockSpectra(decoder: *BlockDecoder, bytes: [*]const u8, len: usize, result: *boundary.Decoded) callconv(.c) void {
    const columns = decodeWithoutPeaks(decoder, bytes[0..len]) catch |err| {
        result.failure = .of(err);
        return;
    };
    result.* = .of(columns, .{});
}

fn decodeWithoutPeaks(decoder: *BlockDecoder, bytes: []const u8) !block.Columns {
    return decoder.decodeSpectra(try .read(bytes), bytes);
}

comptime {
    @export(&encodeExact, .{ .name = "mzarc_v3_exact_encode" });
    @export(&decodeExact, .{ .name = "mzarc_v3_exact_decode" });
    @export(&Handles(BlockEncoder).create, .{ .name = "mzarc_v3_block_encoder_create" });
    @export(&Handles(BlockEncoder).destroy, .{ .name = "mzarc_v3_block_encoder_destroy" });
    @export(&encodeBlock, .{ .name = "mzarc_v3_block_encode" });
    @export(&Handles(BlockDecoder).create, .{ .name = "mzarc_v3_block_decoder_create" });
    @export(&Handles(BlockDecoder).destroy, .{ .name = "mzarc_v3_block_decoder_destroy" });
    @export(&decodeBlock, .{ .name = "mzarc_v3_block_decode" });
    @export(&decodeBlockSpectra, .{ .name = "mzarc_v3_block_decode_spectra" });
}
