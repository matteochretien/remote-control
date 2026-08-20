import Foundation
import Network
import SMBClient

/// SMB2/3 client backed by the pure-Swift SMBClient package.
///
/// Two browsing modes:
///  • **Share configured** — paths are relative to that one share, and "/" is its
///    root, exactly like a normal remote filesystem.
///  • **No share configured** — "/" lists the server's shares as folders, and the
///    first path component selects one. The tree connection is switched lazily as
///    you navigate between shares.
public actor SMBTransferClient: TransferClient {
    private let connection: RemoteControlShared.Connection
    private let password: String?
    private var client: SMBClient?

    /// The share pinned by the connection settings, if any.
    private let fixedShare: String?
    /// The share currently tree-connected.
    private var attachedShare: String?
    /// Shared throughput ceiling for this server, waited on between chunks.
    private var rateGate: RateGate?

    public init(connection: RemoteControlShared.Connection, password: String?) {
        self.connection = connection
        self.password = password
        let configured = connection.shareName?.trimmingCharacters(in: .whitespaces)
        self.fixedShare = (configured?.isEmpty ?? true) ? nil : configured
    }

    /// True when the root of this connection lists shares rather than files.
    private var browsesShares: Bool { fixedShare == nil }

    // MARK: - TransferClient

    public func connect() async throws {
        let client = SMBClient(host: connection.host, port: connection.port)
        do {
            try await client.login(
                username: connection.username.isEmpty ? nil : connection.username,
                password: password
            )
        } catch {
            throw Self.loginFailure(error, host: connection.host, port: connection.port)
        }
        self.client = client

        // With a pinned share, attach now so a bad share name fails fast.
        if let fixedShare {
            do {
                _ = try await client.connectShare(fixedShare)
                attachedShare = fixedShare
            } catch {
                self.client = nil
                throw TransferError.connectionFailed(
                    "Could not connect to share \"\(fixedShare)\": \(error.localizedDescription)"
                )
            }
        }
    }

    public func home() async throws -> String { "/" }

    public func list(_ path: String) async throws -> [FileEntry] {
        let client = try requireClient()
        let location = try resolve(path)

        guard let share = location.share else {
            // Root of a share-browsing connection: enumerate the shares.
            //
            // The library only attaches the IPC$ tree that share enumeration
            // needs when no tree is currently attached — otherwise it reuses
            // whatever tree is connected and tries to open the srvsvc pipe on a
            // plain disk share, which fails. So drop any attached share first;
            // this happens whenever you navigate back up to the root.
            if attachedShare != nil {
                _ = try? await client.disconnectShare()
                attachedShare = nil
            }
            let shares: [Share]
            do {
                shares = try await client.listShares()
            } catch {
                throw Self.shareListingFailure(error, host: connection.host)
            }
            return shares
                .filter { !$0.type.contains(.ipc) && !$0.type.contains(.printQueue) }
                .map { share in
                    FileEntry(
                        path: "/" + share.name,
                        name: share.name,
                        isDirectory: true,
                        // Administrative shares (C$, ADMIN$) read as hidden.
                        isHidden: share.name.hasSuffix("$")
                    )
                }
        }

        try await attach(share, on: client)
        let files = try await client.listDirectory(path: location.relative)
        return files.compactMap { file in
            if file.name == "." || file.name == ".." { return nil }
            return FileEntry(
                path: RemotePath.join(path, file.name),
                name: file.name,
                isDirectory: file.isDirectory,
                isSymlink: false,
                size: file.size,
                modified: file.lastWriteTime,
                // SMB has DOS attributes, not POSIX modes, so permissions stay nil.
                isHidden: file.isHidden || file.name.hasPrefix(".")
            )
        }
    }

    /// Copy a file down, a chunk at a time.
    ///
    /// The library ships a one-call `download`, but it fixes the chunk size,
    /// reports only a fraction, and gives no opening to pace the transfer. The
    /// loop is short enough to own, and owning it is what makes a speed limit
    /// and an honest byte count possible.
    public func download(remote: String, to local: URL, progress: ProgressHandler?) async throws {
        FileManager.default.createFile(atPath: local.path, contents: nil)
        guard let output = FileHandle(forWritingAtPath: local.path) else {
            throw TransferError.operationFailed("Could not create local file \(local.path)")
        }
        defer { try? output.close() }

        try await withReadHandle(remote) { file, session in
            let chunk = self.chunkSize(preferred: Int(session.maxReadSize))
            var offset: UInt64 = 0
            while offset < file.size {
                try Task.checkCancellation()
                let want = UInt32(min(UInt64(chunk), file.size - offset))
                await self.rateGate?.wait(for: Int(want))
                let response = try await session.read(fileId: file.id, offset: offset, length: want)
                if response.buffer.isEmpty { break }
                output.write(response.buffer)
                offset += UInt64(response.buffer.count)
                progress?(TransferProgress(bytesCompleted: offset, bytesTotal: file.size))
            }
            progress?(.done(file.size))
        }
    }

    public func upload(local: URL, to remote: String, progress: ProgressHandler?) async throws {
        guard let input = FileHandle(forReadingAtPath: local.path) else {
            throw TransferError.operationFailed("Could not read local file \(local.path)")
        }
        defer { try? input.close() }
        let total = LocalFileSystem.size(of: local.path)

        try await withWriteHandle(remote, truncating: true) { file, session in
            let chunk = self.chunkSize(preferred: Int(session.maxWriteSize))
            var offset: UInt64 = 0
            while true {
                try Task.checkCancellation()
                let data = input.readData(ofLength: chunk)
                if data.isEmpty { break }
                await self.rateGate?.wait(for: data.count)
                try await session.write(data: data, fileId: file.id, offset: offset)
                offset += UInt64(data.count)
                progress?(TransferProgress(bytesCompleted: offset, bytesTotal: total))
            }
            progress?(.done(total))
        }
    }

    public func setRateGate(_ gate: RateGate?) async { rateGate = gate }

    public func makeDirectory(_ path: String) async throws {
        let client = try requireClient()
        let location = try requireFile(path)
        try await attach(location.share, on: client)
        try await client.createDirectory(path: location.relative)
    }

    public func remove(_ entry: FileEntry) async throws {
        let client = try requireClient()
        let location = try requireFile(entry.path)
        try await attach(location.share, on: client)
        if entry.isDirectory {
            try await client.deleteDirectory(path: location.relative)
        } else {
            try await client.deleteFile(path: location.relative)
        }
    }

    public func rename(_ from: String, to newPath: String) async throws {
        let client = try requireClient()
        let source = try requireFile(from)
        let target = try requireFile(newPath)
        guard source.share == target.share else {
            throw TransferError.unsupported("Renaming across SMB shares isn't supported.")
        }
        try await attach(source.share, on: client)
        try await client.rename(from: source.relative, to: target.relative)
    }

    public func disconnect() async {
        guard let client else { return }
        if attachedShare != nil { _ = try? await client.disconnectShare() }
        _ = try? await client.logoff()
        self.client = nil
        attachedShare = nil
    }

    // MARK: - Path resolution

    /// Where a displayed path lives: which share, and the share-relative path.
    /// `share` is nil only for the root of a share-browsing connection.
    private struct Location {
        var share: String?
        var relative: String
    }

    private func resolve(_ path: String) throws -> Location {
        var trimmed = path
        while trimmed.hasPrefix("/") { trimmed.removeFirst() }

        if let fixedShare {
            return Location(share: fixedShare, relative: trimmed)
        }
        guard !trimmed.isEmpty else { return Location(share: nil, relative: "") }
        let parts = trimmed.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        return Location(
            share: String(parts[0]),
            relative: parts.count > 1 ? String(parts[1]) : ""
        )
    }

    /// Like `resolve`, but rejects the share-list root for operations that need a
    /// real file (you can't upload into the list of shares).
    private func requireFile(_ path: String) throws -> (share: String, relative: String) {
        let location = try resolve(path)
        guard let share = location.share else {
            throw TransferError.unsupported("Choose a share first — the root only lists shares.")
        }
        return (share, location.relative)
    }

    /// Switch the tree connection to `share` if it isn't the current one.
    private func attach(_ share: String, on client: SMBClient) async throws {
        guard attachedShare != share else { return }
        if attachedShare != nil { _ = try? await client.disconnectShare() }
        do {
            _ = try await client.connectShare(share)
            attachedShare = share
        } catch {
            attachedShare = nil
            throw TransferError.connectionFailed(
                "Could not connect to share \"\(share)\": \(error.localizedDescription)"
            )
        }
    }

    private func requireClient() throws -> SMBClient {
        guard let client else { throw TransferError.notConnected }
        return client
    }

    // MARK: - Open files

    /// A file open on the server. `size` is what the server reported at open.
    struct OpenFile {
        let id: Data
        let size: UInt64
    }

    /// SMB speaks backslashes and wants no leading separator. The library's own
    /// normaliser isn't public, so paths going to the raw session calls are
    /// cleaned up here.
    private static func wirePath(_ relative: String) -> String {
        relative
            .trimmingCharacters(in: CharacterSet(charactersIn: #"/\"#))
            .replacingOccurrences(of: "/", with: #"\"#)
            .precomposedStringWithCanonicalMapping
    }

    /// Open `path` for reading, run `body`, then close it — including when the
    /// body throws. Leaving handles open would tie up server resources and, on
    /// some servers, block anyone else from touching the file.
    private func withReadHandle<T>(
        _ path: String,
        _ body: (OpenFile, Session) async throws -> T
    ) async throws -> T {
        let client = try requireClient()
        let location = try requireFile(path)
        try await attach(location.share, on: client)
        let session = client.session

        let response = try await classifying { try await session.create(
            desiredAccess: [.readData, .readAttributes],
            fileAttributes: [],
            // Let others read the file while we do; a share that's being
            // written elsewhere is the server's problem to arbitrate.
            shareAccess: [.read, .write],
            createDisposition: .open,
            createOptions: [],
            name: Self.wirePath(location.relative)
        ) }
        let file = OpenFile(id: response.fileId, size: response.endOfFile)
        do {
            let value = try await body(file, session)
            _ = try? await session.close(fileId: file.id)
            return value
        } catch {
            _ = try? await session.close(fileId: file.id)
            throw error
        }
    }

    /// Open `path` for writing, creating it if needed. `truncating` decides
    /// whether an existing file is replaced or written into — the second is
    /// what segment writers need, since each one only owns part of the file.
    private func withWriteHandle<T>(
        _ path: String,
        truncating: Bool,
        _ body: (OpenFile, Session) async throws -> T
    ) async throws -> T {
        let client = try requireClient()
        let location = try requireFile(path)
        try await attach(location.share, on: client)
        let session = client.session

        let response = try await classifying { try await session.create(
            desiredAccess: [.readData, .writeData, .readAttributes],
            fileAttributes: [.normal],
            // .write matters here: several connections write disjoint ranges of
            // the same file when a large upload is split up.
            shareAccess: [.read, .write],
            createDisposition: truncating ? .overwriteIf : .openIf,
            createOptions: [],
            name: Self.wirePath(location.relative)
        ) }
        let file = OpenFile(id: response.fileId, size: response.endOfFile)
        do {
            let value = try await body(file, session)
            _ = try? await session.close(fileId: file.id)
            return value
        } catch {
            _ = try? await session.close(fileId: file.id)
            throw Self.classify(error)
        }
    }

    // MARK: - Failures

    /// Say whether a failure was the link or the server.
    ///
    /// `ConnectionError` and `NWError` mean the socket gave out — a NAS that
    /// went to sleep, a Wi-Fi hiccup, a session the server aged out — and are
    /// worth another attempt. An `ErrorResponse` is the server answering with a
    /// status, which won't change however many times it's asked.
    static func classify(_ error: Error) -> TransferError {
        if let transfer = error as? TransferError { return transfer }
        if error is ConnectionError || error is NWError {
            return .transportFailed("SMB: \(error.localizedDescription)")
        }
        return .operationFailed(error.localizedDescription)
    }

    /// Run SMB work, reporting failures in terms the retry logic understands.
    func classifying<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch {
            throw Self.classify(error)
        }
    }

    /// Rebuild the session after the link died.
    ///
    /// Unlike SFTP, where libssh2 work goes through a `perform` that notices a
    /// dead transport and rebuilds it, an SMB session that drops stays dropped —
    /// every later request fails on a socket nobody is listening to. So the
    /// retry logic asks for this between attempts.
    public func recoverFromTransportFailure() async {
        if let client {
            if attachedShare != nil { _ = try? await client.disconnectShare() }
            _ = try? await client.logoff()
        }
        self.client = nil
        attachedShare = nil
        try? await connect()
    }

    /// Bytes to move between two waits on the rate gate, never more than the
    /// negotiated maximum for a single SMB read or write.
    private func chunkSize(preferred: Int) -> Int {
        let ceiling = max(64 * 1024, preferred)
        guard let rateGate else { return ceiling }
        return min(ceiling, rateGate.chunkSize(preferred: ceiling))
    }
}

// MARK: - Range reads

/// Byte-range reads, so media on an SMB share streams to the player instead of
/// being downloaded in full first. Declared here rather than in a separate file
/// because it needs the private share-resolution helpers above.
extension SMBTransferClient: RandomAccessReadable {
    public func fileSize(_ path: String) async throws -> UInt64 {
        try await withReadHandle(path) { file, _ in file.size }
    }

    public func readRange(_ path: String, offset: UInt64, length: Int) async throws -> Data {
        try await withReadHandle(path) { file, session in
            // The server caps a single read at maxReadSize, so loop until the
            // requested span is filled or the file ends.
            let chunk = self.chunkSize(preferred: Int(session.maxReadSize))
            var output = Data()
            output.reserveCapacity(length)
            while output.count < length {
                let want = UInt32(min(chunk, length - output.count))
                await self.rateGate?.wait(for: Int(want))
                let response = try await session.read(
                    fileId: file.id, offset: offset + UInt64(output.count), length: want
                )
                if response.buffer.isEmpty { break }
                output.append(response.buffer)
            }
            return output
        }
    }

    /// Share enumeration is the one operation that isn't plain file I/O: it opens
    /// the `srvsvc` named pipe on `IPC$` and speaks DCE/RPC over it. Plenty of
    /// NAS firmware either refuses that or drops the connection outright, which
    /// surfaces as a transport error rather than an SMB status. Either way the
    /// answer is the same, so say so instead of leaking a raw NWError.
    private static func shareListingFailure(_ error: Error, host: String) -> TransferError {
        let detail = (error as? NWError)?.localizedDescription ?? error.localizedDescription
        return .unsupported(
            "\(host) wouldn’t list its shares (\(detail)). "
            + "Some servers don’t allow browsing shares this way — "
            + "set the share name in this connection’s settings to open it directly."
        )
    }

    /// `login` both opens the socket and authenticates, so its failures are a
    /// mix of transport and credential problems. Reporting a dropped connection
    /// as "Authentication failed" sends you hunting for a password problem that
    /// isn't there, so split the two apart.
    private static func loginFailure(_ error: Error, host: String, port: Int) -> TransferError {
        if let networkError = error as? NWError {
            return .connectionFailed(
                "\(host):\(port) — \(networkError.localizedDescription). "
                + "Check the server is awake and sharing over SMB, then try again."
            )
        }
        return .authenticationFailed(error.localizedDescription)
    }
}

// MARK: - Ranged downloads

/// Pulling one slice down on a single open handle, rather than reopening the
/// file for every chunk.
extension SMBTransferClient: RangedFileDownloadable {
    public func downloadRange(
        _ path: String,
        range: Range<UInt64>,
        to local: URL,
        received: @escaping @Sendable (Int) -> Void
    ) async throws {
        guard !range.isEmpty else { return }
        guard let output = FileHandle(forWritingAtPath: local.path) else {
            throw TransferError.operationFailed("Could not write to \(local.path)")
        }
        defer { try? output.close() }
        try output.seek(toOffset: range.lowerBound)

        try await withReadHandle(path) { file, session in
            let chunk = self.chunkSize(preferred: Int(session.maxReadSize))
            var offset = range.lowerBound
            while offset < range.upperBound {
                try Task.checkCancellation()
                let want = UInt32(min(UInt64(chunk), range.upperBound - offset))
                await self.rateGate?.wait(for: Int(want))
                let response = try await session.read(fileId: file.id, offset: offset, length: want)
                if response.buffer.isEmpty { break }
                output.write(response.buffer)
                offset += UInt64(response.buffer.count)
                received(response.buffer.count)
            }
            guard offset >= range.upperBound else {
                throw TransferError.operationFailed(
                    "\((path as NSString).lastPathComponent) ended sooner than expected — "
                    + "it may have changed while being copied."
                )
            }
        }
    }
}

// MARK: - Ranged writes

/// Writing part of a file, so a large upload can be split across connections.
///
/// SMB2 addresses every write by offset already — there's no file position to
/// share — so each connection opens the same path with `shareAccess: [.read,
/// .write]` and fills its own slice.
extension SMBTransferClient: RandomAccessWritable {
    public func createEmpty(_ path: String, size: UInt64) async throws {
        // `.overwriteIf` gives an empty file whether or not one was there, so a
        // shorter file left from an earlier copy can't keep its tail.
        try await withWriteHandle(path, truncating: true) { _, _ in }
    }

    public func writeRange(_ path: String, offset: UInt64, data: Data) async throws {
        try await withWriteHandle(path, truncating: false) { file, session in
            let chunk = self.chunkSize(preferred: Int(session.maxWriteSize))
            var written = 0
            while written < data.count {
                try Task.checkCancellation()
                let end = min(written + chunk, data.count)
                let slice = data.subdata(in: written..<end)
                await self.rateGate?.wait(for: slice.count)
                try await session.write(
                    data: slice, fileId: file.id, offset: offset + UInt64(written)
                )
                written += slice.count
            }
        }
    }
}
