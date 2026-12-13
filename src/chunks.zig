//! How the bytes of a stream are coded: in chunks, each by the smallest of deflate and rANS of order 0
//! or 1, with new frequency tables or with the last ones of its stream.
//!
//! The sizes of rANS come from counts, that of deflate from a trial on the first half of the largest
//! chunk, so that only the likely one is written. A new table is charged a share of its bytes, by
//! how many chunks a table has served in its stream so far. Dense bytes of the generic stream, which
//! are zlib streams for the most part, skip the trial unless they repeat.

const std = @import("std");
const zipir = @import("zipir");
const rans = @import("rans.zig");

pub const Deflate = zipir.deflate;

pub const MAX_CODED = 1 + rans.CONTEXTS * rans.TABLE_BYTES + 6 * rans.STATES_1 + 2 * GENERIC_BYTES + 2;

const GENERIC_BYTES = 512 << 10;
const PLANE_BYTES = 128 << 10;

pub fn maxBytes(stream: usize) usize {
    return if (stream == 0) GENERIC_BYTES else PLANE_BYTES;
}

pub const Tag = enum(u8) {
    deflate = 0,
    order_0 = 2,
    order_1 = 3,
    order_0_again = 6,
    order_1_again = 7,
};

const HEADER_BYTES = 9;

pub const StreamTables = struct {
    order_0: ?[1]rans.Frequencies = null,
    order_1: ?[rans.CONTEXTS]rans.Frequencies = null,
    sent: u32 = 0,
    reused: u32 = 0,

    fn chunksPerTable(self: *const StreamTables) f64 {
        if (self.sent == 0) return 2;
        return @min(8, @as(f64, @floatFromInt(self.sent + self.reused)) / @as(f64, @floatFromInt(self.sent)));
    }
};

