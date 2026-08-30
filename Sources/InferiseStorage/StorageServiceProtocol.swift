import Foundation

/// The one interface a storage backend presents.
///
/// The implementations live in the Zig core, so a conformer here is a façade that
/// owns one scheme and forwards. Kept so existing callers that name a service type
/// or accept `any StorageServiceProtocol` compile unchanged.
public protocol StorageServiceProtocol: Sendable {
    /// The one scheme this service owns.
    var scheme: StorageScheme { get }

    /// Reads up to `length` bytes from `offset`.
    ///
    /// The read that materialises: the bytes arrive as one `Data`, which is what a
    /// caller wants for anything it will hold anyway. Use `stream` when it will not.
    /// - Parameters:
    ///   - node: The asset to read.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes to take; `Int64.max` means to the end of the asset.
    /// - Returns: The bytes read.
    func read(_ node: StorageNode, offset: Int64, length: Int64) async throws(StorageError) -> Data

    /// Opens a stream over up to `length` bytes from `offset`.
    ///
    /// The read that never holds the asset whole, so one larger than memory can still
    /// be consumed.
    /// - Parameters:
    ///   - node: The asset to stream.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes to take; `Int64.max` means to the end of the asset.
    /// - Returns: A stream of the asset's bytes.
    func stream(_ node: StorageNode, offset: Int64, length: Int64) -> AsyncThrowingStream<Data, any Error>

    /// Begins replacing the asset's contents, staged until `save`.
    ///
    /// The staged contents start empty; `write` and `append` build them and `save`
    /// commits atomically. `close` discards the session.
    /// - Parameters:
    ///   - node: The asset to replace.
    func open(_ node: StorageNode) async throws(StorageError)

    /// Ends the write session without committing it, leaving the asset untouched.
    ///
    /// The counterpart to `save`, and not an error path: abandoning a replacement is
    /// ordinary. It is the one terminator that cannot touch the asset.
    /// - Parameters:
    ///   - node: The asset whose session is ended.
    func close(_ node: StorageNode)

    /// Overwrites bytes at `offset` in an asset that must already exist.
    ///
    /// Edits in place rather than staging a replacement, so a caller changing part of
    /// a large asset does not rewrite the rest of it.
    /// - Parameters:
    ///   - node: The asset to overwrite.
    ///   - data: The bytes to lay down.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes of the body to lay down; `Int64.max` means all of it.
    func write(_ node: StorageNode, data: Data, offset: Int64, length: Int64) async throws(StorageError)

    /// Drains a streamed body and overwrites bytes at `offset`.
    ///
    /// Exists because the C surface takes a buffer: a streamed body has to be
    /// collected before an in-place write can lay it down.
    /// - Parameters:
    ///   - node: The asset to overwrite.
    ///   - stream: The streamed body to lay down.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes of the body to lay down; `Int64.max` means all of it.
    func write(_ node: StorageNode, stream: AsyncThrowingStream<Data, any Error>, offset: Int64, length: Int64) async throws(StorageError)

    /// Appends to the end of an asset that must already exist.
    ///
    /// Extends without reading what is already stored, and inside a session it is how
    /// a body is built a piece at a time.
    /// - Parameters:
    ///   - node: The asset to extend.
    ///   - data: The bytes to append.
    func append(_ node: StorageNode, data: Data) async throws(StorageError)

    /// Drains a streamed body and appends it.
    ///
    /// Exists because the C surface takes a buffer. Prefer `replace(stream:)` for a
    /// whole body, which appends each chunk as it arrives instead.
    /// - Parameters:
    ///   - node: The asset to extend.
    ///   - stream: The streamed body to append.
    func append(_ node: StorageNode, stream: AsyncThrowingStream<Data, any Error>) async throws(StorageError)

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
    func truncate(_ node: StorageNode, length: Int64) async throws(StorageError)

    /// Streams every asset under `node`, recursively.
    ///
    /// Pages rather than one array, because a disk walk recurses and the result has no
    /// bound.
    /// - Parameter node: The directory whose contents are walked.
    /// - Returns: A stream of pages of addresses beneath the node.
    func enumerate(_ node: StorageNode) -> AsyncThrowingStream<[StorageNode], any Error>

    /// Populates the node's attributes in place.
    ///
    /// Size, type, and timestamps without reading the bytes, which is the whole reason
    /// to ask. In place rather than returning a value, matching the node's
    /// reference semantics.
    /// - Parameter node: The asset whose attributes are filled in.
    func fetchAttributes(_ node: StorageNode) async throws(StorageError)

    /// Removes the asset, failing if it is not there.
    ///
    /// Failing rather than succeeding silently tells a caller deleting something it
    /// believed existed that it did not.
    /// - Parameter node: The asset to delete.
    func remove(_ node: StorageNode) async throws(StorageError)

    /// Commits a staged replacement, or makes the asset durable when none is staged.
    ///
    /// With a session open this is the commit point, and a reader sees the previous
    /// contents or the new ones and never a partial asset. Otherwise it makes writes
    /// that already landed durable, writing nothing itself. `memory://` and
    /// `bundle://` succeed without doing anything.
    /// - Parameter node: The asset to commit or make durable.
    func save(_ node: StorageNode) async throws(StorageError)

    /// Reports whether anything exists at the address.
    ///
    /// Presence without moving bytes. A zero-length asset exists, so a caller asking
    /// whether there is anything to read wants `isEmpty`.
    /// - Parameter node: The asset or directory to test for.
    /// - Returns: Whether anything exists at the address.
    func exists(_ node: StorageNode) async throws(StorageError) -> Bool
}
