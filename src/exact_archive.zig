//! The exact mode's block stream: an mzML document as blocks of text model and array chunks,
//! written and read in one pass with memory bounded by the block size.
//!
//! The encoder cuts the document at `<binary>` elements. Each array whose Base64 text is
//! canonical leaves the text (`exact_arrays.zig`), a long one in pieces of `max_array_bytes`;
//! the rest of the document goes to the text model (`exact_text.zig`). Once a block holds
//! `block_bytes` of source it is written, after an array or, where text runs on without one,
//! before a tag: one block record with the document sections, then the block's array chunks in
//! the order the decoder needs them, so the decoder reads every record exactly when it uses it.
//! The text dictionary, the column choices, the reference window, and each stream's tables carry
//! over from block to block; both sides keep them the same.
//!
//! The codec reads and writes through C-callable callbacks (`Source`, `Sink`), so the same code
//! can run as a separately compiled x86-64-v3 instance (`exact_dispatch.zig`).

const std = @import("std");
const zipir = @import("zipir");
const arrays = @import("exact_arrays.zig");
const text = @import("exact_text.zig");

const Allocator = std.mem.Allocator;
const n_streams = arrays.stream_count;

/// Where the codec reads its input: `read` fills up to `len` bytes of `buf` and returns how
/// many, 0 at the end, or a negative value on failure.
pub const Source = extern struct {
    ctx: *anyopaque,
    read: *const fn (ctx: *anyopaque, buf: [*]u8, len: usize) callconv(.c) isize,
};

/// Where the codec writes its output: `write` takes all `len` bytes or returns false.
pub const Sink = extern struct {
    ctx: *anyopaque,
    write: *const fn (ctx: *anyopaque, bytes: [*]const u8, len: usize) callconv(.c) bool,
};

pub const Error = error{
    OutOfMemory,
    /// The source's `read` failed.
    ReadFailed,
    /// The sink's `write` failed.
    WriteFailed,
    /// The archive breaks the block stream's rules or is truncated.
    InvalidArchive,
    /// A block passes the format's limits.
    DocumentTooLarge,
};

/// `Error` as one byte, for the C-callable entry points.
pub const Status = enum(u8) {
    ok = 0,
    out_of_memory = 1,
    read_failed = 2,
    write_failed = 3,
    invalid_archive = 4,
    document_too_large = 5,

    pub fn of(result: Error!void) Status {
        result catch |e| return switch (e) {
            error.OutOfMemory => .out_of_memory,
            error.ReadFailed => .read_failed,
            error.WriteFailed => .write_failed,
            error.InvalidArchive => .invalid_archive,
            error.DocumentTooLarge => .document_too_large,
        };
        return .ok;
    }

    pub fn check(self: Status) Error!void {
        return switch (self) {
            .ok => {},
            .out_of_memory => error.OutOfMemory,
            .read_failed => error.ReadFailed,
            .write_failed => error.WriteFailed,
            .invalid_archive => error.InvalidArchive,
            .document_too_large => error.DocumentTooLarge,
        };
    }
};

/// Source bytes per block.
pub const block_bytes = 512 << 10;
/// Text that runs this far past `block_bytes` without an array ends the block at its next '<',
/// and after as much again at any byte, so a block holds less than 640 KiB of text.
const text_slack = 64 << 10;
/// Bytes of recent arrays both sides keep for references.
const ref_window_bytes = 256 << 10;
/// Decoded bytes of the largest array: a longer one is written as several, each at an array
/// position of its own. Whole Base64 groups and values, and whole chunks of every plane.
pub const max_array_bytes = 3 << 20;
const max_array_text = max_array_bytes / 3 * 4;
/// Largest sum of a block's four section lengths, and largest deflate stream of them. A block has
/// less than 640 KiB of text, and its sections take a few bytes for each byte of it at most.
const max_section_bytes = 8 << 20;
/// Source bytes held for scanning; an array that needs more grows the window for its next piece.
const window_bytes = 192 << 10;
/// The deflate preset of the document sections.
const section_preset: zipir.Preset = .even;

/// Record kinds: 0 ends the archive; 1 to `n_streams` is a chunk of stream `kind - 1`.
const block_record: u8 = 0x80;
const end_record: u8 = 0;

const open_tag = "<binary>";
const close_tag = "</binary>";

/// Writes the block stream of the document read from `source` to `sink`.
pub fn encode(gpa: Allocator, source: Source, sink: Sink) Error!void {
    encodeStream(gpa, source, sink) catch |e| return switch (e) {
        error.OutOfMemory, error.ReadFailed, error.WriteFailed, error.DocumentTooLarge => |x| x,
        // The chunk coders' own refusals are handled where they occur.
        else => unreachable,
    };
}

/// Restores the document from the block stream read from `source` into `sink`. Every record,
/// length, and table is checked; the document checksum is the caller's.
pub fn decode(gpa: Allocator, source: Source, sink: Sink) Error!void {
    decodeStream(gpa, source, sink) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.ReadFailed => error.ReadFailed,
        error.WriteFailed => error.WriteFailed,
        else => error.InvalidArchive,
    };
}

// --- Callback adapters ---

const SourceReader = struct {
    interface: std.Io.Reader,
    source: Source,
    failed: bool = false,

    fn init(source: Source, buffer: []u8) SourceReader {
        return .{ .source = source, .interface = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 } };
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *SourceReader = @alignCast(@fieldParentPtr("interface", r));
        const dest = limit.slice(try w.writableSliceGreedy(1));
        const n = self.source.read(self.source.ctx, dest.ptr, dest.len);
        if (n < 0) {
            self.failed = true;
            return error.ReadFailed;
        }
        if (n == 0) return error.EndOfStream;
        w.advance(@intCast(n));
        return @intCast(n);
    }
};

