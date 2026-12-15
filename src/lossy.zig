//! The lossy mode: an mzML document with rounded peaks, stored by the exact mode.
//!
//! In the spectra an intensity keeps its first 12 binary digits, and a 64-bit m/z goes to the
//! nearest 0.000002 unless its whole array holds 32-bit values. Every other value stays as it is.
//!
//! zlib would hide the values of an array from the exact mode. Such an array is stored without it,
//! and the `Restorer` compresses it again. Its length changes by that, and so do the index and the
//! checksum of the file. Where the `Restorer` has something to write, the stored document has a
//! `Mark`, a control byte that no XML document can hold.

const std = @import("std");
const zmz = @import("zmz");
const arrays = @import("arrays.zig");
const blocks = @import("blocks.zig");

const mzml = zmz.mzml;
const Kind = mzml.model.Kind;
const Term = mzml.model.Terms;

const MZ_STEPS = 500_000;
const INTENSITY_DIGITS = 12;
const MAX_ARRAY_BYTES = 8 << 20;
const MAX_HELD_BYTES = 64 << 10;
const MAX_RECORDS = 1 << 23;
const MAX_INDENTATION = 64;
const FIRST_NO_MARK = 8;

const Mark = enum(u8) {
    record = 1,
    zlib_array = blocks.VALUES_MARK,
    record_offset = 3,
    index = 4,
    index_offset = 5,
    checksum = 6,
};

fn nextMark(bytes: []const u8) usize {
    const V = @Vector(32, u8);
    var i: usize = 0;
    while (i + 32 <= bytes.len) : (i += 32) {
        const marks: u32 = @bitCast(@as(V, bytes[i..][0..32].*) < @as(V, @splat(FIRST_NO_MARK)));
        if (marks != 0) return i + @ctz(marks);
    }
    while (i < bytes.len and bytes[i] >= FIRST_NO_MARK) i += 1;
    return i;
}

fn roundMz(value: f64) f64 {
    return if (@abs(value) < 1e9) @round(value * MZ_STEPS) / MZ_STEPS else value;
}

fn roundIntensity(comptime T: type, value: T) T {
    if (!std.math.isNormal(value)) return value;
    const Bits = std.meta.Int(.unsigned, @bitSizeOf(T));
    const dropped = std.math.floatMantissaBits(T) - (INTENSITY_DIGITS - 1);
    const bits: Bits = @bitCast(value);
    const rounded: T = @bitCast((bits +% (1 << (dropped - 1))) >> dropped << dropped);
    return if (std.math.isFinite(rounded)) rounded else value;
}

fn isNarrow(values: []const f64) bool {
    for (values) |value| if (@as(f32, @floatCast(value)) != value) return false;
    return true;
}

// --- Encode ---

pub const Report = struct {
    changed: u64 = 0,
    kept: u64 = 0,
    failure: ?mzml.Diagnostic = null,
    in_output: bool = false,

    pub fn ofOutput(self: *Report, err: anytype) @TypeOf(err) {
        self.in_output = true;
        return err;
    }
};

pub fn writeRounded(allocator: std.mem.Allocator, io: std.Io, file: std.Io.File, out: *std.Io.Writer, report: *Report) !u64 {
    var buffer: [64 * 1024]u8 = undefined;
    var input = file.reader(io, &buffer);
    var events: mzml.Events = try .init(allocator, &input.interface, .{});
    defer events.deinit();
    errdefer report.failure = events.diagnostic();
    var rounder: Rounder = .{
        .allocator = allocator,
        .io = io,
        .file = file,
        .out = out,
        .report = report,
        .decoded = .init(allocator, .{ .array_bytes = MAX_ARRAY_BYTES, .record_array_bytes = MAX_ARRAY_BYTES }),
    };
    defer rounder.deinit();
    rounder.run(&events) catch |err| return if (err == error.ReadFailed) input.err orelse err else err;
    const len = try file.length(io);
    try rounder.copyTo(len);
    return len;
}

const Span = struct { start: u64, end: u64 };

