import Foundation

/// What's inside a folder, once you've been all the way down.
public struct FolderSize: Sendable, Equatable {
    public var bytes: UInt64
    public var files: Int
    public var folders: Int
    /// True while the walk is still going — the numbers so far, not the answer.
    public var isPartial: Bool

    public init(bytes: UInt64 = 0, files: Int = 0, folders: Int = 0, isPartial: Bool = false) {
        self.bytes = bytes
        self.files = files
        self.folders = folders
        self.isPartial = isPartial
    }

    public static let empty = FolderSize()

    public var formattedBytes: String {
        Int64(bytes).formatted(.byteCount(style: .file))
    }

    /// "4.2 GB · 1,204 files in 87 folders"
    public var summary: String {
        var text = formattedBytes
        if isPartial { text = "at least " + text }
        let fileWord = files == 1 ? "file" : "files"
        text += " · \(files.formatted()) \(fileWord)"
        if folders > 0 {
            text += " in \(folders.formatted()) \(folders == 1 ? "folder" : "folders")"
        }
        return text
    }

    static func + (lhs: FolderSize, rhs: FolderSize) -> FolderSize {
        FolderSize(
            bytes: lhs.bytes + rhs.bytes,
            files: lhs.files + rhs.files,
            folders: lhs.folders + rhs.folders,
            isPartial: lhs.isPartial || rhs.isPartial
        )
    }
}

/// A client whose server can measure a folder itself.
///
/// Walking a tree over a remote protocol costs one round trip per directory,
/// which on a deep tree over a slow link is minutes of waiting for a number.
/// A server that will run a command can answer in one.
public protocol FolderMeasurable: TransferClient {
    /// Total bytes, files and folders under `path`. Throws `.unsupported` when
    /// the server won't run the command, so the caller can walk it instead.
    func measureFolder(_ path: String) async throws -> FolderSize
}

public extension FileAccess {
    /// Add up everything under `path`.
    ///
    /// Directory listings are the expensive part, so subdirectories are walked
    /// several at a time on separate connections — the same pool the transfers
    /// use. `progress` is called as the total grows, because on a large tree the
    /// running count is the difference between "working" and "hung".
    ///
    /// Folders that can't be read are skipped rather than failing the whole
    /// measurement, and the result says so by staying `isPartial`: a folder you
    /// have no permission to enter shouldn't cost you the figure for everything
    /// else.
    func folderSize(
        of path: String,
        progress: (@Sendable (FolderSize) -> Void)? = nil
    ) async throws -> FolderSize {
        // Ask the server first, if it can answer.
        if !elevated, let measurable = client as? FolderMeasurable {
            if let measured = try? await measurable.measureFolder(path) {
                progress?(measured)
                return measured
            }
        }

        let running = FolderTally(report: progress)
        try await walk(path, into: running)
        return await running.finish()
    }

    /// Depth-first, but with the directories at each level measured in parallel.
    private func walk(_ path: String, into tally: FolderTally) async throws {
        try Task.checkCancellation()

        let entries: [FileEntry]
        do {
            entries = try await withWorker { try await $0.list(path) }
        } catch {
            // Unreadable, or gone since the listing that led us here.
            await tally.noteUnreadable()
            return
        }

        var subdirectories: [String] = []
        var here = FolderSize()
        for entry in entries where !entry.isSymlink {
            if entry.isDirectory {
                here.folders += 1
                subdirectories.append(entry.path)
            } else {
                here.files += 1
                here.bytes += entry.size
            }
        }
        await tally.add(here)

        // One task per subdirectory, capped at what the endpoint allows so a
        // wide tree doesn't ask for a hundred connections at once.
        let lanes = max(1, parallelism)
        var index = 0
        try await withThrowingTaskGroup(of: Void.self) { group in
            while index < subdirectories.count, index < lanes {
                let next = subdirectories[index]
                group.addTask(priority: .utility) { try await self.walk(next, into: tally) }
                index += 1
            }
            while try await group.next() != nil {
                guard index < subdirectories.count else { continue }
                let next = subdirectories[index]
                group.addTask(priority: .utility) { try await self.walk(next, into: tally) }
                index += 1
            }
        }
    }
}

/// The running total, shared by every task in the walk.
private actor FolderTally {
    private var total = FolderSize()
    private var skippedAnything = false
    private let report: (@Sendable (FolderSize) -> Void)?
    /// Reporting every directory would be thousands of updates on a big tree.
    private var lastReport = Date.distantPast

    init(report: (@Sendable (FolderSize) -> Void)?) {
        self.report = report
    }

    func add(_ amount: FolderSize) {
        total = total + amount
        let now = Date()
        guard now.timeIntervalSince(lastReport) > 0.1 else { return }
        lastReport = now
        var snapshot = total
        snapshot.isPartial = true
        report?(snapshot)
    }

    func noteUnreadable() { skippedAnything = true }

    func finish() -> FolderSize {
        var final = total
        final.isPartial = skippedAnything
        report?(final)
        return final
    }
}
