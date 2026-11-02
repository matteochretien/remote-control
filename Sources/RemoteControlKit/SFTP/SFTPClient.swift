import Foundation
import Darwin
import Cssh2

/// SFTP client backed by libssh2.
///
/// Authentication supports, in order of the connection's configured method:
///   • ssh-agent  — connects to `$SSH_AUTH_SOCK` (e.g. the Bitwarden agent) and
///                  tries each identity it offers.
///   • key file   — a private key on disk, with optional passphrase.
///   • password.
///
/// libssh2 sessions are not thread-safe, so every call is funnelled through a
/// private serial queue and bridged to async. The convenience libssh2 entry
/// points are C macros (invisible to Swift), so the `_ex` functions are used.
public final class SFTPClient: TransferClient, @unchecked Sendable {
    private let connection: Connection
    private let secret: String?
    /// `.utility` so a big transfer yields to the interface. Transfers are
    /// throughput work that nobody is watching keystroke-by-keystroke, and the
    /// scheduler backing off here is what keeps the rest of the machine usable
    /// while several of these run at once.
    private let queue = DispatchQueue(label: "com.remotecontrol.sftp", qos: .utility)
    /// Shared throughput ceiling for this server, consulted between chunks.
    /// Queue-confined like everything else on this client.
    var rateGate: RateGate?

    private var socket: Int32 = -1
    var session: OpaquePointer?
    var sftp: OpaquePointer?

    /// True between `connect()` and `disconnect()`. A session the *server* drops
    /// is rebuilt on demand; one the app closed deliberately is left closed.
    private var wantsConnection = false
    private var keepaliveTimer: DispatchSourceTimer?
    /// How long an idle session may sit before we ping it. Servers (sshd's
    /// ClientAlive settings) and NAT middleboxes drop idle SSH flows after a
    /// couple of minutes, so stay comfortably inside that.
    private static let keepaliveInterval: TimeInterval = 45
    /// Cap on a single TCP connect. Reconnects happen behind ordinary UI
    /// actions, so they can't sit on the kernel's ~75s default.
    private static let connectTimeout: TimeInterval = 10
    /// How long any one step of the SSH handshake may stall before the
    /// connection is given up as a bad link. Only while connecting: afterwards
    /// a command can legitimately run for minutes without a byte on the wire.
    private static let handshakeTimeout: TimeInterval = 30

    /// Sudo password for this session, in a buffer we can explicitly zero.
    /// Memory only — never written to disk, the Keychain, or a log — and wiped
    /// on disconnect, on going idle, and when elevation is dropped.
    var sudoCredential: SecureBytes?
    /// When the credential was last used, for the idle timeout below.
    var sudoLastUsed: Date?
    /// How long an unused sudo password survives. Mirrors sudo's own default
    /// timestamp_timeout, so the cache never outlives what the server honours.
    static let sudoIdleTimeout: TimeInterval = 5 * 60
    /// Set once `sudo` has been shown to work (passwordless or with the password).
    var sudoVerified = false

    /// Drop the cached password if it hasn't been used within the idle window.
    func expireSudoCredentialIfStale() {
        guard let last = sudoLastUsed else { return }
        if Date().timeIntervalSince(last) > Self.sudoIdleTimeout {
            wipeSudoCredential()
        }
    }

    func wipeSudoCredential() {
        sudoCredential?.wipe()
        sudoCredential = nil
        sudoLastUsed = nil
        sudoVerified = false
    }

    /// Ensure libssh2_init runs exactly once per process.
    private static let initOnce: Int32 = libssh2_init(0)

    public init(connection: Connection, secret: String?) {
        self.connection = connection
        self.secret = secret
    }

    // MARK: - Async bridge

