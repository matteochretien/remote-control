import Foundation
import Network
@testable import RemoteControlKit

/// A small WebDAV server on the loopback interface, backed by a real directory.
///
/// The parsing tests cover the shapes servers send; this covers everything
/// between them and the disk — the requests the client actually builds, the
/// URLSession delegate that moves the bytes, authentication, ranges, and the
/// methods that only exist over the wire. It's a stub in the sense that it
/// implements just the parts of RFC 4918 this client uses, but it is a real
/// HTTP server and the client talks to it exactly as it would to Nextcloud.
final class DAVServerStub: @unchecked Sendable {
    /// The directory the DAV tree is served from.
    let root: URL
    /// The URL path prefix the tree hangs off, e.g. "/dav". May be empty.
    let basePath: String

    /// Credentials required, or nil to serve anonymously.
    var credentials: (user: String, password: String)?
    /// Answer `Range` requests with the whole file, as some servers do.
    var ignoresRanges = false
    /// Refuse `Depth: infinity`, as Nextcloud and most public servers do.
    var allowsInfiniteDepth = true
    /// Fail the next request with this status, then forget it.
    var nextFailureStatus: Int?
    /// Seconds to stall every request, standing in for the per-request cost a
    /// real server has — a handshake, an auth check, a PHP bootstrap.
    var perRequestDelay: TimeInterval = 0

    private let queue = DispatchQueue(label: "dav.stub")
    private var listener: NWListener?
    private(set) var port: UInt16 = 0

    private let logLock = NSLock()
    private var log: [(method: String, path: String, headers: [String: String])] = []

    init(root: URL, basePath: String = "/dav") {
        self.root = root
        self.basePath = basePath
    }

    // MARK: Lifecycle

