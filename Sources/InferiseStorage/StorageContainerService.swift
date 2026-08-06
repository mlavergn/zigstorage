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

    /// Write `data` as the asset's whole body, replacing whatever was there.
    /// - Parameters:
    ///   - node: The asset to write.
    ///   - data: The bytes to store.
    ///   - fsync: When true, the bytes must reach the storage medium before this
    ///     returns; a failed sync throws `.notDurable` and leaves the previous
    ///     contents in place.
    public func create(_ node: StorageNode, data: Data, fsync: Bool = false) async throws(StorageError) {
        try await StorageOperationService.create(node, data: data, fsync: fsync, options: self.options)
    }

    /// Drain a streamed body and write it as the asset's whole body, replacing
    /// whatever was there.
    /// - Parameters:
    ///   - node: The asset to write.
    ///   - stream: The streamed body to drain.
    ///   - fsync: When true, the bytes must reach the storage medium before this
    ///     returns; a failed sync throws `.notDurable` and leaves the previous
    ///     contents in place.
    public func create(_ node: StorageNode, stream: AsyncThrowingStream<Data, any Error>, fsync: Bool = false) async throws(StorageError) {
        try await StorageOperationService.create(node, data: StorageDrainService.drain(stream), fsync: fsync, options: self.options)
    }

    /// Overwrite bytes at `offset` in an asset that must already exist.
    /// - Parameters:
    ///   - node: The asset to overwrite.
    ///   - data: The bytes to lay down.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes of the body to lay down; `Int64.max` means all of it.
    ///   - fsync: When true, the change must reach the storage medium before this
    ///     returns; a failed sync throws `.notDurable`, and the change has already
    ///     happened.
    public func write(_ node: StorageNode, data: Data, offset: Int64 = 0, length: Int64 = Int64.max, fsync: Bool = false) async throws(StorageError) {
        try await StorageOperationService.write(node, data: data, offset: offset, length: length, fsync: fsync, options: self.options)
    }

    /// Drain a streamed body and overwrite bytes at `offset`.
    /// - Parameters:
    ///   - node: The asset to overwrite.
    ///   - stream: The streamed body to lay down.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes of the body to lay down; `Int64.max` means all of it.
    ///   - fsync: When true, the change must reach the storage medium before this
    ///     returns; a failed sync throws `.notDurable`, and the change has already
    ///     happened.
    public func write(_ node: StorageNode, stream: AsyncThrowingStream<Data, any Error>, offset: Int64 = 0, length: Int64 = Int64.max, fsync: Bool = false) async throws(StorageError) {
        try await StorageOperationService.write(node, data: StorageDrainService.drain(stream), offset: offset, length: length, fsync: fsync, options: self.options)
    }

    /// Append to the end of an asset that must already exist.
    /// - Parameters:
    ///   - node: The asset to extend.
    ///   - data: The bytes to append.
    ///   - fsync: When true, the change must reach the storage medium before this
    ///     returns; a failed sync throws `.notDurable`, and the change has already
    ///     happened.
    public func append(_ node: StorageNode, data: Data, fsync: Bool = false) async throws(StorageError) {
        try await StorageOperationService.append(node, data: data, fsync: fsync, options: self.options)
    }

    /// Drain a streamed body and append it.
    /// - Parameters:
    ///   - node: The asset to extend.
    ///   - stream: The streamed body to append.
    ///   - fsync: When true, the change must reach the storage medium before this
    ///     returns; a failed sync throws `.notDurable`, and the change has already
    ///     happened.
    public func append(_ node: StorageNode, stream: AsyncThrowingStream<Data, any Error>, fsync: Bool = false) async throws(StorageError) {
        try await StorageOperationService.append(node, data: StorageDrainService.drain(stream), fsync: fsync, options: self.options)
    }

    /// Shrink the asset to at most `length` bytes. Never extends.
    /// - Parameters:
    ///   - node: The asset to shrink.
    ///   - length: The size to shrink to.
    ///   - fsync: When true, the change must reach the storage medium before this
    ///     returns; a failed sync throws `.notDurable`, and the change has already
    ///     happened.
    public func truncate(_ node: StorageNode, length: Int64, fsync: Bool = false) async throws(StorageError) {
        try await StorageOperationService.truncate(node, length: length, fsync: fsync, options: self.options)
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

    /// Flush an asset's contents to the storage medium.
    /// - Parameter node: The asset to flush.
    public func sync(_ node: StorageNode) async throws(StorageError) {
        try await StorageOperationService.sync(node, options: self.options)
    }

    /// Whether anything exists at the address.
    /// - Parameter node: The asset or directory to test for.
    /// - Returns: Whether anything exists at the address.
    public func exists(_ node: StorageNode) async throws(StorageError) -> Bool {
        try await StorageOperationService.exists(node, options: self.options)
    }
}
