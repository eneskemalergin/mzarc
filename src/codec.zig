//! `.mzarc` file header, global order table, and block orchestration.
//! Fail closed on bad magic/version, truncation, and order-table corruption.
//! Block scratch arenas are reset, not individually freed.

const std = @import("std");
const binary_reader = @import("binary_reader");
const block = @import("block");

const Allocator = std.mem.Allocator;

fn monotonicNs(io: std.Io) u64 {
    return @truncate(@as(u96, @bitCast(std.Io.Clock.now(.awake, io).nanoseconds)));
}

/// Prints `[label timing]` lines for the phases between consecutive `marks`: each in milliseconds
/// with the total, then each as a share of the total.
fn printTiming(comptime label: []const u8, names: []const []const u8, marks: []const u64) void {
    std.debug.assert(marks.len == names.len + 1);
    const total = marks[marks.len - 1] - marks[0];
    const total_f: f64 = @floatFromInt(total);
    var buffer: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    inline for (.{ false, true }) |shares| {
        w.writeAll("[" ++ label ++ " timing] ") catch return;
        for (names, 0..) |name, i| {
            const part: f64 = @floatFromInt(marks[i + 1] - marks[i]);
            if (i != 0) w.writeAll("  ") catch return;
            if (shares) {
                w.print("{s}={d:.1}%", .{ name, if (total == 0) 0.0 else part * 100.0 / total_f }) catch return;
            } else {
                w.print("{s}={d:.2}ms", .{ name, part / 1_000_000.0 }) catch return;
            }
        }
        if (!shares) w.print("  total={d:.2}ms", .{total_f / 1_000_000.0}) catch return;
        w.writeByte('\n') catch return;
    }
    std.debug.print("{s}", .{w.buffered()});
}

pub const magic = "MZAR".*;
pub const header_len = 32;
pub const version_major: u16 = 1;
pub const version_minor: u16 = 0;

pub const flag_lossless: u32 = 0b0000_0001;
pub const flag_contains_ms1: u32 = 0b0000_0010;
pub const flag_contains_ms2: u32 = 0b0000_0100;
pub const flag_has_global_order: u32 = 0b0000_1000;
const valid_file_flags = flag_lossless | flag_contains_ms1 | flag_contains_ms2 |
    flag_has_global_order;

pub const MAX_FILE_SPECTRA: usize = 500_000;
pub const MAX_FILE_BLOCKS: usize = 500_000;

const ENCODE_READER_BUFFER_LEN = 16 * 1024;

pub const FileHeader = struct {
    magic_bytes: [4]u8,
    version_major: u16,
    version_minor: u16,
    flags: u32,
    block_size: u16,
    reserved0: u16,
    spectrum_count: u32,
    block_count: u32,
    total_peaks: u64,
};

pub const EncodeOptions = struct {
    block_options: block.EncodeOptions = .{},
    block_size: u16 = 128,
    verbose_timing: bool = false,
};

pub const DecodeOptions = struct {
    verbose_timing: bool = false,
};

pub const BlockInfo = struct {
    offset: usize,
    total_bytes: usize,
    header: block.BlockHeader,
    byte_breakdown: block.BlockByteBreakdown,
};

fn percentGain(raw_bytes: usize, stored_bytes: usize) f64 {
    if (raw_bytes == 0 or stored_bytes >= raw_bytes) return 0.0;
    return (1.0 - (@as(f64, @floatFromInt(stored_bytes)) / @as(f64, @floatFromInt(raw_bytes)))) * 100.0;
}

fn intensityModeLabel(mode: block.IntensityEncodingMode) []const u8 {
    return switch (mode) {
        .raw_plain => "raw",
        .split_plain => "split",
        .split_rans => "split+rANS",
        .lossy_plain => "lossy",
        .lossy_rans => "lossy+rANS",
    };
}

fn maybePrintBlockStats(block_index: u32, stats: block.BlockEncodeStats, options: EncodeOptions) void {
    if (!options.block_options.verbose_blocks) return;
    std.debug.print(
        "[block {} ms{}] peaks={} nspec={} mz layout={s} rans={s} raw={} stored={} gain={d:.2}% est={} intensity mode={s} rans={s} base={} stored={} raw_f32={} gain={d:.2}% est={} payload={}\n",
        .{
            block_index,
            stats.ms_level,
            stats.total_peaks,
            stats.spectrum_count,
            "first-split",
            if (stats.mz_rans_used) "yes" else "no",
            stats.mz_raw_bytes,
            stats.mz_stored_bytes,
            percentGain(stats.mz_raw_bytes, stats.mz_stored_bytes),
            stats.mz_estimated_rans_bytes,
            intensityModeLabel(stats.intensity_mode),
            if (stats.intensity_rans_used) "yes" else "no",
            stats.intensity_base_bytes,
            stats.intensity_stored_bytes,
            stats.intensity_raw_f32_bytes,
            percentGain(stats.intensity_base_bytes, stats.intensity_stored_bytes),
            stats.intensity_estimated_rans_bytes,
            stats.payload_bytes,
        },
    );
}

pub const FileByteBreakdown = struct {
    file_header_bytes: usize = 0,
    global_order_bytes: usize = 0,
    block_header_bytes: usize = 0,
    scan_id_bytes: usize = 0,
    rt_bytes: usize = 0,
    precursor_bytes: usize = 0,
    peak_count_bytes: usize = 0,
    mz_metadata_bytes: usize = 0,
    mz_payload_bytes: usize = 0,
    intensity_metadata_bytes: usize = 0,
    intensity_payload_bytes: usize = 0,
    total_bytes: usize = 0,
};

