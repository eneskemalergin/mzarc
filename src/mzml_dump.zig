//! Dump V1 from mzML on zmz, byte for byte the records of the Pyteomics reference converter
//! (`test/fixtures/small.bin` freezes one). Spectra in source order; peaks sorted by m/z (stable)
//! when the source is not.
//! `binary_reader.writeRecord` owns the record bytes.

const std = @import("std");
const mzml = @import("zmz").mzml;
const binary_reader = @import("binary_reader");
const block = @import("block");
const codec = @import("codec");

// One record above the format's peak limit cannot be encoded, so its arrays are never read whole.
// An f64 array of that many values takes 4 MiB; its Base64 text, with line breaks, stays under 8 MiB.
const MAX_PEAKS = block.MAX_BLOCK_PEAKS;
const MAX_ARRAY_BYTES = MAX_PEAKS * @sizeOf(f64);

pub const Summary = struct {
    spectra: usize = 0,
    peaks: usize = 0,
    ms1: usize = 0,
    ms2: usize = 0,
    bytes: u64 = 0,
};

const MZ = mzml.model.Terms.MZ_ARRAY;
const INTENSITY = mzml.model.Terms.INTENSITY_ARRAY;

fn selectArray(_: ?*anyopaque, view: mzml.StreamReader.Selection) mzml.model.MetadataError!mzml.StreamReader.Payload {
    if (try view.node.parameter(view.groups, MZ) != null) return .retain;
    if (try view.node.parameter(view.groups, INTENSITY) != null) return .retain;
    return .skip;
}

fn selectRecord(_: ?*anyopaque, view: mzml.StreamReader.Selection) mzml.model.MetadataError!mzml.StreamReader.Payload {
    return if (view.node.kind == .spectrum) .retain else .skip;
}

pub fn dump(io: std.Io, allocator: std.mem.Allocator, input_path: []const u8, output_path: []const u8) !Summary {
    const input_file = try std.Io.Dir.cwd().openFile(io, input_path, .{});
    defer input_file.close(io);
    var input_buffer: [64 * 1024]u8 = undefined;
    var input = input_file.reader(io, &input_buffer);
    var reader = try mzml.StreamReader.init(allocator, &input.interface, .{
        .array_selector = .{ .select = selectArray, .select_record = selectRecord },
        .limits = .{ .binary_text_bytes = 2 * MAX_ARRAY_BYTES },
    });
    defer reader.deinit();
    errdefer if (reader.diagnostic()) |report| std.debug.print("{s}: {f}\n", .{ input_path, report });
    const header = try reader.readHeader();
    // Numpress decodes to f64; as in the Pyteomics reference, values return to their declared precision.
    var decoded = mzml.DecodedArrays.init(allocator, .{
        .array_bytes = MAX_ARRAY_BYTES,
        .record_array_bytes = 2 * MAX_ARRAY_BYTES,
        .numpress_precision = .declared,
    });
    defer decoded.deinit();

    // A failed dump leaves an existing destination unchanged, as encode and decode do.
    var atomic = try std.Io.Dir.cwd().createFileAtomic(io, output_path, .{ .replace = true });
    defer atomic.deinit(io);
    var output_buffer: [64 * 1024]u8 = undefined;
    var output = atomic.file.writer(io, &output_buffer);
    const out = &output.interface;

    var mz: std.ArrayList(f64) = .empty;
    defer mz.deinit(allocator);
    var intensity: std.ArrayList(f32) = .empty;
    defer intensity.deinit(allocator);
    var order: std.ArrayList(u32) = .empty;
    defer order.deinit(allocator);

    var summary: Summary = .{};
    while (try reader.nextDecodedRecord(&decoded)) |record| {
        if (record.node.kind != .spectrum) continue;
        mz.clearRetainingCapacity();
        intensity.clearRetainingCapacity();
        for (0..decoded.len()) |position| {
            const array = decoded.get(position).?;
            const is_mz = array.role == .mz;
            switch (array.values) {
                inline else => |values| {
                    const held = if (is_mz) mz.items.len else intensity.items.len;
                    if (values.len > MAX_PEAKS - held) return error.BlockResourceLimit;
                    // Each value converts straight to its field's type, so it rounds once: an integer
                    // intensity above 2^53 would round twice through f64.
                    const is_float = @typeInfo(@TypeOf(values[0])) == .float;
                    for (values) |value| {
                        if (is_mz) {
                            try mz.append(allocator, if (is_float) @floatCast(value) else @floatFromInt(value));
                        } else {
                            try intensity.append(allocator, if (is_float) @floatCast(value) else @floatFromInt(value));
                        }
                    }
                },
            }
        }
        if (mz.items.len != intensity.items.len) return error.MismatchedPeakArrays;

        const ms_level = try record.msLevel(header.groups) orelse 0;
        try sortByMz(allocator, &order, mz.items, intensity.items);
        try binary_reader.writeRecord(out, .{
            .scan_id = try scanId(record),
            .rt_seconds = try narrowSeconds(try retentionSeconds(record, header.groups)),
            .ms_level = std.math.cast(u8, ms_level) orelse return error.MsLevelOutOfRange,
            .precursor_mz = if (ms_level > 1) try precursorMz(record, header.groups) else 0,
            .mz = mz.items,
            .intensity = intensity.items,
        });

        summary.bytes += try binary_reader.recordLen(@intCast(mz.items.len));
        summary.spectra += 1;
        summary.peaks += mz.items.len;
        if (ms_level == 1) summary.ms1 += 1;
        if (ms_level == 2) summary.ms2 += 1;
    }
    try out.flush();
    try codec.publish(io, &atomic);
    return summary;
}

