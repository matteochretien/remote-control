import Foundation

/// A single file the engine will move, resolved to absolute source and
/// destination paths.
public struct PlannedFile: Sendable, Identifiable {
    public var sourcePath: String
    public var destinationPath: String
    public var name: String
    public var size: UInt64

    public var id: String { sourcePath + "→" + destinationPath }
}

/// The flattened result of walking a selection: every directory to create and
/// every file to copy, in dependency order.
public struct TransferPlan: Sendable {
    public var directories: [String]
    public var files: [PlannedFile]
    /// Source items to delete afterwards, for a move.
    public var sourcesToRemove: [FileEntry]

    public var isEmpty: Bool { directories.isEmpty && files.isEmpty }
    public var totalBytes: UInt64 { files.reduce(0) { $0 + $1.size } }
}

/// What the caller wants to know while a batch of files is moving.
///
/// The engine runs files concurrently, so these are called from several tasks
/// at once and in no particular order; each is tied to one file by the id
/// `start` handed back.
public struct TransferReporter: Sendable {
    /// A file is about to start. Returns an id used for its later updates.
    public var start: @Sendable (PlannedFile) async -> UUID
    /// Fresh byte counts for a file already started.
    public var progress: @Sendable (UUID, TransferProgress) async -> Void
    /// An attempt failed and another is coming.
    public var retrying: @Sendable (UUID, RetryNotice) async -> Void
    /// A file finished; `error` is nil when it landed.
    public var finish: @Sendable (UUID, Error?) async -> Void

    public init(
        start: @escaping @Sendable (PlannedFile) async -> UUID,
        progress: @escaping @Sendable (UUID, TransferProgress) async -> Void,
        retrying: @escaping @Sendable (UUID, RetryNotice) async -> Void = { _, _ in },
        finish: @escaping @Sendable (UUID, Error?) async -> Void
    ) {
        self.start = start
        self.progress = progress
        self.retrying = retrying
        self.finish = finish
    }
}

/// Copies files and folders between any two endpoints — local↔remote,
/// remote↔remote (relayed through a temp file, since no two protocols here can
/// talk to each other directly), and local↔local.
///
/// Work runs in parallel on two levels: several files at a time, and — for a
/// file big enough to be worth it — several ranges of the same file at a time.
/// Both draw on the same budget of connections, so a folder of small files
/// spreads across connections one file each, while a single large file gets
/// them all to itself.
public enum TransferEngine {
    /// Walk `entries` and produce the full list of directories and files.
    public static func plan(
        _ entries: [FileEntry],
        from source: FileAccess,
        to destination: FileAccess,
        destinationDirectory: String,
        move: Bool
    ) async throws -> TransferPlan {
        var directories: [String] = []
        var files: [PlannedFile] = []

        func walk(_ entry: FileEntry, into directory: String) async throws {
            let target = destination.join(directory, entry.name)
            if entry.isDirectory {
                directories.append(target)
                let children = try await source.list(entry.path)
                for child in children.sortedForBrowser() {
                    try await walk(child, into: target)
                }
            } else {
                files.append(PlannedFile(
                    sourcePath: entry.path,
                    destinationPath: target,
                    name: entry.name,
                    size: entry.size
                ))
            }
        }

        for entry in entries {
            try await walk(entry, into: destinationDirectory)
        }

        return TransferPlan(
            directories: directories,
            files: files,
            sourcesToRemove: move ? entries : []
        )
    }

    /// Create every destination directory the plan needs, parents first.
    /// Existing directories are fine; a real problem surfaces on the first file.
    public static func createDirectories(
        for plan: TransferPlan,
        on destination: FileAccess
    ) async {
        for directory in plan.directories {
            try? await destination.makeDirectory(directory)
        }
    }

    /// Delete the originals after a successful move. Folders are emptied first,
    /// since a move can carry a whole tree.
    public static func removeSources(of plan: TransferPlan, from source: FileAccess) async throws {
        for entry in plan.sourcesToRemove {
            try await source.removeRecursively(entry)
        }
    }

    /// Copy every file in the plan, several at a time.
    ///
    /// Returns true when all of them landed. Individual failures are reported
    /// through `reporter` and don't stop the rest of the batch: one unreadable
    /// file in a folder of a thousand shouldn't cost you the other 999.
    @discardableResult
    public static func copy(
        _ plan: TransferPlan,
        from source: FileAccess,
        to destination: FileAccess,
        retries: RetryPolicy = .default,
        reporter: TransferReporter
    ) async -> Bool {
        let files = plan.files
        guard !files.isEmpty else { return true }

        let tuning = source.tuning.combined(with: destination.tuning)
        // Both ends have to agree: the slower one sets the pace.
        let concurrency = max(1, min(source.parallelism, destination.parallelism))
        let lanes = min(concurrency, files.count)
        // Connections left over once every lane has one go to splitting files.
        let segmentBudget = max(1, concurrency / lanes)

        let succeeded = await withTaskGroup(of: Bool.self) { group in
            var next = 0
            var landed = true

            func schedule(_ file: PlannedFile) {
                group.addTask(priority: .utility) {
                    let ticket = await reporter.start(file)
                    // Chunks land hundreds of times a second on a fast link,
                    // and every report ends up on the main actor redrawing a
                    // progress bar. Twenty a second is more than the eye reads.
                    let throttle = ProgressThrottle { progress in
                        Task(priority: .utility) {
                            await reporter.progress(ticket, progress)
                        }
                    }
                    do {
                        // A dropped connection is the commonest way a transfer
                        // fails, and it's rarely anything to do with this file.
                        // Segmented copies retry each slice individually and
                        // pick up where they stopped; a whole-file transfer has
                        // no such luxury and starts again.
                        try await withRetries(
                            retries,
                            onRetry: { notice in await reporter.retrying(ticket, notice) },
                            recover: { _ in await destination.recoverFromTransportFailure()
                                        await source.recoverFromTransportFailure() }
                        ) {
                            try await copyFile(
                                file, from: source, to: destination,
                                tuning: tuning, segmentBudget: segmentBudget,
                                retries: retries, progress: throttle.handler
                            )
                        }
                        await reporter.finish(ticket, nil)
                        return true
                    } catch {
                        await reporter.finish(ticket, error)
                        return false
                    }
                }
            }

            while next < lanes {
                schedule(files[next])
                next += 1
            }
            // Start the next file as each one finishes, so a lane is never idle
            // while work is left.
            for await result in group {
                landed = landed && result
                if next < files.count {
                    schedule(files[next])
                    next += 1
                }
            }
            return landed
        }

        // The spare connections were for this batch; don't leave them open.
        await source.retireWorkers()
        await destination.retireWorkers()
        return succeeded
    }