pub const Inspection = struct {
    header: FileHeader,
    blocks: []BlockInfo,
    ms1_block_count: usize,
    ms2_block_count: usize,
    ms1_spectra: usize,
    ms2_spectra: usize,
    byte_breakdown: FileByteBreakdown,
};

/// What `inspect` reports about a whole file.
pub const Summary = struct {
    header: FileHeader,
    ms1_block_count: usize,
    ms2_block_count: usize,
    ms1_spectra: usize,
    ms2_spectra: usize,
    byte_breakdown: FileByteBreakdown,
};

/// One row of `inspect --blocks`, kept small because a file may hold 500,000 blocks.
pub const BlockRow = struct {
    total_peaks: u32,
    mz_payload_bytes: u32,
    intensity_payload_bytes: u32,
    spectrum_count: u16,
    ms_level: u8,
    mz_bit_width: u8,
    intensity_bit_width: u8,
};

fn addBlockBytes(total: *FileByteBreakdown, block_bytes: block.BlockByteBreakdown) !void {
    inline for (std.meta.fields(block.BlockByteBreakdown)) |field| {
        const name = if (comptime std.mem.eql(u8, field.name, "header_bytes")) "block_header_bytes" else field.name;
        @field(total, name) = try std.math.add(usize, @field(total, name), @field(block_bytes, field.name));
    }
}

fn readIntLe(comptime T: type, bytes: []const u8) T {
    return std.mem.readInt(T, bytes[0..@sizeOf(T)], .little);
}

fn parseHeader(bytes: []const u8) !FileHeader {
    if (bytes.len < header_len) return error.UnexpectedEndOfStream;

    const parsed: FileHeader = .{
        .magic_bytes = bytes[0..4].*,
        .version_major = readIntLe(u16, bytes[4..6]),
        .version_minor = readIntLe(u16, bytes[6..8]),
        .flags = readIntLe(u32, bytes[8..12]),
        .block_size = readIntLe(u16, bytes[12..14]),
        .reserved0 = readIntLe(u16, bytes[14..16]),
        .spectrum_count = readIntLe(u32, bytes[16..20]),
        .block_count = readIntLe(u32, bytes[20..24]),
        .total_peaks = readIntLe(u64, bytes[24..32]),
    };

    if (!std.mem.eql(u8, &parsed.magic_bytes, &magic)) return error.InvalidMagic;
    if (parsed.version_major != version_major or parsed.version_minor != version_minor) {
        return error.UnsupportedVersion;
    }
    try validateFileHeaderResources(parsed);

    return parsed;
}

fn validateFileHeaderResources(header: FileHeader) !void {
    if ((header.flags & ~valid_file_flags) != 0) return error.UnsupportedFileFlags;
    if (header.reserved0 != 0) return error.NonzeroReserved;
    if (header.block_size == 0 or header.block_size > block.MAX_BLOCK_SPECTRA) {
        return error.InvalidBlockSize;
    }
    if (header.spectrum_count > MAX_FILE_SPECTRA or header.block_count > MAX_FILE_BLOCKS) {
        return error.FileResourceLimit;
    }
    if (header.block_count > header.spectrum_count) return error.BlockCountMismatch;
    if ((header.spectrum_count == 0) != (header.block_count == 0)) {
        return error.BlockCountMismatch;
    }

    const max_total_peaks = try std.math.mul(u64, header.block_count, block.MAX_BLOCK_PEAKS);
    if (header.total_peaks > max_total_peaks) return error.FileResourceLimit;
}

/// Checks one block header on its own and against the file header.
fn validateBlockForFile(header: FileHeader, block_header: block.BlockHeader) !void {
    try block.validateBlockHeaderResources(block_header);
    if (block_header.spectrum_count > header.block_size) return error.InvalidBlockSize;
    const block_is_lossless = (block_header.flags &
        (block.flag_lossless_mz_f32 | block.flag_lossless_mz_f64)) != 0;
    if (block_is_lossless != ((header.flags & flag_lossless) != 0)) {
        return error.FileFlagsMismatch;
    }
}

/// Running spectrum and peak counts over a file's blocks, checked against its header.
const BlockTally = struct {
    header: FileHeader,
    ms1_blocks: usize = 0,
    ms2_blocks: usize = 0,
    ms1_spectra: u64 = 0,
    ms2_spectra: u64 = 0,
    peaks: u64 = 0,

    fn add(self: *BlockTally, block_header: block.BlockHeader) !void {
        switch (block_header.ms_level) {
            1 => {
                self.ms1_blocks += 1;
                self.ms1_spectra = try std.math.add(u64, self.ms1_spectra, block_header.spectrum_count);
            },
            2 => {
                self.ms2_blocks += 1;
                self.ms2_spectra = try std.math.add(u64, self.ms2_spectra, block_header.spectrum_count);
            },
            else => return error.UnsupportedMsLevel,
        }
        self.peaks = try std.math.add(u64, self.peaks, block_header.total_peaks);
        if (self.ms1_spectra + self.ms2_spectra > self.header.spectrum_count or self.peaks > self.header.total_peaks) {
            return error.FileCountMismatch;
        }
    }

    fn finish(self: BlockTally) !void {
        if (self.ms1_spectra + self.ms2_spectra != self.header.spectrum_count or self.peaks != self.header.total_peaks) {
            return error.FileCountMismatch;
        }
        if (((self.header.flags & flag_contains_ms1) != 0) != (self.ms1_spectra != 0) or
            ((self.header.flags & flag_contains_ms2) != 0) != (self.ms2_spectra != 0))
        {
            return error.FileFlagsMismatch;
        }
    }
};

