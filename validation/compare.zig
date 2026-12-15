//! Compares the arrays of two mzML files, for the benchmark and for checks on real files. It is no
//! part of mzarc and shares no code with it, so that a mistake there cannot hide here.
//!
//! The records, their IDs, and the types and lengths of their arrays have to agree, and every array
//! has to hold the same bits. With `--lossy` the peaks of a spectrum may be off by what the lossy mode
//! allows: a 64-bit m/z by 0.000001, an intensity by 1 / 4096 of its value.
//!
//! The exit status is 0 when the files agree, 1 when they do not or cannot be read, and 2 for wrong
//! arguments.

const std = @import("std");
const mzml = @import("zmz").mzml;

const Record = mzml.model.Record;

const MAX_ARRAY_BYTES = 32 << 20;
const MZ_LIMIT = 0.000001;
const INTENSITY_LIMIT = 1.0 / 4096.0;

const Side = struct {
    path: []const u8,
    buffer: [64 * 1024]u8,
    input: std.Io.File.Reader,
    reader: mzml.StreamReader,
    arrays: mzml.DecodedArrays,

    fn open(self: *Side, allocator: std.mem.Allocator, io: std.Io, path: []const u8) !void {
        self.path = path;
        self.input = (try std.Io.Dir.cwd().openFile(io, path, .{})).reader(io, &self.buffer);
        self.reader = try .init(allocator, &self.input.interface, .{ .limits = .{ .binary_text_bytes = 2 * MAX_ARRAY_BYTES } });
        self.arrays = .init(allocator, .{ .array_bytes = MAX_ARRAY_BYTES, .record_array_bytes = 2 * MAX_ARRAY_BYTES });
    }

    fn close(self: *Side, io: std.Io) void {
        self.arrays.deinit();
        self.reader.deinit();
        self.input.file.close(io);
    }

    fn next(self: *Side) !?Record {
        errdefer if (self.reader.diagnostic()) |report| std.debug.print("{s}: {f}\n", .{ self.path, report });
        return self.reader.nextDecodedRecord(&self.arrays);
    }
};

const Totals = struct {
    spectra: u64 = 0,
    chromatograms: u64 = 0,
    arrays: u64 = 0,
    peaks: u64 = 0,
    mz_error: f64 = 0,
    intensity_error: f64 = 0,
};

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const lossy = args.len == 4 and std.mem.eql(u8, args[3], "--lossy");
    if (args.len != 3 and !lossy) {
        std.debug.print("usage: compare ORIGINAL.mzML RESTORED.mzML [--lossy]\n", .{});
        return 2;
    }
    var sides: [2]Side = undefined;
    try sides[0].open(init.gpa, init.io, args[1]);
    defer sides[0].close(init.io);
    try sides[1].open(init.gpa, init.io, args[2]);
    defer sides[1].close(init.io);

    var buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stdout.interface;
    var totals: Totals = .{};
    while (true) {
        const before = try sides[0].next();
        const after = try sides[1].next();
        if (before == null and after == null) break;
        const difference = compareRecords(&totals, &sides, before, after, lossy) orelse continue;
        const id = (before orelse after.?).id;
        try out.print("differs: {s}, {s}\n", .{ id, difference });
        try out.flush();
        return 1;
    }
    inline for (std.meta.fields(Totals)) |field| {
        const value = @field(totals, field.name);
        if (field.type == u64) {
            try out.print("{s}: {d}\n", .{ field.name, value });
        } else if (lossy) {
            try out.print("{s}: {d:.12}\n", .{ field.name, value });
        }
    }
    try out.flush();
    return 0;
}