const Terms = struct {
    mz: bool = false,
    intensity: bool = false,
    primitive: ?@FieldType(mzml.model.Encoding, "primitive") = null,
    pipeline: ?@FieldType(mzml.model.Encoding, "pipeline") = null,

    fn add(self: *Terms, accession: []const u8) void {
        if (std.mem.eql(u8, accession, Term.MZ_ARRAY.raw)) self.mz = true;
        if (std.mem.eql(u8, accession, Term.INTENSITY_ARRAY.raw)) self.intensity = true;
        switch (mzml.model.encodingTerm(accession) orelse return) {
            .primitive => |primitive| self.primitive = primitive,
            .compression => |pipeline| self.pipeline = pipeline,
            .unsupported => {},
        }
    }

    fn addAll(self: *Terms, group: Terms) void {
        self.mz = self.mz or group.mz;
        self.intensity = self.intensity or group.intensity;
        self.primitive = group.primitive orelse self.primitive;
        self.pipeline = group.pipeline orelse self.pipeline;
    }
};

const Array = struct { length: ?usize, digits: ?Span, terms: Terms = .{} };

const Rounder = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    out: *std.Io.Writer,
    report: *Report,
    decoded: mzml.DecodedArrays,
    rounded: std.ArrayList(u8) = .empty,
    groups: std.StringHashMapUnmanaged(Terms) = .empty,
    records: std.ArrayList(u64) = .empty,
    index: ?u64 = null,
    copied: u64 = 0,
    window: [MAX_HELD_BYTES]u8 = undefined,
    in_window: Span = .{ .start = 0, .end = 0 },

    fn deinit(self: *Rounder) void {
        self.decoded.deinit();
        self.rounded.deinit(self.allocator);
        var names = self.groups.keyIterator();
        while (names.next()) |name| self.allocator.free(name.*);
        self.groups.deinit(self.allocator);
        self.records.deinit(self.allocator);
    }

    fn sourceAt(self: *Rounder, start: u64, wanted: usize) ![]const u8 {
        if (start < self.in_window.start or start + wanted > self.in_window.end) {
            const len = try self.file.readPositionalAll(self.io, &self.window, start);
            self.in_window = .{ .start = start, .end = start + len };
            if (len < wanted) return error.UnexpectedEndOfFile;
        }
        return self.window[@intCast(start - self.in_window.start)..@intCast(self.in_window.end - self.in_window.start)];
    }

    fn copyTo(self: *Rounder, end: u64) !void {
        while (self.copied < end) {
            const source = try self.sourceAt(self.copied, 1);
            const part = source[0..@intCast(@min(source.len, end - self.copied))];
            if (nextMark(part) != part.len) return error.UnsupportedEncoding;
            try self.out.writeAll(part);
            self.copied += part.len;
        }
    }

    fn replace(self: *Rounder, span: Span, mark: Mark) !void {
        try self.copyTo(span.start);
        try self.out.writeByte(@intFromEnum(mark));
        self.copied = span.end;
    }

    fn run(self: *Rounder, events: *mzml.Events) !void {
        var is_mzml = false;
        var in_spectrum = false;
        var default_length: ?usize = null;
        var group: ?*Terms = null;
        var array: ?Array = null;
        var open: ?Kind = null;
        while (try events.next()) |event| switch (event.data) {
            .start_element => |element| {
                const kind = mzml.Events.kindOf(element.name);
                is_mzml = is_mzml or kind == .mzml or kind == .indexed_mzml;
                if (!is_mzml) return error.NotMzml;
                const here: Span = .{ .start = event.span.start, .end = event.span.start };
                open = kind;
                switch (kind orelse {
                    const terms = if (array) |*open_array| &open_array.terms else group orelse continue;
                    if (std.mem.eql(u8, element.name.expanded.local, "cvParam")) {
                        if (element.attribute(null, "accession")) |accession| terms.add(accession.value);
                    } else if (std.mem.eql(u8, element.name.expanded.local, "referenceableParamGroupRef")) {
                        const name = element.attribute(null, "ref") orelse continue;
                        terms.addAll(self.groups.get(name.value) orelse continue);
                    }
                    continue;
                }) {
                    .spectrum, .chromatogram => {
                        try self.replace(here, .record);
                        if (self.records.items.len == MAX_RECORDS) return error.TooManyRecords;
                        try self.records.append(self.allocator, here.start);
                        in_spectrum = kind == .spectrum;
                        default_length = numberOf(element, "defaultArrayLength");
                    },
                    .referenceable_param_group => group = try self.addGroup(element.attribute(null, "id") orelse continue),
                    .binary_data_array => array = .{
                        .length = numberOf(element, "arrayLength") orelse default_length,
                        .digits = if (element.attribute(null, "encodedLength")) |length| try self.digitsOf(length, event.span.end) else null,
                    },
                    .binary => if (array) |open_array| {
                        const plain_tag = event.span.end - event.span.start == blocks.OPEN_TAG.len and !element.empty_element_syntax;
                        const stored = plain_tag and try self.storeValues(events, open_array, in_spectrum);
                        if (stored) self.report.changed += 1 else self.report.kept += 1;
                    },
                    .index_list => {
                        try self.replace(here, .index);
                        self.index = here.start;
                    },
                    else => {},
                }
            },
            .end_element => |element| {
                open = null;
                switch (mzml.Events.kindOf(element.name) orelse continue) {
                    .spectrum, .chromatogram => in_spectrum = false,
                    .referenceable_param_group => group = null,
                    .binary_data_array => array = null,
                    else => {},
                }
            },
            .text => |text| if (event.span.end - event.span.start == text.bytes.len) {
                const word = std.mem.trim(u8, text.bytes, " \t\r\n");
                const start = event.span.start + (std.mem.indexOf(u8, text.bytes, word) orelse 0);
                try self.replaceDerived(open orelse continue, word, .{ .start = start, .end = start + word.len });
            },
        };
    }

    fn numberOf(element: mzml.Events.StartElement, name: []const u8) ?usize {
        const attribute = element.attribute(null, name) orelse return null;
        return std.fmt.parseInt(usize, attribute.value, 10) catch null;
    }

    fn digitsOf(self: *Rounder, attribute: mzml.Events.Attribute, tag_end: u64) !?Span {
        if (tag_end - attribute.offset > self.window.len) return null;
        const source = try self.sourceAt(attribute.offset, @intCast(tag_end - attribute.offset));
        const quote = std.mem.indexOfAny(u8, source, "\"'") orelse return null;
        const value = source[quote + 1 ..];
        if (attribute.value.len == 0 or std.mem.indexOfNone(u8, attribute.value, "0123456789") != null) return null;
        if (!std.mem.startsWith(u8, value, attribute.value)) return null;
        const start = attribute.offset + quote + 1;
        return .{ .start = start, .end = start + attribute.value.len };
    }

    fn addGroup(self: *Rounder, id: mzml.Events.Attribute) !*Terms {
        const entry = try self.groups.getOrPut(self.allocator, id.value);
        if (!entry.found_existing) {
            errdefer self.groups.removeByPtr(entry.key_ptr);
            entry.key_ptr.* = try self.allocator.dupe(u8, id.value);
            entry.value_ptr.* = .{};
        }
        return entry.value_ptr;
    }

    fn storeValues(self: *Rounder, events: *mzml.Events, array: Array, in_spectrum: bool) !bool {
        const encoding: mzml.model.Encoding = .{
            .primitive = array.terms.primitive orelse return false,
            .pipeline = array.terms.pipeline orelse return false,
        };
        const rounds = in_spectrum and array.terms.mz != array.terms.intensity;
        const length = array.length orelse return false;
        switch (encoding.pipeline) {
            .none => if (!rounds) return false,
            .zlib => if (array.digits == null) return false,
            else => return false,
        }
        var text: ArrayText = .{ .events = events };
        const values = self.decoded.decodeArrayText(encoding, length, &text) catch |err|
            return if (events.diagnostic() != null) err else false;
        const span = text.span orelse return false;
        const bytes = switch (values) {
            .float64 => |items| if (!rounds or (array.terms.mz and isNarrow(items)))
                std.mem.sliceAsBytes(items)
            else
                try self.roundAll(f64, items, array.terms.mz),
            .float32 => |items| if (!rounds or array.terms.mz)
                std.mem.sliceAsBytes(items)
            else
                try self.roundAll(f32, items, false),
            inline else => |items| std.mem.sliceAsBytes(items),
        };
        if (!text.plain) return false;
        if (encoding.pipeline == .zlib) {
            const digits = array.digits.?;
            try self.copyTo(digits.start);
            if (!try self.isNextArray(digits.end, span.start)) return false;
            try self.replace(digits, .zlib_array);
        } else if (span.end - span.start != arrays.base64Length(bytes.len)) return false;
        try self.copyTo(span.start);
        try arrays.writeBase64(self.out, bytes);
        self.copied = span.end;
        return true;
    }

    fn isNextArray(self: *Rounder, from: u64, start: u64) !bool {
        if (start - from > MAX_HELD_BYTES) return false;
        const len: usize = @intCast(start - from);
        const tags = (try self.sourceAt(from, len))[0..len];
        return std.mem.indexOf(u8, tags, blocks.OPEN_TAG) == len - blocks.OPEN_TAG.len;
    }

    fn roundAll(self: *Rounder, comptime T: type, values: []const T, is_mz: bool) ![]const u8 {
        try self.rounded.resize(self.allocator, values.len * @sizeOf(T));
        for (std.mem.bytesAsSlice(T, self.rounded.items), values) |*rounded, value| {
            rounded.* = if (T == f64 and is_mz) roundMz(value) else roundIntensity(T, value);
        }
        return self.rounded.items;
    }

    fn replaceDerived(self: *Rounder, open: Kind, word: []const u8, span: Span) !void {
        switch (open) {
            .file_checksum => if (word.len == 40) try self.replace(span, .checksum),
            .index_list_offset => {
                const offset = std.fmt.parseInt(u64, word, 10) catch return;
                if (isBefore(offset, self.index orelse return)) try self.replace(span, .index_offset);
            },
            .offset => {
                const offset = std.fmt.parseInt(u64, word, 10) catch return;
                const record = std.sort.lowerBound(u64, self.records.items, offset, struct {
                    fn order(wanted: u64, start: u64) std.math.Order {
                        return std.math.order(wanted, start);
                    }
                }.order);
                if (record == self.records.items.len or !isBefore(offset, self.records.items[record])) return;
                try self.replace(span, .record_offset);
                try self.out.print("{d}", .{record});
            },
            else => {},
        }
    }

    fn isBefore(offset: u64, start: u64) bool {
        return offset <= start and start - offset <= MAX_INDENTATION;
    }
};

