import CInferiseStorage
import Foundation
import os

/// Diagnostics from the Zig core, forwarded into the unified logging system.
private let storageLog: Logger = Logger(subsystem: "com.inferise.storage", category: "InferiseStorage")

/// Receives the Zig core's diagnostics and re-emits them through `os.Logger`,
/// preserving the subsystem and category the package has always used.
///
/// `scope` and `message` are borrowed for the duration of the call, so both are
/// copied into Swift strings before anything else happens.
private let storageLogCallback: inferise_storage_log_callback = { level, scope, message in
    let scopeText: String = scope.map { String(cString: $0) } ?? "storage"
    let messageText: String = message.map { String(cString: $0) } ?? ""
    switch level {
    case INFERISE_STORAGE_LOG_ERROR: storageLog.error("\(scopeText, privacy: .public): \(messageText, privacy: .public)")
    case INFERISE_STORAGE_LOG_WARN: storageLog.warning("\(scopeText, privacy: .public): \(messageText, privacy: .public)")
    case INFERISE_STORAGE_LOG_INFO: storageLog.info("\(scopeText, privacy: .public): \(messageText, privacy: .public)")
    default: storageLog.debug("\(scopeText, privacy: .public): \(messageText, privacy: .public)")
    }
}

/// Brings the Zig core up once per process and keeps it up.
///
/// The C library is process-global, so this is too. Every entry point that could
/// be the first one a caller touches calls `activate()`, which is idempotent.
public enum StorageRuntimeService {
    /// Guards one-time initialisation.
    private static let activation: NSLock = NSLock()

    /// Whether the core has been brought up.
    nonisolated(unsafe) private static var isActive: Bool = false

    /// Initialises the Zig core if it is not already running.
    ///
    /// Called from every entry point that could be the first one a caller touches,
    /// so no explicit setup step is ever required of them. Reports whether the core
    /// is running, so a caller that cannot proceed without it says so rather than
    /// failing later for a reason that names something else.
    /// - Returns: Whether the core is running.
    @discardableResult
    public static func activate() -> Bool {
        self.activation.lock()
        defer { Self.activation.unlock() }
        guard !self.isActive else { return true }

        let code: inferise_storage_error = inferise_storage_init(nil)
        guard code == INFERISE_STORAGE_OK else {
            storageLog.error("storage init failed: \(code.rawValue, privacy: .public)")
            return false
        }
        Self.routeDiagnostics()
        Self.isActive = true
        return true
    }

    /// Routes the core's diagnostics into `os.Logger`.
    ///
    /// Split out of `activate()` so a test that installs a callback of its own can
    /// hand the route back afterwards.
    static func routeDiagnostics() {
        inferise_storage_set_log_callback(storageLogCallback)
    }

    /// Waits for in-flight work, then releases the core.
    ///
    /// Intended for tests and deliberate shutdown rather than ordinary use: the core is
    /// activated on demand and needs no teardown in a normal process. Idempotent, and
    /// does nothing when the core was never activated. Node handles stay releasable
    /// afterwards, so a `StorageNode` outliving this call is still safe to drop, but
    /// any new operation submitted against one fails until the core is activated again.
    public static func shutDown() {
        self.activation.lock()
        defer { Self.activation.unlock() }
        guard self.isActive else { return }
        inferise_storage_set_log_callback(nil)
        inferise_storage_deinit()
        self.isActive = false
    }

    /// The version reported by the Zig core, which is the package version.
    public static var version: String {
        String(cString: inferise_storage_version())
    }
}
