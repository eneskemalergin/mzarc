//! The text of the exact mode, which is all that is no array: a dictionary of runs, a sequence of
//! items, and columns of numbers.
//!
//! Every number leaves the text. Its column follows from the 40 bytes before it, with a mark for
//! each earlier number, so that numbers in the same place of a repeated pattern share one. What
//! stands between numbers and arrays is a run. An item names a run and what comes after it: the end
//! of the block, an array, or the next number of a column.
//!
//! A column holds its numbers as text, as differences of integers, or as binary floats and how to
//! print them. The encoder keeps what deflate makes smallest, and tries again every 16 blocks. What
//! the decoder hands out can be read `PADDING` bytes past its end.

const std = @import("std");
const zipir = @import("zipir");
const numbers = @import("numbers.zig");

const Compressor = zipir.deflate.Compressor;

pub const PADDING = 32;
pub const MAX_RUNS = 1 << 19;
pub const MAX_RUN_BYTES = 64 << 10;
pub const MAX_COLUMNS = 4096;

const CONTEXT = 40;
const NUMBER_MARK = 0x01;
const TRIAL_BLOCKS = 16;
const MAX_KEPT_BYTES = 4 << 20;
const ESCAPED = 0xff;

const Kind = enum(u8) { text = 0, integers = 1, floats = 2 };

const Bits = packed struct(u8) {
    planes: bool = false,
    differences: bool = false,
    wide: bool = false,
    _: u5 = 0,
};

pub fn putVarint(allocator: std.mem.Allocator, list: *std.ArrayList(u8), value: u64) !void {
    var rest = value;
    while (rest >= 0x80) : (rest >>= 7) try list.append(allocator, @as(u8, @truncate(rest)) | 0x80);
    try list.append(allocator, @intCast(rest));
}

pub inline fn getVarint(bytes: []const u8, at: *usize) !u64 {
    if (at.* < bytes.len and bytes[at.*] < 0x80) {
        defer at.* += 1;
        return bytes[at.*];
    }
    return getLongVarint(bytes, at);
}

fn getLongVarint(bytes: []const u8, at: *usize) !u64 {
    var value: u64 = 0;
    for (0..10) |k| {
        if (at.* == bytes.len) return error.InvalidText;
        const byte = bytes[at.*];
        at.* += 1;
        if (k == 9 and byte > 1) return error.InvalidText;
        value |= @as(u64, byte & 0x7f) << @intCast(7 * k);
        if (byte < 0x80) return value;
    }
    unreachable;
}

fn zigzag(difference: i64) u64 {
    return @bitCast((difference << 1) ^ (difference >> 63));
}

fn unzigzag(code: u64) i64 {
    return @bitCast((code >> 1) ^ (0 -% (code & 1)));
}

// --- Numbers in text ---

fn nextNumber(text: []const u8, from: usize) usize {
    const V = @Vector(32, u8);
    var i = from;
    while (i + 32 <= text.len) : (i += 32) {
        const bytes: V = text[i..][0..32].*;
        const digits: u32 = @bitCast(bytes -% @as(V, @splat('0')) < @as(V, @splat(10)));
        const signs: u32 = @bitCast(bytes == @as(V, @splat('-')));
        if (digits | signs != 0) return i + @ctz(digits | signs);
    }
    while (i < text.len and !std.ascii.isDigit(text[i]) and text[i] != '-') i += 1;
    return i;
}

fn digitsEnd(text: []const u8, from: usize) usize {
    var i = from;
    while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
    return i;
}

fn numberEnd(text: []const u8, start: usize) ?usize {
    const first = start + @intFromBool(text[start] == '-');
    var end = digitsEnd(text, first);
    if (end == first) return null;
    if (end < text.len and text[end] == '.') {
        const fraction = digitsEnd(text, end + 1);
        if (fraction > end + 1) end = fraction;
    }
    if (end < text.len and (text[end] == 'e' or text[end] == 'E')) {
        const signed = end + 1 < text.len and (text[end + 1] == '+' or text[end + 1] == '-');
        const digits = end + 1 + @intFromBool(signed);
        const exponent = digitsEnd(text, digits);
        if (exponent > digits) end = exponent;
    }
    return end;
}

fn canonicalInteger(number: []const u8) ?i64 {
    const negative = number[0] == '-';
    const digits = number[@intFromBool(negative)..];
    if (digits.len > 18 or (digits[0] == '0' and number.len > 1)) return null;
    var value: i64 = 0;
    for (digits) |digit| {
        if (!std.ascii.isDigit(digit)) return null;
        value = 10 * value + (digit - '0');
    }
    return if (negative) -value else value;
}

fn printInteger(buffer: *[20]u8, value: i64) []const u8 {
    var rest = @abs(value);
    var i: usize = buffer.len;
    while (rest >= 10) : (rest /= 100) {
        i -= 2;
        buffer[i..][0..2].* = numbers.PAIRS[@intCast(rest % 100)];
    }
    if (rest > 0 or i == buffer.len) {
        i -= 1;
        buffer[i] = @intCast('0' + rest);
    }
    if (value < 0) {
        i -= 1;
        buffer[i] = '-';
    }
    return buffer[i..];
}

