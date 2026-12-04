//! The exact mode's array streams and chunk coder.
//!
//! An array whose Base64 text is canonical (standard alphabet, padded, no whitespace, zero bits
//! under the padding) leaves the text as bytes. A repeat of a recent array becomes a reference
//! into a window both sides keep. A new array is classified from its bytes and its declared
//! precision: compressed and odd-sized arrays go to the generic byte stream; 8-byte and 4-byte
//! values go to byte-plane streams, as differences when their bit patterns never decrease;
//! doubles that are all short decimals go to four planes of zigzag decimal differences. A wrong
//! class costs size only: every transform is reversible.
//!
//! Each stream is cut into chunks, each coded with the smallest of raw deflate, order-0 rANS,
//! and four-context order-1 rANS (`exact_rans_simd.zig`), with the stream's previous tables
//! when they cost less than new ones.

const std = @import("std");
const zipir = @import("zipir");
const rans = @import("exact_rans.zig");
const simd = @import("exact_rans_simd.zig");

const Allocator = std.mem.Allocator;
/// Raw deflate, for chunks whose bytes repeat and for the document sections.
pub const Lz = zipir.deflate;

/// Chunk sizes: the generic stream is decoded one chunk at a time, so its chunks are large;
/// plane streams decode up to eight at once, so theirs are small.
pub const chunk_bytes = 512 << 10;
pub const plane_chunk_bytes = 128 << 10;

/// The largest coded chunk: order-1 rANS of an incompressible chunk with all four tables.
pub const max_coded_chunk = 1 + 4 * 512 + 4 * simd.o1_lanes + 2 * chunk_bytes + 2 * simd.o1_lanes + 2;

pub fn chunkFor(stream: usize) usize {
    return if (stream == 0) chunk_bytes else plane_chunk_bytes;
}

/// How a new array is stored; the value is its mark's kind field.
pub const Kind = enum(u3) { generic = 0, d64 = 1, p64 = 2, d32 = 3, p32 = 4, dec64 = 5 };

pub fn width(kind: Kind) usize {
    return switch (kind) {
        .generic => 1,
        .dec64 => 4,
        .d64, .p64 => 8,
        .d32, .p32 => 4,
    };
}

/// First stream index of each kind's planes; stream 0 is the generic byte stream.
pub fn base(kind: Kind) usize {
    return switch (kind) {
        .generic => 0,
        .d64 => 1,
        .p64 => 9,
        .d32 => 17,
        .p32 => 21,
        .dec64 => 25,
    };
}
/// Streams: the generic stream, then the planes of each kind.
pub const stream_count = 29;

/// Whether at least 90% of a sample of 8-byte values look like doubles of moderate magnitude.
fn plausible64(bytes: []const u8) bool {
    const n = bytes.len / 8;
    var ok: usize = 0;
    var i: usize = 0;
    const step = @max(1, n / 64);
    var seen: usize = 0;
    while (i < n) : (i += step) {
        const v = std.mem.readInt(u64, bytes[i * 8 ..][0..8], .little);
        const e = (v >> 52) & 0x7ff;
        seen += 1;
        if (v << 1 == 0 or (e >= 960 and e <= 1090)) ok += 1;
    }
    return ok * 10 >= seen * 9;
}

/// Whether the values never decrease and never have the top bit set.
fn nonDecreasing(comptime T: type, bytes: []const u8) bool {
    const n = bytes.len / @sizeOf(T);
    var prev: T = 0;
    for (0..n) |i| {
        const v = std.mem.readInt(T, bytes[i * @sizeOf(T) ..][0..@sizeOf(T)], .little);
        if (v >> (@bitSizeOf(T) - 1) != 0) return false;
        if (v < prev) return false;
        prev = v;
    }
    return true;
}

/// What the array's element declares: nothing usable, 32-bit or 64-bit values without
/// compression, or a compression.
pub const Width = enum { unknown, w32, w64, compressed };

/// The class of a new array from its bytes and the precision its element declares.
pub fn classify(bytes: []const u8, w: Width) Kind {
    const zlib_headed = bytes.len >= 2 and bytes[0] & 0x0f == 8 and (@as(u16, bytes[0]) << 8 | bytes[1]) % 31 == 0;
    switch (w) {
        .compressed => return .generic,
        .w64 => if (bytes.len >= 16 and bytes.len % 8 == 0) return if (nonDecreasing(u64, bytes)) .d64 else .p64,
        .w32 => if (bytes.len >= 8 and bytes.len % 4 == 0) return if (nonDecreasing(u32, bytes)) .d32 else .p32,
        .unknown => {
            if (zlib_headed) return .generic;
            if (bytes.len >= 16 and bytes.len % 8 == 0 and plausible64(bytes)) return if (nonDecreasing(u64, bytes)) .d64 else .p64;
            if (bytes.len >= 8 and bytes.len % 4 == 0) return if (nonDecreasing(u32, bytes)) .d32 else .p32;
        },
    }
    return .generic;
}

/// The smallest d in 0..9 such that every value is exactly (f64)M / 10^d for an integer
/// |M| < 2^53, compared bit for bit (so -0.0 and NaN never qualify); null when none does.
pub fn decimalScale(bytes: []const u8) ?u4 {
    if (bytes.len < 16 or bytes.len % 8 != 0) return null;
    const n = bytes.len / 8;
    var d: u4 = 0;
    outer: while (d <= 9) : (d += 1) {
        const p = pow10f[d];
        for (0..n) |i| {
            const bits = std.mem.readInt(u64, bytes[i * 8 ..][0..8], .little);
            const v: f64 = @bitCast(bits);
            if (!std.math.isFinite(v) or @abs(v) * p >= 9.0e15) return null;
            // Exactly what the decoder computes: through the integer, then divide.
            const m: i64 = @intFromFloat(@round(v * p));
            const back: u64 = @bitCast(@as(f64, @floatFromInt(m)) / p);
            if (back != bits) continue :outer;
        }
        return d;
    }
    return null;
}

pub const pow10f = [_]f64{ 1, 10, 100, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9 };

