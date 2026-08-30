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
    /// How long one `http://` or `https://` request may take; zero means no bound.
    ///
    /// Per request rather than per session: a session is several calls across the
    /// boundary, each its own submission, so an `open` and a `save` under a
    /// five-second bound get five seconds each. Ignored by the local schemes.
    let timeoutMilliseconds: UInt64

    /// Nothing overridden.
    static let none: StorageOptionsModel = Self(containerRoot: nil, bundlePath: nil)

    /// Builds the configuration a service carries.
    ///
    /// Written out explicitly rather than defaulted per field, because the three
    /// values are what distinguishes one service instance from another — a service
    /// that forgot one would silently behave like the default rather than like the
    /// caller asked.
    /// - Parameters:
    ///   - containerRoot: Replaces the resolved container directory, or nil.
    ///   - bundlePath: The bundle to resolve against, or nil for the default.
    ///   - timeoutMilliseconds: Request bound in milliseconds; zero means none.
    init(containerRoot: String?, bundlePath: String?, timeoutMilliseconds: UInt64 = 0) {
        self.containerRoot = containerRoot
        self.bundlePath = bundlePath
        self.timeoutMilliseconds = timeoutMilliseconds
    }

    /// Whether this carries anything worth sending across the boundary.
    ///
    /// An empty configuration crosses as no struct at all, which is not the same as
    /// crossing as a zeroed one: the core leaves its process-wide defaults alone
    /// when it is handed nothing, and would overwrite them with zero if it were
    /// handed a struct saying so.
    var isEmpty: Bool {
        self.containerRoot == nil && self.bundlePath == nil && self.timeoutMilliseconds == 0
    }

    /// Builds the C view of these options and run `body` while it is valid.
    ///
    /// Synchronous by design: it wraps only the submission call, and the library
    /// copies whatever it needs before returning, so the borrowed C strings never
    /// have to outlive this scope.
    /// - Parameter body: Runs with the prepared value, which is valid only for the call.
    /// - Returns: Whatever `body` returns.
    func withCOptions<T>(_ body: (UnsafePointer<inferise_storage_options>?) -> T) -> T {
        // Nothing to say means no struct at all, which is also what tells the core
        // to leave any process-wide defaults alone.
        guard !self.isEmpty else {
            return body(nil)
        }
        return switch (self.containerRoot, self.bundlePath) {
        case (nil, nil):
            Self.withPointer(container: nil, bundle: nil, timeout: self.timeoutMilliseconds, body)
        case (let root?, nil):
            root.withCString { rootPointer in
                Self.withPointer(container: rootPointer, bundle: nil, timeout: self.timeoutMilliseconds, body)
            }
        case (nil, let path?):
            path.withCString { pathPointer in
                Self.withPointer(container: nil, bundle: pathPointer, timeout: self.timeoutMilliseconds, body)
            }
        case (let root?, let path?):
            root.withCString { rootPointer in
                path.withCString { pathPointer in
                    Self.withPointer(container: rootPointer, bundle: pathPointer, timeout: self.timeoutMilliseconds, body)
                }
            }
        }
    }

    /// Materialises the C struct on the stack and hands `body` a pointer to it.
    ///
    /// Scoped rather than returned, because the pointer is only valid while the
    /// struct and the strings it borrows are still alive.
    /// - Parameters:
    ///   - container: C string for the container root, or nil.
    ///   - bundle: The bundle to resolve against, or nil for the default.
    ///   - timeout: Request bound in milliseconds; zero means none.
    ///   - body: Runs with the prepared value, which is valid only for the call.
    /// - Returns: Whatever `body` returns.
    private static func withPointer<T>(container: UnsafePointer<CChar>?, bundle: UnsafePointer<CChar>?, timeout: UInt64, _ body: (UnsafePointer<inferise_storage_options>?) -> T) -> T {
        var options: inferise_storage_options = inferise_storage_options(container_root: container, bundle_path: bundle, timeout_ms: timeout)
        return withUnsafePointer(to: &options) { body($0) }
    }
}
