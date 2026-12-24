//! Builds the `mzarc` command and its checks. A release is for the baseline CPU of its architecture
//! and stripped; Debug is for this machine. On x86-64 the rANS loops are built once more for AVX2, as
//! an object that the program calls on CPUs that have it. zipir gets the options that zmz gives its
//! own, so that both are one module. The package leaves out `validation/` and its step.

const std = @import("std");

pub fn build(b: *std.Build) void {
    switch (b.release_mode) {
        .safe, .small => std.process.fatal("mzarc supports only Debug and ReleaseFast; use --release=fast", .{}),
        else => {},
    }
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseFast });
    const release = optimize == .ReleaseFast;
    var query = b.graph.host.query;
    if (release) query.cpu_model = .baseline;
    const target = b.resolveTargetQuery(query);

    const zmz = b.dependency("zmz", .{ .target = target, .optimize = optimize }).module("zmz");
    const zipir = b.dependency("zipir", .{
        .target = target,
        .optimize = optimize,
        .@"kernel-backend" = @as([]const u8, "dispatch"),
    }).module("zipir");
    const archive = b.createModule(.{
        .root_source_file = b.path("src/archive.zig"),
        .target = target,
        .optimize = optimize,
        .single_threaded = true,
        .imports = &.{ .{ .name = "zmz", .module = zmz }, .{ .name = "zipir", .module = zipir } },
    });
    if (target.result.cpu.arch == .x86_64) archive.addObject(ransLoops(b, target, optimize));

    // --- The command ---

    const package = b.addOptions();
    package.addOption([]const u8, "version", @import("build.zig.zon").version);
    const mzarc = b.addExecutable(.{
        .name = "mzarc",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .single_threaded = true,
            .strip = release,
            .omit_frame_pointer = false,
            .imports = &.{ .{ .name = "archive", .module = archive }, .{ .name = "package", .module = package.createModule() } },
        }),
    });
    b.installArtifact(mzarc);

    // --- The checker of the benchmark ---

    const compare_module = b.createModule(.{
        .root_source_file = b.path("validation/compare.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zmz", .module = zmz }},
    });
    const compare = b.addInstallArtifact(b.addExecutable(.{ .name = "compare", .root_module = compare_module }), .{
        .dest_dir = .{ .override = .{ .custom = "validation" } },
    });
    const compare_step = b.step("compare", "Build and test the comparison of two mzML files, zig-out/validation/compare");
    compare_step.dependOn(&compare.step);
    compare_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = compare_module })).step);

    // --- Tests ---

    const test_step = b.step("test", "Run the tests");
    const suites = [_]std.Build.Module.CreateOptions{
        .{
            .root_source_file = b.path("tests/test_archive.zig"),
            .imports = &.{.{ .name = "archive", .module = archive }},
        },
        .{
            .root_source_file = b.path("tests/test_lossy.zig"),
            .imports = &.{ .{ .name = "archive", .module = archive }, .{ .name = "zmz", .module = zmz } },
        },
    };
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "src", .root_module = archive })).step);
    for (suites) |suite| {
        var options = suite;
        options.target = target;
        options.optimize = optimize;
        options.single_threaded = true;
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(options) })).step);
    }

    const smoke = b.addSystemCommand(&.{ "bash", "tools/smoke_test.sh", b.getInstallPath(.bin, "mzarc") });
    smoke.step.dependOn(b.getInstallStep());
    smoke.step.dependOn(test_step);
    smoke.step.dependOn(&b.addFmt(.{ .paths = &.{ "build.zig", "src", "tests" }, .check = true }).step);
    b.step("ci", "Run the tests and the checks of the installed command").dependOn(&smoke.step);
}

fn ransLoops(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    var query = target.query;
    query.cpu_features_add.addFeatureSet(std.Target.x86.featureSet(&.{ .avx2, .bmi, .bmi2, .popcnt }));
    return b.addObject(.{
        .name = "rans_avx2",
        .use_llvm = true,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/rans_avx2.zig"),
            .target = b.resolveTargetQuery(query),
            .optimize = optimize,
            .single_threaded = true,
            .omit_frame_pointer = false,
        }),
    });
}