fn writeHeaderInto(bytes: []u8, header: FileHeader) void {
    std.mem.copyForwards(u8, bytes[0..4], &header.magic_bytes);
    std.mem.writeInt(u16, bytes[4..6], header.version_major, .little);
    std.mem.writeInt(u16, bytes[6..8], header.version_minor, .little);
    std.mem.writeInt(u32, bytes[8..12], header.flags, .little);
    std.mem.writeInt(u16, bytes[12..14], header.block_size, .little);
    std.mem.writeInt(u16, bytes[14..16], header.reserved0, .little);
    std.mem.writeInt(u32, bytes[16..20], header.spectrum_count, .little);
    std.mem.writeInt(u32, bytes[20..24], header.block_count, .little);
    std.mem.writeInt(u64, bytes[24..32], header.total_peaks, .little);
}

fn writeOrderEntry(bytes: []u8, entry_index: usize, value: u32) !void {
    const start = try std.math.mul(usize, entry_index, @sizeOf(u32));
    std.mem.writeInt(u32, bytes[start..][0..@sizeOf(u32)], value, .little);
}

fn globalOrderTableLen(spectrum_count: u32) !usize {
    return try std.math.mul(usize, spectrum_count, @sizeOf(u32));
}

/// Fills `order` from a raw global order table, rejecting an entry out of range or repeated.
fn decodeOrderTable(allocator: Allocator, raw: []const u8, order: []u32) !void {
    const seen = try allocator.alloc(bool, order.len);
    defer allocator.free(seen);
    @memset(seen, false);
    for (order, 0..) |*entry, file_index| {
        const original_index = readIntLe(u32, raw[file_index * @sizeOf(u32) ..]);
        if (original_index >= order.len or seen[original_index]) return error.InvalidOrderTable;
        seen[original_index] = true;
        entry.* = original_index;
    }
}

fn readValidatedGlobalOrderAlloc(allocator: Allocator, header: FileHeader, bytes: []const u8) ![]u32 {
    const order = try allocator.alloc(u32, header.spectrum_count);
    errdefer allocator.free(order);
    try decodeOrderTable(allocator, bytes[header_len..], order);
    return order;
}

fn totalPeaks(spectra: []const binary_reader.RawSpectrum) !u64 {
    var total: u64 = 0;
    for (spectra) |spectrum| {
        total = try std.math.add(u64, total, spectrum.mz.len);
    }
    return total;
}

fn flushBlock(
    file_bytes: *std.ArrayList(u8),
    allocator: Allocator,
    scratch_arena: *std.heap.ArenaAllocator,
    spectra: []const binary_reader.RawSpectrum,
    options: EncodeOptions,
    block_count: *u32,
) !void {
    const encoded = try block.encodeBlockDetailed(allocator, scratch_arena.allocator(), spectra, options.block_options);
    defer encoded.deinit(allocator);
    _ = scratch_arena.reset(.retain_capacity);
    maybePrintBlockStats(block_count.*, encoded.stats, options);
    try file_bytes.appendSlice(allocator, encoded.bytes);
    block_count.* += 1;
}

fn appendFilteredStreamBlocks(
    file_bytes: *std.ArrayList(u8),
    allocator: Allocator,
    spectra: []const binary_reader.RawSpectrum,
    level: u8,
    options: EncodeOptions,
    order_entries: []u32,
    order_cursor: *usize,
    block_count: *u32,
) !usize {
    const block_capacity = @as(usize, options.block_size);
    var matched: usize = 0;
    const block_spectra = try allocator.alloc(binary_reader.RawSpectrum, block_capacity);
    defer allocator.free(block_spectra);

    var scratch_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch_arena.deinit();

    var used: usize = 0;
    var block_peaks: usize = 0;
    for (spectra, 0..) |spectrum, spectrum_index| {
        if (spectrum.ms_level == level) {
            if (try block.blockNeedsFlush(used, block_peaks, spectrum.mz.len, block_capacity)) {
                try flushBlock(file_bytes, allocator, &scratch_arena, block_spectra[0..used], options, block_count);
                used = 0;
                block_peaks = 0;
            }
            block_spectra[used] = spectrum;
            order_entries[order_cursor.*] = @intCast(spectrum_index);
            used += 1;
            block_peaks = try std.math.add(usize, block_peaks, spectrum.mz.len);
            matched += 1;
            order_cursor.* += 1;
        }
    }

    if (used != 0) {
        try flushBlock(file_bytes, allocator, &scratch_arena, block_spectra[0..used], options, block_count);
    }

    return matched;
}

