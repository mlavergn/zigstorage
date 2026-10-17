import CInferiseStorage
import Foundation

/// Turns the core's pull-based walk into an `AsyncThrowingStream`.
///
/// The iterator is closed on normal termination **and** on cancellation — a
/// disk-backed walk holds an open directory handle, so abandoning the stream
/// without closing would leak it. Each step of a disk walk reads a directory on
/// the task's thread, which is the cooperative pool: the walk is pulled one entry
/// at a time, so there is no completion to hand it off to.
enum StorageEnumerationService {
    /// Assets yielded per page.
    private static let pageSize: Int = 128

    /// Walks everything beneath `node`, a page at a time.
    ///
    /// The C iterator yields one URL per call; batching them keeps a large tree
    /// from costing one task hop per entry.
    /// - Parameters:
    ///   - node: The asset to stream.
    ///   - options: Per-call configuration.
    /// - Returns: A stream of the asset's bytes.
    static func stream(_ node: StorageNode, options: StorageOptionsModel) -> AsyncThrowingStream<[StorageNode], any Error> {
        AsyncThrowingStream { continuation in
            let task: Task<Void, Never> = Task {
                var iterator: OpaquePointer?
                let opened: inferise_storage_error = options.withCOptions { optionsPointer in
                    inferise_storage_enumerate_open(node.handle, optionsPointer, &iterator)
                }
                guard opened == INFERISE_STORAGE_OK, let iterator else {
                    continuation.finish(throwing: StorageError.from(opened))
                    return
                }
                defer { inferise_storage_enumerate_close(iterator) }

                var page: [StorageNode] = []
                while !Task.isCancelled {
                    var bytes: UnsafePointer<UInt8>?
                    var length: Int = 0
                    let code: inferise_storage_error = inferise_storage_enumerate_next(iterator, &bytes, &length)
                    guard code == INFERISE_STORAGE_OK else {
                        continuation.finish(throwing: StorageError.from(code))
                        return
                    }
                    guard let bytes, length > 0 else { break }

                    // An address the core produced and Foundation cannot read is the same
                    // failure `list` reports, not something to skip in silence.
                    let text: String = StorageTextService.copy(bytes, length: length)
                    guard let url = URL(string: text) else {
                        continuation.finish(throwing: StorageError.invalidURL)
                        return
                    }
                    do {
                        try page.append(StorageNode(url))
                    } catch {
                        continuation.finish(throwing: error)
                        return
                    }
                    if page.count >= Self.pageSize {
                        continuation.yield(page)
                        page.removeAll(keepingCapacity: true)
                    }
                }
                if !page.isEmpty { continuation.yield(page) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Lists the immediate children of `node`, directories included.
    ///
    /// Collected on the core's pool rather than the caller's thread, so a large
    /// directory never blocks the cooperative pool or the main actor while it is
    /// read. The addresses arrive together and are rebuilt into nodes here.
    /// - Parameters:
    ///   - node: The directory whose children are listed.
    ///   - options: Per-call configuration.
    /// - Returns: A node for each child, in no guaranteed order.
    static func list(_ node: StorageNode, options: StorageOptionsModel) async throws(StorageError) -> [StorageNode] {
        let outcome: StorageOutcomeModel = try await StorageBridgeService.submit { context, completion in
            options.withCOptions { optionsPointer in
                inferise_storage_list(node.handle, optionsPointer, context, completion)
            }
        }
        guard let data = outcome.data, !data.isEmpty else { return [] }
        var children: [StorageNode] = []
        for line: Data.SubSequence in data.split(separator: UInt8(ascii: "\n")) {
            guard let text = String(bytes: line, encoding: .utf8), let url = URL(string: text) else { throw StorageError.invalidURL }
            try children.append(StorageNode(url))
        }
        return children
    }
}
