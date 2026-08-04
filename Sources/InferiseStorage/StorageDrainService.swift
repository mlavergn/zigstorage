import Foundation

/// Collects a streamed body into one buffer.
///
/// The byte layer writes whole objects, so a streamed create, write, or append is
/// drained first — which is exactly what the Swift package always did.
enum StorageDrainService {
    /// Concatenate every chunk of `stream`.
    /// - Parameter stream: The streamed body to collect.
    /// - Returns: Every chunk of the stream, concatenated.
    static func drain(_ stream: AsyncThrowingStream<Data, any Error>) async throws(StorageError) -> Data {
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