/// Zigzag u32 differences of M = round(v * 10^d), or null when one does not fit 32 bits.
pub fn decimalDeltas(gpa: Allocator, bytes: []const u8, d: u4, out: *std.ArrayList(u32)) !bool {
    out.clearRetainingCapacity();
    try out.ensureTotalCapacity(gpa, bytes.len / 8);
    var prev: i64 = 0;
    for (0..bytes.len / 8) |i| {
        const v: f64 = @bitCast(std.mem.readInt(u64, bytes[i * 8 ..][0..8], .little));
        const m: i64 = @intFromFloat(@round(v * pow10f[d]));
        const z = m -% prev;
        prev = m;
        const zz: u64 = @bitCast((z << 1) ^ (z >> 63));
        if (zz > std.math.maxInt(u32)) return false;
        out.appendAssumeCapacity(@intCast(zz));
    }
    return true;
}

/// Appends the deltas to the four byte-plane streams of `dec64`.
pub fn scatterDecimal(gpa: Allocator, streams: *[stream_count]std.ArrayList(u8), deltas: []const u32) !void {
    const b0 = base(.dec64);
    for (0..4) |p| try streams[b0 + p].ensureUnusedCapacity(gpa, deltas.len);
    for (deltas) |z| {
        for (0..4) |p| streams[b0 + p].appendAssumeCapacity(@truncate(z >> @intCast(8 * p)));
    }
}

/// Rebuilds the values from zigzag deltas.
pub inline fn decimalValue(m: *i64, zz: u32, scale: f64) u64 {
    const z: i64 = @bitCast(@as(u64, zz >> 1) ^ (0 -% @as(u64, zz & 1)));
    m.* +%= z;
    return @bitCast(@as(f64, @floatFromInt(m.*)) / scale);
}

pub fn putVarint(list: *std.ArrayList(u8), gpa: Allocator, value: u64) !void {
    var v = value;
    while (v >= 0x80) : (v >>= 7) try list.append(gpa, @as(u8, @truncate(v)) | 0x80);
    try list.append(gpa, @truncate(v));
}

pub fn getVarint(bytes: []const u8, pos: *usize) !u64 {
    var value: u64 = 0;
    var s: u6 = 0;
    while (true) {
        if (pos.* >= bytes.len) return error.Truncated;
        const b = bytes[pos.*];
        pos.* += 1;
        value |= @as(u64, b & 0x7f) << s;
        if (b & 0x80 == 0) return value;
        if (s == 63) return error.Overflow;
        s += 7;
    }
}

const V32 = @Vector(32, u8);

/// Decodes 32 Base64 characters into 24 bytes, storing 32 (the last 8 are scratch). Returns,
/// per lane, 0x80 when the character is not in the alphabet.
inline fn decodeBlock32(c: V32, dst: *[32]u8) V32 {
    const upper = (c -% @as(V32, @splat('A'))) < @as(V32, @splat(26));
    const lower = (c -% @as(V32, @splat('a'))) < @as(V32, @splat(26));
    const digit = (c -% @as(V32, @splat('0'))) < @as(V32, @splat(10));
    const plus = c == @as(V32, @splat('+'));
    const slash = c == @as(V32, @splat('/'));
    const zero: V32 = @splat(0);
    var off: V32 = @select(u8, upper, @as(V32, @splat(@as(u8, @bitCast(@as(i8, -65))))), zero);
    off = @select(u8, lower, @as(V32, @splat(@as(u8, @bitCast(@as(i8, -71))))), off);
    off = @select(u8, digit, @as(V32, @splat(4)), off);
    off = @select(u8, plus, @as(V32, @splat(19)), off);
    off = @select(u8, slash, @as(V32, @splat(16)), off);
    const valid = @select(bool, upper, upper, @select(bool, lower, lower, @select(bool, digit, digit, @select(bool, plus, plus, slash))));
    const v = c +% off;
    // Each 32-bit lane holds values a, b, c, d (a lowest): a << 18 | b << 12 | c << 6 | d.
    const w: @Vector(8, u32) = @bitCast(v);
    const m: @Vector(8, u32) = @splat(0xff);
    const packed24 = ((w & m) << @splat(18)) | (((w >> @splat(8)) & m) << @splat(12)) |
        (((w >> @splat(16)) & m) << @splat(6)) | (w >> @splat(24));
    const bytes: V32 = @bitCast(packed24);
    // Big-endian 3 bytes of each lane, packed: lane k gives bytes 4k+2, 4k+1, 4k.
    const order = comptime blk: {
        var t: [32]i32 = undefined;
        for (0..8) |k| {
            t[3 * k] = 4 * k + 2;
            t[3 * k + 1] = 4 * k + 1;
            t[3 * k + 2] = 4 * k;
        }
        for (24..32) |k| t[k] = 0;
        break :blk t;
    };
    dst.* = @shuffle(u8, bytes, undefined, order);
    return @select(u8, valid, zero, @as(V32, @splat(0x80)));
}

const b64_value: [256]u8 = blk: {
    var t: [256]u8 = @splat(0x80);
    for ("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/", 0..) |c, v| t[c] = v;
    break :blk t;
};

