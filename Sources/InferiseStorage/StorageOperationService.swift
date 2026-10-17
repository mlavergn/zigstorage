import CInferiseStorage
import Foundation

/// Every byte-layer operation, as one place that talks to the C boundary.
///
/// `StorageNode` calls these with no overrides; a service calls them with its own.
/// Keeping the C calls here means the four service façades are one-line
/// delegations rather than four copies of the marshalling.
enum StorageOperationService {
    /// Reads up to `length` bytes from `offset`.
    ///
    /// The read that materialises: the bytes arrive as one `Data`, which is what a
    /// caller wants for anything it will hold anyway. Use `stream` when it will not.
    /// - Parameters:
    ///   - node: The asset to read.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes to take; `Int64.max` means to the end of the asset.
    ///   - options: Per-call configuration.
    /// - Returns: The bytes read.
    static func read(_ node: StorageNode, offset: Int64, length: Int64, options: StorageOptionsModel) async throws(StorageError) -> Data {
        let outcome: StorageOutcomeModel = try await StorageBridgeService.submit { context, completion in
            options.withCOptions { optionsPointer in
                var request: inferise_storage_read_request = Self.readRequest(offset: offset, length: length, options: optionsPointer)
                return withUnsafePointer(to: &request) { inferise_storage_read(node.handle, $0, context, completion) }
            }
        }
        return outcome.data ?? Data()
    }

    /// Begins replacing the asset's contents, recording the node's content type.
    ///
    /// The staged contents start empty and are committed by `save`.
    /// - Parameters:
    ///   - node: The asset to replace.
    ///   - options: Per-call configuration.
    static func open(_ node: StorageNode, options: StorageOptionsModel) async throws(StorageError) {
        _ = try await self.submitWrite(node, data: Data(), offset: 0, length: Int64.max, contentType: node.contentType, options: options) { handle, request, context, completion in
            inferise_storage_open(handle, request, context, completion)
        }
    }

    /// Ends the write session without committing it, leaving the asset untouched.
    ///
    /// The counterpart to `save`, and not an error path: abandoning a replacement is
    /// ordinary. It is the one terminator that cannot touch the asset.
    /// - Parameters:
    ///   - node: The asset whose session is ended.
    static func close(_ node: StorageNode) {
        _ = inferise_storage_close(node.handle)
    }

    /// Reports whether a replacement is staged and awaiting a commit.
    ///
    /// Synchronous and advisory: the answer can be stale the moment it returns, so
    /// it reports what this caller did rather than gating anything.
    /// - Parameters:
    ///   - node: The asset to test.
    /// - Returns: Whether a session is open on the node.
    static func isOpen(_ node: StorageNode) -> Bool {
        inferise_storage_is_open(node.handle)
    }

    /// Overwrites up to `length` bytes at `offset` in an asset that must already exist.
    ///
    /// Edits in place rather than staging a replacement, so changing part of a large
    /// asset does not rewrite the rest.
    /// - Parameters:
    ///   - node: The asset to overwrite.
    ///   - data: The bytes to lay down.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes of the body to lay down; `Int64.max` means all of it.
    ///   - options: Per-call configuration.
    static func write(_ node: StorageNode, data: Data, offset: Int64, length: Int64, options: StorageOptionsModel) async throws(StorageError) {
        _ = try await self.submitWrite(node, data: data, offset: offset, length: length, contentType: nil, options: options) { handle, request, context, completion in
            inferise_storage_write(handle, request, context, completion)
        }
    }

    /// Appends to the end of an asset that must already exist.
    ///
    /// Extends without reading what is already stored, and inside a session it is how
    /// a body is built a piece at a time.
    /// - Parameters:
    ///   - node: The asset to extend.
    ///   - data: The bytes to append.
    ///   - options: Per-call configuration.
    static func append(_ node: StorageNode, data: Data, options: StorageOptionsModel) async throws(StorageError) {
        _ = try await self.submitWrite(node, data: data, offset: 0, length: Int64.max, contentType: nil, options: options) { handle, request, context, completion in
            inferise_storage_append(handle, request, context, completion)
        }
    }

