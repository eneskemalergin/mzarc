//! The compressor's block stream built again for x86-64-v3 (with AVX2), as an object of its own that
//! `exact_dispatch.zig` calls on CPUs that have the features. It allocates from its own allocator, of
//! the same kind the command uses.

const std = @import("std");
const archive = @import("exact_archive.zig");

var allocator: std.heap.DebugAllocator(.{}) = .init;

fn encodeExact(source: *const archive.Source, sink: *const archive.Sink) callconv(.c) u8 {
    return @intFromEnum(archive.Status.of(archive.encode(allocator.allocator(), source.*, sink.*)));
}

fn decodeExact(source: *const archive.Source, sink: *const archive.Sink) callconv(.c) u8 {
    return @intFromEnum(archive.Status.of(archive.decode(allocator.allocator(), source.*, sink.*)));
}

comptime {
    @export(&encodeExact, .{ .name = "mzarc_v3_exact_encode" });
    @export(&decodeExact, .{ .name = "mzarc_v3_exact_decode" });
}
