import Foundation

/// The `bundle://` backend façade.
///
/// Read-only, resolved through `CFBundle`. Every mutation reports `.unsupported`,
/// because a bundle is immutable at runtime.
public struct StorageBundleService: StorageServiceProtocol {
    /// The shared instance every `bundle://` node forwards to.
    public static let shared: StorageBundleService = Self()

    /// The one scheme this service owns.
    public let scheme: StorageScheme = .bundle

    /// This instance's per-call configuration.
    private let options: StorageOptionsModel

    /// Creates a service reading from a bundle.
    ///
    /// `bundle` overrides the bundle an empty or `localhost` host resolves against —
    /// tests point it at their own resource bundle, so a case does not have to run
    /// inside a bundled application. Passing nil resolves against the process's main
    /// bundle, which is what a shipped application wants. The service is stateless
    /// beyond this configuration, so one instance serves any number of nodes.
    ///
    /// - Parameter bundle: The bundle to resolve against, or nil for the default.
    public init(bundle: Bundle? = nil) {
        self.options = StorageOptionsModel(containerRoot: nil, bundlePath: bundle?.bundlePath)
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
    /// a large asset does not rewrite the rest of it.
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
    /// a body is built a piece at a time.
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
    /// The only way to make an asset smaller without rewriting it, which neither a
    /// session nor `write` can express.
    /// - Parameters:
    ///   - node: The asset to shrink.
    ///   - length: The size to shrink to.
    public func truncate(_ node: StorageNode, length: Int64) async throws(StorageError) {
        try await StorageOperationService.truncate(node, length: length, options: self.options)
    }

    /// Streams every asset under `node`, recursively.
    ///
    /// Pages rather than one array, because a disk walk recurses and the result has no
    /// bound.
    /// - Parameter node: The directory whose contents are walked.
    /// - Returns: A stream of pages of addresses beneath the node.
    public func enumerate(_ node: StorageNode) -> AsyncThrowingStream<[StorageNode], any Error> {
        StorageEnumerationService.stream(node, options: self.options)
    }

    /// Populates the node's attributes in place.
    ///
    /// Size, type, and timestamps without reading the bytes, which is the whole reason
    /// to ask. In place rather than returning a value, matching the node's
    /// reference semantics.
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

    /// Commits a staged replacement, or makes the asset durable when none is staged.
    ///
    /// Two jobs behind one name because they are the same guarantee at different
    /// times: with a session open it is the commit point, and without one it makes
    /// writes that already landed survive a crash.
    /// - Parameter node: The asset to commit or make durable.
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
}
