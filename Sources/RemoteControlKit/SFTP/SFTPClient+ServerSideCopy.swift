import Foundation
import Cssh2

/// Copying a file from one place on the server to another, without the bytes
/// ever leaving it.
///
/// SFTP itself has no copy request — the subsystem can read, write, rename and
/// delete, and that's the lot. So the copy is asked for over an ordinary SSH
/// exec channel, the same mechanism the `sudo` support already uses. On a
/// server where that isn't allowed (an account locked to `internal-sftp`, which
/// is common and sensible) the attempt fails immediately and cleanly, and the
/// caller falls back to copying the bytes down and back up.
extension SFTPClient: ServerSideCopyable {
    public func copyOnServer(from: String, to: String, isDirectory: Bool) async throws {
        try await perform { try self.copyOnServerSync(from: from, to: to, isDirectory: isDirectory) }
    }

    private func copyOnServerSync(from: String, to: String, isDirectory: Bool) throws {
        guard let session else { throw TransferError.notConnected }

        // -R for a whole tree; -p keeps timestamps and mode, which is what
        // anyone would expect of a copy made on the far side.
        // --  stops a leading dash in a filename being read as an option.
        let flags = isDirectory ? "-Rp" : "-p"
        let command = "cp \(flags) -- \(SSHExec.quote(from)) \(SSHExec.quote(to))"

        let result: ExecResult
        do {
            result = try SSHExec.run(session: session, command: command)
        } catch {
            // The channel itself was refused: no shell on this account.
            throw TransferError.unsupported("This server doesn't allow running commands.")
        }
        guard result.succeeded else {
            let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            // 126/127 are "couldn't execute" — no `cp`, or a restricted shell.
            // Anything else is a real answer from `cp`: no space, no
            // permission, no such file. Those must reach the user as failures
            // rather than quietly starting a slow copy through the network.
            if result.exitStatus == 126 || result.exitStatus == 127 || detail.isEmpty {
                throw TransferError.unsupported("This server doesn't have a usable `cp`.")
            }
            if detail.localizedCaseInsensitiveContains("permission denied") {
                throw TransferError.permissionDenied(detail)
            }
            throw TransferError.operationFailed(detail)
        }
    }
}
