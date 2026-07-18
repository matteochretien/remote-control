import Foundation
@_exported import RemoteControlShared

/// Progress callback reporting a fraction in 0...1.
public typealias ProgressHandler = @Sendable (Double) -> Void

/// Errors surfaced by the protocol clients.
public enum TransferError: LocalizedError, Sendable, Equatable {
    case connectionFailed(String)
    case authenticationFailed(String)
    case operationFailed(String)
    case notConnected
    case unsupported(String)
    /// The server refused the operation for lack of privileges. The UI turns this
    /// into an offer to retry with `sudo` on protocols that support elevation.
    case permissionDenied(String)
    /// `sudo` on the server wants a password we don't have yet.
    case sudoPasswordRequired

    public var errorDescription: String? {
        switch self {
        case .connectionFailed(let m): return "Connection failed: \(m)"
        case .authenticationFailed(let m): return "Authentication failed: \(m)"
        case .operationFailed(let m): return m
        case .notConnected: return "Not connected."
        case .unsupported(let m): return "Unsupported: \(m)"
        case .permissionDenied(let m): return "Permission denied: \(m)"
        case .sudoPasswordRequired: return "An administrator password is required."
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

/// A client that can retry failed operations with elevated privileges.
///
/// Only SFTP implements this: the SFTP subsystem itself has no notion of `sudo`,
/// so the implementation opens a parallel SSH *exec* channel and shells out.
public protocol ElevatableClient: TransferClient {
    /// True once a sudo password is cached, or once passwordless sudo is confirmed.
    func canElevate() async -> Bool
    /// True when the server grants sudo with no password (NOPASSWD). Checked
    /// before prompting, so we never ask for a password that isn't needed.
    func sudoWorksWithoutPassword() async -> Bool
    /// Cache a sudo password for the lifetime of this session (memory only).
    func cacheSudoPassword(_ password: String) async
    /// Wipe any cached sudo password immediately.
    func forgetSudoPassword() async
    /// Verify that sudo works — with the cached password, or passwordless.
    /// Throws `.sudoPasswordRequired` when a password is needed and none is cached.
    func verifySudo() async throws
    func elevatedList(_ path: String) async throws -> [FileEntry]
    func elevatedDownload(remote: String, to local: URL, progress: ProgressHandler?) async throws
    func elevatedUpload(local: URL, to remote: String, progress: ProgressHandler?) async throws
    func elevatedMakeDirectory(_ path: String) async throws
    func elevatedRemove(_ entry: FileEntry) async throws
    func elevatedRename(_ from: String, to newPath: String) async throws
}

/// A client that can read an arbitrary byte range of a remote file.
///
/// This is what makes playback possible without downloading first: a media
/// player seeks around a file, and range reads let us answer those seeks
/// directly instead of staging the whole thing on disk.
public protocol RandomAccessReadable: TransferClient {
    func fileSize(_ path: String) async throws -> UInt64
    func readRange(_ path: String, offset: UInt64, length: Int) async throws -> Data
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