const SinkWriter = struct {
    interface: std.Io.Writer,
    sink: Sink,

    fn init(sink: Sink, buffer: []u8) SinkWriter {
        return .{ .sink = sink, .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *SinkWriter = @alignCast(@fieldParentPtr("interface", w));
        try self.put(w.buffered());
        w.end = 0;
        var written: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.put(bytes);
            written += bytes.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| try self.put(last);
        return written + last.len * splat;
    }

    fn put(self: *SinkWriter, bytes: []const u8) std.Io.Writer.Error!void {
        if (bytes.len != 0 and !self.sink.write(self.sink.ctx, bytes.ptr, bytes.len)) return error.WriteFailed;
    }
};

// --- Encode ---

/// What the `<binaryDataArray>` around the next `<binary>` declares, followed through the text
/// as it streams by (its start tag may have left the read window).
const Declared = struct {
    seen: bool = false,
    raw: bool = false,
    w64: bool = false,
    w32: bool = false,

    fn feed(self: *Declared, t: []const u8) void {
        var rest = t;
        var last: ?usize = null;
        var from: usize = 0;
        while (text.find(t, from, "<binaryDataArray")) |at| {
            last = at;
            from = at + 16;
        }
        if (last) |at| {
            self.* = .{ .seen = true };
            rest = t[at..];
        }
        if (!self.seen) return;
        // The five accessions that matter share "MS:10005"; their last two digits tell them apart.
        from = 0;
        while (text.find(rest, from, "MS:10005")) |at| {
            from = at + 8;
            if (rest.len - at < 10) break;
            const d = rest[at + 8 ..][0..2];
            if (std.mem.eql(u8, d, "76")) self.raw = true;
            if (std.mem.eql(u8, d, "23") or std.mem.eql(u8, d, "22")) self.w64 = true;
            if (std.mem.eql(u8, d, "21") or std.mem.eql(u8, d, "19")) self.w32 = true;
        }
    }

    fn width(self: Declared) arrays.Width {
        if (!self.seen) return .unknown;
        if (!self.raw) return .compressed;
        if (self.w64) return .w64;
        if (self.w32) return .w32;
        return .unknown;
    }
};

/// An array position, in document order: text that stayed inline, a reference into the
/// window, or a new array.
const Event = union(enum) { inline_text, ref: u64, new: struct { kind: arrays.Kind, len: usize, scale: u4 = 0 } };

const BlockEncoder = struct {
    gpa: Allocator,
    ce: arrays.ChunkEncoder,
    tables: [n_streams]arrays.TableState = @splat(.{}),
    model: text.Builder,
    streams: [n_streams]std.ArrayList(u8) = @splat(.empty),
    /// The block's chunk records (stream number plus one, then the chunk), and per stream the
    /// (offset, length, raw length) of each in coding order.
    records: std.ArrayList(u8) = .empty,
    record_index: [n_streams]std.ArrayList([3]u32) = @splat(.empty),
    events: std.ArrayList(Event) = .empty,
    window: arrays.RefWindow,
    decoded: std.ArrayList(u8) = .empty,
    deltas: std.ArrayList(u32) = .empty,
    source_bytes: usize = 0,
    declared: Declared = .{},

    fn init(gpa: Allocator) !BlockEncoder {
        return .{ .gpa = gpa, .ce = try .init(gpa), .model = .init(gpa), .window = .{ .gpa = gpa, .cap = ref_window_bytes, .index = true } };
    }

    fn deinit(self: *BlockEncoder) void {
        const gpa = self.gpa;
        self.ce.deinit();
        self.model.deinit();
        for (&self.streams) |*x| x.deinit(gpa);
        self.records.deinit(gpa);
        for (&self.record_index) |*x| x.deinit(gpa);
        self.events.deinit(gpa);
        self.window.deinit();
        self.decoded.deinit(gpa);
        self.deltas.deinit(gpa);
    }

    fn reset(self: *BlockEncoder) void {
        self.model.nextBlock();
        for (&self.streams) |*x| x.clearRetainingCapacity();
        self.events.clearRetainingCapacity();
        self.source_bytes = 0;
    }

    /// Adds document text, ending the block where the text runs on without an array.
    fn addText(self: *BlockEncoder, w: *std.Io.Writer, t: []const u8) !void {
        const soft = block_bytes + text_slack;
        var rest = t;
        while (self.source_bytes + rest.len > soft) {
            const hard = soft + text_slack - self.source_bytes;
            const from = soft -| self.source_bytes;
            const cut = std.mem.indexOfScalarPos(u8, rest[0..@min(rest.len, hard)], from, '<') orelse
                if (rest.len >= hard) hard else break;
            try self.addPiece(rest[0..cut]);
            try self.write(w);
            self.reset();
            rest = rest[cut..];
        }
        try self.addPiece(rest);
    }

    fn addPiece(self: *BlockEncoder, t: []const u8) !void {
        self.declared.feed(t);
        self.source_bytes += t.len;
        try self.model.text(t);
    }

    /// Writes the block when an array has filled it.
    fn writeIfFull(self: *BlockEncoder, w: *std.Io.Writer) !void {
        if (self.source_bytes < block_bytes) return;
        try self.write(w);
        self.reset();
    }

    /// An array position whose element text stays in the document text.
    fn inlineArray(self: *BlockEncoder) !void {
        try self.model.array();
        try self.events.append(self.gpa, .inline_text);
    }

    /// An array element's text, or a piece of it, at an array position; false when it stays in
    /// the text.
    fn array(self: *BlockEncoder, t: []const u8) !bool {
        const gpa = self.gpa;
        std.debug.assert(t.len <= max_array_text);
        // Large compressed arrays go to the generic stream as they decode, with no copy beside.
        if (self.declared.width() == .compressed and t.len / 4 * 3 > arrays.RefWindow.max_bytes) {
            const st = &self.streams[0];
            const bytes = try arrays.canonicalBase64Append(gpa, st, t) orelse {
                try self.inlineArray();
                return false;
            };
            try self.model.array();
            self.source_bytes += t.len;
            try self.events.append(gpa, .{ .new = .{ .kind = .generic, .len = bytes.len } });
            if (bytes.len <= arrays.RefWindow.max_bytes) try self.window.add(bytes);
            try self.flushFull(0);
            return true;
        }
        self.decoded.clearRetainingCapacity();
        const bytes = try arrays.canonicalBase64Append(gpa, &self.decoded, t) orelse {
            try self.inlineArray();
            return false;
        };
        try self.model.array();
        self.source_bytes += t.len;
        // Canonical text and bytes correspond one to one, so the bytes are the key.
        if (self.window.find(bytes)) |distance| {
            try self.events.append(gpa, .{ .ref = distance });
            return true;
        }
        // Large arrays stay out of the window: their repeats are rare and the copy would double
        // the memory they need.
        if (bytes.len <= arrays.RefWindow.max_bytes) try self.window.add(bytes);
        const width = self.declared.width();
        if (width == .w64) if (arrays.decimalScale(bytes)) |d| if (try arrays.decimalDeltas(gpa, bytes, d, &self.deltas)) {
            try arrays.scatterDecimal(gpa, &self.streams, self.deltas.items);
            try self.events.append(gpa, .{ .new = .{ .kind = .dec64, .len = bytes.len, .scale = d } });
            const b0 = arrays.base(.dec64);
            for (b0..b0 + 4) |k| try self.flushFull(k);
            return true;
        };
        const kind = arrays.classify(bytes, width);
        try self.events.append(gpa, .{ .new = .{ .kind = kind, .len = bytes.len } });
        if (kind == .generic) {
            // Whole chunks are coded straight from the decoded bytes.
            const cb = arrays.chunkFor(0);
            const st = &self.streams[0];
            var rest = bytes;
            if (st.items.len + rest.len >= cb) {
                const fill = cb - st.items.len;
                try st.appendSlice(gpa, rest[0..fill]);
                try self.emit(0, st.items);
                st.clearRetainingCapacity();
                rest = rest[fill..];
                while (rest.len >= cb) : (rest = rest[cb..]) try self.emit(0, rest[0..cb]);
            }
            try st.appendSlice(gpa, rest);
            return true;
        }
        try arrays.scatter(gpa, &self.streams, kind, bytes);
        const b0 = arrays.base(kind);
        for (b0..b0 + arrays.width(kind)) |k| try self.flushFull(k);
        return true;
    }

    /// Codes `payload` for stream `k` one chunk at a time, each kept as a record.
    fn emit(self: *BlockEncoder, k: usize, payload: []const u8) !void {
        const cb = arrays.chunkFor(k);
        var rest = payload;
        while (rest.len > 0) {
            const piece = rest[0..@min(cb, rest.len)];
            rest = rest[piece.len..];
            const at = self.records.items.len;
            try self.records.append(self.gpa, @intCast(k + 1));
            try arrays.encodeChunk(&self.ce, &self.records, piece, &self.tables[k], k == 0);
            try self.record_index[k].append(self.gpa, .{ @intCast(at), @intCast(self.records.items.len - at), @intCast(piece.len) });
        }
    }

    /// Codes every whole chunk at the front of stream `k` and keeps the rest.
    fn flushFull(self: *BlockEncoder, k: usize) !void {
        const cb = arrays.chunkFor(k);
        const stream = &self.streams[k];
        if (stream.items.len < cb) return;
        const whole = stream.items.len / cb * cb;
        try self.emit(k, stream.items[0..whole]);
        const rest = stream.items.len - whole;
        @memmove(stream.items[0..rest], stream.items[whole..]);
        stream.shrinkRetainingCapacity(rest);
    }

    /// Writes the block: its block record, then its chunk records in decode order.
    fn write(self: *BlockEncoder, w: *std.Io.Writer) !void {
        const gpa = self.gpa;
        // Marks: 0 inline; odd (distance << 1 | 1) a reference into the window; even
        // (len << 9 | scale << 5 | kind << 1) a new array.
        var marks: std.ArrayList(u8) = .empty;
        defer marks.deinit(gpa);
        for (self.events.items) |e| switch (e) {
            .inline_text => try text.putVarint(&marks, gpa, 0),
            .ref => |d| try text.putVarint(&marks, gpa, (d << 1) | 1),
            .new => |n| try text.putVarint(&marks, gpa, (@as(u64, n.len) << 9) | (@as(u64, n.scale) << 5) | (@as(u64, @intFromEnum(n.kind)) << 1)),
        };
        var runs: std.ArrayList(u8) = .empty;
        defer runs.deinit(gpa);
        var columns: std.ArrayList(u8) = .empty;
        defer columns.deinit(gpa);
        try self.model.finish(&runs, &columns, self.ce.zc);
        for (0..n_streams) |k| try self.emit(k, self.streams[k].items);
        const parts = [_][]const u8{ runs.items, self.model.seq.items, marks.items, columns.items };
        const sections = try self.ce.deflateParts(&parts, section_preset);
        var total: usize = 0;
        for (parts) |part| total += part.len;
        if (total > max_section_bytes or sections.len > max_section_bytes or self.model.order.items.len > text.max_runs)
            return error.DocumentTooLarge;
        try w.writeByte(block_record);
        for (parts) |part| try w.writeInt(u32, @intCast(part.len), .little);
        try w.writeInt(u32, @intCast(sections.len), .little);
        try w.writeAll(sections);
        try self.writeRecordsInDecodeOrder(w);
    }

    /// Replays the decoder's reads over the block's arrays (each stream's `take`, planes in
    /// order) and writes each record when the decoder first needs it.
    fn writeRecordsInDecodeOrder(self: *BlockEncoder, w: *std.Io.Writer) !void {
        var next: [n_streams]usize = @splat(0);
        var avail: [n_streams]u64 = @splat(0);
        for (self.events.items) |e| switch (e) {
            .new => |a| {
                const len: u64 = a.len;
                switch (a.kind) {
                    .generic => try self.take(w, &next, &avail, 0, len),
                    .dec64 => for (0..4) |p| try self.take(w, &next, &avail, arrays.base(.dec64) + p, len / 8),
                    else => {
                        const wd = arrays.width(a.kind);
                        for (0..wd) |p| try self.take(w, &next, &avail, arrays.base(a.kind) + p, len / wd);
                    },
                }
            },
            else => {},
        };
        for (0..n_streams) |k| std.debug.assert(next[k] == self.record_index[k].items.len);
        self.records.clearRetainingCapacity();
        for (&self.record_index) |*x| x.clearRetainingCapacity();
    }

    fn take(self: *BlockEncoder, w: *std.Io.Writer, next: *[n_streams]usize, avail: *[n_streams]u64, k: usize, n0: u64) !void {
        var n = n0;
        while (n > 0) {
            if (avail[k] == 0) {
                const e = self.record_index[k].items[next[k]];
                next[k] += 1;
                try w.writeAll(self.records.items[e[0]..][0..e[1]]);
                avail[k] = e[2];
            }
            const t = @min(n, avail[k]);
            avail[k] -= t;
            n -= t;
        }
    }
};

fn encodeStream(gpa: Allocator, source: Source, sink: Sink) !void {
    var out_buffer: [64 * 1024]u8 = undefined;
    var sink_writer: SinkWriter = .init(sink, &out_buffer);
    const w = &sink_writer.interface;
    var be = try BlockEncoder.init(gpa);
    defer be.deinit();
    // The read window holds unconsumed input. Text only passes through it; it grows to hold the
    // next piece of an array.
    var win: std.ArrayList(u8) = .empty;
    defer win.deinit(gpa);
    try win.ensureTotalCapacityPrecise(gpa, window_bytes);
    var start: usize = 0;
    var eof = false;
    // Whether `start` stands in the text of an open `<binary>` element.
    var in_array = false;
    while (true) {
        const view = win.items[start..];
        if (in_array) {
            const end = std.mem.indexOfScalar(u8, view, '<') orelse view.len;
            if (end > max_array_text) {
                in_array = try be.array(view[0..max_array_text]);
                if (in_array) start += max_array_text;
                try be.writeIfFull(w);
                continue;
            }
            if (eof or view.len - end >= close_tag.len) {
                if (std.mem.startsWith(u8, view[end..], close_tag)) {
                    if (try be.array(view[0..end])) start += end;
                } else if (end < view.len) {
                    // Another tag inside the element. One the source ends in is only text.
                    try be.inlineArray();
                }
                in_array = false;
                try be.writeIfFull(w);
                continue;
            }
        } else if (text.find(view, 0, open_tag)) |at| {
            const text_start = at + open_tag.len;
            try be.addText(w, view[0..text_start]);
            start += text_start;
            in_array = true;
            continue;
        } else if (eof) {
            try be.addText(w, view);
            break;
        } else {
            // Hand on everything before the last '<' that cannot start a cut-off "<binary>". A long
            // stretch without one goes on whole but for the last bytes, which could.
            const safe = view.len -| (open_tag.len - 1);
            var cut = std.mem.lastIndexOfScalar(u8, view[0..safe], '<') orelse 0;
            if (cut == 0 and view.len >= window_bytes / 2) cut = safe;
            try be.addText(w, view[0..cut]);
            start += cut;
            if (win.items.len - start >= window_bytes / 2) continue;
        }
        // Refill: drop what is consumed, then read.
        const rest = win.items.len - start;
        @memmove(win.items[0..rest], win.items[start..]);
        win.shrinkRetainingCapacity(rest);
        start = 0;
        if (win.capacity - rest < window_bytes / 2)
            try win.ensureTotalCapacityPrecise(gpa, @min(2 * win.capacity, max_array_text + window_bytes));
        const room = win.allocatedSlice()[rest..];
        const got = source.read(source.ctx, room.ptr, room.len);
        if (got < 0) return error.ReadFailed;
        win.items.len += @intCast(got);
        if (got == 0) eof = true;
    }
    try be.write(w);
    try w.writeByte(end_record);
    try w.flush();
}

// --- Decode ---

/// One array stream, decoded a chunk at a time into a reused buffer; its chunk records are
/// read from the archive when needed.
const StreamReader = struct {
    src: *std.Io.Reader,
    stream: u8,
    record: std.ArrayList(u8) = .empty,
    buf: []u8 = &.{},
    cur: []const u8 = &.{},
    scratch: std.ArrayList(u8) = .empty,
    zd: *arrays.Lz.SliceDecoder,
    ts: *arrays.TableState,
    cache: *arrays.DecodeCache,

    fn nextChunk(self: *StreamReader, gpa: Allocator) !void {
        if (try self.src.takeByte() != self.stream + 1) return error.InvalidArchive;
        var head: [9]u8 = undefined;
        try self.src.readSliceAll(&head);
        const raw_len = std.mem.readInt(u32, head[1..5], .little);
        const len = std.mem.readInt(u32, head[5..9], .little);
        if (raw_len == 0 or raw_len > arrays.chunkFor(self.stream) or len > arrays.max_coded_chunk) return error.InvalidArchive;
        try self.record.resize(gpa, len);
        try self.src.readSliceAll(self.record.items);
        // Sized to the chunks met so far, so small documents touch little memory.
        if (self.buf.len < raw_len) {
            if (self.buf.len != 0) gpa.free(self.buf);
            self.buf = &.{};
            self.buf = try gpa.alloc(u8, raw_len);
        }
        const dest = self.buf[0..raw_len];
        try arrays.decodeChunk(gpa, self.zd, head[0], self.record.items, dest, self.ts, self.cache);
        self.cur = dest;
    }

    /// Returns the next `n` bytes; valid until the next call.
    fn take(self: *StreamReader, gpa: Allocator, n: usize) ![]const u8 {
        if (self.cur.len >= n) {
            const out = self.cur[0..n];
            self.cur = self.cur[n..];
            return out;
        }
        self.scratch.clearRetainingCapacity();
        var need = n;
        while (need > 0) {
            if (self.cur.len == 0) try self.nextChunk(gpa);
            const k = @min(need, self.cur.len);
            try self.scratch.appendSlice(gpa, self.cur[0..k]);
            self.cur = self.cur[k..];
            need -= k;
        }
        return self.scratch.items;
    }
};

fn zip(comptime T: type, comptime n: usize, a: @Vector(n, T), b: @Vector(n, T)) @Vector(2 * n, T) {
    const mask = comptime blk: {
        var m: [2 * n]i32 = undefined;
        for (0..n) |k| {
            m[2 * k] = k;
            m[2 * k + 1] = ~@as(i32, k);
        }
        break :blk m;
    };
    return @shuffle(T, a, b, mask);
}

/// Sixteen 8-byte values from eight byte planes.
inline fn join8(planes: *const [8][]const u8, i: usize) @Vector(16, u64) {
    var q: [8]@Vector(16, u8) = undefined;
    inline for (0..8) |p| q[p] = planes[p][i..][0..16].*;
    var h: [4]@Vector(16, u16) = undefined;
    inline for (0..4) |k| h[k] = @bitCast(zip(u8, 16, q[2 * k], q[2 * k + 1]));
    const w0: @Vector(16, u32) = @bitCast(zip(u16, 16, h[0], h[1]));
    const w1: @Vector(16, u32) = @bitCast(zip(u16, 16, h[2], h[3]));
    return @bitCast(zip(u32, 16, w0, w1));
}

/// Sixteen 4-byte values from four byte planes.
inline fn join4(planes: *const [4][]const u8, i: usize) @Vector(16, u32) {
    var q: [4]@Vector(16, u8) = undefined;
    inline for (0..4) |p| q[p] = planes[p][i..][0..16].*;
    const h0: @Vector(16, u16) = @bitCast(zip(u8, 16, q[0], q[1]));
    const h1: @Vector(16, u16) = @bitCast(zip(u8, 16, q[2], q[3]));
    return @bitCast(zip(u16, 16, h0, h1));
}

fn readArray(gpa: Allocator, readers: *[n_streams]StreamReader, kind: arrays.Kind, n: usize, out: []u8) !void {
    const w = arrays.width(kind);
    if (w == 1) {
        @memcpy(out, try readers[0].take(gpa, n));
        return;
    }
    if (n % w != 0) return error.InvalidArchive;
    const count = n / w;
    const b0 = arrays.base(kind);
    const delta = kind == .d64 or kind == .d32;
    if (w == 8) {
        var planes: [8][]const u8 = undefined;
        // Each plane comes from its own reader, so the slices never alias.
        for (0..8) |p| planes[p] = try readers[b0 + p].take(gpa, count);
        var acc: u64 = 0;
        var i: usize = 0;
        while (i + 16 <= count) : (i += 16) {
            const vals: [16]u64 = join8(&planes, i);
            if (delta) {
                var d: [16]u64 = undefined;
                inline for (0..16) |k| {
                    acc +%= vals[k];
                    d[k] = acc;
                }
                out[i * 8 ..][0..128].* = @bitCast(d);
            } else out[i * 8 ..][0..128].* = @bitCast(vals);
        }
        while (i < count) : (i += 1) {
            var v: u64 = 0;
            inline for (0..8) |p| v |= @as(u64, planes[p][i]) << (8 * p);
            if (delta) {
                acc +%= v;
                v = acc;
            }
            std.mem.writeInt(u64, out[i * 8 ..][0..8], v, .little);
        }
    } else {
        var planes: [4][]const u8 = undefined;
        for (0..4) |p| planes[p] = try readers[b0 + p].take(gpa, count);
        var acc: u32 = 0;
        var i: usize = 0;
        while (i + 16 <= count) : (i += 16) {
            const vals: [16]u32 = join4(&planes, i);
            if (delta) {
                var d: [16]u32 = undefined;
                inline for (0..16) |k| {
                    acc +%= vals[k];
                    d[k] = acc;
                }
                out[i * 4 ..][0..64].* = @bitCast(d);
            } else out[i * 4 ..][0..64].* = @bitCast(vals);
        }
        while (i < count) : (i += 1) {
            var v: u32 = 0;
            inline for (0..4) |p| v |= @as(u32, planes[p][i]) << (8 * p);
            if (delta) {
                acc +%= v;
                v = acc;
            }
            std.mem.writeInt(u32, out[i * 4 ..][0..4], v, .little);
        }
    }
}

fn readDecimal(gpa: Allocator, readers: *[n_streams]StreamReader, count: usize, scale: f64, out: []u8) !void {
    const b0 = arrays.base(.dec64);
    var planes: [4][]const u8 = undefined;
    for (0..4) |p| planes[p] = try readers[b0 + p].take(gpa, count);
    var m: i64 = 0;
    var i: usize = 0;
    while (i + 16 <= count) : (i += 16) {
        const zs: [16]u32 = join4(&planes, i);
        inline for (0..16) |k| std.mem.writeInt(u64, out[(i + k) * 8 ..][0..8], arrays.decimalValue(&m, zs[k], scale), .little);
    }
    while (i < count) : (i += 1) {
        var z: u32 = 0;
        inline for (0..4) |p| z |= @as(u32, planes[p][i]) << (8 * p);
        std.mem.writeInt(u64, out[i * 8 ..][0..8], arrays.decimalValue(&m, z, scale), .little);
    }
}

/// Writes the Base64 of `bytes` straight into the writer's buffer.
fn writeBase64(w: *std.Io.Writer, bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len > 0) {
        const room = w.buffer.len - w.end;
        if (room < 8) {
            try w.flush();
            continue;
        }
        const n = if (arrays.encodedLen(rest.len) <= room) rest.len else (room / 4) * 3;
        arrays.base64Encode(try w.writableSlice(arrays.encodedLen(n)), rest[0..n]);
        rest = rest[n..];
    }
}

