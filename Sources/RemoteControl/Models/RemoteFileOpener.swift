import Foundation
import AppKit
import Observation
import RemoteControlKit

/// Opens remote files locally.
///
/// Three routes, chosen by what the file is and what the protocol can do:
///
/// * **Streamable media on a protocol that supports range reads** (SFTP) is
///   published on a loopback HTTP server and handed to the player as a URL, so
///   playback starts at once and seeking only fetches what it lands on.
/// * **Everything else** is downloaded to a cache, opened with the user's
///   default app, and watched — when that app saves, the change goes straight
///   back to the server.
/// * **Quick Look** just needs bytes on disk and never writes back.
///
/// Cached copies are temporary and cleaned up: when the app that opened them
/// quits, when the editor stops holding the file open (closing a tab in a
/// multi-document app like VS Code, without quitting it), when the session
/// closes, when the app exits, and on next launch for anything left behind
/// by a crash.
@MainActor
@Observable
final class RemoteFileOpener {
    struct Watch: Identifiable {
        let id = UUID()
        let localURL: URL
        let remotePath: String
        let access: FileAccess
        let displayName: String
        let route: String
        let sessionID: UUID?
        /// The app we handed the file to; when it quits, the copy is removed.
        var owningPID: pid_t?
        var lastModified: Date
        var lastSize: UInt64
        /// Set while an upload is in flight so a slow write isn't sent twice.
        var isSyncing = false
        /// True once `lsof` has actually seen the editor holding this file
        /// open. Gates auto-close on the handle disappearing again, so an
        /// editor that never keeps a descriptor open in the first place
        /// can't be mistaken for one that already closed it.
        var sawOpenHandle = false
        /// Consecutive polls with no process holding the file open.
        var missedHandleChecks = 0
    }

    /// A file being served to a player rather than downloaded.
    struct Stream: Identifiable {
        let id = UUID()
        let token: String
        let displayName: String
        let sessionID: UUID?
        var owningPID: pid_t?
    }

    private(set) var watches: [Watch] = []
    private(set) var streams: [Stream] = []
    private var pollTask: Task<Void, Never>?
    private var terminationObserver: (any NSObjectProtocol)?
    private unowned let transfers: TransferQueue

    /// Reported to the UI when a write-back fails.
    var lastError: String?

    init(transfers: TransferQueue) {
        self.transfers = transfers
        Self.purgeStaleCache()
        observeAppTermination()
    }

    // MARK: - Quick Look

    /// A local URL suitable for Quick Look. Local files are previewed in place.
    ///
    /// A preview is speculative — nobody asked for this file, they just landed
    /// on the row — so it's fetched on a connection of its own and given up on
    /// the moment the panel moves elsewhere. Both matter on one connection:
    /// browsing would otherwise queue behind a preview of something the user
    /// has already arrowed past.
    ///
    /// No progress handler: the panel has nowhere to put one. Its placeholder
    /// page can't update itself, so a moving figure would cost a panel reload
    /// per tick — see `QuickLookPlaceholder`.
    func previewURL(for entry: FileEntry, access: FileAccess) async throws -> URL {
        if access.isLocal { return URL(fileURLWithPath: entry.path) }
        let destination = Self.cacheURL(for: entry.name, folder: "Preview")
        do {
            try await access.withWorker { worker in
                try await worker.download(entry.path, to: destination, progress: nil)
            }
        } catch {
            // Half a file is no use to anyone, and the cache shouldn't keep it.
            Self.discardPreview(destination)
            throw error
        }
        return destination
    }

    /// A file for the panel's stand-in page, in the preview cache so that the
    /// cleanup collecting previews collects these too.
    static func placeholderURL() -> URL {
        cacheURL(for: "Loading.html", folder: "Preview")
    }

