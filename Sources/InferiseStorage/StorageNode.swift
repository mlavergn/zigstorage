import CInferiseStorage
import Foundation

/// The star of the API: a URL you operate on directly.
///
/// The URL locates the resource; the Zig core resolves the backend that owns its
/// scheme and does the work. A reference type, so `fetchAttributes()` populates
/// this instance in place.
///
/// **Every part of the address comes from the core.** Nothing here parses a URL,
/// compares one, or infers a type — the answers are the Zig library's, so the two
/// layers cannot disagree about what an address means or which addresses are the
/// same. The address is canonicalised at construction, so `url` may differ from
/// the one passed in: escapes are normalised, an unroutable scheme becomes
/// `file`, and an empty authority becomes `localhost`. Construction fails only on
/// a malformed percent escape.
public final class StorageNode: Hashable, @unchecked Sendable, CustomStringConvertible {
    /// The canonical URL — the resource location and this value's whole identity.
    ///
    /// The spelling to store or pass on. Not necessarily the one handed to `init`.
    public let url: URL

    /// Size in bytes, once known.
    @StorageGuardedModel public var size: Int64?
    /// MIME content type — set by the caller, or inferred from the path extension.
    @StorageGuardedModel public var contentType: String?
    /// Opaque entity tag for change detection.
    @StorageGuardedModel public var etag: String?
    /// Creation timestamp. Always nil for `file://`: the platform stat the core
    /// uses carries no creation time, a documented divergence.
    @StorageGuardedModel public var created: Date?
    /// Last-modified timestamp.
    @StorageGuardedModel public var modified: Date?
    /// Owning account or username, where the backend records one.
    @StorageGuardedModel public var owner: String?

    /// The Zig-side address this node wraps.
    let handle: OpaquePointer

    /// Backend-routing scheme string — e.g. `file`, `memory`. Never empty: an
    /// address naming no routable scheme is a `file` address.
    public var scheme: String {
        StorageTextService.text(inferise_storage_node_scheme, self.handle)
    }

    /// Container within the scheme. Never empty: an address carrying no authority
    /// takes the default.
    public var host: String {
        StorageTextService.text(inferise_storage_node_host, self.handle)
    }

    /// The port the address named, never a scheme default; nil when it named none.
    public var port: Int? {
        var value: UInt16 = 0
        return inferise_storage_node_port(self.handle, &value) ? Int(value) : nil
    }

    /// The query exactly as written, without its leading `?`; nil when there is none.
    public var query: String? {
        var length: Int = 0
        guard let bytes = inferise_storage_node_query(self.handle, &length) else { return nil }
        return StorageTextService.copy(bytes, length: length)
    }

    /// Key within the container, decoded and without a leading slash.
    public var path: String {
        StorageTextService.text(inferise_storage_node_path, self.handle)
    }

    /// Whether this address denotes a directory rather than an asset.
    public var isDirectory: Bool {
        inferise_storage_node_is_directory(self.handle)
    }

    /// Content type derived from the path extension.
    public var inferredContentType: String {
        StorageTextService.text(inferise_storage_node_inferred_content_type, self.handle)
    }

    /// The address with every escape decoded, for display.
    ///
    /// **Not an address to pass back in.** Decoding is lossy for the characters
    /// that delimit a URL, so a decoded address can name a different asset when
    /// re-parsed. Use `url` for anything but display.
    public var absoluteString: String {
        StorageTextService.text(inferise_storage_node_absolute_string, self.handle)
    }

    /// The address in string form, decoded.
    public var description: String {
        self.absoluteString
    }

    /// Addresses `url`, activating the core if it is not already running.
    ///
    /// The address is canonicalised rather than kept verbatim, so `self.url` may differ
    /// from `url` — that canonical spelling, not the caller's, is the one to store and
    /// pass back. Identity comes from the core rather than from Foundation, so two
    /// spellings of one address are one node. Throws `.invalidURL` when the URL cannot
    /// be represented: a malformed percent escape, userinfo, a fragment, or a port or
    /// query on a local scheme; `.invalidState` when the core could not start.
    ///
    /// - Parameter url: The URL to address.
    public convenience init(_ url: URL) throws(StorageError) {
        try self.init { inferise_storage_node_create(url.absoluteString) }
    }

