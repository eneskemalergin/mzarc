//! The `mzarc` command: its arguments, what it prints, and its exit status.
//!
//! An argument that the command does not know, or gets twice, is refused, so that a slip never
//! changes the output silently. So is an output that is the input.

const std = @import("std");
const archive = @import("archive");

const USAGE =
    \\Usage:
    \\  mzarc encode <input.mzML> -o <output.mzarc> [--lossy]
    \\  mzarc decode <input.mzarc> -o <output.mzML>
    \\  mzarc inspect <input.mzarc> [--json]
    \\
;

const Command = enum { encode, decode, inspect };

const Options = struct {
    input: ?[]const u8 = null,
    output: ?[]const u8 = null,
    lossy: bool = false,
    json: bool = false,
};

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stdout.interface;
    if (args.len == 2 and (std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h"))) {
        try out.writeAll(USAGE);
        try out.flush();
        return 0;
    }
    const command = if (args.len < 2) null else std.meta.stringToEnum(Command, args[1]);
    if (command == null) {
        std.debug.print(USAGE, .{});
        return 1;
    }
    var options: Options = .{};
    if (!parse(command.?, args[2..], &options)) return 1;
    var report: archive.Report = .{};
    run(init.gpa, init.io, command.?, options, &report, out) catch |err| {
        if (report.failure) |failure| std.debug.print("{s}: {f}\n", .{ options.input.?, failure });
        std.debug.print("error: {s}: {t}\n", .{ options.input.?, err });
        return 1;
    };
    return 0;
}

fn parse(command: Command, args: []const [:0]const u8, options: *Options) bool {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (command != .inspect and (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output"))) {
            if (options.output != null) return refuse("{s} is given more than once", .{arg});
            i += 1;
            if (i == args.len) return refuse("{s} needs a path", .{arg});
            options.output = args[i];
        } else if (command == .encode and std.mem.eql(u8, arg, "--lossy")) {
            options.lossy = true;
        } else if (command == .inspect and std.mem.eql(u8, arg, "--json")) {
            options.json = true;
        } else if (options.input != null or std.mem.startsWith(u8, arg, "-")) {
            return refuse("unexpected argument {s}", .{arg});
        } else options.input = arg;
    }
    if (options.input == null) return refuse("{t} needs an input", .{command});
    if (options.output == null and command != .inspect) return refuse("{t} needs an output: -o <path>", .{command});
    return true;
}

fn refuse(comptime format: []const u8, args: anytype) bool {
    std.debug.print("error: " ++ format ++ "\n", args);
    return false;
}

fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    command: Command,
    options: Options,
    report: *archive.Report,
    out: *std.Io.Writer,
) !void {
    const input = options.input.?;
    if (options.output) |output| if (isSameFile(io, input, output)) return error.OutputIsInput;
    const sizes = switch (command) {
        .encode => try archive.encode(allocator, io, input, options.output.?, if (options.lossy) .lossy else .exact, report),
        .decode => try archive.decode(allocator, io, input, options.output.?),
        .inspect => try archive.inspect(allocator, io, input),
    };
    if (options.json) {
        const found = .{ .file = input, .mode = sizes.mode, .archive_bytes = sizes.archive, .document_bytes = sizes.document };
        try out.print("{f}\n", .{std.json.fmt(found, .{})});
    } else {
        try out.print("mode: {t}\narchive bytes: {d}\ndocument bytes: {d}\n", .{ sizes.mode, sizes.archive, sizes.document });
        if (options.lossy) try out.print("arrays stored as values: {d}\narrays kept as they were: {d}\n", .{ report.changed, report.kept });
    }
    try out.flush();
}

fn isSameFile(io: std.Io, input: []const u8, output: []const u8) bool {
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const cwd = std.Io.Dir.cwd();
    const input_len = cwd.realPathFile(io, input, &buffers[0]) catch return false;
    const output_len = cwd.realPathFile(io, output, &buffers[1]) catch return false;
    return std.mem.eql(u8, buffers[0][0..input_len], buffers[1][0..output_len]);
}
