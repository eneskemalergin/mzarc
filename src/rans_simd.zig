//! Vector encoders and decoders for the two rANS chunk coders: interleaved order-0 with 32 lanes
//! (`rans.O0(32)`), which the block codec and the exact mode use, and segmented order-1 with 48
//! lanes, 12-bit frequencies, and four contexts (`rans.IntP(48, 12)`, context shift 6), which the
//! exact mode uses. Each writes and reads exactly the bytes of its scalar reference.
//!
//! With AVX2 eight lanes move at once: table lookups gather eight entries, and the 16-bit
//! words a step needs or emits are moved to or from their lanes with `vpermd` and a 256-entry
//! index table. Without AVX2 the same loops run one lane at a time.
//!
//! The encoders divide exactly. A state x < 2^32 over a frequency f <= 4096 has a fraction that is
//! a multiple of 1 / f, so a quotient that is less than 1 / 4096 too large still has the right
//! whole part. The AVX2 quotient comes from double-precision division, the scalar one from a
//! product with a reciprocal.

const std = @import("std");
const builtin = @import("builtin");
const rans = @import("rans_scalar.zig");

const Allocator = std.mem.Allocator;
const P = 12;
const prec: u32 = 1 << P;
const word_lower = rans.word_lower;
const V8 = @Vector(8, u32);
const F4 = @Vector(4, f64);
const I4 = @Vector(4, i32);

/// Whether this build runs the AVX2 paths: an x86-64 target with AVX2, compiled by LLVM (the
/// self-hosted backend does not assemble `vpgatherdd`).
pub const has_avx2 = builtin.cpu.arch == .x86_64 and builtin.zig_backend == .stage2_llvm and
    std.Target.x86.featureSetHas(builtin.cpu.features, .avx2);

/// Lanes of the order-0 coder.
pub const o0_lanes = 32;
/// Lanes of the order-1 coder.
pub const o1_lanes = 48;
/// Bytes a decoder may load past the last word: a group's words are loaded together.
pub const o0_pad = 2 * o0_lanes + 2;
pub const o1_pad = 2 * o1_lanes + 2;
/// Context shift of the order-1 coder: the previous byte's top two bits pick one of four tables.
pub const o1_shift: u3 = 6;
const o1_contexts = 256 >> o1_shift;

pub const O0 = rans.O0(o0_lanes);
pub const O1 = rans.IntP(o1_lanes, P);

/// A built order-0 decode table: per slot the symbol (bits 24..31), its frequency minus one
/// (bits 12..23), and the slot's offset inside the symbol's range (bits 0..11).
pub const O0Table = [prec]u32;
/// Built order-1 decode tables, one `O0Table` per context.
pub const O1Tables = [o1_contexts * prec]u32;

// --- Shared vector steps ---

/// For each 8-bit need mask, the source word of every lane: lane k takes the word whose index is
/// the number of needing lanes below k.
const refill_lut: [256][8]u32 = blk: {
    @setEvalBranchQuota(10000);
    var t: [256][8]u32 = undefined;
    for (0..256) |m| {
        var c: u32 = 0;
        for (0..8) |k| {
            t[m][k] = c;
            if (m & (1 << k) != 0) c += 1;
        }
    }
    break :blk t;
};

/// For each 8-bit emit mask, the source lane of each of eight output words: the emitting lanes,
/// ascending, in the top positions; the rest (overwritten later) below.
const emit_lut: [256][8]u32 = blk: {
    @setEvalBranchQuota(20000);
    var t: [256][8]u32 = undefined;
    for (0..256) |m| {
        const cnt = @popCount(@as(u8, m));
        var o = 8 - cnt;
        for (0..8) |k| t[m][k] = 0;
        for (0..8) |k| {
            if (m & (1 << k) != 0) {
                t[m][o] = k;
                o += 1;
            }
        }
    }
    break :blk t;
};

inline fn gather(base: [*]const u32, idx: V8) V8 {
    var dst: V8 = @splat(0);
    var mask: V8 = @splat(0xffff_ffff);
    asm volatile ("vpgatherdd %[mask], (%[base],%[idx],4), %[dst]"
        : [dst] "+&x" (dst),
          [mask] "+&x" (mask),
        : [base] "r" (base),
          [idx] "x" (idx),
        : .{ .memory = true });
    return dst;
}

