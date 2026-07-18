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
    """
    FileHandle.standardError.write(Data((text + "\n").utf8))
    exit(2)
}

func parse() -> (Connection, String?, String?) {
    let args = Array(CommandLine.arguments.dropFirst())
    guard args.count >= 5 else { usageAndExit() }

    guard let proto = ConnectionProtocol(rawValue: args[0].lowercased()) else { usageAndExit() }
    let host = args[1]
    let port = Int(args[2]) ?? proto.defaultPort
    let user = args[3] == "-" ? "" : args[3]
    let authSpec = args[4]

    var authKind: AuthKind = .password
    var secret: String?
    var keyPath: String?

    if authSpec == "agent" {
        authKind = .agent
    } else if authSpec == "anonymous" {
        authKind = .anonymous
    } else if authSpec.hasPrefix("password:") {
        authKind = .password
        secret = String(authSpec.dropFirst("password:".count))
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
    var pathArgIndex = 5
    if proto == .smb {
        guard args.count >= 6 else { usageAndExit() }
        share = args[5]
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
        print("  connected. listing \"\(start)\":\n")
        let entries = try await client.list(start).sortedForBrowser()
        if entries.isEmpty {
            print("  (empty)")
        }
        for entry in entries {
            let kind = entry.isDirectory ? "d" : (entry.isSymlink ? "l" : "-")
            let size = entry.isDirectory ? "" : FileManager.sizeStringSmoke(entry.size)
            print(String(format: "  %@ %10@  %@", kind, size as NSString, entry.name))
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