const Context = struct {
    bytes: [4 * CONTEXT]u8 = undefined,
    len: usize = 0,

    fn add(self: *Context, text: []const u8) void {
        const last = text[text.len -| CONTEXT..];
        if (self.len + last.len > self.bytes.len) {
            std.mem.copyForwards(u8, self.bytes[0..CONTEXT], self.bytes[self.len - CONTEXT ..][0..CONTEXT]);
            self.len = CONTEXT;
        }
        @memcpy(self.bytes[self.len..][0..last.len], last);
        self.len += last.len;
    }

    fn hash(self: *const Context) u64 {
        const len: usize = @min(self.len, CONTEXT);
        var short: [CONTEXT]u8 = @splat(0);
        @memcpy(short[0..len], self.bytes[self.len - len ..][0..len]);
        var state: u64 = len *% 0x9E3779B97F4A7C15;
        for (@as([CONTEXT / 8]u64, @bitCast(short))) |word| {
            state = std.math.rotl(u64, (state ^ word) *% 0xbf58476d1ce4e5b9, 31);
        }
        return state ^ (state >> 29);
    }
};

// --- Encode ---

pub const Encoder = struct {
    allocator: std.mem.Allocator,
    compressor: *Compressor,
    trial: std.Io.Writer.Allocating,
    run_texts: std.heap.ArenaAllocator,
    run_ids: std.StringHashMapUnmanaged(u32) = .empty,
    runs: std.ArrayList([]const u8) = .empty,
    runs_written: usize = 0,
    run_bytes: usize = 0,
    starts_over: bool = true,
    open_run: std.ArrayList(u8) = .empty,
    last_next: usize = 0,
    run_after: std.ArrayList(u32) = .empty,
    context: Context = .{},
    column_of: std.HashMapUnmanaged(u64, u32, HashedKey, 80) = .empty,
    columns: std.ArrayList(Column) = .empty,
    blocks: usize = 0,
    sequence: std.ArrayList(u8) = .empty,
    run_section: std.ArrayList(u8) = .empty,
    column_section: std.ArrayList(u8) = .empty,
    column_bodies: std.ArrayList(u8) = .empty,
    float_lists: [6]std.ArrayList(u8) = @splat(.empty),

    const NO_RUN = std.math.maxInt(u32);

    const HashedKey = struct {
        pub fn hash(_: HashedKey, key: u64) u64 {
            return key;
        }
        pub fn eql(_: HashedKey, a: u64, b: u64) bool {
            return a == b;
        }
    };

    const Column = struct {
        kind: ?Kind = null,
        bits: Bits = .{},
        text: std.ArrayList(u8) = .empty,
        takes_integers: bool = false,
        differences: std.ArrayList(u8) = .empty,
        last: i64 = 0,

        fn deinit(self: *Column, allocator: std.mem.Allocator) void {
            self.text.deinit(allocator);
            self.differences.deinit(allocator);
        }

        fn add(self: *Column, allocator: std.mem.Allocator, number: []const u8) !void {
            if (self.takes_integers) {
                if (canonicalInteger(number)) |value| {
                    try putVarint(allocator, &self.differences, zigzag(value -% self.last));
                    self.last = value;
                    return;
                }
                try self.returnToText(allocator);
            }
            try self.text.appendSlice(allocator, number);
            try self.text.append(allocator, '\n');
        }

        fn returnToText(self: *Column, allocator: std.mem.Allocator) !void {
            var at: usize = 0;
            var value: i64 = 0;
            var buffer: [20]u8 = undefined;
            while (at < self.differences.items.len) {
                value +%= unzigzag(try getVarint(self.differences.items, &at));
                try self.text.appendSlice(allocator, printInteger(&buffer, value));
                try self.text.append(allocator, '\n');
            }
            self.differences.clearRetainingCapacity();
            self.takes_integers = false;
        }
    };

    pub const Sections = struct { runs: []const u8, sequence: []const u8, columns: []const u8 };

    pub fn init(allocator: std.mem.Allocator, compressor: *Compressor) !Encoder {
        var encoder: Encoder = .{
            .allocator = allocator,
            .compressor = compressor,
            .trial = .init(allocator),
            .run_texts = .init(allocator),
        };
        try encoder.run_after.appendNTimes(allocator, NO_RUN, 2);
        return encoder;
    }

    pub fn deinit(self: *Encoder) void {
        const allocator = self.allocator;
        self.trial.deinit();
        self.run_texts.deinit();
        self.run_ids.deinit(allocator);
        self.runs.deinit(allocator);
        self.open_run.deinit(allocator);
        self.run_after.deinit(allocator);
        self.column_of.deinit(allocator);
        for (self.columns.items) |*column| column.deinit(allocator);
        self.columns.deinit(allocator);
        self.sequence.deinit(allocator);
        self.run_section.deinit(allocator);
        self.column_section.deinit(allocator);
        self.column_bodies.deinit(allocator);
        for (&self.float_lists) |*list| list.deinit(allocator);
    }

    pub fn addText(self: *Encoder, text: []const u8) !void {
        var run_start: usize = 0;
        var context_start: usize = 0;
        var i: usize = 0;
        while (true) {
            i = nextNumber(text, i);
            if (i == text.len) break;
            const end = numberEnd(text, i) orelse {
                i += 1;
                continue;
            };
            self.context.add(text[context_start..i]);
            context_start = i;
            if (try self.columnHere()) |column| {
                self.context.add(&.{NUMBER_MARK});
                try self.endRun(text[run_start..i], 2 + column);
                try self.columns.items[column].add(self.allocator, text[i..end]);
                run_start = end;
                context_start = end;
            }
            i = end;
        }
        try self.open_run.appendSlice(self.allocator, text[run_start..]);
        self.context.add(text[context_start..]);
    }

    pub fn addArray(self: *Encoder) !void {
        try self.endRun("", 1);
    }

    fn columnHere(self: *Encoder) !?usize {
        const key = self.context.hash();
        if (self.column_of.get(key)) |column| return column;
        const column = self.columns.items.len;
        if (column == MAX_COLUMNS) return null;
        try self.columns.append(self.allocator, .{});
        try self.run_after.append(self.allocator, NO_RUN);
        try self.column_of.put(self.allocator, key, @intCast(column));
        return column;
    }

    fn endRun(self: *Encoder, end: []const u8, next: usize) !void {
        var run = end;
        if (self.open_run.items.len != 0) {
            try self.open_run.appendSlice(self.allocator, end);
            run = self.open_run.items;
        }
        const after = &self.run_after.items[self.last_next];
        if (after.* == NO_RUN or !std.mem.eql(u8, self.runs.items[after.*], run)) after.* = try self.runId(run);
        try putVarint(self.allocator, &self.sequence, after.*);
        try putVarint(self.allocator, &self.sequence, next);
        self.last_next = next;
        self.open_run.clearRetainingCapacity();
    }

    fn runId(self: *Encoder, run: []const u8) !u32 {
        const entry = try self.run_ids.getOrPut(self.allocator, run);
        if (!entry.found_existing) {
            entry.key_ptr.* = try self.run_texts.allocator().dupe(u8, run);
            entry.value_ptr.* = @intCast(self.runs.items.len);
            try self.runs.append(self.allocator, entry.key_ptr.*);
            self.run_bytes += run.len;
        }
        return entry.value_ptr.*;
    }

    pub fn finishBlock(self: *Encoder) !Sections {
        const allocator = self.allocator;
        try self.endRun("", 0);
        if (self.runs.items.len > MAX_RUNS) return error.BlockTooLarge;
        const new = self.runs.items[self.runs_written..];
        self.runs_written = self.runs.items.len;
        self.run_section.clearRetainingCapacity();
        try putVarint(allocator, &self.run_section, @intFromBool(self.starts_over));
        try putVarint(allocator, &self.run_section, new.len);
        for (new) |run| {
            try putVarint(allocator, &self.run_section, run.len);
            try self.run_section.appendSlice(allocator, run);
        }

        self.column_section.clearRetainingCapacity();
        try putVarint(allocator, &self.column_section, self.columns.items.len);
        const bodies = &self.column_bodies;
        bodies.clearRetainingCapacity();
        for (self.columns.items) |*column| {
            const start = bodies.items.len;
            const kind = try self.codeColumn(column, bodies);
            try putVarint(allocator, &self.column_section, @intFromEnum(kind));
            try putVarint(allocator, &self.column_section, bodies.items.len - start);
        }
        try self.column_section.appendSlice(allocator, bodies.items);
        return .{ .runs = self.run_section.items, .sequence = self.sequence.items, .columns = self.column_section.items };
    }

    pub fn startBlock(self: *Encoder) void {
        self.blocks += 1;
        self.sequence.clearRetainingCapacity();
        self.starts_over = self.run_bytes > MAX_RUN_BYTES or self.columns.items.len == MAX_COLUMNS;
        if (self.starts_over) {
            for (self.columns.items) |*column| column.deinit(self.allocator);
            self.columns.clearRetainingCapacity();
            self.column_of.clearRetainingCapacity();
            self.run_ids.clearRetainingCapacity();
            self.runs.clearRetainingCapacity();
            _ = self.run_texts.reset(.retain_capacity);
            self.runs_written = 0;
            self.run_bytes = 0;
            self.run_after.shrinkRetainingCapacity(2);
            @memset(self.run_after.items, NO_RUN);
        }
        var kept: usize = 0;
        for (self.columns.items) |*column| kept += column.text.capacity + column.differences.capacity;
        for (self.columns.items) |*column| {
            if (kept > MAX_KEPT_BYTES) {
                column.text.clearAndFree(self.allocator);
                column.differences.clearAndFree(self.allocator);
            }
            column.text.clearRetainingCapacity();
            column.differences.clearRetainingCapacity();
            column.takes_integers = column.kind == .integers and self.blocks % TRIAL_BLOCKS != 0;
            column.last = 0;
        }
    }

    fn codeColumn(self: *Encoder, column: *Column, out: *std.ArrayList(u8)) !Kind {
        const allocator = self.allocator;
        if (column.differences.items.len != 0) {
            try out.appendSlice(allocator, column.differences.items);
            return .integers;
        }
        const text = column.text.items;
        if (text.len == 0) return .text;
        const start = out.items.len;
        if (column.kind != null and self.blocks % TRIAL_BLOCKS != 0) {
            switch (column.kind.?) {
                .text => {},
                .integers => if (try codeIntegers(allocator, text, out)) return .integers,
                .floats => if (try self.codeFloats(text, column.bits, out)) |_| return .floats,
            }
            out.shrinkRetainingCapacity(start);
            try out.appendSlice(allocator, text);
            return .text;
        }
        column.kind = .text;
        column.bits = .{};
        const size = try self.deflatedSize(text);
        if (try codeIntegers(allocator, text, out)) {
            if (try self.deflatedSize(out.items[start..]) < size) column.kind = .integers;
        }
        if (column.kind == .text) {
            out.shrinkRetainingCapacity(start);
            if (try self.codeFloats(text, null, out)) |bits| {
                if (try self.deflatedSize(out.items[start..]) < size) {
                    column.kind = .floats;
                    column.bits = bits;
                }
            }
        }
        if (column.kind == .text) {
            out.shrinkRetainingCapacity(start);
            try out.appendSlice(allocator, text);
        }
        return column.kind.?;
    }

    fn codeIntegers(allocator: std.mem.Allocator, text: []const u8, out: *std.ArrayList(u8)) !bool {
        var last: i64 = 0;
        var words = std.mem.tokenizeScalar(u8, text, '\n');
        while (words.next()) |number| {
            const value = canonicalInteger(number) orelse return false;
            try putVarint(allocator, out, zigzag(value -% last));
            last = value;
        }
        return true;
    }

    fn codeFloats(self: *Encoder, text: []const u8, known: ?Bits, out: *std.ArrayList(u8)) !?Bits {
        const allocator = self.allocator;
        for (&self.float_lists) |*list| list.clearRetainingCapacity();
        const parts = self.float_lists[0..3];
        const layouts = &parts[0];
        const digits = &parts[1];
        const values = &parts[2];
        const escaped = &self.float_lists[3];
        const plain = &self.float_lists[4];
        const planes = &self.float_lists[5];
        var narrow: usize = 0;
        var words = std.mem.tokenizeScalar(u8, text, '\n');
        while (words.next()) |number| {
            const float = numbers.parse(number) orelse {
                try layouts.append(allocator, ESCAPED);
                try putVarint(allocator, escaped, number.len);
                try escaped.appendSlice(allocator, number);
                continue;
            };
            try layouts.append(allocator, @bitCast(float.layout));
            try digits.append(allocator, float.digits);
            const wide = float.layout.is_wide;
            narrow += @intFromBool(!wide);
            try values.appendSlice(allocator, std.mem.asBytes(&float.bits)[0..if (wide) 8 else 4]);
        }
        if (5 * digits.items.len < 4 * layouts.items.len) return null;

        var bits: Bits = .{};
        const wide = narrow == 0;
        if (wide or narrow == digits.items.len) {
            if (known) |last| {
                if (last.planes and last.wide == wide) {
                    try arrangePlanes(allocator, values.items, last, planes);
                    std.mem.swap(std.ArrayList(u8), values, planes);
                    bits = last;
                }
            } else {
                try plain.appendSlice(allocator, values.items);
                var size = try self.deflatedSize(plain.items);
                for ([_]bool{ false, true }) |differences| {
                    const candidate: Bits = .{ .planes = true, .differences = differences, .wide = wide };
                    try arrangePlanes(allocator, plain.items, candidate, planes);
                    const smaller = try self.deflatedSize(planes.items);
                    if (smaller >= size) continue;
                    size = smaller;
                    bits = candidate;
                    std.mem.swap(std.ArrayList(u8), values, planes);
                }
            }
        }
        try putVarint(allocator, out, layouts.items.len);
        try out.append(allocator, @bitCast(bits));
        for (parts) |part| {
            try putVarint(allocator, out, part.items.len);
            try out.appendSlice(allocator, part.items);
        }
        try out.appendSlice(allocator, escaped.items);
        return bits;
    }

    fn arrangePlanes(allocator: std.mem.Allocator, values: []const u8, bits: Bits, out: *std.ArrayList(u8)) !void {
        try out.resize(allocator, values.len);
        const width: usize = if (bits.wide) 8 else 4;
        const count = values.len / width;
        var last: u64 = 0;
        for (0..count) |i| {
            var bytes: [8]u8 = @splat(0);
            @memcpy(bytes[0..width], values[i * width ..][0..width]);
            const value: u64 = @bitCast(bytes);
            bytes = @bitCast(if (bits.differences) value -% last else value);
            last = value;
            for (bytes[0..width], 0..) |byte, plane| out.items[plane * count + i] = byte;
        }
    }

    fn deflatedSize(self: *Encoder, bytes: []const u8) !usize {
        if (bytes.len < 64) return bytes.len;
        self.trial.clearRetainingCapacity();
        try self.compressor.init(&self.trial.writer, .{ .preset = .fast });
        try self.compressor.writer.writeAll(bytes);
        _ = try self.compressor.finish();
        return self.trial.written().len;
    }
};

