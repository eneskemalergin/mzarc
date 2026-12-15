//! Tests the lossy mode: how far a value may move, that nothing else changes, that lengths, index, and
//! checksum fit the restored document, and which arrays and documents it leaves alone.

const std = @import("std");
const archive = @import("archive");
const zmz = @import("zmz");
const Files = @import("files.zig").Files;

const allocator = std.testing.allocator;

const MZ = "MS:1000514";
const INTENSITY = "MS:1000515";
const TIME = "MS:1000595";
const FLOAT32 = "MS:1000521";
const FLOAT64 = "MS:1000523";
const INT64 = "MS:1000522";
const ZLIB = "MS:1000574";
const PLAIN = "MS:1000576";

const Document = struct {
    out: std.Io.Writer.Allocating = .init(allocator),

    fn deinit(self: *Document) void {
        self.out.deinit();
    }

    fn add(self: *Document, comptime format: []const u8, args: anytype) !void {
        try self.out.writer.print(format, args);
    }

    fn addArray(self: *Document, T: type, values: []const T, role: []const u8, compression: []const u8) !void {
        const bytes = std.mem.sliceAsBytes(values);
        var compressor: zmz.zlib.Compressor = try .init(allocator, .even);
        defer compressor.deinit();
        const buffer = try allocator.alloc(u8, zmz.zlib.compressBound(bytes.len));
        defer allocator.free(buffer);
        const coded = if (std.mem.eql(u8, compression, ZLIB)) try compressor.compress(buffer, bytes) else bytes;
        const kind = if (T == f32) FLOAT32 else if (T == f64) FLOAT64 else INT64;
        try self.add("<binaryDataArray encodedLength=\"{d}\">\n", .{std.base64.standard.Encoder.calcSize(coded.len)});
        for ([_][]const u8{ kind, compression, role }) |term| try self.add("  <cvParam cvRef=\"MS\" accession=\"{s}\"/>\n", .{term});
        try self.add("  <binary>{b64}</binary></binaryDataArray>\n", .{coded});
    }

    fn addIndex(self: *Document, early: usize) !void {
        const text = try allocator.dupe(u8, self.out.written());
        defer allocator.free(text);
        try self.add("<indexList count=\"2\">", .{});
        for ([_][]const u8{ "spectrum", "chromatogram" }) |name| {
            try self.add("<index name=\"{s}\">", .{name});
            var tag: [32]u8 = undefined;
            const wanted = try std.fmt.bufPrint(&tag, "<{s} ", .{name});
            var from: usize = 0;
            while (std.mem.indexOfPos(u8, text, from, wanted)) |at| : (from = at + 1) {
                try self.add("\n<offset idRef=\"x\">{d}</offset>", .{at - early});
            }
            try self.add("</index>", .{});
        }
        try self.add("</indexList>\n<indexListOffset>{d}</indexListOffset>\n<fileChecksum>", .{text.len - early});
        try self.add("{s}</fileChecksum>\n</indexedmzML>\n", .{&sha1(self.out.written())});
    }
};

