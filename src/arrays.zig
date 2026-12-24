//! The arrays of the exact mode: when their Base64 leaves the text, and in what form.
//!
//! An array leaves the text as bytes when its Base64 is exactly what those bytes encode to. A repeat
//! of a recent array becomes its distance back in a window that both sides keep. Any other array
//! goes to the generic stream, or in byte planes to the streams of its kind: as it is, as
//! differences where the bit patterns never decrease, or as differences of short decimals. The kind
//! follows from the declared width and the values; a wrong one costs size only.

const std = @import("std");
const base64 = @import("zmz").base64;

pub const STREAMS = 29;
pub const POWERS_OF_10 = [_]f64{ 1, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9 };

pub const Kind = enum(u3) {
    generic = 0,
    increasing64 = 1,
    plain64 = 2,
    increasing32 = 3,
    plain32 = 4,
    decimal64 = 5,

    pub fn planes(kind: Kind) usize {
        return switch (kind) {
            .generic => 1,
            .increasing64, .plain64 => 8,
            .increasing32, .plain32, .decimal64 => 4,
        };
    }

    pub fn firstStream(kind: Kind) usize {
        return switch (kind) {
            .generic => 0,
            .increasing64 => 1,
            .plain64 => 9,
            .increasing32 => 17,
            .plain32 => 21,
            .decimal64 => 25,
        };
    }

    pub fn isDifferences(kind: Kind) bool {
        return kind == .increasing64 or kind == .increasing32;
    }
};

pub const Width = enum { unknown, w32, w64, compressed };

// --- Base64 ---

pub fn base64Length(len: usize) usize {
    return (len + 2) / 3 * 4;
}

pub fn appendDecoded(allocator: std.mem.Allocator, list: *std.ArrayList(u8), text: []const u8) !?[]u8 {
    if (text.len == 0 or text.len % 4 != 0) return null;
    const padding: usize = if (text[text.len - 1] != '=') 0 else if (text[text.len - 2] != '=') 1 else 2;
    const start = list.items.len;
    const bytes = try list.addManyAsSlice(allocator, text.len / 4 * 3 - padding);
    const decoded = base64.decode(bytes, text) catch &.{};
    if (decoded.len == bytes.len and bytes.len != 0) return bytes;
    list.shrinkRetainingCapacity(start);
    return null;
}

pub fn encodeBase64(out: []u8, bytes: []const u8) void {
    _ = base64.encode(out, bytes) catch unreachable;
}

pub fn writeBase64(out: *std.Io.Writer, bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len > 0) {
        const free = (try out.writableSliceGreedy(4)).len;
        const part = rest[0..@min(rest.len, free / 4 * 3)];
        encodeBase64(try out.writableSlice(base64Length(part.len)), part);
        rest = rest[part.len..];
    }
}

// --- Kinds ---

pub fn classify(bytes: []const u8, width: Width) Kind {
    const fits64 = bytes.len >= 16 and bytes.len % 8 == 0;
    const fits32 = bytes.len >= 8 and bytes.len % 4 == 0;
    const zlib_header = bytes.len >= 2 and bytes[0] & 0x0f == 8 and std.mem.readInt(u16, bytes[0..2], .big) % 31 == 0;
    const wide = switch (width) {
        .compressed => return .generic,
        .w64 => if (fits64) true else return .generic,
        .w32 => if (fits32) false else return .generic,
        .unknown => if (zlib_header)
            return .generic
        else if (fits64 and looksLikeDoubles(bytes))
            true
        else if (fits32)
            false
        else
            return .generic,
    };
    if (wide) return if (neverDecreases(u64, bytes)) .increasing64 else .plain64;
    return if (neverDecreases(u32, bytes)) .increasing32 else .plain32;
}