inline fn permute(src: V8, idx: [8]u32) V8 {
    const iv: V8 = idx;
    return asm ("vpermd %[src], %[idx], %[dst]"
        : [dst] "=x" (-> V8),
        : [src] "x" (src),
          [idx] "x" (iv),
    );
}

/// Decodes one symbol per lane from table entries `e` and refills from `enc[p..]`.
inline fn decodeStep(x: *V8, e: V8, enc: []const u8, p: *usize) void {
    const x0 = x.*;
    const f = ((e >> @splat(12)) & @as(V8, @splat(0xfff))) + @as(V8, @splat(1));
    var xn = f * (x0 >> @splat(P)) + (e & @as(V8, @splat(0xfff)));
    const need = xn < @as(V8, @splat(word_lower));
    const m: u8 = @bitCast(need);
    const words16: @Vector(8, u16) = @bitCast(enc[p.*..][0..16].*);
    const words: V8 = words16;
    xn = @select(u32, need, (xn << @splat(16)) | permute(words, refill_lut[m]), xn);
    p.* += @as(usize, @popCount(m)) << 1;
    x.* = xn;
}

/// 1 for true, in a form the compiler cannot turn into a branch. Whether a state takes a word is
/// as hard to predict as the data are to compress.
inline fn flagBit(flag: bool) u32 {
    const v: u32 = @intFromBool(flag);
    if (builtin.zig_backend != .stage2_llvm) return v;
    return asm (""
        : [out] "=r" (-> u32),
        : [in] "0" (v),
    );
}

/// One scalar decode step with an entry of the same layout.
inline fn decodeOne(x: *u32, e: u32, enc: []const u8, p: *usize) void {
    const v = (((e >> 12) & 0xfff) + 1) * (x.* >> P) + (e & 0xfff);
    const w: u32 = std.mem.readInt(u16, enc[p.*..][0..2], .little);
    const need = flagBit(v < word_lower);
    x.* = (v << @intCast(16 * need)) | (w & (0 -% need));
    p.* += 2 * need;
}

/// `x / f` for eight lanes, exactly; see the module comment.
inline fn quotient(x: V8, f: V8) V8 {
    // u32 -> f64 exactly: flip the top bit, convert as signed, add 2^31 back.
    const xs: @Vector(8, i32) = @bitCast(x ^ @as(V8, @splat(0x8000_0000)));
    const fs: @Vector(8, i32) = @bitCast(f);
    const bias: F4 = @splat(2147483648.0);
    const lo_x: F4 = @as(F4, @floatFromInt(@shuffle(i32, xs, undefined, [4]i32{ 0, 1, 2, 3 }))) + bias;
    const hi_x: F4 = @as(F4, @floatFromInt(@shuffle(i32, xs, undefined, [4]i32{ 4, 5, 6, 7 }))) + bias;
    const lo_q: I4 = @intFromFloat(@floor(lo_x / @as(F4, @floatFromInt(@shuffle(i32, fs, undefined, [4]i32{ 0, 1, 2, 3 })))));
    const hi_q: I4 = @intFromFloat(@floor(hi_x / @as(F4, @floatFromInt(@shuffle(i32, fs, undefined, [4]i32{ 4, 5, 6, 7 })))));
    var q: V8 = @bitCast(@as(@Vector(8, i32), @shuffle(i32, lo_q, hi_q, [8]i32{ 0, 1, 2, 3, -1, -2, -3, -4 })));
    const r = x -% q *% f;
    q +%= @select(u32, r >= f, @as(V8, @splat(1)), @as(V8, @splat(0)));
    return q;
}

