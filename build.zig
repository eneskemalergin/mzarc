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
    const bitpack_module = b.createModule(.{
        .root_source_file = b.path("src/bitpack.zig"),
    });
    const rans_module = b.createModule(.{
        .root_source_file = b.path("src/rans.zig"),
    });
    const crc32_module = b.dependency("crc32", .{ .target = target, .optimize = optimize }).module("crc32");
    const block_common_module = b.createModule(.{
        .root_source_file = b.path("src/block_common.zig"),
        .imports = &.{
            .{ .name = "binary_reader", .module = binary_reader_module },
            .{ .name = "bitpack", .module = bitpack_module },
            .{ .name = "rans", .module = rans_module },
        },
    });
    const block_encode_module = b.createModule(.{
        .root_source_file = b.path("src/block_encode.zig"),
        .imports = &.{
            .{ .name = "block_common", .module = block_common_module },
            .{ .name = "binary_reader", .module = binary_reader_module },
            .{ .name = "quantize", .module = quantize_module },
            .{ .name = "bitpack", .module = bitpack_module },
            .{ .name = "crc32", .module = crc32_module },
        },
    });
    const block_decode_module = b.createModule(.{
        .root_source_file = b.path("src/block_decode.zig"),
        .imports = &.{
            .{ .name = "block_common", .module = block_common_module },
            .{ .name = "binary_reader", .module = binary_reader_module },
            .{ .name = "quantize", .module = quantize_module },
            .{ .name = "bitpack", .module = bitpack_module },
            .{ .name = "rans", .module = rans_module },
            .{ .name = "crc32", .module = crc32_module },
        },
    });
    const block_module = b.createModule(.{
        .root_source_file = b.path("src/block.zig"),
        .imports = &.{
            .{ .name = "block_common", .module = block_common_module },
            .{ .name = "block_encode", .module = block_encode_module },
            .{ .name = "block_decode", .module = block_decode_module },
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
    // x86-64-v3, which `exact_dispatch.zig` calls on CPUs that support it. zipir is the release
    // zmz pins, with zmz's kernel options, so both share one instance.
    const zipir = b.dependency("zipir", .{ .target = target, .optimize = optimize, .@"kernel-backend" = @as([]const u8, "dispatch") }).module("zipir");
    const exact_v3_wanted = b.option(bool, "exact-v3", "Link the x86-64-v3 instance of the exact-mode codec into baseline x86-64 builds (default true)") orelse true;
    const exact_v3 = exact_v3_wanted and target.result.cpu.arch == .x86_64 and
        !std.Target.x86.featureSetHasAll(target.result.cpu.features, .{ .avx2, .bmi2, .fma });
    const exact_options = b.addOptions();
    exact_options.addOption(bool, "v3_object", exact_v3);
    const exact_module = b.createModule(.{
        .root_source_file = b.path("src/exact_dispatch.zig"),
        .imports = &.{
            .{ .name = "zipir", .module = zipir },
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
            .imports = &.{.{ .name = "zipir", .module = v3Zipir(b, v3_target, optimize) }},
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
        "test/test_bitpack.zig",
        "test/test_rans.zig",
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
                    .{ .name = "bitpack", .module = bitpack_module },
                    .{ .name = "rans", .module = rans_module },
                    .{ .name = "crc32", .module = crc32_module },
                    .{ .name = "block", .module = block_module },
                    .{ .name = "codec", .module = codec_module },
                    .{ .name = "source_document", .module = source_document_module },
                },
            }),
        });
        test_step.dependOn(&b.addRunArtifact(test_suite).step);
    }

    // The codec's own tests: on the build target, and as an x86-64-v3 LLVM build when this
    // machine can run one, so the AVX2 paths are checked in every mode.
    const exact_tests = b.addTest(.{
        .name = "exact",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/exact_dispatch.zig"),
            .target = target,
            .optimize = optimize,
            .single_threaded = true,
            .imports = &.{
                .{ .name = "zipir", .module = zipir },
                .{ .name = "exact_options", .module = exact_options.createModule() },
            },
        }),
    });
    if (exact_v3) exact_tests.root_module.addObject(b.addObject(.{
        .name = "mzarc_exact_v3_test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/exact_v3.zig"),
            .target = v3Target(b, target),
            .optimize = optimize,
            .single_threaded = true,
            .imports = &.{.{ .name = "zipir", .module = v3Zipir(b, v3Target(b, target), optimize) }},
        }),
        .use_llvm = true,
    }));
    test_step.dependOn(&b.addRunArtifact(exact_tests).step);
    if (host.result.cpu.arch == .x86_64 and std.Target.x86.featureSetHasAll(host.result.cpu.features, .{ .avx2, .bmi2, .fma })) {
        const v3_options = b.addOptions();
        v3_options.addOption(bool, "v3_object", false);
        const v3_target = v3Target(b, target);
        const exact_v3_tests = b.addTest(.{
            .name = "exact-v3",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/exact_dispatch.zig"),
                .target = v3_target,
                .optimize = optimize,
                .single_threaded = true,
                .imports = &.{
                    .{ .name = "zipir", .module = v3Zipir(b, v3_target, optimize) },
                    .{ .name = "exact_options", .module = v3_options.createModule() },
                },
            }),
            .use_llvm = true,
        });
        test_step.dependOn(&b.addRunArtifact(exact_v3_tests).step);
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