pub fn encodeFileAlloc(io: std.Io, allocator: Allocator, spectra: []const binary_reader.RawSpectrum, options: EncodeOptions) ![]u8 {
    if (options.block_size == 0 or options.block_size > block.MAX_BLOCK_SPECTRA) {
        return error.InvalidBlockSize;
    }
    if (spectra.len > MAX_FILE_SPECTRA) return error.FileResourceLimit;

    const t0 = monotonicNs(io);

    var ms1_count: usize = 0;
    var ms2_count: usize = 0;
    for (spectra) |spectrum| {
        switch (spectrum.ms_level) {
            1 => ms1_count += 1,
            2 => ms2_count += 1,
            else => return error.UnsupportedMsLevel,
        }
    }

    var file_bytes: std.ArrayList(u8) = .empty;
    errdefer file_bytes.deinit(allocator);
    const order_len = try globalOrderTableLen(@intCast(spectra.len));
    const header_and_order = try std.math.add(usize, header_len, order_len);
    try file_bytes.appendNTimes(allocator, 0, header_and_order);
    const order_entries = try allocator.alloc(u32, spectra.len);
    defer allocator.free(order_entries);

    var flags: u32 = 0;
    if (options.block_options.mode == .lossless) flags |= flag_lossless;
    if (ms1_count != 0) flags |= flag_contains_ms1;
    if (ms2_count != 0) flags |= flag_contains_ms2;
    flags |= flag_has_global_order;

    const t1 = monotonicNs(io);

    var block_count: u32 = 0;
    var order_cursor: usize = 0;
    _ = try appendFilteredStreamBlocks(&file_bytes, allocator, spectra, 1, options, order_entries, &order_cursor, &block_count);
    const t2 = monotonicNs(io);
    _ = try appendFilteredStreamBlocks(&file_bytes, allocator, spectra, 2, options, order_entries, &order_cursor, &block_count);
    const t3 = monotonicNs(io);

    if (order_cursor != spectra.len) return error.InvalidOrderTable;

    const order_bytes = file_bytes.items[header_len .. header_len + order_len];
    for (order_entries, 0..) |entry, entry_index| try writeOrderEntry(order_bytes, entry_index, entry);

    const header: FileHeader = .{
        .magic_bytes = magic,
        .version_major = version_major,
        .version_minor = version_minor,
        .flags = flags,
        .block_size = options.block_size,
        .reserved0 = 0,
        .spectrum_count = @intCast(spectra.len),
        .block_count = block_count,
        .total_peaks = try totalPeaks(spectra),
    };
    writeHeaderInto(file_bytes.items[0..header_len], header);
    const result = try file_bytes.toOwnedSlice(allocator);

    if (options.verbose_timing) printTiming("encode", &.{ "setup", "ms1_blocks", "ms2_blocks", "finalize" }, &.{ t0, t1, t2, t3, monotonicNs(io) });

    return result;
}

/// Archive bytes already in memory; reads are subslices.
const MemorySource = struct {
    bytes: []const u8,

    fn len(self: MemorySource) u64 {
        return self.bytes.len;
    }

    fn read(self: MemorySource, _: Allocator, offset: u64, n: u64) ![]const u8 {
        if (offset > self.bytes.len or self.bytes.len - offset < n) return error.UnexpectedEndOfStream;
        return self.bytes[@intCast(offset)..][0..@intCast(n)];
    }
};

/// An archive file read on demand; each read is allocated from the caller's scratch arena.
const FileSource = struct {
    io: std.Io,
    file: std.Io.File,
    size: u64,

    fn len(self: FileSource) u64 {
        return self.size;
    }

    fn read(self: FileSource, scratch: Allocator, offset: u64, n: u64) ![]const u8 {
        if (offset > self.size or self.size - offset < n) return error.UnexpectedEndOfStream;
        const bytes = try scratch.alloc(u8, std.math.cast(usize, n) orelse return error.Overflow);
        try binary_reader.readExactAt(self.file, self.io, bytes, offset);
        return bytes;
    }
};

/// Validates a whole archive: header, order table, and every block, each fully decoded. Holds
/// one block and its decode scratch at a time and passes each block to `blocks.add` after
/// `blocks.reserve` received the validated block count.
fn inspectSource(allocator: Allocator, source: anytype, blocks: anytype) !Summary {
    var scratch_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    const header = try parseHeader(try source.read(scratch, 0, header_len));
    var offset: u64 = header_len;
    if ((header.flags & flag_has_global_order) != 0) {
        const order_len = try globalOrderTableLen(header.spectrum_count);
        const raw = try source.read(scratch, offset, order_len);
        const order = try allocator.alloc(u32, header.spectrum_count);
        defer allocator.free(order);
        try decodeOrderTable(allocator, raw, order);
        offset += order_len;
    }
    _ = scratch_arena.reset(.retain_capacity);
    const minimum_block_bytes = try std.math.mul(u64, header.block_count, block.header_len);
    if (source.len() - offset < minimum_block_bytes) return error.UnexpectedEndOfStream;
    try blocks.reserve(header.block_count);

    var tally: BlockTally = .{ .header = header };
    var byte_breakdown: FileByteBreakdown = .{
        .file_header_bytes = header_len,
        .global_order_bytes = @intCast(offset - header_len),
        .total_bytes = @intCast(offset),
    };
    for (0..header.block_count) |_| {
        const block_header = try block.parseHeader(try source.read(scratch, offset, block.header_len));
        try validateBlockForFile(header, block_header);
        const total_bytes = try std.math.add(u64, block.header_len, block_header.payload_bytes);
        const block_bytes = try source.read(scratch, offset, total_bytes);
        _ = try block.decodeBlockWithScratch(scratch, scratch, block_bytes);
        const block_breakdown = try block.inspectBlockByteBreakdown(block_bytes);
        try blocks.add(offset, total_bytes, block_header, block_breakdown);
        try addBlockBytes(&byte_breakdown, block_breakdown);
        try tally.add(block_header);
        offset = try std.math.add(u64, offset, total_bytes);
        _ = scratch_arena.reset(.retain_capacity);
    }

    if (offset != source.len()) return error.TrailingFileData;
    try tally.finish();

    return .{
        .header = header,
        .ms1_block_count = tally.ms1_blocks,
        .ms2_block_count = tally.ms2_blocks,
        .ms1_spectra = tally.ms1_spectra,
        .ms2_spectra = tally.ms2_spectra,
        .byte_breakdown = byte_breakdown,
    };
}