// --- Decode ---

pub const Decoder = struct {
    allocator: std.mem.Allocator,
    run_bytes: std.ArrayList(u8) = .empty,
    runs: std.ArrayList(Run) = .empty,
    columns: std.ArrayList(Column) = .empty,
    printed: [numbers.MAX_TEXT + PADDING]u8 = undefined,

    const Run = struct { start: u32, len: u32 };

    const Column = struct {
        kind: Kind,
        bits: Bits = .{},
        rest: []const u8,
        last: u64 = 0,
        digits: []const u8 = "",
        values: []const u8 = "",
        value: usize = 0,
        escaped: []const u8 = "",

        fn open(kind: Kind, body: []const u8) !Column {
            if (kind != .floats or body.len == 0) return .{ .kind = kind, .rest = body };
            var at: usize = 0;
            const count = try getVarint(body, &at);
            if (at == body.len) return error.InvalidText;
            const bits: Bits = @bitCast(body[at]);
            at += 1;
            var parts: [3][]const u8 = undefined;
            for (&parts) |*part| {
                const len = try getVarint(body, &at);
                if (len > body.len - at) return error.InvalidText;
                part.* = body[at..][0..@intCast(len)];
                at += part.len;
            }
            const layouts, const digits, const values = parts;
            if (count != layouts.len or (bits.planes and values.len % width(bits) != 0)) return error.InvalidText;
            return .{ .kind = kind, .bits = bits, .rest = layouts, .digits = digits, .values = values, .escaped = body[at..] };
        }

        fn width(bits: Bits) usize {
            return if (bits.wide) 8 else 4;
        }

        fn isDone(self: *const Column) bool {
            const values_left = if (self.bits.planes) self.values.len / width(self.bits) - self.value else self.values.len;
            return self.rest.len == 0 and self.digits.len == 0 and self.escaped.len == 0 and values_left == 0;
        }

        fn nextBits(self: *Column, wide: bool) !u64 {
            const size: usize = if (wide) 8 else 4;
            var bytes: [8]u8 = @splat(0);
            if (!self.bits.planes) {
                if (self.values.len < size) return error.InvalidText;
                @memcpy(bytes[0..size], self.values[0..size]);
                self.values = self.values[size..];
                return @bitCast(bytes);
            }
            const count = self.values.len / size;
            if (wide != self.bits.wide or self.value == count) return error.InvalidText;
            for (bytes[0..size], 0..) |*byte, plane| byte.* = self.values[plane * count + self.value];
            self.value += 1;
            if (!self.bits.differences) return @bitCast(bytes);
            self.last +%= @bitCast(bytes);
            return if (wide) self.last else @as(u32, @truncate(self.last));
        }
    };

    pub fn deinit(self: *Decoder) void {
        self.run_bytes.deinit(self.allocator);
        self.runs.deinit(self.allocator);
        self.columns.deinit(self.allocator);
    }

    pub fn openBlock(self: *Decoder, run_section: []const u8, column_section: []const u8) !void {
        try self.addRuns(run_section);
        var at: usize = 0;
        const count = try getVarint(column_section, &at);
        if (count > MAX_COLUMNS) return error.InvalidText;
        const heads = at;
        for (0..2 * @as(usize, @intCast(count))) |_| _ = try getVarint(column_section, &at);
        var bodies = column_section[at..];
        self.columns.clearRetainingCapacity();
        try self.columns.ensureTotalCapacity(self.allocator, @intCast(count));
        at = heads;
        for (0..@intCast(count)) |_| {
            const kind = std.math.cast(u8, try getVarint(column_section, &at)) orelse return error.InvalidText;
            const len = try getVarint(column_section, &at);
            if (len > bodies.len) return error.InvalidText;
            const body = bodies[0..@intCast(len)];
            bodies = bodies[body.len..];
            self.columns.appendAssumeCapacity(try .open(std.enums.fromInt(Kind, kind) orelse return error.InvalidText, body));
        }
        if (bodies.len != 0) return error.InvalidText;
    }

    fn addRuns(self: *Decoder, section: []const u8) !void {
        var at: usize = 0;
        const held = self.run_bytes.items.len -| PADDING;
        switch (try getVarint(section, &at)) {
            0 => if (self.runs.items.len == 0 or held > MAX_RUN_BYTES) return error.InvalidText,
            1 => {
                self.run_bytes.clearRetainingCapacity();
                self.runs.clearRetainingCapacity();
            },
            else => return error.InvalidText,
        }
        self.run_bytes.shrinkRetainingCapacity(self.run_bytes.items.len -| PADDING);
        const count = try getVarint(section, &at);
        if (count > section.len or count > MAX_RUNS - self.runs.items.len) return error.InvalidText;
        try self.runs.ensureUnusedCapacity(self.allocator, @intCast(count));
        for (0..@intCast(count)) |_| {
            const len = try getVarint(section, &at);
            if (len > section.len - at) return error.InvalidText;
            self.runs.appendAssumeCapacity(.{ .start = @intCast(self.run_bytes.items.len), .len = @intCast(len) });
            try self.run_bytes.appendSlice(self.allocator, section[at..][0..@intCast(len)]);
            at += @intCast(len);
        }
        if (at != section.len) return error.InvalidText;
        try self.run_bytes.appendNTimes(self.allocator, 0, PADDING);
    }

    pub fn run(self: *const Decoder, id: u64) ![]const u8 {
        if (id >= self.runs.items.len) return error.InvalidText;
        const found = self.runs.items[@intCast(id)];
        return self.run_bytes.items[found.start..][0..found.len];
    }

    pub fn nextOf(self: *Decoder, number: u64) ![]const u8 {
        if (number >= self.columns.items.len) return error.InvalidText;
        const column = &self.columns.items[@intCast(number)];
        if (column.rest.len == 0) return error.InvalidText;
        switch (column.kind) {
            .text => {
                const end = lineEnd(column.rest) orelse return error.InvalidText;
                defer column.rest = column.rest[end + 1 ..];
                return column.rest[0..end];
            },
            .integers => {
                var at: usize = 0;
                const difference = unzigzag(try getVarint(column.rest, &at));
                column.rest = column.rest[at..];
                column.last +%= @bitCast(difference);
                return printInteger(self.printed[0..20], @bitCast(column.last));
            },
            .floats => {
                const layout = column.rest[0];
                column.rest = column.rest[1..];
                if (layout == ESCAPED) {
                    var at: usize = 0;
                    const len = try getVarint(column.escaped, &at);
                    if (len > column.escaped.len - at) return error.InvalidText;
                    defer column.escaped = column.escaped[at + @as(usize, @intCast(len)) ..];
                    return column.escaped[at..][0..@intCast(len)];
                }
                if (column.digits.len == 0) return error.InvalidText;
                var float: numbers.Float = .{ .bits = undefined, .digits = column.digits[0], .layout = @bitCast(layout) };
                float.bits = try column.nextBits(float.layout.is_wide);
                column.digits = column.digits[1..];
                return numbers.print(self.printed[0..numbers.MAX_TEXT], float) orelse error.InvalidText;
            },
        }
    }

    fn lineEnd(text: []const u8) ?usize {
        const V = @Vector(16, u8);
        var i: usize = 0;
        while (i < text.len) : (i += 16) {
            const ends: u16 = @bitCast(@as(V, text.ptr[i..][0..16].*) == @as(V, @splat('\n')));
            if (ends == 0) continue;
            const end = i + @ctz(ends);
            return if (end < text.len) end else null;
        }
        return null;
    }

    pub fn isDone(self: *const Decoder) bool {
        for (self.columns.items) |*column| if (!column.isDone()) return false;
        return true;
    }
};

