const std = @import("std");

// native: zstd and libdeflate; wasm: only the small zstd decoder. `full_codecs` adds JPEG-LS and
// JPEG 2000
fn coreModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    full_codecs: bool,
) *std.Build.Module {
    const m = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize, // strip comes from the root module (mixing crashes Zig 0.17.1)
    });
    const opts = b.addOptions();
    opts.addOption(bool, "full_codecs", full_codecs);
    m.addOptions("build_options", opts);
    const freestanding = target.result.os.tag == .freestanding;
    if (!freestanding) m.link_libc = true;
    // as a dependency, -I flags would not resolve
    if (freestanding) m.addSystemIncludePath(b.path("src/vendor/shim"));
    // instrumented C fails to link with --fuzz
    const no_cov = "-fno-sanitize-coverage=trace-pc-guard,trace-cmp,inline-8bit-counters,pc-table";
    m.addCSourceFile(.{
        .file = b.path(if (freestanding) "src/vendor/zstddeclib.c" else "src/vendor/zstd.c"),
        .flags = &.{ "-O3", "-DZSTD_DISABLE_ASM", "-fno-sanitize=undefined", no_cov },
    });
    if (!freestanding) { // libdeflate: fast gzip decode and encode
        m.addIncludePath(b.path("src/vendor/libdeflate"));
        m.addIncludePath(b.path("src/vendor/libdeflate/lib"));
        m.addCSourceFiles(.{
            .root = b.path("src/vendor/libdeflate/lib"),
            .files = &.{
                "crc32.c",           "deflate_compress.c", "deflate_decompress.c", "gzip_compress.c",
                "gzip_decompress.c", "utils.c",            "x86/cpu_features.c",   "arm/cpu_features.c",
            },
            .flags = &.{ "-O3", "-fno-sanitize=undefined", no_cov },
        });
    }
    return m;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = optimize != .debug; // no debug info in release builds
    const Codecs = enum { all, core };
    const codecs_help = "DICOM codec set: all (default) or core (no JPEG-LS / JPEG 2000: smaller wasm)";
    const codecs = b.option(Codecs, "codecs", codecs_help) orelse .all;
    const full_codecs = codecs == .all;
    const lib = coreModule(b, target, optimize, full_codecs);
    b.modules.put(b.graph.arena, "niio", lib) catch @panic("OOM"); // for dependent packages

    const cli = b.addExecutable(.{
        .name = "niio",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{.{ .name = "niio", .module = lib }},
        }),
    });
    b.installArtifact(cli);
    const run = b.addRunArtifact(cli);
    run.addPassthruArgs();
    b.step("run", "Run the CLI").dependOn(&run.step);

    const c_api = b.addLibrary(.{ // C ABI, used by the Python package
        .name = "niio",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/c_api.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{.{ .name = "niio", .module = lib }},
        }),
    });
    const c_api_install = b.addInstallArtifact(c_api, .{});
    b.getInstallStep().dependOn(&c_api_install.step);
    b.step("lib", "Build the shared library with the C ABI (bindings/c/niio.h)").dependOn(&c_api_install.step);

    const wasm_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
    const wasm_root = b.createModule(.{
        .root_source_file = b.path("src/wasm.zig"),
        .target = wasm_target,
        .optimize = .small,
        .strip = true,
        .imports = &.{.{ .name = "niio", .module = coreModule(b, wasm_target, .small, full_codecs) }},
    });
    wasm_root.export_symbol_names = &.{
        "malloc",           "free",                     "niio_info_init",         "niio_open_memory",
        "niio_get_info",    "niio_close",               "niio_save_memory",       "niio_free",
        "niio_orient_plan", "niio_transform",           "niio_dicom_open_memory", "niio_dicom_count",
        "niio_dicom_get",   "niio_dicom_skipped_count", "niio_dicom_get_skipped", "niio_dicom_close",
        "niio_bvecs_fsl",   "niio_error",               "niio_abi_layout",
    };
    const wasm = b.addExecutable(.{ .name = "niio", .root_module = wasm_root });
    wasm.entry = .disabled;
    const wasm_install = b.addInstallArtifact(wasm, .{});
    b.step("wasm", "Build niio.wasm (wasm32-freestanding)").dependOn(&wasm_install.step);

    const tests = b.addTest(.{ .root_module = lib });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    // its own module, as the Python package sees it
    const c_api_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/c_api.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "niio", .module = lib }},
    }) });
    test_step.dependOn(&b.addRunArtifact(c_api_tests).step);

    const cli_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/cli.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "niio", .module = lib }},
    }) });
    test_step.dependOn(&b.addRunArtifact(cli_tests).step);

    // zig build bench-inflate -Doptimize=ReleaseFast -- <files.gz>
    const bench_inflate = b.addExecutable(.{
        .name = "bench_inflate",
        .root_module = b.createModule(.{
            .root_source_file = b.path("scripts/bench/bench_inflate.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{.{ .name = "niio", .module = lib }},
        }),
    });
    const bench_inflate_run = b.addRunArtifact(bench_inflate);
    bench_inflate_run.addPassthruArgs();
    const bench_step = b.step("bench-inflate", "Benchmark the Zig inflate against libdeflate on .gz files");
    bench_step.dependOn(&bench_inflate_run.step);
}
