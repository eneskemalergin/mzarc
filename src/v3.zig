//! Tells whether the exact mode's x86-64-v3 instance is linked and this CPU can run it.
//!
//! A release build targets the architecture's baseline. On x86-64 it also links the exact mode built
//! for x86-64-v3, with AVX2, as one object (`v3_object.zig`), and `exact_dispatch.zig` calls that
//! instance where `usable` says so. Both write the same bytes and read each other's.

const std = @import("std");
const builtin = @import("builtin");

/// Whether the object is part of this build.
pub const linked = @import("v3_options").linked;

var cache: enum { unknown, no, yes } = .unknown;

pub fn usable() bool {
    if (!linked) return false;
    if (cache == .unknown) cache = if (detect()) .yes else .no;
    return cache == .yes;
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

fn detect() bool {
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