// --- Tests ---

const Pair = struct {
    encoder: Encoder,
    decoder: Decoder,
    out: std.ArrayList(u8) = .empty,

    fn init(allocator: std.mem.Allocator) !Pair {
        const compressor = try allocator.create(Compressor);
        errdefer allocator.destroy(compressor);
        return .{ .encoder = try .init(allocator, compressor), .decoder = .{ .allocator = allocator } };
    }

    fn deinit(self: *Pair) void {
        const allocator = self.encoder.allocator;
        allocator.destroy(self.encoder.compressor);
        self.encoder.deinit();
        self.decoder.deinit();
        self.out.deinit(allocator);
    }

    fn passBlock(self: *Pair) !void {
        const allocator = self.encoder.allocator;
        const sections = try self.encoder.finishBlock();
        const columns = try std.mem.concat(allocator, u8, &.{ sections.columns, &@as([PADDING]u8, @splat(0)) });
        defer allocator.free(columns);
        try self.decoder.openBlock(sections.runs, columns[0..sections.columns.len]);
        self.out.clearRetainingCapacity();
        var at: usize = 0;
        while (true) {
            try self.out.appendSlice(allocator, try self.decoder.run(try getVarint(sections.sequence, &at)));
            switch (try getVarint(sections.sequence, &at)) {
                0 => break,
                1 => try self.out.append(allocator, '@'),
                else => |next| try self.out.appendSlice(allocator, try self.decoder.nextOf(next - 2)),
            }
        }
        try std.testing.expectEqual(sections.sequence.len, at);
        try std.testing.expect(self.decoder.isDone());
        self.encoder.startBlock();
    }
};

