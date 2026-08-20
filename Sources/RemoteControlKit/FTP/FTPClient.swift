import Foundation
import CCurlShim

// MARK: - Callback contexts (referenced from @convention(c) callbacks via a void*)

private final class DataSink {
    var data = Data()
    let gate: RateGate?
    init(gate: RateGate? = nil) { self.gate = gate }
}
private final class FileSink {
    let handle: FileHandle
    let gate: RateGate?
    /// Called with each buffer's size, so a segmented download can keep its
    /// progress moving without waiting for the whole range.
    let received: (@Sendable (Int) -> Void)?
    /// Watched by the write callback, which is the only way to interrupt a
    /// `curl_easy_perform` already in flight — same trick as `ConsumerSink`.
    let cancelled: CancellationSignal?

    init(
        _ h: FileHandle,
        gate: RateGate?,
        received: (@Sendable (Int) -> Void)? = nil,
        cancelled: CancellationSignal? = nil
    ) {
        handle = h
        self.gate = gate
        self.received = received
        self.cancelled = cancelled
    }
}
private final class FileSource {
    let handle: FileHandle
    let gate: RateGate?
    init(_ h: FileHandle, gate: RateGate?) { handle = h; self.gate = gate }
}
private final class ProgressBox {
    let handler: ProgressHandler
    let uploading: Bool
    init(_ handler: @escaping ProgressHandler, uploading: Bool) {
        self.handler = handler; self.uploading = uploading
    }
}

// Append received bytes into a DataSink (used for directory listings).
private let writeToData: rc_write_cb = { ptr, size, nmemb, userdata in
    let total = size * nmemb
    guard let ptr, let userdata, total > 0 else { return total }
    let sink = Unmanaged<DataSink>.fromOpaque(userdata).takeUnretainedValue()
    sink.gate?.waitSync(for: total)
    ptr.withMemoryRebound(to: UInt8.self, capacity: total) { sink.data.append($0, count: total) }
    return total
}

// Append received bytes into a file (used for downloads).
//
// This is also where a download is paced: libcurl calls back on the thread
// running the transfer — our own serial queue — so waiting here simply stops
// reading from the socket, which is exactly how you slow a TCP stream down.
private let writeToFile: rc_write_cb = { ptr, size, nmemb, userdata in
    let total = size * nmemb
    guard let ptr, let userdata, total > 0 else { return total }
    let sink = Unmanaged<FileSink>.fromOpaque(userdata).takeUnretainedValue()
    // A short count is how you hang up on libcurl: the transfer ends rather
    // than fetching the rest of a file nobody is waiting for.
    if sink.cancelled?.isCancelled == true { return 0 }
    sink.gate?.waitSync(for: total)
    ptr.withMemoryRebound(to: UInt8.self, capacity: total) {
        sink.handle.write(Data(bytes: $0, count: total))
    }
    sink.received?(total)
    return total
}

/// Hand received bytes to a consumer that may refuse them (used for streaming).
///
/// The consumer can throw — a media player that closed its connection is the
/// usual reason — and a C callback has nowhere to throw to, so the error is
/// parked on the sink and a short count returned. Any count other than the full
/// one tells libcurl to abandon the transfer, which is exactly what's wanted:
/// the connection goes away instead of the rest of a film being fetched for
/// somebody who has stopped listening.
private final class ConsumerSink: @unchecked Sendable {
    let consume: @Sendable (Data) throws -> Void
    let gate: RateGate?

    private let lock = NSLock()
    private var thrown: Error?
    private var count = 0
    private var stopped = false

    init(consume: @escaping @Sendable (Data) throws -> Void, gate: RateGate?) {
        self.consume = consume
        self.gate = gate
    }

    var failure: Error? { lock.withLock { thrown } }
    var total: Int { lock.withLock { count } }
    var isStopped: Bool { lock.withLock { stopped } }

    func note(_ error: Error) { lock.withLock { if thrown == nil { thrown = error } } }
    func advance(_ bytes: Int) { lock.withLock { count += bytes } }
    /// Abandon the transfer from outside — the task that wanted it was cancelled.
    func stop() { lock.withLock { stopped = true } }
}