const ArrayState = struct {
    gpa: Allocator,
    marks: []const u8 = &.{},
    mp: usize = 0,
    readers: *[n_streams]StreamReader = undefined,
    /// The block's allocator, for the stream readers' buffers.
    block_gpa: Allocator = undefined,
    window: *arrays.RefWindow,
    array_buf: std.ArrayList(u8) = .empty,

    fn deinit(self: *ArrayState) void {
        self.array_buf.deinit(self.gpa);
    }

    /// Writes the array the next mark names (nothing for an inline mark).
    fn emit(self: *ArrayState, w: *std.Io.Writer) !void {
        const m = try text.getVarint(self.marks, &self.mp);
        if (m == 0) return;
        if (m & 1 == 1) return writeBase64(w, self.window.get(m >> 1) orelse return error.InvalidArchive);
        const kind = std.enums.fromInt(arrays.Kind, @as(u3, @truncate(m >> 1))) orelse return error.InvalidArchive;
        const scale: u4 = @truncate(m >> 5);
        const len = m >> 9;
        if (m & 0x10 != 0 or len == 0 or len > max_array_bytes) return error.InvalidArchive;
        if (kind != .dec64 and scale != 0) return error.InvalidArchive;
        try self.array_buf.resize(self.gpa, @intCast(len));
        const out = self.array_buf.items;
        if (kind == .dec64) {
            if (len % 8 != 0 or scale > 9) return error.InvalidArchive;
            try readDecimal(self.block_gpa, self.readers, out.len / 8, arrays.pow10f[scale], out);
        } else try readArray(self.block_gpa, self.readers, kind, out.len, out);
        try writeBase64(w, out);
        if (out.len <= arrays.RefWindow.max_bytes) try self.window.add(out);
    }
};