pub const Encoder = struct {
    allocator: std.mem.Allocator,
    compressor: *Deflate.Compressor,
    deflated: std.Io.Writer.Allocating,

    const Choice = struct { tag: Tag, size: f64 };

    pub fn init(allocator: std.mem.Allocator) !Encoder {
        return .{ .allocator = allocator, .compressor = try allocator.create(Deflate.Compressor), .deflated = .init(allocator) };
    }

    pub fn deinit(self: *Encoder) void {
        self.allocator.destroy(self.compressor);
        self.deflated.deinit();
    }

    pub fn deflateSections(self: *Encoder, sections: []const []const u8) ![]const u8 {
        self.deflated.clearRetainingCapacity();
        try self.compressor.init(&self.deflated.writer, .{ .preset = .even });
        for (sections) |section| {
            try self.compressor.writer.writeAll(section);
            try self.compressor.writer.flush();
        }
        _ = try self.compressor.finish();
        return self.deflated.written();
    }

    fn deflate(self: *Encoder, bytes: []const u8) ![]const u8 {
        self.deflated.clearRetainingCapacity();
        try self.compressor.init(&self.deflated.writer, .{ .preset = .fast });
        try self.compressor.writer.writeAll(bytes);
        _ = try self.compressor.finish();
        return self.deflated.written();
    }

    pub fn encode(self: *Encoder, out: *std.ArrayList(u8), stream: usize, tables: *StreamTables, chunk: []const u8) !void {
        std.debug.assert(chunk.len > 0 and chunk.len <= maxBytes(stream));
        const len: f64 = @floatFromInt(chunk.len);
        const pairs = rans.countPairs(chunk);
        var counts: [1]rans.Counts = @splat(@splat(0));
        for (&pairs) |*row| for (row, &counts[0]) |count, *sum| {
            sum.* += count;
        };
        const entropy = entropyBytes(&counts);
        const table_price = rans.TABLE_BYTES / tables.chunksPerTable();
        const choice = chooseRans(chunk.len, tables, &counts, &pairs, entropy, table_price);

        var whole: ?[]const u8 = null;
        var deflated_size = std.math.inf(f64);
        const dense = entropy + rans.TABLE_BYTES > 7.0 / 8.0 * len;
        if (stream != 0 or !dense or chunk.len < rans.MIN_ORDER_1 or repeatedShare(chunk) >= 0.05) {
            const sample = chunk[0..@min(chunk.len, GENERIC_BYTES / 2)];
            const trial = try self.deflate(sample);
            if (sample.len == chunk.len) whole = trial;
            deflated_size = @as(f64, @floatFromInt(trial.len)) / @as(f64, @floatFromInt(sample.len)) * len;
        }

        const start = out.items.len;
        try out.appendNTimes(self.allocator, undefined, HEADER_BYTES);
        var tag: Tag = .deflate;
        if (whole == null or choice.size <= 1.02 * @as(f64, @floatFromInt(whole.?.len))) {
            var sent: Sent = undefined;
            tag = try self.appendRans(out, choice.tag, tables, chunk, &counts, &pairs, &sent);
            if (deflated_size < 1.05 * choice.size) {
                if (whole == null) whole = try self.deflate(chunk);
                const table_bytes: f64 = @floatFromInt(sent.bytes);
                const table_share: usize = @intFromFloat(table_bytes / tables.chunksPerTable());
                const price = out.items.len - start - HEADER_BYTES - sent.bytes + table_share;
                if (whole.?.len <= price) tag = .deflate;
            }
            switch (tag) {
                .deflate => out.shrinkRetainingCapacity(start + HEADER_BYTES),
                .order_0 => tables.order_0 = sent.frequencies[0..1].*,
                .order_1 => tables.order_1 = sent.frequencies,
                .order_0_again, .order_1_again => {},
            }
        }
        switch (tag) {
            .deflate => try out.appendSlice(self.allocator, whole.?),
            .order_0, .order_1 => tables.sent += 1,
            .order_0_again, .order_1_again => tables.reused += 1,
        }
        const header = out.items[start..][0..HEADER_BYTES];
        header[0] = @intFromEnum(tag);
        std.mem.writeInt(u32, header[1..5], @intCast(chunk.len), .little);
        std.mem.writeInt(u32, header[5..9], @intCast(out.items.len - start - HEADER_BYTES), .little);
    }

    fn chooseRans(
        len: usize,
        tables: *const StreamTables,
        counts: *const [1]rans.Counts,
        pairs: *const [rans.CONTEXTS]rans.Counts,
        entropy: f64,
        table_price: f64,
    ) Choice {
        if (len < rans.MIN_ORDER_1) return .{ .tag = .order_0, .size = std.math.inf(f64) };
        var order_0: Choice = .{ .tag = .order_0, .size = entropy + table_price };
        if (tables.order_0) |*known| {
            const size = codedBytes(counts, known);
            if (size <= order_0.size) order_0 = .{ .tag = .order_0_again, .size = size };
        }
        var order_1: Choice = .{ .tag = .order_1, .size = entropyBytes(pairs) + rans.CONTEXTS * table_price };
        if (tables.order_1) |*known| {
            const size = codedBytes(pairs, known);
            if (size <= order_1.size) order_1 = .{ .tag = .order_1_again, .size = size };
        }
        return if (order_1.size < 0.995 * order_0.size) order_1 else order_0;
    }

    const Sent = struct { frequencies: [rans.CONTEXTS]rans.Frequencies, bytes: usize };

    fn appendRans(
        self: *Encoder,
        out: *std.ArrayList(u8),
        wanted: Tag,
        tables: *const StreamTables,
        chunk: []const u8,
        counts: *const [1]rans.Counts,
        pairs: *const [rans.CONTEXTS]rans.Counts,
        sent: *Sent,
    ) !Tag {
        const start = out.items.len;
        var tag = wanted;
        switch (wanted) {
            .deflate => unreachable,
            .order_0 => {
                sent.frequencies[0] = rans.normalize(&counts[0]);
                try appendTable(self.allocator, out, &sent.frequencies[0]);
            },
            .order_0_again => sent.frequencies[0] = tables.order_0.?[0],
            .order_1, .order_1_again => {
                const of_states = rans.countOrder1(chunk, pairs);
                if (wanted == .order_1_again and std.math.isFinite(codedBytes(&of_states, &tables.order_1.?))) {
                    sent.frequencies = tables.order_1.?;
                } else {
                    tag = .order_1;
                    try out.append(self.allocator, 0);
                    for (&sent.frequencies, &of_states, 0..) |*frequencies, *row, c| {
                        frequencies.* = rans.normalize(row);
                        if (std.mem.allEqual(u32, row, 0)) continue;
                        out.items[start] |= @as(u8, 1) << @intCast(c);
                        try appendTable(self.allocator, out, frequencies);
                    }
                }
            },
        }
        sent.bytes = out.items.len - start;
        const second = tag == .order_1 or tag == .order_1_again;
        const body = try out.addManyAsSlice(self.allocator, rans.bodyBound(if (second) rans.STATES_1 else rans.STATES_0, chunk.len));
        const len = if (second) rans.encode1(chunk, &sent.frequencies, body) else rans.encode0(chunk, &sent.frequencies[0], body);
        out.shrinkRetainingCapacity(start + sent.bytes + len);
        return tag;
    }
};

fn appendTable(allocator: std.mem.Allocator, out: *std.ArrayList(u8), frequencies: *const rans.Frequencies) !void {
    const bytes = try out.addManyAsArray(allocator, rans.TABLE_BYTES);
    for (frequencies, 0..) |frequency, i| std.mem.writeInt(u16, bytes[2 * i ..][0..2], frequency, .little);
}

