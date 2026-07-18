import Foundation

/// A remote-access protocol supported by RemoteControl.
public enum ConnectionProtocol: String, Codable, CaseIterable, Sendable, Identifiable {
    case sftp
    case ftp
    case smb

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .sftp: return "SFTP"
        case .ftp: return "FTP"
        case .smb: return "SMB"
        }
    }

    public var defaultPort: Int {
        switch self {
        case .sftp: return 22
        case .ftp: return 21
        case .smb: return 445
        }
    }

    /// SF Symbol used to represent the protocol in the UI.
    public var symbol: String {
        switch self {
        case .sftp: return "lock.shield"
        case .ftp: return "arrow.up.arrow.down.circle"
        case .smb: return "externaldrive.connected.to.line.below"
        }
    }

    public var supportsAgent: Bool { self == .sftp }
    public var usesKeyFile: Bool { self == .sftp }
    /// FTP commonly allows anonymous login.
    public var supportsAnonymous: Bool { self == .ftp }
    /// SMB addresses a named share rather than a bare path.
    public var usesShare: Bool { self == .smb }
}

/// How RemoteControl authenticates to a server.
public enum AuthKind: String, Codable, CaseIterable, Sendable, Identifiable {
    /// Password (or, for a key file, the key passphrase) stored in the Keychain.
    case password
    /// A private key file on disk; passphrase (if any) stored in the Keychain.
    case keyFile
    /// The ssh-agent at $SSH_AUTH_SOCK (e.g. the Bitwarden agent). SFTP only.
    case agent
    /// Anonymous login (FTP).
    case anonymous

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .password: return "Password"
        case .keyFile: return "Private key file"
        case .agent: return "ssh-agent (SSH_AUTH_SOCK)"
        case .anonymous: return "Anonymous"
        }
    }

    /// Auth kinds valid for a given protocol.
    public static func available(for proto: ConnectionProtocol) -> [AuthKind] {
        switch proto {
        case .sftp: return [.agent, .keyFile, .password]
        case .ftp: return [.password, .anonymous]
        case .smb: return [.password]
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
    /// Initial remote directory to browse. For SMB this is relative to the share.
    public var remotePath: String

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
        remotePath: String = ""
    ) {
        self.id = id
        self.name = name
        self.proto = proto
        self.host = host
        self.port = port ?? proto.defaultPort
        self.username = username
        self.authKind = authKind
        self.privateKeyPath = privateKeyPath
        self.shareName = shareName
        self.remotePath = remotePath
    }

    // Custom decoding so fields default gracefully when reading a
    // connections.json written by an earlier version. Unknown keys in the file
    // (such as the retired `showInFinder`) are simply ignored.
    private enum CodingKeys: String, CodingKey {
        case id, name, proto, host, port, username, authKind
        case privateKeyPath, shareName, remotePath
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        proto = try c.decodeIfPresent(ConnectionProtocol.self, forKey: .proto) ?? .sftp
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? proto.defaultPort
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        authKind = try c.decodeIfPresent(AuthKind.self, forKey: .authKind) ?? .agent
        privateKeyPath = try c.decodeIfPresent(String.self, forKey: .privateKeyPath)
        shareName = try c.decodeIfPresent(String.self, forKey: .shareName)
        remotePath = try c.decodeIfPresent(String.self, forKey: .remotePath) ?? ""
    }

    /// Keychain account identifier for this connection's secret.
    public var keychainAccount: String { id.uuidString }

    /// A short "user@host" style label for lists.
    public var subtitle: String {
        let userPart = username.isEmpty ? "" : "\(username)@"
        let portPart = port == proto.defaultPort ? "" : ":\(port)"
        return "\(proto.displayName)  ·  \(userPart)\(host)\(portPart)"
    }

    /// The default starting path used when none is configured.
    public var effectiveStartPath: String {
        if !remotePath.isEmpty { return remotePath }
        switch proto {
        case .smb: return "/"
        default: return "."
        }
    }
}