const ArrayText = struct {
    events: *mzml.Events,
    span: ?Span = null,
    plain: bool = true,

    pub fn next(self: *ArrayText) !?[]const u8 {
        const event = (try self.events.next()) orelse return null;
        const text = switch (event.data) {
            .text => |text| text,
            .start_element => return error.UnexpectedElement,
            .end_element => return null,
        };
        const before = self.span orelse Span{ .start = event.span.start, .end = event.span.start };
        self.plain = self.plain and before.end == event.span.start and event.span.end - event.span.start == text.bytes.len;
        self.span = .{ .start = before.start, .end = event.span.end };
        return text.bytes;
    }
};

// --- Decode ---

pub const Restorer = struct {
    allocator: std.mem.Allocator,
    out: *std.Io.Writer,
    writer: std.Io.Writer,
    len: u64 = 0,
    sha1: zmz.sha1.Sha1 = .{},
    state: enum { text, tags_before_array, array, record_number } = .text,
    records: std.ArrayList(u64) = .empty,
    record: usize = 0,
    index: ?u64 = null,
    held: std.ArrayList(u8) = .empty,
    array_start: usize = 0,
    compressor: zmz.zlib.Compressor,
    values: std.ArrayList(u8) = .empty,
    failure: ?anyerror = null,

    pub fn init(allocator: std.mem.Allocator, out: *std.Io.Writer, buffer: []u8) !Restorer {
        return .{
            .allocator = allocator,
            .out = out,
            .writer = .{ .buffer = buffer, .vtable = &.{ .drain = drain } },
            .compressor = try .init(allocator, .fast),
        };
    }

    pub fn deinit(self: *Restorer) void {
        self.records.deinit(self.allocator);
        self.held.deinit(self.allocator);
        self.compressor.deinit();
        self.values.deinit(self.allocator);
    }

    pub fn finish(self: *Restorer) !void {
        try self.writer.flush();
        if (self.state != .text) return error.DamagedArchive;
    }

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Restorer = @alignCast(@fieldParentPtr("writer", writer));
        self.restoreAll(data, splat) catch |err| {
            self.failure = err;
            return error.WriteFailed;
        };
        return std.Io.Writer.countSplat(data, splat);
    }

    fn restoreAll(self: *Restorer, data: []const []const u8, splat: usize) !void {
        try self.restore(self.writer.buffered());
        self.writer.end = 0;
        for (data[0 .. data.len - 1]) |bytes| try self.restore(bytes);
        for (0..splat) |_| try self.restore(data[data.len - 1]);
    }

    fn restore(self: *Restorer, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len > 0) switch (self.state) {
            .text => {
                const end = nextMark(rest);
                try self.write(rest[0..end]);
                if (end == rest.len) return;
                const mark = std.enums.fromInt(Mark, rest[end]) orelse return error.DamagedArchive;
                rest = rest[end + 1 ..];
                switch (mark) {
                    .record => {
                        if (self.records.items.len == MAX_RECORDS) return error.DamagedArchive;
                        try self.records.append(self.allocator, self.len);
                    },
                    .zlib_array => {
                        self.held.clearRetainingCapacity();
                        self.state = .tags_before_array;
                    },
                    .record_offset => {
                        self.record = 0;
                        self.state = .record_number;
                    },
                    .index => self.index = self.len,
                    .index_offset => try self.writeNumber(self.index orelse return error.DamagedArchive),
                    .checksum => {
                        var sha1 = self.sha1;
                        try self.write(&std.fmt.bytesToHex(sha1.finalResult(), .lower));
                    },
                }
            },
            .tags_before_array => {
                const end = if (std.mem.indexOfScalar(u8, rest, '>')) |at| at + 1 else rest.len;
                if (self.held.items.len + end > MAX_HELD_BYTES) return error.DamagedArchive;
                try self.held.appendSlice(self.allocator, rest[0..end]);
                rest = rest[end..];
                if (!std.mem.endsWith(u8, self.held.items, blocks.OPEN_TAG)) continue;
                self.array_start = self.held.items.len;
                self.state = .array;
            },
            .array => {
                const end = std.mem.indexOfScalar(u8, rest, '<') orelse rest.len;
                if (self.held.items.len + end > MAX_HELD_BYTES + arrays.base64Length(MAX_ARRAY_BYTES)) return error.DamagedArchive;
                try self.held.appendSlice(self.allocator, rest[0..end]);
                rest = rest[end..];
                if (rest.len == 0) return;
                try self.writeArray();
                self.state = .text;
            },
            .record_number => {
                const digit = rest[0] -% '0';
                if (digit < 10) {
                    self.record = 10 * self.record + digit;
                    if (self.record > MAX_RECORDS) return error.DamagedArchive;
                    rest = rest[1..];
                    continue;
                }
                if (self.record >= self.records.items.len) return error.DamagedArchive;
                try self.writeNumber(self.records.items[self.record]);
                self.state = .text;
            },
        };
    }

    fn writeArray(self: *Restorer) !void {
        const text = self.held.items[self.array_start..];
        try self.values.resize(self.allocator, text.len / 4 * 3);
        const values = zmz.base64.decode(self.values.items, text) catch return error.DamagedArchive;
        self.held.shrinkRetainingCapacity(self.array_start);
        const room = try self.held.addManyAsSlice(self.allocator, zmz.zlib.compressBound(values.len));
        var deflated: []const u8 = try self.compressor.compress(room, values);
        try self.writeNumber(arrays.base64Length(deflated.len));
        try self.write(self.held.items[0..self.array_start]);
        while (deflated.len > 0) {
            var base64: [4096]u8 = undefined;
            const part = deflated[0..@min(deflated.len, base64.len / 4 * 3)];
            arrays.encodeBase64(base64[0..arrays.base64Length(part.len)], part);
            try self.write(base64[0..arrays.base64Length(part.len)]);
            deflated = deflated[part.len..];
        }
    }

    fn writeNumber(self: *Restorer, number: u64) !void {
        var buffer: [20]u8 = undefined;
        try self.write(std.fmt.bufPrint(&buffer, "{d}", .{number}) catch unreachable);
    }

    fn write(self: *Restorer, bytes: []const u8) !void {
        try self.out.writeAll(bytes);
        self.sha1.update(bytes);
        self.len += bytes.len;
    }
};