private let writeToConsumer: rc_write_cb = { ptr, size, nmemb, userdata in
    let total = size * nmemb
    guard let ptr, let userdata, total > 0 else { return total }
    let sink = Unmanaged<ConsumerSink>.fromOpaque(userdata).takeUnretainedValue()
    guard !sink.isStopped else { return 0 }
    sink.gate?.waitSync(for: total)
    let chunk = ptr.withMemoryRebound(to: UInt8.self, capacity: total) {
        Data(bytes: $0, count: total)
    }
    do {
        try sink.consume(chunk)
    } catch {
        sink.note(error)
        return 0
    }
    sink.advance(total)
    return total
}

// Feed file bytes to libcurl (used for uploads), paced the same way.
private let readFromFile: rc_read_cb = { buffer, size, nitems, userdata in
    let capacity = size * nitems
    guard let buffer, let userdata, capacity > 0 else { return 0 }
    let source = Unmanaged<FileSource>.fromOpaque(userdata).takeUnretainedValue()
    let chunk = source.handle.readData(ofLength: capacity)
    if chunk.isEmpty { return 0 }
    source.gate?.waitSync(for: chunk.count)
    chunk.copyBytes(to: UnsafeMutableRawPointer(buffer).assumingMemoryBound(to: UInt8.self), count: chunk.count)
    return chunk.count
}

// Report transfer progress.
private let xferInfo: rc_xfer_cb = { clientp, dltotal, dlnow, ultotal, ulnow in
    guard let clientp else { return 0 }
    let box = Unmanaged<ProgressBox>.fromOpaque(clientp).takeUnretainedValue()
    let total = box.uploading ? ultotal : dltotal
    let now = box.uploading ? ulnow : dlnow
    box.handler(TransferProgress(
        bytesCompleted: UInt64(max(0, now)), bytesTotal: UInt64(max(0, total))
    ))
    return 0
}

/// FTP / FTPS client backed by libcurl. Each operation uses its own easy handle;
/// all work runs on a private serial queue and is bridged to async.
public final class FTPClient: TransferClient, @unchecked Sendable {
    private let connection: Connection
    private let password: String?
    /// `.utility`, so transfers give way to whatever the user is doing.
    private let queue = DispatchQueue(label: "com.remotecontrol.ftp", qos: .utility)
    /// Shared throughput ceiling for this server; the data callbacks wait on it.
    private var rateGate: RateGate?

    public init(connection: Connection, password: String?) {
        self.connection = connection
        self.password = password
    }