/// Writes `bytes`, moving whole 32-byte blocks when `readable` bytes can be read from
/// `bytes.ptr` and the buffer has room for the overrun (overwritten by the next write).
inline fn put(w: *std.Io.Writer, bytes: []const u8, readable: usize) !void {
    const n = bytes.len;
    const rounded = (n + 31) & ~@as(usize, 31);
    if (readable >= rounded and w.buffer.len - w.end >= rounded) {
        var k: usize = 0;
        while (k < n) : (k += 32) w.buffer[w.end + k ..][0..32].* = bytes.ptr[k..][0..32].*;
        w.end += n;
        return;
    }
    return w.writeAll(bytes);
}

const DecodeState = struct {
    zd: *arrays.Lz.SliceDecoder,
    tables: [n_streams]arrays.TableState = @splat(.{}),
    caches: [n_streams]arrays.DecodeCache,
    runs: text.Runs,
    window: arrays.RefWindow,
};

/// Decodes one block whose sections are in `all` (32 zero bytes after them for vector reads).
fn decodeBlock(gpa: Allocator, st: *DecodeState, array_state: *ArrayState, lens: [4]u32, all: []const u8, src: *std.Io.Reader, w: *std.Io.Writer) !void {
    var parts: [4][]const u8 = undefined;
    var at: usize = 0;
    for (&parts, lens) |*part, len| {
        part.* = all[at..][0..len];
        at += len;
    }
    var readers: [n_streams]StreamReader = undefined;
    for (0..n_streams) |k| readers[k] = .{ .src = src, .stream = @intCast(k), .zd = st.zd, .ts = &st.tables[k], .cache = &st.caches[k] };
    try st.runs.add(parts[0]);
    const seq = parts[1];
    var cols = try text.Columns.init(gpa, parts[3]);
    array_state.marks = parts[2];
    array_state.mp = 0;
    array_state.readers = &readers;
    array_state.block_gpa = gpa;
    var sp: usize = 0;
    while (true) {
        const id = try text.Columns.varint(seq, &sp);
        const next = try text.Columns.varint(seq, &sp);
        const t = try st.runs.get(id);
        try put(w, t, st.runs.readable(t));
        switch (next) {
            0 => break,
            1 => try array_state.emit(w),
            else => {
                const v = try cols.next(next - 2);
                try put(w, v, cols.readable(v, 32));
            },
        }
    }
    if (sp != seq.len or array_state.mp != parts[2].len or !cols.done()) return error.InvalidArchive;
    for (&readers) |*r| if (r.cur.len != 0) return error.InvalidArchive;
}

