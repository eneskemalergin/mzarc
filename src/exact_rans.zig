//! Scalar reference coders for the exact mode's array chunks: interleaved order-0 rANS and
//! segmented order-1 rANS, both with one shared stream of 16-bit words. `exact_rans_simd.zig`
//! writes and reads the same bytes eight lanes at a time.
//!
//! Frequencies are 12-bit (`normalizeTo`). Decoders reject bad tables, states, truncation,
//! trailing words, and nonzero padding.

const std = @import("std");

const Allocator = std.mem.Allocator;
/// Lowest state value; a state below it takes in one 16-bit word.
pub const word_lower: u32 = 1 << 16;

/// Scales `counts` to frequencies summing to `target`: every used byte gets at least 1, the
/// remainder goes to the largest fractional parts (ties to the larger count, then to the lower
/// byte), and an excess is taken from the smallest fractional parts among frequencies above 1
/// (ties from the larger frequency, then from the lower byte). All zero for no counts.
pub fn normalizeTo(counts: *const [256]u32, out: *[256]u16, target: u32) void {
    var total: u64 = 0;
    for (counts) |c| total += c;
    out.* = @splat(0);
    if (total == 0) return;
    var parts: [256]Part = undefined;
    var used: usize = 0;
    var assigned: u32 = 0;
    for (counts, 0..) |c, s| {
        if (c == 0) continue;
        const scaled = @as(u64, c) * target;
        const f: u32 = @max(1, @as(u32, @intCast(scaled / total)));
        out[s] = @intCast(f);
        parts[used] = .{ .fraction = scaled % total, .count = c, .byte = @intCast(s) };
        used += 1;
        assigned += f;
    }
    if (assigned < target) {
        // Less than one is missing for each byte with a fraction, so none gets two.
        std.sort.pdq(Part, parts[0..used], {}, Part.before);
        for (parts[0 .. target - assigned]) |part| out[part.byte] += 1;
        return;
    }
    while (assigned > target) {
        var from: usize = undefined;
        var least: u64 = std.math.maxInt(u64);
        var alone = true;
        for (parts[0..used]) |part| {
            if (out[part.byte] == 1 or part.fraction > least) continue;
            alone = part.fraction != least;
            if (alone or out[part.byte] > out[from]) from = part.byte;
            least = part.fraction;
        }
        // A byte gives until it has one left, unless another has the same fraction.
        const n = if (alone) @min(assigned - target, out[from] - 1) else 1;
        out[from] -= @intCast(n);
        assigned -= n;
    }
}

/// What a byte's share of the target is above a whole number.
const Part = struct {
    fraction: u64,
    count: u32,
    byte: u8,

    fn before(_: void, a: Part, b: Part) bool {
        if (a.fraction != b.fraction) return a.fraction > b.fraction;
        if (a.count != b.count) return a.count > b.count;
        return a.byte < b.byte;
    }
};

