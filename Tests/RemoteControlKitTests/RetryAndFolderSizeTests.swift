import Testing
import Foundation
@testable import RemoteControlKit

// Picking up after a dropped connection, and adding up what's in a folder.

// MARK: - Which failures are worth repeating

@Test func droppedLinksAreWorthAnotherGo() {
    #expect(TransferError.transportFailed("Failed sending data to the peer").isTransient)
    #expect(TransferError.connectionFailed("no route").isTransient)
    #expect(TransferError.notConnected.isTransient)
}

@Test func refusalsAreNot() {
    // Repeating these only makes the failure take three times as long to report.
    #expect(TransferError.permissionDenied("/etc/shadow").isTransient == false)
    #expect(TransferError.operationFailed("No such file").isTransient == false)
    #expect(TransferError.authenticationFailed("bad password").isTransient == false)
    #expect(TransferError.unsupported("no can do").isTransient == false)
    #expect(TransferError.sudoPasswordRequired.isTransient == false)
}

@Test func unfamiliarAndCancelledErrorsAreNotRetried() {
    struct Mystery: Error {}
    #expect(Mystery().isTransientTransferFailure == false)
    #expect(CancellationError().isTransientTransferFailure == false)
}

// MARK: - The retry loop

@Test func aTransientFailureIsTriedAgain() async throws {
    let attempts = Counter()
    let policy = RetryPolicy(maxAttempts: 3, initialDelay: 0.01)

    let value = try await withRetries(policy) { () -> String in
        attempts.increment()
        if attempts.value < 3 { throw TransferError.transportFailed("dropped") }
        return "landed"
    }

    #expect(value == "landed")
    #expect(attempts.value == 3)
}

@Test func retriesStopAtTheLimitAndReportTheLastFailure() async {
    let attempts = Counter()
    let policy = RetryPolicy(maxAttempts: 3, initialDelay: 0.01)

    await #expect(throws: TransferError.transportFailed("still dropped")) {
        try await withRetries(policy) {
            attempts.increment()
            throw TransferError.transportFailed("still dropped")
        }
    }
    #expect(attempts.value == 3)
}

@Test func aRefusalIsNotRetriedAtAll() async {
    let attempts = Counter()
    await #expect(throws: TransferError.permissionDenied("nope")) {
        try await withRetries(RetryPolicy(maxAttempts: 5, initialDelay: 0.01)) {
            attempts.increment()
            throw TransferError.permissionDenied("nope")
        }
    }
    #expect(attempts.value == 1)
}

@Test func eachRetryIsAnnouncedWithTheReasonAndTheConnectionIsRepaired() async throws {
    let notices = NoticeLog()
    let repairs = Counter()
    let attempts = Counter()

    _ = try await withRetries(
        RetryPolicy(maxAttempts: 3, initialDelay: 0.01),
        onRetry: { notice in notices.record(notice) },
        recover: { _ in repairs.increment() }
    ) {
        attempts.increment()
        if attempts.value < 3 { throw TransferError.transportFailed("peer hung up") }
    }

    #expect(notices.count == 2)
    #expect(notices.attempts == [1, 2])
    #expect(notices.lastMessage?.contains("peer hung up") == true)
    // The dead connection is rebuilt before each new attempt, not left to fail
    // again on the same socket.
    #expect(repairs.value == 2)
}

@Test func backoffGrowsButIsCapped() {
    let policy = RetryPolicy(maxAttempts: 6, initialDelay: 1, backoff: 2, maximumDelay: 5)
    #expect(policy.delay(beforeAttempt: 1) == 0)
    // Jittered ±20%, so these are ranges rather than exact figures.
    #expect((0.8...1.2).contains(policy.delay(beforeAttempt: 2)))
    #expect((1.6...2.4).contains(policy.delay(beforeAttempt: 3)))
    #expect((3.2...4.8).contains(policy.delay(beforeAttempt: 4)))
    // Capped from here on.
    #expect((4.0...6.0).contains(policy.delay(beforeAttempt: 6)))
}