test "[property] - [text]: comes back, whatever its numbers look like" {
    var pair: Pair = try .init(std.testing.allocator);
    defer pair.deinit();
    const pieces = [_][]const u8{
        "<a n=\"1\" v=\"767.998291015625\"/>\x01\x02\x03 <b n=\"-2\"/><binary>",
        "</binary><a n=\"3\" v=\"1.5e09\"/> A1_2-3 1e 5. -x .5 1.e5 2e+ 3E-7 -- <binary>",
        "</binary> 007 end 9 <i n=\"-17\"/><i n=\"9223372036854775\"/><j n=\"-0\"/><f v=\"0.0\"/><f v=\"" ++ "1234567890" ** 7 ++ ".5\"/>",
    };
    for (0..2) |_| {
        for (pieces, 0..) |piece, k| {
            if (k > 0) try pair.encoder.addArray();
            try pair.encoder.addText(piece);
        }
        try pair.passBlock();
        try std.testing.expectEqualStrings(pieces[0] ++ "@" ++ pieces[1] ++ "@" ++ pieces[2], pair.out.items);
    }
}

test "[property] - [text]: columns of every kind come back over many blocks" {
    var pair: Pair = try .init(std.testing.allocator);
    defer pair.deinit();
    var prng = std.Random.DefaultPrng.init(66);
    const random = prng.random();
    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    var seen: std.EnumSet(Kind) = .initEmpty();
    for (0..2 * TRIAL_BLOCKS + 2) |block| {
        text.clearRetainingCapacity();
        for (0..100) |k| {
            const value = random.float(f64) * 1000;
            const narrow: f32 = @floatCast(value);
            try text.writer.print("<s index=\"{d}\" narrow=\"{d}\" wide=\"{d}\"", .{ 100 * block + k, narrow, value });
            const name = random.uintLessThan(u32, 100_000);
            try text.writer.print(" fixed=\"{d:.6}\" name=\"{d:0>6}\" exponent=\"{e}\"/>\n", .{ value, name, narrow });
        }
        const odd = "<s index=\"007\" narrow=\"none\" wide=\"1\" fixed=\"-\" name=\"9\"/><s index=\"-9223372036854775807\"/>";
        if (block == 20) try text.writer.writeAll(odd);
        try pair.encoder.addText(text.written());
        try pair.passBlock();
        try std.testing.expectEqualStrings(text.written(), pair.out.items);
        for (pair.encoder.columns.items) |*column| if (column.kind) |kind| seen.insert(kind);
    }
    try std.testing.expectEqual(std.EnumSet(Kind).initFull(), seen);
}

