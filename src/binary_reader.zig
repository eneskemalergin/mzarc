//! Flat dump V1: little-endian RawSpectrum records.
//! Caller owns spectra from parse/read; free with freeSpectra.

const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;

pub const RawSpectrum = struct {
    scan_id: u32,
    rt_seconds: f32,
    ms_level: u8,
    precursor_mz: f64,
    mz: []f64,
    intensity: []f32,
};

const record_header_len = 28;
const pad_after_ms_level = [_]u8{ 0, 0, 0 };
const pad_after_peak_count = [_]u8{ 0, 0, 0, 0 };

fn validateRecordPadding(header: []const u8) !void {
    if (!std.mem.eql(u8, header[9..12], &pad_after_ms_level) or
        !std.mem.eql(u8, header[24..28], &pad_after_peak_count))
    {
        return error.NonzeroReserved;
    }
}

/// What encode keeps of each record until it reads the record's block. It is four bytes, so the
/// state that grows with the file stays under 2 MB at the most records a file may hold.
pub const RecordShape = packed struct(u32) {
    peak_count: u24,
    ms_level: u8,
};

pub const DumpIndex = struct {
    records: std.ArrayList(RecordShape) = .empty,
    total_peaks: u64 = 0,
    ms1_count: usize = 0,
    ms2_count: usize = 0,

    pub fn deinit(self: *DumpIndex, allocator: Allocator) void {
        self.records.deinit(allocator);
    }
};

pub fn freeSpectra(allocator: Allocator, spectra: []RawSpectrum) void {
    for (spectra) |spectrum| {
        allocator.free(spectrum.mz);
        allocator.free(spectrum.intensity);
    }
    allocator.free(spectra);
}

pub fn writeDumpAlloc(allocator: Allocator, spectra: []const RawSpectrum) ![]u8 {
    var total_len: usize = 0;
    for (spectra) |spectrum| {
        if (spectrum.mz.len != spectrum.intensity.len) return error.MismatchedPeakArrays;
        if (spectrum.mz.len > std.math.maxInt(u32)) return error.Overflow;
        total_len = try std.math.add(usize, total_len, record_header_len);
        total_len = try std.math.add(usize, total_len, try std.math.mul(usize, spectrum.mz.len, @sizeOf(f64)));
        total_len = try std.math.add(usize, total_len, try std.math.mul(usize, spectrum.intensity.len, @sizeOf(f32)));
    }
    var out: std.Io.Writer.Allocating = try .initCapacity(allocator, total_len);
    errdefer out.deinit();
    for (spectra) |spectrum| try writeRecord(&out.writer, spectrum);
    return out.toOwnedSlice();
}

/// Writes one complete Dump V1 record: the 28-byte header, then m/z as f64 and intensity as f32.
pub fn writeRecord(out: *std.Io.Writer, spectrum: RawSpectrum) !void {
    const header = try recordHeader(spectrum);
    try out.writeAll(&header);
    try writeFloatsLe(out, f64, spectrum.mz);
    try writeFloatsLe(out, f32, spectrum.intensity);
}

/// The only encoder of the record header; rejects mismatched arrays and counts above u32.
fn recordHeader(spectrum: RawSpectrum) ![record_header_len]u8 {
    if (spectrum.mz.len != spectrum.intensity.len) return error.MismatchedPeakArrays;
    const peak_count = std.math.cast(u32, spectrum.mz.len) orelse return error.Overflow;
    var header: [record_header_len]u8 = @splat(0);
    std.mem.writeInt(u32, header[0..4], spectrum.scan_id, .little);
    std.mem.writeInt(u32, header[4..8], @bitCast(spectrum.rt_seconds), .little);
    header[8] = spectrum.ms_level;
    std.mem.writeInt(u64, header[12..20], @bitCast(spectrum.precursor_mz), .little);
    std.mem.writeInt(u32, header[20..24], peak_count, .little);
    return header;
}

fn writeFloatsLe(out: *std.Io.Writer, comptime T: type, values: []const T) !void {
    if (builtin.cpu.arch.endian() == .little) return out.writeAll(std.mem.sliceAsBytes(values));
    const Int = std.meta.Int(.unsigned, @bitSizeOf(T));
    for (values) |value| try out.writeInt(Int, @bitCast(value), .little);
}

