import Foundation
import Observation
import RemoteControlKit

/// One live server connection. Several can exist at once; panes reference them
/// by id, so either pane can point at any connected server (or the local disk).
///
/// A session is more than its first connection: it also owns the pool of extra
/// connections transfers borrow from, and the throughput gate they all share.
/// Both live here rather than in the pane so that a limit set while a copy is
/// running reaches the copy, and so everything is closed exactly once.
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

    /// Spare connections for parallel transfers, built once the first one is up.
    private(set) var pool: TransferClientPool?
    /// The throughput ceiling every connection to this server obeys.
    let rateGate = RateGate()
    /// The app-wide throttle, folded into this session's own settings.
    private var policy = TransferPolicy.unrestricted

    // `connection` is immutable, so identity is safe to read off the main actor.
    nonisolated var id: UUID { connection.id }
    var displayName: String {
        connection.name.isEmpty ? connection.host : connection.name
    }

    init(connection: Connection) {
        self.connection = connection
    }

    /// Adopt a freshly connected client and stand up the pool behind it.
    ///
    /// `secret` is kept only in the factory closure, which is what a second or
    /// third connection needs to authenticate the same way the first did.
    func adopt(_ client: TransferClient, secret: String?, policy: TransferPolicy) async {
        self.client = client
        self.policy = policy
        let connection = self.connection
        await client.setRateGate(rateGate)
        pool = TransferClientPool(
            primary: client,
            limit: connections,
            gate: rateGate
        ) {
            TransferClientFactory.make(for: connection, secret: secret)
        }
        await applyPolicy(policy)
    }

    /// How many connections this server may use, taking both the connection's
    /// own setting and the app-wide throttle into account.
    private var connections: Int {
        policy.connections(with: connection.effectiveParallelTransfers)
    }

    /// Re-read the throttle. Safe to call at any time — a running transfer sees
    /// the new speed on its next chunk.
    func applyPolicy(_ policy: TransferPolicy) async {
        self.policy = policy
        rateGate.setLimit(
            kibibytesPerSecond: policy.speedLimitKiBps(with: connection.speedLimitKiBps)
        )
        await pool?.setLimit(connections)
    }

    /// A `FileAccess` for this session, optionally elevated.
    func access(elevated: Bool = false) -> FileAccess? {
        guard let client else { return nil }
        var tuning = TransferTuning(connection: connection)
        tuning.maxConcurrentFiles = connections
        return FileAccess(client: client, pool: pool, tuning: tuning, elevated: elevated)
    }

    /// Close every connection this session opened beyond the first. The first
    /// belongs to `AppModel.disconnect`, which closes it after this.
    func shutDownPool() async {
        await pool?.shutDown()
        pool = nil
    }
}

/// Identifies what a pane is currently showing.
enum PaneSource: Hashable {
    /// This Mac, starting at the home folder.
    case local
    /// A mounted disk, identified by its mount point — still this Mac, but
    /// somewhere else on it, and it can go away while the app is running.
    case volume(String)
    case session(UUID)

    /// True when the pane is browsing this Mac, wherever on it.
    var isLocalDisk: Bool {
        if case .session = self { return false }
        return true
    }
}