    /// Remove a preview copy once the panel has closed. Only ever touches our
    /// own cache, so previewing a local file can't delete the original.
    static func discardPreview(_ url: URL?) {
        guard let url, url.path.contains("/RemoteControl/Preview/") else { return }
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    // MARK: - Opening

    func open(
        _ entry: FileEntry,
        access: FileAccess,
        route: String,
        sessionID: UUID?
    ) async {
        guard !entry.isDirectory else { return }

        if access.isLocal {
            NSWorkspace.shared.open(URL(fileURLWithPath: entry.path))
            return
        }

        // Media on a range-capable protocol streams instead of downloading.
        if MediaKind.isStreamable(entry.name),
           let readable = access.client as? RandomAccessReadable {
            await stream(entry, via: readable, access: access, route: route, sessionID: sessionID)
            return
        }

        await downloadAndOpen(entry, access: access, route: route, sessionID: sessionID)
    }

    private func stream(
        _ entry: FileEntry,
        via readable: RandomAccessReadable,
        access: FileAccess,
        route: String,
        sessionID: UUID?
    ) async {
        // Opening an http:// URL the ordinary way dispatches on the *scheme*, so
        // it lands in the default browser — the .mp4 on the end never gets a
        // say. Resolve the app that owns the file type and hand the URL to it.
        guard let player = Self.playerApplication(for: entry.name) else {
            await downloadAndOpen(entry, access: access, route: route, sessionID: sessionID)
            return
        }

        do {
            // Trust the listing's size, but fall back to a stat when it's absent.
            let size = entry.size > 0 ? entry.size : try await readable.fileSize(entry.path)
            let url = try await MediaStreamServer.shared.publish(
                path: entry.path,
                name: entry.name,
                size: size,
                client: readable,
                contentType: MediaKind.contentType(for: entry.name)
            )
            let token = url.pathComponents.count > 1 ? url.pathComponents[1] : ""

            do {
                let app = try await NSWorkspace.shared.open(
                    [url], withApplicationAt: player,
                    configuration: NSWorkspace.OpenConfiguration()
                )
                streams.append(Stream(
                    token: token,
                    displayName: entry.name,
                    sessionID: sessionID,
                    owningPID: app.processIdentifier
                ))
            } catch {
                // The player wouldn't take a URL. Withdraw the stream and fall
                // back to downloading, so the file still opens.
                await MediaStreamServer.shared.withdraw(token: token)
                await downloadAndOpen(entry, access: access, route: route, sessionID: sessionID)
            }
        } catch {
            lastError = "Couldn’t stream \(entry.name): \(PaneModel.message(error))"
        }
    }

    /// The app registered for this file's type — QuickTime for .mp4, IINA for
    /// .mkv, whatever the user has chosen. nil when nothing claims the type.
    private static func playerApplication(for name: String) -> URL? {
        guard let type = MediaKind.utType(for: name) else { return nil }
        return NSWorkspace.shared.urlForApplication(toOpen: type)
    }

    private func downloadAndOpen(
        _ entry: FileEntry,
        access: FileAccess,
        route: String,
        sessionID: UUID?
    ) async {
        // Already open? Bring it forward rather than clobbering local edits.
        if let existing = watches.first(where: { $0.remotePath == entry.path && $0.sessionID == sessionID }) {
            NSWorkspace.shared.open(existing.localURL)
            return
        }

        let destination = Self.cacheURL(for: entry.name, folder: "Open")
        let ticket = transfers.begin(name: entry.name, route: "\(route) → open", direction: .download)
        do {
            try await access.download(entry.path, to: destination) { [weak self] progress in
                Task { @MainActor in self?.transfers.update(ticket, progress: progress) }
            }
            transfers.finish(ticket, state: .completed)
        } catch {
            transfers.finish(ticket, state: .failed(PaneModel.message(error)))
            lastError = PaneModel.message(error)
            try? FileManager.default.removeItem(at: destination.deletingLastPathComponent())
            return
        }

        let stamp = Self.stamp(of: destination)
        let app = try? await NSWorkspace.shared.open(
            destination, configuration: NSWorkspace.OpenConfiguration()
        )
        watches.append(Watch(
            localURL: destination,
            remotePath: entry.path,
            access: access,
            displayName: entry.name,
            route: route,
            sessionID: sessionID,
            owningPID: app?.processIdentifier,
            lastModified: stamp.modified,
            lastSize: stamp.size
        ))
        startPolling()
    }

    // MARK: - Lifetime

    /// The app holding a file quit: sync anything unsaved, then bin the copy.
    private func observeAppTermination() {
        terminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                    as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            Task { @MainActor in await self?.appDidQuit(pid) }
        }
    }

    private func appDidQuit(_ pid: pid_t) async {
        for watch in watches where watch.owningPID == pid {
            await close(watch.id)
        }
        for stream in streams where stream.owningPID == pid {
            await MediaStreamServer.shared.withdraw(token: stream.token)
            streams.removeAll { $0.id == stream.id }
        }
    }

    /// Stop syncing a file, pushing any last change back, and delete the copy.
    func close(_ id: Watch.ID) async {
        guard let watch = watches.first(where: { $0.id == id }) else { return }
        let stamp = Self.stamp(of: watch.localURL)
        if stamp.modified > watch.lastModified || stamp.size != watch.lastSize {
            await pushBack(watch, stamp: stamp)
        }
        watches.removeAll { $0.id == id }
        // Each cached file lives in its own directory; take the whole thing.
        try? FileManager.default.removeItem(at: watch.localURL.deletingLastPathComponent())
        if watches.isEmpty { pollTask?.cancel(); pollTask = nil }
    }

    /// Stop serving a streamed file.
    func stopStream(_ id: Stream.ID) async {
        guard let stream = streams.first(where: { $0.id == id }) else { return }
        await MediaStreamServer.shared.withdraw(token: stream.token)
        streams.removeAll { $0.id == id }
    }