pub fn parseDump(bytes: []const u8, allocator: Allocator) ![]RawSpectrum {
    var spectra: std.ArrayList(RawSpectrum) = .empty;
    errdefer {
        for (spectra.items) |spectrum| {
            allocator.free(spectrum.mz);
            allocator.free(spectrum.intensity);
        }
        spectra.deinit(allocator);
    }

    var offset: usize = 0;
    while (offset < bytes.len) {
        if (bytes.len - offset < record_header_len) return error.UnexpectedEndOfStream;

        try validateRecordPadding(bytes[offset .. offset + record_header_len]);

        const scan_id = readIntLe(u32, bytes[offset..][0..4]);
        const rt_seconds_bits = readIntLe(u32, bytes[offset + 4 ..][0..4]);
        const ms_level = bytes[offset + 8];
        const precursor_mz_bits = readIntLe(u64, bytes[offset + 12 ..][0..8]);
        const peak_count = readIntLe(u32, bytes[offset + 20 ..][0..4]);
        offset += record_header_len;

        const mz_bytes_len = try std.math.mul(usize, peak_count, @sizeOf(f64));
        const intensity_bytes_len = try std.math.mul(usize, peak_count, @sizeOf(f32));
        const payload_len = try std.math.add(usize, mz_bytes_len, intensity_bytes_len);
        if (bytes.len - offset < payload_len) return error.UnexpectedEndOfStream;

        // Block-scoped errdefer so ownership transfer into `spectra` does not double-free later.
        try spectra.ensureUnusedCapacity(allocator, 1);
        spectra.appendAssumeCapacity(blk: {
            const mz = try allocator.alloc(f64, peak_count);
            errdefer allocator.free(mz);
            const intensity = try allocator.alloc(f32, peak_count);
            errdefer allocator.free(intensity);

            readFloatsLe(f64, mz, bytes[offset .. offset + mz_bytes_len]);
            offset += mz_bytes_len;
            readFloatsLe(f32, intensity, bytes[offset .. offset + intensity_bytes_len]);
            offset += intensity_bytes_len;

            break :blk .{
                .scan_id = scan_id,
                .rt_seconds = @bitCast(rt_seconds_bits),
                .ms_level = ms_level,
                .precursor_mz = @bitCast(precursor_mz_bits),
                .mz = mz,
                .intensity = intensity,
            };
        });
    }

    return spectra.toOwnedSlice(allocator);
}

pub fn readBinaryDump(io: std.Io, path: []const u8, allocator: Allocator) ![]RawSpectrum {
    var file_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer file_arena.deinit();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, file_arena.allocator(), .limited(std.math.maxInt(usize)));
    return parseDump(bytes, allocator);
}

pub fn readExactAt(file: std.Io.File, io: std.Io, bytes: []u8, offset: u64) !void {
    if (try file.readPositionalAll(io, bytes, offset) != bytes.len) return error.UnexpectedEndOfStream;
}

/// Reads and checks the record header at `offset`, and returns the offset where the record ends.
fn readRecordHeader(file: std.Io.File, io: std.Io, header: *[record_header_len]u8, offset: u64, file_size: u64, max_peaks: usize) !u64 {
    if (file_size - offset < record_header_len) return error.UnexpectedEndOfStream;
    try readExactAt(file, io, header, offset);
    try validateRecordPadding(header);
    const peak_count = readIntLe(u32, header[20..24]);
    if (peak_count > max_peaks) return error.BlockResourceLimit;
    const end = try std.math.add(u64, offset, try recordLen(peak_count));
    if (end > file_size) return error.UnexpectedEndOfStream;
    return end;
}

/// Scans the record headers of a dump, reading no peaks. Rejects what `countRecords` rejects
/// and any MS level but 1 and 2.
pub fn scanFile(allocator: Allocator, io: std.Io, file: std.Io.File, max_records: usize, max_peaks: u24) !DumpIndex {
    const file_size = (try file.stat(io)).size;
    var index: DumpIndex = .{};
    errdefer index.deinit(allocator);
    // Room for the most records the file can hold, so the list never moves while it grows.
    try index.records.ensureTotalCapacityPrecise(allocator, @intCast(@min(max_records, file_size / record_header_len)));

    var has_unsupported_ms_level = false;
    var offset: u64 = 0;
    while (offset < file_size) {
        if (index.records.items.len == max_records) return error.FileResourceLimit;
        var header: [record_header_len]u8 = undefined;
        offset = try readRecordHeader(file, io, &header, offset, file_size, max_peaks);
        const shape: RecordShape = .{ .peak_count = @intCast(readIntLe(u32, header[20..24])), .ms_level = header[8] };
        switch (shape.ms_level) {
            1 => index.ms1_count += 1,
            2 => index.ms2_count += 1,
            else => has_unsupported_ms_level = true,
        }
        index.total_peaks = try std.math.add(u64, index.total_peaks, shape.peak_count);
        index.records.appendAssumeCapacity(shape);
    }
    if (has_unsupported_ms_level) return error.UnsupportedMsLevel;
    return index;
}