fn decodeStream(gpa: Allocator, source: Source, sink: Sink) !void {
    var in_buffer: [64 * 1024]u8 = undefined;
    var source_reader: SourceReader = .init(source, &in_buffer);
    const r = &source_reader.interface;
    const out_buffer = try gpa.alloc(u8, 512 << 10);
    defer gpa.free(out_buffer);
    var sink_writer: SinkWriter = .init(sink, out_buffer);
    const w = &sink_writer.interface;

    const zd = try gpa.create(arrays.Lz.SliceDecoder);
    defer gpa.destroy(zd);
    zd.* = .{};
    var st: DecodeState = .{
        .zd = zd,
        .caches = @splat(.{ .gpa = gpa }),
        .runs = .{ .gpa = gpa },
        .window = .{ .gpa = gpa, .cap = ref_window_bytes, .index = false },
    };
    defer {
        for (&st.caches) |*c| c.deinit();
        st.runs.deinit();
        st.window.deinit();
    }
    var array_state: ArrayState = .{ .gpa = gpa, .window = &st.window };
    defer array_state.deinit();
    var sections_z: std.ArrayList(u8) = .empty;
    defer sections_z.deinit(gpa);
    var sections: std.ArrayList(u8) = .empty;
    defer sections.deinit(gpa);
    var block_arena: std.heap.ArenaAllocator = .init(gpa);
    defer block_arena.deinit();
    while (true) {
        const kind = r.takeByte() catch |e| return if (source_reader.failed) e else error.InvalidArchive;
        if (kind == end_record) break;
        if (kind != block_record) return error.InvalidArchive;
        var lens: [4]u32 = undefined;
        for (&lens) |*x| x.* = try r.takeInt(u32, .little);
        const z_len = try r.takeInt(u32, .little);
        var total: u64 = 0;
        for (lens) |x| total += x;
        if (total > max_section_bytes or z_len > max_section_bytes) return error.InvalidArchive;
        // Deflate expands at most 1032 to 1, so longer sections cannot come from `z_len` bytes.
        if (total == 0 or total > 1032 * @as(u64, z_len) + 64) return error.InvalidArchive;
        try sections_z.resize(gpa, z_len);
        try r.readSliceAll(sections_z.items);
        try sections.resize(gpa, @intCast(total + 32));
        @memset(sections.items[@intCast(total)..], 0);
        if (try zd.decode(sections_z.items, sections.items[0..@intCast(total)]) != total) return error.InvalidArchive;
        try decodeBlock(block_arena.allocator(), &st, &array_state, lens, sections.items, r, w);
        _ = block_arena.reset(.retain_capacity);
    }
    // Nothing follows the end record.
    if (r.peekByte()) |_| return error.InvalidArchive else |e| switch (e) {
        error.EndOfStream => {},
        error.ReadFailed => return e,
    }
    try w.flush();
}

