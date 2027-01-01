const std = @import("std");
const builtin = @import("builtin");

/// Build system extensions: `Xcode` floors the macOS target and supplies the SDK, `Docs` patches autodoc.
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
    // frameworks or the libraries they depend on; `xcode` supplies both to
    // every module linking one, and links nothing off Apple targets.
    var xcode = try zigbuildx.Xcode.initFor(b, target);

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
    if (target.result.os.tag != .windows) {
        lib_mod.link_libc = true;
    }
    xcode.linkFramework(lib_mod, "CoreFoundation");

    const lib = b.addLibrary(.{
        .name = "zigstorage_c",
        .root_module = lib_mod,
        .linkage = .static,
    });
    // Adds the SDK's C library for iOS, tvOS, visionOS and watchOS, which Zig 0.17
    // finds for macOS alone; every compile step for the target takes the same.
    try xcode.configure(lib);
    b.installArtifact(lib);

    // -------------------------------------------------------------------------
    // pkg-config
    //
    // Generated in-tree rather than installed anywhere: the Makefile points
    // PKG_CONFIG_PATH at it so `swift build` can find the static library without
    // touching system state. The install prefix exists only once a step runs, so
    // the library is named at the default prefix, `zig-out`, where the Makefile
    // looks for this file too; the headers stay in the source tree. Both are
    // absolute and escaped: pkg-config splits a flag at whitespace, and SwiftPM
    // substitutes `${pcfiledir}` unescaped, so a checkout under a path with a
    // space (`/Volumes/Macintosh HD`) once split `-L` in two.

    const backslashes_escaped = try std.mem.replaceOwned(u8, b.allocator, source_root, "\\", "\\\\");
    const escaped_root = try std.mem.replaceOwned(u8, b.allocator, backslashes_escaped, " ", "\\ ");
    const frameworks = if (target.result.os.tag.isDarwin()) " -framework CoreFoundation" else "";
    const pkg_config = b.fmt(
        \\libdir={s}/zig-out/lib
        \\includedir={s}/include
        \\
        \\Name: zigstorage_c
        \\Description: Byte storage over scheme-routed backends, with a JSON format layer
        \\Version: {s}
        \\Libs: -L${{libdir}} -lzigstorage_c{s}
        \\Cflags: -I${{includedir}}
        \\
    , .{
        escaped_root,
        escaped_root,
        package_version,
        frameworks,
    });

    const pkg_config_files = b.addWriteFiles();
    const pkg_config_file = pkg_config_files.add("zigstorage_c.pc", pkg_config);
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(
        pkg_config_file,
        .prefix,
        "lib/pkgconfig/zigstorage_c.pc",
    ).step);

    // -------------------------------------------------------------------------
    // XCFramework
    //
    // The static library for macOS, iOS and the iOS simulator, with the header and
    // module map, as `zig-out/CZigStorage.xcframework`. Kept off the default
    // install: stock 0.17.1 compiles the library for iOS but finds no trusted roots
    // there, so the step refuses it and `make xcframework` runs it through
    // `../zig17`'s patched toolchain.

    const xcframework_step = b.step("xcframework", "Build CZigStorage.xcframework for macOS and iOS (needs ../zig17's 0.17.1+1)");
    try addXcframework(b, xcframework_step, target, optimize, options);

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
    try xcode.configure(demo_exe);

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
    try xcode.configure(web_exe);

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
        .root_source_file = b.path("include/zigstorage.h"),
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
            .{ .name = "zigstorage_h", .module = header_c.createModule() },
        },
    });
    header_mod.linkLibrary(lib);

    const header_tests = b.addTest(.{ .root_module = header_mod });
    try xcode.configure(header_tests);
    const run_header_tests = b.addRunArtifact(header_tests);

    const lib_tests = b.addTest(.{ .root_module = lib_mod });
    try xcode.configure(lib_tests);
    const run_lib_tests = b.addRunArtifact(lib_tests);

    const cli_tests = b.addTest(.{ .root_module = cli_mod });
    try xcode.configure(cli_tests);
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
    try xcode.configure(web_tests);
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
    if (target.result.os.tag != .windows) {
        docs_mod.link_libc = true;
    }
    xcode.linkFramework(docs_mod, "CoreFoundation");
    const docs_lib = b.addLibrary(.{
        .name = "zigstorage",
        .root_module = docs_mod,
        .linkage = .static,
    });
    try xcode.configure(docs_lib);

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

