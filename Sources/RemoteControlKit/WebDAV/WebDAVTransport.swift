import Foundation

// MARK: - Credentials

/// How this connection proves who it is on every request.
///
/// HTTP is stateless, so unlike SFTP or SMB there is no login that happens once
/// — the credential goes out with each request, or is re-negotiated each time
/// the server asks for it.
enum WebDAVAuth: Sendable {
    case none
    case password(user: String, password: String)
    case bearer(String)

    /// The header to send without being asked.
    ///
    /// Sending Basic up front saves a 401 round trip on *every single request*,
    /// which over WebDAV is the difference between one and two requests for
    /// everything you do. It's only done under TLS: over plain http the
    /// password would be handed to anyone listening before the server has even
    /// said it wants Basic, whereas waiting to be challenged lets a server that
    /// offers Digest keep it out of the clear. Bearer tokens go out either way —
    /// there's no challenge-response form of them to fall back on.
    func preemptiveHeader(secure: Bool) -> String? {
        switch self {
        case .none:
            return nil
        case .password(let user, let password):
            guard secure else { return nil }
            let pair = Data("\(user):\(password)".utf8).base64EncodedString()
            return "Basic \(pair)"
        case .bearer(let token):
            return "Bearer \(token)"
        }
    }

    /// The credential to answer a challenge with, for the schemes URLSession
    /// negotiates itself (Basic, Digest, NTLM).
    var credential: URLCredential? {
        guard case .password(let user, let password) = self else { return nil }
        // `.forSession` and an ephemeral configuration keep it in memory: this
        // must never end up in the user's shared credential store.
        return URLCredential(user: user, password: password, persistence: .forSession)
    }
}

// MARK: - Replies

/// What came back, once the body has been dealt with.
struct WebDAVReply {
    var status: Int
    var headers: [AnyHashable: Any]
    /// The body, for the requests whose answer is small enough to hold. Empty
    /// for a download, whose bytes went to a file instead.
    var data: Data

    func header(_ name: String) -> String? {
        // HTTP header names are case-insensitive, and servers use every casing.
        for (key, value) in headers {
            if let key = key as? String, key.caseInsensitiveCompare(name) == .orderedSame {
                return value as? String
            }
        }
        return nil
    }
}

// MARK: - The per-request delegate