@Test func retryingCanBeTurnedOff() async {
    let attempts = Counter()
    await #expect(throws: TransferError.transportFailed("dropped")) {
        try await withRetries(.none) {
            attempts.increment()
            throw TransferError.transportFailed("dropped")
        }
    }
    #expect(attempts.value == 1)
}

// MARK: - Retrying a real transfer

@Test func aFileThatDropsMidwayFinishesOnTheSecondAttempt() async throws {
    let server = FlakyServer(failuresBeforeSuccess: 2)
    let source = try TempFolder(files: [("report.bin", 32 * 1024)])
    defer { source.cleanUp() }

    let destination = flakyAccess(server: server)
    let plan = try await TransferEngine.plan(
        try LocalFileSystem.list(source.path),
        from: .local, to: destination,
        destinationDirectory: "/upload", move: false
    )

    let outcome = Outcome()
    let succeeded = await TransferEngine.copy(
        plan, from: FileAccess(client: nil, tuning: .local),
        to: destination,
        retries: RetryPolicy(maxAttempts: 3, initialDelay: 0.01),
        reporter: outcome.reporter
    )

    #expect(succeeded)
    #expect(outcome.failures.isEmpty)
    #expect(server.contents("/upload/report.bin")?.count == 32 * 1024)
    // Two failed attempts were reported before the one that worked.
    #expect(outcome.retryCount == 2)
}

@Test func aRefusedFileFailsWithoutBurningThroughRetries() async throws {
    let server = FlakyServer(failuresBeforeSuccess: 0)
    server.refuse = true
    let source = try TempFolder(files: [("locked.bin", 4 * 1024)])
    defer { source.cleanUp() }

    let destination = flakyAccess(server: server)
    let plan = try await TransferEngine.plan(
        try LocalFileSystem.list(source.path),
        from: .local, to: destination,
        destinationDirectory: "/upload", move: false
    )

    let outcome = Outcome()
    let succeeded = await TransferEngine.copy(
        plan, from: FileAccess(client: nil, tuning: .local),
        to: destination,
        retries: RetryPolicy(maxAttempts: 3, initialDelay: 0.01),
        reporter: outcome.reporter
    )

    #expect(succeeded == false)
    #expect(outcome.failures.count == 1)
    #expect(outcome.retryCount == 0)
    #expect(server.attempts == 1)
}

// MARK: - Folder sizes

@Test func aFolderAddsUpEverythingBeneathIt() async throws {
    let root = try TempFolder(files: [("a.bin", 100), ("b.bin", 200)])
    defer { root.cleanUp() }
    try FileManager.default.createDirectory(
        atPath: root.path + "/nested/deeper", withIntermediateDirectories: true
    )
    try Data(repeating: 7, count: 300).write(to: URL(fileURLWithPath: root.path + "/nested/c.bin"))
    try Data(repeating: 9, count: 400).write(
        to: URL(fileURLWithPath: root.path + "/nested/deeper/d.bin")
    )

    let size = try await FileAccess.local.folderSize(of: root.path)

    #expect(size.bytes == 1000)
    #expect(size.files == 4)
    #expect(size.folders == 2)
    #expect(size.isPartial == false)
}

@Test func anEmptyFolderMeasuresZero() async throws {
    let root = try TempFolder(files: [])
    defer { root.cleanUp() }

    let size = try await FileAccess.local.folderSize(of: root.path)
    #expect(size == FolderSize(bytes: 0, files: 0, folders: 0))
    #expect(size.summary.contains("0 files"))
}

@Test func progressArrivesWhileTheWalkIsStillGoing() async throws {
    let root = try TempFolder(files: (1...20).map { ("file\($0).bin", 1024) })
    defer { root.cleanUp() }

    let seen = LastProgressSize()
    let size = try await FileAccess.local.folderSize(of: root.path) { partial in
        seen.record(partial)
    }

    #expect(size.bytes == 20 * 1024)
    // The final call reports the finished figure, not a partial one.
    #expect(seen.latest?.bytes == size.bytes)
    #expect(seen.latest?.isPartial == false)
}