    private func run<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do { continuation.resume(returning: try work()) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    // MARK: - TransferClient

    public func connect() async throws { try await run { try self.probeSync() } }
    public func disconnect() async {}
    public func setRateGate(_ gate: RateGate?) async { try? await run { self.rateGate = gate } }
    public func home() async throws -> String {
        let start = connection.effectiveStartPath
        return start == "." ? "/" : start
    }
    public func list(_ path: String) async throws -> [FileEntry] { try await run { try self.listSync(path) } }
    public func makeDirectory(_ path: String) async throws { try await run { try self.quoteSync(["MKD \(path)"]) } }
    public func rename(_ from: String, to newPath: String) async throws {
        try await run { try self.quoteSync(["RNFR \(from)", "RNTO \(newPath)"]) }
    }
    public func remove(_ entry: FileEntry) async throws {
        let cmd = entry.isDirectory ? "RMD \(entry.path)" : "DELE \(entry.path)"
        try await run { try self.quoteSync([cmd]) }
    }
    /// Cancellable mid-transfer: a preview the user has already arrowed past
    /// stops costing bandwidth instead of running to completion unwatched.
    public func download(remote: String, to local: URL, progress: ProgressHandler?) async throws {
        let signal = CancellationSignal()
        try await withTaskCancellationHandler {
            try await run {
                try self.downloadSync(
                    remote: remote, to: local, progress: progress, cancelled: signal
                )
            }
        } onCancel: {
            signal.cancel()
        }
    }
    public func upload(local: URL, to remote: String, progress: ProgressHandler?) async throws {
        try await run { try self.uploadSync(local: local, to: remote, progress: progress) }
    }

    // MARK: - libcurl helpers

    private var baseURL: String { "ftp://\(connection.host):\(connection.port)" }

    private func userpwd() -> String {
        if connection.authKind == .anonymous { return "anonymous:anonymous@remotecontrol" }
        return "\(connection.username):\(password ?? "")"
    }

    private func encode(_ path: String) -> String {
        path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
    }

    private func dirURL(_ path: String) -> String {
        let p = encode(path.hasPrefix("/") ? path : "/" + path)
        return baseURL + (p.hasSuffix("/") ? p : p + "/")
    }

    private func fileURL(_ path: String) -> String {
        baseURL + encode(path.hasPrefix("/") ? path : "/" + path)
    }

    private func makeHandle() throws -> UnsafeMutableRawPointer {
        guard let h = curl_easy_init() else { throw TransferError.connectionFailed("Could not init libcurl") }
        rc_setopt_str(h, CURLOPT_USERPWD, userpwd())
        rc_setopt_long(h, CURLOPT_CONNECTTIMEOUT, 20)
        rc_setopt_long(h, CURLOPT_SERVER_RESPONSE_TIMEOUT, 30)
        return h
    }

    private func perform(_ h: UnsafeMutableRawPointer) throws {
        let rc = curl_easy_perform(h)
        guard rc == CURLE_OK else { throw Self.failure(rc) }
    }

    /// Turn a libcurl result into an error that says whether it's worth
    /// another go.
    ///
    /// These are the codes that mean the link gave out rather than the server
    /// saying no — the connection died mid-transfer, the handshake never
    /// finished, nothing came back. "Failed sending data to the peer" is
    /// `CURLE_SEND_ERROR`, and it's exactly the sort of thing that works on the
    /// second attempt. A 550 refusing the file is not in this list, and mustn't
    /// be: retrying that would only make the failure take three times as long.
    private static func failure(_ rc: CURLcode) -> TransferError {
        let message = "FTP error: \(String(cString: curl_easy_strerror(rc)))"
        let transportCodes: Set<CURLcode> = [
            CURLE_COULDNT_RESOLVE_PROXY,
            CURLE_COULDNT_RESOLVE_HOST,
            CURLE_COULDNT_CONNECT,
            CURLE_FTP_ACCEPT_TIMEOUT,
            CURLE_PARTIAL_FILE,
            CURLE_OPERATION_TIMEDOUT,
            CURLE_GOT_NOTHING,
            CURLE_SEND_ERROR,
            CURLE_RECV_ERROR,
            CURLE_AGAIN,
        ]
        return transportCodes.contains(rc)
            ? .transportFailed(message)
            : .operationFailed(message)
    }

    /// Like `perform`, but for a transfer we deliberately cut short.
    ///
    /// Asking for the middle of a file means telling the server where to start
    /// and then hanging up once we have what we asked for. libcurl reports that
    /// as a partial transfer, which it is — and which is fine, as long as every
    /// byte of the range arrived.
    private func performRanged(_ h: UnsafeMutableRawPointer, expecting wanted: Int, got: () -> Int) throws {
        let rc = curl_easy_perform(h)
        if rc == CURLE_OK { return }
        if rc == CURLE_PARTIAL_FILE, got() >= wanted { return }
        throw Self.failure(rc)
    }

    // MARK: - Operations (queue)

    /// Verify credentials/connectivity by listing the start directory.
    private func probeSync() throws { _ = try listSync(connection.effectiveStartPath) }

    private func listSync(_ path: String) throws -> [FileEntry] {
        let dir = path.isEmpty || path == "." ? "/" : path
        let h = try makeHandle()
        defer { curl_easy_cleanup(h) }
        rc_setopt_str(h, CURLOPT_URL, dirURL(dir))
        let sink = DataSink()
        rc_setopt_writefn(h, writeToData)
        rc_setopt_ptr(h, CURLOPT_WRITEDATA, Unmanaged.passUnretained(sink).toOpaque())
        try perform(h)
        let text = String(decoding: sink.data, as: UTF8.self)
        return Self.parseUnixListing(text, directory: dir)
    }

    private func downloadSync(
        remote: String, to local: URL, progress: ProgressHandler?, cancelled: CancellationSignal
    ) throws {
        try cancelled.check()
        FileManager.default.createFile(atPath: local.path, contents: nil)
        guard let output = FileHandle(forWritingAtPath: local.path) else {
            throw TransferError.operationFailed("Could not create local file \(local.path)")
        }
        defer { try? output.close() }

        let h = try makeHandle()
        defer { curl_easy_cleanup(h) }
        rc_setopt_str(h, CURLOPT_URL, fileURL(remote))
        let sink = FileSink(output, gate: rateGate, cancelled: cancelled)
        rc_setopt_writefn(h, writeToFile)
        rc_setopt_ptr(h, CURLOPT_WRITEDATA, Unmanaged.passUnretained(sink).toOpaque())

        var box: ProgressBox?
        if let progress {
            box = ProgressBox(progress, uploading: false)
            rc_setopt_long(h, CURLOPT_NOPROGRESS, 0)
            rc_setopt_xferfn(h, xferInfo)
            rc_setopt_ptr(h, CURLOPT_XFERINFODATA, Unmanaged.passUnretained(box!).toOpaque())
        }
        do {
            try perform(h)
        } catch {
            // Hanging up looks like a write error from libcurl's side. Say what
            // it really was, so the caller doesn't report it as a failure.
            try cancelled.check()
            throw error
        }
        _ = box
        progress?(.done(LocalFileSystem.size(of: local.path)))
    }

    private func uploadSync(local: URL, to remote: String, progress: ProgressHandler?) throws {
        guard let input = FileHandle(forReadingAtPath: local.path) else {
            throw TransferError.operationFailed("Could not read local file \(local.path)")
        }
        defer { try? input.close() }
        let size = (try? FileManager.default.attributesOfItem(atPath: local.path)[.size] as? UInt64 ?? 0) ?? 0

        let h = try makeHandle()
        defer { curl_easy_cleanup(h) }
        rc_setopt_str(h, CURLOPT_URL, fileURL(remote))
        rc_setopt_long(h, CURLOPT_UPLOAD, 1)
        rc_setopt_long(h, CURLOPT_FTP_CREATE_MISSING_DIRS, 1)
        rc_setopt_off(h, CURLOPT_INFILESIZE_LARGE, curl_off_t(size))
        let source = FileSource(input, gate: rateGate)
        rc_setopt_readfn(h, readFromFile)
        rc_setopt_ptr(h, CURLOPT_READDATA, Unmanaged.passUnretained(source).toOpaque())

        var box: ProgressBox?
        if let progress {
            box = ProgressBox(progress, uploading: true)
            rc_setopt_long(h, CURLOPT_NOPROGRESS, 0)
            rc_setopt_xferfn(h, xferInfo)
            rc_setopt_ptr(h, CURLOPT_XFERINFODATA, Unmanaged.passUnretained(box!).toOpaque())
        }
        try perform(h)
        _ = box
        progress?(.done(size))
    }

    /// Run raw FTP commands (MKD/DELE/RMD/RNFR/RNTO) via CURLOPT_QUOTE.
    private func quoteSync(_ commands: [String]) throws {
        let h = try makeHandle()
        defer { curl_easy_cleanup(h) }
        rc_setopt_str(h, CURLOPT_URL, baseURL + "/")
        rc_setopt_long(h, CURLOPT_NOBODY, 1)

        var slist: UnsafeMutablePointer<curl_slist>?
        for command in commands { slist = curl_slist_append(slist, command) }
        defer { curl_slist_free_all(slist) }
        rc_setopt_ptr(h, CURLOPT_QUOTE, slist)
        try perform(h)
    }

    // MARK: - LIST parsing

    /// Parse a Unix `ls -l` style FTP LIST response into entries.
    static func parseUnixListing(_ text: String, directory: String) -> [FileEntry] {
        var entries: [FileEntry] = []
        for rawLine in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let line = String(rawLine)
            guard let first = line.first else { continue }
            let isDir = first == "d"
            let isLink = first == "l"

            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard fields.count >= 9, "dl-bcps".contains(first) else { continue }

            let size = UInt64(fields[4]) ?? 0
            var name = fields[8...].joined(separator: " ")
            if isLink, let arrow = name.range(of: " -> ") { name = String(name[..<arrow.lowerBound]) }
            if name == "." || name == ".." || name.isEmpty { continue }

            entries.append(FileEntry(
                path: RemotePath.join(directory, name),
                name: name,
                isDirectory: isDir,
                isSymlink: isLink,
                size: size,
                modified: nil,
                permissions: FileEntry.modeBits(fromListingField: fields[0]),
                owner: fields[2],
                group: fields[3]
            ))
        }
        return entries
    }

