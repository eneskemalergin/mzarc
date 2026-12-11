//! Tests how a finished output file takes its place: over nothing, a file, a symbolic link, or a
//! directory, on filesystems with and without rename flags, and when the rename fails.

const std = @import("std");
const codec = @import("codec");

fn refuseRenamePreserve(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: std.Io.Dir, _: []const u8) std.Io.Dir.RenamePreserveError!void {
    return error.Unexpected;
}

/// `std.testing.io` on a filesystem such as sshfs or NFS, whose rename takes no flags.
fn ioWithoutRenameFlags(vtable: *std.Io.VTable) std.Io {
    vtable.* = std.testing.io.vtable.*;
    vtable.dirRenamePreserve = refuseRenamePreserve;
    return .{ .userdata = std.testing.io.userdata, .vtable = vtable };
}

test "[regression] - [output files]: publishing leaves only the new file, with or without rename flags" {
    var vtable: std.Io.VTable = undefined;
    for ([_]std.Io{ std.testing.io, ioWithoutRenameFlags(&vtable) }) |io| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();

        for ([_][]const u8{ "first", "second" }) |content| {
            var atomic = try tmp.dir.createFileAtomic(io, "out", .{ .replace = true });
            defer atomic.deinit(io);
            try atomic.file.writePositionalAll(io, content, 0);
            try codec.publish(io, &atomic);

            const got = try tmp.dir.readFileAlloc(io, "out", std.testing.allocator, .unlimited);
            defer std.testing.allocator.free(got);
            try std.testing.expectEqualStrings(content, got);
        }
        var it = tmp.dir.iterate();
        var names: usize = 0;
        while (try it.next(io)) |_| names += 1;
        try std.testing.expectEqual(@as(usize, 1), names);
    }
}

/// `std.testing.io` whose second rename fails: the one that places the new file.
const FailingPlacement = struct {
    var renames: usize = 0;

    fn rename(userdata: ?*anyopaque, old_dir: std.Io.Dir, old_path: []const u8, new_dir: std.Io.Dir, new_path: []const u8) std.Io.Dir.RenameError!void {
        renames += 1;
        if (renames == 2) return error.NoSpaceLeft;
        return std.testing.io.vtable.dirRename(userdata, old_dir, old_path, new_dir, new_path);
    }

    fn io(vtable: *std.Io.VTable) std.Io {
        renames = 0;
        vtable.* = std.testing.io.vtable.*;
        vtable.dirRename = rename;
        return .{ .userdata = std.testing.io.userdata, .vtable = vtable };
    }
};

test "[failure] - [output files]: a new file that cannot be placed leaves the old one" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var vtable: std.Io.VTable = undefined;
    const io = FailingPlacement.io(&vtable);
    try tmp.dir.writeFile(io, .{ .sub_path = "out", .data = "old" });

    var atomic = try tmp.dir.createFileAtomic(io, "out", .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writePositionalAll(io, "new", 0);
    try std.testing.expectError(error.NoSpaceLeft, codec.publish(io, &atomic));

    const kept = try tmp.dir.readFileAlloc(io, "out", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("old", kept);
}

test "[edge] - [output files]: publishing replaces a symbolic link and keeps its target" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "target", .data = "old" });
    try tmp.dir.symLink(io, "target", "out", .{});

    var atomic = try tmp.dir.createFileAtomic(io, "out", .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writePositionalAll(io, "new", 0);
    try codec.publish(io, &atomic);

    try std.testing.expectEqual(.file, (try tmp.dir.statFile(io, "out", .{ .follow_symlinks = false })).kind);
    const target = try tmp.dir.readFileAlloc(io, "target", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(target);
    try std.testing.expectEqualStrings("old", target);
}

test "[failure] - [output files]: publishing refuses a directory at the destination and keeps it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDir(io, "out", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "out/inner", .data = "kept" });
    var atomic = try tmp.dir.createFileAtomic(io, "out", .{ .replace = true });
    defer atomic.deinit(io);
    try std.testing.expect(std.meta.isError(codec.publish(io, &atomic)));
    const kept = try tmp.dir.readFileAlloc(io, "out/inner", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("kept", kept);
}
