import Foundation
import Testing
@testable import InferiseStorage

/// Tests for the wrapper's own concerns — error mapping, stream shape, buffer
/// ownership across the C boundary.
///
/// The behavioural matrix lives in the Zig conformance suite, which runs against
/// every backend; duplicating it here would test the core twice and the boundary
/// not at all.
struct StorageBoundaryTests {
    /// A unique memory address, so tests never collide in the shared core.
    /// - Parameter name: Leaf name beneath this test's unique prefix.
    /// - Returns: A node beneath this test's unique prefix.
    private func address(_ name: String) throws -> StorageNode {
        let text: String = "memory:///swift-tests/\(UUID().uuidString)/\(name)"
        let url: URL = try #require(URL(string: text))
        return try StorageNode(url)
    }

    /// Verifies that the core reports the package version.
    @Test("the core reports the package version")
    func versionCrossesTheBoundary() {
        #expect(!StorageRuntimeService.version.isEmpty)
    }

    /// Verifies that the ported `packageVersion` name reports the same version,
    /// rather than a literal that could drift from `build.zig.zon`.
    @Test("packageVersion matches the core")
    func packageVersionMatchesTheCore() {
        #expect(packageVersion == StorageRuntimeService.version)
        #expect(packageVersion.split(separator: ".").count == 3)
    }

    /// Verifies that bytes survive the round trip.
    @Test("bytes survive the round trip")
    func bytesRoundTrip() async throws {
        let node: StorageNode = try address("round-trip.bin")
        let payload: Data = Data("through the boundary".utf8)

        try await node.replace(data: payload)
        let read: Data = try await node.read()
        #expect(read == payload)
    }

    /// Verifies that in-place mutations compose on top of a committed session,
    /// which is the division of labour between the two.
    @Test("in-place mutations follow a commit")
    func inPlaceMutationsFollowACommit() async throws {
        let node: StorageNode = try address("composed.bin")
        let payload: Data = Data("durably through the boundary".utf8)

        try await node.replace(data: payload)
        try await node.append(data: Data("!".utf8))
        try await node.truncate(length: Int64(payload.count))

        let read: Data = try await node.read()
        #expect(read == payload)
    }

    /// Verifies that sync with no session open is a barrier: it writes nothing and
    /// leaves batched in-place writes intact.
    @Test("a standalone sync crosses the boundary")
    func standaloneSyncRoundTrips() async throws {
        let node: StorageNode = try address("standalone-sync.bin")

        try await node.replace(data: Data("batched".utf8))
        try await node.append(data: Data(" writes".utf8))
        try await node.save()

        let read: Data = try await node.read()
        #expect(String(bytes: read, encoding: .utf8) ?? "" == "batched writes")
    }

    /// Verifies that an empty asset round-trips without a null buffer.
    @Test("an empty asset round-trips without a null buffer")
    func emptyRoundTrip() async throws {
        let node: StorageNode = try address("empty.bin")
        try await node.replace(data: Data())
        let read: Data = try await node.read()
        #expect(read.isEmpty)
    }