    func start() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)

        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: DispatchQueue.global(qos: .userInitiated))
            Task { await self?.serve(connection) }
        }
        port = try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            listener.stateUpdateHandler = { state in
                guard !resumed else { return }
                switch state {
                case .ready:
                    resumed = true
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    resumed = true
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        self.listener = listener
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    /// A connection pointed at this server.
    func connection(
        user: String? = nil, password: String? = nil, startPath: String = "/"
    ) -> Connection {
        Connection(
            name: "stub",
            proto: .webdav,
            host: "127.0.0.1",
            port: Int(port),
            username: user ?? "",
            authKind: user == nil ? .anonymous : .password,
            basePath: basePath.isEmpty ? nil : basePath,
            useTLS: false,
            remotePath: startPath
        )
    }

    /// Every request seen so far, for asserting on what the client sent.
    var requests: [(method: String, path: String, headers: [String: String])] {
        logLock.lock(); defer { logLock.unlock() }
        return log
    }

    func clearRequests() {
        logLock.lock(); log.removeAll(); logLock.unlock()
    }

    // MARK: Serving

    private func serve(_ connection: NWConnection) async {
        defer { connection.cancel() }
        guard let request = await readRequest(connection) else { return }

        logLock.lock()
        log.append((request.method, request.path, request.headers))
        let delay = perRequestDelay
        logLock.unlock()

        if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
        let response = respond(to: request)
        await send(connection, response)
    }

    private struct Request {
        var method: String
        /// The raw, still-encoded request target.
        var target: String
        /// The decoded path.
        var path: String
        var headers: [String: String]
        var body: Data
    }

    private struct Response {
        var status: Int
        var reason: String
        var headers: [String: String] = [:]
        var body: Data = Data()
    }

    private func respond(to request: Request) -> Response {
        if let status = nextFailureStatus {
            nextFailureStatus = nil
            return Response(status: status, reason: "Failed On Purpose",
                            body: Data("<d:error>deliberate</d:error>".utf8))
        }
        if let denial = authorise(request) { return denial }

        guard let local = localURL(for: request.path) else {
            return Response(status: 400, reason: "Bad Request")
        }

        switch request.method {
        case "PROPFIND": return propfind(request, local: local)
        case "GET", "HEAD": return get(request, local: local, includeBody: request.method == "GET")
        case "PUT": return put(request, local: local)
        case "MKCOL": return mkcol(local: local)
        case "DELETE": return delete(local: local)
        case "MOVE", "COPY": return moveOrCopy(request, from: local)
        default: return Response(status: 405, reason: "Method Not Allowed")
        }
    }

    /// Basic auth, the way a server that hasn't been told otherwise does it.
    private func authorise(_ request: Request) -> Response? {
        guard let credentials else { return nil }
        let expected = "Basic " + Data("\(credentials.user):\(credentials.password)".utf8)
            .base64EncodedString()
        guard request.headers["authorization"] == expected else {
            return Response(
                status: 401,
                reason: "Unauthorized",
                headers: ["WWW-Authenticate": #"Basic realm="stub""#],
                body: Data("Bad credentials".utf8)
            )
        }
        return nil
    }

    // MARK: Methods

    private func propfind(_ request: Request, local: URL) -> Response {
        guard FileManager.default.fileExists(atPath: local.path) else {
            return Response(status: 404, reason: "Not Found")
        }
        let depth = request.headers["depth"] ?? "1"
        if depth == "infinity", !allowsInfiniteDepth {
            return Response(status: 403, reason: "Forbidden",
                            body: Data("<d:error>Depth: infinity is not allowed</d:error>".utf8))
        }

        var urls = [local]
        if depth != "0", isDirectory(local) {
            urls += children(of: local, recursive: depth == "infinity")
        }
        let body = multistatus(for: urls)
        return Response(
            status: 207, reason: "Multi-Status",
            headers: ["Content-Type": "application/xml; charset=utf-8"],
            body: body
        )
    }

    private func get(_ request: Request, local: URL, includeBody: Bool) -> Response {
        guard let data = try? Data(contentsOf: local), !isDirectory(local) else {
            return Response(status: 404, reason: "Not Found")
        }
        var headers = [
            "Content-Type": "application/octet-stream",
            "Accept-Ranges": "bytes",
        ]

        guard let spec = request.headers["range"], !ignoresRanges else {
            headers["Content-Length"] = String(data.count)
            return Response(status: 200, reason: "OK", headers: headers,
                            body: includeBody ? data : Data())
        }
        guard let range = Self.parseRange(spec, count: data.count) else {
            return Response(status: 416, reason: "Range Not Satisfiable")
        }
        let slice = data.subdata(in: range)
        headers["Content-Length"] = String(slice.count)
        headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(data.count)"
        return Response(status: 206, reason: "Partial Content", headers: headers,
                        body: includeBody ? slice : Data())
    }

    private func put(_ request: Request, local: URL) -> Response {
        let existed = FileManager.default.fileExists(atPath: local.path)
        guard FileManager.default.fileExists(atPath: local.deletingLastPathComponent().path) else {
            return Response(status: 409, reason: "Conflict")
        }
        do {
            try request.body.write(to: local)
        } catch {
            return Response(status: 500, reason: "Internal Server Error")
        }
        return existed
            ? Response(status: 204, reason: "No Content")
            : Response(status: 201, reason: "Created")
    }

    private func mkcol(local: URL) -> Response {
        guard !FileManager.default.fileExists(atPath: local.path) else {
            return Response(status: 405, reason: "Method Not Allowed")
        }
        guard FileManager.default.fileExists(atPath: local.deletingLastPathComponent().path) else {
            return Response(status: 409, reason: "Conflict")
        }
        do {
            try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
            return Response(status: 201, reason: "Created")
        } catch {
            return Response(status: 500, reason: "Internal Server Error")
        }
    }

    private func delete(local: URL) -> Response {
        guard FileManager.default.fileExists(atPath: local.path) else {
            return Response(status: 404, reason: "Not Found")
        }
        try? FileManager.default.removeItem(at: local)
        return Response(status: 204, reason: "No Content")
    }

    private func moveOrCopy(_ request: Request, from source: URL) -> Response {
        guard let destination = request.headers["destination"],
              let url = URL(string: destination),
              let target = localURL(for: url.path.removingPercentEncoding ?? url.path) else {
            return Response(status: 400, reason: "Bad Request")
        }
        guard FileManager.default.fileExists(atPath: source.path) else {
            return Response(status: 404, reason: "Not Found")
        }
        let existed = FileManager.default.fileExists(atPath: target.path)
        if existed, request.headers["overwrite"]?.uppercased() == "F" {
            return Response(status: 412, reason: "Precondition Failed")
        }
        if existed { try? FileManager.default.removeItem(at: target) }
        do {
            if request.method == "MOVE" {
                try FileManager.default.moveItem(at: source, to: target)
            } else {
                try FileManager.default.copyItem(at: source, to: target)
            }
        } catch {
            return Response(status: 409, reason: "Conflict")
        }
        return existed
            ? Response(status: 204, reason: "No Content")
            : Response(status: 201, reason: "Created")
    }

    // MARK: Bodies

    private func multistatus(for urls: [URL]) -> Data {
        var xml = #"<?xml version="1.0" encoding="utf-8"?>"# + "\n"
        xml += #"<d:multistatus xmlns:d="DAV:">"# + "\n"
        for url in urls {
            let directory = isDirectory(url)
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
            let modified = (attributes?[.modificationDate] as? Date) ?? Date()

            xml += "<d:response><d:href>\(href(for: url))</d:href><d:propstat><d:prop>"
            xml += directory
                ? "<d:resourcetype><d:collection/></d:resourcetype>"
                : "<d:resourcetype/><d:getcontentlength>\(size)</d:getcontentlength>"
            xml += "<d:getlastmodified>\(Self.httpDate.string(from: modified))</d:getlastmodified>"
            xml += "</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>\n"
        }
        xml += "</d:multistatus>"
        return Data(xml.utf8)
    }

    /// The href for a file: the base path plus its position under the root,
    /// each component percent-encoded, as a server would write it.
    private func href(for url: URL) -> String {
        let relative = url.standardizedFileURL.path
            .replacingOccurrences(of: root.standardizedFileURL.path, with: "")
        let encoded = relative
            .split(separator: "/")
            .map { component in
                String(component).addingPercentEncoding(
                    withAllowedCharacters: CharacterSet.urlPathAllowed
                        .subtracting(CharacterSet(charactersIn: "/?#&"))
                ) ?? String(component)
            }
            .joined(separator: "/")
        var path = basePath
        if !encoded.isEmpty { path += "/" + encoded }
        if isDirectory(url), !path.hasSuffix("/") { path += "/" }
        return path.isEmpty ? "/" : path
    }

    // MARK: Paths

    /// Map a request path onto a file under the root, refusing anything that
    /// tries to climb out of it.
    private func localURL(for path: String) -> URL? {
        var relative = path
        if !basePath.isEmpty {
            guard relative == basePath || relative.hasPrefix(basePath + "/") else { return nil }
            relative = String(relative.dropFirst(basePath.count))
        }
        while relative.hasPrefix("/") { relative.removeFirst() }
        while relative.hasSuffix("/") { relative.removeLast() }

        let resolved = relative.isEmpty
            ? root.standardizedFileURL
            : root.appendingPathComponent(relative).standardizedFileURL
        guard resolved.path == root.standardizedFileURL.path
                || resolved.path.hasPrefix(root.standardizedFileURL.path + "/") else { return nil }
        return resolved
    }

    private func isDirectory(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &directory)
        return directory.boolValue
    }

    private func children(of directory: URL, recursive: Bool) -> [URL] {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        )) ?? []
        var found: [URL] = []
        for url in contents.sorted(by: { $0.path < $1.path }) {
            found.append(url)
            if recursive, isDirectory(url) {
                found += children(of: url, recursive: true)
            }
        }
        return found
    }

    private static func parseRange(_ spec: String, count: Int) -> Range<Int>? {
        guard spec.lowercased().hasPrefix("bytes=") else { return nil }
        let bounds = spec.dropFirst("bytes=".count).split(
            separator: "-", omittingEmptySubsequences: false
        )
        guard let start = bounds.first.flatMap({ Int($0) }), start < count else { return nil }
        let end = bounds.count > 1 ? (Int(bounds[1]) ?? count - 1) : count - 1
        return start..<min(end + 1, count)
    }

    private static let httpDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter
    }()

    // MARK: Wire

    private func readRequest(_ connection: NWConnection) async -> Request? {
        var buffer = Data()
        let terminator = Data("\r\n\r\n".utf8)
        var headerEnd: Range<Data.Index>?

        while headerEnd == nil, buffer.count < 64 * 1024 {
            guard let chunk = await receive(connection), !chunk.isEmpty else { return nil }
            buffer.append(chunk)
            headerEnd = buffer.range(of: terminator)
        }
        guard let headerEnd,
              let head = String(data: buffer[..<headerEnd.lowerBound], encoding: .utf8)
        else { return nil }

        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count >= 2 else { return nil }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            headers[name] = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
        }

        var body = Data(buffer[headerEnd.upperBound...])
        if let length = headers["content-length"].flatMap(Int.init) {
            while body.count < length {
                guard let chunk = await receive(connection), !chunk.isEmpty else { break }
                body.append(chunk)
            }
        }

        let target = String(parts[1])
        let path = URLComponents(string: target)?.path.removingPercentEncoding
            ?? target.removingPercentEncoding
            ?? target
        return Request(
            method: String(parts[0]), target: target, path: path, headers: headers, body: body
        )
    }

    private func receive(_ connection: NWConnection) async -> Data? {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
                data, _, _, _ in
                continuation.resume(returning: data)
            }
        }
    }

    private func send(_ connection: NWConnection, _ response: Response) async {
        var head = "HTTP/1.1 \(response.status) \(response.reason)\r\n"
        var headers = response.headers
        headers["Content-Length"] = String(response.body.count)
        headers["Connection"] = "close"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        head += "\r\n"

        var packet = Data(head.utf8)
        packet.append(response.body)
        await withCheckedContinuation { continuation in
            connection.send(content: packet, completion: .contentProcessed { _ in
                continuation.resume()
            })
        }
    }
}
