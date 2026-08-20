import Testing
import Foundation
@testable import RemoteControlKit

// Moving several files at once, splitting a big one across connections, and
// keeping the whole thing inside a speed limit.

// MARK: - Splitting a file

@Test func smallFilesAreNotSplit() {
    let tuning = TransferTuning(segmentThreshold: 16 * 1024 * 1024)
    let segments = tuning.segments(forSize: 4 * 1024 * 1024, budget: 4)
    #expect(segments == [0..<(4 * 1024 * 1024)])
}

@Test func aBigFileIsSplitAcrossTheBudget() {
    let tuning = TransferTuning(
        segmentThreshold: 1024,
        minimumSegmentSize: 1024
    )
    let segments = tuning.segments(forSize: 8000, budget: 4)
    #expect(segments.count == 4)
    // Contiguous, in order, and covering exactly the file.
    #expect(segments.first?.lowerBound == 0)
    #expect(segments.last?.upperBound == 8000)
    for (earlier, later) in zip(segments, segments.dropFirst()) {
        #expect(earlier.upperBound == later.lowerBound)
    }
}

@Test func theRemainderGoesToTheLastSegment() {
    let tuning = TransferTuning(segmentThreshold: 100, minimumSegmentSize: 100)
    let segments = tuning.segments(forSize: 1001, budget: 2)
    #expect(segments.count == 2)
    #expect(segments[0].count == 500)
    #expect(segments[1].count == 501)
}

@Test func segmentsNeverFallBelowTheMinimum() {
    let tuning = TransferTuning(segmentThreshold: 1024, minimumSegmentSize: 4096)
    // 8 KiB with a budget of 8 could only be split two ways at 4 KiB each.
    let segments = tuning.segments(forSize: 8192, budget: 8)
    #expect(segments.count == 2)
}

@Test func oneConnectionMeansOneSegment() {
    let tuning = TransferTuning(segmentThreshold: 1, minimumSegmentSize: 1)
    #expect(tuning.segments(forSize: 1_000_000, budget: 1).count == 1)
}

@Test func anEmptyFileIsStillOneRange() {
    #expect(TransferTuning().segments(forSize: 0, budget: 4) == [0..<0])
}

@Test func combiningTuningsTakesTheSlowerEnd() {
    let fast = TransferTuning(maxConcurrentFiles: 8, allowsSegmentedUpload: true)
    let slow = TransferTuning(maxConcurrentFiles: 2, allowsSegmentedUpload: false)
    let both = fast.combined(with: slow)
    #expect(both.maxConcurrentFiles == 2)
    #expect(both.allowsSegmentedUpload == false)
}

// MARK: - The speed limit

@Test func anUnlimitedGateNeverWaits() async {
    let gate = RateGate(bytesPerSecond: 0)
    let started = Date()
    for _ in 0..<50 { await gate.wait(for: 1_000_000) }
    #expect(Date().timeIntervalSince(started) < 0.2)
    #expect(gate.isLimited == false)
}

@Test func aLimitedGateSpreadsBytesOverTime() async {
    // 100 KB/s, asked for 50 KB: about half a second, less the burst it lets
    // through immediately.
    let gate = RateGate(bytesPerSecond: 100_000)
    let started = Date()
    for _ in 0..<5 { await gate.wait(for: 10_000) }
    let elapsed = Date().timeIntervalSince(started)
    #expect(elapsed > 0.2)
    #expect(elapsed < 1.0)
}

@Test func theLimitIsSharedBetweenConcurrentWorkers() async {
    // Four workers, 100 KB each, under a 200 KB/s ceiling: the total is what's
    // capped, so this takes about two seconds however many workers there are.
    let gate = RateGate(bytesPerSecond: 200_000)
    let started = Date()
    await withTaskGroup(of: Void.self) { group in
        for _ in 0..<4 {
            group.addTask {
                for _ in 0..<10 { await gate.wait(for: 10_000) }
            }
        }
        await group.waitForAll()
    }
    let elapsed = Date().timeIntervalSince(started)
    #expect(elapsed > 1.2)
    #expect(elapsed < 3.5)
}

