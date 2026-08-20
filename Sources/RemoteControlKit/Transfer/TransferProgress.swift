import Foundation

/// How far a transfer has got, in bytes.
///
/// Bytes rather than a bare fraction because everything else here — the speed
/// readout, the throughput limiter, the "45 MB of 300 MB" line — needs a real
/// quantity. `bytesTotal` is 0 when the size isn't known up front (an FTP
/// listing that didn't report one, say), in which case only the byte count is
/// meaningful and `fraction` stays at 0.
public struct TransferProgress: Sendable, Equatable {
    public var bytesCompleted: UInt64
    public var bytesTotal: UInt64

    public init(bytesCompleted: UInt64, bytesTotal: UInt64) {
        self.bytesCompleted = bytesCompleted
        self.bytesTotal = bytesTotal
    }

    /// 0...1, or 0 when the total isn't known.
    public var fraction: Double {
        guard bytesTotal > 0 else { return 0 }
        return min(1, Double(bytesCompleted) / Double(bytesTotal))
    }

    public var isComplete: Bool { bytesTotal > 0 && bytesCompleted >= bytesTotal }

    /// The finished state of a transfer of `total` bytes.
    public static func done(_ total: UInt64) -> TransferProgress {
        TransferProgress(bytesCompleted: total, bytesTotal: total)
    }
}

/// Progress callback. Called repeatedly during a transfer, with a
/// monotonically increasing `bytesCompleted`.
public typealias ProgressHandler = @Sendable (TransferProgress) -> Void

/// Smoothed transfer speed, in bytes per second.
///
/// Raw deltas are far too jumpy to show: a chunk lands, several milliseconds
/// pass with nothing, another lands. So samples feed an exponential moving
/// average whose weight follows the elapsed time — a long gap counts for more
/// than a short one, which keeps the number honest when a transfer stalls.
public struct RateEstimator: Sendable {
    /// Time constant of the average. Long enough to be readable, short enough
    /// to notice a server slowing down.
    private static let timeConstant: TimeInterval = 1.5
    /// Ignore samples closer together than this; they measure scheduling noise.
    private static let minimumInterval: TimeInterval = 0.05

    private var lastBytes: UInt64 = 0
    private var lastSample: Date?
    public private(set) var bytesPerSecond: Double = 0

    public init() {}

    /// Feed the running byte count. Returns the smoothed rate.
    @discardableResult
    public mutating func record(_ bytesCompleted: UInt64, at now: Date = Date()) -> Double {
        guard let last = lastSample else {
            lastSample = now
            lastBytes = bytesCompleted
            return bytesPerSecond
        }
        let elapsed = now.timeIntervalSince(last)
        guard elapsed >= Self.minimumInterval else { return bytesPerSecond }

        // A rewound count (a retried segment) shouldn't read as negative speed.
        let delta = bytesCompleted >= lastBytes ? Double(bytesCompleted - lastBytes) : 0
        let instant = delta / elapsed
        let weight = 1 - exp(-elapsed / Self.timeConstant)
        bytesPerSecond += (instant - bytesPerSecond) * weight

        lastBytes = bytesCompleted
        lastSample = now
        return bytesPerSecond
    }

    /// Mark the transfer as no longer moving, so a finished or stalled item
    /// doesn't keep advertising the speed it had when it stopped.
    public mutating func idle() { bytesPerSecond = 0 }
}

/// Collects byte counts from several concurrent segments of one file and
/// reports a single running total.
///
/// Segments finish out of order and each only knows its own slice, so the
/// total has to be summed somewhere; doing it here keeps `bytesCompleted`
/// monotonic for whoever is drawing the progress bar.
actor ByteCounter {
    private var total: UInt64 = 0
    private let expected: UInt64
    private let report: ProgressHandler?

    init(expected: UInt64, report: ProgressHandler?) {
        self.expected = expected
        self.report = report
    }

    func add(_ bytes: Int) {
        guard bytes > 0 else { return }
        total += UInt64(bytes)
        report?(TransferProgress(bytesCompleted: total, bytesTotal: expected))
    }

    var completed: UInt64 { total }
}

/// Rate-limits progress callbacks.
///
/// A chunked transfer reports every chunk — thousands of times a second on a
/// fast link — and each report ends up hopping to the main actor to redraw a
/// progress bar nobody can read that fast. This drops the ones in between,
/// always letting the final (complete) one through.
public final class ProgressThrottle: @unchecked Sendable {
    private let interval: TimeInterval
    private let downstream: ProgressHandler
    private let lock = NSLock()
    private var lastSent = Date.distantPast

    public init(interval: TimeInterval = 0.05, downstream: @escaping ProgressHandler) {
        self.interval = interval
        self.downstream = downstream
    }

    /// A handler that forwards at most one update per `interval`.
    public var handler: ProgressHandler {
        { [self] progress in
            let now = Date()
            lock.lock()
            let due = progress.isComplete || now.timeIntervalSince(lastSent) >= interval
            if due { lastSent = now }
            lock.unlock()
            if due { downstream(progress) }
        }
    }
}
