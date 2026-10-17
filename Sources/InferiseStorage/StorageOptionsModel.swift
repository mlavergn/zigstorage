import CInferiseStorage
import Foundation

/// Per-call configuration a service carries on behalf of its caller.
///
/// Overrides travel with the call rather than being written onto shared state, so
/// two services configured differently never interfere — which is what keeps
/// `StorageContainerService(applicationSupport:)` honest about being per-instance.
/// A call's options describe it in full: anything left nil takes the process
/// default, so one service's override never carries into a call made through
/// another, or through the node itself. Public only because a service exposes it to
/// the protocol's shared operations; its contents stay internal.
public struct StorageOptionsModel: Sendable {
    /// Container directory `container://` resolves beneath, replacing it in full.
    let containerRoot: String?
    /// Bundle directory used for an empty or `localhost` host.
    let bundlePath: String?
    /// Directory `file://` is confined beneath, or nil for the whole filesystem.
    let fileRoot: String?
    /// How long one `http://` or `https://` request may take; zero means no bound.
    ///
    /// Per request rather than per session: a session is several calls across the
    /// boundary, each its own submission, so an `open` and a `save` under a
    /// five-second bound get five seconds each. Ignored by the local schemes.
    let timeoutMilliseconds: UInt64
    /// The most bytes an `http://` response body may decode to; zero means no cap.
    let maximumBodyBytes: UInt64

    /// Nothing overridden: every call takes the process defaults.
    static let none: StorageOptionsModel = Self(containerRoot: nil, bundlePath: nil)

    /// Builds the configuration a service carries.
    ///
    /// Written out explicitly rather than defaulted per field, because these values
    /// are what distinguishes one service instance from another — a service that
    /// forgot one would silently behave like the default rather than like the
    /// caller asked.
    /// - Parameters:
    ///   - containerRoot: Replaces the resolved container directory, or nil.
    ///   - bundlePath: The bundle to resolve against, or nil for the default.
    ///   - fileRoot: Confines `file://` beneath this directory, or nil.
    ///   - timeoutMilliseconds: Request bound in milliseconds; zero means none.
    ///   - maximumBodyBytes: Cap on a decoded response body; zero means none.
    init(containerRoot: String?, bundlePath: String?, fileRoot: String? = nil, timeoutMilliseconds: UInt64 = 0, maximumBodyBytes: UInt64 = 0) {
        self.containerRoot = containerRoot
        self.bundlePath = bundlePath
        self.fileRoot = fileRoot
        self.timeoutMilliseconds = timeoutMilliseconds
        self.maximumBodyBytes = maximumBodyBytes
    }

    /// Whether this carries anything worth sending across the boundary.
    ///
    /// An empty configuration crosses as no struct at all, which the core reads
    /// exactly as it reads a struct of nils: the process defaults throughout.
    var isEmpty: Bool {
        self.containerRoot == nil && self.bundlePath == nil && self.fileRoot == nil && self.timeoutMilliseconds == 0 && self.maximumBodyBytes == 0
    }

    /// Builds the C view of these options and run `body` while it is valid.
    ///
    /// Synchronous by design: it wraps only the submission call, and the library
    /// copies whatever it needs before returning, so the borrowed C strings never
    /// have to outlive this scope.
    /// - Parameter body: Runs with the prepared value, which is valid only for the call.
    /// - Returns: Whatever `body` returns.
    func withCOptions<T>(_ body: (UnsafePointer<inferise_storage_options>?) -> T) -> T {
        guard !self.isEmpty else {
            return body(nil)
        }
        return Self.withOptionalCString(self.containerRoot) { container in
            Self.withOptionalCString(self.bundlePath) { bundle in
                Self.withOptionalCString(self.fileRoot) { file in
                    // Zero is the default for both bounds anyway, so only a real one is flagged.
                    var options: inferise_storage_options = inferise_storage_options(container_root: container, bundle_path: bundle, timeout_ms: self.timeoutMilliseconds, has_timeout_ms: self.timeoutMilliseconds > 0, file_root: file, max_body_bytes: self.maximumBodyBytes, has_max_body_bytes: self.maximumBodyBytes > 0)
                    return withUnsafePointer(to: &options) { body($0) }
                }
            }
        }
    }

    /// Lends an optional string to C for the duration of `body`.
    ///
    /// Scoped rather than returned, because the pointer is only valid while the
    /// string is borrowed.
    /// - Parameters:
    ///   - text: The string to lend, or nil.
    ///   - body: Runs with the C string, or nil.
    /// - Returns: Whatever `body` returns.
    private static func withOptionalCString<T>(_ text: String?, _ body: (UnsafePointer<CChar>?) -> T) -> T {
        guard let text else { return body(nil) }
        return text.withCString { body($0) }
    }
}
