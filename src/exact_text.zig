//! The exact mode's document text model: the text between arrays becomes a dictionary of
//! literal runs, a sequence of items, and number columns.
//!
//! Every number (`-?\d+(\.\d+)?([eE][-+]?\d+)?`, longest match) leaves the text. Its slot is
//! chosen by the encoder from the 40 bytes of text before it, with each earlier number shown as
//! a bare marker byte, so numbers in the same place of the document's template share a column;
//! the decoder only reads the slot. The text around numbers and array positions is cut into
//! runs, and each item of the sequence names a run and what follows it: the end, an array, or a
//! number of a slot. A column holds its slot's values as text, as integer differences, or as
//! binary floats with their printing (`exact_numbers.zig`); any slot choice round-trips.

const std = @import("std");
const zipir = @import("zipir");
const numfmt = @import("exact_numbers.zig");
const Allocator = std.mem.Allocator;

/// Stands for a number in a slot's context.
const number_mark: u8 = 0x01;
const context_len = 40;

/// What the model may hold; a reader refuses more. The writer starts the dictionary and the
/// slots over after a block that passed `max_run_bytes` of run text or took every slot. Its
/// blocks have less than 640 KiB of text and a new run takes two bytes of it, a character and
/// what ends the run, so with the runs kept from before it never comes near `max_runs`.
pub const max_run_bytes = 64 << 10;
pub const max_runs = 1 << 19;
pub const max_slots = 4096;

