const std = @import("std");

/// The package version, read from `build.zig.zon` so nothing else declares one.
const package_version: []const u8 = @import("build.zig.zon").version;

/// Declare every artifact this package builds and the steps that drive them.
///
/// The library, its C header consumer, the CLI demo, the test runners, the
/// generated docs, and the pkg-config file the Swift package resolves the static
/// library through.
///
/// - `b`: The build graph the artifacts and steps are added to.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Compile-time constants handed to the library. `version` originates in
    // build.zig.zon and is surfaced again through the C-FFI in Phase 7.
    const options = b.addOptions();
    options.addOption([]const u8, "version", package_version);
    // Absolute build root, so tests can address committed fixtures without
    // depending on the working directory the test runner happens to use.
    options.addOption([]const u8, "source_root", b.build_root.path orelse ".");

    // -------------------------------------------------------------------------
    // Library

    const lib_mod = b.addModule("zigstorage", .{
        .root_source_file = b.path("src/module.zig"),
        .target = target,
        .optimize = optimize,
    });
    lib_mod.addOptions("build_options", options);

    // `bundle://` resolves through CoreFoundation, which exists only on Darwin.
    // Linked on the module, not the compile step — 0.16 moved it.
    if (target.result.os.tag.isDarwin()) {
        lib_mod.link_libc = true;
        lib_mod.linkFramework("CoreFoundation", .{});
    }

    const lib = b.addLibrary(.{
        .name = "inferise_storage",
        .root_module = lib_mod,
        .linkage = .static,
    });
    b.installArtifact(lib);

    // -------------------------------------------------------------------------
    // pkg-config
    //
    // Generated in-tree with absolute paths rather than installed anywhere: the
    // Makefile points PKG_CONFIG_PATH at it so `swift build` can find the static
    // library without touching system state.

    const frameworks = if (target.result.os.tag.isDarwin()) " -framework CoreFoundation" else "";
    const pkg_config = b.fmt(
        \\prefix={s}
        \\libdir=${{prefix}}/lib
        \\includedir={s}/include
        \\
        \\Name: inferise_storage
        \\Description: Byte storage over scheme-routed backends, with a JSON format layer
        \\Version: {s}
        \\Libs: -L${{libdir}} -linferise_storage{s}
        \\Cflags: -I${{includedir}}
        \\
    , .{
        b.install_prefix,
        b.build_root.path orelse ".",
        package_version,
        frameworks,
    });

    const pkg_config_files = b.addWriteFiles();
    const pkg_config_file = pkg_config_files.add("inferise_storage.pc", pkg_config);
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(
        pkg_config_file,
        .prefix,
        "lib/pkgconfig/inferise_storage.pc",
    ).step);

    // -------------------------------------------------------------------------
    // Demo executable

    const cli_mod = b.createModule(.{
        .root_source_file = b.path("cli/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigstorage", .module = lib_mod },
        },
    });

    const demo_exe = b.addExecutable(.{
        .name = "zigstorage-demo",
        .root_module = cli_mod,
    });

    // `make demo` builds and installs it; `make run-demo` runs it.
    const install_demo = b.addInstallArtifact(demo_exe, .{});
    const demo_step = b.step("demo", "Build the demo executable");
    demo_step.dependOn(&install_demo.step);

    const run_demo = b.addRunArtifact(demo_exe);
    run_demo.step.dependOn(&install_demo.step);
    if (b.args) |args| run_demo.addArgs(args);
    const run_demo_step = b.step("run-demo", "Build and run the demo executable");
    run_demo_step.dependOn(&run_demo.step);

    // -------------------------------------------------------------------------
    // Tests

    // The hand-written C header is kept honest by compiling it against the real
    // exports and linking the library — drift fails the build rather than the
    // Swift wrapper at runtime.
    const header_mod = b.createModule(.{
        .root_source_file = b.path("src/header_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zigstorage", .module = lib_mod },
        },
    });
    header_mod.addIncludePath(b.path("include"));
    header_mod.linkLibrary(lib);

    const header_tests = b.addTest(.{ .root_module = header_mod });
    const run_header_tests = b.addRunArtifact(header_tests);

    const lib_tests = b.addTest(.{ .root_module = lib_mod });
    const run_lib_tests = b.addRunArtifact(lib_tests);

    const cli_tests = b.addTest(.{ .root_module = cli_mod });
    const run_cli_tests = b.addRunArtifact(cli_tests);

    const test_step = b.step("test", "Run all unit tests");
    test_step.dependOn(&run_lib_tests.step);
    test_step.dependOn(&run_cli_tests.step);
    test_step.dependOn(&run_header_tests.step);

    // -------------------------------------------------------------------------
    // Docs

    // Autodoc roots a module at `root.zig`, or failing that at the file whose
    // basename matches the artifact name; with `src/module.zig` it can do neither,
    // and the site roots itself at an arbitrary import instead. ZIGSTYLE requires
    // the barrel to be `module.zig`, so docs build from a sibling `root.zig`. It is
    // the same module — the other sources come along with it.
    const docs_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    docs_mod.addOptions("build_options", options);
    if (target.result.os.tag.isDarwin()) {
        docs_mod.link_libc = true;
        docs_mod.linkFramework("CoreFoundation", .{});
    }
    const docs_lib = b.addLibrary(.{
        .name = "inferise_storage",
        .root_module = docs_mod,
        .linkage = .static,
    });

    const install_docs = b.addInstallDirectory(.{
        .source_dir = docs_lib.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    const docs_step = b.step("docs", "Generate library documentation into zig-out/docs");
    docs_step.dependOn(&install_docs.step);
}
