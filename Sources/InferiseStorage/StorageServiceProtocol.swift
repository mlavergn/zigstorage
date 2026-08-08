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

    /// Begin replacing the asset's contents, staged until `save`.
    ///
    /// The staged contents start empty; `write` and `append` build them and `save`
    /// commits atomically. `close` discards the session.
    /// - Parameters:
    ///   - node: The asset to replace.
    func open(_ node: StorageNode) async throws(StorageError)

    /// End the write session without committing it, leaving the asset untouched.
    /// - Parameters:
    ///   - node: The asset whose session is ended.
    func close(_ node: StorageNode)

    /// Overwrite bytes at `offset` in an asset that must already exist.
    /// - Parameters:
    ///   - node: The asset to overwrite.
    ///   - data: The bytes to lay down.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes of the body to lay down; `Int64.max` means all of it.
    func write(_ node: StorageNode, data: Data, offset: Int64, length: Int64) async throws(StorageError)

    /// Drain a streamed body and overwrite bytes at `offset`.
    /// - Parameters:
    ///   - node: The asset to overwrite.
    ///   - stream: The streamed body to lay down.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes of the body to lay down; `Int64.max` means all of it.
    func write(_ node: StorageNode, stream: AsyncThrowingStream<Data, any Error>, offset: Int64, length: Int64) async throws(StorageError)

    /// Append to the end of an asset that must already exist.
    /// - Parameters:
    ///   - node: The asset to extend.
    ///   - data: The bytes to append.
    func append(_ node: StorageNode, data: Data) async throws(StorageError)

    /// Drain a streamed body and append it.
    /// - Parameters:
    ///   - node: The asset to extend.
    ///   - stream: The streamed body to append.
    func append(_ node: StorageNode, stream: AsyncThrowingStream<Data, any Error>) async throws(StorageError)

    /// Shrink the asset to at most `length` bytes. Never extends.
    /// - Parameters:
    ///   - node: The asset to shrink.
    ///   - length: The size to shrink to.
    func truncate(_ node: StorageNode, length: Int64) async throws(StorageError)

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

    /// Commit a staged replacement, or make the asset durable when none is staged.
    ///
    /// With a session open this is the commit point, and a reader sees the previous
    /// contents or the new ones and never a partial asset. Otherwise it makes writes
    /// that already landed durable, writing nothing itself. `memory://` and
    /// `bundle://` succeed without doing anything.
    /// - Parameter node: The asset to commit or make durable.
    func save(_ node: StorageNode) async throws(StorageError)

    /// Whether anything exists at the address.
    /// - Parameter node: The asset or directory to test for.
    /// - Returns: Whether anything exists at the address.
    func exists(_ node: StorageNode) async throws(StorageError) -> Bool
}
