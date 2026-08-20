import Foundation

/// How hard to push a transfer: how many files at once, whether to split a
/// large one across connections, and how much to move between pauses.
///
/// The numbers are per endpoint, because they describe a server rather than a
/// job — a fast SFTP box and a wheezing NAS want different answers, and a copy
/// between them respects both.
public struct TransferTuning: Sendable, Equatable {
    /// Files moved at the same time. 1 restores the original serial behaviour.
    public var maxConcurrentFiles: Int
    /// Whether one file may be split across connections when read from here.
    public var allowsSegmentedDownload: Bool
    /// Whether one file may be split across connections when written here.
    public var allowsSegmentedUpload: Bool
    /// Files smaller than this are never split: the extra opens and seeks cost
    /// more than the parallelism wins back.
    public var segmentThreshold: UInt64
    /// Don't split into pieces smaller than this.
    public var minimumSegmentSize: UInt64
    /// Bytes moved between two trips through the rate gate.
    public var chunkSize: Int

    public init(
        maxConcurrentFiles: Int = 4,
        allowsSegmentedDownload: Bool = true,
        allowsSegmentedUpload: Bool = true,
        segmentThreshold: UInt64 = 16 * 1024 * 1024,
        minimumSegmentSize: UInt64 = 8 * 1024 * 1024,
        chunkSize: Int = 4 * 1024 * 1024
    ) {
        self.maxConcurrentFiles = max(1, maxConcurrentFiles)
        self.allowsSegmentedDownload = allowsSegmentedDownload
        self.allowsSegmentedUpload = allowsSegmentedUpload
        self.segmentThreshold = segmentThreshold
        self.minimumSegmentSize = max(1, minimumSegmentSize)
        self.chunkSize = max(32 * 1024, chunkSize)
    }

    /// The local disk. It takes ranged reads and writes without complaint, so
    /// it never stands in the way of splitting a file — whether one gets split
    /// is down to the server at the other end.
    public static let local = TransferTuning(
        maxConcurrentFiles: 4,
        allowsSegmentedDownload: true,
        allowsSegmentedUpload: true
    )

    /// Serial, whole-file transfers — what elevated (sudo) work falls back to.
    public static let serial = TransferTuning(
        maxConcurrentFiles: 1,
        allowsSegmentedDownload: false,
        allowsSegmentedUpload: false
    )

    public init(connection: Connection) {
        self.init(
            maxConcurrentFiles: connection.effectiveParallelTransfers,
            allowsSegmentedDownload: connection.proto.supportsSegmentedDownload,
            allowsSegmentedUpload: connection.proto.supportsSegmentedUpload
        )
    }

    /// The tuning that satisfies both ends of a copy: the slower one wins.
    public func combined(with other: TransferTuning) -> TransferTuning {
        TransferTuning(
            maxConcurrentFiles: min(maxConcurrentFiles, other.maxConcurrentFiles),
            allowsSegmentedDownload: allowsSegmentedDownload && other.allowsSegmentedDownload,
            allowsSegmentedUpload: allowsSegmentedUpload && other.allowsSegmentedUpload,
            segmentThreshold: max(segmentThreshold, other.segmentThreshold),
            minimumSegmentSize: max(minimumSegmentSize, other.minimumSegmentSize),
            chunkSize: min(chunkSize, other.chunkSize)
        )
    }

    /// Split a file of `size` into at most `budget` pieces, or return a single
    /// range when it isn't worth splitting.
    ///
    /// Pieces are equal apart from the last, which mops up the remainder. The
    /// caller gets one range back rather than none when splitting is off, so
    /// there's only ever one code path to write.
    public func segments(forSize size: UInt64, budget: Int) -> [Range<UInt64>] {
        guard size > 0 else { return [0..<0] }
        guard budget > 1, size >= segmentThreshold else { return [0..<size] }

        let byBudget = UInt64(budget)
        let bySize = max(1, size / minimumSegmentSize)
        let count = min(byBudget, bySize)
        guard count > 1 else { return [0..<size] }

        let each = size / count
        return (0..<count).map { index in
            let start = index * each
            let end = index == count - 1 ? size : start + each
            return start..<end
        }
    }
}
