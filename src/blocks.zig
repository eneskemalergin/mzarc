//! The exact mode: a file as a stream of blocks, written and read in one pass, with memory that
//! depends on the size of a block only.
//!
//! The encoder cuts the file at `<binary>` elements. The text of each goes to `arrays.zig`, a
//! long one in pieces, and everything else to `text.zig`. A block ends after the array that
//! fills it or, where text runs on without one, before a tag. It is one record, with the sections of
//! the text and the marks of the arrays, and then the chunks with their bytes, in the order the
//! decoder asks for them. The dictionary, the window, and the tables of the streams go on from
//! block to block, the same on both sides.
//!
//! The kind of an array follows from the terms of its element, or from the mark `lossy.zig` puts there.
//! The decoder checks every length against the limits of the format before it allocates for it.

const std = @import("std");
const arrays = @import("arrays.zig");
const chunks = @import("chunks.zig");
const text = @import("text.zig");

const Kind = arrays.Kind;
const STREAMS = arrays.STREAMS;

const BLOCK_BYTES = 512 << 10;
const TEXT_SLACK = 64 << 10;
const MAX_ARRAY_BYTES = 3 << 20;
const MAX_ARRAY_TEXT = MAX_ARRAY_BYTES / 3 * 4;
const MAX_SECTION_BYTES = 8 << 20;
const READ_BYTES = 192 << 10;

const END_RECORD = 0;
const BLOCK_RECORD = 0x80;

pub const VALUES_MARK = 2;
pub const OPEN_TAG = "<binary>";
const CLOSE_TAG = "</binary>";

const Mark = union(enum) {
    text,
    repeat: u64,
    array: Array,

    const Array = struct { kind: Kind, len: usize, scale: u4 = 0 };

    fn append(mark: Mark, allocator: std.mem.Allocator, marks: *std.ArrayList(u8)) !void {
        try text.putVarint(allocator, marks, switch (mark) {
            .text => 0,
            .repeat => |distance| distance << 1 | 1,
            .array => |array| array.len << 9 | @as(u64, array.scale) << 5 | @as(u64, @intFromEnum(array.kind)) << 1,
        });
    }

    fn read(marks: []const u8, at: *usize) !Mark {
        const bits = try text.getVarint(marks, at);
        if (bits == 0) return .text;
        if (bits & 1 == 1) return .{ .repeat = bits >> 1 };
        const kind = std.enums.fromInt(Kind, @as(u3, @truncate(bits >> 1))) orelse return error.DamagedArchive;
        const scale: u4 = @truncate(bits >> 5);
        const len = bits >> 9;
        const width: usize = if (kind == .decimal64) 8 else kind.planes();
        const max_scale: usize = if (kind == .decimal64) arrays.POWERS_OF_10.len - 1 else 0;
        if (bits & 0x10 != 0 or scale > max_scale or len == 0 or len > MAX_ARRAY_BYTES or len % width != 0) return error.DamagedArchive;
        return .{ .array = .{ .kind = kind, .len = @intCast(len), .scale = scale } };
    }
};

// --- Encode ---

pub const Encoder = struct {
    blocks: BlockEncoder,
    writer: std.Io.Writer,
    in_array: bool = false,
    len: u64 = 0,
    failure: ?anyerror = null,

    pub fn init(allocator: std.mem.Allocator, out: *std.Io.Writer) !Encoder {
        const buffer = try allocator.alloc(u8, READ_BYTES);
        errdefer allocator.free(buffer);
        const vtable: *const std.Io.Writer.VTable = &.{ .drain = drain, .flush = std.Io.Writer.noopFlush };
        return .{ .blocks = try .init(allocator, out), .writer = .{ .buffer = buffer, .vtable = vtable } };
    }

    pub fn deinit(self: *Encoder) void {
        self.blocks.allocator.free(self.writer.buffer);
        self.blocks.deinit();
    }

    pub fn finish(self: *Encoder) !void {
        try self.take(true);
        try self.blocks.finish();
        try self.blocks.out.writeByte(END_RECORD);
    }

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Encoder = @alignCast(@fieldParentPtr("writer", writer));
        self.take(false) catch |err| {
            self.failure = err;
            return error.WriteFailed;
        };
        const next = for (data[0 .. data.len - 1]) |bytes| {
            if (bytes.len != 0) break bytes;
        } else if (splat != 0) data[data.len - 1] else "";
        const part = next[0..@min(next.len, writer.unusedCapacityLen())];
        @memcpy(writer.buffer[writer.end..][0..part.len], part);
        writer.end += part.len;
        return part.len;
    }

    fn take(self: *Encoder, ended: bool) !void {
        const writer = &self.writer;
        const used = try self.addDocument(writer.buffered(), ended);
        self.len += used;
        const rest = writer.end - used;
        @memmove(writer.buffer[0..rest], writer.buffer[used..writer.end]);
        writer.end = rest;
        if (writer.buffer.len - rest < READ_BYTES / 2)
            writer.buffer = try self.blocks.allocator.realloc(writer.buffer, @min(2 * writer.buffer.len, MAX_ARRAY_TEXT + READ_BYTES));
    }

    fn addDocument(self: *Encoder, bytes: []const u8, ended: bool) !usize {
        const blocks = &self.blocks;
        var at: usize = 0;
        while (true) {
            const view = bytes[at..];
            if (self.in_array) {
                const end = std.mem.indexOfScalar(u8, view, '<') orelse view.len;
                if (end > MAX_ARRAY_TEXT) {
                    self.in_array = try blocks.addArray(view[0..MAX_ARRAY_TEXT]);
                    if (self.in_array) at += MAX_ARRAY_TEXT;
                } else if (ended or view.len - end >= CLOSE_TAG.len) {
                    if (std.mem.startsWith(u8, view[end..], CLOSE_TAG)) {
                        if (try blocks.addArray(view[0..end])) at += end;
                    } else if (end < view.len) try blocks.addMark(.text);
                    self.in_array = false;
                } else return at;
                try blocks.finishIfFull();
            } else if (find(view, 0, OPEN_TAG)) |tag| {
                try blocks.addText(view[0 .. tag + OPEN_TAG.len]);
                at += tag + OPEN_TAG.len;
                self.in_array = true;
            } else {
                const whole = view.len -| (OPEN_TAG.len - 1);
                var end = std.mem.lastIndexOfScalar(u8, view[0..whole], '<') orelse 0;
                if (view.len - end >= READ_BYTES / 2) end = whole;
                if (ended) end = view.len;
                try blocks.addText(view[0..end]);
                return at + end;
            }
        }
    }
};