// --- Tests ---

fn testRestore(stored: []const u8, step: usize, out: *std.Io.Writer.Allocating) !void {
    var buffer: [64]u8 = undefined;
    out.clearRetainingCapacity();
    var restorer: Restorer = try .init(std.testing.allocator, &out.writer, &buffer);
    defer restorer.deinit();
    var at: usize = 0;
    while (at < stored.len) : (at += step) {
        restorer.writer.writeAll(stored[at..@min(at + step, stored.len)]) catch return restorer.failure.?;
    }
    restorer.finish() catch |err| return restorer.failure orelse err;
    try std.testing.expectEqual(out.written().len, restorer.len);
}

test "[unit] - [restoring]: writes what each mark stands for, however the document arrives" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const stored = "<a>\x01<s/>\x01<s/></a>\x04<i>\x030</i><i>\x031 </i><l>\x05</l><c>\x06</c><c>\x06</c>";
    const text = "<a><s/><s/></a><i>3</i><i>7 </i><l>15</l><c>";
    const first = std.fmt.bytesToHex(sha1Of(text), .lower);
    const second = std.fmt.bytesToHex(sha1Of(text ++ first ++ "</c><c>"), .lower);
    for ([_]usize{ 1, 7, stored.len }) |step| {
        try testRestore(stored, step, &out);
        try std.testing.expectEqualStrings(text ++ first ++ "</c><c>" ++ second ++ "</c>", out.written());
    }
}