// --- Tests ---

const TestSource = struct {
    bytes: []const u8,
    pos: usize = 0,
    /// Largest read handed out, to exercise short reads.
    step: usize,

    fn read(ctx: *anyopaque, buf: [*]u8, len: usize) callconv(.c) isize {
        const self: *TestSource = @ptrCast(@alignCast(ctx));
        const n = @min(len, self.step, self.bytes.len - self.pos);
        @memcpy(buf[0..n], self.bytes[self.pos..][0..n]);
        self.pos += n;
        return @intCast(n);
    }

    fn source(self: *TestSource) Source {
        return .{ .ctx = self, .read = read };
    }
};

const TestSink = struct {
    list: std.ArrayList(u8) = .empty,
    gpa: Allocator,

    fn write(ctx: *anyopaque, bytes: [*]const u8, len: usize) callconv(.c) bool {
        const self: *TestSink = @ptrCast(@alignCast(ctx));
        self.list.appendSlice(self.gpa, bytes[0..len]) catch return false;
        return true;
    }

    fn sink(self: *TestSink) Sink {
        return .{ .ctx = self, .write = write };
    }
};

/// A small mzML-shaped document: every array kind the encoder sorts, repeats, decimals,
/// compressed and non-canonical arrays, and numbers in the text.
fn testDocument(gpa: Allocator, spectra: usize) ![]u8 {
    var doc: std.Io.Writer.Allocating = .init(gpa);
    errdefer doc.deinit();
    const w = &doc.writer;
    try w.writeAll("<?xml version=\"1.0\"?>\n<mzML><run><spectrumList count=\"0\">\n");
    var prng = std.Random.DefaultPrng.init(64);
    const r = prng.random();
    var raw: [8 * 300]u8 = undefined;
    var b64: [4 * 800 + 8]u8 = undefined;
    for (0..spectra) |s| {
        try w.print("<spectrum index=\"{d}\" id=\"scan={d}\" defaultArrayLength=\"300\">\n<cvParam accession=\"MS:1000016\" value=\"{d:.6}\"/>\n", .{ s, s + 1, @as(f64, @floatFromInt(s)) * 0.37 });
        const shapes = [_][]const u8{ "MS:1000523\"/><cvParam accession=\"MS:1000576", "MS:1000521\"/><cvParam accession=\"MS:1000576", "MS:1000523\"/><cvParam accession=\"MS:1000574" };
        for (shapes, 0..) |shape, k| {
            const n: usize = 50 + (s * 7 + k * 13) % 250;
            switch (k) {
                0 => for (0..n) |i| std.mem.writeInt(u64, raw[i * 8 ..][0..8], @bitCast(100.0 + @as(f64, @floatFromInt(i)) * 0.25 + @as(f64, @floatFromInt(s % 3)) * 0.001), .little),
                1 => for (0..n) |i| std.mem.writeInt(u32, raw[i * 4 ..][0..4], @bitCast(@as(f32, @floatFromInt(r.uintLessThan(u32, 100000)))), .little),
                else => r.bytes(raw[0 .. n * 2]),
            }
            const bytes = raw[0..if (k == 1) n * 4 else if (k == 0) n * 8 else n * 2];
            const t = std.base64.standard.Encoder.encode(&b64, bytes);
            try w.print("<binaryDataArray encodedLength=\"{d}\"><cvParam accession=\"{s}\"/><binary>{s}</binary></binaryDataArray>\n", .{ t.len, shape, t });
        }
        // A whitespace-wrapped array stays text; an empty one too.
        if (s % 5 == 0) try w.writeAll("<binaryDataArray><binary>\n  QUJD\n</binary></binaryDataArray><binaryDataArray><binary></binary></binaryDataArray>\n");
        try w.writeAll("</spectrum>\n");
    }
    try w.writeAll("</spectrumList></run></mzML>\n\x01\x02\x03<binary>QUJD");
    return doc.toOwnedSlice();
}