    func run<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do { continuation.resume(returning: try work()) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// Run queue-confined work, rebuilding a session the server has dropped.
    ///
    /// A session left idle gets closed from the far side — the server's own idle
    /// timeout, or a firewall forgetting the flow — and the next call then fails
    /// inside libssh2 with a socket error (the `-43` on FXP_OPEN* that greets you
    /// after stepping away for a few minutes). Nothing there is the user's
    /// problem, so notice the dead transport, rebuild it, and run the work as
    /// though nothing had happened.
    func perform<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await run {
            if self.wantsConnection, self.sftp == nil || !self.transportIsAlive() {
                try self.reconnectSync()
            }
            do {
                return try work()
            } catch {
                // Only a dead link is worth retrying; a server saying "no" is a
                // real answer and has to reach the caller unchanged.
                guard self.wantsConnection, self.isTransportFailure() else { throw error }
                try self.reconnectSync()
                return try work()
            }
        }
    }

    // MARK: - TransferClient

    public func connect() async throws { try await run { try self.connectSync() } }
    public func disconnect() async { try? await run { self.disconnectSync() } }
    public func setRateGate(_ gate: RateGate?) async { try? await run { self.rateGate = gate } }

    /// Nothing to do: `perform` already notices a dead transport and rebuilds it
    /// on the next call. Tearing the session down here would also throw away a
    /// cached sudo credential that's still perfectly good.
    public func recoverFromTransportFailure() async {}
    public func home() async throws -> String { try await perform { try self.realpath(".") } }
    public func list(_ path: String) async throws -> [FileEntry] { try await perform { try self.listSync(path) } }
    public func makeDirectory(_ path: String) async throws { try await perform { try self.mkdirSync(path) } }
    public func rename(_ from: String, to newPath: String) async throws { try await perform { try self.renameSync(from, newPath) } }
    public func remove(_ entry: FileEntry) async throws { try await perform { try self.removeSync(entry) } }

    /// Cancellable between chunks: a preview the user has already arrowed past
    /// stops costing bandwidth, and — because every call on this client shares
    /// one serial queue — stops holding up whatever they do next.
    public func download(remote: String, to local: URL, progress: ProgressHandler?) async throws {
        let signal = CancellationSignal()
        try await withTaskCancellationHandler {
            try await perform {
                try self.downloadSync(
                    remote: remote, to: local, progress: progress, cancelled: signal
                )
            }
        } onCancel: {
            signal.cancel()
        }
    }
    public func upload(local: URL, to remote: String, progress: ProgressHandler?) async throws {
        try await perform { try self.uploadSync(local: local, to: remote, progress: progress) }
    }

    // MARK: - Connection lifecycle (queue)

    private func connectSync() throws {
        // A connect that dies halfway (handshake, auth) leaves a socket and a
        // session behind; clean up rather than leak one per failed attempt.
        do {
            try openSessionSync()
        } catch {
            teardownSync()
            throw error
        }
    }

    private func openSessionSync() throws {
        _ = SFTPClient.initOnce

        socket = try Self.openSocket(host: connection.host, port: connection.port)

        guard let session = libssh2_session_init_ex(nil, nil, nil, nil) else {
            throw TransferError.connectionFailed("Could not create SSH session")
        }
        self.session = session
        libssh2_session_set_blocking(session, 1)

        // A packet lost mid-handshake otherwise leaves libssh2 waiting forever
        // for a reply that isn't coming — the TCP connection is up, so nothing
        // ever times it out.
        libssh2_session_set_timeout(session, Int(Self.handshakeTimeout * 1000))
        do {
            let hs = libssh2_session_handshake(session, socket)
            guard hs == 0 else { throw TransferError.connectionFailed("SSH handshake failed (\(hs))") }

            try authenticate(session: session)

            guard let sftp = libssh2_sftp_init(session) else {
                throw TransferError.operationFailed("Could not start SFTP subsystem: \(lastError())")
            }
            self.sftp = sftp
        } catch where libssh2_session_last_errno(session) == LIBSSH2_ERROR_TIMEOUT {
            // A stall is the link's fault, not the server saying no: worth
            // another try, whatever step it happened to interrupt.
            throw TransferError.transportFailed("The server stopped responding while connecting.")
        }
        libssh2_session_set_timeout(session, 0)
        wantsConnection = true

        // Keep the session warm. `want_reply: 0` so the server stays quiet:
        // replies would pile up unread in the socket buffer while we're idle,
        // which is exactly the state these pings exist to survive.
        libssh2_keepalive_config(session, 0, UInt32(Self.keepaliveInterval))
        startKeepaliveTimer()
    }