fn readExact(reader: *std.Io.File.Reader, bytes: []u8) !void {
    reader.interface.readSliceAll(bytes) catch |err| switch (err) {
        error.EndOfStream => return error.UnexpectedEndOfStream,
        error.ReadFailed => return reader.err orelse error.InputOutput,
    };
}

/// Reads little-endian floats straight into `values`, swapping in place on big-endian hosts.
fn readFloatsInto(reader: *std.Io.File.Reader, comptime T: type, values: []T) !void {
    try readExact(reader, std.mem.sliceAsBytes(values));
    if (builtin.cpu.arch.endian() == .little) return;
    const Int = std.meta.Int(.unsigned, @bitSizeOf(T));
    for (values) |*value| value.* = @bitCast(@byteSwap(@as(Int, @bitCast(value.*))));
}

fn spectrumOf(header: *const [record_header_len]u8, mz: []f64, intensity: []f32) RawSpectrum {
    return .{
        .scan_id = readIntLe(u32, header[0..4]),
        .rt_seconds = @bitCast(readIntLe(u32, header[4..8])),
        .ms_level = header[8],
        .precursor_mz = @bitCast(readIntLe(u64, header[12..20])),
        .mz = mz,
        .intensity = intensity,
    };
}

/// Reads the record at `offset`, which a scan found to have this `shape`. Returned peak slices
/// belong to `scratch`, which must outlive the active block.
pub fn readSpectrumAt(scratch: Allocator, reader: *std.Io.File.Reader, offset: u64, shape: RecordShape) !RawSpectrum {
    try reader.seekTo(offset);
    var header: [record_header_len]u8 = undefined;
    try readExact(reader, &header);
    if (readIntLe(u32, header[20..24]) != shape.peak_count or header[8] != shape.ms_level) return error.InputChanged;
    const mz = try scratch.alloc(f64, shape.peak_count);
    const intensity = try scratch.alloc(f32, shape.peak_count);
    try readFloatsInto(reader, f64, mz);
    try readFloatsInto(reader, f32, intensity);
    return spectrumOf(&header, mz, intensity);
}

/// The serialized Dump V1 length of one spectrum.
pub fn recordLen(peak_count: u32) !u64 {
    return recordsLen(1, peak_count);
}

/// The serialized Dump V1 length of `record_count` spectra with `peak_count` peaks in all.
pub fn recordsLen(record_count: u64, peak_count: u64) !u64 {
    return std.math.add(
        u64,
        try std.math.mul(u64, record_count, record_header_len),
        try std.math.mul(u64, peak_count, @sizeOf(f64) + @sizeOf(f32)),
    );
}

/// Walks every record header of `file` and returns the record count, reading no payload.
/// Rejects truncation, nonzero reserved bytes, more than `max_records` records, and a record
/// with more than `max_peaks` peaks.
pub fn countRecords(io: std.Io, file: std.Io.File, max_records: usize, max_peaks: usize) !usize {
    const file_size = (try file.stat(io)).size;
    var count: usize = 0;
    var offset: u64 = 0;
    while (offset < file_size) {
        if (count == max_records) return error.FileResourceLimit;
        var header: [record_header_len]u8 = undefined;
        offset = try readRecordHeader(file, io, &header, offset, file_size, max_peaks);
        count += 1;
    }
    return count;
}