@Test func raisingTheLimitTakesEffectImmediately() async {
    let gate = RateGate(bytesPerSecond: 1000)
    await gate.wait(for: 10_000)  // books a long stretch of the virtual clock
    gate.setLimit(bytesPerSecond: 0)
    let started = Date()
    await gate.wait(for: 10_000)
    #expect(Date().timeIntervalSince(started) < 0.2)
}

@Test func aTightLimitAsksForSmallerChunks() {
    let unlimited = RateGate(bytesPerSecond: 0)
    #expect(unlimited.chunkSize(preferred: 1_048_576) == 1_048_576)

    // At 200 KB/s a megabyte chunk would stall for five seconds; a quarter of
    // a second's worth is asked for instead.
    let slow = RateGate(bytesPerSecond: 200_000)
    #expect(slow.chunkSize(preferred: 1_048_576) < 200_000)
    // Never so small that it costs more in round trips than it saves.
    #expect(slow.chunkSize(preferred: 1_048_576) >= 32 * 1024)
}

// MARK: - Measuring the speed

@Test func theEstimatorConvergesOnTheRealRate() {
    var estimator = RateEstimator()
    let start = Date()
    // A megabyte a second, sampled every 100 ms for four seconds.
    for step in 0...40 {
        let when = start.addingTimeInterval(Double(step) * 0.1)
        estimator.record(UInt64(step) * 100_000, at: when)
    }
    #expect(estimator.bytesPerSecond > 900_000)
    #expect(estimator.bytesPerSecond < 1_100_000)
}

@Test func aStalledTransferReadsAsSlowingDown() {
    var estimator = RateEstimator()
    let start = Date()
    for step in 0...20 {
        estimator.record(UInt64(step) * 100_000, at: start.addingTimeInterval(Double(step) * 0.1))
    }
    let moving = estimator.bytesPerSecond
    // Nothing arrives for three seconds.
    estimator.record(2_000_000, at: start.addingTimeInterval(5))
    #expect(estimator.bytesPerSecond < moving / 4)
}

@Test func finishedTransfersReportNoSpeed() {
    var estimator = RateEstimator()
    let start = Date()
    estimator.record(0, at: start)
    estimator.record(500_000, at: start.addingTimeInterval(0.5))
    #expect(estimator.bytesPerSecond > 0)
    estimator.idle()
    #expect(estimator.bytesPerSecond == 0)
}

// MARK: - Progress reporting

@Test func progressUpdatesAreThinnedOut() {
    let received = Counter()
    let throttle = ProgressThrottle(interval: 10) { _ in received.increment() }
    for byte in 1...100 {
        throttle.handler(TransferProgress(bytesCompleted: UInt64(byte), bytesTotal: 1000))
    }
    // One got through; the other 99 arrived inside the interval.
    #expect(received.value == 1)
}

@Test func theFinalUpdateAlwaysGetsThrough() {
    let received = Counter()
    let throttle = ProgressThrottle(interval: 10) { _ in received.increment() }
    throttle.handler(TransferProgress(bytesCompleted: 1, bytesTotal: 1000))
    throttle.handler(TransferProgress(bytesCompleted: 500, bytesTotal: 1000))
    throttle.handler(.done(1000))
    #expect(received.value == 2)
}

@Test func aByteCounterSumsSegmentsIntoOneTotal() async {
    let seen = LastProgress()
    let counter = ByteCounter(expected: 300) { progress in seen.record(progress) }
    await withTaskGroup(of: Void.self) { group in
        for _ in 0..<3 {
            group.addTask { await counter.add(100) }
        }
        await group.waitForAll()
    }
    #expect(await counter.completed == 300)
    #expect(seen.latest?.bytesCompleted == 300)
    #expect(seen.latest?.fraction == 1.0)
}

// MARK: - The connection pool

@Test func oneConnectionMeansNoNewSockets() async throws {
    let server = FakeServer()
    let primary = FakeRemoteClient(server: server)
    let pool = TransferClientPool(primary: primary, limit: 1) {
        FakeRemoteClient(server: server)
    }

    let lease = try await pool.acquire()
    #expect(lease.client as AnyObject === primary)
    await pool.release(lease)
    #expect(server.connectionsOpened == 0)
}