/// Encodes one symbol per lane; `e` holds each lane's frequency (bits 0..12) and cumulative
/// start (bits 13..). Emitted words go just below `wp`, lowest lane lowest.
inline fn encodeStep(x: *V8, e: V8, words: [*]align(1) u16, wp: *usize) void {
    const f = e & @as(V8, @splat(0x1fff));
    const start = e >> @splat(13);
    var v = x.*;
    // The scalar bound 2^20 * f, which never triggers at f = 4096.
    const emit = (v >> @splat(20)) >= f;
    const m: u8 = @bitCast(emit);
    const w16: @Vector(8, u16) = @truncate(permute(v, emit_lut[m]));
    const dst: *align(1) [8]u16 = @ptrCast(words + wp.* - 8);
    dst.* = w16;
    wp.* -= @popCount(m);
    v = @select(u32, emit, v >> @splat(16), v);
    const q = quotient(v, f);
    x.* = (q << @splat(P)) + (v - q * f) + start;
}

/// What the scalar encode step needs of a byte.
const Symbol = struct {
    /// More than 2^44 / frequency by at most 1. The upper half of its product with x * 2^20 is
    /// the quotient, because x < 2^32 keeps the excess below 1 / 4096.
    reciprocal: u64,
    frequency: u32,
    start: u32,

    /// From the vector step's data of a byte that has a frequency.
    inline fn of(e: u32) Symbol {
        const f = e & 0x1fff;
        const quotient_floor: i64 = @intFromFloat(0x1p44 / @as(f64, @floatFromInt(f)));
        return .{ .reciprocal = @intCast(quotient_floor + 1), .frequency = f, .start = e >> 13 };
    }

    fn all(sym: *const [256]u32, out: *[256]Symbol) void {
        for (sym, out) |e, *s| if (e & 0x1fff != 0) {
            s.* = .of(e);
        };
    }
};

/// One scalar encode step, without a branch or a division. The word below `wp` is written
/// either way.
inline fn encodeOne(x: *u32, s: *const Symbol, words: [*]align(1) u16, wp: *usize) void {
    const v = x.*;
    const emit = (v >> 20) >= s.frequency;
    words[wp.* - 1] = @truncate(v);
    wp.* -= @intFromBool(emit);
    const w = if (emit) v >> 16 else v;
    const q: u32 = @intCast(@as(u128, @as(u64, w) << 20) * s.reciprocal >> 64);
    x.* = w + s.start + q * (prec - s.frequency);
}

/// Packed symbol data (frequency, cumulative start) of a frequency table.
fn packFreqs(freqs: *const [256]u16, out: *[256]u32) void {
    var run: u32 = 0;
    for (0..256) |s| {
        out[s] = @as(u32, freqs[s]) | (run << 13);
        run += freqs[s];
    }
}

// --- Order-0 ---

/// Bytes `o0EncodeFreqs` needs in `out` for `n` input bytes (the words are written into its
/// tail first).
pub fn o0Bound(n: usize) usize {
    return 512 + 4 * o0_lanes + 2 * (n + 9) + 2 * o0_lanes + 2;
}

/// `O0.encodeCounted` into `out` (at least `o0Bound(input.len)` bytes); returns the length.
pub fn o0EncodeCounted(input: []const u8, out: []u8, counts: *const [256]u32) usize {
    var freqs: [256]u16 = undefined;
    rans.normalizeTo(counts, &freqs, prec);
    return o0EncodeFreqs(input, out, &freqs);
}