/// `L` lanes over contiguous segments (lag-1 contexts within each), but all lanes share one
/// 16-bit word stream: the encoder visits (position descending, lane descending) and the decoder
/// the exact reverse, so each refill takes the next word. Decode renormalizes without a branch
/// and reads ahead into `pad` zero bytes, checked once per symbol against the stream end.
pub fn IntP(comptime L: usize, comptime P: u5) type {
    return struct {
        const pad = 2 * L + 2;
        const prec: u32 = @as(u32, 1) << P;

        fn segLenOf(n: usize) usize {
            return @max(1, n / L);
        }

        fn maxLaneLen(n: usize) usize {
            var m: usize = 0;
            for (0..L) |j| m = @max(m, laneLen(n, j));
            return m;
        }

        fn laneLen(n: usize, j: usize) usize {
            const seg = segLenOf(n);
            const start = @min(j * seg, n);
            const end = if (j == L - 1) n else @min((j + 1) * seg, n);
            return end - start;
        }

        const Sym = struct { rcp: u64, f: u32, start: u32, x_max: u32 };

        pub fn encode(gpa: Allocator, input: []const u8, shift: u3) ![]u8 {
            if (input.len < 4 * L) return encodeGeneral(gpa, input, shift);
            return encodeRows(gpa, input, shift);
        }

        /// The common case: every lane has `seg` symbols and the last lane a tail. The lanes'
        /// bytes are transposed into rows first (row i holds each lane's byte i), so counting
        /// and coding read one buffer in order instead of `L` scattered segments.
        fn encodeRows(gpa: Allocator, input: []const u8, shift: u3) ![]u8 {
            const nctx: usize = @as(usize, 256) >> shift;
            const n = input.len;
            const seg = n / L;
            const last_start = (L - 1) * seg;
            const rows = try gpa.alloc(u8, seg * L);
            defer gpa.free(rows);
            for (0..seg) |i| {
                inline for (0..L) |j| rows[i * L + j] = input[j * seg + i];
            }
            // Counts, four tables by lane so repeated pairs do not stall on each other.
            const c4 = try gpa.alloc([256]u32, 4 * nctx);
            defer gpa.free(c4);
            @memset(c4, @splat(0));
            for (0..L) |j| c4[(j % 4) * nctx][rows[j]] += 1;
            for (1..seg) |i| {
                const row = rows[i * L ..][0..L];
                const prev = rows[(i - 1) * L ..][0..L];
                inline for (0..L) |j| c4[(j % 4) * nctx + (prev[j] >> shift)][row[j]] += 1;
            }
            for (last_start + seg..n) |q| c4[input[q - 1] >> shift][input[q]] += 1;
            const counts = try gpa.alloc([256]u32, nctx);
            defer gpa.free(counts);
            for (0..nctx) |c| {
                for (0..256) |b| counts[c][b] = c4[c][b] + c4[nctx + c][b] + c4[2 * nctx + c][b] + c4[3 * nctx + c][b];
            }
            const freqs = try gpa.alloc([256]u16, nctx);
            defer gpa.free(freqs);
            const syms = try gpa.alloc([256]Sym, nctx);
            defer gpa.free(syms);
            var head: std.ArrayList(u8) = .empty;
            defer head.deinit(gpa);
            try head.appendNTimes(gpa, 0, (nctx + 7) / 8);
            for (0..nctx) |c| {
                normalizeTo(&counts[c], &freqs[c], prec);
                var run: u32 = 0;
                for (0..256) |sy| {
                    const f: u32 = freqs[c][sy];
                    const fd: u64 = @max(f, 1);
                    syms[c][sy] = .{
                        .rcp = @intCast(((@as(u128, 1) << 44) + fd - 1) / fd),
                        .f = f,
                        .start = run,
                        .x_max = if (@as(u64, (word_lower >> P) << 16) * f > std.math.maxInt(u32)) std.math.maxInt(u32) else ((word_lower >> P) << 16) * f,
                    };
                    run += f;
                }
                var used = false;
                for (counts[c]) |v| used = used or v != 0;
                if (!used) continue;
                head.items[c / 8] |= @as(u8, 1) << @intCast(c % 8);
                for (freqs[c]) |f| {
                    var le: [2]u8 = undefined;
                    std.mem.writeInt(u16, &le, f, .little);
                    try head.appendSlice(gpa, &le);
                }
            }
            const words = try gpa.alloc(u16, n + 1);
            defer gpa.free(words);
            var wp: usize = n + 1;
            var st: [L]u32 = @splat(word_lower);
            const Step = struct {
                inline fn put(x: *u32, e: Sym, w: [*]u16, p: *usize) void {
                    var v = x.*;
                    const emit = v >= e.x_max;
                    w[p.* - 1] = @truncate(v);
                    p.* -= @intFromBool(emit);
                    v = if (emit) v >> 16 else v;
                    const q: u32 = @intCast((@as(u128, v) * e.rcp) >> 44);
                    x.* = (q << P) + (v - q * e.f) + e.start;
                }
            };
            // The last lane's tail first (positions only it reaches), newest first.
            var q = n;
            while (q > last_start + seg) {
                q -= 1;
                Step.put(&st[L - 1], syms[input[q - 1] >> shift][input[q]], words.ptr, &wp);
            }
            var i = seg;
            while (i > 1) {
                i -= 1;
                const row = rows[i * L ..][0..L];
                const prev = rows[(i - 1) * L ..][0..L];
                comptime var j = L;
                inline while (j > 0) {
                    j -= 1;
                    Step.put(&st[j], syms[prev[j] >> shift][row[j]], words.ptr, &wp);
                }
            }
            comptime var j = L;
            inline while (j > 0) {
                j -= 1;
                Step.put(&st[j], syms[0][rows[j]], words.ptr, &wp);
            }
            const nw = n + 1 - wp;
            const out = try gpa.alloc(u8, head.items.len + 4 * L + 2 * nw + pad);
            @memcpy(out[0..head.items.len], head.items);
            var o = head.items.len;
            for (st) |x| {
                std.mem.writeInt(u32, out[o..][0..4], x, .little);
                o += 4;
            }
            @memcpy(out[o..][0 .. 2 * nw], std.mem.sliceAsBytes(words[wp .. n + 1]));
            o += 2 * nw;
            @memset(out[o..], 0);
            return out;
        }

        fn encodeGeneral(gpa: Allocator, input: []const u8, shift: u3) ![]u8 {
            const nctx: usize = @as(usize, 256) >> shift;
            const n = input.len;
            const seg = segLenOf(n);
            const counts = try gpa.alloc([256]u32, nctx);
            defer gpa.free(counts);
            @memset(counts, @splat(0));
            for (0..L) |j| {
                const start = @min(j * seg, n);
                const len = laneLen(n, j);
                if (len == 0) continue;
                counts[0][input[start]] += 1;
                for (start + 1..start + len) |i| counts[input[i - 1] >> shift][input[i]] += 1;
            }
            const freqs = try gpa.alloc([256]u16, nctx);
            defer gpa.free(freqs);
            const syms = try gpa.alloc([256]Sym, nctx);
            defer gpa.free(syms);
            var head: std.ArrayList(u8) = .empty;
            defer head.deinit(gpa);
            try head.appendNTimes(gpa, 0, (nctx + 7) / 8);
            for (0..nctx) |c| {
                normalizeTo(&counts[c], &freqs[c], prec);
                var run: u32 = 0;
                for (0..256) |sy| {
                    const f: u32 = freqs[c][sy];
                    const fd: u64 = @max(f, 1);
                    syms[c][sy] = .{
                        // Exact division by multiply: m = ceil(2^44 / f), x * (m * f - 2^44) < 2^32 * 2^12.
                        .rcp = @intCast(((@as(u128, 1) << 44) + fd - 1) / fd),
                        .f = f,
                        .start = run,
                        .x_max = if (@as(u64, (word_lower >> P) << 16) * f > std.math.maxInt(u32)) std.math.maxInt(u32) else ((word_lower >> P) << 16) * f,
                    };
                    run += f;
                }
                var used = false;
                for (counts[c]) |v| used = used or v != 0;
                if (!used) continue;
                head.items[c / 8] |= @as(u8, 1) << @intCast(c % 8);
                for (freqs[c]) |f| {
                    var le: [2]u8 = undefined;
                    std.mem.writeInt(u16, &le, f, .little);
                    try head.appendSlice(gpa, &le);
                }
            }
            // At most one word per symbol, filled from the end so it lands in decode order.
            const words = try gpa.alloc(u16, n + 1);
            defer gpa.free(words);
            var wp: usize = n + 1;
            var st: [L]u32 = @splat(word_lower);
            var lane_start: [L]usize = undefined;
            var lane_len: [L]usize = undefined;
            for (0..L) |j| {
                lane_start[j] = @min(j * seg, n);
                lane_len[j] = laneLen(n, j);
            }
            const Step = struct {
                inline fn put(x: *u32, e: Sym, w: [*]u16, p: *usize) void {
                    var v = x.*;
                    const emit = v >= e.x_max;
                    w[p.* - 1] = @truncate(v);
                    p.* -= @intFromBool(emit);
                    v = if (emit) v >> 16 else v;
                    const q: u32 = @intCast((@as(u128, v) * e.rcp) >> 44);
                    x.* = (q << P) + (v - q * e.f) + e.start;
                }
            };
            const max_len = maxLaneLen(n);
            var i = max_len;
            while (i > 0) {
                i -= 1;
                var j = L;
                if (i >= seg or seg * L > n or i == 0) {
                    // Positions only some lanes reach, and the first (context 0).
                    while (j > 0) {
                        j -= 1;
                        if (i >= lane_len[j]) continue;
                        const pos = lane_start[j] + i;
                        const ctx: usize = if (i == 0) 0 else input[pos - 1] >> shift;
                        Step.put(&st[j], syms[ctx][input[pos]], words.ptr, &wp);
                    }
                    continue;
                }
                while (j > 0) {
                    j -= 1;
                    const pos = lane_start[j] + i;
                    Step.put(&st[j], syms[input[pos - 1] >> shift][input[pos]], words.ptr, &wp);
                }
            }
            const nw = n + 1 - wp;
            const out = try gpa.alloc(u8, head.items.len + 4 * L + 2 * nw + pad);
            @memcpy(out[0..head.items.len], head.items);
            var o = head.items.len;
            for (st) |x| {
                std.mem.writeInt(u32, out[o..][0..4], x, .little);
                o += 4;
            }
            for (words[wp .. n + 1]) |w| {
                std.mem.writeInt(u16, out[o..][0..2], w, .little);
                o += 2;
            }
            @memset(out[o..], 0);
            return out;
        }

        pub fn decode(gpa: Allocator, enc: []const u8, out: []u8, shift: u3) !void {
            const nctx: usize = @as(usize, 256) >> shift;
            const bitmap_len = (nctx + 7) / 8;
            if (enc.len < bitmap_len) return error.Truncated;
            const tables = try gpa.alloc(u32, nctx * prec);
            defer gpa.free(tables);
            var pos: usize = bitmap_len;
            for (0..nctx) |c| {
                if (enc[c / 8] & (@as(u8, 1) << @intCast(c % 8)) == 0) {
                    @memset(tables[c * prec ..][0..prec], 0);
                    continue;
                }
                if (enc.len - pos < 512) return error.Truncated;
                var run: u32 = 0;
                for (0..256) |s| {
                    const f: u32 = std.mem.readInt(u16, enc[pos + 2 * s ..][0..2], .little);
                    if (f > prec or run + f > prec) return error.BadTable;
                    for (run..run + f) |slot| tables[c * prec + slot] = (@as(u32, @intCast(s)) << 24) | (run << 12) | (f - 1);
                    run += f;
                }
                if (run != prec) return error.BadTable;
                pos += 512;
            }
            if (enc.len - pos < L * 4 + pad) return error.Truncated;
            var st: [L]u32 = undefined;
            for (&st, 0..) |*s, j| {
                s.* = std.mem.readInt(u32, enc[pos + 4 * j ..][0..4], .little);
                if (s.* < word_lower) return error.BadState;
            }
            var p = pos + L * 4;
            const limit = enc.len - pad;
            const n = out.len;
            const seg = segLenOf(n);
            var prev: [L]u32 = @splat(0);
            const tbl: [*]const u32 = tables.ptr;
            const full = n >= L;
            var i: usize = 0;
            if (full) {
                while (i < seg) : (i += 1) {
                    if (p > limit) return error.Truncated;
                    inline for (0..L) |j| {
                        const x0 = st[j];
                        const slot = x0 & (prec - 1);
                        const e = tbl[(prev[j] >> shift) * prec + slot];
                        const sym = e >> 24;
                        var x = ((e & 0xfff) + 1) * (x0 >> P) + slot - ((e >> 12) & 0xfff);
                        const w: u32 = std.mem.readInt(u16, enc[p..][0..2], .little);
                        const need = x < word_lower;
                        x = if (need) (x << 16) | w else x;
                        p += @as(usize, @intFromBool(need)) << 1;
                        st[j] = x;
                        prev[j] = sym;
                        out[j * seg + i] = @truncate(sym);
                    }
                }
            }
            // The last lane's tail, or every lane of an input shorter than `L`.
            const max_len = maxLaneLen(n);
            while (i < max_len) : (i += 1) {
                for (0..L) |j| {
                    if (i >= laneLen(n, j)) continue;
                    if (p > limit) return error.Truncated;
                    const x0 = st[j];
                    const slot = x0 & (prec - 1);
                    const e = tbl[(prev[j] >> shift) * prec + slot];
                    const sym = e >> 24;
                    var x = ((e & 0xfff) + 1) * (x0 >> P) + slot - ((e >> 12) & 0xfff);
                    const w: u32 = std.mem.readInt(u16, enc[p..][0..2], .little);
                    const need = x < word_lower;
                    x = if (need) (x << 16) | w else x;
                    p += @as(usize, @intFromBool(need)) << 1;
                    st[j] = x;
                    prev[j] = sym;
                    out[@min(j * seg, n) + i] = @truncate(sym);
                }
            }
            if (p != limit) return error.TrailingData;
            for (st) |s| if (s != word_lower) return error.BadState;
            for (enc[limit..]) |b| if (b != 0) return error.BadPadding;
        }
    };
}