@Test func extraConnectionsOpenOnDemandAndStopAtTheLimit() async throws {
    let server = FakeServer()
    let pool = TransferClientPool(primary: FakeRemoteClient(server: server), limit: 3) {
        FakeRemoteClient(server: server)
    }

    let first = try await pool.acquire()
    let second = try await pool.acquire()
    let third = try await pool.acquire()
    // Three live connections: the primary plus two dialled on demand.
    #expect(server.connectionsOpened == 2)

    // A fourth request waits until something is handed back.
    let waiting = Task { try await pool.acquire() }
    try await Task.sleep(for: .milliseconds(50))
    #expect(waiting.isCancelled == false)
    await pool.release(second)
    let fourth = try await waiting.value
    #expect(fourth.client as AnyObject === second.client as AnyObject)
    #expect(server.connectionsOpened == 2)

    for lease in [first, third, fourth] { await pool.release(lease) }
}

@Test func aServerThatRefusesExtrasJustGetsFewer() async throws {
    let server = FakeServer()
    server.refuseNewConnections = true
    let pool = TransferClientPool(primary: FakeRemoteClient(server: server), limit: 4) {
        FakeRemoteClient(server: server)
    }

    let first = try await pool.acquire()
    // The second connection is refused, so this waits for the first instead of
    // failing the transfer.
    let waiting = Task { try await pool.acquire() }
    try await Task.sleep(for: .milliseconds(50))
    await pool.release(first)
    let second = try await waiting.value
    #expect(second.client as AnyObject === first.client as AnyObject)
    await pool.release(second)
    #expect(await pool.capacity == 1)
}

@Test func retiringExtrasKeepsThePrimary() async throws {
    let server = FakeServer()
    let primary = FakeRemoteClient(server: server)
    let pool = TransferClientPool(primary: primary, limit: 3) {
        FakeRemoteClient(server: server)
    }

    let leases = try await [pool.acquire(), pool.acquire(), pool.acquire()]
    for lease in leases { await pool.release(lease) }
    #expect(server.connectionsOpened == 2)

    await pool.retireExtras()
    #expect(server.connectionsClosed == 2)
    #expect(primary.isDisconnected == false)

    // Still usable afterwards.
    let again = try await pool.acquire()
    #expect(again.client as AnyObject === primary)
    await pool.release(again)
}

// MARK: - End to end

@Test func aFolderOfFilesCopiesAcrossSeveralConnections() async throws {
    let server = FakeServer()
    let source = try TempFolder(files: (1...8).map { ("file\($0).bin", 64 * 1024) })
    defer { source.cleanUp() }

    let destination = remoteAccess(server: server, limit: 4)
    let plan = try await TransferEngine.plan(
        try LocalFileSystem.list(source.path).sortedForBrowser(),
        from: .local, to: destination,
        destinationDirectory: "/upload", move: false
    )
    #expect(plan.files.count == 8)

    let outcome = Outcome()
    let succeeded = await TransferEngine.copy(
        plan, from: localAccess(), to: destination, reporter: outcome.reporter
    )

    #expect(succeeded)
    #expect(outcome.finishedCount == 8)
    #expect(outcome.failures.isEmpty)
    // Every file arrived whole.
    for index in 1...8 {
        #expect(server.contents("/upload/file\(index).bin")?.count == 64 * 1024)
    }
    // And they didn't go one at a time.
    #expect(server.peakConcurrentOperations > 1)
}

@Test func aLargeFileIsUploadedInPiecesAtOnce() async throws {
    let server = FakeServer()
    let size = 4 * 1024 * 1024
    let source = try TempFolder(files: [("big.bin", size)])
    defer { source.cleanUp() }

    let destination = remoteAccess(server: server, limit: 4)
    let plan = try await TransferEngine.plan(
        try LocalFileSystem.list(source.path),
        from: .local, to: destination,
        destinationDirectory: "/upload", move: false
    )

    let outcome = Outcome()
    let succeeded = await TransferEngine.copy(
        plan, from: localAccess(), to: destination, reporter: outcome.reporter
    )

    #expect(succeeded)
    // The bytes are right, in the right order — the proof that the segments
    // landed where they were supposed to.
    let landed = server.contents("/upload/big.bin")
    let original = try Data(contentsOf: URL(fileURLWithPath: source.path + "/big.bin"))
    #expect(landed?.count == size)
    #expect(landed == original)
    // One file, four connections: it was split rather than sent in one stream.
    #expect(server.peakConcurrentOperations > 1)
    #expect(outcome.lastProgress?.bytesCompleted == UInt64(size))
}

