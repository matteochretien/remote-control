import Foundation
import Observation
import RemoteControlKit

/// Drives one side of the two-pane browser. A pane is backed either by the local
/// filesystem or by a connected remote `TransferClient`; both surface the same
/// `FileEntry` model so the view is identical for either side.
@MainActor
@Observable
final class PaneModel {
    enum Backing {
        case local
        case remote(TransferClient)
    }

    let backing: Backing
    let isLocal: Bool
    var title: String

    var path: String
    var entries: [FileEntry] = []
    var selection: Set<String> = []
    var isLoading = false
    var errorMessage: String?

    init(localTitle: String, startPath: String) {
        self.backing = .local
        self.isLocal = true
        self.title = localTitle
        self.path = startPath
    }

    init(remote client: TransferClient, title: String, startPath: String) {
        self.backing = .remote(client)
        self.isLocal = false
        self.title = title
        self.path = startPath
    }

    var selectedEntries: [FileEntry] {
        entries.filter { selection.contains($0.id) }
    }

    // MARK: - Navigation

    func load() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let listed = try await list(path)
            entries = listed.sortedForBrowser()
            selection = []
        } catch {
            entries = []
            errorMessage = (error as? TransferError)?.errorDescription ?? error.localizedDescription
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
        let parent = isLocal
            ? (path as NSString).deletingLastPathComponent
            : RemotePath.parent(of: path)
        guard !parent.isEmpty, parent != path else { return }
        await navigate(to: parent)
    }

    func goHome() async {
        if isLocal {
            await navigate(to: LocalFileSystem.homeDirectory)
        } else if case .remote(let client) = backing {
            let home = (try? await client.home()) ?? path
            await navigate(to: home)
        }
    }

    // MARK: - Mutations

    func makeDirectory(named name: String) async {
        let full = isLocal
            ? (path as NSString).appendingPathComponent(name)
            : RemotePath.join(path, name)
        await perform {
            switch self.backing {
            case .local: try LocalFileSystem.makeDirectory(full)
            case .remote(let client): try await client.makeDirectory(full)
            }
        }
    }

    func deleteSelected() async {
        let targets = selectedEntries
        await perform {
            for entry in targets {
                switch self.backing {
                case .local: try LocalFileSystem.remove(entry)
                case .remote(let client): try await client.remove(entry)
                }
            }
        }
    }

    func rename(_ entry: FileEntry, to newName: String) async {
        let newPath = isLocal
            ? (path as NSString).appendingPathComponent(newName)
            : RemotePath.join(path, newName)
        await perform {
            switch self.backing {
            case .local: try LocalFileSystem.rename(entry.path, to: newPath)
            case .remote(let client): try await client.rename(entry.path, to: newPath)
            }
        }
    }

    // MARK: - Backing dispatch

    private func list(_ path: String) async throws -> [FileEntry] {
        switch backing {
        case .local: return try LocalFileSystem.list(path)
        case .remote(let client): return try await client.list(path)
        }
    }

    /// Run a mutating operation, surface any error, then refresh the listing.
    private func perform(_ work: @escaping () async throws -> Void) async {
        errorMessage = nil
        do {
            try await work()
        } catch {
            errorMessage = (error as? TransferError)?.errorDescription ?? error.localizedDescription
        }
        await load()
    }
}