fn looksLikeDoubles(bytes: []const u8) bool {
    const values = std.mem.bytesAsSlice(u64, bytes);
    var seen: usize = 0;
    var likely: usize = 0;
    var i: usize = 0;
    while (i < values.len) : (i += @max(1, values.len / 64)) {
        const exponent = values[i] >> 52 & 0x7ff;
        seen += 1;
        if (values[i] << 1 == 0 or (exponent >= 960 and exponent <= 1090)) likely += 1;
    }
    return likely * 10 >= seen * 9;
}

fn neverDecreases(comptime T: type, bytes: []const u8) bool {
    var last: T = 0;
    for (std.mem.bytesAsSlice(T, bytes)) |value| {
        if (value < last or value > std.math.maxInt(T) / 2) return false;
        last = value;
    }
    return true;
}

pub fn decimalScale(bytes: []const u8) ?u4 {
    if (bytes.len < 16 or bytes.len % 8 != 0) return null;
    scales: for (POWERS_OF_10, 0..) |power, scale| {
        for (std.mem.bytesAsSlice(f64, bytes)) |value| {
            if (!(@abs(value) * power < 9.0e15)) return null;
            const whole: i64 = @intFromFloat(@round(value * power));
            const back = @as(f64, @floatFromInt(whole)) / power;
            if (@as(u64, @bitCast(back)) != @as(u64, @bitCast(value))) continue :scales;
        }
        return @intCast(scale);
    }
    return null;
}

pub fn decimalDifferences(allocator: std.mem.Allocator, bytes: []const u8, scale: u4, out: *std.ArrayList(u32)) !bool {
    out.clearRetainingCapacity();
    try out.ensureTotalCapacity(allocator, bytes.len / 8);
    var last: i64 = 0;
    for (std.mem.bytesAsSlice(f64, bytes)) |value| {
        const whole: i64 = @intFromFloat(@round(value * POWERS_OF_10[scale]));
        const difference = whole -% last;
        last = whole;
        const zigzag: u64 = @bitCast((difference << 1) ^ (difference >> 63));
        out.appendAssumeCapacity(std.math.cast(u32, zigzag) orelse return false);
    }
    return true;
}

pub inline fn nextDecimal(last: *i64, zigzag: u32, power: f64) f64 {
    const difference: i64 = @bitCast(@as(u64, zigzag >> 1) ^ (0 -% @as(u64, zigzag & 1)));
    last.* +%= difference;
    return @as(f64, @floatFromInt(last.*)) / power;
}

pub fn appendPlanes(allocator: std.mem.Allocator, streams: *[STREAMS]std.ArrayList(u8), kind: Kind, bytes: []const u8) !void {
    std.debug.assert(kind != .generic);
    const planes = streams[kind.firstStream()..][0..kind.planes()];
    const count = bytes.len / planes.len;
    for (planes) |*plane| try plane.ensureUnusedCapacity(allocator, count);
    var last: u64 = 0;
    for (0..count) |i| {
        const value: u64 = if (planes.len == 8)
            std.mem.readInt(u64, bytes[8 * i ..][0..8], .little)
        else
            std.mem.readInt(u32, bytes[4 * i ..][0..4], .little);
        const coded = if (kind.isDifferences()) value -% last else value;
        last = value;
        for (planes, 0..) |*plane, p| plane.appendAssumeCapacity(@truncate(coded >> @intCast(8 * p)));
    }
}

// --- The window of recent arrays ---

