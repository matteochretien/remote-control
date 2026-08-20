import Foundation
import Cssh2

/// Byte-range reads over SFTP, so media can be played straight off the server
/// instead of being downloaded in full first.
extension SFTPClient: RandomAccessReadable {
    public func fileSize(_ path: String) async throws -> UInt64 {
        try await perform { try self.sizeSync(path) }
    }

    public func readRange(_ path: String, offset: UInt64, length: Int) async throws -> Data {
        try await perform { try self.readRangeSync(path, offset: offset, length: length) }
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
        let chunkSize = Self.chunkSize(for: rateGate)
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        while output.count < length {
            let want = min(chunkSize, length - output.count)
            rateGate?.waitSync(for: want)
            let n = buffer.withUnsafeMutableBytes { raw in
                libssh2_sftp_read(
                    handle, raw.baseAddress!.assumingMemoryBound(to: CChar.self), want
                )
            }
            if n == 0 { break }  // clean EOF
            if n < 0 { throw transferFailure("Read error") }
            output.append(contentsOf: buffer[0..<n])
        }
        return output
    }
}

/// Pulling one slice of a file down on a single open handle, rather than
/// reopening it for every chunk the way `readRange` has to.
extension SFTPClient: RangedFileDownloadable {
    public func downloadRange(
        _ path: String,
        range: Range<UInt64>,
        to local: URL,
        received: @escaping @Sendable (Int) -> Void
    ) async throws {
        try await perform {
            try self.downloadRangeSync(path, range: range, to: local, received: received)
        }
    }

    private func downloadRangeSync(
        _ path: String,
        range: Range<UInt64>,
        to local: URL,
        received: @escaping @Sendable (Int) -> Void
    ) throws {
        guard !range.isEmpty else { return }
        guard let sftp else { throw TransferError.notConnected }
        guard let handle = libssh2_sftp_open_ex(
            sftp, path, UInt32(path.utf8.count), UInt(LIBSSH2_FXF_READ), 0, LIBSSH2_SFTP_OPENFILE
        ) else {
            throw sftpFailure("Could not open \(path)")
        }
        defer { libssh2_sftp_close_handle(handle) }
        libssh2_sftp_seek64(handle, range.lowerBound)

        guard let output = FileHandle(forWritingAtPath: local.path) else {
            throw TransferError.operationFailed("Could not write to \(local.path)")
        }
        defer { try? output.close() }
        try output.seek(toOffset: range.lowerBound)

        let chunkSize = Self.chunkSize(for: rateGate)
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        var remaining = range.count
        while remaining > 0 {
            let want = min(chunkSize, remaining)
            rateGate?.waitSync(for: want)
            let n = buffer.withUnsafeMutableBytes { raw in
                libssh2_sftp_read(handle, raw.baseAddress!.assumingMemoryBound(to: CChar.self), want)
            }
            if n == 0 { break }  // the file ended sooner than its size said
            if n < 0 { throw transferFailure("Read error") }
            output.write(Data(bytes: buffer, count: n))
            remaining -= n
            received(n)
        }
        guard remaining == 0 else {
            throw TransferError.operationFailed(
                "\((path as NSString).lastPathComponent) ended sooner than expected — "
                + "it may have changed while being copied."
            )
        }
    }
}

/// Ranged writes, so one large upload can be split across several SSH sessions.
///
/// Each session opens the same path without `TRUNC`, seeks to its own slice and
/// writes it. Concurrent writes to disjoint ranges of one file are ordinary
/// POSIX behaviour on the server side, which is what makes this safe.
extension SFTPClient: RandomAccessWritable {
    public func createEmpty(_ path: String, size: UInt64) async throws {
        try await perform { try self.createEmptySync(path) }
    }

    public func writeRange(_ path: String, offset: UInt64, data: Data) async throws {
        try await perform { try self.writeRangeSync(path, offset: offset, data: data) }
    }

    /// Truncate (or create) the file once, before the segment writers start —
    /// otherwise a shorter file left over from a previous copy would keep its
    /// tail past the end of the new one.
    private func createEmptySync(_ path: String) throws {
        guard let sftp else { throw TransferError.notConnected }
        let flags = UInt(LIBSSH2_FXF_WRITE | LIBSSH2_FXF_CREAT | LIBSSH2_FXF_TRUNC)
        guard let handle = libssh2_sftp_open_ex(
            sftp, path, UInt32(path.utf8.count), flags, 0o644, LIBSSH2_SFTP_OPENFILE
        ) else {
            throw sftpFailure("Could not create \(path)")
        }
        libssh2_sftp_close_handle(handle)
    }

    private func writeRangeSync(_ path: String, offset: UInt64, data: Data) throws {
        guard let sftp else { throw TransferError.notConnected }
        let flags = UInt(LIBSSH2_FXF_WRITE | LIBSSH2_FXF_CREAT)
        guard let handle = libssh2_sftp_open_ex(
            sftp, path, UInt32(path.utf8.count), flags, 0o644, LIBSSH2_SFTP_OPENFILE
        ) else {
            throw sftpFailure("Could not open \(path) for writing")
        }
        defer { libssh2_sftp_close_handle(handle) }
        libssh2_sftp_seek64(handle, offset)

        let step = Self.chunkSize(for: rateGate)
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let base = raw.baseAddress!.assumingMemoryBound(to: CChar.self)
            var written = 0
            while written < data.count {
                let want = min(step, data.count - written)
                rateGate?.waitSync(for: want)
                let n = libssh2_sftp_write(handle, base + written, want)
                if n < 0 { throw transferFailure("Write error") }
                written += n
            }
        }
    }
}