/// Drives one HTTP request: authentication, redirects, where the body goes,
/// progress, and pacing against the shared speed limit.
///
/// One of these is made per request and handed to the task rather than to the
/// session, so each request can have its own body handling without a
/// session-wide delegate having to work out which task it's being told about.
final class WebDAVTaskDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// Where body bytes go as they land. Nil collects them in memory instead.
    typealias BodyWriter = @Sendable (Data) throws -> Void

    private let auth: WebDAVAuth
    private let secure: Bool
    private let gate: RateGate?
    private let writer: BodyWriter?
    private let progress: ProgressHandler?
    /// The size to report progress against when the server doesn't say.
    private let totalHint: UInt64
    /// The byte range asked for, if this was a ranged request.
    private let wantedRange: Range<UInt64>?

    /// Set before the task is resumed; called exactly once.
    var onCompletion: (@Sendable (Result<WebDAVReply, Error>) -> Void)?

    /// Guards everything below.
    ///
    /// URLSession makes no promise that a task's callbacks are serialised
    /// against each other, and in practice they aren't: under load the
    /// completion arrives on one thread while the body is still being handled
    /// on another. That's a data race on the counters, and — worse — it let a
    /// paced transfer report itself finished while its own speed limit was
    /// still being waited out. Holding this across a callback makes the
    /// delegate behave the way the rest of the code assumes it does.
    private let lock = NSLock()

    // All of this is guarded by `lock`.
    private var status = 0
    private var headers: [AnyHashable: Any] = [:]
    private var collected = Data()
    /// A failed request's body is a message, not content: keep it whatever the
    /// caller asked for, so the error can quote what the server said.
    private var isFailure = false
    private var received: UInt64 = 0
    private var expected: UInt64 = 0
    /// Bytes still to be thrown away, and to be kept, when a server answers a
    /// ranged request with the whole file.
    private var skipping: UInt64 = 0
    private var keeping: UInt64?
    private var writeFailure: Error?
    private var finished = false
    /// Whether any bytes were booked against the speed limit, and so whether
    /// there's a debt to settle before this request calls itself done.
    private var pacedAnything = false

    /// Cap on a body held in memory, so a server answering a PROPFIND with
    /// something enormous can't take the app down with it.
    private static let memoryBodyLimit = 32 * 1024 * 1024
    private static let errorBodyLimit = 16 * 1024

    init(
        auth: WebDAVAuth,
        secure: Bool,
        gate: RateGate?,
        writer: BodyWriter? = nil,
        progress: ProgressHandler? = nil,
        totalHint: UInt64 = 0,
        wantedRange: Range<UInt64>? = nil
    ) {
        self.auth = auth
        self.secure = secure
        self.gate = gate
        self.writer = writer
        self.progress = progress
        self.totalHint = totalHint
        self.wantedRange = wantedRange
    }

    // MARK: Authentication

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let method = challenge.protectionSpace.authenticationMethod
        let negotiable = [
            NSURLAuthenticationMethodHTTPBasic,
            NSURLAuthenticationMethodHTTPDigest,
            NSURLAuthenticationMethodNTLM,
        ]
        guard negotiable.contains(method) else {
            // Server trust and client certificates go to the system, which
            // validates the chain the way it does everywhere else.
            completionHandler(.performDefaultHandling, nil)
            return
        }
        // Only offer the credential once. Offering it again after it was
        // refused just walks into the server's lockout policy.
        //
        // Falling back to default handling rather than cancelling matters: it
        // lets the 401 come back as a response, so the failure is reported as
        // the server's own "not authorised" — with whatever it said alongside —
        // instead of as a cancellation the retry logic would have to guess at.
        guard challenge.previousFailureCount == 0, let credential = auth.credential else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        completionHandler(.useCredential, credential)
    }

    // MARK: Redirects

    /// Follow a redirect without losing the request.
    ///
    /// URLSession's own handling turns a 301/302 into a GET, which for a
    /// PROPFIND or a MOVE means the redirect silently does nothing at all —
    /// and WebDAV servers redirect constantly, usually to add the trailing
    /// slash on a collection. So the method, headers and body are carried over
    /// by hand.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let original = task.originalRequest,
              let method = original.httpMethod, method != "GET", method != "HEAD" else {
            completionHandler(sanitised(request, from: task.originalRequest))
            return
        }
        var rebuilt = request
        rebuilt.httpMethod = method
        rebuilt.httpBody = original.httpBody
        for (field, value) in original.allHTTPHeaderFields ?? [:] {
            rebuilt.setValue(value, forHTTPHeaderField: field)
        }
        completionHandler(sanitised(rebuilt, from: original))
    }

    /// Never carry credentials to somewhere else. A redirect to another host is
    /// how a compromised or misconfigured server would collect them.
    private func sanitised(_ request: URLRequest, from original: URLRequest?) -> URLRequest {
        guard let originalHost = original?.url?.host, let newHost = request.url?.host,
              originalHost.caseInsensitiveCompare(newHost) != .orderedSame else { return request }
        var stripped = request
        stripped.setValue(nil, forHTTPHeaderField: "Authorization")
        return stripped
    }

    // MARK: Body

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        if let http = response as? HTTPURLResponse {
            status = http.statusCode
            headers = http.allHeaderFields
            isFailure = http.statusCode >= 400
        }
        expected = UInt64(max(0, response.expectedContentLength))
        // A server may ignore `Range` and send the whole file (RFC 9110 allows
        // it — the header is a request, not an instruction). Rather than fail,
        // wind forward to the part that was asked for and stop at the end of it.
        if let wantedRange, status == 200 {
            skipping = wantedRange.lowerBound
            keeping = UInt64(wantedRange.count)
        }
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard writeFailure == nil else { return }

        if isFailure {
            // Keep just enough to quote back at the user.
            let room = Self.errorBodyLimit - collected.count
            if room > 0 { collected.append(data.prefix(room)) }
            return
        }

        var chunk = data
        if skipping > 0 {
            let drop = min(skipping, UInt64(chunk.count))
            chunk = chunk.dropFirst(Int(drop))
            skipping -= drop
            if chunk.isEmpty { return }
        }
        if let remaining = keeping {
            if remaining == 0 {
                dataTask.cancel()
                return
            }
            if UInt64(chunk.count) > remaining { chunk = chunk.prefix(Int(remaining)) }
            keeping = remaining - UInt64(chunk.count)
        }

        if let writer {
            do { try writer(chunk) } catch { writeFailure = error; dataTask.cancel(); return }
        } else {
            guard collected.count + chunk.count <= Self.memoryBodyLimit else {
                writeFailure = TransferError.operationFailed(
                    "The server sent more than expected in a reply that should have been small."
                )
                dataTask.cancel()
                return
            }
            collected.append(chunk)
        }

        received += UInt64(chunk.count)
        progress?(TransferProgress(
            bytesCompleted: received, bytesTotal: max(expected, totalHint)
        ))
        pace(dataTask, bytes: chunk.count)

        // Everything asked for has arrived; hanging up now saves the rest of
        // the file coming down a socket nobody is reading.
        if keeping == 0 { dataTask.cancel() }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        lock.lock()
        defer { lock.unlock() }
        progress?(TransferProgress(
            bytesCompleted: UInt64(max(0, totalBytesSent)),
            bytesTotal: UInt64(max(0, totalBytesExpectedToSend))
        ))
        pace(task, bytes: Int(bytesSent))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // Waits for a body callback that's still pacing, so a transfer can't
        // report itself done before its bytes have been paid for.
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let completion = onCompletion
        onCompletion = nil

        // A range we deliberately stopped short of is a success, not a
        // cancellation — we hung up because we had everything we asked for.
        let stoppedOnPurpose = keeping == 0 && wantedRange != nil
        let result: Result<WebDAVReply, Error>
        if let writeFailure {
            result = .failure(writeFailure)
        } else if let error, !stoppedOnPurpose {
            result = .failure(error)
        } else {
            // Pay for the bytes that arrived after the last wait before saying
            // the transfer is done. A failed or cancelled one owes nothing —
            // there's no point holding up an error behind a speed limit.
            if pacedAnything { gate?.settleSync() }
            result = .success(WebDAVReply(status: status, headers: headers, data: collected))
        }
        lock.unlock()

        // Resumed outside the lock: the waiting task shouldn't start running
        // again while this one still holds it.
        completion?(result)
    }

    // MARK: Pacing

    /// Hold the transfer back to the connection's speed limit.
    ///
    /// Both halves of this are needed. Suspending stops URLSession reading the
    /// socket — without it the bytes keep arriving during the pause and all the
    /// wait buys is memory. Waiting *here*, on the delegate queue, is what makes
    /// the limit apply to the transfer as a whole: the queue is serial, so
    /// holding it also holds back the completion callback, and a small file
    /// that arrived in one go can't report itself finished before its bytes
    /// have been paid for. The cost is that this client's other requests wait
    /// too, which is what a shared ceiling means anyway — and each connection
    /// in the pool has a session of its own, so they don't hold each other up.
    private func pace(_ task: URLSessionTask, bytes: Int) {
        guard let gate, gate.isLimited, bytes > 0 else { return }
        pacedAnything = true
        task.suspend()
        gate.waitSync(for: bytes)
        task.resume()
    }
}