// The number after the first "scan=" that has digits, else the record's index.
fn scanId(record: mzml.model.Record) !u32 {
    var rest = record.id;
    while (std.mem.indexOf(u8, rest, "scan=")) |at| {
        rest = rest[at + "scan=".len ..];
        var digits: usize = 0;
        while (digits < rest.len and std.ascii.isDigit(rest[digits])) digits += 1;
        if (digits != 0) return std.fmt.parseInt(u32, rest[0..digits], 10);
    }
    const index = record.index orelse return error.MissingScanId;
    return std.math.cast(u32, index) orelse error.Overflow;
}

fn retentionSeconds(record: mzml.model.Record, groups: []const mzml.cv.Group) !f64 {
    if (record.scans().len == 0) return 0;
    const time = try record.scans()[0].scanStartTime(groups) orelse return 0;
    // The unit name decides; without one, the unit accession does (UO:0000031 is minute).
    const unit = time.parameter.unit;
    const minutes = if (unit.name) |name|
        std.mem.eql(u8, name, "minute") or std.mem.eql(u8, name, "minutes") or std.mem.eql(u8, name, "min")
    else if (unit.accession) |accession|
        std.mem.eql(u8, accession.raw, "UO:0000031")
    else
        false;
    return if (minutes) time.value * 60 else time.value;
}

// A finite time beyond the f32 range cannot be stored, so it is refused rather than written as infinity.
fn narrowSeconds(seconds: f64) !f32 {
    const narrow: f32 = @floatCast(seconds);
    if (std.math.isInf(narrow) and !std.math.isInf(seconds)) return error.Overflow;
    return narrow;
}

// Only the m/z field is read: a malformed charge or intensity beside it does not erase it, and a
// malformed m/z is refused.
fn precursorMz(record: mzml.model.Record, groups: []const mzml.cv.Group) !f64 {
    if (record.precursors().len == 0) return 0;
    const ions = record.precursors()[0].selectedIons() catch return 0;
    if (ions.len == 0) return 0;
    const fields = ions[0].selectedIonFields(groups) catch return 0;
    return if (try fields.mz) |mz| mz.value else 0;
}

// Stable sort by m/z, as numpy's mergesort argsort, only when the values are out of order.
fn sortByMz(allocator: std.mem.Allocator, order: *std.ArrayList(u32), mz: []f64, intensity: []f32) !void {
    if (mz.len < 2) return;
    var sorted = true;
    for (1..mz.len) |i| sorted = sorted and mz[i - 1] <= mz[i];
    if (sorted) return;
    order.clearRetainingCapacity();
    for (0..mz.len) |i| try order.append(allocator, @intCast(i));
    // Ties fall back to source position, so this unstable sort yields the stable order.
    std.sort.pdq(u32, order.items, mz, struct {
        fn lessThan(values: []f64, a: u32, b: u32) bool {
            const x = values[a];
            const y = values[b];
            if (x < y or (!std.math.isNan(x) and std.math.isNan(y))) return true;
            if (y < x or (!std.math.isNan(y) and std.math.isNan(x))) return false;
            return a < b;
        }
    }.lessThan);
    const mz_copy = try allocator.dupe(f64, mz);
    defer allocator.free(mz_copy);
    const intensity_copy = try allocator.dupe(f32, intensity);
    defer allocator.free(intensity_copy);
    for (order.items, 0..) |source, i| {
        mz[i] = mz_copy[source];
        intensity[i] = intensity_copy[source];
    }
}
