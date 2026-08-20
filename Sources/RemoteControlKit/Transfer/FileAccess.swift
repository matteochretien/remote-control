import Foundation

/// One end of a browse-or-transfer operation: the local disk, or a connected
/// server — optionally with `sudo` elevation applied to every call.
///
/// Panes and the transfer engine talk to this instead of switching on
/// local-vs-remote (and vs elevated) at every call site.
public struct FileAccess: Sendable {
    /// nil means the local filesystem.
    public let client: TransferClient?
    /// Spare connections to the same server, for moving several files (or
    /// several pieces of one file) at once. nil means "this one connection".
    public let pool: TransferClientPool?
    /// How hard this endpoint may be pushed.
    public var tuning: TransferTuning
    /// Route operations through `sudo` (SFTP only; ignored elsewhere).
    public var elevated: Bool

    public init(
        client: TransferClient?,
        pool: TransferClientPool? = nil,
        tuning: TransferTuning = .local,
        elevated: Bool = false
    ) {
        self.client = client
        self.pool = pool
        self.tuning = tuning
        self.elevated = elevated
    }

    public static let local = FileAccess(client: nil, tuning: .local)

    public var isLocal: Bool { client == nil }

    /// The client cast to its elevatable form, when elevation is both requested
    /// and supported.
    private var elevatable: ElevatableClient? {
        guard elevated, let elevatable = client as? ElevatableClient else { return nil }
        return elevatable
    }

    /// Whether this endpoint could elevate if asked.
    public var supportsElevation: Bool { client is ElevatableClient }

    // MARK: - Parallelism

    /// How many transfers this endpoint will run at once.
    ///
    /// Elevated access is deliberately serial: every privileged operation goes
    /// through a `sudo` exec channel on the one session that holds the cached
    /// credential, so a second connection would have to ask for the password
    /// all over again.
    public var parallelism: Int { elevated ? 1 : tuning.maxConcurrentFiles }

    /// Can a slice of a file be pulled from here straight onto the local disk?
    ///
    /// This is the cheap way to split a download — one connection per slice —
    /// and the only way FTP can be split at all.
    public var supportsSliceToDisk: Bool {
        if elevated || !tuning.allowsSegmentedDownload { return false }
        return isLocal || client is RangedFileDownloadable
    }

    /// Can arbitrary pieces be read from here, in any order, for any
    /// destination? Needed when the other end is another server rather than the
    /// disk, since then there's nowhere to stream a whole slice into.
    public var supportsRangedRead: Bool {
        if elevated || !tuning.allowsSegmentedDownload { return false }
        return isLocal || client is RandomAccessReadable
    }

    /// Can a single file be written piecewise here?
    public var supportsRangedWrite: Bool {
        if elevated || !tuning.allowsSegmentedUpload { return false }
        return isLocal || client is RandomAccessWritable
    }

    /// Whether a file coming *from* here can be split, by either route: a whole
    /// slice streamed onto the disk, or pieces read and written by offset.
    /// Streaming is preferred where both are possible — it holds one connection
    /// for the slice instead of reopening per chunk.
    public func canSplitTransfer(to destination: FileAccess) -> Bool {
        if destination.isLocal, supportsSliceToDisk { return true }
        return supportsRangedRead && destination.supportsRangedWrite
    }

    /// Pull `range` of `path` onto the local disk at the matching offset.
    public func downloadSlice(
        _ path: String,
        range: Range<UInt64>,
        to local: URL,
        received: @escaping @Sendable (Int) -> Void
    ) async throws {
        if isLocal {
            let data = try LocalFileSystem.read(path, offset: range.lowerBound, length: range.count)
            try LocalFileSystem.write(local.path, offset: range.lowerBound, data: data)
            received(data.count)
            return
        }
        guard let reader = client as? RangedFileDownloadable else {
            throw TransferError.unsupported("This connection can't fetch part of a file.")
        }
        try await reader.downloadRange(path, range: range, to: local, received: received)
    }

    /// The same server session as `other` — both panes pointing at one server.
    ///
    /// Worth knowing about: a copy between two folders on one server never has
    /// to touch the network at all if the server will do it itself.
    public func sharesEndpoint(with other: FileAccess) -> Bool {
        guard let mine = client as AnyObject?, let theirs = other.client as AnyObject? else {
            return isLocal && other.isLocal
        }
        return mine === theirs
    }

