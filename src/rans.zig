//! rANS coding of a run of bytes, with 12-bit frequencies. Order 0 gives 32 states one symbol each in
//! turn. Order 1 gives each of 48 states a stretch of its own, the last one with the rest, and picks
//! one of four tables by the top two bits of the byte before; the first byte of a stretch counts as
//! coming after a zero. A coded body holds the states, one stream of 16-bit words that all of them
//! share, and zeros up to the bytes a decoder may load past the last word.
//!
//! Encoders go from the last symbol to the first and write their words backward, so that a decoder
//! reads both forward. The loops over whole groups of states are here for one state at a time and in
//! `rans_avx2.zig` for eight; both give the same bytes. A decoder refuses a body that leaves words
//! over or a state away from where the encoder began.

const std = @import("std");
const builtin = @import("builtin");

pub const Counts = [256]u32;
pub const Frequencies = [256]u16;
pub const DecodeTable = [TOTAL]u32;

pub const CONTEXTS = 4;
pub const MIN_ORDER_1 = 4 * STATES_1;
pub const TABLE_BYTES = 512;

pub const STATES_0 = 32;
pub const STATES_1 = 48;
pub const FREQUENCY_BITS = 12;
pub const TOTAL = 1 << FREQUENCY_BITS;
pub const LOWEST_STATE = 1 << 16;
pub const START_SHIFT = FREQUENCY_BITS + 1;

const WORD_SLACK = 9;
const MAY_HAVE_AVX2 = builtin.cpu.arch == .x86_64;

pub fn bodyBound(states: usize, len: usize) usize {
    return 4 * states + 2 * (len + WORD_SLACK) + padding(states);
}

fn padding(states: usize) usize {
    return 2 * states + 2;
}

// --- Frequencies ---

pub fn normalize(counts: *const Counts) Frequencies {
    var frequencies: Frequencies = @splat(0);
    var total: u64 = 0;
    for (counts) |count| total += count;
    if (total == 0) return frequencies;

    var shares: [256]Share = undefined;
    var used: usize = 0;
    var assigned: u32 = 0;
    for (counts, 0..) |count, byte| {
        if (count == 0) continue;
        const scaled = @as(u64, count) * TOTAL;
        const whole: u16 = @intCast(@max(1, scaled / total));
        frequencies[byte] = whole;
        shares[used] = .{ .fraction = scaled % total, .count = count, .byte = @intCast(byte) };
        used += 1;
        assigned += whole;
    }
    if (assigned < TOTAL) {
        std.sort.pdq(Share, shares[0..used], {}, Share.before);
        for (shares[0 .. TOTAL - assigned]) |share| frequencies[share.byte] += 1;
        return frequencies;
    }
    while (assigned > TOTAL) {
        var from: usize = undefined;
        var least: u64 = std.math.maxInt(u64);
        var alone = true;
        for (shares[0..used]) |share| {
            if (frequencies[share.byte] == 1 or share.fraction > least) continue;
            alone = share.fraction != least;
            if (alone or frequencies[share.byte] > frequencies[from]) from = share.byte;
            least = share.fraction;
        }
        const excess = if (alone) @min(assigned - TOTAL, frequencies[from] - 1) else 1;
        frequencies[from] -= @intCast(excess);
        assigned -= excess;
    }
    return frequencies;
}

const Share = struct {
    fraction: u64,
    count: u32,
    byte: u8,

    fn before(_: void, a: Share, b: Share) bool {
        if (a.fraction != b.fraction) return a.fraction > b.fraction;
        if (a.count != b.count) return a.count > b.count;
        return a.byte < b.byte;
    }
};

pub fn context(before: u8) usize {
    return before >> 6;
}

pub fn countPairs(input: []const u8) [CONTEXTS]Counts {
    var tables: [4][CONTEXTS]Counts = @splat(@splat(@splat(0)));
    if (input.len > 0) tables[0][0][input[0]] += 1;
    var i: usize = 1;
    while (i + 4 <= input.len) : (i += 4) {
        inline for (0..4) |k| tables[k][context(input[i + k - 1])][input[i + k]] += 1;
    }
    while (i < input.len) : (i += 1) tables[0][context(input[i - 1])][input[i]] += 1;
    var counts: [CONTEXTS]Counts = undefined;
    for (&counts, 0..) |*row, c| {
        for (row, 0..) |*sum, byte| sum.* = tables[0][c][byte] + tables[1][c][byte] + tables[2][c][byte] + tables[3][c][byte];
    }
    return counts;
}