fn entropyBytes(rows: []const rans.Counts) f64 {
    var bits: f64 = 0;
    for (rows) |*row| {
        var total: f64 = 0;
        for (row) |count| total += @floatFromInt(count);
        for (row) |count| if (count != 0) {
            const n: f64 = @floatFromInt(count);
            bits -= n * @log2(n / total);
        };
    }
    return bits / 8;
}

fn codedBytes(rows: []const rans.Counts, tables: []const rans.Frequencies) f64 {
    var bits: f64 = 0;
    for (rows, tables) |*row, *frequencies| for (row, frequencies) |count, frequency| {
        if (count == 0) continue;
        if (frequency == 0) return std.math.inf(f64);
        bits -= @as(f64, @floatFromInt(count)) * @log2(@as(f64, @floatFromInt(frequency)) / rans.TOTAL);
    };
    return bits / 8;
}

fn repeatedShare(chunk: []const u8) f64 {
    const part = 4 << 10;
    if (chunk.len > 4 * part) {
        var sum: f64 = 0;
        for (0..4) |k| sum += repeatedShare(chunk[(chunk.len - part) * k / 3 ..][0..part]);
        return sum / 4;
    }
    if (chunk.len < 64) return 1;
    const never = std.math.maxInt(u32);
    var last: [4096]u32 = @splat(never);
    var repeated: usize = 0;
    var next: usize = 0;
    for (0..chunk.len - 3) |i| {
        const four = std.mem.readInt(u32, chunk[i..][0..4], .little);
        const place = &last[@intCast((@as(u64, four) *% 0x9E3779B97F4A7C15) >> 52)];
        const before = place.*;
        place.* = @intCast(i);
        if (i < next or before == never) continue;
        if (std.mem.readInt(u32, chunk[before..][0..4], .little) == four) {
            repeated += 4;
            next = i + 4;
        }
    }
    return @as(f64, @floatFromInt(repeated)) / @as(f64, @floatFromInt(chunk.len));
}

pub const Decoder = struct {
    allocator: std.mem.Allocator,
    order_0: ?*rans.DecodeTable = null,
    order_1: ?*[rans.CONTEXTS]rans.DecodeTable = null,

    pub fn deinit(self: *Decoder) void {
        if (self.order_0) |table| self.allocator.destroy(table);
        if (self.order_1) |tables| self.allocator.destroy(tables);
    }

    pub fn decode(self: *Decoder, inflater: *Deflate.SliceDecoder, tag: u8, coded: []const u8, out: []u8) !void {
        switch (std.enums.fromInt(Tag, tag) orelse return error.InvalidChunk) {
            .deflate => if (try inflater.decode(coded, out) != out.len) return error.InvalidChunk,
            .order_0 => {
                if (self.order_0 == null) self.order_0 = try self.allocator.create(rans.DecodeTable);
                if (coded.len < rans.TABLE_BYTES) return error.InvalidChunk;
                try rans.buildTable(coded[0..rans.TABLE_BYTES], self.order_0.?);
                try rans.decode0(coded[rans.TABLE_BYTES..], self.order_0.?, out);
            },
            .order_1 => {
                if (self.order_1 == null) self.order_1 = try self.allocator.create([rans.CONTEXTS]rans.DecodeTable);
                if (coded.len == 0 or coded[0] >> rans.CONTEXTS != 0) return error.InvalidChunk;
                var at: usize = 1;
                for (self.order_1.?, 0..) |*table, c| {
                    if (coded[0] >> @intCast(c) & 1 == 0) {
                        @memset(table, 0);
                        continue;
                    }
                    if (coded.len - at < rans.TABLE_BYTES) return error.InvalidChunk;
                    try rans.buildTable(coded[at..][0..rans.TABLE_BYTES], table);
                    at += rans.TABLE_BYTES;
                }
                try rans.decode1(coded[at..], self.order_1.?, out);
            },
            .order_0_again => try rans.decode0(coded, self.order_0 orelse return error.InvalidChunk, out),
            .order_1_again => try rans.decode1(coded, self.order_1 orelse return error.InvalidChunk, out),
        }
    }
};

// --- Tests ---

fn testChunk(allocator: std.mem.Allocator, random: std.Random, len: usize, shape: usize) ![]u8 {
    const chunk = try allocator.alloc(u8, len);
    var last: u8 = 0;
    for (chunk, 0..) |*byte, i| {
        byte.* = switch (shape) {
            0 => "<spectrum index=\"12\">"[i % 21],
            1 => if (random.int(u8) < 230) @truncate(i % 3) else random.int(u8),
            2 => if (last < 64) 192 + random.uintLessThan(u8, 64) else random.uintLessThan(u8, 64),
            else => random.int(u8),
        };
        last = byte.*;
    }
    return chunk;
}

