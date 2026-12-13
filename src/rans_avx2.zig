//! The loops of `rans.zig` over whole groups of states, for eight states at a time. x86-64 programs
//! hold this file as an object of its own, built for AVX2, and call it on CPUs that have it.
//!
//! The 16-bit words that a step gives or needs move from and to their states by a permutation, taken
//! from a table with an entry for each set of eight states. Order 0 gathers its eight table entries.
//! Order 1 loads them one by one, which is faster for its larger tables, and collects the bytes of
//! four steps before it stores them.
//!
//! The quotient of a state and a frequency comes from a division of doubles. It is below 2^20, and
//! its fraction is a multiple of 1 / 4096, so rounding never lifts it to the next whole number.

const std = @import("std");
const rans = @import("rans.zig");

const STATES_0 = rans.STATES_0;
const STATES_1 = rans.STATES_1;
const CONTEXTS = rans.CONTEXTS;
const SLOTS: V8 = @splat(rans.TOTAL - 1);

const V8 = @Vector(8, u32);
const Words = [*]align(1) u16;

// --- Order 0 ---

export fn mzarc_rans_encode_0(
    states: *[STATES_0]u32,
    symbols: *const [256]u32,
    input: [*]const u8,
    len: usize,
    words: Words,
    top: usize,
) callconv(.c) usize {
    var vectors: [STATES_0 / 8]V8 = @bitCast(states.*);
    var word = top;
    var i = len;
    while (i > 0) {
        i -= STATES_0;
        comptime var k = vectors.len;
        inline while (k > 0) {
            k -= 1;
            var group: [8]u32 = undefined;
            inline for (0..8) |lane| group[lane] = symbols[input[i + 8 * k + lane]];
            word = encodeStep(&vectors[k], group, words, word);
        }
    }
    states.* = @bitCast(vectors);
    return word;
}

export fn mzarc_rans_decode_0(
    states: *[STATES_0]u32,
    table: *const rans.DecodeTable,
    body: [*]const u8,
    start: usize,
    limit: usize,
    out: [*]u8,
    len: usize,
) callconv(.c) usize {
    var vectors: [STATES_0 / 8]V8 = @bitCast(states.*);
    var at = start;
    var i: usize = 0;
    while (i < len and at <= limit) : (i += STATES_0) {
        inline for (&vectors, 0..) |*vector, k| {
            const entries = gather(table, vector.* & SLOTS);
            at = decodeStep(vector, entries, body, at);
            out[i + 8 * k ..][0..8].* = @as(@Vector(8, u8), @truncate(entries >> @splat(24)));
        }
    }
    states.* = @bitCast(vectors);
    return at;
}

// --- Order 1 ---

export fn mzarc_rans_encode_1(
    states: *[STATES_1]u32,
    symbols: *const [CONTEXTS][256]u32,
    input: [*]const u8,
    stretch: usize,
    words: Words,
    top: usize,
) callconv(.c) usize {
    var vectors: [STATES_1 / 8]V8 = @bitCast(states.*);
    var word = top;
    var i = stretch;
    while (i > 0) {
        i -= 1;
        comptime var k = vectors.len;
        inline while (k > 0) {
            k -= 1;
            var group: [8]u32 = undefined;
            inline for (0..8) |lane| {
                const first = (8 * k + lane) * stretch;
                group[lane] = if (i == 0) symbols[0][input[first]] else pair: {
                    const bytes: u32 = std.mem.readInt(u16, input[first + i - 1 ..][0..2], .little);
                    break :pair symbols[rans.context(@truncate(bytes))][bytes >> 8];
                };
            }
            word = encodeStep(&vectors[k], group, words, word);
        }
    }
    states.* = @bitCast(vectors);
    return word;
}

export fn mzarc_rans_decode_1(
    states: *[STATES_1]u32,
    tables: *const [CONTEXTS]rans.DecodeTable,
    body: [*]const u8,
    start: usize,
    limit: usize,
    out: [*]u8,
    stretch: usize,
) callconv(.c) usize {
    const entries_of: [*]const u32 = @ptrCast(tables);
    var vectors: [STATES_1 / 8]V8 = @bitCast(states.*);
    var before: [STATES_1 / 8]V8 = @splat(@splat(0));
    var decoded: [STATES_1 / 8]V8 = @splat(@splat(0));
    var at = start;
    var i: usize = 0;
    while (i < stretch and at <= limit) : (i += 1) {
        inline for (&vectors, &before, &decoded) |*vector, *bytes, *last_four| {
            const contexts = (bytes.* >> @splat(6)) << @splat(rans.FREQUENCY_BITS);
            const places: [8]u32 = contexts | (vector.* & SLOTS);
            var entries: [8]u32 = undefined;
            inline for (&entries, places) |*entry, place| entry.* = entries_of[place];
            at = decodeStep(vector, entries, body, at);
            bytes.* = @as(V8, entries) >> @splat(24);
            last_four.* = (last_four.* >> @splat(8)) | (bytes.* << @splat(24));
        }
        if (i % 4 == 3) storeBytes(&decoded, out, stretch, i - 3, 4);
    }
    if (i % 4 != 0) {
        for (&decoded) |*last| last.* >>= @splat(@intCast(8 * (4 - i % 4)));
        storeBytes(&decoded, out, stretch, i - i % 4, i % 4);
    }
    states.* = @bitCast(vectors);
    return at;
}

