import Foundation

/// Collects a streamed body into one buffer.
///
/// The byte layer writes whole buffers, so a streamed write or append is
/// drained first — which is exactly what the Swift package always did.
enum StorageDrainService {
    /// Concatenate every chunk of `stream`.
    /// - Parameter stream: The streamed body to collect.
    /// Exists because the C surface takes a buffer, not a stream: `write` and
    /// `append` need the whole body in hand, so a streamed source has to be
    /// collected before it can cross. `replace(stream:)` deliberately does *not*
    /// use this — it appends each chunk as it arrives, so an asset larger than
    /// memory still stores.
    ///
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
