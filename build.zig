const std = @import("std");
const manifest = @import("build.zig.zon");
const Imgz = @import("imgz");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const dynamic = b.option(bool, "dynamic", "Link against libspng, libjpeg and libtiff dynamically") orelse false;

    const native_target = b.resolveTargetQuery(.{});
    const is_cross_compiling = target.result.cpu.arch != native_target.result.cpu.arch or
        target.result.os.tag != native_target.result.os.tag;

    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", manifest.version);
    const build_options_mod = build_options.createModule();

    // Kept out of build_options so that changing the seed rebuilds only the tests.
    const differential_seed = b.option(u64, "differential-seed", "Seed for the random-image differential test (default: fixed)") orelse 0x0D1FF;
    const differential_iterations = b.option(u32, "differential-iterations", "Number of random image pairs the differential test checks (default: 2000)") orelse 2000;
    const test_options = b.addOptions();
    test_options.addOption(u64, "differential_seed", differential_seed);
    test_options.addOption(u32, "differential_iterations", differential_iterations);
    const test_options_mod = test_options.createModule();

    const lib_mod, const exe = buildOdiff(b, target, optimize, dynamic, build_options_mod);
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);

    run_cmd.step.dependOn(b.getInstallStep());

    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    const lib_unit_tests = b.addTest(.{
        .root_module = lib_mod,
    });

    const run_lib_unit_tests = b.addRunArtifact(lib_unit_tests);

    const integration_tests_with_io = [_][]const u8{
        "src/test_core.zig",
        "src/test_io_png.zig",
        "src/test_io_bmp.zig",
        "src/test_io_jpg.zig",
        "src/test_io_tiff.zig",
        "src/test_avx.zig",
        "src/test_io_webp.zig",
        "src/test_differential.zig",
    };

    const integration_tests_pure_zig = [_][]const u8{
        "src/test_color_delta.zig",
        "src/test_server.zig",
    };

    var integration_test_runs = std.array_list.Managed(*std.Build.Step.Run).init(b.allocator);
    defer integration_test_runs.deinit();

    if (!is_cross_compiling) {
        const root_lib = b.addLibrary(.{
            .name = "odiff_lib",
            .root_module = lib_mod,
            .linkage = if (dynamic) .dynamic else .static,
        });
        for (integration_tests_with_io) |test_path| {
            const integration_test = b.addTest(.{
                .root_module = b.createModule(.{
                    .root_source_file = b.path(test_path),
                    .target = target,
                    .optimize = optimize,
                    .link_libc = true,
                }),
            });
            integration_test.root_module.addImport("build_options", build_options_mod);
            integration_test.root_module.addImport("test_options", test_options_mod);
            integration_test.root_module.linkLibrary(root_lib);
            linkDeps(b, target, optimize, dynamic, integration_test.root_module);

            const run_integration_test = b.addRunArtifact(integration_test);
            run_integration_test.step.dependOn(b.getInstallStep());
            integration_test_runs.append(run_integration_test) catch @panic("OOM");
        }

        for (integration_tests_pure_zig) |test_path| {
            const pure_test = b.addTest(.{
                .root_module = b.createModule(.{
                    .root_source_file = b.path(test_path),
                    .target = target,
                    .optimize = optimize,
                    .link_libc = true,
                }),
            });

            pure_test.root_module.addImport("build_options", build_options_mod);
            pure_test.root_module.addCSourceFiles(.{
                .files = &.{"src/rvv.c"},
            });

            const run_pure_test = b.addRunArtifact(pure_test);
            run_pure_test.step.dependOn(b.getInstallStep());
            integration_test_runs.append(run_pure_test) catch @panic("OOM");
        }
    }

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_lib_unit_tests.step);

    const integration_test_step = b.step("test-integration", "Run integration tests with test images");
    integration_test_step.dependOn(b.getInstallStep());
    for (integration_test_runs.items) |test_run_step| {
        integration_test_step.dependOn(&test_run_step.step);
    }

    const test_all_step = b.step("test-all", "Run both unit and integration tests");
    test_all_step.dependOn(test_step);
    test_all_step.dependOn(integration_test_step);

    const build_ci_step = b.step("ci", "Build the app for CI");
    for (build_targets) |target_query| {
        const t = b.resolveTargetQuery(target_query);
        _, const odiff_exe = buildOdiff(b, t, optimize, dynamic, build_options_mod);
        odiff_exe.root_module.strip = true;
        var target_name = try target_query.zigTriple(b.allocator);
        if (target_query.cpu_arch == .riscv64 and !target_query.cpu_features_add.isEmpty())
            target_name = try std.mem.join(b.allocator, "-", &[_][]const u8{ target_name, "rva23" });
        const odiff_output = b.addInstallArtifact(odiff_exe, .{
            .dest_dir = .{
                .override = .{ .custom = target_name },
            },
        });
        build_ci_step.dependOn(&odiff_output.step);
    }
}