    /// Shrinks an asset to at most `length` bytes.
    ///
    /// The only way to make an asset smaller without rewriting it, and shrink-only: a
    /// length at or past the current size is a no-op rather than a zero-extension.
    /// - Parameters:
    ///   - node: The asset to shrink.
    ///   - length: The size to shrink to.
    ///   - options: Per-call configuration.
    static func truncate(_ node: StorageNode, length: Int64, options: StorageOptionsModel) async throws(StorageError) {
        _ = try await StorageBridgeService.submit { context, completion in
            options.withCOptions { optionsPointer in
                inferise_storage_truncate(node.handle, UInt64(max(0, length)), optionsPointer, context, completion)
            }
        }
    }

    /// Deletes an asset, failing if it is not there.
    ///
    /// Failing rather than succeeding silently tells a caller deleting something it
    /// believed existed that it did not.
    /// - Parameters:
    ///   - node: The asset to delete.
    ///   - options: Per-call configuration.
    static func remove(_ node: StorageNode, options: StorageOptionsModel) async throws(StorageError) {
        _ = try await StorageBridgeService.submit { context, completion in
            options.withCOptions { optionsPointer in
                inferise_storage_remove(node.handle, optionsPointer, context, completion)
            }
        }
    }

    /// Moves the asset to another address, reporting where it landed.
    ///
    /// `mv`'s rule: a destination that already exists as a directory takes the asset
    /// inside it, and anything else is a rename onto the destination itself. The
    /// address it landed at comes back as text, because the core answers with an
    /// address rather than a handle.
    /// - Parameters:
    ///   - node: The asset to move.
    ///   - destination: Where to move it; a directory address takes it inside.
    ///   - options: Per-call configuration, governing the whole move.
    /// - Returns: A node at the address the asset landed at.
    static func move(_ node: StorageNode, destination: StorageNode, options: StorageOptionsModel) async throws(StorageError) -> StorageNode {
        let outcome: StorageOutcomeModel = try await StorageBridgeService.submit { context, completion in
            options.withCOptions { optionsPointer in
                inferise_storage_move(node.handle, destination.handle, optionsPointer, context, completion)
            }
        }
        return try Self.landedNode(outcome)
    }

    /// Resolves the address through every symbolic link.
    ///
    /// The core reports the canonical address as text, as it does for a move.
    /// - Parameters:
    ///   - node: The address to resolve.
    ///   - options: Per-call configuration.
    /// - Returns: A node at the canonical address.
    static func resolve(_ node: StorageNode, options: StorageOptionsModel) async throws(StorageError) -> StorageNode {
        let outcome: StorageOutcomeModel = try await StorageBridgeService.submit { context, completion in
            options.withCOptions { optionsPointer in
                inferise_storage_resolve(node.handle, optionsPointer, context, completion)
            }
        }
        return try Self.landedNode(outcome)
    }

    /// Builds a node at the address an operation answered with.
    ///
    /// `move` and `resolve` both report where something is as text, which is rebuilt
    /// into a handle here rather than at each of their callers.
    /// - Parameter outcome: The completed operation, carrying the address.
    /// - Returns: A node at that address.
    private static func landedNode(_ outcome: StorageOutcomeModel) throws(StorageError) -> StorageNode {
        guard let data = outcome.data, let text = String(data: data, encoding: .utf8) else { throw StorageError.permanent }
        guard let address = URL(string: text) else { throw StorageError.invalidURL }
        return try StorageNode(address)
    }