/// Appends the bytes of `text` to `list` when `text` is the canonical Base64 of its bytes
/// (standard alphabet, padded, no whitespace, zero bits under the padding), so that encoding
/// them gives `text` back; returns the appended bytes. Null, with `list` as it was, otherwise.
pub fn canonicalBase64Append(gpa: Allocator, list: *std.ArrayList(u8), text: []const u8) !?[]u8 {
    if (text.len == 0 or text.len % 4 != 0) return null;
    const pad_n: usize = if (text[text.len - 1] != '=') 0 else if (text[text.len - 2] != '=') 1 else 2;
    const n = text.len / 4 * 3 - pad_n;
    if (n == 0) return null;
    const start = list.items.len;
    // 8 bytes of slack: the vector loop stores 32 bytes per 24 it keeps.
    try list.ensureUnusedCapacity(gpa, n + 8);
    try list.resize(gpa, start + n);
    errdefer list.shrinkRetainingCapacity(start);
    const buf = list.items[start..];
    const wide = list.allocatedSlice()[start..];
    var bad: u8 = 0;
    var o: usize = 0;
    var i: usize = 0;
    const body = text.len - 4;
    var vbad: V32 = @splat(0);
    while (i + 32 <= body) : (i += 32) {
        const c: V32 = text[i..][0..32].*;
        vbad |= decodeBlock32(c, wide[o..][0..32]);
        o += 24;
    }
    bad |= @reduce(.Or, vbad);
    while (i < body) : (i += 4) {
        const a = b64_value[text[i]];
        const b = b64_value[text[i + 1]];
        const c = b64_value[text[i + 2]];
        const d = b64_value[text[i + 3]];
        bad |= a | b | c | d;
        const v = (@as(u32, a) << 18) | (@as(u32, b) << 12) | (@as(u32, c) << 6) | d;
        buf[o] = @truncate(v >> 16);
        buf[o + 1] = @truncate(v >> 8);
        buf[o + 2] = @truncate(v);
        o += 3;
    }
    const a = b64_value[text[i]];
    const b = b64_value[text[i + 1]];
    const c = if (pad_n == 2) 0 else b64_value[text[i + 2]];
    const d = if (pad_n >= 1) 0 else b64_value[text[i + 3]];
    bad |= a | b | c | d;
    if (bad & 0x80 != 0) {
        list.shrinkRetainingCapacity(start);
        return null;
    }
    const v = (@as(u32, a) << 18) | (@as(u32, b) << 12) | (@as(u32, c) << 6) | d;
    // Canonical: the bits under the padding are zero.
    if (v & (if (pad_n == 2) @as(u32, 0xffff) else if (pad_n == 1) @as(u32, 0xff) else 0) != 0) {
        list.shrinkRetainingCapacity(start);
        return null;
    }
    buf[o] = @truncate(v >> 16);
    if (pad_n < 2) buf[o + 1] = @truncate(v >> 8);
    if (pad_n < 1) buf[o + 2] = @truncate(v);
    return buf;
}

/// Appends an array's bytes to its kind's streams: delta first for d64 and d32, then byte planes.
pub fn scatter(gpa: Allocator, streams: *[stream_count]std.ArrayList(u8), kind: Kind, bytes: []const u8) !void {
    const w = width(kind);
    if (w == 1) return streams[0].appendSlice(gpa, bytes);
    const n = bytes.len / w;
    const b0 = base(kind);
    for (0..w) |p| try streams[b0 + p].ensureUnusedCapacity(gpa, n);
    var prev: u64 = 0;
    for (0..n) |i| {
        var v: u64 = if (w == 8) std.mem.readInt(u64, bytes[i * 8 ..][0..8], .little) else std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little);
        if (kind == .d64 or kind == .d32) {
            const d = v -% prev;
            prev = v;
            v = d;
        }
        for (0..w) |p| streams[b0 + p].appendAssumeCapacity(@truncate(v >> @intCast(8 * p)));
    }
}

const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

const pairs: [4096][2]u8 = blk: {
    @setEvalBranchQuota(20000);
    var t: [4096][2]u8 = undefined;
    for (0..4096) |i| t[i] = .{ alphabet[i >> 6], alphabet[i & 63] };
    break :blk t;
};

/// Characters of the padded Base64 of `n` bytes.
pub fn encodedLen(n: usize) usize {
    return (n + 2) / 3 * 4;
}

const U8x = @Vector(8, u32);

/// Lane k of the result holds input bytes 3k, 3k+1, 3k+2 as the big-endian 24-bit value
/// `a << 16 | b << 8 | c`.
const spread: [32]i32 = blk: {
    var m: [32]i32 = undefined;
    for (0..8) |k| {
        m[4 * k + 0] = 3 * k + 2;
        m[4 * k + 1] = 3 * k + 1;
        m[4 * k + 2] = 3 * k;
        m[4 * k + 3] = 3 * k; // masked off below
    }
    break :blk m;
};

/// Encodes 24 bytes (reading 32) into 32 characters.
inline fn block(dest: *[32]u8, src: *const [32]u8) void {
    const in: V32 = src.*;
    const lanes: U8x = @bitCast(@shuffle(u8, in, undefined, spread));
    const v = lanes & @as(U8x, @splat(0xff_ffff));
    const m6: U8x = @splat(63);
    const idx = ((v >> @splat(18)) & m6) | (((v >> @splat(12)) & m6) << @splat(8)) |
        (((v >> @splat(6)) & m6) << @splat(16)) | ((v & m6) << @splat(24));
    const c: V32 = @bitCast(idx);
    const off: V32 = @select(u8, c < @as(V32, @splat(26)), @as(V32, @splat(65)), @select(u8, c < @as(V32, @splat(52)), @as(V32, @splat(71)), @select(u8, c < @as(V32, @splat(62)), @as(V32, @splat(252)), @select(u8, c == @as(V32, @splat(62)), @as(V32, @splat(237)), @as(V32, @splat(240))))));
    dest.* = c +% off;
}

/// Writes the padded standard Base64 of `src` (24 bytes per vector step, then a table of all
/// 4,096 two-character pairs) into `dest`, which is exactly `encodedLen(src.len)` long.
pub fn base64Encode(dest: []u8, src: []const u8) void {
    std.debug.assert(dest.len == encodedLen(src.len));
    var i: usize = 0;
    var o: usize = 0;
    while (src.len - i >= 32) : ({
        i += 24;
        o += 32;
    }) block(dest[o..][0..32], src[i..][0..32]);
    while (src.len - i >= 3) : ({
        i += 3;
        o += 4;
    }) {
        const v = (@as(u32, src[i]) << 16) | (@as(u32, src[i + 1]) << 8) | src[i + 2];
        dest[o..][0..2].* = pairs[v >> 12];
        dest[o + 2 ..][0..2].* = pairs[v & 0xfff];
    }
    switch (src.len - i) {
        0 => {},
        1 => {
            const v = @as(u32, src[i]) << 16;
            dest[o..][0..2].* = pairs[v >> 12];
            dest[o + 2 ..][0..2].* = "==".*;
        },
        2 => {
            const v = (@as(u32, src[i]) << 16) | (@as(u32, src[i + 1]) << 8);
            dest[o..][0..2].* = pairs[v >> 12];
            dest[o + 2] = alphabet[(v >> 6) & 63];
            dest[o + 3] = '=';
        },
        else => unreachable,
    }
}

