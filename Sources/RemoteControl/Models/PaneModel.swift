import Foundation
import Observation
import RemoteControlKit

/// Drives one side of the two-pane browser.
///
/// A pane isn't pinned to "local" or "remote": it points at a `PaneSource`, which
/// the user can switch at any time between this Mac and any connected server.
/// That's what makes server-to-server transfers work — set one pane to each.
@MainActor
@Observable
final class PaneModel: Identifiable {
    /// What a permission failure was trying to do, so we can retry it elevated.
    enum PendingElevation: Equatable {
        /// Reading a directory was refused.
        case listing(String)
        /// A mutating operation was refused; the text describes it for the banner.
        case operation(String)

        var describedAction: String {
            switch self {
            case .listing: return "read this folder"
            case .operation(let what): return what
            }
        }
    }

    let id = UUID()
    /// Which side of the window this is; only used for labels.
    let label: String

    private(set) var source: PaneSource = .local
    private(set) var access: FileAccess = .local
    var title: String
    /// Icon for whatever this pane is pointed at — a Mac, a disk, a server.
    private(set) var symbol: String = "desktopcomputer"

    var path: String
    /// Everything the server returned, before hidden-file filtering.
    private(set) var entries: [FileEntry] = []
    var selection: Set<String> = []
    var showHiddenFiles = false
    var isLoading = false
    var errorMessage: String?

    /// True while the breadcrumb is swapped for an editable path field.
    var isEditingPath = false

    /// Set when a listing failed with permission denied on a protocol that can
    /// elevate; the pane shows an offer to retry as administrator.
    var pendingElevation: PendingElevation?
    /// True while the sudo password sheet should be up.
    var isAskingForSudoPassword = false
    /// Once on, every operation in this pane goes through sudo.
    private(set) var isElevated = false

    /// Folder sizes worked out on request, keyed by path. Folders don't carry a
    /// size of their own in any of these protocols — the number has to be
    /// gathered by walking the tree — so it's shown only where asked for.
    private(set) var folderSizes: [String: FolderSize] = [:]
    /// Measurements under way, so the row can say so and a second request for
    /// the same folder doesn't start a second walk.
    private(set) var measuring: Set<String> = []
    private var measurementTasks: [String: Task<Void, Never>] = [:]

    /// Per-source path memory, so switching a pane back restores where you were.
    private var rememberedPaths: [PaneSource: String] = [:]
    /// The operation a permission failure interrupted, replayed once elevated.
    private var pendingWork: (() async throws -> Void)?

    init(label: String, startPath: String) {
        self.label = label
        self.title = "This Mac"
        self.path = startPath
    }

    /// Entries after hidden-file filtering and sorting — what the list renders.
    var visibleEntries: [FileEntry] {
        entries.visible(showingHidden: showHiddenFiles).sortedForBrowser()
    }

    var selectedEntries: [FileEntry] {
        visibleEntries.filter { selection.contains($0.id) }
    }

    func entry(id: FileEntry.ID) -> FileEntry? {
        visibleEntries.first { $0.id == id }
    }

    /// Entries for a set of row ids, in the order they appear on screen.
    func entries(ids: Set<FileEntry.ID>) -> [FileEntry] {
        visibleEntries.filter { ids.contains($0.id) }
    }

    var hiddenCount: Int { entries.count - entries.visible(showingHidden: false).count }
    var isLocal: Bool { access.isLocal }
    var canElevate: Bool { access.supportsElevation }

    // MARK: - Source switching

    /// Point this pane at a different endpoint, remembering the current location
    /// so coming back lands where you left off.
    func setSource(
        _ newSource: PaneSource,
        access newAccess: FileAccess,
        title newTitle: String,
        symbol newSymbol: String,
        defaultPath: String
    ) async {
        guard newSource != source else { return }
        rememberedPaths[source] = path
        // Measurements belong to the server they were taken on.
        cancelMeasurements()

        source = newSource
        access = newAccess
        title = newTitle
        symbol = newSymbol
        isElevated = false
        pendingElevation = nil
        selection = []
        path = rememberedPaths[newSource] ?? defaultPath
        await load()
    }

    /// Drop back to the home folder — used when the session a pane points at
    /// closes, or when the disk it was showing is unmounted.
    func fallBackToLocal() async {
        rememberedPaths[source] = path
        source = .local
        access = .local
        title = "This Mac"
        symbol = "desktopcomputer"
        isElevated = false
        pendingElevation = nil
        selection = []
        path = rememberedPaths[.local] ?? LocalFileSystem.homeDirectory
        await load()
    }

