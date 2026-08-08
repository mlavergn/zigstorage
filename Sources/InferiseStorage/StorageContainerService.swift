import Foundation

/// The `container://` backend façade.
///
/// Resolves `Application Support` per platform and forwards to disk. The base
/// directory is injectable, and the override travels with every call rather than
/// being written onto shared state — so two instances never interfere.
public struct StorageContainerService: StorageServiceProtocol {
    /// The shared instance every `container://` node forwards to.
    public static let shared: StorageContainerService = Self()

    /// The one scheme this service owns.
    public let scheme: StorageScheme = .container

    /// This instance's per-call configuration.
    private let options: StorageOptionsModel

    /// Create the service. `applicationSupport` overrides the resolved base
    /// directory — tests point it at a temporary directory so they never touch the
    /// user's real Library.
    /// - Parameter applicationSupport: Overrides the resolved base directory.
    public init(applicationSupport: URL? = nil) {
        self.options = StorageOptionsModel(containerRoot: applicationSupport?.path(percentEncoded: false), bundlePath: nil)
    }

    /// Read up to `length` bytes from `offset`.
    /// - Parameters:
    ///   - node: The asset to read.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes to take; `Int64.max` means to the end of the asset.
    /// - Returns: The bytes read.
    public func read(_ node: StorageNode, offset: Int64 = 0, length: Int64 = Int64.max) async throws(StorageError) -> Data {
        try await StorageOperationService.read(node, offset: offset, length: length, options: self.options)
    }

    /// Open a stream over up to `length` bytes from `offset`.
    /// - Parameters:
    ///   - node: The asset to stream.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes to take; `Int64.max` means to the end of the asset.
    /// - Returns: A stream of the asset's bytes.
    public func stream(_ node: StorageNode, offset: Int64 = 0, length: Int64 = Int64.max) -> AsyncThrowingStream<Data, any Error> {
        StorageStreamService.stream(node, offset: offset, length: length, options: self.options)
    }

    /// Begin replacing the asset's contents, staged until `save`.
    ///
    /// The staged contents start empty; `write` and `append` build them and `save`
    /// commits atomically. `close` discards the session.
    /// - Parameters:
    ///   - node: The asset to replace.
    public func open(_ node: StorageNode) async throws(StorageError) {
        try await StorageOperationService.open(node, options: self.options)
    }

    /// End the write session without committing it, leaving the asset untouched.
    /// - Parameters:
    ///   - node: The asset whose session is ended.
    public func close(_ node: StorageNode) {
        StorageOperationService.close(node)
    }

    /// Overwrite bytes at `offset` in an asset that must already exist.
    /// - Parameters:
    ///   - node: The asset to overwrite.
    ///   - data: The bytes to lay down.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes of the body to lay down; `Int64.max` means all of it.
    public func write(_ node: StorageNode, data: Data, offset: Int64 = 0, length: Int64 = Int64.max) async throws(StorageError) {
        try await StorageOperationService.write(node, data: data, offset: offset, length: length, options: self.options)
    }

    /// Drain a streamed body and overwrite bytes at `offset`.
    /// - Parameters:
    ///   - node: The asset to overwrite.
    ///   - stream: The streamed body to lay down.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes of the body to lay down; `Int64.max` means all of it.
    public func write(_ node: StorageNode, stream: AsyncThrowingStream<Data, any Error>, offset: Int64 = 0, length: Int64 = Int64.max) async throws(StorageError) {
        try await StorageOperationService.write(node, data: StorageDrainService.drain(stream), offset: offset, length: length, options: self.options)
    }

    /// Append to the end of an asset that must already exist.
    /// - Parameters:
    ///   - node: The asset to extend.
    ///   - data: The bytes to append.
    public func append(_ node: StorageNode, data: Data) async throws(StorageError) {
        try await StorageOperationService.append(node, data: data, options: self.options)
    }

    /// Drain a streamed body and append it.
    /// - Parameters:
    ///   - node: The asset to extend.
    ///   - stream: The streamed body to append.
    public func append(_ node: StorageNode, stream: AsyncThrowingStream<Data, any Error>) async throws(StorageError) {
        try await StorageOperationService.append(node, data: StorageDrainService.drain(stream), options: self.options)
    }

    /// Shrink the asset to at most `length` bytes. Never extends.
    /// - Parameters:
    ///   - node: The asset to shrink.
    ///   - length: The size to shrink to.
    public func truncate(_ node: StorageNode, length: Int64) async throws(StorageError) {
        try await StorageOperationService.truncate(node, length: length, options: self.options)
    }

    /// Stream every asset under `node`, recursively.
    /// - Parameter node: The directory whose contents are walked.
    /// - Returns: A stream of pages of addresses beneath the node.
    public func enumerate(_ node: StorageNode) -> AsyncThrowingStream<[StorageNode], any Error> {
        StorageEnumerationService.stream(node, options: self.options)
    }

    /// Populate the node's attributes in place.
    /// - Parameter node: The asset whose attributes are filled in.
    public func fetchAttributes(_ node: StorageNode) async throws(StorageError) {
        try await StorageOperationService.fetchAttributes(node, options: self.options)
    }

    /// Remove the asset, failing if it is not there.
    /// - Parameter node: The asset to delete.
    public func remove(_ node: StorageNode) async throws(StorageError) {
        try await StorageOperationService.remove(node, options: self.options)
    }

    /// Commit a staged replacement, or make the asset durable when none is staged.
    /// - Parameter node: The asset to commit or make durable.
    public func save(_ node: StorageNode) async throws(StorageError) {
        try await StorageOperationService.save(node, options: self.options)
    }

    /// Whether anything exists at the address.
    /// - Parameter node: The asset or directory to test for.
    /// - Returns: Whether anything exists at the address.
    public func exists(_ node: StorageNode) async throws(StorageError) -> Bool {
        try await StorageOperationService.exists(node, options: self.options)
    }
}