pub const Window = struct {
    allocator: std.mem.Allocator,
    ring: []u8 = &.{},
    end: usize = 0,
    entries: std.ArrayList(Entry) = .empty,
    oldest: usize = 0,
    live_bytes: usize = 0,
    added: u64 = 0,
    index: []Slot = &.{},

    pub const MAX_ARRAY_BYTES = 64 << 10;
    const MAX_LIVE_BYTES = 256 << 10;
    const INDEX_BITS = 14;

    const Entry = struct { start: u32, len: u32 };
    const Slot = struct { hash: u64 = 0, number: u64 = std.math.maxInt(u64) };

    pub fn initIndexed(allocator: std.mem.Allocator) !Window {
        const index = try allocator.alloc(Slot, 1 << INDEX_BITS);
        @memset(index, .{});
        return .{ .allocator = allocator, .index = index };
    }

    pub fn deinit(self: *Window) void {
        self.allocator.free(self.ring);
        self.entries.deinit(self.allocator);
        self.allocator.free(self.index);
    }

    pub fn add(self: *Window, bytes: []const u8) !void {
        std.debug.assert(bytes.len <= MAX_ARRAY_BYTES);
        if (self.ring.len == 0) self.ring = try self.allocator.alloc(u8, MAX_LIVE_BYTES + MAX_ARRAY_BYTES);
        const start = if (self.end + bytes.len <= self.ring.len) self.end else 0;
        self.end = start + bytes.len;
        while (self.oldest < self.entries.items.len) : (self.oldest += 1) {
            const entry = self.entries.items[self.oldest];
            const in_the_way = entry.start < self.end and start < entry.start + entry.len;
            if (!in_the_way and self.live_bytes + bytes.len <= MAX_LIVE_BYTES) break;
            self.live_bytes -= entry.len;
        }
        if (self.oldest > 1024 and 2 * self.oldest > self.entries.items.len) {
            const live = self.entries.items[self.oldest..];
            std.mem.copyForwards(Entry, self.entries.items[0..live.len], live);
            self.entries.shrinkRetainingCapacity(live.len);
            self.oldest = 0;
        }
        try self.entries.append(self.allocator, .{ .start = @intCast(start), .len = @intCast(bytes.len) });
        @memcpy(self.ring[start..self.end], bytes);
        self.live_bytes += bytes.len;
        if (self.index.len != 0) {
            const hash = hashOf(bytes);
            self.index[@intCast(hash >> (64 - INDEX_BITS))] = .{ .hash = hash, .number = self.added };
        }
        self.added += 1;
    }

    pub fn get(self: *const Window, distance: u64) ?[]const u8 {
        const count = self.entries.items.len;
        if (distance == 0 or distance > count - self.oldest) return null;
        const entry = self.entries.items[count - @as(usize, @intCast(distance))];
        return self.ring[entry.start..][0..entry.len];
    }

    pub fn find(self: *const Window, bytes: []const u8) ?u64 {
        const hash = hashOf(bytes);
        const slot = self.index[@intCast(hash >> (64 - INDEX_BITS))];
        if (slot.hash != hash or slot.number >= self.added) return null;
        const distance = self.added - slot.number;
        const found = self.get(distance) orelse return null;
        return if (std.mem.eql(u8, found, bytes)) distance else null;
    }

    fn hashOf(bytes: []const u8) u64 {
        const len = @min(bytes.len, 64);
        const of_start = std.hash.Wyhash.hash(bytes.len, bytes[0..len]);
        return std.hash.Wyhash.hash(of_start, bytes[bytes.len - len ..]);
    }
};

// --- Tests ---

test "[property] - [window]: both sides find the same bytes at every distance" {
    const allocator = std.testing.allocator;
    var writer: Window = try .initIndexed(allocator);
    defer writer.deinit();
    var reader: Window = .{ .allocator = allocator };
    defer reader.deinit();
    var prng = std.Random.DefaultPrng.init(59);
    const random = prng.random();
    var pool: [24][Window.MAX_ARRAY_BYTES]u8 = undefined;
    for (&pool) |*bytes| random.bytes(bytes);
    var repeats: usize = 0;
    for (0..600) |_| {
        const len = 1 + random.uintLessThan(usize, 3) * (Window.MAX_ARRAY_BYTES / 2 - 1);
        const bytes = pool[random.uintLessThan(usize, pool.len)][0..len];
        if (writer.find(bytes)) |distance| {
            repeats += 1;
            try std.testing.expectEqualSlices(u8, bytes, reader.get(distance).?);
        } else {
            try writer.add(bytes);
            try reader.add(bytes);
        }
        try std.testing.expect(writer.live_bytes <= Window.MAX_LIVE_BYTES);
    }
    try std.testing.expect(repeats > 50);
    try std.testing.expectEqual(null, reader.get(0));
    try std.testing.expectEqual(null, reader.get(reader.entries.items.len - reader.oldest + 1));
}