    // MARK: - Folder sizes

    /// Work out how big some folders are, and remember the answers.
    ///
    /// None of these protocols reports a folder's total in a listing — a folder
    /// has no size of its own, only the sum of what's under it — so this is
    /// asked for rather than shown by default: on a big tree it's real work,
    /// and doing it to every folder you happened to scroll past would be rude
    /// to the server.
    func measureSizes(of entries: [FileEntry]) {
        for entry in entries where entry.isDirectory {
            measure(entry)
        }
    }

    private func measure(_ entry: FileEntry) {
        let path = entry.path
        guard measurementTasks[path] == nil else { return }
        measuring.insert(path)
        folderSizes[path] = nil

        let access = access
        measurementTasks[path] = Task { [weak self] in
            let result: FolderSize?
            do {
                result = try await access.folderSize(of: path) { partial in
                    Task { @MainActor [weak self] in
                        // Only while it's still the one being measured — a
                        // late update mustn't overwrite a finished figure.
                        guard self?.measuring.contains(path) == true else { return }
                        self?.folderSizes[path] = partial
                    }
                }
            } catch {
                result = nil  // cancelled, or the folder went away
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                if let result { folderSizes[path] = result } else { folderSizes[path] = nil }
                measuring.remove(path)
                measurementTasks[path] = nil
            }
        }
    }

    /// The measured size of a folder, once there is one.
    func folderSize(of entry: FileEntry) -> FolderSize? {
        folderSizes[entry.path]
    }

    func isMeasuring(_ entry: FileEntry) -> Bool {
        measuring.contains(entry.path)
    }

    /// Stop everything in flight and forget what was measured. Called when the
    /// pane changes server, and when the app shuts down.
    func cancelMeasurements() {
        for task in measurementTasks.values { task.cancel() }
        measurementTasks = [:]
        measuring = []
        folderSizes = [:]
    }

    // MARK: - Navigation