/// Position of the next `needle` (at least two bytes) at or after `from`: a vector search for
/// its first two bytes, then a full compare.
pub fn find(hay: []const u8, from: usize, needle: []const u8) ?usize {
    const V = @Vector(32, u8);
    var i = from;
    while (i + 33 <= hay.len) : (i += 32) {
        const a: V = hay[i..][0..32].*;
        const b: V = hay[i + 1 ..][0..32].*;
        var hit: u32 = @as(u32, @bitCast(a == @as(V, @splat(needle[0])))) & @as(u32, @bitCast(b == @as(V, @splat(needle[1]))));
        while (hit != 0) {
            const at = i + @ctz(hit);
            if (hay.len - at >= needle.len and std.mem.eql(u8, hay[at..][0..needle.len], needle)) return at;
            hit &= hit - 1;
        }
    }
    return std.mem.indexOfPos(u8, hay, i, needle);
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

/// Length of the number starting at `s[i]`, or 0.
fn numberLen(s: []const u8, i: usize) usize {
    var j = i;
    if (j < s.len and s[j] == '-') j += 1;
    const d0 = j;
    while (j < s.len and isDigit(s[j])) j += 1;
    if (j == d0) return 0;
    if (j + 1 < s.len and s[j] == '.' and isDigit(s[j + 1])) {
        j += 1;
        while (j < s.len and isDigit(s[j])) j += 1;
    }
    if (j < s.len and (s[j] == 'e' or s[j] == 'E')) {
        var k = j + 1;
        if (k < s.len and (s[k] == '+' or s[k] == '-')) k += 1;
        if (k < s.len and isDigit(s[k])) {
            while (k < s.len and isDigit(s[k])) k += 1;
            j = k;
        }
    }
    return j - i;
}

/// A slot's chosen column kind (0 text, 1 integers, 2 floats; 0xff not chosen yet) and float
/// bit layout, kept across blocks so the choice is sized only now and then.
pub const ColumnChoice = struct { kind: u8 = 0xff, mode: u8 = 0 };

/// Serializes the columns: a varint slot count, per slot a varint kind and byte length, then
/// the slots' bytes in order. A slot sized this block takes the smallest of text, integer
/// differences, and floats by a deflate trial, and the choice is kept in `choices`; otherwise
/// it keeps its choice, falling back to text when the choice no longer applies. `direct` slots
/// were coded as integers while tokenizing (`ints`).
fn encodeColumns(gpa: Allocator, cols: []const std.ArrayList(u8), columns: *std.ArrayList(u8), zc: *zipir.deflate.Compressor, choices: []ColumnChoice, retrial: bool, ints: []const std.ArrayList(u8), direct: []const bool) !void {
    try putVarint(columns, gpa, cols.len);
    var trial: Trial = .{ .zc = zc, .out = .init(gpa) };
    defer trial.deinit();
    var coded: std.ArrayList(std.ArrayList(u8)) = .empty;
    defer {
        for (coded.items) |*c| c.deinit(gpa);
        coded.deinit(gpa);
    }
    for (cols, 0..) |col, slot| {
        var c: std.ArrayList(u8) = .empty;
        var kind: u8 = 0;
        const known = &choices[slot];
        if (slot < direct.len and direct[slot] and ints[slot].items.len > 0 and col.items.len == 0) {
            // Coded as tokenized.
            try c.appendSlice(gpa, ints[slot].items);
            kind = 1;
        } else if (known.kind != 0xff and !retrial) {
            switch (known.kind) {
                1 => kind = if (try intColumn(gpa, col.items, &c)) 1 else 0,
                2 => kind = if (try floatColumnMode(gpa, &trial, col.items, &c, known.mode, null)) 2 else 0,
                else => {},
            }
            if (kind == 0) {
                c.clearRetainingCapacity();
                try c.appendSlice(gpa, col.items);
            }
        } else {
            // Smallest of text, integer differences, and floats, sized by a deflate trial.
            try c.appendSlice(gpa, col.items);
            var best = try trial.size(col.items);
            var cand: std.ArrayList(u8) = .empty;
            defer cand.deinit(gpa);
            var mode: u8 = 0;
            if (try intColumn(gpa, col.items, &cand)) {
                const sz = try trial.size(cand.items);
                if (sz < best) {
                    best = sz;
                    kind = 1;
                    std.mem.swap(std.ArrayList(u8), &c, &cand);
                }
            }
            cand.clearRetainingCapacity();
            if (kind == 0 and try floatColumnMode(gpa, &trial, col.items, &cand, null, &mode)) {
                const sz = try trial.size(cand.items);
                if (sz < best) {
                    best = sz;
                    kind = 2;
                    std.mem.swap(std.ArrayList(u8), &c, &cand);
                }
            }
            if (col.items.len > 0) known.* = .{ .kind = kind, .mode = mode };
        }
        try putVarint(columns, gpa, kind);
        try putVarint(columns, gpa, c.items.len);
        try coded.append(gpa, c);
    }
    for (coded.items) |c| try columns.*.appendSlice(gpa, c.items);
}

pub const escape_layout: u8 = 0xff;

/// Sizes candidate encodings with deflate `fast`, borrowing the caller's compressor.
const Trial = struct {
    zc: *zipir.deflate.Compressor,
    out: std.Io.Writer.Allocating,

    fn deinit(self: *Trial) void {
        self.out.deinit();
    }

    fn size(self: *Trial, bytes: []const u8) !usize {
        if (bytes.len < 64) return bytes.len;
        self.out.clearRetainingCapacity();
        try self.zc.init(&self.out.writer, .{ .preset = .fast });
        try self.zc.writer.writeAll(bytes);
        _ = try self.zc.finish();
        return self.out.written().len;
    }
};

/// Float bit layouts: bit 0 byte planes, bit 1 differences of the bit patterns, bit 2 8-byte
/// values. Without planes, each value takes the width its layout byte names.
const mode_planes: u8 = 1;
const mode_delta: u8 = 2;
const mode_wide: u8 = 4;

fn arrangeBits(gpa: Allocator, seq: []const u8, w: usize, mode: u8, out: *std.ArrayList(u8)) !void {
    const n = seq.len / w;
    try out.resize(gpa, seq.len);
    var prev: u64 = 0;
    for (0..n) |i| {
        var le: [8]u8 = @splat(0);
        @memcpy(le[0..w], seq[i * w ..][0..w]);
        var v = std.mem.readInt(u64, &le, .little);
        if (mode & mode_delta != 0) {
            const d = v -% prev;
            prev = v;
            v = d;
        }
        for (0..w) |p| out.items[p * n + i] = @truncate(v >> @intCast(8 * p));
    }
}

/// Codes a '\n'-separated column as floats when at least 80% of its values code. With
/// `forced` it uses that bit layout instead of sizing each (falling back
/// to the sequential layout when its width no longer fits), and reports the layout in `chose`.
fn floatColumnMode(gpa: Allocator, trial: *Trial, col: []const u8, out: *std.ArrayList(u8), forced: ?u8, chose: ?*u8) !bool {
    if (col.len == 0) return false;
    var lay: std.ArrayList(u8) = .empty;
    defer lay.deinit(gpa);
    var nd: std.ArrayList(u8) = .empty;
    defer nd.deinit(gpa);
    var bits: std.ArrayList(u8) = .empty;
    defer bits.deinit(gpa);
    var esc: std.ArrayList(u8) = .empty;
    defer esc.deinit(gpa);
    var count: usize = 0;
    var coded: usize = 0;
    var n4: usize = 0;
    var it = std.mem.splitScalar(u8, col[0 .. col.len - 1], '\n');
    while (it.next()) |v| {
        count += 1;
        if (numfmt.code(v)) |c| {
            coded += 1;
            try lay.append(gpa, c.layout);
            try nd.append(gpa, c.n);
            var le: [8]u8 = undefined;
            std.mem.writeInt(u64, &le, c.bits, .little);
            const wide = c.layout & numfmt.f64_bit != 0;
            if (!wide) n4 += 1;
            try bits.appendSlice(gpa, le[0..if (wide) 8 else 4]);
        } else {
            try lay.append(gpa, escape_layout);
            try putVarint(&esc, gpa, v.len);
            try esc.appendSlice(gpa, v);
        }
    }
    if (coded * 5 < count * 4) return false;
    // With one width throughout, try byte planes and plane-wise differences.
    var mode: u8 = 0;
    const uniform = n4 == coded or n4 == 0;
    var best_bits: std.ArrayList(u8) = .empty;
    defer best_bits.deinit(gpa);
    try best_bits.appendSlice(gpa, bits.items);
    if (forced) |m| {
        const w: usize = if (n4 == coded) 4 else 8;
        if (uniform and m != 0 and ((m & mode_wide != 0) == (w == 8))) {
            try arrangeBits(gpa, bits.items, w, m & (mode_planes | mode_delta), &best_bits);
            mode = m;
        }
    } else if (uniform) {
        const w: usize = if (n4 == coded) 4 else 8;
        const wide: u8 = if (w == 8) mode_wide else 0;
        var best = try trial.size(bits.items);
        var cand: std.ArrayList(u8) = .empty;
        defer cand.deinit(gpa);
        for ([_]u8{ mode_planes, mode_planes | mode_delta }) |m| {
            try arrangeBits(gpa, bits.items, w, m, &cand);
            const sz = try trial.size(cand.items);
            if (sz < best) {
                best = sz;
                mode = m | wide;
                best_bits.clearRetainingCapacity();
                try best_bits.appendSlice(gpa, cand.items);
            }
        }
    }
    if (chose) |c| c.* = mode;
    try putVarint(out, gpa, count);
    try out.append(gpa, mode);
    for ([_][]const u8{ lay.items, nd.items, best_bits.items }) |part| {
        try putVarint(out, gpa, part.len);
        try out.appendSlice(gpa, part);
    }
    try out.appendSlice(gpa, esc.items);
    return true;
}

/// Canonical integer text: optional '-', no leading zeros, no "-0", at most 18 digits.
fn canonicalInt(v: []const u8) ?i64 {
    const neg = v.len > 0 and v[0] == '-';
    const d = v[@intFromBool(neg)..];
    if (d.len == 0 or d.len > 18) return null;
    if (d[0] == '0' and (d.len > 1 or neg)) return null;
    var x: i64 = 0;
    for (d) |c| {
        if (c < '0' or c > '9') return null;
        x = x * 10 + (c - '0');
    }
    return if (neg) -x else x;
}

/// Codes a '\n'-separated column as integer deltas when every value is a canonical integer.
fn intColumn(gpa: Allocator, col: []const u8, out: *std.ArrayList(u8)) !bool {
    var prev: i64 = 0;
    var it = std.mem.splitScalar(u8, col[0..col.len -| 1], '\n');
    if (col.len == 0) return false;
    while (it.next()) |v| {
        const x = canonicalInt(v) orelse return false;
        const d = x -% prev;
        prev = x;
        try putVarint(out, gpa, @bitCast((d << 1) ^ (d >> 63)));
    }
    return true;
}

/// Index of the next '-' or digit at or after `from`, or `s.len`.
fn nextNumberStart(s: []const u8, from: usize) usize {
    const V = @Vector(32, u8);
    var i = from;
    while (i + 32 <= s.len) : (i += 32) {
        const v: V = s[i..][0..32].*;
        const digit = (v -% @as(V, @splat('0'))) < @as(V, @splat(10));
        const hit: u32 = @as(u32, @bitCast(digit)) | @as(u32, @bitCast(v == @as(V, @splat('-'))));
        if (hit != 0) return i + @ctz(hit);
    }
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if ((c >= '0' and c <= '9') or c == '-') return i;
    }
    return s.len;
}