/// Keeps every block's position and accounting for the in-memory callers.
const BlockInfoList = struct {
    allocator: Allocator,
    blocks: []BlockInfo = &.{},
    count: usize = 0,

    fn reserve(self: *BlockInfoList, block_count: usize) !void {
        self.blocks = try self.allocator.alloc(BlockInfo, block_count);
    }

    fn add(self: *BlockInfoList, offset: u64, total_bytes: u64, header: block.BlockHeader, byte_breakdown: block.BlockByteBreakdown) !void {
        self.blocks[self.count] = .{
            .offset = @intCast(offset),
            .total_bytes = @intCast(total_bytes),
            .header = header,
            .byte_breakdown = byte_breakdown,
        };
        self.count += 1;
    }
};

/// Keeps one `BlockRow` per block, or nothing when no row list is given.
const BlockRowList = struct {
    allocator: Allocator,
    rows: ?*std.ArrayList(BlockRow),

    fn reserve(self: *BlockRowList, block_count: usize) !void {
        if (self.rows) |rows| try rows.ensureTotalCapacityPrecise(self.allocator, block_count);
    }

    fn add(self: *BlockRowList, _: u64, _: u64, header: block.BlockHeader, byte_breakdown: block.BlockByteBreakdown) !void {
        const rows = self.rows orelse return;
        rows.appendAssumeCapacity(.{
            .total_peaks = header.total_peaks,
            .mz_payload_bytes = @intCast(byte_breakdown.mz_payload_bytes),
            .intensity_payload_bytes = @intCast(byte_breakdown.intensity_payload_bytes),
            .spectrum_count = header.spectrum_count,
            .ms_level = header.ms_level,
            .mz_bit_width = header.mz_bit_width,
            .intensity_bit_width = header.intensity_bit_width,
        });
    }
};

pub fn inspectAlloc(allocator: Allocator, bytes: []const u8) !Inspection {
    var list: BlockInfoList = .{ .allocator = allocator };
    errdefer allocator.free(list.blocks);
    const summary = try inspectSource(allocator, MemorySource{ .bytes = bytes }, &list);
    return .{
        .header = summary.header,
        .blocks = list.blocks,
        .ms1_block_count = summary.ms1_block_count,
        .ms2_block_count = summary.ms2_block_count,
        .ms1_spectra = summary.ms1_spectra,
        .ms2_spectra = summary.ms2_spectra,
        .byte_breakdown = summary.byte_breakdown,
    };
}

/// Inspects an archive file with the same checks as `inspectAlloc`, reading one block at a
/// time. When `rows` is given it receives one row per block and stays owned by the caller.
pub fn inspectFile(io: std.Io, allocator: Allocator, path: []const u8, rows: ?*std.ArrayList(BlockRow)) !Summary {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var list: BlockRowList = .{ .allocator = allocator, .rows = rows };
    return inspectSource(allocator, FileSource{ .io = io, .file = file, .size = (try file.stat(io)).size }, &list);
}

pub fn freeInspection(allocator: Allocator, inspection: Inspection) void {
    allocator.free(inspection.blocks);
}

pub fn decodeFileAlloc(io: std.Io, allocator: Allocator, bytes: []const u8, options: DecodeOptions) ![]binary_reader.RawSpectrum {
    const t0 = monotonicNs(io);

    const inspection = try inspectAlloc(allocator, bytes);
    defer freeInspection(allocator, inspection);

    const global_order = if ((inspection.header.flags & flag_has_global_order) != 0)
        try readValidatedGlobalOrderAlloc(allocator, inspection.header, bytes)
    else
        null;
    defer if (global_order) |order| allocator.free(order);

    const t1 = monotonicNs(io);

    const spectra = try allocator.alloc(binary_reader.RawSpectrum, inspection.header.spectrum_count);
    var initialized: usize = 0;
    var spectra_owned = true;
    errdefer {
        if (spectra_owned) {
            for (spectra[0..initialized]) |spectrum| {
                allocator.free(spectrum.mz);
                allocator.free(spectrum.intensity);
            }
            allocator.free(spectra);
        }
    }

    var spectrum_offset: usize = 0;
    var decode_scratch_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer decode_scratch_arena.deinit();
    for (inspection.blocks) |block_info| {
        const decoded = try block.decodeBlockWithScratch(
            allocator,
            decode_scratch_arena.allocator(),
            bytes[block_info.offset .. block_info.offset + block_info.total_bytes],
        );
        _ = decode_scratch_arena.reset(.retain_capacity);

        const next = try std.math.add(usize, spectrum_offset, decoded.len);
        if (next > spectra.len) {
            for (decoded) |spectrum| {
                allocator.free(spectrum.mz);
                allocator.free(spectrum.intensity);
            }
            allocator.free(decoded);
            return error.SpectrumCountMismatch;
        }
        @memcpy(spectra[spectrum_offset..next], decoded);
        spectrum_offset = next;
        initialized = spectrum_offset;
        allocator.free(decoded);
    }
    if (spectrum_offset != spectra.len) return error.SpectrumCountMismatch;

    const t2 = monotonicNs(io);

    if (global_order == null) {
        if (options.verbose_timing) printTiming("decode", &.{ "setup", "block_loop", "reorder" }, &.{ t0, t1, t2, t2 });
        spectra_owned = false;
        return spectra;
    }

    const reordered = try allocator.alloc(binary_reader.RawSpectrum, spectra.len);
    for (global_order.?, 0..) |original_index, file_index| {
        reordered[original_index] = spectra[file_index];
    }
    spectra_owned = false;
    allocator.free(spectra);

    if (options.verbose_timing) printTiming("decode", &.{ "setup", "block_loop", "reorder" }, &.{ t0, t1, t2, monotonicNs(io) });

    return reordered;
}

