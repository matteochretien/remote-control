import Foundation
import Observation
import RemoteControlKit

/// One live server connection. Several can exist at once; panes reference them
/// by id, so either pane can point at any connected server (or the local disk).
@MainActor
@Observable
final class Session: Identifiable {
    enum State: Equatable {
        case connecting
        case connected
        case failed(String)

        var isConnected: Bool { self == .connected }
    }

    let connection: Connection
    var state: State = .connecting
    var client: TransferClient?
    /// Resolved home directory, used as the pane's starting point.
    var startPath: String = "."

    // `connection` is immutable, so identity is safe to read off the main actor.
    nonisolated var id: UUID { connection.id }
    var displayName: String {
        connection.name.isEmpty ? connection.host : connection.name
    }

    init(connection: Connection) {
        self.connection = connection
    }

    /// A `FileAccess` for this session, optionally elevated.
    func access(elevated: Bool = false) -> FileAccess? {
        guard let client else { return nil }
        return FileAccess(client: client, elevated: elevated)
    }
}

/// Identifies what a pane is currently showing.
enum PaneSource: Hashable {
    case local
    case session(UUID)
}