pub fn countOrder1(input: []const u8, pairs: *const [CONTEXTS]Counts) [CONTEXTS]Counts {
    var counts = pairs.*;
    const stretch = input.len / STATES_1;
    for (1..STATES_1) |state| {
        const first = state * stretch;
        counts[context(input[first - 1])][input[first]] -= 1;
        counts[0][input[first]] += 1;
    }
    return counts;
}

pub fn buildTable(bytes: *const [TABLE_BYTES]u8, table: *DecodeTable) !void {
    var start: u32 = 0;
    for (0..256) |byte| {
        const frequency: u32 = std.mem.readInt(u16, bytes[2 * byte ..][0..2], .little);
        if (frequency > TOTAL - start) return error.InvalidChunk;
        for (0..frequency) |offset| {
            table[start + offset] = @intCast(byte << 24 | (frequency - 1) << 12 | offset);
        }
        start += frequency;
    }
    if (start != TOTAL) return error.InvalidChunk;
}

// --- Order 0 ---

pub fn encode0(input: []const u8, frequencies: *const Frequencies, out: []u8) usize {
    return encode0With(hasAvx2(), input, frequencies, out);
}

fn encode0With(avx2: bool, input: []const u8, frequencies: *const Frequencies, out: []u8) usize {
    std.debug.assert(out.len >= bodyBound(STATES_0, input.len));
    const symbols = packSymbols(frequencies);
    const words: [*]align(1) u16 = @ptrCast(out.ptr + 4 * STATES_0);
    var states: [STATES_0]u32 = @splat(LOWEST_STATE);
    var word = input.len + WORD_SLACK;
    const whole = input.len - input.len % STATES_0;
    var i = input.len;
    while (i > whole) {
        i -= 1;
        word = encodeOne(&states[i % STATES_0], .of(symbols[input[i]]), words, word);
    }
    const loop = if (MAY_HAVE_AVX2 and avx2) &mzarc_rans_encode_0 else &encodeGroups0;
    word = loop(&states, &symbols, input.ptr, whole, words, word);
    return closeBody(out, &states, word, input.len + WORD_SLACK);
}

fn encodeGroups0(
    states: *[STATES_0]u32,
    symbols: *const [256]u32,
    input: [*]const u8,
    len: usize,
    words: [*]align(1) u16,
    top: usize,
) callconv(.c) usize {
    const table = symbolTable(symbols);
    var word = top;
    var i = len;
    while (i > 0) {
        i -= 1;
        word = encodeOne(&states[i % STATES_0], table[input[i]], words, word);
    }
    return word;
}

pub fn decode0(body: []const u8, table: *const DecodeTable, out: []u8) !void {
    return decode0With(hasAvx2(), body, table, out);
}

fn decode0With(avx2: bool, body: []const u8, table: *const DecodeTable, out: []u8) !void {
    var states: [STATES_0]u32 = undefined;
    const limit = try openBody(body, &states);
    const whole = out.len - out.len % STATES_0;
    const loop = if (MAY_HAVE_AVX2 and avx2) &mzarc_rans_decode_0 else &decodeGroups0;
    var at = loop(&states, table, body.ptr, 4 * STATES_0, limit, out.ptr, whole);
    for (out[whole..], states[0 .. out.len - whole]) |*byte, *state| {
        if (at > limit) return error.InvalidChunk;
        const entry = table[state.* & (TOTAL - 1)];
        at = decodeOne(state, entry, body.ptr, at);
        byte.* = @truncate(entry >> 24);
    }
    try checkEnd(&states, at, limit);
}

fn decodeGroups0(
    states: *[STATES_0]u32,
    table: *const DecodeTable,
    body: [*]const u8,
    start: usize,
    limit: usize,
    out: [*]u8,
    len: usize,
) callconv(.c) usize {
    var at = start;
    var i: usize = 0;
    while (i < len and at <= limit) : (i += STATES_0) {
        var state: usize = 0;
        while (state < STATES_0) : (state += 4) {
            inline for (0..4) |k| {
                const entry = table[states[state + k] & (TOTAL - 1)];
                at = decodeOne(&states[state + k], entry, body, at);
                out[i + state + k] = @truncate(entry >> 24);
            }
        }
    }
    return at;
}

// --- Order 1 ---

pub fn encode1(input: []const u8, frequencies: *const [CONTEXTS]Frequencies, out: []u8) usize {
    return encode1With(hasAvx2(), input, frequencies, out);
}

