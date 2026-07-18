import Foundation
import Cssh2

/// Byte-range reads over SFTP, so media can be played straight off the server
/// instead of being downloaded in full first.
extension SFTPClient: RandomAccessReadable {
    public func fileSize(_ path: String) async throws -> UInt64 {
        try await run { try self.sizeSync(path) }
    }

    public func readRange(_ path: String, offset: UInt64, length: Int) async throws -> Data {
        try await run { try self.readRangeSync(path, offset: offset, length: length) }
    }

    private func sizeSync(_ path: String) throws -> UInt64 {
        guard let sftp else { throw TransferError.notConnected }
        var attrs = LIBSSH2_SFTP_ATTRIBUTES()
        let rc = libssh2_sftp_stat_ex(
            sftp, path, UInt32(path.utf8.count), LIBSSH2_SFTP_STAT, &attrs
        )
        guard rc == 0 else { throw sftpFailure("Could not stat \(path)") }
        return attrs.filesize
    }

    private func readRangeSync(_ path: String, offset: UInt64, length: Int) throws -> Data {
        guard let sftp else { throw TransferError.notConnected }
        guard let handle = libssh2_sftp_open_ex(
            sftp, path, UInt32(path.utf8.count), UInt(LIBSSH2_FXF_READ), 0, LIBSSH2_SFTP_OPENFILE
        ) else {
            throw sftpFailure("Could not open \(path)")
        }
        defer { libssh2_sftp_close_handle(handle) }

        libssh2_sftp_seek64(handle, offset)

        var output = Data()
        output.reserveCapacity(length)
        let chunkSize = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        while output.count < length {
            let want = min(chunkSize, length - output.count)
            let n = buffer.withUnsafeMutableBytes { raw in
                libssh2_sftp_read(
                    handle, raw.baseAddress!.assumingMemoryBound(to: CChar.self), want
                )
            }
            if n == 0 { break }  // clean EOF
            if n < 0 { throw TransferError.operationFailed("Read error: \(lastError())") }
            output.append(contentsOf: buffer[0..<n])
        }
        return output
    }
}
