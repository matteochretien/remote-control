import Foundation
import SMBClient

/// SMB2/3 client backed by the pure-Swift SMBClient package.
///
/// SMB addresses a named share; browsing paths are relative to that share.
/// Displayed paths are absolute ("/dir/file"); they are converted to
/// share-relative form when talking to the library.
public actor SMBTransferClient: TransferClient {
    private let connection: RemoteControlShared.Connection
    private let password: String?
    private var client: SMBClient?

    public init(connection: RemoteControlShared.Connection, password: String?) {
        self.connection = connection
        self.password = password
    }

    // MARK: - TransferClient

    public func connect() async throws {
        let client = SMBClient(host: connection.host, port: connection.port)
        do {
            try await client.login(
                username: connection.username.isEmpty ? nil : connection.username,
                password: password
            )
        } catch {
            throw TransferError.authenticationFailed(error.localizedDescription)
        }
        guard let share = connection.shareName, !share.isEmpty else {
            throw TransferError.operationFailed("No SMB share name configured for this connection.")
        }
        do {
            _ = try await client.connectShare(share)
        } catch {
            throw TransferError.connectionFailed("Could not connect to share \"\(share)\": \(error.localizedDescription)")
        }
        self.client = client
    }

    public func home() async throws -> String { "/" }

    public func list(_ path: String) async throws -> [FileEntry] {
        let client = try requireClient()
        let files = try await client.listDirectory(path: relative(path))
        return files.compactMap { file in
            if file.name == "." || file.name == ".." { return nil }
            return FileEntry(
                path: RemotePath.join(path, file.name),
                name: file.name,
                isDirectory: file.isDirectory,
                isSymlink: false,
                size: file.size,
                modified: file.lastWriteTime
            )
        }
    }

    public func download(remote: String, to local: URL, progress: ProgressHandler?) async throws {
        let client = try requireClient()
        try await client.download(
            path: relative(remote),
            localPath: local,
            overwrite: true,
            progressHandler: { fraction in progress?(fraction) }
        )
        progress?(1.0)
    }

    public func upload(local: URL, to remote: String, progress: ProgressHandler?) async throws {
        let client = try requireClient()
        let total = (try? FileManager.default.attributesOfItem(atPath: local.path)[.size] as? Int64 ?? 0) ?? 0
        try await client.upload(
            localPath: local,
            remotePath: relative(remote),
            progressHandler: { _, _, bytesSent in
                if total > 0 { progress?(min(1.0, Double(bytesSent) / Double(total))) }
            }
        )
        progress?(1.0)
    }

    public func makeDirectory(_ path: String) async throws {
        let client = try requireClient()
        try await client.createDirectory(path: relative(path))
    }

    public func remove(_ entry: FileEntry) async throws {
        let client = try requireClient()
        if entry.isDirectory {
            try await client.deleteDirectory(path: relative(entry.path))
        } else {
            try await client.deleteFile(path: relative(entry.path))
        }
    }

    public func rename(_ from: String, to newPath: String) async throws {
        let client = try requireClient()
        try await client.rename(from: relative(from), to: relative(newPath))
    }

    public func disconnect() async {
        guard let client else { return }
        _ = try? await client.disconnectShare()
        _ = try? await client.logoff()
        self.client = nil
    }

    // MARK: - Helpers

    private func requireClient() throws -> SMBClient {
        guard let client else { throw TransferError.notConnected }
        return client
    }

    /// Convert an absolute display path to a share-relative path.
    private func relative(_ path: String) -> String {
        var p = path
        while p.hasPrefix("/") { p.removeFirst() }
        return p
    }
}