fn buildOdiff(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    dynamic: bool,
    build_options_mod: *std.Build.Module,
) struct { *std.Build.Module, *std.Build.Step.Compile } {
    const lib_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    linkDeps(b, target, optimize, dynamic, lib_mod);

    var c_flags = std.array_list.Managed([]const u8).init(b.allocator);
    defer c_flags.deinit();
    c_flags.append("-std=c99") catch @panic("OOM");
    c_flags.append("-Wno-nullability-completeness") catch @panic("OOM");
    c_flags.append("-DHAVE_SPNG") catch @panic("OOM");
    c_flags.append("-DSPNG_STATIC") catch @panic("OOM");
    c_flags.append("-DSPNG_SSE=3") catch @panic("OOM");
    c_flags.append("-DHAVE_JPEG") catch @panic("OOM");
    c_flags.append("-DHAVE_TIFF") catch @panic("OOM");
    c_flags.append("-DHAVE_WEBP") catch @panic("OOM");

    lib_mod.addCSourceFiles(.{
        .files = &.{
            "src/rvv.c",
        },
        .flags = c_flags.items,
    });

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    exe_mod.addImport("odiff_lib", lib_mod);
    exe_mod.addImport("build_options", build_options_mod);
    lib_mod.addImport("build_options", build_options_mod);

    if (target.result.cpu.arch == .x86_64) {
        const os_tag = target.result.os.tag;
        const fmt: ?[]const u8 = switch (os_tag) {
            .linux => "elf64",
            .macos => "macho64",
            else => null,
        };

        if (fmt) |nasm_fmt| {
            const nasm = b.addSystemCommand(&.{ "nasm", "-f", nasm_fmt, "-o" });
            const asm_obj = nasm.addOutputFileArg("vxdiff.o");
            nasm.addFileArg(b.path("src/vxdiff.asm"));
            lib_mod.addObjectFile(asm_obj);
        }
    }

    const exe = b.addExecutable(.{
        .name = "odiff",
        .root_module = exe_mod,
    });

    return .{ lib_mod, exe };
}

pub fn linkDeps(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, dynamic: bool, module: *std.Build.Module) void {
    const host_target = b.graph.host.result;
    const build_target = target.result;
    const is_cross_compiling = host_target.cpu.arch != build_target.cpu.arch or
        host_target.os.tag != build_target.os.tag;
    if (dynamic and !is_cross_compiling) {
        switch (build_target.os.tag) {
            .windows => {
                std.log.warn("Dynamic linking is not supported on Windows, falling back to static linking", .{});
                return linkDeps(b, target, optimize, false, module);
            },
            else => {
                module.linkSystemLibrary("spng", .{});
                // png.zig calls zlib directly for the parallel encoder
                module.linkSystemLibrary("z", .{});
                module.linkSystemLibrary("jpeg", .{});
                module.linkSystemLibrary("tiff", .{});
            },
        }
    } else {
        linkBundledDeps(b, target, optimize, module) catch @panic("Failed to link required dependencies, please create an issue on the repo :)");
    }
}

/// The image libraries of imgz, with zlib-ng in the place of the zlib that imgz
/// bundles. Decoding a PNG is mostly inflate, and zlib-ng inflates about 4x faster.
fn linkBundledDeps(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, module: *std.Build.Module) !void {
    const imgz = b.dependencyFromBuildZig(Imgz, .{ .target = target, .optimize = optimize }).builder;
    const zlib = buildZlibNg(b, target, optimize);
    module.linkLibrary(zlib);

    const spng = try Imgz.Spng.get(imgz, target, optimize, .{}, .{ .libz = .custom });
    spng.root_module.linkLibrary(zlib);
    module.linkLibrary(spng);

    const jpeg = try Imgz.JpegTurbo.get(imgz, target, optimize, .{});
    module.linkLibrary(jpeg);

    const webp = try Imgz.Webp.get(imgz, target, optimize, .{}, .{ .libjpeg_turbo = .custom });
    webp.root_module.linkLibrary(jpeg);
    module.linkLibrary(webp);

    const tiff = try Imgz.Tiff.get(imgz, target, optimize, .{}, .{
        .libjpeg_turbo = .custom,
        .libwebp = .custom,
        .libz = .custom,
    });
    tiff.root_module.linkLibrary(zlib);
    tiff.root_module.linkLibrary(webp);
    tiff.root_module.linkLibrary(jpeg);
    module.linkLibrary(tiff);
}