/// As `o0EncodeCounted` with the frequencies given; every byte of `input` must have one.
pub fn o0EncodeFreqs(input: []const u8, out: []u8, freqs: *const [256]u16) usize {
    const L = o0_lanes;
    const pad = 2 * L + 2;
    std.debug.assert(out.len >= o0Bound(input.len));
    const words: [*]align(1) u16 = @ptrCast(out.ptr + 512 + 4 * L);
    var sym: [256]u32 = undefined;
    packFreqs(freqs, &sym);
    const n = input.len;
    // Words fill downward from the top, with 8 slots of slack below for the vector stores.
    var wp: usize = n + 9;
    var st: [L]u32 = @splat(word_lower);
    var i = n;
    if (has_avx2) {
        while (i % L != 0) {
            i -= 1;
            encodeOne(&st[i % L], &.of(sym[input[i]]), words, &wp);
        }
        var xs: [4]V8 = undefined;
        inline for (0..4) |k| xs[k] = st[k * 8 ..][0..8].*;
        while (i > 0) {
            i -= L;
            comptime var k = 4;
            inline while (k > 0) {
                k -= 1;
                var ev: [8]u32 = undefined;
                inline for (0..8) |t| ev[t] = sym[input[i + 8 * k + t]];
                encodeStep(&xs[k], ev, words, &wp);
            }
        }
        inline for (0..4) |k| st[k * 8 ..][0..8].* = xs[k];
    } else {
        var symbols: [256]Symbol = undefined;
        Symbol.all(&sym, &symbols);
        while (i > 0) {
            i -= 1;
            encodeOne(&st[i % L], &symbols[input[i]], words, &wp);
        }
    }
    const nw = n + 9 - wp;
    for (freqs.*, 0..) |f, s| std.mem.writeInt(u16, out[2 * s ..][0..2], f, .little);
    for (st, 0..) |x, j| std.mem.writeInt(u32, out[512 + 4 * j ..][0..4], x, .little);
    @memmove(out[512 + 4 * L ..][0 .. 2 * nw], out[512 + 4 * L + 2 * wp ..][0 .. 2 * nw]);
    const len = 512 + 4 * L + 2 * nw + pad;
    @memset(out[len - pad .. len], 0);
    return len;
}

/// Builds the decode table of a 512-byte frequency table. The frequencies must sum to 4096.
pub fn o0BuildTable(freq_bytes: *const [512]u8, table: *O0Table) !void {
    var run: u32 = 0;
    for (0..256) |s| {
        const f: u32 = std.mem.readInt(u16, freq_bytes[2 * s ..][0..2], .little);
        if (f > prec or run + f > prec) return error.BadTable;
        for (run..run + f) |slot| table[slot] = (@as(u32, @intCast(s)) << 24) | ((f -% 1) << 12) | @as(u32, @intCast(slot - run));
        run += f;
    }
    if (run != prec) return error.BadTable;
}

/// Decodes the states, words, and padding of an order-0 chunk with a built table.
pub fn o0DecodeBody(table: *const O0Table, body: []const u8, out: []u8) !void {
    if (body.len < o0_pad) return error.Truncated;
    const limit = body.len - o0_pad;
    try o0DecodeWords(table, body, limit, out);
    for (body[limit..]) |b| if (b != 0) return error.BadPadding;
}

/// Decodes the states and words in `enc[0..limit]`. `enc` goes on for at least `o0_pad` bytes
/// of any value, which the decoder may load but never uses.
pub fn o0DecodeWords(table: *const O0Table, enc: []const u8, limit: usize, out: []u8) !void {
    const L = o0_lanes;
    if (limit < L * 4) return error.Truncated;
    std.debug.assert(enc.len >= limit + o0_pad);
    var st: [L]u32 = undefined;
    for (&st, 0..) |*s, j| {
        s.* = std.mem.readInt(u32, enc[4 * j ..][0..4], .little);
        if (s.* < word_lower) return error.BadState;
    }
    var p: usize = L * 4;
    const n = out.len;
    var i: usize = 0;
    if (has_avx2) {
        var xs: [4]V8 = undefined;
        inline for (0..4) |v| xs[v] = st[v * 8 ..][0..8].*;
        while (i + L <= n) : (i += L) {
            // A group reads at most 2 * L bytes of words, which the padding covers.
            if (p > limit) return error.Truncated;
            inline for (0..4) |v| {
                const e = gather(table, xs[v] & @as(V8, @splat(prec - 1)));
                decodeStep(&xs[v], e, enc, &p);
                out[i + 8 * v ..][0..8].* = @as([8]u8, @as(@Vector(8, u8), @truncate(e >> @splat(24))));
            }
        }
        inline for (0..4) |v| st[v * 8 ..][0..8].* = xs[v];
    } else {
        while (i + L <= n) : (i += L) {
            if (p > limit) return error.Truncated;
            // Four lanes a step. With all of them in one, the states do not fit the registers, and
            // moving them to and from the stack takes longer than the decoding.
            var j: usize = 0;
            while (j < L) : (j += 4) {
                inline for (0..4) |k| {
                    const e = table[st[j + k] & (prec - 1)];
                    decodeOne(&st[j + k], e, enc, &p);
                    out[i + j + k] = @truncate(e >> 24);
                }
            }
        }
    }
    while (i < n) : (i += 1) {
        if (p > limit) return error.Truncated;
        const j = i % L;
        const e = table[st[j] & (prec - 1)];
        decodeOne(&st[j], e, enc, &p);
        out[i] = @truncate(e >> 24);
    }
    if (p != limit) return error.TrailingData;
    for (st) |s| if (s != word_lower) return error.BadState;
}

