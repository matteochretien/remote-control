import Foundation
import Observation
import RemoteControlKit

/// Top-level application state: saved connections, every live session, the two
/// browser panes, and the transfer queue.
@MainActor
@Observable
final class AppModel {
    let store = ConnectionStore()
    let transfers = TransferQueue()
    let opener: RemoteFileOpener

    /// Every server currently connected or connecting. Panes point into this.
    var sessions: [Session] = []

    let leftPane: PaneModel
    let rightPane: PaneModel

    /// The pane the menu commands act on — whichever was last focused.
    var activePane: PaneModel { activePaneIsLeft ? leftPane : rightPane }
    private var activePaneIsLeft = true

    func markActive(_ pane: PaneModel) {
        activePaneIsLeft = pane === leftPane
    }

    /// A delete awaiting confirmation. Held here rather than in the pane view so
    /// the menu command, the key shortcut and the context menu all raise the
    /// same dialog.
    struct PendingDeletion: Identifiable {
        let entries: [FileEntry]
        let pane: PaneModel
        var id: String { entries.map(\.id).joined(separator: "|") }

        var prompt: String {
            entries.count == 1 ? "Delete “\(entries[0].name)”?" : "Delete \(entries.count) items?"
        }
    }

    var pendingDeletion: PendingDeletion?

    /// Ask before deleting. Confirming runs through the pane, so a refusal still
    /// offers elevation.
    func requestDelete(_ entries: [FileEntry], in pane: PaneModel) {
        guard !entries.isEmpty else { return }
        pendingDeletion = PendingDeletion(entries: entries, pane: pane)
    }

    /// Carry out a confirmed deletion. Takes the value rather than reading it
    /// back off the model, because dismissing the alert clears it first.
    func delete(_ pending: PendingDeletion) async {
        pendingDeletion = nil
        await pending.pane.delete(pending.entries)
    }

    // Sheet / overlay state
    var editingConnection: Connection?
    var inspecting: InspectionTarget?
    var alertMessage: String?

    /// Bound to the Quick Look panel. When it closes, the downloaded preview is
    /// deleted — previews are throwaway copies, not downloads the user asked for.
    var quickLookURL: URL? {
        didSet {
            if let previous = oldValue, previous != quickLookURL {
                RemoteFileOpener.discardPreview(previous)
            }
        }
    }

    /// A file whose properties are on screen, with the pane it came from.
    struct InspectionTarget: Identifiable {
        let entry: FileEntry
        let paneTitle: String
        let isLocal: Bool
        var id: String { entry.id }
    }

    init() {
        let opener = RemoteFileOpener(transfers: transfers)
        self.opener = opener
        leftPane = PaneModel(label: "Left", startPath: LocalFileSystem.homeDirectory)
        rightPane = PaneModel(label: "Right", startPath: LocalFileSystem.homeDirectory)
    }

    var panes: [PaneModel] { [leftPane, rightPane] }

    func loadInitial() async {
        await leftPane.load()
        await rightPane.load()
    }

    // MARK: - Sessions

    func session(_ id: UUID) -> Session? {
        sessions.first { $0.id == id }
    }

    func state(for connection: Connection) -> Session.State? {
        session(connection.id)?.state
    }

    /// Connect a saved server, leaving any other sessions untouched, and show it
    /// in whichever pane makes sense.
    func connect(_ connection: Connection) async {
        if let existing = session(connection.id) {
            // Reuse a live session only if its settings still match. A session's
            // client is built from the connection as it was, so after an edit
            // (a changed share, port, or credential) the old client is stale.
            if existing.state.isConnected && existing.connection == connection {
                await reveal(existing)
                return
            }
            // Otherwise tear it down properly — dropping it on the floor would
            // leak its open socket, and repeated retries would pile those up.
            await disconnect(existing)
        }

        let session = Session(connection: connection)
        sessions.append(session)

        let secret = store.secret(for: connection)
        let client = TransferClientFactory.make(for: connection, secret: secret)
        do {
            try await client.connect()
            session.client = client
            session.startPath = (try? await client.home()) ?? connection.effectiveStartPath
            session.state = .connected
            await reveal(session)
        } catch {
            let message = PaneModel.message(error)
            session.state = .failed(message)
            alertMessage = "Couldn’t connect to \(session.displayName).\n\n\(message)"
        }
    }

    /// Point a pane at a freshly connected session — preferring one that's still
    /// on the local disk so an existing remote pane isn't stolen.
    private func reveal(_ session: Session) async {
        let target: PaneModel
        if rightPane.source == .local {
            target = rightPane
        } else if leftPane.source == .local {
            target = leftPane
        } else {
            target = rightPane
        }
        await select(.session(session.id), in: target)
    }

    func disconnect(_ session: Session) async {
        // Flush and clean up open copies before the client goes away, since
        // pushing an edit back needs the connection.
        await opener.stopWatching(sessionID: session.id)
        if let client = session.client { await client.disconnect() }
        sessions.removeAll { $0.id == session.id }
        for pane in panes where pane.source == .session(session.id) {
            await pane.fallBackToLocal()
        }
    }

    func disconnectAll() async {
        for session in sessions { await disconnect(session) }
    }

    /// App is quitting: push back anything edited, delete cached copies, and
    /// close every session so no sudo credential or socket outlives us.
    func shutDown() async {
        await opener.shutDown()
        await disconnectAll()
    }

