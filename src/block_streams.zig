//! Byte streams of a block.
//!
//! A stream is cut into chunks of 128 KiB, and each chunk is stored as whatever takes least: one
//! repeated byte, a plain copy, raw deflate, or order-0 rANS. The rANS coder is the exact mode's
//! (`rans_simd.zig`); a block writes its frequency tables in a shorter form and leaves out its
//! padding. A stream's later chunks may reuse the table of an earlier one. Nothing is kept
//! from one stream to the next.
//!
//! The reader knows the length of every stream, so no stored length sizes an allocation beyond
//! the block's own bytes.

const std = @import("std");
const zipir = @import("zipir");
const rans = @import("rans");
const fill = @import("block_common.zig").fill;

const Allocator = std.mem.Allocator;
const List = std.ArrayList(u8);
const deflate = zipir.deflate;

const chunk_bytes = 128 << 10;

/// How a chunk is stored. The last three have a u32 length after the tag.
const Tag = enum(u8) {
    /// The bytes themselves.
    stored = 0,
    /// One byte, repeated.
    fill = 1,
    deflate = 2,
    /// rANS with its frequency table.
    rans = 3,
    /// rANS with the stream's latest table.
    rans_reused = 4,
};

const table_len = 512;
/// Bytes of a rANS chunk that are neither table nor words: the lanes' states.
const states_len = 4 * rans.o0_lanes;

// --- Planes ---

const lanes = 16;

/// Writes byte `k` of each value to `plane`.
fn split(comptime T: type, values: []const T, k: usize, plane: []u8) void {
    const shift: std.math.Log2Int(T) = @intCast(8 * k);
    var i: usize = 0;
    while (i + lanes <= values.len) : (i += lanes) {
        const v: @Vector(lanes, T) = values[i..][0..lanes].*;
        plane[i..][0..lanes].* = @as(@Vector(lanes, u8), @truncate(v >> @splat(shift)));
    }
    for (values[i..], plane[i..]) |v, *byte| byte.* = @truncate(v >> shift);
}

/// Puts `plane` in as byte `k` of each value, on top of the planes before unless it is the first.
fn join(comptime T: type, comptime first: bool, plane: []const u8, k: usize, values: []T) void {
    const shift: std.math.Log2Int(T) = @intCast(8 * k);
    var i: usize = 0;
    while (i + lanes <= values.len) : (i += lanes) {
        const bytes: @Vector(lanes, u8) = plane[i..][0..lanes].*;
        const wide = @as(@Vector(lanes, T), bytes) << @splat(shift);
        values[i..][0..lanes].* = if (first) wide else @as(@Vector(lanes, T), values[i..][0..lanes].*) | wide;
    }
    for (values[i..], plane[i..]) |*v, byte| v.* = @as(T, byte) << shift | if (first) 0 else v.*;
}

// --- Frequency tables ---

/// Writes a frequency table: a bitmap of the bytes that occur, then each frequency minus one in
/// one or two bytes.
fn writeTable(gpa: Allocator, out: *List, table: *const [table_len]u8) !void {
    try out.ensureUnusedCapacity(gpa, 32 + 2 * 256);
    const bitmap = out.addManyAsArrayAssumeCapacity(32);
    bitmap.* = @splat(0);
    for (0..256) |byte| {
        const frequency = std.mem.readInt(u16, table[2 * byte ..][0..2], .little);
        if (frequency == 0) continue;
        bitmap[byte / 8] |= @as(u8, 1) << @intCast(byte % 8);
        const v = frequency - 1;
        if (v < 128) {
            out.appendAssumeCapacity(@intCast(v));
        } else {
            out.appendAssumeCapacity(@as(u8, @truncate(v)) | 0x80);
            out.appendAssumeCapacity(@intCast(v >> 7));
        }
    }
}