/// Recent arrays, kept by both sides in the same order so a repeat can be coded as its
/// distance back: every new array of at most `max_bytes` enters, and the oldest leave while
/// the total passes `cap` or the ring needs their space. One ring buffer of `cap + max_bytes`
/// holds them, so adding never allocates. The encoder also indexes them by content.
pub const RefWindow = struct {
    gpa: Allocator,
    cap: usize,
    index: bool,
    ring: []u8 = &.{},
    wp: usize = 0,
    /// (offset, length) of each live entry, oldest first from `head`.
    entries: std.ArrayList([2]u32) = .empty,
    head: usize = 0,
    total: usize = 0,
    next_seq: u64 = 0,
    /// A direct-mapped table from an entry's fingerprint (length, first and last 64 bytes) to
    /// its fingerprint and sequence number; collisions overwrite, and a hit is confirmed as live
    /// and equal against the ring's bytes, so stale slots are harmless and nothing is removed.
    table: []Slot = &.{},

    const Slot = struct { fp: u64 = 0, seq: u64 = std.math.maxInt(u64) };
    const table_bits = 14;

    pub const max_bytes = 64 << 10;

    fn fingerprint(bytes: []const u8) u64 {
        const k = @min(bytes.len, 64);
        const a = std.hash.Wyhash.hash(bytes.len, bytes[0..k]);
        return std.hash.Wyhash.hash(a, bytes[bytes.len - k ..]);
    }

    pub fn deinit(self: *RefWindow) void {
        if (self.ring.len != 0) self.gpa.free(self.ring);
        self.entries.deinit(self.gpa);
        if (self.table.len != 0) self.gpa.free(self.table);
    }

    fn slice(self: *const RefWindow, e: [2]u32) []u8 {
        return self.ring[e[0]..][0..e[1]];
    }

    fn evictOldest(self: *RefWindow) void {
        const e = self.entries.items[self.head];
        self.total -= e[1];
        self.head += 1;
    }

    pub fn add(self: *RefWindow, bytes: []const u8) !void {
        std.debug.assert(bytes.len <= max_bytes);
        if (self.ring.len == 0) self.ring = try self.gpa.alloc(u8, self.cap + max_bytes);
        if (self.wp + bytes.len > self.ring.len) self.wp = 0;
        const lo = self.wp;
        const hi = self.wp + bytes.len;
        // The oldest entries are the next ones ahead of the write position in the ring.
        while (self.head < self.entries.items.len) {
            const e = self.entries.items[self.head];
            const overlaps = e[0] < hi and lo < e[0] + e[1];
            if (!overlaps and self.total + bytes.len <= self.cap) break;
            self.evictOldest();
        }
        @memcpy(self.ring[lo..hi], bytes);
        try self.entries.append(self.gpa, .{ @intCast(lo), @intCast(bytes.len) });
        if (self.index) {
            if (self.table.len == 0) {
                self.table = try self.gpa.alloc(Slot, 1 << table_bits);
                @memset(self.table, .{});
            }
            const fp = fingerprint(bytes);
            self.table[@intCast(fp >> (64 - table_bits))] = .{ .fp = fp, .seq = self.next_seq };
        }
        self.next_seq += 1;
        self.total += bytes.len;
        self.wp = hi;
        if (self.head > 1024 and self.head * 2 > self.entries.items.len) {
            const live = self.entries.items.len - self.head;
            std.mem.copyForwards([2]u32, self.entries.items[0..live], self.entries.items[self.head..]);
            self.entries.shrinkRetainingCapacity(live);
            self.head = 0;
        }
    }

    /// Distance back (1 = the latest) of an array with these bytes, if still in the window.
    pub fn find(self: *const RefWindow, bytes: []const u8) ?u64 {
        if (self.table.len == 0) return null;
        const fp = fingerprint(bytes);
        const slot = self.table[@intCast(fp >> (64 - table_bits))];
        if (slot.fp != fp or slot.seq >= self.next_seq) return null;
        const distance = self.next_seq - slot.seq;
        const have = self.get(distance) orelse return null;
        return if (std.mem.eql(u8, have, bytes)) distance else null;
    }

    pub fn get(self: *const RefWindow, distance: u64) ?[]const u8 {
        const live = self.entries.items.len - self.head;
        if (distance == 0 or distance > live) return null;
        return self.slice(self.entries.items[self.entries.items.len - @as(usize, @intCast(distance))]);
    }
};

/// Scratch reused across chunks: the deflate compressor and its output.
pub const ChunkEncoder = struct {
    gpa: Allocator,
    zc: *Lz.Compressor,
    zout: std.Io.Writer.Allocating,

    pub fn init(gpa: Allocator) !ChunkEncoder {
        return .{ .gpa = gpa, .zc = try gpa.create(Lz.Compressor), .zout = .init(gpa) };
    }

    pub fn deinit(self: *ChunkEncoder) void {
        self.gpa.destroy(self.zc);
        self.zout.deinit();
    }

    /// Raw deflate of `bytes`; valid until the next call.
    fn deflate(self: *ChunkEncoder, bytes: []const u8, preset: zipir.Preset) ![]const u8 {
        self.zout.clearRetainingCapacity();
        try self.zc.init(&self.zout.writer, .{ .preset = preset });
        try self.zc.writer.writeAll(bytes);
        _ = try self.zc.finish();
        return self.zout.written();
    }

    /// One raw deflate stream of the parts in order, each ended with a flush (a block boundary,
    /// so each part gets its own Huffman codes); valid until the next call.
    pub fn deflateParts(self: *ChunkEncoder, parts: []const []const u8, preset: zipir.Preset) ![]const u8 {
        self.zout.clearRetainingCapacity();
        try self.zc.init(&self.zout.writer, .{ .preset = preset });
        for (parts) |part| {
            try self.zc.writer.writeAll(part);
            try self.zc.writer.flush();
        }
        _ = try self.zc.finish();
        return self.zout.written();
    }
};

/// Chunk tags: how a chunk's bytes are coded.
pub const Tag = enum(u8) {
    /// Raw deflate.
    deflate = 0,
    /// Order-0 rANS with its 512-byte frequency table.
    o0 = 2,
    /// Order-1 rANS with its context bitmap and tables.
    o1 = 3,
    /// Order-0 rANS with the stream's latest order-0 table.
    o0_reused = 6,
    /// Order-1 rANS with the stream's latest order-1 tables.
    o1_reused = 7,
};

