import Foundation
import CCurlShim

// MARK: - Callback contexts (referenced from @convention(c) callbacks via a void*)

private final class DataSink { var data = Data() }
private final class FileSink { let handle: FileHandle; init(_ h: FileHandle) { handle = h } }
private final class FileSource { let handle: FileHandle; init(_ h: FileHandle) { handle = h } }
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
    ptr.withMemoryRebound(to: UInt8.self, capacity: total) { sink.data.append($0, count: total) }
    return total
}

// Append received bytes into a file (used for downloads).
private let writeToFile: rc_write_cb = { ptr, size, nmemb, userdata in
    let total = size * nmemb
    guard let ptr, let userdata, total > 0 else { return total }
    let sink = Unmanaged<FileSink>.fromOpaque(userdata).takeUnretainedValue()
    ptr.withMemoryRebound(to: UInt8.self, capacity: total) {
        sink.handle.write(Data(bytes: $0, count: total))
    }
    return total
}

// Feed file bytes to libcurl (used for uploads).
private let readFromFile: rc_read_cb = { buffer, size, nitems, userdata in
    let capacity = size * nitems
    guard let buffer, let userdata, capacity > 0 else { return 0 }
    let source = Unmanaged<FileSource>.fromOpaque(userdata).takeUnretainedValue()
    let chunk = source.handle.readData(ofLength: capacity)
    if chunk.isEmpty { return 0 }
    chunk.copyBytes(to: UnsafeMutableRawPointer(buffer).assumingMemoryBound(to: UInt8.self), count: chunk.count)
    return chunk.count
}

// Report transfer progress.
private let xferInfo: rc_xfer_cb = { clientp, dltotal, dlnow, ultotal, ulnow in
    guard let clientp else { return 0 }
    let box = Unmanaged<ProgressBox>.fromOpaque(clientp).takeUnretainedValue()
    let total = box.uploading ? ultotal : dltotal
    let now = box.uploading ? ulnow : dlnow
    if total > 0 { box.handler(min(1.0, Double(now) / Double(total))) }
    return 0
}

/// FTP / FTPS client backed by libcurl. Each operation uses its own easy handle;
/// all work runs on a private serial queue and is bridged to async.
public final class FTPClient: TransferClient, @unchecked Sendable {
    private let connection: Connection
    private let password: String?
    private let queue = DispatchQueue(label: "com.remotecontrol.ftp")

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
    public func download(remote: String, to local: URL, progress: ProgressHandler?) async throws {
        try await run { try self.downloadSync(remote: remote, to: local, progress: progress) }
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
        guard rc == CURLE_OK else {
            let msg = String(cString: curl_easy_strerror(rc))
            throw TransferError.operationFailed("FTP error: \(msg)")
        }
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

    private func downloadSync(remote: String, to local: URL, progress: ProgressHandler?) throws {
        FileManager.default.createFile(atPath: local.path, contents: nil)
        guard let output = FileHandle(forWritingAtPath: local.path) else {
            throw TransferError.operationFailed("Could not create local file \(local.path)")
        }
        defer { try? output.close() }

        let h = try makeHandle()
        defer { curl_easy_cleanup(h) }
        rc_setopt_str(h, CURLOPT_URL, fileURL(remote))
        let sink = FileSink(output)
        rc_setopt_writefn(h, writeToFile)
        rc_setopt_ptr(h, CURLOPT_WRITEDATA, Unmanaged.passUnretained(sink).toOpaque())

        var box: ProgressBox?
        if let progress {
            box = ProgressBox(progress, uploading: false)
            rc_setopt_long(h, CURLOPT_NOPROGRESS, 0)
            rc_setopt_xferfn(h, xferInfo)
            rc_setopt_ptr(h, CURLOPT_XFERINFODATA, Unmanaged.passUnretained(box!).toOpaque())
        }
        try perform(h)
        _ = box
        progress?(1.0)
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
        let source = FileSource(input)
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
        progress?(1.0)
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

        let sink = DataSink()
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
