// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "InferiseStorage",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "InferiseStorage", targets: ["InferiseStorage"]),
    ],
    dependencies: [
        // Dev-only command plugin for `make docs-swift` (DocC). No target links it,
        // so nothing it brings in reaches the shipped library.
        .package(url: "https://github.com/apple/swift-docc-plugin", from: "1.0.0"),
    ],
    targets: [
        // The hand-written C header and module map. `pkgConfig` resolves the
        // static library through the descriptor `zig build` writes into
        // zig-out/lib/pkgconfig; the Makefile points PKG_CONFIG_PATH at it.
        .systemLibrary(name: "CInferiseStorage", path: "include", pkgConfig: "inferise_storage"),
        .target(name: "InferiseStorage", dependencies: ["CInferiseStorage"]),
        .executableTarget(name: "InferiseStorageDemo", dependencies: ["InferiseStorage"]),
        .testTarget(name: "InferiseStorageTests", dependencies: ["InferiseStorage"]),
    ],
    swiftLanguageModes: [.v5]
)