/// A stream's latest rANS tables, as their bytes. Both sides keep them across chunks and
/// blocks; a chunk may code with them and omit its own.
pub const TableState = struct {
    /// Fresh tables sent and chunks that reused one: how many chunks a fresh table serves here.
    fresh: u32 = 0,
    reused: u32 = 0,
    o0: [512]u8 = undefined,
    has_o0: bool = false,
    o1: [1 + 4 * 512]u8 = undefined,
    o1_len: usize = 0,
};

/// Estimated coded size of order-0 rANS: the entropy of the histogram plus the table.
fn estimateO0(counts: *const [256]u32, len: usize) f64 {
    var bits: f64 = 0;
    const n: f64 = @floatFromInt(len);
    for (counts) |cu| {
        const c: f64 = @floatFromInt(cu);
        if (c > 0) bits -= c * @log2(c / n);
    }
    return bits / 8 + 512;
}

/// Estimated coded size of the four-context order-1 coder from the chunk's pair counts.
fn estimateO1(counts: *const [4][256]u32) f64 {
    var bits: f64 = 0;
    for (counts) |row| {
        var t: f64 = 0;
        for (row) |c| t += @floatFromInt(c);
        if (t == 0) continue;
        for (row) |c| if (c > 0) {
            const cf: f64 = @floatFromInt(c);
            bits -= cf * @log2(cf / t);
        };
    }
    return bits / 8 + 4 * 512;
}

/// The share of `chunk` covered by 4-byte sequences seen earlier in it, from a 4096-entry table
/// of their last occurrence (verified, so a hash clash never counts); four evenly spaced 4 KiB
/// windows stand for a large chunk. Zlib output and float noise come out near 0.
fn repeatShare(chunk: []const u8) f64 {
    const win = 4 << 10;
    if (chunk.len > 4 * win) {
        var sum: f64 = 0;
        for (0..4) |k| {
            const at = (chunk.len - win) * k / 3;
            sum += repeatShare(chunk[at..][0..win]);
        }
        return sum / 4;
    }
    if (chunk.len < 64) return 1;
    var last: [4096]u32 = @splat(std.math.maxInt(u32));
    var covered: usize = 0;
    var i: usize = 0;
    var skip_to: usize = 0;
    while (i + 4 <= chunk.len) : (i += 1) {
        const v = std.mem.readInt(u32, chunk[i..][0..4], .little);
        const h: usize = @intCast((@as(u64, v) *% 0x9E3779B97F4A7C15) >> 52);
        const prev = last[h];
        last[h] = @intCast(i);
        if (i < skip_to or prev == std.math.maxInt(u32)) continue;
        if (std.mem.readInt(u32, chunk[prev..][0..4], .little) == v) {
            covered += 4;
            skip_to = i + 4;
        }
    }
    return @as(f64, @floatFromInt(covered)) / @as(f64, @floatFromInt(chunk.len));
}

fn readFreqs(bytes: *const [512]u8) [256]u16 {
    var f: [256]u16 = undefined;
    for (0..256) |b| f[b] = std.mem.readInt(u16, bytes[2 * b ..][0..2], .little);
    return f;
}

/// Bits to code `counts` with 12-bit frequencies `f`; infinite when a used byte has none.
fn costWith(counts: *const [256]u32, f: *const [256]u16) f64 {
    var bits: f64 = 0;
    for (0..256) |b| {
        if (counts[b] == 0) continue;
        if (f[b] == 0) return std.math.inf(f64);
        bits -= @as(f64, @floatFromInt(counts[b])) * @log2(@as(f64, @floatFromInt(f[b])) / 4096.0);
    }
    return bits;
}

/// Bits to code pair counts with earlier order-1 tables; infinite when a used pair has none.
fn o1Cost(t: []const u8, counts: *const [4][256]u32) f64 {
    var bits: f64 = 0;
    var tp: usize = 1;
    for (0..4) |c| {
        if (t[0] & (@as(u8, 1) << @intCast(c)) == 0) {
            for (counts[c]) |v| if (v != 0) return std.math.inf(f64);
            continue;
        }
        const f = readFreqs(t[tp..][0..512]);
        tp += 512;
        bits += costWith(&counts[c], &f);
    }
    return bits;
}