/// zlib-ng in zlib compat mode: the API and the names of zlib. The SIMD variants
/// are picked at run time, so the baseline CPU of the target stays the requirement.
fn buildZlibNg(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const upstream = b.dependency("zlib_ng", .{});
    const cpu_arch = target.result.cpu.arch;
    const os_tag = target.result.os.tag;

    const lib = b.addLibrary(.{
        .name = "z",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const mod = lib.root_module;

    // The headers that the cmake build of zlib-ng generates
    const io = b.graph.io;
    const read = struct {
        fn read(builder: *std.Build, io_: std.Io, path: std.Build.LazyPath) []const u8 {
            return std.Io.Dir.cwd().readFileAlloc(io_, path.getPath(builder), builder.allocator, .unlimited) catch
                @panic("Failed to read a zlib-ng header");
        }
    }.read;
    const headers = b.addWriteFiles();
    const zlib_h = std.mem.replaceOwned(u8, b.allocator, read(b, io, upstream.path("zlib.h.in")), "@ZLIB_SYMBOL_PREFIX@", "") catch @panic("OOM");
    var zconf_h = read(b, io, upstream.path("zconf.h.in"));
    if (os_tag != .windows) {
        zconf_h = std.mem.replaceOwned(u8, b.allocator, zconf_h, "#ifdef HAVE_UNISTD_H", "#if 1") catch @panic("OOM");
    }
    _ = headers.add("zlib.h", zlib_h);
    _ = headers.add("zconf.h", zconf_h);
    _ = headers.add("zlib_name_mangling.h", read(b, io, upstream.path("zlib_name_mangling.h.empty")));
    mod.addIncludePath(headers.getDirectory());
    mod.addIncludePath(upstream.path(""));
    lib.installHeadersDirectory(headers.getDirectory(), "", .{ .include_extensions = &.{ "zlib.h", "zconf.h", "zlib_name_mangling.h" } });

    var flags = std.array_list.Managed([]const u8).init(b.allocator);
    flags.appendSlice(&.{
        "-std=c11",
        "-DZLIB_COMPAT",
        "-DWITH_OPTIM",
        "-DWITH_ALL_FALLBACKS",
        "-DHAVE_ATTRIBUTE_ALIGNED",
        "-DHAVE_BUILTIN_ASSUME_ALIGNED",
        "-DHAVE_BUILTIN_CTZ",
        "-DHAVE_BUILTIN_CTZLL",
    }) catch @panic("OOM");
    if (os_tag != .windows) {
        flags.appendSlice(&.{ "-DHAVE_VISIBILITY_HIDDEN", "-DHAVE_VISIBILITY_INTERNAL", "-D_LARGEFILE64_SOURCE=1" }) catch @panic("OOM");
    }
    if (optimize != .Debug) flags.append("-DNDEBUG") catch @panic("OOM");

    // Zig sets the CPU features of each compile itself, so -mavx2 and the like have
    // no effect. Files that need more than the baseline go into a library for a
    // target with those features added.
    const Variant = struct { files: []const []const u8, features: std.Target.Cpu.Feature.Set = .empty };
    const x86 = std.Target.x86.featureSet;
    var variants: []const Variant = &.{};
    switch (cpu_arch) {
        .aarch64 => {
            flags.appendSlice(&.{ "-DARM_FEATURES", "-DARM_NEON", "-DARM_NEON_HASLD4", "-DARM_CRC32", "-DARM_CRC32_INTRIN", "-DHAVE_ARM_ACLE_H" }) catch @panic("OOM");
            if (os_tag == .linux) flags.appendSlice(&.{ "-DHAVE_SYS_AUXV_H", "-DARM_AUXV_HAS_CRC32" }) catch @panic("OOM");
            variants = &.{
                .{ .files = &.{ "arch/arm/arm_features.c", "arch/arm/adler32_neon.c", "arch/arm/chunkset_neon.c", "arch/arm/compare256_neon.c", "arch/arm/slide_hash_neon.c" } },
                .{ .files = &.{"arch/arm/crc32_armv8.c"}, .features = std.Target.aarch64.featureSet(&.{.crc}) },
            };
        },
        .x86_64 => {
            // No AVX-512 variants: AVX2 is what the tests can run
            flags.appendSlice(&.{ "-DX86_FEATURES", "-DHAVE_CPUID_GNU", "-DX86_HAVE_XSAVE_INTRIN", "-DX86_SSE2", "-DX86_SSSE3", "-DX86_SSE41", "-DX86_SSE42", "-DX86_PCLMULQDQ_CRC", "-DX86_AVX2" }) catch @panic("OOM");
            variants = &.{
                .{ .files = &.{"arch/x86/x86_features.c"}, .features = x86(&.{.xsave}) },
                .{ .files = &.{ "arch/x86/chunkset_sse2.c", "arch/x86/chorba_sse2.c", "arch/x86/compare256_sse2.c", "arch/x86/slide_hash_sse2.c" } },
                .{ .files = &.{ "arch/x86/adler32_ssse3.c", "arch/x86/chunkset_ssse3.c" }, .features = x86(&.{.ssse3}) },
                .{ .files = &.{"arch/x86/chorba_sse41.c"}, .features = x86(&.{.sse4_1}) },
                .{ .files = &.{"arch/x86/adler32_sse42.c"}, .features = x86(&.{.sse4_2}) },
                .{ .files = &.{"arch/x86/crc32_pclmulqdq.c"}, .features = x86(&.{ .sse4_2, .pclmul }) },
                .{ .files = &.{ "arch/x86/slide_hash_avx2.c", "arch/x86/chunkset_avx2.c", "arch/x86/compare256_avx2.c", "arch/x86/adler32_avx2.c" }, .features = x86(&.{ .avx2, .bmi2 }) },
            };
        },
        // The portable C code
        else => {},
    }

    mod.addCSourceFiles(.{
        .root = upstream.path(""),
        .files = &.{
            "adler32.c",
            "compress.c",
            "cpu_features.c",
            "crc32.c",
            "crc32_braid_comb.c",
            "deflate.c",
            "deflate_fast.c",
            "deflate_huff.c",
            "deflate_medium.c",
            "deflate_quick.c",
            "deflate_rle.c",
            "deflate_slow.c",
            "deflate_stored.c",
            "functable.c",
            "infback.c",
            "inflate.c",
            "inftrees.c",
            "insert_string.c",
            "insert_string_roll.c",
            "trees.c",
            "uncompr.c",
            "zutil.c",
            "arch/generic/adler32_c.c",
            "arch/generic/adler32_fold_c.c",
            "arch/generic/chunkset_c.c",
            "arch/generic/compare256_c.c",
            "arch/generic/crc32_braid_c.c",
            "arch/generic/crc32_chorba_c.c",
            "arch/generic/crc32_fold_c.c",
            "arch/generic/slide_hash_c.c",
        },
        .flags = flags.items,
    });
    for (variants, 0..) |variant, index| {
        var query = target.query;
        query.cpu_features_add.addFeatureSet(variant.features);
        const variant_lib = b.addLibrary(.{
            .name = b.fmt("z-variant-{d}", .{index}),
            .linkage = .static,
            .root_module = b.createModule(.{
                .target = if (variant.features.isEmpty()) target else b.resolveTargetQuery(query),
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        variant_lib.root_module.addIncludePath(headers.getDirectory());
        variant_lib.root_module.addIncludePath(upstream.path(""));
        variant_lib.root_module.addCSourceFiles(.{ .root = upstream.path(""), .files = variant.files, .flags = flags.items });
        mod.linkLibrary(variant_lib);
    }

    return lib;
}

const build_targets: []const std.Target.Query = &.{
    .{ .cpu_arch = .aarch64, .os_tag = .macos },
    .{ .cpu_arch = .aarch64, .os_tag = .linux },
    .{ .cpu_arch = .aarch64, .os_tag = .windows },
    .{ .cpu_arch = .x86_64, .os_tag = .macos },
    .{ .cpu_arch = .x86_64, .os_tag = .linux },
    .{ .cpu_arch = .x86_64, .os_tag = .windows },
    .{ .cpu_arch = .riscv64, .os_tag = .linux },
    .{ .cpu_arch = .riscv64, .os_tag = .linux, .cpu_features_add = std.Target.riscv.featureSet(&.{std.Target.riscv.Feature.rva23u64}) },
};