const BlockEncoder = struct {
    allocator: std.mem.Allocator,
    out: *std.Io.Writer,
    text: text.Encoder,
    coder: chunks.Encoder,
    window: arrays.Window,
    declared: Declared = .{},
    source_bytes: usize = 0,
    marks: std.ArrayList(u8) = .empty,
    arrays_seen: u32 = 0,
    waiting: [STREAMS]std.ArrayList(u8) = @splat(.empty),
    waiting_since: [STREAMS]u32 = undefined,
    tables: [STREAMS]chunks.StreamTables = @splat(.{}),
    coded: std.ArrayList(u8) = .empty,
    coded_chunks: std.ArrayList(Chunk) = .empty,
    differences: std.ArrayList(u32) = .empty,

    const Chunk = struct {
        array: u32,
        stream: u32,
        start: u32,
        len: u32,

        fn before(_: void, a: Chunk, b: Chunk) bool {
            if (a.array != b.array) return a.array < b.array;
            if (a.stream != b.stream) return a.stream < b.stream;
            return a.start < b.start;
        }
    };

    fn init(allocator: std.mem.Allocator, out: *std.Io.Writer) !BlockEncoder {
        var coder: chunks.Encoder = try .init(allocator);
        errdefer coder.deinit();
        var window: arrays.Window = try .initIndexed(allocator);
        errdefer window.deinit();
        return .{ .allocator = allocator, .out = out, .text = try .init(allocator, coder.compressor), .coder = coder, .window = window };
    }

    fn deinit(self: *BlockEncoder) void {
        const allocator = self.allocator;
        self.text.deinit();
        self.coder.deinit();
        self.window.deinit();
        self.marks.deinit(allocator);
        for (&self.waiting) |*bytes| bytes.deinit(allocator);
        self.coded.deinit(allocator);
        self.coded_chunks.deinit(allocator);
        self.differences.deinit(allocator);
    }

    fn addText(self: *BlockEncoder, bytes: []const u8) !void {
        const soft = BLOCK_BYTES + TEXT_SLACK;
        var rest = bytes;
        while (self.source_bytes + rest.len > soft) {
            const hard = soft + TEXT_SLACK - self.source_bytes;
            const from = soft -| self.source_bytes;
            const cut = std.mem.indexOfScalarPos(u8, rest[0..@min(rest.len, hard)], from, '<') orelse
                if (rest.len >= hard) hard else break;
            try self.addPiece(rest[0..cut]);
            try self.finish();
            rest = rest[cut..];
        }
        try self.addPiece(rest);
    }

    fn addPiece(self: *BlockEncoder, piece: []const u8) !void {
        self.declared.read(piece);
        self.source_bytes += piece.len;
        try self.text.addText(piece);
    }

    fn addMark(self: *BlockEncoder, mark: Mark) !void {
        try self.text.addArray();
        try mark.append(self.allocator, &self.marks);
        self.arrays_seen += 1;
    }

    fn addArray(self: *BlockEncoder, base64: []const u8) !bool {
        const allocator = self.allocator;
        const generic = &self.waiting[0];
        const before = generic.items.len;
        const bytes = try arrays.appendDecoded(allocator, generic, base64) orelse {
            try self.addMark(.text);
            return false;
        };
        self.source_bytes += base64.len;
        if (self.window.find(bytes)) |distance| {
            generic.shrinkRetainingCapacity(before);
            try self.addMark(.{ .repeat = distance });
            return true;
        }
        if (bytes.len <= arrays.Window.MAX_ARRAY_BYTES) try self.window.add(bytes);
        var array: Mark.Array = .{ .kind = undefined, .len = bytes.len };
        var values = bytes;
        const width = self.declared.width();
        const scale = if (width == .w64) arrays.decimalScale(bytes) else null;
        if (scale != null and try arrays.decimalDifferences(allocator, bytes, scale.?, &self.differences)) {
            array.kind = .decimal64;
            array.scale = scale.?;
            values = std.mem.sliceAsBytes(self.differences.items);
        } else array.kind = arrays.classify(bytes, width);

        const first = array.kind.firstStream();
        for (first..first + array.kind.planes()) |stream| {
            const held = if (stream == 0) before else self.waiting[stream].items.len;
            if (held == 0) self.waiting_since[stream] = self.arrays_seen;
        }
        if (array.kind != .generic) {
            try arrays.appendPlanes(allocator, &self.waiting, array.kind, values);
            generic.shrinkRetainingCapacity(before);
        }
        for (first..first + array.kind.planes()) |stream| try self.codeChunks(stream, false);
        try self.addMark(.{ .array = array });
        return true;
    }

    fn codeChunks(self: *BlockEncoder, stream: usize, all: bool) !void {
        const waiting = &self.waiting[stream];
        const size = chunks.maxBytes(stream);
        var at: usize = 0;
        while (at < waiting.items.len) {
            const chunk = waiting.items[at..][0..@min(size, waiting.items.len - at)];
            if (chunk.len < size and !all) break;
            const start = self.coded.items.len;
            try self.coded.append(self.allocator, @intCast(stream + 1));
            try self.coder.encode(&self.coded, stream, &self.tables[stream], chunk);
            try self.coded_chunks.append(self.allocator, .{
                .array = self.waiting_since[stream],
                .stream = @intCast(stream),
                .start = @intCast(start),
                .len = @intCast(self.coded.items.len - start),
            });
            self.waiting_since[stream] = self.arrays_seen;
            at += chunk.len;
        }
        if (at == 0) return;
        const rest = waiting.items.len - at;
        @memmove(waiting.items[0..rest], waiting.items[at..]);
        waiting.shrinkRetainingCapacity(rest);
    }

    fn finishIfFull(self: *BlockEncoder) !void {
        if (self.source_bytes >= BLOCK_BYTES) try self.finish();
    }

    fn finish(self: *BlockEncoder) !void {
        const of_text = try self.text.finishBlock();
        for (0..STREAMS) |stream| try self.codeChunks(stream, true);

        const sections = [_][]const u8{ of_text.runs, of_text.sequence, self.marks.items, of_text.columns };
        const deflated = try self.coder.deflateSections(&sections);
        var total: usize = 0;
        for (sections) |section| total += section.len;
        if (total > MAX_SECTION_BYTES or deflated.len > MAX_SECTION_BYTES) return error.BlockTooLarge;
        try self.out.writeByte(BLOCK_RECORD);
        for (sections) |section| try self.out.writeInt(u32, @intCast(section.len), .little);
        try self.out.writeInt(u32, @intCast(deflated.len), .little);
        try self.out.writeAll(deflated);
        std.sort.pdq(Chunk, self.coded_chunks.items, {}, Chunk.before);
        for (self.coded_chunks.items) |chunk| try self.out.writeAll(self.coded.items[chunk.start..][0..chunk.len]);

        self.text.startBlock();
        self.source_bytes = 0;
        self.arrays_seen = 0;
        self.marks.clearRetainingCapacity();
        self.coded.clearRetainingCapacity();
        self.coded_chunks.clearRetainingCapacity();
    }
};