@Test func aServerThatMeasuresItselfIsAskedInsteadOfWalked() async throws {
    let server = FakeServer()
    let client = MeasuringClient(server: server, answer: FolderSize(
        bytes: 9_000_000, files: 120, folders: 8
    ))
    let access = FileAccess(client: client, tuning: TransferTuning())

    let size = try await access.folderSize(of: "/srv/data")

    #expect(size.bytes == 9_000_000)
    #expect(size.files == 120)
    // One command, not one round trip per directory.
    #expect(client.measureCalls == 1)
    #expect(server.listCalls == 0)
}

@Test func aServerThatWontRunCommandsIsWalkedInstead() async throws {
    let server = FakeServer()
    server.tree = [
        "/srv": [("docs", true, 0), ("notes.txt", false, 500)],
        "/srv/docs": [("a.pdf", false, 1500), ("b.pdf", false, 1000)],
    ]
    let client = MeasuringClient(server: server, answer: nil)  // no shell
    let access = FileAccess(client: client, tuning: TransferTuning())

    let size = try await access.folderSize(of: "/srv")

    #expect(size.bytes == 3000)
    #expect(size.files == 3)
    #expect(size.folders == 1)
    #expect(client.measureCalls == 1)   // tried once
    #expect(server.listCalls == 2)      // then walked
}

@Test func anUnreadableSubfolderIsSkippedAndSaidSo() async throws {
    let server = FakeServer()
    server.tree = [
        "/srv": [("open", true, 0), ("locked", true, 0), ("top.bin", false, 100)],
        "/srv/open": [("fine.bin", false, 900)],
        // "/srv/locked" is missing from the tree, so listing it fails.
    ]
    let client = MeasuringClient(server: server, answer: nil)
    let access = FileAccess(client: client, tuning: TransferTuning())

    let size = try await access.folderSize(of: "/srv")

    // What could be read is still counted, and the figure admits it's short.
    #expect(size.bytes == 1000)
    #expect(size.files == 2)
    #expect(size.isPartial)
    #expect(size.summary.hasPrefix("at least"))
}

@Test func measuringCanBeCancelled() async throws {
    let server = FakeServer()
    server.listDelay = .milliseconds(50)
    server.tree = ["/srv": (1...20).map { ("sub\($0)", true, 0) }]
    for index in 1...20 {
        server.tree["/srv/sub\(index)"] = [("f.bin", false, 10)]
    }
    let client = MeasuringClient(server: server, answer: nil)
    let access = FileAccess(client: client, tuning: TransferTuning())

    let task = Task { try await access.folderSize(of: "/srv") }
    try await Task.sleep(for: .milliseconds(60))
    task.cancel()

    await #expect(throws: CancellationError.self) { try await task.value }
}

// MARK: - Fixtures

private func flakyAccess(server: FlakyServer) -> FileAccess {
    let primary = FlakyClient(server: server)
    return FileAccess(
        client: primary,
        pool: TransferClientPool(primary: primary, limit: 1) { FlakyClient(server: server) },
        tuning: TransferTuning(maxConcurrentFiles: 1)
    )
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private final class NoticeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var notices: [RetryNotice] = []
    var count: Int { lock.withLock { notices.count } }
    var attempts: [Int] { lock.withLock { notices.map(\.attempt) } }
    var lastMessage: String? {
        lock.withLock { notices.last.map { ($0.error as? TransferError)?.errorDescription ?? "" } }
    }
    func record(_ notice: RetryNotice) { lock.withLock { notices.append(notice) } }
}

private final class LastProgressSize: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: FolderSize?
    var latest: FolderSize? { lock.withLock { stored } }
    func record(_ size: FolderSize) { lock.withLock { stored = size } }
}

private final class Outcome: @unchecked Sendable {
    private let lock = NSLock()
    private var finished: [UUID: Error?] = [:]
    private var retries = 0

    var failures: [Error] { lock.withLock { finished.values.compactMap { $0 } } }
    var retryCount: Int { lock.withLock { retries } }

    var reporter: TransferReporter {
        TransferReporter(
            start: { _ in UUID() },
            progress: { _, _ in },
            retrying: { [self] _, _ in lock.withLock { retries += 1 } },
            finish: { [self] ticket, error in lock.withLock { finished[ticket] = error } }
        )
    }
}

