###############################################
#
# Makefile — Zig Storage
#
# Drives both toolchains: the Zig library and the Swift wrapper that links
# against it. `make validate` is the gate; `make build` is the entry point.
#
###############################################

# Optional include to extend the makefile targets
-include ../styleguide/Makefile.in

.DEFAULT_GOAL := all

# ---------------------------------------------
# Configuration
# ---------------------------------------------

# The released version, read from build.zig.zon (the source of truth).
VERSION := $(shell sed -n -E 's/^[[:space:]]*\.version[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' build.zig.zon)

# Swift sources to format and lint.
SWIFT_SOURCES := Sources Tests

# The HTTP fixture the http:// backend's tests talk to. Out of process
# deliberately: covering the request path needs a real server, and a storage
# library is no place to keep one. The port it binds reaches the tests through
# this environment variable, so nothing is written into the tree.
HTTP_FIXTURE := scripts/http_fixture.py
HTTP_FIXTURE_ENV := ZIGSTORAGE_HTTP_FIXTURE_PORT

# Port the local documentation server binds to.
DOCS_PORT := 8080

# The patched toolchain `make xcframework` builds with: stock 0.17.1 compiles the
# library for iOS but finds no trusted roots there, so `https://` fails (../zig17
# fix 4). `../zig17` builds it into stage/zig and reports `0.17.1+1`.
ZIG17 ?= ../zig17/stage/zig/zig

# In-tree pkg-config, so `swift build` finds the static library without any
# install step touching system state.
export PKG_CONFIG_PATH := $(CURDIR)/zig-out/lib/pkgconfig

.PHONY: all \
        build build-zig build-swift release xcframework \
        linux windows targets error \
        test test-zig test-swift \
              \
        cli web run-demo-swift \
        docs docs-zig docs-swift tag subwiki subpull \
        st open github clone claude help clean

# ---------------------------------------------
# Primary workflows
# ---------------------------------------------

# Build, format, and test.
all: build format test
	@echo "done"

# ---------------------------------------------
# Build
# ---------------------------------------------

# Build both toolchains. The Zig library must exist before Swift links it.
build: build-zig build-swift

# Build the Zig library.
build-zig:
	zig build

# Build the Swift wrapper against the freshly built library.
build-swift: build-zig
	swift build

# Build the Zig library optimized.
release:
	zig build -Doptimize=safe

# Assemble zig-out/CZigStorage.xcframework: the static library for macOS, iOS and the
# iOS simulator (Apple Silicon each), with the header and module map. Not part of
# `build` or `validate`, since it needs ../zig17's toolchain rather than the stock one.
xcframework:
	@test -x "$(ZIG17)" || { echo "❌ $(ZIG17) not found; build ../zig17 or set ZIG17"; exit 1; }
	$(ZIG17) build xcframework -Doptimize=safe

# ---------------------------------------------
# Cross-compilation
# ---------------------------------------------
#
# Compile-only checks. Not part of `validate` — run them at every milestone,
# since they are the only Linux and Windows coverage this repo has.

# Compile for Linux, 64-bit and 32-bit.
# The demos and the test binaries are built too: neither is otherwise compiled off
# the host, so this is the only place a platform mistake in `cli/`, `web/` or a test
# is caught at all. The 32-bit target is ARM, which has no 64-bit atomic
# read-modify-write — the class of break v1.9.1 fixed.
linux:
	zig build -Dtarget=x86_64-linux
	zig build cli-exe web-exe test-exe -Dtarget=x86_64-linux
	zig build cli-exe web-exe test-exe -Dtarget=arm-linux-musleabihf

# Compile for Windows, the test binaries included.
windows:
	zig build -Dtarget=x86_64-windows
	zig build cli-exe web-exe test-exe -Dtarget=x86_64-windows

# List every target Zig can build for.
targets:
	zig targets

# ---------------------------------------------
# Test
# ---------------------------------------------

# Run both suites.
test: test-zig test-swift

# Run the Zig suite, including the backend conformance matrix.
#
# One recipe start to finish, so the fixture's port never has to outlive the shell
# that learned it: the fixture reports the ephemeral port it bound through a temp
# file this shell owns, and the tests receive it as $(HTTP_FIXTURE_ENV). Nothing
# is written into the tree, and `trap ... EXIT` tears down the process and the temp
# file however the suite ends — including when it fails. The `wait` reaps the
# fixture, or the shell reports the kill as a stray "Terminated: 15".
#
# Running `zig build test` by hand finds no port in the environment and fails
# saying so, rather than passing quietly without exercising the request path.
test-zig:
	@set -e; \
	port_file=$$(mktemp); \
	trap 'kill $$fixture_pid 2>/dev/null || true; wait $$fixture_pid 2>/dev/null || true; rm -f $$port_file' EXIT; \
	python3 $(HTTP_FIXTURE) $$port_file & fixture_pid=$$!; \
	for _ in $$(seq 1 50); do [ -s $$port_file ] && break; sleep 0.1; done; \
	[ -s $$port_file ] || { echo "http fixture failed to start"; exit 1; }; \
	echo "http fixture on port $$(cat $$port_file)"; \
	$(HTTP_FIXTURE_ENV)=$$(cat $$port_file) zig build test --summary all

