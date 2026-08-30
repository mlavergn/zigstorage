import Foundation

/// The `http://` and `https://` backend façade.
///
/// A remote endpoint is not a filesystem — it is closest to an object store, so
/// `enumerate` reports `.unsupported` and shrinking to a non-zero length has no
/// HTTP verb to become. Everything else behaves as it does on the local backends,
/// which is the point: an address alone decides where the bytes live.
///
/// **A session commits in one request.** `open` stages an empty body locally,
/// `write` and `append` build it without touching the network, and `save` sends
/// the whole thing — so a reader sees the previous contents or the new ones and
/// never a partial asset, and `close` discards a body that was never sent. The
/// cost is that the body is held in memory until the commit, so an asset larger
/// than memory cannot be written this way.
///
/// Both schemes route here. The transport comes from the address rather than from
/// configuration, so `http` and `https` differ only in the URL they were built
/// from.
public struct StorageHttpService: StorageServiceProtocol {
    /// The shared instance every `http://` and `https://` node forwards to.
    public static let shared: StorageHttpService = Self()

    /// The scheme this service names.
    ///
    /// Nominal only: routing is by address, and this service owns both schemes, so
    /// it reports the secure one as the default spelling.
    public let scheme: StorageScheme = .https

    /// This instance's per-call configuration.
    private let options: StorageOptionsModel

    /// Creates the service, optionally bounding how long a single request may take.
    ///
    /// The bound covers the whole exchange — connect, TLS handshake, and transfer —
    /// rather than just establishing the connection, because a server that accepts
    /// and then stalls is the failure a timeout is usually bought for. It applies
    /// **per request**, so a session's `open` and `save` each get the full duration.
    ///
    /// Left unset, a request can block indefinitely against such a server. That is
    /// the caller's choice to make, but it should be a choice.
    /// - Parameter timeout: How long one request may take; `.zero` means no bound.
    public init(timeout: Duration = .zero) {
        self.options = StorageOptionsModel(
            containerRoot: nil,
            bundlePath: nil,
            timeoutMilliseconds: Self.milliseconds(timeout)
        )
    }

    /// Reads up to `length` bytes from `offset`.
    ///
    /// The read that materialises: the bytes arrive as one `Data`, which is what a
    /// caller wants for anything it will hold anyway. Use `stream` when it will not.
    /// - Parameters:
    ///   - node: The asset to read.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes to take; `Int64.max` means to the end of the asset.
    /// - Returns: The bytes read.
    public func read(_ node: StorageNode, offset: Int64 = 0, length: Int64 = Int64.max) async throws(StorageError) -> Data {
        try await StorageOperationService.read(node, offset: offset, length: length, options: self.options)
    }

    /// Opens a stream over up to `length` bytes from `offset`.
    ///
    /// The read that never holds the asset whole, so one larger than memory can still
    /// be consumed.
    /// - Parameters:
    ///   - node: The asset to stream.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes to take; `Int64.max` means to the end of the asset.
    /// - Returns: A stream of the asset's bytes.
    public func stream(_ node: StorageNode, offset: Int64 = 0, length: Int64 = Int64.max) -> AsyncThrowingStream<Data, any Error> {
        StorageStreamService.stream(node, offset: offset, length: length, options: self.options)
    }

    /// Begins replacing the asset's contents, staged until `save`.
    ///
    /// The staged contents start empty; `write` and `append` build them and `save`
    /// commits atomically. `close` discards the session.
    /// - Parameters:
    ///   - node: The asset to replace.
    public func open(_ node: StorageNode) async throws(StorageError) {
        try await StorageOperationService.open(node, options: self.options)
    }

    /// Ends the write session without committing it, leaving the asset untouched.
    ///
    /// The counterpart to `save`, and not an error path: abandoning a replacement is
    /// ordinary. It is the one terminator that cannot touch the asset.
    /// - Parameters:
    ///   - node: The asset whose session is ended.
    public func close(_ node: StorageNode) {
        StorageOperationService.close(node)
    }

    /// Overwrites bytes at `offset` in an asset that must already exist.
    ///
    /// Edits in place rather than staging a replacement, so a caller changing part of
    /// a large asset does not rewrite the rest of it. Outside a session this needs
    /// server support for ranged writes; a server without it answers with a failure
    /// rather than silently writing the wrong thing.
    /// - Parameters:
    ///   - node: The asset to overwrite.
    ///   - data: The bytes to lay down.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes of the body to lay down; `Int64.max` means all of it.
    public func write(_ node: StorageNode, data: Data, offset: Int64 = 0, length: Int64 = Int64.max) async throws(StorageError) {
        try await StorageOperationService.write(node, data: data, offset: offset, length: length, options: self.options)
    }

