import AppKit
import Foundation
import RemoteControlKit

/// Opens a terminal window already sitting in the folder a pane is showing —
/// the local directory, or an SSH session on the SFTP server's current path.
///
/// The mechanism is a throwaway `.command` script handed to LaunchServices.
/// That way the session lands in whichever terminal the user has chosen to open
/// shell scripts (Terminal, iTerm, Ghostty…) rather than a hard-coded
/// Terminal.app, and it needs no Automation consent — scripting Terminal
/// directly would put a permission prompt in front of a one-click action.
///
/// The script removes itself the moment it starts. Unlinking a file a shell is
/// still reading is safe on POSIX: the open descriptor keeps the bytes alive.
enum TerminalLauncher {
    enum LaunchError: LocalizedError {
        case unsupported(ConnectionProtocol)
        case noHandler
        case scriptFailed(String)

        var errorDescription: String? {
            switch self {
            case .unsupported(let proto):
                return "\(proto.displayName) has no shell to open. Only SFTP servers can be opened in a terminal."
            case .noHandler:
                return "No app is set to open shell scripts, so no terminal window could be started."
            case .scriptFailed(let reason):
                return "Couldn’t prepare the terminal session: \(reason)"
            }
        }
    }

    /// True when this server has a shell we can get to. FTP and SMB don't.
    static func canOpen(_ connection: Connection) -> Bool {
        connection.proto == .sftp
    }

    /// Open a terminal in a local directory.
    static func openLocal(at path: String) throws {
        try run(script: [cdLine(to: path), loginShellLine], named: "Terminal")
    }

    /// Open an SSH session on `connection`, landing in `path`.
    static func openSSH(to connection: Connection, at path: String) throws {
        guard connection.proto == .sftp else { throw LaunchError.unsupported(connection.proto) }

        var lines: [String] = []

        // Point ssh at the same agent the SFTP session authenticated with. A GUI
        // launch inherits launchd's SSH_AUTH_SOCK, which names Apple's empty
        // built-in agent, and the terminal we spawn would inherit it too — so
        // agent auth would fail here even though it works in the app.
        if connection.authKind == .agent,
           let socket = SFTPClient.agentSocketCandidates().first {
            lines.append("export SSH_AUTH_SOCK=\(shellQuoted(socket))")
        }

        var arguments = ["ssh", "-t"]
        if connection.port != ConnectionProtocol.sftp.defaultPort {
            arguments += ["-p", String(connection.port)]
        }
        if connection.authKind == .keyFile,
           let key = connection.privateKeyPath, !key.isEmpty {
            // IdentitiesOnly stops ssh from walking its default keys first and
            // burning the server's auth attempts before it reaches ours.
            arguments += ["-i", shellQuoted(key), "-o", "IdentitiesOnly=yes"]
        }
        let destination = connection.username.isEmpty
            ? connection.host
            : "\(connection.username)@\(connection.host)"
        arguments.append(shellQuoted(destination))

        // Two shells parse this string in turn, so it is quoted twice: the path
        // for the server's shell, then the whole command again for ours. The
        // outer single quotes also keep `$SHELL` from expanding here — it has to
        // resolve on the far side, to the server's login shell.
        var remote = ""
        if let cd = cdLine(to: path) { remote = cd + "; " }
        remote += "exec \"${SHELL:-/bin/sh}\" -l"
        arguments.append(shellQuoted(remote))

        lines.append("exec " + arguments.joined(separator: " "))
        try run(script: lines, named: connection.host.isEmpty ? "Terminal" : connection.host)
    }

    // MARK: - Script

    /// `cd` into `path`, or nothing when the pane is already at the shell's own
    /// starting point (SFTP panes browse home as ".").
    ///
    /// A folder that has since been removed only warns: bailing out would open a
    /// window and close it again in the same instant, which explains nothing.
    private static func cdLine(to path: String) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != "." else { return nil }
        let warning = "RemoteControl: couldn’t enter \(trimmed) — starting in the default folder."
        return "cd \(shellQuoted(trimmed)) || printf '%s\\n' \(shellQuoted(warning)) >&2"
    }

    private static let loginShellLine = "exec \"${SHELL:-/bin/zsh}\" -l"

    private static func run(script lines: [String?], named name: String) throws {
        let body = ([
            "#!/bin/sh",
            // Self-destruct first: nothing here is worth leaving on disk, and the
            // window may stay open for hours.
            "rm -f -- \"$0\"",
        ] + lines.compactMap { $0 }).joined(separator: "\n") + "\n"

        // A directory per launch, so two servers with the same name can't collide
        // and the file name is free to be the window's title.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteControl-Terminal", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let script = directory.appendingPathComponent("\(name).command")

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try body.write(to: script, atomically: true, encoding: .utf8)
            // Executable by this user only — it names the host, user and path.
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: script.path
            )
        } catch {
            throw LaunchError.scriptFailed(error.localizedDescription)
        }

        guard NSWorkspace.shared.open(script) else {
            try? FileManager.default.removeItem(at: directory)
            throw LaunchError.noHandler
        }

        // The script unlinks itself, leaving the empty directory behind; clear it
        // once the terminal has certainly read the file.
        DispatchQueue.global().asyncAfter(deadline: .now() + 30) {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// Wrap a string so a POSIX shell reads it as one literal argument.
    private static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
