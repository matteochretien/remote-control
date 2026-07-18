import Foundation
import Observation

/// Observable, persistent list of saved connections.
///
/// Non-secret metadata is stored as JSON in Application Support; passwords and key
/// passphrases live in the Keychain (see `KeychainStore`).
@MainActor
@Observable
public final class ConnectionStore {
    public private(set) var connections: [Connection] = []

    public init() {
        connections = Self.load()
    }

    // MARK: - Mutations

    /// Insert a new connection, or replace the existing one with the same id.
    public func upsert(_ connection: Connection) {
        if let idx = connections.firstIndex(where: { $0.id == connection.id }) {
            connections[idx] = connection
        } else {
            connections.append(connection)
        }
        save()
    }

    public func delete(_ connection: Connection) {
        connections.removeAll { $0.id == connection.id }
        KeychainStore.remove(account: connection.keychainAccount)
        save()
    }

    public func delete(at offsets: IndexSet) {
        for index in offsets.sorted(by: >) {
            KeychainStore.remove(account: connections[index].keychainAccount)
            connections.remove(at: index)
        }
        save()
    }

    // MARK: - Secrets convenience

    public func secret(for connection: Connection) -> String? {
        KeychainStore.get(account: connection.keychainAccount)
    }

    public func setSecret(_ secret: String, for connection: Connection) {
        KeychainStore.set(secret, account: connection.keychainAccount)
    }

    // MARK: - Persistence

    private static var storeURL: URL {
        let fm = FileManager.default
        let url = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("RemoteControl", isDirectory: true)
            .appendingPathComponent("connections.json")
        try? fm.createDirectory(at: url.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        return url
    }

    private static func load() -> [Connection] {
        guard let data = try? Data(contentsOf: storeURL),
              let decoded = try? JSONDecoder().decode([Connection].self, from: data)
        else { return [] }
        return decoded
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(connections) else { return }
        try? data.write(to: Self.storeURL, options: .atomic)
    }
}
