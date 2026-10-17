import CInferiseStorage
import Foundation
import Synchronization
import Testing
@testable import InferiseStorage

/// How many diagnostics the counting callback has received.
private let deliveredDiagnostics: Atomic<Int> = Atomic(0)

/// Counts every diagnostic the core delivers, for the test that installs it.
private let countingLogCallback: inferise_storage_log_callback = { _, _, _ in
    deliveredDiagnostics.add(1, ordering: .relaxed)
}

/// Tests for lifetimes and routes across the boundary that the core's own suite
/// cannot see: what the shipped library logs to, how long a streamed node lives, and
/// a number with no Zig-side caller to check it.
struct StorageLifetimeTests {
    /// A unique memory address, so tests never collide in the shared core.
    /// - Parameter name: Leaf name beneath this test's unique prefix.
    /// - Returns: A node beneath this test's unique prefix.
    private func address(_ name: String) throws -> StorageNode {
        let text: String = "memory:///swift-lifetime-tests/\(UUID().uuidString)/\(name)"
        let url: URL = try #require(URL(string: text))
        return try StorageNode(url)
    }

    /// Verifies that the core's diagnostics reach an installed callback rather than
    /// the host's stderr — the shipped library once had no `std_options` of its own.
    @Test("the core's diagnostics reach the installed callback")
    func diagnosticsReachTheCallback() throws {
        StorageRuntimeService.activate()
        inferise_storage_set_log_level(INFERISE_STORAGE_LOG_DEBUG)
        inferise_storage_set_log_callback(countingLogCallback)
        defer { StorageRuntimeService.routeDiagnostics() }

        let before: Int = deliveredDiagnostics.load(ordering: .relaxed)
        let refused: URL = try #require(URL(string: "https://user:secret@example.com/x"))
        #expect(throws: StorageError.invalidURL) { _ = try StorageNode(refused) }
        #expect(deliveredDiagnostics.load(ordering: .relaxed) > before)
    }

    /// Verifies that a node nothing else holds survives until its stream finishes.
    @Test("a stream keeps its node alive to the end")
    func streamOutlivesItsCaller() async throws {
        let seeded: StorageNode = try address("streamed.bin")
        let payload: Data = Data(repeating: 0x5A, count: 256 * 1024)
        try await seeded.replace(data: payload)

        // The node is a temporary: only the stream can be keeping it alive.
        var received: Data = Data()
        for try await chunk: Data in try StorageNode(seeded.url).stream() {
            received.append(chunk)
        }
        #expect(received == payload)
    }

    /// Verifies that free space crosses the boundary, and that "unknown" stays nil.
    @Test("available space is measured on disk and unknown in memory")
    func availableSpaceCrossesTheBoundary() async throws {
        let disk: StorageNode = try StorageNode(path: FileManager.default.temporaryDirectory.path)
        let measured: UInt64? = try await disk.availableSpace()
        #expect((measured ?? 0) > 0)

        let memory: StorageNode = try address("space.bin")
        #expect(try await memory.availableSpace() == nil)
    }
}
