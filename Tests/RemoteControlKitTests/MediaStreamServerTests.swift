import Testing
import Foundation
@testable import RemoteControlKit

/// A stand-in for a remote file: serves a deterministic byte pattern from
/// memory, so the streaming server can be exercised without a real server.
private final class FakeRemoteFile: RandomAccessReadable, @unchecked Sendable {
    let bytes: [UInt8]
    /// Ranges the server actually asked for, to prove it isn't reading the
    /// whole file when only part was requested.
    private(set) var requestedRanges: [(offset: UInt64, length: Int)] = []
    private let lock = NSLock()

    init(size: Int) {
        bytes = (0..<size).map { UInt8($0 % 251) }
    }

    func fileSize(_ path: String) async throws -> UInt64 { UInt64(bytes.count) }

    func readRange(_ path: String, offset: UInt64, length: Int) async throws -> Data {
        lock.lock()
        requestedRanges.append((offset, length))
        lock.unlock()
        let start = Int(offset)
        guard start < bytes.count else { return Data() }
        let end = min(start + length, bytes.count)
        return Data(bytes[start..<end])
    }

    var totalBytesRead: Int {
        lock.lock()
        defer { lock.unlock() }
        return requestedRanges.reduce(0) { $0 + $1.length }
    }

    // Unused TransferClient requirements.
    func connect() async throws {}
    func home() async throws -> String { "/" }
    func list(_ path: String) async throws -> [FileEntry] { [] }
    func download(remote: String, to local: URL, progress: ProgressHandler?) async throws {}
    func upload(local: URL, to remote: String, progress: ProgressHandler?) async throws {}
    func makeDirectory(_ path: String) async throws {}
    func remove(_ entry: FileEntry) async throws {}
    func rename(_ from: String, to newPath: String) async throws {}
    func disconnect() async {}
}

private func fetch(_ url: URL, range: String? = nil, method: String = "GET") async throws
    -> (status: Int, headers: [AnyHashable: Any], body: Data) {
    var request = URLRequest(url: url)
    request.httpMethod = method
    if let range { request.setValue(range, forHTTPHeaderField: "Range") }
    let (body, response) = try await URLSession.shared.data(for: request)
    let http = response as! HTTPURLResponse
    return (http.statusCode, http.allHeaderFields, body)
}

/// These share the `MediaStreamServer.shared` listener, so they must not run
/// concurrently — one test's `withdrawAll` would tear down another's file.
@Suite(.serialized)
struct MediaStreamServerTests {

@Test func streamsWholeFileWhenNoRangeRequested() async throws {
    let file = FakeRemoteFile(size: 100_000)
    let url = try await MediaStreamServer.shared.publish(
        path: "/movie.mp4", name: "movie.mp4", size: 100_000,
        client: file, contentType: "video/mp4"
    )
    defer { Task { await MediaStreamServer.shared.withdrawAll() } }

    let result = try await fetch(url)
    #expect(result.status == 200)
    #expect(result.body.count == 100_000)
    #expect(Data(file.bytes) == result.body)
    #expect(result.headers["Accept-Ranges"] as? String == "bytes")
    #expect(result.headers["Content-Type"] as? String == "video/mp4")
}

@Test func servesRequestedByteRangeOnly() async throws {
    let file = FakeRemoteFile(size: 100_000)
    let url = try await MediaStreamServer.shared.publish(
        path: "/movie.mp4", name: "movie.mp4", size: 100_000,
        client: file, contentType: "video/mp4"
    )
    defer { Task { await MediaStreamServer.shared.withdrawAll() } }

    // A player seeking into the middle of the file.
    let result = try await fetch(url, range: "bytes=50000-50999")
    #expect(result.status == 206)
    #expect(result.body.count == 1000)
    #expect(result.body == Data(file.bytes[50_000..<51_000]))
    #expect(result.headers["Content-Range"] as? String == "bytes 50000-50999/100000")

    // The whole point: seeking must not pull down the entire file.
    #expect(file.totalBytesRead < 100_000)
}

@Test func openEndedRangeRunsToEndOfFile() async throws {
    let file = FakeRemoteFile(size: 5_000)
    let url = try await MediaStreamServer.shared.publish(
        path: "/song.mp3", name: "song.mp3", size: 5_000,
        client: file, contentType: "audio/mpeg"
    )
    defer { Task { await MediaStreamServer.shared.withdrawAll() } }

    let result = try await fetch(url, range: "bytes=4000-")
    #expect(result.status == 206)
    #expect(result.body.count == 1_000)
    #expect(result.headers["Content-Range"] as? String == "bytes 4000-4999/5000")
}

@Test func headRequestReturnsMetadataWithoutBody() async throws {
    let file = FakeRemoteFile(size: 2_048)
    let url = try await MediaStreamServer.shared.publish(
        path: "/clip.mov", name: "clip.mov", size: 2_048,
        client: file, contentType: "video/quicktime"
    )
    defer { Task { await MediaStreamServer.shared.withdrawAll() } }

    let result = try await fetch(url, method: "HEAD")
    #expect(result.status == 200)
    #expect(result.body.isEmpty)
    #expect(result.headers["Content-Length"] as? String == "2048")
}

@Test func unknownTokenIsRejected() async throws {
    let file = FakeRemoteFile(size: 512)
    let url = try await MediaStreamServer.shared.publish(
        path: "/a.mp4", name: "a.mp4", size: 512,
        client: file, contentType: "video/mp4"
    )
    defer { Task { await MediaStreamServer.shared.withdrawAll() } }

    // Same server, guessed token: must not serve anything.
    let base = url.deletingLastPathComponent().deletingLastPathComponent()
    let forged = base.appendingPathComponent("00000000000000000000000000000000/a.mp4")
    let result = try await fetch(forged)
    #expect(result.status == 404)
}

@Test func withdrawnFileStopsBeingServed() async throws {
    let file = FakeRemoteFile(size: 512)
    let url = try await MediaStreamServer.shared.publish(
        path: "/a.mp4", name: "a.mp4", size: 512,
        client: file, contentType: "video/mp4"
    )
    let token = url.pathComponents[1]
    #expect(try await fetch(url).status == 200)

    await MediaStreamServer.shared.withdraw(token: token)
    // Withdrawing takes the last file, so the listener shuts down: the request
    // either fails to connect or is refused. Both are fine — what matters is
    // that the bytes are no longer served.
    if let result = try? await fetch(url) {
        #expect(result.status == 404)
        #expect(result.body.isEmpty)
    }
}

}  // MediaStreamServerTests