pub fn readFileAlloc(io: std.Io, path: []const u8, allocator: Allocator) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(std.math.maxInt(usize)));
}

/// Where each record of the decoded dump starts. Every offset would take eight bytes a record,
/// so only one in 64 is stored and the peak counts give the rest.
const RecordOffsets = struct {
    const stride = 64;

    /// In output order.
    peak_counts: []const u32,
    marks: []const u64,
    output_bytes: u64,

    fn init(allocator: Allocator, peak_counts: []const u32) !RecordOffsets {
        const marks = try allocator.alloc(u64, try std.math.divCeil(usize, peak_counts.len, stride));
        errdefer allocator.free(marks);
        var offset: u64 = 0;
        for (marks, 0..) |*mark, index| {
            mark.* = offset;
            const counts = peak_counts[index * stride ..];
            offset = try std.math.add(u64, offset, try recordsLen(counts[0..@min(stride, counts.len)]));
        }
        return .{ .peak_counts = peak_counts, .marks = marks, .output_bytes = offset };
    }

    fn at(self: RecordOffsets, index: usize) !u64 {
        const mark = index / stride;
        return std.math.add(u64, self.marks[mark], try recordsLen(self.peak_counts[mark * stride .. index]));
    }

    fn recordsLen(peak_counts: []const u32) !u64 {
        var peaks: u64 = 0;
        for (peak_counts) |count| peaks += count;
        return binary_reader.recordsLen(peak_counts.len, peaks);
    }
};

const ArchiveFileIndex = struct {
    header: FileHeader,
    file_size: u64,
    first_block: u64,
    /// The output index of each stored spectrum.
    order: []const u32,
    record_offsets: RecordOffsets,

    fn deinit(self: ArchiveFileIndex, allocator: Allocator) void {
        allocator.free(self.order);
        allocator.free(self.record_offsets.peak_counts);
        allocator.free(self.record_offsets.marks);
    }
};

fn levelBlockCount(records: []const binary_reader.RecordShape, level: u8, block_size: usize) !usize {
    var block_count: usize = 0;
    var spectrum_count: usize = 0;
    var total_peaks: usize = 0;
    for (records) |record| {
        if (record.ms_level != level) continue;
        if (try block.blockNeedsFlush(spectrum_count, total_peaks, record.peak_count, block_size)) {
            block_count = try std.math.add(usize, block_count, 1);
            spectrum_count = 0;
            total_peaks = 0;
        }
        spectrum_count += 1;
        total_peaks = try std.math.add(usize, total_peaks, record.peak_count);
    }
    if (spectrum_count != 0) block_count = try std.math.add(usize, block_count, 1);
    return block_count;
}

/// Writes the file header and the global order table, which lists MS1 spectra before MS2 as the
/// blocks do.
fn writePrefix(out: *std.Io.Writer, header: FileHeader, records: []const binary_reader.RecordShape) !void {
    writeHeaderInto(try out.writableArray(header_len), header);
    for ([_]u8{ 1, 2 }) |level| {
        for (records, 0..) |record, original_index| {
            if (record.ms_level == level) try out.writeInt(u32, @intCast(original_index), .little);
        }
    }
    try out.flush();
}

fn encodeBlockToFile(
    io: std.Io,
    output: std.Io.File,
    arena: *std.heap.ArenaAllocator,
    spectra: []const binary_reader.RawSpectrum,
    options: EncodeOptions,
    block_index: u32,
    file_offset: *u64,
) !void {
    const encoded = try block.encodeBlockDetailed(arena.allocator(), arena.allocator(), spectra, options.block_options);
    maybePrintBlockStats(block_index, encoded.stats, options);
    try output.writePositionalAll(io, encoded.bytes, file_offset.*);
    file_offset.* = try std.math.add(u64, file_offset.*, encoded.bytes.len);
}

fn encodeLevelToFile(
    allocator: Allocator,
    io: std.Io,
    input: std.Io.File,
    output: std.Io.File,
    records: []const binary_reader.RecordShape,
    level: u8,
    options: EncodeOptions,
    first_block_index: u32,
    file_offset: *u64,
) !u32 {
    const block_capacity: usize = options.block_size;
    const block_spectra = try allocator.alloc(binary_reader.RawSpectrum, block_capacity);
    defer allocator.free(block_spectra);
    const reader_buffer = try allocator.alloc(u8, ENCODE_READER_BUFFER_LEN);
    defer allocator.free(reader_buffer);
    var reader = input.reader(io, reader_buffer);

    var block_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer block_arena.deinit();

    var block_count: u32 = 0;
    var used: usize = 0;
    var block_peaks: usize = 0;
    var next_offset: u64 = 0;
    for (records) |record| {
        const offset = next_offset;
        next_offset = try std.math.add(u64, offset, try binary_reader.recordLen(record.peak_count));
        if (record.ms_level != level) continue;
        if (try block.blockNeedsFlush(used, block_peaks, record.peak_count, block_capacity)) {
            try encodeBlockToFile(io, output, &block_arena, block_spectra[0..used], options, try std.math.add(u32, first_block_index, block_count), file_offset);
            block_count = try std.math.add(u32, block_count, 1);
            used = 0;
            block_peaks = 0;
            _ = block_arena.reset(.retain_capacity);
        }
        block_spectra[used] = try binary_reader.readSpectrumAt(block_arena.allocator(), &reader, offset, record);
        used += 1;
        block_peaks = try std.math.add(usize, block_peaks, record.peak_count);
    }

    if (used != 0) {
        try encodeBlockToFile(io, output, &block_arena, block_spectra[0..used], options, try std.math.add(u32, first_block_index, block_count), file_offset);
        block_count = try std.math.add(u32, block_count, 1);
    }
    return block_count;
}