    // MARK: - Range reads

    /// FTP supports resuming at an offset (REST), which libcurl exposes as
    /// CURLOPT_RANGE — enough to stream media instead of downloading it whole.
    /// Kept in this file because it needs the private callback contexts above.
    fileprivate func sizeSync(_ path: String) throws -> UInt64 {
        let h = try makeHandle()
        defer { curl_easy_cleanup(h) }
        rc_setopt_str(h, CURLOPT_URL, fileURL(path))
        // Headers only: ask for the size without transferring the body.
        rc_setopt_long(h, CURLOPT_NOBODY, 1)
        try perform(h)

        var length: curl_off_t = 0
        guard rc_getinfo_off(h, CURLINFO_CONTENT_LENGTH_DOWNLOAD_T, &length) == CURLE_OK,
              length >= 0 else {
            throw TransferError.operationFailed("Could not determine the size of \(path)")
        }
        return UInt64(length)
    }

    fileprivate func readRangeSync(_ path: String, offset: UInt64, length: Int) throws -> Data {
        guard length > 0 else { return Data() }
        let h = try makeHandle()
        defer { curl_easy_cleanup(h) }
        rc_setopt_str(h, CURLOPT_URL, fileURL(path))
        // Inclusive byte range, exactly as HTTP/FTP expect it.
        rc_setopt_str(h, CURLOPT_RANGE, "\(offset)-\(offset + UInt64(length) - 1)")

        let sink = DataSink(gate: rateGate)
        rc_setopt_writefn(h, writeToData)
        rc_setopt_ptr(h, CURLOPT_WRITEDATA, Unmanaged.passUnretained(sink).toOpaque())
        try perform(h)
        return sink.data
    }
}

