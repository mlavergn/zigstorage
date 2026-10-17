import Foundation
import Testing
@testable import InferiseStorage

/// Tests that a service's configuration reaches every call made through it, and no
/// call made any other way.
struct StorageOptionsTests {
    /// Makes an empty scratch directory for one test.
    /// - Parameter label: Names the directory, for a reader of a failure.
    /// - Returns: The directory's URL.
    private func scratch(_ label: String) throws -> URL {
        let root: URL = FileManager.default.temporaryDirectory.appendingPathComponent("zigstorage-\(label)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// Verifies that a configured container service's root stays with that service.
    @Test("a container override does not leak into a call made without it")
    func containerOverrideStaysWithItsService() async throws {
        let root: URL = try scratch("options-container")
        defer { StorageServiceTests.discard(root) }
        let service: StorageContainerService = StorageContainerService(applicationSupport: root)
        let node: StorageNode = try StorageNode(#require(URL(string: "container:///\(UUID().uuidString).txt")))

        try await service.open(node)
        try await service.append(node, data: Data("pinned".utf8))
        try await service.save(node)
        #expect(try await service.exists(node))

        // The node's own call states no root, so it asks the real container — where
        // nothing by this name was ever written.
        #expect(try await node.exists() == false)
        #expect(try await service.exists(node))
    }

    /// Verifies that a file service given a root confines every address beneath it.
    @Test("a file service with a root confines its addresses")
    func fileServiceConfines() async throws {
        let root: URL = try scratch("options-file")
        defer { StorageServiceTests.discard(root) }
        try Data("in".utf8).write(to: root.appendingPathComponent("inside.txt"))
        let service: StorageFileService = StorageFileService(root: root)

        let inside: StorageNode = try StorageNode(#require(URL(string: "file:///inside.txt")))
        #expect(try await service.read(inside) == Data("in".utf8))
        let escape: StorageNode = try StorageNode(#require(URL(string: "file:///../inside.txt")))
        await #expect(throws: StorageError.invalidURL) { _ = try await service.exists(escape) }

        // The shared operations carry the root too.
        let directory: StorageNode = try StorageNode(#require(URL(string: "file:///")))
        let children: [StorageNode] = try await service.list(directory)
        #expect(children.map(\.path) == ["inside.txt"])
        #expect(try await service.isEmpty(inside) == false)
    }

    /// Verifies that the port and query cross the boundary as the core reads them.
    @Test("the port and query come from the core")
    func portAndQueryCrossTheBoundary() throws {
        let remote: StorageNode = try StorageNode(#require(URL(string: "https://example.com:8443/a?x=1&y=%20")))
        #expect(remote.port == 8443)
        #expect(remote.query == "x=1&y=%20")

        let local: StorageNode = try StorageNode(#require(URL(string: "memory:///a")))
        #expect(local.port == nil)
        #expect(local.query == nil)
    }
}