fn find(bytes: []const u8, from: usize, wanted: []const u8) ?usize {
    const V = @Vector(32, u8);
    const first: V = @splat(wanted[0]);
    const second: V = @splat(wanted[1]);
    var i = from;
    while (i + 33 <= bytes.len) : (i += 32) {
        const firsts: u32 = @bitCast(@as(V, bytes[i..][0..32].*) == first);
        const seconds: u32 = @bitCast(@as(V, bytes[i + 1 ..][0..32].*) == second);
        var both = firsts & seconds;
        while (both != 0) : (both &= both - 1) {
            const at = i + @ctz(both);
            if (std.mem.startsWith(u8, bytes[at..], wanted)) return at;
        }
    }
    return std.mem.indexOfPos(u8, bytes, i, wanted);
}

const Declared = struct {
    in_array: bool = false,
    uncompressed: bool = false,
    is64: bool = false,
    is32: bool = false,

    fn read(self: *Declared, piece: []const u8) void {
        var rest = piece;
        if (std.mem.lastIndexOf(u8, piece, "<binaryDataArray")) |at| {
            self.* = .{ .in_array = true };
            rest = piece[at..];
        }
        if (!self.in_array) return;
        self.uncompressed = self.uncompressed or std.mem.indexOfScalar(u8, rest, VALUES_MARK) != null;
        const common = "MS:10005";
        while (find(rest, 0, common)) |at| {
            rest = rest[at + common.len ..];
            const Term = enum { @"19", @"21", @"22", @"23", @"76" };
            switch (std.meta.stringToEnum(Term, rest[0..@min(rest.len, 2)]) orelse continue) {
                .@"76" => self.uncompressed = true,
                .@"22", .@"23" => self.is64 = true,
                .@"19", .@"21" => self.is32 = true,
            }
        }
    }

    fn width(self: Declared) arrays.Width {
        if (!self.in_array) return .unknown;
        if (!self.uncompressed) return .compressed;
        return if (self.is64) .w64 else if (self.is32) .w32 else .unknown;
    }
};

// --- Decode ---

pub fn decode(allocator: std.mem.Allocator, source: *std.Io.Reader, out: *std.Io.Writer, max_len: u64) !u64 {
    const inflater = try allocator.create(chunks.Deflate.SliceDecoder);
    defer allocator.destroy(inflater);
    inflater.* = .{};
    var decoder: Decoder = .{
        .allocator = allocator,
        .source = source,
        .out = out,
        .room = max_len,
        .inflater = inflater,
        .streams = @splat(.{ .tables = .{ .allocator = allocator } }),
        .text = .{ .allocator = allocator },
        .window = .{ .allocator = allocator },
    };
    defer decoder.deinit();
    decoder.run() catch |err| return switch (err) {
        error.OutOfMemory, error.ReadFailed, error.WriteFailed => |known| known,
        else => error.DamagedArchive,
    };
    return max_len - decoder.room;
}