const IdentityContext = struct {
    pub fn hash(_: IdentityContext, k: u64) u64 {
        return k;
    }
    pub fn eql(_: IdentityContext, a: u64, b: u64) bool {
        return a == b;
    }
};

/// A fast hash of a context (at most `context_len` bytes): five 8-byte words, zero-filled,
/// mixed by multiply and rotate, with the length.
fn contextHash(c: []const u8) u64 {
    var buf: [context_len]u8 = @splat(0);
    // A full context is read in place; a short one (the document's start) through a zeroed copy.
    const src: *const [context_len]u8 = if (c.len == context_len) c[0..context_len] else blk: {
        @memcpy(buf[0..c.len], c);
        break :blk &buf;
    };
    var h: u64 = c.len *% 0x9E3779B97F4A7C15;
    inline for (0..context_len / 8) |k| {
        const w = std.mem.readInt(u64, src[k * 8 ..][0..8], .little);
        h = std.math.rotl(u64, (h ^ w) *% 0xbf58476d1ce4e5b9, 31);
    }
    return h ^ (h >> 29);
}

/// Builds runs, sequence, and columns straight from the document text, one piece at a time,
/// without holding the XML or a skeleton. Pieces split at array positions and before a '<',
/// which no number spans, and in a long stretch without either at any byte, where a number that
/// is split becomes two.
pub const Builder = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    ids: std.StringHashMapUnmanaged(u32) = .empty,
    order: std.ArrayList([]const u8) = .empty,
    run: std.ArrayList(u8) = .empty,
    seq: std.ArrayList(u8) = .empty,
    /// Context hash to slot; the keys are hashes already, so the map uses them as they are.
    slot_of: std.HashMapUnmanaged(u64, u32, IdentityContext, 80) = .empty,
    cols: std.ArrayList(std.ArrayList(u8)) = .empty,
    /// The latest context bytes, every number as a bare marker.
    ctx: std.ArrayList(u8) = .empty,
    numbers: usize = 0,
    /// Runs already sent in earlier blocks; the dictionary's text bytes; whether this block
    /// starts a fresh dictionary and slot map.
    sent_runs: usize = 0,
    run_bytes: usize = 0,
    fresh: bool = true,
    /// The run that last followed each item code (+1; 0 none), and the latest item's code: a
    /// run is usually the same text as last time after the same item, checked by comparison
    /// before any hashing.
    after: std.ArrayList(u32) = .empty,
    prev_code: u64 = 0,
    /// Each slot's column choice, and the blocks since they were last sized.
    choices: std.ArrayList(ColumnChoice) = .empty,
    blocks: usize = 0,
    /// Integer slots coded as they are tokenized (outside re-check blocks): per slot whether
    /// it is direct this block, its delta varints, and its previous value.
    direct: std.ArrayList(bool) = .empty,
    ints: std.ArrayList(std.ArrayList(u8)) = .empty,
    int_prev: std.ArrayList(i64) = .empty,
    planned: bool = false,

    /// Column storage kept from block to block. Each column keeps what its largest block took,
    /// so a document whose template keeps changing would otherwise hold ever more of it.
    const max_kept_bytes = 4 << 20;

    pub fn init(gpa: Allocator) Builder {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(self: *Builder) void {
        const gpa = self.gpa;
        self.arena.deinit();
        self.ids.deinit(gpa);
        self.order.deinit(gpa);
        self.run.deinit(gpa);
        self.seq.deinit(gpa);
        self.slot_of.deinit(gpa);
        for (self.cols.items) |*c| c.deinit(gpa);
        self.cols.deinit(gpa);
        self.ctx.deinit(gpa);
        self.choices.deinit(gpa);
        self.after.deinit(gpa);
        self.direct.deinit(gpa);
        for (self.ints.items) |*c| c.deinit(gpa);
        self.ints.deinit(gpa);
        self.int_prev.deinit(gpa);
    }

    fn context(self: *Builder, t: []const u8) !void {
        try self.ctx.appendSlice(self.gpa, t[t.len -| context_len..]);
        if (self.ctx.items.len > 4 * context_len) {
            const keep = self.ctx.items[self.ctx.items.len - context_len ..];
            std.mem.copyForwards(u8, self.ctx.items[0..context_len], keep);
            self.ctx.shrinkRetainingCapacity(context_len);
        }
    }

    fn endRun(self: *Builder, next: u64) !void {
        return self.endRunWith(&.{}, next);
    }

    /// Ends the run made of `run` and then `tail`; when `run` is empty, `tail` is compared in
    /// place and copied only for a new dictionary entry.
    fn endRunWith(self: *Builder, tail: []const u8, next: u64) !void {
        const gpa = self.gpa;
        const code: usize = @intCast(self.prev_code);
        while (self.after.items.len <= code) try self.after.append(gpa, 0);
        var run_text: []const u8 = tail;
        if (self.run.items.len != 0) {
            try self.run.appendSlice(gpa, tail);
            run_text = self.run.items;
        }
        var id: u32 = undefined;
        const cached = self.after.items[code];
        if (cached != 0 and std.mem.eql(u8, self.order.items[cached - 1], run_text)) {
            id = cached - 1;
        } else {
            const entry = try self.ids.getOrPut(gpa, run_text);
            if (!entry.found_existing) {
                const key = try self.arena.allocator().dupe(u8, run_text);
                self.run_bytes += key.len;
                entry.key_ptr.* = key;
                entry.value_ptr.* = @intCast(self.order.items.len);
                try self.order.append(gpa, key);
            }
            id = entry.value_ptr.*;
            self.after.items[code] = id + 1;
        }
        try putVarint(&self.seq, gpa, id);
        try putVarint(&self.seq, gpa, next);
        self.prev_code = next;
        self.run.clearRetainingCapacity();
    }

    /// Appends document text (never an array's own text).
    pub fn text(self: *Builder, t: []const u8) !void {
        const gpa = self.gpa;
        if (!self.planned) {
            try self.planBlock();
            self.planned = true;
        }
        // The text from `lit` is not in a run yet, the text from `seen` not in the context.
        var lit: usize = 0;
        var seen: usize = 0;
        var i: usize = 0;
        while (true) {
            i = nextNumberStart(t, i);
            if (i >= t.len) break;
            const n = numberLen(t, i);
            if (n == 0) {
                i += 1;
                continue;
            }
            try self.context(t[seen..i]);
            seen = i;
            const sk = self.ctx.items;
            const key = contextHash(sk[sk.len -| context_len..]);
            const slot = self.slot_of.get(key) orelse slot: {
                if (self.cols.items.len == max_slots) {
                    // Every slot is taken: a number in a new place stays in the text.
                    i += n;
                    continue;
                }
                const new: u32 = @intCast(self.cols.items.len);
                try self.cols.append(gpa, .empty);
                try self.slot_of.put(gpa, key, new);
                break :slot new;
            };
            try self.ctx.append(gpa, number_mark);
            try self.endRunWith(t[lit..i], 2 + @as(u64, slot));
            if (slot < self.direct.items.len and self.direct.items[slot]) {
                if (canonicalInt(t[i..][0..n])) |x| {
                    const d = x -% self.int_prev.items[slot];
                    self.int_prev.items[slot] = x;
                    try putVarint(&self.ints.items[slot], gpa, @bitCast((d << 1) ^ (d >> 63)));
                } else {
                    // Not an integer after all: this slot goes back to text for the block.
                    try self.undirect(slot);
                    try self.cols.items[slot].appendSlice(gpa, t[i..][0..n]);
                    try self.cols.items[slot].append(gpa, '\n');
                }
            } else {
                try self.cols.items[slot].appendSlice(gpa, t[i..][0..n]);
                try self.cols.items[slot].append(gpa, '\n');
            }
            self.numbers += 1;
            i += n;
            lit = i;
            seen = i;
        }
        try self.run.appendSlice(gpa, t[lit..]);
        try self.context(t[seen..]);
    }

    /// An array position.
    pub fn array(self: *Builder) !void {
        try self.endRun(1);
    }

    /// Turns a direct slot's deltas back into text values.
    fn undirect(self: *Builder, slot: usize) !void {
        const gpa = self.gpa;
        const bytes = self.ints.items[slot].items;
        var p: usize = 0;
        var x: i64 = 0;
        var buf: [64]u8 = undefined;
        while (p < bytes.len) {
            const z = try getVarint(bytes, &p);
            x +%= @as(i64, @bitCast((z >> 1) ^ (0 -% (z & 1))));
            try self.cols.items[slot].appendSlice(gpa, formatInt(&buf, x));
            try self.cols.items[slot].append(gpa, '\n');
        }
        self.ints.items[slot].clearRetainingCapacity();
        self.direct.items[slot] = false;
    }

    /// Marks which slots code integers directly in the coming block.
    fn planBlock(self: *Builder) !void {
        const gpa = self.gpa;
        const n = self.choices.items.len;
        try self.direct.resize(gpa, n);
        try self.int_prev.resize(gpa, n);
        while (self.ints.items.len < n) try self.ints.append(gpa, .empty);
        const recheck = self.blocks % 16 == 0;
        for (0..n) |k| {
            self.direct.items[k] = !recheck and self.choices.items[k].kind == 1;
            self.int_prev.items[k] = 0;
            self.ints.items[k].clearRetainingCapacity();
        }
    }

    /// Ends the block and serializes its runs (a fresh flag, then only the runs new in this
    /// block), sequence (left in `seq`), and columns (every slot so far).
    pub fn finish(self: *Builder, runs: *std.ArrayList(u8), columns: *std.ArrayList(u8), zc: *zipir.deflate.Compressor) !void {
        const gpa = self.gpa;
        try self.endRun(0);
        try putVarint(runs, gpa, @intFromBool(self.fresh));
        try putVarint(runs, gpa, self.order.items.len - self.sent_runs);
        for (self.order.items[self.sent_runs..]) |r| {
            try putVarint(runs, gpa, r.len);
            try runs.appendSlice(gpa, r);
        }
        self.sent_runs = self.order.items.len;
        while (self.choices.items.len < self.cols.items.len) try self.choices.append(gpa, .{});
        try encodeColumns(gpa, self.cols.items, columns, zc, self.choices.items, self.blocks % 16 == 0, self.ints.items, self.direct.items);
        self.blocks += 1;
    }

    /// Starts the next block: the sequence and column values go, the dictionary and slots
    /// stay unless they passed their caps.
    pub fn nextBlock(self: *Builder) void {
        self.planned = false;
        self.seq.clearRetainingCapacity();
        var kept: usize = 0;
        for ([_][]std.ArrayList(u8){ self.cols.items, self.ints.items }) |lists| for (lists) |*c| {
            kept += c.capacity;
            c.clearRetainingCapacity();
        };
        if (kept > max_kept_bytes) for ([_][]std.ArrayList(u8){ self.cols.items, self.ints.items }) |lists| {
            for (lists) |*c| c.clearAndFree(self.gpa);
        };
        self.fresh = false;
        if (self.run_bytes > max_run_bytes or self.cols.items.len == max_slots) {
            self.ids.clearRetainingCapacity();
            self.order.clearRetainingCapacity();
            _ = self.arena.reset(.retain_capacity);
            self.slot_of.clearRetainingCapacity();
            for (self.cols.items) |*c| c.deinit(self.gpa);
            self.cols.clearRetainingCapacity();
            self.choices.clearRetainingCapacity();
            self.after.clearRetainingCapacity();
            self.sent_runs = 0;
            self.run_bytes = 0;
            self.fresh = true;
        }
    }
};