fn encode1With(avx2: bool, input: []const u8, frequencies: *const [CONTEXTS]Frequencies, out: []u8) usize {
    std.debug.assert(input.len >= MIN_ORDER_1 and out.len >= bodyBound(STATES_1, input.len));
    var symbols: [CONTEXTS][256]u32 = undefined;
    for (&symbols, frequencies) |*row, *of_context| row.* = packSymbols(of_context);
    const words: [*]align(1) u16 = @ptrCast(out.ptr + 4 * STATES_1);
    var states: [STATES_1]u32 = @splat(LOWEST_STATE);
    var word = input.len + WORD_SLACK;
    const stretch = input.len / STATES_1;
    var i = input.len;
    while (i > STATES_1 * stretch) {
        i -= 1;
        word = encodeOne(&states[STATES_1 - 1], .of(symbols[context(input[i - 1])][input[i]]), words, word);
    }
    const loop = if (MAY_HAVE_AVX2 and avx2) &mzarc_rans_encode_1 else &encodeGroups1;
    word = loop(&states, &symbols, input.ptr, stretch, words, word);
    return closeBody(out, &states, word, input.len + WORD_SLACK);
}

fn encodeGroups1(
    states: *[STATES_1]u32,
    symbols: *const [CONTEXTS][256]u32,
    input: [*]const u8,
    stretch: usize,
    words: [*]align(1) u16,
    top: usize,
) callconv(.c) usize {
    var tables: [CONTEXTS][256]Symbol = undefined;
    for (&tables, symbols) |*table, *of_context| table.* = symbolTable(of_context);
    var word = top;
    var i = stretch;
    while (i > 0) {
        i -= 1;
        var state: usize = STATES_1;
        while (state > 0) {
            state -= 1;
            const at = state * stretch + i;
            const before = if (i == 0) 0 else input[at - 1];
            word = encodeOne(&states[state], tables[context(before)][input[at]], words, word);
        }
    }
    return word;
}

pub fn decode1(body: []const u8, tables: *const [CONTEXTS]DecodeTable, out: []u8) !void {
    return decode1With(hasAvx2(), body, tables, out);
}

fn decode1With(avx2: bool, body: []const u8, tables: *const [CONTEXTS]DecodeTable, out: []u8) !void {
    if (out.len < MIN_ORDER_1) return error.InvalidChunk;
    var states: [STATES_1]u32 = undefined;
    const limit = try openBody(body, &states);
    const stretch = out.len / STATES_1;
    const loop = if (MAY_HAVE_AVX2 and avx2) &mzarc_rans_decode_1 else &decodeGroups1;
    var at = loop(&states, tables, body.ptr, 4 * STATES_1, limit, out.ptr, stretch);
    const last = &states[STATES_1 - 1];
    for (STATES_1 * stretch..out.len) |i| {
        if (at > limit) return error.InvalidChunk;
        const entry = tables[context(out[i - 1])][last.* & (TOTAL - 1)];
        at = decodeOne(last, entry, body.ptr, at);
        out[i] = @truncate(entry >> 24);
    }
    try checkEnd(&states, at, limit);
}

fn decodeGroups1(
    states: *[STATES_1]u32,
    tables: *const [CONTEXTS]DecodeTable,
    body: [*]const u8,
    start: usize,
    limit: usize,
    out: [*]u8,
    stretch: usize,
) callconv(.c) usize {
    var before: [STATES_1]u8 = @splat(0);
    var at = start;
    var i: usize = 0;
    while (i < stretch and at <= limit) : (i += 1) {
        for (states, &before, 0..) |*state, *byte, k| {
            const entry = tables[context(byte.*)][state.* & (TOTAL - 1)];
            at = decodeOne(state, entry, body, at);
            byte.* = @truncate(entry >> 24);
            out[k * stretch + i] = byte.*;
        }
    }
    return at;
}

// --- One symbol ---

fn packSymbols(frequencies: *const Frequencies) [256]u32 {
    var symbols: [256]u32 = undefined;
    var start: u32 = 0;
    for (&symbols, frequencies) |*symbol, frequency| {
        symbol.* = frequency | start << START_SHIFT;
        start += frequency;
    }
    return symbols;
}