const Decoder = struct {
    allocator: std.mem.Allocator,
    source: *std.Io.Reader,
    out: *std.Io.Writer,
    room: u64,
    inflater: *chunks.Deflate.SliceDecoder,
    streams: [STREAMS]Stream,
    text: text.Decoder,
    window: arrays.Window,
    coded: std.ArrayList(u8) = .empty,
    sections: std.ArrayList(u8) = .empty,
    array: std.ArrayList(u8) = .empty,

    const Stream = struct {
        tables: chunks.Decoder,
        chunk: std.ArrayList(u8) = .empty,
        rest: []const u8 = &.{},
        joined: std.ArrayList(u8) = .empty,
    };

    fn deinit(self: *Decoder) void {
        const allocator = self.allocator;
        for (&self.streams) |*stream| {
            stream.tables.deinit();
            stream.chunk.deinit(allocator);
            stream.joined.deinit(allocator);
        }
        self.text.deinit();
        self.window.deinit();
        self.coded.deinit(allocator);
        self.sections.deinit(allocator);
        self.array.deinit(allocator);
    }

    fn run(self: *Decoder) !void {
        while (true) switch (try self.source.takeByte()) {
            BLOCK_RECORD => try self.decodeBlock(),
            END_RECORD => break,
            else => return error.DamagedArchive,
        };
        if (self.source.peekByte()) |_| return error.DamagedArchive else |err| if (err != error.EndOfStream) return err;
    }

    fn readCoded(self: *Decoder, len: usize) ![]const u8 {
        try self.coded.resize(self.allocator, len);
        try self.source.readSliceAll(self.coded.items);
        return self.coded.items;
    }

    fn decodeBlock(self: *Decoder) !void {
        var lens: [4]u32 = undefined;
        var total: u64 = 0;
        for (&lens) |*len| {
            len.* = try self.source.takeInt(u32, .little);
            total += len.*;
        }
        const deflated_len = try self.source.takeInt(u32, .little);
        if (total == 0 or total > MAX_SECTION_BYTES or deflated_len > MAX_SECTION_BYTES) return error.DamagedArchive;
        if (total > 1032 * @as(u64, deflated_len) + 64) return error.DamagedArchive;
        const deflated = try self.readCoded(deflated_len);
        try self.sections.resize(self.allocator, @intCast(total + text.PADDING));
        const bytes = self.sections.items[0..@intCast(total)];
        @memset(self.sections.items[bytes.len..], 0);
        if (try self.inflater.decode(deflated, bytes) != total) return error.DamagedArchive;
        var sections: [4][]const u8 = undefined;
        var end: usize = 0;
        for (&sections, lens) |*section, len| {
            section.* = bytes[end..][0..len];
            end += len;
        }
        const runs, const sequence, const marks, const columns = sections;

        try self.text.openBlock(runs, columns);
        var at: usize = 0;
        var mark_at: usize = 0;
        while (true) {
            try self.write(try self.text.run(try text.getVarint(sequence, &at)));
            const next = try text.getVarint(sequence, &at);
            switch (next) {
                0 => break,
                1 => try self.decodeArray(try Mark.read(marks, &mark_at)),
                else => try self.write(try self.text.nextOf(next - 2)),
            }
        }
        if (at != sequence.len or mark_at != marks.len or !self.text.isDone()) return error.DamagedArchive;
        for (&self.streams) |*stream| if (stream.rest.len != 0) return error.DamagedArchive;
    }

    fn write(self: *Decoder, bytes: []const u8) !void {
        try self.spend(bytes.len);
        const out = self.out;
        const whole = std.mem.alignForward(usize, bytes.len, text.PADDING);
        if (out.buffer.len - out.end < whole) return out.writeAll(bytes);
        var i: usize = 0;
        while (i < whole) : (i += text.PADDING) out.buffer[out.end + i ..][0..text.PADDING].* = bytes.ptr[i..][0..text.PADDING].*;
        out.end += bytes.len;
    }

    fn writeBase64(self: *Decoder, bytes: []const u8) !void {
        try self.spend(arrays.base64Length(bytes.len));
        try arrays.writeBase64(self.out, bytes);
    }

    fn spend(self: *Decoder, len: usize) !void {
        if (len > self.room) return error.DamagedArchive;
        self.room -= len;
    }

    fn decodeArray(self: *Decoder, mark: Mark) !void {
        switch (mark) {
            .text => {},
            .repeat => |distance| try self.writeBase64(self.window.get(distance) orelse return error.DamagedArchive),
            .array => |array| {
                const bytes = try self.readArray(array);
                try self.writeBase64(bytes);
                if (bytes.len <= arrays.Window.MAX_ARRAY_BYTES) try self.window.add(bytes);
            },
        }
    }

    fn readArray(self: *Decoder, array: Mark.Array) ![]const u8 {
        if (array.kind == .generic) return self.take(0, array.len);
        try self.array.resize(self.allocator, array.len);
        const out = self.array.items;
        switch (array.kind) {
            .generic => unreachable,
            .increasing64 => joinPlanes(u64, .differences, try self.takePlanes(8, array), out, 0),
            .plain64 => joinPlanes(u64, .none, try self.takePlanes(8, array), out, 0),
            .increasing32 => joinPlanes(u32, .differences, try self.takePlanes(4, array), out, 0),
            .plain32 => joinPlanes(u32, .none, try self.takePlanes(4, array), out, 0),
            .decimal64 => joinPlanes(u32, .decimals, try self.takePlanes(4, array), out, arrays.POWERS_OF_10[array.scale]),
        }
        return out;
    }

    fn takePlanes(self: *Decoder, comptime count: usize, array: Mark.Array) ![count][]const u8 {
        const values = array.len / @as(usize, if (array.kind == .decimal64) 8 else count);
        var planes: [count][]const u8 = undefined;
        for (&planes, array.kind.firstStream()..) |*plane, stream| plane.* = try self.take(stream, values);
        return planes;
    }

    fn take(self: *Decoder, number: usize, len: usize) ![]const u8 {
        const stream = &self.streams[number];
        if (stream.rest.len == 0) try self.nextChunk(number);
        if (stream.rest.len >= len) {
            defer stream.rest = stream.rest[len..];
            return stream.rest[0..len];
        }
        stream.joined.clearRetainingCapacity();
        while (true) {
            const part = stream.rest[0..@min(stream.rest.len, len - stream.joined.items.len)];
            try stream.joined.appendSlice(self.allocator, part);
            stream.rest = stream.rest[part.len..];
            if (stream.joined.items.len == len) return stream.joined.items;
            try self.nextChunk(number);
        }
    }

    fn nextChunk(self: *Decoder, number: usize) !void {
        const stream = &self.streams[number];
        if (try self.source.takeByte() != number + 1) return error.DamagedArchive;
        const tag = try self.source.takeByte();
        const len = try self.source.takeInt(u32, .little);
        const coded_len = try self.source.takeInt(u32, .little);
        if (len == 0 or len > chunks.maxBytes(number) or coded_len > chunks.MAX_CODED) return error.DamagedArchive;
        const coded = try self.readCoded(coded_len);
        try stream.chunk.resize(self.allocator, len);
        try stream.tables.decode(self.inflater, tag, coded, stream.chunk.items);
        stream.rest = stream.chunk.items;
    }
};