test "[regression] - [text]: numbers in ever new places keep little memory" {
    var limited: std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = .{ .requested_memory_limit = 6 << 20 };
    defer std.testing.expectEqual(.ok, limited.deinit()) catch @panic("leak");
    const compressor = try std.testing.allocator.create(Compressor);
    defer std.testing.allocator.destroy(compressor);
    var encoder: Encoder = try .init(limited.allocator(), compressor);
    defer encoder.deinit();
    var line: [256]u8 = @splat('7');
    line[line.len - 1] = '\n';
    for (0..64) |block| {
        @memset(line[0..CONTEXT], 'a' + @as(u8, @intCast(block % 26)));
        line[0] = 'A' + @as(u8, @intCast(block / 26));
        for (0..512) |_| try encoder.addText(&line);
        encoder.startBlock();
    }
    try std.testing.expectEqual(64, encoder.columns.items.len);
}

test "[regression] - [text]: a block like the last ones allocates nothing" {
    var counting: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    const compressor = try std.testing.allocator.create(Compressor);
    defer std.testing.allocator.destroy(compressor);
    var encoder: Encoder = try .init(counting.allocator(), compressor);
    defer encoder.deinit();
    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    for (0..300) |k| {
        const value = @sqrt(@as(f64, @floatFromInt(k + 2)));
        try text.writer.print("<p index=\"{d}\" wide=\"{d}\" narrow=\"{d}\"/>\n", .{ k, value, @as(f32, @floatCast(value)) });
    }
    var before: usize = 0;
    for (0..2 * TRIAL_BLOCKS + 2) |block| {
        if (block == TRIAL_BLOCKS + 2) before = counting.allocations;
        try encoder.addText(text.written());
        _ = try encoder.finishBlock();
        encoder.startBlock();
    }
    try std.testing.expectEqual(before, counting.allocations);
}

