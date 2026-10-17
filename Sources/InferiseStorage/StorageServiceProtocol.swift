import Foundation

/// The one interface a storage backend presents.
///
/// The implementations live in the Zig core, so a conformer here is a façade that
/// owns one scheme and forwards. Kept so existing callers that name a service type
/// or accept `any StorageServiceProtocol` compile unchanged.
public protocol StorageServiceProtocol: Sendable {
    /// The one scheme this service owns.
    var scheme: StorageScheme { get }

    /// The configuration every call through this service carries.
    var options: StorageOptionsModel { get }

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

/// Every service's operations, each carrying the service's own configuration.
///
/// One implementation for every conformer rather than five copies: they differ only
/// in the scheme they own and the options they carry. The thirteen requirements are
/// met here, and the operations beyond them are added here too. A node a call hands
/// back — a child, a landing, a resolution — holds no configuration of its own, so
/// it is used through this service again to stay under it.
extension StorageServiceProtocol {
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

    /// Reports whether the asset is present but holds no bytes.
    ///
    /// Throws `.notFound` when nothing is there, keeping "absent" and "empty"
    /// distinct, and populates the node's attributes on the way.
    /// - Parameter node: The asset to test.
    /// - Returns: Whether the asset is present and zero-length.
    public func isEmpty(_ node: StorageNode) async throws(StorageError) -> Bool {
        try await StorageOperationService.isEmpty(node, options: self.options)
    }

    /// Reports the bytes free on the volume holding the address, or nil when unknown.
    /// - Parameter node: The address whose volume to measure.
    /// - Returns: The available bytes, or nil when unknown.
    public func availableSpace(_ node: StorageNode) async throws(StorageError) -> UInt64? {
        try await StorageOperationService.availableSpace(node, options: self.options)
    }

    /// Creates the directory the node addresses, and every missing parent above it.
    /// - Parameters:
    ///   - node: The directory to create.
    ///   - mode: The POSIX mode for the leaf, or nil for the platform default.
    public func createDirectory(_ node: StorageNode, mode: UInt32? = nil) async throws(StorageError) {
        try await StorageOperationService.createDirectory(node, mode: mode, options: self.options)
    }

    /// Removes the directory the node addresses and everything beneath it.
    /// - Parameter node: The directory to remove.
    public func removeTree(_ node: StorageNode) async throws(StorageError) {
        try await StorageOperationService.removeTree(node, options: self.options)
    }

    /// Sets the POSIX mode of the asset or directory the node addresses.
    /// - Parameters:
    ///   - node: The asset or directory whose mode is set.
    ///   - mode: The POSIX mode to apply.
    public func setPermissions(_ node: StorageNode, mode: UInt32) async throws(StorageError) {
        try await StorageOperationService.setPermissions(node, mode: mode, options: self.options)
    }

    /// Lists the immediate children of the directory the node addresses.
    /// - Parameter node: The directory whose children are listed.
    /// - Returns: A node for each immediate child.
    public func list(_ node: StorageNode) async throws(StorageError) -> [StorageNode] {
        try await StorageEnumerationService.list(node, options: self.options)
    }

    /// Moves the asset to `destination`, returning a node at where it landed.
    /// - Parameters:
    ///   - node: The asset to move.
    ///   - destination: Where to move it; a directory address takes it inside.
    /// - Returns: A node at the address the asset landed at.
    public func move(_ node: StorageNode, to destination: StorageNode) async throws(StorageError) -> StorageNode {
        try await StorageOperationService.move(node, destination: destination, options: self.options)
    }

    /// Returns a node at the address's canonical form, every symbolic link followed.
    /// - Parameter node: The address to resolve.
    /// - Returns: A node at the resolved address.
    public func resolved(_ node: StorageNode) async throws(StorageError) -> StorageNode {
        try await StorageOperationService.resolve(node, options: self.options)
    }

    /// Opens the file behind the address as a `FileHandle`, closed when it is released.
    /// - Parameters:
    ///   - node: The file to open.
    ///   - mode: What the handle is for.
    ///   - create: Make the file when it is missing.
    ///   - truncate: Empty the file first; `.write` only.
    /// - Returns: The open handle.
    public func openFile(_ node: StorageNode, mode: StorageOpenMode = .read, create: Bool = false, truncate: Bool = false) throws(StorageError) -> FileHandle {
        try StorageOperationService.openFile(node, mode: mode, create: create, truncate: truncate, options: self.options)
    }
}