    /// Addresses a filesystem path, activating the core if it is not already running.
    ///
    /// Unlike `init(_:)`, a `%` is part of a name and a relative path starts at the
    /// current directory; a trailing separator addresses a directory. Throws
    /// `.invalidURL` for an empty path, `.invalidState` when the core could not start.
    ///
    /// - Parameter path: The filesystem path, absolute or relative.
    public convenience init(path: String) throws(StorageError) {
        try self.init { inferise_storage_node_create_path(path) }
    }

    /// Starts the core, makes a handle, and reads its address back.
    ///
    /// Started first because an idle core makes no node at all, which would otherwise
    /// read as an address it could not represent. Read back rather than kept: the core
    /// canonicalised it, and a Swift copy of the caller's spelling would disagree.
    /// - Parameter create: Makes the handle, or answers nil when the address is refused.
    private init(_ create: () -> OpaquePointer?) throws(StorageError) {
        guard StorageRuntimeService.activate() else { throw StorageError.invalidState }
        guard let handle = create() else { throw StorageError.invalidURL }
        guard let canonical = URL(string: StorageTextService.text(inferise_storage_node_url, handle)) else {
            inferise_storage_node_free(handle)
            throw StorageError.invalidURL
        }
        self.handle = handle
        self.url = canonical
    }

    /// Release the core-side address this node wraps.
    ///
    /// The handle is this type's only owned resource, and releasing it discards
    /// any session the node still had open — a staged replacement was never
    /// promised to anyone. Safe whether or not the library is still initialised:
    /// the core keeps its allocator alive past `shutDown()` precisely so a handle
    /// outliving it can still be freed rather than stranded.
    deinit {
        inferise_storage_node_free(handle)
    }

    /// Two nodes are equal when they address the same asset.
    ///
    /// The core answers, so two spellings of one address are equal here exactly
    /// when they are equal to every operation.
    public static func == (lhs: StorageNode, rhs: StorageNode) -> Bool {
        inferise_storage_node_equals(lhs.handle, rhs.handle)
    }

    /// Hashes the identity through the core, so it agrees with `==`.
    ///
    /// Forwarded rather than computed here, so a `Set` or dictionary key can never
    /// disagree with the library about which addresses are the same.
    /// - Parameter into: The hasher to feed.
    public func hash(into hasher: inout Hasher) {
        hasher.combine(inferise_storage_node_hash(self.handle))
    }

    /// Reads up to `length` bytes from `offset` (defaults: the whole asset).
    ///
    /// The read that materialises. Use `stream()` for a body you will not hold.
    /// - Parameters:
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes to take; `Int64.max` means to the end of the asset.
    /// - Returns: The bytes read.
    public func read(offset: Int64 = 0, length: Int64 = Int64.max) async throws(StorageError) -> Data {
        try await StorageOperationService.read(self, offset: offset, length: length, options: .none)
    }

    /// Streams up to `length` bytes from `offset`.
    ///
    /// The asset is never held whole. The transfer cannot observe a session commit
    /// half-applied — it yields the contents from before the commit or from after it —
    /// but on disk it is not isolated from `write`, `append`, or `truncate`, which can
    /// land partway through.
    /// - Parameters:
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes to take; `Int64.max` means to the end of the asset.
    /// - Returns: A stream of the asset's bytes.
    public func stream(offset: Int64 = 0, length: Int64 = Int64.max) -> AsyncThrowingStream<Data, any Error> {
        StorageStreamService.stream(self, offset: offset, length: length, options: .none)
    }