@Test func aLargeFileIsDownloadedInPiecesAtOnce() async throws {
    let server = FakeServer()
    let size = 4 * 1024 * 1024
    server.write("/downloads/big.bin", data: Data((0..<size).map { UInt8($0 % 251) }))

    let staging = try TempFolder(files: [])
    defer { staging.cleanUp() }

    let remote = remoteAccess(server: server, limit: 4)
    let plan = TransferPlan(
        directories: [],
        files: [PlannedFile(
            sourcePath: "/downloads/big.bin",
            destinationPath: staging.path + "/big.bin",
            name: "big.bin",
            size: UInt64(size)
        )],
        sourcesToRemove: []
    )

    let outcome = Outcome()
    let succeeded = await TransferEngine.copy(
        plan, from: remote, to: localAccess(), reporter: outcome.reporter
    )

    #expect(succeeded)
    let landed = try Data(contentsOf: URL(fileURLWithPath: staging.path + "/big.bin"))
    #expect(landed == server.contents("/downloads/big.bin"))
    #expect(server.peakConcurrentOperations > 1)
}

@Test func serialTuningKeepsTheOldOneAtATimeBehaviour() async throws {
    let server = FakeServer()
    let source = try TempFolder(files: (1...4).map { ("file\($0).bin", 8 * 1024) })
    defer { source.cleanUp() }

    let destination = remoteAccess(server: server, limit: 1)
    let plan = try await TransferEngine.plan(
        try LocalFileSystem.list(source.path),
        from: .local, to: destination,
        destinationDirectory: "/upload", move: false
    )
    let outcome = Outcome()
    let succeeded = await TransferEngine.copy(
        plan, from: localAccess(), to: destination, reporter: outcome.reporter
    )

    #expect(succeeded)
    #expect(server.peakConcurrentOperations == 1)
    #expect(server.connectionsOpened == 0)
}

@Test func oneUnreadableFileDoesntSinkTheRest() async throws {
    let server = FakeServer()
    server.refusePathsContaining = "file3"
    let source = try TempFolder(files: (1...5).map { ("file\($0).bin", 4 * 1024) })
    defer { source.cleanUp() }

    let destination = remoteAccess(server: server, limit: 2)
    let plan = try await TransferEngine.plan(
        try LocalFileSystem.list(source.path),
        from: .local, to: destination,
        destinationDirectory: "/upload", move: false
    )

    let outcome = Outcome()
    let succeeded = await TransferEngine.copy(
        plan, from: localAccess(), to: destination, reporter: outcome.reporter
    )

    #expect(succeeded == false)
    #expect(outcome.failures.count == 1)
    #expect(outcome.finishedCount == 5)
    for index in [1, 2, 4, 5] {
        #expect(server.contents("/upload/file\(index).bin") != nil)
    }
}

@Test func serverToServerGoesStraightAcrossWithoutStaging() async throws {
    let alpha = FakeServer()
    let beta = FakeServer()
    let size = 4 * 1024 * 1024
    alpha.write("/source/big.bin", data: Data((0..<size).map { UInt8($0 % 251) }))

    let from = remoteAccess(server: alpha, limit: 4)
    let to = remoteAccess(server: beta, limit: 4)
    let plan = TransferPlan(
        directories: [],
        files: [PlannedFile(
            sourcePath: "/source/big.bin",
            destinationPath: "/landed/big.bin",
            name: "big.bin",
            size: UInt64(size)
        )],
        sourcesToRemove: []
    )

    let outcome = Outcome()
    let succeeded = await TransferEngine.copy(plan, from: from, to: to, reporter: outcome.reporter)

    #expect(succeeded)
    #expect(beta.contents("/landed/big.bin") == alpha.contents("/source/big.bin"))
    // Both ends worked on it at once — the bytes went across, not through a
    // file on disk one half at a time.
    #expect(alpha.peakConcurrentOperations > 1)
    #expect(beta.peakConcurrentOperations > 1)
}

