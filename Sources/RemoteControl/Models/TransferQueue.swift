import Foundation
import Observation
import RemoteControlKit

/// Tracks in-flight and completed file transfers for display in the transfer panel.
@MainActor
@Observable
final class TransferQueue {
    enum Direction {
        case download, upload, copy

        var symbol: String {
            switch self {
            case .download: return "arrow.down"
            case .upload: return "arrow.up"
            case .copy: return "arrow.left.arrow.right"
            }
        }
    }

    enum State: Equatable {
        case running
        /// An attempt failed and the next one is waiting to start.
        case retrying(String)
        case completed
        case failed(String)

        var isFinished: Bool {
            switch self {
            case .completed, .failed: return true
            case .running, .retrying: return false
            }
        }
    }

    /// Everything needed to run one file again from the Retry button.
    struct RetryContext: Sendable {
        let file: PlannedFile
        let source: FileAccess
        let destination: FileAccess
    }

    struct Item: Identifiable {
        let id = UUID()
        let name: String
        /// e.g. "This Mac → hetzner", shown under the file name.
        let route: String
        let direction: Direction
        var progress: Double = 0
        var bytesCompleted: UInt64 = 0
        var bytesTotal: UInt64 = 0
        /// Smoothed throughput for this file, in bytes per second.
        var bytesPerSecond: Double = 0
        var state: State = .running
        /// Attempts made so far, for "Attempt 2 of 3" in the row.
        var attempt: Int = 1
        var maxAttempts: Int = 1
        /// Set once the transfer is over, so a failed row can offer a retry.
        var retryContext: RetryContext?

        /// The estimator behind `bytesPerSecond`; kept per item so several
        /// files in flight each report their own speed.
        fileprivate var rate = RateEstimator()

        /// "12.4 MB of 512 MB · 8.1 MB/s", give or take what's known.
        var detail: String {
            var parts: [String] = []
            if bytesTotal > 0 {
                parts.append("\(Self.size(bytesCompleted)) of \(Self.size(bytesTotal))")
            } else if bytesCompleted > 0 {
                parts.append(Self.size(bytesCompleted))
            }
            if state == .running, bytesPerSecond > 1 {
                parts.append("\(Self.size(UInt64(bytesPerSecond)))/s")
            }
            if maxAttempts > 1, attempt > 1 {
                parts.append("attempt \(attempt) of \(maxAttempts)")
            }
            return parts.joined(separator: " · ")
        }

        static func size(_ bytes: UInt64) -> String {
            Int64(bytes).formatted(.byteCount(style: .file))
        }
    }

    var items: [Item] = []

    /// Completed rows worth keeping around. A folder of thousands of files
    /// would otherwise leave thousands of rows nobody will scroll through.
    private static let historyLimit = 100

    var hasActivity: Bool { items.contains { !$0.state.isFinished } }
    var activeCount: Int { items.filter { !$0.state.isFinished }.count }
    /// Rows that failed for good and could be tried again by hand.
    var retryableItems: [Item] {
        items.filter { if case .failed = $0.state { return $0.retryContext != nil } else { return false } }
    }

    /// Everything moving right now, added up — what you'd compare against the
    /// speed limit.
    var totalBytesPerSecond: Double {
        items.reduce(0) { $0 + ($1.state == .running ? $1.bytesPerSecond : 0) }
    }

    /// The aggregate speed, formatted, or nil when nothing is moving.
    var speedSummary: String? {
        let rate = totalBytesPerSecond
        guard rate > 1 else { return nil }
        return "\(Item.size(UInt64(rate)))/s"
    }

    func begin(name: String, route: String, direction: Direction) -> UUID {
        let item = Item(name: name, route: route, direction: direction)
        items.insert(item, at: 0)
        trimHistory()
        return item.id
    }

    /// A transient failure; another attempt is coming.
    func noteRetry(_ id: UUID, _ notice: RetryNotice) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].attempt = notice.attempt + 1
        items[idx].maxAttempts = notice.of
        items[idx].state = .retrying(PaneModel.message(notice.error))
        items[idx].rate.idle()
        items[idx].bytesPerSecond = 0
    }

    /// Remember how to run this one again, for the Retry button on a failure.
    func setRetryContext(_ id: UUID, _ context: RetryContext) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].retryContext = context
    }

    func update(_ id: UUID, progress: TransferProgress) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        if case .retrying = items[idx].state { items[idx].state = .running }
        items[idx].progress = progress.fraction
        items[idx].bytesCompleted = progress.bytesCompleted
        if progress.bytesTotal > 0 { items[idx].bytesTotal = progress.bytesTotal }
        items[idx].bytesPerSecond = items[idx].rate.record(progress.bytesCompleted)
    }

    func finish(_ id: UUID, state: State) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].state = state
        items[idx].rate.idle()
        items[idx].bytesPerSecond = 0
        if state == .completed {
            items[idx].progress = 1
            if items[idx].bytesTotal > 0 { items[idx].bytesCompleted = items[idx].bytesTotal }
        }
    }

    func clearCompleted() {
        items.removeAll { $0.state.isFinished }
    }

    /// Drop a row without recording an outcome — for work that turned out not
    /// to be possible and is about to be attempted a different way.
    func withdraw(_ id: UUID) {
        items.removeAll { $0.id == id }
    }

    /// Drop the oldest finished rows once there are too many to be useful.
    /// Anything still retryable is kept — it's the row with a button on it.
    private func trimHistory() {
        var seen = 0
        items.removeAll { item in
            guard item.state.isFinished, item.retryContext == nil else { return false }
            seen += 1
            return seen > Self.historyLimit
        }
    }
}