    /// Whether a worker on this endpoint and one on `other` can be held at the
    /// same time. False when both would come out of the same pool, which is the
    /// one way a parallel copy could wait on itself.
    public func canLeaseIndependently(of other: FileAccess) -> Bool {
        guard let mine = pool, let theirs = other.pool else { return true }
        return mine !== theirs
    }

    /// Can the server copy a file for us, without the bytes crossing the wire?
    public var supportsServerSideCopy: Bool {
        !elevated && client is ServerSideCopyable
    }

    /// Ask the server to copy `from` to `to` itself. Throws `.unsupported` when
    /// the server turns out not to allow it after all, which is the caller's
    /// cue to fall back to copying the bytes through.
    public func copyOnServer(_ from: FileEntry, to newPath: String) async throws {
        guard let copier = client as? ServerSideCopyable, !elevated else {
            throw TransferError.unsupported("This connection can't copy files on the server.")
        }
        try await copier.copyOnServer(from: from.path, to: newPath, isDirectory: from.isDirectory)
    }

    /// Run `body` against an independent connection to this endpoint.
    ///
    /// The local disk and elevated sessions have nothing to lease, so they just
    /// run the body as-is. **Never call this while already holding a lease on
    /// the same endpoint** — the pool has a fixed ceiling, so a nested request
    /// would wait on a connection its own caller is holding.
    public func withWorker<T>(_ body: (FileAccess) async throws -> T) async throws -> T {
        guard !elevated, let pool else { return try await body(self) }
        return try await pool.withLease { client in
            try await body(FileAccess(client: client, pool: nil, tuning: tuning, elevated: false))
        }
    }

    /// Close the extra connections opened for a batch of transfers.
    public func retireWorkers() async {
        await pool?.retireExtras()
    }

    /// Put this endpoint back in a usable state after the link died, so the
    /// next attempt isn't made on a connection already known to be broken.
    public func recoverFromTransportFailure() async {
        guard let client else { return }
        await client.recoverFromTransportFailure()
    }

    /// The size of a file, for planning a split. Returns 0 for "don't know" —
    /// an endpoint with no way to ask, or a server that won't answer — which
    /// the caller resolves from the plan rather than treating as an empty file.
    public func size(of path: String) async throws -> UInt64 {
        if isLocal {
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            return (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        }
        guard let readable = client as? RandomAccessReadable else { return 0 }
        return try await readable.fileSize(path)
    }

    /// Read a byte range. Local files are read directly; a remote endpoint must
    /// be `RandomAccessReadable`, which `supportsRangedRead` has checked.
    public func read(_ path: String, offset: UInt64, length: Int) async throws -> Data {
        if isLocal { return try LocalFileSystem.read(path, offset: offset, length: length) }
        guard let readable = client as? RandomAccessReadable else {
            throw TransferError.unsupported("This connection can't read part of a file.")
        }
        return try await readable.readRange(path, offset: offset, length: length)
    }

    /// Create (or truncate) a file ready for ranged writes.
    public func createEmpty(_ path: String, size: UInt64) async throws {
        if isLocal { return try LocalFileSystem.createEmpty(path, size: size) }
        guard let writable = client as? RandomAccessWritable else {
            throw TransferError.unsupported("This connection can't write part of a file.")
        }
        try await writable.createEmpty(path, size: size)
    }

    /// Write a byte range into a file made by `createEmpty`.
    public func write(_ path: String, offset: UInt64, data: Data) async throws {
        if isLocal { return try LocalFileSystem.write(path, offset: offset, data: data) }
        guard let writable = client as? RandomAccessWritable else {
            throw TransferError.unsupported("This connection can't write part of a file.")
        }
        try await writable.writeRange(path, offset: offset, data: data)
    }

    // MARK: - Paths

    /// Join a directory and a child name using this endpoint's path rules.
    public func join(_ directory: String, _ name: String) -> String {
        isLocal ? (directory as NSString).appendingPathComponent(name)
                : RemotePath.join(directory, name)
    }

    public func parent(of path: String) -> String {
        isLocal ? (path as NSString).deletingLastPathComponent : RemotePath.parent(of: path)
    }

    /// Turn a path the user typed into one this endpoint can list, taking
    /// anything relative from `current`.
    public func resolve(_ input: String, from current: String) -> String {
        isLocal ? LocalFileSystem.resolve(input, from: current)
                : RemotePath.resolve(input, from: current)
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
            progress?(.done(LocalFileSystem.size(of: local.path)))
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
            progress?(.done(LocalFileSystem.size(of: remote)))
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