@Test func anEndpointThatCantSplitStillSendsWholeFiles() async throws {
    let server = FakeServer()
    let size = 4 * 1024 * 1024
    let source = try TempFolder(files: [("big.bin", size)])
    defer { source.cleanUp() }

    // An FTP-shaped endpoint: several files at a time, but never split.
    var tuning = testTuning(4)
    tuning.allowsSegmentedUpload = false
    let primary = FakeRemoteClient(server: server)
    let destination = FileAccess(
        client: primary,
        pool: TransferClientPool(primary: primary, limit: 4) { FakeRemoteClient(server: server) },
        tuning: tuning
    )

    let plan = try await TransferEngine.plan(
        try LocalFileSystem.list(source.path),
        from: .local, to: destination,
        destinationDirectory: "/upload", move: false
    )
    let outcome = Outcome()
    let succeeded = await TransferEngine.copy(
        plan, from: localAccess(), to: destination, reporter: outcome.reporter
    )

    #expect(succeeded)
    #expect(server.contents("/upload/big.bin")?.count == size)
    // One file, sent whole: nothing overlapped.
    #expect(server.peakConcurrentOperations == 1)
}

@Test func anFTPShapedServerStillSplitsDownloads() async throws {
    // FTP can't be asked for a chunk here and a chunk there — every ranged read
    // is a fresh login — but it can stream a whole slice down one connection.
    // That's enough to split a download, and it's where the win is on a server
    // that throttles each connection separately.
    let server = FakeServer()
    let size = 4 * 1024 * 1024
    server.write("/pub/big.iso", data: Data((0..<size).map { UInt8($0 % 251) }))

    let staging = try TempFolder(files: [])
    defer { staging.cleanUp() }

    let primary = StreamOnlyClient(server: server)
    var tuning = testTuning(4)
    tuning.allowsSegmentedUpload = false  // as FTP is
    let remote = FileAccess(
        client: primary,
        pool: TransferClientPool(primary: primary, limit: 4) { StreamOnlyClient(server: server) },
        tuning: tuning
    )

    #expect(remote.supportsSliceToDisk)
    #expect(remote.supportsRangedRead == false)

    let plan = TransferPlan(
        directories: [],
        files: [PlannedFile(
            sourcePath: "/pub/big.iso",
            destinationPath: staging.path + "/big.iso",
            name: "big.iso",
            size: UInt64(size)
        )],
        sourcesToRemove: []
    )

    let outcome = Outcome()
    let succeeded = await TransferEngine.copy(
        plan, from: remote, to: localAccess(), reporter: outcome.reporter
    )

    #expect(succeeded)
    let landed = try Data(contentsOf: URL(fileURLWithPath: staging.path + "/big.iso"))
    #expect(landed == server.contents("/pub/big.iso"))
    // Several slices came down at once, each on its own connection.
    #expect(server.peakConcurrentOperations > 1)
    #expect(server.connectionsOpened > 0)
}

@Test func twoPanesOnOneServerRecogniseEachOther() {
    let server = FakeServer()
    let client = FakeRemoteClient(server: server)
    let left = FileAccess(client: client, tuning: testTuning(4))
    let right = FileAccess(client: client, tuning: testTuning(4))
    let elsewhere = FileAccess(client: FakeRemoteClient(server: server), tuning: testTuning(4))

    #expect(left.sharesEndpoint(with: right))
    #expect(left.sharesEndpoint(with: elsewhere) == false)
    #expect(left.sharesEndpoint(with: .local) == false)
    #expect(FileAccess.local.sharesEndpoint(with: .local))
}

@Test func workersFromOnePoolAreNeverHeldTwiceAtOnce() {
    let server = FakeServer()
    let primary = FakeRemoteClient(server: server)
    let pool = TransferClientPool(primary: primary, limit: 2) { FakeRemoteClient(server: server) }
    let one = FileAccess(client: primary, pool: pool, tuning: testTuning(2))
    let two = FileAccess(client: primary, pool: pool, tuning: testTuning(2))

    // Same pool: a segmented copy between these would wait on itself.
    #expect(one.canLeaseIndependently(of: two) == false)
    #expect(one.canLeaseIndependently(of: .local))
    #expect(one.canLeaseIndependently(of: remoteAccess(server: server, limit: 2)))
}

// MARK: - Fixtures

