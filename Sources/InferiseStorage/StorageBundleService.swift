import Foundation

/// The `bundle://` backend façade.
///
/// Read-only, resolved through `CFBundle`. Every mutation reports `.unsupported`,
/// because a bundle is immutable at runtime.
public struct StorageBundleService: StorageServiceProtocol {
    /// The shared instance every `bundle://` node forwards to.
    public static let shared: StorageBundleService = Self()

    /// The one scheme this service owns.
    public let scheme: StorageScheme = .bundle

    /// This instance's per-call configuration, which every call through it carries.
    public let options: StorageOptionsModel

    /// Creates a service reading from a bundle.
    ///
    /// `bundle` overrides the bundle an empty or `localhost` host resolves against —
    /// tests point it at their own resource bundle, so a case does not have to run
    /// inside a bundled application. Passing nil resolves against the process's main
    /// bundle, which is what a shipped application wants. The service is stateless
    /// beyond this configuration, so one instance serves any number of nodes.
    ///
    /// - Parameter bundle: The bundle to resolve against, or nil for the default.
    public init(bundle: Bundle? = nil) {
        self.options = StorageOptionsModel(containerRoot: nil, bundlePath: bundle?.bundlePath)
    }
}
