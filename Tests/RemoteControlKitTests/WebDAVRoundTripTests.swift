import Testing
import Foundation
@testable import RemoteControlKit

/// End-to-end tests against a real (if small) WebDAV server on loopback.
///
/// Everything here goes out over a socket and comes back: the requests the
/// client builds, URLSession's delegate plumbing, authentication, byte ranges,
/// and the methods that only mean anything on the wire.
@Suite(.serialized)
struct WebDAVRoundTrip {

    /// A server with a small tree in it, torn down afterwards.
    private func withServer(
        credentials: (user: String, password: String)? = ("alice", "s3cret"),
        _ body: (DAVServerStub, URL) async throws -> Void
    ) async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dav-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let server = DAVServerStub(root: root)
        server.credentials = credentials
        try await server.start()
        defer { server.stop() }

        try await body(server, root)
    }

    private func makeTree(in root: URL) throws {
        try Data("hello webdav".utf8).write(to: root.appendingPathComponent("readme.txt"))
        try Data(repeating: 0xAB, count: 4096).write(to: root.appendingPathComponent("blob.bin"))
        let photos = root.appendingPathComponent("Holiday 2024")
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        try Data("jpeg".utf8).write(to: photos.appendingPathComponent("café.jpg"))
    }

    private func connected(
        _ server: DAVServerStub, user: String? = "alice", password: String? = "s3cret"
    ) async throws -> WebDAVClient {
        let client = WebDAVClient(
            connection: server.connection(user: user, password: password), secret: password
        )
        try await client.connect()
        return client
    }

    // MARK: - Listing

    @Test func listsAFolderOverTheWire() async throws {
        try await withServer { server, root in
            try makeTree(in: root)
            let client = try await connected(server)

            let entries = try await client.list("/").sortedForBrowser()
            #expect(entries.map(\.name) == ["Holiday 2024", "blob.bin", "readme.txt"])

            let folder = try #require(entries.first { $0.name == "Holiday 2024" })
            #expect(folder.isDirectory)
            #expect(folder.path == "/Holiday 2024")

            let blob = try #require(entries.first { $0.name == "blob.bin" })
            #expect(!blob.isDirectory)
            #expect(blob.size == 4096)
            #expect(blob.modified != nil)

            // The folder must not list itself.
            #expect(!entries.contains { $0.name == root.lastPathComponent })

            await client.disconnect()
        }
    }

    @Test func listsNamesNeedingEncodingBothWays() async throws {
        try await withServer { server, root in
            try makeTree(in: root)
            let client = try await connected(server)

            let entries = try await client.list("/Holiday 2024")
            #expect(entries.map(\.name) == ["café.jpg"])
            #expect(entries[0].path == "/Holiday 2024/café.jpg")

            // And the path round-trips: it can be used to fetch the file.
            let data = try await client.readRange(entries[0].path, offset: 0, length: 4)
            #expect(String(decoding: data, as: UTF8.self) == "jpeg")

            await client.disconnect()
        }
    }

    @Test func asksForOneLevelWithTheRightDepth() async throws {
        try await withServer { server, root in
            try makeTree(in: root)
            let client = try await connected(server)
            server.clearRequests()
            _ = try await client.list("/")

            let propfind = try #require(server.requests.last { $0.method == "PROPFIND" })
            #expect(propfind.headers["depth"] == "1")
            // A collection is asked for with its trailing slash.
            #expect(propfind.path.hasSuffix("/"))

            await client.disconnect()
        }
    }

    // MARK: - Authentication

    @Test func authenticatesWhenChallenged() async throws {
        try await withServer { server, root in
            try makeTree(in: root)
            // No preemptive header goes out over plain http, so this exercises
            // the 401-then-credential path rather than the shortcut.
            let client = try await connected(server)
            #expect(try await client.list("/").count == 3)
            await client.disconnect()
        }
    }

    @Test func aWrongPasswordFailsAsAuthentication() async throws {
        try await withServer { server, root in
            try makeTree(in: root)
            let client = WebDAVClient(
                connection: server.connection(user: "alice", password: "wrong"), secret: "wrong"
            )
            await #expect(throws: TransferError.self) { try await client.connect() }

            do {
                try await client.connect()
                Issue.record("connecting with a bad password should fail")
            } catch let error as TransferError {
                guard case .authenticationFailed = error else {
                    Issue.record("expected an authentication failure, got \(error)")
                    return
                }
                // Never retried: a refused password stays refused.
                #expect(!error.isTransient)
            }
        }
    }

    @Test func servesAnonymouslyWhenNoCredentialsAreNeeded() async throws {
        try await withServer(credentials: nil) { server, root in
            try makeTree(in: root)
            let client = WebDAVClient(
                connection: server.connection(user: nil, password: nil), secret: nil
            )
            try await client.connect()
            #expect(try await client.list("/").count == 3)
            await client.disconnect()
        }
    }

    // MARK: - Transfers

    @Test func downloadsAFileAndReportsProgress() async throws {
        try await withServer { server, root in
            let payload = Data((0..<200_000).map { UInt8($0 % 251) })
            try payload.write(to: root.appendingPathComponent("big.bin"))
            let client = try await connected(server)

            let destination = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("down-\(UUID().uuidString).bin")
            defer { try? FileManager.default.removeItem(at: destination) }

            let seen = WebDAVByteTally()
            try await client.download(remote: "/big.bin", to: destination) { progress in
                seen.add(Int(progress.bytesCompleted))
            }

            #expect(try Data(contentsOf: destination) == payload)
            // Progress was reported at least once before the final call.
            #expect(seen.value > 0)
            await client.disconnect()
        }
    }

    @Test func uploadsAFile() async throws {
        try await withServer { server, root in
            let client = try await connected(server)
            let payload = Data((0..<100_000).map { UInt8($0 % 97) })
            let source = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("up-\(UUID().uuidString).bin")
            try payload.write(to: source)
            defer { try? FileManager.default.removeItem(at: source) }

            var finalProgress: TransferProgress?
            try await client.upload(local: source, to: "/uploaded file.bin") { progress in
                finalProgress = progress
            }

            let landed = try Data(contentsOf: root.appendingPathComponent("uploaded file.bin"))
            #expect(landed == payload)
            #expect(finalProgress?.bytesCompleted == UInt64(payload.count))
            await client.disconnect()
        }
    }

    @Test func readsAByteRange() async throws {
        try await withServer { server, root in
            let payload = Data((0..<10_000).map { UInt8($0 % 251) })
            try payload.write(to: root.appendingPathComponent("blob.bin"))
            let client = try await connected(server)

            let slice = try await client.readRange("/blob.bin", offset: 4000, length: 1000)
            #expect(slice == payload.subdata(in: 4000..<5000))

            let request = try #require(server.requests.last { $0.method == "GET" })
            #expect(request.headers["range"] == "bytes=4000-4999")

            await client.disconnect()
        }
    }

    @Test func stillGetsTheRightBytesFromAServerThatIgnoresRanges() async throws {
        try await withServer { server, root in
            let payload = Data((0..<10_000).map { UInt8($0 % 251) })
            try payload.write(to: root.appendingPathComponent("blob.bin"))
            server.ignoresRanges = true
            let client = try await connected(server)

            // The server answers 200 with the whole file; the client has to
            // wind forward to the part that was asked for.
            let slice = try await client.readRange("/blob.bin", offset: 4000, length: 1000)
            #expect(slice == payload.subdata(in: 4000..<5000))

            await client.disconnect()
        }
    }

    @Test func downloadsOneSliceIntoPlace() async throws {
        try await withServer { server, root in
            let payload = Data((0..<60_000).map { UInt8($0 % 251) })
            try payload.write(to: root.appendingPathComponent("blob.bin"))
            let client = try await connected(server)

            // A file already the right length, as the segmented downloader makes.
            let destination = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("slice-\(UUID().uuidString).bin")
            try Data(count: payload.count).write(to: destination)
            defer { try? FileManager.default.removeItem(at: destination) }

            let counted = WebDAVByteTally()
            try await client.downloadRange(
                "/blob.bin", range: 20_000..<40_000, to: destination
            ) { counted.add($0) }

            let written = try Data(contentsOf: destination)
            #expect(counted.value == 20_000)
            // The slice landed at its own offset, and nothing else was touched.
            #expect(written.subdata(in: 20_000..<40_000) == payload.subdata(in: 20_000..<40_000))
            #expect(written.subdata(in: 0..<20_000) == Data(count: 20_000))
            #expect(written.count == payload.count)

            await client.disconnect()
        }
    }

    @Test func reportsTheSizeOfAFile() async throws {
        try await withServer { server, root in
            try Data(repeating: 7, count: 12_345).write(to: root.appendingPathComponent("x.bin"))
            let client = try await connected(server)
            #expect(try await client.fileSize("/x.bin") == 12_345)
            await client.disconnect()
        }
    }

    // MARK: - Namespace operations

    @Test func makesRenamesCopiesAndDeletes() async throws {
        try await withServer { server, root in
            try makeTree(in: root)
            let client = try await connected(server)
            let fm = FileManager.default

            try await client.makeDirectory("/Archive")
            #expect(fm.fileExists(atPath: root.appendingPathComponent("Archive").path))

            try await client.rename("/readme.txt", to: "/Archive/notes.txt")
            #expect(!fm.fileExists(atPath: root.appendingPathComponent("readme.txt").path))
            let moved = root.appendingPathComponent("Archive/notes.txt")
            #expect(try Data(contentsOf: moved) == Data("hello webdav".utf8))

            try await client.copyOnServer(
                from: "/Archive/notes.txt", to: "/copy of notes.txt", isDirectory: false
            )
            let copied = root.appendingPathComponent("copy of notes.txt")
            #expect(try Data(contentsOf: copied) == Data("hello webdav".utf8))
            // The original is still there — a copy, not a move.
            #expect(fm.fileExists(atPath: moved.path))

            try await client.remove(FileEntry(
                path: "/copy of notes.txt", name: "copy of notes.txt", isDirectory: false
            ))
            #expect(!fm.fileExists(atPath: copied.path))

            await client.disconnect()
        }
    }

    @Test func copyAndMoveSendAnAbsoluteDestination() async throws {
        try await withServer { server, root in
            try makeTree(in: root)
            let client = try await connected(server)
            server.clearRequests()

            try await client.copyOnServer(from: "/readme.txt", to: "/note b.txt", isDirectory: false)
            let copy = try #require(server.requests.last { $0.method == "COPY" })
            let destination = try #require(copy.headers["destination"])
            // RFC 4918 wants an absolute URI, and the name must be encoded.
            #expect(destination.hasPrefix("http://127.0.0.1:"))
            #expect(destination.hasSuffix("/dav/note%20b.txt"))
            #expect(copy.headers["overwrite"] == "T")

            await client.disconnect()
        }
    }

    @Test func deletingAFolderRemovesWhatsInIt() async throws {
        try await withServer { server, root in
            try makeTree(in: root)
            let client = try await connected(server)
            let access = FileAccess(client: client, tuning: .serial)

            try await access.removeRecursively(FileEntry(
                path: "/Holiday 2024", name: "Holiday 2024", isDirectory: true
            ))
            #expect(!FileManager.default.fileExists(
                atPath: root.appendingPathComponent("Holiday 2024").path
            ))

            await client.disconnect()
        }
    }

    // MARK: - Measuring

    @Test func measuresAWholeTreeInOneRequest() async throws {
        try await withServer { server, root in
            try makeTree(in: root)
            let nested = root.appendingPathComponent("Holiday 2024/raw")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 500).write(to: nested.appendingPathComponent("a.dng"))

            let client = try await connected(server)
            server.clearRequests()
            let size = try await client.measureFolder("/")

            #expect(size.files == 4)          // readme, blob, café.jpg, a.dng
            #expect(size.folders == 2)        // Holiday 2024, raw
            #expect(size.bytes == 12 + 4096 + 4 + 500)
            #expect(!size.isPartial)
            // One request, not one per folder — the whole point of it.
            #expect(server.requests.filter { $0.method == "PROPFIND" }.count == 1)

            await client.disconnect()
        }
    }

    @Test func walksTheTreeWhenTheServerRefusesInfiniteDepth() async throws {
        try await withServer { server, root in
            try makeTree(in: root)
            server.allowsInfiniteDepth = false
            let client = try await connected(server)
            let access = FileAccess(client: client, tuning: .serial)

            // FolderMeasurable throws .unsupported, and the generic walk takes
            // over — the caller gets the same answer either way.
            let size = try await access.folderSize(of: "/")
            #expect(size.files == 3)
            #expect(size.folders == 1)
            #expect(size.bytes == 12 + 4096 + 4)

            await client.disconnect()
        }
    }

    // MARK: - Failures

    @Test func missingFilesAndServerErrorsAreToldApart() async throws {
        try await withServer { server, root in
            try makeTree(in: root)
            let client = try await connected(server)

            do {
                _ = try await client.list("/nope")
                Issue.record("listing a folder that isn't there should fail")
            } catch let error as TransferError {
                #expect(!error.isTransient)
                #expect(error.errorDescription?.contains("nope") == true)
            }

            // A 503 is the server having a moment, and is worth retrying.
            server.nextFailureStatus = 503
            do {
                _ = try await client.list("/")
                Issue.record("a 503 should surface as a failure")
            } catch let error as TransferError {
                #expect(error.isTransient)
            }

            // And the connection is usable straight afterwards.
            #expect(try await client.list("/").count == 3)
            await client.disconnect()
        }
    }

    @Test func aCancelledDownloadStopsAndSaysSo() async throws {
        try await withServer { server, root in
            try Data(repeating: 3, count: 2_000_000)
                .write(to: root.appendingPathComponent("big.bin"))
            let client = try await connected(server)
            let destination = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("cancel-\(UUID().uuidString).bin")
            defer { try? FileManager.default.removeItem(at: destination) }

            let task = Task {
                try await client.download(remote: "/big.bin", to: destination, progress: nil)
            }
            task.cancel()

            do {
                try await task.value
            } catch {
                // Either shape is right: cancelled before it started, or
                // cancelled mid-flight and reported as such.
                #expect(error is CancellationError || error is TransferError)
            }
            await client.disconnect()
        }
    }

    @Test func refusesToWorkBeforeConnecting() async throws {
        try await withServer { server, _ in
            let client = WebDAVClient(connection: server.connection(user: "alice"), secret: "s3cret")
            await #expect(throws: TransferError.notConnected) { try await client.list("/") }
        }
    }

    // MARK: - Streaming

    @Test func streamingAFilmTakesOneRequestPerPlayerRequest() async throws {
        try await withServer { server, root in
            // Big enough that the old 256 KB chunk loop would have taken 16
            // round trips to serve it.
            let film = Data((0..<(4 << 20)).map { UInt8($0 % 251) })
            try film.write(to: root.appendingPathComponent("film.mp4"))
            let client = try await connected(server)
            defer { Task { await MediaStreamServer.shared.withdrawAll() } }

            let url = try await MediaStreamServer.shared.publish(
                path: "/film.mp4", name: "film.mp4", size: UInt64(film.count),
                client: client, contentType: "video/mp4"
            )
            server.clearRequests()

            var request = URLRequest(url: url)
            request.setValue("bytes=1048576-3145727", forHTTPHeaderField: "Range")
            let (body, response) = try await URLSession.shared.data(for: request)

            #expect((response as? HTTPURLResponse)?.statusCode == 206)
            #expect(body == film.subdata(in: 1_048_576..<3_145_728))
            // The whole point: the player's one range became one GET upstream,
            // not one per chunk.
            #expect(server.requests.filter { $0.method == "GET" }.count == 1)
            let upstream = try #require(server.requests.last { $0.method == "GET" })
            #expect(upstream.headers["range"] == "bytes=1048576-3145727")

            await client.disconnect()
        }
    }

    @Test func streamingIsFasterThanChunkedReadsOnASlowServer() async throws {
        try await withServer { server, root in
            let film = Data(count: 2 << 20)
            try film.write(to: root.appendingPathComponent("film.mp4"))
            // Every request costs 40 ms, as a real server's per-request
            // overhead does — a handshake, an auth check, a PHP bootstrap.
            server.perRequestDelay = 0.04
            let client = try await connected(server)
            defer { Task { await MediaStreamServer.shared.withdrawAll() } }

            let url = try await MediaStreamServer.shared.publish(
                path: "/film.mp4", name: "film.mp4", size: UInt64(film.count),
                client: client, contentType: "video/mp4"
            )

            let started = Date()
            let (body, _) = try await URLSession.shared.data(from: url)
            let elapsed = Date().timeIntervalSince(started)

            #expect(body.count == film.count)
            // 2 MB in 256 KB chunks would be 8 requests — 320 ms of pure
            // overhead. One request pays it once.
            #expect(elapsed < 0.2)

            await client.disconnect()
        }
    }

    // MARK: - Speed limit

    @Test func aSpeedLimitSlowsADownloadDown() async throws {
        try await withServer { server, root in
            // 400 KB at 200 KB/s can't finish in much under two seconds.
            try Data(count: 400 * 1024).write(to: root.appendingPathComponent("paced.bin"))
            let client = try await connected(server)
            await client.setRateGate(RateGate(kibibytesPerSecond: 200))

            let destination = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("paced-\(UUID().uuidString).bin")
            defer { try? FileManager.default.removeItem(at: destination) }

            let started = Date()
            try await client.download(remote: "/paced.bin", to: destination, progress: nil)
            let elapsed = Date().timeIntervalSince(started)

            #expect(try Data(contentsOf: destination).count == 400 * 1024)
            #expect(elapsed > 1.0)
            await client.disconnect()
        }
    }
}