const GROUP = 16;

fn joinPlanes(
    comptime T: type,
    comptime change: enum { none, differences, decimals },
    planes: [@sizeOf(T)][]const u8,
    out: []u8,
    power: f64,
) void {
    const Value = if (change == .decimals) f64 else T;
    var last: if (change == .decimals) i64 else T = 0;
    var i: usize = 0;
    while (i < planes[0].len) : (i += GROUP) {
        const count = @min(GROUP, planes[0].len - i);
        var rows: [@sizeOf(T)][GROUP]u8 = undefined;
        if (count < GROUP) rows = @splat(@splat(0));
        inline for (&rows, planes) |*row, plane| {
            if (count == GROUP) row.* = plane[i..][0..GROUP].* else @memcpy(row[0..count], plane[i..][0..count]);
        }
        const joined: [GROUP]T = @bitCast(interleave(@sizeOf(T), &rows));
        var values: [GROUP]Value = undefined;
        inline for (&values, joined) |*value, bits| switch (change) {
            .none => value.* = bits,
            .differences => {
                last +%= bits;
                value.* = last;
            },
            .decimals => value.* = arrays.nextDecimal(&last, bits, power),
        };
        const bytes: *const [GROUP * @sizeOf(Value)]u8 = @ptrCast(&values);
        const place = out[i * @sizeOf(Value) ..];
        if (count == GROUP) place[0..bytes.len].* = bytes.* else @memcpy(place, bytes[0..place.len]);
    }
}

inline fn interleave(comptime count: usize, rows: *const [count][GROUP]u8) @Vector(GROUP * count, u8) {
    if (count == 1) return rows[0];
    const Half = std.meta.Int(.unsigned, 8 * count / 2);
    const low: @Vector(GROUP, Half) = @bitCast(interleave(count / 2, rows[0 .. count / 2]));
    const high: @Vector(GROUP, Half) = @bitCast(interleave(count / 2, rows[count / 2 ..]));
    const order = comptime blk: {
        var indices: [2 * GROUP]i32 = undefined;
        for (0..GROUP) |k| indices[2 * k ..][0..2].* = .{ k, ~@as(i32, k) };
        break :blk indices;
    };
    return @bitCast(@shuffle(Half, low, high, order));
}

// --- Tests ---

fn testDocument(allocator: std.mem.Allocator, spectra: usize) ![]u8 {
    var document: std.Io.Writer.Allocating = .init(allocator);
    errdefer document.deinit();
    const out = &document.writer;
    try out.writeAll("<?xml version=\"1.0\"?>\n<mzML><run><spectrumList count=\"0\">\n");
    var prng = std.Random.DefaultPrng.init(64);
    const random = prng.random();
    const Shape = struct { type: []const u8, compression: []const u8 };
    const shapes = [_]Shape{
        .{ .type = "MS:1000523", .compression = "MS:1000576" },
        .{ .type = "MS:1000521", .compression = "MS:1000576" },
        .{ .type = "MS:1000523", .compression = "MS:1000574" },
    };
    for (0..spectra) |s| {
        const time = @as(f64, @floatFromInt(s)) * 0.37;
        try out.print("<spectrum index=\"{d}\" id=\"scan={d}\">\n", .{ s, s + 1 });
        try out.print("<cvParam accession=\"MS:1000016\" value=\"{d:.6}\"/>\n", .{time});
        for (shapes, 0..) |shape, k| {
            const count = 50 + (s * 7 + k * 13) % 250;
            var values: [300]f64 = undefined;
            for (&values, 0..) |*value, i| value.* = 100 + @as(f64, @floatFromInt(i)) * 0.25 + @as(f64, @floatFromInt(s % 3)) * 0.001;
            const bytes = std.mem.sliceAsBytes(&values)[0..if (k == 0) 8 * count else 4 * count];
            if (k == 1) for (std.mem.bytesAsSlice(f32, bytes)) |*value| {
                value.* = @floatFromInt(random.uintLessThan(u32, 100_000));
            };
            if (k == 2) random.bytes(bytes);
            try out.print("<binaryDataArray><cvParam accession=\"{s}\"/><cvParam accession=\"{s}\"/>", .{ shape.type, shape.compression });
            try out.print("<binary>{b64}</binary></binaryDataArray>\n", .{bytes});
        }
        const spaced = "<binaryDataArray><binary>\n  QUJD\n</binary></binaryDataArray>";
        if (s % 5 == 0) try out.writeAll(spaced ++ "<binaryDataArray><binary></binary></binaryDataArray>\n");
        try out.writeAll("</spectrum>\n");
    }
    try out.writeAll("</spectrumList></run></mzML>\n\x01\x02\x03<binary>QUJD");
    return document.toOwnedSlice();
}

