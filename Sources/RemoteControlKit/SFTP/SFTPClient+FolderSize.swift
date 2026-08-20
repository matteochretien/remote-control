import Foundation
import Cssh2

/// Measuring a folder on the server rather than by walking it from here.
///
/// Walking costs a round trip per directory: on a tree with a few thousand
/// folders over a link with 30 ms of latency, that's minutes of staring at a
/// spinner for a number the server can work out in one command. So ask it.
///
/// This needs a shell, which plenty of SFTP accounts deliberately don't have
/// (`ForceCommand internal-sftp`). That's fine — it fails immediately and
/// cleanly, and `FileAccess.folderSize` walks the tree instead.
extension SFTPClient: FolderMeasurable {
    public func measureFolder(_ path: String) async throws -> FolderSize {
        try await perform { try self.measureFolderSync(path) }
    }

    private func measureFolderSync(_ path: String) throws -> FolderSize {
        guard let session else { throw TransferError.notConnected }

        // Sum the apparent sizes rather than disk usage, so the figure matches
        // what a copy would actually move — and what the walk would report.
        // Symlinks aren't followed, for the same reason the walk skips them:
        // one pointing at / would take all night and count everything twice.
        let quoted = SSHExec.quote(path)
        let command = """
        find \(quoted) \\( -type f -printf 'f %s\\n' \\) -o \\( -type d -printf 'd 0\\n' \\) \
        | awk '$1=="f"{b+=$2; f++} $1=="d"{d++} END{printf "%.0f %d %d\\n", b+0, f+0, d+0}'
        """

        let result: ExecResult
        do {
            result = try SSHExec.run(session: session, command: command)
        } catch {
            throw TransferError.unsupported("This server doesn't allow running commands.")
        }
        guard result.succeeded else {
            throw TransferError.unsupported("Couldn't measure \(path) on the server.")
        }

        let fields = result.stdoutText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ")
        guard fields.count == 3,
              let bytes = UInt64(fields[0]),
              let files = Int(fields[1]),
              let folders = Int(fields[2]) else {
            // A `find` without -printf (BSD, busybox) writes something else
            // entirely; walking will get the right answer.
            throw TransferError.unsupported("The server's `find` doesn't report sizes.")
        }

        return FolderSize(
            bytes: bytes,
            files: files,
            // `find` counts the folder we asked about; the walk doesn't.
            folders: max(0, folders - 1)
        )
    }
}
