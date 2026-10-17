import Foundation
import Synchronization

/// A stored property kept behind a lock, for a reference type shared across tasks.
///
/// `StorageNode` is `Sendable` and its attributes are reloaded by whichever task's
/// operation populated them, so a read on one task and a reload on another would
/// otherwise race on `String` and `Date` storage. A wrapper rather than a lock in
/// the node keeps each attribute an ordinary-looking property. Public only because
/// a public property's wrapper must be; nothing outside the package needs it.
@propertyWrapper
public final class StorageGuardedModel<Value: Sendable>: Sendable {
    /// The value, only ever touched under its lock.
    private let storage: Mutex<Value>

    /// The value, read or replaced under the lock.
    public var wrappedValue: Value {
        get { self.storage.withLock { $0 } }
        set { self.storage.withLock { $0 = newValue } }
    }

    /// Guards an initial value.
    /// - Parameter wrappedValue: The value the property starts with.
    public init(wrappedValue: Value) {
        self.storage = Mutex(wrappedValue)
    }

    /// Guards an optional that starts out unknown, so the property needs no `= nil`.
    public init() where Value: ExpressibleByNilLiteral {
        self.storage = Mutex(nil)
    }
}
