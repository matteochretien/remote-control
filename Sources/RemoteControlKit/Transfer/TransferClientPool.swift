import Foundation

/// A borrowed connection, handed back to the pool when the work is done.
public struct ClientLease: Sendable {
    public let client: TransferClient
    /// The pool's own slot number; nil for the session's original connection,
    /// which the pool lends out but never closes.
    let slot: Int?
}

/// A small set of interchangeable connections to one server.
///
/// Every protocol here funnels a session through a single request/response
/// stream — libssh2 isn't thread-safe, a curl handle does one transfer at a
/// time, an SMB session is an actor — so more files at once means more
/// connections, not more threads. This lends them out and puts a ceiling on how
/// many exist.
///
/// The session's original connection is slot nil: it's part of the pool from
/// the start, so a limit of 1 behaves exactly like the old single-connection
/// code and dials nothing extra. Additional connections are opened only when
/// someone actually asks for one, and closed again once the transfer that
/// wanted them is over.
public actor TransferClientPool {
    /// Builds an unconnected client for this server. The pool connects it.
    public typealias Factory = @Sendable () -> TransferClient

    private let factory: Factory
    private let primary: TransferClient
    /// The throughput ceiling every connection in the pool shares.
    private let gate: RateGate?

    /// Ceiling on live connections, primary included. Lowered permanently if
    /// the server refuses an extra one.
    private var limit: Int
    private var created = 1  // the primary
    private var available: [ClientLease] = []
    private var waiters: [CheckedContinuation<ClientLease, Never>] = []
    /// Set while extras are being retired: leases handed back get closed rather
    /// than parked.
    private var drainingExtras = false

    public init(primary: TransferClient, limit: Int, gate: RateGate? = nil, factory: @escaping Factory) {
        self.primary = primary
        self.limit = max(1, limit)
        self.gate = gate
        self.factory = factory
        self.available = [ClientLease(client: primary, slot: nil)]
    }

    /// How many connections may run at once.
    public var capacity: Int { limit }

    /// Raise or lower the ceiling. Lowering doesn't close anything that's busy;
    /// the extras retire as they come back.
    public func setLimit(_ newLimit: Int) {
        limit = max(1, newLimit)
    }

    // MARK: - Leasing

    /// Borrow a connection, opening a new one if the pool is under its ceiling
    /// and everything else is busy. Waits when the ceiling is reached.
    public func acquire() async throws -> ClientLease {
        if let lease = available.popLast() { return lease }

        if created < limit {
            created += 1
            let slot = created - 1
            do {
                let client = factory()
                try await client.connect()
                await client.setRateGate(gate)
                return ClientLease(client: client, slot: slot)
            } catch {
                created -= 1
                // A server that won't take another connection isn't a failed
                // transfer — it's a smaller pool. Remember that, and wait for
                // one of the connections that did work.
                limit = max(1, created)
                if let lease = available.popLast() { return lease }
                return await waitForClient()
            }
        }

        if let lease = available.popLast() { return lease }
        return await waitForClient()
    }

    private func waitForClient() async -> ClientLease {
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    /// Give a connection back. Hands it straight to whoever is waiting.
    public func release(_ lease: ClientLease) async {
        if drainingExtras, lease.slot != nil, waiters.isEmpty {
            created -= 1
            await lease.client.disconnect()
            return
        }
        if !waiters.isEmpty {
            let waiter = waiters.removeFirst()
            waiter.resume(returning: lease)
        } else {
            available.append(lease)
        }
    }

    /// Borrow a connection for the duration of `body`, always giving it back.
    ///
    /// `nonisolated` so the body runs wherever the caller is rather than being
    /// pulled onto this actor — the whole point is that several of them run at
    /// the same time.
    public nonisolated func withLease<T>(_ body: (TransferClient) async throws -> T) async throws -> T {
        let lease = try await acquire()
        do {
            let value = try await body(lease.client)
            await release(lease)
            return value
        } catch {
            await release(lease)
            throw error
        }
    }

    // MARK: - Teardown

    /// Close the connections opened on top of the session's own, keeping the
    /// primary. Called when a batch of transfers finishes, so idle sockets
    /// don't sit open on the server for the rest of the session.
    public func retireExtras() async {
        drainingExtras = true
        let idleExtras = available.filter { $0.slot != nil }
        available.removeAll { $0.slot != nil }
        created -= idleExtras.count
        for lease in idleExtras { await lease.client.disconnect() }
        drainingExtras = false
    }

    /// Everything the pool opened is closed. The primary belongs to the
    /// session, which disconnects it itself.
    public func shutDown() async {
        await retireExtras()
        available.removeAll()
        for waiter in waiters { waiter.resume(returning: ClientLease(client: primary, slot: nil)) }
        waiters.removeAll()
    }
}