extension FTPClient: RandomAccessReadable {
    public func fileSize(_ path: String) async throws -> UInt64 {
        try await run { try self.sizeSync(path) }
    }

    public func readRange(_ path: String, offset: UInt64, length: Int) async throws -> Data {
        try await run { try self.readRangeSync(path, offset: offset, length: length) }
    }
}

/// Pulling one slice of a file down in a single go.
///
/// This is what lets a large FTP download be split at all. FTP has no way to
/// read a bit here and a bit there on one connection — every ranged read is a
/// fresh login, a `REST`, and a new data connection — so the cost only makes
/// sense when a whole slice comes down on that one connection. Four slices,
/// four logins, four streams running at once: on a server that throttles each
/// connection separately, which is how most of them are configured, that's four
/// times the throughput.
extension FTPClient: RangedFileDownloadable {
    public func downloadRange(
        _ path: String,
        range: Range<UInt64>,
        to local: URL,
        received: @escaping @Sendable (Int) -> Void
    ) async throws {
        try await run { try self.downloadRangeSync(path, range: range, to: local, received: received) }
    }

    private func downloadRangeSync(
        _ path: String,
        range: Range<UInt64>,
        to local: URL,
        received: @escaping @Sendable (Int) -> Void
    ) throws {
        guard !range.isEmpty else { return }
        guard let output = FileHandle(forWritingAtPath: local.path) else {
            throw TransferError.operationFailed("Could not write to \(local.path)")
        }
        defer { try? output.close() }
        try output.seek(toOffset: range.lowerBound)

        let counter = ByteTally()
        let h = try makeHandle()
        defer { curl_easy_cleanup(h) }
        rc_setopt_str(h, CURLOPT_URL, fileURL(path))
        // Inclusive, as FTP's REST-plus-stop expects.
        rc_setopt_str(h, CURLOPT_RANGE, "\(range.lowerBound)-\(range.upperBound - 1)")

        let sink = FileSink(output, gate: rateGate) { count in
            counter.add(count)
            received(count)
        }
        rc_setopt_writefn(h, writeToFile)
        rc_setopt_ptr(h, CURLOPT_WRITEDATA, Unmanaged.passUnretained(sink).toOpaque())

        try performRanged(h, expecting: range.count) { counter.total }
        guard counter.total >= range.count else {
            throw TransferError.operationFailed(
                "\((path as NSString).lastPathComponent): the server sent "
                + "\(counter.total) bytes of the \(range.count) asked for."
            )
        }
    }
}

