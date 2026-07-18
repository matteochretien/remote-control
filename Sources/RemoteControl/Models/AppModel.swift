import Foundation
import Observation
import RemoteControlKit

/// Top-level application state: the saved-connection store, the two browser panes,
/// the active remote session, and the transfer queue.
@MainActor
@Observable
final class AppModel {
    enum ConnectionState: Equatable {
        case disconnected
        case connecting
        case connected
        case failed(String)
    }

    let store = ConnectionStore()
    let transfers = TransferQueue()

    let localPane: PaneModel
    var remotePane: PaneModel?

    var activeConnection: Connection?
    var connectionState: ConnectionState = .disconnected

    // Editor sheet state
    var editingConnection: Connection?

    init() {
        localPane = PaneModel(localTitle: "This Mac", startPath: LocalFileSystem.homeDirectory)
    }

    func loadInitial() async {
        await localPane.load()
    }

    // MARK: - Connection lifecycle

    func connect(_ connection: Connection) async {
        await disconnect()
        activeConnection = connection
        connectionState = .connecting

        let secret = store.secret(for: connection)
        let client = TransferClientFactory.make(for: connection, secret: secret)
        do {
            try await client.connect()
            let start = (try? await client.home()) ?? connection.effectiveStartPath
            let pane = PaneModel(
                remote: client,
                title: connection.name.isEmpty ? connection.host : connection.name,
                startPath: start
            )
            remotePane = pane
            connectionState = .connected
            await pane.load()
        } catch {
            connectionState = .failed((error as? TransferError)?.errorDescription ?? error.localizedDescription)
            remotePane = nil
        }
    }

    func disconnect() async {
        if let remotePane, case .remote(let client) = remotePane.backing {
            await client.disconnect()
        }
        remotePane = nil
        activeConnection = nil
        connectionState = .disconnected
    }

    // MARK: - Transfers

    func downloadSelection() async {
        guard let remotePane, case .remote(let client) = remotePane.backing else { return }
        let localDir = localPane.path
        let files = remotePane.selectedEntries.filter { !$0.isDirectory }
        for entry in files {
            let dest = URL(fileURLWithPath: (localDir as NSString).appendingPathComponent(entry.name))
            let id = transfers.begin(name: entry.name, direction: .download)
            do {
                try await client.download(remote: entry.path, to: dest) { [weak self] p in
                    Task { @MainActor in self?.transfers.update(id, progress: p) }
                }
                transfers.finish(id, state: .completed)
            } catch {
                transfers.finish(id, state: .failed(Self.message(error)))
            }
        }
        await localPane.load()
    }

    func uploadSelection() async {
        guard let remotePane, case .remote(let client) = remotePane.backing else { return }
        let remoteDir = remotePane.path
        let files = localPane.selectedEntries.filter { !$0.isDirectory }
        for entry in files {
            let dest = RemotePath.join(remoteDir, entry.name)
            let id = transfers.begin(name: entry.name, direction: .upload)
            do {
                try await client.upload(local: URL(fileURLWithPath: entry.path), to: dest) { [weak self] p in
                    Task { @MainActor in self?.transfers.update(id, progress: p) }
                }
                transfers.finish(id, state: .completed)
            } catch {
                transfers.finish(id, state: .failed(Self.message(error)))
            }
        }
        await remotePane.load()
    }

    private static func message(_ error: Error) -> String {
        (error as? TransferError)?.errorDescription ?? error.localizedDescription
    }
}
