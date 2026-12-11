//! `.mzarc` file header and block orchestration.
//! Fail closed on bad magic/version, truncation, and spectra that do not make up one dump.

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
/// How the blocks store their columns. Archives of the first layout hold a zero here.
pub const block_layout: u16 = 1;

pub const flag_lossless: u32 = 0b0000_0001;
pub const flag_contains_ms1: u32 = 0b0000_0010;
pub const flag_contains_ms2: u32 = 0b0000_0100;
const valid_file_flags = flag_lossless | flag_contains_ms1 | flag_contains_ms2;

pub const MAX_FILE_SPECTRA: usize = 500_000;
pub const MAX_FILE_BLOCKS: usize = 500_000;

const ENCODE_READER_BUFFER_LEN = 16 * 1024;

pub const FileHeader = struct {
    magic_bytes: [4]u8,
    version_major: u16,
    version_minor: u16,
    flags: u32,
    block_size: u16,
    block_layout: u16,
    spectrum_count: u32,
    block_count: u32,
    total_peaks: u64,
};

pub const EncodeOptions = struct {
    block_options: block.EncodeOptions = .{},
    block_size: u16 = block.max_block_spectra,
    verbose_blocks: bool = false,
    verbose_timing: bool = false,
};

pub const DecodeOptions = struct {
    verbose_timing: bool = false,
};

pub const BlockInfo = struct {
    offset: usize,
    total_bytes: usize,
    header: block.BlockHeader,
    parts: block.BlockParts,
};

fn maybePrintBlock(block_index: u32, encoded: block.EncodedBlock, options: EncodeOptions) void {
    if (!options.verbose_blocks) return;
    const header = encoded.header;
    std.debug.print("[block {} ms{}] nspec={} peaks={} mz={s}/{s} mz_bytes={} intensity={s}/{s} int_bytes={} payload={}\n", .{
        block_index,
        header.ms_level,
        header.spectrum_count,
        header.total_peaks,
        @tagName(header.mz_values),
        @tagName(header.mz_transform),
        encoded.parts.mz,
        @tagName(header.intensity_values),
        @tagName(header.intensity_transform),
        encoded.parts.intensity,
        header.payload_bytes,
    });
}

pub const FileByteBreakdown = struct {
    file_header_bytes: usize = 0,
    block_header_bytes: usize = 0,
    /// Order, scan ids, retention times, precursors, and peak counts.
    spectrum_metadata_bytes: usize = 0,
    mz_bytes: usize = 0,
    intensity_bytes: usize = 0,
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
    mz_bytes: u32,
    intensity_bytes: u32,
    spectrum_count: u16,
    ms_level: u8,
    mz_values: block.MzValues,
    mz_transform: block.MzTransform,
    intensity_values: block.IntensityValues,
    intensity_transform: block.IntensityTransform,
};

fn addBlockBytes(total: *FileByteBreakdown, parts: block.BlockParts) void {
    total.block_header_bytes += block.header_len;
    total.spectrum_metadata_bytes += parts.spectra;
    total.mz_bytes += parts.mz;
    total.intensity_bytes += parts.intensity;
    total.total_bytes += block.header_len + parts.spectra + parts.mz + parts.intensity;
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
        .block_layout = readIntLe(u16, bytes[14..16]),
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
    if (header.block_layout == 0) return error.ArchiveFromEarlierVersion;
    if (header.block_layout != block_layout) return error.UnsupportedBlockLayout;
    if ((header.flags & ~valid_file_flags) != 0) return error.UnsupportedFileFlags;
    if (header.block_size == 0 or header.block_size > block.max_block_spectra) {
        return error.InvalidBlockSize;
    }
    if (header.spectrum_count > MAX_FILE_SPECTRA or header.block_count > MAX_FILE_BLOCKS) {
        return error.FileResourceLimit;
    }
    if (header.block_count > header.spectrum_count) return error.BlockCountMismatch;
    if (header.spectrum_count > try std.math.mul(u64, header.block_count, header.block_size)) {
        return error.BlockCountMismatch;
    }

    const max_total_peaks = try std.math.mul(u64, header.block_count, block.max_block_peaks);
    if (header.total_peaks > max_total_peaks) return error.FileResourceLimit;
}