/// Read side of the run dictionary, kept across blocks: each block's runs blob says whether
/// it starts over and appends its new runs. Texts carry 32 bytes of padding for vector copies.
pub const Runs = struct {
    gpa: Allocator,
    text: std.ArrayList(u8) = .empty,
    /// (offset, length) of each run in `text`.
    spans: std.ArrayList([2]u32) = .empty,

    pub fn deinit(self: *Runs) void {
        self.text.deinit(self.gpa);
        self.spans.deinit(self.gpa);
    }

    pub fn add(self: *Runs, blob: []const u8) !void {
        var p: usize = 0;
        switch (try getVarint(blob, &p)) {
            // Only a block before has a dictionary to add to, and only one the writer would keep.
            0 => if (self.text.items.len == 0 or self.text.items.len - 32 > max_run_bytes) return error.BadRuns,
            1 => {
                self.text.clearRetainingCapacity();
                self.spans.clearRetainingCapacity();
            },
            else => return error.BadRuns,
        }
        const n = try getVarint(blob, &p);
        if (n > blob.len or n > max_runs - self.spans.items.len) return error.BadRuns;
        if (self.text.items.len > 0) self.text.shrinkRetainingCapacity(self.text.items.len - 32);
        try self.spans.ensureUnusedCapacity(self.gpa, @intCast(n));
        for (0..@intCast(n)) |_| {
            const len = try getVarint(blob, &p);
            if (len > blob.len - p) return error.BadRuns;
            self.spans.appendAssumeCapacity(.{ @intCast(self.text.items.len), @intCast(len) });
            try self.text.appendSlice(self.gpa, blob[p..][0..@intCast(len)]);
            p += @intCast(len);
        }
        if (p != blob.len) return error.BadRuns;
        try self.text.appendNTimes(self.gpa, 0, 32);
    }

    pub fn get(self: *const Runs, id: u64) ![]const u8 {
        if (id >= self.spans.items.len) return error.BadRun;
        const sp = self.spans.items[@intCast(id)];
        return self.text.items[sp[0]..][0..sp[1]];
    }

    /// Bytes readable from a run's start.
    pub fn readable(self: *const Runs, t: []const u8) usize {
        return @intFromPtr(self.text.items.ptr) + self.text.items.len - @intFromPtr(t.ptr);
    }
};