fn roundTrip(gpa: Allocator, doc: []const u8, step: usize) !void {
    var src: TestSource = .{ .bytes = doc, .step = step };
    var archive: TestSink = .{ .gpa = gpa };
    defer archive.list.deinit(gpa);
    try encode(gpa, src.source(), archive.sink());
    var asrc: TestSource = .{ .bytes = archive.list.items, .step = step };
    var out: TestSink = .{ .gpa = gpa };
    defer out.list.deinit(gpa);
    try decode(gpa, asrc.source(), out.sink());
    try std.testing.expectEqualSlices(u8, doc, out.list.items);
}

test "[property] - [exact block stream]: documents round trip across blocks and short reads" {
    const gpa = std.testing.allocator;
    for ([_]usize{ 0, 1, 40, 700 }) |spectra| {
        const doc = try testDocument(gpa, spectra);
        defer gpa.free(doc);
        try roundTrip(gpa, doc, 1 << 30);
        if (spectra <= 40) try roundTrip(gpa, doc, 7);
    }
    try roundTrip(gpa, "", 1 << 30);
    try roundTrip(gpa, "<binary>", 1 << 30);
    try roundTrip(gpa, "<binary>AAAA</binary", 1 << 30);
}

/// Blocks of an archive whose document has no arrays: block records up to the end record.
fn countTextBlocks(archive: []const u8) !usize {
    var at: usize = 0;
    var blocks: usize = 0;
    while (archive[at] == block_record) : (blocks += 1) {
        at += 21 + std.mem.readInt(u32, archive[at + 17 ..][0..4], .little);
    }
    try std.testing.expectEqual(archive.len - 1, at);
    return blocks;
}

test "[regression] - [exact block stream]: text without arrays codes in bounded memory" {
    const gpa = std.testing.allocator;
    const doc = try gpa.alloc(u8, 3 << 20);
    defer gpa.free(doc);
    for ([_][]const u8{ "<offset idRef=\"scan=123\">4567</offset>\n", "no tag in 0.125 of this text " }) |line| {
        for (doc, 0..) |*c, i| c.* = line[i % line.len];
        var limited: std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = .{ .requested_memory_limit = 6 << 20 };
        defer std.testing.expectEqual(.ok, limited.deinit()) catch @panic("leak");

        var src: TestSource = .{ .bytes = doc, .step = 1 << 30 };
        var archive: TestSink = .{ .gpa = gpa };
        defer archive.list.deinit(gpa);
        try encode(limited.allocator(), src.source(), archive.sink());
        try std.testing.expect(try countTextBlocks(archive.list.items) >= doc.len / (640 << 10));

        var asrc: TestSource = .{ .bytes = archive.list.items, .step = 1 << 30 };
        var out: TestSink = .{ .gpa = gpa };
        defer out.list.deinit(gpa);
        try decode(limited.allocator(), asrc.source(), out.sink());
        try std.testing.expectEqualSlices(u8, doc, out.list.items);
    }
}

test "[property] - [exact block stream]: arrays of one and of several pieces code in bounded memory" {
    const gpa = std.testing.allocator;
    const head = "<binaryDataArray><cvParam accession=\"MS:1000523\"/><cvParam accession=\"MS:1000576\"/><binary>";
    const tail = "</binary></binaryDataArray>\n";
    const piece = 3 << 20;
    const raw = try gpa.alloc(u8, 2 * piece + 8);
    defer gpa.free(raw);
    for (0..raw.len / 8) |i| std.mem.writeInt(u64, raw[i * 8 ..][0..8], @bitCast(400.0 + @as(f64, @floatFromInt(i % 9973)) * 0.0137), .little);
    for ([_]usize{ piece, 2 * piece + 8 }) |n| {
        var doc: std.ArrayList(u8) = .empty;
        defer doc.deinit(gpa);
        try doc.appendSlice(gpa, head);
        const b64 = try doc.addManyAsSlice(gpa, std.base64.standard.Encoder.calcSize(n));
        _ = std.base64.standard.Encoder.encode(b64, raw[0..n]);
        try doc.appendSlice(gpa, tail);
        var limited: std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = .{ .requested_memory_limit = 32 << 20 };
        defer std.testing.expectEqual(.ok, limited.deinit()) catch @panic("leak");

        var src: TestSource = .{ .bytes = doc.items, .step = 1 << 30 };
        var archive: TestSink = .{ .gpa = gpa };
        defer archive.list.deinit(gpa);
        try encode(limited.allocator(), src.source(), archive.sink());
        // Well under the array's bytes: every piece was coded as values, none left in the text.
        try std.testing.expect(archive.list.items.len * 2 < n);

        var asrc: TestSource = .{ .bytes = archive.list.items, .step = 1 << 30 };
        var out: TestSink = .{ .gpa = gpa };
        defer out.list.deinit(gpa);
        try decode(limited.allocator(), asrc.source(), out.sink());
        try std.testing.expectEqualSlices(u8, doc.items, out.list.items);
    }
}

test "[property] - [exact block stream]: the archive does not depend on how the source is read" {
    const gpa = std.testing.allocator;
    const doc = try testDocument(gpa, 40);
    defer gpa.free(doc);
    var first: TestSink = .{ .gpa = gpa };
    defer first.list.deinit(gpa);
    for ([_]usize{ 1 << 30, 4093, 7 }) |step| {
        var src: TestSource = .{ .bytes = doc, .step = step };
        var archive: TestSink = .{ .gpa = gpa };
        defer archive.list.deinit(gpa);
        try encode(gpa, src.source(), archive.sink());
        if (first.list.items.len == 0) try first.list.appendSlice(gpa, archive.list.items);
        try std.testing.expectEqualSlices(u8, first.list.items, archive.list.items);
    }
}

/// Appends a block record holding these sections.
fn appendBlock(gpa: Allocator, archive: *std.ArrayList(u8), sections: [4][]const u8) !void {
    var ce: arrays.ChunkEncoder = try .init(gpa);
    defer ce.deinit();
    const z = try ce.deflateParts(&sections, .fast);
    try archive.append(gpa, block_record);
    for ([_]usize{ sections[0].len, sections[1].len, sections[2].len, sections[3].len, z.len }) |n| {
        try archive.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(n))));
    }
    try archive.appendSlice(gpa, z);
}

