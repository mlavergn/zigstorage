import Foundation
import Testing
@testable import InferiseStorage

/// Tests for how an address is parsed, canonicalised, and compared.
///
/// Separate from the boundary suite because the subject is different: these check
/// that the wrapper holds no addressing logic of its own, so every answer — the
/// components, the canonical spelling, equality, and hashing — is the Zig core's.
/// A disagreement between the two layers about what an address means, or which
/// addresses are the same, would show up here.
struct StorageAddressingTests {
    /// Verifies that a URL naming no scheme addresses a local file.
    @Test("a URL with no scheme addresses a file")
    func schemelessURLDefaultsToFile() throws {
        let url: URL = URL(fileURLWithPath: "/tmp/plain")
        let node: StorageNode = try StorageNode(url)
        #expect(node.scheme == "file")
        #expect(node.path == "tmp/plain")
    }

    /// Verifies that a scheme no backend owns addresses a local file too, rather
    /// than being rejected.
    @Test("an unroutable scheme addresses a file")
    func unroutableSchemeDefaultsToFile() throws {
        let url: URL = try #require(URL(string: "s3://bucket/key"))
        let node: StorageNode = try StorageNode(url)
        #expect(node.scheme == "file")
        #expect(node.host == "bucket")
        #expect(node.path == "key")
    }

    /// Verifies that a network address keeps the parts the local schemes never
    /// carry, and that the wrapper reads them back from the core rather than from
    /// Foundation.
    @Test("a network address keeps its port and query")
    func networkAddressKeepsPortAndQuery() throws {
        let url: URL = try #require(URL(string: "https://example.com:8443/files/report.bin?v=2"))
        let node: StorageNode = try StorageNode(url)
        #expect(node.scheme == "https")
        #expect(node.host == "example.com")
        #expect(node.path == "files/report.bin")
        #expect(node.url.absoluteString == "https://example.com:8443/files/report.bin?v=2")
    }

    /// Verifies that the components the core refuses are refused here too.
    ///
    /// Each of these succeeds today with the component silently dropped, so two
    /// spellings name one asset while reading as two addresses. The wrapper does
    /// not re-implement the rule — it simply surfaces the core's rejection.
    @Test("addresses the core cannot represent are rejected")
    func unrepresentableAddressesAreRejected() throws {
        for text in [
            "file:///tmp/a?b=1",
            "memory:///k?x=1",
            "https://user:pw@example.com/a",
            "memory:///a#b.json",
        ] {
            let url: URL = try #require(URL(string: text))
            #expect(throws: StorageError.self) {
                try StorageNode(url)
            }
        }
    }

    /// Verifies what Foundation does to a malformed escape before the core sees it.
    ///
    /// The core rejects `%ZZ` as `.invalidURL`, but a Swift caller cannot reach
    /// that path through `URL`: `URL(string:)` rewrites a stray `%` to `%25`
    /// first, so what crosses the boundary is a well-formed escape for a literal
    /// percent. The rejection is covered on the Zig side, where a raw string can
    /// be handed in.
    @Test("Foundation normalises a malformed escape before the core sees it")
    func malformedEscapeIsNormalisedByFoundation() throws {
        let url: URL = try #require(URL(string: "memory:///a%ZZ.json"))
        #expect(url.absoluteString == "memory:///a%25ZZ.json")

        let node: StorageNode = try StorageNode(url)
        #expect(node.path == "a%ZZ.json")
        #expect(node.url.absoluteString == "memory://localhost/a%25ZZ.json")
    }

    /// Verifies that identity comes from the core, not from Foundation.
    ///
    /// The wrapper holds no comparison of its own, so two spellings of one address
    /// are equal here exactly when they are equal to every operation. A `Set` is
    /// the sharpest form of the question: it uses both `==` and `hash(into:)`.
    @Test("two spellings of one address are one node")
    func spellingsFoldIntoOneNode() throws {
        let spaced: StorageNode = try StorageNode(#require(URL(string: "memory:///swift/one two.txt")))
        let escaped: StorageNode = try StorageNode(#require(URL(string: "memory:///swift/one%20two.txt")))

        #expect(spaced == escaped)
        #expect(Set([spaced, escaped]).count == 1)
        #expect(spaced.url == escaped.url)
        #expect(spaced.absoluteString == "memory://localhost/swift/one two.txt")
    }

    /// Verifies that the canonical URL, not the caller's spelling, is what a node
    /// reports.
    @Test("a node reports the canonical address")
    func canonicalAddressIsReported() throws {
        let node: StorageNode = try StorageNode(#require(URL(string: "memory:///swift/raw name.txt")))

        #expect(node.url.absoluteString == "memory://localhost/swift/raw%20name.txt")
        #expect(node.scheme == "memory")
        #expect(node.host == "localhost")
        #expect(node.path == "swift/raw name.txt")
        #expect(!node.isDirectory)
        #expect(node.inferredContentType == "text/plain")
        #expect(node.description == node.absoluteString)
    }

    /// Verifies that two nodes at one `memory://` address share a store.
    ///
    /// The SPM's `StorageMemoryService.shared` behaviour, restored: the store is
    /// process-wide, so an address alone reaches what another node wrote.
    @Test("two nodes at one memory address share a store")
    func memoryStoreIsShared() async throws {
        let url: URL = try #require(URL(string: "memory:///swift/shared-\(UUID().uuidString).bin"))
        let writer: StorageNode = try StorageNode(url)
        try await writer.replace(data: Data("shared".utf8))

        let reader: StorageNode = try StorageNode(url)
        #expect(try await reader.exists())
        let read: Data = try await reader.read()
        #expect(String(bytes: read, encoding: .utf8) ?? "" == "shared")
    }

    // `StorageMemoryService.reset()` is deliberately not exercised here. The store
    // is process-wide, so a reset empties it for every test running at that moment
    // — and this suite runs in parallel, so the call reliably deleted assets other
    // cases were mid-way through using. That is the documented hazard, not a bug;
    // the entry point is covered on the Zig side, where the run is controlled.
}
