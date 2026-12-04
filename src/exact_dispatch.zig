//! Runs the exact-mode codec on the best instance for this CPU.
//!
//! A release build targets the architecture's baseline, where the rANS kernels run one lane at
//! a time. On x86-64 it also links the codec built for x86-64-v3 (`exact_v3.zig`) and calls that
//! instance when the CPU and the operating system support every x86-64-v3 feature. Both
//! instances write the same archive bytes and read each other's archives.

const std = @import("std");
const builtin = @import("builtin");
const options = @import("exact_options");
const archive = @import("exact_archive.zig");

pub const Source = archive.Source;
pub const Sink = archive.Sink;
pub const Error = archive.Error;

const v3 = if (options.v3_object) struct {
    const Entry = *const fn (*const Source, *const Sink) callconv(.c) u8;
    const encode = @extern(Entry, .{ .name = "mzarc_exact_v3_encode" });
    const decode = @extern(Entry, .{ .name = "mzarc_exact_v3_decode" });
} else struct {};

/// Writes the block stream of the document read from `source` to `sink`.
pub fn encode(gpa: std.mem.Allocator, source: Source, sink: Sink) Error!void {
    if (options.v3_object and v3Usable()) return @as(archive.Status, @enumFromInt(v3.encode(&source, &sink))).check();
    return archive.encode(gpa, source, sink);
}

/// Restores the document from the block stream read from `source` into `sink`.
pub fn decode(gpa: std.mem.Allocator, source: Source, sink: Sink) Error!void {
    if (options.v3_object and v3Usable()) return @as(archive.Status, @enumFromInt(v3.decode(&source, &sink))).check();
    return archive.decode(gpa, source, sink);
}

/// Which instance runs on this machine, for diagnostics and tests.
pub fn instance() enum { native, x86_64_v3, baseline } {
    if (options.v3_object) return if (v3Usable()) .x86_64_v3 else .baseline;
    return .native;
}

var v3_cache: u8 = 0;

fn v3Usable() bool {
    if (v3_cache == 0) v3_cache = if (detectV3()) 2 else 1;
    return v3_cache == 2;
}

// x86-64-v3 bits (and PCLMUL, which the object's deflate checksum kernels use). Leaf 1 ECX:
// SSE3, PCLMUL, SSSE3, FMA, CX16, SSE4.1, SSE4.2, MOVBE, POPCNT, XSAVE, OSXSAVE, AVX, F16C.
// Leaf 7 EBX: BMI1, AVX2, BMI2. Leaf 0x80000001 ECX: LAHF, LZCNT.
const leaf1_bits: u32 = (1 << 0) | (1 << 1) | (1 << 9) | (1 << 12) | (1 << 13) | (1 << 19) | (1 << 20) |
    (1 << 22) | (1 << 23) | (1 << 26) | (1 << 27) | (1 << 28) | (1 << 29);
const leaf7_bits: u32 = (1 << 3) | (1 << 5) | (1 << 8);
const extended_bits: u32 = (1 << 0) | (1 << 5);
/// XCR0 bits 1 and 2: the operating system saves SSE and AVX state.
const avx_state: u32 = 0b110;

fn detectV3() bool {
    if (builtin.cpu.arch != .x86_64) return false;
    if (cpuid(0, 0).eax < 7 or cpuid(0x80000000, 0).eax < 0x80000001) return false;
    const leaf1 = cpuid(1, 0).ecx;
    if (leaf1 & leaf1_bits != leaf1_bits) return false;
    const xcr0 = asm volatile ("xgetbv"
        : [_] "={eax}" (-> u32),
        : [_] "{ecx}" (@as(u32, 0)),
        : .{ .edx = true });
    if (xcr0 & avx_state != avx_state) return false;
    return cpuid(7, 0).ebx & leaf7_bits == leaf7_bits and cpuid(0x80000001, 0).ecx & extended_bits == extended_bits;
}

fn cpuid(leaf: u32, subleaf: u32) struct { eax: u32, ebx: u32, ecx: u32 } {
    var eax: u32 = undefined;
    var ebx: u32 = undefined;
    var ecx: u32 = undefined;
    asm volatile ("cpuid"
        : [_] "={eax}" (eax),
          [_] "={ebx}" (ebx),
          [_] "={ecx}" (ecx),
        : [_] "{eax}" (leaf),
          [_] "{ecx}" (subleaf),
        : .{ .edx = true });
    return .{ .eax = eax, .ebx = ebx, .ecx = ecx };
}

// --- Tests ---

test {
    _ = @import("exact_rans.zig");
    _ = @import("exact_rans_simd.zig");
    _ = @import("exact_numbers.zig");
    _ = @import("exact_text.zig");
    _ = @import("exact_arrays.zig");
    _ = @import("exact_archive.zig");
}