// --- Order-1 ---

/// Bytes `o1EncodeCounted` needs in `out` for `n` input bytes.
pub fn o1Bound(n: usize) usize {
    return 1 + o1_contexts * 512 + 4 * o1_lanes + 2 * (n + 9) + 2 * o1_lanes + 2;
}

/// The smallest chunk the order-1 vector paths take; shorter chunks use `O1` directly.
pub const o1_min_len = 4 * o1_lanes;

/// `O1.encode` with context shift 6 into `out` (at least `o1Bound(input.len)` bytes,
/// `input.len >= o1_min_len`); returns the coded length. `precounts`, when given, are the
/// chunk's pair counts with each byte's context taken from its previous byte (the first byte's
/// context 0). With `fixed` (an earlier chunk's table bytes) it codes with those tables, writes
/// them unchanged, and returns error.NotEncodable when a pair in the chunk has no frequency.
pub fn o1EncodeCounted(input: []const u8, fixed: ?[]const u8, out: []u8, precounts: ?*const [o1_contexts][256]u32) !usize {
    const L = o1_lanes;
    const pad = 2 * L + 2;
    const nctx = o1_contexts;
    std.debug.assert(out.len >= o1Bound(input.len) and input.len >= o1_min_len);
    const n = input.len;
    const seg = n / L;
    const last_start = (L - 1) * seg;
    // Pair counts as the lanes see them: the chunk's, except that each lane's first byte has
    // context 0.
    var counts: [nctx][256]u32 = undefined;
    if (precounts) |pc| counts = pc.* else countPairs(input, &counts);
    for (1..L) |j| {
        const at = j * seg;
        counts[input[at - 1] >> o1_shift][input[at]] -= 1;
        counts[0][input[at]] += 1;
    }
    var sym: [nctx][256]u32 = undefined;
    // The bitmap byte and each used context's 512 table bytes go to the front of `out`.
    out[0] = 0;
    var head: usize = 1;
    var fpos: usize = 1;
    if (fixed) |t| if (t.len < 1) return error.NotEncodable;
    for (0..nctx) |c| {
        var freqs: [256]u16 = @splat(0);
        const bit = @as(u8, 1) << @intCast(c);
        if (fixed) |t| {
            if (t[0] & bit != 0) {
                if (t.len - fpos < 512) return error.NotEncodable;
                for (0..256) |b| freqs[b] = std.mem.readInt(u16, t[fpos + 2 * b ..][0..2], .little);
                fpos += 512;
            }
            for (0..256) |b| if (counts[c][b] != 0 and freqs[b] == 0) return error.NotEncodable;
            // The header must equal the earlier one, byte for byte.
            if (t[0] & bit == 0) {
                packFreqs(&freqs, &sym[c]);
                continue;
            }
        } else {
            rans.normalizeTo(&counts[c], &freqs, prec);
            var used = false;
            for (counts[c]) |v| used = used or v != 0;
            if (!used) {
                packFreqs(&freqs, &sym[c]);
                continue;
            }
        }
        packFreqs(&freqs, &sym[c]);
        out[0] |= bit;
        for (freqs, 0..) |f, b| std.mem.writeInt(u16, out[head + 2 * b ..][0..2], f, .little);
        head += 512;
    }
    // Words go after the header and states, written downward from the region's top.
    const words: [*]align(1) u16 = @ptrCast(out.ptr + head + 4 * L);
    var wp: usize = n + 9;
    var st: [L]u32 = @splat(word_lower);
    // The last lane's tail, newest first.
    var q = n;
    while (q > last_start + seg) {
        q -= 1;
        encodeOne(&st[L - 1], &.of(sym[input[q - 1] >> o1_shift][input[q]]), words, &wp);
    }
    var i = seg;
    if (has_avx2) {
        const VN = L / 8;
        var xs: [VN]V8 = undefined;
        inline for (0..VN) |k| xs[k] = st[k * 8 ..][0..8].*;
        while (i > 0) {
            i -= 1;
            comptime var k = VN;
            inline while (k > 0) {
                k -= 1;
                var ev: [8]u32 = undefined;
                inline for (0..8) |t| ev[t] = pairSym(u32, &sym, input, (8 * k + t) * seg, i).*;
                encodeStep(&xs[k], ev, words, &wp);
            }
        }
        inline for (0..VN) |k| st[k * 8 ..][0..8].* = xs[k];
    } else {
        var symbols: [nctx][256]Symbol = undefined;
        for (&sym, &symbols) |*of_context, *out_symbols| Symbol.all(of_context, out_symbols);
        while (i > 0) {
            i -= 1;
            var j: usize = L;
            while (j > 0) {
                j -= 1;
                encodeOne(&st[j], pairSym(Symbol, &symbols, input, j * seg, i), words, &wp);
            }
        }
    }
    const nw = n + 9 - wp;
    var o = head;
    for (st) |x| {
        std.mem.writeInt(u32, out[o..][0..4], x, .little);
        o += 4;
    }
    @memmove(out[o..][0 .. 2 * nw], out[o + 2 * wp ..][0 .. 2 * nw]);
    o += 2 * nw;
    @memset(out[o..][0..pad], 0);
    return o + pad;
}