private struct TempFolder {
    let path: String

    init(files: [(name: String, size: Int)]) throws {
        path = NSTemporaryDirectory() + "rc-retry-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        for file in files {
            try Data(repeating: 3, count: file.size)
                .write(to: URL(fileURLWithPath: path + "/" + file.name))
        }
    }

    func cleanUp() { try? FileManager.default.removeItem(atPath: path) }
}

/// A server that drops the connection a fixed number of times before working.
private final class FlakyServer: @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: Data] = [:]
    private var failuresLeft: Int
    private(set) var attempts = 0
    /// When set, the server refuses outright instead of dropping the link.
    var refuse = false

    init(failuresBeforeSuccess: Int) { failuresLeft = failuresBeforeSuccess }

    func accept(_ path: String, data: Data) throws {
        lock.lock()
        attempts += 1
        if refuse {
            lock.unlock()
            throw TransferError.permissionDenied(path)
        }
        if failuresLeft > 0 {
            failuresLeft -= 1
            lock.unlock()
            throw TransferError.transportFailed("FTP error: Failed sending data to the peer")
        }
        files[path] = data
        lock.unlock()
    }

    func contents(_ path: String) -> Data? { lock.withLock { files[path] } }
}

private final class FlakyClient: TransferClient, @unchecked Sendable {
    private let server: FlakyServer
    init(server: FlakyServer) { self.server = server }

    func connect() async throws {}
    func disconnect() async {}
    func home() async throws -> String { "/" }
    func list(_ path: String) async throws -> [FileEntry] { [] }
    func makeDirectory(_ path: String) async throws {}
    func remove(_ entry: FileEntry) async throws {}
    func rename(_ from: String, to newPath: String) async throws {}
    func download(remote: String, to local: URL, progress: ProgressHandler?) async throws {}

    func upload(local: URL, to remote: String, progress: ProgressHandler?) async throws {
        let data = try Data(contentsOf: local)
        try server.accept(remote, data: data)
        progress?(.done(UInt64(data.count)))
    }
}

/// A directory tree in memory, for exercising the walk.
private final class FakeServer: @unchecked Sendable {
    private let lock = NSLock()
    /// path → [(name, isDirectory, size)]
    var tree: [String: [(String, Bool, UInt64)]] = [:]
    var listDelay: Duration = .zero
    private var lists = 0

    var listCalls: Int { lock.withLock { lists } }

    func list(_ path: String) async throws -> [FileEntry] {
        if listDelay > .zero { try await Task.sleep(for: listDelay) }
        try Task.checkCancellation()
        lock.lock()
        lists += 1
        let children = tree[path]
        lock.unlock()

        guard let children else {
            throw TransferError.permissionDenied(path)
        }
        return children.map { name, isDirectory, size in
            FileEntry(
                path: path + "/" + name,
                name: name,
                isDirectory: isDirectory,
                isSymlink: false,
                size: size
            )
        }
    }
}

/// A client that may be able to measure a folder server-side.
private final class MeasuringClient: TransferClient, FolderMeasurable, @unchecked Sendable {
    private let server: FakeServer
    /// nil stands in for a server that won't run commands.
    private let answer: FolderSize?
    private let lock = NSLock()
    private var measures = 0

    var measureCalls: Int { lock.withLock { measures } }

    init(server: FakeServer, answer: FolderSize?) {
        self.server = server
        self.answer = answer
    }

    func measureFolder(_ path: String) async throws -> FolderSize {
        lock.withLock { measures += 1 }
        guard let answer else {
            throw TransferError.unsupported("This server doesn't allow running commands.")
        }
        return answer
    }

    func connect() async throws {}
    func disconnect() async {}
    func home() async throws -> String { "/" }
    func list(_ path: String) async throws -> [FileEntry] { try await server.list(path) }
    func makeDirectory(_ path: String) async throws {}
    func remove(_ entry: FileEntry) async throws {}
    func rename(_ from: String, to newPath: String) async throws {}
    func download(remote: String, to local: URL, progress: ProgressHandler?) async throws {}
    func upload(local: URL, to remote: String, progress: ProgressHandler?) async throws {}
}