/// Reads a block header and checks it against the file header. Any block of a lossy archive may
/// be exact, but every block of a lossless one has to be.
fn readBlockHeader(header: FileHeader, bytes: []const u8) !block.BlockHeader {
    const block_header = try block.BlockHeader.read(bytes);
    if (block_header.spectrum_count > header.block_size) return error.InvalidBlockSize;
    if ((header.flags & flag_lossless) != 0 and !block_header.isExact()) return error.FileFlagsMismatch;
    return block_header;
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
    std.mem.writeInt(u16, bytes[14..16], header.block_layout, .little);
    std.mem.writeInt(u32, bytes[16..20], header.spectrum_count, .little);
    std.mem.writeInt(u32, bytes[20..24], header.block_count, .little);
    std.mem.writeInt(u64, bytes[24..32], header.total_peaks, .little);
}

/// The peak count of each spectrum of the dump, filled in as the blocks give them. Refuses a
/// place outside the dump or given twice, so once `BlockTally` agrees, every place is filled.
const DumpShape = struct {
    peak_counts: []u32,

    /// More than any block holds.
    const missing = std.math.maxInt(u32);

    fn init(allocator: Allocator, spectrum_count: u32) !DumpShape {
        const peak_counts = try allocator.alloc(u32, spectrum_count);
        @memset(peak_counts, missing);
        return .{ .peak_counts = peak_counts };
    }

    fn add(self: DumpShape, columns: block.Columns) !void {
        for (columns.indices, columns.peak_counts) |index, peak_count| {
            if (index >= self.peak_counts.len or self.peak_counts[index] != missing) return error.InvalidSpectrumIndex;
            self.peak_counts[index] = peak_count;
        }
    }
};

fn totalPeaks(spectra: []const binary_reader.RawSpectrum) !u64 {
    var total: u64 = 0;
    for (spectra) |spectrum| {
        total = try std.math.add(u64, total, spectrum.mz.len);
    }
    return total;
}

fn appendLevelBlocks(
    file_bytes: *std.ArrayList(u8),
    allocator: Allocator,
    encoder: *block.Encoder,
    spectra: []const binary_reader.RawSpectrum,
    level: u8,
    options: EncodeOptions,
    block_count: *u32,
) !void {
    const block_spectra = try allocator.alloc(binary_reader.RawSpectrum, options.block_size);
    defer allocator.free(block_spectra);
    const indices = try allocator.alloc(u32, options.block_size);
    defer allocator.free(indices);

    var used: usize = 0;
    var block_peaks: usize = 0;
    for (spectra, 0..) |spectrum, index| {
        if (spectrum.ms_level != level) continue;
        if (try block.blockNeedsFlush(used, block_peaks, spectrum.mz.len, options.block_size)) {
            const encoded = try encoder.encode(block_spectra[0..used], indices[0..used], options.block_options);
            maybePrintBlock(block_count.*, encoded, options);
            try file_bytes.appendSlice(allocator, encoded.bytes);
            block_count.* += 1;
            used = 0;
            block_peaks = 0;
        }
        block_spectra[used] = spectrum;
        indices[used] = @intCast(index);
        used += 1;
        block_peaks += spectrum.mz.len;
    }
    if (used == 0) return;
    const encoded = try encoder.encode(block_spectra[0..used], indices[0..used], options.block_options);
    maybePrintBlock(block_count.*, encoded, options);
    try file_bytes.appendSlice(allocator, encoded.bytes);
    block_count.* += 1;
}