    // MARK: - Pane sources

    /// Switch a pane to the local disk or a connected session.
    func select(_ source: PaneSource, in pane: PaneModel) async {
        switch source {
        case .local:
            await pane.setSource(.local, access: .local, title: "This Mac",
                                 defaultPath: LocalFileSystem.homeDirectory)
        case .session(let id):
            guard let session = session(id), let access = session.access() else { return }
            await pane.setSource(source, access: access, title: session.displayName,
                                 defaultPath: session.startPath)
        }
    }

    /// Sources offered in a pane's picker: this Mac plus every live session.
    var availableSources: [(source: PaneSource, title: String, symbol: String)] {
        var options: [(PaneSource, String, String)] = [(.local, "This Mac", "desktopcomputer")]
        for session in sessions where session.state.isConnected {
            options.append((.session(session.id), session.displayName, session.connection.proto.symbol))
        }
        return options.map { (source: $0.0, title: $0.1, symbol: $0.2) }
    }

    func other(than pane: PaneModel) -> PaneModel {
        pane === leftPane ? rightPane : leftPane
    }

    // MARK: - Transfers

    /// Copy (or move) a pane's selection to the opposite pane's folder.
    func transferSelection(from source: PaneModel, move: Bool = false) async {
        let destination = other(than: source)
        await transfer(source.selectedEntries, from: source, to: destination, move: move)
    }

    /// Copy (or move) specific entries between panes.
    func transfer(
        _ entries: [FileEntry],
        from source: PaneModel,
        to destination: PaneModel,
        move: Bool
    ) async {
        guard !entries.isEmpty else { return }
        guard source !== destination else {
            alertMessage = "Pick a different folder in the other pane first."
            return
        }

        let sourceAccess = source.access
        let destinationAccess = destination.access
        let destinationDirectory = destination.path
        let route = "\(source.title) → \(destination.title)"
        let direction: TransferQueue.Direction =
            destinationAccess.isLocal ? .download : (sourceAccess.isLocal ? .upload : .copy)

        let plan: TransferPlan
        do {
            plan = try await TransferEngine.plan(
                entries, from: sourceAccess, to: destinationAccess,
                destinationDirectory: destinationDirectory, move: move
            )
        } catch {
            alertMessage = PaneModel.message(error)
            return
        }
        guard !plan.isEmpty else { return }

        await TransferEngine.createDirectories(for: plan, on: destinationAccess)

        var allSucceeded = true
        for file in plan.files {
            let ticket = transfers.begin(name: file.name, route: route, direction: direction)
            do {
                try await TransferEngine.copyFile(
                    file, from: sourceAccess, to: destinationAccess
                ) { [weak self] fraction in
                    Task { @MainActor in self?.transfers.update(ticket, progress: fraction) }
                }
                transfers.finish(ticket, state: .completed)
            } catch {
                allSucceeded = false
                transfers.finish(ticket, state: .failed(PaneModel.message(error)))
            }
        }

        // Only unlink the originals once every file landed.
        if move && allSucceeded {
            do {
                try await TransferEngine.removeSources(of: plan, from: sourceAccess)
            } catch {
                alertMessage = "Copied, but couldn’t remove the originals: \(PaneModel.message(error))"
            }
            await source.load()
        }
        await destination.load()
    }

    // MARK: - Opening files

    /// Folders navigate; files open in their default app.
    func activate(_ entry: FileEntry, in pane: PaneModel) async {
        if entry.isDirectory {
            await pane.open(entry)
        } else {
            await openInDefaultApp(entry, from: pane)
        }
    }

    func openInDefaultApp(_ entry: FileEntry, from pane: PaneModel) async {
        guard !entry.isDirectory else {
            await pane.open(entry)
            return
        }
        let sessionID: UUID? = {
            if case .session(let id) = pane.source { return id }
            return nil
        }()
        await opener.open(entry, access: pane.access, route: pane.title, sessionID: sessionID)
        if let error = opener.lastError {
            alertMessage = error
            opener.lastError = nil
        }
    }

    func quickLook(_ entry: FileEntry, from pane: PaneModel) async {
        guard !entry.isDirectory else { return }
        do {
            quickLookURL = try await opener.previewURL(for: entry, access: pane.access)
        } catch {
            alertMessage = PaneModel.message(error)
        }
    }

    func inspect(_ entry: FileEntry, from pane: PaneModel) {
        inspecting = InspectionTarget(entry: entry, paneTitle: pane.title, isLocal: pane.isLocal)
    }

    // MARK: - Connection testing

    enum TestOutcome: Equatable {
        case success(String)
        case failure(String)
    }

    /// Try a draft connection without saving it: connect, resolve home, list it.
    func testConnection(_ draft: Connection, secret: String?) async -> TestOutcome {
        let client = TransferClientFactory.make(for: draft, secret: secret)
        do {
            try await client.connect()
            let home = (try? await client.home()) ?? draft.effectiveStartPath
            let entries = try await client.list(home)
            await client.disconnect()
            let count = entries.count
            return .success("Connected. \(home) has \(count) item\(count == 1 ? "" : "s").")
        } catch {
            await client.disconnect()
            return .failure(PaneModel.message(error))
        }
    }
}