# Run the Swift suite, which covers the FFI boundary.
test-swift: build-swift
	swift test

# ---------------------------------------------
# Demos
# ---------------------------------------------

# Port the web demo binds to. Left empty on purpose: the demo then picks a random
# one in the user range, so several can run side by side. Set it to pin one.
WEB_PORT ?=

# Build and run the command-line walkthrough.
cli:
	zig build cli

# Build and serve the web demo, which exercises CRUD, listing, and the JSON store
# over `memory://`. Runs until interrupted.
web:
	ZIGSTORAGE_WEB_PORT=$(WEB_PORT) zig build web

# Build and run the Swift walkthrough, mirroring the Zig one.
run-demo-swift: build-swift
	swift run ZigStorageDemo

# ---------------------------------------------
# Documentation
# ---------------------------------------------

# Port the Swift documentation server binds to. Distinct from DOCS_PORT so both
# sites can be served at once.
DOCS_SWIFT_PORT ?= 8081
# A DocC site renders under /documentation/<module>, not at the root shell.
DOCS_SWIFT_URL := http://127.0.0.1:$(DOCS_SWIFT_PORT)/documentation/zigstorage

# The Zig docs, kept as the bare target name for the callers that already use it.
docs: docs-zig

# Build the Zig API docs and serve them. Runs in the foreground; Ctrl-C stops it.
#
# The docs include private declarations: `zig build docs` patches its own
# emitted copy of autodoc's front end through `zigbuildx.Docs.includePrivate`,
# the Zig counterpart of the Swift target's
# `--symbol-graph-minimum-access-level internal`.
docs-zig:
	zig build docs
	open "http://127.0.0.1:$(DOCS_PORT)" &
	python3 -m http.server -b 127.0.0.1 $(DOCS_PORT) -d zig-out/docs

# Build the Swift API docs from the wrapper's `///` headerdoc and serve them.
#
# A DocC site is a JS app with absolute paths, so it has to be served — opening
# docs/index.html directly shows a blank page. `xcrun` lets the plugin find `docc`
# in the Xcode toolchain, and `--symbol-graph-minimum-access-level internal`
# documents the internal services the façades own, not just the public API.
# Depends on build-zig because the plugin builds the target, which links the
# static library through pkg-config.
docs-swift: build-zig
	xcrun swift package --allow-writing-to-directory docs-swift generate-documentation \
		--target ZigStorage \
		--symbol-graph-minimum-access-level internal \
		--output-path docs-swift
	@echo "📚 Serving $(DOCS_SWIFT_URL)  (Ctrl-C to stop)"
	@( until nc -z 127.0.0.1 $(DOCS_SWIFT_PORT) 2>/dev/null; do sleep 1; done; open "$(DOCS_SWIFT_URL)" ) &
	@python3 -m http.server -b 127.0.0.1 $(DOCS_SWIFT_PORT) -d docs-swift

# ---------------------------------------------
# Release
# ---------------------------------------------

# Tag the build.zig.zon version (e.g. 1.1.0) and push it.
tag:
	@test -n "$(VERSION)" || { echo "❌ could not read .version from build.zig.zon"; exit 1; }
	git tag -a "$(VERSION)" -m "$(VERSION)"
	git push
	git push --tags

# ---------------------------------------------
# Submodules
# ---------------------------------------------

# Add the wiki submodule.
subwiki:
	git submodule add git@github.com:mlavergn/zigstorage.wiki.git wiki

# Init/update all submodules.
subpull:
	git submodule update --init --recursive

# ---------------------------------------------
# Environment
# ---------------------------------------------

# Open the working copy in SourceTree.
st:
	open -a SourceTree .

# Open the project in the editor.
open:
	code .

# Open the repository on GitHub.
github:
	open "https://github.com/mlavergn/zigstorage"

# Clone a fresh working copy.
clone:
	git clone https://github.com/mlavergn/zigstorage.git

# Start Claude Code here.
claude:
	claude

# Show the build system's own options.
help:
	zig build -h

# Show only the errors from a build.
error:
	zig build 2>&1 | grep "error:"

# ---------------------------------------------
# Housekeeping
# ---------------------------------------------

# Remove every build artifact from both toolchains.
clean:
	rm -rf .zig-cache
	rm -rf zig-out
	rm -rf .build
	rm -rf docs-swift