    /// Begins replacing this asset's contents, staged until `save()`.
    ///
    /// The staged contents start empty: this is a replacement, not an edit of what is
    /// already there, and the asset need not exist. `write` and `append` build the new
    /// contents while the session is open, `read` keeps returning the previous ones,
    /// and `save()` commits atomically, so a reader sees the old contents or the new
    /// ones and never a partial asset. `close()` discards the session, as does
    /// releasing the node; overwriting is unconditional, so a caller that must not
    /// clobber an existing asset checks `exists()` first.
    public func open() async throws(StorageError) {
        try await StorageOperationService.open(self, options: .none)
    }

    /// Ends the write session without committing it, leaving the asset untouched.
    ///
    /// The counterpart to `save()`, and not an error path: closing a session a caller
    /// decided not to keep is ordinary. Whatever was staged is discarded — nothing here
    /// can overwrite the asset — and it does nothing when no session is open, so it is
    /// safe to call unconditionally. Synchronous, and blocks until any operation still
    /// running on this node finishes, so it cannot discard the staged contents from
    /// under one: not somewhere to call from a thread you need responsive while a large
    /// staged append is in flight.
    public func close() {
        StorageOperationService.close(self)
    }

    /// Whether a replacement is staged and awaiting `save()`.
    public var isOpen: Bool {
        StorageOperationService.isOpen(self)
    }

    /// Replaces this asset's whole body with `data`, atomically.
    ///
    /// A reader sees the previous contents or the new ones and never a partial asset.
    /// The asset need not already exist, and is left untouched if the replacement
    /// fails part-way through.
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

    /// Replaces this asset's whole body with everything `stream` yields, atomically.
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

    /// Overwrites up to `length` bytes at `offset`.
    ///
    /// The asset must exist and `offset` must be within it: a write never creates, and
    /// one starting past the end throws rather than leaving a sparse hole. Edits in
    /// place, so it is neither atomic nor durable on its own, and `save()` is what
    /// makes it survive a crash. Inside a session the same call stages instead.
    ///
    /// - Parameters:
    ///   - data: The bytes to lay down.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes of the body to lay down; `Int64.max` means all of it.
    public func write(data: Data, offset: Int64 = 0, length: Int64 = Int64.max) async throws(StorageError) {
        try await StorageOperationService.write(self, data: data, offset: offset, length: length, options: .none)
    }

    /// Drains `stream` and overwrites up to `length` bytes at `offset`.
    ///
    /// Exists because an in-place write needs the bytes in hand; the streamed body
    /// is collected first, so this holds it whole.
    /// - Parameters:
    ///   - stream: The streamed body to lay down.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes of the body to lay down; `Int64.max` means all of it.
    public func write(stream: AsyncThrowingStream<Data, any Error>, offset: Int64 = 0, length: Int64 = Int64.max) async throws(StorageError) {
        let drained: Data = try await StorageDrainService.drain(stream)
        try await StorageOperationService.write(self, data: drained, offset: offset, length: length, options: .none)
    }

    /// Appends to the end of an asset that must already exist.
    ///
    /// Extends without reading what is already stored, and inside a session it is how
    /// a body is built a piece at a time.
    /// - Parameters:
    ///   - data: The bytes to append.
    public func append(data: Data) async throws(StorageError) {
        try await StorageOperationService.append(self, data: data, options: .none)
    }

    /// Drains `stream` and appends it to an asset that must already exist.
    ///
    /// Holds the body whole, unlike `replace(stream:)`, which appends each chunk as
    /// it arrives — prefer that one for a large source.
    /// - Parameters:
    ///   - stream: The streamed body to append.
    public func append(stream: AsyncThrowingStream<Data, any Error>) async throws(StorageError) {
        let drained: Data = try await StorageDrainService.drain(stream)
        try await StorageOperationService.append(self, data: drained, options: .none)
    }

    /// Shrinks the asset to at most `length` bytes.
    ///
    /// The only way to make an asset smaller without rewriting it, which neither a
    /// session nor `write` can express. Shrink-only: a length at or past the current
    /// size is a no-op rather than a zero-extension. Throws `.unsupported` on
    /// `bundle://`, and on `http://` for a non-zero length.
    /// - Parameters:
    ///   - length: The size to shrink to.
    public func truncate(length: Int64) async throws(StorageError) {
        try await StorageOperationService.truncate(self, length: length, options: .none)
    }

