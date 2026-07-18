import Foundation
import Cssh2

/// Result of running a command on an SSH exec channel.
struct ExecResult {
    var stdout: Data
    var stderr: String
    var exitStatus: Int32

    var succeeded: Bool { exitStatus == 0 }
    var stdoutText: String { String(data: stdout, encoding: .utf8) ?? "" }
}

/// Runs one-shot commands over an SSH *exec* channel on an existing session.
///
/// This is what makes `sudo` possible: the SFTP subsystem has no concept of
/// privilege escalation, so elevated operations shell out here instead.
enum SSHExec {
    // libssh2's channel-open defaults are macros; spell the values out.
    private static let windowSize: UInt32 = 2 * 1024 * 1024
    private static let packetSize: UInt32 = 32768
    private static let stderrStream: Int32 = 1  // SSH_EXTENDED_DATA_STDERR

    /// Run `command`, optionally writing `stdin` to it, and collect the output.
    ///
    /// `onStdout` (when given) receives chunks as they arrive instead of them
    /// being buffered, so large downloads stream straight to disk.
    static func run(
        session: OpaquePointer,
        command: String,
        stdin: (() -> Data?)? = nil,
        onStdout: ((Data) -> Void)? = nil
    ) throws -> ExecResult {
        let channelType = "session"
        guard let channel = libssh2_channel_open_ex(
            session, channelType, UInt32(channelType.utf8.count),
            windowSize, packetSize, nil, 0
        ) else {
            throw TransferError.operationFailed("Could not open an SSH channel")
        }
        defer { libssh2_channel_free(channel) }

        let request = "exec"
        let rc = libssh2_channel_process_startup(
            channel, request, UInt32(request.utf8.count),
            command, UInt32(command.utf8.count)
        )
        guard rc == 0 else {
            throw TransferError.operationFailed("Could not start remote command")
        }

        if let stdin {
            while var chunk = stdin(), !chunk.isEmpty {
                defer {
                    // This may be a credential on its way to `sudo -S`, so don't
                    // leave the plaintext sitting in a freed buffer.
                    chunk.resetBytes(in: 0..<chunk.count)
                }
                try chunk.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                    var offset = 0
                    let base = raw.baseAddress!.assumingMemoryBound(to: CChar.self)
                    while offset < chunk.count {
                        let n = libssh2_channel_write_ex(channel, 0, base + offset, chunk.count - offset)
                        if n < 0 { throw TransferError.operationFailed("Write to remote command failed") }
                        offset += n
                    }
                }
            }
            libssh2_channel_send_eof(channel)
        }

        var stdout = Data()
        var stderr = Data()
        let chunkSize = 32 * 1024
        var buffer = [CChar](repeating: 0, count: chunkSize)

        // Interleave both streams so a chatty stderr can't deadlock the window.
        var stdoutOpen = true
        var stderrOpen = true
        while stdoutOpen || stderrOpen {
            if stdoutOpen {
                let n = libssh2_channel_read_ex(channel, 0, &buffer, chunkSize)
                if n > 0 {
                    let data = buffer.withUnsafeBytes { Data($0.prefix(n)) }
                    if let onStdout { onStdout(data) } else { stdout.append(data) }
                    continue
                }
                // The session is blocking, so 0 means EOF; negative means error.
                // Either way this stream is done.
                stdoutOpen = false
            }
            if stderrOpen {
                let n = libssh2_channel_read_ex(channel, stderrStream, &buffer, chunkSize)
                if n > 0 {
                    stderr.append(buffer.withUnsafeBytes { Data($0.prefix(n)) })
                    continue
                }
                stderrOpen = false
            }
        }

        libssh2_channel_close(channel)
        libssh2_channel_wait_closed(channel)
        let status = libssh2_channel_get_exit_status(channel)

        return ExecResult(
            stdout: stdout,
            stderr: String(data: stderr, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            exitStatus: status
        )
    }

    /// Single-quote a string for safe interpolation into a remote shell command.
    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