/// Reads a table into the form the rANS decoder builds from, which checks its sum.
fn readTable(reader: *Reader, table: *[table_len]u8) !void {
    const bitmap = try reader.take(32);
    for (0..256) |byte| {
        var frequency: u16 = 0;
        if (bitmap[byte / 8] & (@as(u8, 1) << @intCast(byte % 8)) != 0) {
            const low = try reader.int(u8);
            frequency = low & 0x7f;
            if (low >= 0x80) {
                const high = try reader.int(u8);
                if (high == 0 or high >= 32) return error.InvalidChunk;
                frequency |= @as(u16, high) << 7;
            }
            frequency += 1;
        }
        std.mem.writeInt(u16, table[2 * byte ..][0..2], frequency, .little);
    }
}

// --- Size estimates ---

/// Sizes are estimated in 1/4096 bit with integers, so every target makes the same choices.
const unit_bits = 12;

/// The base-2 logarithm of `v`, which is not zero, in 1/4096.
fn log2(v: u32) u64 {
    const mantissas = comptime blk: {
        @setEvalBranchQuota(10_000);
        var table: [256]u16 = undefined;
        for (&table, 0..) |*m, i| m.* = @intFromFloat(@round(4096.0 * @log2(1.0 + @as(f64, @floatFromInt(i)) / 256.0)));
        break :blk table;
    };
    const zeros = @clz(v);
    return (@as(u64, 31 - zeros) << unit_bits) + mantissas[(v << @intCast(zeros) >> 23) & 0xff];
}

/// Bytes of an ideal code of these counts.
pub fn entropy(counts: *const [256]u32) u64 {
    var total: u32 = 0;
    var sum: u64 = 0;
    for (counts) |c| {
        total += c;
        // Nothing for a byte that does not occur, without a branch that is hard to predict.
        sum += c * log2(@max(1, c));
    }
    if (total == 0) return 0;
    return (total * log2(total) -| sum) >> (unit_bits + 3);
}

/// Bytes of the table these counts will get.
fn tableSize(counts: *const [256]u32, total: usize) u64 {
    var len: u64 = 32;
    // Counts up to this share get a frequency of one byte, about 128 in 4096.
    const short = total / 32;
    for (counts) |c| {
        if (c != 0) len += if (c <= short) 1 else 2;
    }
    return len;
}

/// What each byte costs with a table the stream has carried, in 1/4096 bit.
const Costs = [256]u32;
/// The cost of a byte the table lacks.
const unknown = std.math.maxInt(u32);

fn costsOf(table: *const [table_len]u8) Costs {
    var costs: Costs = undefined;
    for (&costs, 0..) |*cost, byte| {
        const frequency = std.mem.readInt(u16, table[2 * byte ..][0..2], .little);
        cost.* = if (frequency == 0) unknown else @intCast((12 << unit_bits) - log2(frequency));
    }
    return costs;
}

/// Bytes to code `counts` with an earlier table, or null when it lacks a byte that occurs.
fn sizeWith(counts: *const [256]u32, costs: *const Costs) ?u64 {
    var bits: u64 = 0;
    for (counts, costs) |c, cost| {
        if (c == 0) continue;
        if (cost == unknown) return null;
        bits += @as(u64, c) * cost;
    }
    return bits >> (unit_bits + 3);
}

fn countBytes(bytes: []const u8) [256]u32 {
    // Four tables in turn, so equal bytes in a row do not wait for each other.
    var turns: [4][256]u32 = undefined;
    for (&turns) |*turn| fill(u32, turn, 0);
    var i: usize = 0;
    while (i + 8 <= bytes.len) : (i += 8) {
        const word = std.mem.readInt(u64, bytes[i..][0..8], .little);
        inline for (0..8) |k| turns[k % 4][@as(u8, @truncate(word >> 8 * k))] += 1;
    }
    for (bytes[i..]) |byte| turns[0][byte] += 1;
    var counts: [256]u32 = undefined;
    for (&counts, turns[0], turns[1], turns[2], turns[3]) |*c, a, b, d, e| c.* = a + b + d + e;
    return counts;
}

/// Whether four samples of a long chunk look like evenly spread noise, which no coder shortens.
fn isNoise(chunk: []const u8) bool {
    const part = 1 << 10;
    if (chunk.len < 16 * part) return false;
    var sample: [4 * part]u8 = undefined;
    for (0..4) |k| @memcpy(sample[k * part ..][0..part], chunk[k * (chunk.len - part) / 3 ..][0..part]);
    // So few samples of perfect noise measure 7.955 bits a byte, give or take 0.004.
    return entropy(&countBytes(&sample)) * 8000 >= sample.len * 7930;
}