    private func startKeepaliveTimer() {
        keepaliveTimer?.cancel()
        // Fires on the same serial queue as every other call, so a keepalive can
        // never interleave with an operation on the non-thread-safe session.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + Self.keepaliveInterval,
            repeating: Self.keepaliveInterval,
            leeway: .seconds(5)
        )
        timer.setEventHandler { [weak self] in self?.sendKeepalive() }
        keepaliveTimer = timer
        timer.resume()
    }

    private func sendKeepalive() {
        guard wantsConnection, let session else { return }
        var secondsToNext: Int32 = 0
        if libssh2_keepalive_send(session, &secondsToNext) != 0 || !transportIsAlive() {
            // The link is already gone. Drop it now so the next operation starts
            // from a clean slate; reconnecting from here would risk blocking the
            // queue for a connect timeout on a network that may still be down.
            teardownSync()
        }
    }

    /// Cheap check for a socket the peer has closed under us. `poll` plus a peek
    /// costs nothing and catches the common case: the server timed the idle
    /// session out and sent a FIN we haven't read yet.
    private func transportIsAlive() -> Bool {
        guard socket >= 0 else { return false }
        var descriptor = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
        guard poll(&descriptor, 1, 0) > 0 else { return true }  // nothing pending
        if descriptor.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 { return false }
        var scratch: UInt8 = 0
        let peeked = recv(socket, &scratch, 1, MSG_PEEK | MSG_DONTWAIT)
        if peeked == 0 { return false }  // clean EOF: the server hung up
        if peeked < 0 { return errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR }
        return true
    }

    /// Classify a failed read or write mid-transfer.
    ///
    /// A socket that gave out is worth another attempt; a server refusing the
    /// operation is not. The engine's retry logic reads the difference off the
    /// error, so it has to be made here where libssh2 still knows.
    func transferFailure(_ context: String) -> TransferError {
        let detail = "\(context): \(lastError())"
        return isTransportFailure() ? .transportFailed(detail) : .operationFailed(detail)
    }

    /// Did the last libssh2 call fail because the link died, rather than because
    /// the server refused what we asked for?
    func isTransportFailure() -> Bool {
        guard let session else { return true }  // already torn down under us
        return Self.transportErrors.contains(libssh2_session_last_errno(session))
    }

    private static let transportErrors: Set<Int32> = [
        LIBSSH2_ERROR_SOCKET_SEND,
        LIBSSH2_ERROR_SOCKET_RECV,
        LIBSSH2_ERROR_SOCKET_DISCONNECT,
        LIBSSH2_ERROR_SOCKET_TIMEOUT,
        // libssh2's own read timeout: a reply that never came, on a link that
        // stalled without closing. Only a fresh connection gets past it.
        LIBSSH2_ERROR_TIMEOUT,
    ]

    /// Rebuild the transport in place. Everything the caller holds — paths, the
    /// client itself, a cached sudo password — survives.
    private func reconnectSync() throws {
        teardownSync()
        try connectSync()
    }

    private func authenticate(session: OpaquePointer) throws {
        let user = connection.username
        switch connection.authKind {
        case .agent:
            try authenticateWithAgent(session: session, username: user)
        case .keyFile:
            guard let keyPath = connection.privateKeyPath, !keyPath.isEmpty else {
                throw TransferError.authenticationFailed("No private key file configured")
            }
            let rc = libssh2_userauth_publickey_fromfile_ex(
                session, user, UInt32(user.utf8.count), nil, keyPath, secret
            )
            guard rc == 0 else {
                throw TransferError.authenticationFailed("Key auth failed: \(lastError())")
            }
        case .password:
            let password = secret ?? ""
            let rc = libssh2_userauth_password_ex(
                session, user, UInt32(user.utf8.count),
                password, UInt32(password.utf8.count), nil
            )
            guard rc == 0 else {
                throw TransferError.authenticationFailed("Password auth failed: \(lastError())")
            }
        case .anonymous, .token:
            throw TransferError.unsupported(
                "\(connection.authKind.label) is not available for SFTP"
            )
        }
    }

    /// Authenticate using an ssh-agent. Tries every plausible agent socket, not
    /// just $SSH_AUTH_SOCK: GUI launches inherit launchd's value, which points at
    /// Apple's built-in agent (`/var/run/com.apple.launchd.*/Listeners`) — it
    /// connects fine but holds no identities, so trusting it blindly means agent
    /// auth only works when the app is launched from a shell.
    private func authenticateWithAgent(session: OpaquePointer, username: String) throws {
        let candidates = Self.agentSocketCandidates()
        guard !candidates.isEmpty else {
            throw TransferError.authenticationFailed(
                "No ssh-agent socket found. Unlock Bitwarden and enable its SSH agent, then try again.")
        }

        var sawIdentities = false
        for socketPath in candidates {
            // libssh2's agent API reads SSH_AUTH_SOCK, so point it at this candidate.
            setenv("SSH_AUTH_SOCK", socketPath, 1)
            switch try tryAgent(session: session, username: username) {
            case .authenticated: return
            case .rejected: sawIdentities = true
            case .noIdentities: break
            }
        }

        throw TransferError.authenticationFailed(
            sawIdentities
                ? "ssh-agent offered keys but none were accepted by the server."
                : "ssh-agent has no identities. Unlock Bitwarden and enable its SSH agent.")
    }

    private enum AgentOutcome {
        case authenticated
        case rejected      // the agent had keys, the server turned them all down
        case noIdentities  // unreachable or empty agent
    }

    /// Try every identity held by the agent currently named by $SSH_AUTH_SOCK.
    private func tryAgent(session: OpaquePointer, username: String) throws -> AgentOutcome {
        guard let agent = libssh2_agent_init(session) else {
            throw TransferError.authenticationFailed("Could not initialise ssh-agent support")
        }
        defer { libssh2_agent_free(agent) }

        guard libssh2_agent_connect(agent) == 0 else { return .noIdentities }
        defer { libssh2_agent_disconnect(agent) }

        guard libssh2_agent_list_identities(agent) == 0 else { return .noIdentities }

        var hadIdentities = false

        var prev: UnsafeMutablePointer<libssh2_agent_publickey>? = nil
        while true {
            var identity: UnsafeMutablePointer<libssh2_agent_publickey>? = nil
            let rc = libssh2_agent_get_identity(agent, &identity, prev)
            if rc == 1 { break }                 // reached the end of the list
            if rc < 0 { break }
            guard let identity else { break }
            hadIdentities = true
            if libssh2_agent_userauth(agent, username, identity) == 0 {
                return .authenticated
            }
            prev = identity
        }
        return hadIdentities ? .rejected : .noIdentities
    }

    /// Close the transport but leave the client usable — `perform` rebuilds it.
    private func teardownSync() {
        keepaliveTimer?.cancel()
        keepaliveTimer = nil
        if let sftp { libssh2_sftp_shutdown(sftp) }
        sftp = nil
        if let session {
            libssh2_session_disconnect_ex(session, SSH_DISCONNECT_BY_APPLICATION, "bye", "")
            libssh2_session_free(session)
        }
        session = nil
        if socket >= 0 { close(socket); socket = -1 }
        // A new SSH session means a new sudo timestamp on the server: the cached
        // password is still good, but it has to prime sudo again before use.
        sudoVerified = false
    }

    private func disconnectSync() {
        wantsConnection = false
        teardownSync()
        // Don't outlive the connection with a cached credential.
        wipeSudoCredential()
    }

    // MARK: - Operations (queue)

    private func listSync(_ path: String) throws -> [FileEntry] {
        guard let sftp else { throw TransferError.notConnected }
        let dirPath = path.isEmpty ? "." : path
        guard let handle = libssh2_sftp_open_ex(
            sftp, dirPath, UInt32(dirPath.utf8.count), 0, 0, LIBSSH2_SFTP_OPENDIR
        ) else {
            throw sftpFailure("Could not open directory \(dirPath)")
        }
        defer { libssh2_sftp_close_handle(handle) }

        var entries: [FileEntry] = []
        let bufferSize = 512
        var nameBuffer = [CChar](repeating: 0, count: bufferSize)
        var attrs = LIBSSH2_SFTP_ATTRIBUTES()

        while true {
            let rc = libssh2_sftp_readdir_ex(handle, &nameBuffer, bufferSize, nil, 0, &attrs)
            if rc <= 0 { break }
            let name = String(cString: nameBuffer)
            if name == "." || name == ".." { continue }

            let perms = attrs.permissions
            let isDir = (perms & UInt(LIBSSH2_SFTP_S_IFMT)) == UInt(LIBSSH2_SFTP_S_IFDIR)
            let isLink = (perms & UInt(LIBSSH2_SFTP_S_IFMT)) == UInt(LIBSSH2_SFTP_S_IFLNK)
            let hasMtime = (attrs.flags & UInt(LIBSSH2_SFTP_ATTR_ACMODTIME)) != 0
            let hasPerms = (attrs.flags & UInt(LIBSSH2_SFTP_ATTR_PERMISSIONS)) != 0
            let hasIDs = (attrs.flags & UInt(LIBSSH2_SFTP_ATTR_UIDGID)) != 0
            entries.append(FileEntry(
                path: RemotePath.join(dirPath, name),
                name: name,
                isDirectory: isDir,
                isSymlink: isLink,
                size: attrs.filesize,
                modified: hasMtime ? Date(timeIntervalSince1970: TimeInterval(attrs.mtime)) : nil,
                // SFTP reports numeric ids only; there's no name lookup in the
                // protocol, so the properties sheet shows uid/gid.
                permissions: hasPerms ? UInt16(attrs.permissions & 0o7777) : nil,
                owner: hasIDs ? String(attrs.uid) : nil,
                group: hasIDs ? String(attrs.gid) : nil
            ))
        }
        return entries
    }

    private func realpath(_ path: String) throws -> String {
        guard let sftp else { throw TransferError.notConnected }
        let bufferSize = 2048
        var buffer = [CChar](repeating: 0, count: bufferSize)
        let rc = libssh2_sftp_symlink_ex(
            sftp, path, UInt32(path.utf8.count), &buffer, UInt32(bufferSize), LIBSSH2_SFTP_REALPATH
        )
        guard rc > 0 else { return path }
        return String(cString: buffer)
    }

    private func mkdirSync(_ path: String) throws {
        guard let sftp else { throw TransferError.notConnected }
        let rc = libssh2_sftp_mkdir_ex(sftp, path, UInt32(path.utf8.count), 0o755)
        guard rc == 0 else { throw sftpFailure("Could not create folder \(path)") }
    }

    private func renameSync(_ from: String, _ to: String) throws {
        guard let sftp else { throw TransferError.notConnected }
        let flags = Int(LIBSSH2_SFTP_RENAME_OVERWRITE | LIBSSH2_SFTP_RENAME_ATOMIC | LIBSSH2_SFTP_RENAME_NATIVE)
        let rc = libssh2_sftp_rename_ex(
            sftp, from, UInt32(from.utf8.count), to, UInt32(to.utf8.count), flags
        )
        guard rc == 0 else { throw sftpFailure("Could not rename \(from)") }
    }

    private func removeSync(_ entry: FileEntry) throws {
        guard let sftp else { throw TransferError.notConnected }
        let path = entry.path
        let rc = entry.isDirectory
            ? libssh2_sftp_rmdir_ex(sftp, path, UInt32(path.utf8.count))
            : libssh2_sftp_unlink_ex(sftp, path, UInt32(path.utf8.count))
        guard rc == 0 else { throw sftpFailure("Could not delete \(path)") }
    }

    private func downloadSync(
        remote: String, to local: URL, progress: ProgressHandler?, cancelled: CancellationSignal
    ) throws {
        guard let sftp else { throw TransferError.notConnected }
        try cancelled.check()
        guard let handle = libssh2_sftp_open_ex(
            sftp, remote, UInt32(remote.utf8.count), UInt(LIBSSH2_FXF_READ), 0, LIBSSH2_SFTP_OPENFILE
        ) else {
            throw sftpFailure("Could not open \(remote)")
        }
        defer { libssh2_sftp_close_handle(handle) }

        var attrs = LIBSSH2_SFTP_ATTRIBUTES()
        let total: UInt64 = libssh2_sftp_fstat_ex(handle, &attrs, 0) == 0 ? attrs.filesize : 0

        FileManager.default.createFile(atPath: local.path, contents: nil)
        guard let output = FileHandle(forWritingAtPath: local.path) else {
            throw TransferError.operationFailed("Could not create local file \(local.path)")
        }
        defer { try? output.close() }

        let chunkSize = Self.chunkSize(for: rateGate)
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        var received: UInt64 = 0
        while true {
            // Ahead of the gate as well as the read: a rate-limited transfer
            // spends most of its time asleep in `waitSync`, and a chunk of a
            // file nobody is waiting for any more isn't worth sleeping for.
            try cancelled.check()
            rateGate?.waitSync(for: chunkSize)
            let n = buffer.withUnsafeMutableBytes { ptr in
                libssh2_sftp_read(handle, ptr.baseAddress!.assumingMemoryBound(to: CChar.self), chunkSize)
            }
            if n == 0 { break }
            if n < 0 { throw transferFailure("Read error") }
            output.write(Data(bytes: buffer, count: n))
            received += UInt64(n)
            progress?(TransferProgress(bytesCompleted: received, bytesTotal: total))
        }
        progress?(.done(total > 0 ? total : received))
    }

    private func uploadSync(local: URL, to remote: String, progress: ProgressHandler?) throws {
        guard let sftp else { throw TransferError.notConnected }
        guard let input = FileHandle(forReadingAtPath: local.path) else {
            throw TransferError.operationFailed("Could not read local file \(local.path)")
        }
        defer { try? input.close() }
        let total = (try? FileManager.default.attributesOfItem(atPath: local.path)[.size] as? UInt64) ?? nil

        let flags = UInt(LIBSSH2_FXF_WRITE | LIBSSH2_FXF_CREAT | LIBSSH2_FXF_TRUNC)
        guard let handle = libssh2_sftp_open_ex(
            sftp, remote, UInt32(remote.utf8.count), flags, 0o644, LIBSSH2_SFTP_OPENFILE
        ) else {
            throw sftpFailure("Could not create \(remote)")
        }
        defer { libssh2_sftp_close_handle(handle) }

        let chunkSize = Self.chunkSize(for: rateGate)
        var sent: UInt64 = 0
        while true {
            let data = input.readData(ofLength: chunkSize)
            if data.isEmpty { break }
            rateGate?.waitSync(for: data.count)
            try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                var offset = 0
                let base = raw.baseAddress!.assumingMemoryBound(to: CChar.self)
                while offset < data.count {
                    let n = libssh2_sftp_write(handle, base + offset, data.count - offset)
                    if n < 0 { throw transferFailure("Write error") }
                    offset += n
                }
            }
            sent += UInt64(data.count)
            progress?(TransferProgress(bytesCompleted: sent, bytesTotal: total ?? 0))
        }
        progress?(.done(total ?? sent))
    }

    // MARK: - Helpers

    /// How much to move between two trips through the rate gate.
    ///
    /// 256 KiB rather than the 32 KiB this used to use: SFTP acknowledges every
    /// write, so small chunks spend the whole transfer waiting for round trips.
    /// A gate with a low ceiling asks for something smaller so the pacing stays
    /// smooth instead of lurching.
    static func chunkSize(for gate: RateGate?) -> Int {
        gate?.chunkSize(preferred: 256 * 1024) ?? (256 * 1024)
    }

    /// Agent sockets worth trying, best first: the well-known third-party agents
    /// (Bitwarden, 1Password) ahead of $SSH_AUTH_SOCK. The environment value goes
    /// last because in a GUI launch it comes from launchd and names Apple's empty
    /// built-in agent; in a shell launch the real agent is usually already in the
    /// list above anyway. Only existing paths are returned.
    ///
    /// Public because the app hands the same socket to an ssh session it spawns
    /// in a terminal, which would otherwise inherit launchd's empty agent.
    public static func agentSocketCandidates() -> [String] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        var paths = [
            home + "/.bitwarden-ssh-agent.sock",
            home + "/Library/Containers/com.bitwarden.desktop/Data/.bitwarden-ssh-agent.sock",
            home + "/.1password/agent.sock",
            home + "/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock",
        ]
        if let existing = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"], !existing.isEmpty {
            paths.append(existing)
        }

        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted && fm.fileExists(atPath: $0) }
    }

    /// Classify a failed SFTP call. `LIBSSH2_FX_PERMISSION_DENIED` is turned into a
    /// distinct error so the UI can offer to retry the operation with `sudo`.
    func sftpFailure(_ context: String) -> TransferError {
        // A request that failed because the link did isn't the server's answer.
        if isTransportFailure() { return .transportFailed("\(context): \(lastError())") }
        let permissionDenied: UInt = 3  // LIBSSH2_FX_PERMISSION_DENIED
        if let sftp, libssh2_sftp_last_error(sftp) == permissionDenied {
            return .permissionDenied(context)
        }
        return .operationFailed("\(context): \(lastError())")
    }

    func lastError() -> String {
        guard let session else { return "no session" }
        var msgPtr: UnsafeMutablePointer<CChar>? = nil
        let code = libssh2_session_last_error(session, &msgPtr, nil, 0)
        if let msgPtr { return "\(String(cString: msgPtr)) (\(code))" }
        return "error \(code)"
    }

    /// Open a blocking TCP socket to host:port using getaddrinfo.
    private static func openSocket(host: String, port: Int) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP

        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &result)
        guard status == 0, let first = result else {
            throw TransferError.connectionFailed("Could not resolve \(host)")
        }
        defer { freeaddrinfo(result) }

        var node: UnsafeMutablePointer<addrinfo>? = first
        while let current = node {
            if let fd = connectSocket(to: current.pointee) {
                configure(socket: fd)
                return fd
            }
            node = current.pointee.ai_next
        }
        throw TransferError.connectionFailed("Could not connect to \(host):\(port)")
    }

    /// Connect one address, giving up after `connectTimeout`. The socket goes
    /// non-blocking just for the connect so the wait is ours to bound, then back
    /// to blocking, which is how the rest of the client drives libssh2.
    private static func connectSocket(to address: addrinfo) -> Int32? {
        let fd = Darwin.socket(address.ai_family, address.ai_socktype, address.ai_protocol)
        guard fd >= 0 else { return nil }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var connected = Darwin.connect(fd, address.ai_addr, address.ai_addrlen) == 0
        if !connected, errno == EINPROGRESS {
            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            if poll(&descriptor, 1, Int32(connectTimeout * 1000)) > 0 {
                var socketError: Int32 = 0
                var size = socklen_t(MemoryLayout<Int32>.size)
                connected = getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &size) == 0
                    && socketError == 0
            }
        }
        guard connected else { close(fd); return nil }

        _ = fcntl(fd, F_SETFL, flags)
        return fd
    }

    private static func configure(socket fd: Int32) {
        var on: Int32 = 1
        // Writing to a socket the peer already closed raises SIGPIPE, which by
        // default kills the process — libssh2 has no way to ask for otherwise,
        // so the socket has to be told here.
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        // Kernel-level probing as a backstop for links that die silently (sleep,
        // a Wi-Fi change): the connection then errors instead of hanging.
        setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &on, socklen_t(MemoryLayout<Int32>.size))
        var idle = Int32(keepaliveInterval)
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPALIVE, &idle, socklen_t(MemoryLayout<Int32>.size))
    }
}
