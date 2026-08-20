import Foundation

// MARK: - Range reads

/// Byte ranges, which HTTP has had since 1.1 and which cost nothing to use.
///
/// This is the part of WebDAV that flatters it: media plays straight off the
/// server without being downloaded first, and a large file comes down in
/// several pieces at once. The only thing to be careful about is a server that
/// ignores `Range` and sends the whole file anyway — allowed by the spec, and
/// handled in the task delegate by winding forward to the wanted part.
extension WebDAVClient: RandomAccessReadable {
    public func fileSize(_ path: String) async throws -> UInt64 {
        // PROPFIND rather than HEAD: it's the authoritative answer in WebDAV,
        // and plenty of servers omit Content-Length from a HEAD.
        if let size = try? await propfindContentLength(path) { return size }

        let reply = try await headReply(path)
        guard WebDAVStatus.isSuccess(reply.status) else {
            throw WebDAVStatus.error(reply.status, method: "HEAD", path: path, body: reply.data)
        }
        guard let length = reply.header("Content-Length").flatMap(UInt64.init) else {
            throw TransferError.operationFailed(
                "The server wouldn't say how big \((path as NSString).lastPathComponent) is."
            )
        }
        return length
    }

    public func readRange(_ path: String, offset: UInt64, length: Int) async throws -> Data {
        guard length > 0 else { return Data() }
        let range = offset..<(offset + UInt64(length))
        let reply = try await rangedGet(path, range: range, writer: nil)
        guard WebDAVStatus.isSuccess(reply.status) else {
            throw WebDAVStatus.error(reply.status, method: "GET", path: path, body: reply.data)
        }
        return reply.data
    }
}

// MARK: - Ranged downloads

/// Pulling one slice straight into place in the local file.
///
/// Each slice is its own request on its own connection, which is exactly what
/// HTTP is good at — and the reason a big download over WebDAV can go several
/// times faster than a single stream on a server that shapes per connection.
extension WebDAVClient: RangedFileDownloadable {
    public func downloadRange(
        _ path: String,
        range: Range<UInt64>,
        to local: URL,
        received: @escaping @Sendable (Int) -> Void
    ) async throws {
        guard !range.isEmpty else { return }
        guard let output = FileHandle(forWritingAtPath: local.path) else {
            throw TransferError.operationFailed("Could not write to \(local.path)")
        }
        defer { try? output.close() }
        try output.seek(toOffset: range.lowerBound)

        let written = WebDAVByteTally()
        let reply = try await rangedGet(path, range: range) { chunk in
            try output.write(contentsOf: chunk)
            written.add(chunk.count)
            received(chunk.count)
        }
        guard WebDAVStatus.isSuccess(reply.status) else {
            throw WebDAVStatus.error(reply.status, method: "GET", path: path, body: reply.data)
        }
        try output.synchronize()

        guard written.value >= range.count else {
            throw TransferError.operationFailed(
                "\((path as NSString).lastPathComponent) ended sooner than expected — "
                + "it may have changed while being copied."
            )
        }
    }
}

// MARK: - Streaming a range

/// One request for the whole range, with the bytes forwarded as they arrive.
///
/// This is what makes playback over WebDAV usable. Answering a player 256 KB at
/// a time means an HTTP request per chunk — a connection to set up, a TLS
/// handshake, and on something like Nextcloud a complete PHP request behind it
/// — with the player idle while we wait and the socket idle while we feed it.
/// A single `GET` for what the player asked for costs that once, and then the
/// bytes come down continuously, which is exactly what happens when you open
/// the URL in a player yourself.
extension WebDAVClient: RangeStreamable {
    public func streamRange(
        _ path: String,
        range: Range<UInt64>,
        into consume: @escaping @Sendable (Data) throws -> Void
    ) async throws {
        guard !range.isEmpty else { return }
        let reply = try await rangedGet(path, range: range, writer: consume)
        guard WebDAVStatus.isSuccess(reply.status) else {
            throw WebDAVStatus.error(reply.status, method: "GET", path: path, body: reply.data)
        }
    }
}

// MARK: - Server-side copy

/// `COPY` — the one place WebDAV is plainly better than the alternatives here.
///
/// SFTP has to shell out to `cp`, which an sftp-only account can't do, and SMB
/// can't do it at all through this library. WebDAV has a method for it, so a
/// copy between two folders on one server is a single request and not one byte
/// crosses the network.
extension WebDAVClient: ServerSideCopyable {
    public func copyOnServer(from: String, to: String, isDirectory: Bool) async throws {
        let reply = try await copyRequest(from: from, to: to, isDirectory: isDirectory)
        guard WebDAVStatus.isSuccess(reply.status) else {
            // 501/405 mean this server doesn't implement COPY; the caller then
            // falls back to copying the bytes through, so say so in the terms
            // that triggers rather than failing the operation outright.
            if reply.status == 501 || reply.status == 405 {
                throw TransferError.unsupported("This server doesn't support copying on the server.")
            }
            throw WebDAVStatus.error(reply.status, method: "COPY", path: from, body: reply.data)
        }
    }
}

