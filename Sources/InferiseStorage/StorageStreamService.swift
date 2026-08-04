import CInferiseStorage
import Foundation

/// Carries a stream's continuation across the C boundary.
///
/// Retained for the operation's life: the chunk callback yields through it many
/// times, and the completion finishes it and releases the box. `@unchecked
/// Sendable` because both callbacks arrive on the worker thread, and an
/// `AsyncThrowingStream.Continuation` is itself thread-safe.
final class StorageStreamBox: @unchecked Sendable {
    /// Where chunks and the terminal result go.
    let continuation: AsyncThrowingStream<Data, any Error>.Continuation

    /// Wrap a continuation for the trip through C.
    /// - Parameter continuation: Where results and chunks are delivered.
    init(continuation: AsyncThrowingStream<Data, any Error>.Continuation) {
        self.continuation = continuation
    }
}

/// Delivers one chunk from the core.
private let storageStreamChunk: inferise_storage_chunk = { context, bytes, length in
    guard let context, let bytes, length > 0 else { return }
    let box: StorageStreamBox = Unmanaged<StorageStreamBox>.fromOpaque(context).takeUnretainedValue()
    box.continuation.yield(Data(bytes: bytes, count: length))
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
/// transfer and writes through as it goes, so a concurrent writer cannot tear the
/// result — which successive ranged reads could not guarantee.
enum StorageStreamService {
    /// Stream up to `length` bytes from `offset`.
    /// - Parameters:
    ///   - node: The asset to stream.
    ///   - offset: Byte offset to start at.
    ///   - length: How many bytes to take; `Int64.max` means to the end of the asset.
    ///   - options: Per-call configuration.
    /// - Returns: A stream of the asset's bytes.
    static func stream(_ node: StorageNode, offset: Int64, length: Int64, options: StorageOptionsModel) -> AsyncThrowingStream<Data, any Error> {
        StorageRuntimeService.activate()

        return AsyncThrowingStream { continuation in
            let box: StorageStreamBox = StorageStreamBox(continuation: continuation)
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
