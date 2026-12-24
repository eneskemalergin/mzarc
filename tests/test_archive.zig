//! Tests the `.mzarc` file: its header, exact round trips, what is refused, and that a command that
//! fails leaves the files that were there.

const std = @import("std");
const archive = @import("archive");
const Files = @import("files.zig").Files;

const allocator = std.testing.allocator;
const io = std.testing.io;

fn readData(name: []const u8) ![]u8 {
    var buffer: [64]u8 = undefined;
    return std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.bufPrint(&buffer, "tests/data/{s}", .{name}), allocator, .unlimited);
}

test "[property] - [exact archive]: gives every file back" {
    var files: Files = .init();
    defer files.deinit();
    for ([_][]const u8{ "small.mzML", "edge.mzML" }) |name| {
        const document = try readData(name);
        defer allocator.free(document);
        var report: archive.Report = .{};
        const restored = try files.pass(document, .exact, &report);
        defer allocator.free(restored);
        try std.testing.expectEqualStrings(document, restored);
    }
    for ([_][]const u8{ "", "no mzML at all", "\x00\x01\x02\xff" }) |document| {
        var report: archive.Report = .{};
        const restored = try files.pass(document, .exact, &report);
        defer allocator.free(restored);
        try std.testing.expectEqualStrings(document, restored);
    }
    try std.testing.expectEqual(3, try files.count());
}

test "[regression] - [exact archive]: one that version 0.5.0 wrote can be read" {
    var files: Files = .init();
    defer files.deinit();
    const written = try readData("small-0.5.0.mzarc");
    defer allocator.free(written);
    try files.write("archive", written);
    _ = try files.decode("archive", "restored");
    const restored = try files.read("restored");
    defer allocator.free(restored);
    const document = try readData("small.mzML");
    defer allocator.free(document);
    try std.testing.expectEqualStrings(document, restored);
}

test "[unit] - [header]: holds the fields of the format" {
    var files: Files = .init();
    defer files.deinit();
    const document = "<mzML xmlns=\"http://psi.hupo.org/ms/mzml\"></mzML>";
    const Case = struct { mode: archive.Mode, flags: u32, profile: u16 };
    for ([_]Case{ .{ .mode = .exact, .flags = 17, .profile = 0 }, .{ .mode = .lossy, .flags = 16, .profile = 2 } }) |case| {
        var report: archive.Report = .{};
        allocator.free(try files.pass(document, case.mode, &report));
        const bytes = try files.read("archive");
        defer allocator.free(bytes);
        try std.testing.expectEqualStrings("MZAR\x01\x00\x00\x00", bytes[0..8]);
        try std.testing.expectEqual(case.flags, std.mem.readInt(u32, bytes[8..12], .little));
        try std.testing.expectEqual(2, std.mem.readInt(u16, bytes[12..14], .little));
        try std.testing.expectEqual(case.profile, std.mem.readInt(u16, bytes[14..16], .little));
        try std.testing.expectEqual(std.hash.crc.Crc32.hash(bytes[32..]), std.mem.readInt(u32, bytes[16..20], .little));
        try std.testing.expectEqual(0, std.mem.readInt(u32, bytes[20..24], .little));
        try std.testing.expectEqual(document.len, std.mem.readInt(u64, bytes[24..32], .little));
    }
}