/// Whether at least a twentieth of a sample repeats earlier 4-byte sequences of the sample.
fn hasRepeats(chunk: []const u8) bool {
    if (chunk.len < 64) return true;
    const n = @min(chunk.len, 4 << 10);
    const bytes = chunk[(chunk.len - n) / 2 ..][0..n];
    var last: [1024]u16 = undefined;
    fill(u16, &last, 0);
    var covered: usize = 0;
    for (0..n - 3) |i| {
        const v = std.mem.readInt(u32, bytes[i..][0..4], .little);
        const slot = &last[(v *% 0x9E3779B1) >> 22];
        const previous = slot.*;
        slot.* = @intCast(i);
        covered += @intFromBool(previous < i and std.mem.readInt(u32, bytes[previous..][0..4], .little) == v);
    }
    return covered * 20 >= n;
}

// --- Encoding ---

pub const Encoder = struct {
    gpa: Allocator,
    compressor: *deflate.Compressor,
    deflated: std.Io.Writer.Allocating,
    /// Room for the largest rANS chunk.
    region: []u8,
    /// One chunk of a plane.
    plane: []u8,

    /// The latest table of the current stream, with which later chunks may be coded.
    has_table: bool = false,
    table: [table_len]u8 = undefined,
    costs: Costs = undefined,

    pub fn init(gpa: Allocator) !Encoder {
        const compressor = try gpa.create(deflate.Compressor);
        errdefer gpa.destroy(compressor);
        const region = try gpa.alloc(u8, rans.o0Bound(chunk_bytes));
        errdefer gpa.free(region);
        const plane = try gpa.alloc(u8, chunk_bytes);
        return .{ .gpa = gpa, .compressor = compressor, .deflated = .init(gpa), .region = region, .plane = plane };
    }

    pub fn deinit(self: *Encoder) void {
        self.gpa.destroy(self.compressor);
        self.deflated.deinit();
        self.gpa.free(self.region);
        self.gpa.free(self.plane);
    }

    /// Appends `bytes` to `out` as one stream.
    pub fn write(self: *Encoder, out: *List, bytes: []const u8) !void {
        self.has_table = false;
        var rest = bytes;
        while (rest.len != 0) {
            const chunk = rest[0..@min(rest.len, chunk_bytes)];
            rest = rest[chunk.len..];
            try self.writeChunk(out, chunk, rest.len != 0);
        }
    }

    /// Appends the byte planes of `values` to `out`, lowest first, each as one stream.
    pub fn writePlanes(self: *Encoder, comptime T: type, out: *List, values: []const T) !void {
        var bits: T = 0;
        var i: usize = 0;
        var wide: @Vector(lanes, T) = @splat(0);
        while (i + lanes <= values.len) : (i += lanes) wide |= values[i..][0..lanes].*;
        for (values[i..]) |v| bits |= v;
        bits |= @reduce(.Or, wide);

        for (0..@sizeOf(T)) |k| {
            const empty = bits >> @intCast(8 * k) == 0;
            self.has_table = false;
            var rest = values;
            while (rest.len != 0) {
                const part = rest[0..@min(rest.len, chunk_bytes)];
                rest = rest[part.len..];
                if (empty) {
                    try out.appendSlice(self.gpa, &.{ @intFromEnum(Tag.fill), 0 });
                    continue;
                }
                const plane = self.plane[0..part.len];
                split(T, part, k, plane);
                try self.writeChunk(out, plane, rest.len != 0);
            }
        }
    }

    /// Appends one chunk. `more` says that the stream goes on after it.
    fn writeChunk(self: *Encoder, out: *List, chunk: []const u8, more: bool) !void {
        const gpa = self.gpa;
        if (!isNoise(chunk) or hasRepeats(chunk)) {
            const counts = countBytes(chunk);
            if (counts[chunk[0]] == chunk.len) return out.appendSlice(gpa, &.{ @intFromEnum(Tag.fill), chunk[0] });

            var size = entropy(&counts) + tableSize(&counts, chunk.len);
            var reuse = false;
            if (self.has_table) if (sizeWith(&counts, &self.costs)) |reused| {
                reuse = reused < size;
                size = @min(size, reused);
            };
            size += states_len;

            // Deflate finds repeats, which the counts cannot show. It cannot beat rANS on bytes
            // that take few bits each, and a sample tells noise from repeats.
            if (size * 5 >= chunk.len * 2 and hasRepeats(chunk)) {
                const start = out.items.len;
                try self.deflateChunk(out, chunk);
                if (out.items.len - start < @min(size, chunk.len)) return;
                out.shrinkRetainingCapacity(start);
            }

            // An estimate may miss a little, so a chunk that would shrink by less is stored.
            if (size + chunk.len / 256 < chunk.len) {
                const start = out.items.len;
                try self.ransChunk(out, chunk, &counts, reuse, more);
                if (out.items.len - start < chunk.len) return;
                out.shrinkRetainingCapacity(start);
                self.has_table = false;
            }
        }
        try out.append(gpa, @intFromEnum(Tag.stored));
        try out.appendSlice(gpa, chunk);
    }

    fn deflateChunk(self: *Encoder, out: *List, chunk: []const u8) !void {
        self.deflated.clearRetainingCapacity();
        // The output is memory, so a write fails only when an allocation does.
        self.compress(chunk) catch return error.OutOfMemory;
        const start = try self.begin(out, .deflate);
        try out.appendSlice(self.gpa, self.deflated.written());
        end(out, start);
    }

    fn compress(self: *Encoder, chunk: []const u8) !void {
        try self.compressor.init(&self.deflated.writer, .{ .preset = .fast });
        try self.compressor.writer.writeAll(chunk);
        _ = try self.compressor.finish();
    }

    fn ransChunk(self: *Encoder, out: *List, chunk: []const u8, counts: *const [256]u32, reuse: bool, more: bool) !void {
        const table = self.region[0..table_len];
        var len: usize = undefined;
        if (reuse) {
            var freqs: [256]u16 = undefined;
            for (&freqs, 0..) |*f, byte| f.* = std.mem.readInt(u16, self.table[2 * byte ..][0..2], .little);
            len = rans.o0EncodeFreqs(chunk, self.region, &freqs);
        } else {
            len = rans.o0EncodeCounted(chunk, self.region, counts);
            if (more) {
                self.table = table.*;
                self.costs = costsOf(table);
                self.has_table = true;
            }
        }
        const start = try self.begin(out, if (reuse) .rans_reused else .rans);
        if (!reuse) try writeTable(self.gpa, out, table);
        try out.appendSlice(self.gpa, self.region[table_len .. len - rans.o0_pad]);
        end(out, start);
    }

    /// Starts a chunk whose length `end` fills in.
    fn begin(self: *Encoder, out: *List, tag: Tag) !usize {
        try out.appendSlice(self.gpa, &.{ @intFromEnum(tag), 0, 0, 0, 0 });
        return out.items.len;
    }

    fn end(out: *List, start: usize) void {
        std.mem.writeInt(u32, out.items[start - 4 ..][0..4], @intCast(out.items.len - start), .little);
    }
};