test "[edge] - [text]: with every column taken, a number in a new place stays in its run" {
    const allocator = std.testing.allocator;
    var pair: Pair = try .init(allocator);
    defer pair.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    for (0..MAX_COLUMNS + 500) |k| {
        for (std.fmt.hex(std.hash.int(k) *% 0x9E3779B97F4A7C15 +% k)) |c| try text.append(allocator, 'a' + c % 16);
        try text.print(allocator, "{d}<a-place-that-returns-with-enough-text-before-it=\"{d}\">", .{ k % 7, k });
    }
    for (0..2) |_| {
        try pair.encoder.addText(text.items);
        try std.testing.expectEqual(MAX_COLUMNS, pair.encoder.columns.items.len);
        try pair.passBlock();
        try std.testing.expectEqualStrings(text.items, pair.out.items);
        try std.testing.expectEqual(0, pair.encoder.columns.items.len);
        try std.testing.expect(pair.encoder.starts_over);
    }
}

test "[failure] - [text]: refuses floats without their digits, values, or count" {
    var decoder: Decoder = .{ .allocator = std.testing.allocator };
    defer decoder.deinit();
    const Case = struct { column: []const u8, opens: bool = true, reads: bool = false, ends: bool = true };
    for ([_]Case{
        .{ .column = &.{ 1, 0, 1, 0, 1, 2, 4, 0, 0, 0xc0, 0x3f }, .reads = true },
        .{ .column = &.{ 1, 0, 1, 0, 1, 2, 5, 0, 0, 0xc0, 0x3f, 0 }, .reads = true, .ends = false },
        .{ .column = &.{ 1, 0, 1, 0, 2, 2, 2, 4, 0, 0, 0xc0, 0x3f }, .reads = true, .ends = false },
        .{ .column = &.{ 1, 0, 1, 0, 1, 2, 4, 0, 0, 0xc0, 0x3f, 0 }, .reads = true, .ends = false },
        .{ .column = &.{ 1, 1, 1, 0, 1, 2, 8, 0, 0, 0, 0, 0xc0, 0, 0x3f, 0 }, .reads = true, .ends = false },
        .{ .column = &.{ 0, 0, 1, 0, 1, 2, 4, 0, 0, 0xc0, 0x3f }, .opens = false },
        .{ .column = &.{ 2, 0, 1, 0, 1, 2, 4, 0, 0, 0xc0, 0x3f }, .opens = false },
        .{ .column = &.{ 1, 1, 1, 0, 1, 2, 3, 0, 0, 0xc0 }, .opens = false },
        .{ .column = &.{ 1, 0, 1, 0, 0, 4, 0, 0, 0xc0, 0x3f } },
        .{ .column = &.{ 1, 0, 1, 0, 1, 2, 3, 0, 0, 0xc0 } },
        .{ .column = &.{ 1, 5, 1, 0, 1, 2, 8, 0, 0, 0xc0, 0x3f, 0, 0, 0, 0 } },
        .{ .column = &.{ 1, 0, 1, ESCAPED, 0, 0, 9, 'x' } },
    }) |case| {
        var section: [64]u8 = @splat(0);
        section[0..3].* = .{ 1, 2, @intCast(case.column.len) };
        @memcpy(section[3..][0..case.column.len], case.column);
        const opened = decoder.openBlock(&.{ 1, 0 }, section[0 .. 3 + case.column.len]);
        if (!case.opens) {
            try std.testing.expectError(error.InvalidText, opened);
            continue;
        }
        try opened;
        if (!case.reads) {
            try std.testing.expectError(error.InvalidText, decoder.nextOf(0));
            continue;
        }
        try std.testing.expectEqualStrings("1.5", try decoder.nextOf(0));
        try std.testing.expectEqual(case.ends, decoder.isDone());
        try std.testing.expectError(error.InvalidText, decoder.nextOf(0));
        try std.testing.expectError(error.InvalidText, decoder.nextOf(1));
    }
}

