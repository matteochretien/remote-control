import Foundation
import Network
import Security

/// A loopback HTTP server that streams remote files on demand.
///
/// Handing a media player a URL instead of a downloaded file means playback
/// starts immediately and seeking only fetches the bytes it lands on — a 4 GB
/// film doesn't have to come down the wire before it can be watched.
///
/// Security posture: the listener is bound to 127.0.0.1 so nothing off-machine
/// can reach it, every published file gets a fresh 128-bit random token in its
/// path, and only currently-published tokens are served. The server shuts down
/// once the last file is withdrawn.
public actor MediaStreamServer {
    public static let shared = MediaStreamServer()

    private struct Published {
        let path: String
        let name: String
        let size: UInt64
        let client: RandomAccessReadable
        let contentType: String
    }

    private var listener: NWListener?
    private var port: UInt16?
    private var items: [String: Published] = [:]
    private let queue = DispatchQueue(label: "com.remotecontrol.stream")

    private init() {}

    // MARK: - Publishing

    /// Publish `entry` and return the loopback URL to hand to the player.
    public func publish(
        path: String,
        name: String,
        size: UInt64,
        client: RandomAccessReadable,
        contentType: String
    ) async throws -> URL {
        let token = Self.randomToken()
        items[token] = Published(
            path: path, name: name, size: size, client: client, contentType: contentType
        )
        let port = try await startIfNeeded()

        // The trailing name is cosmetic but helps players pick a demuxer.
        let encodedName = name.addingPercentEncoding(
            withAllowedCharacters: .urlPathAllowed
        ) ?? "media"
        guard let url = URL(string: "http://127.0.0.1:\(port)/\(token)/\(encodedName)") else {
            throw TransferError.operationFailed("Could not build a streaming URL")
        }
        return url
    }

    public func withdraw(token: String) {
        items[token] = nil
        if items.isEmpty { stop() }
    }

    /// Withdraw everything and shut the listener down.
    public func withdrawAll() {
        items.removeAll()
        stop()
    }

    private func stop() {
        listener?.cancel()
        listener = nil
        port = nil
    }

    // MARK: - Listener

    private func startIfNeeded() async throws -> UInt16 {
        if let port { return port }

        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        parameters.allowLocalEndpointReuse = true

        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw TransferError.operationFailed(
                "Could not start the local streaming server: \(error.localizedDescription)"
            )
        }

        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: DispatchQueue.global(qos: .userInitiated))
            Task { await self?.handle(connection) }
        }

        let assignedPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            // Only ever touched from the listener's own queue, which is serial.
            nonisolated(unsafe) var resumed = false
            listener.stateUpdateHandler = { state in
                guard !resumed else { return }
                switch state {
                case .ready:
                    resumed = true
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    resumed = true
                    continuation.resume(throwing: TransferError.operationFailed(
                        "Streaming server failed: \(error.localizedDescription)"
                    ))
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }

        self.listener = listener
        self.port = assignedPort
        return assignedPort
    }

    // MARK: - Request handling

    private func handle(_ connection: NWConnection) async {
        guard let request = await Self.readRequestHead(connection) else {
            connection.cancel()
            return
        }

        guard let item = items[request.token] else {
            await Self.send(connection, Self.simpleResponse(status: "404 Not Found"))
            connection.cancel()
            return
        }

        // Resolve the requested range against the file size.
        let total = item.size
        var start: UInt64 = 0
        var end: UInt64 = total == 0 ? 0 : total - 1
        var partial = false
        if let range = request.range {
            partial = true
            start = min(range.start, total)
            if let requestedEnd = range.end { end = min(requestedEnd, total - 1) }
        }
        if total == 0 || start > end {
            await Self.send(connection, Self.simpleResponse(status: "416 Range Not Satisfiable"))
            connection.cancel()
            return
        }

        let length = end - start + 1
        var header = ""
        header += partial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        header += "Content-Type: \(item.contentType)\r\n"
        header += "Content-Length: \(length)\r\n"
        header += "Accept-Ranges: bytes\r\n"
        if partial {
            header += "Content-Range: bytes \(start)-\(end)/\(total)\r\n"
        }
        header += "Connection: close\r\n\r\n"

        guard await Self.send(connection, Data(header.utf8)) else {
            connection.cancel()
            return
        }

        // HEAD requests (players often probe with one) want headers only.
        if request.method == "HEAD" {
            connection.cancel()
            return
        }

        // A client that can stream the whole range on one connection should:
        // the chunk loop below costs a round trip per 256 KB, which is nothing
        // on a protocol with an open handle (SFTP, SMB) and ruinous on one
        // where every read is a fresh request (WebDAV, FTP).
        if let streamer = item.client as? RangeStreamable {
            do {
                try await streamer.streamRange(item.path, range: start..<(start + length)) { chunk in
                    // Blocking here is the back-pressure: it stops the fetch
                    // outrunning the player instead of buffering the film in
                    // memory, and it's how a player that hung up (a seek, a
                    // closed window) puts a stop to the bytes still coming.
                    guard Self.sendBlocking(connection, chunk) else { throw StreamStopped.listenerGone }
                }
            } catch {
                // A seek closes this connection and opens another; there's
                // nothing to report and nobody left to report it to.
            }
            connection.cancel()
            return
        }

        var offset = start
        var remaining = length
        let chunkSize = 256 * 1024
        while remaining > 0 {
            let want = Int(min(UInt64(chunkSize), remaining))
            let data: Data
            do {
                data = try await item.client.readRange(item.path, offset: offset, length: want)
            } catch {
                break  // client hung up or the read failed; nothing useful to say now
            }
            if data.isEmpty { break }
            guard await Self.send(connection, data) else { break }
            offset += UInt64(data.count)
            remaining -= UInt64(data.count)
        }
        connection.cancel()
    }

    // MARK: - Minimal HTTP parsing

    private struct Request {
        var method: String
        var token: String
        var range: (start: UInt64, end: UInt64?)?
    }

    /// Read until the end of the request headers and parse the bits we need.
    private static func readRequestHead(_ connection: NWConnection) async -> Request? {
        var buffer = Data()
        let terminator = Data("\r\n\r\n".utf8)

        while buffer.count < 16 * 1024 {
            let chunk: Data? = await withCheckedContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                    continuation.resume(returning: data)
                }
            }
            guard let chunk, !chunk.isEmpty else { return nil }
            buffer.append(chunk)
            if buffer.range(of: terminator) != nil { break }
        }

        guard let text = String(data: buffer, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }

        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0])
        // Path is /<token>/<name>
        let pathComponents = parts[1].split(separator: "/")
        guard let token = pathComponents.first.map(String.init) else { return nil }

        var range: (start: UInt64, end: UInt64?)?
        for line in lines.dropFirst() where line.lowercased().hasPrefix("range:") {
            let value = line.dropFirst("range:".count).trimmingCharacters(in: .whitespaces)
            guard value.lowercased().hasPrefix("bytes=") else { continue }
            let spec = value.dropFirst("bytes=".count)
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
            guard let first = bounds.first, let start = UInt64(first) else { continue }
            let end = bounds.count > 1 ? UInt64(bounds[1]) : nil
            range = (start, end)
        }

        return Request(method: method, token: token, range: range)
    }

    /// The player went away mid-stream.
    private enum StreamStopped: Error { case listenerGone }

    /// Send and wait, for the streaming path.
    ///
    /// Its caller is a chunk callback on the transfer's own thread, not an
    /// async context, and waiting for the send to land is the whole point:
    /// that's what keeps the fetch in step with the player.
    private static func sendBlocking(_ connection: NWConnection, _ data: Data) -> Bool {
        let finished = DispatchSemaphore(value: 0)
        // Written on the connection's queue, read after the wait — the
        // semaphore is the ordering.
        nonisolated(unsafe) var succeeded = false
        connection.send(content: data, completion: .contentProcessed { error in
            succeeded = error == nil
            finished.signal()
        })
        finished.wait()
        return succeeded
    }

    @discardableResult
    private static func send(_ connection: NWConnection, _ data: Data) async -> Bool {
        await withCheckedContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { error in
                continuation.resume(returning: error == nil)
            })
        }
    }

    private static func simpleResponse(status: String) -> Data {
        Data("HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }

    private static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
