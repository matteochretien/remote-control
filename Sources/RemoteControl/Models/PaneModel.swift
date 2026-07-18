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
        case listing(String)
    }

    let id = UUID()
    /// Which side of the window this is; only used for labels.
    let label: String

    private(set) var source: PaneSource = .local
    private(set) var access: FileAccess = .local
    var title: String

    var path: String
    /// Everything the server returned, before hidden-file filtering.
    private(set) var entries: [FileEntry] = []
    var selection: Set<String> = []
    var showHiddenFiles = false
    var isLoading = false
    var errorMessage: String?

    /// Set when a listing failed with permission denied on a protocol that can
    /// elevate; the pane shows an offer to retry as administrator.
    var pendingElevation: PendingElevation?
    /// True while the sudo password sheet should be up.
    var isAskingForSudoPassword = false
    /// Once on, every operation in this pane goes through sudo.
    private(set) var isElevated = false

    /// Per-source path memory, so switching a pane back restores where you were.
    private var rememberedPaths: [PaneSource: String] = [:]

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
        defaultPath: String
    ) async {
        guard newSource != source else { return }
        rememberedPaths[source] = path

        source = newSource
        access = newAccess
        title = newTitle
        isElevated = false
        pendingElevation = nil
        selection = []
        path = rememberedPaths[newSource] ?? defaultPath
        await load()
    }

    /// Drop back to the local disk — used when the session a pane points at closes.
    func fallBackToLocal() async {
        rememberedPaths[source] = path
        source = .local
        access = .local
        title = "This Mac"
        isElevated = false
        pendingElevation = nil
        selection = []
        path = rememberedPaths[.local] ?? LocalFileSystem.homeDirectory
        await load()
    }

    // MARK: - Navigation

    func load() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            entries = try await access.list(path)
            pendingElevation = nil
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
        if await access.hasElevationCredentials() {
            await applyElevation()
        } else {
            isAskingForSudoPassword = true
        }
    }

    /// User supplied a sudo password.
    func submitSudoPassword(_ password: String) async {
        isAskingForSudoPassword = false
        do {
            try await access.prepareElevation(password: password)
            await applyElevation()
        } catch {
            errorMessage = Self.message(error)
        }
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
        await load()
    }

    func dropElevation() async {
        isElevated = false
        access.elevated = false
        await load()
    }

    /// Retry a mutating operation elevated when it failed for permissions.
    /// Returns true if the caller should consider the error handled.
    private func offerElevation(after error: Error) -> Bool {
        guard case TransferError.permissionDenied = error,
              access.supportsElevation, !isElevated else { return false }
        pendingElevation = .listing(path)
        return true
    }

    // MARK: - Mutations

    func makeDirectory(named name: String) async {
        let full = access.join(path, name)
        await perform { try await self.access.makeDirectory(full) }
    }

    func deleteSelected() async {
        let targets = selectedEntries
        await perform {
            for entry in targets { try await self.access.removeRecursively(entry) }
        }
    }

    func delete(_ entry: FileEntry) async {
        await perform { try await self.access.removeRecursively(entry) }
    }

    func rename(_ entry: FileEntry, to newName: String) async {
        let newPath = access.join(access.parent(of: entry.path), newName)
        await perform { try await self.access.rename(entry.path, to: newPath) }
    }

    /// Run a mutating operation, surface any error, then refresh the listing.
    private func perform(_ work: @escaping () async throws -> Void) async {
        errorMessage = nil
        do {
            try await work()
        } catch {
            if !offerElevation(after: error) {
                errorMessage = Self.message(error)
            }
        }
        await load()
    }

    static func message(_ error: Error) -> String {
        (error as? TransferError)?.errorDescription ?? error.localizedDescription
    }
}
