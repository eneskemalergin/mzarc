//! The x86-64-v3 instance of the exact-mode codec: `exact_archive.zig` built again for
//! x86-64-v3 (with AVX2) as a separate object, exporting C-callable entry points that
//! `exact_dispatch.zig` calls on CPUs that have the features.
//!
//! The object allocates from its own allocator, the same kind the CLI uses.

const std = @import("std");
const archive = @import("exact_archive.zig");

var allocator: std.heap.DebugAllocator(.{}) = .init;

fn encode(source: *const archive.Source, sink: *const archive.Sink) callconv(.c) u8 {
    return @intFromEnum(archive.Status.of(archive.encode(allocator.allocator(), source.*, sink.*)));
}

fn decode(source: *const archive.Source, sink: *const archive.Sink) callconv(.c) u8 {
    return @intFromEnum(archive.Status.of(archive.decode(allocator.allocator(), source.*, sink.*)));
}

comptime {
    @export(&encode, .{ .name = "mzarc_exact_v3_encode" });
    @export(&decode, .{ .name = "mzarc_exact_v3_decode" });
}
