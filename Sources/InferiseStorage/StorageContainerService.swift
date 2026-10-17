import Foundation

/// The `container://` backend façade.
///
/// Resolves this application's container per platform and forwards to disk. An
/// address names no directory of its own — `container:///settings.json` lands in
/// `~/Library/Application Support/<bundle identifier>/settings.json`, or inside
/// the sandbox container when the process is sandboxed.
///
/// The directory is injectable, and the override travels with every call rather
/// than being written onto shared state — so two instances never interfere.
public struct StorageContainerService: StorageServiceProtocol {
    /// The shared instance every `container://` node forwards to.
    public static let shared: StorageContainerService = Self()

    /// The one scheme this service owns.
    public let scheme: StorageScheme = .container

    /// This instance's per-call configuration, which every call through it carries.
    public let options: StorageOptionsModel

    /// Creates a service reading and writing beneath the application's container.
    ///
    /// `applicationSupport` replaces the resolved container directory outright,
    /// identifier included, so a test can pin the whole path — which is why the seam
    /// exists: a case points it at a temporary directory and never touches the user's
    /// real Library. Passing nil derives the directory from the platform's per-user
    /// data location and the application's identifier, so one address resolves
    /// correctly everywhere. The service is stateless beyond this configuration.
    ///
    /// - Parameter applicationSupport: Replaces the resolved container directory.
    public init(applicationSupport: URL? = nil) {
        self.options = StorageOptionsModel(containerRoot: applicationSupport?.path(percentEncoded: false), bundlePath: nil)
    }
}
