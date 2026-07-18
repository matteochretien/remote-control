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

/// Copies files and folders between any two endpoints — local↔remote,
/// remote↔remote (relayed through a temp file, since no two protocols here can
/// talk to each other directly), and local↔local.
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

    /// Copy one planned file between the two endpoints.
    public static func copyFile(
        _ file: PlannedFile,
        from source: FileAccess,
        to destination: FileAccess,
        progress: @escaping ProgressHandler
    ) async throws {
        switch (source.isLocal, destination.isLocal) {
        case (true, true):
            try await destination.upload(
                URL(fileURLWithPath: file.sourcePath),
                to: file.destinationPath, progress: progress
            )
        case (true, false):
            try await destination.upload(
                URL(fileURLWithPath: file.sourcePath),
                to: file.destinationPath, progress: progress
            )
        case (false, true):
            try await source.download(
                file.sourcePath,
                to: URL(fileURLWithPath: file.destinationPath), progress: progress
            )
        case (false, false):
            // Server to server: stage locally, since SFTP/FTP/SMB can't stream
            // to one another. Each half counts for half the reported progress.
            let staging = try stagingURL(for: file.name)
            defer { try? FileManager.default.removeItem(at: staging) }
            try await source.download(file.sourcePath, to: staging) { fraction in
                progress(fraction * 0.5)
            }
            try await destination.upload(staging, to: file.destinationPath) { fraction in
                progress(0.5 + fraction * 0.5)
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
