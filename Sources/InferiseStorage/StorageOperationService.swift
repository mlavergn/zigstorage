import CInferiseStorage
import Foundation

/// Every byte-layer operation, as one place that talks to the C boundary.
///
/// `StorageNode` calls these with no overrides; a service calls them with its own.
/// Keeping the C calls here means the four service façades are one-line
/// delegations rather than four copies of the marshalling.
enum StorageOperationService {
    /// Bytes read per chunk when streaming, so a large asset never lands whole.
    static let streamChunk: Int = 64 * 1024

    /// Read up to `length` bytes from `offset`.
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

    /// Begin replacing the asset's contents, recording the node's content type.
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

    /// End the write session without committing it, leaving the asset untouched.
    /// - Parameters:
    ///   - node: The asset whose session is ended.
    static func close(_ node: StorageNode) {
        _ = inferise_storage_close(node.handle)
    }

    /// Whether a replacement is staged and awaiting a commit.
    /// - Parameters:
    ///   - node: The asset to test.
    /// - Returns: Whether a session is open on the node.
    static func isOpen(_ node: StorageNode) -> Bool {
        inferise_storage_is_open(node.handle)
    }

    /// Overwrite up to `length` bytes at `offset` in an asset that must already exist.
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

    /// Append to the end of an asset that must already exist.
    /// - Parameters:
    ///   - node: The asset to extend.
    ///   - data: The bytes to append.
    ///   - options: Per-call configuration.
    static func append(_ node: StorageNode, data: Data, options: StorageOptionsModel) async throws(StorageError) {
        _ = try await self.submitWrite(node, data: data, offset: 0, length: Int64.max, contentType: nil, options: options) { handle, request, context, completion in
            inferise_storage_append(handle, request, context, completion)
        }
    }

    /// Shrink an asset. Never extends.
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

    /// Delete an asset, failing if it is not there.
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

    /// Commit a staged replacement, or make the asset durable when none is staged.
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

    /// Whether anything exists at the address.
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

    /// Populate the node's attributes in place.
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

    /// The size an asset currently reports, used to bound a stream.
    /// - Parameters:
    ///   - node: The asset to measure.
    ///   - options: Per-call configuration.
    /// - Returns: The asset's size in bytes.
    static func size(_ node: StorageNode, options: StorageOptionsModel) async throws(StorageError) -> Int64 {
        try await self.fetchAttributes(node, options: options)
        return node.size ?? 0
    }

    /// Build the C read request.
    /// - Parameters:
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes to read; `Int64.max` means to the end.
    ///   - options: Prepared C options pointer, or nil.
    /// - Returns: The prepared C request.
    private static func readRequest(offset: Int64, length: Int64, options: UnsafePointer<inferise_storage_options>?) -> inferise_storage_read_request {
        let isBounded: Bool = length < Int64.max
        return inferise_storage_read_request(offset: UInt64(max(0, offset)), length: isBounded ? UInt64(max(0, length)) : 0, has_length: isBounded, options: options)
    }

    /// Shared marshalling for the three write-shaped operations.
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

    /// Run `body` with a C string for an optional Swift string.
    /// - Parameters:
    ///   - text: The string to convert, or nil for a null pointer.
    ///   - body: Runs with the prepared value, which is valid only for the call.
    /// - Returns: Whatever `body` returns.
    private static func withOptionalCString<T>(_ text: String?, _ body: (UnsafePointer<CChar>?) -> T) -> T {
        guard let text else { return body(nil) }
        return text.withCString { body($0) }
    }
}
