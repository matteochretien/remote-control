import Foundation

/// A shared throughput ceiling for one server.
///
/// Every worker moving bytes to or from a server asks the same gate for
/// permission before each chunk, so the cap applies to the *connection as a
/// whole* rather than to each parallel stream — four connections under a
/// 5 MB/s gate still add up to 5 MB/s. That's the point of the thing: a slow
/// NAS goes faster with several streams, but only up to the point where it (or
/// the link) starts choking, and this is the knob that stops short of it.
///
/// Reservations are made against a virtual clock instead of by polling: a
/// caller is told how long its bytes have to wait, waits once, and goes. That
/// keeps the gate fair (first to ask, first to send) and cheap.
///
/// Both a blocking and an async wait are offered because the clients differ:
/// libssh2 and libcurl drive their loops on a private dispatch queue and can't
/// suspend, while the SMB client is an actor and must never block a thread.
public final class RateGate: @unchecked Sendable {
    private let lock = NSLock()
    /// 0 means no limit.
    private var bytesPerSecond: Double
    /// The virtual clock: the instant the next reserved byte may leave.
    private var nextSlot: Date
    /// How far the clock may lag behind the present, i.e. how much unused
    /// allowance can accumulate while nothing is being transferred.
    private static let burstWindow: TimeInterval = 0.25

    public init(bytesPerSecond: Double = 0) {
        self.bytesPerSecond = max(0, bytesPerSecond)
        self.nextSlot = Date()
    }

    /// KiB/s convenience, matching how the limit is stored on a connection.
    public convenience init(kibibytesPerSecond: Int) {
        self.init(bytesPerSecond: Double(max(0, kibibytesPerSecond)) * 1024)
    }

    public var limit: Double {
        lock.lock(); defer { lock.unlock() }
        return bytesPerSecond
    }

    public var isLimited: Bool { limit > 0 }

    /// Change the ceiling. Takes effect on the next chunk, so a transfer
    /// already running speeds up or slows down without being restarted.
    public func setLimit(bytesPerSecond newLimit: Double) {
        lock.lock()
        bytesPerSecond = max(0, newLimit)
        // Don't let a spell at a low limit hold back a raised one.
        nextSlot = min(nextSlot, Date())
        lock.unlock()
    }

    public func setLimit(kibibytesPerSecond: Int) {
        setLimit(bytesPerSecond: Double(max(0, kibibytesPerSecond)) * 1024)
    }

    /// Chunk size to move between two waits.
    ///
    /// Under a tight limit a large chunk means a long stall followed by a burst,
    /// which reads as a stuttering progress bar and delays cancellation; a
    /// quarter-second's worth keeps it smooth. Unlimited gates keep the
    /// caller's own size.
    public func chunkSize(preferred: Int) -> Int {
        let rate = limit
        guard rate > 0 else { return preferred }
        let quarterSecond = Int(rate * Self.burstWindow)
        return max(32 * 1024, min(preferred, quarterSecond))
    }

    /// Book `bytes` and return how long the caller must wait first.
    private func reserve(_ bytes: Int) -> TimeInterval {
        guard bytes > 0 else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        guard bytesPerSecond > 0 else { return 0 }

        let now = Date()
        // Allowance is worth nothing once it's older than the burst window.
        let start = max(nextSlot, now.addingTimeInterval(-Self.burstWindow))
        nextSlot = start.addingTimeInterval(Double(bytes) / bytesPerSecond)
        return max(0, start.timeIntervalSince(now))
    }

    /// Blocking wait, for the queue-confined clients.
    public func waitSync(for bytes: Int) {
        let delay = reserve(bytes)
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
    }

    /// Async wait, for actor-based clients and the engine's own loops.
    public func wait(for bytes: Int) async {
        let delay = reserve(bytes)
        if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
    }

    /// Wait until everything booked so far has had its time.
    ///
    /// A caller waits for the slot its bytes *start* in, not for them to
    /// finish — over a long transfer that costs nothing, because each chunk's
    /// wait pays for the one before it. The last chunk has nobody to pay for
    /// it, though, and a transfer that arrived in a single piece is all last
    /// chunk: it would go at full speed under any limit.
    ///
    /// So a client that only finds out about bytes after they've landed —
    /// anything built on URLSession, where the socket is read for us — settles
    /// up here when the transfer ends. With several workers sharing the gate
    /// this waits on the whole queue's clock rather than just its own bytes,
    /// which is the right answer: the ceiling is for the server as a whole.
    public func settleSync() {
        lock.lock()
        let until = nextSlot
        let limited = bytesPerSecond > 0
        lock.unlock()
        guard limited else { return }
        let delay = until.timeIntervalSinceNow
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
    }
}