/// Read side of the columns: one cursor per slot into the decoded column bytes.
pub const Columns = struct {
    bytes: []const u8,
    /// Per slot, its entry in `slots`, or `empty_slot` when it holds no values this block.
    index: []u32,
    slots: []Slot,
    /// Render space for integer and float slots, with 32 bytes of slack at the end.
    area: []u8,
    /// Formatted values; 32 bytes of slack behind the text for vector copies.
    scratch: [64]u8 = undefined,

    /// All of one slot's read state, so a lookup touches one place.
    const Slot = struct {
        kind: u8 = 0,
        mode: u8 = 0,
        /// Text and integers: the next byte. Floats: the next layout byte.
        cursor: usize = 0,
        /// Text and integers: the column end. Floats: the end of the layout bytes.
        end: usize = 0,
        /// Integers: the previous value. Floats with differences: the previous bits.
        prev: u64 = 0,
        nd: usize = 0,
        nd_end: usize = 0,
        bits: usize = 0,
        bits_end: usize = 0,
        esc: usize = 0,
        col_end: usize = 0,
        index: usize = 0,
        values: usize = 0,
        /// Rendered values (length byte, text) in this slot's part of `area`.
        rpos: usize = 0,
        rend: usize = 0,
        rbase: usize = 0,
        /// An escaped text too long for the area, returned after the rendered ones before it.
        pending: ?[]const u8 = null,
    };

    const empty_slot = std.math.maxInt(u32);

    /// Integer and float values are rendered `batch` at a time into the slot's area part.
    const batch = 8;
    const part = batch * 49;

    pub fn init(gpa: Allocator, data: []const u8) !Columns {
        var p: usize = 0;
        const n64 = try getVarint(data, &p);
        if (n64 > max_slots) return error.BadColumns;
        const n: usize = @intCast(n64);
        // Most slots are empty in any one block, so only the others get read state.
        const header = p;
        var filled: usize = 0;
        var lens_total: usize = 0;
        for (0..n) |_| {
            const kd = try getVarint(data, &p);
            const len = try getVarint(data, &p);
            if (kd > 2 or len > data.len or (len == 0 and kd != 0)) return error.BadColumns;
            filled += @intFromBool(len != 0);
            lens_total += @intCast(len);
        }
        if (data.len - p != lens_total) return error.BadColumns;
        const index = try gpa.alloc(u32, n);
        errdefer gpa.free(index);
        const slots = try gpa.alloc(Slot, filled);
        errdefer gpa.free(slots);
        var at = p;
        p = header;
        var k: usize = 0;
        var rendered: usize = 0;
        for (index) |*ix| {
            const kd: u8 = @intCast(try getVarint(data, &p));
            const len: usize = @intCast(try getVarint(data, &p));
            if (len == 0) {
                ix.* = empty_slot;
                continue;
            }
            ix.* = @intCast(k);
            const sl = &slots[k];
            k += 1;
            sl.* = .{ .kind = kd, .cursor = at, .end = at + len, .col_end = at + len };
            at += len;
            if (sl.kind != 0) {
                sl.rbase = rendered * part;
                sl.rpos = sl.rbase;
                sl.rend = sl.rbase;
                rendered += 1;
            }
            if (sl.kind == 2) {
                // count, mode, then layout, digit-count and bits streams, then escapes.
                var q = sl.cursor;
                const col = data[0..sl.col_end];
                const count = try getVarint(col, &q);
                if (q >= col.len) return error.BadColumns;
                sl.mode = col[q];
                q += 1;
                var starts: [3]usize = undefined;
                var ends: [3]usize = undefined;
                for (&starts, &ends) |*st, *en| {
                    const plen = try getVarint(col, &q);
                    if (plen > col.len - q) return error.BadColumns;
                    st.* = q;
                    q += @intCast(plen);
                    en.* = q;
                }
                if (count != ends[0] - starts[0]) return error.BadColumns;
                const w: usize = if (sl.mode & mode_wide != 0) 8 else 4;
                const nbits = ends[2] - starts[2];
                if (sl.mode & mode_planes != 0 and nbits % w != 0) return error.BadColumns;
                sl.cursor = starts[0];
                sl.end = ends[0];
                sl.nd = starts[1];
                sl.nd_end = ends[1];
                sl.bits = starts[2];
                sl.bits_end = ends[2];
                sl.esc = q;
                sl.values = nbits / w;
            }
        }
        const area = try gpa.alloc(u8, rendered * part + 32);
        return .{ .bytes = data, .index = index, .slots = slots, .area = area };
    }

    pub fn deinit(self: *Columns, gpa: Allocator) void {
        gpa.free(self.index);
        gpa.free(self.slots);
        gpa.free(self.area);
    }

    /// Bytes readable from `v.ptr` (column bytes carry `pad` bytes of padding).
    pub fn readable(self: *const Columns, v: []const u8, pad: usize) usize {
        const vp = @intFromPtr(v.ptr);
        const a = @intFromPtr(self.area.ptr);
        if (vp >= a and vp < a + self.area.len) return a + self.area.len - vp;
        return @intFromPtr(self.bytes.ptr) + self.bytes.len + pad - vp;
    }

    /// Renders up to `batch` values of an integer or float slot.
    fn fill(self: *Columns, sl: *Slot) !void {
        var o = sl.rbase;
        var k: usize = 0;
        while (k < batch and sl.cursor < sl.end) : (k += 1) {
            const t = try self.one(sl);
            if (t.len > 48) {
                // Only escaped texts get this long; they stay valid in the column bytes.
                sl.pending = t;
                k += 1;
                break;
            }
            self.area[o] = @intCast(t.len);
            @memcpy(self.area[o + 1 ..][0..t.len], t);
            o += 1 + t.len;
        }
        if (k == 0) return error.BadColumns;
        sl.rpos = sl.rbase;
        sl.rend = o;
    }

    pub inline fn varint(bytes: []const u8, p: *usize) !u64 {
        if (p.* < bytes.len and bytes[p.*] < 0x80) {
            p.* += 1;
            return bytes[p.* - 1];
        }
        return getVarint(bytes, p);
    }

    /// The next value of `slot` as text; valid until the next call.
    pub fn next(self: *Columns, slot: u64) ![]const u8 {
        if (slot >= self.index.len) return error.BadSlot;
        const ix = self.index[@intCast(slot)];
        if (ix == empty_slot) return error.BadColumns;
        const sl = &self.slots[ix];
        switch (sl.kind) {
            0 => {
                // `bytes` carries 16 bytes of padding, so one vector compare finds most newlines.
                const from = sl.cursor;
                var nl = from;
                while (true) {
                    const v: @Vector(16, u8) = self.bytes.ptr[nl..][0..16].*;
                    const hit: u16 = @bitCast(v == @as(@Vector(16, u8), @splat('\n')));
                    if (hit != 0) {
                        nl += @ctz(hit);
                        break;
                    }
                    nl += 16;
                    if (nl >= sl.end) return error.BadColumns;
                }
                if (nl >= sl.end) return error.BadColumns;
                sl.cursor = nl + 1;
                return self.bytes[from..nl];
            },
            else => {
                if (sl.rpos == sl.rend) {
                    if (sl.pending) |t| {
                        sl.pending = null;
                        return t;
                    }
                    try self.fill(sl);
                    if (sl.rpos == sl.rend) if (sl.pending) |t| {
                        sl.pending = null;
                        return t;
                    };
                }
                const len = self.area[sl.rpos];
                const t = self.area[sl.rpos + 1 ..][0..len];
                sl.rpos += 1 + len;
                return t;
            },
        }
    }

    /// Decodes one integer or float value of `sl` into `scratch`.
    fn one(self: *Columns, sl: *Slot) ![]const u8 {
        if (sl.kind == 1) {
            const z = try varint(self.bytes[0..sl.end], &sl.cursor);
            const d: i64 = @bitCast((z >> 1) ^ (0 -% (z & 1)));
            const x = @as(i64, @bitCast(sl.prev)) +% d;
            sl.prev = @bitCast(x);
            return formatInt(&self.scratch, x);
        }
        if (sl.cursor >= sl.end) return error.BadColumns;
        const layout = self.bytes[sl.cursor];
        sl.cursor += 1;
        if (layout == escape_layout) {
            var q = sl.esc;
            const len = try getVarint(self.bytes[0..sl.col_end], &q);
            if (len > sl.col_end - q) return error.BadColumns;
            sl.esc = q + @as(usize, @intCast(len));
            return self.bytes[q..sl.esc];
        }
        if (sl.nd >= sl.nd_end) return error.BadColumns;
        const n = self.bytes[sl.nd];
        sl.nd += 1;
        var bits: u64 = 0;
        if (sl.mode & mode_planes != 0) {
            const wide = sl.mode & mode_wide != 0;
            if ((layout & numfmt.f64_bit != 0) != wide or sl.index >= sl.values) return error.BadColumns;
            const at = sl.bits + sl.index;
            const stride = sl.values;
            bits = @as(u64, self.bytes[at]) | @as(u64, self.bytes[at + stride]) << 8 |
                @as(u64, self.bytes[at + 2 * stride]) << 16 | @as(u64, self.bytes[at + 3 * stride]) << 24;
            if (wide) bits |= @as(u64, self.bytes[at + 4 * stride]) << 32 | @as(u64, self.bytes[at + 5 * stride]) << 40 |
                @as(u64, self.bytes[at + 6 * stride]) << 48 | @as(u64, self.bytes[at + 7 * stride]) << 56;
            sl.index += 1;
            if (sl.mode & mode_delta != 0) {
                bits = if (wide) bits +% sl.prev else @as(u32, @truncate(bits +% sl.prev));
                sl.prev = bits;
            }
        } else {
            const w: usize = if (layout & numfmt.f64_bit != 0) 8 else 4;
            if (sl.bits_end - sl.bits < w) return error.BadColumns;
            var le: [8]u8 = @splat(0);
            @memcpy(le[0..w], self.bytes[sl.bits..][0..w]);
            sl.bits += w;
            bits = std.mem.readInt(u64, &le, .little);
        }
        return numfmt.render(self.scratch[0..48], numfmt.value(bits, layout), n, layout) orelse error.BadColumns;
    }

    pub fn done(self: *const Columns) bool {
        for (self.slots) |sl| {
            if (sl.cursor != sl.end or sl.rpos != sl.rend or sl.pending != null) return false;
            if (sl.kind == 2) {
                if (sl.esc != sl.col_end or sl.nd != sl.nd_end) return false;
                if (sl.mode & mode_planes != 0) {
                    if (sl.index != sl.values) return false;
                } else if (sl.bits != sl.bits_end) return false;
            }
        }
        return true;
    }
};