fn sha1(bytes: []const u8) [40]u8 {
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

const HEAD = "<?xml version=\"1.0\"?>\n<indexedmzML xmlns=\"http://psi.hupo.org/ms/mzml\"><mzML version=\"1.1.0\">";
const TAIL = "</chromatogramList></run></mzML>\n";

fn between(text: []const u8, from: *usize, before: []const u8, after: []const u8) ?[]const u8 {
    const start = (std.mem.indexOfPos(u8, text, from.*, before) orelse return null) + before.len;
    const end = std.mem.indexOfPos(u8, text, start, after).?;
    from.* = end;
    return text[start..end];
}

fn withoutDerived(text: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var at: usize = 0;
    const places = [_][2][]const u8{
        .{ "encodedLength=\"", "\"" },
        .{ "<binary>", "<" },
        .{ "<offset idRef=\"x\">", "<" },
        .{ "<indexListOffset>", "<" },
        .{ "<fileChecksum>", "<" },
    };
    while (true) {
        var next: usize = text.len;
        var end: usize = text.len;
        for (places) |place| {
            const start = (std.mem.indexOfPos(u8, text, at, place[0]) orelse continue) + place[0].len;
            if (start >= next) continue;
            next = start;
            end = std.mem.indexOfPos(u8, text, start, place[1]).?;
        }
        try out.writer.writeAll(text[at..next]);
        if (next == text.len) return out.toOwnedSlice();
        at = end;
    }
}

fn expectDerived(text: []const u8) !void {
    var at: usize = 0;
    while (between(text, &at, "encodedLength=\"", "\"")) |length| {
        try std.testing.expectEqual(between(text, &at, "<binary>", "<").?.len, try std.fmt.parseInt(usize, length, 10));
    }
    at = 0;
    var record: usize = 0;
    while (between(text, &at, "<offset idRef=\"x\">", "<")) |offset| {
        const spectrum = std.mem.indexOfPos(u8, text, record, "<spectrum ");
        record = spectrum orelse std.mem.indexOfPos(u8, text, record, "<chromatogram ").?;
        try std.testing.expectEqual(record, try std.fmt.parseInt(usize, offset, 10));
        record += 1;
    }
    at = 0;
    const index = try std.fmt.parseInt(usize, between(text, &at, "<indexListOffset>", "<").?, 10);
    try std.testing.expectEqual(std.mem.indexOf(u8, text, "<indexList ").?, index);
    const checksum = between(text, &at, "<fileChecksum>", "<").?;
    try std.testing.expectEqualStrings(&sha1(text[0 .. at - checksum.len]), checksum);
}

fn arrayValues(T: type, text: []const u8, number: usize) ![]T {
    var at: usize = 0;
    for (0..number) |_| _ = between(text, &at, "<binaryDataArray ", "</binaryDataArray>").?;
    const array = between(text, &at, "<binaryDataArray ", "</binaryDataArray>").?;
    at = 0;
    const base64 = between(array, &at, "<binary>", "<").?;
    const coded = try allocator.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(base64));
    defer allocator.free(coded);
    try std.base64.standard.Decoder.decode(coded, base64);
    const values = try allocator.alloc(T, 40_000);
    defer allocator.free(values);
    const plain = std.mem.indexOf(u8, array, ZLIB) == null;
    const bytes = if (plain) coded else try zmz.zlib.decompress(std.mem.sliceAsBytes(values), coded);
    const out = try allocator.alloc(T, bytes.len / @sizeOf(T));
    @memcpy(std.mem.sliceAsBytes(out), bytes);
    return out;
}

fn expectIntensities(T: type, before: []const T, after: []const T) !void {
    try std.testing.expectEqual(before.len, after.len);
    for (before, after) |expected, got| {
        const moved = @abs(@as(f64, expected) - @as(f64, got));
        if (std.math.isFinite(expected)) {
            try std.testing.expect(moved <= 0x1p-12 * @abs(@as(f64, expected)));
            try std.testing.expectEqual(std.math.signbit(expected), std.math.signbit(got));
        } else try std.testing.expectEqualSlices(u8, std.mem.asBytes(&expected), std.mem.asBytes(&got));
    }
}

