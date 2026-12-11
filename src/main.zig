//! The `mzarc` command: its arguments, what it prints, and its exit status.
//!
//! Every argument has to be one the command reads, given once, so that a misspelled, repeated, or
//! misplaced one never changes the output silently. A command that fails leaves an existing output
//! file as it was, and an output that names the input is refused.

const std = @import("std");
const source_document = @import("source_document");

fn printStdout(io: std.Io, comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(io, &buf);
    writer.interface.print(fmt, args) catch return;
    writer.interface.flush() catch return;
}

const usage =
    "Usage:\n" ++
    "  mzarc encode <input.mzML> -o <output.mzarc> [--lossy]\n" ++
    "  mzarc decode <input.mzarc> -o <output.mzML>\n" ++
    "  mzarc inspect <input.mzarc> [--json]\n";

fn printUsage() void {
    std.debug.print(usage, .{});
}

const Option = enum { output, lossy, json };

fn optionNamed(arg: []const u8) ?Option {
    const names = [_]struct { []const u8, Option }{
        .{ "-o", .output }, .{ "--output", .output }, .{ "--lossy", .lossy }, .{ "--json", .json },
    };
    for (names) |entry| if (std.mem.eql(u8, arg, entry[0])) return entry[1];
    return null;
}

const Options = struct {
    output: ?[]const u8 = null,
    lossy: bool = false,
    json: bool = false,
};

fn refuse(comptime fmt: []const u8, args: anytype) error{InvalidArguments} {
    std.debug.print("error: " ++ fmt ++ "\n", args);
    return error.InvalidArguments;
}

fn parseOptions(rest: []const [:0]const u8, accepted: []const Option) !Options {
    var options: Options = .{};
    var seen = std.EnumSet(Option).initEmpty();
    var index: usize = 0;
    while (index < rest.len) : (index += 1) {
        const arg = rest[index];
        const option = optionNamed(arg) orelse return refuse("unexpected argument {s}", .{arg});
        if (std.mem.indexOfScalar(Option, accepted, option) == null) return refuse("{s} does not apply to this command", .{arg});
        if (seen.contains(option)) return refuse("{s} is given more than once", .{arg});
        seen.insert(option);
        switch (option) {
            .output => {
                index += 1;
                if (index == rest.len) return refuse("{s} needs a value", .{arg});
                options.output = rest[index];
            },
            .lossy => options.lossy = true,
            .json => options.json = true,
        }
    }
    return options;
}

fn inputPath(args: []const [:0]const u8) ![]const u8 {
    if (args.len < 3) return error.InvalidArguments;
    if (optionNamed(args[2]) != null) return refuse("the input path comes before {s}", .{args[2]});
    return args[2];
}

fn requireOutput(options: Options) ![]const u8 {
    return options.output orelse refuse("an output path is required (-o <path>)", .{});
}

fn requireDistinctOutput(io: std.Io, input_path: []const u8, output_path: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    var input_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var output_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const input_len = try cwd.realPathFile(io, input_path, &input_buffer);
    const output_len = cwd.realPathFile(io, output_path, &output_buffer) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (std.mem.eql(u8, input_buffer[0..input_len], output_buffer[0..output_len])) {
        std.debug.print("error: output {s} is the input file\n", .{output_path});
        return error.OutputIsInput;
    }
}

fn commandEncode(io: std.Io, allocator: std.mem.Allocator, args: []const [:0]const u8) !void {
    const input_path = try inputPath(args);
    const options = try parseOptions(args[3..], &.{ .output, .lossy });
    const output_path = try requireOutput(options);
    try requireDistinctOutput(io, input_path, output_path);
    const summary = if (options.lossy)
        try source_document.encodeLossy(io, allocator, input_path, output_path)
    else
        try source_document.encodeExact(io, allocator, input_path, output_path);
    printStdout(io, "encoded: {s} -> {s}\nmode: {s}\nsource bytes: {d}\narchive bytes: {d}\n", .{
        input_path, output_path, @tagName(summary.mode), summary.source_bytes, summary.archive_bytes,
    });
    if (summary.mode == .lossy) {
        printStdout(io, "arrays coded: {d}\narrays kept exact: {d}\nindex entries corrected: {d}\n", .{
            summary.arrays_coded, summary.arrays_kept, summary.offsets_corrected,
        });
    }
}

fn commandDecode(io: std.Io, allocator: std.mem.Allocator, args: []const [:0]const u8) !void {
    const input_path = try inputPath(args);
    const output_path = try requireOutput(try parseOptions(args[3..], &.{.output}));
    try requireDistinctOutput(io, input_path, output_path);
    const summary = try source_document.decode(io, allocator, input_path, output_path);
    printStdout(io, "decoded: {s} -> {s}\nmode: {s}\noutput bytes: {d}\n", .{ input_path, output_path, @tagName(summary.mode), summary.output_bytes });
}

fn commandInspect(io: std.Io, allocator: std.mem.Allocator, args: []const [:0]const u8) !void {
    const input_path = try inputPath(args);
    const options = try parseOptions(args[3..], &.{.json});
    const info = try source_document.inspect(io, allocator, input_path);
    if (options.json) {
        printStdout(io, "{{\"file\":{f},\"mode\":\"{s}\",\"codec\":{d},\"stream_bytes\":{d},\"archive_bytes\":{d},\"document_bytes\":{d}}}\n", .{
            std.json.fmt(input_path, .{}), @tagName(info.header.mode), info.header.codec, info.header.stream_len, info.archive_bytes, info.output_bytes,
        });
    } else {
        printStdout(io, "file: {s}\nmode: {s}\ncodec: {d}\nstream bytes: {d}\narchive bytes: {d}\ndocument bytes: {d}\n", .{
            input_path, @tagName(info.header.mode), info.header.codec, info.header.stream_len, info.archive_bytes, info.output_bytes,
        });
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    if (args.len < 2) {
        printUsage();
        return;
    }

    if (args.len == 2 and (std.mem.eql(u8, args[1], "-h") or std.mem.eql(u8, args[1], "--help"))) {
        printStdout(io, usage, .{});
        return;
    }

    const Command = enum { encode, decode, inspect };
    const command = std.meta.stringToEnum(Command, args[1]) orelse {
        printUsage();
        return error.InvalidArguments;
    };
    switch (command) {
        .encode => try commandEncode(io, init.gpa, args),
        .decode => try commandDecode(io, init.gpa, args),
        .inspect => try commandInspect(io, init.gpa, args),
    }
}
