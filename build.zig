//! Builds the single-threaded mzarc CLI and its local correctness gates.
//!
//! Debug uses the native CPU and keeps symbols. ReleaseFast uses the architecture baseline and strips symbols.

const std = @import("std");

const FROZEN_SHA256 = "9d5a10167356db7afaa4e6c43832a7ea75a53e84dc74e679a881d5d8cf7cb2c6";
const FROZEN_BIN = "test/fixtures/frozen.bin";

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

    const binary_reader_module = b.createModule(.{
        .root_source_file = b.path("src/binary_reader.zig"),
    });
    const quantize_module = b.createModule(.{
        .root_source_file = b.path("src/quantize.zig"),
    });
    const rans_module = b.createModule(.{
        .root_source_file = b.path("src/rans_simd.zig"),
    });
    const crc32_module = b.dependency("crc32", .{ .target = target, .optimize = optimize }).module("crc32");
    // zipir is the release zmz pins, with zmz's kernel options, so both share one instance.
    const zipir = b.dependency("zipir", .{ .target = target, .optimize = optimize, .@"kernel-backend" = @as([]const u8, "dispatch") }).module("zipir");
    const block_module = b.createModule(.{
        .root_source_file = b.path("src/block.zig"),
        .imports = &.{
            .{ .name = "binary_reader", .module = binary_reader_module },
            .{ .name = "quantize", .module = quantize_module },
            .{ .name = "rans", .module = rans_module },
            .{ .name = "crc32", .module = crc32_module },
            .{ .name = "zipir", .module = zipir },
        },
    });
    const codec_module = b.createModule(.{
        .root_source_file = b.path("src/codec.zig"),
        .imports = &.{
            .{ .name = "binary_reader", .module = binary_reader_module },
            .{ .name = "block", .module = block_module },
        },
    });

    // --- CLI ---

    const zmz = b.dependency("zmz", .{ .target = target, .optimize = optimize }).module("zmz");
    // The exact-mode codec. A baseline x86-64 release also links the codec built for
    // x86-64-v3, which `exact_dispatch.zig` calls on CPUs that support it.
    const exact_v3_wanted = b.option(bool, "exact-v3", "Link the x86-64-v3 instance of the exact-mode codec into baseline x86-64 builds (default true)") orelse true;
    const exact_v3 = exact_v3_wanted and target.result.cpu.arch == .x86_64 and
        !std.Target.x86.featureSetHasAll(target.result.cpu.features, .{ .avx2, .bmi2, .fma });
    const exact_options = b.addOptions();
    exact_options.addOption(bool, "v3_object", exact_v3);
    const exact_module = b.createModule(.{
        .root_source_file = b.path("src/exact_dispatch.zig"),
        .imports = &.{
            .{ .name = "zipir", .module = zipir },
            .{ .name = "rans", .module = rans_module },
            .{ .name = "exact_options", .module = exact_options.createModule() },
        },
    });
    if (exact_v3) {
        const v3_target = v3Target(b, target);
        const v3_module = b.createModule(.{
            .root_source_file = b.path("src/exact_v3.zig"),
            .target = v3_target,
            .optimize = optimize,
            .single_threaded = true,
            .omit_frame_pointer = false,
            .imports = &.{
                .{ .name = "zipir", .module = v3Zipir(b, v3_target, optimize) },
                .{ .name = "rans", .module = rans_module },
            },
        });
        exact_module.addObject(b.addObject(.{ .name = "mzarc_exact_v3", .root_module = v3_module, .use_llvm = true }));
    }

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
                .{ .name = "binary_reader", .module = binary_reader_module },
                .{ .name = "block", .module = block_module },
                .{ .name = "codec", .module = codec_module },
                .{ .name = "quantize", .module = quantize_module },
                .{ .name = "zmz", .module = zmz },
                .{ .name = "source_document", .module = source_document_module },
            },
        }),
    });
    b.installArtifact(mzarc_cli);

    // --- Verification ---

    const test_roots = [_][]const u8{
        "test/test_binary_reader.zig",
        "test/test_quantize.zig",
        "test/test_block.zig",
        "test/test_codec.zig",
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
                    .{ .name = "binary_reader", .module = binary_reader_module },
                    .{ .name = "quantize", .module = quantize_module },
                    .{ .name = "crc32", .module = crc32_module },
                    .{ .name = "block", .module = block_module },
                    .{ .name = "codec", .module = codec_module },
                    .{ .name = "source_document", .module = source_document_module },
                },
            }),
        });
        test_step.dependOn(&b.addRunArtifact(test_suite).step);
    }

    // Tests beside the code they need private access to: on the build target, and as an x86-64-v3
    // LLVM build when this machine can run one, so the AVX2 paths are checked in every mode.
    const no_v3_options = b.addOptions();
    no_v3_options.addOption(bool, "v3_object", false);
    const host_runs_v3 = host.result.cpu.arch == .x86_64 and
        std.Target.x86.featureSetHasAll(host.result.cpu.features, .{ .avx2, .bmi2, .fma });
    for ([_]bool{ false, true }) |as_v3| {
        if (as_v3 and !host_runs_v3) break;
        const own_target = if (as_v3) v3Target(b, target) else target;
        const own_zipir = if (as_v3) v3Zipir(b, own_target, optimize) else zipir;
        const own_crc32 = if (as_v3) b.dependency("crc32", .{ .target = own_target, .optimize = optimize }).module("crc32") else crc32_module;
        const suites = [_]struct { name: []const u8, root: []const u8, imports: []const std.Build.Module.Import }{
            .{ .name = "rans", .root = "src/rans_simd.zig", .imports = &.{} },
            .{ .name = "block", .root = "src/block.zig", .imports = &.{
                .{ .name = "binary_reader", .module = binary_reader_module },
                .{ .name = "quantize", .module = quantize_module },
                .{ .name = "rans", .module = rans_module },
                .{ .name = "crc32", .module = own_crc32 },
                .{ .name = "zipir", .module = own_zipir },
            } },
            .{ .name = "exact", .root = "src/exact_dispatch.zig", .imports = &.{
                .{ .name = "zipir", .module = own_zipir },
                .{ .name = "rans", .module = rans_module },
                .{ .name = "exact_options", .module = (if (as_v3) no_v3_options else exact_options).createModule() },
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
            if (!as_v3 and exact_v3 and std.mem.eql(u8, suite.name, "exact")) {
                own_tests.root_module.addObject(b.addObject(.{
                    .name = "mzarc_exact_v3_test",
                    .root_module = b.createModule(.{
                        .root_source_file = b.path("src/exact_v3.zig"),
                        .target = v3Target(b, target),
                        .optimize = optimize,
                        .single_threaded = true,
                        .imports = &.{
                            .{ .name = "zipir", .module = v3Zipir(b, v3Target(b, target), optimize) },
                            .{ .name = "rans", .module = rans_module },
                        },
                    }),
                    .use_llvm = true,
                }));
            }
            test_step.dependOn(&b.addRunArtifact(own_tests).step);
        }
    }

    const fixture_digest_command =
        "actual=$( (command -v sha256sum >/dev/null && sha256sum " ++
        FROZEN_BIN ++ " || shasum -a 256 " ++ FROZEN_BIN ++
        ") | awk '{print $1}' ); " ++
        "expected=" ++ FROZEN_SHA256 ++ "; " ++
        "if [ \"$actual\" = \"$expected\" ]; then echo 'PASS " ++
        FROZEN_BIN ++ " sha256 ok'; " ++
        "else echo \"FAIL " ++ FROZEN_BIN ++
        " expected=$expected got=$actual\"; exit 1; fi";
    const check_fixture_cmd = b.addSystemCommand(&.{
        "sh",
        "-c",
        fixture_digest_command,
    });
    check_fixture_cmd.addFileInput(b.path(FROZEN_BIN));
    b.step(
        "check-fixture",
        "Verify SHA-256 of test/fixtures/frozen.bin",
    ).dependOn(&check_fixture_cmd.step);

    const smoke_cmd = b.addSystemCommand(&.{
        "bash",
        "tools/smoke_test.sh",
        "--mzarc",
        b.getInstallPath(.bin, "mzarc"),
    });
    smoke_cmd.step.dependOn(b.getInstallStep());
    smoke_cmd.step.dependOn(test_step);
    smoke_cmd.step.dependOn(&check_fixture_cmd.step);
    b.step("ci", "Run tests, fixture integrity, and CLI smoke checks").dependOn(&smoke_cmd.step);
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

fn v3Zipir(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    return b.dependency("zipir", .{ .target = target, .optimize = optimize, .@"kernel-backend" = @as([]const u8, "dispatch") }).module("zipir");
}