test "[failure] - [header]: tells another file, an earlier archive, and a damaged one apart" {
    var files: Files = .init();
    defer files.deinit();
    var report: archive.Report = .{};
    allocator.free(try files.pass("a document", .exact, &report));
    const good = try files.read("archive");
    defer allocator.free(good);
    const Case = struct { at: usize, bytes: []const u8, err: anyerror };
    for ([_]Case{
        .{ .at = 0, .bytes = "X", .err = error.NotAnArchive },
        .{ .at = 4, .bytes = &.{2}, .err = error.UnsupportedVersion },
        .{ .at = 6, .bytes = &.{1}, .err = error.UnsupportedVersion },
        .{ .at = 8, .bytes = &.{ 7, 0, 0, 0, 0, 0 }, .err = error.ArchiveFromEarlierVersion },
        .{ .at = 12, .bytes = &.{1}, .err = error.ArchiveFromEarlierVersion },
        .{ .at = 8, .bytes = &.{ 16, 0, 0, 0, 1, 0, 1, 0 }, .err = error.ArchiveFromEarlierVersion },
        .{ .at = 8, .bytes = &.{19}, .err = error.DamagedArchive },
        .{ .at = 8, .bytes = &.{16}, .err = error.DamagedArchive },
        .{ .at = 12, .bytes = &.{3}, .err = error.DamagedArchive },
        .{ .at = 14, .bytes = &.{2}, .err = error.DamagedArchive },
        .{ .at = 16, .bytes = &.{good[16] ^ 1}, .err = error.DamagedArchive },
        .{ .at = 20, .bytes = &.{1}, .err = error.DamagedArchive },
        .{ .at = 24, .bytes = &.{good[24] + 1}, .err = error.DamagedArchive },
        .{ .at = 24, .bytes = &.{good[24] - 1}, .err = error.DamagedArchive },
    }) |case| {
        const bad = try allocator.dupe(u8, good);
        defer allocator.free(bad);
        @memcpy(bad[case.at..][0..case.bytes.len], case.bytes);
        try files.write("bad", bad);
        try std.testing.expectError(case.err, files.inspect("bad"));
        try std.testing.expectError(case.err, files.decode("bad", "restored"));
    }
    try files.write("bad", good[0..31]);
    try std.testing.expectError(error.NotAnArchive, files.inspect("bad"));
}

test "[failure] - [damage]: is refused wherever it is, and the files that were there stay" {
    var files: Files = .init();
    defer files.deinit();
    const document = try readData("small.mzML");
    defer allocator.free(document);
    for ([_]archive.Mode{ .exact, .lossy }) |mode| {
        var report: archive.Report = .{};
        allocator.free(try files.pass(document, mode, &report));
        const good = try files.read("archive");
        defer allocator.free(good);
        const bad = try std.mem.concat(allocator, u8, &.{ good, &.{0} });
        defer allocator.free(bad);
        try files.write("restored", "kept");
        for (0..2 * good.len + 1) |k| {
            const len = if (k < good.len) k else if (k < 2 * good.len) good.len else bad.len;
            const at = if (k >= good.len and k < 2 * good.len) k - good.len else null;
            if (at) |i| bad[i] ^= 0x41;
            defer if (at) |i| {
                bad[i] ^= 0x41;
            };
            try files.write("bad", bad[0..len]);
            const refused = if (files.inspect("bad")) |_| false else |_| true;
            if (!refused) std.debug.print("accepted: {t}, {d} bytes, changed at {?d}\n", .{ mode, len, at });
            try std.testing.expect(refused);
            if (k % 16 == 0) try std.testing.expect(std.meta.isError(files.decode("bad", "restored")));
        }
        const kept = try files.read("restored");
        defer allocator.free(kept);
        try std.testing.expectEqualStrings("kept", kept);
    }
    try std.testing.expectEqual(4, try files.count());
}

test "[failure] - [output]: a file that cannot be encoded leaves the one that was there" {
    var files: Files = .init();
    defer files.deinit();
    try files.write("document", "<mzML xmlns=\"http://psi.hupo.org/ms/mzml\"><run></mzML>");
    try files.write("archive", "kept");
    var report: archive.Report = .{};
    try std.testing.expect(std.meta.isError(files.encode("document", "archive", .lossy, &report)));
    try std.testing.expect(report.failure != null);
    try std.testing.expectError(error.FileNotFound, files.encode("missing", "archive", .exact, &report));
    try std.testing.expect(!report.in_output);
    try std.testing.expectError(error.FileNotFound, files.encode("document", "missing/archive", .exact, &report));
    try std.testing.expect(report.in_output);
    const kept = try files.read("archive");
    defer allocator.free(kept);
    try std.testing.expectEqualStrings("kept", kept);
    try std.testing.expectEqual(2, try files.count());
}

test "[edge] - [output]: a symbolic link is replaced, not followed" {
    var files: Files = .init();
    defer files.deinit();
    try files.write("document", "a document");
    try files.write("target", "kept");
    try files.dir.dir.symLink(io, "target", "archive", .{});
    var report: archive.Report = .{};
    _ = try files.encode("document", "archive", .exact, &report);
    const target = try files.read("target");
    defer allocator.free(target);
    try std.testing.expectEqualStrings("kept", target);
    try std.testing.expectEqual(.file, (try files.dir.dir.statFile(io, "archive", .{ .follow_symlinks = false })).kind);
}
