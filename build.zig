const std = @import("std");

/// Build system extensions: `Xcode` floors the macOS target, `Docs` patches autodoc.
const zigbuildx = @import("zigbuildx");

/// The package version, read from `build.zig.zon` so nothing else declares one.
const package_version: []const u8 = @import("build.zig.zon").version;

/// Declare every artifact this package builds and the steps that drive them.
///
/// The library, its C header consumer, the CLI demo, the test runners, the
/// generated docs, and the pkg-config file the Swift package resolves the static
/// library through.
///
/// - `b`: The build graph the artifacts and steps are added to.
pub fn build(b: *std.Build) !void {
    // The macOS floor matches Package.swift's `.macOS(.v26)`. Without it the
    // archive is stamped with the build host's version, and the Swift package's
    // linker warns it was "built for newer 'macOS' version" than it links for.
    const target = try zigbuildx.Xcode.standardTargetOptions(b, "26.0");
    const optimize = b.standardOptimizeOption(.{});

    // The floor makes the target non-native, and Zig then searches no SDK for
    // frameworks; `xcode` supplies the path to every module linking one.
    // Resolvable only where `xcrun` exists.
    var xcode = try zigbuildx.Xcode.init(b);
    if (target.result.os.tag.isDarwin() and b.graph.host.result.os.tag == .macos) try xcode.resolve();

    // Compile-time constants handed to the library. `version` originates in
    // build.zig.zon and is surfaced again through the C-FFI in Phase 7.
    const options = b.addOptions();
    options.addOption([]const u8, "version", package_version);
    // Absolute build root, so tests can address committed fixtures without
    // depending on the working directory the test runner happens to use.
    const source_root = try b.root.root_dir.handle.realPathFileAlloc(b.graph.io, b.root.subPathOrDot(), b.allocator);
    options.addOption([]const u8, "source_root", source_root);

    // -------------------------------------------------------------------------
    // Library

    const lib_mod = b.addModule("zigstorage", .{
        .root_source_file = b.path("src/module.zig"),
        .target = target,
        .optimize = optimize,
    });
    lib_mod.addOptions("build_options", options);

    // libc is a dependency on every POSIX target, not just Darwin's: the FFI reads
    // the environment block libc publishes, which is the only route 0.17 leaves a
    // library that never sees a `std.process.Init`. Windows needs none — its block
    // reads the operating system directly.
    //
    // `bundle://` resolves through CoreFoundation, which exists only on Darwin.
    // Both are linked on the module, not the compile step — 0.16 moved it.
    if (target.result.os.tag != .windows) lib_mod.link_libc = true;
    if (target.result.os.tag.isDarwin()) xcode.linkFramework(lib_mod, "CoreFoundation");

    const lib = b.addLibrary(.{
        .name = "inferise_storage",
        .root_module = lib_mod,
        .linkage = .static,
    });
    b.installArtifact(lib);

    // -------------------------------------------------------------------------
    // pkg-config
    //
    // Generated in-tree rather than installed anywhere: the Makefile points
    // PKG_CONFIG_PATH at it so `swift build` can find the static library without
    // touching system state. The install prefix exists only once a step runs, so
    // `prefix` is found from the file's own location (it sits in
    // `<prefix>/lib/pkgconfig`); the headers stay in the source tree.

    const frameworks = if (target.result.os.tag.isDarwin()) " -framework CoreFoundation" else "";
    const pkg_config = b.fmt(
        \\prefix=${{pcfiledir}}/../..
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
        source_root,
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

    // `cli` builds and runs the walkthrough. `cli-exe` only compiles it, and exists
    // for the cross-compile checks, which cannot run what they build.
    const install_demo = b.addInstallArtifact(demo_exe, .{});
    const cli_exe_step = b.step("cli-exe", "Build the command-line walkthrough");
    cli_exe_step.dependOn(&install_demo.step);

    const run_demo = b.addRunArtifact(demo_exe);
    run_demo.step.dependOn(&install_demo.step);
    run_demo.addPassthruArgs();
    const cli_step = b.step("cli", "Build and run the command-line walkthrough");
    cli_step.dependOn(&run_demo.step);

    // -------------------------------------------------------------------------
    // Web demo
    //
    // A separate executable rather than a mode of the walkthrough: it is a server,
    // it runs until interrupted, and the page it serves is embedded in it, so the
    // two share nothing but the library they both exercise.

    const web_mod = b.createModule(.{
        .root_source_file = b.path("web/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigstorage", .module = lib_mod },
        },
    });

    const web_exe = b.addExecutable(.{
        .name = "zigstorage-web",
        .root_module = web_mod,
    });

    const install_web = b.addInstallArtifact(web_exe, .{});
    const run_web = b.addRunArtifact(web_exe);
    run_web.step.dependOn(&install_web.step);
    run_web.addPassthruArgs();

    // `web` runs it rather than only building it: a server nobody started is not
    // a demo. `web-exe` only compiles it, for the cross-compile checks.
    const web_step = b.step("web", "Build and serve the web demo");
    web_step.dependOn(&run_web.step);

    const web_exe_step = b.step("web-exe", "Build the web demo executable");
    web_exe_step.dependOn(&install_web.step);

    // -------------------------------------------------------------------------
    // Tests

    // The hand-written C header is kept honest by compiling it against the real
    // exports and linking the library — drift fails the build rather than the
    // Swift wrapper at runtime.
    const header_c = b.addTranslateC(.{
        .root_source_file = b.path("include/inferise_storage.h"),
        .target = target,
        .optimize = optimize,
    });
    const header_mod = b.createModule(.{
        .root_source_file = b.path("src/header_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zigstorage", .module = lib_mod },
            .{ .name = "inferise_storage_h", .module = header_c.createModule() },
        },
    });
    header_mod.linkLibrary(lib);

    const header_tests = b.addTest(.{ .root_module = header_mod });
    const run_header_tests = b.addRunArtifact(header_tests);

    const lib_tests = b.addTest(.{ .root_module = lib_mod });
    const run_lib_tests = b.addRunArtifact(lib_tests);

    const cli_tests = b.addTest(.{ .root_module = cli_mod });
    const run_cli_tests = b.addRunArtifact(cli_tests);

    // Rooted at the barrel rather than the entry point: `web/main.zig` is a `main`
    // and nothing references it, so tests reachable only through it never run.
    const web_test_mod = b.createModule(.{
        .root_source_file = b.path("web/module.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigstorage", .module = lib_mod },
        },
    });
    const web_tests = b.addTest(.{ .root_module = web_test_mod });
    const run_web_tests = b.addRunArtifact(web_tests);

    const test_step = b.step("test", "Run all unit tests");
    test_step.dependOn(&run_lib_tests.step);
    test_step.dependOn(&run_cli_tests.step);
    test_step.dependOn(&run_web_tests.step);
    test_step.dependOn(&run_header_tests.step);

    // `test-exe` compiles every test binary without running one, so a cross target
    // type-checks the test-only code too — the `is_windows` skips, the header test's
    // translated C — which `cli-exe` and `web-exe` never reach.
    const test_exe_step = b.step("test-exe", "Compile every unit test without running it");
    test_exe_step.dependOn(&lib_tests.step);
    test_exe_step.dependOn(&cli_tests.step);
    test_exe_step.dependOn(&web_tests.step);
    test_exe_step.dependOn(&header_tests.step);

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
    if (target.result.os.tag != .windows) docs_mod.link_libc = true;
    if (target.result.os.tag.isDarwin()) xcode.linkFramework(docs_mod, "CoreFoundation");
    const docs_lib = b.addLibrary(.{
        .name = "inferise_storage",
        .root_module = docs_mod,
        .linkage = .static,
    });

    // Autodoc lists public declarations only; `includePrivate` patches the
    // emitted front end so the private helpers, which carry the same doc
    // comments, appear too. Only this copy changes, never the toolchain.
    const install_docs = b.addInstallDirectory(.{
        .source_dir = zigbuildx.Docs.includePrivate(b, docs_lib.getEmittedDocs()),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    const docs_step = b.step("docs", "Generate library documentation into zig-out/docs");
    docs_step.dependOn(&install_docs.step);
}