pub fn encodeFileAlloc(io: std.Io, allocator: Allocator, spectra: []const binary_reader.RawSpectrum, options: EncodeOptions) ![]u8 {
    if (options.block_size == 0 or options.block_size > block.max_block_spectra) {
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
    try file_bytes.appendNTimes(allocator, 0, header_len);

    var flags: u32 = 0;
    if (options.block_options.mode == .lossless) flags |= flag_lossless;
    if (ms1_count != 0) flags |= flag_contains_ms1;
    if (ms2_count != 0) flags |= flag_contains_ms2;

    const t1 = monotonicNs(io);

    var encoder: block.Encoder = try .init(allocator);
    defer encoder.deinit();
    var block_count: u32 = 0;
    try appendLevelBlocks(&file_bytes, allocator, &encoder, spectra, 1, options, &block_count);
    const t2 = monotonicNs(io);
    try appendLevelBlocks(&file_bytes, allocator, &encoder, spectra, 2, options, &block_count);
    const t3 = monotonicNs(io);

    const header: FileHeader = .{
        .magic_bytes = magic,
        .version_major = version_major,
        .version_minor = version_minor,
        .flags = flags,
        .block_size = options.block_size,
        .block_layout = block_layout,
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

/// Validates a whole archive: its header, every block, each fully decoded, and the order of the
/// spectra. Holds one block and its decode scratch at a time and passes each block to
/// `blocks.add` after `blocks.reserve` received the validated block count.
fn inspectSource(allocator: Allocator, source: anytype, blocks: anytype) !Summary {
    var scratch_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    const header = try parseHeader(try source.read(scratch, 0, header_len));
    var offset: u64 = header_len;
    const minimum_block_bytes = try std.math.mul(u64, header.block_count, block.header_len);
    if (source.len() - offset < minimum_block_bytes) return error.UnexpectedEndOfStream;
    try blocks.reserve(header.block_count);
    const shape: DumpShape = try .init(allocator, header.spectrum_count);
    defer allocator.free(shape.peak_counts);

    var decoder: block.Decoder = try .init(allocator);
    defer decoder.deinit();
    var tally: BlockTally = .{ .header = header };
    var byte_breakdown: FileByteBreakdown = .{ .file_header_bytes = header_len, .total_bytes = header_len };
    for (0..header.block_count) |_| {
        const block_header = try readBlockHeader(header, try source.read(scratch, offset, block.header_len));
        const total_bytes = try std.math.add(u64, block.header_len, block_header.payload_bytes);
        const decoded = try decoder.decode(try source.read(scratch, offset, total_bytes));
        blocks.add(offset, total_bytes, block_header, decoded.parts);
        addBlockBytes(&byte_breakdown, decoded.parts);
        try tally.add(block_header);
        try shape.add(decoded.columns);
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

    fn add(self: *BlockInfoList, offset: u64, total_bytes: u64, header: block.BlockHeader, parts: block.BlockParts) void {
        self.blocks[self.count] = .{
            .offset = @intCast(offset),
            .total_bytes = @intCast(total_bytes),
            .header = header,
            .parts = parts,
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

    fn add(self: *BlockRowList, _: u64, _: u64, header: block.BlockHeader, parts: block.BlockParts) void {
        const rows = self.rows orelse return;
        rows.appendAssumeCapacity(.{
            .total_peaks = header.total_peaks,
            .mz_bytes = @intCast(parts.mz),
            .intensity_bytes = @intCast(parts.intensity),
            .spectrum_count = header.spectrum_count,
            .ms_level = header.ms_level,
            .mz_values = header.mz_values,
            .mz_transform = header.mz_transform,
            .intensity_values = header.intensity_values,
            .intensity_transform = header.intensity_transform,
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

    const t1 = monotonicNs(io);

    const spectra = try allocator.alloc(binary_reader.RawSpectrum, inspection.header.spectrum_count);
    const empty: binary_reader.RawSpectrum = .{ .scan_id = 0, .rt_seconds = 0, .ms_level = 0, .precursor_mz = 0, .mz = &.{}, .intensity = &.{} };
    @memset(spectra, empty);
    errdefer binary_reader.freeSpectra(allocator, spectra);

    var decoder: block.Decoder = try .init(allocator);
    defer decoder.deinit();
    for (inspection.blocks) |info| {
        const decoded = try decoder.decode(bytes[info.offset..][0..info.total_bytes]);
        var peak: usize = 0;
        for (decoded.columns.indices, 0..) |index, i| {
            const borrowed = decodedSpectrum(decoded, i, &peak);
            const spectrum = &spectra[index];
            spectrum.* = borrowed;
            spectrum.mz = &.{};
            spectrum.intensity = &.{};
            spectrum.mz = try allocator.dupe(f64, borrowed.mz);
            spectrum.intensity = try allocator.dupe(f32, borrowed.intensity);
        }
    }

    if (options.verbose_timing) printTiming("decode", &.{ "setup", "block_loop" }, &.{ t0, t1, monotonicNs(io) });
    return spectra;
}

/// Spectrum `i` of a decoded block, whose peaks start at `peak`. Moves `peak` past them. The
/// result borrows from the block.
fn decodedSpectrum(decoded: block.DecodedBlock, i: usize, peak: *usize) binary_reader.RawSpectrum {
    const columns = decoded.columns;
    const n = columns.peak_counts[i];
    defer peak.* += n;
    return .{
        .scan_id = columns.scan_ids[i],
        .rt_seconds = columns.rt_seconds[i],
        .ms_level = decoded.header.ms_level,
        .precursor_mz = columns.precursor_mz[i],
        .mz = columns.mz[peak.*..][0..n],
        .intensity = columns.intensity[peak.*..][0..n],
    };
}

pub fn readFileAlloc(io: std.Io, path: []const u8, allocator: Allocator) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(std.math.maxInt(usize)));
}

/// Where each record of the decoded dump starts. Every offset would take eight bytes a record,
/// so only one in 64 is stored and the peak counts give the rest.
const RecordOffsets = struct {
    const stride = 64;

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
    record_offsets: RecordOffsets,

    fn deinit(self: ArchiveFileIndex, allocator: Allocator) void {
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

/// Encodes the blocks of one file and writes them one after another.
const BlockWriter = struct {
    io: std.Io,
    allocator: Allocator,
    output: std.Io.File,
    options: EncodeOptions,
    encoder: block.Encoder,
    file_offset: u64,
    block_count: u32 = 0,

    fn add(self: *BlockWriter, spectra: []const binary_reader.RawSpectrum, indices: []const u32) !void {
        const encoded = try self.encoder.encode(spectra, indices, self.options.block_options);
        maybePrintBlock(self.block_count, encoded, self.options);
        try self.output.writePositionalAll(self.io, encoded.bytes, self.file_offset);
        self.file_offset += encoded.bytes.len;
        self.block_count = try std.math.add(u32, self.block_count, 1);
    }
};

fn encodeLevelToFile(
    writer: *BlockWriter,
    input: std.Io.File,
    records: []const binary_reader.RecordShape,
    level: u8,
) !void {
    const allocator = writer.allocator;
    const block_capacity: usize = writer.options.block_size;
    const block_spectra = try allocator.alloc(binary_reader.RawSpectrum, block_capacity);
    defer allocator.free(block_spectra);
    const indices = try allocator.alloc(u32, block_capacity);
    defer allocator.free(indices);
    const reader_buffer = try allocator.alloc(u8, ENCODE_READER_BUFFER_LEN);
    defer allocator.free(reader_buffer);
    var reader = input.reader(writer.io, reader_buffer);

    var block_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer block_arena.deinit();

    var used: usize = 0;
    var block_peaks: usize = 0;
    var next_offset: u64 = 0;
    for (records, 0..) |record, index| {
        const offset = next_offset;
        next_offset = try std.math.add(u64, offset, try binary_reader.recordLen(record.peak_count));
        if (record.ms_level != level) continue;
        if (try block.blockNeedsFlush(used, block_peaks, record.peak_count, block_capacity)) {
            try writer.add(block_spectra[0..used], indices[0..used]);
            used = 0;
            block_peaks = 0;
            _ = block_arena.reset(.retain_capacity);
        }
        block_spectra[used] = try binary_reader.readSpectrumAt(block_arena.allocator(), &reader, offset, record);
        indices[used] = @intCast(index);
        used += 1;
        block_peaks += record.peak_count;
    }
    if (used != 0) try writer.add(block_spectra[0..used], indices[0..used]);
}

pub fn encodeDumpFile(io: std.Io, allocator: Allocator, input_path: []const u8, output_path: []const u8, options: EncodeOptions) !void {
    if (options.block_size == 0 or options.block_size > block.max_block_spectra) {
        return error.InvalidBlockSize;
    }
    const t0 = monotonicNs(io);
    const cwd = std.Io.Dir.cwd();
    const input = try cwd.openFile(io, input_path, .{});
    defer input.close(io);

    var index = try binary_reader.scanFile(allocator, io, input, MAX_FILE_SPECTRA, block.max_block_peaks);
    defer index.deinit(allocator);
    const records = index.records.items;
    const expected_blocks = try std.math.add(
        usize,
        try levelBlockCount(records, 1, options.block_size),
        try levelBlockCount(records, 2, options.block_size),
    );
    if (expected_blocks > MAX_FILE_BLOCKS) return error.FileResourceLimit;

    var flags: u32 = 0;
    if (options.block_options.mode == .lossless) flags |= flag_lossless;
    if (index.ms1_count != 0) flags |= flag_contains_ms1;
    if (index.ms2_count != 0) flags |= flag_contains_ms2;
    const header: FileHeader = .{
        .magic_bytes = magic,
        .version_major = version_major,
        .version_minor = version_minor,
        .flags = flags,
        .block_size = options.block_size,
        .block_layout = block_layout,
        .spectrum_count = @intCast(records.len),
        .block_count = @intCast(expected_blocks),
        .total_peaks = index.total_peaks,
    };

    var atomic = try cwd.createFileAtomic(io, output_path, .{ .replace = true });
    defer atomic.deinit(io);
    var header_bytes: [header_len]u8 = undefined;
    writeHeaderInto(&header_bytes, header);
    try atomic.file.writePositionalAll(io, &header_bytes, 0);
    const t1 = monotonicNs(io);

    var writer: BlockWriter = .{
        .io = io,
        .allocator = allocator,
        .output = atomic.file,
        .options = options,
        .encoder = try .init(allocator),
        .file_offset = header_len,
    };
    defer writer.encoder.deinit();
    try encodeLevelToFile(&writer, input, records, 1);
    const t2 = monotonicNs(io);
    try encodeLevelToFile(&writer, input, records, 2);
    const t3 = monotonicNs(io);
    if (writer.block_count != expected_blocks) return error.BlockCountMismatch;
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

/// Reads the block at `offset` once its header has passed the checks that bound its length.
fn readArchiveBlock(scratch: Allocator, io: std.Io, input: std.Io.File, header: FileHeader, offset: u64, file_size: u64) ![]u8 {
    if (offset > file_size or file_size - offset < block.header_len) return error.UnexpectedEndOfStream;
    var block_header_bytes: [block.header_len]u8 = undefined;
    try binary_reader.readExactAt(input, io, &block_header_bytes, offset);
    const block_header = try readBlockHeader(header, &block_header_bytes);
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
    const minimum_block_bytes = try std.math.mul(u64, header.block_count, block.header_len);
    if (file_size - header_len < minimum_block_bytes) return error.UnexpectedEndOfStream;

    const shape: DumpShape = try .init(allocator, header.spectrum_count);
    errdefer allocator.free(shape.peak_counts);
    var scan_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scan_arena.deinit();
    var decoder: block.Decoder = try .init(allocator);
    defer decoder.deinit();

    var tally: BlockTally = .{ .header = header };
    var offset: u64 = header_len;
    for (0..header.block_count) |_| {
        const bytes = try readArchiveBlock(scan_arena.allocator(), io, input, header, offset, file_size);
        try tally.add(try block.BlockHeader.read(bytes));
        try shape.add(try decoder.decodeSpectra(bytes));
        offset += bytes.len;
        _ = scan_arena.reset(.retain_capacity);
    }
    if (offset != file_size) return error.TrailingFileData;
    try tally.finish();

    return .{
        .header = header,
        .file_size = file_size,
        .record_offsets = try .init(allocator, shape.peak_counts),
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
    var decoder: block.Decoder = try .init(allocator);
    defer decoder.deinit();
    const peak_counts = index.record_offsets.peak_counts;
    var offset: u64 = header_len;
    for (0..index.header.block_count) |_| {
        const block_bytes = try readArchiveBlock(block_arena.allocator(), io, input, index.header, offset, index.file_size);
        offset += block_bytes.len;
        const decoded = try decoder.decode(block_bytes);
        var peak: usize = 0;
        for (decoded.columns.indices, 0..) |place, i| {
            const spectrum = decodedSpectrum(decoded, i, &peak);
            // Another program may have changed the archive since the first pass.
            if (place >= peak_counts.len or peak_counts[place] != spectrum.mz.len) return error.InvalidSpectrumIndex;
            try binary_reader.writeSpectrumAt(block_arena.allocator(), io, atomic.file, spectrum, try index.record_offsets.at(place));
        }
        _ = block_arena.reset(.retain_capacity);
    }
    const t2 = monotonicNs(io);
    try publish(io, &atomic);

    if (options.verbose_timing) printTiming("decode", &.{ "setup", "block_loop", "finalize" }, &.{ t0, t1, t2, monotonicNs(io) });
}