/// Tuning that splits early, so tests don't have to move 16 MB to see it work.
private func testTuning(_ connections: Int) -> TransferTuning {
    TransferTuning(
        maxConcurrentFiles: connections,
        allowsSegmentedDownload: true,
        allowsSegmentedUpload: true,
        segmentThreshold: 256 * 1024,
        minimumSegmentSize: 128 * 1024,
        chunkSize: 64 * 1024
    )
}

private func localAccess() -> FileAccess {
    FileAccess(client: nil, tuning: testTuning(4))
}

private func remoteAccess(server: FakeServer, limit: Int) -> FileAccess {
    let primary = FakeRemoteClient(server: server)
    let pool = TransferClientPool(primary: primary, limit: limit) {
        FakeRemoteClient(server: server)
    }
    return FileAccess(client: primary, pool: pool, tuning: testTuning(limit))
}

/// Collects what the engine reports, the way the transfer panel would.
private final class Outcome: @unchecked Sendable {
    private let lock = NSLock()
    private var finished: [UUID: Error?] = [:]
    private var progressByTicket: [UUID: TransferProgress] = [:]

    var finishedCount: Int { lock.withLock { finished.count } }
    var failures: [Error] { lock.withLock { finished.values.compactMap { $0 } } }
    var lastProgress: TransferProgress? {
        lock.withLock { progressByTicket.values.max { $0.bytesCompleted < $1.bytesCompleted } }
    }

    var reporter: TransferReporter {
        TransferReporter(
            start: { _ in UUID() },
            progress: { [self] ticket, progress in
                lock.withLock { progressByTicket[ticket] = progress }
            },
            finish: { [self] ticket, error in
                lock.withLock { finished[ticket] = error }
            }
        )
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private final class LastProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: TransferProgress?
    var latest: TransferProgress? { lock.withLock { stored } }
    func record(_ progress: TransferProgress) { lock.withLock { stored = progress } }
}

/// A folder of files with known contents, cleaned up by the test.
private struct TempFolder {
    let path: String

    init(files: [(name: String, size: Int)]) throws {
        path = NSTemporaryDirectory() + "rc-parallel-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        for file in files {
            let bytes = Data((0..<file.size).map { UInt8(($0 &* 7) % 251) })
            try bytes.write(to: URL(fileURLWithPath: path + "/" + file.name))
        }
    }

    func cleanUp() { try? FileManager.default.removeItem(atPath: path) }
}

/// A stand-in server: files in memory, shared by every "connection" to it, with
/// a record of how much happened at once.
private final class FakeServer: @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: Data] = [:]
    private var inFlight = 0

    private(set) var peakConcurrentOperations = 0
    private(set) var connectionsOpened = 0
    private(set) var connectionsClosed = 0

    /// Make every connection after the first fail, like a server with a login
    /// limit.
    var refuseNewConnections = false
    /// Fail any operation on a path containing this, like an unreadable file.
    var refusePathsContaining: String?

    func openConnection() throws {
        lock.lock()
        let refuse = refuseNewConnections
        if !refuse { connectionsOpened += 1 }
        lock.unlock()
        if refuse { throw TransferError.connectionFailed("too many connections") }
    }

    func closeConnection() {
        lock.withLock { connectionsClosed += 1 }
    }

    func write(_ path: String, data: Data) {
        lock.withLock { files[path] = data }
    }

    func contents(_ path: String) -> Data? {
        lock.withLock { files[path] }
    }

    /// Run one server-side operation, tracking overlap and adding enough delay
    /// for concurrent work to actually overlap. The body does its own locking,
    /// so nothing here is held across a suspension.
    func perform<T>(_ path: String, _ body: () throws -> T) async throws -> T {
        if let refused = refusePathsContaining, path.contains(refused) {
            throw TransferError.permissionDenied(path)
        }
        lock.withLock {
            inFlight += 1
            peakConcurrentOperations = max(peakConcurrentOperations, inFlight)
        }
        defer { lock.withLock { inFlight -= 1 } }

        try await Task.sleep(for: .milliseconds(2))
        return try body()
    }

    func read(_ path: String, offset: UInt64, length: Int) throws -> Data {
        try lock.withLock {
            guard let file = files[path] else { throw TransferError.operationFailed("no such file") }
            guard offset < UInt64(file.count) else { return Data() }
            let start = Int(offset)
            return file.subdata(in: start..<min(start + length, file.count))
        }
    }

    func writeRange(_ path: String, offset: UInt64, data: Data) {
        lock.withLock {
            var file = files[path] ?? Data()
            let end = Int(offset) + data.count
            if file.count < end { file.append(Data(repeating: 0, count: end - file.count)) }
            file.replaceSubrange(Int(offset)..<end, with: data)
            files[path] = file
        }
    }

    func size(_ path: String) throws -> UInt64 {
        try lock.withLock {
            guard let file = files[path] else { throw TransferError.operationFailed("no such file") }
            return UInt64(file.count)
        }
    }
}