fn compareRecords(totals: *Totals, sides: *const [2]Side, before: ?Record, after: ?Record, lossy: bool) ?[]const u8 {
    if (before == null) return "only in the restored file";
    if (after == null) return "only in the original file";
    const spectrum = before.?.node.kind == .spectrum;
    if (before.?.node.kind != after.?.node.kind or !std.mem.eql(u8, before.?.id, after.?.id)) return "another record in its place";
    if (sides[0].arrays.len() != sides[1].arrays.len()) return "another number of arrays";

    for (0..sides[0].arrays.len()) |position| {
        const original = sides[0].arrays.get(position).?;
        const restored = sides[1].arrays.get(position).?;
        if (original.role != restored.role) return "an array of another kind";
        if (std.meta.activeTag(original.values) != std.meta.activeTag(restored.values)) return "an array of another type";
        switch (original.values) {
            inline else => |values, tag| {
                const others = @field(restored.values, @tagName(tag));
                if (values.len != others.len) return "an array of another length";
                if (!std.mem.eql(u8, std.mem.sliceAsBytes(values), std.mem.sliceAsBytes(others))) {
                    const allowed = lossy and spectrum and switch (original.role orelse .other) {
                        .mz => tag == .float64 and mzWithin(totals, values, others),
                        .intensity => (tag == .float32 or tag == .float64) and intensitiesWithin(totals, values, others),
                        else => false,
                    };
                    if (!allowed) return "an array with other values";
                }
                if (spectrum and original.role == .mz) totals.peaks += values.len;
            },
        }
        totals.arrays += 1;
    }
    if (spectrum) totals.spectra += 1 else totals.chromatograms += 1;
    return null;
}

fn mzWithin(totals: *Totals, values: []const f64, others: []const f64) bool {
    for (values, others) |before, after| {
        const off = @abs(before - after);
        const rounding = 4 * std.math.floatEps(f64) * (@abs(before) + MZ_LIMIT);
        if (!(off <= MZ_LIMIT + rounding)) return false;
        totals.mz_error = @max(totals.mz_error, off);
    }
    return true;
}

fn intensitiesWithin(totals: *Totals, values: anytype, others: @TypeOf(values)) bool {
    for (values, others) |before, after| {
        if (before == after or (std.math.isNan(before) and std.math.isNan(after))) continue;
        const off = @abs((@as(f64, after) - before) / before);
        if (!(off <= INTENSITY_LIMIT)) return false;
        totals.intensity_error = @max(totals.intensity_error, off);
    }
    return true;
}

// --- Tests ---

test "[failure] - [limits]: finds an m/z just past its limit" {
    var totals: Totals = .{};
    const values = [_]f64{ 100.5, 1999.99 };
    try std.testing.expect(mzWithin(&totals, &values, &.{ 100.5 - 9.99e-7, 1999.99 }));
    try std.testing.expectApproxEqAbs(9.99e-7, totals.mz_error, 1e-12);
    for ([_]f64{ 100.5 - 1.001e-6, std.math.nan(f64) }) |wrong| {
        try std.testing.expect(!mzWithin(&totals, &values, &.{ wrong, 1999.99 }));
    }
    try std.testing.expect(mzWithin(&totals, &.{-5e8 - 13 * 0x1p-24}, &.{-5e8 - 13 * 0x1p-24 + 9.6e-7}));
}

test "[failure] - [limits]: finds an intensity just past its limit, and a zero or a sign that changed" {
    var totals: Totals = .{};
    const values = [_]f64{ 10, 0, 1e6 };
    try std.testing.expect(intensitiesWithin(&totals, &values, &.{ 10 - 0.999 * 10 * INTENSITY_LIMIT, 0, 1e6 }));
    try std.testing.expectApproxEqAbs(0.999 * INTENSITY_LIMIT, totals.intensity_error, 1e-12);
    for ([_][3]f64{
        .{ 10 - 1.001 * 10 * INTENSITY_LIMIT, 0, 1e6 },
        .{ 10, 1e-9, 1e6 },
        .{ 10, 0, std.math.nan(f64) },
        .{ -10, 0, 1e6 },
        .{ 0, 0, 1e6 },
    }) |wrong| {
        try std.testing.expect(!intensitiesWithin(&totals, &values, &wrong));
    }
}