test "[unit] - [kinds]: follow from the declared width and the values" {
    var wide = [_]f64{ 100.5, 200.25, 300, 400.125 };
    try std.testing.expectEqual(.increasing64, classify(std.mem.sliceAsBytes(&wide), .unknown));
    std.mem.swap(f64, &wide[0], &wide[3]);
    try std.testing.expectEqual(.plain64, classify(std.mem.sliceAsBytes(&wide), .w64));
    try std.testing.expectEqual(.generic, classify(std.mem.sliceAsBytes(&wide), .compressed));
    try std.testing.expectEqual(.generic, classify(std.mem.sliceAsBytes(&wide)[0..9], .w64));
    const narrow = [_]f32{ 5000, 12, 900_000, 3 };
    try std.testing.expectEqual(.plain32, classify(std.mem.sliceAsBytes(&narrow), .w32));
    try std.testing.expectEqual(.generic, classify(&.{ 0x78, 0x9c, 1, 2, 3 }, .unknown));
}

test "[property] - [decimals]: come back bit for bit, and a negative zero is none" {
    const allocator = std.testing.allocator;
    const values = [_]f64{ 121.47556, 122.25912, 128.57326, 1500.00001, 99.99999, -3.5, 0.00001 };
    const scale = decimalScale(std.mem.sliceAsBytes(&values)).?;
    try std.testing.expectEqual(5, scale);
    var differences: std.ArrayList(u32) = .empty;
    defer differences.deinit(allocator);
    try std.testing.expect(try decimalDifferences(allocator, std.mem.sliceAsBytes(&values), scale, &differences));
    var last: i64 = 0;
    for (differences.items, values) |difference, value| {
        try std.testing.expectEqual(value, nextDecimal(&last, difference, POWERS_OF_10[scale]));
    }
    try std.testing.expectEqual(null, decimalScale(std.mem.sliceAsBytes(&[_]f64{ -0.0, 1 })));
    try std.testing.expectEqual(null, decimalScale(std.mem.sliceAsBytes(&[_]f64{ std.math.nan(f64), 1 })));
}

test "[property] - [Base64]: a text leaves the document only when its bytes encode to it again" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(60);
    const random = prng.random();
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(allocator);
    var raw: [300]u8 = undefined;
    var encoded: [400]u8 = undefined;
    var again: [400]u8 = undefined;
    for (0..4000) |round| {
        const bytes = raw[0 .. 1 + random.uintLessThan(usize, raw.len)];
        random.bytes(bytes);
        const text = encoded[0..base64Length(bytes.len)];
        encodeBase64(text, bytes);
        if (round % 4 == 0) text[random.uintLessThan(usize, text.len)] = "-_ \n*="[random.uintLessThan(usize, 6)];
        if (round % 4 == 1 and text[text.len - 1] == '=') text[text.len - 2 - @intFromBool(text[text.len - 2] == '=')] = 'B';
        const same = if (std.base64.standard.Decoder.calcSizeForSlice(text)) |len| blk: {
            std.base64.standard.Decoder.decode(raw[0..len], text) catch break :blk false;
            break :blk std.mem.eql(u8, text, std.base64.standard.Encoder.encode(&again, raw[0..len]));
        } else |_| false;
        const held = list.items.len;
        if (try appendDecoded(allocator, &list, text)) |decoded| {
            try std.testing.expect(same);
            try std.testing.expectEqualStrings(text, std.base64.standard.Encoder.encode(&again, decoded));
        } else {
            try std.testing.expect(!same);
            try std.testing.expectEqual(held, list.items.len);
        }
    }
}
