import CInferiseStorage
import Foundation
import UniformTypeIdentifiers

/// The star of the API: a URL you operate on directly.
///
/// The URL locates the resource; the Zig core resolves the backend that owns its
/// scheme and does the work. A reference type, so `fetchAttributes()` populates
/// this instance in place.
///
/// Construction validates only that a scheme is present — an address no backend
/// owns constructs fine and is rejected on first use.
public final class StorageNode: Hashable, @unchecked Sendable, CustomStringConvertible {
    /// The wrapped URL — the resource location and this value's whole identity.
    public let url: URL

    /// Size in bytes, once known.
    public var size: Int64?
    /// MIME content type — set by the caller, or inferred from the path extension.
    public var contentType: String?
    /// Opaque entity tag for change detection.
    public var etag: String?
    /// Creation timestamp. Always nil for `file://`: the platform stat the core
    /// uses carries no creation time, a documented divergence.
    public var created: Date?
    /// Last-modified timestamp.
    public var modified: Date?
    /// Owning account or username, where the backend records one.
    public var owner: String?

    /// The Zig-side address this node wraps.
    let handle: OpaquePointer

    /// Backend-routing scheme string — e.g. `file`, `memory`.
    public var scheme: String {
        self.url.scheme ?? ""
    }

    /// Container within the scheme. Nil for an empty authority.
    public var host: String? {
        self.url.host()
    }

    /// Key within the container, without a leading slash.
    public var path: String {
        let raw: String = self.url.path(percentEncoded: false)
        return raw.hasPrefix("/") ? String(raw.dropFirst()) : raw
    }

    /// Whether this address denotes a directory rather than an asset.
    public var isDirectory: Bool {
        self.path.hasSuffix("/")
    }

