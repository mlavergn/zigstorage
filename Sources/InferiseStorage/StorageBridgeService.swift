import CInferiseStorage
import Foundation

/// What one C operation reported back.
struct StorageOutcomeModel: Sendable {
    /// Bytes delivered by a read, already copied out of library memory.
    let data: Data?
    /// The answer from an existence check, or whether `value` is known.
    let isPresent: Bool
    /// The number an operation answered with, meaningful only when `isPresent`.
    let value: UInt64
}

/// Carries a suspended Swift continuation across the C boundary.
///
/// Retained when handed to C and released by the callback, so exactly one resume
/// happens per submitted operation. `@unchecked Sendable` because the callback may
/// arrive on any thread — which is safe here, since the box is consumed once and
/// the continuation is itself thread-safe.
final class StorageCompletionBox: @unchecked Sendable {
    /// Delivers the outcome to the suspended caller.
    let resume: (Result<StorageOutcomeModel, StorageError>) -> Void

    /// Wraps a resume handler for the trip through C.
    ///
    /// C carries no closures, so the continuation is boxed and passed as an opaque
    /// pointer the completion casts back.
    /// - Parameter resume: Delivers the outcome to the suspended caller.
    init(resume: @escaping (Result<StorageOutcomeModel, StorageError>) -> Void) {
        self.resume = resume
    }
}

/// The C completion every operation submits with.
///
/// Copies any delivered bytes into `Data` and releases the library's buffer before
/// resuming, so ownership never escapes this function.
private let storageCompletion: inferise_storage_completion = { context, result in
    guard let context else { return }
    let box: StorageCompletionBox = Unmanaged<StorageCompletionBox>.fromOpaque(context).takeRetainedValue()
    guard let result else {
        box.resume(.failure(.invalidState))
        return
    }

    let payload: inferise_storage_result = result.pointee
    guard payload.code == INFERISE_STORAGE_OK else {
        box.resume(.failure(StorageError.from(payload.code)))
        return
    }

    var data: Data?
    if let bytes = payload.bytes, payload.length > 0 {
        data = Data(bytes: bytes, count: payload.length)
        inferise_storage_free(bytes, payload.length)
    } else if payload.bytes != nil {
        data = Data()
        inferise_storage_free(payload.bytes, 0)
    }
    box.resume(.success(StorageOutcomeModel(data: data, isPresent: payload.present, value: payload.value)))
}

/// Turns the C completion API into Swift `async`.
///
/// Nothing is parked while an operation runs: the caller suspends, the Zig core
/// runs the work on its own executor, and the callback resumes the continuation.
/// A non-OK submission return means the callback will never fire, so the
/// continuation is resumed here instead and the retained box released.
enum StorageBridgeService {
    /// Submits an operation and await its completion.
    ///
    /// The single bridge from the core's callback surface to Swift concurrency, so
    /// the rule that a completion runs exactly once has one enforcement point
    /// rather than one per operation.
    /// - Parameter operation: Submits the work and returns its status code.
    /// - Returns: The operation's outcome.
    static func submit(_ operation: (UnsafeMutableRawPointer, inferise_storage_completion) -> inferise_storage_error) async throws(StorageError) -> StorageOutcomeModel {
        StorageRuntimeService.activate()

        let outcome: Result<StorageOutcomeModel, StorageError> = await withCheckedContinuation { continuation in
            let box: StorageCompletionBox = StorageCompletionBox { result in
                continuation.resume(returning: result)
            }
            let pointer: UnsafeMutableRawPointer = Unmanaged.passRetained(box).toOpaque()
            let code: inferise_storage_error = operation(pointer, storageCompletion)
            guard code != INFERISE_STORAGE_OK else { return }

            // Nothing was submitted, so no callback is coming — reclaim the box
            // and fail here rather than leaking the continuation.
            Unmanaged<StorageCompletionBox>.fromOpaque(pointer).release()
            continuation.resume(returning: .failure(StorageError.from(code)))
        }

        switch outcome {
        case .success(let value): return value
        case .failure(let error): throw error
        }
    }
}