// MARK: - Turning HTTP statuses into our errors

enum WebDAVStatus {
    /// Whether a status means the request worked.
    static func isSuccess(_ status: Int) -> Bool { (200..<300).contains(status) }

    /// Map a failing status onto a `TransferError`, in the terms the retry
    /// logic and the UI understand.
    ///
    /// The split that matters is transient versus not. A 502/503/504 is a proxy
    /// or a backend having a moment and is worth another go; a 403 or a 409 is
    /// the server telling you something that won't change however many times
    /// you ask.
    static func error(
        _ status: Int, method: String, path: String, body: Data = Data()
    ) -> TransferError {
        let name = (path as NSString).lastPathComponent
        let detail = message(from: body)
        func explain(_ text: String) -> String {
            detail.isEmpty ? text : "\(text) — \(detail)"
        }

        switch status {
        case 401:
            return .authenticationFailed(explain(
                "The server rejected the credentials for this connection."
            ))
        case 403:
            return .permissionDenied(explain("\(name) — the server refused (403)."))
        case 404:
            return .operationFailed(explain("\(name) doesn't exist on the server."))
        case 405:
            // MKCOL on something that's already there, or a method the server
            // simply doesn't implement.
            return .operationFailed(explain(
                "The server wouldn't accept \(method) here (405). "
                + "Either \(name) already exists, or this isn't a WebDAV endpoint."
            ))
        case 409:
            return .operationFailed(explain(
                "\(name) can't go there — its parent folder doesn't exist on the server (409)."
            ))
        case 412:
            return .operationFailed(explain("\(name) already exists on the server (412)."))
        case 413:
            return .operationFailed(explain("\(name) is larger than the server accepts (413)."))
        case 415:
            return .operationFailed(explain("The server refused the content type (415)."))
        case 423:
            return .operationFailed(explain("\(name) is locked by someone else (423)."))
        case 429:
            return .transportFailed(explain("The server is asking us to slow down (429)."))
        case 502, 503, 504:
            return .transportFailed(explain(
                "The server isn't answering properly right now (\(status))."
            ))
        case 507:
            return .operationFailed(explain("The server has no room left for \(name) (507)."))
        default:
            return .operationFailed(explain("\(method) \(name) failed (HTTP \(status))."))
        }
    }

