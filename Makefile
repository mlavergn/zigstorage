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

# Tools live under /usr/local/inferise, not on PATH.
ZLINT := /usr/local/inferise/zlint/bin/zlint
SWIFTFORMAT := /usr/local/inferise/swiftformat/bin/swiftformat
SWIFTLINT := /usr/local/inferise/swiftlint/bin/swiftlint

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
        docs tag substyle subwiki subpull \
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
	$(SWIFTFORMAT) --config styleguide/swiftformat.cfg $(SWIFT_SOURCES)

# Lint both languages.
lint: lint-zig lint-swift

# Lint the Zig sources. Warnings are errors, and zlint only sees tracked files.
lint-zig:
	./zlintpre **.zig
	$(ZLINT) --deny-warnings

# Lint the Swift sources. --strict promotes warnings to errors.
lint-swift:
	$(SWIFTLINT) lint --strict --config styleguide/swiftlint.yml $(SWIFT_SOURCES)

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

# Build the API docs and serve them locally. Runs in the foreground; Ctrl-C stops it.
docs:
	zig build docs
	open "http://127.0.0.1:$(DOCS_PORT)" &
	python3 -m http.server -b 127.0.0.1 $(DOCS_PORT) -d zig-out/docs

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
