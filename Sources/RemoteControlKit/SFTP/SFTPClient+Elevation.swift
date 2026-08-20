import Foundation
import Cssh2

/// Privileged operations for SFTP, run through `sudo` on an SSH exec channel.
///
/// **How the password is handled.** `sudo -S` reads the password from stdin,
/// which would collide with the file data we need to pipe for uploads. So the
/// password is only ever used to *prime* sudo's credential timestamp with
/// `sudo -S -v`; the real commands then run under `sudo -n`, leaving stdin free.
/// The password lives in memory for the session only and is cleared on disconnect.
extension SFTPClient: ElevatableClient {
    public func canElevate() async -> Bool {
        (try? await run {
            self.expireSudoCredentialIfStale()
            return self.sudoVerified || self.sudoCredential != nil
        }) ?? false
    }

    public func cacheSudoPassword(_ password: String) async {
        try? await run {
            // Replace rather than mutate, wiping whatever was there.
            self.sudoCredential?.wipe()
            self.sudoCredential = password.isEmpty ? nil : SecureBytes(password)
            self.sudoLastUsed = self.sudoCredential == nil ? nil : Date()
        }
    }

    public func forgetSudoPassword() async {
        try? await run { self.wipeSudoCredential() }
    }

    public func verifySudo() async throws {
        try await perform { try self.primeSudoSync() }
    }

    /// Does this server let us sudo with no password at all?
    /// Used to avoid prompting for a password the server will never ask for.
    public func sudoWorksWithoutPassword() async -> Bool {
        (try? await perform {
            guard let session = self.session else { return false }
            let probe = try SSHExec.run(session: session, command: "sudo -n -v 2>/dev/null")
            if probe.succeeded { self.sudoVerified = true }
            return probe.succeeded
        }) ?? false
    }

    public func elevatedList(_ path: String) async throws -> [FileEntry] {
        try await perform { try self.elevatedListSync(path) }
    }

    public func elevatedDownload(remote: String, to local: URL, progress: ProgressHandler?) async throws {
        try await perform { try self.elevatedDownloadSync(remote: remote, to: local, progress: progress) }
    }

    public func elevatedUpload(local: URL, to remote: String, progress: ProgressHandler?) async throws {
        try await perform { try self.elevatedUploadSync(local: local, to: remote, progress: progress) }
    }

    public func elevatedMakeDirectory(_ path: String) async throws {
        try await perform { _ = try self.sudoSync("mkdir -p -- \(SSHExec.quote(path))") }
    }

    public func elevatedRemove(_ entry: FileEntry) async throws {
        let flag = entry.isDirectory ? "-rf" : "-f"
        try await perform { _ = try self.sudoSync("rm \(flag) -- \(SSHExec.quote(entry.path))") }
    }

    public func elevatedRename(_ from: String, to newPath: String) async throws {
        try await perform {
            _ = try self.sudoSync("mv -- \(SSHExec.quote(from)) \(SSHExec.quote(newPath))")
        }
    }

    // MARK: - Queue-confined implementation

    /// Refresh sudo's credential timestamp so subsequent `sudo -n` calls succeed.
    private func primeSudoSync() throws {
        guard let session else { throw TransferError.notConnected }

        // Already allowed without a password? Nothing to do.
        let passwordless = try SSHExec.run(session: session, command: "sudo -n -v 2>/dev/null")
        if passwordless.succeeded {
            sudoVerified = true
            return
        }

        expireSudoCredentialIfStale()
        guard let credential = sudoCredential, !credential.isEmpty else {
            throw TransferError.sudoPasswordRequired
        }

        var sent = false
        let result = try SSHExec.run(
            session: session,
            command: "sudo -S -p '' -v",
            stdin: {
                if sent { return nil }
                sent = true
                // Built here and wiped by SSHExec once written, so the plaintext
                // exists for as short a time as possible.
                return credential.withBytes { raw -> Data in
                    var line = Data(raw)
                    line.append(0x0A)  // newline terminates sudo's read
                    return line
                }
            }
        )
        guard result.succeeded else {
            // Wrong password: wipe it so the UI prompts again rather than
            // silently retrying a credential the server already rejected.
            wipeSudoCredential()
            let detail = result.stderr.isEmpty ? "sudo rejected the password." : result.stderr
            throw TransferError.authenticationFailed(detail)
        }
        sudoVerified = true
        sudoLastUsed = Date()
    }

    /// Run a command under `sudo -n`, priming credentials first if needed.
    @discardableResult
    private func sudoSync(
        _ command: String,
        stdin: (() -> Data?)? = nil,
        onStdout: ((Data) -> Void)? = nil
    ) throws -> ExecResult {
        expireSudoCredentialIfStale()
        if !sudoVerified { try primeSudoSync() }
        sudoLastUsed = Date()
        guard let session else { throw TransferError.notConnected }

        var result = try SSHExec.run(
            session: session, command: "sudo -n \(command)",
            stdin: stdin, onStdout: onStdout
        )
        // The timestamp may have expired mid-session; re-prime once and retry.
        // Only safe to retry when there's no stdin to replay.
        if !result.succeeded, stdin == nil, result.stderr.localizedCaseInsensitiveContains("password") {
            sudoVerified = false
            try primeSudoSync()
            result = try SSHExec.run(
                session: session, command: "sudo -n \(command)",
                stdin: nil, onStdout: onStdout
            )
        }
        guard result.succeeded else {
            throw TransferError.operationFailed(
                result.stderr.isEmpty ? "Elevated command failed (exit \(result.exitStatus))" : result.stderr
            )
        }
        return result
    }