test "[property] - [lossy mode]: values stay within their limits, and everything else stays" {
    var files: Files = .init();
    defer files.deinit();
    var prng = std.Random.DefaultPrng.init(std.testing.random_seed);
    const random = prng.random();
    for (0..40) |round| {
        const compression = if (round % 2 == 0) ZLIB else PLAIN;
        var mz: [40]f64 = undefined;
        for (&mz) |*value| value.* = std.math.exp2(24 * random.float(f64)) - 1;
        var narrow_mz: [40]f64 = undefined;
        for (&narrow_mz) |*value| value.* = @as(f32, @floatCast(2000 * random.float(f64)));
        var wide: [40]f64 = undefined;
        for (&wide) |*value| value.* = std.math.exp2(200 * random.float(f64) - 100);
        var narrow: [40]f32 = undefined;
        for (&narrow) |*value| value.* = @bitCast(random.int(u32) & 0x7eff_ffff);
        wide[0..5].* = .{ 0, -0.0, -1234.5678, 4095, std.math.floatMax(f64) };
        narrow[0..7].* = .{ 0, -0.0, -1234.5678, 4095, std.math.floatMax(f32), std.math.inf(f32), std.math.nan(f32) };
        const counts = [_]i64{ 1, -5, 1 << 53 };
        const masses = [_]f32{ 100.123456, 445.12003, 1999.9876 };

        var document: Document = .{};
        defer document.deinit();
        try document.add(HEAD ++ "<run><spectrumList count=\"2\">\n", .{});
        try document.add("<spectrum id=\"a &lt; b\" defaultArrayLength=\"40\"><!-- a <comment> --><binaryDataArrayList>\n", .{});
        try document.addArray(f64, &mz, MZ, compression);
        try document.addArray(f32, &narrow, INTENSITY, compression);
        try document.add("<binaryDataArrayList/></binaryDataArrayList></spectrum>", .{});
        try document.add("<spectrum id=\"32-bit m/z\" defaultArrayLength=\"3\">", .{});
        try document.addArray(f32, &masses, MZ, compression);
        try document.add("</spectrum>\n<spectrum id=\"two\" defaultArrayLength=\"40\"><binaryDataArrayList>\n", .{});
        try document.addArray(f64, &narrow_mz, MZ, compression);
        try document.addArray(f64, &wide, INTENSITY, compression);
        try document.add("</binaryDataArrayList></spectrum>\n</spectrumList><chromatogramList>", .{});
        try document.add("<chromatogram id=\"TIC\" defaultArrayLength=\"40\"><binaryDataArrayList>\n", .{});
        try document.addArray(f64, &wide, TIME, compression);
        try document.addArray(f32, &narrow, INTENSITY, compression);
        try document.add("</binaryDataArrayList></chromatogram>", .{});
        try document.add("<chromatogram id=\"counts\" defaultArrayLength=\"3\"><binaryDataArrayList>\n", .{});
        try document.addArray(i64, &counts, INTENSITY, compression);
        try document.addArray(f32, &masses, MZ, compression);
        try document.add("</binaryDataArrayList></chromatogram>" ++ TAIL, .{});
        try document.addIndex(0);
        try expectDerived(document.out.written());

        var report: archive.Report = .{};
        const restored = try files.pass(document.out.written(), .lossy, &report);
        defer allocator.free(restored);
        try std.testing.expectEqual(if (round % 2 == 0) @as(u64, 9) else 5, report.changed);
        try expectDerived(restored);
        const before = try withoutDerived(document.out.written());
        defer allocator.free(before);
        const after = try withoutDerived(restored);
        defer allocator.free(after);
        try std.testing.expectEqualStrings(before, after);

        const new_mz = try arrayValues(f64, restored, 0);
        defer allocator.free(new_mz);
        for (mz, new_mz) |expected, got| try std.testing.expect(@abs(expected - got) <= 0.000001 + 4 * std.math.floatEps(f64) * expected);
        const types = .{ f32, f32, f64, f64, f64, f32, i64, f32 };
        const arrays = .{ &narrow, &masses, &narrow_mz, &wide, &wide, &narrow, &counts, &masses };
        inline for (types, arrays, 1..) |T, expected, number| {
            const got = try arrayValues(T, restored, number);
            defer allocator.free(got);
            if (number == 1 or number == 4) {
                try expectIntensities(T, expected, got);
            } else try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(expected), std.mem.sliceAsBytes(got));
        }
    }
}

test "[edge] - [lossy mode]: an index that points into the space before a record is made exact" {
    var files: Files = .init();
    defer files.deinit();
    for ([_]usize{ 0, 3, 70 }) |early| {
        var document: Document = .{};
        defer document.deinit();
        const space: [80]u8 = @splat(' ');
        try document.add(HEAD ++ "<run><spectrumList count=\"1\">\n{s}", .{&space});
        try document.add("<spectrum id=\"one\" defaultArrayLength=\"3\"><binaryDataArrayList>", .{});
        try document.addArray(f64, &.{ 100.1, 200.2, 300.3 }, INTENSITY, ZLIB);
        try document.add("</binaryDataArrayList></spectrum></spectrumList><chromatogramList>\n{s}", .{&space});
        try document.add("<chromatogram id=\"TIC\"/>" ++ TAIL ++ "{s}", .{&space});
        try document.addIndex(early);
        var report: archive.Report = .{};
        const restored = try files.pass(document.out.written(), .lossy, &report);
        defer allocator.free(restored);
        if (early < 70) try expectDerived(restored) else {
            var at: usize = 0;
            var in_source: usize = 0;
            for (0..2) |_| {
                const offset = between(document.out.written(), &in_source, "<offset idRef=\"x\">", "<").?;
                try std.testing.expectEqualStrings(offset, between(restored, &at, "<offset idRef=\"x\">", "<").?);
            }
        }
    }
}

