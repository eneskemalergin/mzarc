//! What every `.mzarc` file shares: the fixed fields of its header, and how a finished output file
//! takes its place.
//!
//! `publish` never leaves a partial file at the destination. Renaming over an existing file makes
//! btrfs and ext4 write the new file out before the rename returns, which can cost as much as
//! making it, so an existing file is renamed aside first and removed once the new one is in place.
//! When that fails, the old file is moved back. The new file goes in with a plain rename, because
//! sshfs, NFS, and others have no rename that fails on an existing file. A symbolic link is
//! replaced, not followed, and `replace` refuses everything else that is not a file.

const std = @import("std");

pub const magic = "MZAR".*;
pub const header_len = 32;
pub const version_major: u16 = 1;
pub const version_minor: u16 = 0;
pub const flag_lossless: u32 = 1 << 0;

pub fn publish(io: std.Io, atomic: *std.Io.File.Atomic) !void {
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
