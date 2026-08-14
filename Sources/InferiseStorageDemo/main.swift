//
//  main.swift
//  InferiseStorage
//

import Foundation
import InferiseStorage

/// Sample document for the format-layer walkthrough.
struct PaletteModel: Codable, Sendable {
    /// Colour scheme name.
    let theme: String
    /// Interface scale factor.
    let scale: Int
}

/// Write one line to standard output.
///
/// One place for output so the walkthrough reads as a script rather than a
/// scattering of prints.
/// - Parameter line: The text to write.
func emit(_ line: String) {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
}

/// Build a node from a URL string.
///
/// The demo addresses everything by literal, so the two failure points —
/// parsing and construction — collapse into one call.
/// - Parameter address: The URL string to address.
/// - Returns: A node beneath this test's unique prefix.
func node(_ address: String) throws(StorageError) -> StorageNode {
    guard let url = URL(string: address) else { throw StorageError.invalidURL }
    return try StorageNode(url)
}

/// Exercise the byte layer: create, append, and read back with attributes.
///
/// Shows the session and the in-place mutators side by side, which is the one
/// distinction a new caller most often gets wrong.
func showBytes() async throws {
    let greeting: StorageNode = try node("memory:///demo/greeting.txt")
    try await greeting.replace(data: Data("hello".utf8))
    try await greeting.append(data: Data(", storage".utf8))
    try await greeting.fetchAttributes()

    let body: Data = try await greeting.read()
    emit(greeting.description)
    emit("  content  \(String(bytes: body, encoding: .utf8) ?? "")")
    emit("  size     \(greeting.size ?? 0)")
    emit("  type     \(greeting.contentType ?? "-")")
    emit("  etag     \(greeting.etag ?? "-")")
    emit("")
}

/// Exercise the format layer: two stores sharing one file, each owning a key.
///
/// The arrangement partial writes exist for, and the one that shows why a
/// failed read must not reset the document.
func showFormat() async throws {
    let settings: StorageNode = try node("memory:///demo/settings.json")
    await StorageJSONFormat.updateKey(PaletteModel(theme: "dark", scale: 2), forKey: "editor", in: settings)
    await StorageJSONFormat.updateKey(PaletteModel(theme: "light", scale: 1), forKey: "viewer", in: settings)

    let document: Data = try await settings.read()
    emit(settings.description)
    emit(String(bytes: document, encoding: .utf8) ?? "")
}

/// Exercise enumeration: every asset beneath a prefix, recursively.
///
/// Shows that a walk yields addresses that can be fed straight back in.
func showEnumeration() async throws {
    let directory: StorageNode = try node("memory:///demo/")
    for try await page in directory.enumerate() {
        for entry in page {
            emit("  under demo/: \(entry.description)")
        }
    }
}

/// Run the walkthrough.
///
/// Mirrors the Zig demo step for step, so the two layers can be compared by
/// reading them side by side.
func run() async throws {
    emit("InferiseStorage \(StorageRuntimeService.version)")
    emit("")
    try await showBytes()
    try await showFormat()
    try await showEnumeration()
}

try await run()
