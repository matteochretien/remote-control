import Foundation
import AppKit
import Observation
import RemoteControlKit

/// Opens remote files locally.
///
/// **Quick Look** just needs a copy on disk, so it downloads to a cache and hands
/// back the URL — nothing is written back.
///
/// **Open in default app** is meant to feel transparent: the file is downloaded,
/// handed to whatever app owns the type, and then watched. When that app saves,
/// the change is pushed straight back to the server.
///
/// Saves are detected by polling modification date and size rather than by
/// watching a file descriptor, because most Mac editors save atomically — they
/// write a new file and rename it over the old one, which invalidates any fd or
/// FSEvents watch on the original inode.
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
        var lastModified: Date
        var lastSize: UInt64
        /// Set while an upload is in flight so a slow write isn't sent twice.
        var isSyncing = false
    }

    private(set) var watches: [Watch] = []
    private var pollTask: Task<Void, Never>?
    private unowned let transfers: TransferQueue

    /// Reported to the UI when a write-back fails.
    var lastError: String?

    init(transfers: TransferQueue) {
        self.transfers = transfers
    }

    // MARK: - Quick Look

    /// A local URL suitable for Quick Look. Local files are previewed in place.
    func previewURL(for entry: FileEntry, access: FileAccess) async throws -> URL {
        if access.isLocal { return URL(fileURLWithPath: entry.path) }
        let destination = Self.cacheURL(for: entry.name, folder: "Preview")
        try await access.download(entry.path, to: destination, progress: nil)
        return destination
    }

    // MARK: - Open and sync back

    /// Download `entry`, open it with the user's default app, and push saves back.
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

        // Already open? Just bring it forward instead of clobbering local edits.
        if let existing = watches.first(where: { $0.remotePath == entry.path && $0.sessionID == sessionID }) {
            NSWorkspace.shared.open(existing.localURL)
            return
        }

        let destination = Self.cacheURL(for: entry.name, folder: "Open")
        let ticket = transfers.begin(name: entry.name, route: "\(route) → open", direction: .download)
        do {
            try await access.download(entry.path, to: destination) { [weak self] fraction in
                Task { @MainActor in self?.transfers.update(ticket, progress: fraction) }
            }
            transfers.finish(ticket, state: .completed)
        } catch {
            transfers.finish(ticket, state: .failed(PaneModel.message(error)))
            lastError = PaneModel.message(error)
            return
        }

        let stamp = Self.stamp(of: destination)
        watches.append(Watch(
            localURL: destination,
            remotePath: entry.path,
            access: access,
            displayName: entry.name,
            route: route,
            sessionID: sessionID,
            lastModified: stamp.modified,
            lastSize: stamp.size
        ))
        startPolling()
        NSWorkspace.shared.open(destination)
    }

    /// Stop syncing files that belonged to a session that just closed.
    func stopWatching(sessionID: UUID) {
        watches.removeAll { $0.sessionID == sessionID }
        if watches.isEmpty { pollTask?.cancel(); pollTask = nil }
    }

    func stopWatching(id: Watch.ID) {
        watches.removeAll { $0.id == id }
        if watches.isEmpty { pollTask?.cancel(); pollTask = nil }
    }

    // MARK: - Change detection

    private func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1.5))
                guard let self else { return }
                await self.checkForChanges()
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
            try await watch.access.upload(watch.localURL, to: watch.remotePath) { [weak self] fraction in
                Task { @MainActor in self?.transfers.update(ticket, progress: fraction) }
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

    // MARK: - Helpers

    private static func stamp(of url: URL) -> (modified: Date, size: UInt64) {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (
            attributes?[.modificationDate] as? Date ?? .distantPast,
            (attributes?[.size] as? NSNumber).map { $0.uint64Value } ?? 0
        )
    }

    /// A stable per-file location under Caches, keyed by a fresh UUID directory so
    /// same-named files from different servers never collide.
    private static func cacheURL(for name: String, folder: String) -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("RemoteControl", isDirectory: true)
            .appendingPathComponent(folder, isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent(name.isEmpty ? "file" : name)
    }
}