/// Order-0 rANS with `L` lanes interleaved symbol by symbol (symbol `i` belongs to lane
/// `i % L`) over one shared 16-bit word stream, 12-bit frequencies. One 16 KiB decode table, so
/// it stays in L1; decode is branch-free apart from the once-per-group bound check.
pub fn O0(comptime L: usize) type {
    return struct {
        const P = 12;
        const prec: u32 = 1 << P;
        const pad = 2 * L + 2;

        const Sym = struct { rcp: u64, f: u32, start: u32, x_max: u32 };

        /// Encodes one symbol into lane state `x`, writing at most one word below `wp`.
        inline fn put(x: *u32, e: Sym, words: [*]u16, wp: *usize) void {
            var v = x.*;
            const emit = v >= e.x_max;
            words[wp.* - 1] = @truncate(v);
            wp.* -= @intFromBool(emit);
            v = if (emit) v >> 16 else v;
            // Exact division by multiply: m = ceil(2^44 / f), and x * (m * f - 2^44) < 2^32 * 2^12.
            const q: u32 = @intCast((@as(u128, v) * e.rcp) >> 44);
            x.* = (q << P) + (v - q * e.f) + e.start;
        }

        /// Largest encoding of `n` bytes.
        pub fn bound(n: usize) usize {
            return 512 + 4 * L + 2 * n + pad;
        }

        pub fn encode(gpa: Allocator, input: []const u8) ![]u8 {
            const words = try gpa.alloc(u16, input.len + 1);
            defer gpa.free(words);
            const out = try gpa.alloc(u8, bound(input.len));
            errdefer gpa.free(out);
            const n = encodeInto(words, input, out);
            return gpa.realloc(out, n);
        }

        /// Encodes `input` into `out` (at least `bound(input.len)` bytes) with `words` (at least
        /// `input.len + 1`) as scratch; returns the encoded length.
        pub fn encodeInto(words: []u16, input: []const u8, out: []u8) usize {
            return encodeCounted(words, input, out, &histogram(input));
        }

        /// The byte counts of `input`; four tables, so runs of one byte do not wait on the
        /// previous increment.
        pub fn histogram(input: []const u8) [256]u32 {
            var c4: [4][256]u32 = @splat(@splat(0));
            var h: usize = 0;
            while (h + 4 <= input.len) : (h += 4) {
                inline for (0..4) |k| c4[k][input[h + k]] += 1;
            }
            while (h < input.len) : (h += 1) c4[0][input[h]] += 1;
            var counts: [256]u32 = undefined;
            for (0..256) |b| counts[b] = c4[0][b] + c4[1][b] + c4[2][b] + c4[3][b];
            return counts;
        }

        /// As `encodeInto`, with the byte counts of `input` given.
        pub fn encodeCounted(words: []u16, input: []const u8, out: []u8, counts: *const [256]u32) usize {
            var freqs: [256]u16 = undefined;
            normalizeTo(counts, &freqs, prec);
            return encodeFreqs(words, input, out, &freqs);
        }

        /// As `encodeInto` with the frequencies given; every byte of `input` must have one.
        pub fn encodeFreqs(words: []u16, input: []const u8, out: []u8, freqs: *const [256]u16) usize {
            var syms: [256]Sym = undefined;
            var run: u32 = 0;
            for (0..256) |s| {
                const f: u32 = freqs[s];
                const fd: u64 = @max(f, 1);
                syms[s] = .{
                    .rcp = @intCast(((@as(u128, 1) << 44) + fd - 1) / fd),
                    .f = f,
                    .start = run,
                    // State bound before encoding: one word out when x >= 2^20 * f. 2^32 for f = 4096.
                    .x_max = if (f == prec) std.math.maxInt(u32) else ((word_lower >> P) << 16) * f,
                };
                run += f;
            }
            const n = input.len;
            // At most one word per symbol; filled from the end, so it ends up in decode order.
            var wp: usize = n + 1;
            var st: [L]u32 = @splat(word_lower);
            var i = n;
            while (i % L != 0) {
                i -= 1;
                put(&st[i % L], syms[input[i]], words.ptr, &wp);
            }
            while (i > 0) {
                i -= L;
                comptime var j = L;
                inline while (j > 0) {
                    j -= 1;
                    put(&st[j], syms[input[i + j]], words.ptr, &wp);
                }
            }
            const nw = n + 1 - wp;
            const len = 512 + 4 * L + 2 * nw + pad;
            for (freqs.*, 0..) |f, s| std.mem.writeInt(u16, out[2 * s ..][0..2], f, .little);
            for (st, 0..) |x, j| std.mem.writeInt(u32, out[512 + 4 * j ..][0..4], x, .little);
            // The words are already little-endian u16 values on the supported targets.
            comptime std.debug.assert(@import("builtin").cpu.arch.endian() == .little);
            @memcpy(out[512 + 4 * L ..][0 .. 2 * nw], std.mem.sliceAsBytes(words[wp .. n + 1]));
            @memset(out[len - pad .. len], 0);
            return len;
        }

        pub fn decode(enc: []const u8, out: []u8) !void {
            if (enc.len < 512 + L * 4 + pad) return error.Truncated;
            var table: [prec]u32 = undefined;
            var run: u32 = 0;
            for (0..256) |s| {
                const f: u32 = std.mem.readInt(u16, enc[2 * s ..][0..2], .little);
                if (f > prec or run + f > prec) return error.BadTable;
                // Entry: symbol, frequency - 1, and the slot's offset inside the symbol's range.
                for (run..run + f) |slot| table[slot] = (@as(u32, @intCast(s)) << 24) | ((f -% 1) << 12) | @as(u32, @intCast(slot - run));
                run += f;
            }
            if (run != prec and out.len != 0) return error.BadTable;
            var st: [L]u32 = undefined;
            for (&st, 0..) |*s, j| {
                s.* = std.mem.readInt(u32, enc[512 + 4 * j ..][0..4], .little);
                if (s.* < word_lower) return error.BadState;
            }
            var p: usize = 512 + L * 4;
            const limit = enc.len - pad;
            const n = out.len;
            var i: usize = 0;
            while (i + L <= n) : (i += L) {
                if (p > limit) return error.Truncated;
                inline for (0..L) |j| {
                    const x0 = st[j];
                    const e = table[x0 & (prec - 1)];
                    var x = (((e >> 12) & 0xfff) + 1) * (x0 >> P) + (e & 0xfff);
                    const w: u32 = std.mem.readInt(u16, enc[p..][0..2], .little);
                    const need = x < word_lower;
                    x = if (need) (x << 16) | w else x;
                    p += @as(usize, @intFromBool(need)) << 1;
                    st[j] = x;
                    out[i + j] = @truncate(e >> 24);
                }
            }
            while (i < n) : (i += 1) {
                if (p > limit) return error.Truncated;
                const j = i % L;
                const x0 = st[j];
                const e = table[x0 & (prec - 1)];
                var x = (((e >> 12) & 0xfff) + 1) * (x0 >> P) + (e & 0xfff);
                const w: u32 = std.mem.readInt(u16, enc[p..][0..2], .little);
                const need = x < word_lower;
                x = if (need) (x << 16) | w else x;
                p += @as(usize, @intFromBool(need)) << 1;
                st[j] = x;
                out[i] = @truncate(e >> 24);
            }
            if (p != limit) return error.TrailingData;
            for (st) |s| if (s != word_lower) return error.BadState;
            for (enc[limit..]) |b| if (b != 0) return error.BadPadding;
        }
    };
}