/// Reads records in file order through a caller-owned buffer. A returned spectrum borrows the
/// reader's peak arrays until the next call; `max_peaks` bounds them.
pub const RecordReader = struct {
    file_reader: std.Io.File.Reader,
    max_peaks: usize,
    mz: std.ArrayList(f64) = .empty,
    intensity: std.ArrayList(f32) = .empty,

    pub fn init(io: std.Io, file: std.Io.File, buffer: []u8, max_peaks: usize) RecordReader {
        return .{ .file_reader = file.reader(io, buffer), .max_peaks = max_peaks };
    }

    pub fn deinit(self: *RecordReader, allocator: Allocator) void {
        self.mz.deinit(allocator);
        self.intensity.deinit(allocator);
    }

    /// The next record, or null at the exact end of the file.
    pub fn next(self: *RecordReader, allocator: Allocator) !?RawSpectrum {
        _ = self.file_reader.interface.peekByte() catch |err| switch (err) {
            error.EndOfStream => return null,
            error.ReadFailed => return self.file_reader.err orelse error.InputOutput,
        };
        var header: [record_header_len]u8 = undefined;
        try readExact(&self.file_reader, &header);
        try validateRecordPadding(&header);
        const peak_count = readIntLe(u32, header[20..24]);
        if (peak_count > self.max_peaks) return error.BlockResourceLimit;
        try self.mz.resize(allocator, peak_count);
        try self.intensity.resize(allocator, peak_count);
        try readFloatsInto(&self.file_reader, f64, self.mz.items);
        try readFloatsInto(&self.file_reader, f32, self.intensity.items);
        return spectrumOf(&header, self.mz.items, self.intensity.items);
    }
};

fn readIntLe(comptime T: type, bytes: []const u8) T {
    return std.mem.readInt(T, bytes[0..@sizeOf(T)], .little);
}

fn floatBytesLe(scratch: Allocator, comptime T: type, values: []const T) ![]const u8 {
    if (builtin.cpu.arch.endian() == .little) return std.mem.sliceAsBytes(values);

    const bytes = try scratch.alloc(u8, try std.math.mul(usize, values.len, @sizeOf(T)));
    const Int = std.meta.Int(.unsigned, @bitSizeOf(T));
    for (values, 0..) |value, idx| {
        const start = idx * @sizeOf(T);
        std.mem.writeInt(Int, bytes[start..][0..@sizeOf(T)], @bitCast(value), .little);
    }
    return bytes;
}

fn writeVectorsAll(file: std.Io.File, io: std.Io, vectors: *const [3][]const u8, offset: u64) !void {
    var vector_index: usize = 0;
    var vector_offset: usize = 0;
    var file_offset = offset;
    while (vector_index < vectors.len) {
        while (vector_index < vectors.len and vector_offset == vectors[vector_index].len) {
            vector_index += 1;
            vector_offset = 0;
        }
        if (vector_index == vectors.len) break;

        var active: [3][]const u8 = undefined;
        var active_len: usize = 0;
        active[active_len] = vectors[vector_index][vector_offset..];
        active_len += 1;
        for (vectors[vector_index + 1 ..]) |vector| {
            if (vector.len == 0) continue;
            active[active_len] = vector;
            active_len += 1;
        }

        var remaining = try file.writePositional(io, active[0..active_len], file_offset);
        if (remaining == 0) return error.WriteZero;
        file_offset = try std.math.add(u64, file_offset, remaining);
        while (remaining != 0) {
            const available = vectors[vector_index].len - vector_offset;
            if (remaining < available) {
                vector_offset += remaining;
                remaining = 0;
            } else {
                remaining -= available;
                vector_index += 1;
                vector_offset = 0;
                while (vector_index < vectors.len and vectors[vector_index].len == 0) vector_index += 1;
            }
        }
    }
}

/// Write one spectrum at its final Dump V1 offset. `scratch` is block-scoped.
pub fn writeSpectrumAt(scratch: Allocator, io: std.Io, file: std.Io.File, spectrum: RawSpectrum, offset: u64) !void {
    const header = try recordHeader(spectrum);
    const mz_bytes = try floatBytesLe(scratch, f64, spectrum.mz);
    const intensity_bytes = try floatBytesLe(scratch, f32, spectrum.intensity);
    try writeVectorsAll(file, io, &.{ &header, mz_bytes, intensity_bytes }, offset);
}

fn readFloatsLe(comptime T: type, dst: []T, src: []const u8) void {
    if (builtin.cpu.arch.endian() == .little) {
        @memcpy(std.mem.sliceAsBytes(dst), src);
        return;
    }
    const Int = std.meta.Int(.unsigned, @bitSizeOf(T));
    for (dst, 0..) |*value, idx| {
        const start = idx * @sizeOf(T);
        value.* = @bitCast(readIntLe(Int, src[start..][0..@sizeOf(T)]));
    }
}