    /// Drop everything belonging to a session that just closed.
    func stopWatching(sessionID: UUID) async {
        for watch in watches where watch.sessionID == sessionID {
            await close(watch.id)
        }
        for stream in streams where stream.sessionID == sessionID {
            await MediaStreamServer.shared.withdraw(token: stream.token)
        }
        streams.removeAll { $0.sessionID == sessionID }
    }

    /// Called on app quit: sync, then leave nothing behind.
    func shutDown() async {
        for watch in watches { await close(watch.id) }
        await MediaStreamServer.shared.withdrawAll()
        streams.removeAll()
        Self.purgeCacheRoot()
    }

    // MARK: - Change detection

    private func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1.5))
                guard let self else { return }
                await self.checkForChanges()
                await self.checkOpenHandles()
                if self.watches.isEmpty { return }
            }
        }
    }

    private func checkForChanges() async {
        for watch in watches where !watch.isSyncing {
            let stamp = Self.stamp(of: watch.localURL)
            guard stamp.modified > watch.lastModified || stamp.size != watch.lastSize else { continue }
            await pushBack(watch, stamp: stamp)
        }
    }

    /// Whole-app quit (`observeAppTermination`) misses the common case of a
    /// multi-document editor like VS Code, where closing the tab leaves the
    /// app — and its PID — running. Most editors still hold a descriptor on
    /// the file for as long as it's open in a window, so a handle that was
    /// there and is now gone several polls in a row is a good proxy for "the
    /// document itself was closed," even though the app wasn't.
    private func checkOpenHandles() async {
        for watch in watches where !watch.isSyncing {
            let held = await Self.isHeldOpen(watch.localURL)
            guard let index = watches.firstIndex(where: { $0.id == watch.id }) else { continue }
            if held {
                watches[index].sawOpenHandle = true
                watches[index].missedHandleChecks = 0
            } else if watches[index].sawOpenHandle {
                watches[index].missedHandleChecks += 1
                if watches[index].missedHandleChecks >= 4 {
                    await close(watch.id)
                }
            }
        }
    }

    private static func isHeldOpen(_ url: URL) async -> Bool {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
            process.arguments = ["-t", url.path]
            process.standardOutput = Pipe()
            process.standardError = Pipe()
            process.terminationHandler = { proc in
                continuation.resume(returning: proc.terminationStatus == 0)
            }
            do {
                try process.run()
            } catch {
                // Can't tell either way; assume held so a missing `lsof`
                // never causes a file to vanish out from under an editor.
                continuation.resume(returning: true)
            }
        }
    }

    private func pushBack(_ watch: Watch, stamp: (modified: Date, size: UInt64)) async {
        guard let index = watches.firstIndex(where: { $0.id == watch.id }) else { return }
        watches[index].isSyncing = true
        // Record the stamp up front so an edit made *during* the upload is still
        // caught on the next poll.
        watches[index].lastModified = stamp.modified
        watches[index].lastSize = stamp.size

        let ticket = transfers.begin(
            name: watch.displayName,
            route: "saved → \(watch.route)",
            direction: .upload
        )
        do {
            try await watch.access.upload(watch.localURL, to: watch.remotePath) { [weak self] progress in
                Task { @MainActor in self?.transfers.update(ticket, progress: progress) }
            }
            transfers.finish(ticket, state: .completed)
        } catch {
            transfers.finish(ticket, state: .failed(PaneModel.message(error)))
            lastError = "Couldn’t save \(watch.displayName) back to the server: \(PaneModel.message(error))"
        }
        if let index = watches.firstIndex(where: { $0.id == watch.id }) {
            watches[index].isSyncing = false
        }
    }

    // MARK: - Cache

    private static func stamp(of url: URL) -> (modified: Date, size: UInt64) {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (
            attributes?[.modificationDate] as? Date ?? .distantPast,
            (attributes?[.size] as? NSNumber).map { $0.uint64Value } ?? 0
        )
    }

    private static var cacheRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("RemoteControl", isDirectory: true)
    }

    /// A per-file directory, so same-named files from different servers never
    /// collide and cleanup is a single directory removal.
    private static func cacheURL(for name: String, folder: String) -> URL {
        let base = cacheRoot
            .appendingPathComponent(folder, isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent(name.isEmpty ? "file" : name)
    }

    private static func purgeCacheRoot() {
        try? FileManager.default.removeItem(at: cacheRoot)
    }

    /// Remove anything a previous run left behind — a crash means `shutDown`
    /// never ran, and those copies would otherwise linger indefinitely.
    private static func purgeStaleCache() {
        let fm = FileManager.default
        for folder in ["Open", "Preview"] {
            let directory = cacheRoot.appendingPathComponent(folder, isDirectory: true)
            guard let entries = try? fm.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil
            ) else { continue }
            for entry in entries {
                try? fm.removeItem(at: entry)
            }
        }
    }
}