// --- Tests ---

/// `normalizeTo` as its rule reads: one unit at a time, each to or from the best byte.
fn normalizeByUnits(counts: *const [256]u32, target: u32) [256]u16 {
    var total: u64 = 0;
    for (counts) |c| total += c;
    var out: [256]u16 = @splat(0);
    var fractions: [256]u64 = @splat(0);
    var assigned: u32 = 0;
    for (counts, 0..) |c, s| if (c != 0) {
        out[s] = @intCast(@max(1, @as(u64, c) * target / total));
        fractions[s] = @as(u64, c) * target % total;
        assigned += out[s];
    };
    while (assigned != target) {
        const missing = assigned < target;
        var best: ?usize = null;
        for (0..256) |s| {
            if (if (missing) counts[s] == 0 else out[s] <= 1) continue;
            const b = best orelse {
                best = s;
                continue;
            };
            const better = if (fractions[s] != fractions[b])
                (fractions[s] > fractions[b]) == missing
            else if (missing) counts[s] > counts[b] else out[s] > out[b];
            if (better) best = s;
        }
        if (missing) {
            out[best.?] += 1;
            fractions[best.?] = 0;
            assigned += 1;
        } else {
            out[best.?] -= 1;
            assigned -= 1;
        }
    }
    return out;
}