    /// Streams every asset under this address, recursively.
    ///
    /// Pages rather than one array, because a disk walk recurses and the result has
    /// no bound.
    /// - Returns: A stream of pages of addresses beneath the node.
    public func enumerate() -> AsyncThrowingStream<[StorageNode], any Error> {
        StorageEnumerationService.stream(self, options: .none)
    }

    /// Populates this node's attributes in place.
    ///
    /// Size, type, and timestamps without reading the bytes. In place rather than
    /// returning a value, because this type is a reference and callers hold it.
    public func fetchAttributes() async throws(StorageError) {
        try await StorageOperationService.fetchAttributes(self, options: .none)
    }

    /// Deletes the asset, failing if it is not there.
    ///
    /// Failing rather than succeeding silently tells a caller deleting something it
    /// believed existed that it did not.
    public func remove() async throws(StorageError) {
        try await StorageOperationService.remove(self, options: .none)
    }

    /// Moves this asset to `other`, returning a node at the address it landed at.
    ///
    /// `mv`'s rule: a destination that already exists as a directory takes this asset
    /// inside it, anything else is a rename onto it, and which happens is decided from
    /// the destination's state at the moment of the call. This node is finished on
    /// success — an address is the identity and cannot follow the asset — and both
    /// nodes must name the same scheme. Atomic wherever the medium allows, never
    /// durable, and `busy` when either node has a session open: a session commits by
    /// renaming onto the very path being moved.
    /// - Parameter other: Where to move the asset; a directory address takes it inside.
    /// - Returns: A node at the address the asset landed at.
    public func move(to other: StorageNode) async throws(StorageError) -> StorageNode {
        try await StorageOperationService.move(self, destination: other, options: .none)
    }

    /// Commits a staged replacement, or makes this asset durable when none is staged.
    ///
    /// With a session open this is the commit point: the staged contents are made
    /// durable and swapped in atomically, so a reader sees the previous contents or
    /// the new ones and never a partial asset, and the session ends either way.
    /// With no session open it makes writes that already landed durable — how
    /// `write`, `append`, and `truncate` survive a crash — so batching several under
    /// one call pays a single device round trip. `memory://` and `bundle://` succeed
    /// without acting, since neither can hold a pending write.
    public func save() async throws(StorageError) {
        try await StorageOperationService.save(self, options: .none)
    }

    /// Reports whether anything exists at this address.
    ///
    /// Presence without moving bytes; `isEmpty()` asks if there is anything to read.
    /// - Returns: Whether anything exists at the address.
    public func exists() async throws(StorageError) -> Bool {
        try await StorageOperationService.exists(self, options: .none)
    }

    /// Reports the bytes free to this user on the volume holding this address.
    ///
    /// `file://` and `container://` measure the filesystem, using the nearest
    /// existing ancestor when the address does not exist yet, so a caller can ask
    /// before creating a directory; a path that exists but cannot be reached throws
    /// `.permission`. `memory://`, `bundle://` and `http://` answer nil, as does
    /// every platform but macOS: none has a volume to measure.
    /// - Returns: The available bytes, or nil when unknown.
    public func availableSpace() async throws(StorageError) -> UInt64? {
        try await StorageOperationService.availableSpace(self, options: .none)
    }

    /// Reports whether the asset is present but holds no bytes.
    ///
    /// The question `exists()` cannot answer: a zero-length asset exists, so a caller
    /// deciding whether there is anything to read needs this rather than that. Throws
    /// `.notFound` when nothing is there, keeping "absent" and "empty" distinct rather
    /// than collapsing both to true. Populates this instance's attributes on the way,
    /// since the size is what answers the question.
    /// - Returns: Whether the asset is present and zero-length.
    public func isEmpty() async throws(StorageError) -> Bool {
        try await StorageOperationService.isEmpty(self, options: .none)
    }