    /// Verifies that a missing asset maps onto the typed error.
    @Test("a missing asset maps onto the typed error")
    func missingMapsToNotFound() async throws {
        let node: StorageNode = try address("absent.bin")
        await #expect(throws: StorageError.notFound) {
            _ = try await node.read()
        }
    }

    /// Verifies that a read-only backend maps onto unsupported.
    @Test("a read-only backend maps onto unsupported")
    func bundleMutationMapsToUnsupported() async throws {
        let url: URL = try #require(URL(string: "bundle:///Reference.json"))
        let node: StorageNode = try StorageNode(url)
        await #expect(throws: StorageError.unsupported) {
            try await node.replace(data: Data("x".utf8))
        }
    }

    /// Verifies that attributes populate in place.
    @Test("attributes populate in place")
    func attributesPopulate() async throws {
        let node: StorageNode = try address("attrs.json")
        try await node.replace(data: Data("{}".utf8))
        try await node.fetchAttributes()

        #expect(node.size == 2)
        #expect(node.contentType == "application/json")
        #expect(node.etag != nil)
        #expect(node.modified != nil)
    }

    /// Verifies that a stream reassembles to exactly the stored bytes.
    @Test("a stream yields the whole asset")
    func streamYieldsWholeAsset() async throws {
        let node: StorageNode = try address("stream.bin")
        let payload: Data = Data(repeating: 0x7A, count: 150 * 1024)
        try await node.replace(data: payload)

        var received: Data = Data()
        var chunks: Int = 0
        for try await chunk in node.stream() {
            received.append(chunk)
            chunks += 1
        }
        #expect(received == payload)
        // Chunk count is the backend's business, not the contract's: memory holds
        // the asset contiguously and delivers it in one write, while disk reads in
        // windows. Asserting a count here would only pin an implementation detail.
        #expect(chunks >= 1)
    }

    /// Verifies that a cancelled enumeration closes its iterator.
    @Test("a cancelled enumeration closes its iterator")
    func enumerationStopsEarly() async throws {
        let base: String = "memory:///swift-tests/\(UUID().uuidString)"
        for index in 0..<8 {
            let url: URL = try #require(URL(string: "\(base)/walk/\(index).bin"))
            try await StorageNode(url).replace(data: Data("x".utf8))
        }

        let directoryURL: URL = try #require(URL(string: "\(base)/walk/"))
        let directory: StorageNode = try StorageNode(directoryURL)

        // Abandoning the stream must not leak the walk; the iterator is closed on
        // termination as well as on completion.
        for try await page in directory.enumerate() {
            #expect(!page.isEmpty)
            break
        }
    }

    /// Verifies that enumeration finds every asset beneath a prefix.
    ///
    /// Runs over `file://` rather than `memory://`: a node owns the backend its
    /// scheme names, so several `memory://` nodes are several stores and one could
    /// never see another's assets. A `file://` node's state is the filesystem, which
    /// every node shares.
    @Test("enumeration finds every asset beneath a prefix")
    func enumerationIsRecursive() async throws {
        let root: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("zigstorage-enumerate-\(UUID().uuidString)")
        defer { StorageServiceTests.discard(root) }

        let base: String = "file://\(root.path)"
        let first: URL = try #require(URL(string: "\(base)/tree/one.bin"))
        let second: URL = try #require(URL(string: "\(base)/tree/deep/two.bin"))
        try await StorageNode(first).replace(data: Data("1".utf8))
        try await StorageNode(second).replace(data: Data("2".utf8))

        let directoryURL: URL = try #require(URL(string: "\(base)/tree/"))
        var seen: Int = 0
        for try await page in try StorageNode(directoryURL).enumerate() {
            seen += page.count
        }
        #expect(seen == 2)
    }

    /// Verifies that concurrent operations each get their own completion.
    @Test("concurrent operations each get their own completion")
    func concurrentOperationsDoNotInterfere() async throws {
        let base: String = "memory:///swift-tests/\(UUID().uuidString)"

        try await withThrowingTaskGroup(of: Int.self) { group in
            for index in 0..<24 {
                group.addTask {
                    let url: URL = try #require(URL(string: "\(base)/bulk/\(index).bin"))
                    let node: StorageNode = try StorageNode(url)
                    try await node.replace(data: Data(String(index).utf8))
                    let read: Data = try await node.read()
                    return Int(String(bytes: read, encoding: .utf8) ?? "") ?? -1
                }
            }
            var total: Int = 0
            for try await value in group {
                total += value
            }
            // Sum 0..<24 — a crossed completion would corrupt this.
            #expect(total == 276)
        }
    }

    /// Verifies that a move crosses the boundary and answers with the address the
    /// asset landed at — the one result the C surface cannot hand back as a handle,
    /// so it travels as text and Swift rebuilds the node from it.
    @Test("a move reports the address it landed at")
    func moveReportsWhereItLanded() async throws {
        let prefix: String = "memory:///swift-tests/\(UUID().uuidString)"
        let source: StorageNode = try StorageNode(#require(URL(string: "\(prefix)/from.bin")))
        let target: StorageNode = try StorageNode(#require(URL(string: "\(prefix)/to.bin")))
        let payload: Data = Data("relocated".utf8)
        try await source.replace(data: payload)

        let landed: StorageNode = try await source.move(to: target)
        #expect(landed.url == target.url)

        let read: Data = try await landed.read()
        #expect(read == payload)

        // The source node is finished: an address is the identity, so it cannot
        // follow the asset.
        let stillThere: Bool = try await source.exists()
        #expect(!stillThere)
    }

    /// Verifies that a move is refused while a session is open, rather than queued
    /// behind it — the one place this library reports contention instead of
    /// absorbing it.
    @Test("a move is refused while a session is open")
    func moveIsRefusedDuringASession() async throws {
        let prefix: String = "memory:///swift-tests/\(UUID().uuidString)"
        let source: StorageNode = try StorageNode(#require(URL(string: "\(prefix)/busy.bin")))
        let target: StorageNode = try StorageNode(#require(URL(string: "\(prefix)/busy-target.bin")))
        try await source.replace(data: Data("staged".utf8))

        try await source.open()
        await #expect(throws: StorageError.busy) { try await source.move(to: target) }
        source.close()
    }

    /// Verifies that a `~` address resolves across the boundary, which it can only do
    /// if the FFI hands nodes the real process environment. With an empty one the core
    /// cannot name a home at all and reports `invalidURL`, so this fails loudly rather
    /// than quietly reading the wrong place.
    ///
    /// Deliberately touches nothing: it asks whether the home exists, and whether one
    /// random name beneath it does not.
    @Test("a home address resolves across the boundary")
    func homeAddressResolves() async throws {
        let home: StorageNode = try StorageNode(#require(URL(string: "file://~")))
        let present: Bool = try await home.exists()
        #expect(present)

        let absent: StorageNode = try StorageNode(
            #require(URL(string: "file://~/\(UUID().uuidString).absent"))
        )
        let found: Bool = try await absent.exists()
        #expect(!found)
    }
}

/// Tests for the APIs added after the first pass: caller-set content types, the
/// write length cap, and streaming through the core rather than around it.
struct StorageAddedApiTests {
    /// A unique memory address, so tests never collide in the shared core.
    /// - Parameter name: Leaf name beneath this test's unique prefix.
    /// - Returns: A node beneath this test's unique prefix.
    private func address(_ name: String) throws -> StorageNode {
        let text: String = "memory:///added/\(UUID().uuidString)/\(name)"
        let url: URL = try #require(URL(string: text))
        return try StorageNode(url)
    }

    /// Verifies that isEmpty separates an empty asset from a missing one.
    @Test("isEmpty separates an empty asset from a missing one")
    func isEmptySeparatesAbsentFromEmpty() async throws {
        let node: StorageNode = try address("empty.bin")

        // Absent is not empty: the two must stay distinguishable.
        await #expect(throws: StorageError.notFound) { _ = try await node.isEmpty() }

        try await node.replace(data: Data())
        #expect(try await node.isEmpty())
        #expect(try await node.exists())

        try await node.append(data: Data("x".utf8))
        #expect(try await !(node.isEmpty()))
    }

    /// Verifies that a caller-set content type survives a create.
    @Test("a caller-set content type survives create")
    func callerContentTypeSurvives() async throws {
        let node: StorageNode = try address("data.bin")
        node.contentType = "text/csv"
        try await node.replace(data: Data("a,b".utf8))

        node.contentType = nil
        try await node.fetchAttributes()
        #expect(node.contentType == "text/csv")
    }

    /// Verifies that an unset content type still falls back to the URL.
    @Test("an unset content type is inferred from the URL")
    func inferredContentTypeStillApplies() async throws {
        let node: StorageNode = try address("data.json")
        try await node.replace(data: Data("{}".utf8))
        try await node.fetchAttributes()
        #expect(node.contentType == "application/json")
    }

    /// Verifies that write honours its length cap.
    @Test("write honours the length cap")
    func writeHonoursLengthCap() async throws {
        let node: StorageNode = try address("capped.bin")
        try await node.replace(data: Data("0123456789".utf8))

        try await node.write(data: Data("ABCDEF".utf8), offset: 0, length: 2)
        let read: Data = try await node.read()
        #expect(String(bytes: read, encoding: .utf8) == "AB23456789")
    }

    /// Verifies that an uncapped write lays down the whole buffer.
    @Test("an uncapped write lays down everything")
    func uncappedWriteWritesAll() async throws {
        let node: StorageNode = try address("uncapped.bin")
        try await node.replace(data: Data("0123456789".utf8))

        try await node.write(data: Data("ABCD".utf8), offset: 2)
        let read: Data = try await node.read()
        #expect(String(bytes: read, encoding: .utf8) == "01ABCD6789")
    }

    /// Verifies that a streamed read reassembles to the whole asset.
    @Test("a streamed read reassembles exactly")
    func streamReassembles() async throws {
        let node: StorageNode = try address("stream.bin")
        let payload: Data = Data(repeating: 0x41, count: 200 * 1024)
        try await node.replace(data: payload)

        var received: Data = Data()
        for try await chunk in node.stream() {
            received.append(chunk)
        }
        #expect(received == payload)
    }

    /// Verifies that a bounded stream honours its range.
    @Test("a bounded stream honours its range")
    func boundedStreamHonoursRange() async throws {
        let node: StorageNode = try address("range.bin")
        try await node.replace(data: Data("0123456789".utf8))

        var received: Data = Data()
        for try await chunk in node.stream(offset: 2, length: 3) {
            received.append(chunk)
        }
        #expect(String(bytes: received, encoding: .utf8) == "234")
    }

    /// Verifies that streaming a missing asset reports the typed error.
    @Test("streaming a missing asset fails")
    func streamMissingFails() async throws {
        let node: StorageNode = try address("absent.bin")
        await #expect(throws: StorageError.notFound) {
            for try await _ in node.stream() {}
        }
    }
}

/// Tests for the three directory operations, which cross the boundary like every
/// other and are observed here through Foundation rather than through the core.
struct StorageDirectoryTests {
    /// Reads a path's permission bits through Foundation.
    /// - Parameter url: The file or directory to inspect.
    /// - Returns: Its permission bits.
    private func mode(of url: URL) throws -> Int {
        let attributes: [FileAttributeKey: Any] = try FileManager.default.attributesOfItem(atPath: url.path)
        let permissions: NSNumber = try #require(attributes[.posixPermissions] as? NSNumber)
        return permissions.intValue & 0o7777
    }

    /// Verifies that a directory is created with its mode, re-moded, and listed.
    @Test("directories are created, re-moded, and listed across the boundary")
    func directoryOperationsRoundTrip() async throws {
        let root: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("zigstorage-directories-\(UUID().uuidString)")
        defer { StorageServiceTests.discard(root) }

        let base: String = "file://\(root.path)"
        let made: StorageNode = try StorageNode(#require(URL(string: "\(base)/made/")))
        try await made.createDirectory(mode: 0o700)
        #expect(try self.mode(of: root.appendingPathComponent("made")) == 0o700)

        try await made.setPermissions(mode: 0o750)
        #expect(try self.mode(of: root.appendingPathComponent("made")) == 0o750)

        let children: [StorageNode] = try await StorageNode(#require(URL(string: base))).list()
        #expect(children.count == 1)
        #expect(children.first?.isDirectory == true)

        // A directory that was just created lists as empty, not as absent.
        let empty: [StorageNode] = try await made.list()
        #expect(empty.isEmpty)
    }

    /// Verifies that a path addresses its file, which opens as a handle and resolves through a link.
    @Test("a path opens as a file handle and resolves through a link")
    func pathFileHandleAndResolution() async throws {
        let root: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("zigstorage-files-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { StorageServiceTests.discard(root) }
        let real: URL = root.appendingPathComponent("100% real.txt")

        // A `%` and a space: read as a URL, this path would name another file.
        let node: StorageNode = try StorageNode(path: real.path)
        #expect(throws: StorageError.notFound) { try node.openFile(mode: .write) }

        let writing: FileHandle = try node.openFile(mode: .write, create: true)
        try writing.write(contentsOf: Data("through swift".utf8))
        try writing.close()
        #expect(try String(contentsOf: real, encoding: .utf8) == "through swift")

        let appending: FileHandle = try node.openFile(mode: .append)
        try appending.write(contentsOf: Data("!".utf8))
        try appending.close()
        let reading: FileHandle = try node.openFile()
        #expect(try reading.readToEnd() == Data("through swift!".utf8))

        let alias: URL = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: real)
        // Compared resolved to resolved: the temporary directory itself sits behind a link.
        let resolved: StorageNode = try await StorageNode(path: alias.path).resolved()
        #expect(try await resolved == node.resolved())

        let memory: StorageNode = try StorageNode(#require(URL(string: "memory:///swift/file.bin")))
        #expect(throws: StorageError.unsupported) { try memory.openFile() }
    }

    /// Verifies that a tree is removed whole, and that an asset is refused.
    @Test("a tree is removed across the boundary")
    func treeRemovalRoundTrips() async throws {
        let root: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("zigstorage-rmtree-\(UUID().uuidString)")
        defer { StorageServiceTests.discard(root) }

        let base: String = "file://\(root.path)"
        let leaf: StorageNode = try StorageNode(#require(URL(string: "\(base)/tree/deep/leaf.bin")))
        try await leaf.replace(data: Data("x".utf8))

        await #expect(throws: StorageError.notADirectory) { try await leaf.removeTree() }

        let tree: StorageNode = try StorageNode(#require(URL(string: "\(base)/tree/")))
        try await tree.removeTree()
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("tree").path))
        await #expect(throws: StorageError.notFound) { try await tree.removeTree() }
    }

    /// Verifies that the directory operations' failures map onto the typed error.
    @Test("directory failures map onto the typed error")
    func directoryFailuresMap() async throws {
        let absent: StorageNode = try StorageNode(#require(URL(string: "memory:///swift-directories/\(UUID().uuidString)/")))
        await #expect(throws: StorageError.notFound) { try await absent.setPermissions(mode: 0o700) }
        await #expect(throws: StorageError.notFound) { _ = try await absent.list() }

        let remote: StorageNode = try StorageNode(#require(URL(string: "https://example.com/dir/")))
        await #expect(throws: StorageError.unsupported) { try await remote.createDirectory() }
    }
}