test "[differential] - [frequencies]: equal the ones handed out unit by unit" {
    var prng = std.Random.DefaultPrng.init(3);
    const r = prng.random();
    var short: usize = 0;
    var over: usize = 0;
    for (0..3000) |round| {
        var counts: [256]u32 = @splat(0);
        const used = 1 + r.uintLessThan(usize, 256);
        // From even counts to a few large ones beside many of 1, and with many ties.
        const largest = @as(u32, 1) << @intCast(round % 18);
        for (counts[0..used]) |*c| c.* = switch (round % 3) {
            0 => 1 + r.uintLessThan(u32, largest),
            1 => if (r.uintLessThan(u32, 20) == 0) 1 + r.uintLessThan(u32, 16 * largest) else 1,
            else => largest * (1 + r.uintLessThan(u32, 3)),
        };
        r.shuffle(u32, &counts);
        const target: u32 = if (round % 5 == 0) 1024 else 4096;
        var fast: [256]u16 = undefined;
        normalizeTo(&counts, &fast, target);
        const slow = normalizeByUnits(&counts, target);
        try std.testing.expectEqualSlices(u16, &slow, &fast);

        var total: u64 = 0;
        for (counts) |c| total += c;
        var first: u64 = 0;
        for (counts) |c| if (c != 0) {
            first += @max(1, @as(u64, c) * target / total);
        };
        short += @intFromBool(first < target);
        over += @intFromBool(first > target);
    }
    // Both ways to correct a first sum were needed often.
    try std.testing.expect(short > 500 and over > 500);
}