    /// Pull something readable out of an error body.
    ///
    /// WebDAV servers answer with XML, HTML, JSON or nothing at all. Rather
    /// than parse each, strip the markup and keep the first line of prose,
    /// which is nearly always the sentence the admin wrote.
    static func message(from body: Data) -> String {
        guard !body.isEmpty else { return "" }
        var text = String(decoding: body.prefix(4096), as: UTF8.self)
        text = text.replacingOccurrences(
            of: "<[^>]+>", with: " ", options: .regularExpression
        )
        text = text.replacingOccurrences(
            of: "\\s+", with: " ", options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }
        return text.count > 200 ? String(text.prefix(200)) + "…" : text
    }

    /// Say whether a URLSession failure was the link giving out or something
    /// that won't get better.
    static func error(fromTransport error: Error, host: String) -> Error {
        if error is TransferError { return error }
        guard let urlError = error as? URLError else { return error }

        switch urlError.code {
        case .cancelled:
            return CancellationError()
        case .userAuthenticationRequired:
            return TransferError.authenticationFailed(
                "The server rejected the credentials for this connection."
            )
        case .serverCertificateUntrusted,
             .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid:
            return TransferError.connectionFailed(
                "\(host)'s certificate isn't trusted by this Mac. "
                + "A self-signed certificate has to be added to the login keychain and "
                + "marked trusted before it can be used here."
            )
        case .secureConnectionFailed:
            return TransferError.connectionFailed(
                "The TLS handshake with \(host) failed. If the server only speaks plain "
                + "http, turn HTTPS off in this connection's settings."
            )
        case .cannotFindHost, .dnsLookupFailed:
            return TransferError.connectionFailed("Can't find \(host).")
        case .cannotConnectToHost:
            return TransferError.connectionFailed(
                "Nothing is listening at \(host) on that port."
            )
        case .timedOut, .networkConnectionLost, .notConnectedToInternet, .dataNotAllowed:
            return TransferError.transportFailed(urlError.localizedDescription)
        case .unsupportedURL, .badURL:
            return TransferError.operationFailed(
                "That server address isn't a usable URL — check the host and base path."
            )
        default:
            return TransferError.operationFailed(urlError.localizedDescription)
        }
    }
}