inline fn storeBytes(decoded: *const [STATES_1 / 8]V8, out: [*]u8, stretch: usize, from: usize, count: usize) void {
    inline for (decoded, 0..) |words, k| {
        const each: [8]u32 = words;
        inline for (each, 0..) |word, lane| {
            const bytes: [4]u8 = @bitCast(word);
            const place = out + (8 * k + lane) * stretch + from;
            if (count == 4) place[0..4].* = bytes else @memcpy(place[0..count], bytes[0..count]);
        }
    }
}

// --- Eight symbols ---

inline fn encodeStep(vector: *V8, symbols: V8, words: Words, top: usize) usize {
    const frequency = symbols & @as(V8, @splat(2 * rans.TOTAL - 1));
    const full = (vector.* >> @splat(20)) >= frequency;
    const set: u8 = @bitCast(full);
    const given: *align(1) [8]u16 = @ptrCast(words + top - 8);
    given.* = @as(@Vector(8, u16), @truncate(permute(vector.*, GIVEN[set])));
    const rest = @select(u32, full, vector.* >> @splat(16), vector.*);
    const quotient = divide(rest, frequency);
    vector.* = (quotient << @splat(rans.FREQUENCY_BITS)) + (rest - quotient * frequency) + (symbols >> @splat(rans.START_SHIFT));
    return top - @popCount(set);
}

inline fn decodeStep(vector: *V8, entries: V8, body: [*]const u8, at: usize) usize {
    const frequency = ((entries >> @splat(12)) & @as(V8, @splat(0xfff))) + @as(V8, @splat(1));
    const rest = frequency * (vector.* >> @splat(rans.FREQUENCY_BITS)) + (entries & @as(V8, @splat(0xfff)));
    const low = rest < @as(V8, @splat(rans.LOWEST_STATE));
    const set: u8 = @bitCast(low);
    const words: @Vector(8, u16) = @bitCast(body[at..][0..16].*);
    vector.* = @select(u32, low, (rest << @splat(16)) | permute(words, NEEDED[set]), rest);
    return at + 2 * @as(usize, @popCount(set));
}

inline fn divide(numerator: V8, denominator: V8) V8 {
    const F8 = @Vector(8, f64);
    const quotient = @as(F8, @floatFromInt(numerator)) / @as(F8, @floatFromInt(denominator));
    return @intCast(@as(@Vector(8, i32), @intFromFloat(quotient)));
}

const NEEDED: [256][8]u32 = blk: {
    @setEvalBranchQuota(10_000);
    var table: [256][8]u32 = undefined;
    for (&table, 0..) |*entry, set| {
        var word = 0;
        for (entry, 0..) |*index, lane| {
            index.* = word;
            word += set >> lane & 1;
        }
    }
    break :blk table;
};

const GIVEN: [256][8]u32 = blk: {
    @setEvalBranchQuota(20_000);
    var table: [256][8]u32 = @splat(@splat(0));
    for (&table, 0..) |*entry, set| {
        var word = 8 - @popCount(@as(u8, set));
        for (0..8) |lane| if (set >> lane & 1 != 0) {
            entry[word] = lane;
            word += 1;
        };
    }
    break :blk table;
};

inline fn permute(vector: V8, indices: V8) V8 {
    return asm ("vpermd %[vector], %[indices], %[result]"
        : [result] "=x" (-> V8),
        : [vector] "x" (vector),
          [indices] "x" (indices),
    );
}

inline fn gather(table: *const rans.DecodeTable, indices: V8) V8 {
    var result: V8 = @splat(0);
    var mask: V8 = @splat(0xffff_ffff);
    asm volatile ("vpgatherdd %[mask], (%[table],%[indices],4), %[result]"
        : [result] "+&x" (result),
          [mask] "+&x" (mask),
        : [table] "r" (table),
          [indices] "x" (indices),
        : .{ .memory = true });
    return result;
}