test "[property] - [lossy mode]: documents larger than its buffers come back" {
    var files: Files = .init();
    defer files.deinit();
    const values = try allocator.alloc(f64, 40_000);
    defer allocator.free(values);
    for (values, 0..) |*value, i| value.* = 1000 + @sin(@as(f64, @floatFromInt(i))) * 500;
    var sizes: [2]u64 = undefined;
    for (&sizes, [_][]const u8{ PLAIN, ZLIB }) |*size, compression| {
        var document: Document = .{};
        defer document.deinit();
        try document.add(HEAD ++ "<run><spectrumList count=\"30\">\n", .{});
        for (0..30) |k| {
            const count: usize = if (k % 10 == 3) values.len else 100 * k + 1;
            try document.add("<spectrum id=\"{d}\" defaultArrayLength=\"{d}\"><binaryDataArrayList>\n", .{ k, count });
            try document.addArray(f64, values[0..count], INTENSITY, compression);
            try document.addArray(f64, values[0..count], TIME, compression);
            try document.add("</binaryDataArrayList></spectrum>\n", .{});
        }
        try document.add("</spectrumList><chromatogramList>" ++ TAIL, .{});
        try document.addIndex(0);
        var report: archive.Report = .{};
        const restored = try files.pass(document.out.written(), .lossy, &report);
        defer allocator.free(restored);
        try expectDerived(restored);
        for (0..30) |k| {
            const count: usize = if (k % 10 == 3) values.len else 100 * k + 1;
            const rounded = try arrayValues(f64, restored, 2 * k);
            defer allocator.free(rounded);
            try expectIntensities(f64, values[0..count], rounded);
            const same = try arrayValues(f64, restored, 2 * k + 1);
            defer allocator.free(same);
            try std.testing.expectEqualSlices(f64, values[0..count], same);
        }
        size.* = (try files.inspect("archive")).archive;
    }
    try std.testing.expect(sizes[1] < sizes[0] + sizes[0] / 50);
}

test "[edge] - [lossy mode]: an offset of the index that leads nowhere stays" {
    var files: Files = .init();
    defer files.deinit();
    const document = HEAD ++ "<run/></mzML><indexList><index name=\"spectrum\"><offset idRef=\"x\">12</offset></index></indexList>" ++
        "<indexListOffset>9999</indexListOffset><fileChecksum>none</fileChecksum></indexedmzML>";
    var report: archive.Report = .{};
    const restored = try files.pass(document, .lossy, &report);
    defer allocator.free(restored);
    try std.testing.expectEqualStrings(document, restored);
}

const BEFORE_ARRAY = HEAD ++ "<referenceableParamGroupList><referenceableParamGroup id=\"g\"><cvParam accession=\"" ++ FLOAT32 ++
    "\"/><cvParam accession=\"" ++ PLAIN ++ "\"/></referenceableParamGroup></referenceableParamGroupList>" ++
    "<run><spectrumList><spectrum defaultArrayLength=\"2\">";

fn expectKept(files: *Files, spectrum: []const u8, changed: u64) !void {
    const document = try std.mem.concat(allocator, u8, &.{
        BEFORE_ARRAY,
        spectrum,
        "</spectrum></spectrumList></run></mzML></indexedmzML>",
    });
    defer allocator.free(document);
    var report: archive.Report = .{};
    const restored = try files.pass(document, .lossy, &report);
    defer allocator.free(restored);
    errdefer std.debug.print("{s}\n", .{spectrum});
    try std.testing.expectEqual(changed, report.changed);
    try std.testing.expectEqual(1 - changed, report.kept);
    try std.testing.expectEqual(changed == 0, std.mem.eql(u8, document, restored));
}