// --- Decoding ---

/// A block's payload, read front to back.
pub const Reader = struct {
    bytes: []const u8,
    at: usize = 0,

    pub fn take(self: *Reader, n: usize) ![]const u8 {
        if (self.bytes.len - self.at < n) return error.UnexpectedEndOfStream;
        defer self.at += n;
        return self.bytes[self.at..][0..n];
    }

    pub fn int(self: *Reader, comptime T: type) !T {
        return std.mem.readInt(T, (try self.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }
};

pub const Decoder = struct {
    gpa: Allocator,
    inflater: deflate.SliceDecoder = .{},
    table: *rans.O0Table,
    /// Whether the current stream has built the table.
    has_table: bool = false,
    /// One chunk of a plane.
    plane: []u8,
    /// The words at the end of a payload, with room after them.
    tail: List = .empty,

    pub fn init(gpa: Allocator) !Decoder {
        const table = try gpa.create(rans.O0Table);
        errdefer gpa.destroy(table);
        return .{ .gpa = gpa, .table = table, .plane = try gpa.alloc(u8, chunk_bytes) };
    }

    pub fn deinit(self: *Decoder) void {
        self.gpa.destroy(self.table);
        self.gpa.free(self.plane);
        self.tail.deinit(self.gpa);
    }

    /// Reads the stream of `dest.len` bytes at `reader`.
    pub fn read(self: *Decoder, reader: *Reader, dest: []u8) !void {
        self.has_table = false;
        var rest = dest;
        while (rest.len != 0) {
            const chunk = rest[0..@min(rest.len, chunk_bytes)];
            rest = rest[chunk.len..];
            const bytes = try self.readChunk(reader, chunk);
            if (bytes.ptr != chunk.ptr) @memcpy(chunk, bytes);
        }
    }

    /// Reads the byte planes of `values.len` values of type `T` into `values`.
    pub fn readPlanes(self: *Decoder, comptime T: type, reader: *Reader, values: []T) !void {
        var empty = true;
        for (0..@sizeOf(T)) |k| {
            if (skipZeros(reader, values.len)) continue;
            self.has_table = false;
            var rest = values;
            while (rest.len != 0) {
                const part = rest[0..@min(rest.len, chunk_bytes)];
                rest = rest[part.len..];
                const plane = try self.readChunk(reader, self.plane[0..part.len]);
                if (empty) join(T, true, plane, k, part) else join(T, false, plane, k, part);
            }
            empty = false;
        }
        if (empty) fill(T, values, 0);
    }

    /// Moves past the next stream, of `n` bytes, if it is all zeros.
    fn skipZeros(reader: *Reader, n: usize) bool {
        const len = 2 * (std.math.divCeil(usize, n, chunk_bytes) catch unreachable);
        if (reader.bytes.len - reader.at < len) return false;
        const bytes = reader.bytes[reader.at..][0..len];
        for (0..len / 2) |i| if (bytes[2 * i] != @intFromEnum(Tag.fill) or bytes[2 * i + 1] != 0) return false;
        reader.at += len;
        return true;
    }

    /// Returns the next chunk, of `room.len` bytes: in `room`, or where the payload holds it.
    fn readChunk(self: *Decoder, reader: *Reader, room: []u8) ![]const u8 {
        const tag = std.enums.fromInt(Tag, try reader.int(u8)) orelse return error.InvalidChunk;
        switch (tag) {
            .stored => return reader.take(room.len),
            .fill => {
                fill(u8, room, try reader.int(u8));
                return room;
            },
            .deflate => {
                const body = try reader.take(try reader.int(u32));
                if (try self.inflater.decode(body, room) != room.len) return error.InvalidChunk;
            },
            .rans, .rans_reused => {
                const len = try reader.int(u32);
                // From the chunk to the end of the payload, for the words loaded together.
                const ahead = reader.bytes[reader.at..];
                var body: Reader = .{ .bytes = try reader.take(len) };
                if (tag == .rans) {
                    var table: [table_len]u8 = undefined;
                    try readTable(&body, &table);
                    self.has_table = false;
                    try rans.o0BuildTable(&table, self.table);
                    self.has_table = true;
                } else if (!self.has_table) return error.InvalidChunk;
                const words = len - body.at;
                try rans.o0DecodeWords(self.table, try self.withRoom(ahead[body.at..], words), words, room);
            },
        }
        return room;
    }

    /// `ahead`, whose first `len` bytes are a chunk's states and words, or a copy of them when
    /// fewer bytes follow than the decoder may load.
    fn withRoom(self: *Decoder, ahead: []const u8, len: usize) ![]const u8 {
        if (ahead.len >= len + rans.o0_pad) return ahead;
        try self.tail.resize(self.gpa, len + rans.o0_pad);
        @memcpy(self.tail.items[0..len], ahead[0..len]);
        @memset(self.tail.items[len..], 0);
        return self.tail.items;
    }
};

// --- Tests ---

/// Bytes of one kind: 0 constant, 1 noise, 2 skewed, 3 a long period, 4 noise after a constant.
fn fillShape(r: std.Random, bytes: []u8, shape: usize) void {
    for (bytes, 0..) |*b, i| b.* = switch (shape) {
        0 => 7,
        1 => r.int(u8),
        2 => @min(r.int(u8), r.int(u8), r.int(u8)) / 4,
        3 => @truncate((i % 1000) *% 0x9E37 >> 5),
        else => if (i < bytes.len / 2) 7 else r.int(u8),
    };
}

test "[property] - [block stream]: reads back every kind of chunk at every length" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(61);
    const r = prng.random();
    var encoder: Encoder = try .init(gpa);
    defer encoder.deinit();
    var decoder: Decoder = try .init(gpa);
    defer decoder.deinit();
    var out: List = .empty;
    defer out.deinit(gpa);
    const source = try gpa.alloc(u8, 2 * chunk_bytes + 5000);
    defer gpa.free(source);
    const back = try gpa.alloc(u8, source.len);
    defer gpa.free(back);

    var first_tags = std.EnumSet(Tag).initEmpty();
    for (0..5) |shape| {
        fillShape(r, source, shape);
        for ([_]usize{ 0, 1, 2, 63, 64, 500, 16384, 20000, chunk_bytes - 1, chunk_bytes, chunk_bytes + 1, source.len }) |n| {
            out.clearRetainingCapacity();
            try encoder.write(&out, source[0..n]);
            if (n != 0) first_tags.insert(@enumFromInt(out.items[0]));
            // No chunk takes more than its bytes and a tag.
            try std.testing.expect(out.items.len <= n + (std.math.divCeil(usize, n, chunk_bytes) catch unreachable));
            var reader: Reader = .{ .bytes = out.items };
            try decoder.read(&reader, back[0..n]);
            try std.testing.expectEqual(out.items.len, reader.at);
            try std.testing.expectEqualSlices(u8, source[0..n], back[0..n]);
        }
    }
    try std.testing.expect(first_tags.contains(.stored) and first_tags.contains(.fill));
    try std.testing.expect(first_tags.contains(.deflate) and first_tags.contains(.rans));

    // A later chunk of the same kind of bytes reuses the first one's table.
    fillShape(r, source, 2);
    out.clearRetainingCapacity();
    try encoder.write(&out, source);
    const second = 5 + std.mem.readInt(u32, out.items[1..5], .little);
    try std.testing.expectEqual(@intFromEnum(Tag.rans_reused), out.items[second]);
}

test "[property] - [block planes]: read back integers of every width" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(62);
    const r = prng.random();
    var encoder: Encoder = try .init(gpa);
    defer encoder.deinit();
    var decoder: Decoder = try .init(gpa);
    defer decoder.deinit();
    var out: List = .empty;
    defer out.deinit(gpa);
    inline for (.{ u32, u64 }) |T| {
        const values = try gpa.alloc(T, chunk_bytes + 77);
        defer gpa.free(values);
        const back = try gpa.alloc(T, values.len);
        defer gpa.free(back);
        for ([_]usize{ 0, 1, 15, 16, 17, 1000, values.len }) |n| {
            for (0..@bitSizeOf(T) / 8 + 1) |bytes| {
                const mask: T = if (bytes == 0) 0 else @as(T, std.math.maxInt(T)) >> @intCast(@bitSizeOf(T) - 8 * bytes);
                // The second plane stays empty, between others that are not.
                for (values[0..n]) |*v| v.* = r.int(T) & mask & ~@as(T, 0xff00);
                out.clearRetainingCapacity();
                try encoder.writePlanes(T, &out, values[0..n]);
                var reader: Reader = .{ .bytes = out.items };
                @memset(back, std.math.maxInt(T));
                try decoder.readPlanes(T, &reader, back[0..n]);
                try std.testing.expectEqual(out.items.len, reader.at);
                try std.testing.expectEqualSlices(T, values[0..n], back[0..n]);
            }
        }
    }
}