const Symbol = struct {
    reciprocal: u64,
    frequency: u32,
    start: u32,

    inline fn of(symbol: u32) Symbol {
        const frequency = symbol & (2 * TOTAL - 1);
        const quotient: i64 = @intFromFloat(0x1p44 / @as(f64, @floatFromInt(frequency)));
        return .{ .reciprocal = @intCast(quotient + 1), .frequency = frequency, .start = symbol >> START_SHIFT };
    }
};

fn symbolTable(symbols: *const [256]u32) [256]Symbol {
    var table: [256]Symbol = undefined;
    for (&table, symbols) |*entry, symbol| if (symbol & (2 * TOTAL - 1) != 0) {
        entry.* = .of(symbol);
    };
    return table;
}

inline fn encodeOne(state: *u32, symbol: Symbol, words: [*]align(1) u16, top: usize) usize {
    const full = (state.* >> 20) >= symbol.frequency;
    words[top - 1] = @truncate(state.*);
    const rest = if (full) state.* >> 16 else state.*;
    const quotient: u32 = @intCast(@as(u128, @as(u64, rest) << 20) * symbol.reciprocal >> 64);
    state.* = rest + symbol.start + quotient * (TOTAL - symbol.frequency);
    return top - @intFromBool(full);
}

inline fn decodeOne(state: *u32, entry: u32, body: [*]const u8, at: usize) usize {
    const rest = ((entry >> 12 & 0xfff) + 1) * (state.* >> FREQUENCY_BITS) + (entry & 0xfff);
    const word: u32 = std.mem.readInt(u16, body[at..][0..2], .little);
    const low = unpredictable(rest < LOWEST_STATE);
    state.* = (rest << @intCast(16 * low)) | (word & (0 -% low));
    return at + 2 * low;
}

inline fn unpredictable(condition: bool) u32 {
    const bit: u32 = @intFromBool(condition);
    if (builtin.zig_backend != .stage2_llvm) return bit;
    return asm (""
        : [out] "=r" (-> u32),
        : [in] "0" (bit),
    );
}

// --- Body ---

fn closeBody(out: []u8, states: []const u32, word: usize, top: usize) usize {
    for (states, 0..) |state, i| std.mem.writeInt(u32, out[4 * i ..][0..4], state, .little);
    const start = 4 * states.len;
    const len = 2 * (top - word);
    @memmove(out[start..][0..len], out[start + 2 * word ..][0..len]);
    @memset(out[start + len ..][0..padding(states.len)], 0);
    return start + len + padding(states.len);
}

fn openBody(body: []const u8, states: []u32) !usize {
    const start = 4 * states.len;
    if (body.len < start + padding(states.len)) return error.InvalidChunk;
    for (states, 0..) |*state, i| state.* = std.mem.readInt(u32, body[4 * i ..][0..4], .little);
    const limit = body.len - padding(states.len);
    if (!std.mem.allEqual(u8, body[limit..], 0)) return error.InvalidChunk;
    return limit;
}

fn checkEnd(states: []const u32, at: usize, limit: usize) !void {
    if (at != limit or !std.mem.allEqual(u32, states, LOWEST_STATE)) return error.InvalidChunk;
}

// --- AVX2 ---

extern fn mzarc_rans_encode_0(
    states: *[STATES_0]u32,
    symbols: *const [256]u32,
    input: [*]const u8,
    len: usize,
    words: [*]align(1) u16,
    top: usize,
) callconv(.c) usize;
extern fn mzarc_rans_decode_0(
    states: *[STATES_0]u32,
    table: *const DecodeTable,
    body: [*]const u8,
    start: usize,
    limit: usize,
    out: [*]u8,
    len: usize,
) callconv(.c) usize;
extern fn mzarc_rans_encode_1(
    states: *[STATES_1]u32,
    symbols: *const [CONTEXTS][256]u32,
    input: [*]const u8,
    stretch: usize,
    words: [*]align(1) u16,
    top: usize,
) callconv(.c) usize;
extern fn mzarc_rans_decode_1(
    states: *[STATES_1]u32,
    tables: *const [CONTEXTS]DecodeTable,
    body: [*]const u8,
    start: usize,
    limit: usize,
    out: [*]u8,
    stretch: usize,
) callconv(.c) usize;

var avx2_state: std.atomic.Value(enum(u8) { unknown, absent, present }) = .init(.unknown);

inline fn hasAvx2() bool {
    if (!MAY_HAVE_AVX2) return false;
    if (avx2_state.load(.monotonic) == .unknown) avx2_state.store(if (detectAvx2()) .present else .absent, .monotonic);
    return avx2_state.load(.monotonic) == .present;
}