test "[edge] - [lossy mode]: an array it cannot replace exactly stays as it is" {
    var files: Files = .init();
    defer files.deinit();
    const values = "zczMPZqZGUA=";
    const deflated = "eJw7e+aM7ayZkg4AFqIELw==";
    const terms = "<cvParam accession=\"" ++ FLOAT32 ++ "\"/><cvParam accession=\"" ++ INTENSITY ++ "\"/>";
    const plain = terms ++ "<cvParam accession=\"" ++ PLAIN ++ "\"/>";
    const zlib = terms ++ "<cvParam accession=\"" ++ ZLIB ++ "\"/>";
    const open = "<binaryDataArray encodedLength=\"12\">";
    const close = "</binaryDataArray>";
    try expectKept(&files, open ++ plain ++ "<binary>" ++ values ++ "</binary>" ++ close, 1);
    const by_group = "<referenceableParamGroupRef ref=\"g\"/><cvParam accession=\"" ++ INTENSITY ++ "\"/>";
    try expectKept(&files, open ++ by_group ++ "<binary>" ++ values ++ "</binary>" ++ close, 1);
    try expectKept(&files, "<binaryDataArray encodedLength = '24'>" ++ zlib ++ "<binary>" ++ deflated ++ "</binary>" ++ close, 1);
    for ([_][]const u8{
        open ++ plain ++ "<binary>zczMPZqZ\nGUA=</binary>" ++ close,
        open ++ plain ++ "<binary>zczM<!-- a comment -->PZqZGUA=</binary>" ++ close,
        open ++ plain ++ "<binary><![CDATA[" ++ values ++ "]]></binary>" ++ close,
        open ++ plain ++ "<binary >" ++ values ++ "</binary>" ++ close,
        open ++ plain ++ "<binary></binary>" ++ close,
        open ++ plain ++ "<binary>zczMPQ==</binary>" ++ close,
        open ++ plain ++ "<binary>no Base64</binary>" ++ close,
        open ++ terms ++ "<binary>" ++ values ++ "</binary>" ++ close,
        open ++ plain ++ "<cvParam accession=\"" ++ MZ ++ "\"/><binary>" ++ values ++ "</binary>" ++ close,
        open ++ terms ++ "<cvParam accession=\"MS:1002312\"/><binary>" ++ values ++ "</binary>" ++ close,
        "<binaryDataArray encodedLength=\" 24\">" ++ zlib ++ "<binary>" ++ deflated ++ "</binary>" ++ close,
        "<binaryDataArray encodedLength=\"&#50;4\">" ++ zlib ++ "<binary>" ++ deflated ++ "</binary>" ++ close,
        "<binaryDataArray encodedLength=\"24\">" ++ zlib ++ "<binary>eJw7e+aM7ayZ<!-- a comment -->kg4AFqIELw==</binary>" ++ close,
        "<binaryDataArray encodedLength=\"24\"><!-- <binary> -->" ++ zlib ++ "<binary>" ++ deflated ++ "</binary>" ++ close,
        "<binaryDataArray>" ++ zlib ++ "<binary>" ++ deflated ++ "</binary>" ++ close,
        "<binaryDataArray arrayLength=\"3\" encodedLength=\"24\">" ++ zlib ++ "<binary>" ++ deflated ++ "</binary>" ++ close,
    }) |spectrum| try expectKept(&files, spectrum, 0);

    const longest: [64 << 10]u8 = @splat(' ');
    for ([_]u64{ 1, 0 }) |changed| {
        const spaces = longest[2 + zlib.len + "<binary>".len ..];
        const spectrum = try std.mem.concat(allocator, u8, &.{
            "<binaryDataArray encodedLength=\"24\">",
            zlib,
            spaces,
            if (changed == 1) "" else " ",
            "<binary>" ++ deflated ++ "</binary></binaryDataArray>",
        });
        defer allocator.free(spectrum);
        try expectKept(&files, spectrum, changed);
    }
}

test "[regression] - [lossy mode]: an array is stored wherever its tag lies in the buffer" {
    var files: Files = .init();
    defer files.deinit();
    const array = "<binaryDataArray encodedLength=\"24\"><cvParam accession=\"" ++ FLOAT32 ++ "\"/><cvParam accession=\"" ++ INTENSITY ++
        "\"/><cvParam accession=\"" ++ ZLIB ++ "\"/><binary>eJw7e+aM7ayZkg4AFqIELw==</binary></binaryDataArray>";
    const buffer: [64 << 10]u8 = @splat(' ');
    for (0..array.len) |inside| {
        const spectrum = try std.mem.concat(allocator, u8, &.{ buffer[BEFORE_ARRAY.len + inside ..], array });
        defer allocator.free(spectrum);
        try expectKept(&files, spectrum, 1);
    }
}

test "[failure] - [lossy mode]: refuses what is no mzML, or cannot be marked" {
    var files: Files = .init();
    defer files.deinit();
    const empty = "<mzML xmlns=\"http://psi.hupo.org/ms/mzml\"/>";
    const utf16 = comptime blk: {
        var bytes: [2 + 2 * empty.len]u8 = undefined;
        bytes[0..2].* = .{ 0xff, 0xfe };
        for (empty, 1..) |byte, i| bytes[2 * i ..][0..2].* = .{ byte, 0 };
        break :blk bytes;
    };
    const Case = struct { document: []const u8, err: anyerror };
    for ([_]Case{
        .{ .document = "<notes><mzML xmlns=\"http://psi.hupo.org/ms/mzml\"/></notes>", .err = error.NotMzml },
        .{ .document = "<mzML xmlns=\"http://psi.hupo.org/schema_revision/mzML_0.99.1\"/>", .err = error.NotMzml },
        .{ .document = "<mzML xmlns=\"http://psi.hupo.org/ms/mzml\"><!-- \x02 --></mzML>", .err = error.InvalidXml },
        .{ .document = &utf16, .err = error.UnsupportedEncoding },
    }) |case| {
        try files.write("document", case.document);
        var report: archive.Report = .{};
        try std.testing.expectError(case.err, files.encode("document", "archive", .lossy, &report));
        allocator.free(try files.pass(case.document, .exact, &report));
    }
}