test "[failure] - [block stream]: refuses malformed chunks" {
    const gpa = std.testing.allocator;
    var decoder: Decoder = try .init(gpa);
    defer decoder.deinit();
    // The bitmap of a table with the byte 0 alone, then of one with 0 and 1.
    const one = [_]u8{1} ++ [_]u8{0} ** 31;
    const two = [_]u8{3} ++ [_]u8{0} ** 31;
    // The states of 32 lanes that have no more to give.
    const states = [_]u8{ 0, 0, 1, 0 } ** 32;
    const Case = struct { anyerror, []const u8 };
    const cases = [_]Case{
        .{ error.UnexpectedEndOfStream, &.{} },
        .{ error.InvalidChunk, &.{5} },
        .{ error.UnexpectedEndOfStream, &.{ 0, 1, 2 } },
        .{ error.UnexpectedEndOfStream, &.{1} },
        .{ error.UnexpectedEndOfStream, &.{ 2, 9, 0, 0, 0, 1 } },
        // An empty deflate stream for ten bytes.
        .{ error.InvalidChunk, &.{ 2, 5, 0, 0, 0, 1, 0, 0, 0xff, 0xff } },
        // rANS: a cut bitmap, a table of nothing, one whose sum is short, a second byte for a
        // frequency that needs none, and one past the largest.
        .{ error.UnexpectedEndOfStream, &.{ 3, 2, 0, 0, 0, 1, 0 } },
        .{ error.BadTable, &([_]u8{ 3, 32, 0, 0, 0 } ++ [_]u8{0} ** 32) },
        .{ error.BadTable, &([_]u8{ 3, 33, 0, 0, 0 } ++ one ++ [_]u8{100}) },
        .{ error.InvalidChunk, &([_]u8{ 3, 34, 0, 0, 0 } ++ one ++ [_]u8{ 0x80, 0 }) },
        .{ error.InvalidChunk, &([_]u8{ 3, 34, 0, 0, 0 } ++ one ++ [_]u8{ 0x80, 32 }) },
        // A table that is right, without states, with too few, and with a word too many.
        .{ error.Truncated, &([_]u8{ 3, 34, 0, 0, 0 } ++ one ++ [_]u8{ 0xff, 31 }) },
        .{ error.Truncated, &([_]u8{ 3, 161, 0, 0, 0 } ++ one ++ [_]u8{ 0xff, 31 } ++ states[0..127].*) },
        .{ error.TrailingData, &([_]u8{ 3, 164, 0, 0, 0 } ++ one ++ [_]u8{ 0xff, 31 } ++ states ++ [_]u8{ 0, 0 }) },
        .{ error.BadState, &([_]u8{ 3, 162, 0, 0, 0 } ++ one ++ [_]u8{ 0xff, 31 } ++ [_]u8{0} ** 128) },
        .{ error.Truncated, &([_]u8{ 3, 164, 0, 0, 0 } ++ two ++ [_]u8{ 0xff, 15, 0xff, 15 } ++ states) },
        .{ error.InvalidChunk, &([_]u8{ 4, 128, 0, 0, 0 } ++ states) },
    };
    var out: [10]u8 = undefined;
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var reader: Reader = .{ .bytes = case[1] };
        try std.testing.expectError(case[0], decoder.read(&reader, &out));
    }

    // The table and states of the cases above are those of ten zeros.
    var reader: Reader = .{ .bytes = &([_]u8{ 3, 162, 0, 0, 0 } ++ one ++ [_]u8{ 0xff, 31 } ++ states) };
    try decoder.read(&reader, &out);
    try std.testing.expectEqualSlices(u8, &([_]u8{0} ** 10), &out);
}

test "[property] - [size estimate]: stays within half a percent of the exact entropy" {
    var prng = std.Random.DefaultPrng.init(63);
    const r = prng.random();
    for (0..200) |round| {
        var counts: [256]u32 = @splat(0);
        for (counts[0 .. 1 + round % 256]) |*c| c.* = r.uintLessThan(u32, @as(u32, 2) << @intCast(round % 12));
        var total: f64 = 0;
        for (counts) |c| total += @floatFromInt(c);
        var bits: f64 = 0;
        for (counts) |c| if (c != 0) {
            const n: f64 = @floatFromInt(c);
            bits -= n * @log2(n / total);
        };
        const estimate: f64 = @floatFromInt(entropy(&counts));
        try std.testing.expect(@abs(estimate - bits / 8) <= 0.005 * bits / 8 + 1);
    }
}