    /// Drains a streamed body and overwrites bytes at `offset`.
    ///
    /// Exists because the C surface takes a buffer: a streamed body has to be
    /// collected before an in-place write can lay it down.
    /// - Parameters:
    ///   - node: The asset to overwrite.
    ///   - stream: The streamed body to lay down.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes of the body to lay down; `Int64.max` means all of it.
    public func write(_ node: StorageNode, stream: AsyncThrowingStream<Data, any Error>, offset: Int64 = 0, length: Int64 = Int64.max) async throws(StorageError) {
        try await StorageOperationService.write(node, data: StorageDrainService.drain(stream), offset: offset, length: length, options: self.options)
    }

    /// Appends to the end of an asset that must already exist.
    ///
    /// Extends without reading what is already stored, and inside a session it is how
    /// a body is built a piece at a time. Outside one the end has to be discovered
    /// first, so it costs an extra round trip and races any other writer.
    /// - Parameters:
    ///   - node: The asset to extend.
    ///   - data: The bytes to append.
    public func append(_ node: StorageNode, data: Data) async throws(StorageError) {
        try await StorageOperationService.append(node, data: data, options: self.options)
    }

    /// Drains a streamed body and appends it.
    ///
    /// Exists because the C surface takes a buffer. Prefer `replace(stream:)` for a
    /// whole body, which appends each chunk as it arrives instead.
    /// - Parameters:
    ///   - node: The asset to extend.
    ///   - stream: The streamed body to append.
    public func append(_ node: StorageNode, stream: AsyncThrowingStream<Data, any Error>) async throws(StorageError) {
        try await StorageOperationService.append(node, data: StorageDrainService.drain(stream), options: self.options)
    }

    /// Shrinks the asset to at most `length` bytes.
    ///
    /// Truncation is shrink-only: a length at or past the current size is a no-op
    /// rather than a zero-extension.
    ///
    /// Only shrinking to nothing has an HTTP spelling. A non-zero length reports
    /// `.unsupported` rather than emulating one with a read-modify-write that could
    /// not be atomic.
    /// - Parameters:
    ///   - node: The asset to shrink.
    ///   - length: The size to shrink to.
    public func truncate(_ node: StorageNode, length: Int64) async throws(StorageError) {
        try await StorageOperationService.truncate(node, length: length, options: self.options)
    }

    /// Refuses to walk a remote endpoint, which HTTP cannot express.
    ///
    /// There is no standard listing verb, so the stream fails with `.unsupported`
    /// rather than depending on whatever index a particular server happens to serve.
    /// - Parameter node: The directory whose contents would be walked.
    /// - Returns: A stream that fails with `.unsupported`.
    public func enumerate(_ node: StorageNode) -> AsyncThrowingStream<[StorageNode], any Error> {
        StorageEnumerationService.stream(node, options: self.options)
    }

    /// Populates the node's attributes in place.
    ///
    /// Size, type, and timestamps without moving the body, which is the whole reason
    /// to ask. `created` is always nil — no HTTP header carries one.
    /// - Parameter node: The asset whose attributes are filled in.
    public func fetchAttributes(_ node: StorageNode) async throws(StorageError) {
        try await StorageOperationService.fetchAttributes(node, options: self.options)
    }

    /// Removes the asset, failing if it is not there.
    ///
    /// Failing rather than succeeding silently tells a caller deleting something it
    /// believed existed that it did not.
    /// - Parameter node: The asset to delete.
    public func remove(_ node: StorageNode) async throws(StorageError) {
        try await StorageOperationService.remove(node, options: self.options)
    }

    /// Commits a staged replacement, or does nothing when none is staged.
    ///
    /// With a session open this is the commit point, and the whole body goes out as
    /// one request. With no session open it succeeds without acting: an in-place
    /// mutation here already reached the server, so there is nothing pending to make
    /// durable.
    /// - Parameter node: The asset to commit.
    public func save(_ node: StorageNode) async throws(StorageError) {
        try await StorageOperationService.save(node, options: self.options)
    }

    /// Reports whether anything exists at the address.
    ///
    /// Presence without moving bytes. A zero-length asset exists, so a caller asking
    /// whether there is anything to read wants `isEmpty`.
    /// - Parameter node: The asset or directory to test for.
    /// - Returns: Whether anything exists at the address.
    public func exists(_ node: StorageNode) async throws(StorageError) -> Bool {
        try await StorageOperationService.exists(node, options: self.options)
    }

    /// Reduces a `Duration` to the milliseconds the C surface takes.
    ///
    /// The boundary spells the bound as a plain count, so the conversion happens
    /// once here rather than at every call site. A negative duration is treated as
    /// no bound, since a deadline already past is not a request anyone can make.
    /// - Parameter timeout: The duration to reduce.
    /// - Returns: The bound in milliseconds; zero means none.
    private static func milliseconds(_ timeout: Duration) -> UInt64 {
        let parts: (seconds: Int64, attoseconds: Int64) = timeout.components
        guard parts.seconds > 0 || (parts.seconds == 0 && parts.attoseconds > 0) else {
            return 0
        }
        let whole: Int64 = parts.seconds * 1000
        let fraction: Int64 = parts.attoseconds / 1_000_000_000_000_000
        return UInt64(whole + fraction)
    }
}