fn testEncode(allocator: std.mem.Allocator, document: []const u8, archive: *std.Io.Writer.Allocating) !void {
    archive.clearRetainingCapacity();
    var encoder: Encoder = try .init(allocator, &archive.writer);
    defer encoder.deinit();
    try encoder.writer.writeAll(document);
    try encoder.finish();
    try std.testing.expectEqual(document.len, encoder.len);
}

fn testDecode(allocator: std.mem.Allocator, archive: []const u8, document: *std.Io.Writer.Allocating, max_len: u64) !u64 {
    var source: std.Io.Reader = .fixed(archive);
    document.clearRetainingCapacity();
    try document.ensureUnusedCapacity(4096);
    return decode(allocator, &source, &document.writer, max_len);
}

const Limited = std.heap.DebugAllocator(.{ .enable_memory_limit = true });

fn expectRoundTrip(memory: usize, document: []const u8, archive: *std.Io.Writer.Allocating) !void {
    var limited: Limited = .{ .requested_memory_limit = memory };
    defer std.testing.expectEqual(.ok, limited.deinit()) catch @panic("leak");
    try testEncode(limited.allocator(), document, archive);
    var restored: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer restored.deinit();
    try std.testing.expectEqual(document.len, try testDecode(limited.allocator(), archive.written(), &restored, document.len));
    try std.testing.expectEqualStrings(document, restored.written());
    if (document.len == 0) return;
    const too_long = testDecode(limited.allocator(), archive.written(), &restored, document.len - 1);
    try std.testing.expectError(error.DamagedArchive, too_long);
}

test "[property] - [exact mode]: files come back, whatever they hold" {
    const allocator = std.testing.allocator;
    var archive: std.Io.Writer.Allocating = .init(allocator);
    defer archive.deinit();
    for ([_]usize{ 0, 1, 40, 700 }) |spectra| {
        const document = try testDocument(allocator, spectra);
        defer allocator.free(document);
        try expectRoundTrip(8 << 20, document, &archive);
    }
    for ([_][]const u8{ "", "<binary>", "<binary>AAAA</binary", "<binary><a/></binary>", "\x00\xff<binary>AB==</binary>" }) |document| {
        try expectRoundTrip(2 << 20, document, &archive);
    }
}

test "[regression] - [exact mode]: text without an array ends its blocks, and takes little memory" {
    const allocator = std.testing.allocator;
    var archive: std.Io.Writer.Allocating = .init(allocator);
    defer archive.deinit();
    const document = try allocator.alloc(u8, 3 << 20);
    defer allocator.free(document);
    for ([_][]const u8{ "<offset idRef=\"scan=123\">4567</offset>\n", "no tag in 0.125 of this text " }) |line| {
        for (document, 0..) |*byte, i| byte.* = line[i % line.len];
        try expectRoundTrip(6 << 20, document, &archive);
        var blocks: usize = 0;
        var at: usize = 0;
        while (archive.written()[at] == BLOCK_RECORD) : (blocks += 1) {
            at += 21 + std.mem.readInt(u32, archive.written()[at + 17 ..][0..4], .little);
        }
        try std.testing.expect(blocks >= document.len / (BLOCK_BYTES + 2 * TEXT_SLACK));
    }
}

test "[property] - [exact mode]: an array longer than a piece is coded as values, after a short one of its kind" {
    const allocator = std.testing.allocator;
    var archive: std.Io.Writer.Allocating = .init(allocator);
    defer archive.deinit();
    const values = try allocator.alloc(f64, 2 * MAX_ARRAY_BYTES / 8 + 1);
    defer allocator.free(values);
    for (values, 0..) |*value, i| value.* = 400 + @as(f64, @floatFromInt(i % 9973)) * 0.0137;
    for ([_]usize{ MAX_ARRAY_BYTES, 8 * values.len }) |len| {
        const terms = "<binaryDataArray><cvParam accession=\"MS:1000523\"/><cvParam accession=\"MS:1000576\"/>";
        const bytes = std.mem.sliceAsBytes(values);
        const element = terms ++ "<binary>{b64}</binary>";
        const document = try std.fmt.allocPrint(allocator, element ++ element ++ "\n", .{ bytes[8 * 9000 .. 8 * 10_500], bytes[0..len] });
        defer allocator.free(document);
        try expectRoundTrip(32 << 20, document, &archive);
        try std.testing.expect(archive.written().len * 2 < len);
    }
}

fn appendBlock(allocator: std.mem.Allocator, archive: *std.ArrayList(u8), sections: [4][]const u8) !void {
    var encoder: chunks.Encoder = try .init(allocator);
    defer encoder.deinit();
    const deflated = try encoder.deflateSections(&sections);
    try archive.append(allocator, BLOCK_RECORD);
    for ([_]usize{ sections[0].len, sections[1].len, sections[2].len, sections[3].len, deflated.len }) |len| {
        try archive.appendSlice(allocator, &std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(len))));
    }
    try archive.appendSlice(allocator, deflated);
}