test "[property] - [chunks]: come back through every tag, and short ones cost no table" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(62);
    var encoder: Encoder = try .init(allocator);
    defer encoder.deinit();
    const inflater = try allocator.create(Deflate.SliceDecoder);
    defer allocator.destroy(inflater);
    inflater.* = .{};
    var decoder: Decoder = .{ .allocator = allocator };
    defer decoder.deinit();
    var tables: StreamTables = .{};
    var coded: std.ArrayList(u8) = .empty;
    defer coded.deinit(allocator);
    var seen: std.EnumSet(Tag) = .initEmpty();
    const Shaped = struct { usize, usize };
    for ([_]Shaped{
        .{ 1, 0 },       .{ 5, 1 },   .{ 191, 2 },     .{ 192, 3 }, .{ 4000, 0 },
        .{ 60_000, 1 },  .{ 150, 1 }, .{ 131_072, 2 }, .{ 150, 2 }, .{ 70_000, 3 },
        .{ 524_288, 0 }, .{ 100, 1 }, .{ 200_000, 2 },
    }) |shaped| {
        const len, const shape = shaped;
        const chunk = try testChunk(allocator, prng.random(), len, shape);
        defer allocator.free(chunk);
        const out = try allocator.alloc(u8, len);
        defer allocator.free(out);
        for (0..2) |_| {
            coded.clearRetainingCapacity();
            try encoder.encode(&coded, 0, &tables, chunk);
            const body = coded.items[HEADER_BYTES..];
            try std.testing.expectEqual(len, std.mem.readInt(u32, coded.items[1..5], .little));
            try std.testing.expectEqual(body.len, std.mem.readInt(u32, coded.items[5..9], .little));
            if (len < rans.MIN_ORDER_1) try std.testing.expect(body.len <= len + 5);
            seen.insert(@enumFromInt(coded.items[0]));
            try decoder.decode(inflater, coded.items[0], body, out);
            try std.testing.expectEqualSlices(u8, chunk, out);
        }
    }
    try std.testing.expectEqual(std.EnumSet(Tag).initFull(), seen);
}

test "[regression] - [chunks]: known tables are used only when they hold what each state begins with" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(64);
    var encoder: Encoder = try .init(allocator);
    defer encoder.deinit();
    const inflater = try allocator.create(Deflate.SliceDecoder);
    defer allocator.destroy(inflater);
    inflater.* = .{};
    var decoder: Decoder = .{ .allocator = allocator };
    defer decoder.deinit();
    var tables: StreamTables = .{};
    var coded: std.ArrayList(u8) = .empty;
    defer coded.deinit(allocator);
    for ([_]usize{ 1000, 1000, 1001 }, [_]Tag{ .order_1, .order_1_again, .order_1 }) |stretch, tag| {
        const chunk = try testChunk(allocator, prng.random(), stretch * rans.STATES_1, 2);
        defer allocator.free(chunk);
        const out = try allocator.alloc(u8, chunk.len);
        defer allocator.free(out);
        coded.clearRetainingCapacity();
        try encoder.encode(&coded, 1, &tables, chunk);
        try std.testing.expectEqual(tag, @as(Tag, @enumFromInt(coded.items[0])));
        try decoder.decode(inflater, coded.items[0], coded.items[HEADER_BYTES..], out);
        try std.testing.expectEqualSlices(u8, chunk, out);
    }
}

test "[fuzz] - [chunks]: a damaged one is refused or read as other bytes" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(63);
    const random = prng.random();
    var encoder: Encoder = try .init(allocator);
    defer encoder.deinit();
    const inflater = try allocator.create(Deflate.SliceDecoder);
    defer allocator.destroy(inflater);
    inflater.* = .{};
    var coded: std.ArrayList(u8) = .empty;
    defer coded.deinit(allocator);
    var out: [3000]u8 = undefined;
    for (0..400) |round| {
        const chunk = try testChunk(allocator, random, 1 + random.uintLessThan(usize, out.len), round % 4);
        defer allocator.free(chunk);
        var tables: StreamTables = .{};
        var decoder: Decoder = .{ .allocator = allocator };
        defer decoder.deinit();
        coded.clearRetainingCapacity();
        try encoder.encode(&coded, round % 2, &tables, chunk);
        const body = coded.items[HEADER_BYTES..];
        for (0..1 + random.uintLessThan(usize, 3)) |_| body[random.uintLessThan(usize, body.len)] = random.int(u8);
        for ([_]u8{ coded.items[0], @intFromEnum(Tag.order_0_again), @intFromEnum(Tag.order_1_again), 5 }) |tag| {
            decoder.decode(inflater, tag, body, out[0..chunk.len]) catch {};
        }
    }
}