fn formatInt(buf: *[64]u8, x: i64) []const u8 {
    var u: u64 = @abs(x);
    var i: usize = 20;
    while (u >= 100) {
        i -= 2;
        buf[i..][0..2].* = numfmt.pairs[@intCast(u % 100)];
        u /= 100;
    }
    if (u >= 10) {
        i -= 2;
        buf[i..][0..2].* = numfmt.pairs[@intCast(u)];
    } else {
        i -= 1;
        buf[i] = @intCast('0' + u);
    }
    if (x < 0) {
        i -= 1;
        buf[i] = '-';
    }
    return buf[i..20];
}

/// Appends `value` as unsigned LEB128, the varint of every section.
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
        // The tenth byte holds the 64th bit and nothing else.
        if (s == 63 and b > 1) return error.Overflow;
        value |= @as(u64, b & 0x7f) << s;
        if (b & 0x80 == 0) return value;
        s += 7;
    }
}

// --- Tests ---

/// Rebuilds one block's text from its runs, sequence, and columns, with `array` at each array.
fn rebuildBlock(gpa: Allocator, runs: *Runs, b: *Builder, zc: *zipir.deflate.Compressor, array: []const u8, out: *std.ArrayList(u8)) !void {
    var runs_blob: std.ArrayList(u8) = .empty;
    defer runs_blob.deinit(gpa);
    var columns: std.ArrayList(u8) = .empty;
    defer columns.deinit(gpa);
    try b.finish(&runs_blob, &columns, zc);
    try runs.add(runs_blob.items);
    const n = columns.items.len;
    try columns.appendNTimes(gpa, 0, 32);
    var cols = try Columns.init(gpa, columns.items[0..n]);
    defer cols.deinit(gpa);
    var p: usize = 0;
    while (true) {
        const id = try Columns.varint(b.seq.items, &p);
        const next = try Columns.varint(b.seq.items, &p);
        try out.appendSlice(gpa, try runs.get(id));
        if (next == 0) break;
        if (next == 1) try out.appendSlice(gpa, array) else try out.appendSlice(gpa, try cols.next(next - 2));
    }
    try std.testing.expectEqual(b.seq.items.len, p);
    try std.testing.expect(cols.done());
}

