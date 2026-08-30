import Foundation
import os
import Testing
@testable import InferiseStorage

/// Diagnostics for test cleanup that fails without failing the test.
private let testLog: Logger = Logger(subsystem: "com.inferise.storage", category: "Tests")

/// Tests for the service façades and the format layer.
struct StorageServiceTests {
    /// Make a file readable again so cleanup can remove it, reporting rather than
    /// swallowing a failure.
    /// - Parameter file: The file whose permissions are restored.
    static func restore(_ file: URL) {
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            testLog.debug("restore \(file.path, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    /// Remove throwaway directories, reporting rather than swallowing a failure.
    /// - Parameter directories: Directories to remove.
    static func discard(_ directories: URL...) {
        for directory in directories {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {
                testLog.debug("cleanup \(directory.path, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// Verifies that each service owns exactly one scheme.
    @Test("each service owns exactly one scheme")
    func servicesOwnOneScheme() {
        #expect(StorageMemoryService.shared.scheme == .memory)
        #expect(StorageFileService.shared.scheme == .file)
        #expect(StorageContainerService.shared.scheme == .container)
        #expect(StorageBundleService.shared.scheme == .bundle)
    }

    /// Verifies that a service round-trips through the protocol.
    @Test("a service round-trips through the protocol")
    func serviceRoundTripsThroughProtocol() async throws {
        let url: URL = try #require(URL(string: "memory:///swift-tests/\(UUID().uuidString)/service.bin"))
        let node: StorageNode = try StorageNode(url)
        let service: any StorageServiceProtocol = StorageMemoryService.shared

        // Through the existential the requirement's full signature applies, so
        // `save` is explicit here even though the concrete methods default it.
        try await service.open(node)
        try await service.append(node, data: Data("via protocol".utf8))
        try await service.save(node)
        let read: Data = try await service.read(node, offset: 0, length: Int64.max)
        #expect(String(bytes: read, encoding: .utf8) ?? "" == "via protocol")
    }

    /// Verifies that a container override is per instance, not global.
    @Test("a container override is per instance, not global")
    func containerOverrideIsPerInstance() async throws {
        let first: URL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("zigstorage-swift-\(UUID().uuidString)")
        let second: URL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("zigstorage-swift-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        defer { Self.discard(first, second) }

        let alpha: StorageContainerService = StorageContainerService(applicationSupport: first)
        let beta: StorageContainerService = StorageContainerService(applicationSupport: second)

        let url: URL = try #require(URL(string: "container:///shared-name.json"))
        let node: StorageNode = try StorageNode(url)

        try await alpha.open(node)

        try await alpha.append(node, data: Data("alpha".utf8))

        try await alpha.save(node)

        // Same address, different roots: the second service must not see it.
        let inBeta: Bool = try await beta.exists(node)
        #expect(!inBeta)
        let inAlpha: Bool = try await alpha.exists(node)
        #expect(inAlpha)
    }

    /// Verifies that the format layer round-trips a value.
    @Test("the format layer round-trips a value")
    func jsonRoundTrips() async throws {
        let url: URL = try #require(URL(string: "memory:///swift-tests/\(UUID().uuidString)/settings.json"))
        let node: StorageNode = try StorageNode(url)

        let saved: Bool = await StorageJSONFormat.save(SettingsFixtureModel(theme: "dark", scale: 2), to: node)
        #expect(saved)

        let loaded: SettingsFixtureModel? = await StorageJSONFormat.load(SettingsFixtureModel.self, from: node)
        #expect(loaded?.theme == "dark")
    }

    /// Verifies that partial keys preserve siblings.
    @Test("partial keys preserve siblings")
    func partialKeysPreserveSiblings() async throws {
        let url: URL = try #require(URL(string: "memory:///swift-tests/\(UUID().uuidString)/shared.json"))
        let node: StorageNode = try StorageNode(url)

        _ = await StorageJSONFormat.updateKey(SettingsFixtureModel(theme: "dark", scale: 2), forKey: "editor", in: node)
        _ = await StorageJSONFormat.updateKey(SettingsFixtureModel(theme: "light", scale: 1), forKey: "viewer", in: node)

        let editor: SettingsFixtureModel? = await StorageJSONFormat.loadKey(SettingsFixtureModel.self, forKey: "editor", from: node)
        let viewer: SettingsFixtureModel? = await StorageJSONFormat.loadKey(SettingsFixtureModel.self, forKey: "viewer", from: node)
        #expect(editor?.theme == "dark")
        #expect(viewer?.theme == "light")
    }

    /// Verifies that the format layer never throws on a missing asset.
    @Test("the format layer never throws on a missing asset")
    func jsonIsBestEffort() async throws {
        let url: URL = try #require(URL(string: "memory:///swift-tests/\(UUID().uuidString)/absent.json"))
        let node: StorageNode = try StorageNode(url)

        let loaded: SettingsFixtureModel? = await StorageJSONFormat.load(SettingsFixtureModel.self, from: node)
        #expect(loaded == nil)

        // A read-only backend cannot accept the write, and that must surface as
        // `false` rather than as a thrown error.
        let bundleURL: URL = try #require(URL(string: "bundle:///Reference.json"))
        let bundleNode: StorageNode = try StorageNode(bundleURL)
        let saved: Bool = await StorageJSONFormat.save(SettingsFixtureModel(theme: "dark", scale: 1), to: bundleNode)
        #expect(!saved)
    }

    /// Verifies that json output is byte-stable across rewrites.
    @Test("json output is byte-stable across rewrites")
    func jsonOutputIsStable() async throws {
        let url: URL = try #require(URL(string: "memory:///swift-tests/\(UUID().uuidString)/stable.json"))
        let node: StorageNode = try StorageNode(url)

        _ = await StorageJSONFormat.updateKey(SettingsFixtureModel(theme: "dark", scale: 1), forKey: "zulu", in: node)
        _ = await StorageJSONFormat.updateKey(SettingsFixtureModel(theme: "dark", scale: 1), forKey: "alpha", in: node)
        let first: Data = try await node.read()

        _ = await StorageJSONFormat.updateKey(SettingsFixtureModel(theme: "dark", scale: 1), forKey: "zulu", in: node)
        let second: Data = try await node.read()

        #expect(first == second)
    }

    /// Verifies that document formatting comes from the core, not Foundation.
    ///
    /// The wrapper encodes with a plain `JSONEncoder` — no `.sortedKeys`, no
    /// `.prettyPrinted`. If what lands is still sorted and indented, the document
    /// went through the Zig layer on the way in, which is the whole point of the
    /// migration.
    @Test("the core normalises what the wrapper writes")
    func coreNormalisesWrittenDocuments() async throws {
        let url: URL = try #require(URL(string: "memory:///swift-tests/\(UUID().uuidString)/normalise.json"))
        let node: StorageNode = try StorageNode(url)

        // `zulu` sorts after `alpha`, so ordering proves who serialised it.
        let saved: Bool = await StorageJSONFormat.save(["zulu": 2, "alpha": 1], to: node)
        #expect(saved)

        let stored: Data = try await node.read()
        #expect(String(bytes: stored, encoding: .utf8) ?? "" == "{\n  \"alpha\": 1,\n  \"zulu\": 2\n}")
    }

    /// Verifies that a document which could not be read refuses the write rather
    /// than resetting it.
    ///
    /// The distinction the wrapper used to collapse. Its `readObject` returned an
    /// empty object on *any* read failure, so a partial write against a readable-
    /// but-unreadable asset wrote only the new key and silently dropped every
    /// sibling. The core keeps "no document yet" and "the document could not be
    /// read" apart.
    ///
    /// An unreadable file in a writable directory is what separates the two: the
    /// read fails with `.permission`, while the write would have succeeded, since
    /// a session stages into a sibling temp file and renames it.
    @Test("updateKey refuses a document it could not read")
    func updateKeyRefusesUnreadableDocument() async throws {
        // Root ignores the permission bits, so the case cannot be staged there.
        try #require(getuid() != 0)

        let directory: URL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("zigstorage-swift-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { Self.discard(directory) }

        let file: URL = directory.appendingPathComponent("shared.json")
        let node: StorageNode = try StorageNode(file)
        #expect(await StorageJSONFormat.updateKey(SettingsFixtureModel(theme: "dark", scale: 1), forKey: "editor", in: node))

        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        defer { Self.restore(file) }

        let written: Bool = await StorageJSONFormat.updateKey(SettingsFixtureModel(theme: "light", scale: 2), forKey: "viewer", in: node)
        #expect(!written)

        // The refusal is the point: the document is untouched, so `editor` is still
        // there once it can be read again.
        Self.restore(file)
        let editor: SettingsFixtureModel? = await StorageJSONFormat.loadKey(SettingsFixtureModel.self, forKey: "editor", from: node)
        #expect(editor?.theme == "dark")
    }

    /// Verifies that the HTTP façade reaches the core and reports the operations
    /// HTTP genuinely cannot express, rather than failing at the boundary.
    ///
    /// No server is contacted: both of these are decided before a request would be
    /// sent, which is exactly why they are safe to assert here. The wire behaviour
    /// is covered on the Zig side against a loopback server.
    @Test("the http service reports what http cannot express")
    func httpServiceReportsUnsupportedOperations() async throws {
        let url: URL = try #require(URL(string: "https://example.com/report.bin"))
        let node: StorageNode = try StorageNode(url)
        let service: StorageHttpService = StorageHttpService()

        #expect(service.scheme == .https)

        // No HTTP verb shrinks an object to a chosen length, and emulating one with
        // a read-modify-write could not be atomic.
        await #expect(throws: StorageError.self) {
            try await service.truncate(node, length: 5)
        }
    }

    /// Verifies that a session on an HTTP node stages locally and sends nothing.
    ///
    /// The commit is one request, so everything before it is local — which is what
    /// lets `close` promise the asset is untouched. If any of these reached the
    /// network they would fail against an address nothing is listening on.
    @Test("an http session stages without contacting a server")
    func httpSessionStagesLocally() async throws {
        let url: URL = try #require(URL(string: "http://127.0.0.1:1/settings.json"))
        let node: StorageNode = try StorageNode(url)
        let service: StorageHttpService = StorageHttpService()

        try await service.open(node)
        try await service.append(node, data: Data("{}".utf8))
        service.close(node)
    }
}

/// Fixture document for the format-layer tests.
struct SettingsFixtureModel: Codable, Sendable, Equatable {
    /// Colour scheme name.
    let theme: String
    /// Interface scale factor.
    let scale: Int
}
