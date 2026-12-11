//! Runs the exact-mode codec on the best instance for this CPU (`v3.zig`). Without AVX2 the rANS
//! kernels run one lane at a time.

const std = @import("std");
const v3 = @import("v3");
const archive = @import("exact_archive.zig");

pub const Source = archive.Source;
pub const Sink = archive.Sink;
pub const Error = archive.Error;

const instance = if (v3.linked) struct {
    const Entry = *const fn (*const Source, *const Sink) callconv(.c) u8;
    const encode = @extern(Entry, .{ .name = "mzarc_v3_exact_encode" });
    const decode = @extern(Entry, .{ .name = "mzarc_v3_exact_decode" });
} else struct {};

/// Writes the block stream of the document read from `source` to `sink`.
pub fn encode(gpa: std.mem.Allocator, source: Source, sink: Sink) Error!void {
    if (v3.linked and v3.usable()) return @as(archive.Status, @enumFromInt(instance.encode(&source, &sink))).check();
    return archive.encode(gpa, source, sink);
}

/// Restores the document from the block stream read from `source` into `sink`.
pub fn decode(gpa: std.mem.Allocator, source: Source, sink: Sink) Error!void {
    if (v3.linked and v3.usable()) return @as(archive.Status, @enumFromInt(instance.decode(&source, &sink))).check();
    return archive.decode(gpa, source, sink);
}

// --- Tests ---

test {
    _ = @import("exact_numbers.zig");
    _ = @import("exact_text.zig");
    _ = @import("exact_arrays.zig");
    _ = @import("exact_archive.zig");
}