    private func elevatedListSync(_ path: String) throws -> [FileEntry] {
        // -Q quotes names so spaces and newlines survive parsing;
        // --time-style=+%s gives an unambiguous epoch timestamp.
        let result = try sudoSync("ls -lAQ --time-style=+%s -- \(SSHExec.quote(path))")
        return Self.parseQuotedListing(result.stdoutText, directory: path)
    }

    private func elevatedDownloadSync(remote: String, to local: URL, progress: ProgressHandler?) throws {
        // Size first, so progress is a real fraction rather than a spinner.
        let total = (try? sudoSync("stat -c %s -- \(SSHExec.quote(remote))"))
            .flatMap { UInt64($0.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0

        FileManager.default.createFile(atPath: local.path, contents: nil)
        guard let output = FileHandle(forWritingAtPath: local.path) else {
            throw TransferError.operationFailed("Could not create local file \(local.path)")
        }
        defer { try? output.close() }

        var received: UInt64 = 0
        _ = try sudoSync("cat -- \(SSHExec.quote(remote))", onStdout: { chunk in
            output.write(chunk)
            received += UInt64(chunk.count)
            self.rateGate?.waitSync(for: chunk.count)
            progress?(TransferProgress(bytesCompleted: received, bytesTotal: total))
        })
        progress?(.done(total > 0 ? total : received))
    }

    private func elevatedUploadSync(local: URL, to remote: String, progress: ProgressHandler?) throws {
        guard let input = FileHandle(forReadingAtPath: local.path) else {
            throw TransferError.operationFailed("Could not read local file \(local.path)")
        }
        defer { try? input.close() }
        let total = (try? FileManager.default.attributesOfItem(atPath: local.path)[.size] as? UInt64) ?? nil

        var sent: UInt64 = 0
        let chunkSize = Self.chunkSize(for: rateGate)
        _ = try sudoSync("tee -- \(SSHExec.quote(remote)) > /dev/null", stdin: {
            let chunk = input.readData(ofLength: chunkSize)
            if chunk.isEmpty { return nil }
            sent += UInt64(chunk.count)
            self.rateGate?.waitSync(for: chunk.count)
            progress?(TransferProgress(bytesCompleted: sent, bytesTotal: total ?? 0))
            return chunk
        })
        progress?(.done(total ?? sent))
    }

    // MARK: - Listing parser

    /// Parse GNU `ls -lAQ --time-style=+%s` output.
    ///
    /// A line looks like:
    /// `-rw-r--r-- 1 root root 1234 1700000000 "notes file.txt"`
    /// and for a symlink: `lrwxrwxrwx 1 root root 7 1700000000 "a" -> "b"`
    static func parseQuotedListing(_ text: String, directory: String) -> [FileEntry] {
        var entries: [FileEntry] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine)
            if line.hasPrefix("total ") { continue }

            // Split off the six fixed fields; everything after is the quoted name.
            var fields: [String] = []
            var remainder = Substring(line)
            for _ in 0..<6 {
                remainder = remainder.drop(while: { $0 == " " })
                guard let space = remainder.firstIndex(of: " ") else { break }
                fields.append(String(remainder[..<space]))
                remainder = remainder[space...]
            }
            guard fields.count == 6 else { continue }
            let namePart = remainder.drop(while: { $0 == " " })
            guard let name = firstQuotedString(String(namePart)), name != ".", name != ".." else { continue }

            let modeField = fields[0]
            guard let typeChar = modeField.first else { continue }
            let isDir = typeChar == "d"
            let isLink = typeChar == "l"

            entries.append(FileEntry(
                path: RemotePath.join(directory, name),
                name: name,
                isDirectory: isDir,
                isSymlink: isLink,
                size: UInt64(fields[4]) ?? 0,
                modified: Double(fields[5]).map { Date(timeIntervalSince1970: $0) },
                permissions: FileEntry.modeBits(fromListingField: modeField),
                owner: fields[2],
                group: fields[3]
            ))
        }
        return entries
    }

    /// Extract and unescape the first C-style quoted string in `text`.
    private static func firstQuotedString(_ text: String) -> String? {
        guard let start = text.firstIndex(of: "\"") else { return nil }
        var out = ""
        var index = text.index(after: start)
        while index < text.endIndex {
            let char = text[index]
            if char == "\"" { return out }
            if char == "\\" {
                index = text.index(after: index)
                guard index < text.endIndex else { break }
                switch text[index] {
                case "n": out.append("\n")
                case "t": out.append("\t")
                case "r": out.append("\r")
                case "\\": out.append("\\")
                case "\"": out.append("\"")
                default: out.append(text[index])
                }
            } else {
                out.append(char)
            }
            index = text.index(after: index)
        }
        return out.isEmpty ? nil : out
    }
}