test "[property] - [exact order-0 rANS]: round trips every length and lane count" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(51);
    const r = prng.random();
    inline for (.{ 1, 8, 32 }) |L| {
        for ([_]usize{ 0, 1, 2, 7, 8, 9, 17, 100, 4095, 70001 }) |n| {
            const buf = try gpa.alloc(u8, n);
            defer gpa.free(buf);
            for (buf, 0..) |*b, i| b.* = if (i % 5 == 0) r.int(u8) else @truncate(i * 13);
            const enc = try O0(L).encode(gpa, buf);
            defer gpa.free(enc);
            const dec = try gpa.alloc(u8, n);
            defer gpa.free(dec);
            try O0(L).decode(enc, dec);
            try std.testing.expectEqualSlices(u8, buf, dec);
        }
    }
}

test "[property] - [exact order-1 rANS]: round trips every length, context shift, and lane count" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(49);
    const r = prng.random();
    inline for (.{ .{ 4, 12 }, .{ 48, 12 }, .{ 8, 11 } }) |cfg| {
        const C = IntP(cfg[0], cfg[1]);
        for ([_]usize{ 1, 2, 3, 5, 47, 48, 49, 191, 192, 193, 4095, 70001 }) |n| {
            const buf = try gpa.alloc(u8, n);
            defer gpa.free(buf);
            for (buf, 0..) |*b, i| b.* = if (i % 5 == 0) r.int(u8) else @truncate(i * 13);
            inline for (.{ 0, 4, 6 }) |shift| {
                const enc = try C.encode(gpa, buf, shift);
                defer gpa.free(enc);
                const dec = try gpa.alloc(u8, n);
                defer gpa.free(dec);
                try C.decode(gpa, enc, dec, shift);
                try std.testing.expectEqualSlices(u8, buf, dec);
            }
        }
    }
}

test "[failure] - [exact order-0 rANS]: rejects a damaged chunk" {
    const gpa = std.testing.allocator;
    var buf: [1000]u8 = undefined;
    for (&buf, 0..) |*b, i| b.* = @truncate(i * 7);
    const enc = try O0(32).encode(gpa, &buf);
    defer gpa.free(enc);
    var out: [1000]u8 = undefined;
    // A frequency table that does not sum to 4096, a state below the lower bound, a missing
    // word, and nonzero padding.
    for ([_]usize{ 0, 512, enc.len - 1 }) |at| {
        const bad = try gpa.dupe(u8, enc);
        defer gpa.free(bad);
        bad[at] +%= 1;
        try std.testing.expect(std.meta.isError(O0(32).decode(bad, &out)));
    }
    try std.testing.expectError(error.Truncated, O0(32).decode(enc[0 .. 512 + 32 * 4], &out));
}