/// Symbol data for position `i` of the segment starting at `seg_start` (context 0 at its start).
inline fn pairSym(comptime T: type, sym: *const [o1_contexts][256]T, input: []const u8, seg_start: usize, i: usize) *const T {
    if (i == 0) return &sym[0][input[seg_start]];
    // The lane's (previous, current) bytes in one 16-bit load.
    const pair: u32 = std.mem.readInt(u16, input[seg_start + i - 1 ..][0..2], .little);
    return &sym[(pair & 0xff) >> o1_shift][pair >> 8];
}

/// Pair counts of `input` with each byte's context its previous byte (the first byte's 0).
pub fn countPairs(input: []const u8, counts: *[o1_contexts][256]u32) void {
    // Four tables by position, so repeated pairs do not wait on each other's increments.
    var c4: [4][o1_contexts][256]u32 = @splat(@splat(@splat(0)));
    if (input.len > 0) c4[0][0][input[0]] += 1;
    var i: usize = 1;
    while (i + 4 <= input.len) : (i += 4) {
        inline for (0..4) |k| c4[k][input[i + k - 1] >> o1_shift][input[i + k]] += 1;
    }
    while (i < input.len) : (i += 1) c4[0][input[i - 1] >> o1_shift][input[i]] += 1;
    for (0..o1_contexts) |c| {
        for (0..256) |b| counts[c][b] = c4[0][c][b] + c4[1][c][b] + c4[2][c][b] + c4[3][c][b];
    }
}

/// Bytes of the context bitmap and frequency tables at the start of an order-1 chunk.
pub fn o1TableLen(enc: []const u8) !usize {
    if (enc.len < 1) return error.Truncated;
    const t = 1 + 512 * @as(usize, @popCount(enc[0] & ((1 << o1_contexts) - 1)));
    if (enc[0] >> o1_contexts != 0) return error.BadTable;
    if (enc.len < t) return error.Truncated;
    return t;
}

/// Builds the decode tables of a bitmap and its frequency tables.
pub fn o1BuildTables(table_bytes: []const u8, table: *O1Tables) !void {
    if (table_bytes.len < 1) return error.Truncated;
    var pos: usize = 1;
    for (0..o1_contexts) |c| {
        const t = table[c * prec ..][0..prec];
        if (table_bytes[0] & (@as(u8, 1) << @intCast(c)) == 0) {
            @memset(t, 0);
            continue;
        }
        if (table_bytes.len - pos < 512) return error.Truncated;
        try o0BuildTable(table_bytes[pos..][0..512], t);
        pos += 512;
    }
    if (pos != table_bytes.len) return error.BadTable;
}

