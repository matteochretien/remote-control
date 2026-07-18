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

    public func download(remote: String, to local: URL, progress: ProgressHandler?) async throws {
        let client = try requireClient()
        let location = try requireFile(remote)
        try await attach(location.share, on: client)
        try await client.download(
            path: location.relative,
            localPath: local,
            overwrite: true,
            progressHandler: { fraction in progress?(fraction) }
        )
        progress?(1.0)
    }

    public func upload(local: URL, to remote: String, progress: ProgressHandler?) async throws {
        let client = try requireClient()
        let location = try requireFile(remote)
        try await attach(location.share, on: client)
        let total = (try? FileManager.default.attributesOfItem(atPath: local.path)[.size] as? Int64 ?? 0) ?? 0
        try await client.upload(
            localPath: local,
            remotePath: location.relative,
            progressHandler: { _, _, bytesSent in
                if total > 0 { progress?(min(1.0, Double(bytesSent) / Double(total))) }
            }
        )
        progress?(1.0)
    }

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
}

// MARK: - Range reads

/// Byte-range reads, so media on an SMB share streams to the player instead of
/// being downloaded in full first. Declared here rather than in a separate file
/// because it needs the private share-resolution helpers above.
extension SMBTransferClient: RandomAccessReadable {
    public func fileSize(_ path: String) async throws -> UInt64 {
        let client = try requireClient()
        let location = try requireFile(path)
        try await attach(location.share, on: client)
        return try await client.fileReader(path: location.relative).fileSize
    }

    public func readRange(_ path: String, offset: UInt64, length: Int) async throws -> Data {
        let client = try requireClient()
        let location = try requireFile(path)
        try await attach(location.share, on: client)
        let reader = client.fileReader(path: location.relative)

        // The server caps a single read at maxReadSize, so loop until the
        // requested span is filled or the file ends.
        var output = Data()
        output.reserveCapacity(length)
        while output.count < length {
            let want = UInt32(min(length - output.count, Int(UInt32.max)))
            let chunk = try await reader.read(offset: offset + UInt64(output.count), length: want)
            if chunk.isEmpty { break }
            output.append(chunk)
        }
        return output
    }

    /// `login` both opens the socket and authenticates, so its failures are a
    /// mix of transport and credential problems. Reporting a dropped connection
    /// as "Authentication failed" sends you hunting for a password problem that
    /// isn't there, so split the two apart.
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
