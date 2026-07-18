import Foundation
@_exported import RemoteControlShared

/// Progress callback reporting a fraction in 0...1.
public typealias ProgressHandler = @Sendable (Double) -> Void

/// Errors surfaced by the protocol clients.
public enum TransferError: LocalizedError, Sendable {
    case connectionFailed(String)
    case authenticationFailed(String)
    case operationFailed(String)
    case notConnected
    case unsupported(String)

    public var errorDescription: String? {
        switch self {
        case .connectionFailed(let m): return "Connection failed: \(m)"
        case .authenticationFailed(let m): return "Authentication failed: \(m)"
        case .operationFailed(let m): return m
        case .notConnected: return "Not connected."
        case .unsupported(let m): return "Unsupported: \(m)"
        }
    }
}

/// Uniform async interface over SFTP, FTP and SMB. Implementations are actors so
/// that access to their (non-thread-safe) underlying sessions is serialised.
public protocol TransferClient: Sendable {
    /// Establish the session and authenticate.
    func connect() async throws
    /// The server's default/home directory to open first.
    func home() async throws -> String
    /// List the contents of `path` (excluding "." and "..").
    func list(_ path: String) async throws -> [FileEntry]
    /// Download `remote` to the local `to` URL.
    func download(remote: String, to local: URL, progress: ProgressHandler?) async throws
    /// Upload the local file at `local` to the `to` remote path.
    func upload(local: URL, to remote: String, progress: ProgressHandler?) async throws
    func makeDirectory(_ path: String) async throws
    func remove(_ entry: FileEntry) async throws
    func rename(_ from: String, to newPath: String) async throws
    func disconnect() async
}

/// Builds the right client for a connection. `secret` is the password or key
/// passphrase resolved from the Keychain (nil for agent/anonymous auth).
public enum TransferClientFactory {
    public static func make(for connection: Connection, secret: String?) -> TransferClient {
        switch connection.proto {
        case .sftp: return SFTPClient(connection: connection, secret: secret)
        case .ftp:  return FTPClient(connection: connection, password: secret)
        case .smb:  return SMBTransferClient(connection: connection, password: secret)
        }
    }
}