/// Decodes the states, words, and padding of an order-1 chunk with built tables. A context
/// the bitmap leaves out has an all-zero table, which decodes to garbage the chunk's own end
/// checks or the document checksum reject.
pub fn o1DecodeBody(table: *const O1Tables, body: []const u8, out: []u8) !void {
    if (body.len < o1_pad) return error.Truncated;
    const limit = body.len - o1_pad;
    try o1DecodeWords(table, body, limit, out);
    for (body[limit..]) |b| if (b != 0) return error.BadPadding;
}

/// Decodes the states and words in `enc[0..limit]`. `enc` goes on for at least `o1_pad` bytes
/// of any value, which the decoder may load but never uses.
pub fn o1DecodeWords(table: *const O1Tables, enc: []const u8, limit: usize, out: []u8) !void {
    const L = o1_lanes;
    if (out.len < o1_min_len or limit < L * 4) return error.Truncated;
    std.debug.assert(enc.len >= limit + o1_pad);
    var st: [L]u32 = undefined;
    for (&st, 0..) |*s, j| {
        s.* = std.mem.readInt(u32, enc[4 * j ..][0..4], .little);
        if (s.* < word_lower) return error.BadState;
    }
    var p: usize = L * 4;
    const n = out.len;
    const seg = n / L;
    const tbl: [*]const u32 = table;
    var i: usize = 0;
    var last_prev: u32 = 0;
    if (has_avx2) {
        const V = L / 8;
        var xs: [V]V8 = undefined;
        var prev: [V]V8 = @splat(@splat(0));
        var acc: [V]V8 = @splat(@splat(0));
        inline for (0..V) |v| xs[v] = st[v * 8 ..][0..8].*;
        while (i < seg) : (i += 1) {
            // A position reads at most 2 * L bytes of words, which the padding covers.
            if (p > limit) return error.Truncated;
            inline for (0..V) |v| {
                const idx = ((prev[v] >> @splat(o1_shift)) << @splat(P)) | (xs[v] & @as(V8, @splat(prec - 1)));
                const a: [8]u32 = idx;
                var ev: [8]u32 = undefined;
                inline for (0..8) |k| ev[k] = tbl[a[k]];
                const e: V8 = ev;
                decodeStep(&xs[v], e, enc, &p);
                const sym = e >> @splat(24);
                prev[v] = sym;
                // Each lane's symbols collect in a 32-bit word, stored every fourth position.
                acc[v] = (acc[v] >> @splat(8)) | (sym << @splat(24));
            }
            if (i % 4 == 3) {
                inline for (0..V) |v| {
                    const words: [8]u32 = acc[v];
                    inline for (0..8) |k| std.mem.writeInt(u32, out[(v * 8 + k) * seg + i - 3 ..][0..4], words[k], .little);
                }
            }
        }
        const done4 = seg - seg % 4;
        if (done4 < seg) {
            inline for (0..V) |v| {
                const words: [8]u32 = acc[v];
                inline for (0..8) |k| {
                    // The newest byte sits in the top; the oldest pending one lowest.
                    var word = words[k] >> @intCast(8 * (4 - seg % 4));
                    for (done4..seg) |q| {
                        out[(v * 8 + k) * seg + q] = @truncate(word);
                        word >>= 8;
                    }
                }
            }
        }
        inline for (0..V) |v| st[v * 8 ..][0..8].* = xs[v];
        last_prev = @as([8]u32, prev[V - 1])[7];
    } else {
        var prev: [L]u32 = @splat(0);
        while (i < seg) : (i += 1) {
            if (p > limit) return error.Truncated;
            for (0..L) |j| {
                const e = tbl[((prev[j] >> o1_shift) << P) | (st[j] & (prec - 1))];
                decodeOne(&st[j], e, enc, &p);
                prev[j] = e >> 24;
                out[j * seg + i] = @truncate(e >> 24);
            }
        }
        last_prev = prev[L - 1];
    }
    // The last lane's tail; the other lanes are done.
    const last_start = (L - 1) * seg;
    while (i < n - last_start) : (i += 1) {
        if (p > limit) return error.Truncated;
        const e = tbl[((last_prev >> o1_shift) << P) | (st[L - 1] & (prec - 1))];
        decodeOne(&st[L - 1], e, enc, &p);
        last_prev = e >> 24;
        out[last_start + i] = @truncate(e >> 24);
    }
    if (p != limit) return error.TrailingData;
    for (st) |s| if (s != word_lower) return error.BadState;
}

