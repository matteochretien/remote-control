import AppKit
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
    /// The app-wide speed/connection ceiling, remembered between launches.
    let throttle = TransferPolicyStore()

    /// Every server currently connected or connecting. Panes point into this.
    var sessions: [Session] = []

    /// Disks mounted on this Mac — the boot volume, USB keys, disk images,
    /// shares someone mounted in Finder. Kept up to date as they come and go.
    private(set) var volumes: [VolumeInfo] = []
    private var volumeObservers: [any NSObjectProtocol] = []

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

    /// What ⌘C or ⌘X last picked up; see `FileClipboard`.
    var clipboard: FileClipboard?
    /// Fetching a copied server item so Finder can paste it.
    var clipboardDownload: Task<Void, Never>?

    // Sheet / overlay state
    var editingConnection: Connection?
    var inspecting: InspectionTarget?
    var alertMessage: String?

    /// What the Quick Look panel is showing, or nil while it's closed.
    ///
    /// The panel itself is driven by the file table, because AppKit hands
    /// control of it out through the responder chain and only a view is on it.
    /// This is what the two sides agree on: which pane owns the panel, which row
    /// it sits on, and the copy being previewed. Replacing that copy deletes the
    /// old one — previews are throwaway downloads, not files anyone asked for.
    struct QuickLookState: Equatable {
        let paneID: PaneModel.ID
        var entryID: FileEntry.ID
        /// The name for the panel's title bar — always the file's own, never
        /// the placeholder's.
        var title: String
        /// What the panel renders: the copy once it's here, and a placeholder
        /// page until it is — or instead of it, when nothing is coming.
        var url: URL?
        /// True while `url` is a stand-in rather than the file itself.
        var isPlaceholder = false
    }

    var quickLook: QuickLookState? {
        didSet {
            if let previous = oldValue?.url, previous != quickLook?.url {
                RemoteFileOpener.discardPreview(previous)
            }
        }
    }

    /// The download feeding the panel, cancelled when the arrow keys move on.
    private var quickLookTask: Task<Void, Never>?

    /// How big a file the panel will fetch on its own.
    ///
    /// A preview is speculative — the user arrowed onto a row, they didn't ask
    /// for the file — so there has to be a point where guessing costs too much.
    /// Past it, the panel says so and offers Return, which opens the file
    /// properly: with a progress ticket, and streamed rather than copied when
    /// it's media on a protocol that can seek.
    static let previewSizeLimit: UInt64 = 100 * 1024 * 1024

    /// How long a row must hold the selection before its preview is fetched.
    /// Holding an arrow key down runs through a folder several rows at a time,
    /// and none of the rows in between is worth a request.
    private static let previewDebounce = Duration.milliseconds(200)

    /// A file whose properties are on screen, with the pane it came from.
    struct InspectionTarget: Identifiable {
        let entry: FileEntry
        let paneTitle: String
        let isLocal: Bool
        /// The endpoint it lives on, so the sheet can measure a folder itself.
        let access: FileAccess
        var id: String { entry.id }
    }

    init() {
        let opener = RemoteFileOpener(transfers: transfers)
        self.opener = opener
        leftPane = PaneModel(label: "Left", startPath: LocalFileSystem.homeDirectory)
        rightPane = PaneModel(label: "Right", startPath: LocalFileSystem.homeDirectory)
        volumes = Volumes.mounted()
        volumeObservers = Volumes.observe { [weak self] unmounted in
            self?.volumesChanged(unmounted)
        }
        discardClipboardFiles()
    }

    var panes: [PaneModel] { [leftPane, rightPane] }

    /// A disk was plugged in, ejected or renamed.
    private func volumesChanged(_ unmounted: URL?) {
        volumes = Volumes.mounted()
        guard let unmounted else { return }
        // A pane still pointed at a disk that has gone would do nothing but
        // produce errors, so send it home.
        for pane in panes where pane.source == .volume(unmounted.path) {
            Task { await pane.fallBackToLocal() }
        }
    }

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
            await session.adopt(client, secret: secret, policy: throttle.policy)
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
        if rightPane.source.isLocalDisk {
            target = rightPane
        } else if leftPane.source.isLocalDisk {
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
        // Extra transfer connections first: they're the pool's to close, and
        // they'd otherwise linger on the server after the session went away.
        await session.shutDownPool()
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
        discardClipboard()
        await opener.shutDown()
        await disconnectAll()
    }

    // MARK: - Pane sources

    /// Switch a pane to the home folder, a mounted disk, or a connected session.
    func select(_ source: PaneSource, in pane: PaneModel) async {
        switch source {
        case .local:
            await pane.setSource(.local, access: .local, title: "This Mac",
                                 symbol: "desktopcomputer",
                                 defaultPath: LocalFileSystem.homeDirectory)
        case .volume(let path):
            // A disk is still the local filesystem — only the starting point
            // differs — so it browses and transfers exactly like the home folder.
            guard let volume = volumes.first(where: { $0.path == path }) else { return }
            await pane.setSource(source, access: .local, title: volume.name,
                                 symbol: volume.symbol, defaultPath: volume.path)
        case .session(let id):
            guard let session = session(id), let access = session.access() else { return }
            await pane.setSource(source, access: access, title: session.displayName,
                                 symbol: session.connection.proto.symbol,
                                 defaultPath: session.startPath)
        }
    }

    /// One line in a pane's source picker.
    struct SourceOption: Identifiable {
        let source: PaneSource
        let title: String
        let symbol: String

        var id: String {
            switch source {
            case .local: return "local"
            case .volume(let path): return "volume:\(path)"
            case .session(let id): return "session:\(id.uuidString)"
            }
        }
    }

    /// This Mac and every disk mounted on it.
    var localSources: [SourceOption] {
        [SourceOption(source: .local, title: "This Mac", symbol: "desktopcomputer")]
            + volumes.map {
                SourceOption(source: .volume($0.path), title: $0.name, symbol: $0.symbol)
            }
    }

    /// Every server that's finished connecting.
    var serverSources: [SourceOption] {
        sessions.filter { $0.state.isConnected }.map {
            SourceOption(
                source: .session($0.id),
                title: $0.displayName,
                symbol: $0.connection.proto.symbol
            )
        }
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
        guard source !== destination else {
            alertMessage = "Pick a different folder in the other pane first."
            return
        }
        await run(entries, from: TransferSide(source), to: TransferSide(destination), move: move)
    }

    /// One end of a transfer: what to talk to, what to call it in the transfer
    /// list, and the pane showing it — which gets re-listed when the copy ends.
    ///
    /// Not every end is a pane. A drag out to Finder lands in a staging folder
    /// nothing is showing, and a drag in from Finder starts at files no pane has
    /// ever listed.
    @MainActor
    struct TransferSide {
        let access: FileAccess
        let title: String
        /// Where items land. Only the destination side uses it.
        let directory: String
        let pane: PaneModel?

        init(access: FileAccess, title: String, directory: String = "", pane: PaneModel? = nil) {
            self.access = access
            self.title = title
            self.directory = directory
            self.pane = pane
        }

        /// A pane, at the folder it's showing — or at another one it owns, which
        /// is what dropping onto a folder row does.
        init(_ pane: PaneModel, directory: String? = nil) {
            self.init(access: pane.access, title: pane.title,
                      directory: directory ?? pane.path, pane: pane)
        }
    }

    /// Copy (or move) `entries` into a folder on another endpoint.
    ///
    /// Everything that moves bytes ends up here: the transfer buttons, the
    /// context menu, a drag between panes, a drag in from Finder, and the
    /// download behind a drag out to Finder. Returns true when every file landed.
    @discardableResult
    func run(
        _ entries: [FileEntry],
        from source: TransferSide,
        to destination: TransferSide,
        move: Bool,
        askAboutCollisions: Bool = true
    ) async -> Bool {
        guard !entries.isEmpty else { return true }

        // Ask before anything is overwritten. Deliberately ahead of the
        // same-server shortcut below: a move there is a `rename`, which replaces
        // whatever it lands on without a word.
        var entries = entries
        if askAboutCollisions {
            guard let settled = await resolvingCollisions(entries, to: destination, move: move)
            else { return false }
            entries = settled
        }

        let sourceAccess = source.access
        let destinationAccess = destination.access
        let destinationDirectory = destination.directory
        let route = "\(source.title) → \(destination.title)"
        let direction: TransferQueue.Direction =
            destinationAccess.isLocal ? .download : (sourceAccess.isLocal ? .upload : .copy)

        // Both ends on one server: ask the server to do it, and only fall back
        // to hauling the bytes over the network if it won't.
        if sourceAccess.sharesEndpoint(with: destinationAccess) {
            guard let remaining = onServerTransfer(
                entries, on: sourceAccess, to: destinationDirectory
            ) else { return false }
            if await performOnServer(
                remaining, on: sourceAccess, to: destinationDirectory,
                route: route, move: move
            ) {
                await refresh(source, destination, includingSource: true)
                return true
            }
        }

        let plan: TransferPlan
        do {
            plan = try await TransferEngine.plan(
                entries, from: sourceAccess, to: destinationAccess,
                destinationDirectory: destinationDirectory, move: move
            )
        } catch {
            alertMessage = PaneModel.message(error)
            return false
        }
        guard !plan.isEmpty else { return true }

        await TransferEngine.createDirectories(for: plan, on: destinationAccess)

        // The engine runs several files — and, for a big one, several pieces of
        // the same file — at once, calling back from each. Everything the
        // callbacks touch is main-actor state, so they're main-actor closures.
        let allSucceeded = await TransferEngine.copy(
            plan, from: sourceAccess, to: destinationAccess,
            reporter: TransferReporter(
                start: { @MainActor [weak self] file in
                    guard let self else { return UUID() }
                    let ticket = transfers.begin(name: file.name, route: route, direction: direction)
                    // Recorded up front so a failure has everything it needs to
                    // be tried again by hand, without the pane still having to
                    // be showing the same two folders.
                    transfers.setRetryContext(ticket, TransferQueue.RetryContext(
                        file: file, source: sourceAccess, destination: destinationAccess
                    ))
                    return ticket
                },
                progress: { @MainActor [weak self] ticket, progress in
                    self?.transfers.update(ticket, progress: progress)
                },
                retrying: { @MainActor [weak self] ticket, notice in
                    self?.transfers.noteRetry(ticket, notice)
                },
                finish: { @MainActor [weak self] ticket, error in
                    self?.transfers.finish(
                        ticket,
                        state: error.map { .failed(PaneModel.message($0)) } ?? .completed
                    )
                }
            )
        )

        // Only unlink the originals once every file landed.
        if move && allSucceeded {
            do {
                try await TransferEngine.removeSources(of: plan, from: sourceAccess)
            } catch {
                alertMessage = "Copied, but couldn’t remove the originals: \(PaneModel.message(error))"
            }
        }
        await refresh(source, destination, includingSource: move && allSucceeded)
        return allSucceeded
    }

    // MARK: - Name collisions

    /// What to do about items whose name is already taken at the destination.
    enum CollisionChoice {
        /// Overwrite. Folders are merged rather than emptied first.
        case replace
        /// Land the incoming items under a free name — "report 2.pdf".
        case keepBoth
        /// Leave the clashing items alone and transfer the rest.
        case skip
        /// Do nothing at all.
        case cancel
    }

    /// A question on screen, waiting for an answer.
    struct CollisionPrompt {
        let clashing: [FileEntry]
        let destination: String
        /// True when there's something left to transfer if these are skipped.
        let canSkip: Bool
        fileprivate let answer: (CollisionChoice) -> Void

        var title: String {
            clashing.count == 1
                ? "“\(clashing[0].name)” already exists in \(destination)."
                : "\(clashing.count) items already exist in \(destination)."
        }

        var message: String {
            var lines: [String] = []
            if clashing.count > 1 {
                let names = clashing.prefix(6).map(\.name).joined(separator: ", ")
                lines.append(clashing.count > 6 ? "\(names), …" : names)
            }
            lines.append(clashing.contains(where: \.isDirectory)
                ? "Replacing can’t be undone; folders are merged rather than emptied first. Keeping both adds a number to what arrives."
                : "Replacing can’t be undone. Keeping both adds a number to what arrives.")
            return lines.joined(separator: "\n\n")
        }
    }

    private(set) var collisionPrompt: CollisionPrompt?
    /// Transfers that reached a collision while another was already being asked
    /// about. One question at a time, or they'd overwrite each other's — and
    /// whichever was displaced would wait on an answer that never came.
    private var collisionQueue: [CheckedContinuation<Void, Never>] = []

    /// Answer the question on screen, letting the transfer behind it go on.
    func answerCollision(_ choice: CollisionChoice) {
        guard let prompt = collisionPrompt else { return }
        collisionPrompt = nil
        prompt.answer(choice)
        if !collisionQueue.isEmpty { collisionQueue.removeFirst().resume() }
    }

    /// Settle what happens to items already present at the destination.
    ///
    /// Returns the entries to go ahead with — renamed where "keep both" was
    /// chosen, minus anything skipped — or nil to call the whole thing off.
    private func resolvingCollisions(
        _ entries: [FileEntry], to destination: TransferSide, move: Bool
    ) async -> [FileEntry]? {
        guard let listing = await destinationListing(destination) else { return entries }
        var taken = Set(listing.map(\.name))

        // An item dropped back into the folder it already lives in doesn't
        // clash with itself; that case is caught, and explained, further on.
        let clashing = entries.filter { entry in
            taken.contains(entry.name)
                && destination.access.join(destination.directory, entry.name) != entry.path
        }
        guard !clashing.isEmpty else { return entries }

        let clashingPaths = Set(clashing.map(\.path))
        switch await askAboutCollisions(
            clashing, in: destination.title, canSkip: clashing.count < entries.count
        ) {
        case .cancel:
            return nil
        case .replace:
            return entries
        case .skip:
            let remaining = entries.filter { !clashingPaths.contains($0.path) }
            return remaining.isEmpty ? nil : remaining
        case .keepBoth:
            return entries.map { entry in
                guard clashingPaths.contains(entry.path) else { return entry }
                // Only the name changes: the path still says where to read from,
                // so the transfer reads the original and writes the new name.
                var renamed = entry
                renamed.name = Self.freeName(from: entry.name, avoiding: &taken)
                return renamed
            }
        }
    }

    /// What's already in the destination folder. The pane showing it has just
    /// listed it, so in the ordinary case this costs no round trip at all.
    private func destinationListing(_ destination: TransferSide) async -> [FileEntry]? {
        if let pane = destination.pane, pane.path == destination.directory {
            return pane.entries
        }
        return try? await destination.access.list(destination.directory)
    }

    /// "report.pdf" → "report 2.pdf", the way Finder numbers a second copy.
    static func freeName(from name: String, avoiding taken: inout Set<String>) -> String {
        let base = (name as NSString).deletingPathExtension
        let suffix = (name as NSString).pathExtension
        var candidate = name
        var counter = 2
        while taken.contains(candidate) {
            candidate = suffix.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(suffix)"
            counter += 1
        }
        taken.insert(candidate)
        return candidate
    }

    /// Put the question on screen and wait for the answer, taking a turn behind
    /// any transfer already asking one.
    private func askAboutCollisions(
        _ clashing: [FileEntry], in destination: String, canSkip: Bool
    ) async -> CollisionChoice {
        while collisionPrompt != nil {
            await withCheckedContinuation { collisionQueue.append($0) }
        }
        return await withCheckedContinuation { continuation in
            var answered = false
            collisionPrompt = CollisionPrompt(
                clashing: clashing, destination: destination, canSkip: canSkip
            ) { choice in
                // An alert reports its dismissal as well as the button that
                // caused it, so the second answer is dropped rather than
                // crashing on a continuation resumed twice.
                guard !answered else { return }
                answered = true
                continuation.resume(returning: choice)
            }
        }
    }

    /// Re-list the panes a transfer touched. The source only changed if this was
    /// a move; when both ends are the same pane, one listing covers it.
    private func refresh(
        _ source: TransferSide, _ destination: TransferSide, includingSource: Bool
    ) async {
        if includingSource, let pane = source.pane, pane !== destination.pane {
            await pane.load()
        }
        await destination.pane?.load()
    }

    // MARK: - Drag and drop

    /// A drag that started in one of our panes, dropped on `directory` in `pane`.
    ///
    /// `move` comes from the Command key at the moment of the drop, the way it
    /// does in Finder.
    func receiveDrop(
        _ payloads: [PaneDragPayload], onto pane: PaneModel, directory: String, move: Bool
    ) async {
        guard let origin = payloads.first,
              let sourcePane = panes.first(where: { $0.id == origin.paneID }) else { return }

        // One payload per dragged row; a row could conceivably arrive twice.
        var seen = Set<String>()
        var entries = payloads
            .filter { $0.paneID == origin.paneID }
            .flatMap(\.entries)
            .filter { seen.insert($0.path).inserted }

        if sourcePane.access.sharesEndpoint(with: pane.access) {
            // Dropping a folder inside itself would copy it into its own copy.
            if entries.contains(where: { $0.isDirectory && isInside(directory, of: $0.path) }) {
                alertMessage = "You can’t put a folder inside itself."
                return
            }
            // A drop back where the items already are is a slip, not an error.
            entries = entries.filter { pane.access.join(directory, $0.name) != $0.path }
            guard !entries.isEmpty else { return }
        }

        await run(
            entries,
            from: TransferSide(sourcePane),
            to: TransferSide(pane, directory: directory),
            move: move
        )
    }

    /// Files dragged in from Finder — or any other app that puts file URLs on
    /// the pasteboard — dropped on `directory` in `pane`.
    ///
    /// Always a copy: dropping a file on another app doesn't mean "take it away
    /// from me", and a move would delete the original out from under Finder.
    func receiveDrop(_ urls: [URL], onto pane: PaneModel, directory: String) async {
        var entries = urls.compactMap { LocalFileSystem.entry(at: $0.path) }
        // Dropping a file back where it already is happens by accident; do
        // nothing rather than complain about it.
        if pane.access.isLocal {
            entries = entries.filter { pane.access.join(directory, $0.name) != $0.path }
        }
        guard !entries.isEmpty else { return }
        await run(
            entries,
            from: TransferSide(access: .local, title: "Finder"),
            to: TransferSide(pane, directory: directory),
            move: false
        )
    }

    /// Fulfil a drag out of the app: fetch a remote item to exactly where the
    /// receiver asked for it.
    ///
    /// Called when the drag is *dropped*, never before, so hauling a huge file
    /// around the screen costs nothing until you let go of it over Finder.
    func exportForDrag(
        _ entry: FileEntry, from access: FileAccess, titled route: String, to url: URL
    ) async throws {
        let source = TransferSide(access: access, title: route)

        if entry.isDirectory {
            // The receiver has already settled on the folder's name — it may
            // have sidestepped a collision — so the tree goes into it as it
            // stands, rather than the folder being re-created from the entry.
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let children = try await access.list(entry.path)
            guard await run(
                children, from: source,
                to: TransferSide(access: .local, title: "Finder", directory: url.path),
                move: false, askAboutCollisions: false
            ) else {
                throw TransferError.operationFailed("Couldn’t copy “\(entry.name)” out of \(route).")
            }
            return
        }

        // A file lands under its own name — the one thing the transfer engine
        // insists on — so it comes down into a hidden folder beside the
        // destination and is moved into place. Same volume, so that's a rename
        // rather than a second copy of the whole thing.
        let staging = url.deletingLastPathComponent()
            .appendingPathComponent(".rc-drop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        guard await run(
            [entry], from: source,
            to: TransferSide(access: .local, title: "Finder", directory: staging.path),
            move: false, askAboutCollisions: false
        ) else {
            throw TransferError.operationFailed("Couldn’t copy “\(entry.name)” out of \(route).")
        }

        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        try FileManager.default.moveItem(at: staging.appendingPathComponent(entry.name), to: url)
    }

    /// Is `directory` the folder at `path`, or somewhere under it?
    func isInside(_ directory: String, of path: String) -> Bool {
        directory == path || directory.hasPrefix(path.hasSuffix("/") ? path : path + "/")
    }

    // MARK: - Same-server transfers

    /// Weed out entries whose destination is where they already are. Returns
    /// nil when that leaves nothing to do, having said so.
    private func onServerTransfer(
        _ entries: [FileEntry], on access: FileAccess, to directory: String
    ) -> [FileEntry]? {
        let remaining = entries.filter { access.join(directory, $0.name) != $0.path }
        if remaining.isEmpty {
            alertMessage = entries.count == 1
                ? "“\(entries[0].name)” is already in that folder."
                : "Those items are already in that folder."
            return nil
        }
        return remaining
    }

    /// Move or copy entries within one server, using the server's own
    /// facilities: a rename for a move, and `cp` over SSH for a copy.
    ///
    /// Returns false when the server won't play along and nothing has been done
    /// yet, which leaves the caller free to copy the bytes through instead.
    /// Once anything has succeeded there's no going back, so later failures are
    /// reported as failures.
    private func performOnServer(
        _ entries: [FileEntry], on access: FileAccess, to directory: String,
        route: String, move: Bool
    ) async -> Bool {
        // A copy needs the server to offer one; a move is just a rename, which
        // every protocol here has.
        guard move || access.supportsServerSideCopy else { return false }

        var anySucceeded = false
        for entry in entries {
            let target = access.join(directory, entry.name)
            let ticket = transfers.begin(
                name: entry.name,
                route: "\(route) · on the server",
                direction: .copy
            )
            do {
                if move {
                    try await access.rename(entry.path, to: target)
                } else {
                    try await access.copyOnServer(entry, to: target)
                }
                transfers.finish(ticket, state: .completed)
                anySucceeded = true
            } catch {
                // Nothing has happened yet: withdraw the row and let the
                // network path have a go. A move that the server refuses is
                // usually a rename across filesystems or shares, which copying
                // through will handle.
                guard anySucceeded else {
                    transfers.withdraw(ticket)
                    return false
                }
                transfers.finish(ticket, state: .failed(PaneModel.message(error)))
            }
        }
        return true
    }

    // MARK: - Retrying by hand

    /// Try one failed file again.
    ///
    /// Automatic retries cover a link that stumbles; this covers the rest — a
    /// server you've just restarted, a disk you've made room on, a VPN you've
    /// reconnected. It re-runs exactly the file that failed, so a folder of a
    /// thousand doesn't have to be done again for the sake of one.
    func retry(_ item: TransferQueue.Item) async {
        guard let context = item.retryContext else { return }
        let ticket = transfers.begin(
            name: item.name, route: item.route, direction: item.direction
        )
        transfers.setRetryContext(ticket, context)
        do {
            try await TransferEngine.copyFile(
                context.file,
                from: context.source,
                to: context.destination,
                tuning: context.source.tuning.combined(with: context.destination.tuning),
                segmentBudget: max(1, min(context.source.parallelism, context.destination.parallelism)),
                retries: .default
            ) { [weak self] progress in
                Task { @MainActor in self?.transfers.update(ticket, progress: progress) }
            }
            transfers.finish(ticket, state: .completed)
            transfers.withdraw(item.id)
        } catch {
            transfers.finish(ticket, state: .failed(PaneModel.message(error)))
            transfers.withdraw(item.id)
        }
        // Either pane could be showing where the file landed — and with two
        // local panes there's no telling which — so refresh both.
        for pane in panes { await pane.load() }
    }

    /// Try every file that's still showing as failed.
    func retryAllFailed() async {
        for item in transfers.retryableItems {
            await retry(item)
        }
    }

    // MARK: - Throttling

    /// Change the app-wide speed/connection ceiling and push it to every live
    /// session, including ones with a transfer already in flight.
    func setThrottle(_ policy: TransferPolicy) async {
        throttle.policy = policy
        for session in sessions {
            await session.applyPolicy(policy)
        }
    }

    // MARK: - Opening files

    /// Folders navigate; files open in their default app.
    func activate(_ entry: FileEntry, in pane: PaneModel) async {
        // Opening something is done looking at it. This is also the way out of
        // a preview the panel had to turn down — a file too large to fetch on
        // spec still opens, streamed where the protocol allows it.
        if quickLookState(for: pane) != nil { closeQuickLook() }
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

    /// Open the Quick Look panel on an entry, or move an open panel to it.
    ///
    /// The panel opens on the spot, whatever the file is and wherever it lives:
    /// a remote row gets a placeholder page saying what's happening, and the
    /// copy replaces it when it lands. That's what keeps the arrow keys usable
    /// on a server — a panel that only appeared once the bytes had arrived left
    /// Space looking like it had missed the keystroke, and a panel with nothing
    /// in it looked broken.
    func showQuickLook(_ entry: FileEntry, from pane: PaneModel) {
        quickLookTask?.cancel()
        quickLookTask = nil
        quickLook = QuickLookState(paneID: pane.id, entryID: entry.id, title: entry.name)

        // A local file is already on disk — folders included, which Quick Look
        // previews perfectly well.
        if pane.isLocal {
            quickLook?.url = URL(fileURLWithPath: entry.path)
            return
        }

        // A folder on a server is the one thing there's nothing to fetch for:
        // previewing it would mean fetching everything inside it.
        guard !entry.isDirectory else {
            showPlaceholder(
                .unavailable(reason: "No preview for a folder on a server.", hint: nil),
                for: entry, from: pane
            )
            return
        }
        guard entry.size <= Self.previewSizeLimit else {
            showPlaceholder(
                .unavailable(
                    reason: "\(FileManager.sizeString(entry.size)) — too large to preview.",
                    hint: "Press Return to open it."
                ),
                for: entry, from: pane
            )
            return
        }

        showPlaceholder(.loading(size: entry.size), for: entry, from: pane)

        let access = pane.access
        quickLookTask = Task { [weak self] in
            // Let the selection settle first. Held arrow keys pass over rows
            // faster than this, so those rows cost nothing at all.
            try? await Task.sleep(for: Self.previewDebounce)
            guard let self, !Task.isCancelled else { return }
            do {
                let url = try await opener.previewURL(for: entry, access: access)
                guard isQuickLooking(entry, from: pane) else {
                    // Arrived after the panel moved on; don't leave it on disk.
                    RemoteFileOpener.discardPreview(url)
                    return
                }
                quickLook?.url = url
                quickLook?.isPlaceholder = false
            } catch is CancellationError {
                // The panel moved on. Nothing to say.
            } catch {
                guard !Task.isCancelled, isQuickLooking(entry, from: pane) else { return }
                // The panel is still on this row and has a placeholder up, so
                // the failure belongs in it rather than in an alert over the
                // top of everything.
                showPlaceholder(
                    .unavailable(reason: PaneModel.message(error), hint: nil),
                    for: entry, from: pane
                )
            }
        }
    }

    /// Put a stand-in page in the panel for a row on a server.
    private func showPlaceholder(
        _ state: QuickLookPlaceholder.State, for entry: FileEntry, from pane: PaneModel
    ) {
        guard isQuickLooking(entry, from: pane) else { return }
        // A page of its own each time, and the one before it is binned by the
        // `quickLook` setter: the panel caches an item by URL, so replacing a
        // page in place would leave it showing what it read the first time.
        let url = RemoteFileOpener.placeholderURL()
        guard QuickLookPlaceholder.write(
            name: entry.name, route: pane.title, state: state, to: url
        ) else { return }
        quickLook?.url = url
        quickLook?.isPlaceholder = true
    }

    /// True while the panel is still on the row a preview was started for.
    private func isQuickLooking(_ entry: FileEntry, from pane: PaneModel) -> Bool {
        quickLook?.paneID == pane.id && quickLook?.entryID == entry.id
    }

    /// The panel closed. Cancels anything still downloading for it and bins the
    /// copy it was showing.
    func closeQuickLook() {
        quickLookTask?.cancel()
        quickLookTask = nil
        quickLook = nil
    }

    /// The panel's state, but only for the pane driving it — each file table is
    /// told about the panel only while the panel is its own.
    func quickLookState(for pane: PaneModel) -> QuickLookState? {
        guard let quickLook, quickLook.paneID == pane.id else { return nil }
        return quickLook
    }

    func inspect(_ entry: FileEntry, from pane: PaneModel) {
        inspecting = InspectionTarget(
            entry: entry, paneTitle: pane.title, isLocal: pane.isLocal, access: pane.access
        )
    }

    // MARK: - Finder

    /// Whether Finder can show what this pane is looking at: only a local pane —
    /// this Mac or a mounted disk — is somewhere Finder can go.
    func canRevealInFinder(_ pane: PaneModel) -> Bool { pane.isLocal }

    /// Show a pane's selection in Finder, or open the folder itself when nothing
    /// is selected. A server pane says why it can't rather than doing nothing.
    func revealInFinder(_ entries: [FileEntry], in pane: PaneModel) {
        guard pane.isLocal else {
            alertMessage = """
                \(pane.title) is a server, so Finder has nothing to open. \
                Only this Mac and disks mounted on it can be shown in Finder.
                """
            return
        }
        let urls = entries.map { URL(fileURLWithPath: $0.path) }
        if urls.isEmpty {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: pane.path)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    }

    // MARK: - Terminal

    /// The connection behind a pane, or nil when it's showing the local disk.
    private func connection(for pane: PaneModel) -> Connection? {
        guard case .session(let id) = pane.source else { return nil }
        return session(id)?.connection
    }

    /// Whether this pane has a shell to offer: the local disk always, a server
    /// only over SFTP.
    func canOpenTerminal(in pane: PaneModel) -> Bool {
        guard case .session(let id) = pane.source else { return true }
        guard let session = session(id) else { return false }
        return session.state.isConnected && TerminalLauncher.canOpen(session.connection)
    }

    /// Open a terminal window in the folder this pane is showing. A remote pane
    /// gets an SSH session on the server, already `cd`'d to the same path.
    ///
    /// The shell authenticates on its own — it is a separate ssh process, not
    /// the app's session — so a password-authenticated server prompts for the
    /// password in the terminal. Elevation doesn't carry over either.
    func openInTerminal(_ pane: PaneModel) {
        do {
            if let connection = connection(for: pane) {
                try TerminalLauncher.openSSH(to: connection, at: pane.path)
            } else {
                try TerminalLauncher.openLocal(at: pane.path)
            }
        } catch {
            alertMessage = PaneModel.message(error)
        }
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