test "[edge] - [text]: a varint has at most ten bytes and no bit past the 64th" {
    const Case = struct { last: u8, value: ?u64 };
    for ([_]Case{ .{ .last = 1, .value = std.math.maxInt(u64) }, .{ .last = 2, .value = null }, .{ .last = 0x81, .value = null } }) |case| {
        const bytes = @as([9]u8, @splat(0xff)) ++ [_]u8{ case.last, 0 };
        var at: usize = 0;
        const got = getVarint(&bytes, &at);
        if (case.value) |value| try std.testing.expectEqual(value, try got) else try std.testing.expectError(error.InvalidText, got);
        at = 0;
        try std.testing.expectError(error.InvalidText, getVarint(bytes[0..9], &at));
    }
}

test "[fuzz] - [text]: damaged sections give errors or other text, and reach no further" {
    const allocator = std.testing.allocator;
    var pair: Pair = try .init(allocator);
    defer pair.deinit();
    for (0..200) |k| {
        var buffer: [96]u8 = undefined;
        const value: f64 = @floatFromInt(k);
        const third: f32 = @floatCast(value / 3);
        const element = "<p i=\"{d}\" v=\"{d:.5}\" f=\"{e}\" t=\"x{d}\"/>";
        try pair.encoder.addText(try std.fmt.bufPrint(&buffer, element, .{ k, value * 1.25, third, k % 7 }));
    }
    const sections = try pair.encoder.finishBlock();
    var prng = std.Random.DefaultPrng.init(61);
    const random = prng.random();
    for (0..2000) |round| {
        const good = if (round % 4 == 0) sections.runs else sections.columns;
        const bad = try allocator.alloc(u8, good.len + PADDING);
        defer allocator.free(bad);
        @memcpy(bad[0..good.len], good);
        @memset(bad[good.len..], 0);
        for (0..1 + random.uintLessThan(usize, 3)) |_| bad[random.uintLessThan(usize, good.len)] = random.int(u8);
        const damaged = bad[0..good.len];
        (if (round % 4 == 0) pair.decoder.openBlock(damaged, &.{0}) else pair.decoder.openBlock(sections.runs, damaged)) catch continue;
        for (0..pair.decoder.runs.items.len) |id| _ = try pair.decoder.run(id);
        for (0..pair.decoder.columns.items.len) |column| {
            for (0..300) |_| _ = pair.decoder.nextOf(column) catch break;
        }
    }
}
