//! The `.mzarc` file: a header, and a document in blocks (`blocks.zig`). An exact archive holds the
//! file itself, a lossy one the rounded document of `lossy.zig`. The header has the length of the
//! document and a checksum of the blocks.
//!
//! An output is written beside its destination and renamed over it at the end, so a command that
//! fails leaves the file that was there.

const std = @import("std");
const builtin = @import("builtin");
const zipir = @import("zipir");
const blocks = @import("blocks.zig");
const lossy = @import("lossy.zig");

const READ_BYTES = 64 << 10;
const WRITE_BYTES = 512 << 10;

pub const Mode = enum { exact, lossy };
pub const Report = lossy.Report;

pub const Sizes = struct { mode: Mode, archive: u64, document: u64 };

const Header = extern struct {
    magic: [4]u8 = "MZAR".*,
    version: [2]u16 = .{ 1, 0 },
    flags: u32,
    codec: u16 = 2,
    profile: u16,
    checksum: u32,
    reserved: u32 = 0,
    stored: u64,

    const DOCUMENT = 1 << 4;
    const LOSSLESS = 1 << 0;

    comptime {
        std.debug.assert(@sizeOf(Header) == 32 and builtin.cpu.arch.endian() == .little);
    }

    fn init(mode: Mode, stored: u64, checksum: u32) Header {
        return .{
            .flags = if (mode == .exact) DOCUMENT | LOSSLESS else DOCUMENT,
            .profile = if (mode == .exact) 0 else 2,
            .checksum = checksum,
            .stored = stored,
        };
    }

    fn check(self: *const Header) !Mode {
        if (!std.mem.eql(u8, &self.magic, "MZAR")) return error.NotAnArchive;
        if (self.version[0] != 1 or self.version[1] != 0) return error.UnsupportedVersion;
        if (self.codec == 1 or self.flags & DOCUMENT == 0) return error.ArchiveFromEarlierVersion;
        for (std.enums.values(Mode)) |known| {
            if (std.meta.eql(self.*, init(known, self.stored, self.checksum))) return known;
        }
        return error.DamagedArchive;
    }
};

pub fn encode(
    allocator: std.mem.Allocator,
    io: std.Io,
    input_path: []const u8,
    output_path: []const u8,
    mode: Mode,
    report: *Report,
) !Sizes {
    const cwd = std.Io.Dir.cwd();
    const input = try cwd.openFile(io, input_path, .{});
    defer input.close(io);
    var output = try cwd.createFileAtomic(io, output_path, .{ .replace = true });
    defer output.deinit(io);
    var file = output.file.writer(io, &.{});
    try file.seekTo(@sizeOf(Header));
    var buffer: [READ_BYTES]u8 = undefined;
    var stored = file.interface.hashed(zipir.Crc32.init(), &buffer);
    var encoder: blocks.Encoder = try .init(allocator, &stored.writer);
    defer encoder.deinit();
    const document = writeDocument(allocator, io, input, mode, &encoder, report) catch |err| {
        const cause = if (err == error.WriteFailed) encoder.failure orelse err else err;
        return if (cause == error.WriteFailed) file.err orelse err else cause;
    };
    try stored.writer.flush();
    const header: Header = .init(mode, encoder.len, stored.hasher.final());
    try output.file.writePositionalAll(io, std.mem.asBytes(&header), 0);
    try output.replace(io);
    return .{ .mode = mode, .archive = file.pos, .document = document };
}

fn writeDocument(
    allocator: std.mem.Allocator,
    io: std.Io,
    input: std.Io.File,
    mode: Mode,
    encoder: *blocks.Encoder,
    report: *Report,
) !u64 {
    var reader = input.readerStreaming(io, &.{});
    const len = switch (mode) {
        .exact => reader.interface.streamRemaining(&encoder.writer) catch |err|
            return if (err == error.ReadFailed) reader.err orelse err else err,
        .lossy => try lossy.writeRounded(allocator, io, input, &encoder.writer, report),
    };
    try encoder.finish();
    return len;
}

pub fn decode(allocator: std.mem.Allocator, io: std.Io, input_path: []const u8, output_path: []const u8) !Sizes {
    const cwd = std.Io.Dir.cwd();
    const input = try cwd.openFile(io, input_path, .{});
    defer input.close(io);
    var output = try cwd.createFileAtomic(io, output_path, .{ .replace = true });
    defer output.deinit(io);
    const buffer = try allocator.alloc(u8, WRITE_BYTES);
    defer allocator.free(buffer);
    var file = output.file.writer(io, buffer);
    const sizes = restore(allocator, io, input, &file.interface) catch |err|
        return if (err == error.WriteFailed) file.err orelse err else err;
    try output.replace(io);
    return sizes;
}

pub fn inspect(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !Sizes {
    const input = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer input.close(io);
    var buffer: [READ_BYTES]u8 = undefined;
    var nowhere: std.Io.Writer.Discarding = .init(&buffer);
    return restore(allocator, io, input, &nowhere.writer);
}

fn restore(allocator: std.mem.Allocator, io: std.Io, input: std.Io.File, out: *std.Io.Writer) !Sizes {
    var reader = input.readerStreaming(io, &.{});
    var header: Header = undefined;
    reader.interface.readSliceAll(std.mem.asBytes(&header)) catch |err|
        return if (err == error.EndOfStream) error.NotAnArchive else reader.err orelse err;
    const mode = try header.check();
    var buffer: [READ_BYTES]u8 = undefined;
    var stored = reader.interface.hashed(zipir.Crc32.init(), &buffer);
    const document = restoreDocument(allocator, mode, &header, &stored.reader, out) catch |err|
        return if (err == error.ReadFailed) reader.err orelse err else err;
    if (stored.hasher.final() != header.checksum) return error.DamagedArchive;
    try out.flush();
    return .{ .mode = mode, .archive = reader.pos, .document = document };
}

fn restoreDocument(allocator: std.mem.Allocator, mode: Mode, header: *const Header, stored: *std.Io.Reader, out: *std.Io.Writer) !u64 {
    if (mode == .exact) {
        if (try blocks.decode(allocator, stored, out, header.stored) != header.stored) return error.DamagedArchive;
        return header.stored;
    }
    const buffer = try allocator.alloc(u8, WRITE_BYTES);
    defer allocator.free(buffer);
    var restorer: lossy.Restorer = try .init(allocator, out, buffer);
    defer restorer.deinit();
    const len = blocks.decode(allocator, stored, &restorer.writer, header.stored) catch |err|
        return if (err == error.WriteFailed) restorer.failure orelse err else err;
    if (len != header.stored) return error.DamagedArchive;
    restorer.finish() catch |err| return if (err == error.WriteFailed) restorer.failure orelse err else err;
    return restorer.len;
}

// --- Tests ---

test {
    _ = blocks;
    _ = lossy;
    _ = @import("arrays.zig");
    _ = @import("chunks.zig");
    _ = @import("numbers.zig");
    _ = @import("rans.zig");
    _ = @import("text.zig");
}