fn detectAvx2() bool {
    const popcnt_osxsave_avx = 1 << 23 | 1 << 27 | 1 << 28;
    const bmi1_avx2_bmi2 = 1 << 3 | 1 << 5 | 1 << 8;
    const sse_avx_saved = 1 << 1 | 1 << 2;
    if (cpuid(0).eax < 7 or cpuid(1).ecx & popcnt_osxsave_avx != popcnt_osxsave_avx) return false;
    const saved = asm volatile ("xgetbv"
        : [_] "={eax}" (-> u32),
        : [_] "{ecx}" (@as(u32, 0)),
        : .{ .edx = true });
    return saved & sse_avx_saved == sse_avx_saved and cpuid(7).ebx & bmi1_avx2_bmi2 == bmi1_avx2_bmi2;
}

fn cpuid(leaf: u32) struct { eax: u32, ebx: u32, ecx: u32 } {
    var eax: u32 = undefined;
    var ebx: u32 = undefined;
    var ecx: u32 = undefined;
    asm volatile ("cpuid"
        : [_] "={eax}" (eax),
          [_] "={ebx}" (ebx),
          [_] "={ecx}" (ecx),
        : [_] "{eax}" (leaf),
          [_] "{ecx}" (@as(u32, 0)),
        : .{ .edx = true });
    return .{ .eax = eax, .ebx = ebx, .ecx = ecx };
}

// --- Tests ---

fn testInput(random: std.Random, input: []u8, shape: usize) void {
    var last: u8 = 0;
    for (input, 0..) |*byte, i| {
        byte.* = switch (shape) {
            0 => random.int(u8),
            1 => if (i % 5 == 0) random.int(u8) else @truncate(i * 13),
            2 => if (random.int(u8) < 250) 7 else random.int(u8),
            3 => 200,
            else => if (last < 64) 192 + random.uintLessThan(u8, 64) else random.uintLessThan(u8, 64),
        };
        last = byte.*;
    }
}

test "[property] - [rANS]: both kinds of loops write the same body, and each reads it back" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(57);
    var known: std.hash.Crc32 = .init();
    const tables = try allocator.create([CONTEXTS]DecodeTable);
    defer allocator.destroy(tables);
    for ([_]usize{ 0, 1, 31, 32, 33, 191, 192, 193, 250, 1000, 4097, 70_001, 300_003 }) |len| for (0..5) |shape| {
        const input = try allocator.alloc(u8, len);
        defer allocator.free(input);
        testInput(prng.random(), input, shape);
        const body = try allocator.alloc(u8, bodyBound(STATES_1, len));
        defer allocator.free(body);
        const again = try allocator.alloc(u8, body.len);
        defer allocator.free(again);
        const out = try allocator.alloc(u8, len);
        defer allocator.free(out);

        const pairs = countPairs(input);
        const of_states = if (len >= MIN_ORDER_1) countOrder1(input, &pairs) else undefined;
        var counts: Counts = @splat(0);
        for (input) |byte| counts[byte] += 1;
        const of_order_0 = normalize(&counts);
        var of_order_1: [CONTEXTS]Frequencies = undefined;
        if (len >= MIN_ORDER_1) for (&of_order_1, &of_states) |*frequencies, *row| {
            frequencies.* = normalize(row);
        };
        for ([_]u1{ 0, 1 }) |order| {
            if (order == 0 and len == 0 or order == 1 and len < MIN_ORDER_1) continue;
            const frequencies: []const Frequencies = if (order == 0) &.{of_order_0} else &of_order_1;
            for (frequencies, tables[0..frequencies.len]) |*of_context, *table| {
                if (std.mem.allEqual(u16, of_context, 0)) @memset(table, 0) else try buildTable(std.mem.asBytes(of_context), table);
            }
            const size = if (order == 0) encode0With(false, input, &of_order_0, body) else encode1With(false, input, &of_order_1, body);
            known.update(body[0..size]);
            for ([_]bool{ false, true }) |avx2| {
                if (avx2 and !hasAvx2()) continue;
                const same = if (order == 0) encode0With(avx2, input, &of_order_0, again) else encode1With(avx2, input, &of_order_1, again);
                try std.testing.expectEqualSlices(u8, body[0..size], again[0..same]);
                @memset(out, 0);
                const coded = body[0..size];
                if (order == 0) try decode0With(avx2, coded, &tables[0], out) else try decode1With(avx2, coded, tables, out);
                try std.testing.expectEqualSlices(u8, input, out);
            }
        }
    };
    try std.testing.expectEqual(0xbb95b1be, known.final());
}