// --- Tests ---

fn testBytes(r: std.Random, buf: []u8, shape: usize) void {
    var prev: u8 = 0;
    for (buf, 0..) |*b, i| {
        b.* = switch (shape) {
            0 => r.int(u8),
            1 => if (i % 5 == 0) r.int(u8) else @truncate(i * 13),
            2 => if (r.int(u8) < 250) 7 else r.int(u8),
            else => if (r.int(u8) < 200) prev +% 1 else r.int(u8),
        };
        prev = b.*;
    }
}

test "[property] - [order-0 rANS]: the fast encoder and decoder match the scalar coder" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(57);
    const r = prng.random();
    for ([_]usize{ 0, 1, 31, 32, 33, 64, 100, 4095, 70001, 300003 }) |n| {
        for (0..4) |shape| {
            const buf = try gpa.alloc(u8, n);
            defer gpa.free(buf);
            testBytes(r, buf, shape);
            const want = try O0.encode(gpa, buf);
            defer gpa.free(want);
            const out = try gpa.alloc(u8, o0Bound(n));
            defer gpa.free(out);
            const len = o0EncodeCounted(buf, out, &O0.histogram(buf));
            try std.testing.expectEqualSlices(u8, want, out[0..len]);
            if (n == 0) continue;
            const table = try gpa.create(O0Table);
            defer gpa.destroy(table);
            try o0BuildTable(want[0..512], table);
            const dec = try gpa.alloc(u8, n);
            defer gpa.free(dec);
            try o0DecodeBody(table, want[512..], dec);
            try std.testing.expectEqualSlices(u8, buf, dec);
        }
    }
}

test "[property] - [order-1 rANS]: the fast encoder and decoder match the scalar coder" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(58);
    const r = prng.random();
    for ([_]usize{ 192, 193, 250, 1000, 4097, 70001, 300003 }) |n| {
        for (0..4) |shape| {
            const buf = try gpa.alloc(u8, n);
            defer gpa.free(buf);
            testBytes(r, buf, shape);
            const want = try O1.encode(gpa, buf, o1_shift);
            defer gpa.free(want);
            const out = try gpa.alloc(u8, o1Bound(n));
            defer gpa.free(out);
            const len = try o1EncodeCounted(buf, null, out, null);
            try std.testing.expectEqualSlices(u8, want, out[0..len]);
            // With the tables given back as fixed, the same bytes again.
            const tl = try o1TableLen(want);
            const again = try gpa.alloc(u8, o1Bound(n));
            defer gpa.free(again);
            const len2 = try o1EncodeCounted(buf, want[0..tl], again, null);
            try std.testing.expectEqualSlices(u8, want, again[0..len2]);
            const tables = try gpa.create(O1Tables);
            defer gpa.destroy(tables);
            try o1BuildTables(want[0..tl], tables);
            const dec = try gpa.alloc(u8, n);
            defer gpa.free(dec);
            try o1DecodeBody(tables, want[tl..], dec);
            try std.testing.expectEqualSlices(u8, buf, dec);
        }
    }
}

test "[failure] - [order-1 rANS]: fixed tables refuse a pair they give no frequency" {
    const gpa = std.testing.allocator;
    var buf: [500]u8 = undefined;
    for (&buf, 0..) |*b, i| b.* = @truncate(i % 7);
    const enc = try O1.encode(gpa, &buf, o1_shift);
    defer gpa.free(enc);
    const tl = try o1TableLen(enc);
    buf[250] = 200;
    const out = try gpa.alloc(u8, o1Bound(buf.len));
    defer gpa.free(out);
    try std.testing.expectError(error.NotEncodable, o1EncodeCounted(&buf, enc[0..tl], out, null));
}
