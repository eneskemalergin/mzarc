//! Runs the archive functions on files in a directory of their own, for the suites beside it.

const std = @import("std");
const archive = @import("archive");

const allocator = std.testing.allocator;
const io = std.testing.io;

pub const Files = struct {
    dir: std.testing.TmpDir,
    paths: [3][64]u8 = undefined,

    pub fn init() Files {
        return .{ .dir = std.testing.tmpDir(.{ .iterate = true }) };
    }

    pub fn deinit(self: *Files) void {
        self.dir.cleanup();
    }

    fn path(self: *Files, slot: usize, name: []const u8) []const u8 {
        return std.fmt.bufPrint(&self.paths[slot], ".zig-cache/tmp/{s}/{s}", .{ &self.dir.sub_path, name }) catch unreachable;
    }

    pub fn write(self: *Files, name: []const u8, bytes: []const u8) !void {
        try self.dir.dir.writeFile(io, .{ .sub_path = name, .data = bytes });
    }

    pub fn read(self: *Files, name: []const u8) ![]u8 {
        return self.dir.dir.readFileAlloc(io, name, allocator, .unlimited);
    }

    pub fn encode(self: *Files, from: []const u8, to: []const u8, mode: archive.Mode, report: *archive.Report) !archive.Sizes {
        return archive.encode(allocator, io, self.path(0, from), self.path(1, to), mode, report);
    }

    pub fn decode(self: *Files, from: []const u8, to: []const u8) !archive.Sizes {
        var report: archive.Report = .{};
        return archive.decode(allocator, io, self.path(0, from), self.path(1, to), &report);
    }

    pub fn inspect(self: *Files, name: []const u8) !archive.Sizes {
        return archive.inspect(allocator, io, self.path(0, name));
    }

    pub fn pass(self: *Files, document: []const u8, mode: archive.Mode, report: *archive.Report) ![]u8 {
        try self.write("document", document);
        const encoded = try self.encode("document", "archive", mode, report);
        const decoded = try self.decode("archive", "restored");
        try std.testing.expectEqual(document.len, encoded.document);
        try std.testing.expectEqual(encoded.archive, decoded.archive);
        try std.testing.expectEqual(decoded, try self.inspect("archive"));
        const restored = try self.read("restored");
        errdefer allocator.free(restored);
        try std.testing.expectEqual(restored.len, decoded.document);
        return restored;
    }

    pub fn count(self: *Files) !usize {
        var entries = self.dir.dir.iterate();
        var found: usize = 0;
        while (try entries.next(io)) |_| found += 1;
        return found;
    }
};