/// Appends one coded chunk (u8 tag, u32 raw length, u32 coded length, the coded bytes) to
/// `out` and updates the stream's tables in `ts`.
///
/// The rANS coders are sized from histograms, and only the likely winner is coded. Order-1 is
/// chosen when its estimate is 0.5% under order-0's. A fresh table is priced at its bytes over
/// the chunks a table has served in this stream (2 to start, at most 8), and the stream's
/// earlier tables cost nothing. Deflate is sized by a trial on up to 256 KiB, skipped on a
/// generic-stream chunk (`probe`) whose bytes are dense and do not repeat; it is coded in full
/// when its estimate comes within 5% of the best, and the exact sizes decide.
pub fn encodeChunk(ce: *ChunkEncoder, out: *std.ArrayList(u8), chunk: []const u8, ts: *TableState, probe: bool) !void {
    const gpa = ce.gpa;
    std.debug.assert(chunk.len > 0 and chunk.len <= chunk_bytes);
    var est_z: f64 = std.math.inf(f64);
    // When the trial covers the whole chunk, its output is the deflate candidate itself.
    var zfull: []u8 = &.{};
    defer if (zfull.len != 0) gpa.free(zfull);
    // One counting pass: the pair counts, whose sums over contexts are the byte counts.
    var c4: [4][256]u32 = undefined;
    simd.countPairs(chunk, &c4);
    var hist: [256]u32 = undefined;
    for (0..256) |b| hist[b] = c4[0][b] + c4[1][b] + c4[2][b] + c4[3][b];
    const est4_fresh = estimateO1(&c4);
    const dense = estimateO0(&hist, chunk.len) > 7.0 / 8.0 * @as(f64, @floatFromInt(chunk.len));
    if (!probe or !dense or repeatShare(chunk) >= 0.05) {
        const sample = chunk[0..@min(chunk.len, 256 << 10)];
        const z = try ce.deflate(sample, .fast);
        if (sample.len == chunk.len) zfull = try gpa.dupe(u8, z);
        est_z = @as(f64, @floatFromInt(z.len)) / @as(f64, @floatFromInt(sample.len)) * @as(f64, @floatFromInt(chunk.len));
    }
    const share: f64 = if (ts.fresh == 0) 2 else @min(8.0, @as(f64, @floatFromInt(ts.fresh + ts.reused)) / @as(f64, @floatFromInt(ts.fresh)));
    var est0 = estimateO0(&hist, chunk.len) - 512 + 512.0 / share;
    if (ts.has_o0) est0 = @min(est0, costWith(&hist, &readFreqs(&ts.o0)) / 8);
    var est4 = est4_fresh - 4 * 512 + 4 * 512.0 / share;
    if (ts.o1_len != 0) est4 = @min(est4, o1Cost(ts.o1[0..ts.o1_len], &c4) / 8);
    var tag: Tag = .o0;
    var est = est0;
    if (est4 < est0 * 0.995) {
        tag = .o1;
        est = est4;
    }
    // Deflate's exact size beats the rANS estimate by more than 2%: no rANS encode.
    const skip_rans = zfull.len != 0 and est > @as(f64, @floatFromInt(zfull.len)) * 1.02;
    // Every rANS candidate is written in `region`, the spare capacity after the chunk header.
    try out.ensureUnusedCapacity(gpa, 9 + @max(simd.o1Bound(chunk.len), simd.o0Bound(chunk.len)));
    const at = out.items.len;
    const region = out.allocatedSlice()[at + 9 ..];
    var best: []const u8 = undefined;
    var in_region = false;
    var small: []u8 = &.{};
    defer if (small.len != 0) gpa.free(small);
    if (skip_rans) {
        best = zfull;
        tag = .deflate;
    } else if (tag == .o1) {
        const big = chunk.len >= simd.o1_min_len;
        var reused = false;
        if (big and ts.o1_len != 0) {
            const t = ts.o1[0..ts.o1_len];
            if (o1Cost(t, &c4) / 8 <= est4) {
                if (simd.o1EncodeCounted(chunk, t, region, &c4)) |len| {
                    // The tables are the stream's own: keep the body only.
                    @memmove(region[0 .. len - t.len], region[t.len..len]);
                    best = region[0 .. len - t.len];
                    in_region = true;
                    tag = .o1_reused;
                    reused = true;
                } else |e| if (e != error.NotEncodable) return e;
            }
        }
        if (!reused) {
            if (big) {
                best = region[0..try simd.o1EncodeCounted(chunk, null, region, &c4)];
                in_region = true;
            } else {
                small = try simd.O1.encode(gpa, chunk, simd.o1_shift);
                best = small;
            }
        }
    } else {
        if (ts.has_o0 and costWith(&hist, &readFreqs(&ts.o0)) / 8 <= est0) {
            const len = simd.o0EncodeFreqs(chunk, region, &readFreqs(&ts.o0));
            @memmove(region[0 .. len - 512], region[512..len]);
            best = region[0 .. len - 512];
            tag = .o0_reused;
        } else {
            best = region[0..simd.o0EncodeCounted(chunk, region, &hist)];
        }
        in_region = true;
    }
    if (!skip_rans and est_z < est * 1.05) {
        if (zfull.len == 0) zfull = try gpa.dupe(u8, try ce.deflate(chunk, .fast));
        // Fresh tables count at the same share against deflate.
        const table_bytes: usize = switch (tag) {
            .o0 => 512,
            .o1 => try simd.o1TableLen(best),
            else => 0,
        };
        const charged = best.len - table_bytes + @as(usize, @intFromFloat(@as(f64, @floatFromInt(table_bytes)) / share));
        if (zfull.len <= charged) {
            best = zfull;
            in_region = false;
            tag = .deflate;
        }
    }
    switch (tag) {
        .o0_reused, .o1_reused => ts.reused += 1,
        .o0, .o1 => ts.fresh += 1,
        .deflate => {},
    }
    // The stream's tables change only with a chunk that carries new ones.
    if (tag == .o0) {
        @memcpy(&ts.o0, best[0..512]);
        ts.has_o0 = true;
    } else if (tag == .o1) {
        const tl = try simd.o1TableLen(best);
        @memcpy(ts.o1[0..tl], best[0..tl]);
        ts.o1_len = tl;
    }
    if (!in_region) @memcpy(region[0..best.len], best);
    const hdr = out.allocatedSlice()[at..][0..9];
    hdr[0] = @intFromEnum(tag);
    std.mem.writeInt(u32, hdr[1..5], @intCast(chunk.len), .little);
    std.mem.writeInt(u32, hdr[5..9], @intCast(best.len), .little);
    out.items.len = at + 9 + best.len;
}

/// A stream's built decode tables, kept while its chunks reuse the same frequencies.
pub const DecodeCache = struct {
    gpa: Allocator,
    o0: ?*simd.O0Table = null,
    o1: ?*simd.O1Tables = null,

    pub fn deinit(self: *DecodeCache) void {
        if (self.o0) |t| self.gpa.destroy(t);
        if (self.o1) |t| self.gpa.destroy(t);
    }
};

/// Decodes one chunk into `dest` (its raw length, at least one byte), keeping the stream's
/// tables in `ts` and their built form in `cache`.
pub fn decodeChunk(gpa: Allocator, zd: *Lz.SliceDecoder, tag_byte: u8, src: []const u8, dest: []u8, ts: *TableState, cache: *DecodeCache) !void {
    if (dest.len == 0) return error.InvalidChunk;
    const tag = std.enums.fromInt(Tag, tag_byte) orelse return error.InvalidChunk;
    switch (tag) {
        .deflate => if (try zd.decode(src, dest) != dest.len) return error.InvalidChunk,
        .o0 => {
            if (src.len < 512) return error.InvalidChunk;
            if (cache.o0 == null) cache.o0 = try cache.gpa.create(simd.O0Table);
            // A failed build leaves no usable table behind.
            ts.has_o0 = false;
            try simd.o0BuildTable(src[0..512], cache.o0.?);
            @memcpy(&ts.o0, src[0..512]);
            ts.has_o0 = true;
            try simd.o0DecodeBody(cache.o0.?, src[512..], dest);
        },
        .o0_reused => {
            if (!ts.has_o0) return error.InvalidChunk;
            try simd.o0DecodeBody(cache.o0.?, src, dest);
        },
        .o1 => {
            const tl = try simd.o1TableLen(src);
            if (cache.o1 == null) cache.o1 = try cache.gpa.create(simd.O1Tables);
            ts.o1_len = 0;
            try simd.o1BuildTables(src[0..tl], cache.o1.?);
            @memcpy(ts.o1[0..tl], src[0..tl]);
            ts.o1_len = tl;
            try decodeO1(gpa, cache.o1.?, src[0..tl], src[tl..], dest);
        },
        .o1_reused => {
            if (ts.o1_len == 0) return error.InvalidChunk;
            try decodeO1(gpa, cache.o1.?, ts.o1[0..ts.o1_len], src, dest);
        },
    }
}