    /// Content type derived from the path extension.
    public var inferredContentType: String {
        UTType(filenameExtension: self.url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }

    /// The address in string form.
    public var description: String {
        self.url.absoluteString
    }

    /// Address `url`. Throws when the URL is malformed or carries no scheme.
    /// - Parameter url: The URL to address.
    public init(_ url: URL) throws(StorageError) {
        StorageRuntimeService.activate()
        guard let handle = inferise_storage_node_create(url.absoluteString) else {
            throw StorageError.invalidURL
        }
        self.url = url
        self.handle = handle
    }

    deinit {
        inferise_storage_node_free(handle)
    }

    /// Two nodes are equal when they address the same URL.
    public static func == (lhs: StorageNode, rhs: StorageNode) -> Bool {
        lhs.url == rhs.url
    }

    /// Hash on the URL — the whole identity.
    /// - Parameter into: The hasher to feed.
    public func hash(into hasher: inout Hasher) {
        hasher.combine(self.url)
    }

    /// Read up to `length` bytes from `offset` (defaults: the whole asset).
    /// - Parameters:
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes to take; `Int64.max` means to the end of the asset.
    /// - Returns: The bytes read.
    public func read(offset: Int64 = 0, length: Int64 = Int64.max) async throws(StorageError) -> Data {
        try await StorageOperationService.read(self, offset: offset, length: length, options: .none)
    }

    /// Stream up to `length` bytes from `offset`.
    ///
    /// The asset is never held whole. The transfer cannot observe a session commit
    /// half-applied — it yields the contents from before the commit or the ones
    /// from after it — but on disk it is not isolated from `write`, `append`, or
    /// `truncate`, which can land partway through.
    /// - Parameters:
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes to take; `Int64.max` means to the end of the asset.
    /// - Returns: A stream of the asset's bytes.
    public func stream(offset: Int64 = 0, length: Int64 = Int64.max) -> AsyncThrowingStream<Data, any Error> {
        StorageStreamService.stream(self, offset: offset, length: length, options: .none)
    }

    /// Begin replacing this asset's contents, staged until `save()`.
    ///
    /// The staged contents start empty: this is a replacement, not an edit of what
    /// is already there, and the asset need not exist. `write` and `append` build
    /// the new contents while the session is open, `read` keeps returning the
    /// previous ones, and `save()` commits — atomically, so a reader sees the old
    /// contents or the new ones and never a partial asset.
    ///
    /// `close()` discards the session, as does releasing the node. Overwriting is
    /// unconditional: a caller that must not clobber an existing asset checks
    /// `exists()` first.
    public func open() async throws(StorageError) {
        try await StorageOperationService.open(self, options: .none)
    }

    /// End the write session without committing it, leaving the asset untouched.
    ///
    /// The counterpart to `save()`, and not an error path: closing a session a
    /// caller decided not to keep is ordinary. Whatever was staged is discarded —
    /// nothing here can overwrite the asset. Does nothing when no session is open,
    /// so it is safe to call unconditionally.
    ///
    /// Synchronous, and blocks until any operation still running on this node
    /// finishes, so that it cannot discard the staged contents from under one. Not
    /// somewhere to call from a thread you need responsive while a large staged
    /// append is in flight.
    public func close() {
        StorageOperationService.close(self)
    }

    /// Whether a replacement is staged and awaiting `save()`.
    public var isOpen: Bool {
        StorageOperationService.isOpen(self)
    }

    /// Replace this asset's whole body with `data`, atomically.
    ///
    /// A reader sees the previous contents or the new ones and never a partial
    /// asset. The asset need not already exist, and is left untouched if the
    /// replacement fails part-way through.
    /// - Parameters:
    ///   - data: The bytes to store.
    public func replace(data: Data) async throws(StorageError) {
        try await self.open()
        do {
            try await self.append(data: data)
            try await self.save()
        } catch {
            self.close()
            throw error
        }
    }

    /// Replace this asset's whole body with everything `stream` yields, atomically.
    ///
    /// Each chunk is appended as it arrives, so the body is never held whole — an
    /// asset larger than memory can be stored this way. Nothing is visible to a
    /// reader until the stream ends and the session commits.
    /// - Parameters:
    ///   - stream: The streamed body to store.
    public func replace(stream: AsyncThrowingStream<Data, any Error>) async throws(StorageError) {
        try await self.open()
        do {
            for try await chunk: Data in stream {
                try await self.append(data: chunk)
            }
            try await self.save()
        } catch let error as StorageError {
            self.close()
            throw error
        } catch {
            self.close()
            throw StorageError.permanent
        }
    }

    /// Overwrite up to `length` bytes at `offset`. The asset must exist and
    /// `offset` must be within it.
    /// - Parameters:
    ///   - data: The bytes to lay down.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes of the body to lay down; `Int64.max` means all of it.
    public func write(data: Data, offset: Int64 = 0, length: Int64 = Int64.max) async throws(StorageError) {
        try await StorageOperationService.write(self, data: data, offset: offset, length: length, options: .none)
    }

    /// Drain `stream` and overwrite up to `length` bytes at `offset`.
    /// - Parameters:
    ///   - stream: The streamed body to lay down.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes of the body to lay down; `Int64.max` means all of it.
    public func write(stream: AsyncThrowingStream<Data, any Error>, offset: Int64 = 0, length: Int64 = Int64.max) async throws(StorageError) {
        let drained: Data = try await Self.drain(stream)
        try await StorageOperationService.write(self, data: drained, offset: offset, length: length, options: .none)
    }

    /// Append to the end of an asset that must already exist.
    /// - Parameters:
    ///   - data: The bytes to append.
    public func append(data: Data) async throws(StorageError) {
        try await StorageOperationService.append(self, data: data, options: .none)
    }

    /// Drain `stream` and append it to an asset that must already exist.
    /// - Parameters:
    ///   - stream: The streamed body to append.
    public func append(stream: AsyncThrowingStream<Data, any Error>) async throws(StorageError) {
        let drained: Data = try await Self.drain(stream)
        try await StorageOperationService.append(self, data: drained, options: .none)
    }

    /// Shrink the asset to at most `length` bytes. Never extends.
    /// - Parameters:
    ///   - length: The size to shrink to.
    public func truncate(length: Int64) async throws(StorageError) {
        try await StorageOperationService.truncate(self, length: length, options: .none)
    }

    /// Stream every asset under this address, recursively.
    /// - Returns: A stream of pages of addresses beneath the node.
    public func enumerate() -> AsyncThrowingStream<[StorageNode], any Error> {
        StorageEnumerationService.stream(self, options: .none)
    }

    /// Populate this node's attributes in place.
    public func fetchAttributes() async throws(StorageError) {
        try await StorageOperationService.fetchAttributes(self, options: .none)
    }

    /// Delete the asset, failing if it is not there.
    public func remove() async throws(StorageError) {
        try await StorageOperationService.remove(self, options: .none)
    }

    /// Commit a staged replacement, or make this asset durable when none is staged.
    ///
    /// With a session open this is the commit point: the staged contents are made
    /// durable and swapped in atomically, so a reader sees the previous contents or
    /// the new ones and never a partial asset. The session ends either way.
    ///
    /// With no session open it makes writes that already landed durable — how
    /// `write`, `append`, and `truncate` are made to survive a crash — and batching
    /// several under one call pays a single device round trip. `memory://` and
    /// `bundle://` succeed without doing anything, since neither can hold a pending
    /// write.
    public func save() async throws(StorageError) {
        try await StorageOperationService.save(self, options: .none)
    }

    /// Whether anything exists at this address.
    /// - Returns: Whether anything exists at the address.
    public func exists() async throws(StorageError) -> Bool {
        try await StorageOperationService.exists(self, options: .none)
    }

    /// Whether the asset is present but holds no bytes.
    ///
    /// The question `exists()` cannot answer: a zero-length asset exists, so a
    /// caller deciding whether there is anything to read needs this rather than
    /// that. Throws `.notFound` when nothing is there, which keeps "absent" and
    /// "empty" distinct instead of collapsing both to true.
    ///
    /// Populates this instance's attributes on the way, since the size is what
    /// answers the question.
    /// - Returns: Whether the asset is present and zero-length.
    public func isEmpty() async throws(StorageError) -> Bool {
        try await self.fetchAttributes()
        return (self.size ?? 0) == 0
    }

    /// Copy the core's current attribute view onto this instance.
    func reloadAttributes() {
        var attributes: inferise_storage_attributes = inferise_storage_attributes()
        guard inferise_storage_node_attributes(self.handle, &attributes) == INFERISE_STORAGE_OK else { return }

        self.size = attributes.has_size ? Int64(bitPattern: attributes.size) : nil
        self.created = attributes.has_created ? Date(timeIntervalSince1970: TimeInterval(attributes.created)) : nil
        self.modified = attributes.has_modified ? Date(timeIntervalSince1970: TimeInterval(attributes.modified)) : nil
        self.contentType = attributes.content_type.map { String(cString: $0) }
        self.etag = attributes.etag.map { String(cString: $0) }
        self.owner = attributes.owner.map { String(cString: $0) }
    }

    /// Collect every chunk of a stream into one buffer.
    /// - Parameter stream: The streamed body to collect.
    /// - Returns: Every chunk of the stream, concatenated.
    private static func drain(_ stream: AsyncThrowingStream<Data, any Error>) async throws(StorageError) -> Data {
        var data: Data = Data()
        do {
            for try await chunk in stream {
                data.append(chunk)
            }
        } catch {
            throw StorageError.permanent
        }
        return data
    }
}
