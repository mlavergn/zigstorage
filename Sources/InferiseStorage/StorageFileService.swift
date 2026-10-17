import Foundation

/// The `file://` backend façade.
///
/// The real filesystem, addressed directly — or, given a root, confined beneath it:
/// every address resolves under the root, and one climbing out by `..` or through a
/// symbolic link throws `.invalidURL`.
public struct StorageFileService: StorageServiceProtocol {
    /// The shared instance every `file://` node forwards to.
    public static let shared: StorageFileService = Self()

    /// The one scheme this service owns.
    public let scheme: StorageScheme = .file

    /// This instance's per-call configuration, which every call through it carries.
    public let options: StorageOptionsModel

    /// Creates the service, over the whole filesystem or confined beneath `root`.
    ///
    /// Unconfined, `file://` addresses are absolute paths. Confined, they are paths
    /// beneath `root` — `file:///notes.txt` is `<root>/notes.txt` — which is what a
    /// caller handling addresses it did not choose wants.
    /// - Parameter root: The directory every address resolves beneath, or nil for none.
    public init(root: URL? = nil) {
        self.options = StorageOptionsModel(containerRoot: nil, bundlePath: nil, fileRoot: root?.path(percentEncoded: false))
    }
}
