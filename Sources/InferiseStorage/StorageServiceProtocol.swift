import Foundation

/// The one interface a storage backend presents.
///
/// The implementations live in the Zig core, so a conformer here is a façade that
/// owns one scheme and forwards. Kept so existing callers that name a service type
/// or accept `any StorageServiceProtocol` compile unchanged.
public protocol StorageServiceProtocol: Sendable {
    /// The one scheme this service owns.
    var scheme: StorageScheme { get }

    /// Read up to `length` bytes from `offset`.
    /// - Parameters:
    ///   - node: The asset to read.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes to take; `Int64.max` means to the end of the asset.
    /// - Returns: The bytes read.
    func read(_ node: StorageNode, offset: Int64, length: Int64) async throws(StorageError) -> Data

    /// Open a stream over up to `length` bytes from `offset`.
    /// - Parameters:
    ///   - node: The asset to stream.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes to take; `Int64.max` means to the end of the asset.
    /// - Returns: A stream of the asset's bytes.
    func stream(_ node: StorageNode, offset: Int64, length: Int64) -> AsyncThrowingStream<Data, any Error>

    /// Write `data` as the asset's whole body, replacing whatever was there.
    ///
    /// Overwriting is unconditional. A caller that must not clobber an existing
    /// asset calls `exists` first.
    /// - Parameters:
    ///   - node: The asset to write.
    ///   - data: The bytes to store.
    ///   - fsync: When true, the bytes must reach the storage medium before this
    ///     returns; a failed sync throws `.notDurable` and leaves the previous
    ///     contents in place.
    func create(_ node: StorageNode, data: Data, fsync: Bool) async throws(StorageError)

    /// Drain a streamed body and write it as the asset's whole body, replacing
    /// whatever was there.
    /// - Parameters:
    ///   - node: The asset to write.
    ///   - stream: The streamed body to drain.
    ///   - fsync: When true, the bytes must reach the storage medium before this
    ///     returns; a failed sync throws `.notDurable` and leaves the previous
    ///     contents in place.
    func create(_ node: StorageNode, stream: AsyncThrowingStream<Data, any Error>, fsync: Bool) async throws(StorageError)

    /// Overwrite bytes at `offset` in an asset that must already exist.
    /// - Parameters:
    ///   - node: The asset to overwrite.
    ///   - data: The bytes to lay down.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes of the body to lay down; `Int64.max` means all of it.
    ///   - fsync: When true, the change must reach the storage medium before this
    ///     returns; a failed sync throws `.notDurable`, and the change has already
    ///     happened.
    func write(_ node: StorageNode, data: Data, offset: Int64, length: Int64, fsync: Bool) async throws(StorageError)

    /// Drain a streamed body and overwrite bytes at `offset`.
    /// - Parameters:
    ///   - node: The asset to overwrite.
    ///   - stream: The streamed body to lay down.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes of the body to lay down; `Int64.max` means all of it.
    ///   - fsync: When true, the change must reach the storage medium before this
    ///     returns; a failed sync throws `.notDurable`, and the change has already
    ///     happened.
    func write(_ node: StorageNode, stream: AsyncThrowingStream<Data, any Error>, offset: Int64, length: Int64, fsync: Bool) async throws(StorageError)

    /// Append to the end of an asset that must already exist.
    /// - Parameters:
    ///   - node: The asset to extend.
    ///   - data: The bytes to append.
    ///   - fsync: When true, the change must reach the storage medium before this
    ///     returns; a failed sync throws `.notDurable`, and the change has already
    ///     happened.
    func append(_ node: StorageNode, data: Data, fsync: Bool) async throws(StorageError)

    /// Drain a streamed body and append it.
    /// - Parameters:
    ///   - node: The asset to extend.
    ///   - stream: The streamed body to append.
    ///   - fsync: When true, the change must reach the storage medium before this
    ///     returns; a failed sync throws `.notDurable`, and the change has already
    ///     happened.
    func append(_ node: StorageNode, stream: AsyncThrowingStream<Data, any Error>, fsync: Bool) async throws(StorageError)

    /// Shrink the asset to at most `length` bytes. Never extends.
    /// - Parameters:
    ///   - node: The asset to shrink.
    ///   - length: The size to shrink to.
    ///   - fsync: When true, the change must reach the storage medium before this
    ///     returns; a failed sync throws `.notDurable`, and the change has already
    ///     happened.
    func truncate(_ node: StorageNode, length: Int64, fsync: Bool) async throws(StorageError)

    /// Stream every asset under `node`, recursively.
    /// - Parameter node: The directory whose contents are walked.
    /// - Returns: A stream of pages of addresses beneath the node.
    func enumerate(_ node: StorageNode) -> AsyncThrowingStream<[StorageNode], any Error>

    /// Populate the node's attributes in place.
    /// - Parameter node: The asset whose attributes are filled in.
    func fetchAttributes(_ node: StorageNode) async throws(StorageError)

    /// Remove the asset, failing if it is not there.
    /// - Parameter node: The asset to delete.
    func remove(_ node: StorageNode) async throws(StorageError)

    /// Flush an asset's contents to the storage medium.
    ///
    /// Writes nothing; makes writes that already landed durable. `memory://` and
    /// `bundle://` succeed without doing anything.
    /// - Parameter node: The asset to flush.
    func sync(_ node: StorageNode) async throws(StorageError)

    /// Whether anything exists at the address.
    /// - Parameter node: The asset or directory to test for.
    /// - Returns: Whether anything exists at the address.
    func exists(_ node: StorageNode) async throws(StorageError) -> Bool
}