fn sha1Of(bytes: []const u8) [20]u8 {
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(bytes, &digest, .{});
    return digest;
}

test "[failure] - [restoring]: refuses marks that stand for nothing" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    for ([_][]const u8{
        "\x00",
        "\x07",
        "\x05",
        "\x030 ",
        "\x01\x031 ",
        "\x01\x030",
        "\x01\x0399999999999999999999 ",
        "\x02<binary>",
        "\x02<binary>AAAA",
        "\x02<binary>AA*A<",
        "\x02</binary>",
    }) |stored| {
        try std.testing.expectError(error.DamagedArchive, testRestore(stored, 1, &out));
        try std.testing.expectError(error.DamagedArchive, testRestore(stored, stored.len, &out));
    }
}

test "[failure] - [restoring]: holds no more than an array may take" {
    var limited: std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = .{ .requested_memory_limit = 3 << 20 };
    defer std.testing.expectEqual(.ok, limited.deinit()) catch @panic("leak");
    var out: std.Io.Writer.Discarding = .init(&.{});
    var restorer: Restorer = try .init(limited.allocator(), &out.writer, &.{});
    defer restorer.deinit();
    const tags: [64 << 10]u8 = @splat('t');
    try restorer.writer.writeAll("\x02");
    for (0..64) |_| restorer.writer.writeAll(&tags) catch break;
    try std.testing.expectEqual(error.DamagedArchive, restorer.failure.?);
}

test "[edge] - [rounding]: keeps 12 binary digits, and what has none" {
    inline for (.{ f32, f64 }) |T| {
        for ([_]T{
            0,                    1,               4095,                     4096, 6000, 0.75, std.math.floatMin(T),
            std.math.floatMax(T), std.math.inf(T), std.math.floatTrueMin(T),
        }) |value| try std.testing.expectEqual(value, roundIntensity(T, value));
        try std.testing.expectEqual(4098, roundIntensity(T, 4097));
        try std.testing.expectEqual(-4098, roundIntensity(T, -4097));
        try std.testing.expectEqual(8192, roundIntensity(T, 8191));
    }
    try std.testing.expectEqual(100.123456, roundMz(100.1234567));
    try std.testing.expectEqual(1.5e9, roundMz(1.5e9));
}
