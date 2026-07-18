import Foundation

/// One end of a browse-or-transfer operation: the local disk, or a connected
/// server — optionally with `sudo` elevation applied to every call.
///
/// Panes and the transfer engine talk to this instead of switching on
/// local-vs-remote (and vs elevated) at every call site.
public struct FileAccess: Sendable {
    /// nil means the local filesystem.
    public let client: TransferClient?
    /// Route operations through `sudo` (SFTP only; ignored elsewhere).
    public var elevated: Bool

    public init(client: TransferClient?, elevated: Bool = false) {
        self.client = client
        self.elevated = elevated
    }

    public static let local = FileAccess(client: nil)

    public var isLocal: Bool { client == nil }

    /// The client cast to its elevatable form, when elevation is both requested
    /// and supported.
    private var elevatable: ElevatableClient? {
        guard elevated, let elevatable = client as? ElevatableClient else { return nil }
        return elevatable
    }

    /// Whether this endpoint could elevate if asked.
    public var supportsElevation: Bool { client is ElevatableClient }

    // MARK: - Paths

    /// Join a directory and a child name using this endpoint's path rules.
    public func join(_ directory: String, _ name: String) -> String {
        isLocal ? (directory as NSString).appendingPathComponent(name)
                : RemotePath.join(directory, name)
    }

    public func parent(of path: String) -> String {
        isLocal ? (path as NSString).deletingLastPathComponent : RemotePath.parent(of: path)
    }

    // MARK: - Operations

    public func home() async throws -> String {
        guard let client else { return LocalFileSystem.homeDirectory }
        return try await client.home()
    }

    public func list(_ path: String) async throws -> [FileEntry] {
        if let elevatable { return try await elevatable.elevatedList(path) }
        guard let client else { return try LocalFileSystem.list(path) }
        return try await client.list(path)
    }

    public func makeDirectory(_ path: String) async throws {
        if let elevatable { return try await elevatable.elevatedMakeDirectory(path) }
        guard let client else { return try LocalFileSystem.makeDirectory(path) }
        try await client.makeDirectory(path)
    }

    public func remove(_ entry: FileEntry) async throws {
        if let elevatable { return try await elevatable.elevatedRemove(entry) }
        guard let client else { return try LocalFileSystem.remove(entry) }
        try await client.remove(entry)
    }

    /// Delete an item, emptying directories first.
    ///
    /// The remote protocols map directory removal onto `rmdir`, which refuses to
    /// touch a non-empty directory — so anything recursive has to be walked here.
    /// Local deletes and elevated `rm -rf` are already recursive, so they go
    /// straight through.
    public func removeRecursively(_ entry: FileEntry) async throws {
        guard entry.isDirectory, !isLocal, elevatable == nil else {
            return try await remove(entry)
        }
        for child in try await list(entry.path) {
            try await removeRecursively(child)
        }
        try await remove(entry)
    }

    public func rename(_ from: String, to newPath: String) async throws {
        if let elevatable { return try await elevatable.elevatedRename(from, to: newPath) }
        guard let client else { return try LocalFileSystem.rename(from, to: newPath) }
        try await client.rename(from, to: newPath)
    }

    /// Copy a remote file down to a local URL. Local-to-local uses a plain copy.
    public func download(_ remote: String, to local: URL, progress: ProgressHandler?) async throws {
        if let elevatable {
            return try await elevatable.elevatedDownload(remote: remote, to: local, progress: progress)
        }
        guard let client else {
            if FileManager.default.fileExists(atPath: local.path) {
                try FileManager.default.removeItem(at: local)
            }
            try LocalFileSystem.copy(remote, to: local.path)
            progress?(1.0)
            return
        }
        try await client.download(remote: remote, to: local, progress: progress)
    }

    /// Send a local file to this endpoint.
    public func upload(_ local: URL, to remote: String, progress: ProgressHandler?) async throws {
        if let elevatable {
            return try await elevatable.elevatedUpload(local: local, to: remote, progress: progress)
        }
        guard let client else {
            if FileManager.default.fileExists(atPath: remote) {
                try FileManager.default.removeItem(atPath: remote)
            }
            try LocalFileSystem.copy(local.path, to: remote)
            progress?(1.0)
            return
        }
        try await client.upload(local: local, to: remote, progress: progress)
    }

    // MARK: - Elevation

    /// Ask the endpoint to confirm sudo works, caching a password first if given.
    /// Throws `.sudoPasswordRequired` when a password is needed and none supplied.
    public func prepareElevation(password: String?) async throws {
        guard let elevatable = client as? ElevatableClient else {
            throw TransferError.unsupported("This protocol can't elevate privileges.")
        }
        if let password, !password.isEmpty {
            await elevatable.cacheSudoPassword(password)
        }
        try await elevatable.verifySudo()
    }

    public func hasElevationCredentials() async -> Bool {
        guard let elevatable = client as? ElevatableClient else { return false }
        return await elevatable.canElevate()
    }

    /// True when the server allows sudo with no password at all.
    public func elevationNeedsNoPassword() async -> Bool {
        guard let elevatable = client as? ElevatableClient else { return false }
        return await elevatable.sudoWorksWithoutPassword()
    }

    /// Wipe any cached sudo password.
    public func forgetElevationCredentials() async {
        guard let elevatable = client as? ElevatableClient else { return }
        await elevatable.forgetSudoPassword()
    }
}