// MARK: - Streaming a range

/// One login for the whole range, with the bytes forwarded as they arrive.
///
/// The alternative — what a player used to get — was a `readRange` per 256 KB,
/// and on FTP every one of those is a fresh TCP connection, `USER`/`PASS`,
/// `PASV`, `REST` and `RETR` before a single byte moves. Six round trips per
/// chunk is nothing on a LAN and ruinous over the internet, where it reduces
/// playback to a stutter. This pays for the login once.
extension FTPClient: RangeStreamable {
    public func streamRange(
        _ path: String,
        range: Range<UInt64>,
        into consume: @escaping @Sendable (Data) throws -> Void
    ) async throws {
        guard !range.isEmpty else { return }
        // Read the shared gate on the queue that owns it, before leaving it.
        let gate = try await run { self.rateGate }
        let sink = ConsumerSink(consume: consume, gate: gate)

        try await withTaskCancellationHandler {
            try await runOffQueue { try self.streamRangeSync(path, range: range, sink: sink) }
        } onCancel: {
            // The write callback checks this and hangs up; there's no other way
            // to interrupt a `curl_easy_perform` already in flight.
            sink.stop()
        }
    }

    /// Run a transfer on a queue of its own rather than the client's.
    ///
    /// Every FTP operation opens its own connection anyway, so nothing is
    /// shared but the queue — and a stream holds it for the length of a film.
    /// Left on the client's serial queue, browsing the server would sit behind
    /// playback, which is not a trade anybody would choose.
    private func runOffQueue<T>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue(label: "com.remotecontrol.ftp.stream", qos: .utility).async {
                do { continuation.resume(returning: try work()) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func streamRangeSync(
        _ path: String, range: Range<UInt64>, sink: ConsumerSink
    ) throws {
        let h = try makeHandle()
        defer { curl_easy_cleanup(h) }
        rc_setopt_str(h, CURLOPT_URL, fileURL(path))
        rc_setopt_str(h, CURLOPT_RANGE, "\(range.lowerBound)-\(range.upperBound - 1)")
        rc_setopt_writefn(h, writeToConsumer)
        rc_setopt_ptr(h, CURLOPT_WRITEDATA, Unmanaged.passUnretained(sink).toOpaque())

        do {
            try performRanged(h, expecting: range.count) { sink.total }
        } catch {
            // We stopped it on purpose, so report why rather than reporting
            // libcurl's complaint about the write that refused the bytes.
            if let failure = sink.failure { throw failure }
            if sink.isStopped { throw CancellationError() }
            throw error
        }
        if let failure = sink.failure { throw failure }
    }
}

/// Counts bytes across libcurl's callbacks, which run on this client's queue
/// but not in a scope we can capture a `var` from.
private final class ByteTally: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var total: Int { lock.withLock { count } }
    func add(_ bytes: Int) { lock.withLock { count += bytes } }
}
