//! The `mzarc` command: its arguments, what it prints, and its exit status.
//!
//! An argument that the command does not know, or gets twice, is refused, so that a slip never
//! changes the output silently. So is an output that is the input. A command that is interrupted
//! deletes what it has written, unless its caller had it ignore the signal.

const std = @import("std");
const archive = @import("archive");
const package = @import("package");

const USAGE =
    \\Usage:
    \\  mzarc encode <input.mzML> -o <output.mzarc> [--lossy]
    \\  mzarc decode <input.mzarc> -o <output.mzML>
    \\  mzarc inspect <input.mzarc> [--json]
    \\  mzarc --version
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
    for (args) |arg| if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
        try out.writeAll(USAGE);
        try out.flush();
        return 0;
    };
    if (args.len == 2 and std.mem.eql(u8, args[1], "--version")) {
        try out.print("mzarc {s}\n", .{package.version});
        try out.flush();
        return 0;
    }
    const command = if (args.len < 2) null else std.meta.stringToEnum(Command, args[1]);
    if (command == null) {
        if (args.len > 1) std.debug.print("error: unknown command {s}\n", .{args[1]});
        std.debug.print(USAGE, .{});
        return 1;
    }
    var options: Options = .{};
    if (!parse(command.?, args[2..], &options)) return 1;
    handleSignals();
    var report: archive.Report = .{};
    run(init.gpa, init.io, command.?, options, &report, out) catch |err| {
        const path = if (report.in_output) options.output.? else options.input.?;
        if (report.failure) |failure| std.debug.print("{s}: {f}\n", .{ path, failure });
        if (explain(err, report.in_output)) |words|
            std.debug.print("error: {s}: {s} ({t})\n", .{ path, words, err })
        else
            std.debug.print("error: {s}: {t}\n", .{ path, err });
        return 1;
    };
    return 0;
}

fn handleSignals() void {
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = endBySignal },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESETHAND,
    };
    for ([_]std.posix.SIG{ .HUP, .INT, .TERM, .XFSZ }) |signal| {
        var before: std.posix.Sigaction = undefined;
        std.posix.sigaction(signal, &action, &before);
        if (before.handler.handler == std.posix.SIG.IGN) std.posix.sigaction(signal, &before, null);
    }
}

fn endBySignal(signal: std.posix.SIG) callconv(.c) void {
    archive.deleteUnfinished();
    std.posix.raise(signal) catch {};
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

fn explain(err: anyerror, in_output: bool) ?[]const u8 {
    return switch (err) {
        error.FileNotFound, error.NotDir => if (in_output) "its folder does not exist" else "no such file",
        error.AccessDenied, error.PermissionDenied => "permission denied",
        error.IsDir => "it is a folder",
        error.NoSpaceLeft => "no space left",
        error.OutOfMemory => "not enough memory",
        error.OutputIsInput => "the output is the input",
        error.NotAnArchive => "not an archive of mzarc",
        error.ArchiveFromEarlierVersion => "made by an earlier version of mzarc, which is needed to decode it",
        error.UnsupportedVersion => "made by a newer version of mzarc",
        error.DamagedArchive => "the archive is damaged or cut off",
        error.NotMzml, error.InvalidXml => "not a well-formed mzML file, which --lossy needs",
        else => null,
    };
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
    if (options.output) |output| if (isSameFile(io, input, output)) return report.ofOutput(error.OutputIsInput);
    const sizes = switch (command) {
        .encode => try archive.encode(allocator, io, input, options.output.?, if (options.lossy) .lossy else .exact, report),
        .decode => try archive.decode(allocator, io, input, options.output.?, report),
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
