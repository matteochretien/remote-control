import Foundation
import RemoteControlKit

// Command-line smoke test for the RemoteControl protocol engine.
//
// Usage:
//   rc-smoke sftp <host> <port> <user> agent               [remotePath]
//   rc-smoke sftp <host> <port> <user> password:<pw>       [remotePath]
//   rc-smoke sftp <host> <port> <user> key:<path>[:phrase] [remotePath]
//   rc-smoke ftp  <host> <port> <user> password:<pw>       [remotePath]
//   rc-smoke ftp  <host> <port> -      anonymous           [remotePath]
//   rc-smoke smb  <host> <port> <user> password:<pw> <share> [remotePath]
//   rc-smoke webdav <host> <port> <user> password:<pw> <basePath> [remotePath]
//
// It connects, resolves the home/start directory, lists it, and prints entries.

func usageAndExit() -> Never {
    let text = """
    rc-smoke — RemoteControl engine smoke test

      rc-smoke sftp <host> <port> <user> agent               [remotePath]
      rc-smoke sftp <host> <port> <user> password:<pw>       [remotePath]
      rc-smoke sftp <host> <port> <user> key:<path>[:phrase] [remotePath]
      rc-smoke ftp  <host> <port> <user> password:<pw>       [remotePath]
      rc-smoke ftp  <host> <port> -      anonymous           [remotePath]
      rc-smoke smb  <host> <port> <user> password:<pw> <share> [remotePath]
      rc-smoke smb  <host> <port> <user> password:<pw> -       (lists all shares)
      rc-smoke webdav <host> <port> <user> password:<pw> <basePath> [remotePath]
      rc-smoke webdav <host> <port> -    anonymous       -        [remotePath]

    WebDAV takes the URL path its tree starts at as the sixth argument
    ("-" for the host root), e.g. /remote.php/dav/files/alice. It speaks
    https unless RC_PLAINTEXT=1 is set; use "token:<t>" to send a bearer
    token instead of a password.

    Use "password:-" to read the password from $RC_PASSWORD instead of argv,
    keeping it out of shell history and the process list.

    Environment:
      RC_PASSWORD=<pw>       password when the auth spec is "password:-"
      RC_PLAINTEXT=1         speak http rather than https (WebDAV only)
      RC_SUDO=1              list via sudo on an SSH exec channel (SFTP only)
      RC_SUDO_PASSWORD=<pw>  password for sudo, when it isn't passwordless
      RC_IDLE_SECONDS=<n>    sit idle for n seconds, then list again
    """
    FileHandle.standardError.write(Data((text + "\n").utf8))
    exit(2)
}

func parse() -> (Connection, String?, String?) {
    let args = Array(CommandLine.arguments.dropFirst())
    guard args.count >= 5 else { usageAndExit() }

    guard let proto = ConnectionProtocol(rawValue: args[0].lowercased()) else { usageAndExit() }
    let useTLS = ProcessInfo.processInfo.environment["RC_PLAINTEXT"] != "1"
    let host = args[1]
    let port = Int(args[2]) ?? proto.defaultPort(secure: useTLS)
    let user = args[3] == "-" ? "" : args[3]
    let authSpec = args[4]

    var authKind: AuthKind = .password
    var secret: String?
    var keyPath: String?

    if authSpec == "agent" {
        authKind = .agent
    } else if authSpec == "anonymous" {
        authKind = .anonymous
    } else if authSpec == "password:-" {
        // Read from $RC_PASSWORD so the password stays out of shell history
        // and out of the process list, where argv is world-readable.
        authKind = .password
        guard let fromEnv = ProcessInfo.processInfo.environment["RC_PASSWORD"], !fromEnv.isEmpty else {
            FileHandle.standardError.write(Data("password:- needs RC_PASSWORD to be set\n".utf8))
            exit(2)
        }
        secret = fromEnv
    } else if authSpec.hasPrefix("password:") {
        authKind = .password
        secret = String(authSpec.dropFirst("password:".count))
    } else if authSpec.hasPrefix("token:") {
        authKind = .token
        secret = String(authSpec.dropFirst("token:".count))
    } else if authSpec.hasPrefix("key:") {
        authKind = .keyFile
        let rest = String(authSpec.dropFirst("key:".count))
        if let colon = rest.firstIndex(of: ":") {
            keyPath = String(rest[..<colon])
            secret = String(rest[rest.index(after: colon)...])
        } else {
            keyPath = rest
        }
    } else {
        usageAndExit()
    }

    var share: String?
    var basePath: String?
    var pathArgIndex = 5
    if proto == .smb {
        guard args.count >= 6 else { usageAndExit() }
        // "-" means no share: browse the server's share list at the root.
        share = args[5] == "-" ? nil : args[5]
        pathArgIndex = 6
    } else if proto == .webdav {
        guard args.count >= 6 else { usageAndExit() }
        // "-" means the tree starts at the host's root.
        basePath = args[5] == "-" ? nil : args[5]
        pathArgIndex = 6
    }
    let remotePath = args.count > pathArgIndex ? args[pathArgIndex] : ""

    let connection = Connection(
        name: "smoke",
        proto: proto,
        host: host,
        port: port,
        username: user,
        authKind: authKind,
        privateKeyPath: keyPath,
        shareName: share,
        basePath: basePath,
        useTLS: useTLS,
        remotePath: remotePath
    )
    return (connection, secret, remotePath.isEmpty ? nil : remotePath)
}