// MARK: - Media classification

@Test func classifiesStreamableMedia() {
    #expect(MediaKind.isStreamable("movie.mp4"))
    #expect(MediaKind.isStreamable("song.mp3"))
    #expect(MediaKind.isStreamable("clip.mov"))
    #expect(!MediaKind.isStreamable("notes.txt"))
    #expect(!MediaKind.isStreamable("archive.zip"))
    #expect(!MediaKind.isStreamable("config.yaml"))
    #expect(!MediaKind.isStreamable("noextension"))
}

@Test func reportsContentTypes() {
    #expect(MediaKind.contentType(for: "movie.mp4") == "video/mp4")
    #expect(MediaKind.contentType(for: "song.mp3") == "audio/mpeg")
    #expect(MediaKind.contentType(for: "mystery.zzz") == "application/octet-stream")
}

@Test func handlesContainersMacOSDoesNotMap() {
    // These either have no UTType without a third-party player installed, or a
    // UTType with no preferredMIMEType. Both must still stream, with a usable
    // content type, or the player falls back to downloading.
    for name in ["show.mkv", "cam.m2ts", "song.flac", "video.webm", "old.avi"] {
        #expect(MediaKind.isStreamable(name), "\(name) should stream")
        #expect(MediaKind.contentType(for: name) != "application/octet-stream",
                "\(name) should have a real content type")
    }
    #expect(MediaKind.contentType(for: "show.mkv") == "video/x-matroska")
    #expect(MediaKind.contentType(for: "cam.m2ts") == "video/mp2t")
}

@Test func doesNotTreatTypeScriptAsVideo() {
    // macOS types ".ts" as an MPEG transport stream, so it would otherwise be
    // streamed to whatever opens it — an editor, on a developer's machine.
    #expect(!MediaKind.isStreamable("component.ts"))
    // The unambiguous transport-stream extensions still stream.
    #expect(MediaKind.isStreamable("recording.m2ts"))
    #expect(MediaKind.isStreamable("recording.mts"))
}

// MARK: - Secret handling

@Test func secureBytesExposesThenWipes() {
    let secret = SecureBytes("hunter2")
    #expect(secret.count == 7)
    secret.withBytes { raw in
        #expect(Array(raw) == Array("hunter2".utf8))
    }
    secret.wipe()
    #expect(secret.isEmpty)
    secret.withBytes { raw in
        #expect(raw.isEmpty)
    }
    // Wiping twice must not trap.
    secret.wipe()
}

@Test func secureBytesHandlesEmptyInput() {
    let secret = SecureBytes("")
    #expect(secret.isEmpty)
    secret.wipe()
}