test "[property] - [exact text model]: runs, sequence, and columns rebuild the text" {
    const gpa = std.testing.allocator;
    const zc = try gpa.create(zipir.deflate.Compressor);
    defer gpa.destroy(zc);
    const pieces = [_][]const u8{
        "<a n=\"1\" v=\"767.998291015625\"/>\x01\x02\x03 <b n=\"-2\"/><binary>",
        "</binary><a n=\"3\" v=\"1.5e09\"/> A1_2-3 1e 5. -x .5 <binary>",
        "</binary> 007 end 9 <i n=\"-17\"/><i n=\"9223372036854775\"/><j n=\"-0\"/><f v=\"0.0\"/><f v=\"1234567890123456789012345678901234567890123456789012345678901234567890.5\"/>",
    };
    var b = Builder.init(gpa);
    defer b.deinit();
    var runs: Runs = .{ .gpa = gpa };
    defer runs.deinit();
    for (pieces, 0..) |piece, k| {
        try b.text(piece);
        if (k + 1 < pieces.len) try b.array();
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try rebuildBlock(gpa, &runs, &b, zc, "", &out);
    try std.testing.expectEqualStrings(pieces[0] ++ pieces[1] ++ pieces[2], out.items);
}

test "[regression] - [exact text model]: an integer slot that meets a non-integer falls back to text" {
    const gpa = std.testing.allocator;
    const zc = try gpa.create(zipir.deflate.Compressor);
    defer gpa.destroy(zc);
    var b = Builder.init(gpa);
    defer b.deinit();
    var runs: Runs = .{ .gpa = gpa };
    defer runs.deinit();
    const blocks = [_][]const u8{
        "<s i=\"1\"/><s i=\"2\"/><s i=\"3\"/>",
        "<s i=\"4\"/><s i=\"5\"/><s i=\"007\"/><s i=\"8\"/>",
        "<s i=\"9\"/><s i=\"-9223372036854775807\"/><s i=\"-10\"/>",
    };
    for (blocks) |doc| {
        try b.text(doc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try rebuildBlock(gpa, &runs, &b, zc, "", &out);
        try std.testing.expectEqualStrings(doc, out.items);
        b.nextBlock();
    }
}

test "[regression] - [exact text model]: numbers in ever new places keep bounded column storage" {
    var limited: std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = .{ .requested_memory_limit = 6 << 20 };
    defer std.testing.expectEqual(.ok, limited.deinit()) catch @panic("leak");
    var b = Builder.init(limited.allocator());
    defer b.deinit();
    // Each block's numbers follow a text no other block has, so they open a slot of their own.
    var line: [256]u8 = @splat('7');
    line[line.len - 1] = '\n';
    for (0..64) |block| {
        @memset(line[0..context_len], 'a' + @as(u8, @intCast(block % 26)));
        line[0] = 'A' + @as(u8, @intCast(block / 26));
        for (0..512) |_| try b.text(&line);
        b.nextBlock();
    }
    try std.testing.expectEqual(@as(usize, 64), b.cols.items.len);
}

test "[property] - [exact text model]: a float column with a long escaped value reads back in order" {
    const gpa = std.testing.allocator;
    const zc = try gpa.create(zipir.deflate.Compressor);
    defer gpa.destroy(zc);
    var trial: Trial = .{ .zc = zc, .out = .init(gpa) };
    defer trial.deinit();
    var col: std.ArrayList(u8) = .empty;
    defer col.deinit(gpa);
    const vals = [_][]const u8{ "1.5", "2.25", "3.125", "1234567890123456789012345678901234567890123456789012345678901234567890.5", "4.5", "5.75", "6.0", "7.5", "8.25", "9.125", "10.5", "11.0" };
    for (vals) |v| {
        try col.appendSlice(gpa, v);
        try col.append(gpa, '\n');
    }
    var coded: std.ArrayList(u8) = .empty;
    defer coded.deinit(gpa);
    try std.testing.expect(try floatColumnMode(gpa, &trial, col.items, &coded, null, null));
    var blob: std.ArrayList(u8) = .empty;
    defer blob.deinit(gpa);
    try putVarint(&blob, gpa, 1);
    try putVarint(&blob, gpa, 2);
    try putVarint(&blob, gpa, coded.items.len);
    try blob.appendSlice(gpa, coded.items);
    const n = blob.items.len;
    try blob.appendNTimes(gpa, 0, 32);
    var cols = try Columns.init(gpa, blob.items[0..n]);
    defer cols.deinit(gpa);
    for (vals) |v| try std.testing.expectEqualStrings(v, try cols.next(0));
    try std.testing.expect(cols.done());
}

test "[failure] - [exact text model]: a float column whose value count is wrong is refused" {
    const gpa = std.testing.allocator;
    // One slot of floats: count, mode, one layout byte, one digit count, the four bits of 1.5.
    for ([_]u8{ 0, 1, 2 }) |count| {
        const column = [_]u8{ count, 0, 1, 0, 1, 2, 4, 0, 0, 0xc0, 0x3f };
        const blob = [_]u8{ 1, 2, column.len } ++ column ++ @as([32]u8, @splat(0));
        if (count != 1) {
            try std.testing.expectError(error.BadColumns, Columns.init(gpa, blob[0 .. 3 + column.len]));
            continue;
        }
        var cols = try Columns.init(gpa, blob[0 .. 3 + column.len]);
        defer cols.deinit(gpa);
        try std.testing.expectEqualStrings("1.5", try cols.next(0));
        try std.testing.expect(cols.done());
    }
}

test "[edge] - [exact text model]: a varint takes ten bytes and no bit past the 64th" {
    const ones: [9]u8 = @splat(0xff);
    for ([_]struct { last: u8, value: ?u64 }{ .{ .last = 1, .value = std.math.maxInt(u64) }, .{ .last = 2, .value = null }, .{ .last = 0x81, .value = null } }) |case| {
        var at: usize = 0;
        const bytes = ones ++ [_]u8{ case.last, 0 };
        if (case.value) |v| try std.testing.expectEqual(v, try getVarint(&bytes, &at)) else try std.testing.expectError(error.Overflow, getVarint(&bytes, &at));
    }
}

test "[property] - [exact text model]: with every slot taken, numbers in new places stay in the text" {
    const gpa = std.testing.allocator;
    const zc = try gpa.create(zipir.deflate.Compressor);
    defer gpa.destroy(zc);
    var b = Builder.init(gpa);
    defer b.deinit();
    var runs: Runs = .{ .gpa = gpa };
    defer runs.deinit();
    // A hashed place for each number, and one place that comes back throughout.
    var doc: std.ArrayList(u8) = .empty;
    defer doc.deinit(gpa);
    for (0..max_slots + 500) |k| {
        for (std.fmt.hex(std.hash.int(k) *% 0x9E3779B97F4A7C15 +% k)) |c| try doc.append(gpa, 'a' + c % 16);
        try doc.print(gpa, "{d}<a-place-that-returns-with-enough-text-before-it=\"{d}\">", .{ k % 7, k });
    }
    for (0..2) |round| {
        try b.text(doc.items);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try rebuildBlock(gpa, &runs, &b, zc, "", &out);
        try std.testing.expectEqualStrings(doc.items, out.items);
        try std.testing.expectEqual(@as(usize, max_slots), b.cols.items.len);
        b.nextBlock();
        // A full slot map starts over, so the next block can open its own.
        try std.testing.expectEqual(@as(usize, 0), b.cols.items.len);
        try std.testing.expect(b.fresh);
        _ = round;
    }
}

test "[fuzz] - [exact text model]: damaged columns read as errors or values, never out of bounds" {
    const gpa = std.testing.allocator;
    const zc = try gpa.create(zipir.deflate.Compressor);
    defer gpa.destroy(zc);
    var b = Builder.init(gpa);
    defer b.deinit();
    for (0..200) |k| {
        var buf: [96]u8 = undefined;
        try b.text(try std.fmt.bufPrint(&buf, "<p i=\"{d}\" v=\"{d:.5}\" f=\"{e}\" t=\"x{d}\"/>", .{ k, @as(f64, @floatFromInt(k)) * 1.25, @as(f32, @floatFromInt(k)) / 3.0, k % 7 }));
    }
    var runs_blob: std.ArrayList(u8) = .empty;
    defer runs_blob.deinit(gpa);
    var columns: std.ArrayList(u8) = .empty;
    defer columns.deinit(gpa);
    try b.finish(&runs_blob, &columns, zc);
    var prng = std.Random.DefaultPrng.init(61);
    const r = prng.random();
    const n = columns.items.len;
    const bad = try gpa.alloc(u8, n + 32);
    defer gpa.free(bad);
    for (0..2000) |_| {
        @memcpy(bad[0..n], columns.items);
        @memset(bad[n..], 0);
        for (0..1 + r.uintLessThan(usize, 3)) |_| bad[r.uintLessThan(usize, n)] = r.int(u8);
        var cols = Columns.init(gpa, bad[0..n]) catch continue;
        defer cols.deinit(gpa);
        for (0..cols.index.len) |slot| {
            for (0..300) |_| _ = cols.next(slot) catch break;
        }
    }
}

test "[property] - [exact text model]: the vector search matches indexOf" {
    var prng = std.Random.DefaultPrng.init(56);
    const r = prng.random();
    var hay: [3000]u8 = undefined;
    for (&hay) |*c| c.* = "<bina>ry"[r.uintLessThan(usize, 8)];
    for (0..200) |k| {
        if (k % 3 == 0) @memcpy(hay[r.uintLessThan(usize, 2990)..][0..8], "<binary>");
        const from = r.uintLessThan(usize, 3000);
        try std.testing.expectEqual(std.mem.indexOfPos(u8, &hay, from, "<binary>"), find(&hay, from, "<binary>"));
    }
}
