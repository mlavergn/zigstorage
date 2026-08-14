import CInferiseStorage
import Foundation

/// Per-call configuration a service carries on behalf of its caller.
///
/// Overrides travel with the call rather than being written onto shared state, so
/// two services configured differently never interfere — which is what keeps
/// `StorageContainerService(applicationSupport:)` honest about being per-instance.
struct StorageOptionsModel: Sendable {
    /// Container directory `container://` resolves beneath, replacing it in full.
    let containerRoot: String?
    /// Bundle directory used for an empty or `localhost` host.
    let bundlePath: String?

    /// Nothing overridden.
    static let none: StorageOptionsModel = Self(containerRoot: nil, bundlePath: nil)

    /// Whether this carries anything worth sending across the boundary.
    var isEmpty: Bool {
        self.containerRoot == nil && self.bundlePath == nil
    }

    /// Build the C view of these options and run `body` while it is valid.
    ///
    /// Synchronous by design: it wraps only the submission call, and the library
    /// copies whatever it needs before returning, so the borrowed C strings never
    /// have to outlive this scope.
    /// - Parameter body: Runs with the prepared value, which is valid only for the call.
    /// - Returns: Whatever `body` returns.
    func withCOptions<T>(_ body: (UnsafePointer<inferise_storage_options>?) -> T) -> T {
        switch (self.containerRoot, self.bundlePath) {
        case (nil, nil):
            body(nil)
        case (let root?, nil):
            root.withCString { rootPointer in
                Self.withPointer(container: rootPointer, bundle: nil, body)
            }
        case (nil, let path?):
            path.withCString { pathPointer in
                Self.withPointer(container: nil, bundle: pathPointer, body)
            }
        case (let root?, let path?):
            root.withCString { rootPointer in
                path.withCString { pathPointer in
                    Self.withPointer(container: rootPointer, bundle: pathPointer, body)
                }
            }
        }
    }

    /// Materialise the C struct on the stack and hand `body` a pointer to it.
    ///
    /// Scoped rather than returned, because the pointer is only valid while the
    /// struct and the strings it borrows are still alive.
    /// - Parameters:
    ///   - container: C string for the container root, or nil.
    ///   - bundle: The bundle to resolve against, or nil for the default.
    ///   - body: Runs with the prepared value, which is valid only for the call.
    /// - Returns: Whatever `body` returns.
    private static func withPointer<T>(container: UnsafePointer<CChar>?, bundle: UnsafePointer<CChar>?, _ body: (UnsafePointer<inferise_storage_options>?) -> T) -> T {
        var options: inferise_storage_options = inferise_storage_options(container_root: container, bundle_path: bundle)
        return withUnsafePointer(to: &options) { body($0) }
    }
}