fn runsSection(allocator: std.mem.Allocator, fresh: u8, count: usize, len: usize) ![]u8 {
    var section: std.ArrayList(u8) = .empty;
    errdefer section.deinit(allocator);
    try section.append(allocator, fresh);
    try text.putVarint(allocator, &section, count);
    for (0..count) |_| {
        try text.putVarint(allocator, &section, len);
        try section.appendNTimes(allocator, ' ', len);
    }
    return section.toOwnedSlice(allocator);
}

fn decodeCrafted(allocator: std.mem.Allocator, blocks: *std.ArrayList(u8)) !u64 {
    var limited: Limited = .{ .requested_memory_limit = 12 << 20 };
    defer std.testing.expectEqual(.ok, limited.deinit()) catch @panic("leak");
    try blocks.append(allocator, END_RECORD);
    defer blocks.clearRetainingCapacity();
    var restored: std.Io.Writer.Allocating = .init(allocator);
    defer restored.deinit();
    return testDecode(limited.allocator(), blocks.items, &restored, std.math.maxInt(u64));
}

fn expectLength(expected: ?usize, got: anyerror!u64) !void {
    if (expected) |len| try std.testing.expectEqual(len, try got) else try std.testing.expectError(error.DamagedArchive, got);
}

test "[failure] - [exact mode]: refuses a block or a dictionary past the limits, before it allocates" {
    const allocator = std.testing.allocator;
    const stop = [_]u8{ 0, 0 };
    var archive: std.ArrayList(u8) = .empty;
    defer archive.deinit(allocator);

    for ([_]usize{ text.MAX_RUNS, text.MAX_RUNS + 1 }) |count| {
        const runs = try runsSection(allocator, 1, count, 0);
        defer allocator.free(runs);
        try appendBlock(allocator, &archive, .{ runs, &stop, "", &.{0} });
        try expectLength(if (count <= text.MAX_RUNS) 0 else null, decodeCrafted(allocator, &archive));
    }
    for ([_]usize{ text.MAX_RUN_BYTES, text.MAX_RUN_BYTES + 1 }) |len| {
        const runs = try runsSection(allocator, 1, 1, len);
        defer allocator.free(runs);
        try appendBlock(allocator, &archive, .{ runs, &stop, "", &.{0} });
        try appendBlock(allocator, &archive, .{ &.{ 0, 0 }, &stop, "", &.{0} });
        try expectLength(if (len <= text.MAX_RUN_BYTES) 2 * len else null, decodeCrafted(allocator, &archive));
    }
    for ([_]usize{ text.MAX_COLUMNS, text.MAX_COLUMNS + 1 }) |count| {
        var sequence: std.ArrayList(u8) = .empty;
        defer sequence.deinit(allocator);
        var columns: std.ArrayList(u8) = .empty;
        defer columns.deinit(allocator);
        try text.putVarint(allocator, &columns, count);
        try columns.appendNTimes(allocator, 1, 2 * count);
        try columns.appendNTimes(allocator, 0, count);
        for (0..count) |slot| {
            try sequence.append(allocator, 0);
            try text.putVarint(allocator, &sequence, 2 + slot);
        }
        try sequence.appendSlice(allocator, &stop);
        try appendBlock(allocator, &archive, .{ &.{ 1, 1, 0 }, sequence.items, "", columns.items });
        try expectLength(if (count <= text.MAX_COLUMNS) count else null, decodeCrafted(allocator, &archive));
    }
    for ([_][5]u32{ .{ MAX_SECTION_BYTES, 2, 0, 1, 64 << 10 }, .{ 3, 2, 0, 1, MAX_SECTION_BYTES + 1 }, .{ 0, 0, 0, 0, 64 << 10 } }) |lens| {
        try archive.append(allocator, BLOCK_RECORD);
        for (lens) |len| try archive.appendSlice(allocator, &std.mem.toBytes(std.mem.nativeToLittle(u32, len)));
        try archive.appendNTimes(allocator, 0, 64 << 10);
        try std.testing.expectError(error.DamagedArchive, decodeCrafted(allocator, &archive));
    }
    for ([_]Mark{
        .{ .array = .{ .kind = .generic, .len = MAX_ARRAY_BYTES + 8 } },
        .{ .array = .{ .kind = .plain64, .len = 12 } },
        .{ .array = .{ .kind = .plain32, .len = 8, .scale = 1 } },
        .{ .array = .{ .kind = .decimal64, .len = 8, .scale = 10 } },
        .{ .repeat = 1 },
        .{ .repeat = 0 },
    }) |mark| {
        var marks: std.ArrayList(u8) = .empty;
        defer marks.deinit(allocator);
        try mark.append(allocator, &marks);
        try appendBlock(allocator, &archive, .{ &.{ 1, 1, 0 }, &.{ 0, 1, 0, 0 }, marks.items, &.{0} });
        try std.testing.expectError(error.DamagedArchive, decodeCrafted(allocator, &archive));
    }
    try appendBlock(allocator, &archive, .{ &.{ 0, 1, 0 }, &stop, "", &.{0} });
    try std.testing.expectError(error.DamagedArchive, decodeCrafted(allocator, &archive));

    for ([_][2][]const u8{ .{ &.{ 0, 0, 0 }, "" }, .{ &stop, &.{0} } }) |left_over| {
        try appendBlock(allocator, &archive, .{ &.{ 1, 1, 0 }, left_over[0], left_over[1], &.{0} });
        try std.testing.expectError(error.DamagedArchive, decodeCrafted(allocator, &archive));
    }
}