test "[failure] - [rANS]: refuses a wrong sum of frequencies, damage, a lost word, and a length too short" {
    var input: [1000]u8 = undefined;
    for (&input, 0..) |*byte, i| byte.* = @truncate(i * 7);
    const pairs = countPairs(&input);
    var frequencies: [CONTEXTS]Frequencies = undefined;
    var tables: [CONTEXTS]DecodeTable = undefined;
    for (&frequencies, &tables, &countOrder1(&input, &pairs)) |*of_context, *table, *counts| {
        of_context.* = normalize(counts);
        try buildTable(std.mem.asBytes(of_context), table);
        const used = std.mem.indexOfNone(u16, of_context, &.{0}).?;
        for ([_]u16{ of_context[used] + 1, of_context[used] - 1, 5000 }) |wrong| {
            var bad = of_context.*;
            bad[used] = wrong;
            var unused: DecodeTable = undefined;
            try std.testing.expectError(error.InvalidChunk, buildTable(std.mem.asBytes(&bad), &unused));
        }
    }
    var body: [bodyBound(STATES_1, input.len)]u8 = undefined;
    const len = encode1(&input, &frequencies, &body);
    var out: [input.len]u8 = undefined;
    try decode1(body[0..len], &tables, &out);
    const Fault = struct { at: usize, len: usize };
    for ([_]Fault{
        .{ .at = 2, .len = len },
        .{ .at = len - 1, .len = len },
        .{ .at = 0, .len = len - 2 },
        .{ .at = 0, .len = 4 * STATES_1 },
        .{ .at = len, .len = len + 2 },
    }) |fault| {
        var bad: [body.len]u8 = @splat(0);
        @memcpy(bad[0..len], body[0..len]);
        if (fault.at < len) bad[fault.at] ^= 1;
        for ([_]bool{ false, true }) |avx2| {
            if (avx2 and !hasAvx2()) continue;
            try std.testing.expectError(error.InvalidChunk, decode1With(avx2, bad[0..fault.len], &tables, &out));
            try std.testing.expectError(error.InvalidChunk, decode1With(avx2, body[0..len], &tables, out[0..40]));
        }
    }
}

fn normalizeByUnits(counts: *const Counts) Frequencies {
    var total: u64 = 0;
    for (counts) |count| total += count;
    var frequencies: Frequencies = @splat(0);
    var fractions: [256]u64 = @splat(0);
    var assigned: u32 = 0;
    for (counts, 0..) |count, byte| if (count != 0) {
        frequencies[byte] = @intCast(@max(1, @as(u64, count) * TOTAL / total));
        fractions[byte] = @as(u64, count) * TOTAL % total;
        assigned += frequencies[byte];
    };
    while (assigned != TOTAL) {
        const missing = assigned < TOTAL;
        var best: ?usize = null;
        for (0..256) |byte| {
            if (if (missing) counts[byte] == 0 else frequencies[byte] <= 1) continue;
            const other = best orelse {
                best = byte;
                continue;
            };
            const better = if (fractions[byte] != fractions[other])
                (fractions[byte] > fractions[other]) == missing
            else if (missing) counts[byte] > counts[other] else frequencies[byte] > frequencies[other];
            if (better) best = byte;
        }
        if (missing) {
            frequencies[best.?] += 1;
            fractions[best.?] = 0;
            assigned += 1;
        } else {
            frequencies[best.?] -= 1;
            assigned -= 1;
        }
    }
    return frequencies;
}

test "[differential] - [rANS]: frequencies equal the ones handed out unit by unit" {
    var prng = std.Random.DefaultPrng.init(3);
    const random = prng.random();
    for (0..2000) |round| {
        var counts: Counts = @splat(0);
        const largest = @as(u32, 1) << @intCast(round % 18);
        for (counts[0 .. 1 + random.uintLessThan(usize, 256)]) |*count| count.* = switch (round % 3) {
            0 => 1 + random.uintLessThan(u32, largest),
            1 => if (random.uintLessThan(u32, 20) == 0) 1 + random.uintLessThan(u32, 16 * largest) else 1,
            else => largest * (1 + random.uintLessThan(u32, 3)),
        };
        random.shuffle(u32, &counts);
        try std.testing.expectEqualSlices(u16, &normalizeByUnits(&counts), &normalize(&counts));
    }
}
