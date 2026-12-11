//! Builds the single-threaded mzarc CLI and its local correctness gates.
//!
//! Debug uses the native CPU and keeps symbols. ReleaseFast uses the architecture baseline and strips symbols.

const std = @import("std");

pub fn build(b: *std.Build) void {
    switch (b.release_mode) {
        .safe, .small => std.process.fatal(
            "mzarc supports only Debug and ReleaseFast; use --release=fast",
            .{},
        ),
        else => {},
    }

    const host = b.graph.host;
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseFast });
    const release = optimize == .ReleaseFast;
    var release_query = host.query;
    release_query.cpu_model = .baseline;
    const release_target = b.resolveTargetQuery(release_query);
    const target = if (release) release_target else host;

    // --- Codec modules ---

    const quantize_module = b.createModule(.{
        .root_source_file = b.path("src/quantize.zig"),
    });
    const rans_module = b.createModule(.{
        .root_source_file = b.path("src/rans_simd.zig"),
    });
    const crc32_module = b.dependency("crc32", .{ .target = target, .optimize = optimize }).module("crc32");
    // zipir is the release zmz pins, with zmz's kernel options, so both share one instance.
    const zipir = b.dependency("zipir", .{ .target = target, .optimize = optimize, .@"kernel-backend" = @as([]const u8, "dispatch") }).module("zipir");
    // The exact mode built for x86-64-v3, which a baseline x86-64 build calls on CPUs that support it.
    const v3_wanted = b.option(bool, "x86-64-v3", "Link the exact mode built for x86-64-v3 into baseline x86-64 builds (default true)") orelse true;
    const v3_linked = v3_wanted and target.result.cpu.arch == .x86_64 and
        !std.Target.x86.featureSetHasAll(target.result.cpu.features, .{ .avx2, .bmi2, .fma });
    const v3_module = v3Module(b, v3_linked);
    if (v3_linked) v3_module.addObject(b.addObject(.{
        .name = "mzarc_v3",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/v3_object.zig"),
            .target = v3Target(b, target),
            .optimize = optimize,
            .single_threaded = true,
            .omit_frame_pointer = false,
            .imports = &.{
                .{ .name = "rans", .module = rans_module },
                .{ .name = "zipir", .module = v3Zipir(b, v3Target(b, target), optimize) },
            },
        }),
        .use_llvm = true,
    }));
    const exact_module = b.createModule(.{
        .root_source_file = b.path("src/exact_dispatch.zig"),
        .imports = &.{
            .{ .name = "zipir", .module = zipir },
            .{ .name = "rans", .module = rans_module },
            .{ .name = "v3", .module = v3_module },
        },
    });
    const codec_module = b.createModule(.{
        .root_source_file = b.path("src/codec.zig"),
    });

    // --- CLI ---

    const zmz = b.dependency("zmz", .{ .target = target, .optimize = optimize }).module("zmz");
    const source_document_module = b.createModule(.{
        .root_source_file = b.path("src/source_document.zig"),
        .imports = &.{
            .{ .name = "zmz", .module = zmz },
            .{ .name = "exact", .module = exact_module },
            .{ .name = "crc32", .module = crc32_module },
            .{ .name = "quantize", .module = quantize_module },
            .{ .name = "codec", .module = codec_module },
        },
    });
    const mzarc_cli = b.addExecutable(.{
        .name = "mzarc",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .single_threaded = true,
            .strip = release,
            .omit_frame_pointer = false,
            .imports = &.{
                .{ .name = "source_document", .module = source_document_module },
            },
        }),
    });
    b.installArtifact(mzarc_cli);

    // --- The checker of the benchmark, which the package leaves out ---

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

    // --- Verification ---

    const test_roots = [_][]const u8{
        "test/test_codec.zig",
        "test/test_quantize.zig",
        "test/test_source_document.zig",
    };
    const test_step = b.step("test", "Run unit tests");
    for (test_roots) |test_root| {
        const test_suite = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(test_root),
                .target = target,
                .optimize = optimize,
                .single_threaded = true,
                .imports = &.{
                    .{ .name = "quantize", .module = quantize_module },
                    .{ .name = "crc32", .module = crc32_module },
                    .{ .name = "codec", .module = codec_module },
                    .{ .name = "source_document", .module = source_document_module },
                },
            }),
        });
        test_step.dependOn(&b.addRunArtifact(test_suite).step);
    }

    // Tests beside the code they need private access to: on the build target, and as an x86-64-v3
    // LLVM build when this machine can run one, so the AVX2 paths are checked in every mode.
    const host_runs_v3 = host.result.cpu.arch == .x86_64 and
        std.Target.x86.featureSetHasAll(host.result.cpu.features, .{ .avx2, .bmi2, .fma });
    for ([_]bool{ false, true }) |as_v3| {
        if (as_v3 and !host_runs_v3) break;
        const own_target = if (as_v3) v3Target(b, target) else target;
        const own_zipir = if (as_v3) v3Zipir(b, own_target, optimize) else zipir;
        const own_v3 = if (as_v3) v3Module(b, false) else v3_module;
        const suites = [_]struct { name: []const u8, root: []const u8, imports: []const std.Build.Module.Import }{
            .{ .name = "rans", .root = "src/rans_simd.zig", .imports = &.{} },
            .{ .name = "exact", .root = "src/exact_dispatch.zig", .imports = &.{
                .{ .name = "zipir", .module = own_zipir },
                .{ .name = "rans", .module = rans_module },
                .{ .name = "v3", .module = own_v3 },
            } },
        };
        for (suites) |suite| {
            const own_tests = b.addTest(.{
                .name = if (as_v3) b.fmt("{s}-v3", .{suite.name}) else suite.name,
                .root_module = b.createModule(.{
                    .root_source_file = b.path(suite.root),
                    .target = own_target,
                    .optimize = optimize,
                    .single_threaded = true,
                    .imports = suite.imports,
                }),
                .use_llvm = if (as_v3) true else null,
            });
            test_step.dependOn(&b.addRunArtifact(own_tests).step);
        }
    }

    const smoke_cmd = b.addSystemCommand(&.{
        "bash",
        "tools/smoke_test.sh",
        "--mzarc",
        b.getInstallPath(.bin, "mzarc"),
    });
    smoke_cmd.step.dependOn(b.getInstallStep());
    smoke_cmd.step.dependOn(test_step);
    b.step("ci", "Run the tests and the CLI smoke checks").dependOn(&smoke_cmd.step);
}

/// The target with the x86-64-v3 CPU (and PCLMUL, as zmz's own x86-64-v3 object uses, so the
/// zipir instance is shared).
fn v3Target(b: *std.Build, target: std.Build.ResolvedTarget) std.Build.ResolvedTarget {
    var query = target.query;
    query.cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v3 };
    query.cpu_features_add = std.Target.x86.featureSet(&.{.pclmul});
    query.cpu_features_sub = .empty;
    return b.resolveTargetQuery(query);
}

/// The module that tells the exact mode whether its x86-64-v3 instance is linked and usable.
fn v3Module(b: *std.Build, linked: bool) *std.Build.Module {
    const options = b.addOptions();
    options.addOption(bool, "linked", linked);
    return b.createModule(.{
        .root_source_file = b.path("src/v3.zig"),
        .imports = &.{.{ .name = "v3_options", .module = options.createModule() }},
    });
}

fn v3Zipir(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    return b.dependency("zipir", .{ .target = target, .optimize = optimize, .@"kernel-backend" = @as([]const u8, "dispatch") }).module("zipir");
}
