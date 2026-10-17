import Foundation

/// The `http://` and `https://` backend façade.
///
/// A remote endpoint is not a filesystem — it is closest to an object store, so
/// `enumerate` reports `.unsupported` and shrinking to a non-zero length has no
/// HTTP verb to become. Everything else behaves as it does on the local backends,
/// which is the point: an address alone decides where the bytes live.
///
/// **A session commits in one request.** `open` stages an empty body locally,
/// `write` and `append` build it without touching the network, and `save` sends
/// the whole thing — so a reader sees the previous contents or the new ones and
/// never a partial asset, and `close` discards a body that was never sent. The
/// cost is that the body is held in memory until the commit, so an asset larger
/// than memory cannot be written this way.
///
/// Both schemes route here. The transport comes from the address rather than from
/// configuration, so `http` and `https` differ only in the URL they were built
/// from.
public struct StorageHttpService: StorageServiceProtocol {
    /// The shared instance every `http://` and `https://` node forwards to.
    public static let shared: StorageHttpService = Self()

    /// The scheme this service names.
    ///
    /// Nominal only: routing is by address, and this service owns both schemes, so
    /// it reports the secure one as the default spelling.
    public let scheme: StorageScheme = .https

    /// This instance's per-call configuration, which every call through it carries.
    public let options: StorageOptionsModel

    /// Creates the service, optionally bounding how long a single request may take.
    ///
    /// The bound covers the whole exchange — connect, TLS handshake, and transfer —
    /// rather than just establishing the connection, because a server that accepts
    /// and then stalls is the failure a timeout is usually bought for. It applies
    /// **per request**, so a session's `open` and `save` each get the full duration.
    ///
    /// Left unset, a request can block indefinitely against such a server. That is
    /// the caller's choice to make, but it should be a choice. So is the body cap:
    /// without one a hostile server can exhaust memory, cheaply, since a whole-body
    /// read accepts `gzip`. It counts the decoded bytes, and a body past it throws
    /// `.permanent`.
    /// - Parameters:
    ///   - timeout: How long one request may take; `.zero` means no bound.
    ///   - maximumBodySize: The most bytes a response body may decode to; nil means no cap.
    public init(timeout: Duration = .zero, maximumBodySize: UInt64? = nil) {
        self.options = StorageOptionsModel(containerRoot: nil, bundlePath: nil, timeoutMilliseconds: Self.milliseconds(timeout), maximumBodyBytes: maximumBodySize ?? 0)
    }

    /// Reduces a `Duration` to the milliseconds the C surface takes.
    ///
    /// The boundary spells the bound as a plain count, so the conversion happens
    /// once here rather than at every call site. A negative duration is treated as
    /// no bound, since a deadline already past is not a request anyone can make.
    /// - Parameter timeout: The duration to reduce.
    /// - Returns: The bound in milliseconds; zero means none.
    private static func milliseconds(_ timeout: Duration) -> UInt64 {
        let parts: (seconds: Int64, attoseconds: Int64) = timeout.components
        guard parts.seconds > 0 || (parts.seconds == 0 && parts.attoseconds > 0) else {
            return 0
        }
        let whole: Int64 = parts.seconds * 1000
        let fraction: Int64 = parts.attoseconds / 1_000_000_000_000_000
        return UInt64(whole + fraction)
    }
}