fn decodeO1(gpa: Allocator, tables: *const simd.O1Tables, table_bytes: []const u8, body: []const u8, dest: []u8) !void {
    if (dest.len >= simd.o1_min_len) return simd.o1DecodeBody(tables, body, dest);
    // Short chunks take the scalar coder, which reads tables and body as one.
    const joined = try gpa.alloc(u8, table_bytes.len + body.len);
    defer gpa.free(joined);
    @memcpy(joined[0..table_bytes.len], table_bytes);
    @memcpy(joined[table_bytes.len..], body);
    return simd.O1.decode(gpa, joined, dest, simd.o1_shift);
}

// --- Tests ---

/// The canonical decoding of `text` as an owned slice, or null.
fn canonicalBase64(gpa: Allocator, text: []const u8) !?[]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);
    if (try canonicalBase64Append(gpa, &list, text) == null) {
        list.deinit(gpa);
        return null;
    }
    return try list.toOwnedSlice(gpa);
}

test "[property] - [exact reference window]: both sides resolve every reference to the same bytes" {
    const gpa = std.testing.allocator;
    var enc: RefWindow = .{ .gpa = gpa, .cap = 4096, .index = true };
    defer enc.deinit();
    var dec: RefWindow = .{ .gpa = gpa, .cap = 4096, .index = false };
    defer dec.deinit();
    var prng = std.Random.DefaultPrng.init(59);
    const r = prng.random();
    var pool: [12][300]u8 = undefined;
    for (&pool) |*p| r.bytes(p);
    for (0..5000) |_| {
        const k = r.uintLessThan(usize, pool.len);
        const bytes = pool[k][0 .. 1 + r.uintLessThan(usize, 300)];
        if (enc.find(bytes)) |d| {
            try std.testing.expectEqualSlices(u8, bytes, dec.get(d).?);
        } else {
            try enc.add(bytes);
            try dec.add(bytes);
        }
        try std.testing.expect(enc.total <= 4096);
    }
}

test "[unit] - [exact array classes]: each shape goes to its stream" {
    var f64s: [4]u64 = .{ @bitCast(@as(f64, 100.5)), @bitCast(@as(f64, 200.25)), @bitCast(@as(f64, 300.0)), @bitCast(@as(f64, 400.125)) };
    try std.testing.expectEqual(Kind.d64, classify(std.mem.sliceAsBytes(&f64s), .unknown));
    std.mem.swap(u64, &f64s[0], &f64s[3]);
    try std.testing.expectEqual(Kind.p64, classify(std.mem.sliceAsBytes(&f64s), .w64));
    var f32s: [4]u32 = .{ @bitCast(@as(f32, 5000.0)), @bitCast(@as(f32, 12.0)), @bitCast(@as(f32, 900000.0)), @bitCast(@as(f32, 3.0)) };
    try std.testing.expectEqual(Kind.p32, classify(std.mem.sliceAsBytes(&f32s), .w32));
    try std.testing.expectEqual(Kind.generic, classify(&.{ 0x78, 0x9c, 1, 2, 3 }, .unknown));
    try std.testing.expectEqual(Kind.generic, classify(std.mem.sliceAsBytes(&f64s), .compressed));
}

test "[property] - [exact decimal arrays]: short decimals come back bit for bit, and -0.0 is refused" {
    const gpa = std.testing.allocator;
    const vals = [_]f64{ 121.47556, 122.25912, 128.57326, 1500.00001, 99.99999, -3.5, 0.00001 };
    var bytes: [vals.len * 8]u8 = undefined;
    for (vals, 0..) |v, i| std.mem.writeInt(u64, bytes[i * 8 ..][0..8], @bitCast(v), .little);
    const d = decimalScale(&bytes) orelse return error.NotDecimal;
    try std.testing.expectEqual(@as(u4, 5), d);
    var deltas: std.ArrayList(u32) = .empty;
    defer deltas.deinit(gpa);
    try std.testing.expect(try decimalDeltas(gpa, &bytes, d, &deltas));
    var m: i64 = 0;
    for (deltas.items, 0..) |z, i| try std.testing.expectEqual(std.mem.readInt(u64, bytes[i * 8 ..][0..8], .little), decimalValue(&m, z, pow10f[d]));
    var neg_zero: [16]u8 = undefined;
    std.mem.writeInt(u64, neg_zero[0..8], @bitCast(@as(f64, -0.0)), .little);
    std.mem.writeInt(u64, neg_zero[8..16], @bitCast(@as(f64, 1.0)), .little);
    try std.testing.expectEqual(@as(?u4, null), decimalScale(&neg_zero));
}

test "[property] - [exact Base64]: canonical decoding accepts exactly the texts that re-encode to themselves" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(60);
    const r = prng.random();
    var raw: [300]u8 = undefined;
    var text: [400]u8 = undefined;
    for (0..4000) |_| {
        const n = 1 + r.uintLessThan(usize, raw.len);
        r.bytes(raw[0..n]);
        const t = text[0..std.base64.standard.Encoder.encode(&text, raw[0..n]).len];
        // Sometimes break it: a character outside the alphabet, or nonzero padding bits.
        switch (r.uintLessThan(u8, 4)) {
            0 => t[r.uintLessThan(usize, t.len)] = "-_ \n*"[r.uintLessThan(usize, 5)],
            1 => if (t[t.len - 1] == '=') {
                t[t.len - 2 - @intFromBool(t[t.len - 2] == '=')] = 'B';
            },
            else => {},
        }
        const got = try canonicalBase64(gpa, t);
        defer if (got) |g| gpa.free(g);
        var want_ok = false;
        var back: [300]u8 = undefined;
        if (std.base64.standard.Decoder.calcSizeForSlice(t)) |m| {
            if (std.base64.standard.Decoder.decode(back[0..m], t)) |_| {
                var again: [400]u8 = undefined;
                want_ok = std.mem.eql(u8, std.base64.standard.Encoder.encode(&again, back[0..m]), t);
                if (want_ok) try std.testing.expectEqualSlices(u8, back[0..m], got.?);
            } else |_| {}
        } else |_| {}
        try std.testing.expectEqual(want_ok, got != null);
    }
}

