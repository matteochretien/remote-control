import Foundation
@_exported import RemoteControlShared

/// Errors surfaced by the protocol clients.
public enum TransferError: LocalizedError, Sendable, Equatable {
    case connectionFailed(String)
    case authenticationFailed(String)
    case operationFailed(String)
    /// The link failed rather than the request: a reset connection, a timeout,
    /// a server that hung up mid-transfer. Distinct from `operationFailed`
    /// because it's worth simply trying again, which a refusal never is.
    case transportFailed(String)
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
        case .transportFailed(let m): return m
        case .notConnected: return "Not connected."
        case .unsupported(let m): return "Unsupported: \(m)"
        case .permissionDenied(let m): return "Permission denied: \(m)"
        case .sudoPasswordRequired: return "An administrator password is required."
        }
    }

    /// Whether simply doing it again might work.
    ///
    /// A dropped connection, a timeout, a server that stopped listening — those
    /// come back. A refusal doesn't: no amount of retrying turns "permission
    /// denied" or "no such file" into a success, and retrying them only makes
    /// the failure take longer to report.
    public var isTransient: Bool {
        switch self {
        case .transportFailed, .connectionFailed, .notConnected: return true
        case .operationFailed, .authenticationFailed, .unsupported,
             .permissionDenied, .sudoPasswordRequired: return false
        }
    }
}

public extension Error {
    /// Worth another attempt? Anything that isn't one of ours is assumed not to
    /// be — better to report an unfamiliar failure than to loop on it. A
    /// cancelled task is never retried.
    var isTransientTransferFailure: Bool {
        if self is CancellationError { return false }
        guard let transfer = self as? TransferError else { return false }
        return transfer.isTransient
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
    /// Attach the throughput ceiling shared by every connection to this server.
    /// Passing nil removes the limit. Clients that can't pace themselves ignore
    /// it; the ones that can consult it between chunks.
    func setRateGate(_ gate: RateGate?) async
    /// Put the connection back in a usable state after the link gave out,
    /// before another attempt is made on it.
    func recoverFromTransportFailure() async
}

public extension TransferClient {
    /// Not every client can pace itself, and one that can't shouldn't have to
    /// say so at every call site.
    func setRateGate(_ gate: RateGate?) async {}

    /// Close and reopen. Right for anything holding a session that stays broken
    /// once broken; clients that heal themselves override this to do nothing.
    func recoverFromTransportFailure() async {
        await disconnect()
        try? await connect()
    }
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

/// A client whose server can copy a file for us.
///
/// When both panes are on the same server, sending the bytes to the Mac and
/// straight back is pure waste — the file never needed to leave the machine
/// it's on. SFTP can do this by running `cp` over an SSH channel. FTP has no
/// copy command at all, and SMB's server-side copy needs a raw FSCTL the
/// library doesn't expose, so both fall back to copying through.
public protocol ServerSideCopyable: TransferClient {
    /// Copy `from` to `to` on the server. Throws `.unsupported` when the server
    /// won't allow it — an SFTP-only account with no shell, typically — so the
    /// caller can fall back before anything has happened.
    func copyOnServer(from: String, to: String, isDirectory: Bool) async throws
}

/// A client that can pull a byte range straight into a local file.
///
/// The difference from `RandomAccessReadable` is who owns the loop. Asking for
/// one chunk at a time costs a round trip per chunk — and over FTP, where a
/// ranged read means a fresh login and data connection, that's ruinous. Here
/// the client is given the whole range and one place to put it, so it opens the
/// file (or logs in) once and writes as the bytes land.
///
/// It's what makes splitting a large *download* worthwhile on every protocol,
/// FTP included: one connection per piece rather than per chunk.
public protocol RangedFileDownloadable: TransferClient {
    /// Write `range` of `path` into `local` at the same offset, reporting each
    /// piece as it lands so progress keeps moving. `local` must already be long
    /// enough — the caller creates it.
    func downloadRange(
        _ path: String,
        range: Range<UInt64>,
        to local: URL,
        received: @escaping @Sendable (Int) -> Void
    ) async throws
}

/// A client that can stream a byte range straight to whoever wants it.
///
/// The difference from `RandomAccessReadable` is the same one as between
/// `downloadRange` and `readRange`, but for a consumer that isn't a file: who
/// owns the loop. Asking for 256 KB at a time costs a round trip per chunk,
/// and on a protocol with no open handle — WebDAV, where every read is a fresh
/// HTTP request, or FTP, where it's a fresh login — that round trip dwarfs the
/// transfer. Here the client is given the whole range and one place to put it,
/// so it makes a single request and the bytes arrive continuously.
///
/// It's what lets media stream at the speed the server can actually manage,
/// rather than at one chunk per round trip.
public protocol RangeStreamable: TransferClient {
    /// Fetch `range` of `path`, handing each piece to `consume` as it lands.
    ///
    /// `consume` is called on whatever thread the transfer runs on, in order,
    /// and may block to apply back-pressure — a consumer that can't keep up
    /// should slow the transfer down rather than let it pile up in memory.
    /// Throwing from it abandons the transfer, which is how a listener that
    /// has gone away stops the bytes still being fetched for it.
    func streamRange(
        _ path: String,
        range: Range<UInt64>,
        into consume: @escaping @Sendable (Data) throws -> Void
    ) async throws
}

/// A client that can write an arbitrary byte range of a remote file.
///
/// This is what lets one large file be uploaded over several connections at
/// once: each worker is handed a slice and writes it where it belongs. FTP is
/// deliberately absent — restarting a STOR at an offset is optional in the
/// protocol and outright wrong on many servers, so FTP uploads stay whole-file
/// and get their parallelism from running several files side by side.
public protocol RandomAccessWritable: TransferClient {
    /// Create (or truncate) `path` so segment writers have somewhere to land.
    /// `size` is the final length, which servers can use to allocate up front.
    func createEmpty(_ path: String, size: UInt64) async throws
    /// Write `data` at `offset`, leaving the rest of the file alone.
    func writeRange(_ path: String, offset: UInt64, data: Data) async throws
}

/// Builds the right client for a connection. `secret` is the password or key
/// passphrase resolved from the Keychain (nil for agent/anonymous auth).
public enum TransferClientFactory {
    public static func make(for connection: Connection, secret: String?) -> TransferClient {
        switch connection.proto {
        case .sftp: return SFTPClient(connection: connection, secret: secret)
        case .ftp:  return FTPClient(connection: connection, password: secret)
        case .smb:  return SMBTransferClient(connection: connection, password: secret)
        case .webdav: return WebDAVClient(connection: connection, secret: secret)
        }
    }
}