func run() async {
    let (connection, secret, explicitPath) = parse()
    print("→ \(connection.proto.displayName) \(connection.username)@\(connection.host):\(connection.port)  auth=\(connection.authKind.rawValue)")
    if connection.authKind == .agent {
        print("  SSH_AUTH_SOCK = \(ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] ?? "<unset>")")
    }

    let client = TransferClientFactory.make(for: connection, secret: secret)
    do {
        print("  connecting…")
        try await client.connect()
        let start: String
        if let explicitPath {
            start = explicitPath
        } else {
            start = try await client.home()
        }
        // RC_STREAM=1 publishes the given remote path on the loopback media
        // server and blocks, so it can be exercised with curl or a player.
        if ProcessInfo.processInfo.environment["RC_STREAM"] == "1" {
            guard let target = explicitPath else {
                FileHandle.standardError.write(Data("RC_STREAM needs a remote path argument\n".utf8))
                exit(2)
            }
            guard let readable = client as? RandomAccessReadable else {
                FileHandle.standardError.write(Data("\(connection.proto.displayName) can't do range reads\n".utf8))
                exit(2)
            }
            let size = try await readable.fileSize(target)
            let url = try await MediaStreamServer.shared.publish(
                path: target,
                name: (target as NSString).lastPathComponent,
                size: size,
                client: readable,
                contentType: MediaKind.contentType(for: target)
            )
            print("  streaming \(size) bytes at:\n  \(url.absoluteString)\n  (ctrl-C to stop)")
            try await Task.sleep(for: .seconds(600))
            exit(0)
        }

        // RC_SUDO=1 exercises the elevated (sudo over an SSH exec channel) path.
        // RC_SUDO_PASSWORD supplies the password when sudo isn't passwordless.
        let wantsSudo = ProcessInfo.processInfo.environment["RC_SUDO"] == "1"
        let entries: [FileEntry]
        if wantsSudo, let elevatable = client as? ElevatableClient {
            if let password = ProcessInfo.processInfo.environment["RC_SUDO_PASSWORD"], !password.isEmpty {
                await elevatable.cacheSudoPassword(password)
            }
            try await elevatable.verifySudo()
            print("  sudo verified. listing \"\(start)\" as root:\n")
            entries = try await elevatable.elevatedList(start).sortedForBrowser()
        } else {
            if wantsSudo { print("  (RC_SUDO set, but \(connection.proto.displayName) can't elevate)") }
            print("  connected. listing \"\(start)\":\n")
            entries = try await client.list(start).sortedForBrowser()
        }
        if entries.isEmpty {
            print("  (empty)")
        }
        for entry in entries {
            let kind = entry.isDirectory ? "d" : (entry.isSymlink ? "l" : "-")
            let size = entry.isDirectory ? "" : FileManager.sizeStringSmoke(entry.size)
            let mode = entry.permissionString ?? "---------"
            let owner = [entry.owner, entry.group].compactMap { $0 }.joined(separator: ":")
            let flag = entry.isHidden ? "H" : " "
            print(String(
                format: "  %@%@ %@ %8@  %-12@ %@",
                kind, mode, flag, size as NSString, owner as NSString, entry.name
            ))
        }
        // RC_IDLE_SECONDS=<n> goes quiet for a while and then lists again — the
        // shape of the bug where a server (or a firewall) closes an idle session
        // and the next call dies with "Unable to send FXP_OPEN* (-43)".
        if let idle = ProcessInfo.processInfo.environment["RC_IDLE_SECONDS"].flatMap(Double.init), idle > 0 {
            print("\n  idling \(Int(idle))s, then listing again…")
            try await Task.sleep(for: .seconds(idle))
            let again = try await client.list(start)
            print("  ✓ still working after idle — \(again.count) item(s)")
        }

        await client.disconnect()
        print("\n✓ OK — \(entries.count) item(s)")
    } catch {
        let message = (error as? TransferError)?.errorDescription ?? error.localizedDescription
        FileHandle.standardError.write(Data(("✗ FAILED: \(message)\n").utf8))
        exit(1)
    }
}

extension FileManager {
    static func sizeStringSmoke(_ bytes: UInt64) -> String {
        let f = ByteCountFormatter(); f.countStyle = .file
        return f.string(fromByteCount: Int64(bytes))
    }
}

await run()