test "[property] - [exact Base64]: the encoder matches the standard encoder at every length" {
    var prng = std.Random.DefaultPrng.init(51);
    var src: [1200]u8 = undefined;
    prng.random().bytes(&src);
    var a: [1600]u8 = undefined;
    var b: [1600]u8 = undefined;
    for (0..src.len) |n| {
        if (n > 300 and n % 7 != 0) continue;
        const want = std.base64.standard.Encoder.encode(&a, src[0..n]);
        base64Encode(b[0..encodedLen(n)], src[0..n]);
        try std.testing.expectEqualStrings(want, b[0..encodedLen(n)]);
    }
}

/// Chunks of several shapes and lengths, in an order that makes the coder reuse tables.
fn testChunks(gpa: Allocator, r: std.Random) ![]const []u8 {
    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |c| gpa.free(c);
        list.deinit(gpa);
    }
    for ([_]usize{ 1, 5, 191, 192, 4000, 60000, 131072, 70000, 524288, 100, 200000 }, 0..) |n, k| {
        const c = try gpa.alloc(u8, n);
        try list.append(gpa, c);
        var prev: u8 = 0;
        for (c, 0..) |*b, i| {
            b.* = switch (k % 4) {
                // Text-like repeats (deflate), skewed bytes (order-0), bytes whose range the
                // previous byte's range predicts (order-1), noise.
                0 => "<spectrum index=\"12\">"[i % 21],
                1 => if (r.int(u8) < 230) @truncate(i % 3) else r.int(u8),
                2 => if (prev < 64) 192 + r.uintLessThan(u8, 64) else r.uintLessThan(u8, 64),
                else => r.int(u8),
            };
            prev = b.*;
        }
    }
    return list.toOwnedSlice(gpa);
}

test "[property] - [exact chunk coder]: a sequence of chunks round trips through every tag" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(62);
    const chunks = try testChunks(gpa, prng.random());
    defer {
        for (chunks) |c| gpa.free(c);
        gpa.free(chunks);
    }
    var ce = try ChunkEncoder.init(gpa);
    defer ce.deinit();
    var coded: std.ArrayList(u8) = .empty;
    defer coded.deinit(gpa);
    var enc_ts: TableState = .{};
    // Each chunk twice, so the second can reuse the first's tables.
    for (chunks) |c| {
        try encodeChunk(&ce, &coded, c, &enc_ts, true);
        try encodeChunk(&ce, &coded, c, &enc_ts, false);
    }
    var seen: [8]bool = @splat(false);
    const zd = try gpa.create(Lz.SliceDecoder);
    defer gpa.destroy(zd);
    zd.* = .{};
    var dec_ts: TableState = .{};
    var cache: DecodeCache = .{ .gpa = gpa };
    defer cache.deinit();
    var pos: usize = 0;
    for (0..2 * chunks.len) |k| {
        const c = chunks[k / 2];
        const tag = coded.items[pos];
        const raw_len = std.mem.readInt(u32, coded.items[pos + 1 ..][0..4], .little);
        const len = std.mem.readInt(u32, coded.items[pos + 5 ..][0..4], .little);
        try std.testing.expectEqual(c.len, raw_len);
        seen[tag] = true;
        const out = try gpa.alloc(u8, raw_len);
        defer gpa.free(out);
        try decodeChunk(gpa, zd, tag, coded.items[pos + 9 ..][0..len], out, &dec_ts, &cache);
        try std.testing.expectEqualSlices(u8, c, out);
        pos += 9 + len;
    }
    try std.testing.expectEqual(coded.items.len, pos);
    for ([_]Tag{ .deflate, .o0, .o1, .o0_reused, .o1_reused }) |t| try std.testing.expect(seen[@intFromEnum(t)]);
}

test "[fuzz] - [exact chunk coder]: damaged chunks decode to errors or bytes, never out of bounds" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(63);
    const r = prng.random();
    var ce = try ChunkEncoder.init(gpa);
    defer ce.deinit();
    const zd = try gpa.create(Lz.SliceDecoder);
    defer gpa.destroy(zd);
    zd.* = .{};
    var cache: DecodeCache = .{ .gpa = gpa };
    defer cache.deinit();
    var raw: [3000]u8 = undefined;
    for (0..400) |k| {
        const n = 1 + r.uintLessThan(usize, raw.len);
        for (raw[0..n], 0..) |*b, i| b.* = if (k % 2 == 0) @truncate(i % 5 + (if (r.int(u8) < 20) r.int(u8) else 0)) else r.int(u8);
        var coded: std.ArrayList(u8) = .empty;
        defer coded.deinit(gpa);
        var enc_ts: TableState = .{};
        try encodeChunk(&ce, &coded, raw[0..n], &enc_ts, k % 3 == 0);
        const body = coded.items[9..];
        for (0..1 + r.uintLessThan(usize, 3)) |_| body[r.uintLessThan(usize, body.len)] = r.int(u8);
        var out: [3000]u8 = undefined;
        var dec_ts: TableState = .{};
        decodeChunk(gpa, zd, coded.items[0], body, out[0..n], &dec_ts, &cache) catch {};
        // Reusing whatever the damaged chunk left must not reach past the tables either.
        decodeChunk(gpa, zd, @intFromEnum(Tag.o1_reused), body, out[0..n], &dec_ts, &cache) catch {};
        decodeChunk(gpa, zd, @intFromEnum(Tag.o0_reused), body, out[0..n], &dec_ts, &cache) catch {};
    }
}
