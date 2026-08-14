###############################################
#
# Makefile — Zig Storage
#
# Drives both toolchains: the Zig library and the Swift wrapper that links
# against it. `make validate` is the gate; `make build` is the entry point.
#
###############################################

.DEFAULT_GOAL := all

# ---------------------------------------------
# Configuration
# ---------------------------------------------

# The released version, read from build.zig.zon (the source of truth).
VERSION := $(shell sed -n -E 's/^[[:space:]]*\.version[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' build.zig.zon)

# The static library the Swift package links against.
LIBRARY := zig-out/lib/libinferise_storage.a

# Swift sources to format and lint.
SWIFT_SOURCES := Sources Tests

# Port the local documentation server binds to.
DOCS_PORT := 8080

# In-tree pkg-config, so `swift build` finds the static library without any
# install step touching system state.
export PKG_CONFIG_PATH := $(CURDIR)/zig-out/lib/pkgconfig

.PHONY: all validate \
        build build-zig build-swift repack release \
        linux windows targets error \
        test test-zig test-swift \
        format format-zig format-swift lint lint-zig lint-swift \
        demo run-demo run-demo-swift \
        docs docs-zig docs-swift tag substyle subwiki subpull \
        st open github clone claude help clean

# ---------------------------------------------
# Primary workflows
# ---------------------------------------------

# Build, format, and test.
all: build format test
	@echo "done"

# Full pre-commit gate: format, lint, build, then test — both toolchains.
validate: clean format lint build test
	@echo "done"

# ---------------------------------------------
# Build
# ---------------------------------------------

# Build both toolchains. The Zig library must exist before Swift links it.
build: build-zig build-swift

# Build the Zig library, then repair the archive (see `repack`).
build-zig:
	zig build
	@$(MAKE) --no-print-directory repack

# Build the Swift wrapper against the freshly built library.
build-swift: build-zig
	swift build

# Build the Zig library optimized.
release:
	zig build -Doptimize=ReleaseSafe

# Re-archive the static library so Apple's linker accepts it.
#
# Zig 0.16 writes archive members that are not 8-byte aligned, which ld refuses
# ("not 8-byte aligned in ..."). Whether it trips depends on the object's size,
# so it appears and disappears as the library grows. `libtool` pads correctly;
# `ar x` restores mode 000, hence the chmod. Darwin only — other platforms link
# the archive as-is.
repack:
	@if [ "$$(uname)" = "Darwin" ] && [ -f $(LIBRARY) ]; then \
		rm -rf zig-out/repack && mkdir -p zig-out/repack && \
		( cd zig-out/repack && ar x ../lib/libinferise_storage.a ) && \
		chmod 644 zig-out/repack/*.o && \
		libtool -static -o $(LIBRARY) zig-out/repack/*.o && \
		rm -rf zig-out/repack; \
	fi

# ---------------------------------------------
# Cross-compilation
# ---------------------------------------------
#
# Compile-only checks. Not part of `validate` — run them at every milestone,
# since they are the only Linux and Windows coverage this repo has.

# Compile for Linux.
linux:
	zig build -Dtarget=x86_64-linux

# Compile for Windows.
windows:
	zig build -Dtarget=x86_64-windows

# List every target Zig can build for.
targets:
	zig targets

# ---------------------------------------------
# Test
# ---------------------------------------------

# Run both suites.
test: test-zig test-swift

# Run the Zig suite, including the backend conformance matrix.
test-zig:
	zig build test --summary all

# Run the Swift suite, which covers the FFI boundary.
test-swift: build-swift
	swift test

# ---------------------------------------------
# Format & lint
# ---------------------------------------------

# Format both languages.
format: format-zig format-swift

# Format the Zig sources.
format-zig:
	zig fmt .

# Format the Swift sources against the shared config.
format-swift:
	swiftformat --config styleguide/swiftformat.cfg $(SWIFT_SOURCES)

# Lint both languages.
lint: lint-zig lint-swift

# Lint the Zig sources. Warnings are errors, and zlint only sees tracked files.
lint-zig:
	zlintpre
	zlint -c styleguide

# Lint the Swift sources. --strict promotes warnings to errors.
lint-swift:
	swiftlint lint --strict --config styleguide/swiftlint.yml $(SWIFT_SOURCES)

# ---------------------------------------------
# Demos
# ---------------------------------------------

# Build the Zig walkthrough.
demo:
	zig build demo

# Build and run the Zig walkthrough.
run-demo:
	zig build run-demo

# Build and run the Swift walkthrough, mirroring the Zig one.
run-demo-swift: build-swift
	swift run InferiseStorageDemo

# ---------------------------------------------
# Documentation
# ---------------------------------------------

# Port the Swift documentation server binds to. Distinct from DOCS_PORT so both
# sites can be served at once.
DOCS_SWIFT_PORT ?= 8081
# A DocC site renders under /documentation/<module>, not at the root shell.
DOCS_SWIFT_URL := http://127.0.0.1:$(DOCS_SWIFT_PORT)/documentation/inferisestorage

# The Zig docs, kept as the bare target name for the callers that already use it.
docs: docs-zig

# Build the Zig API docs and serve them. Runs in the foreground; Ctrl-C stops it.
#
# Autodoc renders public declarations only, so the private helpers — which carry
# the same headerdoc as everything else — would be absent. The wasm side already
# supports including them (`namespace_members(parent, include_private)`); it is
# the shipped front-end that asks for public members at two hardcoded call sites.
# Flipping those in *our own emitted copy* is the Zig counterpart of the Swift
# target's `--symbol-graph-minimum-access-level internal`. The toolchain is never
# touched, and `zig build docs` rewrites the file each time, so the patch cannot
# drift.
docs-zig:
	zig build docs
	@sed -i.bak \
		-e 's/type_fn_members(decl_index, false)/type_fn_members(decl_index, true)/' \
		-e 's/namespaceMembers(decl_index, false)/namespaceMembers(decl_index, true)/' \
		zig-out/docs/main.js && rm -f zig-out/docs/main.js.bak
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
		--target InferiseStorage \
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

# Add the shared styleguide submodule.
substyle:
	git submodule add git@github.com:inferise/styleguide.git styleguide

# Add the wiki submodule.
subwiki:
	git submodule add git@github.com:inferise/zigstorage.wiki.git wiki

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
	open "https://github.com/inferise/zigstorage"

# Clone a fresh working copy.
clone:
	git clone https://github.com/inferise/zigstorage.git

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
