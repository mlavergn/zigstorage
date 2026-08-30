import CInferiseStorage
import Foundation

/// Turns the core's pull-based walk into an `AsyncThrowingStream`.
///
/// The iterator is closed on normal termination **and** on cancellation — a
/// disk-backed walk holds an open directory handle, so abandoning the stream
/// without closing would leak it.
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

                    let text: String = String(bytes: UnsafeBufferPointer(start: bytes, count: length), encoding: .utf8) ?? ""
                    guard let url = URL(string: text) else { continue }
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
}