    func load() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            entries = try await access.list(path)
            // Only clear the offer if nothing is waiting to be retried. A denied
            // *operation* (say a delete) still lists fine, so reloading here
            // used to wipe the banner the instant it appeared.
            if pendingWork == nil { pendingElevation = nil }
            selection = []
        } catch {
            entries = []
            // A permission failure is an offer, not a dead end: on SFTP we can
            // retry the same listing through sudo.
            if case TransferError.permissionDenied = error, access.supportsElevation, !isElevated {
                pendingElevation = .listing(path)
                errorMessage = nil
            } else {
                errorMessage = Self.message(error)
            }
        }
    }

    func navigate(to newPath: String) async {
        path = newPath
        await load()
    }

    func open(_ entry: FileEntry) async {
        guard entry.isDirectory else { return }
        await navigate(to: entry.path)
    }

    /// Go to a path the user typed into the address field.
    ///
    /// Unlike the breadcrumb, this can name somewhere that doesn't exist, so the
    /// pane only moves once the listing comes back: a typo leaves you in the
    /// folder you were in, with the reason, instead of on a blank screen.
    func navigate(toTyped input: String) async {
        isEditingPath = false
        let target = access.resolve(input, from: path)
        guard !target.isEmpty else { return }
        guard target != path else { return }

        isLoading = true
        errorMessage = nil
        do {
            let listed = try await access.list(target)
            isLoading = false
            path = target
            entries = listed
            selection = []
            // Same rule as `load`: an offer still waiting to be retried survives.
            if pendingWork == nil { pendingElevation = nil }
        } catch {
            isLoading = false
            // A folder that exists but is closed to us is worth moving into: the
            // usual permission banner then offers to open it with sudo.
            if case TransferError.permissionDenied = error, access.supportsElevation, !isElevated {
                await navigate(to: target)
            } else {
                errorMessage = Self.message(error)
            }
        }
    }

    func goUp() async {
        let parent = access.parent(of: path)
        guard !parent.isEmpty, parent != path else { return }
        await navigate(to: parent)
    }

    func goHome() async {
        let home = (try? await access.home()) ?? path
        await navigate(to: home)
    }

    // MARK: - Elevation

    /// User accepted the offer to retry as administrator.
    func requestElevation() async {
        // Ask the server before asking the user. On a host with NOPASSWD sudo
        // there is no password to give, so prompting for one would be theatre —
        // and a prompt that accepts an empty answer teaches you the password
        // didn't matter.
        if await access.hasElevationCredentials() {
            await applyElevation()
            return
        }
        if await access.elevationNeedsNoPassword() {
            await applyElevation()
            return
        }
        isAskingForSudoPassword = true
    }

    /// User supplied a sudo password.
    func submitSudoPassword(_ password: String) async {
        isAskingForSudoPassword = false
        guard !password.isEmpty else {
            errorMessage = "No password entered, so nothing was elevated."
            return
        }
        do {
            try await access.prepareElevation(password: password)
            await applyElevation()
        } catch {
            errorMessage = Self.message(error)
        }
    }

    func cancelSudoPrompt() async {
        isAskingForSudoPassword = false
        // A refused *operation* leaves the list showing what was asked for
        // rather than what's there — a rename that never happened still reads
        // as done, because the row was renamed on screen the moment it was
        // typed. Turning the offer down has to put the listing back.
        //
        // A refused *listing* is the opposite: reloading it would only be
        // refused again, and the offer the user just dismissed would come
        // straight back up.
        var refusedOperation = false
        if case .operation = pendingElevation { refusedOperation = true }
        pendingElevation = nil
        pendingWork = nil
        if refusedOperation { await load() }
    }

    private func applyElevation() async {
        do {
            try await access.prepareElevation(password: nil)
        } catch TransferError.sudoPasswordRequired {
            isAskingForSudoPassword = true
            return
        } catch {
            errorMessage = Self.message(error)
            return
        }

        isElevated = true
        access.elevated = true
        pendingElevation = nil

        // Re-run whatever was refused, now that we're elevated.
        if let work = pendingWork {
            pendingWork = nil
            do {
                try await work()
            } catch {
                errorMessage = Self.message(error)
            }
        }
        await load()
    }

    /// Return to unprivileged access and wipe the cached sudo password, so
    /// elevating again requires re-authenticating.
    func dropElevation() async {
        isElevated = false
        access.elevated = false
        pendingElevation = nil
        pendingWork = nil
        await access.forgetElevationCredentials()
        await load()
    }

    /// True when `error` is a permission failure we could retry with sudo.
    private func canOfferElevation(for error: Error) -> Bool {
        guard case TransferError.permissionDenied = error else { return false }
        return access.supportsElevation && !isElevated
    }

    // MARK: - Mutations

    func makeDirectory(named name: String) async {
        let full = access.join(path, name)
        await perform("create “\(name)”") { try await self.access.makeDirectory(full) }
    }

    func deleteSelected() async {
        let targets = selectedEntries
        let description = targets.count == 1
            ? "delete “\(targets[0].name)”"
            : "delete \(targets.count) items"
        await perform(description) {
            for entry in targets { try await self.access.removeRecursively(entry) }
        }
    }

    func delete(_ entry: FileEntry) async {
        await perform("delete “\(entry.name)”") {
            try await self.access.removeRecursively(entry)
        }
    }

    func delete(_ entries: [FileEntry]) async {
        guard !entries.isEmpty else { return }
        let description = entries.count == 1
            ? "delete “\(entries[0].name)”"
            : "delete \(entries.count) items"
        await perform(description) {
            for entry in entries { try await self.access.removeRecursively(entry) }
        }
    }

    func rename(_ entry: FileEntry, to newName: String) async {
        let newPath = access.join(access.parent(of: entry.path), newName)
        await perform("rename “\(entry.name)”") {
            try await self.access.rename(entry.path, to: newPath)
        }
        // Rows are keyed by path, so the refresh would otherwise bring the item
        // back unselected under its new name. Finder keeps it selected.
        if entries.contains(where: { $0.path == newPath }) { selection = [newPath] }
    }

    /// Run a mutating operation, surface any error, then refresh the listing.
    ///
    /// When the server refuses for permissions, the work is held so that
    /// accepting the elevation offer re-runs the very thing that failed —
    /// and the listing is deliberately *not* refreshed, because a successful
    /// reload would clear the offer before it could be acted on.
    private func perform(
        _ description: String,
        _ work: @escaping () async throws -> Void
    ) async {
        errorMessage = nil
        do {
            try await work()
        } catch {
            if canOfferElevation(for: error) {
                pendingElevation = .operation(description)
                pendingWork = work
                return
            }
            errorMessage = Self.message(error)
        }
        await load()
    }

    static func message(_ error: Error) -> String {
        (error as? TransferError)?.errorDescription ?? error.localizedDescription
    }
}
