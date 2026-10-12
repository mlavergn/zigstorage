import CInferiseStorage
import Foundation

/// What `StorageNode.openFile(mode:create:truncate:)` opens a file for.
public enum StorageOpenMode: Sendable, CaseIterable {
    /// Read only, from the start.
    case read
    /// Write only, from the start, over what is there.
    case write
    /// Write only, from the end the file had when it was opened — not `O_APPEND`,
    /// so a second writer appending meanwhile is overwritten rather than followed.
    case append

    /// The core's spelling of this mode.
    var cValue: inferise_storage_open_mode {
        switch self {
        case .read:
            INFERISE_STORAGE_OPEN_READ
        case .write:
            INFERISE_STORAGE_OPEN_WRITE
        case .append:
            INFERISE_STORAGE_OPEN_APPEND
        }
    }
}