/// Declare the library's xcframework under `step`, or a failure saying why it cannot be built here.
///
/// One Apple Silicon slice each for macOS, iOS and the iOS simulator, every one
/// configured through its own `zigbuildx.Xcode` handle, since a handle serves one
/// platform.
///
/// - `b`: The build graph the slices and the assembly are added to.
/// - `step`: The step that builds the xcframework and installs it into the prefix.
/// - `target`: The build's target; a macOS one lends the macOS slice its floor.
/// - `optimize`: The mode every slice is built in.
/// - `options`: The build options every slice's module takes.
fn addXcframework(b: *std.Build, step: *std.Build.Step, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, options: *std.Build.Step.Options) !void {
    if (b.graph.host.result.os.tag != .macos) {
        step.dependOn(&b.addFail("an xcframework is assembled by xcodebuild, which only macOS has").step);
        return;
    }
    // `../zig17` reports `0.17.1+1`. Stock 0.17.1 compiles for iOS (it took up
    // `../zig17` fix 1), but its `Certificate.Bundle.rescan` finds no roots there
    // (fix 4, still patched), so an iOS slice it built would fail every `https://`
    // request at runtime. Checked first, so a stock build never asks `xcrun` for an SDK.
    if (builtin.zig_version.build == null) {
        step.dependOn(&b.addFail("stock Zig 0.17.1 finds no trusted roots on iOS, so the slice's https:// requests would all fail (../zig17 fix 4); run `make xcframework`, which builds with ../zig17's 0.17.1+1").step);
        return;
    }

    const queries = [_]std.Target.Query{
        .{ .cpu_arch = .aarch64, .os_tag = .macos, .os_version_min = if (target.result.os.tag == .macos) target.query.os_version_min else null },
        .{ .cpu_arch = .aarch64, .os_tag = .ios },
        .{ .cpu_arch = .aarch64, .os_tag = .ios, .abi = .simulator },
    };
    // SAFETY: every element is set by the loop below, which returns before reading on any failure.
    var libraries: [queries.len]*std.Build.Step.Compile = undefined;
    for (queries, &libraries) |query, *library| {
        const slice = b.resolveTargetQuery(query);
        // Probed rather than left to `initFor`, which fails the whole configure, every
        // other step included, when Xcode lacks a platform.
        const sdk = std.zig.system.darwin.getSdk(b.allocator, b.graph.io, &slice.result) orelse {
            // Nothing tracks xcrun's answer, so installing the platform must reconfigure.
            b.graph.poisonCache();
            step.dependOn(&b.addFail(b.fmt("xcrun found no SDK for {s}; install that platform in Xcode", .{try slice.result.zigTriple(b.allocator)})).step);
            return;
        };
        b.allocator.free(sdk);

        var xcode = try zigbuildx.Xcode.initFor(b, slice);
        const module = b.createModule(.{
            .root_source_file = b.path("src/module.zig"),
            .target = slice,
            .optimize = optimize,
            .link_libc = true,
        });
        module.addOptions("build_options", options);
        xcode.linkFramework(module, "CoreFoundation");
        library.* = b.addLibrary(.{
            .name = "zigstorage_c",
            .root_module = module,
            .linkage = .static,
        });
        try xcode.configure(library.*);
    }

    // `include/` is the header and the module map, so the bundle imports as
    // `CZigStorage` exactly as the `systemLibrary` target does.
    const bundle = try zigbuildx.Xcode.addXcframework(b, .{
        .name = "CZigStorage",
        .libraries = &libraries,
        .headers = b.path("include"),
    }) orelse unreachable; // null only off a macOS host, refused above
    step.dependOn(&b.addInstallDirectory(.{
        .source_dir = bundle,
        .install_dir = .prefix,
        .install_subdir = "CZigStorage.xcframework",
    }).step);
}