pub fn encodeDumpFile(io: std.Io, allocator: Allocator, input_path: []const u8, output_path: []const u8, options: EncodeOptions) !void {
    if (options.block_size == 0 or options.block_size > block.MAX_BLOCK_SPECTRA) {
        return error.InvalidBlockSize;
    }
    const t0 = monotonicNs(io);
    const cwd = std.Io.Dir.cwd();
    const input = try cwd.openFile(io, input_path, .{});
    defer input.close(io);

    var index = try binary_reader.scanFile(allocator, io, input, MAX_FILE_SPECTRA, block.MAX_BLOCK_PEAKS);
    defer index.deinit(allocator);
    const records = index.records.items;
    const expected_blocks = try std.math.add(
        usize,
        try levelBlockCount(records, 1, options.block_size),
        try levelBlockCount(records, 2, options.block_size),
    );
    if (expected_blocks > MAX_FILE_BLOCKS) return error.FileResourceLimit;

    var flags: u32 = flag_has_global_order;
    if (options.block_options.mode == .lossless) flags |= flag_lossless;
    if (index.ms1_count != 0) flags |= flag_contains_ms1;
    if (index.ms2_count != 0) flags |= flag_contains_ms2;
    const header: FileHeader = .{
        .magic_bytes = magic,
        .version_major = version_major,
        .version_minor = version_minor,
        .flags = flags,
        .block_size = options.block_size,
        .reserved0 = 0,
        .spectrum_count = @intCast(records.len),
        .block_count = @intCast(expected_blocks),
        .total_peaks = index.total_peaks,
    };

    var atomic = try cwd.createFileAtomic(io, output_path, .{ .replace = true });
    defer atomic.deinit(io);
    var prefix_buffer: [4096]u8 = undefined;
    var prefix_writer = atomic.file.writer(io, &prefix_buffer);
    writePrefix(&prefix_writer.interface, header, records) catch |err| return prefix_writer.err orelse err;
    const t1 = monotonicNs(io);

    var file_offset: u64 = header_len + try globalOrderTableLen(header.spectrum_count);
    const ms1_blocks = try encodeLevelToFile(allocator, io, input, atomic.file, records, 1, options, 0, &file_offset);
    const t2 = monotonicNs(io);
    const ms2_blocks = try encodeLevelToFile(allocator, io, input, atomic.file, records, 2, options, ms1_blocks, &file_offset);
    const t3 = monotonicNs(io);
    const actual_blocks = try std.math.add(u32, ms1_blocks, ms2_blocks);
    if (actual_blocks != expected_blocks) return error.BlockCountMismatch;
    try publish(io, &atomic);

    if (options.verbose_timing) printTiming("encode", &.{ "setup", "ms1_blocks", "ms2_blocks", "finalize" }, &.{ t0, t1, t2, t3, monotonicNs(io) });
}

/// Moves a finished temporary output file onto its destination. Renaming over an existing
/// file makes btrfs and ext4 write the new file's data out before the rename returns, which
/// can cost as much as producing the file, so an existing file is first renamed aside and
/// removed once the new file is in place; if placing it fails, the old file is moved back. The
/// destination never holds a partial file. A symbolic link there is replaced, not followed. A
/// file another process puts there in the meantime is replaced too.
/// Anything other than a file or a symbolic link is left to `replace`, which refuses it.
pub fn publish(io: std.Io, atomic: *std.Io.File.Atomic) !void {
    // The new file always goes in with a plain rename: sshfs, NFS, and other filesystems do not
    // support the rename that fails when the destination exists.
    const stat = atomic.dir.statFile(io, atomic.dest_sub_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return atomic.replace(io),
        else => return err,
    };
    if (stat.kind != .file and stat.kind != .sym_link) return atomic.replace(io);
    const aside = std.fmt.hex(atomic.file_basename_hex ^ 1);
    try atomic.dir.rename(atomic.dest_sub_path, atomic.dir, &aside, io);
    atomic.replace(io) catch |err| {
        atomic.dir.rename(&aside, atomic.dir, atomic.dest_sub_path, io) catch {};
        return err;
    };
    atomic.dir.deleteFile(io, &aside) catch {};
}

/// Stores a block's peak counts in output order. `order` holds the block's spectra only.
fn storePeakCounts(block_bytes: []const u8, block_header: block.BlockHeader, order: []const u32, peak_counts: []u32) !void {
    const payload = block_bytes[block.header_len..];
    var offset: usize = 0;
    offset += try block.u32ColumnLen(payload, offset, block_header.spectrum_count, (block_header.flags & block.flag_delta_scan_id) != 0);
    offset += try block.u32ColumnLen(payload, offset, block_header.spectrum_count, (block_header.flags & block.flag_delta_rt) != 0);
    const precursor_len = try std.math.mul(usize, block_header.spectrum_count, @sizeOf(f64));
    if (payload.len - offset < precursor_len) return error.UnexpectedEndOfStream;
    offset += precursor_len;
    const count_len = try std.math.mul(usize, block_header.spectrum_count, @sizeOf(u32));
    if (payload.len - offset < count_len) return error.UnexpectedEndOfStream;
    for (order, 0..) |original_index, idx| {
        peak_counts[original_index] = readIntLe(u32, payload[offset + idx * @sizeOf(u32) ..]);
    }
}

