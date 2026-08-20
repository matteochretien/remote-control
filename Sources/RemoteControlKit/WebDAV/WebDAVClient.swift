import Foundation

/// WebDAV client (RFC 4918) over `URLSession`.
///
/// WebDAV is a filesystem bolted onto HTTP, and the joins show: there is no
/// session to hold open, no working directory, and every operation is a
/// separate request that has to say who it is all over again. What it gives
/// back is a genuinely good fit for a file browser — byte ranges come for free,
/// so media streams and large downloads split across connections; `COPY` and
/// `MOVE` are real server-side operations, so a copy within one server never
/// touches the network.
///
/// Paths shown in the app are POSIX-style and rooted at the connection's base
/// path — `/Photos/a.jpg` on a connection based at `/remote.php/dav/files/alice`
/// is `https://host/remote.php/dav/files/alice/Photos/a.jpg`. The prefix is
/// configuration, not somewhere you can browse to, so it never appears in the
/// path bar and can't be escaped by typing `..`.
public actor WebDAVClient: TransferClient {
    private let connection: RemoteControlShared.Connection
    private let auth: WebDAVAuth
    private let basePath: String
    private var session: URLSession?
    private var rateGate: RateGate?

    public init(connection: RemoteControlShared.Connection, secret: String?) {
        self.connection = connection
        self.basePath = connection.normalizedBasePath
        switch connection.authKind {
        case .anonymous:
            self.auth = .none
        case .token:
            let token = (secret ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            self.auth = token.isEmpty ? .none : .bearer(token)
        default:
            self.auth = .password(user: connection.username, password: secret ?? "")
        }
    }

    // MARK: - TransferClient

    public func connect() async throws {
        // Reconnecting mustn't strand the sockets the last session was holding.
        session?.finishTasksAndInvalidate()
        session = Self.makeSession()
        // Nothing is "connected" in HTTP, so the closest thing to a login is to
        // ask the start folder to describe itself: it proves the host resolves,
        // the credentials work, and the base path really is a DAV collection.
        let path = connection.effectiveStartPath
        let reply = try await send(
            method: "PROPFIND",
            path: path,
            isDirectory: true,
            headers: ["Depth": "0", "Content-Type": "application/xml; charset=utf-8"],
            body: Self.propfindBody
        )
        guard reply.status == 207 else {
            if WebDAVStatus.isSuccess(reply.status) {
                // A 200 with an HTML body is the classic sign of a URL that
                // points at a website rather than at its DAV endpoint.
                throw TransferError.connectionFailed(
                    "\(connection.host) answered, but not as a WebDAV server "
                    + "(HTTP \(reply.status) to a PROPFIND). Check the base path — "
                    + "Nextcloud, for instance, serves WebDAV under "
                    + "/remote.php/dav/files/<username>."
                )
            }
            throw WebDAVStatus.error(reply.status, method: "PROPFIND", path: path, body: reply.data)
        }
    }

    public func home() async throws -> String { connection.effectiveStartPath }

    public func list(_ path: String) async throws -> [FileEntry] {
        let directory = Self.displayDirectory(path)
        let reply = try await send(
            method: "PROPFIND",
            path: directory,
            isDirectory: true,
            headers: ["Depth": "1", "Content-Type": "application/xml; charset=utf-8"],
            body: Self.propfindBody
        )
        guard reply.status == 207 else {
            throw WebDAVStatus.error(
                reply.status, method: "PROPFIND", path: directory, body: reply.data
            )
        }

        let resources = try WebDAVMultiStatus.parse(reply.data)
        // The collection describes itself first; only its children are wanted.
        // Matching on the path alone isn't quite enough — a server that
        // redirected us, or that answers with hrefs under a different prefix,
        // would slip its own entry through and show a folder containing
        // itself. Anything at or above the depth we asked about is that entry.
        let selfPath = WebDAVMultiStatus.path(
            fromHref: try url(for: directory, isDirectory: true).absoluteString
        )
        let selfDepth = selfPath.split(separator: "/").count
        return resources.compactMap { resource in
            guard resource.path != selfPath else { return nil }
            guard resource.path.split(separator: "/").count > selfDepth else { return nil }
            let name = RemotePath.lastComponent(of: resource.path)
            guard !name.isEmpty, name != "." , name != ".." else { return nil }
            return FileEntry(
                path: RemotePath.join(directory, name),
                name: name,
                isDirectory: resource.isCollection,
                // WebDAV has no symlinks, and no POSIX modes to report.
                isSymlink: false,
                size: resource.size,
                modified: resource.modified
            )
        }
    }

    public func download(remote: String, to local: URL, progress: ProgressHandler?) async throws {
        FileManager.default.createFile(atPath: local.path, contents: nil)
        guard let output = FileHandle(forWritingAtPath: local.path) else {
            throw TransferError.operationFailed("Could not create local file \(local.path)")
        }
        defer { try? output.close() }

        let reply = try await send(
            method: "GET",
            path: remote,
            progress: progress,
            writer: { chunk in try output.rc_write(chunk) }
        )
        guard WebDAVStatus.isSuccess(reply.status) else {
            throw WebDAVStatus.error(reply.status, method: "GET", path: remote, body: reply.data)
        }
        try output.synchronize()
        progress?(.done(LocalFileSystem.size(of: local.path)))
    }

    public func upload(local: URL, to remote: String, progress: ProgressHandler?) async throws {
        let size = LocalFileSystem.size(of: local.path)
        var request = try makeRequest(method: "PUT", path: remote, isDirectory: false)
        // Content-Length comes from the file itself; a type is polite and stops
        // servers guessing (some refuse a PUT with no Content-Type at all).
        request.setValue(MediaKind.contentType(for: remote), forHTTPHeaderField: "Content-Type")

        let reply = try await perform(request, fromFile: local, progress: progress, totalHint: size)
        guard WebDAVStatus.isSuccess(reply.status) else {
            throw WebDAVStatus.error(reply.status, method: "PUT", path: remote, body: reply.data)
        }
        progress?(.done(size))
    }

    public func makeDirectory(_ path: String) async throws {
        let reply = try await send(method: "MKCOL", path: path, isDirectory: true)
        guard WebDAVStatus.isSuccess(reply.status) else {
            throw WebDAVStatus.error(reply.status, method: "MKCOL", path: path, body: reply.data)
        }
    }

    public func remove(_ entry: FileEntry) async throws {
        let reply = try await send(
            method: "DELETE", path: entry.path, isDirectory: entry.isDirectory
        )
        // 404 on a delete is the state we wanted anyway.
        guard WebDAVStatus.isSuccess(reply.status) || reply.status == 404 else {
            throw WebDAVStatus.error(
                reply.status, method: "DELETE", path: entry.path, body: reply.data
            )
        }
    }

    public func rename(_ from: String, to newPath: String) async throws {
        let reply = try await send(
            method: "MOVE",
            path: from,
            headers: [
                "Destination": try url(for: newPath, isDirectory: false).absoluteString,
                // The app asks about collisions before it gets here, so a
                // rename that lands on something is one the user chose.
                "Overwrite": "T",
            ]
        )
        guard WebDAVStatus.isSuccess(reply.status) else {
            throw WebDAVStatus.error(reply.status, method: "MOVE", path: from, body: reply.data)
        }
    }

    public func disconnect() async {
        // Finishes the tasks that are still running and then lets go of the
        // sockets; `invalidateAndCancel` would kill a transfer mid-flight.
        session?.finishTasksAndInvalidate()
        session = nil
    }

    public func setRateGate(_ gate: RateGate?) async { rateGate = gate }

    /// A dropped HTTP connection doesn't poison the session the way a dead SSH
    /// or SMB session does — URLSession opens a new socket on the next request.
    /// Re-probing the server would only add a round trip to every retry.
    public func recoverFromTransportFailure() async {}

    // MARK: - Requests

    /// One session per client, so the pool's extra connections really are
    /// separate: each gets its own socket pool and its own cookie jar.
    private static func makeSession() -> URLSession {
        // Ephemeral: nothing — credentials, cookies, cached bodies — is written
        // to disk, and it all goes away with the session.
        let configuration = URLSessionConfiguration.ephemeral
        // A cached listing is a wrong listing. Ask every time.
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        // Fail rather than sit waiting for a network that isn't there.
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 30
        // A big file over a slow link is not a stuck request; only inactivity
        // (above) should time a transfer out.
        configuration.timeoutIntervalForResource = 7 * 24 * 60 * 60
        configuration.httpShouldSetCookies = true
        configuration.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: configuration)
    }

    private func requireSession() throws -> URLSession {
        guard let session else { throw TransferError.notConnected }
        return session
    }

    /// The absolute URL for a path in the app's terms.
    ///
    /// Paths are normalised first, so `..` can't walk out of the configured
    /// base path, and each component is percent-encoded on its own — encoding
    /// the whole path at once would leave a `/` in a filename looking like a
    /// directory separator.
    func url(for path: String, isDirectory: Bool) throws -> URL {
        let normalized = RemotePath.normalize(path.hasPrefix("/") ? path : "/" + path)
        let encoded = normalized
            .split(separator: "/")
            .map { component in
                String(component).addingPercentEncoding(withAllowedCharacters: Self.pathAllowed)
                    ?? String(component)
            }
            .joined(separator: "/")

        var full = basePath
        if !encoded.isEmpty { full += "/" + encoded }
        // A collection is addressed with a trailing slash. Without one most
        // servers answer with a redirect, and a few answer with the wrong thing.
        if isDirectory, !full.hasSuffix("/") { full += "/" }
        if full.isEmpty { full = "/" }

        var components = URLComponents()
        components.scheme = connection.urlScheme
        // An IPv6 literal has to keep its brackets to be a valid authority.
        let host = connection.host.contains(":") && !connection.host.hasPrefix("[")
            ? "[\(connection.host)]" : connection.host
        components.percentEncodedHost = host
        if connection.port != connection.proto.defaultPort(secure: connection.useTLS) {
            components.port = connection.port
        }
        components.percentEncodedPath = full

        guard let url = components.url else {
            throw TransferError.operationFailed(
                "Couldn't build a URL for \(path) on \(connection.host)."
            )
        }
        return url
    }

    /// Characters allowed unescaped inside one path component. Everything in
    /// the URL path set except the separators and the delimiters that would
    /// end the path.
    private static let pathAllowed = CharacterSet.urlPathAllowed
        .subtracting(CharacterSet(charactersIn: "/?#"))

    private func makeRequest(
        method: String,
        path: String,
        isDirectory: Bool,
        headers: [String: String] = [:]
    ) throws -> URLRequest {
        var request = URLRequest(url: try url(for: path, isDirectory: isDirectory))
        request.httpMethod = method
        if let header = auth.preemptiveHeader(secure: connection.useTLS) {
            request.setValue(header, forHTTPHeaderField: "Authorization")
        }
        // Some servers hand a browser-shaped client an HTML error page and a
        // WebDAV client an XML one. Ask for the useful one.
        request.setValue("application/xml, text/xml, */*", forHTTPHeaderField: "Accept")
        request.setValue("RemoteControl", forHTTPHeaderField: "User-Agent")
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        return request
    }

    /// Build and run a request in one go — the shape almost every operation
    /// wants.
    @discardableResult
    func send(
        method: String,
        path: String,
        isDirectory: Bool = false,
        headers: [String: String] = [:],
        body: Data? = nil,
        progress: ProgressHandler? = nil,
        totalHint: UInt64 = 0,
        wantedRange: Range<UInt64>? = nil,
        writer: WebDAVTaskDelegate.BodyWriter? = nil
    ) async throws -> WebDAVReply {
        var request = try makeRequest(
            method: method, path: path, isDirectory: isDirectory, headers: headers
        )
        request.httpBody = body
        return try await perform(
            request,
            progress: progress,
            totalHint: totalHint,
            wantedRange: wantedRange,
            writer: writer
        )
    }

    /// Run a request, bridging URLSession's delegate callbacks to async.
    func perform(
        _ request: URLRequest,
        fromFile: URL? = nil,
        progress: ProgressHandler? = nil,
        totalHint: UInt64 = 0,
        wantedRange: Range<UInt64>? = nil,
        writer: WebDAVTaskDelegate.BodyWriter? = nil
    ) async throws -> WebDAVReply {
        let session = try requireSession()
        let delegate = WebDAVTaskDelegate(
            auth: auth,
            secure: connection.useTLS,
            gate: rateGate,
            writer: writer,
            progress: progress,
            totalHint: totalHint,
            wantedRange: wantedRange
        )
        let task: URLSessionTask = fromFile.map { session.uploadTask(with: request, fromFile: $0) }
            ?? session.dataTask(with: request)
        task.delegate = delegate

        do {
            try Task.checkCancellation()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    delegate.onCompletion = { result in continuation.resume(with: result) }
                    task.resume()
                }
            } onCancel: {
                task.cancel()
            }
        } catch {
            throw WebDAVStatus.error(fromTransport: error, host: connection.host)
        }
    }

    // MARK: - Helpers

    /// The properties worth asking for. `allprop` would be shorter to write and
    /// far more to parse — on a big folder it's the difference between a listing
    /// and a wait, and servers pad it with everything they know.
    private static let propfindBody = Data("""
    <?xml version="1.0" encoding="utf-8"?>
    <D:propfind xmlns:D="DAV:">
      <D:prop>
        <D:resourcetype/>
        <D:getcontentlength/>
        <D:getlastmodified/>
      </D:prop>
    </D:propfind>
    """.utf8)

    /// The path of a folder as the app talks about it: rooted, and without the
    /// trailing slash that the URL will add back.
    static func displayDirectory(_ path: String) -> String {
        let rooted = path.isEmpty || path == "." ? "/" : path
        return RemotePath.normalize(rooted.hasPrefix("/") ? rooted : "/" + rooted)
    }
}

// MARK: - Writing without losing errors

private extension FileHandle {
    /// `write(_:)` traps on a full disk; the throwing form reports it, which is
    /// what a transfer needs so the row can go red instead of the app going away.
    func rc_write(_ data: Data) throws {
        try write(contentsOf: data)
    }
}
