import CInferiseStorage
import Foundation

/// The `memory://` backend façade.
///
/// Virtual and S3-like: directories are implicit prefixes, and the store never
/// evicts.
public struct StorageMemoryService: StorageServiceProtocol {
    /// The shared instance every `memory://` node forwards to.
    public static let shared: StorageMemoryService = Self()

    /// The one scheme this service owns.
    public let scheme: StorageScheme = .memory

    /// This instance's per-call configuration, which every call through it carries.
    public let options: StorageOptionsModel

    /// Creates the service.
    ///
    /// Takes nothing: the store is process-wide, so there is no per-instance state
    /// for a caller to supply.
    public init() {
        self.options = .none
    }

    /// Discards every asset held by the process-wide `memory://` store.
    ///
    /// **For tests**, so a suite can start from a known state; nothing in ordinary
    /// use needs it. The store is shared by every `memory://` node in the process,
    /// so this wipes data out from under any that are live. Sessions staged on live
    /// nodes are not reached, so a node with one open revives its key when it
    /// commits — call this with no live nodes.
    public static func reset() {
        StorageRuntimeService.activate()
        inferise_storage_memory_reset()
    }
}