    /// Creates the directory this address names, and every missing parent above it.
    ///
    /// Succeeds when the directory is already there, so a caller preparing a tree
    /// never has to ask first. A `mode` is applied to the leaf exactly — after
    /// creation, so the umask cannot narrow it — and to an existing leaf too; only
    /// its permission bits are used, and Windows ignores it. Throws `.notADirectory`
    /// when an asset occupies the address or a parent. `memory://` stores nothing for
    /// a directory, so there the directory becomes observable once something is
    /// stored beneath it; `bundle://` and `http://` throw `.unsupported`.
    /// - Parameter mode: The POSIX mode for the leaf, or nil for the platform default.
    public func createDirectory(mode: UInt32? = nil) async throws(StorageError) {
        try await StorageOperationService.createDirectory(self, mode: mode, options: .none)
    }

    /// Removes the directory this address names and everything beneath it.
    ///
    /// The recursive counterpart to `remove()`, which stays asset-only. Throws
    /// `.notFound` when nothing is there and `.notADirectory` when the address names
    /// an asset or a symbolic link, which is never followed; a link inside the tree is
    /// unlinked rather than descended. An empty path names a root and throws
    /// `.invalidURL`. Not atomic on disk. `bundle://` and `http://` throw
    /// `.unsupported`.
    public func removeTree() async throws(StorageError) {
        try await StorageOperationService.removeTree(self, options: .none)
    }

    /// Sets the POSIX mode of the asset or directory this address names.
    ///
    /// Only the permission bits are used. Throws `.notFound` when nothing is there.
    /// Windows and `memory://`, which keep no mode, succeed without acting;
    /// `bundle://` and `http://` throw `.unsupported`.
    /// - Parameter mode: The POSIX mode to apply.
    public func setPermissions(mode: UInt32) async throws(StorageError) {
        try await StorageOperationService.setPermissions(self, mode: mode, options: .none)
    }

    /// Opens the file behind this address as a `FileHandle`, closed when it is released.
    ///
    /// Synchronous — one open, and a create when asked — so call it off the main actor
    /// for a slow volume. `create` makes a missing file and its parents; without it a
    /// missing file throws `.notFound`. Writes go in place, outside sessions, so
    /// `.write` and `.append` throw `.busy` while a session is open. Only `file://` and
    /// `container://` open a file; the other schemes throw `.unsupported`.
    /// - Parameters:
    ///   - mode: What the handle is for.
    ///   - create: Make the file when it is missing.
    ///   - truncate: Empty the file first; `.write` only.
    /// - Returns: The open handle.
    public func openFile(mode: StorageOpenMode = .read, create: Bool = false, truncate: Bool = false) throws(StorageError) -> FileHandle {
        try StorageOperationService.openFile(self, mode: mode, create: create, truncate: truncate, options: .none)
    }

    /// Returns a node at this address's canonical form, every symbolic link followed.
    ///
    /// Keeps this node's scheme; a `container://` link leading out of the container
    /// throws `.invalidURL`, a dangling link `.notFound`, and the schemes with no
    /// links `.unsupported`.
    /// - Returns: A node at the resolved address.
    public func resolved() async throws(StorageError) -> StorageNode {
        try await StorageOperationService.resolve(self, options: .none)
    }

    /// Lists the immediate children of the directory this address names.
    ///
    /// One level, unlike `enumerate()`, and directories are included: a child directory's
    /// node answers `isDirectory` true, so a caller can descend by listing it in turn.
    /// Each child stays in this node's scheme. Read on the core's pool, and returned
    /// whole and in no guaranteed order. Throws `.notFound` when the directory does not
    /// exist, `.notADirectory` when an asset occupies it, `.unsupported` on `bundle://`
    /// and `http://`.
    /// - Returns: A node for each immediate child.
    public func list() async throws(StorageError) -> [StorageNode] {
        try await StorageEnumerationService.list(self, options: .none)
    }

    /// Copies the core's current attribute view onto this instance.
    ///
    /// The attributes live on the Zig node; this makes them visible on the Swift one
    /// after an operation that populates them.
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
}