// MARK: - Measuring a folder

/// `PROPFIND` with `Depth: infinity` — the whole tree in one request.
///
/// Walking a WebDAV tree the ordinary way costs a request per directory, which
/// on anything deep is a long wait for a number. One request answers it
/// instead. Servers are allowed to refuse (RFC 4918 says they may, and many do
/// because it's a cheap way to be flooded), and Nextcloud among others always
/// does — so a refusal falls back to the walk without complaint.
extension WebDAVClient: FolderMeasurable {
    public func measureFolder(_ path: String) async throws -> FolderSize {
        let directory = Self.displayDirectory(path)
        let reply = try await infinitePropfind(directory)
        guard reply.status == 207 else {
            throw TransferError.unsupported(
                "This server won't report a folder's contents in one request."
            )
        }

        let resources = try WebDAVMultiStatus.parse(reply.data)
        let selfPath = WebDAVMultiStatus.path(
            fromHref: try url(for: directory, isDirectory: true).absoluteString
        )
        var total = FolderSize()
        for resource in resources where resource.path != selfPath {
            if resource.isCollection {
                total.folders += 1
            } else {
                total.files += 1
                total.bytes += resource.size
            }
        }
        // A server that quietly answers a Depth: infinity request as though it
        // were Depth: 1 would give a plausible, wrong number. One level of
        // children and no grandchildren, with subfolders present, is that
        // signature — walk it properly instead.
        if total.folders > 0, resources.count <= total.folders + total.files + 1,
           !containsNested(resources, under: selfPath) {
            throw TransferError.unsupported("The server only reported one level.")
        }
        return total
    }

    /// Whether anything sits more than one level below `root` — proof the
    /// server really did descend.
    private func containsNested(_ resources: [WebDAVResource], under root: String) -> Bool {
        let rootDepth = root.split(separator: "/").count
        return resources.contains { $0.path.split(separator: "/").count > rootDepth + 1 }
    }
}

// MARK: - Requests these extensions need

/// The requests above, kept here because they need the actor's private
/// plumbing and there's no reason for the main file to know about them.
extension WebDAVClient {
    func propfindContentLength(_ path: String) async throws -> UInt64 {
        let reply = try await send(
            method: "PROPFIND",
            path: path,
            headers: ["Depth": "0", "Content-Type": "application/xml; charset=utf-8"],
            body: Self.sizePropfindBody
        )
        guard reply.status == 207 else {
            throw WebDAVStatus.error(reply.status, method: "PROPFIND", path: path, body: reply.data)
        }
        guard let resource = try WebDAVMultiStatus.parse(reply.data).first else {
            throw TransferError.operationFailed(
                "The server said nothing about \((path as NSString).lastPathComponent)."
            )
        }
        guard !resource.isCollection else {
            throw TransferError.operationFailed(
                "\((path as NSString).lastPathComponent) is a folder, not a file."
            )
        }
        return resource.size
    }

    func headReply(_ path: String) async throws -> WebDAVReply {
        try await send(method: "HEAD", path: path)
    }

    func rangedGet(
        _ path: String,
        range: Range<UInt64>,
        writer: WebDAVTaskDelegate.BodyWriter?
    ) async throws -> WebDAVReply {
        try await send(
            method: "GET",
            path: path,
            // HTTP byte ranges are inclusive at both ends.
            headers: ["Range": "bytes=\(range.lowerBound)-\(range.upperBound - 1)"],
            totalHint: UInt64(range.count),
            wantedRange: range,
            writer: writer
        )
    }

    func copyRequest(from: String, to: String, isDirectory: Bool) async throws -> WebDAVReply {
        try await send(
            method: "COPY",
            path: from,
            isDirectory: isDirectory,
            headers: [
                "Destination": try url(for: to, isDirectory: isDirectory).absoluteString,
                // A whole tree, and replacing what's there — the app has
                // already asked the user about anything in the way.
                "Depth": isDirectory ? "infinity" : "0",
                "Overwrite": "T",
            ]
        )
    }

    func infinitePropfind(_ directory: String) async throws -> WebDAVReply {
        try await send(
            method: "PROPFIND",
            path: directory,
            isDirectory: true,
            headers: ["Depth": "infinity", "Content-Type": "application/xml; charset=utf-8"],
            body: Self.sizePropfindBody
        )
    }

    /// Just enough to add up a folder: what each thing is, and how big.
    static var sizePropfindBody: Data {
        Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:">
          <D:prop>
            <D:resourcetype/>
            <D:getcontentlength/>
          </D:prop>
        </D:propfind>
        """.utf8)
    }
}

/// A byte tally shared with the delegate queue.
///
/// The writer closure runs on URLSession's queue while the awaiting task sits
/// on another, so the count needs a lock however small it is.
final class WebDAVByteTally: @unchecked Sendable {
    private let lock = NSLock()
    private var total: UInt64 = 0

    func add(_ bytes: Int) {
        lock.lock(); total += UInt64(max(0, bytes)); lock.unlock()
    }

    var value: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return total
    }
}