    /// Copy one planned file between the two endpoints.
    public static func copyFile(
        _ file: PlannedFile,
        from source: FileAccess,
        to destination: FileAccess,
        tuning: TransferTuning = .serial,
        segmentBudget: Int = 1,
        retries: RetryPolicy = .none,
        progress: @escaping ProgressHandler
    ) async throws {
        switch (source.isLocal, destination.isLocal) {
        case (true, true):
            try await destination.upload(
                URL(fileURLWithPath: file.sourcePath),
                to: file.destinationPath, progress: progress
            )
        case (true, false), (false, true):
            try await copyBetweenLocalAndRemote(
                file, from: source, to: destination,
                tuning: tuning, segmentBudget: segmentBudget,
                retries: retries, progress: progress
            )
        case (false, false):
            // Server to server. When one end can read ranges and the other can
            // write them, the bytes go straight across — read a piece from A,
            // write it to B, several pieces at a time — and nothing is staged
            // on disk at all.
            if source.canSplitTransfer(to: destination),
               source.canLeaseIndependently(of: destination) {
                // Ask the server, since the plan's figure came from a listing that
            // may be minutes old — but fall back to it when the server won't
            // say, rather than treating "don't know" as "empty".
            let reported = (try? await source.withWorker { try await $0.size(of: file.sourcePath) }) ?? 0
            let size = reported > 0 ? reported : file.size
                try await SegmentedTransfer.copy(
                    from: source, path: file.sourcePath,
                    to: destination, path: file.destinationPath,
                    size: size, tuning: tuning,
                    budget: size >= tuning.segmentThreshold ? segmentBudget : 1,
                    retries: retries, progress: progress
                )
                return
            }

            // Otherwise (an FTP destination, which can't take a write at an
            // offset) stage the file locally and do it in two halves. Each half
            // counts for half the reported progress, and each is a local↔remote
            // copy, so both can still be split.
            let staging = try stagingURL(for: file.name)
            defer { try? FileManager.default.removeItem(at: staging) }
            let halfway = file.size / 2

            let downloaded = PlannedFile(
                sourcePath: file.sourcePath, destinationPath: staging.path,
                name: file.name, size: file.size
            )
            try await copyBetweenLocalAndRemote(
                downloaded, from: source, to: .local,
                tuning: tuning, segmentBudget: segmentBudget, retries: retries
            ) { partial in
                progress(TransferProgress(
                    bytesCompleted: partial.bytesCompleted / 2, bytesTotal: file.size
                ))
            }

            let uploaded = PlannedFile(
                sourcePath: staging.path, destinationPath: file.destinationPath,
                name: file.name, size: LocalFileSystem.size(of: staging.path)
            )
            try await copyBetweenLocalAndRemote(
                uploaded, from: .local, to: destination,
                tuning: tuning, segmentBudget: segmentBudget, retries: retries
            ) { partial in
                progress(TransferProgress(
                    bytesCompleted: halfway + partial.bytesCompleted / 2, bytesTotal: file.size
                ))
            }
            progress(.done(file.size))
        }
    }

    /// One end local, the other a server: split the file when both ends can
    /// handle ranges and it's big enough to pay for itself, otherwise hand the
    /// whole thing to the protocol client.
    private static func copyBetweenLocalAndRemote(
        _ file: PlannedFile,
        from source: FileAccess,
        to destination: FileAccess,
        tuning: TransferTuning,
        segmentBudget: Int,
        retries: RetryPolicy,
        progress: @escaping ProgressHandler
    ) async throws {
        if segmentBudget > 1, source.canSplitTransfer(to: destination) {
            // The planner's size can be stale (or absent, over FTP); the split
            // has to be made against what's there now.
            // Ask the server, since the plan's figure came from a listing that
            // may be minutes old — but fall back to it when the server won't
            // say, rather than treating "don't know" as "empty".
            let reported = (try? await source.withWorker { try await $0.size(of: file.sourcePath) }) ?? 0
            let size = reported > 0 ? reported : file.size
            if size >= tuning.segmentThreshold {
                try await SegmentedTransfer.copy(
                    from: source, path: file.sourcePath,
                    to: destination, path: file.destinationPath,
                    size: size, tuning: tuning, budget: segmentBudget,
                    retries: retries, progress: progress
                )
                return
            }
        }

        if destination.isLocal {
            try await source.withWorker { worker in
                try await worker.download(
                    file.sourcePath,
                    to: URL(fileURLWithPath: file.destinationPath), progress: progress
                )
            }
        } else {
            try await destination.withWorker { worker in
                try await worker.upload(
                    URL(fileURLWithPath: file.sourcePath),
                    to: file.destinationPath, progress: progress
                )
            }
        }
    }

    private static func stagingURL(for name: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteControl-Relay", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(name)
    }
}