fn readArchiveOrder(allocator: Allocator, io: std.Io, input: std.Io.File, header: FileHeader) ![]u32 {
    const order = try allocator.alloc(u32, header.spectrum_count);
    errdefer allocator.free(order);
    if ((header.flags & flag_has_global_order) == 0) {
        for (order, 0..) |*entry, idx| entry.* = @intCast(idx);
        return order;
    }

    // Each entry is decoded in place.
    const raw = std.mem.sliceAsBytes(order);
    try binary_reader.readExactAt(input, io, raw, header_len);
    try decodeOrderTable(allocator, raw, order);
    return order;
}

/// Reads the block at `offset` once its header has passed the checks that bound its length.
fn readArchiveBlock(scratch: Allocator, io: std.Io, input: std.Io.File, header: FileHeader, offset: u64, file_size: u64) ![]u8 {
    if (offset > file_size or file_size - offset < block.header_len) return error.UnexpectedEndOfStream;
    var block_header_bytes: [block.header_len]u8 = undefined;
    try binary_reader.readExactAt(input, io, &block_header_bytes, offset);
    const block_header = try block.parseHeader(&block_header_bytes);
    try validateBlockForFile(header, block_header);
    const total_bytes = try std.math.add(u64, block.header_len, block_header.payload_bytes);
    if (total_bytes > file_size - offset) return error.UnexpectedEndOfStream;
    const bytes = try scratch.alloc(u8, std.math.cast(usize, total_bytes) orelse return error.Overflow);
    try binary_reader.readExactAt(input, io, bytes, offset);
    return bytes;
}

fn scanArchiveFile(allocator: Allocator, io: std.Io, input: std.Io.File) !ArchiveFileIndex {
    const file_size = (try input.stat(io)).size;
    var header_bytes: [header_len]u8 = undefined;
    try binary_reader.readExactAt(input, io, &header_bytes, 0);
    const header = try parseHeader(&header_bytes);

    const order_len = if ((header.flags & flag_has_global_order) != 0)
        try globalOrderTableLen(header.spectrum_count)
    else
        0;
    const first_block = try std.math.add(u64, header_len, order_len);
    if (first_block > file_size) return error.UnexpectedEndOfStream;
    const minimum_block_bytes = try std.math.mul(u64, header.block_count, block.header_len);
    if (file_size - first_block < minimum_block_bytes) return error.UnexpectedEndOfStream;

    const order = try readArchiveOrder(allocator, io, input, header);
    errdefer allocator.free(order);
    const peak_counts = try allocator.alloc(u32, order.len);
    errdefer allocator.free(peak_counts);
    var scan_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scan_arena.deinit();

    var tally: BlockTally = .{ .header = header };
    var offset = first_block;
    var file_index: usize = 0;
    for (0..header.block_count) |_| {
        const bytes = try readArchiveBlock(scan_arena.allocator(), io, input, header, offset, file_size);
        try block.verifyBlockChecksum(bytes);
        _ = try block.inspectBlockByteBreakdown(bytes);
        const block_header = try block.parseHeader(bytes);
        try tally.add(block_header);
        try storePeakCounts(bytes, block_header, order[file_index..][0..block_header.spectrum_count], peak_counts);
        file_index += block_header.spectrum_count;
        offset += bytes.len;
        _ = scan_arena.reset(.retain_capacity);
    }
    if (offset != file_size) return error.TrailingFileData;
    try tally.finish();

    return .{
        .header = header,
        .file_size = file_size,
        .first_block = first_block,
        .order = order,
        .record_offsets = try .init(allocator, peak_counts),
    };
}

pub fn decodeToDumpFile(io: std.Io, allocator: Allocator, input_path: []const u8, output_path: []const u8, options: DecodeOptions) !void {
    const t0 = monotonicNs(io);
    const cwd = std.Io.Dir.cwd();
    const input = try cwd.openFile(io, input_path, .{});
    defer input.close(io);
    const index = try scanArchiveFile(allocator, io, input);
    defer index.deinit(allocator);

    var atomic = try cwd.createFileAtomic(io, output_path, .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.setLength(io, index.record_offsets.output_bytes);
    const t1 = monotonicNs(io);

    var block_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer block_arena.deinit();
    var offset = index.first_block;
    var file_index: usize = 0;
    for (0..index.header.block_count) |_| {
        const block_bytes = try readArchiveBlock(block_arena.allocator(), io, input, index.header, offset, index.file_size);
        offset += block_bytes.len;
        const decoded = try block.decodeBlockWithScratch(
            block_arena.allocator(),
            block_arena.allocator(),
            block_bytes,
        );
        for (decoded) |spectrum| {
            if (file_index >= index.order.len) return error.SpectrumCountMismatch;
            const record_offset = try index.record_offsets.at(index.order[file_index]);
            try binary_reader.writeSpectrumAt(block_arena.allocator(), io, atomic.file, spectrum, record_offset);
            file_index += 1;
        }
        _ = block_arena.reset(.retain_capacity);
    }
    if (file_index != index.order.len) return error.SpectrumCountMismatch;
    const t2 = monotonicNs(io);
    try publish(io, &atomic);

    if (options.verbose_timing) printTiming("decode", &.{ "setup", "block_loop", "reorder" }, &.{ t0, t1, t2, monotonicNs(io) });
}