/// A runs section: `fresh`, then `count` runs of `len` spaces.
fn runsSection(gpa: Allocator, fresh: u8, count: usize, len: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, fresh);
    try text.putVarint(&out, gpa, count);
    for (0..count) |_| {
        try text.putVarint(&out, gpa, len);
        try out.appendNTimes(gpa, ' ', len);
    }
    return out.toOwnedSlice(gpa);
}

/// Decodes the blocks followed by the end record with little memory: a reader that allocates
/// for a limit it should refuse fails with `OutOfMemory` instead.
fn decodeCrafted(gpa: Allocator, blocks: []const u8) !usize {
    var limited: std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = .{ .requested_memory_limit = 12 << 20 };
    defer std.testing.expectEqual(.ok, limited.deinit()) catch @panic("leak");
    const archive = try std.mem.concat(gpa, u8, &.{ blocks, &.{end_record} });
    defer gpa.free(archive);
    var src: TestSource = .{ .bytes = archive, .step = 1 << 30 };
    var out: TestSink = .{ .gpa = gpa };
    defer out.list.deinit(gpa);
    try decode(limited.allocator(), src.source(), out.sink());
    return out.list.items.len;
}

test "[failure] - [exact block stream]: refuses a block or dictionary past the format's limits" {
    const gpa = std.testing.allocator;
    const stop = [_]u8{ 0, 0 };
    var archive: std.ArrayList(u8) = .empty;
    defer archive.deinit(gpa);

    // The dictionary: runs in one block, and run text that a later block may still add to.
    for ([_]usize{ text.max_runs, text.max_runs + 1 }) |count| {
        archive.clearRetainingCapacity();
        const runs = try runsSection(gpa, 1, count, 0);
        defer gpa.free(runs);
        try appendBlock(gpa, &archive, .{ runs, &stop, "", &.{0} });
        const got = decodeCrafted(gpa, archive.items);
        if (count <= text.max_runs) try std.testing.expectEqual(@as(usize, 0), try got) else try std.testing.expectError(error.InvalidArchive, got);
    }
    for ([_]usize{ text.max_run_bytes, text.max_run_bytes + 1 }) |len| {
        archive.clearRetainingCapacity();
        const runs = try runsSection(gpa, 1, 1, len);
        defer gpa.free(runs);
        try appendBlock(gpa, &archive, .{ runs, &stop, "", &.{0} });
        try appendBlock(gpa, &archive, .{ &.{ 0, 0 }, &stop, "", &.{0} });
        const got = decodeCrafted(gpa, archive.items);
        if (len <= text.max_run_bytes) try std.testing.expectEqual(2 * len, try got) else try std.testing.expectError(error.InvalidArchive, got);
    }

    // Column slots, each holding the one value 0 that the sequence takes.
    for ([_]usize{ text.max_slots, text.max_slots + 1 }) |count| {
        archive.clearRetainingCapacity();
        var seq: std.ArrayList(u8) = .empty;
        defer seq.deinit(gpa);
        var columns: std.ArrayList(u8) = .empty;
        defer columns.deinit(gpa);
        try text.putVarint(&columns, gpa, count);
        try columns.appendNTimes(gpa, 1, 2 * count);
        try columns.appendNTimes(gpa, 0, count);
        for (0..count) |slot| {
            try seq.append(gpa, 0);
            try text.putVarint(&seq, gpa, 2 + slot);
        }
        try seq.appendSlice(gpa, &stop);
        try appendBlock(gpa, &archive, .{ &.{ 1, 1, 0 }, seq.items, "", columns.items });
        const got = decodeCrafted(gpa, archive.items);
        if (count <= text.max_slots) try std.testing.expectEqual(count, try got) else try std.testing.expectError(error.InvalidArchive, got);
    }

    // Section lengths and an array length, refused as declared.
    for ([_][5]u32{ .{ max_section_bytes, 2, 0, 1, 64 << 10 }, .{ 3, 2, 0, 1, max_section_bytes + 1 } }) |lens| {
        archive.clearRetainingCapacity();
        try archive.append(gpa, block_record);
        for (lens) |n| try archive.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u32, n)));
        try archive.appendNTimes(gpa, 0, 64 << 10);
        try std.testing.expectError(error.InvalidArchive, decodeCrafted(gpa, archive.items));
    }
    for ([_]u64{ max_array_bytes + 8, 64 << 20 }) |len| {
        archive.clearRetainingCapacity();
        var marks: std.ArrayList(u8) = .empty;
        defer marks.deinit(gpa);
        try text.putVarint(&marks, gpa, len << 9);
        try appendBlock(gpa, &archive, .{ &.{ 1, 1, 0 }, &.{ 0, 1, 0, 0 }, marks.items, &.{0} });
        try std.testing.expectError(error.InvalidArchive, decodeCrafted(gpa, archive.items));
    }

    // The first block has no dictionary to add to.
    archive.clearRetainingCapacity();
    try appendBlock(gpa, &archive, .{ &.{ 0, 1, 0 }, &stop, "", &.{0} });
    try std.testing.expectError(error.InvalidArchive, decodeCrafted(gpa, archive.items));
}

test "[fuzz] - [exact block stream]: damaged and truncated archives fail without reaching past their data" {
    const gpa = std.testing.allocator;
    const doc = try testDocument(gpa, 60);
    defer gpa.free(doc);
    var src: TestSource = .{ .bytes = doc, .step = 1 << 30 };
    var archive: TestSink = .{ .gpa = gpa };
    defer archive.list.deinit(gpa);
    try encode(gpa, src.source(), archive.sink());
    const good = archive.list.items;
    var prng = std.Random.DefaultPrng.init(65);
    const r = prng.random();
    const bad = try gpa.alloc(u8, good.len + 1);
    defer gpa.free(bad);
    for (0..300) |k| {
        @memcpy(bad[0..good.len], good);
        var len = good.len;
        switch (k % 3) {
            0 => len = r.uintLessThan(usize, good.len),
            1 => for (0..1 + r.uintLessThan(usize, 4)) |_| {
                bad[r.uintLessThan(usize, good.len)] = r.int(u8);
            },
            else => {
                bad[good.len] = 0;
                len = good.len + 1;
            },
        }
        var asrc: TestSource = .{ .bytes = bad[0..len], .step = 1 << 30 };
        var out: TestSink = .{ .gpa = gpa };
        defer out.list.deinit(gpa);
        if (decode(gpa, asrc.source(), out.sink())) |_| {
            // A change the format cannot see (inside deflate's slack, say) may still decode;
            // the document checksum in the header is what rejects it.
            try std.testing.expect(k % 3 == 1);
        } else |e| try std.testing.expectEqual(error.InvalidArchive, e);
    }
}
