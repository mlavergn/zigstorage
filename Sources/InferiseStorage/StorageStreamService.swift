import CInferiseStorage
import Foundation

/// Carries a stream's continuation, and the node it reads, across the C boundary.
///
/// Retained for the operation's life: the chunk callback yields through it many
/// times, and the completion finishes it and releases the box. `@unchecked
/// Sendable` because both callbacks arrive on the worker thread, and an
/// `AsyncThrowingStream.Continuation` is itself thread-safe.
final class StorageStreamBox: @unchecked Sendable {
    /// Where chunks and the terminal result go.
    let continuation: AsyncThrowingStream<Data, any Error>.Continuation

    /// The node being streamed, kept alive until the transfer completes.
    ///
    /// The core needs the handle until its completion fires, and nothing else holds
    /// the node once `stream()` returns: `for try await chunk in try
    /// StorageNode(url).stream()` would otherwise free it mid-transfer.
    let node: StorageNode

    /// Whether the consumer has gone away, so later chunks can be dropped without
    /// being copied.
    ///
    /// Touched only from the chunk callback, which the core invokes sequentially
    /// from the single transfer — so it needs no lock despite the class being
    /// `@unchecked Sendable`.
    var isTerminated: Bool = false

    /// Wraps a continuation for the trip through C.
    ///
    /// C carries no closures, so the continuation is boxed and passed as an opaque
    /// pointer the chunk and completion callbacks cast back.
    /// - Parameters:
    ///   - continuation: Where results and chunks are delivered.
    ///   - node: The node being streamed, retained until the completion.
    init(continuation: AsyncThrowingStream<Data, any Error>.Continuation, node: StorageNode) {
        self.continuation = continuation
        self.node = node
    }
}

/// Delivers one chunk from the core.
private let storageStreamChunk: inferise_storage_chunk = { context, bytes, length in
    guard let context, let bytes, length > 0 else { return }
    let box: StorageStreamBox = Unmanaged<StorageStreamBox>.fromOpaque(context).takeUnretainedValue()
    // Once a yield reports the consumer gone, later chunks are dropped before the
    // copy rather than after it. The transfer itself still runs to completion —
    // the C surface exposes no way to stop one in flight — but an abandoned stream
    // stops allocating, which for a large asset is the cost that matters.
    guard !box.isTerminated else { return }
    if case .terminated = box.continuation.yield(Data(bytes: bytes, count: length)) {
        box.isTerminated = true
    }
}

/// Ends the stream when the transfer completes.
private let storageStreamCompletion: inferise_storage_completion = { context, result in
    guard let context else { return }
    let box: StorageStreamBox = Unmanaged<StorageStreamBox>.fromOpaque(context).takeRetainedValue()
    guard let result, result.pointee.code == INFERISE_STORAGE_OK else {
        let code: inferise_storage_error = result?.pointee.code ?? INFERISE_STORAGE_INVALID_STATE
        box.continuation.finish(throwing: StorageError.from(code))
        return
    }
    box.continuation.finish()
}

/// Turns the core's streamed read into an `AsyncThrowingStream`.
///
/// Genuinely streamed: the backend holds its lock or file handle for the whole
/// transfer and writes through as it goes, so the result can never straddle a
/// session commit — which successive ranged reads could not guarantee, since a
/// rename between two of them would splice the old contents onto the new. On disk
/// that descriptor does not exclude the in-place mutations, so `write`, `append`,
/// and `truncate` from elsewhere can still land partway through a transfer.
///
/// **The core never holds the asset whole; this stream's buffer can.** Chunks are
/// pushed from a C callback, which has no way to apply back-pressure, so the
/// buffering policy is `.unbounded` — the only correct choice, since a bounded
/// policy would silently *drop* chunks and hand the consumer a corrupt body rather
/// than a slow one. A consumer that reads more slowly than the backend produces
/// therefore accumulates the difference in memory. Bounding it for real needs a
/// pause on the C surface, which does not exist.
///
/// Unlike `StorageEnumerationService`, there is no `onTermination` handler: nothing
/// here owns a `Task` to cancel, and the transfer cannot be stopped part-way. What
/// abandonment does buy is that chunks stop being copied — see the chunk callback.
enum StorageStreamService {
    /// Streams up to `length` bytes from `offset`.
    ///
    /// Buffers `.unbounded`, which is the only correct policy here: a bounded one
    /// would drop chunks and hand back a corrupt body rather than a slow one, and
    /// the C surface has no way to apply back-pressure.
    /// - Parameters:
    ///   - node: The asset to stream.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes to take; `Int64.max` means to the end of the asset.
    ///   - options: Per-call configuration.
    /// - Returns: A stream of the asset's bytes.
    static func stream(_ node: StorageNode, offset: Int64, length: Int64, options: StorageOptionsModel) -> AsyncThrowingStream<Data, any Error> {
        StorageRuntimeService.activate()

        return AsyncThrowingStream { continuation in
            let box: StorageStreamBox = StorageStreamBox(continuation: continuation, node: node)
            let pointer: UnsafeMutableRawPointer = Unmanaged.passRetained(box).toOpaque()

            let code: inferise_storage_error = options.withCOptions { optionsPointer in
                let isBounded: Bool = length < Int64.max
                var request: inferise_storage_read_request = inferise_storage_read_request(offset: UInt64(max(0, offset)), length: isBounded ? UInt64(max(0, length)) : 0, has_length: isBounded, options: optionsPointer)
                return withUnsafePointer(to: &request) {
                    inferise_storage_stream(node.handle, $0, storageStreamChunk, pointer, storageStreamCompletion)
                }
            }
            guard code != INFERISE_STORAGE_OK else { return }

            // Nothing was submitted, so no callback is coming — reclaim the box.
            Unmanaged<StorageStreamBox>.fromOpaque(pointer).release()
            continuation.finish(throwing: StorageError.from(code))
        }
    }
}
