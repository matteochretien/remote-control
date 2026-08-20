import Foundation

/// Moves one file over several connections at once.
///
/// A single stream to a server spends most of its life waiting: request a
/// block, wait a round trip, receive it, repeat. Several streams overlap those
/// waits, which is why a NAS that manages 8 MB/s on one connection often
/// manages three times that on four — the bottleneck was latency, not the disk.
///
/// The file is cut into equal ranges, each range is copied by its own
/// connection, and the destination is filled in place. That needs ranged reads
/// at one end and ranged writes at the other; `TransferEngine` checks before
/// coming here and falls back to a plain whole-file copy when either is
/// missing (FTP uploads, anything under `sudo`).
enum SegmentedTransfer {
    /// Copy `size` bytes from one endpoint to the other, in parallel ranges.
    ///
    /// Works server-to-server as well as to and from the disk: a range read
    /// from one server is written straight to the other, with no staging file
    /// in between. The one arrangement this can't take is two endpoints sharing
    /// a connection pool, where a worker could end up waiting for a connection
    /// its own caller is holding; `TransferEngine` checks that before calling.
    static func copy(
        from source: FileAccess,
        path sourcePath: String,
        to destination: FileAccess,
        path destinationPath: String,
        size: UInt64,
        tuning: TransferTuning,
        budget: Int,
        retries: RetryPolicy = .none,
        progress: ProgressHandler?
    ) async throws {
        precondition(source.canLeaseIndependently(of: destination), "would nest leases on one pool")

        let segments = tuning.segments(forSize: size, budget: budget)
        // On a borrowed connection, and released again before any segment
        // starts: doing it on the session's own connection would queue behind
        // whatever that one is already carrying.
        try await destination.withWorker { worker in
            try await worker.createEmpty(destinationPath, size: size)
        }
        guard size > 0 else {
            progress?(.done(0))
            return
        }

        let counter = ByteCounter(expected: size, report: progress)
        let chunkSize = tuning.chunkSize

        try await withThrowingTaskGroup(of: Void.self) { group in
            for segment in segments {
                group.addTask {
                    try await copySegment(
                        segment,
                        from: source, path: sourcePath,
                        to: destination, path: destinationPath,
                        chunkSize: chunkSize,
                        retries: retries,
                        counter: counter
                    )
                }
            }
            try await group.waitForAll()
        }

        progress?(.done(size))
    }

    /// One range, on one leased connection at each end.
    ///
    /// A failed attempt resumes from where the bytes stopped arriving rather
    /// than starting the slice again: everything already written is on disk (or
    /// on the far server) at the right offset, so there's nothing to undo. On a
    /// flaky link that's the difference between a large file eventually
    /// finishing and it never getting there at all.
    private static func copySegment(
        _ range: Range<UInt64>,
        from source: FileAccess,
        path sourcePath: String,
        to destination: FileAccess,
        path destinationPath: String,
        chunkSize: Int,
        retries: RetryPolicy,
        counter: ByteCounter
    ) async throws {
        let progressed = SegmentCursor(start: range.lowerBound)

        try await withRetries(
            retries,
            recover: { _ in
                await source.recoverFromTransportFailure()
                await destination.recoverFromTransportFailure()
            }
        ) {
            let remaining = progressed.position..<range.upperBound
            guard !remaining.isEmpty else { return }

            // Landing on the disk: hand the whole slice to the client and let
            // it keep one connection open for the lot. Over FTP that's the
            // difference between one login per slice and one per chunk.
            if destination.isLocal, source.supportsSliceToDisk {
                let target = URL(fileURLWithPath: destinationPath)
                return try await source.withWorker { reader in
                    try await reader.downloadSlice(sourcePath, range: remaining, to: target) { count in
                        progressed.advance(by: count)
                        Task { await counter.add(count) }
                    }
                }
            }

            // Two leases at once, but never from the same pool, so neither can
            // be waiting on a connection the other holds.
            try await source.withWorker { reader in
                try await destination.withWorker { writer in
                    var offset = remaining.lowerBound
                    while offset < remaining.upperBound {
                        try Task.checkCancellation()
                        let want = Int(min(UInt64(chunkSize), remaining.upperBound - offset))
                        let data = try await reader.read(sourcePath, offset: offset, length: want)
                        guard !data.isEmpty else {
                            throw TransferError.operationFailed(
                                "\((sourcePath as NSString).lastPathComponent) ended sooner than its "
                                + "size said it would — it may have changed while being copied."
                            )
                        }
                        try await writer.write(destinationPath, offset: offset, data: data)
                        offset += UInt64(data.count)
                        progressed.advance(by: data.count)
                        await counter.add(data.count)
                    }
                }
            }
        }
    }
}

/// How far into a slice the bytes actually got, so a retry knows where to pick
/// up. Shared between the attempt that failed and the one that follows it.
private final class SegmentCursor: @unchecked Sendable {
    private let lock = NSLock()
    private var offset: UInt64

    init(start: UInt64) { offset = start }

    var position: UInt64 { lock.withLock { offset } }
    func advance(by count: Int) { lock.withLock { offset += UInt64(count) } }
}