/// An FTP-shaped connection: it can stream a slice onto the disk, but can't be
/// asked for arbitrary pieces, and can't write at an offset.
private final class StreamOnlyClient: TransferClient, RangedFileDownloadable, @unchecked Sendable {
    private let server: FakeServer
    init(server: FakeServer) { self.server = server }

    func connect() async throws { try server.openConnection() }
    func disconnect() async { server.closeConnection() }
    func home() async throws -> String { "/" }
    func list(_ path: String) async throws -> [FileEntry] { [] }
    func makeDirectory(_ path: String) async throws {}
    func remove(_ entry: FileEntry) async throws {}
    func rename(_ from: String, to newPath: String) async throws {}

    func download(remote: String, to local: URL, progress: ProgressHandler?) async throws {
        let size = try server.size(remote)
        // The real clients create the destination as part of a whole-file
        // download; only the segmented path gets one made for it.
        try LocalFileSystem.createEmpty(local.path, size: size)
        try await downloadRange(remote, range: 0..<size, to: local) { _ in }
        progress?(.done(size))
    }

    func upload(local: URL, to remote: String, progress: ProgressHandler?) async throws {
        let data = try Data(contentsOf: local)
        try await server.perform(remote) { self.server.write(remote, data: data) }
        progress?(.done(UInt64(data.count)))
    }

    func downloadRange(
        _ path: String,
        range: Range<UInt64>,
        to local: URL,
        received: @escaping @Sendable (Int) -> Void
    ) async throws {
        // One "login", one slice — the whole point of the streaming form.
        let data = try await server.perform(path) {
            try self.server.read(path, offset: range.lowerBound, length: range.count)
        }
        try LocalFileSystem.write(local.path, offset: range.lowerBound, data: data)
        received(data.count)
    }
}

/// One "connection" to the fake server.
private final class FakeRemoteClient: TransferClient, RandomAccessReadable, RandomAccessWritable,
                                      @unchecked Sendable {
    private let server: FakeServer
    /// True for a connection the pool dialled itself, which it must also close.
    private let counted: Bool
    private(set) var isDisconnected = false

    init(server: FakeServer, counted: Bool = true) {
        self.server = server
        self.counted = counted
    }

    func connect() async throws { try server.openConnection() }
    func disconnect() async {
        isDisconnected = true
        server.closeConnection()
    }

    func home() async throws -> String { "/" }
    func list(_ path: String) async throws -> [FileEntry] { [] }
    func makeDirectory(_ path: String) async throws {}
    func remove(_ entry: FileEntry) async throws {}
    func rename(_ from: String, to newPath: String) async throws {}

    func download(remote: String, to local: URL, progress: ProgressHandler?) async throws {
        let data = try await server.perform(remote) { try self.server.read(remote, offset: 0, length: .max) }
        try data.write(to: local)
        progress?(.done(UInt64(data.count)))
    }

    func upload(local: URL, to remote: String, progress: ProgressHandler?) async throws {
        let data = try Data(contentsOf: local)
        try await server.perform(remote) { self.server.write(remote, data: data) }
        progress?(.done(UInt64(data.count)))
    }

    func fileSize(_ path: String) async throws -> UInt64 {
        try await server.perform(path) { try self.server.size(path) }
    }

    func readRange(_ path: String, offset: UInt64, length: Int) async throws -> Data {
        try await server.perform(path) { try self.server.read(path, offset: offset, length: length) }
    }

    func createEmpty(_ path: String, size: UInt64) async throws {
        try await server.perform(path) { self.server.write(path, data: Data()) }
    }

    func writeRange(_ path: String, offset: UInt64, data: Data) async throws {
        try await server.perform(path) { self.server.writeRange(path, offset: offset, data: data) }
    }
}
