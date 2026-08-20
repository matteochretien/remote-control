import Foundation

/// A remote-access protocol supported by RemoteControl.
public enum ConnectionProtocol: String, Codable, CaseIterable, Sendable, Identifiable {
    case sftp
    case ftp
    case smb
    case webdav

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .sftp: return "SFTP"
        case .ftp: return "FTP"
        case .smb: return "SMB"
        case .webdav: return "WebDAV"
        }
    }

    public var defaultPort: Int {
        switch self {
        case .sftp: return 22
        case .ftp: return 21
        case .smb: return 445
        // HTTPS, because that's how WebDAV should be spoken. Turning TLS off
        // moves it to 80 — see `defaultPort(secure:)`.
        case .webdav: return 443
        }
    }

    /// The usual port once TLS is taken into account. Only WebDAV has two.
    public func defaultPort(secure: Bool) -> Int {
        guard self == .webdav else { return defaultPort }
        return secure ? 443 : 80
    }

    /// SF Symbol used to represent the protocol in the UI.
    public var symbol: String {
        switch self {
        case .sftp: return "lock.shield"
        case .ftp: return "arrow.up.arrow.down.circle"
        case .smb: return "externaldrive.connected.to.line.below"
        case .webdav: return "cloud"
        }
    }

    /// How many connections to open at once when nothing is configured.
    ///
    /// SFTP and SMB take extra connections happily and usually go faster for
    /// them — a single stream on either is limited by round-trip latency long
    /// before it's limited by bandwidth. FTP is kept lower because a great many
    /// servers cap concurrent logins per user, and being refused mid-transfer
    /// is worse than being a little slower.
    public var defaultParallelTransfers: Int {
        switch self {
        case .sftp: return 4
        case .smb:  return 4
        case .ftp:  return 2
        // Every WebDAV request is a separate HTTP request anyway, and browsers
        // have trained servers to expect several at once — but proxies in front
        // of them are a common bottleneck, so four rather than more.
        case .webdav: return 4
        }
    }

    /// Whether a large file can be *downloaded* over several connections.
    ///
    /// True everywhere. FTP manages it only because a whole slice comes down on
    /// the one connection that logged in for it — and that's precisely where it
    /// pays best, since most FTP servers throttle each connection separately.
    public var supportsSegmentedDownload: Bool { true }

    /// Whether a large file can be *uploaded* over several connections.
    ///
    /// Two protocols can't. FTP, because writing at an offset means restarting a
    /// STOR part-way, which is optional in the protocol and wrong on many
    /// servers. WebDAV, because `PUT` writes a whole resource and nothing in RFC
    /// 4918 writes part of one — the `PATCH` extensions that do exist are
    /// per-vendor and disagree with each other. Both upload whole files, several
    /// at a time.
    public var supportsSegmentedUpload: Bool {
        switch self {
        case .ftp, .webdav: return false
        case .sftp, .smb: return true
        }
    }

    public var supportsAgent: Bool { self == .sftp }
    public var usesKeyFile: Bool { self == .sftp }
    /// FTP commonly allows anonymous login; so do public WebDAV shares.
    public var supportsAnonymous: Bool { self == .ftp || self == .webdav }
    /// SMB addresses a named share rather than a bare path.
    public var usesShare: Bool { self == .smb }
    /// WebDAV is reached over either http or https, and which one isn't implied
    /// by anything else about the connection.
    public var usesTLSChoice: Bool { self == .webdav }
    /// WebDAV collections rarely sit at the root of a host: Nextcloud puts them
    /// under `/remote.php/dav/files/<user>`, Apache under whatever the admin
    /// aliased. That prefix is a property of the server, not somewhere you
    /// browse, so it's configured once and hidden from the path bar.
    public var usesBasePath: Bool { self == .webdav }
}

/// How RemoteControl authenticates to a server.
public enum AuthKind: String, Codable, CaseIterable, Sendable, Identifiable {
    /// Password (or, for a key file, the key passphrase) stored in the Keychain.
    case password
    /// A private key file on disk; passphrase (if any) stored in the Keychain.
    case keyFile
    /// The ssh-agent at $SSH_AUTH_SOCK (e.g. the Bitwarden agent). SFTP only.
    case agent
    /// Anonymous login (FTP, public WebDAV).
    case anonymous
    /// A bearer token sent in the `Authorization` header, stored in the
    /// Keychain like any other secret. WebDAV only.
    case token

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .password: return "Password"
        case .keyFile: return "Private key file"
        case .agent: return "ssh-agent (SSH_AUTH_SOCK)"
        case .anonymous: return "Anonymous"
        case .token: return "Access token (Bearer)"
        }
    }

    /// Auth kinds valid for a given protocol.
    public static func available(for proto: ConnectionProtocol) -> [AuthKind] {
        switch proto {
        case .sftp: return [.agent, .keyFile, .password]
        case .ftp: return [.password, .anonymous]
        case .smb: return [.password]
        case .webdav: return [.password, .token, .anonymous]
        }
    }

    /// Whether this kind needs something kept in the Keychain.
    public var needsStoredSecret: Bool {
        switch self {
        case .password, .keyFile, .token: return true
        case .agent, .anonymous: return false
        }
    }
}

