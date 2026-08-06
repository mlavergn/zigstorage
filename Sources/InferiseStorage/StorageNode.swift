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
    /// The asset is never held whole, and the result cannot be torn by a
    /// concurrent writer.
    /// - Parameters:
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes to take; `Int64.max` means to the end of the asset.
    /// - Returns: A stream of the asset's bytes.
    public func stream(offset: Int64 = 0, length: Int64 = Int64.max) -> AsyncThrowingStream<Data, any Error> {
        StorageStreamService.stream(self, offset: offset, length: length, options: .none)
    }

    /// Write `data` as the asset's whole body, replacing whatever was there.
    ///
    /// Overwriting is unconditional. A caller that must not clobber an existing
    /// asset checks `exists()` first.
    /// - Parameters:
    ///   - data: The bytes to store.
    ///   - fsync: When true, the bytes must reach the storage medium before this
    ///     returns; a failed sync throws `.notDurable` and leaves the previous
    ///     contents in place.
    public func create(data: Data, fsync: Bool = false) async throws(StorageError) {
        try await StorageOperationService.create(self, data: data, fsync: fsync, options: .none)
    }

    /// Drain `stream` and write it as the asset's whole body, replacing whatever
    /// was there.
    /// - Parameters:
    ///   - stream: The streamed body to drain.
    ///   - fsync: When true, the bytes must reach the storage medium before this
    ///     returns; a failed sync throws `.notDurable` and leaves the previous
    ///     contents in place.
    public func create(stream: AsyncThrowingStream<Data, any Error>, fsync: Bool = false) async throws(StorageError) {
        let drained: Data = try await Self.drain(stream)
        try await StorageOperationService.create(self, data: drained, fsync: fsync, options: .none)
    }

    /// Overwrite up to `length` bytes at `offset`. The asset must exist and
    /// `offset` must be within it.
    /// - Parameters:
    ///   - data: The bytes to lay down.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes of the body to lay down; `Int64.max` means all of it.
    ///   - fsync: When true, the bytes must reach the storage medium before this
    ///     returns; a failed sync throws `.notDurable`, and unlike `create` the
    ///     overwrite has already happened.
    public func write(data: Data, offset: Int64 = 0, length: Int64 = Int64.max, fsync: Bool = false) async throws(StorageError) {
        try await StorageOperationService.write(self, data: data, offset: offset, length: length, fsync: fsync, options: .none)
    }

    /// Drain `stream` and overwrite up to `length` bytes at `offset`.
    /// - Parameters:
    ///   - stream: The streamed body to lay down.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes of the body to lay down; `Int64.max` means all of it.
    ///   - fsync: When true, the bytes must reach the storage medium before this
    ///     returns; a failed sync throws `.notDurable`, and unlike `create` the
    ///     overwrite has already happened.
    public func write(stream: AsyncThrowingStream<Data, any Error>, offset: Int64 = 0, length: Int64 = Int64.max, fsync: Bool = false) async throws(StorageError) {
        let drained: Data = try await Self.drain(stream)
        try await StorageOperationService.write(self, data: drained, offset: offset, length: length, fsync: fsync, options: .none)
    }

    /// Append to the end of an asset that must already exist.
    /// - Parameters:
    ///   - data: The bytes to append.
    ///   - fsync: When true, the bytes must reach the storage medium before this
    ///     returns; a failed sync throws `.notDurable`, and the append has already
    ///     happened — retrying it would append twice.
    public func append(data: Data, fsync: Bool = false) async throws(StorageError) {
        try await StorageOperationService.append(self, data: data, fsync: fsync, options: .none)
    }

    /// Drain `stream` and append it to an asset that must already exist.
    /// - Parameters:
    ///   - stream: The streamed body to append.
    ///   - fsync: When true, the bytes must reach the storage medium before this
    ///     returns; a failed sync throws `.notDurable`, and the append has already
    ///     happened — retrying it would append twice.
    public func append(stream: AsyncThrowingStream<Data, any Error>, fsync: Bool = false) async throws(StorageError) {
        let drained: Data = try await Self.drain(stream)
        try await StorageOperationService.append(self, data: drained, fsync: fsync, options: .none)
    }

    /// Shrink the asset to at most `length` bytes. Never extends.
    /// - Parameters:
    ///   - length: The size to shrink to.
    ///   - fsync: When true, the new size must reach the storage medium before this
    ///     returns; a failed sync throws `.notDurable`, and the asset has already
    ///     been shrunk.
    public func truncate(length: Int64, fsync: Bool = false) async throws(StorageError) {
        try await StorageOperationService.truncate(self, length: length, fsync: fsync, options: .none)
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

    /// Flush this asset's contents to the storage medium.
    ///
    /// Writes nothing; it makes writes that already landed durable, so a caller
    /// that batched several `fsync: false` writes pays one device round trip
    /// here instead of one per call. `memory://` and `bundle://` succeed without
    /// doing anything, since neither can hold a pending write.
    public func sync() async throws(StorageError) {
        try await StorageOperationService.sync(self, options: .none)
    }

    /// Whether anything exists at this address.
    /// - Returns: Whether anything exists at the address.
    public func exists() async throws(StorageError) -> Bool {
        try await StorageOperationService.exists(self, options: .none)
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