    /// Opens the file behind the address as a raw handle.
    ///
    /// Synchronous, as the core's call is: a handle is a resource, not a result.
    /// - Parameters:
    ///   - node: The address whose file is opened.
    ///   - mode: What the handle is for.
    ///   - create: Make the file when it is missing.
    ///   - truncate: Empty the file first; `.write` only.
    ///   - options: Per-call configuration.
    /// - Returns: A handle that closes its descriptor when released.
    static func openFile(_ node: StorageNode, mode: StorageOpenMode, create: Bool, truncate: Bool, options: StorageOptionsModel) throws(StorageError) -> FileHandle {
        var descriptor: inferise_storage_file = -1
        let opened: inferise_storage_error = options.withCOptions { optionsPointer in
            inferise_storage_open_file(node.handle, mode.cValue, create, truncate, optionsPointer, &descriptor)
        }
        guard opened == INFERISE_STORAGE_OK else { throw StorageError.from(opened) }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    /// Commits a staged replacement, or makes the asset durable when none is staged.
    ///
    /// Two jobs behind one name because they are the same guarantee at different
    /// times: with a session open it is the commit point, and without one it makes
    /// writes that already landed survive a crash.
    /// - Parameters:
    ///   - node: The asset to commit or make durable.
    ///   - options: Per-call configuration.
    static func save(_ node: StorageNode, options: StorageOptionsModel) async throws(StorageError) {
        _ = try await StorageBridgeService.submit { context, completion in
            options.withCOptions { optionsPointer in
                inferise_storage_save(node.handle, optionsPointer, context, completion)
            }
        }
    }

    /// Reports whether anything exists at the address.
    ///
    /// Presence without moving bytes. A zero-length asset exists, so a caller asking
    /// whether there is anything to read wants `isEmpty`.
    /// - Parameters:
    ///   - node: The asset or directory to test for.
    ///   - options: Per-call configuration.
    /// - Returns: Whether anything exists at the address.
    static func exists(_ node: StorageNode, options: StorageOptionsModel) async throws(StorageError) -> Bool {
        let outcome: StorageOutcomeModel = try await StorageBridgeService.submit { context, completion in
            options.withCOptions { optionsPointer in
                inferise_storage_exists(node.handle, optionsPointer, context, completion)
            }
        }
        return outcome.isPresent
    }

    /// Reports the bytes free to this user on the volume holding the address.
    ///
    /// Nil means the backend has no volume to measure, or the platform does not
    /// say, which is not the same answer as zero.
    /// - Parameters:
    ///   - node: The address whose volume to measure.
    ///   - options: Per-call configuration.
    /// - Returns: The available bytes, or nil when unknown.
    static func availableSpace(_ node: StorageNode, options: StorageOptionsModel) async throws(StorageError) -> UInt64? {
        let outcome: StorageOutcomeModel = try await StorageBridgeService.submit { context, completion in
            options.withCOptions { optionsPointer in
                inferise_storage_available_space(node.handle, optionsPointer, context, completion)
            }
        }
        return outcome.isPresent ? outcome.value : nil
    }

    /// Reports whether the asset is present but holds no bytes.
    ///
    /// Distinct from `exists`, which a zero-length asset also satisfies. Throws
    /// `.notFound` when nothing is there, and populates the node's attributes on
    /// the way, since the size is what answers the question.
    /// - Parameters:
    ///   - node: The asset to test.
    ///   - options: Per-call configuration.
    /// - Returns: Whether the asset is present and zero-length.
    static func isEmpty(_ node: StorageNode, options: StorageOptionsModel) async throws(StorageError) -> Bool {
        let outcome: StorageOutcomeModel = try await StorageBridgeService.submit { context, completion in
            options.withCOptions { optionsPointer in
                inferise_storage_is_empty(node.handle, optionsPointer, context, completion)
            }
        }
        node.reloadAttributes()
        return outcome.isPresent
    }

    /// Creates the directory the node addresses, and every missing parent above it.
    ///
    /// Succeeds when the directory is already there; a mode, when given, is applied
    /// to the leaf exactly, after creation, so the umask cannot narrow it.
    /// - Parameters:
    ///   - node: The directory to create.
    ///   - mode: The POSIX mode for the leaf, or nil for the platform default.
    ///   - options: Per-call configuration.
    static func createDirectory(_ node: StorageNode, mode: UInt32?, options: StorageOptionsModel) async throws(StorageError) {
        _ = try await StorageBridgeService.submit { context, completion in
            options.withCOptions { optionsPointer in
                inferise_storage_create_directory(node.handle, mode ?? 0, mode != nil, optionsPointer, context, completion)
            }
        }
    }

    /// Removes the directory the node addresses and everything beneath it.
    ///
    /// The recursive counterpart to `remove`, which stays asset-only; links inside
    /// the tree are unlinked rather than followed.
    /// - Parameters:
    ///   - node: The directory to remove.
    ///   - options: Per-call configuration.
    static func removeTree(_ node: StorageNode, options: StorageOptionsModel) async throws(StorageError) {
        _ = try await StorageBridgeService.submit { context, completion in
            options.withCOptions { optionsPointer in
                inferise_storage_remove_tree(node.handle, optionsPointer, context, completion)
            }
        }
    }

    /// Sets the POSIX mode of the asset or directory the node addresses.
    ///
    /// Throws `.notFound` when nothing is there; where the medium keeps no mode it
    /// succeeds without acting.
    /// - Parameters:
    ///   - node: The asset or directory whose mode is set.
    ///   - mode: The POSIX mode to apply.
    ///   - options: Per-call configuration.
    static func setPermissions(_ node: StorageNode, mode: UInt32, options: StorageOptionsModel) async throws(StorageError) {
        _ = try await StorageBridgeService.submit { context, completion in
            options.withCOptions { optionsPointer in
                inferise_storage_set_permissions(node.handle, mode, optionsPointer, context, completion)
            }
        }
    }

    /// Reads the whole JSON document, or nil when there is nothing usable.
    ///
    /// Best-effort in the core: a missing, corrupt, or unreadable document arrives
    /// as no data rather than an error.
    /// - Parameters:
    ///   - node: The asset to read.
    ///   - options: Per-call configuration.
    /// - Returns: The document, or nil when there is none.
    static func jsonLoad(_ node: StorageNode, options: StorageOptionsModel) async throws(StorageError) -> Data? {
        let outcome: StorageOutcomeModel = try await StorageBridgeService.submit { context, completion in
            options.withCOptions { optionsPointer in
                inferise_storage_json_load(node.handle, optionsPointer, context, completion)
            }
        }
        return outcome.data
    }

    /// Stores `data` as the whole JSON document, atomically.
    ///
    /// The core normalises what it is handed, so the bytes that land do not depend
    /// on which encoder produced them.
    /// - Parameters:
    ///   - node: The asset to replace.
    ///   - data: The document to store.
    ///   - options: Per-call configuration.
    /// - Returns: Whether the document was stored.
    static func jsonSave(_ node: StorageNode, data: Data, options: StorageOptionsModel) async throws(StorageError) -> Bool {
        let outcome: StorageOutcomeModel = try await StorageBridgeService.submit { context, completion in
            options.withCOptions { optionsPointer in
                data.withUnsafeBytes { raw in
                    inferise_storage_json_save(node.handle, raw.bindMemory(to: UInt8.self).baseAddress, data.count, optionsPointer, context, completion)
                }
            }
        }
        return outcome.isPresent
    }

    /// Reads one top-level key's value, or nil when it is absent.
    ///
    /// Lets several stores share one file without any of them parsing the siblings.
    /// - Parameters:
    ///   - node: The asset holding the document.
    ///   - key: The top-level key to read.
    ///   - options: Per-call configuration.
    /// - Returns: The key's value as JSON, or nil when absent.
    static func jsonGetKey(_ node: StorageNode, key: String, options: StorageOptionsModel) async throws(StorageError) -> Data? {
        let outcome: StorageOutcomeModel = try await StorageBridgeService.submit { context, completion in
            options.withCOptions { optionsPointer in
                inferise_storage_json_get_key(node.handle, key, optionsPointer, context, completion)
            }
        }
        return outcome.data
    }

    /// Merges `data` in under `key`, leaving every sibling key untouched.
    ///
    /// The core refuses the write when the document could not be read, which is what
    /// stops a transient failure from dropping keys another store owns.
    /// - Parameters:
    ///   - node: The asset holding the document.
    ///   - key: The top-level key to write.
    ///   - data: The key's new value, as JSON.
    ///   - options: Per-call configuration.
    /// - Returns: Whether the document was rewritten.
    static func jsonSetKey(_ node: StorageNode, key: String, data: Data, options: StorageOptionsModel) async throws(StorageError) -> Bool {
        let outcome: StorageOutcomeModel = try await StorageBridgeService.submit { context, completion in
            options.withCOptions { optionsPointer in
                data.withUnsafeBytes { raw in
                    inferise_storage_json_set_key(node.handle, key, raw.bindMemory(to: UInt8.self).baseAddress, data.count, optionsPointer, context, completion)
                }
            }
        }
        return outcome.isPresent
    }

    /// Populates the node's attributes in place.
    ///
    /// Size, type, and timestamps without reading the bytes, which is the whole reason
    /// to ask. In place rather than returning a value, matching the node's
    /// reference semantics.
    /// - Parameters:
    ///   - node: The asset whose attributes are filled in.
    ///   - options: Per-call configuration.
    static func fetchAttributes(_ node: StorageNode, options: StorageOptionsModel) async throws(StorageError) {
        _ = try await StorageBridgeService.submit { context, completion in
            options.withCOptions { optionsPointer in
                inferise_storage_fetch_attributes(node.handle, optionsPointer, context, completion)
            }
        }
        node.reloadAttributes()
    }

    /// Builds the C read request.
    ///
    /// C has no optional, so the header spells "to the end" as a flag; the
    /// translation lives here rather than at each call site.
    /// - Parameters:
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes to read; `Int64.max` means to the end.
    ///   - options: Prepared C options pointer, or nil.
    /// - Returns: The prepared C request.
    private static func readRequest(offset: Int64, length: Int64, options: UnsafePointer<inferise_storage_options>?) -> inferise_storage_read_request {
        let isBounded: Bool = length < Int64.max
        return inferise_storage_read_request(offset: UInt64(max(0, offset)), length: isBounded ? UInt64(max(0, length)) : 0, has_length: isBounded, options: options)
    }

    /// Marshals and submits one of the three write-shaped operations.
    ///
    /// `open`, `write`, and `append` differ only in which export they call, so the
    /// buffer and options handling is written once and cannot drift between them.
    /// - Parameters:
    ///   - node: The asset being written.
    ///   - data: The bytes the request carries.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes of `data` to lay down; `Int64.max` means all of them.
    ///   - contentType: Content type to record, or nil to infer it from the URL.
    ///   - options: Per-call configuration.
    ///   - call: The C entry point this operation submits through.
    /// - Returns: The operation's outcome.
    private static func submitWrite(_ node: StorageNode, data: Data, offset: Int64, length: Int64, contentType: String?, options: StorageOptionsModel, _ call: @escaping (OpaquePointer?, UnsafePointer<inferise_storage_write_request>?, UnsafeMutableRawPointer?, inferise_storage_completion?) -> inferise_storage_error) async throws(StorageError) -> StorageOutcomeModel {
        try await StorageBridgeService.submit { context, completion in
            options.withCOptions { optionsPointer in
                Self.withOptionalCString(contentType) { typePointer in
                    data.withUnsafeBytes { buffer in
                        let isCapped: Bool = length < Int64.max
                        var request: inferise_storage_write_request = inferise_storage_write_request(bytes: buffer.baseAddress?.assumingMemoryBound(to: UInt8.self), length: buffer.count, offset: UInt64(max(0, offset)), limit: isCapped ? UInt64(max(0, length)) : 0, has_limit: isCapped, content_type: typePointer, options: optionsPointer)
                        return withUnsafePointer(to: &request) { call(node.handle, $0, context, completion) }
                    }
                }
            }
        }
    }

    /// Runs `body` with a C string for an optional Swift string.
    ///
    /// Keeps the borrowed C string alive for exactly the call that uses it, which a
    /// returned pointer could not promise.
    /// - Parameters:
    ///   - text: The string to convert, or nil for a null pointer.
    ///   - body: Runs with the prepared value, which is valid only for the call.
    /// - Returns: Whatever `body` returns.
    private static func withOptionalCString<T>(_ text: String?, _ body: (UnsafePointer<CChar>?) -> T) -> T {
        guard let text else { return body(nil) }
        return text.withCString { body($0) }
    }
}