/// A saved server connection. Secrets (passwords / key passphrases) are NOT stored
/// here — they live in the Keychain, keyed by `keychainAccount`.
public struct Connection: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var proto: ConnectionProtocol
    public var host: String
    public var port: Int
    public var username: String
    public var authKind: AuthKind
    /// Absolute path to a private key file (when `authKind == .keyFile`).
    public var privateKeyPath: String?
    /// SMB share name (when `proto == .smb`).
    public var shareName: String?
    /// The URL path the WebDAV tree starts at, e.g.
    /// `/remote.php/dav/files/alice`. Empty means the host's root. Everything
    /// browsed is underneath it, and it never appears in the path bar.
    public var basePath: String?
    /// Speak https rather than http (WebDAV; ignored by the other protocols,
    /// which have their own transport security or none to choose).
    public var useTLS: Bool
    /// Initial remote directory to browse. For SMB this is relative to the
    /// share, for WebDAV relative to `basePath`.
    public var remotePath: String
    /// How many connections this server may have open for transfers at once.
    /// 0 means "whatever suits the protocol" — see `effectiveParallelTransfers`.
    public var parallelTransfers: Int
    /// Ceiling on this server's total transfer throughput, in KiB/s. 0 is no
    /// limit. Applies across every connection to the server, not per stream.
    public var speedLimitKiBps: Int
    /// Which sidebar group this server sits in, if any. A group exists only
    /// while something is in it — there is no separate list of them.
    public var group: String?

    public init(
        id: UUID = UUID(),
        name: String = "",
        proto: ConnectionProtocol = .sftp,
        host: String = "",
        port: Int? = nil,
        username: String = "",
        authKind: AuthKind = .agent,
        privateKeyPath: String? = nil,
        shareName: String? = nil,
        basePath: String? = nil,
        useTLS: Bool = true,
        remotePath: String = "",
        parallelTransfers: Int = 0,
        speedLimitKiBps: Int = 0,
        group: String? = nil
    ) {
        self.id = id
        self.name = name
        self.proto = proto
        self.host = host
        self.port = port ?? proto.defaultPort(secure: useTLS)
        self.username = username
        self.authKind = authKind
        self.privateKeyPath = privateKeyPath
        self.shareName = shareName
        self.basePath = basePath
        self.useTLS = useTLS
        self.remotePath = remotePath
        self.parallelTransfers = parallelTransfers
        self.speedLimitKiBps = speedLimitKiBps
        self.group = group
    }

    // Custom decoding so fields default gracefully when reading a
    // connections.json written by an earlier version. Unknown keys in the file
    // (such as the retired `showInFinder`) are simply ignored.
    private enum CodingKeys: String, CodingKey {
        case id, name, proto, host, port, username, authKind
        case privateKeyPath, shareName, basePath, useTLS, remotePath
        case parallelTransfers, speedLimitKiBps, group
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        proto = try c.decodeIfPresent(ConnectionProtocol.self, forKey: .proto) ?? .sftp
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        // TLS is read before the port, which defaults from it.
        useTLS = try c.decodeIfPresent(Bool.self, forKey: .useTLS) ?? true
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? proto.defaultPort(secure: useTLS)
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        authKind = try c.decodeIfPresent(AuthKind.self, forKey: .authKind) ?? .agent
        privateKeyPath = try c.decodeIfPresent(String.self, forKey: .privateKeyPath)
        shareName = try c.decodeIfPresent(String.self, forKey: .shareName)
        basePath = try c.decodeIfPresent(String.self, forKey: .basePath)
        remotePath = try c.decodeIfPresent(String.self, forKey: .remotePath) ?? ""
        parallelTransfers = try c.decodeIfPresent(Int.self, forKey: .parallelTransfers) ?? 0
        speedLimitKiBps = try c.decodeIfPresent(Int.self, forKey: .speedLimitKiBps) ?? 0
        group = try c.decodeIfPresent(String.self, forKey: .group)
    }

    /// Keychain account identifier for this connection's secret.
    public var keychainAccount: String { id.uuidString }

    /// A short "user@host" style label for lists.
    public var subtitle: String {
        let userPart = username.isEmpty ? "" : "\(username)@"
        let portPart = port == proto.defaultPort(secure: useTLS) ? "" : ":\(port)"
        return "\(proto.displayName)  ·  \(userPart)\(host)\(portPart)"
    }

    /// Connections to open at once for this server, resolving "automatic".
    /// Clamped: one is always allowed, and past a handful the extra streams
    /// only add round trips and load on the far end.
    public var effectiveParallelTransfers: Int {
        let configured = parallelTransfers > 0 ? parallelTransfers : proto.defaultParallelTransfers
        return min(max(configured, 1), 8)
    }

    /// The throughput ceiling in bytes per second; 0 for none.
    public var speedLimitBytesPerSecond: Double {
        Double(max(0, speedLimitKiBps)) * 1024
    }

    /// The default starting path used when none is configured.
    public var effectiveStartPath: String {
        if !remotePath.isEmpty { return remotePath }
        switch proto {
        // Neither has a per-user home to be dropped into: browsing starts at
        // the top of the share, or of the configured WebDAV tree.
        case .smb, .webdav: return "/"
        default: return "."
        }
    }

    /// `basePath` tidied into either "" or "/a/b" — no trailing slash, always a
    /// leading one. Everything that builds a URL wants it in exactly that shape.
    public var normalizedBasePath: String {
        let trimmed = (basePath ?? "").trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != "/" else { return "" }
        var path = trimmed.hasPrefix("/") ? trimmed : "/" + trimmed
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    /// The scheme this connection speaks, for the protocols where it's a choice.
    public var urlScheme: String { useTLS ? "https" : "http" }
}