test "[failure] - [exact mode]: refuses a chunk that is too long, or holds more than its arrays" {
    const allocator = std.testing.allocator;
    var archive: std.ArrayList(u8) = .empty;
    defer archive.deinit(allocator);
    var encoder: chunks.Encoder = try .init(allocator);
    defer encoder.deinit();
    const array: [4][]const u8 = .{ &.{ 1, 1, 0 }, &.{ 0, 1, 0, 0 }, &.{ 0x80, 0x20 }, &.{0} };
    for ([_]usize{ 8, 9 }) |len| {
        var tables: chunks.StreamTables = .{};
        try appendBlock(allocator, &archive, array);
        try archive.append(allocator, 1);
        try encoder.encode(&archive, 0, &tables, "a chunk of bytes"[0..len]);
        try expectLength(if (len == 8) arrays.base64Length(8) else null, decodeCrafted(allocator, &archive));
    }
    for ([_][2]u32{ .{ 0, 8 }, .{ 0xffff_ffff, 8 }, .{ 8, 0xffff_ffff } }) |lens| {
        try appendBlock(allocator, &archive, array);
        try archive.appendSlice(allocator, &.{ 1, @intFromEnum(chunks.Tag.deflate) });
        for (lens) |len| try archive.appendSlice(allocator, &std.mem.toBytes(std.mem.nativeToLittle(u32, len)));
        try archive.appendNTimes(allocator, 0, 8);
        try std.testing.expectError(error.DamagedArchive, decodeCrafted(allocator, &archive));
    }
}

test "[unit] - [exact mode]: the terms of an array give its width, also when they come in pieces" {
    const Case = struct { pieces: []const []const u8, width: arrays.Width };
    for ([_]Case{
        .{ .pieces = &.{"<spectrum><cvParam accession=\"MS:1000576\"/>"}, .width = .unknown },
        .{ .pieces = &.{"<binaryDataArray><cvParam accession=\"MS:1000523\"/><cvParam accession=\"MS:1000576\"/>"}, .width = .w64 },
        .{ .pieces = &.{ "<binaryDataArray><cvParam accession=\"MS:1000576\"/>", "<cvParam accession=\"MS:1000521\"/>" }, .width = .w32 },
        .{ .pieces = &.{"<binaryDataArray><cvParam accession=\"MS:1000523\"/><cvParam accession=\"MS:1000574\"/>"}, .width = .compressed },
        .{ .pieces = &.{
            "<binaryDataArray><cvParam accession=\"MS:1000576\"/><cvParam accession=\"MS:1000523\"/>",
            "<binaryDataArray>MS:10005",
        }, .width = .compressed },
    }) |case| {
        var declared: Declared = .{};
        for (case.pieces) |piece| declared.read(piece);
        try std.testing.expectEqual(case.width, declared.width());
    }
}

test "[regression] - [exact mode]: an array is found where its tag is split between two reads" {
    const allocator = std.testing.allocator;
    var archive: std.Io.Writer.Allocating = .init(allocator);
    defer archive.deinit();
    var values: [30_000]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(67);
    prng.random().bytes(&values);
    const before = try allocator.alloc(u8, READ_BYTES);
    defer allocator.free(before);
    @memset(before, 'x');
    for (0..OPEN_TAG.len + 1) |split| {
        const document = try std.fmt.allocPrint(allocator, "{s}<binary>{b64}</binary>", .{ before[split..], &values });
        defer allocator.free(document);
        try expectRoundTrip(8 << 20, document, &archive);
        try std.testing.expect(archive.written().len < values.len + 1000);
    }
}

test "[property] - [exact mode]: the search finds what indexOf finds" {
    var prng = std.Random.DefaultPrng.init(56);
    const random = prng.random();
    var bytes: [3000]u8 = undefined;
    for (&bytes) |*byte| byte.* = OPEN_TAG[random.uintLessThan(usize, OPEN_TAG.len)];
    for (0..200) |round| {
        if (round % 3 == 0) bytes[random.uintLessThan(usize, bytes.len - 8)..][0..8].* = OPEN_TAG.*;
        const from = random.uintLessThan(usize, bytes.len);
        try std.testing.expectEqual(std.mem.indexOfPos(u8, &bytes, from, OPEN_TAG), find(&bytes, from, OPEN_TAG));
    }
}

test "[fuzz] - [exact mode]: a damaged archive is refused, or gives a file the checksum refuses" {
    const allocator = std.testing.allocator;
    const document = try testDocument(allocator, 60);
    defer allocator.free(document);
    var archive: std.Io.Writer.Allocating = .init(allocator);
    defer archive.deinit();
    try testEncode(allocator, document, &archive);
    const good = archive.written();
    const bad = try allocator.alloc(u8, good.len + 1);
    defer allocator.free(bad);
    var restored: std.Io.Writer.Allocating = .init(allocator);
    defer restored.deinit();
    var prng = std.Random.DefaultPrng.init(65);
    const random = prng.random();
    for (0..300) |round| {
        @memcpy(bad[0..good.len], good);
        bad[good.len] = 0;
        var len = good.len;
        switch (round % 3) {
            0 => len = random.uintLessThan(usize, good.len),
            1 => for (0..1 + random.uintLessThan(usize, 4)) |_| {
                bad[random.uintLessThan(usize, good.len)] = random.int(u8);
            },
            else => len += 1,
        }
        if (testDecode(allocator, bad[0..len], &restored, 1 << 24)) |_| {
            try std.testing.expectEqual(1, round % 3);
        } else |err| try std.testing.expectEqual(error.DamagedArchive, err);
    }
}
